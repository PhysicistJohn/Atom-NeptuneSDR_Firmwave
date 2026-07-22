# Neptune Edge project charter and status

This is the living, high-level source of truth for the Neptune custom-firmware
project. It records why the project exists, the rules that guide it, what has
actually been demonstrated, what remains, and what evidence is required before
a claim can move to the next level.

The detailed contracts remain authoritative in
[`NEPTUNE_EDGE_ARCHITECTURE.md`](NEPTUNE_EDGE_ARCHITECTURE.md),
[`ACCEPTANCE.md`](ACCEPTANCE.md), and
[`HARDWARE_EVIDENCE.md`](HARDWARE_EVIDENCE.md). This document summarizes those
contracts; it does not weaken them.

## Status language

The word **done** is incomplete unless it names the evidence level. Use these
terms consistently in issues, commits, reviews, and release notes:

| Level | Meaning |
|---|---|
| **Source-verified** | The implementation, bounded interfaces, deterministic tests, and documentation are present in source. Portable simulation or host tests pass. |
| **Tool-validated** | The exact source and tool inputs produced the required compiler, XSim, synthesis, timing, utilization, CDC, or DRC evidence. Out-of-context evidence must be labelled `OOC`. |
| **Board-integrated** | The capability is connected in the revision-matched board top, constraints, clocks, resets, PS design, DMA path, and software image. Full implementation closes its declared gates. |
| **Hardware-validated** | A named image was measured on an identified physical board. The result includes board identity, source/image hashes, configuration, procedure, raw results, and pass criteria. |
| **Blocked** | The next claim cannot advance until a named prerequisite is supplied or completed. A blocker is never converted into an assumed fact or waived without evidence. |
| **Not started** | No implementation that satisfies the declared contract exists yet. |

A lower level never implies a higher one. In particular, portable simulation,
OOC synthesis, and a digital-twin pass are not physical-board evidence.

## Current release truth

> The repository is a source-verified portable implementation scaffold. It is
> not a bootable or flashable physical-board release.

- The checked-in physical candidate remains `flashable: false` because the
  available hardware handoffs conflict.
- 61.44 MSPS is the selected native ingress target. Exact 55 MSPS
  single-channel S8/S8BF over jumbo Gigabit Ethernet is a calculated and
  source-verified target, not measured board throughput.
- The existing Vivado results are isolated or RX-scaffold OOC synthesis. There
  is no placed/routed board top, bitstream, or physical timing result.
- The custom-v0 TX source path defaults inhibited and is intentionally excluded
  from the planned first physical RX top.
- The Twin proves contract compatibility and deterministic behavior; it does
  not prove RF, electrical, DMA, USB, or recovery behavior on hardware.

## Mission and intended end state

Neptune Edge turns the AD9361 plus Zynq-7020 platform into a programmable RF
sensor and edge-DSP node rather than another userspace `libiio` sample pump.
The intended steady-state path is:

```text
RF -> coherent digitization -> explicit cleanup/calibration/EQ
   -> normalization and compact quantization -> selectable products
   -> timestamped, self-describing DMA records -> UDP over Gigabit Ethernet

USB -> configuration, state, health, logs, updates, diagnostics, and recovery
```

The programmable logic is intended to remain at the selected AD9361 ingress
operating point. The current targets are 61.44 MSPS onboard and an exact
55 MSPS continuous one-channel S8/S8BF Ethernet product. Native-rate raw and
dual-channel products belong in triggered DDR capture or a deliberately lower
rate product path when they do not fit Gigabit Ethernet.

The central design rule is:

> Move computation to the point where device state and full-rate samples are
> both available, then transport the most useful representation without
> destroying measurement context.

## Project boundary

Firmwave owns the on-device PL/PS implementation, boot/update inputs, device
protocols, host conformance tools, and hardware evidence. The sibling Twin owns
the behavioral/QEMU models, replay environment, and end-to-end orchestration.
They exchange versioned artifacts and test vectors, not implementation imports.

The digital-twin implementation, end-user GUI, GNU Radio compatibility as the
primary architecture, large neural-network inference, faster-Ethernet hardware
modifications, and production certification are outside custom-v0. They may be
separate consumers or later projects, but they do not redefine this firmware's
release gates.

## Project ethos

1. **Measurement integrity outranks cosmetic cleanup.** Every correction,
   scale, quantizer, invalid interval, and discontinuity is explicit. Raw data
   remains available for comparison.
2. **The FPGA owns the high-rate data plane.** Linux configures and supervises;
   it does not sit in the full-rate sample loop.
3. **Control and data planes remain independent.** USB control must remain
   usable when Ethernet is unavailable or saturated. Ethernet loss must not
   corrupt control state.
4. **Stream first; use DDR intentionally.** AXI-Stream and bounded FIFOs are the
   normal path. DDR is for DMA ownership transfer, circular capture, deliberate
   buffering, and burst retrieval—not mandatory round trips between DSP blocks.
5. **Metadata is part of the signal.** Sample time, RF state, gain, temperature,
   configuration, calibration, quantization scale, clipping, retunes, and loss
   must be associated with the samples they affect.
6. **Raw bypass is permanent.** Cleanup, calibration, equalization,
   normalization, and compact transport remain independently testable against
   an unmodified native contact.
7. **Contracts are deterministic and versioned.** FPGA, PS software, host
   tools, replay, and the Twin share generated, hash-locked wire and register
   definitions. No consumer guesses packet shape or activation time.
8. **Failure is observable and fail-closed.** No silent sample deletion or
   gap-filling interpolation is used to conceal loss. The declared filtered
   1375/1536 rate conversion is a versioned transformation. No late activation,
   stale DMA reuse, malformed coefficient acceptance, or hidden recovery is
   accepted. Counters remain sticky until explicitly reset.
9. **Safety is architectural.** TX starts disabled, retains a persistent
   inhibit, and requires explicit authenticated enablement. Recovery is proven
   before destructive maintenance is allowed.
10. **Evidence earns status.** Unknown board facts stay unknown. A simulated
    assertion never substitutes for a routed implementation report or bench
    measurement.
11. **The physical device and Twin meet at contracts.** The Twin is a peer
    implementation and test oracle, not a source dependency and not evidence
    that electrical hardware works.
12. **Upstream reusable work.** General fixes and portable components should be
    isolated from Neptune-specific integration and tracked for focused upstream
    issues or pull requests.

## Current audited baseline

Status date: **2026-07-22**

| Item | Audited identity or result |
|---|---|
| Firmwave implementation baseline | `fbfc9013ec9b58cc54d015bedc93b8974971120d` on `hardware/custom-v0` |
| Exact immutable RX synthesis input | `bf609ac958002c64b129a14dd022a567ebb5041b` |
| Twin integration baseline | `8bf34b547aacf8298423958213eaa01560f51383`, pinning the Firmwave baseline above |
| Portable/source gate | `NEPTUNE_FIRMWAVE_SOURCE_GATE PASS` after 137 Python tests plus HDL, kernel, control, data-service, sanitizer, protocol, fixture, and host gates |
| Twin gates | 44/44 edge-profile, 119/119 reference, 24/24 Firmwave, and all available co-simulation checks passed; live/configured-QEMU cases remained explicit skips |
| RX OOC synthesis | Local non-release validation: Vivado 2023.2, `xc7z020clg400-1`, 61.44 MHz constraint, +0.394 ns WNS, zero failing endpoints, 10,656 LUTs, 6,697 FFs, 8 RAMB36, and 38 DSPs; report manifest verified but not archived as durable release evidence |
| Packaging | Local validation: wheel and source distribution built from a clean baseline and passed the distribution inventory verifier; artifacts are not archived release evidence |

The RX result is **OOC accelerator evidence**, not a routed board result. Two
fractional-resampler FIR contacts remain black boxes in that run. The Rosetta
worker is explicitly non-release acceleration; release parity and full board
implementation remain required.

## Capability ledger

| Workstream | Source | Tool | Board | Physical | What remains before the next claim |
|---|---|---|---|---|---|
| Protocol, register map, generated bindings, and Twin lock | Source-verified | Host compilers/generators verified | Not integrated | Not validated | Bind the same hashes into a real bitstream, PS image, and device identity response. |
| Dual-RX ingress, 64-bit sample time, alignment contact, and raw bypass | Source-verified | Vivado RX OOC pass | Not integrated | Not validated | Revision-matched AD9361 interface/top, clocks, constraints, interface-error logic, and common-source bench proof. |
| DC, IQ-imbalance, and channel correction pipeline | Source-verified | Included in RX OOC pass | Not integrated | Not validated | Route real state/coefficient control and measure loopback improvement versus raw. |
| Complex frequency-response equalizer | Source-verified standalone | OOC runner/source contract exists; local smoke evidence is not an archived release artifact | Not integrated into RX top | Not validated | Compose it in the streaming top, close the DSP/timing budget, load real coefficients, and characterize residual response. |
| Exact 61.44-to-55 MSPS timebase and rational resampler contract | Source-verified | Wrapper/timebase included in RX OOC; FIR contacts are black boxes | Not integrated | Not validated | Generate and lock the real Xilinx FIR implementation, verify numerical response, then close implementation timing. |
| S16/S12P/S8/S8BF formatting, statistics, scale metadata, and mode boundaries | Source-verified | S8BF/quantizer included in RX OOC; XSim passed `tb_neptune_quantize_s8` only | Not integrated | Not validated | Validate the routed pipeline, EVM/SNR/spectral degradation, clipping policy, and sustained 55 MSPS wire behavior. |
| IQ framing, logical partial blocks, fixed-capacity DMA transfer, kernel ABI, and UDP service | Source-verified for IQ-only ABI v1 | C, sanitizer, fixture, host, portable HDL, and generic-source compile gates pass | Not integrated into the target kernel, DMA, or GEM | Not validated | Build against the exact ARM kernel/config, connect real AXI DMA/completions and GEM, load/probe the module, then prove IRQ/mmap/loss/ordering/zero-copy and line-rate behavior. |
| USB NECP control, atomic state publication, health, and control/data synchronization | Source-verified for parser, mock, state, and transport seams; physical mutations remain fail-closed | Native C and hostile-input tests pass | No configfs gadget or live AD9361/PL apply-and-ack path | Not validated | Compose FunctionFS plus recovery CDC, implement atomic hardware acknowledgement, and test live endpoints under saturated Ethernet. |
| DDC | Source-verified standalone | Portable HDL simulation | Not integrated | Not validated | Add the compensation FIR, register/source adapters, resource/timing proof, and live product routing. |
| FFT and STFT | Source-verified standalone control/composition | Xilinx FFT IP OOC pass at 100 MHz; the portable transaction stub does not calculate a numerical DFT; STFT composition tests pass | Not integrated | Not validated | Implement the physical overlap store, numerical spectral vectors, source/window adapters, product arbitration, DMA transport, and concurrent-IQ proof. |
| Threshold, peak, occupied-energy, pulse, and clipping detectors | Source-verified standalone | Detector OOC pass at 61.44 MHz | Not integrated | Not validated | Add source/register adapters and loss-accounted event routing into the live packet path. |
| Coherent dual-channel products | Source-verified zero-lag power/correlation core | Portable HDL simulation | Not integrated | Not validated | Add adapters and FFT/cross-spectrum, phase, amplitude, and delay products, then perform coherence sweeps. |
| Triggered pre/post capture controller | Source-verified standalone | Controller OOC pass at 61.44 MHz | No AXI HP/DDR bridge | Not validated | Implement DDR addressing/arbitration, CDC, burst DMA, control commands, download, and induced-overflow tests. |
| Minimum safe TX controller | Source-verified standalone | TX OOC pass at 61.44 MHz | Intentionally absent from first board top | Not validated | Add authenticated PS arm path, waveform DMA/generation, interpolation/CDC, AD9361 contact, conducted RF tests, and inhibit power-cycle proof. |
| Calibration storage and signed update admission | Source-verified validators/store; the live control command remains unsupported | Host tests pass | Not integrated into boot/runtime | Not validated | Connect serial/temperature/RF state and store-to-PL activation, then implement the removable-SD A/B writer, watchdog, rollback, and recovery image. |
| Telemetry and fault observability | Source-verified schemas, counters, state snapshots, and fail-closed contacts | Portable fault and hostile-input tests pass | Sensors, PLL, DMA, GEM, USB, and thermal sources are not fully wired | Not validated | Route all live fault sources, induce each class, reconcile counters/events, and complete thermal and overnight tests. |
| Reproducible physical boot image | Fail-closed build scaffold only | Structural validation passes | Blocked | Not validated | Obtain one coherent hardware handoff, lock every tool/source, and build FSBL, bitstream, U-Boot, kernel, DTB, and rootfs. |
| Sustained RF, DMA, Ethernet, USB, thermal, recovery, and overnight behavior | Test contracts documented | Not applicable | Not integrated | Not started | Requires the routed image, identified hardware, calibrated RF setup, traffic host, and captured benchmark artifacts. |

## What is complete at source level

- Canonical Edge data/control protocols, PL register map, golden vectors,
  generated C/Python/SystemVerilog bindings, and a hash-locked Twin seam.
- Portable dual-channel receive, timestamp, correction, quantization, metadata,
  packet framing, DMA boundary, and discontinuity semantics.
- Kernel/control/data-service contracts with strict parsing, atomic state
  publication, actual-versus-capacity packet handling, and sanitizer coverage.
- Standalone DDC, FFT/STFT controller, detector, coherent-product, triggered-
  capture, equalizer, and safe-TX building blocks with adversarial tests.
- A reproducible Vivado/XSim worker flow, immutable synthesis manifests,
  package inventory checks, calibration/update validation, and a fail-closed
  board-build scaffold.
- Architecture, acceptance, hardware-evidence, recovery, calibration, and
  reusable-upstream records sufficient to explain current boundaries.

## What is explicitly not complete

- No revision-matched, board-routed AD9361/DDR/GEM/USB/SD top level exists.
- No flashable bitstream, FSBL, U-Boot, kernel, DTB, root filesystem, or signed
  physical release bundle has been produced.
- The available XSA, HDF, and public DTB conflict on DDR, RF interface/channel
  mode, GPIO capacity, and identity; they must not be mixed into a guessed top.
- The rational-resampler FIR black boxes have not been replaced with locked,
  coefficient-accurate generated IP in a full implementation.
- The current IQ-only kernel completion ABI cannot carry live typed derived
  products. Product-aware PL/DMA/kernel arbitration remains to be designed.
- DDR capture has a tested controller but no board memory bridge. USB has a
  tested service/transport contract but no validated gadget composition.
- No physical RF calibration, dual-channel coherence, throughput, USB-under-
  load, thermal, power-cycle, watchdog, rollback, recovery, or soak result
  exists yet.
- TX has not been routed to physical pins and must remain disabled.
- Native x86-64 release-worker parity, full implementation timing, CDC, DRC,
  and bitstream generation remain outstanding.

## Release blockers and prerequisites

Blocker IDs are stable so issues and handoffs can refer to the same external
inputs or unfinished integration prerequisites without rewriting the problem
statement.

| ID | Blocking input | Safe behavior while absent |
|---|---|---|
| B-001 | Identified board serial/revision, clear markings/photos, matching schematic/BOM, factory-media preservation, and recovery procedure | Do not flash or change QSPI. Keep the physical profile non-release. |
| B-002 | Matching top-level HDL or BD Tcl, XDC, DTS, boot sources, and exact ADI HDL/IP revision | Do not invent pin, clock, reset, RF-interface, or GPIO mappings. |
| B-003 | Reconciliation of DDR width/size, CMOS-vs-LVDS, 1R1T-vs-2R2T, GPIO/EMIO, USB, QSPI, and board identity conflicts | Keep the hardware-evidence gate incompatible and `flashable: false`. |
| B-004 | Actual rational FIR IP plus board DMA/DDR/GEM/USB integration | Retain black-box/bounded contacts and make no throughput or filtered-response claim. |
| B-005 | Locked target FSBL/U-Boot/kernel/config/DTB/rootfs and service integration | Permit only source/structural checks; do not claim a boot image or live driver. |
| B-006 | Full release-worker implementation, post-route timing, CDC, DRC, utilization, and bitstream manifests | Label every existing Vivado result OOC and non-release where applicable. |
| B-007 | Identified hardware and bench evidence for RF, calibration, coherence, transport, faults, safety, recovery, and soak | Keep every physical acceptance cell unvalidated and TX disabled. |

## Current critical path

1. **Reconcile one physical board.** Record serial/revision and obtain matching
   schematics/BOM, top-level HDL or BD Tcl, XDC, DTS, boot sources, and exact
   ADI HDL/IP revision. Resolve every conflict in the hardware manifest.
2. **Build the minimum board top.** Route clocks/resets, AD9361 dual RX, raw
   timestamped S16 contact, AXI-Lite control, DMA, GEM, USB recovery/control,
   DDR, SD boot, health, and hard TX disable. Keep derived engines optional.
3. **Close the minimum raw top.** Generate and lock only the AMD/ADI interface,
   clocking, control, and DMA IP needed for deterministic raw RX. Run full
   implementation timing, CDC, DRC, and resource review on the release worker;
   do not make raw bring-up depend on the compact-product resampler.
4. **Build the PS image.** Produce locked FSBL, U-Boot, target kernel/module,
   reconciled DTB, minimal rootfs, services, A/B update metadata, and recovery
   media. Bind every artifact to one signed manifest.
5. **Prove the raw path first.** On the identified board, tune through USB and
   receive deterministic raw IQ with sequence/time/loss reporting. Measure DMA,
   Ethernet, CPU load, and USB latency before enabling more DSP.
6. **Integrate compact and derived products incrementally.** Generate, lock,
   and numerically validate the two rational FIR stages for exact 55 MSPS;
   characterize S8/S8BF, then correction/EQ, DDC, FFT/STFT, detectors,
   correlation, and DDR capture. Each stage retains raw/bypass comparison and
   explicit metadata.
7. **Harden and release.** Complete RF/coherence characterization, safety,
   thermal, watchdog, rollback/recovery, power-cycle, and overnight soak gates.

## Definitions of done

A **source-complete feature** has a stable contract, implementation, generated
artifacts, and focused tests for reset, backpressure, boundaries, bypass,
overflow, malformed input, and failure semantics where applicable. Its focused
documentation and this ledger are current. A standalone block remains labelled
standalone.

A **board-integrated feature** is wired through one revision-matched PL/PS top,
generated IP, constraints, target kernel/device tree, and runtime service. It
has no unintended black boxes or unconstrained paths, passes full
implementation timing/CDC/DRC, and has a content-addressed artifact manifest.

A **physical release** exists only when all acceptance rows have versioned
evidence tied to the same:

- board serial and hardware revision;
- Firmwave commit/tree and protocol/profile hashes;
- complete Vivado input manifest, bitstream build ID, and report set;
- FSBL, U-Boot, kernel, DTB, rootfs, service, and calibration hashes;
- signed update/recovery manifest and rollback index;
- RF/control/transport test configuration and raw result artifacts.

It must pass full implementation timing, CDC and DRC; boot and recover without
QSPI modification; keep TX disabled unless explicitly authorized; keep USB
control responsive under saturated Ethernet; and report every induced
discontinuity. Until then, the correct label is **custom-v0 development**, not
physical firmware release.

## Maintenance rules

- The status text applies to the commit containing this file. Audited
  implementation/report commits are named separately; do not use a
  self-referential placeholder for `HEAD`.
- Update this ledger in the same change that moves a capability between status
  levels. Link the exact test, report, manifest, or bench artifact that earned
  the change.
- Downgrade a status immediately when a regression invalidates its evidence.
- Never replace a remaining-work statement with “done” after only adding code.
  Advance one evidence column at a time.
- Record blockers with the exact missing input and the safe behavior while it
  remains absent.
- Keep detailed requirements in their focused documents and link them here;
  do not create a second incompatible protocol or acceptance definition.
- Preserve failures and negative results. Supersede them with new evidence;
  do not erase the history that explains a design decision.
- Tool evidence records the tool/version, part, clocks, scope, black boxes,
  input manifest, report hashes, and result. `/tmp` and VM-local paths are not
  durable evidence by themselves; archive the manifest and required reports.
- A schema or architecture change refreshes generators, golden vectors, the
  Edge profile, and the Twin lock before its status advances.
- Keep credentials, AMD tokens/installers, licensed generated IP, private board
  material, and destructive tooling out of commits and public issues.
- Review [`UPSTREAM_CANDIDATES.md`](UPSTREAM_CANDIDATES.md) before closing a
  work item so reusable fixes can be filed separately from Neptune integration.
