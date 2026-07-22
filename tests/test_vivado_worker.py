"""Fail-closed checks for the reproducible Vivado worker definition."""

from pathlib import Path
import subprocess
import unittest


ROOT = Path(__file__).resolve().parents[1]


class VivadoWorkerTests(unittest.TestCase):
    def test_worker_is_pinned_x86_ubuntu_and_headless(self):
        source = (ROOT / "tools" / "vivado" / "lima-vivado-2023.2.yaml").read_text(encoding="utf-8")
        self.assertIn("vmType: qemu", source)
        self.assertIn("arch: x86_64", source)
        self.assertIn("plain: true", source)
        self.assertIn("ubuntu-22.04-server-cloudimg-amd64.img", source)
        self.assertIn("sha256:ec3cdc1bf496078f645ccc8ac823e17609658753477ebc4e5fb730729ac5b434", source)
        self.assertIn("vivado-required=2023.2", source)
        self.assertIn("dbus-x11", source)
        self.assertIn("x11-utils", source)
        self.assertIn("xvfb", source)
        self.assertIn("util-linux", source)

    def test_rosetta_worker_is_explicitly_non_release_and_multiarch(self):
        source = (ROOT / "tools" / "vivado" / "lima-vivado-rosetta-2023.2.yaml").read_text(
            encoding="utf-8"
        )
        self.assertIn("minimumLimaVersion: 2.2.0", source)
        self.assertIn("vmType: vz", source)
        self.assertIn("arch: aarch64", source)
        self.assertIn("plain: false", source)
        self.assertIn("enabled: true", source)
        self.assertIn("binfmt: true", source)
        self.assertIn("libc6:amd64", source)
        self.assertIn("libnuma1:amd64", source)
        self.assertIn("dbus-x11", source)
        self.assertIn("x11-utils", source)
        self.assertIn("xvfb", source)
        self.assertIn("util-linux", source)
        self.assertIn("gcc-x86-64-linux-gnu", source)
        self.assertIn("g++-x86-64-linux-gnu", source)
        self.assertIn("x86-translation=apple-rosetta", source)
        self.assertIn("release-validation=false", source)
        self.assertIn("mounts: []", source)

    def test_installer_requires_explicit_license_and_digest(self):
        source = (ROOT / "tools" / "vivado" / "install-vivado-2023.2.sh").read_text(encoding="utf-8")
        self.assertIn("AMD_EULA_ACCEPTED", source)
        self.assertIn("sha256sum", source)
        self.assertIn("--batch Install", source)
        self.assertIn("vivado v2023\\.2", source)
        self.assertIn("grep -Ei", source)
        self.assertIn("refusing to replace existing root authentication token", source)
        self.assertIn("cleanup_root_auth_token", source)
        self.assertIn("systemd-detect-virt", source)
        self.assertIn('_JAVA_OPTIONS=-XX:-TieredCompilation', source)
        self.assertIn("x86-translation=apple-rosetta", source)
        self.assertIn("release-validation=false", source)
        self.assertIn("/proc/sys/fs/binfmt_misc/rosetta", source)
        self.assertIn("/opt/neptune-x86-shim", source)
        self.assertIn("lscpu-vivado", source)
        self.assertIn("gcc-vivado", source)
        self.assertIn("gxx-vivado", source)
        self.assertIn("rosetta-vivado-exec", source)
        self.assertIn("Rosetta Vitis post-install repair", source)
        self.assertIn("lopper-1.1.0-packages", source)
        self.assertIn('"$lopper_packages/install.sh"', source)
        self.assertIn("x86_64-qemu-xilinx-nativesdk-standalone", source)
        self.assertIn(".vitis_embedded", source)
        self.assertIn("deliberately not started", source)
        self.assertNotIn("curl ", source)
        self.assertNotIn("wget ", source)

    def test_architecture_shim_only_overrides_machine_query(self):
        shim = ROOT / "tools" / "vivado" / "uname-x86_64"
        machine = subprocess.run(
            [shim, "-m"], check=True, capture_output=True, text=True
        ).stdout.strip()
        system = subprocess.run(
            [shim, "-s"], check=True, capture_output=True, text=True
        ).stdout.strip()
        native_system = subprocess.run(
            ["/usr/bin/uname", "-s"], check=True, capture_output=True, text=True
        ).stdout.strip()
        self.assertEqual(machine, "x86_64")
        self.assertEqual(system, native_system)

    def test_rosetta_synthesis_probe_workaround_is_private_and_narrow(self):
        probe = (ROOT / "tools" / "vivado" / "lscpu-vivado").read_text(
            encoding="utf-8"
        )
        launcher = (
            ROOT / "tools" / "vivado" / "rosetta-vivado-exec"
        ).read_text(encoding="utf-8")
        smoke = (
            ROOT / "tools" / "vivado" / "run-rx-synthesis-smoke.sh"
        ).read_text(encoding="utf-8")
        self.assertIn(r"^Socket\(s\):[[:space:]]*-[[:space:]]*$", probe)
        self.assertIn('sub(/-[[:space:]]*$/, "1")', probe)
        self.assertIn('mountpoint -q "$native_lscpu"', probe)
        self.assertNotIn("Architecture:", probe)
        self.assertIn("unshare --mount --propagation private", launcher)
        self.assertIn("/proc/self/ns/mnt", launcher)
        self.assertIn("/proc/1/ns/mnt", launcher)
        self.assertIn("mount --bind /usr/bin/lscpu", launcher)
        self.assertIn('mount --bind "$gcc_filter" /usr/bin/gcc', launcher)
        self.assertIn('mount --bind "$gxx_filter" /usr/bin/g++', launcher)
        gcc_filter = (ROOT / "tools" / "vivado" / "gcc-vivado").read_text(
            encoding="utf-8"
        )
        gxx_filter = (ROOT / "tools" / "vivado" / "gxx-vivado").read_text(
            encoding="utf-8"
        )
        self.assertIn("/usr/bin/x86_64-linux-gnu-gcc", gcc_filter)
        self.assertIn("/usr/bin/x86_64-linux-gnu-g++", gxx_filter)
        self.assertIn("--reuid=", launcher)
        self.assertIn("--regid=", launcher)
        self.assertIn("rosetta-vivado-exec", smoke)

    def test_source_sync_is_clean_content_addressed_and_non_overwriting(self):
        source = (ROOT / "tools" / "vivado" / "vm.sh").read_text(encoding="utf-8")
        self.assertIn("status --porcelain=v1 --untracked-files=all", source)
        self.assertIn("git -C \"$ROOT\" bundle create", source)
        self.assertIn("bundle_sha256=", source)
        self.assertIn("immutable guest source target already exists", source)
        self.assertIn("--rosetta", source)
        self.assertIn("release_validation=false backend=vz-rosetta", source)
        self.assertIn("NEPTUNE_XSCT_READY", source)
        self.assertIn("Bootgen v2023\\.2", source)
        self.assertIn("/opt/amd/Vivado/2023.2/bin/xvlog", source)
        self.assertIn("/opt/amd/Vivado/2023.2/bin/xelab", source)
        self.assertIn("/opt/amd/Vivado/2023.2/bin/xsim", source)
        self.assertIn(".vitis_embedded", source)
        self.assertIn("lopper-1.1.0/env/bin/lopper", source)
        self.assertIn("environment-setup-x86_64-petalinux-linux", source)
        self.assertIn(
            "vivado=pass bootgen=pass xsim=pass xsct=pass embedded=pass", source
        )
        sync_branch = source.split("  sync)", 1)[1].split("  shell)", 1)[0]
        self.assertNotIn("mount", sync_branch)


if __name__ == "__main__":
    unittest.main()
