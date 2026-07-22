# Neptune data service

This service moves completed PL DMA-ring blocks to canonical Neptune Edge Data
Plane v1 UDP datagrams. The high-rate path uses only the dedicated
`/dev/neptune-stream` UAPI; it never performs userspace libiio sample reads.
The mapping is read-only, ACQUIRE/RELEASE uses exact slot-generation tokens,
UDP sends are batched, and packet payloads remain two-iovec references to DMA
memory until transmission completes.

## Metadata contract

Every packet is built from an immutable RF/device-state snapshot keyed by
`device_state_revision` and its ingress-sample activation timestamp. The block
revision, configuration revision, and timestamp must resolve to the exact
active snapshot. Missing, early, stale, or superseded snapshots stop the
service with `ESTALE`; `METADATA_COMPLETE` is never asserted from guessed
state. The command-line service consumes `/run/neptune/state.snapshot` by
default. It polls the immutable file identity once per DMA batch and reads a
replacement only after the control daemon atomically publishes it. Exact next
revisions are accepted before their first affected block. Torn, malformed,
stale, regressed, or skipped records stop the service; a publisher restart is
marked with an explicit discontinuity. The fixed format and operational rules
are documented in `docs/PS_STATE_SNAPSHOT.md`.

Discontinuity sequence and timestamps are tracked in the 61.44 MHz ingress
domain. `lost_input_samples` is derived from exact timestamps and rational
resampler phase; unknowable ranges are encoded as `UINT32_MAX`. A discontinuity
already marked and revisioned by the kernel is not incremented a second time.

## Capacity and formats

The ordinary IQ prefix maximum is 272 bytes. Triggered S8BF IQ plus its
required `TRIGGER_CAPTURE` extension raises the overall checked maximum to 284
bytes. The builder precomputes the required prefix and checks capacity before
every append. It supports RAW S16/S12P, CALIBRATED S16/S12P when advertised by
PL, NORMALIZED S8/S8BF, and explicit typed records for FFT, STFT, detector
events, triggered capture, and dual-channel products. Exact Ethernet framing
overhead is included in the 1 Gb/s admission check. Full-rate raw streaming is
therefore rejected; single-channel 55 MS/s S8 requires the jumbo-MTU profile.

The product-record contract, stable wire mapping, and current kernel boundary
are documented in `docs/PS_PRODUCT_RECORD_V1.md`. The existing Linux UAPI does
not yet carry the typed product record, so the current executable cannot claim
those product streams even though their builders and profile checks are ready.

For continuous IQ, `samples_per_packet` is the configured maximum DMA capacity,
not an exact count for every completion. Timestamped state/revision boundaries
and explicit S8BF flushes may produce a shorter nonzero block. The service
validates payload geometry against that block's actual `sample_count`, advances
input time and `output_sample_index` by the actual count, and emits that count
unchanged on Edge v1. A zero or over-capacity completion remains fail-closed.

Example (development loopback explicitly enabled):

```sh
ps/data-service/build/neptune-data-service \
  --destination 127.0.0.1 --port 50000 --allow-loopback
```

Fixture-only manual metadata remains explicit:

```sh
ps/data-service/build/neptune-data-service \
  --destination 127.0.0.1 --port 50000 --allow-loopback --manual-state \
  --center-frequency 915000000 --rf-bandwidth 20000000 \
  --configuration-revision 0 --calibration-revision 0 \
  --device-state-revision 0 \
  --state-activation-timestamp 0 \
  --rx1-gain-mdb 30000 --rx1-gain-mode manual \
  --digital-gain-q16-16 65536 --temperature-mc 42000 \
  --pll-lock-mask 1 --device-flags 0
```

## Build and test

```sh
make -C ps/data-service clean test
```

The target runs normal and ASan/UBSan suites, every valid IQ extension
combination (including the 272-byte IQ maximum), the 284-byte triggered-capture
maximum, all five typed product builders, adversarial record validation, DMA ownership/error cleanup,
exact-once discontinuities, ingress-tick loss accounting, timestamped
gain/AGC/temperature/PLL transitions, and a C-to-generated-Python wire fixture.
It also covers snapshot encoding, atomic publication, torn/malformed input,
revision gaps/regressions, exact activation boundaries, and publisher restart.
The real Linux ioctl/mmap branch also compiles cleanly and runs this suite on
Ubuntu 22.04; exercising the ioctls against a P210 still requires hardware.

Not implemented here: the derived-product kernel/DMA transport, autonomous
device-state publication, DDR-capture reader integration, kernel-bypass
networking, or physical throughput/coherence evidence.
