#define _POSIX_C_SOURCE 200809L

#include "neptune_data_service.h"

#include <errno.h>
#include <string.h>

static bool snapshot_semantics_equal(const neptune_state_snapshot_v1 *left,
                                     const neptune_state_snapshot_v1 *right)
{
    neptune_state_snapshot_v1 a = *left;
    neptune_state_snapshot_v1 b = *right;
    a.flags = 0U;
    b.flags = 0U;
    a.publisher_epoch = 0U;
    b.publisher_epoch = 0U;
    a.publication_sequence = 0U;
    b.publication_sequence = 0U;
    a.activation_timestamp = 0U;
    b.activation_timestamp = 0U;
    a.changed_fields = 0U;
    b.changed_fields = 0U;
    return memcmp(&a, &b, sizeof(a)) == 0;
}

static int snapshot_matches_profile(const nds_stream_profile *profile,
                                    const neptune_state_snapshot_v1 *wire)
{
    uint32_t product_bit;
    if (profile->packet_type >= 32U ||
        (profile->channel_mask & ~wire->channel_mask) != 0U ||
        (profile->sample_rate_hz != wire->internal_sample_rate_hz &&
         profile->sample_rate_hz != wire->egress_sample_rate_hz)) {
        return -EPROTO;
    }
    if ((wire->flags & NEPTUNE_STATE_SNAPSHOT_F_PIPELINE_VALID) == 0U) {
        return 0;
    }
    product_bit = UINT32_C(1) << profile->packet_type;
    return (wire->output_product_mask & product_bit) != 0U &&
                   wire->sample_format == profile->sample_format
               ? 0
               : -EPROTO;
}

static int convert_snapshot(const nds_stream_profile *profile,
                            const neptune_state_snapshot_v1 *wire,
                            nds_rf_snapshot *snapshot)
{
    if (snapshot_matches_profile(profile, wire) != 0) {
        return -EPROTO;
    }
    memset(snapshot, 0, sizeof(*snapshot));
    snapshot->device_state_revision = wire->device_state_revision;
    snapshot->calibration_revision = wire->calibration_revision;
    snapshot->activation_timestamp = wire->activation_timestamp;
    snapshot->state.center_frequency_hz = wire->center_frequency_hz;
    snapshot->state.sample_rate_hz = profile->sample_rate_hz;
    snapshot->state.rf_bandwidth_hz = wire->rf_bandwidth_hz;
    snapshot->state.rx1_gain_mdb = wire->rx1_gain_mdb;
    snapshot->state.rx2_gain_mdb = wire->rx2_gain_mdb;
    snapshot->state.digital_gain_q16_16 = wire->digital_gain_q16_16;
    snapshot->state.temperature_mc = wire->temperature_mc;
    snapshot->state.rx1_gain_mode = wire->rx1_gain_mode;
    snapshot->state.rx2_gain_mode = wire->rx2_gain_mode;
    snapshot->state.pll_lock_mask = wire->pll_lock_mask;
    snapshot->state.device_flags = wire->device_flags;
    snapshot->state.configuration_revision = wire->configuration_revision;
    snapshot->state.metadata_complete = true;
    return 0;
}

int nds_profile_load_state_snapshot(nds_stream_profile *profile,
                                    const char *snapshot_path)
{
    neptune_state_snapshot_v1 wire;
    nds_rf_snapshot snapshot;
    int result;
    if (profile == NULL || snapshot_path == NULL || snapshot_path[0] == '\0') {
        return -EINVAL;
    }
    result = neptune_state_snapshot_v1_read_file(snapshot_path, &wire);
    if (result == 0) {
        result = convert_snapshot(profile, &wire, &snapshot);
    }
    if (result == 0) {
        profile->initial_snapshot = snapshot;
        profile->state_snapshot_path = snapshot_path;
    }
    return result;
}

static int validate_transition(nds_service *service,
                               const neptune_state_snapshot_v1 *next,
                               bool *publisher_restart)
{
    const neptune_state_snapshot_v1 *previous = &service->state_source.snapshot;
    const bool restarted = next->publisher_epoch != previous->publisher_epoch;
    *publisher_restart = restarted;
    if (!restarted) {
        if (next->publication_sequence < previous->publication_sequence) {
            return -ESTALE;
        }
        if (next->publication_sequence == previous->publication_sequence) {
            return memcmp(previous, next, sizeof(*previous)) == 0 ? -EAGAIN
                                                                  : -EBADMSG;
        }
        if (previous->publication_sequence == UINT64_MAX) {
            return -EOVERFLOW;
        }
        if (next->publication_sequence != previous->publication_sequence + 1U) {
            return -EPIPE;
        }
    }
    if (next->configuration_revision < previous->configuration_revision ||
        next->device_state_revision < previous->device_state_revision ||
        next->calibration_revision < previous->calibration_revision) {
        return -ESTALE;
    }
    if (next->calibration_revision != previous->calibration_revision) {
        return -EPIPE;
    }
    if (next->configuration_revision == previous->configuration_revision) {
        return restarted && snapshot_semantics_equal(previous, next) ? 0
                                                                      : -EBADMSG;
    }
    if (previous->configuration_revision == UINT32_MAX ||
        next->configuration_revision != previous->configuration_revision + 1U ||
        next->activation_timestamp <= previous->activation_timestamp ||
        next->device_state_revision - previous->device_state_revision > 1U) {
        return -EPIPE;
    }
    if ((next->flags & NEPTUNE_STATE_SNAPSHOT_F_INITIAL) != 0U) {
        return -EPIPE;
    }
    if ((next->flags & NEPTUNE_STATE_SNAPSHOT_F_RF_CHANGE) != 0U) {
        if (next->device_state_revision != previous->device_state_revision + 1U) {
            return -EBADMSG;
        }
    } else if (next->device_state_revision != previous->device_state_revision) {
        return -EBADMSG;
    }
    return 1;
}

static int read_source(nds_service *service,
                       neptune_state_snapshot_v1 *wire,
                       neptune_state_snapshot_file_id *file_id)
{
    neptune_state_snapshot_file_id current;
    int result;
    result = neptune_state_snapshot_v1_file_identity(
        service->state_source.path, &current);
    if (result != 0) {
        return result;
    }
    if (service->state_source.have_snapshot &&
        memcmp(&service->state_source.file_id, &current, sizeof(current)) == 0) {
        return 0;
    }
    result = neptune_state_snapshot_v1_read_file_identified(
        service->state_source.path, wire, file_id);
    return result == 0 ? 1 : result;
}

int nds_service_poll_state_snapshot(nds_service *service)
{
    neptune_state_snapshot_v1 wire;
    neptune_state_snapshot_file_id file_id;
    nds_rf_snapshot converted;
    bool publisher_restart = false;
    int result;
    if (service == NULL) {
        return -EINVAL;
    }
    if (!service->state_source.enabled) {
        return 0;
    }
    result = read_source(service, &wire, &file_id);
    if (result <= 0) {
        if (result < 0) {
            ++service->counters.state_snapshot_errors;
        }
        return result;
    }
    if (!service->state_source.have_snapshot) {
        result = convert_snapshot(&service->profile, &wire, &converted);
        if (result == 0) {
            service->profile.initial_snapshot = converted;
            result = nds_service_add_rf_snapshot(service, &converted);
        }
    } else {
        result = validate_transition(service, &wire, &publisher_restart);
        if (result > 0) {
            result = convert_snapshot(&service->profile, &wire, &converted);
            if (result == 0) {
                result = nds_service_add_rf_snapshot(service, &converted);
            }
        }
    }
    if (result == -EPIPE) {
        ++service->counters.state_revision_gaps;
    } else if (result == -ESTALE || result == -EAGAIN) {
        ++service->counters.stale_state_snapshots;
    }
    if (result < 0 && result != -EAGAIN) {
        ++service->counters.state_snapshot_errors;
        return result;
    }
    if (result == -EAGAIN) {
        service->state_source.file_id = file_id;
        return 0;
    }
    service->state_source.snapshot = wire;
    service->state_source.file_id = file_id;
    service->state_source.have_snapshot = true;
    ++service->counters.state_snapshot_updates;
    if (publisher_restart) {
        ++service->counters.state_publisher_restarts;
        return 2;
    }
    return 1;
}
