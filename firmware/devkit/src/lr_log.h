#ifndef LR_LOG_H
#define LR_LOG_H

#include <stdbool.h>
#include <stdint.h>

/*
 * live-record event log, the recorder's black box: what happened before a fault, kept in the chip's own flash (not
 * on the SD card, whose faults it records) and read over BLE (CTRL 0x07 LOG, lr_store.h).
 *
 * A record, 16 B little endian:  boot:u16 t:u32 code:u8 x:u8 a:u32 b:u32
 *   boot  this log's boot count (each start of the firmware, whatever the card says)
 *   t     the codec frame the event happened at, the audio's clock (10 ms a frame, put on the wall clock by the boot's
 *         TIME events); before the codec's first frame code has bit 7 (LR_UPTIME) set and t is uptime ms
 *   code, x, a, b  the event and its arguments:
 *     1 BOOT        x battery mV / 20, a RESETREAS (why the last boot ended), b firmware hash (lr.sh's rev; bit 28 dirty)
 *     2 FAULT       a reason, b PC of the crash that ended the previous boot
 *     3 MOUNT       x try, a error: one per SD mount try at boot; x 0: a failed card tried again (lr_store.c retry_card),
 *                   when it mounts, and when a try from scratch (after an SD_RESET) fails
 *     4 STORE       a the audio's boot number (file names BBBBSSSS), b free KB: the offline store is up; x bit 0: the
 *                   card's BOOT did not read back (2 bytes), bit 1: the new count did not write to it, bit 2: a count
 *                   on the card (BOOT, a file name) too far past the chip's own to be real was left out
 *     5 SLOW        a ms, b bytes: an SD append slower than 1000 ms
 *     6 APPEND_ERR  a error, b bytes: the first failed SD append of a run; x 0 the write, 1 the card writer behind
 *                   (-EAGAIN, the rest of the segment to LIVE only), 2 a restart with the card stuck in a write
 *                   (-EDEADLK), 3 the file's length on the card (fs_sync, or fs_close with b the file's bytes)
 *     7 CARD_FULL   x 1 recording stopped / 0 resumed, a free KB
 *     8 USB_DISK    (retired) x 1 card lent to USB / 0 back, a error, b (back) why: 1 the phone, 2 unplugged, 3 idle
 *     9 CONNECT     a interval (1.25 ms) | latency << 16, b supervision timeout (10 ms)
 *    10 DISCONNECT  x HCI reason
 *    11 PARAM       a interval | latency << 16, b timeout: connection parameters changed
 *    12 MTU         x 0: ATT MTU, 1: link data length; a tx, b rx
 *    13 PHY         a tx PHY, b rx PHY (1: 1M, 2: 2M, 4: coded)
 *    14 TIME        a | b << 32: epoch ms the phone said frame t was at
 *    15 SECURITY    x level, a error
 *    16 PAIRED      x bonded
 *    17 PAIR_FAIL   x reason (enum bt_security_err)
 *    18 FORGET      x 0: a phone asked (FORGET), 1: a stale bond dropped; a bonds removed
 *    19 DROPPED     a frames lost on the way to the card (the mic's 1 s ring full, mic_ring.h; the TX queue full), b this
 *                   boot's total; x the gaps a's frames were in: those in one second of audio with nothing else logged
 *                   between are one record (255: more; 0: firmware older than this field, one record a gap)
 *    20 SEGMENT     a the new open file (boot << 16 | segment)
 *    21 DFU         x GPREGRET: 0x57 UF2 bootloader, 0xA8 OTA bootloader. With MCUboot (lr_mcuboot.c) x LR_DFU_*: 1 an
 *                   image upload began, 2 it ended early (b an error: no SMP service at all this boot), 3 all of it
 *                   received, 4 a restart asked for over SMP (b an error: forced, the recording not closed in time),
 *                   5 this boot's image is on trial, 6 it confirmed itself (b 0, else the error), 7 a test build
 *                   (LR_MCUBOOT_TEST_NO_CONFIRM) that would have
 *    22 HEARTBEAT   x battery mV / 20, a free card KB, b frames dropped this boot (every 10 min)
 *    23 STACKS      a codec << 16 | pusher, b store << 16 | BT RX: bytes of stack never used (0xFFFF: no thread);
 *                   x 1: a the card writer << 16 | the system workqueue (switch, low battery, 1200 bps touch)
 *    24 SD_RESET    a R1 to CMD12, b R1 to CMD0 (0x01: idle) of the SPI reset before the first mount, and before each
 *                   try from scratch of a failed card
 *    25 SD_WRITES   the card appends of the last 10 minutes, by the first append after them: x how many took over
 *                   200 ms (over 1000 ms each a SLOW too), a ms all took (bits 0-19) | the slowest's ms << 20, b how
 *                   many took under 20 ms | 20-49 ms << 10 | 50-200 ms << 20; every field saturates
 *    26 READ        a READ's end (one that sent anything): x connection interval then (1.25 ms, 255: longer),
 *                   a bytes sent, b ms it took (bits 0-21) | bytes a DATA notification carries << 22
 *    27 READ_TIME   that READ's ms on the card (a: open, seek, fs_read) and in notify (b: sending, waiting for a TX
 *                   buffer); the rest of READ's ms is the SD mutex (recording's appends) and the open file's write-out
 *    28 SWITCH      LR-P3's slide switch (lr_switch.c), each position held 0.5 s: x 1 on / 0 off, a what follows:
 *                   0 recording, 1 System OFF (up on USB, the cable gone), 2 up on USB, not recording, 3 a restart
 *                   (switched while running or up on USB). A boot that finds it off, or not on for 0.5 s within 3 s,
 *                   goes to System OFF with no SWITCH: its BOOT is the only record. The wake from System OFF is the
 *                   next BOOT's RESETREAS (OFF: the switch, VBUS: USB). LR-N5-S's key: b of a 1, the battery mV
 *                   (under CONFIG_LR_SWITCH_KEY_OFF_MV parked, not System OFF)
 *    29 POWER       power (lr_power.c): x battery mV / 20 (LR-P3: VDDH), a 0: once a minute on battery (LR-P3), 1: the
 *                   chip's power-fail warning (LR-P3: VDDH under 3.3 V or VDD under 2.8 V; x 0, not measured in the
 *                   interrupt), 2: low battery, recording ended, System OFF next until USB (or LR-P3's switch) wakes it
 *                   (CONFIG_LR_PARK: parked in System ON, also until charging or 3.6 V), 3: the park's end, just
 *                   before its restart (CONFIG_LR_PARK; the wake's RESETREAS is SREQ): b seconds parked (bits 0-27,
 *                   saturating) | what woke it << 28 (lr_power.h LR_WAKE_*: 1 the switch, 2 USB, 4 charging, 8 the
 *                   battery back at 3.6 V; several at once possible), x the battery only with 8, else 0. b with a 0
 *                   on a board with CHRG (LR-N4/R2C): 0x100 | its level (0 charging, 1 not); on USB also
 *                   bit 9 (0x200) | debounced lr_charge() << 10 (logged every 5 min and on charge state changes)
 *    30 LIVE_LOST   a records, b bytes left out of LIVE; on the card all the same, the phone READs them. x 0: in a
 *                   row, its queue full (the link stalled), by the next one that goes; x 1: queued, then lost
 *                   to the link (gone, or the phone unsubscribed; a record cut short counts whole), once the queue is
 *                   empty
 *    31 HEALTH      the mic and the chip over the last 10 minutes, with HEARTBEAT: x die temperature (°C, signed),
 *                   a ms of all-zero 10 ms frames from the mic (bits 0-19) | PDM errors << 20, b samples at full scale
 *                   (bits 0-23) | the loudest sample after the high-pass >> 7 << 24 (255: full scale); zeros and full
 *                   scale are counted before the high-pass; every field saturates
 *    32 CARD_ID     the card's CID at each mount (no serial number): x manufacturer ID, a product name characters 1-4
 *                   (the first in bits 0-7), b its 5th | OEM ID << 8 (two characters, the first in bits 8-15) |
 *                   product revision << 24 (BCD n.m)
 *    33 CARD_SIZE   with CARD_ID: x CSD structure (0: SDSC, 1: SDHC/SDXC), a 512 B sectors, b manufacture date from the
 *                   CID (years since 2000 << 4 | month)
 *    34 SD_ERRORS   the SD driver's failed tries in the last 10 minutes, with SD_WRITES, only when there were any: x
 *                   transfers tried again (SPI NOR: sectors that read back wrong and were written again), a CRC
 *                   errors (bits 0-15) | timeouts << 16 (no answer, or busy past its deadline), b of those timeouts
 *                   the busy ones (bits 0-15) | other errors << 16 (an error token or R1); every field saturates
 *    35 PHONE       phone mode (lr_store.c): x 0 a phone that acks took the stream, the card left alone from here, a
 *                   bytes the stream was past its ACK; x 1-4, 6 back to the card, a bytes not acked, written as a new
 *                   file (the SEGMENT before it), b ms since the last ACK (bits 0-15) | the most KB not acked in that
 *                   time << 16; why: 1 the link gone or LIVE unsubscribed, 2 no ACK for 8 s, 3 3/4 of the RAM ring not
 *                   acked, 4 a restart or the card lent to USB, 6 the card did not come back on. x 5: at boot, a bytes
 *                   a crash or watchdog reset left in RAM, written to the card as file b
 *    36 FORMAT      FORMAT (lr_store.c): a card with no file system made FAT32 (up to 32 GB) or exFAT; x 0 done,
 *                   else the error (positive errno: 17 it mounted after all, never formatted; 19 it did not answer; 5
 *                   the format failed), a its 512 B sectors, b ms it took
 *    37 NVS_FAIL    NAND boards (nand_card.c): NVS twice did not take the block an erase was about to begin on, erased
 *                   all the same (that erase cut short would leave the block kept, the uploaded pointer held); the first
 *                   of a boot only, a erases so
 *    38 GAIN        the mic's PDM gain (mic_gain.c), register codes (0x28 0 dB, 0.5 dB a step, 0x00 -20 .. 0x50 +20 dB):
 *                   x 0 CTRL GAIN changed it, a the old code, b the new; t is the codec's frame when the registers
 *                   were written, not the first sample at the new gain: the mic ring may hold up to 1 s of frames
 *                   taken before (mic_ring.h), and when the registers take it is not measured; x 1 NVS did not take
 *                   it, a the error, b the code in force not kept (the next boot takes NVS's); x 2 at boot NVS's
 *                   record failed its check, the default in force: a its length, b its first 4 bytes (one each boot
 *                   until a GAIN writes it again)
 *    39 AUTH        R2C's handshake (lr_auth.h), b the owner's state after (0 unbound, 1 bound, 2 rebind pending,
 *                   3 erasing): x 0 let in, a the outcome (0 as before, 1 claimed, 2 back, recordings kept, 3 another
 *                   tenant's, erased); else x the ERROR's status and a the message it answered. At boot: x 11 a 0 the
 *                   owner's record did not read (b the error); a 5 an erase taken up again
 *
 * Each record has a sequence number, one more than the last, across boots: a reader asks for those from the last
 * it has. Records gather in RAM (__noinit: a crash or watchdog reset keeps them for the next boot) and go to flash
 * in batches, one FCB entry (seq:u32 of the first, then the records) per batch, in the 16 KB lr_log partition below
 * the bootloader: ~1000 records. Errors, a boot and a reset into the bootloader are written at once, the rest when
 * half the RAM batch is full or every 5 minutes.
 */

enum {
    LR_BOOT = 1, LR_FAULT, LR_MOUNT, LR_STORE, LR_SLOW, LR_APPEND_ERR, LR_CARD_FULL, LR_USB_DISK, LR_CONNECT,
    LR_DISCONNECT, LR_PARAM, LR_MTU, LR_PHY, LR_TIME, LR_SECURITY, LR_PAIRED, LR_PAIR_FAIL, LR_FORGET, LR_DROPPED,
    LR_SEGMENT, LR_DFU, LR_HEARTBEAT, LR_STACKS, LR_SD_RESET, LR_SD_WRITES, LR_READ, LR_READ_TIME, LR_SWITCH,
    LR_POWER, LR_LIVE_LOST, LR_HEALTH, LR_CARD_ID, LR_CARD_SIZE, LR_SD_ERRORS, LR_PHONE, LR_FORMAT, LR_NVS_FAIL,
    LR_GAIN, LR_AUTH,
    LR_UPTIME = 0x80,
};

enum {  // LR_DFU's x on the boards with MCUboot
    LR_DFU_START = 1, LR_DFU_STOP, LR_DFU_RECEIVED, LR_DFU_RESET, LR_DFU_TRIAL, LR_DFU_CONFIRMED, LR_DFU_HELD,
};

/* Find where the flash log ends, write what the last boot left in RAM, log this boot. Battery up first. */
int lr_log_init(void);
/* Any thread; never blocks. */
void lr_log(uint8_t code, uint8_t x, uint32_t a, uint32_t b);
/* This boot's count in the log (the chip's flash: a card swapped or lost does not reset it). After lr_log_init. */
uint16_t lr_log_boot(void);
/* Into the bootloader (GPREGRET 0x57 UF2, 0xA8 OTA), the log written first. */
void lr_log_reset(uint8_t gpregret);
/* The RAM batch to flash now, on this thread: before a reset or System OFF. */
void lr_log_sync(void);
/* No more heartbeats or 5-minute flushes: parked (lr_power.c), a heartbeat every 10 min would take the log round in a
 * day and with it the records of why it parked. Records still come and flush at the restart (lr_log_init). */
void lr_log_stop(void);
/* Everything from seq `from` on, to send() at most max records at a time (consecutive seqs, read into buf); stops
 * when send() returns false. Returns the seq the next record will get. */
uint32_t lr_log_read(uint32_t from, uint8_t *buf, uint16_t max,
                     bool (*send)(uint32_t seq, uint16_t n, void *arg), void *arg);

#endif
