#include "lr_find.h"

#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/sys/atomic.h>

#include "led.h"
#include "transport.h"
#ifdef CONFIG_LR_BUZZER
#include "buzzer.h"
#endif
#ifdef CONFIG_LR_CHARGE_LED_CUE
#include "charge_cue.h"
#endif

LOG_MODULE_REGISTER(lr_find, CONFIG_LOG_DEFAULT_LEVEL);

static atomic_t find_on;
#ifdef CONFIG_LR_CHARGE_LED_CUE
static atomic_t find_suspended;
#endif
static struct k_spinlock find_lock;
static int64_t find_end_ms;
static int64_t last_unauth_ms;
static bool has_unauth;
static unsigned find_idx;

static void set_find_leds(bool red, bool green)
{
    set_led_red(red);
#ifdef CONFIG_LR_ONE_LED
    set_led_blue(green); /* R2C D1 Green is led2 (P1.15) */
#else
    set_led_green(green);
#endif
}

static void find_work_cb(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(find_work, find_work_cb);

static void find_work_cb(struct k_work *work)
{
    ARG_UNUSED(work);
    if (!atomic_get(&find_on)) {
        return;
    }

#ifdef CONFIG_LR_CHARGE_LED_CUE
    if (atomic_cas(&find_suspended, 0, 1)) {
        charge_cue_suspend(true);
    }
#endif

    int64_t now = k_uptime_get();
    k_spinlock_key_t k = k_spin_lock(&find_lock);
    int64_t end = find_end_ms;
    unsigned idx = find_idx;
    find_idx = (idx + 1u) % LR_FIND_STEP_COUNT;
    k_spin_unlock(&find_lock, k);

    if (now >= end) {
        lr_find_stop();
        return;
    }

    const struct lr_find_step *st = &lr_find_steps[idx];
    set_find_leds(st->red, st->green);

#ifdef CONFIG_LR_BUZZER
    if (st->beep_ms > 0) {
        (void)buzzer_beep(st->beep_ms);
    }
#endif

    if (!atomic_get(&find_on)) {
        set_find_leds(false, false);
        return;
    }

    int64_t rem = end - k_uptime_get();
    if (rem <= 0) {
        lr_find_stop();
        return;
    }
    uint32_t wait_ms = st->next_ms;
    if ((int64_t)wait_ms > rem) {
        wait_ms = (uint32_t)rem;
    }
    k_work_reschedule(&find_work, K_MSEC(wait_ms));
}

void lr_find_start(uint8_t seconds, bool unauth)
{
    if (seconds == 0) {
        lr_find_stop();
        return;
    }

    int64_t now = k_uptime_get();
    k_spinlock_key_t k = k_spin_lock(&find_lock);
    if (unauth && !lr_find_allow_unauth(now, last_unauth_ms, has_unauth)) {
        k_spin_unlock(&find_lock, k);
        LOG_DBG("find unauth rate-limited");
        return;
    }
    if (unauth) {
        last_unauth_ms = now;
        has_unauth = true;
    }
    find_end_ms = now + (int64_t)seconds * 1000LL;
    find_idx = 0;
    k_spin_unlock(&find_lock, k);

    atomic_set(&find_on, 1);
    lr_adv_refresh();
    LOG_INF("find alert start: %u s (unauth=%d)", seconds, unauth ? 1 : 0);
    k_work_reschedule(&find_work, K_NO_WAIT);
}

void lr_find_stop(void)
{
    if (!atomic_cas(&find_on, 1, 0)) {
        return;
    }
    k_work_cancel_delayable(&find_work);
    set_find_leds(false, false);
#ifdef CONFIG_LR_CHARGE_LED_CUE
    if (atomic_cas(&find_suspended, 1, 0)) {
        charge_cue_suspend(false);
    }
#endif
    lr_adv_refresh();
    LOG_INF("find alert stopped");
}

bool lr_find_active(void)
{
    return atomic_get(&find_on) != 0;
}
