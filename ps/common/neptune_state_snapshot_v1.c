#define _POSIX_C_SOURCE 200809L
#define _DARWIN_C_SOURCE

#include "neptune_state_snapshot_v1.h"

#include "neptune_edge_v1.h"

#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#ifndef O_CLOEXEC
#define O_CLOEXEC 0
#endif
#ifndef O_DIRECTORY
#define O_DIRECTORY 0
#endif
#ifndef O_NOFOLLOW
#define O_NOFOLLOW 0
#endif
#ifndef AT_SYMLINK_NOFOLLOW
#define AT_SYMLINK_NOFOLLOW 0
#endif

#define NSS_PATH_BYTES 1024U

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

static void store_u16(uint8_t *value, uint16_t number)
{
    value[0] = (uint8_t)number;
    value[1] = (uint8_t)(number >> 8);
}

static void store_u32(uint8_t *value, uint32_t number)
{
    value[0] = (uint8_t)number;
    value[1] = (uint8_t)(number >> 8);
    value[2] = (uint8_t)(number >> 16);
    value[3] = (uint8_t)(number >> 24);
}

static void store_u64(uint8_t *value, uint64_t number)
{
    store_u32(value, (uint32_t)number);
    store_u32(value + 4, (uint32_t)(number >> 32));
}

static bool pipeline_zero(const neptune_state_snapshot_v1 *snapshot)
{
    return snapshot->pipeline_enable_mask == 0U &&
           snapshot->pipeline_bypass_mask == 0U &&
           snapshot->output_product_mask == 0U &&
           snapshot->pipeline_revision == 0U && snapshot->sample_format == 0U &&
           snapshot->normalization_strategy == 0U &&
           snapshot->headroom_bits == 0U && snapshot->rounding_mode == 0U &&
           snapshot->fixed_shift == 0U && snapshot->validity_policy == 0U &&
           snapshot->pipeline_flags == 0U;
}

static int validate_snapshot(const neptune_state_snapshot_v1 *snapshot)
{
    const uint32_t pipeline_mask =
        NEPTUNE_EDGE_PIPELINE_BLOCK_RAW_TAP |
        NEPTUNE_EDGE_PIPELINE_BLOCK_DC_CORRECTION |
        NEPTUNE_EDGE_PIPELINE_BLOCK_IQ_CORRECTION |
        NEPTUNE_EDGE_PIPELINE_BLOCK_CHANNEL_CALIBRATION |
        NEPTUNE_EDGE_PIPELINE_BLOCK_EQUALIZER |
        NEPTUNE_EDGE_PIPELINE_BLOCK_VALIDITY |
        NEPTUNE_EDGE_PIPELINE_BLOCK_NORMALIZER |
        NEPTUNE_EDGE_PIPELINE_BLOCK_QUANTIZER |
        NEPTUNE_EDGE_PIPELINE_BLOCK_DDC |
        NEPTUNE_EDGE_PIPELINE_BLOCK_FFT_STFT |
        NEPTUNE_EDGE_PIPELINE_BLOCK_DETECTORS |
        NEPTUNE_EDGE_PIPELINE_BLOCK_CROSS_CHANNEL;
    const uint32_t product_mask =
        (UINT32_C(1) << NEPTUNE_EDGE_PACKET_TYPE_RAW_IQ) |
        (UINT32_C(1) << NEPTUNE_EDGE_PACKET_TYPE_CALIBRATED_IQ) |
        (UINT32_C(1) << NEPTUNE_EDGE_PACKET_TYPE_NORMALIZED_IQ);
    const uint32_t change_flags =
        snapshot->flags & (NEPTUNE_STATE_SNAPSHOT_F_RF_CHANGE |
                           NEPTUNE_STATE_SNAPSHOT_F_PIPELINE_CHANGE |
                           NEPTUNE_STATE_SNAPSHOT_F_STREAM_CHANGE);
    if ((snapshot->flags & ~NEPTUNE_STATE_SNAPSHOT_F_KNOWN_MASK) != 0U ||
        (snapshot->flags & NEPTUNE_STATE_SNAPSHOT_F_RF_VALID) == 0U ||
        snapshot->publisher_epoch == 0U ||
        snapshot->publication_sequence == 0U ||
        snapshot->center_frequency_hz < UINT64_C(70000000) ||
        snapshot->center_frequency_hz > UINT64_C(6000000000) ||
        snapshot->internal_sample_rate_hz !=
            NEPTUNE_EDGE_INTERNAL_SAMPLE_RATE_HZ ||
        snapshot->egress_sample_rate_hz != NEPTUNE_EDGE_EGRESS_SAMPLE_RATE_HZ ||
        snapshot->rf_bandwidth_hz < UINT32_C(200000) ||
        snapshot->rf_bandwidth_hz > UINT32_C(56000000) ||
        snapshot->rx1_gain_mdb < -10000 || snapshot->rx1_gain_mdb > 73000 ||
        snapshot->rx2_gain_mdb < -10000 || snapshot->rx2_gain_mdb > 73000 ||
        snapshot->digital_gain_q16_16 <= 0 ||
        snapshot->temperature_mc < -40000 || snapshot->temperature_mc > 125000 ||
        snapshot->channel_mask == 0U || snapshot->channel_mask > 3U ||
        snapshot->rx1_gain_mode > NEPTUNE_EDGE_GAIN_MODE_HYBRID ||
        snapshot->rx2_gain_mode > NEPTUNE_EDGE_GAIN_MODE_HYBRID ||
        snapshot->pll_lock_mask > 3U || (snapshot->rf_flags & ~UINT32_C(1)) != 0U) {
        return -EINVAL;
    }
    if ((snapshot->flags & NEPTUNE_STATE_SNAPSHOT_F_INITIAL) != 0U) {
        if (change_flags != 0U || snapshot->changed_fields != 0U) {
            return -EINVAL;
        }
    } else if (change_flags == 0U || snapshot->changed_fields == 0U ||
               snapshot->configuration_revision == 0U) {
        return -EINVAL;
    }
    if ((snapshot->flags & NEPTUNE_STATE_SNAPSHOT_F_PIPELINE_VALID) == 0U) {
        return pipeline_zero(snapshot) &&
                       (snapshot->flags &
                        NEPTUNE_STATE_SNAPSHOT_F_PIPELINE_CHANGE) == 0U
                   ? 0
                   : -EINVAL;
    }
    if (((snapshot->pipeline_enable_mask | snapshot->pipeline_bypass_mask) &
         ~pipeline_mask) != 0U ||
        snapshot->output_product_mask == 0U ||
        (snapshot->output_product_mask & ~product_mask) != 0U ||
        snapshot->sample_format < NEPTUNE_EDGE_SAMPLE_FORMAT_S16 ||
        snapshot->sample_format > NEPTUNE_EDGE_SAMPLE_FORMAT_S8BF ||
        snapshot->normalization_strategy > NEPTUNE_EDGE_NORMALIZATION_STRATEGY_RMS ||
        snapshot->headroom_bits > 7U || snapshot->fixed_shift > 31U ||
        snapshot->rounding_mode !=
            NEPTUNE_EDGE_ROUNDING_MODE_ROUND_TO_NEAREST_EVEN) {
        return -EINVAL;
    }
    return 0;
}

int neptune_state_snapshot_v1_encode(
    const neptune_state_snapshot_v1 *snapshot,
    uint8_t output[NEPTUNE_STATE_SNAPSHOT_BYTES])
{
    uint32_t crc;
    if (snapshot == NULL || output == NULL || validate_snapshot(snapshot) != 0) {
        return -EINVAL;
    }
    memset(output, 0, NEPTUNE_STATE_SNAPSHOT_BYTES);
    memcpy(output, "NSSP", 4);
    store_u16(output + 4, NEPTUNE_STATE_SNAPSHOT_VERSION);
    store_u16(output + 6, NEPTUNE_STATE_SNAPSHOT_HEADER_BYTES);
    store_u32(output + 8, NEPTUNE_STATE_SNAPSHOT_BYTES);
    store_u32(output + 12, NEPTUNE_STATE_SNAPSHOT_ENDIAN_MARKER);
    store_u32(output + 16, snapshot->flags);
    store_u64(output + 24, snapshot->publisher_epoch);
    store_u64(output + 32, snapshot->publication_sequence);
    store_u32(output + 40, snapshot->configuration_revision);
    store_u32(output + 44, snapshot->calibration_revision);
    store_u32(output + 48, snapshot->device_state_revision);
    store_u64(output + 56, snapshot->activation_timestamp);
    store_u64(output + 64, snapshot->changed_fields);
    store_u64(output + 72, snapshot->center_frequency_hz);
    store_u32(output + 80, snapshot->internal_sample_rate_hz);
    store_u32(output + 84, snapshot->egress_sample_rate_hz);
    store_u32(output + 88, snapshot->rf_bandwidth_hz);
    store_u32(output + 92, (uint32_t)snapshot->rx1_gain_mdb);
    store_u32(output + 96, (uint32_t)snapshot->rx2_gain_mdb);
    store_u32(output + 100, (uint32_t)snapshot->digital_gain_q16_16);
    store_u32(output + 104, (uint32_t)snapshot->temperature_mc);
    store_u32(output + 108, snapshot->device_flags);
    store_u32(output + 112, snapshot->pipeline_enable_mask);
    store_u32(output + 116, snapshot->pipeline_bypass_mask);
    store_u32(output + 120, snapshot->output_product_mask);
    store_u32(output + 124, snapshot->pipeline_revision);
    store_u16(output + 128, snapshot->channel_mask);
    output[130] = snapshot->rx1_gain_mode;
    output[131] = snapshot->rx2_gain_mode;
    output[132] = snapshot->pll_lock_mask;
    output[133] = snapshot->sample_format;
    output[134] = snapshot->normalization_strategy;
    output[135] = snapshot->headroom_bits;
    output[136] = snapshot->rounding_mode;
    output[137] = snapshot->fixed_shift;
    store_u32(output + 140, snapshot->validity_policy);
    store_u32(output + 144, snapshot->pipeline_flags);
    store_u32(output + 148, snapshot->rf_flags);
    crc = neptune_edge_crc32c(output, NEPTUNE_STATE_SNAPSHOT_BYTES);
    store_u32(output + 20, crc);
    return 0;
}

int neptune_state_snapshot_v1_decode(const uint8_t *bytes, size_t length,
                                     neptune_state_snapshot_v1 *snapshot)
{
    uint8_t copy[NEPTUNE_STATE_SNAPSHOT_BYTES];
    uint32_t expected_crc;
    if (bytes == NULL || snapshot == NULL) {
        return -EINVAL;
    }
    if (length != NEPTUNE_STATE_SNAPSHOT_BYTES) {
        return -EMSGSIZE;
    }
    if (memcmp(bytes, "NSSP", 4) != 0) {
        return -EBADMSG;
    }
    if (load_u16(bytes + 4) != NEPTUNE_STATE_SNAPSHOT_VERSION ||
        load_u16(bytes + 6) != NEPTUNE_STATE_SNAPSHOT_HEADER_BYTES ||
        load_u32(bytes + 8) != NEPTUNE_STATE_SNAPSHOT_BYTES ||
        load_u32(bytes + 12) != NEPTUNE_STATE_SNAPSHOT_ENDIAN_MARKER) {
        return -EPROTONOSUPPORT;
    }
    if (load_u32(bytes + 52) != 0U || load_u16(bytes + 138) != 0U ||
        load_u32(bytes + 152) != 0U || load_u32(bytes + 156) != 0U) {
        return -EBADMSG;
    }
    memcpy(copy, bytes, sizeof(copy));
    expected_crc = load_u32(copy + 20);
    memset(copy + 20, 0, 4);
    if (neptune_edge_crc32c(copy, sizeof(copy)) != expected_crc) {
        return -EBADMSG;
    }
    memset(snapshot, 0, sizeof(*snapshot));
    snapshot->flags = load_u32(bytes + 16);
    snapshot->publisher_epoch = load_u64(bytes + 24);
    snapshot->publication_sequence = load_u64(bytes + 32);
    snapshot->configuration_revision = load_u32(bytes + 40);
    snapshot->calibration_revision = load_u32(bytes + 44);
    snapshot->device_state_revision = load_u32(bytes + 48);
    snapshot->activation_timestamp = load_u64(bytes + 56);
    snapshot->changed_fields = load_u64(bytes + 64);
    snapshot->center_frequency_hz = load_u64(bytes + 72);
    snapshot->internal_sample_rate_hz = load_u32(bytes + 80);
    snapshot->egress_sample_rate_hz = load_u32(bytes + 84);
    snapshot->rf_bandwidth_hz = load_u32(bytes + 88);
    snapshot->rx1_gain_mdb = (int32_t)load_u32(bytes + 92);
    snapshot->rx2_gain_mdb = (int32_t)load_u32(bytes + 96);
    snapshot->digital_gain_q16_16 = (int32_t)load_u32(bytes + 100);
    snapshot->temperature_mc = (int32_t)load_u32(bytes + 104);
    snapshot->device_flags = load_u32(bytes + 108);
    snapshot->pipeline_enable_mask = load_u32(bytes + 112);
    snapshot->pipeline_bypass_mask = load_u32(bytes + 116);
    snapshot->output_product_mask = load_u32(bytes + 120);
    snapshot->pipeline_revision = load_u32(bytes + 124);
    snapshot->channel_mask = load_u16(bytes + 128);
    snapshot->rx1_gain_mode = bytes[130];
    snapshot->rx2_gain_mode = bytes[131];
    snapshot->pll_lock_mask = bytes[132];
    snapshot->sample_format = bytes[133];
    snapshot->normalization_strategy = bytes[134];
    snapshot->headroom_bits = bytes[135];
    snapshot->rounding_mode = bytes[136];
    snapshot->fixed_shift = bytes[137];
    snapshot->validity_policy = load_u32(bytes + 140);
    snapshot->pipeline_flags = load_u32(bytes + 144);
    snapshot->rf_flags = load_u32(bytes + 148);
    return validate_snapshot(snapshot) == 0 ? 0 : -EBADMSG;
}

static int write_all(int descriptor, const uint8_t *bytes, size_t length)
{
    while (length != 0U) {
        ssize_t count = write(descriptor, bytes, length);
        if (count < 0 && errno == EINTR) {
            continue;
        }
        if (count < 0) {
            return -errno;
        }
        if (count == 0) {
            return -EIO;
        }
        bytes += (size_t)count;
        length -= (size_t)count;
    }
    return 0;
}

static int validate_file_metadata(
    const struct stat *metadata, neptune_state_snapshot_file_id *file_id)
{
    if (!S_ISREG(metadata->st_mode) || metadata->st_nlink != 1 ||
        (metadata->st_mode & (S_IWGRP | S_IWOTH)) != 0) {
        return -EPERM;
    }
    if (metadata->st_size != (off_t)NEPTUNE_STATE_SNAPSHOT_BYTES) {
        return -EMSGSIZE;
    }
    memset(file_id, 0, sizeof(*file_id));
    file_id->device = (uint64_t)metadata->st_dev;
    file_id->inode = (uint64_t)metadata->st_ino;
    file_id->size = (uint64_t)metadata->st_size;
#if defined(__APPLE__)
    file_id->modification_seconds = (uint64_t)metadata->st_mtimespec.tv_sec;
    file_id->modification_nanoseconds =
        (uint64_t)metadata->st_mtimespec.tv_nsec;
    file_id->change_seconds = (uint64_t)metadata->st_ctimespec.tv_sec;
    file_id->change_nanoseconds = (uint64_t)metadata->st_ctimespec.tv_nsec;
#else
    file_id->modification_seconds = (uint64_t)metadata->st_mtim.tv_sec;
    file_id->modification_nanoseconds = (uint64_t)metadata->st_mtim.tv_nsec;
    file_id->change_seconds = (uint64_t)metadata->st_ctim.tv_sec;
    file_id->change_nanoseconds = (uint64_t)metadata->st_ctim.tv_nsec;
#endif
    return 0;
}

static int split_path(const char *path, char directory[NSS_PATH_BYTES],
                      char basename[NSS_PATH_BYTES])
{
    const char *slash;
    size_t directory_length;
    size_t basename_length;
    if (path == NULL || path[0] == '\0') {
        return -EINVAL;
    }
    slash = strrchr(path, '/');
    if (slash == NULL) {
        directory_length = 1U;
        basename_length = strlen(path);
        if (basename_length >= NSS_PATH_BYTES) {
            return -ENAMETOOLONG;
        }
        memcpy(directory, ".", 2);
        memcpy(basename, path, basename_length + 1U);
    } else {
        directory_length = slash == path ? 1U : (size_t)(slash - path);
        basename_length = strlen(slash + 1);
        if (directory_length >= NSS_PATH_BYTES || basename_length >= NSS_PATH_BYTES) {
            return -ENAMETOOLONG;
        }
        if (slash == path) {
            memcpy(directory, "/", 2);
        } else {
            memcpy(directory, path, directory_length);
            directory[directory_length] = '\0';
        }
        memcpy(basename, slash + 1, basename_length + 1U);
    }
    if (basename_length == 0U || strcmp(basename, ".") == 0 ||
        strcmp(basename, "..") == 0 || directory_length >= NSS_PATH_BYTES ||
        basename_length >= NSS_PATH_BYTES) {
        return -EINVAL;
    }
    return 0;
}

int neptune_state_snapshot_v1_publish_atomic(
    const char *path, const neptune_state_snapshot_v1 *snapshot)
{
    uint8_t wire[NEPTUNE_STATE_SNAPSHOT_BYTES];
    char directory[NSS_PATH_BYTES];
    char basename[NSS_PATH_BYTES];
    char temporary[NSS_PATH_BYTES];
    struct stat metadata;
    int directory_fd = -1;
    int temporary_fd = -1;
    int result;
    int count;
    temporary[0] = '\0';
    if (neptune_state_snapshot_v1_encode(snapshot, wire) != 0) {
        return -EINVAL;
    }
    result = split_path(path, directory, basename);
    if (result != 0) {
        return result;
    }
    directory_fd = open(directory, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    if (directory_fd < 0) {
        return -errno;
    }
    if (fstatat(directory_fd, basename, &metadata, AT_SYMLINK_NOFOLLOW) == 0) {
        if (!S_ISREG(metadata.st_mode)) {
            result = -EPERM;
            goto cleanup;
        }
    } else if (errno != ENOENT) {
        result = -errno;
        goto cleanup;
    }
    count = snprintf(temporary, sizeof(temporary),
                     ".%s.tmp.%016llx.%016llx", basename,
                     (unsigned long long)snapshot->publisher_epoch,
                     (unsigned long long)snapshot->publication_sequence);
    if (count < 0 || (size_t)count >= sizeof(temporary)) {
        result = -ENAMETOOLONG;
        goto cleanup;
    }
    temporary_fd = openat(directory_fd, temporary,
                          O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                          S_IRUSR | S_IWUSR | S_IRGRP);
    if (temporary_fd < 0) {
        result = -errno;
        goto cleanup;
    }
    result = write_all(temporary_fd, wire, sizeof(wire));
    if (result == 0 && fsync(temporary_fd) != 0) {
        result = -errno;
    }
    if (close(temporary_fd) != 0 && result == 0) {
        result = -errno;
    }
    temporary_fd = -1;
    if (result == 0 && renameat(directory_fd, temporary, directory_fd, basename) != 0) {
        result = -errno;
    }
    if (result == 0 && fsync(directory_fd) != 0) {
        result = -errno;
    }

cleanup:
    if (temporary_fd >= 0) {
        (void)close(temporary_fd);
    }
    if (temporary[0] != '\0') {
        (void)unlinkat(directory_fd, temporary, 0);
    }
    (void)close(directory_fd);
    return result;
}

int neptune_state_snapshot_v1_read_file_identified(
    const char *path, neptune_state_snapshot_v1 *snapshot,
    neptune_state_snapshot_file_id *file_id)
{
    uint8_t wire[NEPTUNE_STATE_SNAPSHOT_BYTES];
    struct stat metadata;
    size_t consumed = 0U;
    int descriptor;
    int result = 0;
    if (path == NULL || path[0] == '\0' || snapshot == NULL || file_id == NULL) {
        return -EINVAL;
    }
    descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (descriptor < 0) {
        return -errno;
    }
    if (fstat(descriptor, &metadata) != 0) {
        result = -errno;
        goto cleanup;
    }
    result = validate_file_metadata(&metadata, file_id);
    if (result != 0) {
        goto cleanup;
    }
    while (consumed < sizeof(wire)) {
        ssize_t count = read(descriptor, wire + consumed, sizeof(wire) - consumed);
        if (count < 0 && errno == EINTR) {
            continue;
        }
        if (count < 0) {
            result = -errno;
            goto cleanup;
        }
        if (count == 0) {
            result = -EMSGSIZE;
            goto cleanup;
        }
        consumed += (size_t)count;
    }
    result = neptune_state_snapshot_v1_decode(wire, sizeof(wire), snapshot);

cleanup:
    if (close(descriptor) != 0 && result == 0) {
        result = -errno;
    }
    return result;
}

int neptune_state_snapshot_v1_read_file(
    const char *path, neptune_state_snapshot_v1 *snapshot)
{
    neptune_state_snapshot_file_id ignored;
    return neptune_state_snapshot_v1_read_file_identified(path, snapshot,
                                                           &ignored);
}

int neptune_state_snapshot_v1_file_identity(
    const char *path, neptune_state_snapshot_file_id *file_id)
{
    struct stat metadata;
    if (path == NULL || path[0] == '\0' || file_id == NULL) {
        return -EINVAL;
    }
    if (lstat(path, &metadata) != 0) {
        return -errno;
    }
    return validate_file_metadata(&metadata, file_id);
}
