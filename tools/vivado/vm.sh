#!/usr/bin/env bash
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
backend=${NEPTUNE_VIVADO_BACKEND:-qemu}
if [ "${1:-}" = --rosetta ]; then
  backend=rosetta
  shift
fi
case "$backend" in
  qemu)
    INSTANCE=neptune-vivado-2023-2
    CONFIG="$ROOT/tools/vivado/lima-vivado-2023.2.yaml"
    ;;
  rosetta)
    INSTANCE=neptune-vivado-rosetta-2023-2
    CONFIG="$ROOT/tools/vivado/lima-vivado-rosetta-2023.2.yaml"
    ;;
  *)
    printf '%s\n' "error: unknown Vivado worker backend: $backend" >&2
    exit 2
    ;;
esac

usage() {
  printf '%s\n' "usage: $0 [--rosetta] {create|start|status|doctor|sync|shell|stop}"
}

command=${1:-}
case "$command" in
  create)
    if limactl list "$INSTANCE" --format '{{.Name}}' 2>/dev/null | grep -qx "$INSTANCE"; then
      printf '%s\n' "error: Lima instance already exists: $INSTANCE" >&2
      exit 2
    fi
    exec limactl start --name="$INSTANCE" --tty=false --timeout=45m "$CONFIG"
    ;;
  start)
    exec limactl start --tty=false --timeout=45m "$INSTANCE"
    ;;
  status)
    exec limactl list "$INSTANCE" --format '{{.Status}} {{.Arch}} cpus={{.CPUs}} memory={{.Memory}} disk={{.Disk}} ssh_port={{.SSHLocalPort}}'
    ;;
  doctor)
    guest_arch=$(limactl shell "$INSTANCE" uname -m)
    limactl shell "$INSTANCE" test -f /etc/neptune-vivado-worker
    limactl shell "$INSTANCE" grep -Fx 'vivado-required=2023.2' /etc/neptune-vivado-worker
    case "$backend:$guest_arch" in
      qemu:x86_64)
        vivado_path=
        vivado_launcher=
        ;;
      rosetta:aarch64)
        limactl shell "$INSTANCE" grep -Fx 'x86-translation=apple-rosetta' /etc/neptune-vivado-worker
        limactl shell "$INSTANCE" grep -Fx 'release-validation=false' /etc/neptune-vivado-worker
        limactl shell "$INSTANCE" grep -Fx enabled /proc/sys/fs/binfmt_misc/rosetta
        limactl shell "$INSTANCE" grep -Fqx 'interpreter /mnt/lima-rosetta/rosetta' /proc/sys/fs/binfmt_misc/rosetta
        limactl shell "$INSTANCE" test -x /opt/neptune-x86-shim/uname
        limactl shell "$INSTANCE" /opt/neptune-x86-shim/uname -m | grep -Fx x86_64
        limactl shell "$INSTANCE" test -x /opt/neptune-x86-shim/lscpu-vivado
        limactl shell "$INSTANCE" test -x /opt/neptune-x86-shim/gcc-vivado
        limactl shell "$INSTANCE" test -x /opt/neptune-x86-shim/gxx-vivado
        limactl shell "$INSTANCE" test -x /opt/neptune-x86-shim/rosetta-vivado-exec
        limactl shell "$INSTANCE" test -f /opt/neptune-x86-shim/lscpu.real
        if limactl shell "$INSTANCE" mountpoint -q /usr/bin/lscpu; then
          printf '%s\n' 'error: global lscpu path is unexpectedly mounted' >&2
          exit 1
        fi
        vivado_path=/opt/neptune-x86-shim:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        vivado_launcher=/opt/neptune-x86-shim/rosetta-vivado-exec
        limactl shell "$INSTANCE" env "PATH=$vivado_path" "$vivado_launcher" \
          /usr/bin/lscpu | grep -E '^Socket\(s\):[[:space:]]+1$'
        limactl shell "$INSTANCE" env "PATH=$vivado_path" "$vivado_launcher" \
          /usr/bin/gcc -dumpmachine | grep -Fx x86_64-linux-gnu
        if limactl shell "$INSTANCE" mountpoint -q /usr/bin/lscpu || \
           limactl shell "$INSTANCE" mountpoint -q /usr/bin/gcc || \
           limactl shell "$INSTANCE" mountpoint -q /usr/bin/g++; then
          printf '%s\n' 'error: Rosetta compatibility mount escaped its namespace' >&2
          exit 1
        fi
        printf '%s\n' 'VIVADO_VM_NOTICE release_validation=false backend=vz-rosetta'
        ;;
      *)
        printf '%s\n' "error: Vivado worker backend/architecture mismatch: $backend/$guest_arch" >&2
        exit 1
        ;;
    esac
    if limactl shell "$INSTANCE" test -x /opt/amd/Vivado/2023.2/bin/vivado; then
      if [ -n "$vivado_path" ]; then
        limactl shell "$INSTANCE" env "PATH=$vivado_path" "$vivado_launcher" \
          /opt/amd/Vivado/2023.2/bin/vivado -version
      else
        limactl shell "$INSTANCE" /opt/amd/Vivado/2023.2/bin/vivado -version
      fi
    else
      printf '%s\n' 'VIVADO_VM_READY suite=missing expected=/opt/amd/Vivado/2023.2' >&2
      exit 1
    fi
    limactl shell "$INSTANCE" test -x /opt/amd/Vivado/2023.2/bin/bootgen
    limactl shell "$INSTANCE" test -x /opt/amd/Vivado/2023.2/bin/xvlog
    limactl shell "$INSTANCE" test -x /opt/amd/Vivado/2023.2/bin/xelab
    limactl shell "$INSTANCE" test -x /opt/amd/Vivado/2023.2/bin/xsim
    limactl shell "$INSTANCE" test -x /opt/amd/Vitis/2023.2/bin/xsct
    limactl shell "$INSTANCE" test -f /opt/amd/Vitis/2023.2/.vitis_embedded
    limactl shell "$INSTANCE" test -x /opt/amd/Vitis/2023.2/tps/lnx64/lopper-1.1.0/env/bin/lopper
    limactl shell "$INSTANCE" test -f /opt/amd/Vitis/2023.2/data/emulation/qemu/comp/qemu/environment-setup-x86_64-petalinux-linux
    if [ -n "$vivado_path" ]; then
      limactl shell "$INSTANCE" env "PATH=$vivado_path" \
        /opt/amd/Vivado/2023.2/bin/bootgen -help | grep -E 'Bootgen v2023\.2([^0-9]|$)'
      xsct_output=$(limactl shell "$INSTANCE" env "PATH=$vivado_path" \
        /opt/amd/Vitis/2023.2/bin/xsct -eval \
        'puts "NEPTUNE_XSCT_READY patchlevel=[info patchlevel]"; exit')
    else
      limactl shell "$INSTANCE" /opt/amd/Vivado/2023.2/bin/bootgen -help | \
        grep -E 'Bootgen v2023\.2([^0-9]|$)'
      xsct_output=$(limactl shell "$INSTANCE" /opt/amd/Vitis/2023.2/bin/xsct \
        -eval 'puts "NEPTUNE_XSCT_READY patchlevel=[info patchlevel]"; exit')
    fi
    printf '%s\n' "$xsct_output" | grep -E '^NEPTUNE_XSCT_READY patchlevel=[0-9]+\.[0-9]+\.[0-9]+$'
    printf '%s\n' 'VIVADO_VM_READY suite=2023.2 vivado=pass bootgen=pass xsim=pass xsct=pass embedded=pass'
    ;;
  sync)
    if [ -n "$(git -C "$ROOT" status --porcelain=v1 --untracked-files=all)" ]; then
      printf '%s\n' 'error: refusing to sync a dirty source tree; commit the exact build input first' >&2
      exit 2
    fi
    commit=$(git -C "$ROOT" rev-parse --verify HEAD)
    case "$commit" in
      *[!0-9a-f]*|'') printf '%s\n' 'error: invalid source commit identity' >&2; exit 2 ;;
    esac
    if [ "${#commit}" -ne 40 ]; then
      printf '%s\n' 'error: source commit must be a full SHA-1 object ID' >&2
      exit 2
    fi
    temporary=$(mktemp -d)
    bundle="$temporary/firmwave-$commit.bundle"
    cleanup_sync() {
      if [ -f "$bundle" ]; then rm -- "$bundle"; fi
      if [ -d "$temporary" ]; then rmdir "$temporary"; fi
    }
    trap cleanup_sync EXIT HUP INT TERM
    git -C "$ROOT" bundle create "$bundle" HEAD
    bundle_sha=$(shasum -a 256 "$bundle" | awk '{print $1}')
    guest_bundle="/tmp/firmwave-$commit.bundle"
    guest_target="/opt/neptune-build/firmwave-$commit"
    if limactl shell "$INSTANCE" test -e "$guest_target"; then
      printf '%s\n' "error: immutable guest source target already exists: $guest_target" >&2
      exit 2
    fi
    limactl copy --backend=rsync "$bundle" "$INSTANCE:$guest_bundle"
    guest_uid=$(limactl shell "$INSTANCE" id -u)
    guest_gid=$(limactl shell "$INSTANCE" id -g)
    case "$guest_uid:$guest_gid" in
      *[!0-9:]*) printf '%s\n' 'error: invalid guest user identity' >&2; exit 2 ;;
    esac
    limactl shell "$INSTANCE" sudo install -d -o "$guest_uid" -g "$guest_gid" "$guest_target"
    limactl shell "$INSTANCE" git clone --quiet "$guest_bundle" "$guest_target/repository"
    limactl shell "$INSTANCE" git -C "$guest_target/repository" checkout --quiet --detach "$commit"
    observed=$(limactl shell "$INSTANCE" sha256sum "$guest_bundle" | awk '{print $1}')
    if [ "$observed" != "$bundle_sha" ]; then
      printf '%s\n' 'error: guest source-bundle SHA-256 mismatch' >&2
      exit 1
    fi
    limactl shell "$INSTANCE" rm "$guest_bundle"
    printf '%s\n' "VIVADO_VM_SOURCE commit=$commit bundle_sha256=$bundle_sha path=$guest_target/repository"
    ;;
  shell)
    exec limactl shell "$INSTANCE"
    ;;
  stop)
    exec limactl stop "$INSTANCE"
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
