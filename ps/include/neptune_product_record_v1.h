/* SPDX-License-Identifier: MIT */
#ifndef NEPTUNE_PRODUCT_RECORD_V1_H
#define NEPTUNE_PRODUCT_RECORD_V1_H

#include <stddef.h>
#include <stdint.h>

/*
 * Typed producer-to-packetizer metadata contract.
 *
 * This is deliberately separate from neptune_stream_uapi.h ABI v1.0.  The
 * current kernel completion has no product-specific fields, and its reserved
 * words must remain unused.  A future DMA adapter may carry this record only
 * after negotiating a separately versioned transport.  In the current data
 * service it is an in-process, native-endian fixed-width descriptor.
 *
 * Every active metadata variant is exactly 48 bytes and every reserved field
 * must be zero.  The packet_type is the exact Neptune Edge v1 numeric value;
 * it is the sole union discriminator.  No pointers, size_t, long, or implicit
 * variable-length tail appears in the contract.
 */
#define NEPTUNE_PRODUCT_RECORD_ABI_MAJOR UINT16_C(1)
#define NEPTUNE_PRODUCT_RECORD_ABI_MINOR UINT16_C(1)
#define NEPTUNE_PRODUCT_RECORD_SPEC_SHA256                                      \
    "339af15847e274dc9e85ac200e14cde97a16e638b8ec4c52557a42d5ba80900f"
#define NEPTUNE_PRODUCT_RECORD_METADATA_BYTES UINT32_C(48)
#define NEPTUNE_PRODUCT_RECORD_BYTES UINT32_C(72)

typedef struct neptune_product_fft_record_v1 {
    uint32_t fft_size;
    uint32_t bin_count;
    int32_t first_bin;
    uint16_t window;
    uint8_t encoding;
    uint8_t stage_shift;
    int32_t center_offset_hz;
    uint32_t output_rate_hz;
    int16_t block_exponent;
    uint16_t reserved16;
    uint32_t overflow_count;
    uint32_t reserved[4];
} neptune_product_fft_record_v1;

typedef struct neptune_product_stft_record_v1 {
    uint32_t fft_size;
    uint32_t hop_size;
    uint32_t frame_count;
    uint32_t bin_count;
    uint8_t timestamp_reference;
    uint8_t window;
    uint8_t encoding;
    uint8_t stage_shift;
    uint32_t output_rate_hz;
    uint64_t first_frame_timestamp;
    uint32_t overflow_count;
    uint32_t reserved[3];
} neptune_product_stft_record_v1;

typedef struct neptune_product_detector_record_v1 {
    uint64_t start_timestamp;
    uint64_t end_timestamp;
    int64_t frequency_hz;
    uint32_t detector_id;
    uint32_t detector_revision;
    uint32_t magnitude_q16_16;
    uint32_t duration_samples;
    uint16_t event_kind;
    uint8_t channel;
    uint8_t event_flags;
    uint32_t reserved;
} neptune_product_detector_record_v1;

typedef struct neptune_product_trigger_record_v1 {
    uint64_t trigger_timestamp;
    uint64_t first_timestamp;
    uint32_t capture_id;
    uint32_t segment_index;
    uint32_t segment_count;
    uint32_t pre_trigger_samples;
    uint32_t post_trigger_samples;
    uint32_t capture_flags;
    uint16_t trigger_source;
    uint8_t capture_format;
    uint8_t capture_channel_mask;
    uint32_t segment_sample_offset;
} neptune_product_trigger_record_v1;

typedef struct neptune_product_dual_channel_record_v1 {
    uint64_t reference_timestamp;
    uint32_t fft_size;
    uint32_t element_count;
    uint32_t averaging_count;
    int32_t rx1_scale_q16_16;
    int32_t rx2_scale_q16_16;
    uint16_t product_kind;
    uint8_t encoding;
    uint8_t reserved8;
    uint32_t reserved[4];
} neptune_product_dual_channel_record_v1;

typedef union neptune_product_metadata_v1 {
    neptune_product_fft_record_v1 fft;
    neptune_product_stft_record_v1 stft;
    neptune_product_detector_record_v1 detector;
    neptune_product_trigger_record_v1 trigger;
    neptune_product_dual_channel_record_v1 dual_channel;
    uint8_t bytes[NEPTUNE_PRODUCT_RECORD_METADATA_BYTES];
} neptune_product_metadata_v1;

typedef struct neptune_product_record_v1 {
    uint32_t struct_size;
    uint16_t abi_major;
    uint16_t abi_minor;
    uint32_t packet_type;
    uint32_t metadata_bytes;
    uint32_t flags;
    uint32_t reserved;
    neptune_product_metadata_v1 metadata;
} neptune_product_record_v1;

_Static_assert(sizeof(neptune_product_fft_record_v1) ==
                   NEPTUNE_PRODUCT_RECORD_METADATA_BYTES,
               "FFT product record size");
_Static_assert(sizeof(neptune_product_stft_record_v1) ==
                   NEPTUNE_PRODUCT_RECORD_METADATA_BYTES,
               "STFT product record size");
_Static_assert(sizeof(neptune_product_detector_record_v1) ==
                   NEPTUNE_PRODUCT_RECORD_METADATA_BYTES,
               "detector product record size");
_Static_assert(sizeof(neptune_product_trigger_record_v1) ==
                   NEPTUNE_PRODUCT_RECORD_METADATA_BYTES,
               "trigger product record size");
_Static_assert(sizeof(neptune_product_dual_channel_record_v1) ==
                   NEPTUNE_PRODUCT_RECORD_METADATA_BYTES,
               "dual-channel product record size");
_Static_assert(sizeof(neptune_product_metadata_v1) ==
                   NEPTUNE_PRODUCT_RECORD_METADATA_BYTES,
               "product metadata union size");
_Static_assert(offsetof(neptune_product_record_v1, metadata) == 24U,
               "product metadata offset");
_Static_assert(sizeof(neptune_product_record_v1) == NEPTUNE_PRODUCT_RECORD_BYTES,
               "product record size");

#endif
