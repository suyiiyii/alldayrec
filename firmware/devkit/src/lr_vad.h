#ifndef LR_VAD_H
#define LR_VAD_H

/*
 * Pre-codec adaptive silence gate for both online BLE streaming (CONFIG_LR_ONLINE_VAD)
 * and offline flash recording (CONFIG_LR_OFFLINE_VAD).
 *
 * Pure C (no Zephyr dependency) so host tests exercise the exact firmware implementation.
 * Runs on 10 ms HPF'd 16-bit PCM frames BEFORE Opus encoding so silent frames skip both
 * Opus CPU work and BLE/flash writes while keeping the hardware frame clock continuous.
 *
 * Behavior:
 *  - Tracks an adaptive ambient noise floor (Q8 fixed-point MAD) continuously on every
 *    10 ms frame, even when bypassed or unbound/paused.
 *  - When `bypass` is true (e.g. CONFIG_LR_ONLINE_VAD=n while a phone follows LIVE),
 *    every frame is emitted immediately.
 *  - When gating is active (connected with CONFIG_LR_ONLINE_VAD=y, or offline with
 *    CONFIG_LR_OFFLINE_VAD=y):
 *      * Starts OPEN for LR_VAD_HANGOVER_FRAMES (2.5 s) so boot/connect/disconnect
 *        transitions never clip speech.
 *      * Transitions OPEN -> SILENT after 2.5 s with no active speech/sound and returns
 *        true so the caller flushes the open stream record.
 *      * While SILENT, buffers the latest up to LR_VAD_PREROLL_FRAMES (30 frames = 300 ms)
 *        of lossless 16-bit HPF'd PCM without invoking Opus. Evicted tail frames are
 *        counted as intentionally skipped (never counted as dropped errors).
 *      * On sound onset (3 consecutive frames >= max(45, 2.5 * floor), or a strong burst
 *        >= 2 * thr with peak >= 300), emits the buffered pre-roll frames first (resetting
 *        the Opus encoder and marking `after_gap=true` on the first resumed frame if any
 *        frame was skipped), then emits the triggering frame and stays OPEN.
 *      * While SILENT and connected (`keepalive_enable=true`, `keepalive_frames > 0`),
 *        periodically emits a 10-frame (100 ms) comfort-silence burst (default every 30 s)
 *        so phone background slicing and server conversation finalization keep advancing
 *        with zero protocol changes (~0.33% duty cycle, ~0.01 mA). Offline flash mode sets
 *        `keepalive_enable=false` so NOR stays in Deep Power-Down with zero writes.
 */

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#define LR_VAD_FRAME_SAMPLES   160u  /* 10 ms at 16 kHz */
#define LR_VAD_PREROLL_FRAMES  30u   /* 300 ms lossless 16-bit PCM pre-roll (9,600 B) */
#define LR_VAD_HANGOVER_FRAMES 250u  /* 2.5 s tail hold */
#define LR_VAD_ABS_MAD_MIN     45u   /* ~-57 dBFS floor (quiet room median mad ~17-21) */
#define LR_VAD_SNR_NUM         25u   /* 2.5x adaptive ambient noise floor */
#define LR_VAD_SNR_DEN         10u
#define LR_VAD_CONSEC_REQ      3u    /* 30 ms consecutive frames to reject 10 ms micro-ticks */
#define LR_VAD_STRONG_PEAK     300u  /* sudden plosive / loud onset peak threshold */
#define LR_VAD_FLOOR_MIN       10u
#define LR_VAD_FLOOR_MAX       150u
#define LR_VAD_FLOOR_INIT      20u
#define LR_VAD_KEEPALIVE_BURST 10u   /* 100 ms (1 'A' record = 1600 samples) */

typedef void (*lr_vad_emit_fn)(void *ctx, uint32_t frame_no, const int16_t *pcm,
                               bool after_gap, bool reset_encoder);

struct lr_vad {
    uint32_t floor_q8;          /* adaptive noise floor in Q8 (mad * 256) */
    uint16_t hang;              /* remaining hangover frames while open */
    uint8_t consec;             /* consecutive frames above threshold */
    uint8_t keepalive_rem;      /* remaining frames in current online silence keepalive burst */
    bool open;                  /* true: emitting frames; false: gated silent */
    bool gap_pending;           /* true: >= 1 frame was intentionally skipped since last emit */
    bool drop_pending;          /* true: unintentional upstream drop occurred while silent */
    bool inited;
    uint32_t silent_frames;     /* silent frames since last emit / keepalive burst */
    uint32_t skipped_frames;    /* cumulative frames skipped while gated silent */

    /* Circular lossless PCM pre-roll ring */
    uint8_t head;               /* next write slot (0..LR_VAD_PREROLL_FRAMES-1) */
    uint8_t tail;               /* oldest valid slot */
    uint8_t count;              /* valid frames currently buffered */
    uint32_t preroll_fno[LR_VAD_PREROLL_FRAMES];
    int16_t preroll_pcm[LR_VAD_PREROLL_FRAMES][LR_VAD_FRAME_SAMPLES];
};

static inline void lr_vad_stats(const int16_t *pcm, uint16_t *mad_out, uint16_t *peak_out)
{
    uint32_t sum = 0;
    uint16_t pk = 0;
    for (uint32_t i = 0; i < LR_VAD_FRAME_SAMPLES; i++) {
        int32_t s = pcm[i];
        uint16_t a = (uint16_t)(s < 0 ? -s : s);
        sum += a;
        if (a > pk) {
            pk = a;
        }
    }
    *mad_out = (uint16_t)(sum / LR_VAD_FRAME_SAMPLES);
    *peak_out = pk;
}

static inline void lr_vad_preroll_reset(struct lr_vad *v)
{
    v->head = 0;
    v->tail = 0;
    v->count = 0;
}

static inline void lr_vad_preroll_drop_one(struct lr_vad *v)
{
    if (v->count == 0) {
        return;
    }
    v->tail = (uint8_t)((v->tail + 1u) % LR_VAD_PREROLL_FRAMES);
    v->count--;
    v->gap_pending = true;
    v->skipped_frames++;
}

static inline void lr_vad_preroll_push(struct lr_vad *v, uint32_t frame_no, const int16_t *pcm)
{
    if (v->count >= LR_VAD_PREROLL_FRAMES) {
        lr_vad_preroll_drop_one(v);
    }
    v->preroll_fno[v->head] = frame_no;
    memcpy(v->preroll_pcm[v->head], pcm, sizeof(v->preroll_pcm[0]));
    v->head = (uint8_t)((v->head + 1u) % LR_VAD_PREROLL_FRAMES);
    v->count++;
}

static inline void lr_vad_init(struct lr_vad *v)
{
    memset(v, 0, sizeof(*v));
    v->floor_q8 = (uint32_t)LR_VAD_FLOOR_INIT << 8;
    v->hang = LR_VAD_HANGOVER_FRAMES;
    v->open = true;
    v->inited = true;
}

/* Update ambient floor and detect speech activity for one 10 ms HPF'd frame. */
static inline bool lr_vad_classify(struct lr_vad *v, const int16_t *pcm)
{
    uint16_t mad = 0, peak = 0;
    lr_vad_stats(pcm, &mad, &peak);

    uint32_t floor = v->floor_q8 >> 8;
    uint32_t thr = (floor * LR_VAD_SNR_NUM) / LR_VAD_SNR_DEN;
    if (thr < LR_VAD_ABS_MAD_MIN) {
        thr = LR_VAD_ABS_MAD_MIN;
    }

    bool hot = (mad >= thr);
    bool strong = (mad >= thr * 2u) && (peak >= LR_VAD_STRONG_PEAK);
    if (hot) {
        if (v->consec < 255u) {
            v->consec++;
        }
    } else {
        v->consec = 0;
    }
    bool active = strong || (v->consec >= LR_VAD_CONSEC_REQ);

    /* Balanced adaptive noise floor: tracks ~p25 ambient level without drifting up during speech. */
    uint32_t mad_q8 = (uint32_t)mad << 8;
    if (mad_q8 < v->floor_q8) {
        v->floor_q8 -= (v->floor_q8 - mad_q8) >> 7;
    } else if (!hot && mad < LR_VAD_FLOOR_MAX) {
        v->floor_q8 += (mad_q8 - v->floor_q8) >> 8;
    }
    if (v->floor_q8 < ((uint32_t)LR_VAD_FLOOR_MIN << 8)) {
        v->floor_q8 = (uint32_t)LR_VAD_FLOOR_MIN << 8;
    } else if (v->floor_q8 > ((uint32_t)LR_VAD_FLOOR_MAX << 8)) {
        v->floor_q8 = (uint32_t)LR_VAD_FLOOR_MAX << 8;
    }
    return active;
}

/*
 * Called when the recorder is unbound or paused (!capturing()): skip encoding completely,
 * keep tracking ambient floor, and prepare a clean open resumption once capture resumes.
 */
static inline void lr_vad_on_uncaptured(struct lr_vad *v, const int16_t *pcm)
{
    if (!v->inited) {
        lr_vad_init(v);
    }
    (void)lr_vad_classify(v, pcm);
    lr_vad_preroll_reset(v);
    v->open = true;
    v->hang = LR_VAD_HANGOVER_FRAMES;
    v->keepalive_rem = 0;
    v->silent_frames = 0;
    v->gap_pending = true;
    v->drop_pending = false;
}

/*
 * Feed one 10 ms HPF'd PCM frame.
 *  - `upstream_skipped`: intentional gap before `frame_no` (unbound/paused) -> sets `after_gap=true`.
 *  - `upstream_dropped`: unintentional drop before `frame_no` (mic_ring overflow) -> keeps `after_gap=false`
 *                        so store drop counters remain accurate, while still resetting the Opus encoder.
 * Returns true if the caller should flush the open stream record (OPEN -> SILENT transition or
 * completion of an online silence keepalive burst).
 */
static inline bool lr_vad_feed(struct lr_vad *v, bool bypass, bool keepalive_enable,
                               uint32_t keepalive_frames, uint32_t frame_no, const int16_t *pcm,
                               bool upstream_skipped, bool upstream_dropped,
                               lr_vad_emit_fn emit, void *ctx)
{
    if (!v->inited) {
        lr_vad_init(v);
    }

    bool active = lr_vad_classify(v, pcm);

    if (bypass) {
        if (!v->open) {
            if (v->count > 0) {
                v->gap_pending = true;
                v->skipped_frames += v->count;
                lr_vad_preroll_reset(v);
            }
            v->open = true;
        }
        v->hang = LR_VAD_HANGOVER_FRAMES;
        v->keepalive_rem = 0;
        v->silent_frames = 0;
        bool gap = upstream_skipped || v->gap_pending;
        bool reset = gap || upstream_dropped || v->drop_pending;
        v->gap_pending = false;
        v->drop_pending = false;
        emit(ctx, frame_no, pcm, gap, reset);
        return false;
    }

    if (v->open) {
        bool gap = upstream_skipped || v->gap_pending;
        bool reset = gap || upstream_dropped || v->drop_pending;
        v->gap_pending = false;
        v->drop_pending = false;
        v->keepalive_rem = 0;
        v->silent_frames = 0;
        emit(ctx, frame_no, pcm, gap, reset);
        if (active) {
            v->hang = LR_VAD_HANGOVER_FRAMES;
        } else if (v->hang > 0 && --v->hang == 0) {
            v->open = false;
            lr_vad_preroll_reset(v);
            return true;
        }
        return false;
    }

    /* Currently SILENT */
    if (upstream_skipped) {
        /* Intentional upstream skip (unbound/paused) while silent: discard older pre-roll. */
        while (v->count > 0) {
            lr_vad_preroll_drop_one(v);
        }
        v->gap_pending = true;
        v->drop_pending = false;
        v->keepalive_rem = 0;
    }

    if (active) {
        v->open = true;
        v->hang = LR_VAD_HANGOVER_FRAMES;
        v->keepalive_rem = 0;
        v->silent_frames = 0;
        bool first = true;
        while (v->count > 0) {
            uint8_t slot = v->tail;
            uint32_t fno = v->preroll_fno[slot];
            v->tail = (uint8_t)((v->tail + 1u) % LR_VAD_PREROLL_FRAMES);
            v->count--;
            bool gap = first && v->gap_pending;
            bool reset = gap || (first && v->drop_pending);
            if (first) {
                v->gap_pending = false;
                v->drop_pending = false;
                first = false;
            }
            emit(ctx, fno, v->preroll_pcm[slot], gap, reset);
        }
        /* Keep upstream_dropped separate from intentional gap: after_gap stays false so store counts dropped. */
        bool gap = upstream_skipped || (first && v->gap_pending);
        bool reset = gap || upstream_dropped || (first && v->drop_pending);
        v->gap_pending = false;
        v->drop_pending = false;
        emit(ctx, frame_no, pcm, gap, reset);
        return false;
    }

    /* Online silence keepalive burst (disabled offline so NOR never wakes). */
    if (!keepalive_enable || keepalive_frames == 0) {
        v->keepalive_rem = 0;
        v->silent_frames = 0;
    } else {
        if (v->keepalive_rem == 0) {
            v->silent_frames++;
            /* Defer keepalive while a soft speech onset (consec > 0) is building so pre-roll isn't wiped. */
            if (v->silent_frames >= keepalive_frames && v->consec == 0u) {
                v->silent_frames = 0;
                v->keepalive_rem = LR_VAD_KEEPALIVE_BURST;
                if (v->count > 0) {
                    v->skipped_frames += v->count;
                    v->gap_pending = true;
                    v->drop_pending = false;
                    lr_vad_preroll_reset(v);
                }
            }
        }
        if (v->keepalive_rem > 0) {
            bool gap = upstream_skipped || v->gap_pending;
            bool reset = gap || upstream_dropped || v->drop_pending;
            v->gap_pending = false;
            v->drop_pending = false;
            emit(ctx, frame_no, pcm, gap, reset);
            v->keepalive_rem--;
            return v->keepalive_rem == 0;
        }
    }

    if (upstream_dropped && !upstream_skipped) {
        /* Mic ring dropped frames while still silent: discard pre-drop pre-roll without masking drop as gap. */
        lr_vad_preroll_reset(v);
        v->drop_pending = true;
    }
    lr_vad_preroll_push(v, frame_no, pcm);
    return false;
}

#endif
