/*
 * Host unit tests for pre-codec adaptive VAD (src/lr_vad.h):
 *   1. Quiet-room noise floor adaptation, 2.5 s hangover, OPEN -> SILENT flush trigger.
 *   2. Lossless 300 ms (30-frame) 16-bit PCM pre-roll preservation (exact sample & frame_no match,
 *      after_gap=true and reset_encoder=true ONLY on the first resumed frame).
 *   3. Soft onset (3 consecutive frames >= thr) vs plosive onset (mad >= 2*thr && peak >= 300)
 *      vs 10-20 ms micro-click rejection.
 *   4. Continuous speech (Scene A): never gates, 0 gaps, 0 skipped frames, 0 encoder resets.
 *   5. Short silence (< 300 ms pre-roll capacity): seamless resume with 0 skipped frames and after_gap=false.
 *   6. Online silence keepalive (100 ms burst every 30 s when keepalive_enable=true), zero keepalive
 *      when offline (keepalive_enable=false), and seamless speech onset mid-burst or right after burst.
 *   7. Offline-only mode (bypass=true while phone follows LIVE): emits all frames immediately.
 *   8. Unbound/paused (lr_vad_on_uncaptured) and upstream drop (upstream_dropped=true keeps after_gap=false).
 *
 * Build & run:
 *   cc -Wall -Wextra -Werror -O1 -o /tmp/vad_check test/vad_check.c && /tmp/vad_check
 */
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../src/lr_vad.h"

#define MAX_EVENTS 16000

struct emitted {
    uint32_t frame_no;
    int16_t first_sample;
    int16_t last_sample;
    bool after_gap;
    bool reset_encoder;
};

struct sink {
    struct emitted ev[MAX_EVENTS];
    uint32_t n;
};

static void on_emit(void *ctx, uint32_t frame_no, const int16_t *pcm, bool after_gap, bool reset_encoder)
{
    struct sink *s = (struct sink *)ctx;
    assert(s->n < MAX_EVENTS);
    s->ev[s->n].frame_no = frame_no;
    s->ev[s->n].first_sample = pcm[0];
    s->ev[s->n].last_sample = pcm[LR_VAD_FRAME_SAMPLES - 1];
    s->ev[s->n].after_gap = after_gap;
    s->ev[s->n].reset_encoder = reset_encoder;
    s->n++;
}

static void fill_frame(int16_t *pcm, int16_t amp, int16_t tag)
{
    for (uint32_t i = 0; i < LR_VAD_FRAME_SAMPLES; i++) {
        pcm[i] = (i & 1u) ? (int16_t)(-amp) : amp;
    }
    pcm[0] = tag;
    pcm[LR_VAD_FRAME_SAMPLES - 1] = (int16_t)(tag + 1);
}

static void fill_quiet(int16_t *pcm, uint32_t fno)
{
    /* Quiet room: mad ~18, peak ~25, tagged so pre-roll exactness is verifiable */
    for (uint32_t i = 0; i < LR_VAD_FRAME_SAMPLES; i++) {
        pcm[i] = (int16_t)(((i + fno) & 1u) ? 18 : -18);
    }
    pcm[0] = (int16_t)(fno & 0x1F); /* stays within +-31 so mad remains ~18 */
    pcm[LR_VAD_FRAME_SAMPLES - 1] = (int16_t)-((int16_t)(fno & 0x1F));
}

/* 1. Hangover -> SILENT -> 300 ms lossless pre-roll on soft onset */
static void test_hangover_and_preroll(void)
{
    struct lr_vad v;
    struct sink s = {0};
    int16_t pcm[LR_VAD_FRAME_SAMPLES];
    lr_vad_init(&v);

    /* Feed 250 quiet frames (2.5 s hangover): all emitted, frame 249 transitions OPEN -> SILENT */
    for (uint32_t f = 0; f < LR_VAD_HANGOVER_FRAMES; f++) {
        fill_quiet(pcm, f);
        bool fl = lr_vad_feed(&v, false, false, 0, f, pcm, false, false, on_emit, &s);
        if (f + 1 < LR_VAD_HANGOVER_FRAMES) {
            assert(!fl && v.open);
        } else {
            assert(fl && !v.open);
        }
    }
    assert(s.n == LR_VAD_HANGOVER_FRAMES);
    assert(v.skipped_frames == 0);

    /* Feed 200 more quiet frames (2.0 s silence): 0 emitted, 170 skipped, 30 buffered in pre-roll */
    for (uint32_t f = 250; f < 450; f++) {
        fill_quiet(pcm, f);
        bool fl = lr_vad_feed(&v, false, false, 0, f, pcm, false, false, on_emit, &s);
        assert(!fl && !v.open);
    }
    assert(s.n == LR_VAD_HANGOVER_FRAMES);
    assert(v.count == LR_VAD_PREROLL_FRAMES);
    assert(v.skipped_frames == 200u - LR_VAD_PREROLL_FRAMES);

    /* 2-frame micro-click (20 ms) must NOT trigger onset (consec_req == 3) */
    for (uint32_t f = 450; f < 452; f++) {
        fill_frame(pcm, 60, 60); /* mad=60 >= 45, peak=61 < 300 -> soft */
        assert(!lr_vad_feed(&v, false, false, 0, f, pcm, false, false, on_emit, &s));
        assert(!v.open);
    }
    fill_quiet(pcm, 452);
    assert(!lr_vad_feed(&v, false, false, 0, 452, pcm, false, false, on_emit, &s));
    assert(!v.open);
    assert(s.n == LR_VAD_HANGOVER_FRAMES);

    /* 3 consecutive soft speech frames (453, 454, 455): triggers on frame 455 and flushes 425..454 + 455 */
    for (uint32_t f = 453; f < 456; f++) {
        fill_frame(pcm, 65, (int16_t)(100 + (f - 453)));
        bool fl = lr_vad_feed(&v, false, false, 0, f, pcm, false, false, on_emit, &s);
        assert(!fl);
        if (f < 455) {
            assert(!v.open);
        } else {
            assert(v.open);
        }
    }
    /* Expected: 250 initial + 30 pre-roll (425..454) + 1 trigger (455) = 281 frames */
    assert(s.n == 250u + LR_VAD_PREROLL_FRAMES + 1u);
    for (uint32_t i = 0; i < LR_VAD_PREROLL_FRAMES + 1u; i++) {
        const struct emitted *e = &s.ev[250u + i];
        uint32_t want_f = 455u - LR_VAD_PREROLL_FRAMES + i;
        assert(e->frame_no == want_f);
        if (i == 0) {
            assert(e->after_gap && e->reset_encoder);
        } else {
            assert(!e->after_gap && !e->reset_encoder);
        }
        /* Verify lossless PCM preserved for pre-roll quiet frames and soft onset frames */
        if (want_f <= 449u) {
            assert(e->first_sample == (int16_t)(want_f & 0x1F));
            assert(e->last_sample == (int16_t)-((int16_t)(want_f & 0x1F)));
        } else if (want_f >= 453u) {
            assert(e->first_sample == (int16_t)(100 + (want_f - 453)));
        }
    }
}

/* 2. Plosive / strong onset triggers immediately on frame 1 */
static void test_strong_plosive_onset(void)
{
    struct lr_vad v;
    struct sink s = {0};
    int16_t pcm[LR_VAD_FRAME_SAMPLES];
    lr_vad_init(&v);

    for (uint32_t f = 0; f < 350; f++) {
        fill_quiet(pcm, f);
        lr_vad_feed(&v, false, false, 0, f, pcm, false, false, on_emit, &s);
    }
    assert(!v.open && s.n == 250);

    fill_frame(pcm, 400, 400); /* mad ~400 >= 2*45, peak 401 >= 300 */
    lr_vad_feed(&v, false, false, 0, 350, pcm, false, false, on_emit, &s);
    assert(v.open);
    assert(s.n == 250u + LR_VAD_PREROLL_FRAMES + 1u);
    assert(s.ev[250].frame_no == 320u && s.ev[250].after_gap && s.ev[250].reset_encoder);
    assert(s.ev[250 + LR_VAD_PREROLL_FRAMES].frame_no == 350u);
}

/* 3. Short silence (< 300 ms): zero frames evicted -> seamless resume, no gap, no encoder reset */
static void test_short_silence_no_gap(void)
{
    struct lr_vad v;
    struct sink s = {0};
    int16_t pcm[LR_VAD_FRAME_SAMPLES];
    lr_vad_init(&v);

    for (uint32_t f = 0; f < 250; f++) {
        fill_quiet(pcm, f);
        lr_vad_feed(&v, false, false, 0, f, pcm, false, false, on_emit, &s);
    }
    assert(!v.open);

    /* Only 15 silent frames (150 ms < 300 ms pre-roll) */
    for (uint32_t f = 250; f < 265; f++) {
        fill_quiet(pcm, f);
        lr_vad_feed(&v, false, false, 0, f, pcm, false, false, on_emit, &s);
    }
    assert(v.skipped_frames == 0 && !v.gap_pending);

    fill_frame(pcm, 500, 500);
    lr_vad_feed(&v, false, false, 0, 265, pcm, false, false, on_emit, &s);
    assert(v.open && s.n == 266);
    for (uint32_t f = 0; f < 266; f++) {
        assert(s.ev[f].frame_no == f);
        assert(!s.ev[f].after_gap);
        assert(!s.ev[f].reset_encoder);
    }
}

/* 4. Continuous speech (Scene A): never gates, 0 gaps, 0 skipped frames */
static void test_continuous_speech(void)
{
    struct lr_vad v;
    struct sink s = {0};
    int16_t pcm[LR_VAD_FRAME_SAMPLES];
    lr_vad_init(&v);

    /* 60 seconds of speech with 1.5 s pauses (< 2.5 s hangover) */
    for (uint32_t f = 0; f < 6000; f++) {
        if ((f % 300u) < 150u) {
            fill_frame(pcm, 350, 350);
        } else {
            fill_quiet(pcm, f);
        }
        bool fl = lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s);
        assert(!fl && v.open);
    }
    assert(s.n == 6000 && v.skipped_frames == 0);
    for (uint32_t f = 0; f < 6000; f++) {
        assert(s.ev[f].frame_no == f && !s.ev[f].after_gap && !s.ev[f].reset_encoder);
    }
}

/* 5. Online keepalive burst (30 s interval -> 100 ms = 10 frames) + mid-burst & post-burst speech */
static void test_online_keepalive(void)
{
    struct lr_vad v;
    struct sink s = {0};
    int16_t pcm[LR_VAD_FRAME_SAMPLES];
    lr_vad_init(&v);

    /* 2.5 s hangover -> SILENT at frame 249 */
    for (uint32_t f = 0; f < 250; f++) {
        fill_quiet(pcm, f);
        lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s);
    }
    assert(!v.open && s.n == 250);

    /* 2999 silent frames (250..3248): nothing emitted yet */
    for (uint32_t f = 250; f < 3249; f++) {
        fill_quiet(pcm, f);
        assert(!lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s));
    }
    assert(s.n == 250);

    /* Frames 3249..3258 (10 frames = 100 ms): keepalive burst emitted; frame 3258 returns true (flush) */
    for (uint32_t f = 3249; f < 3259; f++) {
        fill_quiet(pcm, f);
        bool fl = lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s);
        assert(!v.open);
        assert(fl == (f == 3258));
    }
    assert(s.n == 260);
    assert(s.ev[250].frame_no == 3249 && s.ev[250].after_gap && s.ev[250].reset_encoder);
    for (uint32_t i = 1; i < 10; i++) {
        assert(s.ev[250 + i].frame_no == 3249 + i);
        assert(!s.ev[250 + i].after_gap && !s.ev[250 + i].reset_encoder);
    }

    /* 5 quiet frames after keepalive (3259..3263), then speech at 3264: contiguous, 0 duplicates, no gap! */
    for (uint32_t f = 3259; f < 3264; f++) {
        fill_quiet(pcm, f);
        assert(!lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s));
    }
    fill_frame(pcm, 500, 500);
    lr_vad_feed(&v, false, true, 3000, 3264, pcm, false, false, on_emit, &s);
    assert(v.open);
    assert(s.n == 266);
    for (uint32_t i = 0; i < 6; i++) {
        assert(s.ev[260 + i].frame_no == 3259 + i);
        assert(!s.ev[260 + i].after_gap && !s.ev[260 + i].reset_encoder);
    }

    /* Now test speech onset MID-keepalive (frame 4 of 10) */
    s.n = 0;
    lr_vad_init(&v);
    for (uint32_t f = 0; f < 250 + 3000 + 3; f++) {
        fill_quiet(pcm, f);
        lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s);
    }
    assert(!v.open && v.keepalive_rem == 6 && s.n == 254); /* 250 + 4 keepalive frames (3249..3252) */
    fill_frame(pcm, 500, 500);
    lr_vad_feed(&v, false, true, 3000, 3253, pcm, false, false, on_emit, &s);
    assert(v.open && v.keepalive_rem == 0 && s.n == 255);
    assert(s.ev[254].frame_no == 3253 && !s.ev[254].after_gap && !s.ev[254].reset_encoder);
}

/* 6. Offline mode (keepalive_enable=false): zero bursts over 10 minutes of silence */
static void test_offline_zero_keepalive(void)
{
    struct lr_vad v;
    struct sink s = {0};
    int16_t pcm[LR_VAD_FRAME_SAMPLES];
    lr_vad_init(&v);

    for (uint32_t f = 0; f < 60000; f++) {
        fill_quiet(pcm, f);
        bool fl = lr_vad_feed(&v, false, false, 3000, f, pcm, false, false, on_emit, &s);
        if (f == LR_VAD_HANGOVER_FRAMES - 1) {
            assert(fl);
        } else {
            assert(!fl);
        }
    }
    assert(s.n == LR_VAD_HANGOVER_FRAMES);
    assert(v.skipped_frames == 60000u - LR_VAD_HANGOVER_FRAMES - LR_VAD_PREROLL_FRAMES);
}

/* 7. Bypass (offline-only mode when LIVE subscribes), uncaptured (paused), and upstream drop */
static void test_bypass_paused_and_drops(void)
{
    struct lr_vad v;
    struct sink s = {0};
    int16_t pcm[LR_VAD_FRAME_SAMPLES];
    lr_vad_init(&v);

    /* Go silent offline */
    for (uint32_t f = 0; f < 400; f++) {
        fill_quiet(pcm, f);
        lr_vad_feed(&v, false, false, 0, f, pcm, false, false, on_emit, &s);
    }
    assert(!v.open && s.n == 250);

    /* Phone subscribes with online VAD off -> bypass=true resumes immediately with after_gap=true */
    fill_quiet(pcm, 400);
    lr_vad_feed(&v, true, false, 0, 400, pcm, false, false, on_emit, &s);
    assert(v.open && s.n == 251);
    assert(s.ev[250].frame_no == 400 && s.ev[250].after_gap && s.ev[250].reset_encoder);

    /* Upstream accidental mic drop while open: after_gap MUST stay false so store counts dropped */
    fill_quiet(pcm, 405);
    lr_vad_feed(&v, false, true, 3000, 405, pcm, false, true, on_emit, &s);
    assert(s.n == 252);
    assert(s.ev[251].frame_no == 405 && !s.ev[251].after_gap && s.ev[251].reset_encoder);

    /* Pause / unbind: skips encoding while tracking floor, then resumes cleanly with after_gap=true */
    for (uint32_t f = 406; f < 500; f++) {
        fill_quiet(pcm, f);
        lr_vad_on_uncaptured(&v, pcm);
    }
    fill_quiet(pcm, 500);
    lr_vad_feed(&v, false, true, 3000, 500, pcm, true, false, on_emit, &s);
    assert(v.open && s.n == 253);
    assert(s.ev[252].frame_no == 500 && s.ev[252].after_gap && s.ev[252].reset_encoder);
}

/* 8. Silent-state upstream_dropped keeps after_gap=false (never hides real mic drops) */
static void test_silent_upstream_dropped(void)
{
    struct lr_vad v;
    struct sink s = {0};
    int16_t pcm[LR_VAD_FRAME_SAMPLES];

    /* Case A: short silence (5 frames in pre-roll, 0 skipped), then mic drops 5 frames on speech onset */
    lr_vad_init(&v);
    for (uint32_t f = 0; f < 255; f++) {
        fill_quiet(pcm, f);
        lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s);
    }
    assert(!v.open && v.count == 5 && !v.gap_pending && s.n == 250);
    fill_frame(pcm, 500, 500);
    lr_vad_feed(&v, false, true, 3000, 260, pcm, false, true, on_emit, &s);
    assert(v.open && s.n == 256);
    /* Pre-roll frames 250..254 emitted without gap; triggering frame 260 has after_gap=false, reset=true */
    for (uint32_t i = 0; i < 5; i++) {
        assert(s.ev[250 + i].frame_no == 250 + i && !s.ev[250 + i].after_gap && !s.ev[250 + i].reset_encoder);
    }
    assert(s.ev[255].frame_no == 260 && !s.ev[255].after_gap && s.ev[255].reset_encoder);

    /* Case B: long silence (gap_pending=true, 30 pre-roll 420..449), then mic drops 5 frames on speech onset at 455 */
    s.n = 0;
    lr_vad_init(&v);
    for (uint32_t f = 0; f < 450; f++) {
        fill_quiet(pcm, f);
        lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s);
    }
    assert(!v.open && v.count == LR_VAD_PREROLL_FRAMES && v.gap_pending && s.n == 250);
    fill_frame(pcm, 500, 500);
    lr_vad_feed(&v, false, true, 3000, 455, pcm, false, true, on_emit, &s);
    assert(v.open && s.n == 250u + LR_VAD_PREROLL_FRAMES + 1u);
    /* First pre-roll frame 420 marks intentional VAD gap; triggering frame 455 marks real mic drop (after_gap=false) */
    assert(s.ev[250].frame_no == 420 && s.ev[250].after_gap && s.ev[250].reset_encoder);
    assert(s.ev[250 + LR_VAD_PREROLL_FRAMES].frame_no == 455);
    assert(!s.ev[250 + LR_VAD_PREROLL_FRAMES].after_gap && s.ev[250 + LR_VAD_PREROLL_FRAMES].reset_encoder);

    /* Case C: silent (no skipped yet), mic drop arrives while still quiet, then speech starts 3 frames later */
    s.n = 0;
    lr_vad_init(&v);
    for (uint32_t f = 0; f < 252; f++) {
        fill_quiet(pcm, f);
        lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s);
    }
    assert(!v.open && !v.gap_pending);
    fill_quiet(pcm, 258);
    lr_vad_feed(&v, false, true, 3000, 258, pcm, false, true, on_emit, &s);
    assert(!v.open && !v.gap_pending && v.drop_pending && v.count == 1);
    fill_frame(pcm, 500, 500);
    lr_vad_feed(&v, false, true, 3000, 259, pcm, false, false, on_emit, &s);
    assert(v.open && s.n == 252);
    /* First resumed frame 258 carries after_gap=false (drop visible to store) and reset_encoder=true */
    assert(s.ev[250].frame_no == 258 && !s.ev[250].after_gap && s.ev[250].reset_encoder);
    assert(s.ev[251].frame_no == 259 && !s.ev[251].after_gap && !s.ev[251].reset_encoder);
}

/* 9. Soft speech onset straddling exact keepalive boundary defers keepalive & preserves onset frames */
static void test_soft_onset_defers_keepalive(void)
{
    struct lr_vad v;
    struct sink s = {0};
    int16_t pcm[LR_VAD_FRAME_SAMPLES];
    lr_vad_init(&v);

    for (uint32_t f = 0; f < 250; f++) {
        fill_quiet(pcm, f);
        lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s);
    }
    /* 2998 quiet frames (250..3247): silent_frames == 2998 */
    for (uint32_t f = 250; f < 3248; f++) {
        fill_quiet(pcm, f);
        assert(!lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s));
    }
    assert(s.n == 250 && v.silent_frames == 2998);

    /* Frames 3248, 3249 (crosses 3000!), 3250: 3-frame soft onset (mad=65, peak=101 < 300) */
    for (uint32_t f = 3248; f < 3251; f++) {
        fill_frame(pcm, 65, (int16_t)(100 + (f - 3248)));
        bool fl = lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s);
        assert(!fl);
        if (f < 3250) {
            /* Keepalive MUST be deferred while consec > 0; pre-roll stays intact */
            assert(!v.open && v.keepalive_rem == 0 && s.n == 250);
        } else {
            assert(v.open);
        }
    }
    /* All 30 pre-roll frames (3220..3249, including soft onset 3248 & 3249) + 3250 emitted intact! */
    assert(s.n == 250u + LR_VAD_PREROLL_FRAMES + 1u);
    assert(s.ev[250 + LR_VAD_PREROLL_FRAMES - 2].frame_no == 3248 && s.ev[250 + LR_VAD_PREROLL_FRAMES - 2].first_sample == 100);
    assert(s.ev[250 + LR_VAD_PREROLL_FRAMES - 1].frame_no == 3249 && s.ev[250 + LR_VAD_PREROLL_FRAMES - 1].first_sample == 101);
    assert(s.ev[250 + LR_VAD_PREROLL_FRAMES].frame_no == 3250 && s.ev[250 + LR_VAD_PREROLL_FRAMES].first_sample == 102);
}

/* 10. Pause interrupting an in-progress keepalive burst resets cleanly */
static void test_pause_interrupts_keepalive(void)
{
    struct lr_vad v;
    struct sink s = {0};
    int16_t pcm[LR_VAD_FRAME_SAMPLES];
    lr_vad_init(&v);

    for (uint32_t f = 0; f < 250 + 3000 + 3; f++) {
        fill_quiet(pcm, f);
        lr_vad_feed(&v, false, true, 3000, f, pcm, false, false, on_emit, &s);
    }
    assert(!v.open && v.keepalive_rem == 6 && s.n == 254);

    /* User pauses mid-keepalive burst */
    for (uint32_t f = 3253; f < 3300; f++) {
        fill_quiet(pcm, f);
        lr_vad_on_uncaptured(&v, pcm);
    }
    assert(v.open && v.keepalive_rem == 0 && v.gap_pending);

    /* Resume after pause: emits cleanly with after_gap=true, reset_encoder=true */
    fill_quiet(pcm, 3300);
    lr_vad_feed(&v, false, true, 3000, 3300, pcm, true, false, on_emit, &s);
    assert(v.open && s.n == 255);
    assert(s.ev[254].frame_no == 3300 && s.ev[254].after_gap && s.ev[254].reset_encoder);
}

int main(void)
{
    test_hangover_and_preroll();
    test_strong_plosive_onset();
    test_short_silence_no_gap();
    test_continuous_speech();
    test_online_keepalive();
    test_offline_zero_keepalive();
    test_bypass_paused_and_drops();
    test_silent_upstream_dropped();
    test_soft_onset_defers_keepalive();
    test_pause_interrupts_keepalive();
    printf("vad_check: all 10 tests passed\n");
    return 0;
}
