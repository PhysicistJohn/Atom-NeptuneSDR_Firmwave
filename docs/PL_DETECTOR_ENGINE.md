# Programmable-logic detector engine

`neptune_detector_engine` is a board-independent event generator for either a
time-domain sample metric or an FFT-bin metric. It consumes an unsigned
64-bit magnitude supplied by the upstream product path. The block does not
reinterpret or rescale that value: time-domain users normally supply magnitude
squared, while spectral users normally supply bin power.

The observation contact is intentionally non-backpressurable. A detector tap
must not stall the ADC, FFT, or raw-bypass stream. Events leave through a
valid/ready stream backed by a bounded power-of-two queue (four observation
bundles by default). A bundle preserves all zero through five independent
records from one observation; records are then serialized in this fixed order:

1. threshold rising crossing;
2. peak-hold window completion;
3. occupied/energy window completion;
4. pulse start or pulse end;
5. clipping.

A discontinuity suppresses ordinary candidates on that observation and emits
one discontinuity record. If the event consumer stalls longer than the queue
can absorb, detector state still advances. `event_overflow_count` reports the
exact number of discarded records, while sticky, per-cycle, first-dropped
timestamp, and first-dropped type diagnostics make that loss observable.
There is no event coalescing. `event_queue_high_watermark` is measured in
observation bundles; overflow and generated/emitted counters are measured in
individual event records.

## Detector semantics

- Threshold crossing fires on `magnitude >= high`, disarms, and rearms only on
  a later accepted valid observation with `magnitude <= low`.
- Peak hold emits one record after exactly `peak_window` valid observations.
  Its timestamp, channel, bin, frequency, and revisions belong to the earliest
  observation having the maximum value. Duration is the window length.
- Occupied/energy detection uses an unsigned saturating sum over exactly
  `energy_window` valid observations. It emits only when that sum is at least
  the configured threshold. Its identity is anchored to the first observation
  in the window, and flag bit 4 marks accumulator saturation.
- Pulse start fires at `magnitude >= pulse_high`. Pulse end fires at
  `magnitude <= pulse_low`; its duration is the number of accepted valid
  observations from the start through the observation immediately preceding
  the end sample. The start record has duration zero.
- Every clipped observation is an independent clipping record with duration
  one. `clipping_event_count` counts all enabled clipping candidates, including
  records later discarded by a full event queue.

Invalid observations do not contribute to detector state. A discontinuity
also resets threshold arming, partial peak/energy windows, and pulse state; its
duration field reports the abandoned pulse length. This prevents an event or
duration from spanning a known sample gap.

Each ordinary event retains timestamp, channel, bin, signed frequency,
configuration revision, calibration revision, active detector revision,
validity/discontinuity/clipping flags, magnitude, and duration. A mismatch
between the input detector-revision tag and the active detector policy is a
sticky diagnostic rather than a reason to rewrite metadata.

## Atomic configuration

One complete shadow policy can be pending. A finite activation timestamp must
match an accepted observation that also asserts `s_safe_boundary`; seeing the
target off-boundary or seeing a later timestamp rejects the pending update.
`UINT64_MAX` explicitly requests the next safe boundary. The activation
boundary observation uses the new policy and revision, and all partial state
from the previous policy is discarded before that observation is evaluated.

The applied timestamp and old/new revisions use an independent valid/ready
state-change contact. A second policy is not admitted until that record has
transferred. Zero revisions, enabled zero-length windows, and inverted
hysteresis ranges are rejected without changing active state. Individual
enable-mask bits bypass threshold, peak, energy, pulse, and clipping logic.

## Verification and integration boundary

`tb_neptune_detector_engine` is self-checking under Icarus. It covers disabled
bypass, exact threshold hysteresis/rearm, peak and energy window identity,
pulse duration, clipping count, all five simultaneous candidates and their
arbitration, discontinuity reset, exact revision-boundary activation, an
off-boundary missed target, output stability under backpressure, and exact
queue-overflow accounting.

`hdl/scripts/synth_detector_engine_ooc.tcl` pins Vivado 2023.2,
`xc7z020clg400-1`, the default four-bundle queue, and a synthetic 61.44 MHz
clock. That out-of-context source check does not include the time-domain or FFT
source adapter, CDC, detector register routing, event packetizer/DMA, placement,
or board routing. Those remain top-level integration and hardware acceptance
work; an OOC timing estimate must not be represented as routed timing closure.

The pinned default instance synthesizes to 9,651 LUTs, 11,092 flip-flops, and
no LUTRAM, BRAM, or DSP blocks. Synthesis-estimated WNS is +0.345 ns at
61.44 MHz. That is approximately 18.1% of XC7Z020 LUTs and 10.4% of its
flip-flops, so the full-width metadata queue is a material resource cost. The
registered observation-bundle seam removes a much larger direct multiwrite
crossbar, but future top-level budgeting may still choose narrower internal
identifiers with a lossless state table or an explicit RAM macro. The OOC clock
has no `HD.CLK_SRC`, external I/O delays, placement, or routing; physical timing
and the complete-design resource total remain unknown.
