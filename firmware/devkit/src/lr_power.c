/* Power. On battery the battery is read once a minute; three readings in a row under
 * CONFIG_LR_LOW_BATTERY_MV end recording while the cell still holds the board up: a POWER event, the open file closed,
 * the phone told, and a restart into System OFF until USB (VBUS) comes, or LR-P3's switch moves. Without it the X1 ran
 * to ~3.0 V and browned out over and over, a card mount each time; at 3.3 V there were still 25-29 minutes left.
 *
 * LR-N4 and LR-N5 (CONFIG_LR_PARK) park in System ON instead of System OFF: one LR-N4, sent to System OFF at 3.28 V,
 * never came back. 129 boots followed, each over within 0.6 s with VDD at 0.44 V and VDDH there, as if REG0 had
 * let VDD go (REG0 wants VDDH 0.3 V over its 3.0 V); its USB detect is open, so VBUS could not have woken it either.
 * Parked (PS ION_RAMON_RTC 3.16 uA), each second the watchdog is fed and the switch and USB read; after a low battery
 * also CHRG (charging: USB came on a board that cannot see it) and every 10 s the battery. The switch moving, USB,
 * charging or the battery back at LR_PARK_UP_MV restart it (lr_park_wake): the old wakes, the reset reason SREQ.
 *
 * LR-P3 (CONFIG_LR_POWER_TRACE) also keeps a power trail: a POWER record with VDDH every minute, and the chip's
 * power-fail warning (VDDH under 3.3 V or VDD under 2.8 V) as it comes, each written to flash at once (lr_log.c
 * URGENT). A board that loses all power (a battery protection cutting out) keeps its last minute and the voltage. */
#include "lr_power.h"

#include <errno.h>
#include <hal/nrf_gpio.h>
#include <hal/nrf_power.h>
#include <nrfx_power.h>
#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/hci.h>
#include <zephyr/kernel.h>
#include <zephyr/sys/atomic.h>

#include "config.h"
#include "lib/battery/battery.h"
#include "lr_auth.h"
#include "lr_log.h"
#include "lr_store.h"
#include "lr_switch.h"
#include "sdcard.h"
#include "transport.h"
#include "wdog_facade.h"

#define LOW_READINGS 3
#define OFF_MAGIC 0x10B477E7
static __noinit uint32_t off_at_boot;  // OFF_MAGIC: the restart was a low battery's (a cold start's RAM fails it)

static struct k_work_delayable minute_work;
static struct k_work_delayable charge_poll_work;

#ifdef CONFIG_LR_POWER_TRACE
static void warn(void);
static nrfx_power_pofwarn_config_t pof = {
    .handler = warn,
    .thr = NRF_POWER_POFTHR_V28,
    .thrvddh = NRF_POWER_POFTHRVDDH_V33,
};
static atomic_t pof_mask_cnt = ATOMIC_INIT(0);
static struct k_spinlock pof_lock;
static bool pof_ready;

/* In the POWER interrupt: no ADC here (VDDH 0, not measured); once, the minute arms it again */
static void warn(void)
{
    nrfx_power_pof_disable();
    lr_log(LR_POWER, 0, LR_POWER_WARNING, 0);
}

void lr_pof_mask(void)
{
    k_spinlock_key_t k = k_spin_lock(&pof_lock);
    atomic_inc(&pof_mask_cnt);
    if (pof_ready) {
        nrfx_power_pof_disable();
    }
    k_spin_unlock(&pof_lock, k);
}

void lr_pof_unmask(void)
{
    k_spinlock_key_t k = k_spin_lock(&pof_lock);
    if (atomic_get(&pof_mask_cnt) > 0) {
        atomic_dec(&pof_mask_cnt);
        if (lr_pof_can_enable((int)atomic_get(&pof_mask_cnt), pof_ready)) {
            nrf_power_event_clear(NRF_POWER, NRF_POWER_EVENT_POFWARN);
            nrfx_power_pof_enable(&pof);
        }
    }
    k_spin_unlock(&pof_lock, k);
}

int lr_pof_mask_count(void)
{
    return (int)atomic_get(&pof_mask_cnt);
}
#else
void lr_pof_mask(void) {}
void lr_pof_unmask(void) {}
int lr_pof_mask_count(void) { return 0; }
#endif

#ifdef CONFIG_LR_PARK
static bool low_park;  // parked by a low battery (lr_power_init), not by the switch
static bool parked;    // minute() and charge_poll() do nothing from here on

/* Parked, nothing runs that System OFF stopped: no POWER record a minute and no power-fail warning (each an urgent
 * flash write: 16 KB of log gone round in ~7 h), no low-battery restart turning a switch-off park into a low one, no
 * log tick (lr_log_stop). Why it parked is in flash already (lr_power_off); a POWER a 3 ends it: how long, what woke
 * it (every wake's RESETREAS is SREQ, and records carry their boot's uptime only). */
static void park(void)
{
    parked = true;
    struct k_work_sync sync;
    // from minute() (the system workqueue) this would wait on itself until the watchdog: lr_power_off only on main
    __ASSERT_NO_MSG(k_current_get() != &k_sys_work_q.thread);
    k_work_cancel_delayable_sync(&minute_work, &sync);  // a minute under way ends first: it could arm the warning again
    k_work_cancel_delayable_sync(&charge_poll_work, &sync);
#ifdef CONFIG_LR_POWER_TRACE
    k_spinlock_key_t k = k_spin_lock(&pof_lock);
    pof_ready = false;
    nrfx_power_pof_disable();
    k_spin_unlock(&pof_lock, k);
#endif
    lr_log_stop();
#ifdef CONFIG_LR_SWITCH
    bool sw = lr_switch_read();
#endif
    for (uint32_t s = 1;; s++) {
        watchdog_feed();
        k_sleep(K_SECONDS(1));
        bool moved = false, charging = false;
#ifdef CONFIG_LR_SWITCH
        moved = lr_switch_read() != sw;
#endif
#ifdef CHRG_PIN
        charging = low_park && battery_chrg_low();
#endif
        uint16_t mv = 0;
        int err = low_park && s % 10 == 0 ? battery_get_millivolt(&mv) : -EAGAIN;
        uint32_t wake = lr_park_wake(moved, nrf_power_usbregstatus_vbusdet_get(NRF_POWER), low_park, charging, err, mv);
        if (wake) {
            // x: the battery only when it woke it (else not read this second, or the cable's)
            lr_log(LR_POWER, wake & LR_WAKE_BATTERY ? MIN(mv / 20, 255) : 0, LR_POWER_PARK_END, lr_park_end(s, wake));
            lr_log_sync();  // a cell at the cut can brown out across the reset and lose the RAM batch
            NVIC_SystemReset();
        }
    }
}
#endif

void lr_power_stop(void)
{
    lr_store_shutdown();
    struct bt_conn *conn = get_current_connection();
    if (conn) {
        bt_conn_disconnect(conn, BT_HCI_ERR_REMOTE_POWER_OFF);
        k_msleep(200);  // the disconnect goes out before the radio stops
    }
}

/* At boot, or up on USB with the cable gone (lr_switch.c): the radio and the mic's EasyDMA not started, as System OFF
 * wants (the mic's pins never set up). The log to flash first (System OFF keeps no RAM); outputs keep their level. */
void lr_power_off(bool may_park)
{
    lr_log_sync();
#if DT_NODE_HAS_PROP(LR_USER, sd_pwr_gpios)
    // VCC off: P0.13 low. On SuperMini clones whose VCC regulator enable has a 5.6k pull-up to VDDH that costs ~0.7 mA
    // (a hardware fix: the resistor); left open, the pull-up turns VCC on
    nrf_gpio_pin_clear(LR_PIN(sd_pwr_gpios));
    nrf_gpio_cfg_output(LR_PIN(sd_pwr_gpios));
    sd_lines_release();  // or they feed the card on through the night
#endif
#ifdef CONFIG_LR_NOR
    sd_power_off();  // ensure SPI NOR enters 0xB9 DPD even on a cold boot that never mounted storage
#endif
#ifdef PDM_PWR_PIN
    nrf_gpio_pin_clear(PDM_PWR_PIN);
    nrf_gpio_cfg_output(PDM_PWR_PIN);
#endif
#ifdef PDM_CLK_PIN
    /* Explicitly drive PDM_CLK (P0.13 on R2C) LOW so a permanently-powered PDM mic (MK1, no PDM_PWR_PIN)
     * deterministically enters <1 uA sleep during System OFF rather than floating. */
    nrf_gpio_pin_clear(PDM_CLK_PIN);
    nrf_gpio_cfg_output(PDM_CLK_PIN);
#endif
#ifdef CONFIG_LR_PARK
    if (may_park) {
        park();
    }
#endif
#ifdef CONFIG_LR_SWITCH
    lr_switch_arm();
#endif
    NRF_POWER->SYSTEMOFF = 1;  // VBUS rising wakes it too
    for (;;) {
    }
}

static bool batt_low_warn;
static struct k_spinlock batt_mv_lock;
static uint32_t batt_avg4;
static int64_t batt_last_note_ms = INT64_MIN / 2;
static atomic_t batt_avg_mv = ATOMIC_INIT(0);
static atomic_t batt_raw_mv = ATOMIC_INIT(0);
static atomic_t batt_sampled = ATOMIC_INIT(0);

static atomic_t lr_charge_cached = ATOMIC_INIT(LR_ON_BATTERY);
static struct lr_charge_debounce charge_deb;
static atomic_t pairing_idle_mins = ATOMIC_INIT(0);

void lr_power_reset_pairing_idle(void)
{
    atomic_set(&pairing_idle_mins, 0);
}

uint16_t lr_power_note_mv(uint16_t raw_mv)
{
    k_spinlock_key_t k = k_spin_lock(&batt_mv_lock);
    bool was_sampled = atomic_get(&batt_sampled) != 0;
    uint16_t avg = lr_batt_avg_step(&batt_avg4, was_sampled, raw_mv);
    batt_last_note_ms = k_uptime_get();
    atomic_set(&batt_raw_mv, raw_mv);
    atomic_set(&batt_avg_mv, avg);
    atomic_set(&batt_sampled, 1);
    k_spin_unlock(&batt_mv_lock, k);
    return avg;
}

uint16_t lr_battery_avg_mv(void)
{
    return (uint16_t)atomic_get(&batt_avg_mv);
}

uint16_t lr_battery_raw_mv(void)
{
    return (uint16_t)atomic_get(&batt_raw_mv);
}

bool lr_battery_sampled(void)
{
    return atomic_get(&batt_sampled) != 0;
}

/* Non-blocking atomic read of the debounced charge state published by charge_poll_work. */
uint8_t lr_charge(void)
{
    return (uint8_t)atomic_get(&lr_charge_cached);
}

bool lr_battery_low_warn(void)
{
    return batt_low_warn;
}

/* Single-writer charge poll: called once during lr_power_init before scheduling, and solely on k_sys_work_q thereafter. */
static void charge_poll_step(bool log_transition)
{
    bool usb = nrf_power_usbregstatus_vbusdet_get(NRF_POWER);
    int chg = usb ? battery_charging() : -ENODATA;
    bool sampled = lr_battery_sampled();
    uint16_t avg_mv = sampled ? lr_battery_avg_mv() : 0;
    uint8_t raw = lr_charge_state(usb, chg, sampled, avg_mv);
    uint8_t prev = (uint8_t)atomic_get(&lr_charge_cached);
    uint8_t next = lr_charge_debounce_step(&charge_deb, raw);
    atomic_set(&lr_charge_cached, next);
#ifdef CONFIG_LR_POWER_TRACE
    static int64_t last_charge_log_ms = -1;
    if (log_transition && next != prev) {
        int64_t now = k_uptime_get();
        if (lr_charge_log_allow(now, last_charge_log_ms)) {
            last_charge_log_ms = now;
            lr_log(LR_POWER, MIN(avg_mv / 20, 255), LR_POWER_MINUTE, lr_power_trace_b(usb, chg, next));
        }
    }
#else
    (void)log_transition;
    (void)prev;
#endif
}

static void charge_poll(struct k_work *w)
{
#ifdef CONFIG_LR_PARK
    if (parked) {
        return;
    }
#endif
    charge_poll_step(true);
    bool usb = nrf_power_usbregstatus_vbusdet_get(NRF_POWER);
    uint8_t st = (uint8_t)atomic_get(&lr_charge_cached);
    k_work_reschedule(k_work_delayable_from_work(w), K_MSEC(lr_charge_poll_ms(usb, st)));
}
static K_WORK_DELAYABLE_DEFINE(charge_poll_work, charge_poll);

static void minute(struct k_work *w)
{
    static int low;
    static uint8_t usb_mins;
#ifdef CONFIG_LR_POWER_REUSE_ADC
    static int64_t last_adc_ts = INT64_MIN / 2;
#endif
#ifdef CONFIG_LR_PARK
    if (parked) {  // the run park() waited for may have rescheduled it (a cancel does not stop that)
        return;
    }
#endif
    bool usb = nrf_power_usbregstatus_vbusdet_get(NRF_POWER);  // on USB the reading is the cable's, not the battery's
    uint16_t mv = 0;
    int err = 0;
    if (usb) {
        k_spinlock_key_t bk = k_spin_lock(&batt_mv_lock);
        int64_t age = k_uptime_get() - batt_last_note_ms;
        k_spin_unlock(&batt_mv_lock, bk);
        if (!lr_battery_sampled() || age < 0 || age >= 50000) {
            err = battery_get_millivolt(&mv);
            if (!err) {
                lr_power_note_mv(mv);
            }
        } else {
            mv = lr_battery_raw_mv();
        }
        batt_low_warn = false;
    } else {
        usb_mins = 0;
#ifdef CONFIG_LR_POWER_REUSE_ADC
        err = battery_get_latest_millivolt(&mv, CONFIG_LR_BATTERY_REFRESH_MS + 15000, &last_adc_ts);
#else
        err = battery_get_millivolt(&mv);
#endif
        if (!err && mv > 2000) {
            batt_low_warn = mv < 3650;  // ~15 % low-battery indicator threshold for R2C red stealth blink / short-press
        }
    }
#ifdef CONFIG_LR_POWER_TRACE
    if (!usb) {
#ifdef CHRG_PIN
        lr_log(LR_POWER, MIN(mv / 20, 255), LR_POWER_MINUTE, 0x100 | !battery_chrg_low());  // b: CHRG, for USB unseen
#else
        lr_log(LR_POWER, MIN(mv / 20, 255), LR_POWER_MINUTE, 0);
#endif
    } else if (++usb_mins >= 5) {
        usb_mins = 0;
        int chg = battery_charging();
        lr_log(LR_POWER, err ? 0 : MIN(mv / 20, 255), LR_POWER_MINUTE, lr_power_trace_b(true, chg, lr_charge()));
    }
    k_spinlock_key_t k = k_spin_lock(&pof_lock);
    if (lr_pof_can_enable((int)atomic_get(&pof_mask_cnt), pof_ready)) {
        nrf_power_event_clear(NRF_POWER, NRF_POWER_EVENT_POFWARN);
        nrfx_power_pof_enable(&pof);
    }
    k_spin_unlock(&pof_lock, k);
#endif
    low = lr_low_count(low, usb, err, mv, CONFIG_LR_LOW_BATTERY_MV);
    if (low >= LOW_READINGS) {
        lr_log(LR_POWER, MIN(mv / 20, 255), LR_POWER_LOW, 0);
        lr_power_stop();
        off_at_boot = OFF_MAGIC;
        lr_log_sync();
        NVIC_SystemReset();
    }
#if defined(CONFIG_LR_PAIRING_IDLE_OFF_MIN) && CONFIG_LR_PAIRING_IDLE_OFF_MIN > 0
    {
        uint8_t of = lr_owner_flags();
        bool pairing = (of & LR_OWNER_READY) && !(of & LR_OWNER_BOUND);
        bool connected = get_current_connection() != NULL;
        uint16_t next = lr_pairing_idle_step((uint16_t)atomic_get(&pairing_idle_mins), pairing, usb, connected,
                                             CONFIG_LR_PAIRING_IDLE_OFF_MIN);
        atomic_set(&pairing_idle_mins, next);
        if (next >= CONFIG_LR_PAIRING_IDLE_OFF_MIN) {
            lr_switch_idle_off();
            return;
        }
    }
#endif
    k_work_reschedule(k_work_delayable_from_work(w), K_MINUTES(1));
}
static K_WORK_DELAYABLE_DEFINE(minute_work, minute);

void lr_power_init(void)
{
    bool off = off_at_boot == OFF_MAGIC;
    off_at_boot = 0;
    if (off && !nrf_power_usbregstatus_vbusdet_get(NRF_POWER)) {  // plugged in meanwhile: no VBUS rising would wake it
#ifdef CONFIG_LR_PARK
        low_park = true;
#endif
        lr_power_off(true);
    }
    uint16_t mv = 0;
    if (!battery_get_millivolt(&mv)) {
        lr_power_note_mv(mv);
    }
    charge_poll_step(false);
#ifdef CONFIG_LR_POWER_TRACE
    /* Normal Voltage mode (e.g. R2C 1.2 where VDDH=VDD=3.0 V via external LDO): 3.3 V VDDH POF and 2.8 V (up to
     * 2.94 V tolerance) VDD POF false-trigger every minute; use 2.6 V VDD / 2.7 V VDDH instead. */
    if (nrf_power_mainregstatus_get(NRF_POWER) == NRF_POWER_MAINREGSTATUS_NORMAL) {
        pof.thr = NRF_POWER_POFTHR_V26;
        pof.thrvddh = NRF_POWER_POFTHRVDDH_V27;
    }
    nrfx_power_pof_init(&pof);
    k_spinlock_key_t k = k_spin_lock(&pof_lock);
    pof_ready = true;
    if (lr_pof_can_enable((int)atomic_get(&pof_mask_cnt), pof_ready)) {
        nrf_power_event_clear(NRF_POWER, NRF_POWER_EVENT_POFWARN);
        nrfx_power_pof_enable(&pof);
    }
    k_spin_unlock(&pof_lock, k);
#endif
    k_work_schedule(&charge_poll_work, K_MSEC(LR_CHARGE_POLL_USB_MS));
    k_work_schedule(&minute_work, K_MINUTES(1));
}
