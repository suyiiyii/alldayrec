#ifndef LR_STORE_H
#define LR_STORE_H

#include <stdbool.h>
#include <stdint.h>

/*
 * live-record record stream: everything the mic records, as records, written to the SD card and sent to a phone that
 * follows it, the same bytes at the same file and offset. The device has no clock; the mic does: frame n of a boot was
 * captured 10 ms after frame n-1, so a frame's time is its boot's nearest sync record (frame f was epoch e) +
 * (n - f) * 10 ms. The phone is the clock: its TIME writes become the 'T' records.
 *
 * Files: /SD:/LR/BBBBSSSS.BIN (hex boot number, segment). A segment ends at 16 MB (while the card takes the stream,
 * NAND 4 MB and SPI NOR 256 KB: their rings overwrite whole files), at a reboot, where the card could not take the
 * stream (no card, full, a failed write; a failed card is tried again every minute), and where phone mode ends (below):
 * a file on the card is always the start of the stream's file of that name. Boot 0: there was no card at boot to count
 * boots on; its first segment number is random, so two such boots do not share file
 * names. Records, little endian:
 *   'A' count:u8 first_frame:u32  then count x (len:u8 opus[len])   consecutive frames first_frame, +1, ... (<= 10)
 *   'T' frame:u32 epoch_ms:u64                                      the phone said frame `frame` was at epoch_ms
 * Finished records gather in RAM in batches (CONFIG_LR_STORE_BATCH, ~1 s); the batches go to the card once the queue
 * has room for less than 3 more (each batch with the 16 KB queue, ~8 s with LR-P3's 44 KB) or 10 s after the last
 * write; a power cut loses at most those and the open batch (a crash or watchdog reset keeps the queued ones: the next
 * boot writes them as a file of their own; the open batch, ~1 s, is lost; switching off, low battery and an update
 * write them all first). A file cut short by power loss ends in a partial record: readers stop there.
 *
 * Phone mode (CONFIG_LR_STORE_PHONE, LR-P3): a phone that follows the stream and acks it (ACK) takes it instead of the
 * card. The card's copy of the open file ends there and the card is powered off; the batches stay in RAM until acked,
 * and a READ of them is answered from RAM. When the link goes, LIVE is unsubscribed, no ACK comes for 8 s or RAM is
 * 3/4 full (~9 s not acked), the batches not acked start a new segment, back to back, and the card takes the stream
 * again from there: some of those frames the phone may have had already, under the old file's name. A phone that
 * never acks leaves the card as without it.
 *
 * GATT service 7c3e0000-1a2b-4c5d-8e9f-6c6976657265:
 *   ...01 TIME  write epoch_ms:u64 (phone's clock: on connect, and now and then while connected) -> a 'T' record for the
 *               frame the codec is on, into the stream at once; read -> boot:u16 frame:u32 (the frame now) store:i16
 *               (0: storing; else -errno: -19 no card, -28 card full, -5 a write failed; -16 debug card off / legacy) free_kb:u32
 *               total_kb:u32 resetreas:u32 (the last reset's cause) fault_reason:u32 fault_pc:u32 (a crash before it;
 *               0: none) dropped:u32 (frames that never reached the store this boot) append_max_ms:u16 (slowest write)
 *               usb_diag:4 x i16 bonds:u8 (phones bonded; 0: unbound, not recording) pause_left_s:u32 (0: recording)
 *               charge:u8 (lr_power.h) features:u8 (bit 0: ACK taken, phone mode; older firmware: no such byte;
 *               bits 1-3: the card, 0 older firmware, 1 takes the stream (or full, busy), 2 none answers, 3 it answers and
 *               fails, 4 no file system: FORMAT takes it, 5 being formatted, 6 does not mount but shows a volume:
 *               GPT, or a FAT/exFAT volume FatFs cannot take; never formatted) card_kb:u32 (the card's size as it
 *               answered, file system or not; 0: none answered) mic_gain:i8 (the mic's PDM gain in force, half dB: 0
 *               the default 0x28, -40..40 = -20..+20 dB on the module's own; older firmware: no such byte)
 *               gain_flags:u8 (bit 0: that gain is not the one NVS keeps, the next boot would not take it: its save
 *               still to come, when the system workqueue gets to it, or failed (event GAIN x 1), or NVS's record was bad at boot
 *               (GAIN x 2, the default in force); a GAIN of the same value saves it again)
 *               avg_mv:u16 (bytes 55-56 LE, filtered battery voltage in mV; 0 before first sample; older firmware: 55 B)
 *               raw_mv:u16 (bytes 57-58 LE, latest unfiltered SAADC reading in mV; 0 before first sample)
 *   ...02 CTRL  write commands, notify replies:
 *               0x01 LIST                -> 0x81 file:u32 size:u32 per file (the open one too, with what the stream
 *                                           has finished), then 0x80 err:i8 open:u32 (the file the stream goes on in)
 *               0x02 READ file:u32 offset:u32 -> DATA notifications, then 0x82 file:u32 end:u32; the open file up to
 *                                           what the stream has finished when the READ starts
 *               0x03 STOP
 *               0x04 DELETE file:u32     -> 0x84 file:u32 status:i8 (the open file is refused: -16)
 *               0x05 FORGET              -> 0x85 n:u32: every bonded phone but this one is forgotten
 *               0x05 0x01 FORGET all     -> 0x85 n:u32, then this phone is forgotten too and the link goes (unbinding)
 *               0x06 USB_DISK on:u8      -> 0x86 on:u32 status:i8: retired; always answers -ENOTSUP
 *               0x07 LOG from:u32        -> DATA notifications seq:u32 + records (seq, seq+1, ...; 16 B each, lr_log.h)
 *                                           for every logged event from seq `from` on, then 0x87 next:u32, the seq
 *                                           the next event will get: ask from there next time
 *               0x08 ACK file:u32 offset:u32  the phone has stored `file` up to `offset`, all of it; of other files
 *                                           it says nothing (every ~5 s while it follows; features bit 0 only). Taken
 *                                           at once, a READ going on goes on. No reply: the write's response
 *               0x09 FORMAT code:u32     -> 0x89 total_kb:u32 status:i8: a card with no file system (features
 *                                           card 4) made FAT32 (up to 32 GB) or exFAT and recorded to; code:
 *                                           card_kb as TIME read it.
 *                                           Tens of seconds. -17 it has a file system (card 1 or 6: never formatted), -22 a wrong
 *                                           code, -19 no card answers, -5 the format or the mount after it failed
 *               0x20 PAUSE s:u32         nothing kept for s seconds (frames still counted), then recording again by
 *                                           itself; 0 resumes now; a reset resumes too. No reply: the write's response
 *               0x21 GAIN g:u8           the mic's PDM gain (GAINL = GAINR): 0x28 0 dB, 0.5 dB a step, 0x00 -20 dB
 *                                           .. 0x50 +20 dB; into the running mic at once (no restart: the frame
 *                                           clock goes on), event GAIN; then kept in NVS, every boot starts with
 *                                           it. TIME's mic_gain says it, gain_flags bit 0 while not kept. No reply:
 *                                           the write's response once it is in force (not yet kept), an ATT error
 *                                           0x13 past 0x50 or not 2 bytes (the gain unchanged)
 *               0x22 FIND [s:u8]         buzzer triple-beep + alternating red/green flashes for s seconds (empty: 30 s,
 *                                           0: stop now, clamped to 60 s). Recording continues uninterrupted; SW1 press
 *                                           silences immediately. No reply: the write's response
 *   ...03 DATA  notify offset:u32 bytes...                 (READ)
 *   ...04 LIVE  notify file:u32 offset:u32 bytes...        each record as it enters the stream, while subscribed;
 *               a gap in the offsets (not subscribed, the link busy or gone) is the phone's to READ. Subscribing
 *               starts a new file (when the open one has anything): the phone gets it from offset 0, and all before
 *               it is in closed files to READ alongside
 *   ...05 FIND  write [s:u8]             unauthenticated identify / find trigger (no pairing required; empty: 3 s,
 *                                           0: stop now, clamped to 10 s on unencrypted links with 3 s cooldown,
 *                                           up to 60 s on encrypted links). Cancels deferred security request on
 *                                           unencrypted writes so a scan-list identify never pops a pairing dialog.
 *                                           With CONFIG_LR_TENANT_AUTH, unauthenticated writes are allowed only while
 *                                           UNBOUND; BOUND and REBIND_PENDING reject them with AUTHORIZATION
 *   ...06 AUTH, ...07 AUTH_SECURE  CONFIG_LR_TENANT_AUTH (R2C) only: the phone's tenant, proved on every connection before
 *                                           any of the above (and FIND once bound or claimed) answers (lr_auth.h)
 * All but battery and device info need an encrypted (bonded) link; see pairing in transport.c. Nothing is recorded
 * while no phone is bonded or while paused (transport.c): no records, the frame numbers skip that time. The scan
 * response's manufacturer data (0xFFFF) carries the state byte.
 * file = boot << 16 | segment.
 */

struct bt_conn;

int lr_store_init(void);
/* One encoded frame, numbered by the codec since boot; called with the SD mutex held. after_gap: frames before it were
 * left out on purpose (unbound, paused, VAD), not lost. */
void lr_store_frame(uint32_t frame_no, const uint8_t *data, uint16_t len, bool after_gap);
#if defined(CONFIG_LR_OFFLINE_VAD) && !defined(CONFIG_LR_PRECODEC_VAD)
void lr_store_frame_vad(uint32_t frame_no, const uint8_t *data, uint16_t len, bool after_gap,
                        uint16_t mad, uint16_t peak);
#endif
/* True while a connected phone is subscribed to LIVE notifications (used by pre-codec VAD). */
bool lr_store_live_following(void);
/* Close and flush any open record after VAD transitions OPEN -> SILENT or completes a keepalive burst. */
void lr_store_vad_flush(void);

/* BLE connection parameter state hooks (transport.c -> lr_store.c link_param.h). */
void lr_link_connected(struct bt_conn *conn, uint16_t interval, uint16_t latency, uint16_t timeout);
void lr_link_disconnected(void);
void lr_link_security(struct bt_conn *conn, bool secure);
void lr_link_param_updated(struct bt_conn *conn, uint16_t interval, uint16_t latency, uint16_t timeout);
void lr_link_dfu(struct bt_conn *conn, bool active);

/* Before a reset: write out the open record and unmount. A card reset mid-command stays dead until power-off. A card
 * stuck in a write is left as it is after 5 s: the reset goes ahead (APPEND_ERR x 2, -EDEADLK). */
void lr_store_shutdown(void);
/* 0 while the card takes the stream, else why not: -ENODEV no card, -ENOSPC full, -EBUSY debug card off, or the error
 * that failed it (the one-LED status; the scan response) */
int lr_store_err(void);

#endif
