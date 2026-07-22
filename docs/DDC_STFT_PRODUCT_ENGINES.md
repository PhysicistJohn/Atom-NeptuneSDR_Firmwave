# PL DDC and STFT product seams

`neptune_ddc_product_engine` and `neptune_stft_product_engine` are
board-independent composition points. They are not wired into the physical
Neptune top, register file, DMA, or packetizer. Their purpose is to make the
sample, state, buffering, and vendor-IP boundaries executable before a
revision-matched board design is available.

## DDC product engine

The DDC engine composes the existing phase accumulator, complex mixer, and CIC
decimator behind a valid/ready stream. One atomic control transaction selects:

- phase offset and increment;
- mixer bypass;
- CIC bypass or decimation rate;
- CIC output shift;
- DDC revision; and
- product revision.

A finite scheduled change becomes active only when the offered input timestamp
equals the requested timestamp and the CIC is at a group boundary. A timestamp
greater than the target, or reaching the exact target inside an unfinished CIC
group, clears the pending request without changing active state. The one-cycle
`cfg_activation_missed` pulse, sticky bit, and counter report that failure; it
is never converted into a late activation. A successful activation stalls the
held source beat, flushes old CIC history, resets the phase accumulator to the
new offset, and then accepts that same beat under the complete new
configuration on the next cycle. No output group mixes two DDC configurations.

Successful activation produces a held `cfg_applied_valid` record containing
the actual activation timestamp and revision. Its fields remain stable until
`cfg_applied_ready`, and a new commit is blocked until that handshake. A missed
target never emits an applied record and does not block a subsequent commit.

`cfg_activation_timestamp = UINT64_MAX` has the shared Neptune control meaning
"next safe boundary." It is not a finite timestamp and therefore never raises
the skipped-target fault. In the DDC, it remains pending through any unfinished
CIC group and activates before the first sample of the next group. In the STFT
scheduler, it activates before the next offered source sample and resets old
window history. The held applied record reports that sample's actual timestamp.
Timestamp zero retains the engines' bootstrap-only behavior: when no active
configuration exists, a valid timestamp-zero commit activates immediately and
reports timestamp zero without waiting for a source beat.

`nco_lookup_phase` is the exact phase for the currently offered input beat.
The source supplies the corresponding signed Q1.15 cosine and sine. This is an
intentional generated-DDS/CORDIC seam, not a claim that a synthesizable
trigonometric lookup has been selected. The phase advances only on an accepted
source transfer and remains stable while the source is backpressured.

Each output carries the first contributing input timestamp, the exact input
sample count, configuration/calibration/DDC/product revisions,
discontinuity, metadata-consistency error, and mixer-plus-CIC clipping count.
The output register holds payload and every sideband until transfer. A bypassed
CIC uses rate one and shift zero, preserving the mixer result exactly.

The CIC response is deliberately labeled **uncompensated**. A passband
compensation FIR is still required downstream for decimation rates where the
droop is material. No coefficient bank or response quality is implied by this
controller.

## STFT product engine

The STFT engine composes four responsibilities:

1. accepted continuous samples drive `neptune_stft_scheduler`;
2. the same samples are written through an explicit overlap-store contact;
3. frame requests identify the exact retained sequence to replay; and
4. returned samples pass through `neptune_window_multiply` and the existing
   `neptune_fft_product_engine` vendor-core wrapper.

This separation is required for an honest full-rate design. An overlapped
N-point transform with hop smaller than N consumes replay samples faster than
the live input rate. A board implementation must therefore provide enough
retention, read bandwidth, clock ratio, or parallelism. This module does not
substitute a single-clock register array and claim that it meets that demand.

### Overlap-store contract

Every accepted source beat has a monotonically increasing 64-bit store
sequence. A frame request supplies:

- the first sequence to replay;
- FFT and hop sizes;
- input timestamp step;
- window selection;
- source configuration and calibration revisions;
- STFT and product revisions; and
- discontinuity state.

The overlap controller accepts a request, retains the referenced samples until
the response completes, and returns exactly N beats. Every response beat
contains its source sequence and sample timestamp. The STFT engine validates
both identities plus final-beat placement. A mismatch cannot change frame
length silently: it sets the aligned frame-error summary and increments the
feeder error counter.

Window coefficients are signed Q1.17 values supplied with the replay stream.
That is the narrow coefficient-bank seam. The selected window ID is retained
with the frame, and the exact saturated-component count is aligned with every
FFT output beat.

### Timestamp convention

The canonical FFT/STFT timestamp is always the first input sample. It maps
directly to Neptune Edge v1 `sample_timestamp` with
`timestamp_reference = FIRST_SAMPLE`.

For an even FFT size, the geometric center lies between samples. The PL seam
therefore also exposes `center_timestamp_x2`, an explicit unsigned numerator
with fixed denominator 2:

```text
center_timestamp_x2 = 2 * first_timestamp
                    + (fft_size - 1) * input_timestamp_step
```

This sideband is exact and is not packed into a reserved wire field. Until a
future protocol extension carries a fractional timestamp, PS packetization
must keep the v1 reference as `FIRST_SAMPLE`. It may retain the numerator in a
local product record or diagnostic capture, but must not relabel a rounded
integer as the center.

### Atomic state and discontinuities

Size, hop, timestamp step, FFT encoding, window ID/bypass, STFT revision, and
product revision activate together before a held source sample only when its
timestamp exactly equals the finite target. Observing a greater timestamp
clears the request, raises the missed pulse/sticky/counter, leaves active state
unchanged, and does not emit `cfg_applied_valid`. Successful applied records
are held until acknowledged and block later commits while outstanding.
Activation,
source revision changes, timestamp-step violations, input discontinuities, and
explicit flushes reset scheduler history. Existing queued/active frames retain
their captured state; a scheduler boundary never rewrites them. Frame indices
remain monotonic across those boundaries.

Explicit `flush` clears queued requests, an active replay, aligned summaries,
and the FFT controller. Any in-flight loss increments `flush_drop_count`, and
the next complete frame is marked discontinuous. Diagnostic clear resets
counters/sticky bits without changing stream or configuration state.

## Verification boundary

Portable self-checking benches cover:

- DDC phase and atomic reconfiguration at rate one and rate two;
- output and input backpressure, metadata mismatch, flush loss, and counters;
- overlapping 256-point STFT frames with a timestamp step of two;
- exact first and half-sample center timestamps;
- store/request/replay backpressure and monotonic frame identity;
- atomic hop/window/encoding/revision changes;
- window saturation and feeder identity faults; and
- aligned complex and U32-power output metadata.

The portable FFT stub echoes framed data and does not calculate a DFT. It proves
composition, framing, state ownership, and backpressure only. Numerical FFT
behavior remains covered by generated Xilinx IP evidence and hardware spectral
vectors. Neither product engine is evidence of board routing, timing closure,
overlap-memory bandwidth, RF correctness, or sustained multi-product Ethernet
throughput.
