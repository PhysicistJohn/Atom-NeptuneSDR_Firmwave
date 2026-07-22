# Programmable-logic coherent dual-channel products

`neptune_dual_channel_product_engine` is the board-independent accumulation
seam for coherent two-channel measurements. One accepted beat contains both
complex signed-S16 channels. For every complete block the engine emits:

```text
ch0_power = sum(ch0_i^2 + ch0_q^2)
ch1_power = sum(ch1_i^2 + ch1_q^2)
cross_i   = sum(ch0_i*ch1_i + ch0_q*ch1_q)
cross_q   = sum(ch0_q*ch1_i - ch0_i*ch1_q)
```

The complex value is `sum(ch0 * conj(ch1))`. It can be consumed as a
zero-lag correlation, or as a cross-product when the input adapter supplies
coherent spectral bins. This RTL does not implement an FFT, atan/relative
phase, delay estimation, normalization, averaging division, or a transport
packetizer. Host or later PL logic must not label the two signed sums as any
of those derived quantities without implementing and documenting the math.

## Coherent source contract

The two channels have independent valid inputs and a shared ready output.
Both valids must transfer on the same ready cycle. Their integer and Q32
fractional source times, configuration revisions, and calibration revisions
must match. An asserted discontinuity on either channel terminates the partial
block. By default the 96-bit source time must also advance by exactly one
sample between accepted pairs, which is the raw 61.44 MSPS contact. An adapter
for a nonuniform but explicitly tracked timebase may disable that check; it
still must provide matching channel time and discontinuity state.

The engine backpressures the pair while its one-record result contact is held.
A source that cannot honor ready must preserve the independent raw path and
assert `source_overflow_event` when this product tap loses data. The first
overflow is retained in a deferred error-record slot while the prior result is
stalled. Repeated pulses before that record leaves are coalesced into that
descriptor, while `source_overflow_count` still counts every pulse exactly.
No accumulator result is silently overwritten.

If channel validity, source time, discontinuity, or signal-state metadata is
inconsistent, the current block is aborted. The emitted descriptor preserves
the first accepted sample identity and accepted count, but all four arithmetic
fields are zero. `m_result_complete=0` and `m_error_flags` identify the cause.
This prevents partial coherent math from looking like a valid low-power result.

## Atomic block policy

One block-length change can be pending. A request includes the expected active
product revision, new sample count, and activation timestamp. The active
revision increments by one only when the policy activates. `UINT64_MAX` means
the next clean block boundary; a finite timestamp must equal the first
accepted sample of a new block. A target observed inside a block, a skipped
target, upstream loss, stale expected revision, zero/oversized block length,
or revision overflow fails closed. A finite request is never converted into a
late activation.

The activation sample uses the new length and revision. A separate held
`cfg_applied_valid/ready` record reports its timestamp, previous/new product
revision, and block length. A second policy is not accepted while either a
request or its state-change record is pending.

Each result retains the first sample's integer and fractional source time,
accepted sample count, configured block length, configuration revision,
calibration revision, and product revision. A configuration or calibration
revision transition inside a block aborts that block rather than relabeling
the accumulated samples.

## Result error and saturation ABI

`m_error_flags` has the following fixed bit assignments:

| Bit | Meaning |
|---:|---|
| 0 | channel-valid mismatch |
| 1 | channel source-time mismatch |
| 2 | discontinuity on either channel |
| 3 | channel discontinuity-state mismatch |
| 4 | channel configuration-revision mismatch |
| 5 | channel calibration-revision mismatch |
| 6 | configuration or calibration revision changed inside the block |
| 7 | non-unit source-time step inside the raw block |
| 8 | upstream source overflow/loss |
| 9 | one or more arithmetic additions saturated |
| 10-15 | reserved, zero |

The two power accumulators saturate unsigned at `UINT64_MAX`; the real and
imaginary cross accumulators saturate at signed 64-bit limits. Saturation flags
are ordered as ch0 power, ch1 power, cross real, and cross imaginary.
`m_saturated_add_count` counts saturation attempts in that block, including
repeated attempts against an already saturated accumulator. A saturated block
retains its bounded arithmetic fields but has `m_result_complete=0` and error
bit 9 set. Global sticky flags and saturating 64-bit counters cover completed
blocks, aborted blocks, error records, source overflow pulses, saturated adds,
emitted records, and input-backpressure cycles.

## Verification and integration boundary

`tb_neptune_dual_channel_product_engine` is self-checking under Icarus. It
covers exact signed complex arithmetic, first-sample identity, result and
state-change stability under backpressure, stale configuration rejection,
immediate and finite exact activation, off-boundary activation failure,
channel-valid/time/discontinuity skew, a mid-block revision change, forced
arithmetic saturation, and an upstream loss deferred behind a held result.

The module is not wired into the physical Neptune top. A typed PS product
record and Edge builder exist, but the matched raw or FFT-bin adapter, CDC
policy, control registers, PL/kernel/DMA mapping, resource budget,
implementation timing, and hardware coherence validation are still integration
work. This source-level result must not be represented as a routed bitstream or
physical relative-phase measurement.
