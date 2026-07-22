# Programmable-logic triggered-capture seam

`neptune_trigger_capture_engine` is the board-independent state machine for
native-rate pre/post-trigger capture. It is source-pass RTL, not a claim that a
DDR controller or Zynq HP port is routed on the Neptune board.

## Ownership boundary

The engine owns:

- atomic arm validation and one capture ID;
- an address ring of `RING_SAMPLES` records;
- accepted-sample counting and exact pre/trigger/post boundaries;
- software, detector, GPIO, and exact-timestamp trigger selection;
- a frozen descriptor containing trigger-time RF/DSP revisions and format;
- logical-time read ordering across a physical ring wrap;
- fail-closed loss, discontinuity, timestamp, and memory-order handling.

The eventual board bridge owns:

- AXI burst formation, HP-port selection, DDR address allocation, and CDC;
- buffering between the non-backpressurable RX contact and `mem_wr_*`;
- durable storage for each committed write record;
- tagged responses for `mem_rd_cmd_*` in the following or a later cycle;
- reporting actual ingress loss with `source_overflow_event` and memory faults
  with `mem_wr_error` or `mem_rd_rsp_error`.

`mem_rd_rsp_error` is qualified by `mem_rd_rsp_valid`; like every other
response sideband, it is unspecified while VALID is low and cannot create an
idle-cycle fault.

No AXI address, DDR base address, HP port, interrupt, or board pin is invented
in the portable module. Those facts require a revision-matched block design,
constraints, memory map, and timing report.

## Capture semantics

An input sample exists for capture only on `s_valid && s_ready`; the same edge
commits its `mem_wr_*` record. Ordinary ready/valid backpressure is not treated
as loss. A physical RX stream cannot wait, so its elastic bridge must assert
`source_overflow_event` if it exhausts buffering. That event invalidates an
active capture rather than shortening or interpolating it.

The configured window is exactly:

```text
pretrigger_samples + trigger_sample + posttrigger_samples
```

The arm command is rejected when that total exceeds `RING_SAMPLES`, the
capture ID or channel/trigger mask is zero, or the requested format is not S16,
S12P, or S8. Event triggers received before the pre-trigger history is full are
latched and applied to the first eligible accepted sample. Timestamp triggers
are stricter: equality must occur after prefill; an early or skipped target is
an error. Simultaneous eligible sources use the fixed protocol order software,
detector, GPIO, then timestamp.

After the final post-trigger write, the engine freezes all ring writes. It
holds one descriptor until accepted, then permits one tagged read command at a
time. A response with the wrong capture ID/index or a bridge read error is
discarded and fails the capture. Propagating output ready to response ready
keeps every record stable through arbitrary consumer stalls. The buffer stays
frozen after readout until `release_capture`, so slow download cannot corrupt
the completed capture. A failed capture also requires explicit release before
a new arm command; sticky diagnostics survive rearm until separately cleared.

Each write/read record carries sample bytes, ingress timestamp, configuration,
calibration, device-state and discontinuity revisions, and flags. The trigger
descriptor snapshots the raw/corrected selection, sample format, channel mask,
trigger source and timestamp, first timestamp, detector/GPIO selectors, and the
trigger sample's revisions/flags. Raw and corrected inputs must be
sample-aligned before this block; it only selects one for storage.

## Verification and resource limits

`tb_neptune_trigger_capture_engine` is self-checking under Icarus. It covers a
wrapped ring, exact pre/post counts, all four trigger sources, simultaneous
priority, retained event pulses, write/read/descriptor stalls, frozen-buffer
integrity, an asserted read-error sideband with no valid response, overflow
failure and rearm, discontinuity rejection, illegal windows, and an early
timestamp target.

The engine allocates no sample RAM and contains only counters, descriptor
registers, and address/control logic. The missing bridge is nevertheless a
material resource and throughput risk. At 61.44 MSPS, sample payload alone is
245.76 MB/s for one S16 complex channel and 491.52 MB/s for two; metadata may be
stored per record or reconstructed from an equally lossless revision/event
index. Burst length, FIFO depth, DDR arbitration, refresh stalls, capture-ring
size, and readout concurrency must be selected and measured on the reconciled
board. The current single-outstanding read seam favors simple deterministic
verification over maximum download throughput.

Vivado 2023.2 out-of-context synthesis of the default one-million-record
address configuration for `xc7z020clg400-1` reports 822 LUTs, 1,224 flip-flops,
no LUTRAM/BRAM/DSP use, and synthesis-estimated WNS +7.251 ns against a
16.276 ns clock. `hdl/scripts/synth_trigger_capture_ooc.tcl` reproduces that
source check. It has unconstrained external I/O and omits the memory bridge,
placement, and routing, so it is not implementation timing closure or a board
resource total.

Physical acceptance still requires the actual bridge/top-level wiring,
implementation timing/CDC/DRC reports, deliberate overflow injection, and
known software/detector/GPIO/timestamp captures on hardware.
