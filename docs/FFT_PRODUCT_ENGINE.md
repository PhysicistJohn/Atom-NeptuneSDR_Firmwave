# PL FFT product engine

`neptune_fft_product_engine` is the board-independent FFT product contact for
the custom Neptune data plane. It is deliberately not instantiated in
`neptune_rx_pipeline` yet: doing so before the verified board block design,
clock/reset plan, and complete resource budget exist would turn an isolated
synthesis result into a false board claim.

One instance transforms one complex S16 channel. A coherent two-channel build
uses one instance per channel or an explicitly scheduled shared instance; it
must not interleave RX identities into the single-channel vendor core.

## Frame and metadata contract

The first accepted time-domain beat starts a frame and atomically captures:

- FFT size and output encoding;
- the first sample's 64-bit ingress timestamp;
- configuration, calibration, and FFT-product revisions; and
- the frame discontinuity state.

The accepted frame length is exactly 256, 512, 1024, 2048, or 4096 samples.
The source must assert `s_axis_tlast` on the selected frame's final beat. An
early or missing TLAST does not silently shorten or lengthen the transform: the
controller continues to the configured length, marks the descriptor erroneous,
and increments both the wrapper and vendor-event counters.

Every output beat carries the captured metadata. `m_axis_frame_timestamp`
therefore has the Neptune Edge v1 `FIRST_SAMPLE` convention and is directly
suitable for the base header's `sample_timestamp`. The BFP exponent is emitted
as a positive reconstruction exponent: multiply each signed complex output
component by `2^m_axis_block_exponent` to return to the pre-BFP scale.

The output encoding is one of the existing canonical values:

| Value | Encoding | Payload beat |
| ---: | --- | --- |
| 1 | `COMPLEX_I16` | signed I in bits 15:0 and signed Q in bits 31:16 |
| 2 | `POWER_U32` | exact `I^2 + Q^2` in one unsigned 32-bit beat |

No host-facing schema change is required. `FFT_METADATA` already provides
`fft_size`, `encoding`, `block_exponent`, and `overflow_count`; the base header
already carries the first-sample timestamp and configuration/calibration
revisions. The PL-only product revision remains a sideband until a canonical
wire field is deliberately added; it must not be stuffed into a reserved or
unrelated field.

For this exact 16-bit BFP configuration, Xilinx suppresses
`event_fft_overflow`: block-floating scaling prevents transform overflow. The
largest possible U32 power is
`(-32768)^2 + (-32768)^2 = 2^31`, so the power conversion also cannot overflow.
The wrapper still exposes the per-frame overflow seam and 64-bit counter; both
are deterministically zero for this configuration and may be consumed by the
packetizer without inventing an event. Framing and halt events have independent
counters and sticky bits.

## Flow control and observability

The data and config contacts use AXI valid/ready semantics. A one-beat elastic
input register sustains one accepted sample per clock within a frame. There is
one explicit boundary bubble so a new runtime NFFT command always precedes its
first sample. A four-entry descriptor FIFO keeps output frames associated with
their first-sample state while the streaming core overlaps input and output.

Downstream backpressure is propagated to the Xilinx core. Payload, TLAST,
timestamp, revisions, exponent, and error state remain stable until transfer.
There is no overwrite-on-full path. The following modulo-2^64 counters make
stall and fault behavior observable:

- accepted input samples, emitted bins, and completed frames;
- rejected configurations and frame-protocol errors;
- input and output backpressure cycles; and
- each Xilinx event class: frame start, early TLAST, missing TLAST, status
  halt, input halt, and output halt.

`event_pulse[6:0]` uses that same order from least to most significant, with bit
3 reserved for arithmetic overflow. `event_sticky` retains every observed
class until `clear_diagnostics`.

## Pinned vendor core

`tools/vivado/neptune-fft-ip-smoke.tcl` creates exactly
`xilinx.com:ip:xfft:9.1` (core revision supplied by Vivado 2023.2) for
`xc7z020clg400-1` with:

- one channel, 4096-point maximum, and runtime NFFT selection;
- pipelined streaming I/O and non-real-time AXI throttling;
- signed fixed-point 16-bit input/output and 16-bit phase factors;
- block-floating-point scaling with convergent rounding;
- natural-order output; and
- BRAM data, phase-factor, and reorder memories.

The batch runner serializes IP synthesis to fit the reproducible worker, emits
the generated XCI, synthesized checkpoint, property snapshot, IP status,
utilization/timing/check-timing reports, and hashes every source and result.
Run it in the provisioned worker with:

```sh
export VIVADO_BIN=/opt/amd/Vivado/2023.2/bin/vivado
tools/vivado/run-fft-ip-smoke.sh
```

The flow is out-of-context synthesis only. It does not place, route, generate a
bitstream, prove board clocks, or prove concurrent fit with the RX pipeline.

## Verified synthesis result

The tracked runner completed on 2026-07-22 with Vivado 2023.2, Xilinx FFT
v9.1 (generated core revision 10), part `xc7z020clg400-1`, and a 100 MHz
`aclk`. The post-synthesis estimate met the clock with WNS +1.553 ns, TNS
0.000 ns, and no failing endpoints. `check_timing` found no unclocked cells,
unconstrained internal endpoints, multiple clocks, or combinational loops.
Top-level ports intentionally have no input/output delays in this isolated OOC
contact; those delays belong to the eventual board integration constraints.

| Scope | Total LUTs | Logic LUTs | LUTRAMs | SRLs | FFs | RAMB18 | DSPs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Wrapper + generated FFT | 5,468 | 4,149 | 31 | 1,288 | 9,982 | 27 | 21 |
| Generated FFT | 4,772 | 3,453 | 31 | 1,288 | 8,156 | 27 | 19 |
| Neptune wrapper | 696 | 696 | 0 | 0 | 1,826 | 0 | 2 |

This is synthesized, unplaced timing and utilization evidence, not a
post-route or full-board result. The runner emitted and verified non-empty XCI,
DCP, IP-status, property, utilization, timing, timing-check, journal, log, and
source/result SHA-256 manifests.

## Portable verification boundary

`neptune_xfft_4096_stub.sv` is a transaction model used by Icarus when licensed
vendor libraries are absent. It buffers and echoes complete frames while
modeling dynamic NFFT, TLAST events, BFP metadata, status, and arbitrary
backpressure. It intentionally does not compute a DFT. Under synthesis it is a
black box, and the Vivado flow supplies the generated Xilinx implementation.

The self-checking bench exercises every supported FFT size, both product
encodings, first-sample timestamps, all revision sidebands, discontinuities,
invalid configuration rejection, early/missing TLAST, metadata stability while
stalled, and exact input/output/frame counters. Only the real Vivado IP run is
evidence that an FFT implementation was generated and synthesized.

The portable Icarus bench and the focused Python source/runner/distribution
tests passed after the real-IP timing pipeline was added. The transaction model
validates the wrapper contract; it is not numerical FFT verification.

## Integration seam

The eventual board design connects a selected corrected/windowed S16 stream to
the input contact, routes complex or power output into an FFT packetizer, and
samples the final beat's overflow/error accounting into `FFT_METADATA`. The PS
control path must activate FFT size, encoding, window, and product revision at
an exact sample boundary. Integration still requires:

- a revision-matched board top, clock/reset and CDC constraints;
- scheduler/window-buffer wiring, including STFT overlap storage;
- dual-channel arbitration or duplicate-core resource selection;
- packet framing and multi-product bandwidth arbitration; and
- post-route timing plus on-hardware spectral vectors.
