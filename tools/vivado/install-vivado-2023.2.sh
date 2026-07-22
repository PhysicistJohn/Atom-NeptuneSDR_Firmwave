#!/usr/bin/env bash
# Run inside a worker capable of executing x86-64 Linux tools after the account
# owner has downloaded the AMD installer, reviewed a generated configuration,
# and accepted both licenses.
set -euo pipefail

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
machine=$(uname -m)
x86_tool_path=
case "$machine" in
  x86_64) ;;
  aarch64)
    worker_identity=/etc/neptune-vivado-worker
    rosetta_registration=/proc/sys/fs/binfmt_misc/rosetta
    uname_shim_source=$script_dir/uname-x86_64
    lscpu_filter_source=$script_dir/lscpu-vivado
    gcc_filter_source=$script_dir/gcc-vivado
    gxx_filter_source=$script_dir/gxx-vivado
    rosetta_exec_source=$script_dir/rosetta-vivado-exec
    if [ ! -f "$worker_identity" ] || \
       ! grep -Fxq 'x86-translation=apple-rosetta' "$worker_identity" || \
       ! grep -Fxq 'release-validation=false' "$worker_identity" || \
       [ ! -f "$rosetta_registration" ] || \
       ! grep -Fxq enabled "$rosetta_registration" || \
       [ ! -f "$uname_shim_source" ] || [ -L "$uname_shim_source" ] || \
       [ ! -f "$lscpu_filter_source" ] || [ -L "$lscpu_filter_source" ] || \
       [ ! -f "$gcc_filter_source" ] || [ -L "$gcc_filter_source" ] || \
       [ ! -f "$gxx_filter_source" ] || [ -L "$gxx_filter_source" ] || \
       [ ! -f "$rosetta_exec_source" ] || [ -L "$rosetta_exec_source" ]; then
      printf '%s\n' 'error: aarch64 worker is not a verified non-release Rosetta accelerator' >&2
      exit 2
    fi
    sudo install -d -m 0755 /opt/neptune-x86-shim
    sudo install -m 0755 "$uname_shim_source" /opt/neptune-x86-shim/uname
    sudo install -m 0755 "$lscpu_filter_source" /opt/neptune-x86-shim/lscpu-vivado
    sudo install -m 0755 "$gcc_filter_source" /opt/neptune-x86-shim/gcc-vivado
    sudo install -m 0755 "$gxx_filter_source" /opt/neptune-x86-shim/gxx-vivado
    sudo install -m 0755 "$rosetta_exec_source" /opt/neptune-x86-shim/rosetta-vivado-exec
    sudo install -m 0755 /dev/null /opt/neptune-x86-shim/lscpu.real
    x86_tool_path=/opt/neptune-x86-shim:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    ;;
  *)
    printf '%s\n' "error: unsupported Vivado worker architecture: $machine" >&2
    exit 2
    ;;
esac
if [ "${AMD_EULA_ACCEPTED:-}" != 'XilinxEULA,3rdPartyEULA' ]; then
  printf '%s\n' 'error: set AMD_EULA_ACCEPTED=XilinxEULA,3rdPartyEULA only after reviewing and accepting those terms' >&2
  exit 2
fi
if [ "$#" -ne 3 ]; then
  printf '%s\n' "usage: AMD_EULA_ACCEPTED=XilinxEULA,3rdPartyEULA $0 INSTALLER SHA256 INSTALL_CONFIG" >&2
  exit 2
fi

installer=$1
expected_sha256=$2
install_config=$3
extract_dir=/opt/neptune-tool-cache/vivado-2023.2-installer
auth_token=$HOME/.Xilinx/wi_authentication_key
root_auth_token=/root/.Xilinx/wi_authentication_key

case "$expected_sha256" in
  *[!0-9a-f]*|'') printf '%s\n' 'error: SHA256 must be lowercase hexadecimal' >&2; exit 2 ;;
esac
if [ "${#expected_sha256}" -ne 64 ] || [ ! -f "$installer" ] || [ -L "$installer" ]; then
  printf '%s\n' 'error: installer must be a regular file with a 64-hex digest' >&2
  exit 2
fi
if [ ! -f "$install_config" ] || [ -L "$install_config" ]; then
  printf '%s\n' 'error: install configuration must be a reviewed regular file' >&2
  exit 2
fi
if [ ! -f "$auth_token" ] || [ -L "$auth_token" ]; then
  printf '%s\n' 'error: generate the AMD authentication token as the invoking user before installing' >&2
  exit 2
fi
observed_sha256=$(sha256sum "$installer" | awk '{print $1}')
if [ "$observed_sha256" != "$expected_sha256" ]; then
  printf '%s\n' 'error: installer SHA-256 mismatch' >&2
  exit 2
fi
if [ -e "$extract_dir" ]; then
  printf '%s\n' "error: extraction target already exists: $extract_dir" >&2
  exit 2
fi

sudo install -d -m 0755 "$extract_dir"
sudo chown "$(id -u):$(id -g)" "$extract_dir"
if [ ! -x "$installer" ]; then
  chmod u+x "$installer"
fi
"$installer" --keep --noexec --target "$extract_dir"
if [ ! -x "$extract_dir/xsetup" ]; then
  printf '%s\n' 'error: installer did not yield xsetup' >&2
  exit 2
fi

# xsetup derives the privileged account's home from the passwd database rather
# than HOME. Copy the short-lived token for only the elevated install, without
# replacing any pre-existing root token, and remove our copy on every exit.
sudo install -d -m 0700 /root/.Xilinx
if sudo test -e "$root_auth_token"; then
  printf '%s\n' "error: refusing to replace existing root authentication token: $root_auth_token" >&2
  exit 2
fi
sudo install -m 0400 "$auth_token" "$root_auth_token"
cleanup_root_auth_token() {
  sudo rm -f -- "$root_auth_token"
}
trap cleanup_root_auth_token EXIT
trap 'exit 130' HUP INT TERM

xsetup_env=()
if [ -n "$x86_tool_path" ]; then
  xsetup_env+=("PATH=$x86_tool_path")
fi
virtualization=$(systemd-detect-virt 2>/dev/null || true)
if [ "$virtualization" = qemu ]; then
  # AMD's bundled Temurin 17 C1 JIT can fault under QEMU TCG while the batch
  # installer parses network buffers. Disable tiered/C1 compilation while
  # retaining the server compiler; fully interpreted mode makes TLS unusably
  # slow for the multi-gigabyte web-install payload.
  printf '%s\n' 'QEMU detected: running the AMD installer JVM without tiered/C1 compilation'
  xsetup_env+=("_JAVA_OPTIONS=-XX:-TieredCompilation")
  ulimit -c 0
fi

sudo env "${xsetup_env[@]}" "$extract_dir/xsetup" \
  --agree XilinxEULA,3rdPartyEULA \
  --batch Install \
  --config "$install_config"

cleanup_root_auth_token
trap - EXIT HUP INT TERM

# Rosetta executes AMD's x86-64 Java launcher, but that launcher cannot invoke
# the guest's native aarch64 /bin/sh for several Vitis post-install actions.
# Replay the deterministic actions from the native shell and validate their
# products.  The optional Xilinx Information Center telemetry daemon is not
# required for a headless build worker and is deliberately not started.
if [ -n "$x86_tool_path" ]; then
  setup_libtinfo=/opt/amd/.xinstall/Vivado_2023.2/scripts/setupLibTinfo.sh
  vitis_root=/opt/amd/Vitis/2023.2
  lopper_packages=$vitis_root/tps/lnx64/lopper-1.1.0-packages
  lopper_install=$vitis_root/tps/lnx64/lopper-1.1.0
  qemu_installer=$vitis_root/data/emulation/qemu/comp/qemu_scripts/qemu/x86_64-qemu-xilinx-nativesdk-standalone
  qemu_install=$vitis_root/data/emulation/qemu/comp/qemu

  if [ -x "$setup_libtinfo" ]; then
    sudo /bin/sh "$setup_libtinfo" /opt/amd/Vivado/2023.2
  fi
  sudo /usr/bin/touch "$vitis_root/.vitis_embedded"

  if [ ! -x "$lopper_install/env/bin/lopper" ]; then
    sudo env \
      "PATH=$x86_tool_path" \
      LD_LIBRARY_PATH= \
      /bin/bash "$lopper_packages/install.sh" \
      "$vitis_root/tps/lnx64/python-3.8.3" \
      "$vitis_root/lib/lnx64.o/Ubuntu/20" \
      "$lopper_packages/py38/wheels" \
      "$lopper_packages/py38/requirements.txt" \
      "$lopper_install"
  fi

  if [ ! -f "$qemu_install/environment-setup-x86_64-petalinux-linux" ]; then
    sudo env \
      "PATH=$x86_tool_path" \
      SDK_EXTENSIBLE=0 \
      /bin/sh "$qemu_installer" -d "$qemu_install" -y
  fi

  if [ ! -f "$vitis_root/.vitis_embedded" ] || \
     [ ! -x "$lopper_install/env/bin/lopper" ] || \
     [ ! -f "$qemu_install/environment-setup-x86_64-petalinux-linux" ]; then
    printf '%s\n' 'error: Rosetta Vitis post-install repair did not produce all required artifacts' >&2
    exit 2
  fi
fi

if [ ! -x /opt/amd/Vivado/2023.2/bin/vivado ]; then
  printf '%s\n' 'error: expected Vivado executable was not installed' >&2
  exit 2
fi
if [ -n "$x86_tool_path" ]; then
  env "PATH=$x86_tool_path" /opt/neptune-x86-shim/rosetta-vivado-exec \
    /opt/amd/Vivado/2023.2/bin/vivado -version
else
  /opt/amd/Vivado/2023.2/bin/vivado -version
fi | grep -Ei 'vivado v2023\.2([^0-9]|$)'
