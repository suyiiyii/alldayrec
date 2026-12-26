#ifndef OFFLINE_VAD_H
#define OFFLINE_VAD_H

/*
 * Lightweight adaptive silence gate for offline flash recording (CONFIG_LR_OFFLINE_VAD).
 *
 * Pure C (no Zephyr dependency) so host tests exercise the exact firmware implementation.
 * Operates on 10 ms HPF'd PCM frame statistics (mean absolute amplitude `mad` and `peak`)
 * alongside the already-encoded Opus frame bytes.
 *
 * Behavior:
 *  - When `bypass` is true (a phone is following LIVE), every frame passes through untouched
 *    while the adaptive noise floor keeps tracking ambient room level.
 *  - When `bypass` is false (offline, writing to flash):
 *      * Starts OPEN for VAD_HANGOVER_FRAMES (2.5 s) so disconnect/boot transitions never clip.
 *      * Transitions OPEN -> SILENT after 2.5 s with no active speech/sound.
 *      * While SILENT, buffers the last up to 30 frames (300 ms) of encoded Opus in a 1536 B
 *        circular pre-roll ring. Frames evicted from the tail are counted as intentionally
 *        skipped (never counted as dropped errors).
 *      * When sound triggers (3 consecutive frames >= max(45, 2.5 * floor), or a strong burst
 *        >= 2 * thr with peak >= 300), flushes the 300 ms pre-roll first with `after_gap=true`
 *        on the first resumed frame, then emits the triggering frame and stays OPEN.
 */

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#define VAD_PREROLL_BYTES      1536u
#define VAD_PREROLL_MAX_FRAMES 30u   /* 300 ms at 10 ms/frame */
#define VAD_HANGOVER_FRAMES    250u  /* 2.5 s tail hold */
#define VAD_ABS_MAD_MIN        45u   /* ~-57 dBFS floor (R2C quiet room median mad ~17-21) */
#define VAD_SNR_NUM            25u   /* 2.5x adaptive ambient noise floor */
#define VAD_SNR_DEN            10u
#define VAD_CONSEC_REQ         3u    /* 30 ms consecutive frames to reject 10 ms micro-ticks */
#define VAD_STRONG_PEAK        300u  /* sudden plosive / loud onset peak threshold */
#define VAD_FLOOR_MIN          10u
#define VAD_FLOOR_MAX          150u
#define VAD_FLOOR_INIT         20u

typedef void (*offline_vad_emit_fn)(void *ctx, uint32_t frame_no, const uint8_t *data,
                                    uint16_t len, bool after_gap);

struct offline_vad {
    uint32_t floor_q8;          /* adaptive noise floor in Q8 (mad * 256) */
    uint16_t hang;              /* remaining hangover frames while open */
    uint8_t consec;             /* consecutive frames above threshold */
    bool open;                  /* true: emitting frames; false: gated silent */
    bool gap_pending;           /* true: at least one frame was intentionally skipped since last emit */
    bool inited;
    uint32_t skipped_frames;    /* cumulative frames skipped while offline & silent */

    /* Circular pre-roll byte ring storing [frame_no:u32 LE, len:u8, data[len]] */
    uint16_t head, tail, used;
    uint8_t count;
    uint8_t ring[VAD_PREROLL_BYTES];
};

static inline void offline_vad_preroll_reset(struct offline_vad *v)
{
    v->head = v->tail = v->used = 0;
    v->count = 0;
}

static inline void offline_vad_ring_write(struct offline_vad *v, const void *src, uint16_t n)
{
    const uint8_t *p = (const uint8_t *)src;
    for (uint16_t i = 0; i < n;) {
        uint16_t k = VAD_PREROLL_BYTES - v->head;
        if (k > n - i) {
            k = n - i;
        }
        memcpy(v->ring + v->head, p + i, k);
        v->head = (uint16_t)((v->head + k) % VAD_PREROLL_BYTES);
        i += k;
    }
    v->used += n;
}

static inline void offline_vad_ring_read(struct offline_vad *v, void *dst, uint16_t n)
{
    uint8_t *p = (uint8_t *)dst;
    for (uint16_t i = 0; i < n;) {
        uint16_t k = VAD_PREROLL_BYTES - v->tail;
        if (k > n - i) {
            k = n - i;
        }
        if (p) {
            memcpy(p + i, v->ring + v->tail, k);
        }
        v->tail = (uint16_t)((v->tail + k) % VAD_PREROLL_BYTES);
        i += k;
    }
    v->used -= n;
}

static inline void offline_vad_preroll_drop_one(struct offline_vad *v)
{
    if (v->count == 0) {
        return;
    }
    uint8_t hdr[5];
    offline_vad_ring_read(v, hdr, 5);
    offline_vad_ring_read(v, NULL, hdr[4]);
    v->count--;
    v->gap_pending = true;
    v->skipped_frames++;
}

static inline void offline_vad_preroll_push(struct offline_vad *v, uint32_t frame_no,
                                            const uint8_t *data, uint16_t len)
{
    if (len > 255u || (uint16_t)(5u + len) > VAD_PREROLL_BYTES) {
        v->gap_pending = true;
        v->skipped_frames++;
        return;
    }
    while (v->count >= VAD_PREROLL_MAX_FRAMES || (uint16_t)(VAD_PREROLL_BYTES - v->used) < (uint16_t)(5u + len)) {
        offline_vad_preroll_drop_one(v);
    }
    uint8_t hdr[5] = {
        (uint8_t)(frame_no),
        (uint8_t)(frame_no >> 8),
        (uint8_t)(frame_no >> 16),
        (uint8_t)(frame_no >> 24),
        (uint8_t)len,
    };
    offline_vad_ring_write(v, hdr, 5);
    offline_vad_ring_write(v, data, len);
    v->count++;
}

static inline void offline_vad_init(struct offline_vad *v)
{
    memset(v, 0, sizeof(*v));
    v->floor_q8 = (uint32_t)VAD_FLOOR_INIT << 8;
    v->hang = VAD_HANGOVER_FRAMES;
    v->open = true;
    v->inited = true;
}

/*
 * Feed one 10 ms frame. Returns true if the gate just transitioned OPEN -> SILENT
 * (caller may flush any closed record to storage).
 */
static inline bool offline_vad_feed(struct offline_vad *v, bool bypass, uint32_t frame_no,
                                    const uint8_t *data, uint16_t len, bool after_gap,
                                    uint16_t mad, uint16_t peak,
                                    offline_vad_emit_fn emit, void *ctx)
{
    if (!v->inited) {
        offline_vad_init(v);
    }

    uint32_t floor = v->floor_q8 >> 8;
    uint32_t thr = (floor * VAD_SNR_NUM) / VAD_SNR_DEN;
    if (thr < VAD_ABS_MAD_MIN) {
        thr = VAD_ABS_MAD_MIN;
    }

    bool hot = (mad >= thr);
    bool strong = (mad >= thr * 2u) && (peak >= VAD_STRONG_PEAK);
    if (hot) {
        if (v->consec < 255u) {
            v->consec++;
        }
    } else {
        v->consec = 0;
    }
    bool active = strong || (v->consec >= VAD_CONSEC_REQ);

    /* Balanced adaptive noise floor: tracks ~p25 ambient level without drifting up during speech. */
    uint32_t mad_q8 = (uint32_t)mad << 8;
    if (mad_q8 < v->floor_q8) {
        v->floor_q8 -= (v->floor_q8 - mad_q8) >> 7;
    } else if (!hot && mad < VAD_FLOOR_MAX) {
        v->floor_q8 += (mad_q8 - v->floor_q8) >> 8;
    }
    if (v->floor_q8 < ((uint32_t)VAD_FLOOR_MIN << 8)) {
        v->floor_q8 = (uint32_t)VAD_FLOOR_MIN << 8;
    } else if (v->floor_q8 > ((uint32_t)VAD_FLOOR_MAX << 8)) {
        v->floor_q8 = (uint32_t)VAD_FLOOR_MAX << 8;
    }

    if (bypass) {
        if (!v->open) {
            /* Phone subscribed to LIVE: discard un-emitted silent pre-roll and resume seamlessly. */
            if (v->count > 0) {
                v->gap_pending = true;
                v->skipped_frames += v->count;
                offline_vad_preroll_reset(v);
            }
            v->open = true;
        }
        v->hang = VAD_HANGOVER_FRAMES;
        bool gap = after_gap || v->gap_pending;
        v->gap_pending = false;
        emit(ctx, frame_no, data, len, gap);
        return false;
    }

    if (v->open) {
        bool gap = after_gap || v->gap_pending;
        v->gap_pending = false;
        emit(ctx, frame_no, data, len, gap);
        if (active) {
            v->hang = VAD_HANGOVER_FRAMES;
        } else if (v->hang > 0 && --v->hang == 0) {
            v->open = false;
            offline_vad_preroll_reset(v);
            return true;
        }
        return false;
    }

    /* Currently SILENT while offline */
    if (active) {
        v->open = true;
        v->hang = VAD_HANGOVER_FRAMES;
        uint8_t tmp[255];
        bool first = true;
        while (v->count > 0) {
            uint8_t hdr[5];
            offline_vad_ring_read(v, hdr, 5);
            uint32_t fno = (uint32_t)hdr[0] | ((uint32_t)hdr[1] << 8) |
                           ((uint32_t)hdr[2] << 16) | ((uint32_t)hdr[3] << 24);
            uint8_t flen = hdr[4];
            offline_vad_ring_read(v, tmp, flen);
            v->count--;
            bool gap = first && v->gap_pending;
            if (first) {
                v->gap_pending = false;
                first = false;
            }
            emit(ctx, fno, tmp, flen, gap);
        }
        bool gap = after_gap || (first && v->gap_pending);
        v->gap_pending = false;
        emit(ctx, frame_no, data, len, gap);
        return false;
    }

    if (after_gap) {
        /* Explicit upstream gap while silent: discard older pre-roll so frames stay contiguous. */
        while (v->count > 0) {
            offline_vad_preroll_drop_one(v);
        }
        v->gap_pending = true;
    }
    offline_vad_preroll_push(v, frame_no, data, len);
    return false;
}

#endif
