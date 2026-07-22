# PS state snapshot IPC v1

The control daemon and data service exchange low-rate measurement state through
one immutable file, `/run/neptune/state.snapshot` by default. The file is not a
sample transport. DMA payloads remain zero-copy references and no userspace
process copies IQ through this contact.

The board image must create `/run/neptune` before either service starts. The
directory is expected to be owned by the service account (or root with a shared
read group), not writable by unrelated users, and normally mode `0750`. The
publisher creates the record as `0640`. Readers reject a final symlink,
non-regular file, hard-linked record, or group/other-writable record.

## Publication and failure model

After a backend has acknowledged an RF, pipeline, or atomic stream-lifecycle
commit, the control daemon builds the complete next record in a same-directory
temporary file, syncs it,
renames it over the public name, then syncs the directory. A reader holding the
old descriptor sees the complete old record; a new open sees the complete new
record. A publication error occurs after hardware acknowledgement and therefore
cannot be rolled back. The command returns `INTERNAL_ERROR`, the publisher is
poisoned against later mutations, and read-only control requests remain usable.
The data service either continues on its already verified revision or stops as
soon as it observes an invalid/new unmatched record or DMA revision.

The production Linux backend still returns `UNSUPPORTED` for RF and pipeline
mutations until the matched AD9361-plus-PL apply/acknowledgement ABI exists. It
does not publish guessed state and removes the exact stale runtime snapshot
name at startup. If that removal cannot be proven, startup fails. The
deterministic mock backend exercises the complete contract.

## Fixed wire record

All integers are little-endian. The v1 file is exactly 160 bytes; byte 20 holds
CRC-32C over all 160 bytes with that field zeroed.

| Offset | Bytes | Field |
| ---: | ---: | --- |
| 0 | 4 | magic `NSSP` |
| 4 | 2 | version (`1`) |
| 6 | 2 | header bytes (`24`) |
| 8 | 4 | total bytes (`160`) |
| 12 | 4 | endian marker (`0x01020304`) |
| 16 | 4 | validity/publication flags |
| 20 | 4 | record CRC-32C |
| 24 | 8 | publisher epoch |
| 32 | 8 | publication sequence |
| 40 | 12 | configuration, calibration, device-state revisions |
| 52 | 4 | reserved zero |
| 56 | 8 | exact 61.44 MHz activation timestamp |
| 64 | 8 | canonical control `changed_fields` |
| 72 | 40 | RF rates, frequency, bandwidth, gains, temperature, device flags |
| 112 | 36 | pipeline masks, revision, format, scaling, validity and flags |
| 148 | 4 | RF flags |
| 152 | 8 | reserved zero |

`publisher_epoch` changes on control-daemon restart. `publication_sequence`
starts at one for that process and increments once per successfully published
record. Configuration revision advances exactly once per RF, pipeline, or
atomic stream start/stop commit. Device-state revision advances for RF changes
and remains unchanged for pipeline-only and stream-lifecycle changes. The
activation timestamp identifies the first affected ingress sample; a packet at
that timestamp must carry the new revisions. Publication flags distinguish RF,
pipeline, and stream-lifecycle changes; the latter retains the canonical
`STREAM_DESTINATION` changed-field identity used by the control protocol.
If the activation falls inside the configured maximum DMA capacity, PL closes
the old-revision logical packet early without consuming the boundary sample.
The next packet starts exactly at the activation timestamp with the new
revision. Both kernel and data service treat the configured count as a maximum
and advance continuity by each header's actual nonzero count.

## Consumer rules

At startup the data service may accept the current record at any nonzero
publication sequence because no prior process-local continuity exists. During
one run it requires exact next publication and configuration revisions,
monotonic activation timestamps, and the RF-versus-non-RF device-revision rule
above. It rejects malformed lengths, versions, endian markers, CRCs,
reserved fields, unsafe file metadata, regressions, and skipped revisions.

A publisher restart with identical active semantics and revision is accepted,
but the next data packet carries a `PIPELINE_RESTART` discontinuity. A restart
that regresses state or skips a revision is rejected. The service polls only
the small file identity once per DMA batch and reopens the record only when an
atomic replacement occurs; packet payloads remain in the mapped DMA slot.

The latest-file design deliberately does not hide an overwritten intermediate
scheduled change. Control orchestration must serialize outstanding commits. If
two publications race past the consumer, its sequence/revision gap check stops
the stream instead of attaching the wrong metadata. Autonomous AGC/temperature
bucket transitions will require an acknowledged device-state publisher in the
hardware backend; this v1 seam covers explicit RF, pipeline, and atomic stream
lifecycle commands.

For fixture-only development, `neptune-data-service --manual-state ...` keeps
the old explicit metadata arguments. Production startup uses the snapshot path
and fails closed if no authoritative record exists.
