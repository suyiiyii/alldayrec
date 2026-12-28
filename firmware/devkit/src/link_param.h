#ifndef LINK_PARAM_H
#define LINK_PARAM_H

/*
 * BLE connection parameter state machine (CONFIG_LR_BLE_LONG_INTERVAL).
 *
 * Pure C (no Zephyr dependency) so host tests verify every transition, iOS/Android
 * constraint, and central-rejection fallback path.
 *
 * Modes:
 *  - Initial connect / pairing / discovery: holds the central's fast initial connection
 *    interval by deferring any SLOW request for 10 s (LR_LINK_INIT_DELAY_MS) and until
 *    LESC security (BT_SECURITY_L2) completes.
 *  - FAST (15 ms, lat=0, to=4000 ms): actively requested for offline backlog READ catch-up
 *    (preserving 41-64 KB/s throughput) and DFU control-point writes.
 *  - SLOW (tiered fallback for steady-state live streaming):
 *      Tier 0: configured long interval + latency (default 150-180 ms, lat=2, to=4000 ms)
 *              - While speaking (LIVE TX active): wakes every 150-180 ms (~5.5-6.7 Hz)
 *                and bursts queued records via MTU/DLE on 2M PHY.
 *              - While silent (Online VAD): skips 2 events -> wakes every 450-540 ms (~2 Hz).
 *      Tier 1: same long interval with lat=0 (if central rejects slave latency)
 *      Tier 2: moderate interval 60-90 ms, lat=0, to=4000 ms (if central caps interval)
 *      Tier 3: give up for this connection (clear best_tier=-1, accept phone's parameters).
 *
 * All tiers satisfy Apple Accessory Design Guidelines (R26 §41.6):
 *  - Interval Min >= 15 ms (multiple of 15 ms -> multiple of 12 units of 1.25 ms)
 *  - Interval Min + 15 ms <= Interval Max (or min == max == 15 ms)
 *  - Interval Max * (Latency + 1) <= 2000 ms
 *  - Latency <= 30
 *  - 2000 ms <= Timeout <= 6000 ms
 *  - Interval Max * (Latency + 1) * 3 < Timeout
 */

#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#define LR_LINK_FAST_INT         12u    /* 15 ms (12 * 1.25 ms), shortest iOS grants */
#define LR_LINK_FAST_TIMEOUT     400u   /* 4000 ms (400 * 10 ms) */
#define LR_LINK_MID_MIN_INT      48u    /* 60 ms fallback tier */
#define LR_LINK_MID_MAX_INT      72u    /* 90 ms fallback tier */
#define LR_LINK_FAST_COOLDOWN_MS 5000   /* minimum gap between normal READ fast requests */
#define LR_LINK_FAST_RETRY_MS    500    /* shorter cooldown/retry after a failed LINK_FAST */
#define LR_LINK_INIT_DELAY_MS    10000  /* grace period after connect for pairing/discovery/LIST */
#define LR_LINK_POST_READ_MS     5000   /* hold fast 5 s after READ for back-to-back files */
#define LR_LINK_VERIFY_MS        6000   /* wait for le_param_updated before trying next tier */
#define LR_LINK_DFU_TIMEOUT_MS   30000  /* auto-clear dfu_active if control write did not reboot */
#define LR_LINK_MAX_TIERS        3u
#define LR_LINK_MAX_EALREADY     2u
#define LR_LINK_MAX_RECOVER      3u     /* per-connection cap on spontaneous override recoveries */

#define LR_ADV_FAST_INT_MIN      0x00A0u /* 100 ms (160 * 0.625 ms, BT_GAP_ADV_FAST_INT_MIN_2) */
#define LR_ADV_FAST_INT_MAX      0x00F0u /* 150 ms (240 * 0.625 ms, BT_GAP_ADV_FAST_INT_MAX_2) */
#define LR_ADV_WAKE_BOOST_MS     30000u  /* fast 100-150 ms adv window after boot/wake or key tap */

/* Connectable advertising interval when disconnected: keep fast 100-150 ms while unbound for instant pairing
 * or during active wake / Find-My-Recorder (fast_boost), and use the configured bonded interval
 * (e.g. 750-1000 ms on R2C) once at least one phone is bonded and idle. */
static inline void lr_adv_conn_interval(int bond_count, bool fast_boost, uint16_t bonded_min, uint16_t bonded_max,
                                        uint16_t *out_min, uint16_t *out_max)
{
    if (bond_count > 0 && !fast_boost && bonded_min >= LR_ADV_FAST_INT_MIN && bonded_max >= bonded_min) {
        *out_min = bonded_min;
        *out_max = bonded_max;
    } else {
        *out_min = LR_ADV_FAST_INT_MIN;
        *out_max = LR_ADV_FAST_INT_MAX;
    }
}

struct lr_conn_param {
    uint16_t interval_min; /* 1.25 ms units */
    uint16_t interval_max; /* 1.25 ms units */
    uint16_t latency;      /* events */
    uint16_t timeout;      /* 10 ms units */
};

enum lr_link_act_kind {
    LR_LINK_ACT_NONE = 0,
    LR_LINK_ACT_REQUEST = 1,
};

struct lr_link_action {
    enum lr_link_act_kind kind;
    struct lr_conn_param param;
    int32_t slow_timer_ms; /* < 0: cancel slow_work; 0: keep unchanged; > 0: reschedule */
    bool is_fast;          /* true when kind==REQUEST is a FAST (15 ms) request */
};

struct lr_link_state {
    bool enabled;           /* CONFIG_LR_BLE_LONG_INTERVAL */
    bool connected;
    bool secure;            /* BT_SECURITY_L2 reached */
    bool read_active;       /* send_file() in progress */
    bool dfu_active;        /* DFU control point written */
    bool debug_override;    /* CTRL 0x30 sub 6 manual param override */
    bool in_flight;         /* slow update requested, awaiting le_param_updated or verify timeout */
    bool fast_retry_pending;/* DFU LINK_FAST failed, retry when slow_work fires */

    uint16_t cur_interval;
    uint16_t cur_latency;
    uint16_t cur_timeout;

    struct lr_conn_param tiers[LR_LINK_MAX_TIERS];
    uint8_t num_tiers;
    uint8_t tier_idx;       /* current slow tier (== num_tiers means exhausted) */
    int8_t best_tier;       /* last slow tier satisfied on this connection (-1: none) */
    uint8_t ealready_cnt;
    uint8_t fast_retry_cnt;
    uint8_t recover_cnt;    /* spontaneous central override slow-recovery attempts */

    int64_t last_fast_ms;   /* uptime of last LINK_FAST request */
    int64_t init_until_ms;  /* uptime when initial 10 s connect grace ends */
    int64_t dfu_until_ms;   /* uptime when dfu_active auto-clears if still connected */
};

static inline bool lr_conn_param_ios_valid(struct lr_conn_param p)
{
    if (p.interval_min < 12u || (p.interval_min % 12u) != 0u) {
        return false;
    }
    if (!(p.interval_min == 12u && p.interval_max == 12u) && (uint32_t)p.interval_min + 12u > (uint32_t)p.interval_max) {
        return false;
    }
    if (p.latency > 30u) {
        return false;
    }
    if (p.timeout < 200u || p.timeout > 600u) {
        return false;
    }
    uint32_t eff = (uint32_t)p.interval_max * ((uint32_t)p.latency + 1u);
    if (eff > 1600u) { /* <= 2000 ms */
        return false;
    }
    if (eff * 15u >= (uint32_t)p.timeout * 40u) { /* max*(lat+1)*3 < timeout */
        return false;
    }
    return true;
}

static inline struct lr_conn_param lr_link_fast_param(void)
{
    return (struct lr_conn_param){LR_LINK_FAST_INT, LR_LINK_FAST_INT, 0u, LR_LINK_FAST_TIMEOUT};
}

static inline void lr_link_init(struct lr_link_state *s, bool long_enabled,
                                uint16_t slow_min, uint16_t slow_max,
                                uint16_t slow_latency, uint16_t slow_timeout)
{
    memset(s, 0, sizeof(*s));
    s->enabled = long_enabled;
    s->best_tier = -1;
    s->last_fast_ms = -LR_LINK_FAST_COOLDOWN_MS;

    uint8_t n = 0;
    s->tiers[n++] = (struct lr_conn_param){slow_min, slow_max, slow_latency, slow_timeout};
    if (long_enabled) {
        if (slow_latency > 0u) {
            s->tiers[n++] = (struct lr_conn_param){slow_min, slow_max, 0u, slow_timeout};
        }
        if (slow_min > LR_LINK_MID_MIN_INT) {
            s->tiers[n++] = (struct lr_conn_param){LR_LINK_MID_MIN_INT, LR_LINK_MID_MAX_INT, 0u, slow_timeout};
        }
    }
    s->num_tiers = n;
}

static inline bool lr_link_meets_tier(const struct lr_link_state *s, uint8_t idx)
{
    if (idx >= s->num_tiers) {
        return true;
    }
    const struct lr_conn_param *t = &s->tiers[idx];
    return s->cur_interval >= t->interval_min && s->cur_latency >= t->latency;
}

/* Lowest-index (most power-saving) configured tier satisfied by current params, or -1 if none. */
static inline int8_t lr_link_find_satisfied_tier(const struct lr_link_state *s)
{
    for (uint8_t i = 0; i < s->num_tiers; i++) {
        if (lr_link_meets_tier(s, i)) {
            return (int8_t)i;
        }
    }
    return -1;
}

static inline struct lr_link_action lr_link_on_connected(struct lr_link_state *s, uint16_t interval,
                                                         uint16_t latency, uint16_t timeout,
                                                         int64_t now_ms)
{
    s->connected = true;
    s->secure = false;
    s->read_active = false;
    s->dfu_active = false;
    s->debug_override = false;
    s->in_flight = false;
    s->fast_retry_pending = false;
    s->cur_interval = interval;
    s->cur_latency = latency;
    s->cur_timeout = timeout;
    s->tier_idx = 0;
    s->best_tier = -1;
    s->ealready_cnt = 0;
    s->fast_retry_cnt = 0;
    s->recover_cnt = 0;
    s->last_fast_ms = now_ms - LR_LINK_FAST_COOLDOWN_MS;
    s->init_until_ms = now_ms + LR_LINK_INIT_DELAY_MS;
    s->dfu_until_ms = 0;

    struct lr_link_action a = {LR_LINK_ACT_NONE, {0}, 0, false};
    if (s->enabled) {
        a.slow_timer_ms = LR_LINK_INIT_DELAY_MS;
    }
    return a;
}

static inline struct lr_link_action lr_link_on_disconnected(struct lr_link_state *s)
{
    s->connected = false;
    s->secure = false;
    s->read_active = false;
    s->dfu_active = false;
    s->debug_override = false;
    s->in_flight = false;
    s->fast_retry_pending = false;
    s->tier_idx = 0;
    s->best_tier = -1;
    s->ealready_cnt = 0;
    s->fast_retry_cnt = 0;
    s->recover_cnt = 0;
    s->dfu_until_ms = 0;
    return (struct lr_link_action){LR_LINK_ACT_NONE, {0}, -1, false};
}

static inline struct lr_link_action lr_link_on_security(struct lr_link_state *s, bool is_secure, int64_t now_ms)
{
    struct lr_link_action a = {LR_LINK_ACT_NONE, {0}, 0, false};
    s->secure = is_secure;
    if (s->enabled && s->connected && is_secure && !s->read_active && !s->dfu_active && !s->debug_override &&
        !s->in_flight && s->tier_idx < s->num_tiers && !lr_link_meets_tier(s, s->tier_idx)) {
        /* Never shorten an active 10 s initial connect grace window (common on bonded reconnect).
         * Only schedule a 5 s post-pairing timer when pairing finished after the 10 s grace elapsed. */
        if (now_ms >= s->init_until_ms) {
            a.slow_timer_ms = LR_LINK_POST_READ_MS;
        }
    }
    return a;
}

/* Request fast interval (15 ms, lat=0) if currently slower or using peripheral latency. */
static inline struct lr_link_action lr_link_want_fast(struct lr_link_state *s, int64_t now_ms, bool bypass_cooldown)
{
    struct lr_link_action a = {LR_LINK_ACT_NONE, {0}, -1, false};
    s->in_flight = false;
    s->ealready_cnt = 0;
    if (!s->connected || s->debug_override) {
        return a;
    }
    if ((s->cur_interval > LR_LINK_FAST_INT || s->cur_latency > 0u) &&
        (bypass_cooldown || (now_ms - s->last_fast_ms) >= LR_LINK_FAST_COOLDOWN_MS)) {
        s->last_fast_ms = now_ms;
        a.kind = LR_LINK_ACT_REQUEST;
        a.param = lr_link_fast_param();
        a.is_fast = true;
    }
    return a;
}

static inline struct lr_link_action lr_link_on_read_begin(struct lr_link_state *s, int64_t now_ms)
{
    s->read_active = true;
    s->fast_retry_pending = false;
    return lr_link_want_fast(s, now_ms, false);
}

static inline struct lr_link_action lr_link_on_read_end(struct lr_link_state *s)
{
    s->read_active = false;
    struct lr_link_action a = {LR_LINK_ACT_NONE, {0}, 0, false};
    if (s->connected && !s->dfu_active && !s->debug_override) {
        if (s->best_tier >= 0) {
            s->tier_idx = (uint8_t)s->best_tier;
        }
        if (!s->enabled || s->tier_idx < s->num_tiers) {
            a.slow_timer_ms = LR_LINK_POST_READ_MS;
        }
    }
    return a;
}

static inline struct lr_link_action lr_link_on_dfu(struct lr_link_state *s, bool active, int64_t now_ms)
{
    struct lr_link_action a = {LR_LINK_ACT_NONE, {0}, 0, false};
    /* Legacy mode (CONFIG_LR_BLE_LONG_INTERVAL=n): leave timers and state untouched. */
    if (!s->enabled) {
        return a;
    }
    s->dfu_active = active;
    s->fast_retry_pending = false;
    s->fast_retry_cnt = 0;
    if (active) {
        s->dfu_until_ms = now_ms + LR_LINK_DFU_TIMEOUT_MS;
        a = lr_link_want_fast(s, now_ms, true);
        if (s->connected && !s->debug_override) {
            a.slow_timer_ms = LR_LINK_DFU_TIMEOUT_MS;
        }
        return a;
    }
    s->dfu_until_ms = 0;
    if (s->connected && !s->read_active && !s->debug_override) {
        if (s->best_tier >= 0) {
            s->tier_idx = (uint8_t)s->best_tier;
        }
        a.slow_timer_ms = (s->tier_idx < s->num_tiers) ? LR_LINK_POST_READ_MS : -1;
    }
    return a;
}

static inline struct lr_link_action lr_link_on_debug_override(struct lr_link_state *s)
{
    s->debug_override = true;
    s->in_flight = false;
    s->fast_retry_pending = false;
    return (struct lr_link_action){LR_LINK_ACT_NONE, {0}, -1, false};
}

static inline struct lr_link_action lr_link_on_param_updated(struct lr_link_state *s, uint16_t interval,
                                                             uint16_t latency, uint16_t timeout)
{
    s->cur_interval = interval;
    s->cur_latency = latency;
    s->cur_timeout = timeout;

    struct lr_link_action a = {LR_LINK_ACT_NONE, {0}, 0, false};
    if (!s->in_flight) {
        /* Central spontaneously changed parameters (e.g. Android PPCP or HIGH priority): if we already
         * proved a slow tier works on this link and are idle, schedule return to best_tier (capped). */
        if (s->enabled && s->connected && s->secure && !s->read_active && !s->dfu_active &&
            !s->debug_override && s->best_tier >= 0 && !lr_link_meets_tier(s, (uint8_t)s->best_tier) &&
            s->recover_cnt < LR_LINK_MAX_RECOVER) {
            s->recover_cnt++;
            s->tier_idx = (uint8_t)s->best_tier;
            a.slow_timer_ms = LR_LINK_POST_READ_MS;
        }
        return a;
    }
    s->in_flight = false;
    s->ealready_cnt = 0;

    if (!s->enabled || s->read_active || s->dfu_active || s->debug_override) {
        return a;
    }
    int8_t sat = lr_link_find_satisfied_tier(s);
    if (sat >= 0) {
        /* Record the actual tier satisfied by central (handles exact accept AND partial compromise). */
        s->best_tier = sat;
        s->tier_idx = (uint8_t)sat;
        a.slow_timer_ms = -1;
        return a;
    }
    /* Central clamped back below all slow tiers (e.g. 30 ms): try next fallback tier after verify delay. */
    if (s->tier_idx < s->num_tiers) {
        s->tier_idx++;
    }
    if (s->tier_idx < s->num_tiers) {
        a.slow_timer_ms = LR_LINK_VERIFY_MS;
    } else {
        s->best_tier = -1;
        a.slow_timer_ms = -1;
    }
    return a;
}

/*
 * Fired when slow_work expires. Handles DFU FAST retries & auto-clear timeout, sends the current
 * slow tier request, advances to the next fallback tier if the previous slow request went unanswered
 * (silent central rejection), or defers while pairing/encryption is still pending.
 */
static inline struct lr_link_action lr_link_on_slow_timer(struct lr_link_state *s, int64_t now_ms)
{
    struct lr_link_action a = {LR_LINK_ACT_NONE, {0}, -1, false};
    if (!s->connected || s->read_active || s->debug_override) {
        return a;
    }
    if (s->dfu_active) {
        if (!s->enabled) {
            return a;
        }
        if (s->fast_retry_pending) {
            s->fast_retry_pending = false;
            if (s->cur_interval > LR_LINK_FAST_INT || s->cur_latency > 0u) {
                s->last_fast_ms = now_ms;
                a.kind = LR_LINK_ACT_REQUEST;
                a.param = lr_link_fast_param();
                a.is_fast = true;
                a.slow_timer_ms = (now_ms < s->dfu_until_ms) ? (int32_t)(s->dfu_until_ms - now_ms) : LR_LINK_DFU_TIMEOUT_MS;
                return a;
            }
        }
        if (now_ms < s->dfu_until_ms) {
            a.slow_timer_ms = (int32_t)(s->dfu_until_ms - now_ms);
            return a;
        }
        /* DFU auto-clear timeout elapsed without reboot: restore slow-tier operation. */
        s->dfu_active = false;
        s->fast_retry_pending = false;
        s->fast_retry_cnt = 0;
        s->dfu_until_ms = 0;
        if (s->best_tier >= 0) {
            s->tier_idx = (uint8_t)s->best_tier;
        }
    }
    if (!s->enabled) {
        /* Legacy behavior (CONFIG_LR_BLE_LONG_INTERVAL=n): single request of GAP preferred params. */
        a.kind = LR_LINK_ACT_REQUEST;
        a.param = s->tiers[0];
        return a;
    }
    if (!s->secure) {
        /* Wait for LESC encryption/pairing to complete before slowing the link. */
        a.slow_timer_ms = LR_LINK_POST_READ_MS;
        return a;
    }
    if (s->in_flight) {
        /* Previous slow request received no le_param_updated within verify window -> central rejected. */
        s->in_flight = false;
        s->ealready_cnt = 0;
        if (s->tier_idx < s->num_tiers) {
            s->tier_idx++;
        }
    }
    if (s->tier_idx >= s->num_tiers) {
        s->best_tier = -1;
        return a;
    }
    if (lr_link_meets_tier(s, s->tier_idx)) {
        int8_t sat = lr_link_find_satisfied_tier(s);
        if (sat >= 0) {
            s->best_tier = sat;
            s->tier_idx = (uint8_t)sat;
        }
        return a;
    }
    s->in_flight = true;
    a.kind = LR_LINK_ACT_REQUEST;
    a.param = s->tiers[s->tier_idx];
    a.slow_timer_ms = LR_LINK_VERIFY_MS;
    return a;
}

/* Report synchronous return code of bt_conn_le_param_update() for a slow request. */
static inline struct lr_link_action lr_link_on_slow_req_err(struct lr_link_state *s, int err, bool is_ealready)
{
    struct lr_link_action a = {LR_LINK_ACT_NONE, {0}, 0, false};
    if (!s->enabled || err == 0) {
        return a;
    }
    s->in_flight = false;
    if (is_ealready) {
        if (s->ealready_cnt < LR_LINK_MAX_EALREADY) {
            s->ealready_cnt++;
            a.slow_timer_ms = LR_LINK_VERIFY_MS;
            return a;
        }
    }
    s->ealready_cnt = 0;
    if (s->tier_idx < s->num_tiers) {
        s->tier_idx++;
    }
    if (s->tier_idx < s->num_tiers) {
        a.slow_timer_ms = LR_LINK_VERIFY_MS;
    } else {
        s->best_tier = -1;
        a.slow_timer_ms = -1;
    }
    return a;
}

/* Report synchronous return code of bt_conn_le_param_update() for a FAST (READ/DFU) request. */
static inline struct lr_link_action lr_link_on_fast_req_err(struct lr_link_state *s, int err, int64_t now_ms)
{
    struct lr_link_action a = {LR_LINK_ACT_NONE, {0}, 0, false};
    if (err == 0 || !s->connected || s->debug_override) {
        return a;
    }
    /* Don't burn the full 5 s cooldown on a failed FAST update (e.g. -EALREADY collision with slow):
     * shorten cooldown to 500 ms so READ's next chunk retries promptly. */
    s->last_fast_ms = now_ms - LR_LINK_FAST_COOLDOWN_MS + LR_LINK_FAST_RETRY_MS;
    /* DFU has no chunk loop to re-call want_fast(): schedule a bounded timer retry. */
    if (s->enabled && s->dfu_active && s->fast_retry_cnt < LR_LINK_MAX_EALREADY) {
        s->fast_retry_pending = true;
        s->fast_retry_cnt++;
        a.slow_timer_ms = LR_LINK_FAST_RETRY_MS;
    }
    return a;
}

#endif
