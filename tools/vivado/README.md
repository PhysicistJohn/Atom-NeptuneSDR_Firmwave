# Vivado 2023.2 batch worker

The physical P210 build is pinned to Vivado ML Standard 2023.2 because the
newer public hardware handoff was produced by that release. AMD supports that
release on x86/x86-64 Windows and Linux, not ARM macOS. The XC7Z020 is covered
by the no-cost Standard edition.

`lima-vivado-2023.2.yaml` creates an Ubuntu 22.04 x86-64 batch worker. On an
Apple Silicon host it is a correctness fallback using QEMU system emulation,
not a performance recommendation. Prefer a native x86-64 self-hosted worker
for implementation and timing closure.

`lima-vivado-rosetta-2023.2.yaml` is an optional Apple-Silicon accelerator. It
runs an ARM64 Ubuntu guest with AMD's x86-64 userspace translated by Rosetta.
It is intentionally marked `release-validation=false`: use it for fast local
synthesis and implementation, then reproduce release artifacts on native
x86-64 or the QEMU worker. The Rosetta worker cannot load x86 kernel or cable
drivers and must not be used as evidence of hardware-programming support.

The VM deliberately does not embed or download proprietary AMD software.
After accepting AMD's terms, place the Linux 2023.2 web installer in a host
tool cache and use the repository installer/doctor to install only Vivado,
Vitis Embedded, Bootgen, and Zynq-7000 device support. Never commit the
installer or installed suite.

The worker identity is recorded in `/etc/neptune-vivado-worker`. A release
build must capture `vivado -version`, IP catalog versions, OS identity, and
SHA-256 hashes for every generated report and artifact.

After committing an exact source state, transfer it without a shared host
mount:

```sh
tools/vivado/vm.sh sync
tools/vivado/vm.sh --rosetta sync
```

`sync` refuses a dirty tree, creates a Git bundle, verifies the bundle digest
inside the guest, checks out the full commit in a new immutable path under
`/opt/neptune-build`, and refuses to overwrite a previous source target.

Create and inspect the two local backends with:

```sh
tools/vivado/vm.sh create
tools/vivado/vm.sh doctor

tools/vivado/vm.sh --rosetta create
tools/vivado/vm.sh --rosetta doctor
```

The installer applies a PATH-scoped `uname` compatibility shim only around
AMD's launchers in the verified Rosetta worker. It never replaces the guest's
real `/usr/bin/uname`, and normal guest processes continue to report
`aarch64`. Because AMD's translated installer cannot launch native ARM shell
post-install actions, the wrapper replays and verifies the deterministic Vitis
Embedded marker, Lopper environment, and embedded-QEMU setup from the native
shell. It does not start the optional Xilinx Information Center telemetry
daemon.

`doctor` validates Vivado, Bootgen, headless XSCT, Lopper, and the Vitis
Embedded setup—not merely the install directory. Run the board-independent RX
synthesis proof inside a provisioned worker with:

```sh
export VIVADO_BIN=/opt/amd/Vivado/2023.2/bin/vivado
tools/vivado/run-rx-synthesis-smoke.sh
```

The smoke pins `xc7z020clg400-1`, checks the 61.44 MHz sample-clock constraint,
and writes a synthesized checkpoint plus utilization and timing reports under
`build/vivado/rx-synthesis-smoke`. It intentionally does not run placement,
routing, or bitstream generation: those require the revision-matched board
top, generated FIR implementation, and verified Neptune XDC.

Vivado 2023.2 also invokes absolute `/usr/bin/lscpu` during synthesis and
expects `Socket(s)` to be numeric. Linux reports `Socket(s): -` for the VZ ARM
guest, which makes Vivado terminate with a bare `stoi` exception even for a
one-register design. The Rosetta smoke launcher therefore creates a private
mount namespace, changes only that one field to `1`, drops back to the calling
user, and launches Vivado. The global `lscpu` path is never replaced or
mounted, and `doctor` verifies that the compatibility mount cannot escape its
namespace.

XSim elaboration also invokes absolute `/usr/bin/gcc -m64`. The ARM compiler
correctly rejects that host flag, so the same private namespace maps only
XSim's absolute `gcc`/`g++` contacts to Ubuntu's x86-64 cross compilers. The
resulting simulator objects are x86-64 and execute through Rosetta; the guest's
global native compilers remain unchanged.

Run the deterministic XSim proof inside either provisioned worker with:

```sh
tools/vivado/run-xsim-smoke.sh
```

The runner pins the simulator version, hashes its exact source inputs, then
compiles, elaborates, and executes the signed-S8 quantizer testbench. It
requires the exact PASS marker and writes SHA-256 provenance for the inputs,
version, compile, elaboration, and simulation logs under
`build/vivado/xsim-smoke`. It refuses a non-empty output directory so evidence
from separate source states cannot be mixed.

Generate the runtime-configurable 256--4096-point FFT v9.1 core and synthesize
its board-independent product wrapper with:

```sh
export VIVADO_BIN=/opt/amd/Vivado/2023.2/bin/vivado
tools/vivado/run-fft-ip-smoke.sh
```

This flow pins the XC7Z020 part, IP VLNV and configuration, uses serialized IP
synthesis to stay inside the worker memory budget, and hashes the generated
XCI, checkpoint, property snapshot, and reports. It remains an out-of-context
synthesis proof, not placement, routing, a board bitstream, or a claim that a
second channel fits concurrently.
