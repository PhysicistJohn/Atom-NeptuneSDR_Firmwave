# Custom-v0 acceptance ledger

This ledger prevents source-level conformance from being mistaken for physical
validation. `source-pass` means deterministic code/simulation tests exist in
this repository. `hardware-required` means the same criterion must still be
measured on the reconciled board and routed bitstream before release.

| Criterion | Source status | Physical release evidence |
|---|---|---|
| Dual RX sample alignment | partial: dual-channel ingress arithmetic is simulated; no board-routed AD9361 interface exists | common-source phase/alignment sweep on RX1/RX2 |
| USB control during saturated Ethernet | independent daemon/data-service paths implemented | latency and disconnect test at sustained jumbo line load |
| Control/data state synchronization | atomic fixed snapshot, CRC/version/endian validation, sample-aligned device state through ingress/resampler/S8BF, exact mid-slot revision split, partial-block rational continuity, restart discontinuity, and malformed/gap fail-closed tests pass | RF/pipeline acknowledgement matched to the first affected DMA completion on hardware |
| Stream ID, sequence, timestamp | NEDP schema, builders, golden vectors and Twin decoder pass | packet capture from the routed PL/DMA/GEM path |
| Observable loss/retune/restart | discontinuity revisions, causes, sticky counters and host tracker pass | induced FIFO/DMA/link/retune fault matrix |
| Native raw bypass | pre-correction contact and bypass assertions present | compare ADC contact to captured S16/S12P bytes |
| S8 and S8BF | nearest-even/saturation, block scale/stats, reconstruction, Q32 first-sample time, aggregate flags/discontinuity, reciprocal drain-safe mode changes, aligned device-state revision split, partial-block DMA framing and flush tests pass | coefficient-accurate Vivado simulation plus EVM, SNR, spectral error and clipping characterization |
| Independent correction bypass | partial: DC/IQ pipeline and standalone dual-channel complex EQ arithmetic/bypasses pass adversarial backpressure tests; EQ is not inserted into the RX top | raw-vs-each-stage loopback comparison |
| Timestamped coefficient update | partial: standalone EQ freezes an uploaded two-channel bank, swaps on the exact accepted block timestamp, tags the first result with the new revision, holds its event under backpressure, and fails closed on skipped/non-boundary targets; PS/register/top-level routing remains | update while streaming and verify first affected sample |
| Concurrent IQ plus FFT/STFT | partial: the runtime-sized Xilinx FFT wrapper passes portable tests and isolated real-IP synthesis at 100 MHz with +1.553 ns WNS; DDC/STFT composition and exact first/half-sample timing are simulated, but compensation FIR, overlap-store implementation, product-aware DMA, top-level fan-out and concurrent IQ operation remain absent | timing-closed concurrent IQ/product capture, numerical spectral vectors, and overlap-memory bandwidth evidence |
| Derived-product packetization | typed FFT/STFT/detector/capture/dual records, strict builders, wire fixtures and sanitizer tests pass; the live service rejects derived profiles because kernel ABI v1.0 has no typed product completion | negotiated PL/kernel/DMA record mapping plus loss/reorder tests for every live product |
| Detector products | standalone threshold, peak-hold, occupied/energy-window, pulse start/end/duration, clipping, and discontinuity engine passes adversarial arbitration, exact revision-boundary, backpressure, and explicit queue-overflow simulations; its default four-bundle instance meets the 61.44 MHz synthesis estimate OOC and a typed PS event builder exists, but source adapters, register routing, PL-to-kernel mapping, and top-level fan-out remain absent | routed simultaneous IQ/FFT plus event capture with induced consumer stall and sequence/loss reconciliation |
| Coherent dual-channel products | source-pass engine computes bounded channel powers and zero-lag complex cross-product with exact Q32 time/revision checks, fail-closed descriptors, held results and loss accounting; it does not implement phase, delay or FFT and is not top-level integrated | common-source routed correlation/cross-spectrum vectors, resource/timing reports, and phase/coherence sweep |
| Triggered DDR pre/post capture | board-independent engine passes wrapped-ring, exact pre/post, software/detector/GPIO/timestamp priority, metadata snapshot, frozen stalled-readout, overflow/rearm, discontinuity, and illegal-config simulations through an explicit memory-command seam; control-only XC7Z020 OOC synthesis passes at 61.44 MHz, but the board AXI HP/DDR bridge remains absent | routed native-rate bridge timing/CDC/DRC plus known software/detector/GPIO/timestamp captures and induced-overflow accounting |
| Minimum dual-channel TX | board-independent host/generated selection, exact future start, signed scale, bounded complex calibration, integer hold seam, aligned burst/continuous flow, stable backpressure, underflow shutdown, persistent inhibit, externally authenticated arm/disarm contacts, and hard-disable simulations pass; standalone 61.44 MHz OOC synthesis estimates +4.060 ns WNS, but the board contact remains unrouted | PS authentication/arm path, waveform DMA/generator, reconstruction interpolation/CDC, revision-matched AD9361 TX interface/constraints, conducted RF safety and spectral tests, implementation timing/CDC/DRC, and inhibit power-cycle proof |
| Reproducible build | generators, locks, VM definition and portable source gate pass | same hashes/reports from a clean Vivado/rootfs build |
| Full identity reporting | fixed identity layouts, profile hashes, PL status UAPI, and control contacts exist | host report containing hardware/FPGA/PS/calibration/protocol IDs |

Additional source gates cover signed removable-SD A/B update admission,
rollback resistance, QSPI prohibition, TX-safe reset state, malformed USB
frames, stale DMA slots, exact 61.44-to-55 MHz sample-time mapping, and Twin
capture/replay compatibility.

The custom profile is releasable only when every `hardware-required` cell has a
versioned artifact tied to the same board serial, source commit, bitstream build
ID, Vivado report set, PS image manifest, and protocol/calibration revisions.
