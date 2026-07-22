#define _POSIX_C_SOURCE 200809L

#include "necp_daemon.h"

#include <errno.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static uint16_t load_u16(const uint8_t *value)
{
    return (uint16_t)value[0] | (uint16_t)((uint16_t)value[1] << 8);
}

static uint32_t load_u32(const uint8_t *value)
{
    return (uint32_t)value[0] | ((uint32_t)value[1] << 8) |
           ((uint32_t)value[2] << 16) | ((uint32_t)value[3] << 24);
}

static uint64_t load_u64(const uint8_t *value)
{
    return (uint64_t)load_u32(value) | ((uint64_t)load_u32(value + 4) << 32);
}

static uint64_t make_publisher_epoch(const necp_context *context)
{
    struct timespec now;
    uint64_t epoch = context->identity.device_serial_hash ^
                     ((uint64_t)(unsigned long)getpid() << 32);
    if (clock_gettime(CLOCK_MONOTONIC, &now) == 0 && now.tv_sec >= 0 &&
        now.tv_nsec >= 0) {
        epoch ^= (uint64_t)now.tv_sec * UINT64_C(1000000000) +
                 (uint64_t)now.tv_nsec;
    }
    return epoch != 0U ? epoch : UINT64_C(1);
}

static int fill_snapshot(necp_context *context, uint64_t activation_timestamp,
                         uint64_t changed_fields, uint32_t publication_flags,
                         neptune_state_snapshot_v1 *snapshot)
{
    const uint8_t *rf = (const uint8_t *)&context->rf_config;
    necp_health health;
    int result;
    if (!context->rf_config_valid) {
        return -ENODATA;
    }
    result = context->backend->ops->get_health(context->backend, &health);
    if (result != 0) {
        return result;
    }
    if (health.configuration_revision != context->configuration_revision ||
        health.calibration_revision != context->calibration_revision) {
        return -ESTALE;
    }
    context->last_health = health;
    memset(snapshot, 0, sizeof(*snapshot));
    snapshot->flags = NEPTUNE_STATE_SNAPSHOT_F_RF_VALID | publication_flags;
    snapshot->publisher_epoch = context->state_publisher_epoch;
    snapshot->publication_sequence = context->state_publication_sequence + 1U;
    snapshot->configuration_revision = context->configuration_revision;
    snapshot->calibration_revision = context->calibration_revision;
    snapshot->device_state_revision = context->device_state_revision;
    snapshot->activation_timestamp = activation_timestamp;
    snapshot->changed_fields = changed_fields;
    snapshot->center_frequency_hz = load_u64(rf + 8);
    snapshot->internal_sample_rate_hz = load_u32(rf + 16);
    snapshot->egress_sample_rate_hz = load_u32(rf + 20);
    snapshot->rf_bandwidth_hz = load_u32(rf + 24);
    snapshot->rx1_gain_mdb = (int32_t)load_u32(rf + 28);
    snapshot->rx2_gain_mdb = (int32_t)load_u32(rf + 32);
    snapshot->channel_mask = load_u16(rf + 36);
    snapshot->rx1_gain_mode = rf[38];
    snapshot->rx2_gain_mode = rf[39];
    snapshot->rf_flags = load_u32(rf + 44);
    /* Digital gain is not independently configurable in the current control
     * ABI, so the only truthful value is unity. */
    snapshot->digital_gain_q16_16 = INT32_C(65536);
    snapshot->temperature_mc = health.temperature_mc;
    snapshot->pll_lock_mask = health.pll_lock_mask;
    snapshot->device_flags = health.fault_flags;
    if (context->pipeline_config_valid) {
        const uint8_t *pipeline = (const uint8_t *)&context->pipeline_config;
        snapshot->flags |= NEPTUNE_STATE_SNAPSHOT_F_PIPELINE_VALID;
        snapshot->pipeline_enable_mask = load_u32(pipeline + 8);
        snapshot->pipeline_bypass_mask = load_u32(pipeline + 12);
        snapshot->output_product_mask = load_u32(pipeline + 16);
        snapshot->sample_format = pipeline[20];
        snapshot->normalization_strategy = pipeline[21];
        snapshot->headroom_bits = pipeline[22];
        snapshot->rounding_mode = pipeline[23];
        snapshot->fixed_shift = pipeline[24];
        snapshot->pipeline_revision = load_u32(pipeline + 36);
        snapshot->validity_policy = load_u32(pipeline + 40);
        snapshot->pipeline_flags = load_u32(pipeline + 44);
    }
    return 0;
}

int necp_publish_state_snapshot(necp_context *context,
                                uint64_t activation_timestamp,
                                uint64_t changed_fields,
                                uint32_t publication_flags)
{
    neptune_state_snapshot_v1 snapshot;
    int result;
    if (context == NULL) {
        return -EINVAL;
    }
    if (!context->state_publisher_enabled) {
        return 0;
    }
    if (context->state_publisher_faulted ||
        context->state_publication_sequence == UINT64_MAX) {
        return -EIO;
    }
    result = fill_snapshot(context, activation_timestamp, changed_fields,
                           publication_flags, &snapshot);
    if (result == 0) {
        result = neptune_state_snapshot_v1_publish_atomic(
            context->state_snapshot_path, &snapshot);
    }
    if (result != 0) {
        context->state_publisher_faulted = true;
        return result;
    }
    context->state_publication_sequence = snapshot.publication_sequence;
    return 0;
}

int necp_context_enable_state_publisher(necp_context *context,
                                        const char *snapshot_path)
{
    uint64_t activation_timestamp;
    size_t length;
    int result;
    if (context == NULL || snapshot_path == NULL || snapshot_path[0] == '\0' ||
        context->backend == NULL || context->backend->ops == NULL) {
        return -EINVAL;
    }
    length = strlen(snapshot_path);
    if (length >= sizeof(context->state_snapshot_path)) {
        return -ENAMETOOLONG;
    }
    memcpy(context->state_snapshot_path, snapshot_path, length + 1U);
    context->state_publisher_epoch = make_publisher_epoch(context);
    context->state_publication_sequence = 0U;
    context->state_publisher_faulted = false;
    context->state_publisher_enabled = true;
    if (!context->rf_config_valid) {
        if (unlink(snapshot_path) != 0 && errno != ENOENT) {
            context->state_publisher_enabled = false;
            context->state_snapshot_path[0] = '\0';
            return -errno;
        }
        return 0;
    }
    result = context->backend->ops->read_sample_counter(context->backend,
                                                        &activation_timestamp);
    if (result == 0) {
        result = necp_publish_state_snapshot(
            context, activation_timestamp, 0U,
            NEPTUNE_STATE_SNAPSHOT_F_INITIAL);
    }
    if (result != 0) {
        context->state_publisher_enabled = false;
        context->state_snapshot_path[0] = '\0';
    }
    return result;
}
