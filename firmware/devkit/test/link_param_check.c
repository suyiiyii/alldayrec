/*
 * Host unit tests for BLE connection parameter state machine (src/link_param.h):
 *   1. Apple iOS Accessory Design Guidelines §41.6 validation on FAST and all SLOW fallback tiers.
 *   2. Initial connect grace window (10 s) + security L2 gating (defers while unencrypted/pairing).
 *   3. Tier 0 acceptance -> settles and caches best_tier.
 *   4. Silent central rejection -> automatic fallback Tier 0 -> Tier 1 (lat=0) -> Tier 2 (60-90 ms) -> stop.
 *   5. Central partial clamp (e.g. keeps 30 ms) -> advances fallback tier; >= 60 ms -> accepts & settles.
 *   6. Transient -EALREADY retry cap (never loops infinitely).
 *   7. Offline backlog READ: immediate LINK_FAST (15 ms), multi-file catch-up stays fast, 5 s after READ
 *      returns directly to cached best_tier.
 *   8. DFU subscribe/write locks LINK_FAST and suppresses slow updates until unsubscribe/disconnect.
 *   9. Spontaneous central speed-up (e.g. Android PPCP) triggers return to cached best_tier when idle.
 *  10. Legacy mode (long_enabled=false) & power-debug override (CTRL 0x30 sub 6).
 *
 * Build & run:
 *   cc -Wall -Wextra -Werror -O1 -o /tmp/link_param_check test/link_param_check.c && /tmp/link_param_check
 */
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#include "../src/link_param.h"

/* 1. Every configured tier + FAST must satisfy Apple iOS §41.6 rules */
static void test_ios_compliance(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    assert(s.num_tiers == 3);
    assert(lr_conn_param_ios_valid(lr_link_fast_param()));
    for (uint8_t i = 0; i < s.num_tiers; i++) {
        assert(lr_conn_param_ios_valid(s.tiers[i]));
    }
    /* Negative checks: too short min, min+15 > max, timeout < 2 s, max*(lat+1)*3 >= timeout */
    assert(!lr_conn_param_ios_valid((struct lr_conn_param){6, 12, 0, 400}));
    assert(!lr_conn_param_ios_valid((struct lr_conn_param){120, 126, 0, 400}));
    assert(!lr_conn_param_ios_valid((struct lr_conn_param){120, 144, 0, 100}));
    assert(!lr_conn_param_ios_valid((struct lr_conn_param){120, 144, 10, 400}));
}

/* 2. Connect -> grace delay -> defers while unencrypted -> accepts Tier 0 after L2 */
static void test_connect_security_and_accept(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);

    struct lr_link_action a = lr_link_on_connected(&s, 24, 0, 400, 1000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == LR_LINK_INIT_DELAY_MS);

    /* Timer fires before LESC encryption completes: must defer, never slow pairing */
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == LR_LINK_POST_READ_MS);

    /* LESC L2 established -> schedules slow */
    a = lr_link_on_security(&s, true);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == LR_LINK_POST_READ_MS);

    /* Slow timer fires -> requests Tier 0 (150-180 ms, lat=2, to=4000 ms) */
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_REQUEST);
    assert(a.param.interval_min == 120 && a.param.interval_max == 144 && a.param.latency == 2 && a.param.timeout == 400);
    assert(a.slow_timer_ms == LR_LINK_VERIFY_MS);
    assert(s.in_flight);

    /* Phone accepts 180 ms, lat=2 -> settles and caches best_tier=0 */
    a = lr_link_on_param_updated(&s, 144, 2, 400);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0);
    assert(!s.in_flight && s.best_tier == 0);
}

/* 3. Silent central rejection falls back cleanly Tier 0 -> Tier 1 -> Tier 2 -> stop */
static void test_silent_rejection_fallback(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 0);
    lr_link_on_security(&s, true);

    /* Tier 0 requested */
    struct lr_link_action a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 120 && a.param.latency == 2);

    /* Verify timeout expires with no le_param_updated -> Tier 1 (150-180 ms, lat=0) */
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 120 && a.param.latency == 0);

    /* Verify timeout expires again -> Tier 2 (60-90 ms, lat=0) */
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 48 && a.param.interval_max == 72 && a.param.latency == 0);

    /* Verify timeout expires again -> gives up cleanly, cancels timer, no further requests */
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0);
    assert(s.tier_idx == s.num_tiers && s.best_tier == -1);
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0);
}

/* 4. Central clamps to 30 ms -> falls back; central grants 75 ms -> accepts & settles */
static void test_partial_clamp_and_ealready(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 0);
    lr_link_on_security(&s, true);

    /* Tier 0 requested, -EALREADY twice then succeeds */
    struct lr_link_action a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_REQUEST && s.tier_idx == 0);
    a = lr_link_on_slow_req_err(&s, -120, true);
    assert(a.slow_timer_ms == LR_LINK_VERIFY_MS && s.tier_idx == 0);
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_REQUEST && s.tier_idx == 0);
    a = lr_link_on_slow_req_err(&s, -120, true);
    assert(a.slow_timer_ms == LR_LINK_VERIFY_MS && s.tier_idx == 0);
    /* Third -EALREADY advances tier so it never spins */
    a = lr_link_on_slow_timer(&s);
    a = lr_link_on_slow_req_err(&s, -120, true);
    assert(s.tier_idx == 1 && a.slow_timer_ms == LR_LINK_VERIFY_MS);

    /* Tier 1 requested, central replies with 30 ms (clamped) -> advances to Tier 2 */
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_REQUEST && s.tier_idx == 1 && a.param.latency == 0);
    a = lr_link_on_param_updated(&s, 24, 0, 400);
    assert(s.tier_idx == 2 && a.slow_timer_ms == LR_LINK_VERIFY_MS);

    /* Tier 2 requested (60-90 ms), central grants 75 ms (60 units) -> settles with best_tier=2 */
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 48);
    a = lr_link_on_param_updated(&s, 60, 0, 400);
    assert(a.slow_timer_ms < 0 && s.best_tier == 2);
}

/* 5. READ backlog catch-up -> fast 15 ms -> post-READ returns directly to cached best_tier */
static void test_read_fast_and_restore(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 1000);
    lr_link_on_security(&s, true);

    /* Suppose Tier 0 rejected, Tier 1 (lat=0) accepted -> best_tier = 1 */
    lr_link_on_slow_timer(&s);
    lr_link_on_slow_timer(&s); /* timeout -> Tier 1 */
    lr_link_on_param_updated(&s, 144, 0, 400);
    assert(s.best_tier == 1 && s.cur_interval == 144);

    /* READ starts -> cancels slow_work, immediately asks LINK_FAST (15 ms) */
    struct lr_link_action a = lr_link_on_read_begin(&s, 20000);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 12 && a.param.interval_max == 12);
    assert(a.slow_timer_ms < 0 && s.read_active);

    /* Cooldown prevents spamming LINK_FAST within 5 s */
    a = lr_link_on_read_begin(&s, 22000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0);

    /* Central applies 15 ms during READ */
    a = lr_link_on_param_updated(&s, 12, 0, 400);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == 0);

    /* READ finishes -> schedules slow_work 5 s later, reusing best_tier=1 (skips rejected Tier 0!) */
    a = lr_link_on_read_end(&s);
    assert(a.slow_timer_ms == LR_LINK_POST_READ_MS && s.tier_idx == 1);

    /* Back-to-back READ starts before 5 s -> cancels slow_work, stays at 15 ms */
    a = lr_link_on_read_begin(&s, 26000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0); /* already at 12 */
    a = lr_link_on_read_end(&s);
    assert(a.slow_timer_ms == LR_LINK_POST_READ_MS);

    /* 5 s pass -> requests Tier 1 directly */
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 120 && a.param.latency == 0);
}

/* 6. DFU locks LINK_FAST; spontaneous central speed-up returns to slow; debug override & legacy mode */
static void test_dfu_spontaneous_and_legacy(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 1000);
    lr_link_on_security(&s, true);
    lr_link_on_slow_timer(&s);
    lr_link_on_param_updated(&s, 144, 2, 400);
    assert(s.best_tier == 0);

    /* Spontaneous central update to 30 ms (e.g. Android) while idle -> schedules return to best_tier */
    struct lr_link_action a = lr_link_on_param_updated(&s, 24, 0, 400);
    assert(a.slow_timer_ms == LR_LINK_POST_READ_MS && s.tier_idx == 0);
    lr_link_on_slow_timer(&s);
    lr_link_on_param_updated(&s, 144, 2, 400);

    /* DFU begins -> immediate LINK_FAST, slow timer blocked while DFU active */
    a = lr_link_on_dfu(&s, true, 30000);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 12 && a.slow_timer_ms < 0);
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0);
    a = lr_link_on_dfu(&s, false, 35000);
    assert(a.slow_timer_ms == LR_LINK_POST_READ_MS);

    /* Debug override locks out automatic slow updates */
    a = lr_link_on_debug_override(&s);
    assert(a.slow_timer_ms < 0);
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0);

    /* Legacy mode (CONFIG_LR_BLE_LONG_INTERVAL=n): no auto slow on connect, post-READ asks 30-45 ms */
    lr_link_init(&s, false, 24, 36, 0, 400);
    assert(s.num_tiers == 1);
    a = lr_link_on_connected(&s, 24, 0, 400, 0);
    assert(a.slow_timer_ms == 0);
    lr_link_on_read_begin(&s, 6000);
    a = lr_link_on_read_end(&s);
    assert(a.slow_timer_ms == LR_LINK_POST_READ_MS);
    a = lr_link_on_slow_timer(&s);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 24 && a.param.interval_max == 36);
}

int main(void)
{
    test_ios_compliance();
    test_connect_security_and_accept();
    test_silent_rejection_fallback();
    test_partial_clamp_and_ealready();
    test_read_fast_and_restore();
    test_dfu_spontaneous_and_legacy();
    printf("link_param_check: all 6 tests passed\n");
    return 0;
}
