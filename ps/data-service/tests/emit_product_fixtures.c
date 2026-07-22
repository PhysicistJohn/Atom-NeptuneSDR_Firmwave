#include "neptune_data_service.h"

#include <stdio.h>
#include <string.h>

static nds_rf_snapshot snapshot(void)
{
    nds_rf_snapshot value;
    memset(&value, 0, sizeof(value));
    value.device_state_revision = 4U;
    value.calibration_revision = 3U;
    value.activation_timestamp = UINT64_C(100000);
    value.state.center_frequency_hz = UINT64_C(915000000);
    value.state.sample_rate_hz = NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ;
    value.state.rf_bandwidth_hz = UINT32_C(20000000);
    value.state.rx1_gain_mdb = 30000;
    value.state.rx2_gain_mdb = 31000;
    value.state.digital_gain_q16_16 = 65536;
    value.state.temperature_mc = 42000;
    value.state.pll_lock_mask = 3U;
    value.state.configuration_revision = 2U;
    value.state.metadata_complete = true;
    return value;
}

static nds_dma_block block(uint32_t packet_type, uint32_t channel_mask,
                           uint32_t sample_count, uint32_t sample_format,
                           const uint8_t *payload, size_t payload_bytes)
{
    nds_dma_block value;
    memset(&value, 0, sizeof(value));
    value.flags = 1U;
    value.stream_id = 7U;
    value.packet_type = packet_type;
    value.channel_mask = channel_mask;
    value.sample_format = sample_format;
    value.sample_count = sample_count;
    value.configuration_revision = 2U;
    value.calibration_revision = 3U;
    value.device_state_revision = 4U;
    value.sample_timestamp = UINT64_C(100000);
    value.payload = payload;
    value.payload_bytes = payload_bytes;
    (void)nds_product_record_v1_init(&value.product, packet_type);
    return value;
}

static int emit(const nds_dma_block *value, const nds_rf_snapshot *state,
                uint64_t sequence)
{
    uint8_t length[4];
    nds_packet packet;
    uint32_t bytes;
    if (nds_build_packet(value, state, sequence, 0U, 0U, 0U, 0U, &packet) !=
        0) {
        return 1;
    }
    bytes = (uint32_t)(packet.prefix_bytes + packet.payload_bytes);
    length[0] = (uint8_t)bytes;
    length[1] = (uint8_t)(bytes >> 8);
    length[2] = (uint8_t)(bytes >> 16);
    length[3] = (uint8_t)(bytes >> 24);
    if (fwrite(length, 1U, sizeof(length), stdout) != sizeof(length) ||
        fwrite(packet.prefix, 1U, packet.prefix_bytes, stdout) !=
            packet.prefix_bytes ||
        (packet.payload_bytes != 0U &&
         fwrite(packet.payload, 1U, packet.payload_bytes, stdout) !=
             packet.payload_bytes)) {
        return 1;
    }
    return 0;
}

int main(void)
{
    uint8_t fft_payload[32] = {0};
    uint8_t stft_payload[32] = {0};
    uint8_t trigger_payload[6] = {0};
    uint8_t dual_payload[32] = {0};
    nds_rf_snapshot state = snapshot();
    nds_dma_block value;

    value = block(NEPTUNE_EDGE_PACKET_TYPE_FFT, 1U, 256U,
                  NEPTUNE_EDGE_SAMPLE_FORMAT_NONE, fft_payload,
                  sizeof(fft_payload));
    value.product.metadata.fft.fft_size = 256U;
    value.product.metadata.fft.bin_count = 8U;
    value.product.metadata.fft.first_bin = -4;
    value.product.metadata.fft.window = NEPTUNE_EDGE_WINDOW_KIND_HANN;
    value.product.metadata.fft.encoding =
        NEPTUNE_EDGE_PRODUCT_ENCODING_COMPLEX_I16;
    value.product.metadata.fft.output_rate_hz =
        NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ;
    if (emit(&value, &state, 1U) != 0) {
        return 1;
    }

    value = block(NEPTUNE_EDGE_PACKET_TYPE_STFT, 1U, 384U,
                  NEPTUNE_EDGE_SAMPLE_FORMAT_NONE, stft_payload,
                  sizeof(stft_payload));
    value.product.metadata.stft.fft_size = 256U;
    value.product.metadata.stft.hop_size = 128U;
    value.product.metadata.stft.frame_count = 2U;
    value.product.metadata.stft.bin_count = 4U;
    value.product.metadata.stft.timestamp_reference =
        NEPTUNE_EDGE_TIMESTAMP_REFERENCE_FIRST_SAMPLE;
    value.product.metadata.stft.window = NEPTUNE_EDGE_WINDOW_KIND_HANN;
    value.product.metadata.stft.encoding =
        NEPTUNE_EDGE_PRODUCT_ENCODING_POWER_U32;
    value.product.metadata.stft.output_rate_hz =
        NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ;
    value.product.metadata.stft.first_frame_timestamp = value.sample_timestamp;
    if (emit(&value, &state, 2U) != 0) {
        return 1;
    }

    value = block(NEPTUNE_EDGE_PACKET_TYPE_DETECTOR_EVENT, 1U, 0U,
                  NEPTUNE_EDGE_SAMPLE_FORMAT_NONE, NULL, 0U);
    value.product.metadata.detector.start_timestamp = value.sample_timestamp;
    value.product.metadata.detector.end_timestamp = value.sample_timestamp + 4U;
    value.product.metadata.detector.frequency_hz = INT64_C(915001000);
    value.product.metadata.detector.detector_id = 1U;
    value.product.metadata.detector.detector_revision = 2U;
    value.product.metadata.detector.magnitude_q16_16 = 100U << 16;
    value.product.metadata.detector.duration_samples = 4U;
    value.product.metadata.detector.event_kind =
        NEPTUNE_EDGE_DETECTOR_EVENT_KIND_PEAK;
    if (emit(&value, &state, 3U) != 0) {
        return 1;
    }

    value = block(NEPTUNE_EDGE_PACKET_TYPE_TRIGGERED_CAPTURE, 1U, 3U,
                  NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF, trigger_payload,
                  sizeof(trigger_payload));
    value.flags |= 2U;
    value.discontinuity_revision = 1U;
    value.calibration_revision = 0U;
    value.quantization_exponent = 2;
    value.block_rms_q16_16 = 10U << 16;
    value.block_peak_q16_16 = 12U << 16;
    value.sample_timestamp = UINT64_C(100002);
    value.product.metadata.trigger.trigger_timestamp = UINT64_C(100002);
    value.product.metadata.trigger.first_timestamp = UINT64_C(100000);
    value.product.metadata.trigger.capture_id = 8U;
    value.product.metadata.trigger.segment_index = 1U;
    value.product.metadata.trigger.segment_count = 2U;
    value.product.metadata.trigger.pre_trigger_samples = 2U;
    value.product.metadata.trigger.post_trigger_samples = 2U;
    value.product.metadata.trigger.trigger_source =
        NEPTUNE_EDGE_TRIGGER_SOURCE_SOFTWARE;
    value.product.metadata.trigger.capture_format =
        NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF;
    value.product.metadata.trigger.capture_channel_mask = 1U;
    value.product.metadata.trigger.segment_sample_offset = 2U;
    {
        nds_rf_snapshot trigger_state = state;
        trigger_state.state.sample_rate_hz =
            NEPTUNE_EDGE_INTERNAL_SAMPLE_RATE_HZ;
        if (emit(&value, &trigger_state, 4U) != 0) {
            return 1;
        }
    }

    value = block(NEPTUNE_EDGE_PACKET_TYPE_DUAL_CHANNEL_PRODUCT, 3U, 256U,
                  NEPTUNE_EDGE_SAMPLE_FORMAT_NONE, dual_payload,
                  sizeof(dual_payload));
    value.product.metadata.dual_channel.reference_timestamp =
        value.sample_timestamp;
    value.product.metadata.dual_channel.fft_size = 256U;
    value.product.metadata.dual_channel.element_count = 4U;
    value.product.metadata.dual_channel.averaging_count = 8U;
    value.product.metadata.dual_channel.rx1_scale_q16_16 = 65536;
    value.product.metadata.dual_channel.rx2_scale_q16_16 = 65536;
    value.product.metadata.dual_channel.product_kind =
        NEPTUNE_EDGE_DUAL_CHANNEL_PRODUCT_KIND_CROSS_SPECTRUM;
    value.product.metadata.dual_channel.encoding =
        NEPTUNE_EDGE_PRODUCT_ENCODING_CROSS_COMPLEX_I32;
    return emit(&value, &state, 5U);
}
