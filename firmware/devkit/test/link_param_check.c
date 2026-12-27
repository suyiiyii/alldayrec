/*
 * Host unit tests for BLE connection parameter state machine (src/link_param.h):
 *   1. Apple iOS Accessory Design Guidelines §41.6 validation (including Interval Min % 15 ms == 0).
 *   2. Initial 10 s grace preservation: early LESC L2 (bonded reconnect) must NOT truncate 10 s to 5 s;
 *      late LESC L2 (first-time pairing > 10 s) schedules 5 s post-pairing grace.
 *   3. Silent central rejection -> automatic fallback Tier 0 -> Tier 1 (lat=0) -> Tier 2 (60-90 ms) -> stop.
 *   4. Central clamp & -EALREADY retry cap (never loops infinitely).
 *   5. best_tier exhaustion bugfix: after best_tier==0, central override + rejection of all tiers MUST
 *      clear best_tier=-1 so subsequent param updates / READ end do not re-trigger retries.
 *   6. Partial compromise bugfix: central granting (72, 0, 400) or (144, 0, 400) on Tier 0 request MUST
 *      record the actually satisfied tier (2 or 1, NOT 0) so no self-oscillation occurs.
 *   7. Spontaneous central override slow-recovery cap (LR_LINK_MAX_RECOVER per connection).
 *   8. Offline backlog READ: immediate LINK_FAST (15 ms, lat=0), latency-only trigger (15 ms + lat>0),
 *      reduced 500 ms cooldown on LINK_FAST error, multi-file stay-fast, post-READ return to best_tier.
 *   9. DFU: legacy mode (enabled=false) leaves timers untouched; enabled mode bypasses cooldown,
 *      retries failed LINK_FAST after 500 ms, and auto-clears dfu_active after 30 s timeout.
 *  10. Disconnect + reconnect full state reset, param updates during READ/DFU, debug override & legacy mode.
 *
 * Build & run:
 *   cc -Wall -Wextra -Werror -O1 -o /tmp/link_param_check test/link_param_check.c && /tmp/link_param_check
 */
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#include "../src/link_param.h"

/* 1. Every configured tier + FAST must satisfy Apple iOS §41.6 rules (including min % 15 ms == 0) */
static void test_ios_compliance(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    assert(s.num_tiers == 3);
    assert(lr_conn_param_ios_valid(lr_link_fast_param()));
    for (uint8_t i = 0; i < s.num_tiers; i++) {
        assert(lr_conn_param_ios_valid(s.tiers[i]));
    }
    /* Negative checks: too short min, min not multiple of 15 ms, min+15 > max, timeout < 2 s, max*(lat+1)*3 >= timeout */
    assert(!lr_conn_param_ios_valid((struct lr_conn_param){6, 12, 0, 400}));
    assert(!lr_conn_param_ios_valid((struct lr_conn_param){16, 32, 0, 400})); /* 20 ms != multiple of 15 ms */
    assert(!lr_conn_param_ios_valid((struct lr_conn_param){18, 36, 0, 400})); /* 22.5 ms != multiple of 15 ms */
    assert(!lr_conn_param_ios_valid((struct lr_conn_param){120, 126, 0, 400}));
    assert(!lr_conn_param_ios_valid((struct lr_conn_param){120, 144, 0, 100}));
    assert(!lr_conn_param_ios_valid((struct lr_conn_param){120, 144, 10, 400}));
}

/* 2. Connect -> 10 s initial grace preserved on early L2; late L2 schedules 5 s */
static void test_connect_security_and_grace(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);

    /* Case A: Bonded phone reconnects at t=1000, L2 completes at t=1200 (within 10 s grace) */
    struct lr_link_action a = lr_link_on_connected(&s, 24, 0, 400, 1000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == LR_LINK_INIT_DELAY_MS);
    a = lr_link_on_security(&s, true, 1200);
    /* MUST NOT truncate 10 s initial grace down to 5 s */
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == 0 && s.secure);

    /* At t=11000 (full 10 s elapsed), slow timer fires -> requests Tier 0 */
    a = lr_link_on_slow_timer(&s, 11000);
    assert(a.kind == LR_LINK_ACT_REQUEST && !a.is_fast);
    assert(a.param.interval_min == 120 && a.param.interval_max == 144 && a.param.latency == 2 && a.param.timeout == 400);
    assert(a.slow_timer_ms == LR_LINK_VERIFY_MS && s.in_flight);

    /* Phone accepts 180 ms, lat=2 -> settles and caches best_tier=0 */
    a = lr_link_on_param_updated(&s, 144, 2, 400);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0);
    assert(!s.in_flight && s.best_tier == 0);

    /* Case B: First-time pairing takes 12 s -> 10 s timer fires unencrypted and defers; L2 at t=13000 schedules 5 s */
    lr_link_init(&s, true, 120, 144, 2, 400);
    a = lr_link_on_connected(&s, 24, 0, 400, 1000);
    assert(a.slow_timer_ms == LR_LINK_INIT_DELAY_MS);
    a = lr_link_on_slow_timer(&s, 11000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == LR_LINK_POST_READ_MS);
    a = lr_link_on_security(&s, true, 13000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == LR_LINK_POST_READ_MS);
}

/* 3. Silent central rejection falls back cleanly Tier 0 -> Tier 1 -> Tier 2 -> stop */
static void test_silent_rejection_fallback(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 0);
    lr_link_on_security(&s, true, 200);

    /* Tier 0 requested */
    struct lr_link_action a = lr_link_on_slow_timer(&s, 10000);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 120 && a.param.latency == 2);

    /* Verify timeout expires with no le_param_updated -> Tier 1 (150-180 ms, lat=0) */
    a = lr_link_on_slow_timer(&s, 16000);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 120 && a.param.latency == 0);

    /* Verify timeout expires again -> Tier 2 (60-90 ms, lat=0) */
    a = lr_link_on_slow_timer(&s, 22000);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 48 && a.param.interval_max == 72 && a.param.latency == 0);

    /* Verify timeout expires again -> gives up cleanly, cancels timer, no further requests */
    a = lr_link_on_slow_timer(&s, 28000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0);
    assert(s.tier_idx == s.num_tiers && s.best_tier == -1);
    a = lr_link_on_slow_timer(&s, 34000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0);
}

/* 4. Central clamps to 30 ms -> falls back; central grants 75 ms -> accepts & settles; -EALREADY cap */
static void test_partial_clamp_and_ealready(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 0);
    lr_link_on_security(&s, true, 200);

    /* Tier 0 requested, -EALREADY twice then advances on 3rd */
    struct lr_link_action a = lr_link_on_slow_timer(&s, 10000);
    assert(a.kind == LR_LINK_ACT_REQUEST && s.tier_idx == 0);
    a = lr_link_on_slow_req_err(&s, -120, true);
    assert(a.slow_timer_ms == LR_LINK_VERIFY_MS && s.tier_idx == 0);
    a = lr_link_on_slow_timer(&s, 16000);
    assert(a.kind == LR_LINK_ACT_REQUEST && s.tier_idx == 0);
    a = lr_link_on_slow_req_err(&s, -120, true);
    assert(a.slow_timer_ms == LR_LINK_VERIFY_MS && s.tier_idx == 0);
    a = lr_link_on_slow_timer(&s, 22000);
    a = lr_link_on_slow_req_err(&s, -120, true);
    assert(s.tier_idx == 1 && a.slow_timer_ms == LR_LINK_VERIFY_MS);

    /* Tier 1 requested, central replies with 30 ms (clamped) -> advances to Tier 2 */
    a = lr_link_on_slow_timer(&s, 28000);
    assert(a.kind == LR_LINK_ACT_REQUEST && s.tier_idx == 1 && a.param.latency == 0);
    a = lr_link_on_param_updated(&s, 24, 0, 400);
    assert(s.tier_idx == 2 && a.slow_timer_ms == LR_LINK_VERIFY_MS);

    /* Tier 2 requested (60-90 ms), central grants 75 ms (60 units) -> settles with best_tier=2 */
    a = lr_link_on_slow_timer(&s, 34000);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 48);
    a = lr_link_on_param_updated(&s, 60, 0, 400);
    assert(a.slow_timer_ms < 0 && s.best_tier == 2);
}

/* 5. Repro & verify fix: best_tier cleared to -1 when all tiers exhausted after earlier accept */
static void test_best_tier_exhaustion_clears(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 0);
    lr_link_on_security(&s, true, 200);

    /* Early accept of Tier 0 -> best_tier = 0 */
    lr_link_on_slow_timer(&s, 10000);
    lr_link_on_param_updated(&s, 144, 2, 400);
    assert(s.best_tier == 0);

    /* Phone policy changes (e.g. A2DP/CarPlay) -> forces 30 ms and rejects Tier 0, 1, 2 */
    struct lr_link_action a = lr_link_on_param_updated(&s, 24, 0, 400);
    assert(a.slow_timer_ms == LR_LINK_POST_READ_MS && s.tier_idx == 0);
    /* Tier 0 clamped to 30 ms */
    a = lr_link_on_slow_timer(&s, 15000);
    assert(a.kind == LR_LINK_ACT_REQUEST && s.tier_idx == 0);
    a = lr_link_on_param_updated(&s, 24, 0, 400);
    assert(s.tier_idx == 1 && a.slow_timer_ms == LR_LINK_VERIFY_MS);
    /* Tier 1 clamped to 30 ms */
    a = lr_link_on_slow_timer(&s, 21000);
    assert(a.kind == LR_LINK_ACT_REQUEST && s.tier_idx == 1);
    a = lr_link_on_param_updated(&s, 24, 0, 400);
    assert(s.tier_idx == 2 && a.slow_timer_ms == LR_LINK_VERIFY_MS);
    /* Tier 2 clamped to 30 ms -> exhausted: best_tier MUST become -1! */
    a = lr_link_on_slow_timer(&s, 27000);
    assert(a.kind == LR_LINK_ACT_REQUEST && s.tier_idx == 2);
    a = lr_link_on_param_updated(&s, 24, 0, 400);
    assert(s.tier_idx == s.num_tiers && s.best_tier == -1 && a.slow_timer_ms < 0);

    /* Subsequent spontaneous param update (e.g. 15 ms) MUST NOT reset tier_idx or schedule slow timer */
    a = lr_link_on_param_updated(&s, 12, 0, 400);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == 0 && s.tier_idx == s.num_tiers && s.best_tier == -1);

    /* Subsequent READ end MUST NOT restart exhausted ladder */
    lr_link_on_read_begin(&s, 30000);
    a = lr_link_on_read_end(&s);
    assert(a.slow_timer_ms == 0 && s.tier_idx == s.num_tiers && s.best_tier == -1);
}

/* 6. Repro & verify fix: partial compromise records ACTUAL satisfied tier, zero self-oscillation */
static void test_partial_compromise_records_satisfied_tier(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 0);
    lr_link_on_security(&s, true, 200);

    /* Request Tier 0 (150-180 ms, lat=2); central compromises with (72, 0, 400) = 90 ms, lat=0 */
    struct lr_link_action a = lr_link_on_slow_timer(&s, 10000);
    assert(a.kind == LR_LINK_ACT_REQUEST && s.tier_idx == 0);
    a = lr_link_on_param_updated(&s, 72, 0, 400);
    assert(a.slow_timer_ms < 0);
    /* Must record Tier 2 (60-90 ms, lat=0), NOT Tier 0! */
    assert(s.best_tier == 2 && s.tier_idx == 2 && lr_link_meets_tier(&s, (uint8_t)s.best_tier));

    /* Subsequent central update keeping 90 ms (only timeout changes to 500) -> MUST NOT re-request! */
    a = lr_link_on_param_updated(&s, 72, 0, 500);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == 0);

    /* After READ ends, must return to Tier 2 (60-90 ms, lat=0), NOT rejected Tier 0! */
    lr_link_on_read_begin(&s, 20000);
    lr_link_on_param_updated(&s, 12, 0, 400);
    a = lr_link_on_read_end(&s);
    assert(a.slow_timer_ms == LR_LINK_POST_READ_MS && s.tier_idx == 2);
    a = lr_link_on_slow_timer(&s, 25000);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.param.interval_min == 48 && a.param.latency == 0);

    /* Also test compromise (144, 0, 400) on Tier 0 -> must record Tier 1 (150-180 ms, lat=0) */
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 0);
    lr_link_on_security(&s, true, 200);
    lr_link_on_slow_timer(&s, 10000);
    a = lr_link_on_param_updated(&s, 144, 0, 400);
    assert(a.slow_timer_ms < 0 && s.best_tier == 1 && lr_link_meets_tier(&s, 1));
    a = lr_link_on_param_updated(&s, 144, 0, 500);
    assert(a.slow_timer_ms == 0);
}

/* 7. Spontaneous central override slow-recovery cap (LR_LINK_MAX_RECOVER per connection) */
static void test_spontaneous_recovery_cap(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 0);
    lr_link_on_security(&s, true, 200);
    lr_link_on_slow_timer(&s, 10000);
    lr_link_on_param_updated(&s, 144, 2, 400);
    assert(s.best_tier == 0);

    int64_t t = 20000;
    for (uint8_t i = 0; i < LR_LINK_MAX_RECOVER; i++) {
        struct lr_link_action a = lr_link_on_param_updated(&s, 24, 0, 400);
        assert(a.slow_timer_ms == LR_LINK_POST_READ_MS);
        a = lr_link_on_slow_timer(&s, t += 5000);
        assert(a.kind == LR_LINK_ACT_REQUEST);
        lr_link_on_param_updated(&s, 144, 2, 400);
    }
    /* (LR_LINK_MAX_RECOVER + 1)th spontaneous override -> capped, zero timer scheduled */
    struct lr_link_action a = lr_link_on_param_updated(&s, 24, 0, 400);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == 0 && s.recover_cnt == LR_LINK_MAX_RECOVER);
}

/* 8. READ backlog catch-up: FAST 15 ms, latency check, failed FAST 500 ms retry, post-READ restore */
static void test_read_fast_and_restore(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 1000);
    lr_link_on_security(&s, true, 1200);

    /* Tier 0 rejected, Tier 1 (lat=0) accepted -> best_tier = 1 */
    lr_link_on_slow_timer(&s, 11000);
    lr_link_on_slow_timer(&s, 17000); /* timeout -> Tier 1 */
    lr_link_on_param_updated(&s, 144, 0, 400);
    assert(s.best_tier == 1 && s.cur_interval == 144);

    /* READ starts -> cancels slow_work, immediately asks LINK_FAST (15 ms) */
    struct lr_link_action a = lr_link_on_read_begin(&s, 20000);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.is_fast && a.param.interval_min == 12 && a.param.interval_max == 12);
    assert(a.slow_timer_ms < 0 && s.read_active);

    /* Suppose bt_conn_le_param_update returned -EALREADY: cooldown shrinks to 500 ms (NOT 5000 ms!) */
    lr_link_on_fast_req_err(&s, -120, 20000);
    a = lr_link_on_read_begin(&s, 20300); /* 300 ms < 500 ms -> still cooling down */
    assert(a.kind == LR_LINK_ACT_NONE);
    a = lr_link_on_read_begin(&s, 20500); /* 500 ms elapsed -> retries FAST immediately! */
    assert(a.kind == LR_LINK_ACT_REQUEST && a.is_fast);

    /* Normal 5 s cooldown applies after successful FAST request */
    a = lr_link_on_read_begin(&s, 22000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0);

    /* Central updates to 15 ms with lat=2 during READ: latency > 0 must still trigger LINK_FAST once cooldown passes */
    a = lr_link_on_param_updated(&s, 12, 2, 400);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == 0); /* during READ: never schedule slow */
    a = lr_link_on_read_begin(&s, 26000);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.is_fast && a.param.latency == 0);

    /* Central applies 15 ms, lat=0 during READ */
    a = lr_link_on_param_updated(&s, 12, 0, 400);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == 0);

    /* READ finishes -> schedules slow_work 5 s later, reusing best_tier=1 (skips rejected Tier 0!) */
    a = lr_link_on_read_end(&s);
    assert(a.slow_timer_ms == LR_LINK_POST_READ_MS && s.tier_idx == 1);

    /* Back-to-back READ starts before 5 s -> cancels slow_work, stays at 15 ms */
    a = lr_link_on_read_begin(&s, 27000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0); /* already at 12, lat=0 */
    a = lr_link_on_read_end(&s);
    assert(a.slow_timer_ms == LR_LINK_POST_READ_MS);

    /* 5 s pass -> requests Tier 1 directly */
    a = lr_link_on_slow_timer(&s, 32000);
    assert(a.kind == LR_LINK_ACT_REQUEST && !a.is_fast && a.param.interval_min == 120 && a.param.latency == 0);
}

/* 9. DFU: bypasses cooldown, retries on error, auto-clears after 30 s, and legacy mode is a strict no-op */
static void test_dfu_cooldown_retry_timeout_and_legacy(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 1000);
    lr_link_on_security(&s, true, 1200);
    lr_link_on_slow_timer(&s, 11000);
    lr_link_on_param_updated(&s, 144, 2, 400);
    assert(s.best_tier == 0);

    /* Trigger a READ FAST at t=20000 (starts 5 s cooldown), then DFU at t=21000: DFU MUST bypass cooldown! */
    lr_link_on_read_begin(&s, 20000);
    lr_link_on_read_end(&s);
    struct lr_link_action a = lr_link_on_dfu(&s, true, 21000);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.is_fast && a.param.interval_min == 12);
    assert(a.slow_timer_ms == LR_LINK_DFU_TIMEOUT_MS && s.dfu_active);

    /* If DFU FAST request returns -EALREADY, schedules 500 ms timer retry */
    a = lr_link_on_fast_req_err(&s, -120, 21000);
    assert(a.slow_timer_ms == LR_LINK_FAST_RETRY_MS && s.fast_retry_pending);
    a = lr_link_on_slow_timer(&s, 21500);
    assert(a.kind == LR_LINK_ACT_REQUEST && a.is_fast && !s.fast_retry_pending);
    assert(a.slow_timer_ms == (LR_LINK_DFU_TIMEOUT_MS - 500));

    /* Param update during DFU must NOT schedule slow timer */
    a = lr_link_on_param_updated(&s, 12, 0, 400);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == 0);

    /* Before 30 s timeout (t=40000): slow timer stays in DFU */
    a = lr_link_on_slow_timer(&s, 40000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == 11000 && s.dfu_active);

    /* At 30 s timeout (t=51000): dfu_active auto-clears and restores best_tier=0! */
    a = lr_link_on_slow_timer(&s, 51000);
    assert(!s.dfu_active && a.kind == LR_LINK_ACT_REQUEST && !a.is_fast && a.param.interval_min == 120 && a.param.latency == 2);

    /* Legacy mode (CONFIG_LR_BLE_LONG_INTERVAL=n): on_dfu(true/false) MUST NOT cancel or reschedule timers */
    lr_link_init(&s, false, 24, 36, 0, 400);
    lr_link_on_connected(&s, 24, 0, 400, 0);
    a = lr_link_on_dfu(&s, true, 5000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == 0 && !s.dfu_active);
    a = lr_link_on_dfu(&s, false, 6000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms == 0 && !s.dfu_active);
}

/* 10. Disconnect + reconnect full state reset, debug override, and legacy post-READ behavior */
static void test_disconnect_reset_debug_and_legacy(void)
{
    struct lr_link_state s;
    lr_link_init(&s, true, 120, 144, 2, 400);
    lr_link_on_connected(&s, 24, 0, 400, 1000);
    lr_link_on_security(&s, true, 1200);
    lr_link_on_slow_timer(&s, 11000);
    lr_link_on_param_updated(&s, 144, 2, 400);
    lr_link_on_param_updated(&s, 24, 0, 400); /* increments recover_cnt */
    lr_link_on_dfu(&s, true, 15000);
    lr_link_on_debug_override(&s);
    assert(s.debug_override && s.dfu_active && s.best_tier == 0 && s.recover_cnt == 1);

    /* Debug override locks out automatic slow updates */
    struct lr_link_action a = lr_link_on_slow_timer(&s, 20000);
    assert(a.kind == LR_LINK_ACT_NONE && a.slow_timer_ms < 0);

    /* Disconnect resets all transient connection state and cancels slow timer */
    a = lr_link_on_disconnected(&s);
    assert(a.slow_timer_ms < 0 && !s.connected && !s.secure && !s.dfu_active && !s.debug_override);
    assert(s.best_tier == -1 && s.tier_idx == 0 && s.recover_cnt == 0);

    /* Fresh reconnect starts clean with 10 s grace and Tier 0 */
    a = lr_link_on_connected(&s, 24, 0, 400, 50000);
    assert(a.slow_timer_ms == LR_LINK_INIT_DELAY_MS && s.init_until_ms == 60000 && s.best_tier == -1 && s.recover_cnt == 0);

    /* Legacy mode: no auto slow on connect, post-READ asks GAP preferred 30-45 ms */
    lr_link_init(&s, false, 24, 36, 0, 400);
    assert(s.num_tiers == 1);
    a = lr_link_on_connected(&s, 24, 0, 400, 0);
    assert(a.slow_timer_ms == 0);
    lr_link_on_read_begin(&s, 6000);
    a = lr_link_on_read_end(&s);
    assert(a.slow_timer_ms == LR_LINK_POST_READ_MS);
    a = lr_link_on_slow_timer(&s, 11000);
    assert(a.kind == LR_LINK_ACT_REQUEST && !a.is_fast && a.param.interval_min == 24 && a.param.interval_max == 36);
}

/* 11. Connectable advertising interval: unbound and active wake/find stay fast (100-150 ms), bonded idle uses R2C interval (750-1000 ms) */
static void test_bonded_adv_interval(void)
{
    uint16_t lo = 0, hi = 0;

    /* Unbound (pairing mode): always 100-150 ms even when bonded config is 750-1000 ms */
    lr_adv_conn_interval(0, false, 1200, 1600, &lo, &hi);
    assert(lo == LR_ADV_FAST_INT_MIN && hi == LR_ADV_FAST_INT_MAX);

    /* Bonded & active wake / Find-My-Recorder (fast_boost=true): stays 100-150 ms for instant connect */
    lr_adv_conn_interval(1, true, 1200, 1600, &lo, &hi);
    assert(lo == LR_ADV_FAST_INT_MIN && hi == LR_ADV_FAST_INT_MAX);
    lr_adv_conn_interval(4, true, 1200, 1600, &lo, &hi);
    assert(lo == LR_ADV_FAST_INT_MIN && hi == LR_ADV_FAST_INT_MAX);

    /* Bonded & idle on R2C: 750-1000 ms (1200-1600 * 0.625 ms) */
    lr_adv_conn_interval(1, false, 1200, 1600, &lo, &hi);
    assert(lo == 1200 && hi == 1600);
    lr_adv_conn_interval(4, false, 1200, 1600, &lo, &hi);
    assert(lo == 1200 && hi == 1600);

    /* Legacy / rollback (LR_B2PLUS=0): bonded stays 100-150 ms */
    lr_adv_conn_interval(1, false, LR_ADV_FAST_INT_MIN, LR_ADV_FAST_INT_MAX, &lo, &hi);
    assert(lo == LR_ADV_FAST_INT_MIN && hi == LR_ADV_FAST_INT_MAX);

    /* Invalid bounds fall back safely to 100-150 ms */
    lr_adv_conn_interval(1, false, 80, 240, &lo, &hi);
    assert(lo == LR_ADV_FAST_INT_MIN && hi == LR_ADV_FAST_INT_MAX);
    lr_adv_conn_interval(1, false, 1600, 1200, &lo, &hi);
    assert(lo == LR_ADV_FAST_INT_MIN && hi == LR_ADV_FAST_INT_MAX);
}

int main(void)
{
    test_ios_compliance();
    test_connect_security_and_grace();
    test_silent_rejection_fallback();
    test_partial_clamp_and_ealready();
    test_best_tier_exhaustion_clears();
    test_partial_compromise_records_satisfied_tier();
    test_spontaneous_recovery_cap();
    test_read_fast_and_restore();
    test_dfu_cooldown_retry_timeout_and_legacy();
    test_disconnect_reset_debug_and_legacy();
    test_bonded_adv_interval();
    printf("link_param_check: all 11 tests passed\n");
    return 0;
}
