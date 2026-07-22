# Neptune Edge programmable-logic data plane

This directory is the source-owned RTL for the `hardware/custom-v0` profile.
It is deliberately independent of the legacy NSFT/QEMU compatibility service.

The receive clock domain has one non-negotiable rule: `sample_tick` represents
an AD9361 complex-sample period and cannot be backpressured. Every stage that
crosses into an AXI-stream or DMA domain therefore reports overflow rather
than silently stalling, overwriting, interpolating, or renumbering samples.

The first physical proof path is:

```text
ADI axi_ad9361 / util_cpack2 contact
  -> neptune_rx_ingress (64-bit sample counter and raw tap)
  -> correction stages (all independently bypassable)
  -> two-stage filtered resampler (125/128 then 11/12; 61.44 -> 60 -> 55 MSPS)
  -> quantizer / block statistics
  -> protocol packet buffer
  -> ADI AXI-DMAC -> dedicated DDR ring -> PS GEM0
```

The raw tap is always before correction and rate conversion. Full-rate raw
samples are exposed at the contact for the future DDR trigger bridge even when
continuous Ethernet uses the 55 MSPS output. The factors are split because the
target FIR IP only supports rate-change factors through 1024. The resampler is
never replaced by periodic sample deletion; its coefficient images are
generated and audited as build artifacts.

`neptune_trigger_capture_engine` implements the board-independent circular
address, exact pre/trigger/post, trigger-priority, metadata snapshot, freeze,
and ordered readout state machine. Its ready/valid write-command and tagged
read-response contacts deliberately stop at the memory-bridge boundary: the
matched AXI HP/DDR writer, CDC, address map, and burst policy remain unavailable
board integration work. Loss, discontinuity, skipped timestamp targets, and
memory response mismatches fail the capture closed. See
`docs/PL_TRIGGER_CAPTURE.md` for the complete seam contract and resource risks.
The reproducible control-only Vivado contact is
`scripts/synth_trigger_capture_ooc.tcl`; its result must not be confused with
implementation of the absent DDR bridge.

The custom-v0 S8BF reset policy is peak-scaled, round-to-nearest-even, with one
headroom bit (target absolute code 63). Peak and RMS strategies and zero through
six headroom bits are selectable per configuration revision. RMS means
`sqrt(sum(I^2 + Q^2) / complex_sample_count)`; it may intentionally clip
outlying scalar I/Q components, and the exact saturated-component count is
reported. Peak is `max(abs(I), abs(Q))`. Both statistics describe the
pre-quantization ADC-code domain: RMS and peak packet fields are unsigned
Q16.16, with RMS rounded down after the exact mean-square calculation and peak
represented exactly. The native 16-bit peak and 64-bit sum-of-squares remain
available as PL diagnostics.

The metadata exponent is the negative of the applied power-of-two shift, so
reconstruction is exactly `quantized_code * 2^exponent` in ADC-code units. The
reported scale ratio is the forward quantizer scale `2^-exponent`. An
attack/release value of zero applies each block's candidate exponent
immediately. A nonzero value permits one exponent-bit move after that many
consecutive blocks request the same direction; attack moves toward less gain
and release toward more gain. A configuration revision or normalization-policy
change resets that history, so state never leaks ambiguously across revisions.

RMS normalization uses a shared resource-light arithmetic engine: a 96-cycle
restoring division, a 32-cycle integer square root, a 31-cycle registered power
search, and one cycle each for smoothing and descriptor commit. The other
ping-pong bank remains writable during those 161 arithmetic cycles, so the
default 4096-sample block has no arithmetic throughput bubble. The sample
arrays are explicit synchronous block-RAM candidates. Their read output and
the quantized output are separate elastic register stages; this adds two
cycles after a block is selected while retaining one payload beat per clock
and holding all payload/metadata fields stable under backpressure.

Thirty-one clipping counters per bank cover every supported applied power from
-15 through +15; this avoids a second BRAM scan and makes final clipping
metadata available on the first output beat. Blocks shorter than 161 samples
can exert upstream backpressure when both banks are occupied; the
non-backpressurable raw tap is independent and remains unaffected.

Fixed/S8BF selection in `neptune_rx_pipeline` is latched at a completed
resampler transfer: a stalled beat cannot be rerouted by a mode request. An
S8BF-to-fixed transition also closes any partial S8BF block before later
samples can be accumulated. Each completed block retains the first sample's
integer and Q32 fractional source time and ORs the discontinuity state of every
sample in that block. Device-state revision and state flags travel with each
sample through ingress, correction, and both resampler stages. S8BF closes
before a device-state revision change and ORs state flags over the exact block.
The product adapter has distinct fixed and S8BF state sidebands; it never reads
a shared live state value when a delayed normalized block drains. Those
descriptor fields remain stable under output
backpressure and across revision-driven or partial-block closes. The portable
pipeline bench uses an explicitly test-only transaction model for the vendor
FIR contact; it checks the exact 1375/1536 rate, ordering, ready/valid behavior,
and metadata continuity, not the coefficient-level frequency response of
generated Xilinx FIR IP.

## RX product and DMA-slot boundary

`neptune_rx_product_adapter` snapshots the fixed format when a fixed beat is
present, including the first cycle of an atomic fixed-to-S8BF selection change.
Delayed S8BF output has deterministic drain priority; the retained fixed beat
then drains under its old format. Each source supplies its own aligned device
revision and state flags, so neither branch can be relabeled by later control
state.

`neptune_rx_dma_endpoint` treats `samples_per_slot` as the configured maximum.
A normal format, configuration, calibration, or device-revision boundary in a
partially filled fixed-width slot closes the old logical block without
accepting the boundary beat; that beat starts the next block when storage is
available. S8BF remains self-framed and must reach its declared block end.
Headers always carry the actual nonzero sample count and exact packed payload
bytes. The physical AXI frame continues through the 32-bit-aligned configured
capacity using zero padding and `TKEEP=4'b1111`, matching fixed-length DMA
descriptors without inventing samples or exposing padding as payload. The
endpoint and composed benches cover both mode directions, a delayed partial
S8BF block, a mid-slot revision split under DMA backpressure, exact indices and
timestamps, zero padding, and final `TLAST` placement.

`neptune_complex_equalizer` is the standalone frequency-response correction
data path. It accepts both complex RX channels on one valid/ready beat, keeps
the channel bypasses independent, and implements a direct-form complex FIR so
an atomic coefficient change applies one complete bank to the boundary sample
and its retained history. An accepted discontinuity instead starts a coherent
new FIR epoch for both channels: the boundary sample is evaluated against zero
history, then becomes the first retained sample for subsequent outputs. Thus a
retune, overflow, or restart cannot mix pre-gap signal content into either
channel. Coefficients are signed 18-bit values with 16 fractional bits by
default. Every
inactive-bank write is rejected unless each scalar component is at most 1.0
in magnitude and the channel's `sum(abs(real) + abs(imag))` remains at most
2.0. Both bounds are parameters, are inclusive, and provide a conservative
worst-case gain envelope rather than a frequency-response proof.

One shared bank selector swaps both channels at an exact accepted block
timestamp; a skipped/non-boundary target fails closed, and the all-ones target
means the next accepted boundary. Uploads are frozen while a swap is pending.
The boundary beat carries the new equalizer revision, while all input timing,
configuration, calibration, channel, flag, and discontinuity sidebands are
preserved through the three-stage elastic pipeline. Output uses nearest-even
rounding and signed saturation with per-component flags, sticky state, emitted
sample count, and saturated-component count. The portable adversarial bench
checks complex arithmetic, independent bypass, two bank swaps, rejected gain
and timing operations, explicit pre-gap history rejection at a discontinuity,
held event/output contacts, and arbitrary backpressure.
This block is not yet inserted into `neptune_rx_pipeline`; that integration and
post-route timing remain explicit release work.

The default eight-tap block has a pinned out-of-context check for
XC7Z020CLG400-1 at 61.44 MHz:

```sh
vivado -mode batch -source hdl/scripts/synth_complex_equalizer_ooc.tcl \
  -tclargs "$PWD" build/vivado/complex-equalizer-ooc
```

This synthesis result measures the standalone default instance only; it is not
a substitute for implementation timing or the complete RX design's resource
budget.

`neptune_detector_engine` is the standalone threshold, peak-hold,
occupied/energy, pulse, clipping, and discontinuity event path. Its observation
tap cannot stall the source; a bounded event FIFO exposes exact dropped-record
diagnostics under consumer backpressure. Detector policies activate atomically
on an exact safe-boundary timestamp and every event retains channel/bin,
frequency, signal-state revisions, magnitude, and duration. See
`docs/PL_DETECTOR_ENGINE.md`; a typed PS event builder exists, while source
adapters, PL/kernel/DMA mapping, and top-level register routing remain work.

## DDC and STFT product contacts

`neptune_ddc_product_engine` composes the NCO phase contact, complex mixer and
uncompensated CIC decimator with exact timestamped configuration, retained
metadata and explicit clipping/backpressure diagnostics. A generated DDS/CORDIC
and compensation FIR remain external seams. `neptune_stft_product_engine`
composes scheduling, an explicit overlap-store request/replay contract, window
multiplication and the FFT wrapper. Its canonical packet timestamp is the first
sample; the PL-only `center_timestamp_x2` preserves the exact half-sample center
without abusing a reserved wire field. See `docs/DDC_STFT_PRODUCT_ENGINES.md`.

## Coherent dual-channel products

`neptune_dual_channel_product_engine` accumulates per-channel power and
`sum(ch0 * conj(ch1))` while requiring paired Q32 source time and matching
signal-state revisions. It emits fail-closed descriptors for skew, loss,
discontinuity or saturation. It does not claim relative phase, delay, FFT, or
physical coherence; see `docs/PL_DUAL_CHANNEL_PRODUCTS.md`.

## Layout

- `rtl/core`: board-independent synthesizable processing blocks.
- `rtl/vendor`: narrow wrappers around ADI/Xilinx IP contacts.
- `tb`: self-checking simulation testbenches.
- `constraints`: fail-closed constraint requirements; actual XDC remains absent
  until a revision-matched board handoff is reconciled.
- `scripts`: deterministic coefficient/IP generation.

`scripts/check_hdl.py` always runs portable structural/reference checks. When
Icarus Verilog is installed it also compiles the RTL and executes
the self-checking testbenches. Vivado synthesis, implementation, timing, CDC,
and DRC reports are mandatory release artifacts, not optional documentation.

## Clock and reset contracts

- The sample counter lives in the AD9361 receive sample clock domain.
- Counter changes require an explicit `counter_set_valid` command.
- A reset, retune, interface error, dropped sample, or counter set causes a
  discontinuity flag on a sample and a state-change record in the metadata
  path.
- No correction stage is allowed to alter sample timestamps.
- Configuration shadow registers commit only on `sample_tick` boundaries.

## TX safety

`neptune_tx_datapath` implements a portable minimum TX stream behind the
existing persistent-inhibit/hard-disable safety gate. It remains absent from
the physical top: PS authentication, DMA/generator producers, reconstruction
filtering and CDC, AD9361 routing, constraints, and RF validation are still
required. TX therefore remains disabled and unavailable in the physical
release. See `docs/PL_TX_DATAPATH.md`.

## FFT product contact

`neptune_fft_product_engine` is a standalone, one-channel AXI-stream wrapper
for the pinned Xilinx FFT v9.1 core. It supports runtime 256 through 4096-point
forward transforms, natural-order complex-S16 or U32-power output, BFP exponent
metadata, first-sample timestamps, exact revision sidebands, vendor event
counters, and lossless output backpressure. The portable vendor stub verifies
the wrapper transaction contract but deliberately does not calculate a DFT.
The real IP generator and isolated synthesis flow are documented in
`docs/FFT_PRODUCT_ENGINE.md`. The block remains outside `neptune_rx_pipeline`
until the board integration and complete resource budget are verified.
