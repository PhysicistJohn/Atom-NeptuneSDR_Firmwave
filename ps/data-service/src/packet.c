#include "neptune_data_service.h"

#include <arpa/inet.h>
#include <errno.h>
#include <limits.h>
#include <string.h>

#define DMA_F_VALID (1U << 0)
#define DMA_F_DISCONTINUITY (1U << 1)
#define DMA_F_OVERFLOW (1U << 2)
#define DMA_F_RETUNE (1U << 3)
#define DMA_F_RESTART (1U << 4)
#define DMA_F_INTERFACE_FAULT (1U << 5)
#define DMA_F_DMA_FAULT (1U << 6)
#define DMA_F_FIFO_FAULT (1U << 7)
#define DMA_F_CLIPPED (1U << 8)
#define DMA_F_CONFIGURATION_CHANGE (1U << 9)
#define DMA_F_CALIBRATION_CHANGE (1U << 10)
#define DMA_F_DEVICE_STATE_CHANGE (1U << 11)
#define DMA_F_TIMESTAMP_RESET (1U << 12)
#define DMA_F_KNOWN_MASK ((1U << 13) - 1U)

_Static_assert(
    NDS_MAX_IQ_PREFIX_BYTES ==
        NEPTUNE_EDGE_DATA_HEADER_BYTES +
            sizeof(neptune_edge_data_rf_state_v1) +
            sizeof(neptune_edge_data_quantization_v1) +
            sizeof(neptune_edge_data_resampler_state_v1) +
            sizeof(neptune_edge_data_discontinuity_v1) +
            sizeof(neptune_edge_data_block_stats_v1) +
            sizeof(neptune_edge_data_payload_crc_v1),
    "NDS_MAX_IQ_PREFIX_BYTES must cover the canonical IQ extensions");
_Static_assert(
    NDS_MAX_PREFIX_BYTES ==
        NEPTUNE_EDGE_DATA_HEADER_BYTES +
            sizeof(neptune_edge_data_rf_state_v1) +
            sizeof(neptune_edge_data_quantization_v1) +
            sizeof(neptune_edge_data_discontinuity_v1) +
            sizeof(neptune_edge_data_block_stats_v1) +
            sizeof(neptune_edge_data_trigger_capture_v1) +
            sizeof(neptune_edge_data_payload_crc_v1),
    "NDS_MAX_PREFIX_BYTES must cover triggered S8BF IQ metadata");

static void put16(uint8_t *value, uint16_t number)
{
    value[0] = (uint8_t)number;
    value[1] = (uint8_t)(number >> 8);
}

static void put32(uint8_t *value, uint32_t number)
{
    value[0] = (uint8_t)number;
    value[1] = (uint8_t)(number >> 8);
    value[2] = (uint8_t)(number >> 16);
    value[3] = (uint8_t)(number >> 24);
}

static void put64(uint8_t *value, uint64_t number)
{
    put32(value, (uint32_t)number);
    put32(value + 4, (uint32_t)(number >> 32));
}

static unsigned channel_count(uint32_t mask)
{
    return (mask & 1U) + ((mask >> 1) & 1U);
}

static bool is_product_packet(uint32_t packet_type)
{
    return packet_type == NEPTUNE_EDGE_PACKET_TYPE_FFT ||
           packet_type == NEPTUNE_EDGE_PACKET_TYPE_STFT ||
           packet_type == NEPTUNE_EDGE_PACKET_TYPE_DETECTOR_EVENT ||
           packet_type == NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE ||
           packet_type == NEPTUNE_EDGE_PACKET_TYPE_DUAL_CHANNEL_PRODUCT;
}

static bool is_regular_iq_packet(uint32_t packet_type)
{
    return packet_type == NEPTUNE_EDGE_PACKET_TYPE_RAW_IQ ||
           packet_type == NEPTUNE_EDGE_PACKET_TYPE_CALIBRATED_IQ ||
           packet_type == NEPTUNE_EDGE_PACKET_TYPE_NORMALIZED_IQ;
}

static bool is_iq_packet(uint32_t packet_type)
{
    return is_regular_iq_packet(packet_type) ||
           packet_type == NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE;
}

static bool bytes_are_zero(const void *value, size_t length)
{
    const uint8_t *bytes = (const uint8_t *)value;
    size_t index;
    for (index = 0U; index < length; ++index) {
        if (bytes[index] != 0U) {
            return false;
        }
    }
    return true;
}

static int multiply_size(size_t left, size_t right, size_t *result)
{
    if (right != 0U && left > SIZE_MAX / right) {
        return -EOVERFLOW;
    }
    *result = left * right;
    return 0;
}

static unsigned product_encoding_width(uint8_t encoding)
{
    switch (encoding) {
    case NEPTUNE_EDGE_PRODUCT_ENCODING_COMPLEX_I16:
    case NEPTUNE_EDGE_PRODUCT_ENCODING_POWER_U32:
        return 4U;
    case NEPTUNE_EDGE_PRODUCT_ENCODING_LOG_POWER_I16_Q8_8:
        return 2U;
    case NEPTUNE_EDGE_PRODUCT_ENCODING_COMPACT_TILE_U8:
        return 1U;
    case NEPTUNE_EDGE_PRODUCT_ENCODING_CROSS_COMPLEX_I32:
        return 8U;
    default:
        return 0U;
    }
}

static bool supported_fft_size(uint32_t fft_size)
{
    return fft_size == 256U || fft_size == 512U || fft_size == 1024U ||
           fft_size == 2048U || fft_size == 4096U;
}

int nds_product_record_v1_init(neptune_product_record_v1 *record,
                               uint32_t packet_type)
{
    if (record == NULL || !is_product_packet(packet_type)) {
        return -EINVAL;
    }
    memset(record, 0, sizeof(*record));
    record->struct_size = sizeof(*record);
    record->abi_major = NEPTUNE_PRODUCT_RECORD_ABI_MAJOR;
    record->abi_minor = NEPTUNE_PRODUCT_RECORD_ABI_MINOR;
    record->packet_type = packet_type;
    record->metadata_bytes = sizeof(record->metadata);
    return 0;
}

static unsigned bytes_per_channel_sample(uint32_t format)
{
    switch (format) {
    case NEPTUNE_EDGE_SAMPLE_FORMAT_S16:
        return 4U;
    case NEPTUNE_EDGE_SAMPLE_FORMAT_S12P:
        return 3U;
    case NEPTUNE_EDGE_SAMPLE_FORMAT_S8:
    case NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF:
        return 2U;
    default:
        return 0U;
    }
}

static size_t statistics_extension_bytes(uint32_t format)
{
    return sizeof(neptune_edge_data_block_stats_v1) +
           (format == NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF
                ? sizeof(neptune_edge_data_quantization_v1)
                : 0U);
}

static int validate_product_format(uint32_t packet_type, uint32_t format)
{
    if (packet_type == NEPTUNE_EDGE_PACKET_TYPE_RAW_IQ) {
        return format == NEPTUNE_EDGE_SAMPLE_FORMAT_S16 ||
                       format == NEPTUNE_EDGE_SAMPLE_FORMAT_S12P
                   ? 0
                   : -EINVAL;
    }
    if (packet_type == NEPTUNE_EDGE_PACKET_TYPE_CALIBRATED_IQ) {
        return format == NEPTUNE_EDGE_SAMPLE_FORMAT_S16 ||
                       format == NEPTUNE_EDGE_SAMPLE_FORMAT_S12P
                   ? 0
                   : -EINVAL;
    }
    if (packet_type == NEPTUNE_EDGE_PACKET_TYPE_NORMALIZED_IQ) {
        return format == NEPTUNE_EDGE_SAMPLE_FORMAT_S8 ||
                       format == NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF
                   ? 0
                   : -EINVAL;
    }
    if (packet_type == NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE) {
        return format >= NEPTUNE_EDGE_SAMPLE_FORMAT_S16 &&
                       format <= NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF
                   ? 0
                   : -EINVAL;
    }
    if (packet_type == NEPTUNE_EDGE_PACKET_TYPE_FFT ||
        packet_type == NEPTUNE_EDGE_PACKET_TYPE_STFT ||
        packet_type == NEPTUNE_EDGE_PACKET_TYPE_DETECTOR_EVENT ||
        packet_type == NEPTUNE_EDGE_PACKET_TYPE_DUAL_CHANNEL_PRODUCT) {
        return format == NEPTUNE_EDGE_SAMPLE_FORMAT_NONE ? 0 : -EINVAL;
    }
    return -ENOTSUP;
}

static int validate_product_rate(uint32_t packet_type, uint32_t sample_rate_hz)
{
    if (packet_type == NEPTUNE_EDGE_PACKET_TYPE_RAW_IQ) {
        return sample_rate_hz == NEPTUNE_EDGE_INTERNAL_SAMPLE_RATE_HZ
                   ? 0
                   : -EINVAL;
    }
    if (packet_type == NEPTUNE_EDGE_PACKET_TYPE_NORMALIZED_IQ) {
        return sample_rate_hz == NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ
                   ? 0
                   : -EINVAL;
    }
    if (packet_type == NEPTUNE_EDGE_PACKET_TYPE_CALIBRATED_IQ) {
        return sample_rate_hz == NEPTUNE_EDGE_INTERNAL_SAMPLE_RATE_HZ ||
                       sample_rate_hz == NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ
                   ? 0
                   : -EINVAL;
    }
    if (packet_type == NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE) {
        return sample_rate_hz == NEPTUNE_EDGE_INTERNAL_SAMPLE_RATE_HZ
                   ? 0
                   : -EINVAL;
    }
    if (is_product_packet(packet_type)) {
        return sample_rate_hz == NEPTUNE_EDGE_INTERNAL_SAMPLE_RATE_HZ ||
                       sample_rate_hz == NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ
                   ? 0
                   : -EINVAL;
    }
    return -ENOTSUP;
}

static int validate_record_header(const neptune_product_record_v1 *record,
                                  uint32_t packet_type)
{
    if (!is_product_packet(packet_type)) {
        return bytes_are_zero(record, sizeof(*record)) ? 0 : -EINVAL;
    }
    return record->struct_size == sizeof(*record) &&
                   record->abi_major == NEPTUNE_PRODUCT_RECORD_ABI_MAJOR &&
                   record->abi_minor == NEPTUNE_PRODUCT_RECORD_ABI_MINOR &&
                   record->packet_type == packet_type &&
                   record->metadata_bytes == sizeof(record->metadata) &&
                   record->flags == 0U && record->reserved == 0U
               ? 0
               : -EPROTONOSUPPORT;
}

static bool product_record_reserved_zero(
    const neptune_product_record_v1 *record)
{
    switch (record->packet_type) {
    case NEPTUNE_EDGE_PACKET_TYPE_FFT:
        return record->metadata.fft.reserved16 == 0U &&
               bytes_are_zero(record->metadata.fft.reserved,
                              sizeof(record->metadata.fft.reserved));
    case NEPTUNE_EDGE_PACKET_TYPE_STFT:
        return bytes_are_zero(record->metadata.stft.reserved,
                              sizeof(record->metadata.stft.reserved));
    case NEPTUNE_EDGE_PACKET_TYPE_DETECTOR_EVENT:
        return record->metadata.detector.reserved == 0U;
    case NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE:
        return true;
    case NEPTUNE_EDGE_PACKET_TYPE_DUAL_CHANNEL_PRODUCT:
        return record->metadata.dual_channel.reserved8 == 0U &&
               bytes_are_zero(record->metadata.dual_channel.reserved,
                              sizeof(record->metadata.dual_channel.reserved));
    default:
        return false;
    }
}

int nds_product_record_v1_matches_profile(
    const neptune_product_record_v1 *profile,
    const neptune_product_record_v1 *instance)
{
    uint32_t packet_type;
    if (profile == NULL || instance == NULL) {
        return -EINVAL;
    }
    packet_type = profile->packet_type;
    if (!is_product_packet(packet_type) ||
        validate_record_header(profile, packet_type) != 0 ||
        validate_record_header(instance, packet_type) != 0) {
        return -EPROTONOSUPPORT;
    }
    if (!product_record_reserved_zero(profile) ||
        !product_record_reserved_zero(instance)) {
        return -EINVAL;
    }
    switch (packet_type) {
    case NEPTUNE_EDGE_PACKET_TYPE_FFT: {
        const neptune_product_fft_record_v1 *expected = &profile->metadata.fft;
        const neptune_product_fft_record_v1 *observed = &instance->metadata.fft;
        return expected->fft_size == observed->fft_size &&
                       expected->bin_count == observed->bin_count &&
                       expected->first_bin == observed->first_bin &&
                       expected->window == observed->window &&
                       expected->encoding == observed->encoding &&
                       expected->stage_shift == observed->stage_shift &&
                       expected->center_offset_hz == observed->center_offset_hz &&
                       expected->output_rate_hz == observed->output_rate_hz
                   ? 0
                   : -EPROTO;
    }
    case NEPTUNE_EDGE_PACKET_TYPE_STFT: {
        const neptune_product_stft_record_v1 *expected = &profile->metadata.stft;
        const neptune_product_stft_record_v1 *observed = &instance->metadata.stft;
        return expected->fft_size == observed->fft_size &&
                       expected->hop_size == observed->hop_size &&
                       expected->frame_count == observed->frame_count &&
                       expected->bin_count == observed->bin_count &&
                       expected->timestamp_reference ==
                           observed->timestamp_reference &&
                       expected->window == observed->window &&
                       expected->encoding == observed->encoding &&
                       expected->stage_shift == observed->stage_shift &&
                       expected->output_rate_hz == observed->output_rate_hz
                   ? 0
                   : -EPROTO;
    }
    case NEPTUNE_EDGE_PACKET_TYPE_DETECTOR_EVENT: {
        const neptune_product_detector_record_v1 *expected =
            &profile->metadata.detector;
        const neptune_product_detector_record_v1 *observed =
            &instance->metadata.detector;
        return expected->detector_id == observed->detector_id &&
                       expected->detector_revision ==
                           observed->detector_revision &&
                       expected->event_kind == observed->event_kind &&
                       expected->channel == observed->channel
                   ? 0
                   : -EPROTO;
    }
    case NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE: {
        const neptune_product_trigger_record_v1 *expected =
            &profile->metadata.trigger;
        const neptune_product_trigger_record_v1 *observed =
            &instance->metadata.trigger;
        return expected->trigger_source == observed->trigger_source &&
                       expected->capture_format == observed->capture_format &&
                       expected->capture_channel_mask ==
                           observed->capture_channel_mask &&
                       expected->segment_count == observed->segment_count &&
                       expected->pre_trigger_samples ==
                           observed->pre_trigger_samples &&
                       expected->post_trigger_samples ==
                           observed->post_trigger_samples
                   ? 0
                   : -EPROTO;
    }
    case NEPTUNE_EDGE_PACKET_TYPE_DUAL_CHANNEL_PRODUCT: {
        const neptune_product_dual_channel_record_v1 *expected =
            &profile->metadata.dual_channel;
        const neptune_product_dual_channel_record_v1 *observed =
            &instance->metadata.dual_channel;
        return expected->product_kind == observed->product_kind &&
                       expected->encoding == observed->encoding &&
                       expected->fft_size == observed->fft_size &&
                       expected->element_count == observed->element_count &&
                       expected->averaging_count == observed->averaging_count &&
                       expected->rx1_scale_q16_16 == observed->rx1_scale_q16_16 &&
                       expected->rx2_scale_q16_16 == observed->rx2_scale_q16_16
                   ? 0
                   : -EPROTO;
    }
    default:
        return -ENOTSUP;
    }
}

static int validate_product_record(const neptune_product_record_v1 *record,
                                   uint32_t packet_type,
                                   uint32_t channel_mask,
                                   uint32_t sample_format,
                                   uint32_t sample_count,
                                   uint32_t sample_rate_hz,
                                   uint64_t sample_timestamp,
                                   size_t supplied_payload_bytes,
                                   bool packet_instance,
                                   size_t *required_payload_bytes)
{
    size_t expected = 0U;
    size_t elements;
    unsigned width;
    unsigned channels = channel_count(channel_mask);
    int result = validate_record_header(record, packet_type);
    if (result != 0 || !is_product_packet(packet_type)) {
        if (required_payload_bytes != NULL) {
            *required_payload_bytes = 0U;
        }
        return result;
    }
    switch (packet_type) {
    case NEPTUNE_EDGE_PACKET_TYPE_FFT: {
        const neptune_product_fft_record_v1 *fft = &record->metadata.fft;
        width = product_encoding_width(fft->encoding);
        if (!supported_fft_size(fft->fft_size) || fft->bin_count == 0U ||
            fft->bin_count > fft->fft_size ||
            fft->window > NEPTUNE_EDGE_WINDOW_KIND_FLAT_TOP || width == 0U ||
            fft->output_rate_hz != sample_rate_hz || fft->reserved16 != 0U ||
            !bytes_are_zero(fft->reserved, sizeof(fft->reserved)) ||
            sample_format != NEPTUNE_EDGE_SAMPLE_FORMAT_NONE ||
            sample_count != fft->fft_size) {
            return -EINVAL;
        }
        result = multiply_size(fft->bin_count, channels, &elements);
        if (result == 0) {
            result = multiply_size(elements, width, &expected);
        }
        break;
    }
    case NEPTUNE_EDGE_PACKET_TYPE_STFT: {
        const neptune_product_stft_record_v1 *stft = &record->metadata.stft;
        uint64_t span;
        width = product_encoding_width(stft->encoding);
        if (!supported_fft_size(stft->fft_size) || stft->hop_size == 0U ||
            stft->hop_size > stft->fft_size || stft->frame_count == 0U ||
            stft->bin_count == 0U || stft->bin_count > stft->fft_size ||
            stft->timestamp_reference !=
                NEPTUNE_EDGE_TIMESTAMP_REFERENCE_FIRST_SAMPLE ||
            stft->window > NEPTUNE_EDGE_WINDOW_KIND_FLAT_TOP || width == 0U ||
            stft->output_rate_hz != sample_rate_hz ||
            !bytes_are_zero(stft->reserved, sizeof(stft->reserved)) ||
            sample_format != NEPTUNE_EDGE_SAMPLE_FORMAT_NONE) {
            return -EINVAL;
        }
        span = (uint64_t)stft->fft_size +
               (uint64_t)(stft->frame_count - 1U) * stft->hop_size;
        if (span > UINT32_MAX || sample_count != (uint32_t)span ||
            (packet_instance &&
             stft->first_frame_timestamp != sample_timestamp)) {
            return -EINVAL;
        }
        result = multiply_size(stft->frame_count, stft->bin_count, &elements);
        if (result == 0) {
            result = multiply_size(elements, channels, &elements);
        }
        if (result == 0) {
            result = multiply_size(elements, width, &expected);
        }
        break;
    }
    case NEPTUNE_EDGE_PACKET_TYPE_DETECTOR_EVENT: {
        const neptune_product_detector_record_v1 *detector =
            &record->metadata.detector;
        if (detector->detector_id == 0U || detector->detector_revision == 0U ||
            detector->event_kind <
                NEPTUNE_EDGE_DETECTOR_EVENT_KIND_THRESHOLD_CROSSING ||
            detector->event_kind > NEPTUNE_EDGE_DETECTOR_EVENT_KIND_CLIPPING ||
            detector->channel > 1U ||
            (channel_mask & (UINT32_C(1) << detector->channel)) == 0U ||
            detector->end_timestamp < detector->start_timestamp ||
            detector->reserved != 0U ||
            sample_format != NEPTUNE_EDGE_SAMPLE_FORMAT_NONE ||
            sample_count != 0U ||
            (packet_instance && detector->start_timestamp != sample_timestamp)) {
            return -EINVAL;
        }
        expected = 0U;
        result = 0;
        break;
    }
    case NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE: {
        const neptune_product_trigger_record_v1 *trigger =
            &record->metadata.trigger;
        unsigned stride = bytes_per_channel_sample(sample_format) * channels;
        uint64_t total_samples;
        uint64_t segment_end;
        uint64_t expected_timestamp;
        uint32_t following_segments;
        bool final_segment;
        if (trigger->pre_trigger_samples == UINT32_MAX ||
            trigger->post_trigger_samples >
                UINT32_MAX - trigger->pre_trigger_samples - 1U) {
            return -EOVERFLOW;
        }
        total_samples = (uint64_t)trigger->pre_trigger_samples + 1U +
                        trigger->post_trigger_samples;
        if (trigger->first_timestamp > UINT64_MAX - (total_samples - 1U)) {
            return -EOVERFLOW;
        }
        expected_timestamp =
            trigger->first_timestamp + trigger->pre_trigger_samples;
        segment_end = (uint64_t)trigger->segment_sample_offset + sample_count;
        following_segments =
            trigger->segment_count != 0U &&
                    trigger->segment_index < trigger->segment_count
                ? trigger->segment_count - trigger->segment_index - 1U
                : 0U;
        final_segment = trigger->segment_count != 0U &&
                        trigger->segment_index < trigger->segment_count &&
                        trigger->segment_index == trigger->segment_count - 1U;
        if (trigger->capture_id == 0U || trigger->segment_count == 0U ||
            trigger->segment_index >= trigger->segment_count ||
            trigger->segment_count > total_samples ||
            trigger->trigger_source < NEPTUNE_EDGE_TRIGGER_SOURCE_SOFTWARE ||
            trigger->trigger_source >
                NEPTUNE_EDGE_TRIGGER_SOURCE_EXTERNAL_EVENT ||
            trigger->capture_format != sample_format ||
            trigger->capture_channel_mask != channel_mask ||
            trigger->trigger_timestamp != expected_timestamp ||
            sample_count == 0U || stride == 0U ||
            trigger->segment_sample_offset >= total_samples ||
            trigger->segment_index > trigger->segment_sample_offset ||
            ((trigger->segment_index == 0U) !=
             (trigger->segment_sample_offset == 0U)) ||
            segment_end > total_samples ||
            total_samples - segment_end < following_segments ||
            (final_segment != (segment_end == total_samples)) ||
            (packet_instance &&
             sample_timestamp != trigger->first_timestamp +
                                     trigger->segment_sample_offset)) {
            return -EINVAL;
        }
        result = multiply_size(sample_count, stride, &expected);
        break;
    }
    case NEPTUNE_EDGE_PACKET_TYPE_DUAL_CHANNEL_PRODUCT: {
        const neptune_product_dual_channel_record_v1 *dual =
            &record->metadata.dual_channel;
        width = product_encoding_width(dual->encoding);
        if (channel_mask != 3U ||
            dual->product_kind <
                NEPTUNE_EDGE_DUAL_CHANNEL_PRODUCT_KIND_CROSS_SPECTRUM ||
            dual->product_kind >
                NEPTUNE_EDGE_DUAL_CHANNEL_PRODUCT_KIND_DELAY_ESTIMATE ||
            dual->element_count == 0U || dual->averaging_count == 0U ||
            dual->rx1_scale_q16_16 == 0 || dual->rx2_scale_q16_16 == 0 ||
            width == 0U || dual->reserved8 != 0U ||
            !bytes_are_zero(dual->reserved, sizeof(dual->reserved)) ||
            sample_format != NEPTUNE_EDGE_SAMPLE_FORMAT_NONE ||
            sample_count == 0U ||
            (dual->product_kind ==
                 NEPTUNE_EDGE_DUAL_CHANNEL_PRODUCT_KIND_CROSS_SPECTRUM &&
             (!supported_fft_size(dual->fft_size) ||
              dual->element_count > dual->fft_size)) ||
            (packet_instance && dual->reference_timestamp != sample_timestamp)) {
            return -EINVAL;
        }
        result = multiply_size(dual->element_count, width, &expected);
        break;
    }
    default:
        return -ENOTSUP;
    }
    if (result != 0) {
        return result;
    }
    if (packet_instance && supplied_payload_bytes != expected) {
        return -EMSGSIZE;
    }
    if (required_payload_bytes != NULL) {
        *required_payload_bytes = expected;
    }
    return 0;
}

static size_t product_extension_bytes(uint32_t packet_type)
{
    switch (packet_type) {
    case NEPTUNE_EDGE_PACKET_TYPE_FFT:
        return sizeof(neptune_edge_data_fft_metadata_v1);
    case NEPTUNE_EDGE_PACKET_TYPE_STFT:
        return sizeof(neptune_edge_data_stft_metadata_v1);
    case NEPTUNE_EDGE_PACKET_TYPE_DETECTOR_EVENT:
        return sizeof(neptune_edge_data_detector_event_v1);
    case NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE:
        return sizeof(neptune_edge_data_trigger_capture_v1);
    case NEPTUNE_EDGE_PACKET_TYPE_DUAL_CHANNEL_PRODUCT:
        return sizeof(neptune_edge_data_dual_channel_product_v1);
    default:
        return 0U;
    }
}

static int validate_destination_value(const nds_destination *destination)
{
    const uint8_t *octets = destination->ipv4;
    if (destination->port == 0U ||
        (destination->mtu != 1500U && destination->mtu != 9000U) ||
        octets[0] == 0U || octets[0] >= 224U ||
        (!destination->allow_loopback && octets[0] == 127U) ||
        (octets[0] == 255U && octets[1] == 255U && octets[2] == 255U &&
         octets[3] == 255U)) {
        return -EADDRNOTAVAIL;
    }
    return 0;
}

int nds_parse_destination(nds_destination *destination, const char *ipv4,
                          uint16_t port, uint16_t mtu, bool allow_loopback)
{
    struct in_addr address;
    const uint8_t *octets = (const uint8_t *)&address.s_addr;
    if (destination == NULL || ipv4 == NULL || port == 0U ||
        (mtu != 1500U && mtu != 9000U) ||
        inet_pton(AF_INET, ipv4, &address) != 1) {
        return -EINVAL;
    }
    if (octets[0] == 0U || octets[0] >= 224U ||
        (!allow_loopback && octets[0] == 127U) ||
        (octets[0] == 255U && octets[1] == 255U && octets[2] == 255U &&
         octets[3] == 255U)) {
        return -EADDRNOTAVAIL;
    }
    memset(destination, 0, sizeof(*destination));
    memcpy(destination->ipv4, octets, 4);
    destination->port = port;
    destination->mtu = mtu;
    destination->allow_loopback = allow_loopback;
    return 0;
}

int nds_validate_profile(const nds_stream_profile *profile,
                         uint64_t *wire_bits_per_second,
                         uint32_t *maximum_samples_per_packet)
{
    uint64_t prefix_bytes;
    size_t payload_bytes = 0U;
    uint64_t udp_payload;
    uint64_t packet_rate;
    uint64_t wire_rate;
    unsigned channels;
    unsigned stride;
    uint32_t maximum = 0U;
    int result;
    if (profile == NULL || profile->stream_id == 0U ||
        profile->channel_mask == 0U || profile->channel_mask > 3U ||
        !profile->initial_snapshot.state.metadata_complete ||
        profile->sample_rate_hz == 0U ||
        profile->sample_rate_hz !=
            profile->initial_snapshot.state.sample_rate_hz ||
        profile->initial_snapshot.state.center_frequency_hz <
            UINT64_C(70000000) ||
        profile->initial_snapshot.state.center_frequency_hz >
            UINT64_C(6000000000) ||
        profile->initial_snapshot.state.rf_bandwidth_hz < UINT32_C(200000) ||
        profile->initial_snapshot.state.rf_bandwidth_hz > UINT32_C(56000000) ||
        ((profile->channel_mask & 1U) != 0U &&
         (profile->initial_snapshot.state.rx1_gain_mdb < -10000 ||
          profile->initial_snapshot.state.rx1_gain_mdb > 73000)) ||
        ((profile->channel_mask & 2U) != 0U &&
         (profile->initial_snapshot.state.rx2_gain_mdb < -10000 ||
          profile->initial_snapshot.state.rx2_gain_mdb > 73000)) ||
        profile->initial_snapshot.state.digital_gain_q16_16 <= 0 ||
        profile->initial_snapshot.state.temperature_mc < -40000 ||
        profile->initial_snapshot.state.temperature_mc > 125000 ||
        profile->initial_snapshot.state.rx1_gain_mode >
            NEPTUNE_EDGE_GAIN_MODE_HYBRID ||
        profile->initial_snapshot.state.rx2_gain_mode >
            NEPTUNE_EDGE_GAIN_MODE_HYBRID ||
        (profile->initial_snapshot.state.pll_lock_mask & ~3U) != 0U ||
        profile->batch_size == 0U ||
        profile->batch_size > NDS_MAX_BATCH ||
        validate_destination_value(&profile->destination) != 0 ||
        validate_product_format(profile->packet_type,
                                profile->sample_format) != 0) {
        return -EINVAL;
    }
    if (validate_product_rate(profile->packet_type,
                              profile->sample_rate_hz) != 0) {
        return -EINVAL;
    }
    channels = channel_count(profile->channel_mask);
    stride = bytes_per_channel_sample(profile->sample_format) * channels;
    prefix_bytes = NEPTUNE_EDGE_DATA_HEADER_BYTES +
                   sizeof(neptune_edge_data_rf_state_v1) +
                   sizeof(neptune_edge_data_discontinuity_v1) +
                   sizeof(neptune_edge_data_payload_crc_v1);
    if (is_iq_packet(profile->packet_type)) {
        prefix_bytes += statistics_extension_bytes(profile->sample_format);
    }
    prefix_bytes += product_extension_bytes(profile->packet_type);
    if (profile->sample_rate_hz == NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ) {
        prefix_bytes += sizeof(neptune_edge_data_resampler_state_v1);
    }
    if (prefix_bytes > NDS_MAX_PREFIX_BYTES ||
        (uint64_t)profile->destination.mtu <= 28U + prefix_bytes) {
        return -EMSGSIZE;
    }
    if (is_product_packet(profile->packet_type)) {
        if (profile->maximum_packet_rate_hz == 0U) {
            return -EINVAL;
        }
        result = validate_product_record(
            &profile->product, profile->packet_type, profile->channel_mask,
            profile->sample_format, profile->samples_per_packet,
            profile->sample_rate_hz, profile->initial_snapshot.activation_timestamp,
            0U, false, &payload_bytes);
        if (result != 0) {
            return result;
        }
        if (profile->packet_type == NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE &&
            stride != 0U) {
            maximum = (uint32_t)(((uint64_t)profile->destination.mtu - 28U -
                                  prefix_bytes) /
                                 stride);
        } else {
            maximum = profile->samples_per_packet;
        }
        packet_rate = profile->maximum_packet_rate_hz;
    } else {
        if (profile->maximum_packet_rate_hz != 0U || stride == 0U ||
            profile->samples_per_packet == 0U) {
            return -EINVAL;
        }
        result = validate_record_header(&profile->product,
                                        profile->packet_type);
        if (result != 0) {
            return result;
        }
        maximum = (uint32_t)(((uint64_t)profile->destination.mtu - 28U -
                              prefix_bytes) /
                             stride);
        if (profile->samples_per_packet > maximum ||
            multiply_size(profile->samples_per_packet, stride,
                          &payload_bytes) != 0) {
            return -EMSGSIZE;
        }
        packet_rate = ((uint64_t)profile->sample_rate_hz +
                       profile->samples_per_packet - 1U) /
                      profile->samples_per_packet;
    }
    if (payload_bytes > (uint64_t)profile->destination.mtu - 28U -
                            prefix_bytes) {
        return -EMSGSIZE;
    }
    udp_payload = prefix_bytes + payload_bytes;
    if (packet_rate > UINT64_MAX / (UINT64_C(66) + udp_payload) /
                          UINT64_C(8)) {
        return -EOVERFLOW;
    }
    /* Ethernet preamble/SFD + MAC + IPv4 + UDP + FCS + IFG. */
    wire_rate = packet_rate * (UINT64_C(66) + udp_payload) * UINT64_C(8);
    if (wire_bits_per_second != NULL) {
        *wire_bits_per_second = wire_rate;
    }
    if (maximum_samples_per_packet != NULL) {
        *maximum_samples_per_packet = maximum;
    }
    return wire_rate <= UINT64_C(1000000000) ? 0 : -ERANGE;
}

static size_t append_quantization(uint8_t *output, const nds_dma_block *block)
{
    uint32_t numerator = 1U;
    uint32_t denominator = 1U;
    if (block->quantization_exponent >= 0) {
        denominator <<= (unsigned)block->quantization_exponent;
    } else {
        numerator <<= (unsigned)(-block->quantization_exponent);
    }
    memset(output, 0, sizeof(neptune_edge_data_quantization_v1));
    put16(output, NEPTUNE_EDGE_DATA_EXTENSION_QUANTIZATION);
    put16(output + 2,
          sizeof(neptune_edge_data_quantization_v1) / 4U);
    output[8] = (uint8_t)block->quantization_exponent;
    output[9] = 1U;
    output[10] = NEPTUNE_EDGE_QUANTIZATION_STRATEGY_PEAK;
    output[11] = NEPTUNE_EDGE_ROUNDING_MODE_ROUND_TO_NEAREST_EVEN;
    put32(output + 12, numerator);
    put32(output + 16, denominator);
    put32(output + 20, block->block_rms_q16_16);
    put32(output + 24, block->block_peak_q16_16);
    put32(output + 28, block->clipping_count);
    put32(output + 32, block->sample_count * channel_count(block->channel_mask));
    put32(output + 36, 0U);
    return sizeof(neptune_edge_data_quantization_v1);
}

static size_t append_rf_state(uint8_t *output, const nds_rf_state *rf_state,
                              uint32_t channel_mask)
{
    memset(output, 0, sizeof(neptune_edge_data_rf_state_v1));
    put16(output, NEPTUNE_EDGE_DATA_EXTENSION_RF_STATE);
    put16(output + 2, sizeof(neptune_edge_data_rf_state_v1) / 4U);
    put64(output + 8, rf_state->center_frequency_hz);
    put32(output + 16, rf_state->sample_rate_hz);
    put32(output + 20, rf_state->rf_bandwidth_hz);
    put32(output + 24, (uint32_t)rf_state->rx1_gain_mdb);
    put32(output + 28, (uint32_t)rf_state->rx2_gain_mdb);
    put32(output + 32, (uint32_t)rf_state->digital_gain_q16_16);
    put32(output + 36, (uint32_t)rf_state->temperature_mc);
    output[40] = rf_state->rx1_gain_mode;
    output[41] = rf_state->rx2_gain_mode;
    output[42] = rf_state->pll_lock_mask;
    output[43] = (uint8_t)channel_mask;
    put32(output + 44, rf_state->device_flags);
    return sizeof(neptune_edge_data_rf_state_v1);
}

static size_t append_resampler(uint8_t *output, const nds_dma_block *block)
{
    memset(output, 0, sizeof(neptune_edge_data_resampler_state_v1));
    put16(output, NEPTUNE_EDGE_DATA_EXTENSION_RESAMPLER_STATE);
    put16(output + 2,
          sizeof(neptune_edge_data_resampler_state_v1) / 4U);
    put32(output + 8, NEPTUNE_EDGE_INTERNAL_SAMPLE_RATE_HZ);
    put32(output + 12, NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ);
    put16(output + 16, NEPTUNE_EDGE_RESAMPLER_INTERPOLATION);
    put16(output + 18, NEPTUNE_EDGE_RESAMPLER_DECIMATION);
    put16(output + 20, (uint16_t)block->resampler_phase_numerator);
    put16(output + 22, NEPTUNE_EDGE_RESAMPLER_INTERPOLATION);
    put64(output + 24, block->sample_timestamp);
    put64(output + 32, block->output_sample_index);
    return sizeof(neptune_edge_data_resampler_state_v1);
}

static size_t append_fft_metadata(uint8_t *output,
                                  const neptune_product_fft_record_v1 *fft)
{
    memset(output, 0, sizeof(neptune_edge_data_fft_metadata_v1));
    put16(output, NEPTUNE_EDGE_DATA_EXTENSION_FFT_METADATA);
    put16(output + 2, sizeof(neptune_edge_data_fft_metadata_v1) / 4U);
    put32(output + 8, fft->fft_size);
    put32(output + 12, fft->bin_count);
    put32(output + 16, (uint32_t)fft->first_bin);
    put16(output + 20, fft->window);
    output[22] = fft->encoding;
    output[23] = fft->stage_shift;
    put32(output + 24, (uint32_t)fft->center_offset_hz);
    put32(output + 28, fft->output_rate_hz);
    put16(output + 32, (uint16_t)fft->block_exponent);
    put16(output + 34, 0U);
    put32(output + 36, fft->overflow_count);
    return sizeof(neptune_edge_data_fft_metadata_v1);
}

static size_t append_stft_metadata(uint8_t *output,
                                   const neptune_product_stft_record_v1 *stft)
{
    memset(output, 0, sizeof(neptune_edge_data_stft_metadata_v1));
    put16(output, NEPTUNE_EDGE_DATA_EXTENSION_STFT_METADATA);
    put16(output + 2, sizeof(neptune_edge_data_stft_metadata_v1) / 4U);
    put32(output + 8, stft->fft_size);
    put32(output + 12, stft->hop_size);
    put32(output + 16, stft->frame_count);
    put32(output + 20, stft->bin_count);
    output[24] = stft->timestamp_reference;
    output[25] = stft->window;
    output[26] = stft->encoding;
    output[27] = stft->stage_shift;
    put32(output + 28, stft->output_rate_hz);
    put64(output + 32, stft->first_frame_timestamp);
    put32(output + 40, stft->overflow_count);
    put32(output + 44, 0U);
    return sizeof(neptune_edge_data_stft_metadata_v1);
}

static size_t append_detector_event(
    uint8_t *output, const neptune_product_detector_record_v1 *detector)
{
    memset(output, 0, sizeof(neptune_edge_data_detector_event_v1));
    put16(output, NEPTUNE_EDGE_DATA_EXTENSION_DETECTOR_EVENT);
    put16(output + 2, sizeof(neptune_edge_data_detector_event_v1) / 4U);
    put32(output + 8, detector->detector_id);
    put32(output + 12, detector->detector_revision);
    put16(output + 16, detector->event_kind);
    output[18] = detector->channel;
    output[19] = detector->event_flags;
    put64(output + 20, (uint64_t)detector->frequency_hz);
    put32(output + 28, detector->magnitude_q16_16);
    put32(output + 32, detector->duration_samples);
    put64(output + 36, detector->start_timestamp);
    put64(output + 44, detector->end_timestamp);
    return sizeof(neptune_edge_data_detector_event_v1);
}

static size_t append_trigger_capture(
    uint8_t *output, const neptune_product_trigger_record_v1 *trigger)
{
    memset(output, 0, sizeof(neptune_edge_data_trigger_capture_v1));
    put16(output, NEPTUNE_EDGE_DATA_EXTENSION_TRIGGER_CAPTURE);
    put16(output + 2, sizeof(neptune_edge_data_trigger_capture_v1) / 4U);
    put32(output + 8, trigger->capture_id);
    put32(output + 12, trigger->segment_index);
    put32(output + 16, trigger->segment_count);
    put16(output + 20, trigger->trigger_source);
    output[22] = trigger->capture_format;
    output[23] = trigger->capture_channel_mask;
    put64(output + 24, trigger->trigger_timestamp);
    put64(output + 32, trigger->first_timestamp);
    put32(output + 40, trigger->pre_trigger_samples);
    put32(output + 44, trigger->post_trigger_samples);
    put32(output + 48, trigger->capture_flags);
    return sizeof(neptune_edge_data_trigger_capture_v1);
}

static size_t append_dual_channel_product(
    uint8_t *output, const neptune_product_dual_channel_record_v1 *dual)
{
    memset(output, 0, sizeof(neptune_edge_data_dual_channel_product_v1));
    put16(output, NEPTUNE_EDGE_DATA_EXTENSION_DUAL_CHANNEL_PRODUCT);
    put16(output + 2,
          sizeof(neptune_edge_data_dual_channel_product_v1) / 4U);
    put16(output + 8, dual->product_kind);
    output[10] = dual->encoding;
    output[11] = 0U;
    put32(output + 12, dual->fft_size);
    put32(output + 16, dual->element_count);
    put32(output + 20, dual->averaging_count);
    put32(output + 24, (uint32_t)dual->rx1_scale_q16_16);
    put32(output + 28, (uint32_t)dual->rx2_scale_q16_16);
    put64(output + 32, dual->reference_timestamp);
    return sizeof(neptune_edge_data_dual_channel_product_v1);
}

static size_t append_product_metadata(uint8_t *output,
                                      const nds_dma_block *block)
{
    switch (block->packet_type) {
    case NEPTUNE_EDGE_PACKET_TYPE_FFT:
        return append_fft_metadata(output, &block->product.metadata.fft);
    case NEPTUNE_EDGE_PACKET_TYPE_STFT:
        return append_stft_metadata(output, &block->product.metadata.stft);
    case NEPTUNE_EDGE_PACKET_TYPE_DETECTOR_EVENT:
        return append_detector_event(output, &block->product.metadata.detector);
    case NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE:
        return append_trigger_capture(output, &block->product.metadata.trigger);
    case NEPTUNE_EDGE_PACKET_TYPE_DUAL_CHANNEL_PRODUCT:
        return append_dual_channel_product(
            output, &block->product.metadata.dual_channel);
    default:
        return 0U;
    }
}

static uint16_t discontinuity_reason(const nds_dma_block *block,
                                     uint16_t service_reason)
{
    if (service_reason != 0U) {
        return service_reason;
    }
    if ((block->flags & DMA_F_TIMESTAMP_RESET) != 0U) {
        return NEPTUNE_EDGE_DISCONTINUITY_REASON_SAMPLE_COUNTER_RESET;
    }
    if ((block->flags & DMA_F_FIFO_FAULT) != 0U) {
        return NEPTUNE_EDGE_DISCONTINUITY_REASON_FIFO_OVERFLOW;
    }
    if ((block->flags & (DMA_F_DMA_FAULT | DMA_F_OVERFLOW)) != 0U) {
        return NEPTUNE_EDGE_DISCONTINUITY_REASON_DMA_OVERRUN;
    }
    if ((block->flags & DMA_F_RETUNE) != 0U) {
        return NEPTUNE_EDGE_DISCONTINUITY_REASON_RETUNE;
    }
    if ((block->flags & DMA_F_RESTART) != 0U) {
        return NEPTUNE_EDGE_DISCONTINUITY_REASON_PIPELINE_RESTART;
    }
    if ((block->flags & DMA_F_INTERFACE_FAULT) != 0U) {
        return NEPTUNE_EDGE_DISCONTINUITY_REASON_CLOCK_OR_INTERFACE_ERROR;
    }
    return NEPTUNE_EDGE_DISCONTINUITY_REASON_UNSPECIFIED;
}

static size_t append_discontinuity(uint8_t *output,
                                   const nds_dma_block *block,
                                   uint16_t service_reason,
                                   uint32_t lost_samples,
                                   uint64_t last_good_timestamp)
{
    memset(output, 0, sizeof(neptune_edge_data_discontinuity_v1));
    put16(output, NEPTUNE_EDGE_DATA_EXTENSION_DISCONTINUITY);
    put16(output + 2,
          sizeof(neptune_edge_data_discontinuity_v1) / 4U);
    put16(output + 8, discontinuity_reason(block, service_reason));
    put16(output + 10,
          (block->flags & (DMA_F_INTERFACE_FAULT | DMA_F_DMA_FAULT |
                           DMA_F_FIFO_FAULT)) != 0U
              ? NEPTUNE_EDGE_DISCONTINUITY_ACTION_INVALIDATE_RANGE
              : NEPTUNE_EDGE_DISCONTINUITY_ACTION_MARK_ONLY);
    put32(output + 12, lost_samples);
    put64(output + 16, last_good_timestamp);
    put64(output + 24, block->sample_timestamp);
    return sizeof(neptune_edge_data_discontinuity_v1);
}

static size_t append_block_stats(uint8_t *output, const nds_dma_block *block)
{
    memset(output, 0, sizeof(neptune_edge_data_block_stats_v1));
    put16(output, NEPTUNE_EDGE_DATA_EXTENSION_BLOCK_STATS);
    put16(output + 2, sizeof(neptune_edge_data_block_stats_v1) / 4U);
    put32(output + 8, block->block_rms_q16_16);
    put32(output + 12, block->block_peak_q16_16);
    put32(output + 16, block->clipping_count);
    put32(output + 20, block->sample_count * channel_count(block->channel_mask));
    put32(output + 24, 0U);
    return sizeof(neptune_edge_data_block_stats_v1);
}

static size_t append_payload_crc(uint8_t *output, const nds_dma_block *block)
{
    memset(output, 0, sizeof(neptune_edge_data_payload_crc_v1));
    put16(output, NEPTUNE_EDGE_DATA_EXTENSION_PAYLOAD_CRC);
    put16(output + 2, sizeof(neptune_edge_data_payload_crc_v1) / 4U);
    put32(output + 8,
          neptune_edge_crc32c(block->payload, block->payload_bytes));
    return sizeof(neptune_edge_data_payload_crc_v1);
}

static int prefix_has_space(size_t offset, size_t extension_bytes)
{
    return offset <= NDS_MAX_PREFIX_BYTES &&
                   extension_bytes <= NDS_MAX_PREFIX_BYTES - offset
               ? 0
               : -EOVERFLOW;
}

static int required_prefix_bytes(const nds_dma_block *block,
                                 const nds_rf_state *rf_state,
                                 bool discontinuity, size_t *required)
{
    size_t bytes = NEPTUNE_EDGE_DATA_HEADER_BYTES +
                   sizeof(neptune_edge_data_rf_state_v1) +
                   sizeof(neptune_edge_data_payload_crc_v1);
    if (is_iq_packet(block->packet_type)) {
        bytes += sizeof(neptune_edge_data_block_stats_v1);
    }
    if (block->sample_format == NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF) {
        bytes += sizeof(neptune_edge_data_quantization_v1);
    }
    bytes += product_extension_bytes(block->packet_type);
    if (rf_state->sample_rate_hz == NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ) {
        bytes += sizeof(neptune_edge_data_resampler_state_v1);
    }
    if (discontinuity) {
        bytes += sizeof(neptune_edge_data_discontinuity_v1);
    }
    if (bytes > NDS_MAX_PREFIX_BYTES) {
        return -EOVERFLOW;
    }
    *required = bytes;
    return 0;
}

static bool calibration_revision_matches(const nds_dma_block *block,
                                         const nds_rf_snapshot *snapshot)
{
    if (block->packet_type == NEPTUNE_EDGE_PACKET_TYPE_RAW_IQ) {
        return block->calibration_revision == 0U;
    }
    if (block->packet_type == NEPTUNE_EDGE_PACKET_TYPE_CALIBRATED_IQ) {
        return block->calibration_revision != 0U &&
               block->calibration_revision == snapshot->calibration_revision;
    }
    if (block->packet_type == NEPTUNE_EDGE_PACKET_TYPE_NORMALIZED_IQ) {
        return block->calibration_revision == snapshot->calibration_revision;
    }
    /* Derived products and captures explicitly use zero for a raw source or
     * the exact active revision for a corrected source. */
    return block->calibration_revision == 0U ||
           block->calibration_revision == snapshot->calibration_revision;
}

int nds_build_packet(const nds_dma_block *block,
                     const nds_rf_snapshot *snapshot,
                     uint64_t sequence,
                     uint16_t service_discontinuity_reason,
                     uint32_t lost_samples,
                     uint64_t last_good_timestamp,
                     uint32_t service_discontinuity_revision,
                     nds_packet *packet)
{
    unsigned channels;
    unsigned stride;
    size_t expected_product_payload = 0U;
    int product_result;
    bool discontinuity;
    uint32_t data_flags = NEPTUNE_EDGE_DATA_FLAG_PAYLOAD_CRC_PRESENT |
                          NEPTUNE_EDGE_DATA_FLAG_METADATA_COMPLETE;
    uint32_t discontinuity_revision;
    uint16_t extension_count = 0;
    size_t offset = NEPTUNE_EDGE_DATA_HEADER_BYTES;
    size_t required_prefix;
    uint8_t crc_header[NDS_MAX_PREFIX_BYTES];
    const nds_rf_state *rf_state;
    if (block == NULL || snapshot == NULL || packet == NULL) {
        return -EINVAL;
    }
    rf_state = &snapshot->state;
    if ((block->payload == NULL && block->payload_bytes != 0U) ||
        !rf_state->metadata_complete ||
        block->stream_id == 0U || block->channel_mask == 0U ||
        block->channel_mask > 3U ||
        block->resampler_phase_numerator >=
            NEPTUNE_EDGE_RESAMPLER_INTERPOLATION ||
        (block->flags & ~DMA_F_KNOWN_MASK) != 0U ||
        (block->flags & DMA_F_VALID) == 0U ||
        validate_product_format(block->packet_type, block->sample_format) != 0 ||
        block->device_state_revision != snapshot->device_state_revision ||
        block->sample_timestamp < snapshot->activation_timestamp ||
        block->configuration_revision != rf_state->configuration_revision ||
        !calibration_revision_matches(block, snapshot) ||
        validate_product_rate(block->packet_type, rf_state->sample_rate_hz) != 0 ||
        (block->sample_format == NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF &&
         (block->quantization_exponent < -31 ||
          block->quantization_exponent > 31)) ||
        (block->sample_format != NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF &&
         block->quantization_exponent != 0) ||
        (rf_state->sample_rate_hz == NEPTUNE_EDGE_INTERNAL_SAMPLE_RATE_HZ &&
         block->resampler_phase_numerator != 0U)) {
        return -EINVAL;
    }
    if (block->payload_bytes > UINT32_MAX) {
        return -EMSGSIZE;
    }
    if (!is_iq_packet(block->packet_type) &&
        (block->block_rms_q16_16 != 0U || block->block_peak_q16_16 != 0U ||
         block->clipping_count != 0U ||
         (block->flags & DMA_F_CLIPPED) != 0U)) {
        return -EINVAL;
    }
    channels = channel_count(block->channel_mask);
    if (is_iq_packet(block->packet_type) &&
        block->sample_count > UINT32_MAX / channels) {
        return -EOVERFLOW;
    }
    stride = bytes_per_channel_sample(block->sample_format) * channels;
    if (is_product_packet(block->packet_type)) {
        product_result = validate_product_record(
            &block->product, block->packet_type, block->channel_mask,
            block->sample_format, block->sample_count, rf_state->sample_rate_hz,
            block->sample_timestamp, block->payload_bytes, true,
            &expected_product_payload);
        if (product_result != 0) {
            return product_result;
        }
        if (expected_product_payload != block->payload_bytes) {
            return -EMSGSIZE;
        }
    } else {
        product_result = validate_record_header(&block->product,
                                                block->packet_type);
        if (product_result != 0) {
            return product_result;
        }
        if (block->sample_count == 0U || stride == 0U ||
            (uint64_t)block->sample_count * stride != block->payload_bytes) {
            return -EMSGSIZE;
        }
    }
    discontinuity = service_discontinuity_reason != 0U ||
                    (block->flags & DMA_F_DISCONTINUITY) != 0U;
    if (required_prefix_bytes(block, rf_state, discontinuity,
                              &required_prefix) != 0) {
        return -EOVERFLOW;
    }
    memset(packet, 0, sizeof(*packet));
    if (prefix_has_space(offset, sizeof(neptune_edge_data_rf_state_v1)) != 0) {
        return -EOVERFLOW;
    }
    offset += append_rf_state(packet->prefix + offset, rf_state,
                              block->channel_mask);
    ++extension_count;
    if (block->sample_format == NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF) {
        if (prefix_has_space(offset,
                             sizeof(neptune_edge_data_quantization_v1)) != 0) {
            return -EOVERFLOW;
        }
        offset += append_quantization(packet->prefix + offset, block);
        ++extension_count;
    }
    if (rf_state->sample_rate_hz == NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ) {
        if (prefix_has_space(offset,
                             sizeof(neptune_edge_data_resampler_state_v1)) != 0) {
            return -EOVERFLOW;
        }
        offset += append_resampler(packet->prefix + offset, block);
        ++extension_count;
    }
    discontinuity_revision = block->discontinuity_revision;
    if (service_discontinuity_reason != 0U &&
        service_discontinuity_revision > discontinuity_revision) {
        discontinuity_revision = service_discontinuity_revision;
    }
    if (discontinuity) {
        if (prefix_has_space(
                offset, sizeof(neptune_edge_data_discontinuity_v1)) != 0) {
            return -EOVERFLOW;
        }
        offset += append_discontinuity(packet->prefix + offset, block,
                                       service_discontinuity_reason, lost_samples,
                                       last_good_timestamp);
        ++extension_count;
        data_flags |= NEPTUNE_EDGE_DATA_FLAG_DISCONTINUITY;
    }
    if (is_iq_packet(block->packet_type)) {
        if (prefix_has_space(offset,
                             sizeof(neptune_edge_data_block_stats_v1)) != 0) {
            return -EOVERFLOW;
        }
        offset += append_block_stats(packet->prefix + offset, block);
        ++extension_count;
    }
    if (is_product_packet(block->packet_type)) {
        size_t extension_bytes = product_extension_bytes(block->packet_type);
        if (extension_bytes == 0U ||
            prefix_has_space(offset, extension_bytes) != 0) {
            return -EOVERFLOW;
        }
        offset += append_product_metadata(packet->prefix + offset, block);
        ++extension_count;
    }
    if (prefix_has_space(offset,
                         sizeof(neptune_edge_data_payload_crc_v1)) != 0) {
        return -EOVERFLOW;
    }
    offset += append_payload_crc(packet->prefix + offset, block);
    ++extension_count;
    if (offset != required_prefix || offset > sizeof(packet->prefix) ||
        offset % 4U != 0U) {
        return -EOVERFLOW;
    }
    if ((block->flags & (DMA_F_OVERFLOW | DMA_F_DMA_FAULT | DMA_F_FIFO_FAULT)) !=
        0U) {
        data_flags |= NEPTUNE_EDGE_DATA_FLAG_OVERFLOW;
    }
    if ((block->flags & DMA_F_RETUNE) != 0U) {
        data_flags |= NEPTUNE_EDGE_DATA_FLAG_RETUNE;
    }
    if ((block->flags & DMA_F_CLIPPED) != 0U || block->clipping_count != 0U) {
        data_flags |= NEPTUNE_EDGE_DATA_FLAG_CLIPPED;
    }
    if ((block->flags & (DMA_F_CONFIGURATION_CHANGE |
                         DMA_F_CALIBRATION_CHANGE |
                         DMA_F_DEVICE_STATE_CHANGE)) != 0U) {
        data_flags |= NEPTUNE_EDGE_DATA_FLAG_STATE_CHANGE;
    }
    if (block->packet_type == NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE &&
        block->product.metadata.trigger.segment_index + 1U ==
            block->product.metadata.trigger.segment_count) {
        data_flags |= NEPTUNE_EDGE_DATA_FLAG_END_OF_BURST;
    }
    memcpy(packet->prefix, "NEDP", 4);
    packet->prefix[4] = NEPTUNE_EDGE_PROTOCOL_VERSION;
    packet->prefix[5] = (uint8_t)(offset / 4U);
    packet->prefix[6] = (uint8_t)block->packet_type;
    packet->prefix[7] = (uint8_t)block->sample_format;
    put32(packet->prefix + 8, data_flags);
    put32(packet->prefix + 12, block->stream_id);
    put64(packet->prefix + 16, sequence);
    put64(packet->prefix + 24, block->sample_timestamp);
    put32(packet->prefix + 32, block->sample_count);
    put16(packet->prefix + 36, (uint16_t)block->channel_mask);
    put16(packet->prefix + 38, extension_count);
    put32(packet->prefix + 40, (uint32_t)block->payload_bytes);
    put32(packet->prefix + 44, block->configuration_revision);
    put32(packet->prefix + 48, block->calibration_revision);
    put32(packet->prefix + 52, discontinuity_revision);
    put32(packet->prefix + 56, block->device_state_revision);
    put32(packet->prefix + 60, 0U);
    memcpy(crc_header, packet->prefix, offset);
    memset(crc_header + 60, 0, 4);
    put32(packet->prefix + 60, neptune_edge_crc32c(crc_header, offset));
    packet->prefix_bytes = offset;
    packet->payload = block->payload;
    packet->payload_bytes = block->payload_bytes;
    packet->sequence = sequence;
    return 0;
}
