// src/lr_mcuboot.c on a made-up board: when an image on trial confirms itself, SMP's reset with a recording that does not
// close, SMP never open, the link an upload speeds up. Zephyr's headers empty, as firmware-check.yml makes them:
// cc -I$d -o /tmp/t test/trial_check.c && /tmp/t
#include <assert.h>
#include <setjmp.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define CONFIG_BOOTLOADER_MCUBOOT 1
#define CONFIG_LR_MCUBOOT_CONFIRM_MS 10000
#define CONFIG_MCUMGR_GRP_OS_RESET_MS 8000
#define CONFIG_MCUMGR_TRANSPORT_BT_DYNAMIC_SVC_REGISTRATION 1
#define CONFIG_LR_MCUBOOT_TEST_NO_CONFIRM no_confirm
#define IS_ENABLED(x) (x)
#define BUILD_ASSERT(x, ...) _Static_assert(x, #x)
#define K_MSEC(x) (x)
#define K_NO_WAIT 0

static bool no_confirm, image_confirmed, adv, wdt;
static int64_t now;
static jmp_buf rebooted;
static uint8_t log_x;
static uint32_t log_b;

typedef long atomic_t, atomic_val_t;
static long atomic_get(atomic_t *a) { return *a; }
static bool atomic_cas(atomic_t *a, long old, long new) { return *a == old && (*a = new, true); }

struct k_timer { void (*fn)(struct k_timer *); int64_t at; };
#define K_TIMER_DEFINE(name, f, stop) struct k_timer name = {.fn = f}
static struct k_timer *timer;
static void k_timer_start(struct k_timer *t, int ms, int period) { t->at = now + ms; timer = t; }
static int64_t k_uptime_get(void) { return now; }
static uint32_t k_uptime_get_32(void) { return now; }
static void pass(int64_t ms)  // time goes by wherever a thread is: the timer's interrupt comes all the same
{
    while (ms--) {
        now++;
        if (timer && now >= timer->at) {
            timer->fn(timer);
        }
    }
}
#define SYS_REBOOT_COLD 1
static void sys_reboot(int type) { longjmp(rebooted, 1); }

struct bt_uuid { int id; };
struct bt_uuid_128 { struct bt_uuid uuid; };
#define BT_UUID_128_ENCODE(...) 1
#define BT_UUID_INIT_128(x) {{x}}
static const struct bt_uuid ccc = {2}, other = {3};
#define BT_UUID_GATT_CCC (&ccc)
struct bt_gatt_attr { const struct bt_uuid *uuid; int perm; };
enum { BT_GATT_PERM_READ = 1, BT_GATT_PERM_WRITE = 2, BT_GATT_PERM_WRITE_ENCRYPT = 8 };
static const struct bt_uuid smp = {1};
static struct bt_gatt_attr attrs[2];
static bool found;
static int unregistered, unregister_err;
static struct bt_gatt_attr *bt_gatt_find_by_uuid(const void *a, int n, const struct bt_uuid *u) { return found ? attrs : NULL; }
static int bt_uuid_cmp(const struct bt_uuid *a, const struct bt_uuid *b) { return a->id - b->id; }
static int smp_bt_unregister(void) { unregistered++; return unregister_err; }

struct bt_conn { int refs; } conns[2];
static struct bt_conn *link;
static long link_gen;
static void bt_conn_unref(struct bt_conn *c) { c->refs--; }

enum mgmt_cb_return { MGMT_CB_OK };
enum { MGMT_EVT_OP_IMG_MGMT_DFU_STARTED = 1, MGMT_EVT_OP_IMG_MGMT_DFU_CHUNK_WRITE_COMPLETE = 2,
       MGMT_EVT_OP_IMG_MGMT_DFU_STOPPED = 4, MGMT_EVT_OP_IMG_MGMT_DFU_PENDING = 8, MGMT_EVT_OP_OS_MGMT_RESET = 16 };
struct mgmt_callback { enum mgmt_cb_return (*callback)(); uint32_t event_id; };
static void mgmt_callback_register(struct mgmt_callback *c) {}
#define NRF_WDT 0
static bool nrf_wdt_started_check(int w) { return wdt; }
static bool boot_is_img_confirmed(void) { return image_confirmed; }
static int boot_write_img_confirmed(void) { image_confirmed = true; return 0; }

struct sensor_value { int v; };
#include "../src/lr_mcuboot.c"

struct bt_conn *lr_conn_ref(atomic_val_t *gen) { *gen = link_gen; return link ? (link->refs++, link) : NULL; }
bool lr_adv_up(void) { return adv; }
static int store_err, closes, close_ms;
int lr_store_err(void) { return store_err; }
void lr_store_shutdown(void) { closes++; pass(close_ms); }
void lr_log(uint8_t code, uint8_t x, uint32_t a, uint32_t b) { log_x = x; log_b = b; }
void lr_log_sync(void) {}
static struct bt_conn *dfu_conn;
static int dfu_active = -1;
void lr_link_dfu(struct bt_conn *c, bool active) { assert(c->refs > 0); dfu_conn = c; dfu_active = active; }

static int64_t confirmed_at(int64_t bad_from, int64_t bad_to, int64_t stuck_from, int64_t stuck_to)
{
    struct lr_trial t = {0};
    for (int64_t now = 1700; now < 60000; now += 1000) {  // the main loop's second on battery
        if (now >= stuck_from && now < stuck_to) {
            continue;
        }
        if (lr_trial_poll(&t, !(now >= bad_from && now < bad_to), now, CONFIG_LR_MCUBOOT_CONFIRM_MS)) {
            return now;
        }
    }
    return -1;
}

static void event(uint32_t e) { on_mgmt(e, MGMT_CB_OK, NULL, NULL, NULL, NULL, 0); }

// SMP's reset with a recording that takes close_ms to close, the main loop polling or stuck: after how long it restarts
static int64_t reset_after(int ms, bool main_loop)
{
    close_ms = ms;
    closes = 0;
    timer = NULL;
    reset_at = 0;
    int64_t asked = now;
    if (!setjmp(rebooted)) {
        event(MGMT_EVT_OP_OS_MGMT_RESET);
        for (int i = 0; i < 100; i++) {
            if (main_loop) {
                lr_mcuboot_poll();
            }
            pass(250);
            if (i == 20) {
                event(MGMT_EVT_OP_OS_MGMT_RESET);  // asked again 5 s on: no later for it
            }
        }
        return -1;
    }
    return now - asked;
}

int main(void)
{
    assert(confirmed_at(0, 0, 0, 0) == 11700);           // 10 s after the first good poll, not at it
    assert(confirmed_at(0, 5000, 0, 0) == 15700);        // the flash or the radio came up late
    assert(confirmed_at(9000, 9800, 0, 0) == 20700);     // one bad poll at 9.7 s: all over again
    assert(confirmed_at(0, 0, 4000, 12000) == 22700);    // the loop stuck 9 s: the time it was stuck does not count
    assert(confirmed_at(0, 0, 4000, 7000) == 11700);     // a slow turn (4 s) is no hang
    assert(confirmed_at(0, 60000, 0, 0) == -1);          // never healthy: never confirmed

    // SMP without its encryption: taken out and never confirmed; not taken out: an error, for no advertising at all
    adv = wdt = true;
    attrs[0] = (struct bt_gatt_attr){&smp, BT_GATT_PERM_WRITE};
    attrs[1] = (struct bt_gatt_attr){&other, BT_GATT_PERM_READ | BT_GATT_PERM_WRITE};
    assert(lr_mcuboot_start() == 0 && unregistered == 1);
    found = true;  // but no CCC after it
    unregister_err = -ENOENT;
    assert(lr_mcuboot_start() == -ENOENT && unregistered == 2 && attrs[0].perm == BT_GATT_PERM_WRITE);
    for (int i = 0; i < 60; i++) {
        lr_mcuboot_poll();
        pass(1000);
    }
    assert(!image_confirmed);
    attrs[1].uuid = &ccc;
    assert(lr_mcuboot_start() == 0 && unregistered == 2);
    assert(attrs[0].perm == BT_GATT_PERM_WRITE_ENCRYPT && !(attrs[1].perm & BT_GATT_PERM_WRITE));

    // the reset: once its answer is out and the recording closed; on the deadline when that hangs, or the main loop does
    int64_t ms = reset_after(100, true);
    assert(ms >= 600 && ms <= 850 && closes == 1 && log_x == LR_DFU_RESET && !log_b);
    assert(reset_after(60000, true) == 8000 && closes == 1 && log_x == LR_DFU_RESET && log_b == (uint32_t) -ETIMEDOUT);
    assert(reset_after(0, false) == 8000 && !closes);
    timer = NULL;
    reset_at = 0;

    // an upload's fast interval: its own link only, every reference given back
    event(MGMT_EVT_OP_IMG_MGMT_DFU_STARTED);
    assert(dfu_active == -1);  // no link any more
    link = &conns[0];
    link_gen = 1;
    event(MGMT_EVT_OP_IMG_MGMT_DFU_STARTED);
    assert(dfu_active == 1 && dfu_conn == &conns[0]);
    link = &conns[1];
    link_gen = 2;
    event(MGMT_EVT_OP_IMG_MGMT_DFU_STOPPED);  // the old link's upload ends after a new link is up
    assert(dfu_active == 1);
    pass(LINK_FAST_EVERY_MS);
    event(MGMT_EVT_OP_IMG_MGMT_DFU_CHUNK_WRITE_COMPLETE);  // the upload goes on over the new one
    assert(dfu_active == 1 && dfu_conn == &conns[1]);
    event(MGMT_EVT_OP_IMG_MGMT_DFU_PENDING);
    assert(dfu_active == 0 && dfu_conn == &conns[1] && !conns[0].refs && !conns[1].refs);

    for (int i = 0; i < 12; i++) {
        lr_mcuboot_poll();
        pass(1000);
    }
    assert(image_confirmed);
    puts("trial_check ok");
    return 0;
}
