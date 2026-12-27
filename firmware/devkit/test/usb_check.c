// Host check of src/usb.c: CDC ACM serial port (1200 bps touch -> UF2 bootloader), VBUS detection (usb_charge),
// and USB enable/disable lifecycle without USB MSC.
//   d=$(mktemp -d) && mkdir -p $d/zephyr/{drivers,logging,sys,usb} $d/hal && for h in hal/nrf_power \
//   zephyr/drivers/uart zephyr/logging/log zephyr/sys/iterable_sections zephyr/usb/usbd; do touch $d/$h.h; done && \
//   cc -w -I$d -o $d/usb_check test/usb_check.c && $d/usb_check
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

// --- the Zephyr API usb.c uses
#define CONFIG_LR_NAME_PREFIX "LR"
#define LOG_MODULE_REGISTER(...)
#define LOG_INF(...)
#define LOG_ERR(...)
#define K_SECONDS(x) (x)
#define K_WORK_DEFINE(name, fn) struct k_work name = {.handler = fn}
#define K_WORK_DELAYABLE_DEFINE(name, fn) struct k_work_delayable name = {.work = {.handler = fn}}
#define USBD_DEVICE_DEFINE(name, ...) struct usbd_context name
#define USBD_DESC_LANG_DEFINE(name) int name
#define USBD_DESC_MANUFACTURER_DEFINE(name, s) int name
#define USBD_DESC_PRODUCT_DEFINE(name, s) int name
#define USBD_DESC_SERIAL_NUMBER_DEFINE(name) int name
#define USBD_CONFIGURATION_DEFINE(name, ...) int name
static struct {
    struct { const char *name; } data;
    struct { const char *name; } *c_data;
} fake_cdc_class = {.data = {"cdc_acm_0"}};
#define STRUCT_SECTION_FOREACH_ALTERNATE(sec, type, var) \
    for (int _i = 0; _i < 1; _i++) for (typeof(&fake_cdc_class) var = &fake_cdc_class; var; var = 0)
enum { USBD_MSG_VBUS_READY, USBD_MSG_VBUS_REMOVED, USBD_MSG_CDC_ACM_LINE_CODING };
enum { USBD_SPEED_FS, USB_BCC_MISCELLANEOUS = 0xEF, UART_LINE_CTRL_BAUD_RATE = 1 };
struct device;
struct k_work { void (*handler)(struct k_work *); };
struct k_work_delayable { struct k_work work; };
struct usbd_context { int x; };
struct usbd_msg { int type; const struct device *dev; };

static int enables, disables, work_submits, work_schedules, class_regs;
static int shutdowns, resets;
static uint8_t reset_magic;
static bool vbus_present;
static uint32_t mock_baud;
static struct k_work *last_submitted;
static struct k_work_delayable *last_scheduled;
static void (*registered_cb)(struct usbd_context *const, const struct usbd_msg *);

static int k_work_submit(struct k_work *w) { work_submits++; last_submitted = w; return 0; }
static int k_work_schedule(struct k_work_delayable *w, int t) { work_schedules++; last_scheduled = w; return 0; }
static int usbd_enable(struct usbd_context *c) { enables++; return 0; }
static int usbd_disable(struct usbd_context *c) { disables++; return 0; }
static int usbd_init(struct usbd_context *c) { return 0; }
static bool usbd_can_detect_vbus(struct usbd_context *c) { return true; }
static int usbd_add_descriptor(struct usbd_context *c, void *d) { return 0; }
static int usbd_add_configuration(struct usbd_context *c, int s, void *d) { return 0; }
static int usbd_register_class(struct usbd_context *c, const char *n, int s, int x) { class_regs++; return 0; }
static void usbd_device_set_code_triple(struct usbd_context *c, int s, int a, int b, int d) {}
static int usbd_msg_register_cb(struct usbd_context *c, void (*cb)(struct usbd_context *const, const struct usbd_msg *))
{
    registered_cb = cb;
    return 0;
}
static int uart_line_ctrl_get(const struct device *d, int c, uint32_t *v) { *v = mock_baud; return 0; }
static int nrf_power, *NRF_POWER = &nrf_power;
static bool nrf_power_usbregstatus_vbusdet_get(int *p) { return vbus_present; }
void lr_store_shutdown(void) { shutdowns++; }
void lr_log_reset(uint8_t g) { resets++; reset_magic = g; }

#include "../src/usb.c"

int main(void)
{
    fake_cdc_class.c_data = &fake_cdc_class.data;

    // Boot unplugged: usb_charge is false, CDC class registered, delayed start scheduled
    vbus_present = false;
    assert(init_usb() == 0);
    assert(class_regs == 1 && !usb_charge && work_schedules == 1 && registered_cb == on_msg);

    // Delayed start while unplugged: does not enable USB yet (usb_diag[1] = 1)
    start_usb(&last_scheduled->work);
    assert(enables == 0 && usb_diag[1] == 1);

    // Plug in USB: usb_charge flips true and USB enables
    struct usbd_msg m = {.type = USBD_MSG_VBUS_READY};
    on_msg(&lr_usbd, &m);
    assert(usb_charge && enables == 1 && usb_diag[1] == 0);

    // Normal CDC baud rate (115200): recorded in usb_diag[3], does NOT reboot to bootloader
    mock_baud = 115200;
    m.type = USBD_MSG_CDC_ACM_LINE_CODING;
    on_msg(&lr_usbd, &m);
    assert(usb_diag[3] == 1152 && work_submits == 0);

    // 1200 bps touch: submits to_bootloader_work, which shuts down store and resets with UF2 magic 0x57
    mock_baud = 1200;
    on_msg(&lr_usbd, &m);
    assert(usb_diag[3] == 12 && work_submits == 1 && last_submitted == &to_bootloader_work);
    last_submitted->handler(last_submitted);
    assert(shutdowns == 1 && resets == 1 && reset_magic == 0x57);

    // Unplug USB: usb_charge flips false and USB disables
    m.type = USBD_MSG_VBUS_REMOVED;
    on_msg(&lr_usbd, &m);
    assert(!usb_charge && disables == 1);

    printf("usb_check ok\n");
    return 0;
}
