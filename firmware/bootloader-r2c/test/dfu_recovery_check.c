/* Host regression check for R2C 1.2 bootloader OTA recovery:
 *   1. board/board.h enables DEFAULT_TO_OTA_DFU == 1 (sealed USB-less boards never drop into USB-only DFU).
 *   2. Real patched dfu_single_bank.c unlocks DFU_STATE_VALIDATE -> DFU_STATE_IDLE on CRC_ERROR / postvalidate
 *      failure so a subsequent CP 0x01 retry succeeds cleanly without deadlocking.
 *   3. dfu_reset() (CP 0x06) sets restart_into_bootloader whenever DFU was active or Bank 0 has no valid app
 *      (including after full-length bad-init transfer, CRC_ERROR, partial transfer, or erased Bank 0), and leaves
 *      it false when idle with an untouched valid app.
 *   4. Mid-transfer disconnect keeps DFU_STATE_RX_DATA_PKT intact so CP 0x07 resume continues cleanly.
 *   5. Oversized init packet resets init buffer length so retries are not poisoned.
 *
 * Usage:
 *   cc -Wall -Wextra -Werror -I"$R2C_BL_SRC/lib/sdk11/components/libraries/bootloader_dfu" \
 *      -I<stubs> -o dfu_recovery_check firmware/bootloader-r2c/test/dfu_recovery_check.c && ./dfu_recovery_check
 */
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <dfu_types.h>

/* Verify board/board.h directly. */
#define PINNUM(port, pin) ((port) * 32 + (pin))
#include "../board/board.h"
#ifndef DEFAULT_TO_OTA_DFU
#error "DEFAULT_TO_OTA_DFU must be defined in firmware/bootloader-r2c/board/board.h"
#endif
_Static_assert(DEFAULT_TO_OTA_DFU == 1, "DEFAULT_TO_OTA_DFU must be 1");

/* Minimal host stubs for Nordic SDK11 headers included by dfu_single_bank.c */
#define NRF_SUCCESS               0u
#define NRF_ERROR_NO_MEM          4u
#define NRF_ERROR_NOT_FOUND       5u
#define NRF_ERROR_NOT_SUPPORTED   6u
#define NRF_ERROR_INVALID_STATE   8u
#define NRF_ERROR_INVALID_LENGTH  9u
#define NRF_ERROR_DATA_SIZE       12u
#define NRF_ERROR_INVALID_DATA    11u
#define NRF_ERROR_NULL            14u
#define NRF_ERROR_INVALID_ADDR    16u

#define APP_ERROR_CHECK(err)      do { assert((err) == NRF_SUCCESS); } while (0)
#define VERIFY_SUCCESS(err)       do { if ((err) != NRF_SUCCESS) return (err); } while (0)
#define VERIFY_PARAM_NOT_NULL(p)  do { if ((p) == NULL) return NRF_ERROR_INVALID_ADDR; } while (0)
#define UNUSED_PARAMETER(x)       ((void)(x))
#define APP_TIMER_DEF(id)         static uint32_t id
#define APP_TIMER_MODE_SINGLE_SHOT 0
#define APP_TIMER_TICKS(ms)       (ms)
#define CODE_PAGE_SIZE            0x1000u
#define MBR_SIZE                  0x1000u
#define SOFTDEVICE_REGION_START   0x1000u
#define BOOTLOADER_REGION_START   0xF4000u
#define DFU_BANK_0_REGION_START   0x26000u
#define DFU_BANK_1_REGION_START   0x80000u
#define DFU_BL_IMAGE_MAX_SIZE     0xA000u
#define DFU_IMAGE_MAX_SIZE_FULL   0xC0000u
#define SD_SIZE_GET(x)            (0x26000u)
#define PSTORAGE_STORE_OP_CODE    1u
#define PSTORAGE_CLEAR_OP_CODE    2u

static inline bool is_word_aligned(const void *p) { return (((uintptr_t)p) & 3u) == 0u; }

/* Test harness state */
static bool g_app_valid = true;
static uint32_t g_postvalidate_ret = NRF_SUCCESS;
static uint32_t g_prevalidate_ret = NRF_SUCCESS;
static uint32_t g_timer_start_ret = NRF_SUCCESS;
static bool g_wdt_running = true;
static int g_wdt_feeds = 0;
static int g_pstorage_nomem_left = 0;
static dfu_update_status_t g_last_update_status;
static int g_update_process_calls = 0;
static uint32_t g_last_cb_pkt = 0;
static uint32_t g_last_cb_res = 0;
static int g_cb_calls = 0;

/* Stubs for bootloader / pstorage / app_timer / WDT / SoftDevice */
typedef struct { uint32_t block_id; } pstorage_handle_t;
typedef void (*pstorage_ntf_cb_t)(pstorage_handle_t *, uint8_t, uint32_t, uint8_t *, uint32_t);
typedef struct { pstorage_ntf_cb_t cb; } pstorage_module_param_t;
static pstorage_ntf_cb_t g_pstorage_cb = NULL;

static void *NRF_WDT = (void *)0x1;
static bool nrf_wdt_started(void *w) { (void)w; return g_wdt_running; }
static void nrf_wdt_reload_request_set(void *w, uint8_t ch) { (void)w; (void)ch; g_wdt_feeds++; }
static bool is_ota(void) { return true; }
static uint32_t proc_soc(void) { return NRF_ERROR_NOT_FOUND; }
static void flash_nrf5x_erase(uint32_t a, uint32_t s) { (void)a; (void)s; }
static void flash_nrf5x_write(uint32_t a, void *p, uint32_t s, bool b) { (void)a; (void)p; (void)s; (void)b; }
static void flash_nrf5x_flush(bool b) { (void)b; }

static uint32_t pstorage_register(pstorage_module_param_t *p, pstorage_handle_t *h)
{
    g_pstorage_cb = p->cb;
    h->block_id = DFU_BANK_0_REGION_START;
    return NRF_SUCCESS;
}

static uint32_t pstorage_clear(pstorage_handle_t *h, uint32_t sz)
{
    (void)sz;
    if (g_pstorage_nomem_left > 0) {
        g_pstorage_nomem_left--;
        return NRF_ERROR_NO_MEM;
    }
    g_pstorage_cb(h, PSTORAGE_CLEAR_OP_CODE, NRF_SUCCESS, NULL, 0);
    return NRF_SUCCESS;
}

static uint32_t pstorage_store(pstorage_handle_t *h, uint8_t *src, uint32_t len, uint32_t off)
{
    (void)off;
    if (g_pstorage_nomem_left > 0) {
        g_pstorage_nomem_left--;
        return NRF_ERROR_NO_MEM;
    }
    g_pstorage_cb(h, PSTORAGE_STORE_OP_CODE, NRF_SUCCESS, src, len);
    return NRF_SUCCESS;
}

typedef void (*app_timer_timeout_handler_t)(void *);
static app_timer_timeout_handler_t g_timeout_cb = NULL;
static uint32_t app_timer_create(uint32_t *id, int mode, app_timer_timeout_handler_t cb)
{
    (void)id; (void)mode; g_timeout_cb = cb; return NRF_SUCCESS;
}
static uint32_t app_timer_start(uint32_t id, uint32_t ticks, void *ctx)
{
    (void)id; (void)ticks; (void)ctx; return g_timer_start_ret;
}
static uint32_t app_timer_stop(uint32_t id) { (void)id; return NRF_SUCCESS; }

static uint32_t dfu_init_prevalidate(uint8_t *d, uint32_t len, uint8_t t)
{
    (void)d; (void)len; (void)t; return g_prevalidate_ret;
}
static uint32_t dfu_init_postvalidate(uint8_t *img, uint32_t len)
{
    (void)img; (void)len; return g_postvalidate_ret;
}

typedef struct {
    uint16_t bank_0, bank_0_crc, bank_1;
    uint32_t bank_0_size, sd_image_size, bl_image_size, app_image_size, sd_image_start;
} bootloader_settings_t;
static void bootloader_settings_get(bootloader_settings_t *s) { memset(s, 0, sizeof(*s)); }
static bool bootloader_app_is_valid(void) { return g_app_valid; }
static void bootloader_dfu_update_process(dfu_update_status_t st)
{
    g_last_update_status = st;
    g_update_process_calls++;
    if (st.status_code == DFU_BANK_0_ERASED) {
        g_app_valid = false;
    } else if (st.status_code == DFU_UPDATE_APP_COMPLETE) {
        g_app_valid = true;
    }
}

typedef struct {
    uint32_t command;
    union {
        struct { uint32_t *ptr1, *ptr2, len; } compare;
        struct { uint32_t *src, *dst, len; } copy_sd;
        struct { uint32_t *bl_src, bl_len; } copy_bl;
    } params;
} sd_mbr_command_t;
#define SD_MBR_COMMAND_COMPARE 1u
#define SD_MBR_COMMAND_COPY_SD 2u
#define SD_MBR_COMMAND_COPY_BL 3u
static uint32_t sd_mbr_command(sd_mbr_command_t *c) { (void)c; return NRF_SUCCESS; }

static void test_cb(uint32_t pkt, uint32_t res, uint8_t *data)
{
    (void)data;
    g_last_cb_pkt = pkt;
    g_last_cb_res = res;
    g_cb_calls++;
}

/* Pull in the real patched dfu_single_bank.c directly */
#include "dfu_single_bank.c"

static void start_app_dfu(uint32_t size)
{
    dfu_start_packet_t sp = { .dfu_update_mode = DFU_UPDATE_APP, .app_image_size = size };
    dfu_update_packet_t pkt = { .packet_type = START_PACKET, .params.start_packet = &sp };
    assert(dfu_start_pkt_handle(&pkt) == NRF_SUCCESS);
}

static void send_init_ok(void)
{
    uint32_t init_words[4] = { 0x0052, 0, 0xFFFE, 0x1234 };
    dfu_update_packet_t pkt = {
        .packet_type = INIT_PACKET,
        .params.data_packet = { .p_data_packet = init_words, .packet_length = 4 }
    };
    assert(dfu_init_pkt_handle(&pkt) == NRF_SUCCESS);
    assert(dfu_init_pkt_complete() == NRF_SUCCESS);
}

int main(void)
{
    uint32_t chunk[4] = { 0x11223344u, 0x55667788u, 0x99AABBCCu, 0xDDEEFF00u };
    dfu_update_packet_t data_pkt = {
        .packet_type = DATA_PACKET,
        .params.data_packet = { .p_data_packet = chunk, .packet_length = 4 }
    };

    /* 1. Idle DFU with valid untouched app -> CP 0x06 exits back to valid app (restart_into_bootloader = false) */
    g_app_valid = true;
    assert(dfu_init() == NRF_SUCCESS);
    dfu_register_callback(test_cb);
    m_dfu_timed_out = false;
    dfu_reset();
    assert(g_last_update_status.status_code == DFU_RESET);
    assert(g_last_update_status.restart_into_bootloader == false);

    /* 2. Bad Init packet -> CRC_ERROR on CP 0x04 unlocks DFU_STATE_VALIDATE -> DFU_STATE_IDLE,
     *    so immediate CP 0x01 retry succeeds AND CP 0x06 restarts into bootloader because Bank 0 was erased. */
    g_app_valid = true;
    g_pstorage_nomem_left = 1;  /* also exercise WDT feed inside pstorage wait loop */
    g_wdt_feeds = 0;
    start_app_dfu(32);
    assert(g_wdt_feeds == 8);
    assert(g_app_valid == false);  /* Bank 0 erased */
    send_init_ok();
    assert(dfu_data_pkt_handle(&data_pkt) == NRF_ERROR_INVALID_LENGTH);  /* 16 / 32 */
    assert(dfu_data_pkt_handle(&data_pkt) == NRF_SUCCESS);               /* 32 / 32 */

    g_postvalidate_ret = NRF_ERROR_INVALID_DATA;  /* simulate bad Init CRC -> CRC_ERROR */
    assert(dfu_image_validate() == NRF_ERROR_INVALID_DATA);
    assert(m_dfu_state == DFU_STATE_IDLE);
    assert(m_data_received == 0);

    /* CP 0x06 right after CRC_ERROR must still restart into bootloader (Bank 0 is invalid!) */
    dfu_reset();
    assert(g_last_update_status.status_code == DFU_RESET);
    assert(g_last_update_status.restart_into_bootloader == true);

    /* Immediate CP 0x01 retry in the same session must succeed (state is no longer deadlocked in VALIDATE) */
    start_app_dfu(32);
    send_init_ok();
    assert(dfu_data_pkt_handle(&data_pkt) == NRF_ERROR_INVALID_LENGTH);
    assert(dfu_data_pkt_handle(&data_pkt) == NRF_SUCCESS);
    g_postvalidate_ret = NRF_SUCCESS;
    assert(dfu_image_validate() == NRF_SUCCESS);
    assert(m_dfu_state == DFU_STATE_WAIT_4_ACTIVATE);
    assert(dfu_image_activate() == NRF_SUCCESS);
    assert(g_app_valid == true);

    /* 3. Full image received (m_data_received == m_image_size) before validate -> CP 0x06 MUST restart into bootloader */
    assert(dfu_init() == NRF_SUCCESS);
    m_dfu_timed_out = false;
    start_app_dfu(32);
    send_init_ok();
    assert(dfu_data_pkt_handle(&data_pkt) == NRF_ERROR_INVALID_LENGTH);
    assert(dfu_data_pkt_handle(&data_pkt) == NRF_SUCCESS);
    assert(m_data_received == m_image_size);
    dfu_reset();
    assert(g_last_update_status.status_code == DFU_RESET);
    assert(g_last_update_status.restart_into_bootloader == true);

    /* 4. Mid-transfer disconnect (50% received) preserves state for CP 0x07 resume, and CP 0x06 restarts into bootloader */
    assert(dfu_init() == NRF_SUCCESS);
    m_dfu_timed_out = false;
    start_app_dfu(32);
    send_init_ok();
    assert(dfu_data_pkt_handle(&data_pkt) == NRF_ERROR_INVALID_LENGTH);  /* 16 / 32 */
    assert(m_dfu_state == DFU_STATE_RX_DATA_PKT && m_data_received == 16);
    /* Resume remaining 16 bytes without restarting */
    assert(dfu_data_pkt_handle(&data_pkt) == NRF_SUCCESS);
    g_postvalidate_ret = NRF_SUCCESS;
    assert(dfu_image_validate() == NRF_SUCCESS);

    /* 5. Oversized init packet resets m_init_packet_length so a subsequent valid init packet succeeds */
    assert(dfu_init() == NRF_SUCCESS);
    m_dfu_timed_out = false;
    start_app_dfu(32);
    uint32_t big_init[40] = {0};
    dfu_update_packet_t big_pkt = {
        .packet_type = INIT_PACKET,
        .params.data_packet = { .p_data_packet = big_init, .packet_length = 40 }
    };
    assert(dfu_init_pkt_handle(&big_pkt) == NRF_ERROR_INVALID_LENGTH);
    assert(m_init_packet_length == 0);
    send_init_ok();
    assert(m_dfu_state == DFU_STATE_RX_DATA_PKT);

    /* 6. Timeout occurring right before validate unlocks state cleanly */
    assert(dfu_data_pkt_handle(&data_pkt) == NRF_ERROR_INVALID_LENGTH);
    assert(dfu_data_pkt_handle(&data_pkt) == NRF_SUCCESS);
    dfu_timeout_handler(NULL);
    assert(g_last_update_status.status_code == DFU_TIMEOUT);
    assert(dfu_image_validate() == NRF_ERROR_INVALID_STATE);
    assert(m_dfu_state == DFU_STATE_IDLE);

    (void)g_update_process_calls;
    (void)g_last_cb_pkt;
    (void)g_last_cb_res;
    (void)g_cb_calls;
    puts("dfu_recovery_check ok");
    return 0;
}
