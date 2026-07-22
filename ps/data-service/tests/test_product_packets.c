#include "neptune_data_service.h"

#include <errno.h>
#include <stdio.h>
#include <string.h>

#define ARRAY_SIZE(value) (sizeof(value) / sizeof((value)[0]))
#define DMA_VALID UINT32_C(1)
#define DMA_DISCONTINUITY UINT32_C(2)

static unsigned failures;

#define CHECK(expression)                                                        \
    do {                                                                         \
        if (!(expression)) {                                                     \
            (void)fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__,       \
                          __LINE__, #expression);                                 \
            ++failures;                                                          \
            return;                                                              \
        }                                                                        \
    } while (0)

static uint16_t get16(const uint8_t *value)
{
    return (uint16_t)value[0] | (uint16_t)((uint16_t)value[1] << 8);
}

static uint32_t get32(const uint8_t *value)
{
    return (uint32_t)value[0] | ((uint32_t)value[1] << 8) |
           ((uint32_t)value[2] << 16) | ((uint32_t)value[3] << 24);
}

static uint64_t get64(const uint8_t *value)
{
    return (uint64_t)get32(value) | ((uint64_t)get32(value + 4) << 32);
}

static const uint8_t *find_extension(const nds_packet *packet, uint16_t type)
{
    uint16_t count = get16(packet->prefix + 38);
    size_t offset = NEPTUNE_EDGE_DATA_HEADER_BYTES;
    uint16_t index;
    for (index = 0U; index < count; ++index) {
        size_t bytes;
        if (offset > packet->prefix_bytes ||
            packet->prefix_bytes - offset < NEPTUNE_EDGE_TYPED_HEADER_BYTES) {
            return NULL;
        }
        bytes = (size_t)get16(packet->prefix + offset + 2) * 4U;
        if (bytes < NEPTUNE_EDGE_TYPED_HEADER_BYTES ||
            bytes > packet->prefix_bytes - offset) {
            return NULL;
        }
        if (get16(packet->prefix + offset) == type) {
            return packet->prefix + offset;
        }
        offset += bytes;
    }
    return NULL;
}

static nds_rf_snapshot base_snapshot(void)
{
    nds_rf_snapshot snapshot;
    memset(&snapshot, 0, sizeof(snapshot));
    snapshot.device_state_revision = 4U;
    snapshot.calibration_revision = 3U;
    snapshot.activation_timestamp = UINT64_C(100000);
    snapshot.state.center_frequency_hz = UINT64_C(915000000);
    snapshot.state.sample_rate_hz = NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ;
    snapshot.state.rf_bandwidth_hz = UINT32_C(20000000);
    snapshot.state.rx1_gain_mdb = 30000;
    snapshot.state.rx2_gain_mdb = 31000;
    snapshot.state.digital_gain_q16_16 = INT32_C(65536);
    snapshot.state.temperature_mc = 42000;
    snapshot.state.pll_lock_mask = 3U;
    snapshot.state.configuration_revision = 2U;
    snapshot.state.metadata_complete = true;
    return snapshot;
}

static nds_dma_block base_product_block(uint32_t packet_type,
                                        uint32_t channel_mask,
                                        uint32_t sample_count,
                                        const uint8_t *payload,
                                        size_t payload_bytes)
{
    nds_dma_block block;
    memset(&block, 0, sizeof(block));
    block.flags = DMA_VALID;
    block.stream_id = 7U;
    block.packet_type = packet_type;
    block.channel_mask = channel_mask;
    block.sample_format = NEPTUNE_EDGE_SAMPLE_FORMAT_NONE;
    block.sample_count = sample_count;
    block.configuration_revision = 2U;
    block.calibration_revision = 3U;
    block.device_state_revision = 4U;
    block.source_sequence = 11U;
    block.sample_timestamp = UINT64_C(100000);
    block.output_sample_index = 0U;
    block.resampler_phase_numerator = 0U;
    block.payload = payload;
    block.payload_bytes = payload_bytes;
    (void)nds_product_record_v1_init(&block.product, packet_type);
    return block;
}

static nds_stream_profile profile_for(const nds_dma_block *block,
                                      const nds_rf_snapshot *snapshot)
{
    nds_stream_profile profile;
    memset(&profile, 0, sizeof(profile));
    profile.stream_id = block->stream_id;
    profile.packet_type = block->packet_type;
    profile.channel_mask = block->channel_mask;
    profile.sample_format = block->sample_format;
    profile.samples_per_packet = block->sample_count;
    profile.sample_rate_hz = snapshot->state.sample_rate_hz;
    profile.maximum_packet_rate_hz = 100U;
    profile.product = block->product;
    profile.destination.ipv4[0] = 192U;
    profile.destination.ipv4[1] = 0U;
    profile.destination.ipv4[2] = 2U;
    profile.destination.ipv4[3] = 1U;
    profile.destination.port = 50000U;
    profile.destination.mtu = 9000U;
    profile.initial_snapshot = *snapshot;
    profile.batch_size = 4U;
    return profile;
}

static void check_packet_common(const nds_packet *packet,
                                const nds_dma_block *block,
                                uint16_t required_extension)
{
    uint8_t copy[NDS_MAX_PREFIX_BYTES];
    CHECK(packet->prefix_bytes <= sizeof(copy));
    CHECK(memcmp(packet->prefix, "NEDP", 4) == 0);
    CHECK(packet->prefix[4] == NEPTUNE_EDGE_PROTOCOL_VERSION);
    CHECK(packet->prefix[5] * 4U == packet->prefix_bytes);
    CHECK(packet->prefix[6] == block->packet_type);
    CHECK(packet->prefix[7] == block->sample_format);
    CHECK(get32(packet->prefix + 12) == block->stream_id);
    CHECK(get64(packet->prefix + 24) == block->sample_timestamp);
    CHECK(get32(packet->prefix + 32) == block->sample_count);
    CHECK(get32(packet->prefix + 40) == block->payload_bytes);
    CHECK(find_extension(packet, NEPTUNE_EDGE_DATA_EXTENSION_RF_STATE) != NULL);
    CHECK(find_extension(packet, required_extension) != NULL);
    CHECK(find_extension(packet, NEPTUNE_EDGE_DATA_EXTENSION_PAYLOAD_CRC) !=
          NULL);
    memcpy(copy, packet->prefix, packet->prefix_bytes);
    memset(copy + 60, 0, 4);
    CHECK(neptune_edge_crc32c(copy, packet->prefix_bytes) ==
          get32(packet->prefix + 60));
}

static void test_fft_packet_and_profile(void)
{
    uint8_t payload[32] = {0};
    nds_rf_snapshot snapshot = base_snapshot();
    nds_dma_block block = base_product_block(
        NEPTUNE_EDGE_PACKET_TYPE_FFT, 1U, 256U, payload, sizeof(payload));
    neptune_product_fft_record_v1 *fft = &block.product.metadata.fft;
    nds_stream_profile profile;
    nds_packet packet;
    const uint8_t *extension;
    uint64_t wire_rate = 0U;
    fft->fft_size = 256U;
    fft->bin_count = 8U;
    fft->first_bin = -4;
    fft->window = NEPTUNE_EDGE_WINDOW_KIND_HANN;
    fft->encoding = NEPTUNE_EDGE_PRODUCT_ENCODING_COMPLEX_I16;
    fft->stage_shift = 3U;
    fft->center_offset_hz = -125000;
    fft->output_rate_hz = NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ;
    fft->block_exponent = -2;
    fft->overflow_count = 7U;
    CHECK(nds_build_packet(&block, &snapshot, 9U, 0U, 0U, 0U, 0U,
                           &packet) == 0);
    CHECK(packet.prefix_bytes == 208U);
    check_packet_common(&packet, &block,
                        NEPTUNE_EDGE_DATA_EXTENSION_FFT_METADATA);
    extension = find_extension(&packet, NEPTUNE_EDGE_DATA_EXTENSION_FFT_METADATA);
    CHECK(extension != NULL);
    CHECK(get32(extension + 8) == 256U);
    CHECK(get32(extension + 12) == 8U);
    CHECK((int32_t)get32(extension + 16) == -4);
    CHECK(extension[22] == NEPTUNE_EDGE_PRODUCT_ENCODING_COMPLEX_I16);
    CHECK((int16_t)get16(extension + 32) == -2);
    CHECK(get32(extension + 36) == 7U);
    profile = profile_for(&block, &snapshot);
    CHECK(nds_validate_profile(&profile, &wire_rate, NULL) == 0);
    CHECK(wire_rate > 0U && wire_rate < UINT64_C(1000000000));
    profile.maximum_packet_rate_hz = 0U;
    CHECK(nds_validate_profile(&profile, NULL, NULL) == -EINVAL);
}

static void test_stft_packet(void)
{
    uint8_t payload[32] = {0};
    nds_rf_snapshot snapshot = base_snapshot();
    nds_dma_block block = base_product_block(
        NEPTUNE_EDGE_PACKET_TYPE_STFT, 1U, 384U, payload, sizeof(payload));
    neptune_product_stft_record_v1 *stft = &block.product.metadata.stft;
    nds_stream_profile profile;
    nds_packet packet;
    const uint8_t *extension;
    stft->fft_size = 256U;
    stft->hop_size = 128U;
    stft->frame_count = 2U;
    stft->bin_count = 4U;
    stft->timestamp_reference = NEPTUNE_EDGE_TIMESTAMP_REFERENCE_FIRST_SAMPLE;
    stft->window = NEPTUNE_EDGE_WINDOW_KIND_BLACKMAN_HARRIS;
    stft->encoding = NEPTUNE_EDGE_PRODUCT_ENCODING_POWER_U32;
    stft->stage_shift = 2U;
    stft->output_rate_hz = NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ;
    stft->first_frame_timestamp = block.sample_timestamp;
    stft->overflow_count = 1U;
    CHECK(nds_build_packet(&block, &snapshot, 10U, 0U, 0U, 0U, 0U,
                           &packet) == 0);
    CHECK(packet.prefix_bytes == 216U);
    check_packet_common(&packet, &block,
                        NEPTUNE_EDGE_DATA_EXTENSION_STFT_METADATA);
    extension = find_extension(&packet, NEPTUNE_EDGE_DATA_EXTENSION_STFT_METADATA);
    CHECK(extension != NULL);
    CHECK(get32(extension + 12) == 128U);
    CHECK(get32(extension + 16) == 2U);
    CHECK(extension[24] == NEPTUNE_EDGE_TIMESTAMP_REFERENCE_FIRST_SAMPLE);
    CHECK(get64(extension + 32) == block.sample_timestamp);
    profile = profile_for(&block, &snapshot);
    CHECK(nds_validate_profile(&profile, NULL, NULL) == 0);
    stft->timestamp_reference = NEPTUNE_EDGE_TIMESTAMP_REFERENCE_CENTER_SAMPLE;
    CHECK(nds_build_packet(&block, &snapshot, 10U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);
    profile.product.metadata.stft.timestamp_reference =
        NEPTUNE_EDGE_TIMESTAMP_REFERENCE_CENTER_SAMPLE;
    CHECK(nds_validate_profile(&profile, NULL, NULL) == -EINVAL);
}

static void test_detector_packet(void)
{
    nds_rf_snapshot snapshot = base_snapshot();
    nds_dma_block block = base_product_block(
        NEPTUNE_EDGE_PACKET_TYPE_DETECTOR_EVENT, 1U, 0U, NULL, 0U);
    neptune_product_detector_record_v1 *detector =
        &block.product.metadata.detector;
    nds_stream_profile profile;
    nds_packet packet;
    const uint8_t *extension;
    detector->start_timestamp = block.sample_timestamp;
    detector->end_timestamp = block.sample_timestamp + 17U;
    detector->frequency_hz = INT64_C(915125000);
    detector->detector_id = 4U;
    detector->detector_revision = 9U;
    detector->magnitude_q16_16 = 77U << 16;
    detector->duration_samples = 17U;
    detector->event_kind = NEPTUNE_EDGE_DETECTOR_EVENT_KIND_PULSE;
    detector->channel = 0U;
    detector->event_flags = 5U;
    CHECK(nds_build_packet(&block, &snapshot, 11U, 0U, 0U, 0U, 0U,
                           &packet) == 0);
    CHECK(packet.prefix_bytes == 220U);
    CHECK(packet.payload == NULL && packet.payload_bytes == 0U);
    check_packet_common(&packet, &block,
                        NEPTUNE_EDGE_DATA_EXTENSION_DETECTOR_EVENT);
    extension = find_extension(&packet, NEPTUNE_EDGE_DATA_EXTENSION_DETECTOR_EVENT);
    CHECK(extension != NULL);
    CHECK(get32(extension + 8) == 4U);
    CHECK(get16(extension + 16) == NEPTUNE_EDGE_DETECTOR_EVENT_KIND_PULSE);
    CHECK(get64(extension + 36) == block.sample_timestamp);
    profile = profile_for(&block, &snapshot);
    CHECK(nds_validate_profile(&profile, NULL, NULL) == 0);
}

static void test_trigger_packet_max_prefix(void)
{
    uint8_t payload[2] = {0x81U, 0x7fU};
    nds_rf_snapshot snapshot = base_snapshot();
    nds_dma_block block = base_product_block(
        NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE, 1U, 1U, payload,
        sizeof(payload));
    neptune_product_trigger_record_v1 *trigger =
        &block.product.metadata.trigger;
    nds_stream_profile profile;
    nds_packet packet;
    const uint8_t *extension;
    snapshot.state.sample_rate_hz = NEPTUNE_EDGE_INTERNAL_SAMPLE_RATE_HZ;
    block.flags |= DMA_DISCONTINUITY;
    block.discontinuity_revision = 2U;
    block.sample_format = NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF;
    block.quantization_exponent = 2;
    block.block_rms_q16_16 = 10U << 16;
    block.block_peak_q16_16 = 12U << 16;
    block.calibration_revision = 0U;
    block.sample_timestamp = UINT64_C(100004);
    trigger->trigger_timestamp = UINT64_C(100002);
    trigger->first_timestamp = UINT64_C(100000);
    trigger->capture_id = 12U;
    trigger->segment_index = 2U;
    trigger->segment_count = 3U;
    trigger->pre_trigger_samples = 2U;
    trigger->post_trigger_samples = 2U;
    trigger->capture_flags = 0xa5U;
    trigger->trigger_source = NEPTUNE_EDGE_TRIGGER_SOURCE_DETECTOR;
    trigger->capture_format = NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF;
    trigger->capture_channel_mask = 1U;
    trigger->segment_sample_offset = 4U;
    CHECK(nds_build_packet(&block, &snapshot, 12U, 0U, 0U, 0U, 0U,
                           &packet) == 0);
    CHECK(packet.prefix_bytes == NDS_MAX_PREFIX_BYTES);
    CHECK(get16(packet.prefix + 38) == 6U);
    CHECK((get32(packet.prefix + 8) & NEPTUNE_EDGE_DATA_FLAG_END_OF_BURST) != 0U);
    check_packet_common(&packet, &block,
                        NEPTUNE_EDGE_DATA_EXTENSION_TRIGGER_CAPTURE);
    extension = find_extension(&packet,
                               NEPTUNE_EDGE_DATA_EXTENSION_TRIGGER_CAPTURE);
    CHECK(extension != NULL);
    CHECK(get32(extension + 8) == 12U);
    CHECK(get32(extension + 12) == 2U);
    CHECK(get32(extension + 16) == 3U);
    CHECK(extension[22] == NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF);
    CHECK(get64(extension + 24) == UINT64_C(100002));
    CHECK(get64(extension + 32) == UINT64_C(100000));
    profile = profile_for(&block, &snapshot);
    CHECK(nds_validate_profile(&profile, NULL, NULL) == 0);
}

static void test_trigger_geometry_rejections(void)
{
    uint8_t payload[8] = {0};
    nds_rf_snapshot snapshot = base_snapshot();
    nds_dma_block valid = base_product_block(
        NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE, 1U, 2U, payload, 4U);
    neptune_product_trigger_record_v1 *trigger =
        &valid.product.metadata.trigger;
    nds_dma_block block;
    nds_stream_profile profile;
    nds_packet packet;

    snapshot.state.sample_rate_hz = NEPTUNE_EDGE_INTERNAL_SAMPLE_RATE_HZ;
    valid.sample_format = NEPTUNE_EDGE_SAMPLE_FORMAT_S8;
    valid.sample_timestamp = UINT64_C(100000);
    valid.calibration_revision = 0U;
    trigger->trigger_timestamp = UINT64_C(100002);
    trigger->first_timestamp = UINT64_C(100000);
    trigger->capture_id = 3U;
    trigger->segment_index = 0U;
    trigger->segment_count = 3U;
    trigger->pre_trigger_samples = 2U;
    trigger->post_trigger_samples = 2U;
    trigger->trigger_source = NEPTUNE_EDGE_TRIGGER_SOURCE_SOFTWARE;
    trigger->capture_format = NEPTUNE_EDGE_SAMPLE_FORMAT_S8;
    trigger->capture_channel_mask = 1U;
    trigger->segment_sample_offset = 0U;
    CHECK(nds_build_packet(&valid, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == 0);
    profile = profile_for(&valid, &snapshot);
    CHECK(nds_validate_profile(&profile, NULL, NULL) == 0);
    block = valid;
    block.product.metadata.trigger.segment_count++;
    CHECK(nds_product_record_v1_matches_profile(&valid.product,
                                                &block.product) == -EPROTO);
    block = valid;
    block.product.metadata.trigger.segment_index++;
    block.product.metadata.trigger.segment_sample_offset = 1U;
    CHECK(nds_product_record_v1_matches_profile(&valid.product,
                                                &block.product) == 0);

    block = valid;
    block.product.metadata.trigger.pre_trigger_samples = UINT32_MAX - 1U;
    block.product.metadata.trigger.post_trigger_samples = 0U;
    block.product.metadata.trigger.trigger_timestamp =
        block.product.metadata.trigger.first_timestamp + UINT32_MAX - 1U;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == 0);

    block = valid;
    block.product.metadata.trigger.first_timestamp = UINT64_MAX - 4U;
    block.product.metadata.trigger.trigger_timestamp = UINT64_MAX - 2U;
    block.sample_timestamp = UINT64_MAX - 4U;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == 0);

    block = valid;
    block.product.metadata.trigger.pre_trigger_samples = UINT32_MAX;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == -EOVERFLOW);
    profile.product = block.product;
    CHECK(nds_validate_profile(&profile, NULL, NULL) == -EOVERFLOW);

    block = valid;
    block.product.metadata.trigger.first_timestamp = UINT64_MAX - 3U;
    block.product.metadata.trigger.trigger_timestamp = UINT64_MAX - 1U;
    block.sample_timestamp = UINT64_MAX - 3U;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == -EOVERFLOW);

    block = valid;
    block.product.metadata.trigger.trigger_timestamp++;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);

    block = valid;
    block.product.metadata.trigger.segment_index = 1U;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);

    block = valid;
    block.product.metadata.trigger.segment_sample_offset = 1U;
    block.sample_timestamp++;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);

    block = valid;
    block.sample_timestamp++;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);

    block = valid;
    block.product.metadata.trigger.segment_count = 6U;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);

    block = valid;
    block.product.metadata.trigger.segment_count = 5U;
    block.sample_count = 2U;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);

    block = valid;
    block.product.metadata.trigger.segment_index = 2U;
    block.product.metadata.trigger.segment_sample_offset = 4U;
    block.sample_timestamp = UINT64_C(100004);
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);

    block = valid;
    block.product.metadata.trigger.segment_index = 2U;
    block.product.metadata.trigger.segment_sample_offset = 3U;
    block.sample_timestamp = UINT64_C(100003);
    block.sample_count = 1U;
    block.payload_bytes = 2U;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);

    block = valid;
    block.product.metadata.trigger.segment_index = 2U;
    block.product.metadata.trigger.segment_sample_offset = 3U;
    block.sample_timestamp = UINT64_C(100003);
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == 0);
    CHECK((get32(packet.prefix + 8) & NEPTUNE_EDGE_DATA_FLAG_END_OF_BURST) !=
          0U);

    block = valid;
    block.product.metadata.trigger.segment_index = 1U;
    block.product.metadata.trigger.segment_sample_offset = 2U;
    block.sample_timestamp = UINT64_C(100002);
    block.sample_count = 3U;
    block.payload_bytes = 6U;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);

    snapshot.state.sample_rate_hz = NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ;
    block = valid;
    CHECK(nds_build_packet(&block, &snapshot, 1U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);
    profile = profile_for(&valid, &snapshot);
    CHECK(nds_validate_profile(&profile, NULL, NULL) == -EINVAL);
}

static void test_dual_channel_packet(void)
{
    uint8_t payload[32] = {0};
    nds_rf_snapshot snapshot = base_snapshot();
    nds_dma_block block = base_product_block(
        NEPTUNE_EDGE_PACKET_TYPE_DUAL_CHANNEL_PRODUCT, 3U, 256U, payload,
        sizeof(payload));
    neptune_product_dual_channel_record_v1 *dual =
        &block.product.metadata.dual_channel;
    nds_stream_profile profile;
    nds_packet packet;
    const uint8_t *extension;
    dual->reference_timestamp = block.sample_timestamp;
    dual->fft_size = 256U;
    dual->element_count = 4U;
    dual->averaging_count = 8U;
    dual->rx1_scale_q16_16 = INT32_C(65536);
    dual->rx2_scale_q16_16 = INT32_C(65536);
    dual->product_kind =
        NEPTUNE_EDGE_DUAL_CHANNEL_PRODUCT_KIND_CROSS_SPECTRUM;
    dual->encoding = NEPTUNE_EDGE_PRODUCT_ENCODING_CROSS_COMPLEX_I32;
    CHECK(nds_build_packet(&block, &snapshot, 13U, 0U, 0U, 0U, 0U,
                           &packet) == 0);
    CHECK(packet.prefix_bytes == 208U);
    check_packet_common(&packet, &block,
                        NEPTUNE_EDGE_DATA_EXTENSION_DUAL_CHANNEL_PRODUCT);
    extension = find_extension(
        &packet, NEPTUNE_EDGE_DATA_EXTENSION_DUAL_CHANNEL_PRODUCT);
    CHECK(extension != NULL);
    CHECK(get16(extension + 8) ==
          NEPTUNE_EDGE_DUAL_CHANNEL_PRODUCT_KIND_CROSS_SPECTRUM);
    CHECK(extension[10] == NEPTUNE_EDGE_PRODUCT_ENCODING_CROSS_COMPLEX_I32);
    CHECK(get32(extension + 16) == 4U);
    CHECK(get64(extension + 32) == block.sample_timestamp);
    profile = profile_for(&block, &snapshot);
    CHECK(nds_validate_profile(&profile, NULL, NULL) == 0);
}

static void test_fail_closed_records(void)
{
    uint8_t payload[32] = {0};
    nds_rf_snapshot snapshot = base_snapshot();
    nds_dma_block valid = base_product_block(
        NEPTUNE_EDGE_PACKET_TYPE_FFT, 1U, 256U, payload, sizeof(payload));
    nds_dma_block block;
    neptune_product_record_v1 profile_record;
    neptune_product_record_v1 instance_record;
    nds_packet packet;
    valid.product.metadata.fft.fft_size = 256U;
    valid.product.metadata.fft.bin_count = 8U;
    valid.product.metadata.fft.window = NEPTUNE_EDGE_WINDOW_KIND_HANN;
    valid.product.metadata.fft.encoding =
        NEPTUNE_EDGE_PRODUCT_ENCODING_COMPLEX_I16;
    valid.product.metadata.fft.output_rate_hz =
        NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ;

    profile_record = valid.product;
    instance_record = profile_record;
    instance_record.metadata.fft.block_exponent = 7;
    instance_record.metadata.fft.overflow_count = 99U;
    CHECK(nds_product_record_v1_matches_profile(&profile_record,
                                                &instance_record) == 0);
    instance_record.metadata.fft.bin_count++;
    CHECK(nds_product_record_v1_matches_profile(&profile_record,
                                                &instance_record) == -EPROTO);
    instance_record = profile_record;
    instance_record.abi_minor++;
    CHECK(nds_product_record_v1_matches_profile(&profile_record,
                                                &instance_record) ==
          -EPROTONOSUPPORT);
    instance_record = profile_record;
    instance_record.metadata.fft.reserved[0] = 1U;
    CHECK(nds_product_record_v1_matches_profile(&profile_record,
                                                &instance_record) == -EINVAL);
    CHECK(nds_product_record_v1_matches_profile(NULL, &instance_record) ==
          -EINVAL);

    CHECK(nds_product_record_v1_init(NULL, NEPTUNE_EDGE_PACKET_TYPE_FFT) ==
          -EINVAL);
    CHECK(nds_product_record_v1_init(&block.product,
                                     NEPTUNE_EDGE_PACKET_TYPE_STATUS_SNAPSHOT) ==
          -EINVAL);
    block = valid;
    block.product.struct_size--;
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EPROTONOSUPPORT);
    block = valid;
    memset(&block.product, 0, sizeof(block.product));
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EPROTONOSUPPORT);
    block = valid;
    block.product.metadata.fft.reserved[2] = 1U;
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);
    block = valid;
    block.sample_format = NEPTUNE_EDGE_SAMPLE_FORMAT_S16;
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);
    block = valid;
    block.sample_count = 255U;
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);
    block = valid;
    block.payload_bytes--;
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EMSGSIZE);
    block = valid;
    block.calibration_revision = 99U;
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);
    block = valid;
    block.block_peak_q16_16 = 1U;
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);
    block = valid;
    block.quantization_exponent = 1;
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);

    block = valid;
    block.packet_type = NEPTUNE_EDGE_PACKET_TYPE_NORMALIZED_IQ;
    block.sample_format = NEPTUNE_EDGE_SAMPLE_FORMAT_S8;
    block.sample_count = 16U;
    block.payload_bytes = sizeof(payload);
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);
}

static void test_product_specific_mismatches(void)
{
    uint8_t payload[32] = {0};
    nds_rf_snapshot snapshot = base_snapshot();
    nds_dma_block block = base_product_block(
        NEPTUNE_EDGE_PACKET_TYPE_STFT, 1U, 384U, payload, sizeof(payload));
    nds_packet packet;
    block.product.metadata.stft.fft_size = 256U;
    block.product.metadata.stft.hop_size = 128U;
    block.product.metadata.stft.frame_count = 2U;
    block.product.metadata.stft.bin_count = 4U;
    block.product.metadata.stft.window = NEPTUNE_EDGE_WINDOW_KIND_HANN;
    block.product.metadata.stft.encoding = NEPTUNE_EDGE_PRODUCT_ENCODING_POWER_U32;
    block.product.metadata.stft.output_rate_hz =
        NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ;
    block.product.metadata.stft.first_frame_timestamp = block.sample_timestamp + 1U;
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);

    block = base_product_block(NEPTUNE_EDGE_PACKET_TYPE_DETECTOR_EVENT, 1U, 0U,
                               payload, 1U);
    block.product.metadata.detector.start_timestamp = block.sample_timestamp;
    block.product.metadata.detector.end_timestamp = block.sample_timestamp;
    block.product.metadata.detector.detector_id = 1U;
    block.product.metadata.detector.detector_revision = 1U;
    block.product.metadata.detector.event_kind =
        NEPTUNE_EDGE_DETECTOR_EVENT_KIND_PEAK;
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EMSGSIZE);

    block = base_product_block(NEPTUNE_EDGE_PACKET_TYPE_DUAL_CHANNEL_PRODUCT,
                               1U, 256U, payload, sizeof(payload));
    block.product.metadata.dual_channel.reference_timestamp =
        block.sample_timestamp;
    block.product.metadata.dual_channel.fft_size = 256U;
    block.product.metadata.dual_channel.element_count = 4U;
    block.product.metadata.dual_channel.averaging_count = 1U;
    block.product.metadata.dual_channel.rx1_scale_q16_16 = 65536;
    block.product.metadata.dual_channel.rx2_scale_q16_16 = 65536;
    block.product.metadata.dual_channel.product_kind =
        NEPTUNE_EDGE_DUAL_CHANNEL_PRODUCT_KIND_CROSS_SPECTRUM;
    block.product.metadata.dual_channel.encoding =
        NEPTUNE_EDGE_PRODUCT_ENCODING_CROSS_COMPLEX_I32;
    CHECK(nds_build_packet(&block, &snapshot, 0U, 0U, 0U, 0U, 0U,
                           &packet) == -EINVAL);
}

int main(void)
{
    void (*const tests[])(void) = {
        test_fft_packet_and_profile,
        test_stft_packet,
        test_detector_packet,
        test_trigger_packet_max_prefix,
        test_trigger_geometry_rejections,
        test_dual_channel_packet,
        test_fail_closed_records,
        test_product_specific_mismatches,
    };
    size_t index;
    for (index = 0U; index < ARRAY_SIZE(tests); ++index) {
        tests[index]();
    }
    if (failures != 0U) {
        (void)fprintf(stderr, "%u product packet tests failed\n", failures);
        return 1;
    }
    (void)printf("product packet tests: %zu PASS\n", ARRAY_SIZE(tests));
    return 0;
}
