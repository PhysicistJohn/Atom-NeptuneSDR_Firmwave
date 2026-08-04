/*
 * NeptuneSDR P210 guest raw-IQ streamer (Neptune Edge v1 / NEDP).
 *
 * This program runs inside the ARM guest.  It reads the continuous Linux IIO
 * buffer produced by the ADI cf_axi_adc/axi_dmac drivers into a SPSC byte
 * ring and emits raw IQ16LE samples as Neptune Edge v1 (NEDP) UDP datagrams:
 * either S16, a zero-transform pass-through of the DMA bytes marshalled with
 * a scatter-gather sendmsg, or S12P, which bit-packs the two 12-bit ADC
 * codes of each complex sample into three bytes (25% wire reduction).
 *
 * The path is IIO-DMAC -> kernel buffer -> read -> ring -> NEDP/UDP.  It
 * claims no zero-copy PL streaming and no kernel-side overrun visibility:
 * DMA overruns inside the kernel are invisible to this program and are
 * detected host-side by sample-content continuity checks, while guest-side
 * ring overruns are reported honestly through the NEDP DISCONTINUITY
 * extension and discontinuity revision counter.
 *
 * Known limit: the wire's lost_input_samples field is 32 bits, so a single
 * discard episode longer than 2^32 frames (about 70 s of continuous
 * full-rate loss with no datagrams escaping) saturates the count; the
 * unreportable excess shifts the timestamp domain by the same amount.
 *
 * The program is intentionally self-contained so Zig can produce a static
 * ARM EABI executable for the released Pluto userspace.
 *
 * SPDX-License-Identifier: MIT
 */

#define _GNU_SOURCE

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

/* Contract constants.  The raw-stream interface spec and its parity test
 * refine exactly these macros; do not add contract values without updating
 * specs/p210-raw-stream-interface-v1.json. */
#define NEDP_MAGIC_0               'N'
#define NEDP_MAGIC_1               'E'
#define NEDP_MAGIC_2               'D'
#define NEDP_MAGIC_3               'P'
#define NEDP_PROTOCOL_VERSION      1U
#define NEDP_HEADER_BYTES          64U
#define NEDP_HEADER_CRC_OFFSET     60U
#define NEDP_PACKET_RAW_IQ         1U
#define NEDP_FORMAT_S16            1U
#define NEDP_FORMAT_S12P           2U
#define NEDP_FLAG_DISCONTINUITY    UINT32_C(1)
#define NEDP_FLAG_OVERFLOW         UINT32_C(32)
#define NEDP_FLAG_PAYLOAD_CRC      UINT32_C(256)
#define NEDP_EXT_RF_STATE          1U
#define NEDP_EXT_DISCONTINUITY     4U
#define NEDP_EXT_PAYLOAD_CRC       255U
#define NEDP_RF_STATE_BYTES        48U
#define NEDP_DISCONTINUITY_BYTES   32U
#define NEDP_PAYLOAD_CRC_BYTES     16U
#define NEDP_DISC_REASON_FIFO_OVERFLOW 2U

#define IQ_UDP_PORT                55000U
#define IQ_DEST_DEFAULT            "10.0.2.2:55000"
#define IQ_SAMPLES_DEFAULT         160U
#define IQ_STREAM_ID               UINT32_C(1)
#define IQ_SAMPLE_RATE_HZ          UINT32_C(61440000)
#define IQ_RF_BANDWIDTH_HZ         UINT32_C(50000000)
#define IQ_MAX_DATAGRAM_BYTES      65507U

#define S16_BYTES_PER_COMPLEX      4U
#define S12P_BYTES_PER_COMPLEX     3U

/* Internal (non-contract) tuning constants. */
#define P210IQ_RING_DEFAULT_BYTES   (UINT64_C(16) * 1024 * 1024)
#define P210IQ_RING_MAX_BYTES       (UINT64_C(128) * 1024 * 1024)
#define P210IQ_DISCARD_BYTES        (UINT64_C(64) * 1024)
#define P210IQ_S12P_BUFFER_BYTES    (UINT64_C(4) * 1024 * 1024)
#define P210IQ_SOCKET_SNDBUF        (4 * 1024 * 1024)
#define P210IQ_SEND_BUDGET_NS       UINT64_C(1000000000)
#define P210IQ_IDLE_SLEEP_NS        200000L
#define P210IQ_PROGRESS_INTERVAL    1024U
#define P210IQ_EVENT_SLOTS          16U
#define P210IQ_IIO_BUFFER_LENGTH    "65536\n"
#define P210IQ_HEADER_MAX_BYTES     (NEDP_HEADER_BYTES + NEDP_RF_STATE_BYTES + \
                                     NEDP_DISCONTINUITY_BYTES + NEDP_PAYLOAD_CRC_BYTES)

struct p210iq_options {
    struct sockaddr_in destination;
    unsigned int format;
    unsigned int channels;
    uint32_t samples_per_datagram;
    uint64_t ring_bytes;
    int payload_crc;
};

struct p210iq_ring {
    uint8_t *data;
    uint64_t capacity;
    uint64_t head __attribute__((aligned(64)));
    uint64_t tail __attribute__((aligned(64)));
};

struct p210iq_disc_event {
    uint64_t lost_samples;
    /* Absolute stream index (delivered + lost frames) of the first post-gap
     * frame.  The sender applies the timestamp jump only once it has sent
     * every pre-gap frame, so the DISCONTINUITY rides the first datagram
     * whose payload is genuinely post-gap data. */
    uint64_t apply_at_frames;
    uint64_t last_good_timestamp;
    /* Assigned by the sender when the event is attached to a datagram; the
     * codec requires it to equal that datagram's sample_timestamp. */
    uint64_t first_valid_timestamp;
};

struct p210iq_disc_queue {
    struct p210iq_disc_event slots[P210IQ_EVENT_SLOTS];
    uint64_t head __attribute__((aligned(64)));
    uint64_t tail __attribute__((aligned(64)));
};

struct p210iq_shared {
    struct p210iq_ring ring;
    struct p210iq_disc_queue events;
    uint64_t frame_size;
    int iio_fd;
    uint8_t *discard_scratch;
    uint8_t *s12p_payload;
    uint8_t *s12p_staging;
    int socket_fd;
    struct p210iq_options options;
    uint64_t center_frequency_hz;
    uint16_t channel_mask;
    uint8_t *header_buffer;
    int discarding;
    uint64_t disc_event_lost;
    uint64_t disc_event_first_bad;
    /* Capture-thread-only accumulator for episodes that arrive while the
     * event queue is full; folded into the next published event so published
     * slots are never rewritten. */
    uint64_t disc_overflow_lost;
    /* Sender counters observed by the log line. */
    uint64_t lost_frames_total;
};

static struct p210iq_shared shared;

static void put_le16(uint8_t *destination, uint16_t value)
{
    destination[0] = (uint8_t)value;
    destination[1] = (uint8_t)(value >> 8);
}

static void put_le32(uint8_t *destination, uint32_t value)
{
    destination[0] = (uint8_t)value;
    destination[1] = (uint8_t)(value >> 8);
    destination[2] = (uint8_t)(value >> 16);
    destination[3] = (uint8_t)(value >> 24);
}

static void put_le64(uint8_t *destination, uint64_t value)
{
    put_le32(destination, (uint32_t)value);
    put_le32(destination + 4, (uint32_t)(value >> 32));
}

static uint16_t get_le16(const uint8_t *source)
{
    return (uint16_t)(source[0] | ((uint16_t)source[1] << 8));
}

#ifdef NEPTUNE_IQ_SELFTEST
static uint32_t get_le32(const uint8_t *source)
{
    return (uint32_t)source[0] | ((uint32_t)source[1] << 8) |
           ((uint32_t)source[2] << 16) | ((uint32_t)source[3] << 24);
}
#endif

/* CRC-32C (Castagnoli), reflected polynomial 0x82F63B78, init and final XOR
 * 0xFFFFFFFF — bit-exact with the twin's edge_protocol.crc32c. */
static uint32_t crc32c_table[256];

static void crc32c_init(void)
{
    unsigned int index;
    unsigned int bit;

    for (index = 0; index < 256; index++) {
        uint32_t crc = index;

        for (bit = 0; bit < 8; bit++) {
            uint32_t mask = 0U - (crc & 1U);
            crc = (crc >> 1) ^ (UINT32_C(0x82f63b78) & mask);
        }
        crc32c_table[index] = crc;
    }
}

static uint32_t crc32c_update(uint32_t crc, const uint8_t *bytes, size_t count)
{
    size_t index;

    for (index = 0; index < count; index++) {
        crc = (crc >> 8) ^ crc32c_table[(crc ^ bytes[index]) & 0xffU];
    }
    return crc;
}

static uint32_t crc32c_bytes(const uint8_t *bytes, size_t count)
{
    return crc32c_update(UINT32_MAX, bytes, count) ^ UINT32_MAX;
}

#ifndef NEPTUNE_IQ_SELFTEST

static char adc_sysfs[160];
static char phy_sysfs[160];
static char adc_device[64];

static _Noreturn void fail(const char *what)
{
    int saved = errno;

    fprintf(stderr, "NEPTUNE_IQ fatal=%s errno=%d (%s)\n",
            what, saved, strerror(saved));
    exit(1);
}

static uint64_t monotonic_nanoseconds(void)
{
    struct timespec now;

    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) {
        fail("clock_gettime");
    }
    return (uint64_t)now.tv_sec * UINT64_C(1000000000) +
           (uint64_t)now.tv_nsec;
}

static int read_name(const char *path, char *value, size_t capacity)
{
    int fd = open(path, O_RDONLY);
    ssize_t count;

    if (fd < 0) {
        return -1;
    }
    count = read(fd, value, capacity - 1);
    close(fd);
    if (count <= 0) {
        return -1;
    }
    while (count > 0 && (value[count - 1] == '\n' || value[count - 1] == '\r')) {
        count--;
    }
    value[count] = '\0';
    return 0;
}

static int find_iio_device(const char *wanted, char *sysfs, size_t sysfs_size,
                           char *device, size_t device_size)
{
    unsigned int index;

    for (index = 0; index < 32; index++) {
        char path[192];
        char name[96];

        snprintf(path, sizeof(path),
                 "/sys/bus/iio/devices/iio:device%u/name", index);
        if (read_name(path, name, sizeof(name)) == 0 && !strcmp(name, wanted)) {
            snprintf(sysfs, sysfs_size,
                     "/sys/bus/iio/devices/iio:device%u", index);
            if (device && device_size) {
                snprintf(device, device_size, "/dev/iio:device%u", index);
            }
            return 0;
        }
    }
    errno = ENODEV;
    return -1;
}

static void write_all_fd(int fd, const void *source, size_t count,
                         const char *what)
{
    const uint8_t *bytes = source;

    while (count) {
        ssize_t written = write(fd, bytes, count);

        if (written < 0 && errno == EINTR) {
            continue;
        }
        if (written <= 0) {
            fail(what);
        }
        bytes += written;
        count -= (size_t)written;
    }
}

static void write_text(const char *path, const char *text)
{
    int fd = open(path, O_WRONLY);

    if (fd < 0) {
        fail(path);
    }
    write_all_fd(fd, text, strlen(text), path);
    if (close(fd) != 0) {
        fail(path);
    }
}

static void write_relative(const char *base, const char *relative,
                           const char *text)
{
    char path[256];

    snprintf(path, sizeof(path), "%s/%s", base, relative);
    write_text(path, text);
}

static uint64_t read_uint_relative(const char *base, const char *relative)
{
    char path[256];
    char text[64];
    char *end;
    unsigned long long parsed;
    int count;

    count = snprintf(path, sizeof(path), "%s/%s", base, relative);
    if (count < 0 || (size_t)count >= sizeof(path)) {
        errno = ENAMETOOLONG;
        fail("IIO attribute path");
    }
    if (read_name(path, text, sizeof(text)) != 0) {
        fail(path);
    }
    errno = 0;
    parsed = strtoull(text, &end, 10);
    while (*end && isspace((unsigned char)*end)) {
        end++;
    }
    if (errno || end == text || *end || !parsed) {
        errno = EINVAL;
        fail(path);
    }
    return (uint64_t)parsed;
}

static void configure_wideband(void)
{
    uint64_t sample_rate;
    uint64_t bandwidth;

    write_relative(phy_sysfs, "in_voltage_sampling_frequency", "61440000\n");
    write_relative(phy_sysfs, "in_voltage_rf_bandwidth", "50000000\n");
    sample_rate = read_uint_relative(phy_sysfs, "in_voltage_sampling_frequency");
    bandwidth = read_uint_relative(phy_sysfs, "in_voltage_rf_bandwidth");
    if (sample_rate != IQ_SAMPLE_RATE_HZ || bandwidth != IQ_RF_BANDWIDTH_HZ) {
        errno = ENXIO;
        fail("wideband configuration readback");
    }
    shared.center_frequency_hz = read_uint_relative(
        phy_sysfs, "out_altvoltage0_RX_LO_frequency");
    fprintf(stderr,
            "NEPTUNE_IQ configured sample-rate=%llu rf-bandwidth=%llu center-frequency=%llu\n",
            (unsigned long long)sample_rate,
            (unsigned long long)bandwidth,
            (unsigned long long)shared.center_frequency_hz);
}

static void configure_scan_elements(void)
{
    unsigned int channel;
    unsigned int enabled = shared.options.channels * 2U;

    write_relative(adc_sysfs, "buffer/enable", "0\n");
    for (channel = 0; channel < 4; channel++) {
        char relative[80];

        snprintf(relative, sizeof(relative),
                 "scan_elements/in_voltage%u_en", channel);
        write_relative(adc_sysfs, relative, channel < enabled ? "1\n" : "0\n");
    }
    write_relative(adc_sysfs, "buffer/length", P210IQ_IIO_BUFFER_LENGTH);
}

static uint64_t ring_used(const struct p210iq_ring *ring)
{
    uint64_t tail = __atomic_load_n(&ring->tail, __ATOMIC_ACQUIRE);
    uint64_t head = __atomic_load_n(&ring->head, __ATOMIC_ACQUIRE);

    return tail - head;
}

/* Returns 0 once the event is published, or -1 when the queue is full.  A
 * published slot is never rewritten: the capture thread folds overflow into
 * the next event it manages to publish. */
static int disc_queue_push(struct p210iq_disc_queue *queue,
                           const struct p210iq_disc_event *event)
{
    uint64_t tail = __atomic_load_n(&queue->tail, __ATOMIC_RELAXED);
    uint64_t head = __atomic_load_n(&queue->head, __ATOMIC_ACQUIRE);

    if (tail - head >= P210IQ_EVENT_SLOTS) {
        return -1;
    }
    queue->slots[tail % P210IQ_EVENT_SLOTS] = *event;
    __atomic_store_n(&queue->tail, tail + 1, __ATOMIC_RELEASE);
    return 0;
}

static int disc_queue_pop(struct p210iq_disc_queue *queue,
                          struct p210iq_disc_event *event)
{
    uint64_t head = __atomic_load_n(&queue->head, __ATOMIC_RELAXED);
    uint64_t tail = __atomic_load_n(&queue->tail, __ATOMIC_ACQUIRE);

    if (head >= tail) {
        return 0;
    }
    *event = queue->slots[head % P210IQ_EVENT_SLOTS];
    __atomic_store_n(&queue->head, head + 1, __ATOMIC_RELEASE);
    return 1;
}

/* Reads the oldest event without consuming it.  The sender must see every
 * event before sending the frames at its boundary, so events are peeked
 * before each datagram and only popped once applied. */
static int disc_queue_peek(const struct p210iq_disc_queue *queue,
                           struct p210iq_disc_event *event)
{
    uint64_t head = __atomic_load_n(&queue->head, __ATOMIC_RELAXED);
    uint64_t tail = __atomic_load_n(&queue->tail, __ATOMIC_ACQUIRE);

    if (head >= tail) {
        return 0;
    }
    *event = queue->slots[head % P210IQ_EVENT_SLOTS];
    return 1;
}

static void publish_discard_event(void)
{
    struct p210iq_disc_event event;

    if (!shared.discarding) {
        return;
    }
    shared.discarding = 0;
    if (!shared.disc_event_lost && !shared.disc_overflow_lost) {
        /* Tiny episode: the in-flight frame completed without losing a whole
         * frame.  Nothing to report; the stream stays gap-free. */
        shared.disc_event_lost = 0;
        return;
    }
    event.lost_samples = shared.disc_event_lost + shared.disc_overflow_lost;
    /* The wire field is 32 bits; clamp so the cursor advance and the
     * reported lost_input_samples can never disagree. */
    if (event.lost_samples > UINT32_MAX) {
        event.lost_samples = UINT32_MAX;
    }
    /* apply_at is expressed in ring consumption units: the first post-gap
     * frame is appended at the current tail, so it will be the frame at
     * which the sender's delivered count reaches tail-in-frames.  (The
     * absolute stream index differs by the frames discarded so far; that
     * domain is carried separately for last_good_timestamp.) */
    event.apply_at_frames =
        __atomic_load_n(&shared.ring.tail, __ATOMIC_RELAXED) /
        shared.frame_size;
    event.last_good_timestamp = shared.disc_event_first_bad ?
        shared.disc_event_first_bad - 1 : 0;
    if (disc_queue_push(&shared.events, &event) != 0) {
        /* Keep the totals for the next publish instead of rewriting a slot
         * that is already visible to the sender. */
        shared.disc_overflow_lost += event.lost_samples;
        shared.disc_event_lost = 0;
        fprintf(stderr,
                "NEPTUNE_IQ overrun=ring-full lost-frames=%llu event-queue=full\n",
                (unsigned long long)event.lost_samples);
        return;
    }
    fprintf(stderr,
            "NEPTUNE_IQ overrun=ring-full lost-frames=%llu discontinuity-revision-pending\n",
            (unsigned long long)event.lost_samples);
    shared.disc_overflow_lost = 0;
    shared.disc_event_lost = 0;
}

/* Copies the final `count` bytes just appended at the ring tail back out
 * into `carry`; used when a short read ends mid scan frame. */
static void ring_rewind_partial(struct p210iq_ring *ring, uint64_t tail,
                                uint64_t count, uint8_t *carry)
{
    uint64_t index;

    for (index = 0; index < count; index++) {
        uint64_t position = (tail - count + index) % ring->capacity;

        carry[index] = ring->data[position];
    }
}

static void *capture_thread(void *argument)
{
    struct p210iq_shared *state = argument;
    struct p210iq_ring *ring = &state->ring;
    /* A scan frame is at most 8 bytes (2 RX chains x IQ16), so both carry
     * buffers are tiny.  The ring only ever gains whole frames: partial
     * tails are rewound into `carry`, and a discard episode's trailing
     * partial frame is assembled in `disc_partial` so the stream stays
     * frame-aligned across an overrun.  `stream_frames` is the absolute
     * index of the next frame to leave the kernel (delivered + lost), which
     * is the timestamp domain the sender reports. */
    uint8_t carry[2 * S16_BYTES_PER_COMPLEX];
    uint64_t carry_len = 0;
    uint8_t disc_partial[2 * S16_BYTES_PER_COMPLEX];
    uint64_t disc_partial_len = 0;
    uint64_t stream_frames = 0;

    for (;;) {
        uint64_t used = ring_used(ring);
        uint64_t free_bytes = ring->capacity - used;
        uint64_t reinsert = state->discarding ? disc_partial_len : carry_len;

        if (free_bytes >= state->frame_size + reinsert) {
            uint64_t tail = __atomic_load_n(&ring->tail, __ATOMIC_RELAXED);
            uint64_t start = tail % ring->capacity;
            uint64_t want;
            uint64_t first;
            uint64_t prepended;
            struct iovec iov[2];
            int iov_count = 1;
            ssize_t count;
            uint64_t rem;

            if (state->discarding) {
                /* Leaving a discard episode: the assembled bytes are the
                 * prefix of the first post-gap frame, i.e. good data. */
                carry_len = disc_partial_len;
                memcpy(carry, disc_partial, disc_partial_len);
                disc_partial_len = 0;
                publish_discard_event();
            }
            prepended = carry_len;
            if (carry_len) {
                memcpy(ring->data + start, carry, carry_len);
                __atomic_add_fetch(&ring->tail, carry_len, __ATOMIC_RELEASE);
                tail += carry_len;
                start = tail % ring->capacity;
                free_bytes -= carry_len;
                carry_len = 0;
            }

            want = free_bytes - free_bytes % state->frame_size;
            first = ring->capacity - start;
            if (first > want) {
                first = want;
            }
            iov[0].iov_base = ring->data + start;
            iov[0].iov_len = first;
            if (want > first) {
                iov[1].iov_base = ring->data;
                iov[1].iov_len = want - first;
                iov_count = 2;
            }
            do {
                count = readv(state->iio_fd, iov, iov_count);
            } while (count < 0 && errno == EINTR);
            if (count <= 0) {
                fail("IIO RX readv");
            }
            __atomic_add_fetch(&ring->tail, (uint64_t)count, __ATOMIC_RELEASE);
            tail += (uint64_t)count;
            rem = (prepended + (uint64_t)count) % state->frame_size;
            if (rem) {
                /* The appended stream ends mid frame: rewind the partial
                 * tail into carry for the next iteration. */
                ring_rewind_partial(ring, tail, rem, carry);
                carry_len = rem;
                tail -= rem;
                __atomic_store_n(&ring->tail, tail, __ATOMIC_RELEASE);
            }
            stream_frames +=
                (prepended + (uint64_t)count - rem) / state->frame_size;
        } else {
            /* The sender fell behind.  Keep draining the kernel so the DMA
             * engine never blocks, and report the gap as a discontinuity. */
            ssize_t count;
            ssize_t index;

            do {
                count = read(state->iio_fd, state->discard_scratch,
                             P210IQ_DISCARD_BYTES);
            } while (count < 0 && errno == EINTR);
            if (count <= 0) {
                fail("IIO RX discard read");
            }
            if (!state->discarding) {
                state->discarding = 1;
                state->disc_event_lost = 0;
                state->disc_event_first_bad = stream_frames;
                if (carry_len) {
                    /* The carried prefix belongs to the frame whose tail is
                     * about to be discarded; seed the loss assembly so the
                     * byte stream stays frame-aligned. */
                    memcpy(disc_partial, carry, carry_len);
                    disc_partial_len = carry_len;
                    carry_len = 0;
                }
            }
            for (index = 0; index < count; index++) {
                disc_partial[disc_partial_len++] =
                    state->discard_scratch[index];
                if (disc_partial_len == state->frame_size) {
                    disc_partial_len = 0;
                    if (state->disc_event_lost < UINT32_MAX) {
                        state->disc_event_lost++;
                    }
                    state->lost_frames_total++;
                    stream_frames++;
                }
            }
        }
    }
}

#endif /* !NEPTUNE_IQ_SELFTEST */

static size_t build_extensions(uint8_t *buffer,
                               const struct p210iq_disc_event *event,
                               uint32_t payload_crc, int with_payload_crc,
                               uint16_t channel_mask)
{
    uint8_t *cursor = buffer;

    /* RF_STATE is mandatory for IQ packets; it is always the first
     * extension so typed codes remain strictly ascending. */
    put_le16(cursor, NEDP_EXT_RF_STATE);
    put_le16(cursor + 2, NEDP_RF_STATE_BYTES / 4U);
    put_le32(cursor + 4, 0);
    cursor += 8;
    put_le64(cursor, shared.center_frequency_hz);
    put_le32(cursor + 8, IQ_SAMPLE_RATE_HZ);
    put_le32(cursor + 12, IQ_RF_BANDWIDTH_HZ);
    put_le32(cursor + 16, 0);                /* rx1_gain_mdb */
    put_le32(cursor + 20, 0);                /* rx2_gain_mdb */
    put_le32(cursor + 24, 0x10000);          /* digital_gain_q16_16 = 1.0 */
    put_le32(cursor + 28, 0);                /* temperature_mc */
    cursor[32] = 0;                          /* rx1_gain_mode */
    cursor[33] = 0;                          /* rx2_gain_mode */
    cursor[34] = 0;                          /* pll_lock_mask */
    cursor[35] = (uint8_t)channel_mask;
    put_le32(cursor + 36, 0);                /* device_flags */
    cursor += 40;

    if (event) {
        put_le16(cursor, NEDP_EXT_DISCONTINUITY);
        put_le16(cursor + 2, NEDP_DISCONTINUITY_BYTES / 4U);
        put_le32(cursor + 4, 0);
        cursor += 8;
        put_le16(cursor, NEDP_DISC_REASON_FIFO_OVERFLOW);
        put_le16(cursor + 2, 0);             /* action: none */
        put_le32(cursor + 4, (uint32_t)event->lost_samples);
        put_le64(cursor + 8, event->last_good_timestamp);
        put_le64(cursor + 16, event->first_valid_timestamp);
        cursor += 24;
    }

    if (with_payload_crc) {
        put_le16(cursor, NEDP_EXT_PAYLOAD_CRC);
        put_le16(cursor + 2, NEDP_PAYLOAD_CRC_BYTES / 4U);
        put_le32(cursor + 4, 0);
        cursor += 8;
        put_le32(cursor, payload_crc);
        put_le32(cursor + 4, 0);
        cursor += 8;
    }

    return (size_t)(cursor - buffer);
}

struct p210iq_header_fields {
    uint8_t packet_type;
    uint8_t sample_format;
    uint32_t flags;
    uint32_t stream_id;
    uint64_t sequence;
    uint64_t sample_timestamp;
    uint32_t sample_count;
    uint16_t channel_mask;
    uint32_t payload_length;
    uint32_t configuration_revision;
    uint32_t calibration_revision;
    uint32_t discontinuity_revision;
    uint32_t device_state_revision;
};

static uint16_t count_extensions(const uint8_t *extensions, size_t bytes)
{
    uint16_t count = 0;
    size_t offset = 0;

    while (offset < bytes) {
        size_t words = get_le16(extensions + offset + 2);

        offset += words * 4U;
        count++;
    }
    return count;
}

static size_t build_nedp_header(uint8_t *header,
                                const struct p210iq_header_fields *fields,
                                const uint8_t *extensions, size_t extension_bytes)
{
    size_t total = NEDP_HEADER_BYTES + extension_bytes;
    uint32_t crc;

    header[0] = NEDP_MAGIC_0;
    header[1] = NEDP_MAGIC_1;
    header[2] = NEDP_MAGIC_2;
    header[3] = NEDP_MAGIC_3;
    header[4] = NEDP_PROTOCOL_VERSION;
    header[5] = (uint8_t)(total / 4U);
    header[6] = fields->packet_type;
    header[7] = fields->sample_format;
    put_le32(header + 8, fields->flags);
    put_le32(header + 12, fields->stream_id);
    put_le64(header + 16, fields->sequence);
    put_le64(header + 24, fields->sample_timestamp);
    put_le32(header + 32, fields->sample_count);
    put_le16(header + 36, fields->channel_mask);
    put_le16(header + 38, count_extensions(extensions, extension_bytes));
    put_le32(header + 40, fields->payload_length);
    put_le32(header + 44, fields->configuration_revision);
    put_le32(header + 48, fields->calibration_revision);
    put_le32(header + 52, fields->discontinuity_revision);
    put_le32(header + 56, fields->device_state_revision);
    put_le32(header + NEDP_HEADER_CRC_OFFSET, 0);
    memcpy(header + NEDP_HEADER_BYTES, extensions, extension_bytes);

    /* The header CRC-32C spans header_words * 4 bytes — the base header plus
     * all extensions — with the CRC field itself zeroed. */
    crc = crc32c_bytes(header, total);
    put_le32(header + NEDP_HEADER_CRC_OFFSET, crc);
    return total;
}

#ifndef NEPTUNE_IQ_SELFTEST

static int wait_socket_sendable(int socket_fd, uint64_t deadline_ns)
{
    struct pollfd descriptor = {
        .fd = socket_fd,
        .events = POLLOUT,
        .revents = 0,
    };

    for (;;) {
        uint64_t now = monotonic_nanoseconds();
        uint64_t remaining;
        uint64_t milliseconds;
        int result;

        if (now >= deadline_ns) {
            errno = ETIMEDOUT;
            return -1;
        }
        remaining = deadline_ns - now;
        milliseconds = (remaining + UINT64_C(999999)) / UINT64_C(1000000);
        if (milliseconds > INT_MAX) {
            milliseconds = INT_MAX;
        }
        descriptor.revents = 0;
        result = poll(&descriptor, 1, (int)milliseconds);
        if (result < 0 && errno == EINTR) {
            continue;
        }
        if (result < 0) {
            return -1;
        }
        if (!result) {
            errno = ETIMEDOUT;
            return -1;
        }
        if (descriptor.revents & POLLOUT) {
            return 0;
        }
        if (descriptor.revents & (POLLERR | POLLHUP | POLLNVAL)) {
            errno = EPIPE;
            return -1;
        }
    }
}

static ssize_t send_datagram(struct p210iq_shared *state,
                             struct iovec *iov, int iov_count)
{
    struct msghdr message;

    memset(&message, 0, sizeof(message));
    message.msg_name = &state->options.destination;
    message.msg_namelen = sizeof(state->options.destination);
    message.msg_iov = iov;
    message.msg_iovlen = iov_count;

    for (;;) {
        ssize_t sent = sendmsg(state->socket_fd, &message, 0);

        if (sent < 0 && errno == EINTR) {
            continue;
        }
        if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            uint64_t deadline = monotonic_nanoseconds() +
                                P210IQ_SEND_BUDGET_NS;

            if (wait_socket_sendable(state->socket_fd, deadline) != 0) {
                /* Backpressure is never a reason to drop marshalled data;
                 * keep retrying and let the capture side report pressure. */
                fprintf(stderr, "NEPTUNE_IQ backpressure=send-budget\n");
                continue;
            }
            continue;
        }
        if (sent < 0) {
            return -1;
        }
        return sent;
    }
}

static void pin_thread(const char *name, unsigned int cpu)
{
#if defined(__linux__)
    cpu_set_t set;
    pthread_t self = pthread_self();

    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    if (pthread_setaffinity_np(self, sizeof(set), &set) != 0) {
        fprintf(stderr, "NEPTUNE_IQ warning=affinity thread=%s cpu=%u\n",
                name, cpu);
    }
#else
    (void)name;
    (void)cpu;
#endif
}

static void pack_s12p_frames(struct p210iq_shared *state, uint64_t ring_offset,
                             uint32_t sample_count, uint8_t *destination)
{
    const struct p210iq_ring *ring = &state->ring;
    uint64_t input_bytes = (uint64_t)sample_count * state->frame_size;
    uint64_t start = ring_offset % ring->capacity;
    uint64_t first = ring->capacity - start;
    uint8_t *staging = state->s12p_staging;
    uint8_t *cursor = destination;
    uint64_t index;

    /* Linearize at most two ring segments once, then pack contiguously. */
    if (first > input_bytes) {
        first = input_bytes;
    }
    memcpy(staging, ring->data + start, first);
    if (input_bytes > first) {
        memcpy(staging + first, ring->data, input_bytes - first);
    }
    for (index = 0; index + S16_BYTES_PER_COMPLEX <= input_bytes;
         index += S16_BYTES_PER_COMPLEX) {
        uint32_t word =
            ((uint32_t)get_le16(staging + index) & UINT32_C(0xfff)) |
            (((uint32_t)get_le16(staging + index + 2) & UINT32_C(0xfff))
             << 12);

        cursor[0] = (uint8_t)word;
        cursor[1] = (uint8_t)(word >> 8);
        cursor[2] = (uint8_t)(word >> 16);
        cursor += S12P_BYTES_PER_COMPLEX;
    }
}

static uint32_t payload_crc_ring(struct p210iq_shared *state,
                                 uint64_t ring_offset, uint64_t payload_bytes)
{
    const struct p210iq_ring *ring = &state->ring;
    uint64_t start = ring_offset % ring->capacity;
    uint64_t first = ring->capacity - start;
    uint32_t crc = UINT32_MAX;

    if (first > payload_bytes) {
        first = payload_bytes;
    }
    crc = crc32c_update(crc, ring->data + start, first);
    if (payload_bytes > first) {
        crc = crc32c_update(crc, ring->data, payload_bytes - first);
    }
    return crc ^ UINT32_MAX;
}

static void *sender_thread(void *argument)
{
    struct p210iq_shared *state = argument;
    const struct p210iq_options *options = &state->options;
    uint32_t stride = options->format == NEDP_FORMAT_S16 ?
        S16_BYTES_PER_COMPLEX : S12P_BYTES_PER_COMPLEX;
    uint32_t datagram_samples = options->samples_per_datagram;
    uint64_t sequence = 0;
    uint64_t delivered = 0;
    uint64_t cursor = 0;
    uint32_t discontinuity_revision = 0;
    uint64_t datagrams = 0;
    uint64_t frames_sent = 0;
    uint64_t bytes_sent = 0;
    struct p210iq_disc_event pending_event;
    int attach_disc = 0;

    pin_thread("sender", 1);

    for (;;) {
        uint64_t available_frames;
        uint32_t send_samples;
        struct p210iq_disc_event peeked;
        int have_peeked;

        /* Events are peeked, not popped, until their boundary frame is
         * reached: the sender must never consume a frame at or past an
         * unapplied event, or the gap would land mid-datagram unreported.
         * Peeking before every send makes that impossible by construction. */
        have_peeked = disc_queue_peek(&state->events, &peeked);
        while (have_peeked && delivered >= peeked.apply_at_frames) {
            disc_queue_pop(&state->events, &peeked);
            pending_event = peeked;
            cursor += pending_event.lost_samples;
            discontinuity_revision++;
            attach_disc = 1;
            have_peeked = disc_queue_peek(&state->events, &peeked);
        }

        available_frames = ring_used(&state->ring) / state->frame_size;

        /* While an unapplied event is queued, stop the datagram at the
         * boundary so the DISCONTINUITY extension rides the first genuinely
         * post-gap datagram. */
        if (have_peeked) {
            uint64_t to_boundary = peeked.apply_at_frames - delivered;

            send_samples = to_boundary < datagram_samples ?
                (uint32_t)to_boundary : datagram_samples;
        } else {
            send_samples = datagram_samples;
        }
        if (available_frames < send_samples) {
            struct timespec interval = {
                .tv_sec = 0,
                .tv_nsec = P210IQ_IDLE_SLEEP_NS,
            };

            nanosleep(&interval, NULL);
            continue;
        }

        {
            uint64_t payload_bytes = (uint64_t)send_samples *
                                     options->channels * stride;
            uint64_t ring_offset = __atomic_load_n(&state->ring.head,
                                                   __ATOMIC_RELAXED);
            struct p210iq_header_fields fields;
            uint8_t extensions[P210IQ_HEADER_MAX_BYTES - NEDP_HEADER_BYTES];
            size_t extension_bytes;
            uint32_t flags = 0;
            uint32_t payload_crc = 0;
            struct p210iq_disc_event *report_event = NULL;
            struct iovec iov[3];
            int iov_count;
            size_t header_bytes;
            ssize_t sent;

            if (attach_disc) {
                flags |= NEDP_FLAG_DISCONTINUITY | NEDP_FLAG_OVERFLOW;
                pending_event.first_valid_timestamp = cursor;
                report_event = &pending_event;
            }
            if (options->payload_crc) {
                if (options->format == NEDP_FORMAT_S16) {
                    payload_crc = payload_crc_ring(state, ring_offset,
                                                   payload_bytes);
                } else {
                    pack_s12p_frames(state, ring_offset, send_samples,
                                     state->s12p_payload);
                    payload_crc = crc32c_bytes(state->s12p_payload,
                                               payload_bytes);
                }
                flags |= NEDP_FLAG_PAYLOAD_CRC;
            } else if (options->format == NEDP_FORMAT_S12P) {
                pack_s12p_frames(state, ring_offset, send_samples,
                                 state->s12p_payload);
            }

            extension_bytes = build_extensions(extensions, report_event,
                                               payload_crc,
                                               options->payload_crc,
                                               state->channel_mask);

            memset(&fields, 0, sizeof(fields));
            fields.packet_type = NEDP_PACKET_RAW_IQ;
            fields.sample_format = (uint8_t)options->format;
            fields.flags = flags;
            fields.stream_id = IQ_STREAM_ID;
            fields.sequence = sequence;
            fields.sample_timestamp = cursor;
            fields.sample_count = send_samples;
            fields.channel_mask = state->channel_mask;
            fields.payload_length = (uint32_t)payload_bytes;
            fields.calibration_revision = 0;
            fields.discontinuity_revision = discontinuity_revision;
            header_bytes = build_nedp_header(state->header_buffer, &fields,
                                             extensions, extension_bytes);

            iov[0].iov_base = state->header_buffer;
            iov[0].iov_len = header_bytes;
            iov_count = 1;
            if (options->format == NEDP_FORMAT_S16) {
                uint64_t start = ring_offset % state->ring.capacity;
                uint64_t first = state->ring.capacity - start;

                if (first > payload_bytes) {
                    first = payload_bytes;
                }
                iov[iov_count].iov_base = state->ring.data + start;
                iov[iov_count].iov_len = first;
                iov_count++;
                if (payload_bytes > first) {
                    iov[iov_count].iov_base = state->ring.data;
                    iov[iov_count].iov_len = payload_bytes - first;
                    iov_count++;
                }
            } else {
                iov[iov_count].iov_base = state->s12p_payload;
                iov[iov_count].iov_len = payload_bytes;
                iov_count++;
            }

            sent = send_datagram(state, iov, iov_count);
            if (sent < 0) {
                fail("NEDP sendmsg");
            }
            attach_disc = 0;

            __atomic_add_fetch(&state->ring.head,
                               (uint64_t)send_samples * state->frame_size,
                               __ATOMIC_RELEASE);
            delivered += send_samples;
            cursor += send_samples;
            sequence++;
            datagrams++;
            frames_sent += send_samples;
            bytes_sent += header_bytes + payload_bytes;
            if (datagrams % P210IQ_PROGRESS_INTERVAL == 0) {
                fprintf(stderr,
                        "NEPTUNE_IQ transmitted sequence=%llu datagrams=%llu frames=%llu bytes=%llu\n",
                        (unsigned long long)sequence,
                        (unsigned long long)datagrams,
                        (unsigned long long)frames_sent,
                        (unsigned long long)bytes_sent);
            }
        }
    }
}

/* Stream only once the NIC has a carrier: datagrams sent into a down link
 * are dropped by the driver below the guest's visibility, which would burn
 * the opening seconds of the stream for nothing.  Proceeds after the deadline
 * regardless — a link that never comes up is a diagnostic, not a hang. */
static void wait_for_carrier(void)
{
    uint64_t deadline = monotonic_nanoseconds() + UINT64_C(15000000000);

    for (;;) {
        char value[8];

        if (read_name("/sys/class/net/eth0/carrier", value, sizeof(value)) == 0 &&
            !strcmp(value, "1")) {
            fprintf(stderr, "NEPTUNE_IQ carrier=up\n");
            return;
        }
        if (monotonic_nanoseconds() >= deadline) {
            fprintf(stderr, "NEPTUNE_IQ carrier=timeout streaming-anyway\n");
            return;
        }
        {
            struct timespec interval = { .tv_sec = 0, .tv_nsec = 50000000 };

            nanosleep(&interval, NULL);
        }
    }
}

static int create_udp_socket(void)
{
    int socket_fd = socket(AF_INET, SOCK_DGRAM, 0);
    int sndbuf = P210IQ_SOCKET_SNDBUF;
    int flags;

    if (socket_fd < 0) {
        fail("socket");
    }
    if (setsockopt(socket_fd, SOL_SOCKET, SO_SNDBUF, &sndbuf,
                   sizeof(sndbuf)) != 0) {
        fail("setsockopt SO_SNDBUF");
    }
    flags = fcntl(socket_fd, F_GETFL, 0);
    if (flags < 0 || fcntl(socket_fd, F_SETFL, flags | O_NONBLOCK) != 0) {
        fail("socket O_NONBLOCK");
    }
    return socket_fd;
}

static void parse_destination(const char *text, struct sockaddr_in *out)
{
    char host[64];
    const char *colon = strrchr(text, ':');
    char *end;
    unsigned long port;

    if (!colon || (size_t)(colon - text) >= sizeof(host)) {
        errno = EINVAL;
        fail("destination IP:PORT");
    }
    memcpy(host, text, (size_t)(colon - text));
    host[colon - text] = '\0';
    errno = 0;
    port = strtoul(colon + 1, &end, 10);
    if (errno || end == colon + 1 || *end || port == 0 || port > 65535) {
        errno = EINVAL;
        fail("destination port");
    }
    memset(out, 0, sizeof(*out));
    out->sin_family = AF_INET;
    out->sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, host, &out->sin_addr) != 1) {
        errno = EINVAL;
        fail("destination address");
    }
}

static const char *option_value(int argc, char **argv, const char *flag,
                                const char *env_name)
{
    int index;

    for (index = 1; index < argc; index++) {
        if (!strcmp(argv[index], flag)) {
            if (index + 1 >= argc) {
                errno = EINVAL;
                fail(flag);
            }
            return argv[index + 1];
        }
    }
    return getenv(env_name);
}

static void parse_options(int argc, char **argv, struct p210iq_options *options)
{
    const char *dest = option_value(argc, argv, "--dest", "NEPTUNE_IQ_DEST");
    const char *format = option_value(argc, argv, "--format",
                                      "NEPTUNE_IQ_FORMAT");
    const char *samples = option_value(argc, argv, "--samples",
                                       "NEPTUNE_IQ_SAMPLES");
    const char *channels = option_value(argc, argv, "--channels",
                                        "NEPTUNE_IQ_CHANNELS");
    const char *ring_bytes = getenv("NEPTUNE_IQ_RING_BYTES");
    const char *payload_crc = getenv("NEPTUNE_IQ_PAYLOAD_CRC");
    int payload_crc_flag = 0;
    int index;
    char *end;

    for (index = 1; index < argc; index++) {
        if (!strcmp(argv[index], "--payload-crc")) {
            payload_crc_flag = 1;
        }
    }

    memset(options, 0, sizeof(*options));
    parse_destination(dest ? dest : IQ_DEST_DEFAULT, &options->destination);

    options->format = NEDP_FORMAT_S16;
    if (format) {
        if (!strcmp(format, "s16")) {
            options->format = NEDP_FORMAT_S16;
        } else if (!strcmp(format, "s12p")) {
            options->format = NEDP_FORMAT_S12P;
        } else {
            errno = EINVAL;
            fail("format s16|s12p");
        }
    }

    options->samples_per_datagram = IQ_SAMPLES_DEFAULT;
    if (samples) {
        errno = 0;
        options->samples_per_datagram = (uint32_t)strtoul(samples, &end, 10);
        if (errno || end == samples || *end ||
            !options->samples_per_datagram) {
            errno = EINVAL;
            fail("--samples");
        }
    }

    options->channels = 2;
    if (channels) {
        if (!strcmp(channels, "1")) {
            options->channels = 1;
        } else if (!strcmp(channels, "2")) {
            options->channels = 2;
        } else {
            errno = EINVAL;
            fail("--channels 1|2");
        }
    }

    options->ring_bytes = P210IQ_RING_DEFAULT_BYTES;
    if (ring_bytes) {
        errno = 0;
        options->ring_bytes = strtoull(ring_bytes, &end, 10);
        if (errno || end == ring_bytes || *end ||
            options->ring_bytes > P210IQ_RING_MAX_BYTES) {
            errno = EINVAL;
            fail("NEPTUNE_IQ_RING_BYTES");
        }
    }

    options->payload_crc = payload_crc_flag ||
        (payload_crc && !strcmp(payload_crc, "1"));

    {
        uint32_t stride = options->format == NEDP_FORMAT_S16 ?
            S16_BYTES_PER_COMPLEX : S12P_BYTES_PER_COMPLEX;
        uint64_t datagram_bytes = P210IQ_HEADER_MAX_BYTES +
            (uint64_t)options->samples_per_datagram * options->channels *
            stride;

        if (datagram_bytes > IQ_MAX_DATAGRAM_BYTES) {
            errno = EMSGSIZE;
            fail("datagram size");
        }
        if (options->ring_bytes % 4096 ||
            options->ring_bytes % (uint64_t)(options->channels *
                                             S16_BYTES_PER_COMPLEX)) {
            errno = EINVAL;
            fail("ring alignment");
        }
        {
            uint64_t datagram_frames =
                (uint64_t)options->samples_per_datagram * options->channels *
                S16_BYTES_PER_COMPLEX;

            /* Below one full datagram plus one frame the sender can never
             * fire and the capture thread would discard forever. */
            if (options->ring_bytes <
                datagram_frames + (uint64_t)options->channels *
                S16_BYTES_PER_COMPLEX) {
                errno = EINVAL;
                fail("ring too small for one datagram");
            }
        }
    }
}

static void allocate_runtime(void)
{
    struct p210iq_ring *ring = &shared.ring;

    ring->capacity = shared.options.ring_bytes;
    ring->data = aligned_alloc(64, ring->capacity);
    if (!ring->data) {
        fail("ring allocation");
    }
    shared.frame_size = (uint64_t)shared.options.channels *
                        S16_BYTES_PER_COMPLEX;
    shared.discard_scratch = aligned_alloc(64, P210IQ_DISCARD_BYTES);
    shared.s12p_payload = aligned_alloc(64, P210IQ_S12P_BUFFER_BYTES);
    shared.s12p_staging = aligned_alloc(64, P210IQ_S12P_BUFFER_BYTES);
    shared.header_buffer = malloc(P210IQ_HEADER_MAX_BYTES);
    if (!shared.discard_scratch || !shared.s12p_payload ||
        !shared.s12p_staging || !shared.header_buffer) {
        fail("runtime allocation");
    }
    shared.channel_mask = shared.options.channels == 2 ?
        (uint16_t)0x3U : (uint16_t)0x1U;
}

int main(int argc, char **argv)
{
    pthread_t capture;
    pthread_t sender;

    setvbuf(stderr, NULL, _IONBF, 0);
    crc32c_init();
    parse_options(argc, argv, &shared.options);
    if (find_iio_device("ad9361-phy", phy_sysfs, sizeof(phy_sysfs), NULL, 0) != 0) {
        fail("find ad9361-phy");
    }
    if (find_iio_device("cf-ad9361-lpc", adc_sysfs, sizeof(adc_sysfs),
                        adc_device, sizeof(adc_device)) != 0) {
        fail("find cf-ad9361-lpc");
    }
    configure_wideband();
    configure_scan_elements();
    allocate_runtime();

    shared.iio_fd = open(adc_device, O_RDONLY);
    if (shared.iio_fd < 0) {
        fail(adc_device);
    }
    shared.socket_fd = create_udp_socket();
    wait_for_carrier();

    {
        char destination_text[64];
        uint16_t port = ntohs(shared.options.destination.sin_port);

        inet_ntop(AF_INET, &shared.options.destination.sin_addr,
                  destination_text, sizeof(destination_text));
        fprintf(stderr,
                "NEPTUNE_IQ ready dest=%s:%u format=%s channels=%u samples=%u input=iio-dmac-raw\n",
                destination_text, port,
                shared.options.format == NEDP_FORMAT_S16 ? "s16" : "s12p",
                shared.options.channels, shared.options.samples_per_datagram);
        fprintf(stderr,
                "NEPTUNE_IQ stream-id=%u timestamp=adc-frame-ticks revisions=config=0,cal=0,state=0\n",
                IQ_STREAM_ID);
    }

    write_relative(adc_sysfs, "buffer/enable", "1\n");
    if (pthread_create(&capture, NULL, capture_thread, &shared) != 0) {
        fail("pthread_create capture");
    }
    if (pthread_create(&sender, NULL, sender_thread, &shared) != 0) {
        fail("pthread_create sender");
    }
#if defined(__linux__)
    {
        cpu_set_t set;

        CPU_ZERO(&set);
        CPU_SET(0, &set);
        if (pthread_setaffinity_np(capture, sizeof(set), &set) != 0) {
            fprintf(stderr, "NEPTUNE_IQ warning=affinity thread=capture\n");
        }
    }
#endif
    pthread_join(capture, NULL);
    pthread_join(sender, NULL);
    return 0;
}

#else /* NEPTUNE_IQ_SELFTEST: host-runnable marshalling vectors. */

static void print_hex(const char *label, const uint8_t *bytes, size_t count)
{
    size_t index;

    fprintf(stdout, "%s=", label);
    for (index = 0; index < count; index++) {
        fprintf(stdout, "%02x", bytes[index]);
    }
    fprintf(stdout, "\n");
}

static void selftest_s16(uint8_t *out)
{
    static const int16_t samples[4][2] = {
        { -2048, 2047 }, { -1, 0 }, { 1, -1 }, { 1024, -1024 },
    };
    size_t index;

    for (index = 0; index < 4; index++) {
        put_le16(out + index * S16_BYTES_PER_COMPLEX,
                 (uint16_t)samples[index][0]);
        put_le16(out + index * S16_BYTES_PER_COMPLEX + 2,
                 (uint16_t)samples[index][1]);
    }
}

static void selftest_s12p(uint8_t *out)
{
    static const int16_t samples[4][2] = {
        { -2048, 2047 }, { -1, 0 }, { 1, -1 }, { 1024, -1024 },
    };
    size_t index;

    for (index = 0; index < 4; index++) {
        uint32_t word = ((uint32_t)(uint16_t)samples[index][0] &
                         UINT32_C(0xfff)) |
                        ((((uint32_t)(uint16_t)samples[index][1] &
                           UINT32_C(0xfff)) << 12));

        out[index * S12P_BYTES_PER_COMPLEX + 0] = (uint8_t)word;
        out[index * S12P_BYTES_PER_COMPLEX + 1] = (uint8_t)(word >> 8);
        out[index * S12P_BYTES_PER_COMPLEX + 2] = (uint8_t)(word >> 16);
    }
}

/* Golden anchor: the published dma_overrun_discontinuity packet from the
 * Neptune Edge v1 golden vectors (firmware commit fbfc901,
 * protocol/golden/neptune_edge_v1_vectors.json).  Rebuilding it byte-exactly
 * proves header + extension + CRC-32C serialization. */
static void selftest_dma_overrun_packet(uint8_t *out, size_t *total)
{
    struct p210iq_header_fields fields;
    uint8_t extensions[NEDP_DISCONTINUITY_BYTES];
    uint8_t *cursor = extensions;

    memset(extensions, 0, sizeof(extensions));
    put_le16(cursor, NEDP_EXT_DISCONTINUITY);
    put_le16(cursor + 2, NEDP_DISCONTINUITY_BYTES / 4U);
    put_le32(cursor + 4, 0);
    cursor += 8;
    put_le16(cursor, 3);                     /* reason: DMA_OVERRUN */
    put_le16(cursor + 2, 2);                 /* action from golden vector */
    put_le32(cursor + 4, UINT32_C(0xffffffff));
    put_le64(cursor + 8, UINT64_C(0x123546dc));
    put_le64(cursor + 16, UINT64_C(0x12355678));

    memset(&fields, 0, sizeof(fields));
    fields.packet_type = 10;                 /* PacketType.DISCONTINUITY */
    fields.sample_format = 0;
    fields.flags = NEDP_FLAG_DISCONTINUITY | NEDP_FLAG_OVERFLOW |
                   UINT32_C(128);            /* METADATA_COMPLETE */
    fields.stream_id = UINT32_C(0x01020304);
    fields.sequence = 10;
    fields.sample_timestamp = UINT64_C(0x12355678);
    fields.sample_count = 0;
    fields.channel_mask = 0x3;
    fields.payload_length = 0;
    fields.configuration_revision = 8;
    fields.calibration_revision = 3;
    fields.discontinuity_revision = 1;
    fields.device_state_revision = 12;
    *total = build_nedp_header(out, &fields, extensions, sizeof(extensions));
}

int main(void)
{
    uint8_t payload[16];
    uint8_t packet[96];
    uint8_t rf_state[NEDP_RF_STATE_BYTES];
    size_t packet_bytes = 0;
    size_t rf_state_bytes;
    uint32_t crc;

    setvbuf(stderr, NULL, _IONBF, 0);
    crc32c_init();

    crc = crc32c_bytes((const uint8_t *)"123456789", 9);
    fprintf(stdout, "crc32c=%08x\n", crc);
    if (crc != UINT32_C(0xe3069283)) {
        return 1;
    }

    /* RF_STATE is mandatory on RAW_IQ: verify its serialization contract. */
    rf_state_bytes = build_extensions(rf_state, NULL, 0, 0, 0x3);
    if (rf_state_bytes != NEDP_RF_STATE_BYTES ||
        get_le16(rf_state) != NEDP_EXT_RF_STATE ||
        get_le16(rf_state + 2) != NEDP_RF_STATE_BYTES / 4U ||
        get_le32(rf_state + 4) != 0 ||
        get_le32(rf_state + 8 + 8) != IQ_SAMPLE_RATE_HZ ||
        get_le32(rf_state + 8 + 12) != IQ_RF_BANDWIDTH_HZ ||
        get_le32(rf_state + 8 + 24) != 0x10000 ||
        rf_state[8 + 35] != 0x3) {
        return 1;
    }

    selftest_s16(payload);
    print_hex("s16", payload, 16);

    selftest_s12p(payload);
    print_hex("s12p", payload, 12);

    selftest_dma_overrun_packet(packet, &packet_bytes);
    print_hex("dma_overrun_discontinuity", packet, packet_bytes);
    if (packet_bytes != 96) {
        return 1;
    }
    return 0;
}

#endif /* NEPTUNE_IQ_SELFTEST */
