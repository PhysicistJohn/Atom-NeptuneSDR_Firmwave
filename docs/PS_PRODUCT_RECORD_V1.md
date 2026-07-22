# PS product-record ABI v1

The data service has a deterministic packetization seam for FFT, STFT,
detector-event, triggered-capture, and dual-channel products. It does not
change Neptune Edge Data Plane v1. The canonical wire packet types and typed
extensions remain those in `specs/neptune-edge-data-v1.json`.

The seam is independently locked by
`specs/neptune-product-record-v1.json`. Its exact file SHA-256 is embedded in
`ps/include/neptune_product_record_v1.h`, and the test gate checks the hash,
all packet discriminators, every C field offset, and every structure size.
This separate lock is intentional: adding this internal producer contract to
the Edge profile would incorrectly imply a wire-protocol revision.

## Record contract

`neptune_product_record_v1` is a 72-byte, pointer-free, fixed-width native PS
record. The 24-byte header contains its size, ABI 1.1, exact Edge-v1 packet
type, the fixed 48-byte metadata length, flags, and a reserved word. Flags and
all reserved storage are zero in ABI 1.1. The packet type is the sole union
discriminator.

The five 48-byte variants preserve the fields needed to build these canonical
extensions:

| Product | Required Edge-v1 extension | Payload rule enforced by PS |
|---|---|---|
| FFT | `FFT_METADATA` | `bin_count × enabled_channels × encoding_width` |
| STFT | `STFT_METADATA` | `frame_count × bin_count × enabled_channels × encoding_width` |
| Detector | `DETECTOR_EVENT` | no payload and `sample_count == 0` |
| Triggered capture | `TRIGGER_CAPTURE` | exact native-rate IQ capture partition geometry |
| Dual channel | `DUAL_CHANNEL_PRODUCT` | `element_count × encoding_width`, with channel mask 3 |

The builder also checks the metadata timestamp anchor, product dimensions,
window and encoding enums, output sample rate, configuration/device/calibration
revision policy, record version, reserved fields, resampler state, payload
length, and packet-prefix capacity. Non-IQ products must use
`SampleFormat.NONE`; their IQ quantization and block-statistics fields must be
zero and are never silently reused. Triggered capture remains an IQ product,
so its quantization and block statistics are represented normally. A final
capture segment receives the canonical `END_OF_BURST` data flag.

STFT records use `timestamp_reference = FIRST_SAMPLE` exclusively; center-time
metadata is rejected rather than being interpreted two different ways.
Triggered captures remain in the native 61.44 MSPS domain. Their
`first_timestamp` identifies the first sample of the complete capture,
`trigger_timestamp = first_timestamp + pre_trigger_samples`, and the internal
`segment_sample_offset` identifies the first sample in the current packet.
The unchanged Edge-v1 base header serializes that relationship as
`sample_timestamp = first_timestamp + segment_sample_offset`; the offset is
therefore recoverable on the host without widening `TRIGGER_CAPTURE`.

The builder rejects overflowing totals or timestamps, empty segments,
out-of-range indexes and offsets, a nonzero first-segment offset, segments that
cannot leave at least one sample for each declared successor, and any final
segment that does not end exactly at
`pre_trigger_samples + 1 + post_trigger_samples`.

Those are necessary packet-local checks, not proof that independently received
segments are gapless and nonoverlapping. The future product-aware service path
must retain capture state and enforce stable capture ID and geometry,
`next_offset == prior_offset + prior_sample_count`, monotonically increasing
segment indexes, and exact final coverage before it admits a complete capture.

Admission control for each product profile requires an explicit
`maximum_packet_rate_hz`. Product cadence cannot be inferred safely from an
FFT span, STFT overlap, detector policy, or capture trigger rate. Continuous IQ
profiles retain the exact sample-rate/sample-count calculation and require the
explicit product rate to be zero.

`nds_product_record_v1_matches_profile()` compares the invariant geometry and
configuration identity for each discriminator while permitting documented
per-packet values such as FFT block exponent/overflow, frame timestamp,
detector magnitude/duration, capture segment identity/offset, and reference
timestamp to change. A future ring adapter must apply this check before it
admits an acquired record to the configured stream.

## Current transport boundary

The Linux `neptune_stream` UAPI is still ABI 1.0. Its 128-byte PL block header
and 128-byte completion contain only the common IQ metadata fields. The kernel
currently advertises only RAW, CALIBRATED, and NORMALIZED IQ. It does not
transport `FFT_METADATA`, `STFT_METADATA`, detector identity, trigger geometry,
or dual-channel geometry. Its reserved completion words remain untouched.

Accordingly:

- the board-independent builders and profile validator support all five typed
  products now;
- portable C and ASan/UBSan tests inject explicit records and validate the
  resulting canonical headers;
- the current Linux ring adapter zero-initializes the record and cannot claim a
  derived-product stream;
- `nds_service_init()` rejects these products even with a custom ring because
  the current sequence/timestamp tracker assumes contiguous IQ blocks; STFT
  overlap, sparse detector events, captures, and averaged products require
  product-aware continuity rules;
- a PL/kernel integration must negotiate a new transport feature or ABI and
  explicitly decode its representation into this record; it must not place
  fields in UAPI-v1 reserved words;
- the command-line data service does not expose derived-product configuration
  until that kernel transport and the matching state-snapshot product profile
  exist.

The current FFT/STFT builder accepts only products whose declared output rate
matches the temporally aligned RF-state rate. A future DDC producer needs an
explicit `DDC_STATE` input to the builder before lower-rate transforms can be
represented. Likewise, the triggered-capture builder packetizes valid
segments but does not itself read the DDR capture engine, and the detector
builder does not invent detector records from counters.

This boundary is fail-closed: an absent, mismatched, future-version, malformed,
or partially reserved record is rejected before any datagram is emitted.
