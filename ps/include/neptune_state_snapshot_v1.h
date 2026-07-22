/* SPDX-License-Identifier: MIT */
#ifndef NEPTUNE_STATE_SNAPSHOT_V1_H
#define NEPTUNE_STATE_SNAPSHOT_V1_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define NEPTUNE_STATE_SNAPSHOT_VERSION UINT16_C(1)
#define NEPTUNE_STATE_SNAPSHOT_HEADER_BYTES UINT16_C(24)
#define NEPTUNE_STATE_SNAPSHOT_BYTES UINT32_C(160)
#define NEPTUNE_STATE_SNAPSHOT_ENDIAN_MARKER UINT32_C(0x01020304)

#define NEPTUNE_STATE_SNAPSHOT_F_RF_VALID UINT32_C(1)
#define NEPTUNE_STATE_SNAPSHOT_F_PIPELINE_VALID UINT32_C(2)
#define NEPTUNE_STATE_SNAPSHOT_F_INITIAL UINT32_C(4)
#define NEPTUNE_STATE_SNAPSHOT_F_RF_CHANGE UINT32_C(8)
#define NEPTUNE_STATE_SNAPSHOT_F_PIPELINE_CHANGE UINT32_C(16)
#define NEPTUNE_STATE_SNAPSHOT_F_STREAM_CHANGE UINT32_C(32)
#define NEPTUNE_STATE_SNAPSHOT_F_KNOWN_MASK UINT32_C(63)

typedef struct neptune_state_snapshot_v1 {
    uint32_t flags;
    uint64_t publisher_epoch;
    uint64_t publication_sequence;
    uint32_t configuration_revision;
    uint32_t calibration_revision;
    uint32_t device_state_revision;
    uint64_t activation_timestamp;
    uint64_t changed_fields;

    uint64_t center_frequency_hz;
    uint32_t internal_sample_rate_hz;
    uint32_t egress_sample_rate_hz;
    uint32_t rf_bandwidth_hz;
    int32_t rx1_gain_mdb;
    int32_t rx2_gain_mdb;
    int32_t digital_gain_q16_16;
    int32_t temperature_mc;
    uint32_t device_flags;
    uint16_t channel_mask;
    uint8_t rx1_gain_mode;
    uint8_t rx2_gain_mode;
    uint8_t pll_lock_mask;
    uint32_t rf_flags;

    uint32_t pipeline_enable_mask;
    uint32_t pipeline_bypass_mask;
    uint32_t output_product_mask;
    uint32_t pipeline_revision;
    uint8_t sample_format;
    uint8_t normalization_strategy;
    uint8_t headroom_bits;
    uint8_t rounding_mode;
    uint8_t fixed_shift;
    uint32_t validity_policy;
    uint32_t pipeline_flags;
} neptune_state_snapshot_v1;

typedef struct neptune_state_snapshot_file_id {
    uint64_t device;
    uint64_t inode;
    uint64_t size;
    uint64_t modification_seconds;
    uint64_t modification_nanoseconds;
    uint64_t change_seconds;
    uint64_t change_nanoseconds;
} neptune_state_snapshot_file_id;

int neptune_state_snapshot_v1_encode(
    const neptune_state_snapshot_v1 *snapshot,
    uint8_t output[NEPTUNE_STATE_SNAPSHOT_BYTES]);
int neptune_state_snapshot_v1_decode(
    const uint8_t *bytes, size_t length,
    neptune_state_snapshot_v1 *snapshot);

/* Publish through a same-directory temporary file, fsync, and atomic rename. */
int neptune_state_snapshot_v1_publish_atomic(
    const char *path, const neptune_state_snapshot_v1 *snapshot);

/* Open without following the final symlink and require one exact regular file. */
int neptune_state_snapshot_v1_read_file(
    const char *path, neptune_state_snapshot_v1 *snapshot);
int neptune_state_snapshot_v1_read_file_identified(
    const char *path, neptune_state_snapshot_v1 *snapshot,
    neptune_state_snapshot_file_id *file_id);
int neptune_state_snapshot_v1_file_identity(
    const char *path, neptune_state_snapshot_file_id *file_id);

#ifdef __cplusplus
}
#endif

#endif
