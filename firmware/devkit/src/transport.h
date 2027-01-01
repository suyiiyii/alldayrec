#ifndef TRANSPORT_H
#define TRANSPORT_H

#include <stdbool.h>
#include <stdint.h>
#include <zephyr/drivers/sensor.h>
typedef struct sensors {

    struct sensor_value a_x;
    struct sensor_value a_y;
    struct sensor_value a_z;
    struct sensor_value g_x;
    struct sensor_value g_y;
    struct sensor_value g_z;
};
/**
 * @brief Initialize the BLE transport logic
 *
 * Initializes the BLE Logic
 *
 * @return 0 if successful, negative errno code if error
 */
int transport_start();
int broadcast_audio_packets(uint8_t *buffer, size_t size);
int transport_queue_audio_frame(uint32_t frame_no, const uint8_t *buffer, size_t size, bool after_gap);
void transport_queue_vad_flush(void);
void transport_mark_audio_skipped(void);
bool transport_take_audio_skipped(void);
struct bt_conn *get_current_connection();
#if defined(CONFIG_BOOTLOADER_MCUBOOT) || defined(CONFIG_LR_TENANT_AUTH)
// the same with a reference, the caller's to drop, and the count of connections so far
struct bt_conn *lr_conn_ref(atomic_val_t *generation);
#endif
int bt_on();
int bt_off();

/* Bound and paused: nothing is recorded while no phone is bonded or while a phone has paused it. */
uint8_t lr_bt_id(void);
void lr_forget_all(void);
int lr_bond_count(void);
bool lr_paused(void);
bool lr_capturing(void);
void lr_pause(uint32_t s);  // s seconds (0: resume now)
uint32_t lr_pause_left(void);
void lr_cancel_sec_req(void);
void lr_adv_boost(uint32_t ms);  // temporary 100-150 ms connectable adv boost (boot/wake/key tap)
bool lr_adv_up(void);            // CONFIG_BOOTLOADER_MCUBOOT: advertising runs (lr_mcuboot.c's self-check)
void lr_adv_refresh(void);       // re-evaluate connectable adv interval (e.g. Find-My-Recorder start/stop)
extern volatile uint8_t lr_led_paired;  // half-seconds of the green "paired" blinks left

/* CONFIG_LR_POWER_DEBUG: the link dropped and none taken for s seconds (scannable only), then connectable again */
void lr_debug_hold(uint16_t s);
void lr_debug_adv(uint16_t ms);  // advertising while connected or held every ms (0: as released; 0xFFFF: none)

void accel_off();
#endif