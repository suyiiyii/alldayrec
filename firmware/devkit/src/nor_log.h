#ifndef NOR_LOG_H
#define NOR_LOG_H

#include <stdbool.h>
#include <stdint.h>

/*
 * The record stream's files as a self-delimiting ring log on a bare SPI NOR flash
 * (GD25Q64ESIG 8 MB / W25Q128JVSIQ 16 MB). Plain C: the chip comes in through nor_ops
 * (nor_card.c on the board, a simulated chip in test/nor_check.c).
 *
 * Each 4 KB sector holds one chunk of one file:
 *   - Bytes [0..23]:   24 B header (written LAST as an atomic commit after payload):
 *                      magic "LRN1", seq, file, off, len, hcrc (CRC-16 of bytes 0..17),
 *                      dcrc (CRC-32 of payload bytes 24..24+len).
 *   - Bytes [24..4095]: up to 4072 B of payload (written FIRST in 256 B page chunks).
 *
 * Frontier invariant: at least one sector immediately ahead of the newest committed sector
 * is erased before committing the current sector, so the ring is always self-delimiting
 * without any NVS writes per erase. Only the uploaded pointer (up) is saved in NVS on delete.
 */
#define NOR_SECTOR      4096u
#define NOR_HDR         24u
#define NOR_DATA        (NOR_SECTOR - NOR_HDR)  /* 4072 B payload per 4 KB sector */
#define NOR_MAX_SECTORS 4096u                   /* up to 16 MB (W25Q128); 8 MB GD25Q64 = 2048 */
#define NOR_MAX_FILES   256
#define NOR_BLOCK       65536u                  /* nor_wipe()'s erase unit */

struct nor_ops {
    /* Read n bytes starting at byte address addr; return 0 or negative errno. */
    int (*read)(uint32_t addr, void *buf, uint32_t n);
    /* Program n bytes starting at byte address addr (driver splits across 256 B page boundaries). */
    int (*program)(uint32_t addr, const void *buf, uint32_t n);
    /* Erase one 4 KB sector (sector index 0..nsectors-1). */
    int (*erase)(uint32_t sector);
    /* Erase the NOR_BLOCK at byte address addr: nor_wipe() only. */
    int (*erase_block)(uint32_t addr);
};

enum { NOR_CRC, NOR_FAILS, NOR_TIMEOUTS, NOR_LOST, NOR_REWRITES, NOR_ERR_N };
extern uint32_t nor_err[NOR_ERR_N];

/* Scan nsectors sectors and recover state; up = highest uploaded/deleted file ID from NVS (0 = none). */
int nor_mount(const struct nor_ops *ops, uint32_t nsectors, uint32_t up);
/* Append n bytes onto the end of file (newest file, or a new file > newest). Returns n or < 0. */
int nor_append(uint32_t file, const void *d, uint32_t n);
/* Flush the buffered open sector to NOR flash. */
int nor_flush(void);
/* Read up to n bytes of file starting at off. Returns bytes read, 0 at EOF, -ENOENT, or -EIO. */
int nor_read(uint32_t file, uint32_t off, void *d, uint32_t n);
/* Delete file from the list (phone confirmed upload). *moved = true when nor_up() advanced. */
int nor_delete(uint32_t file, bool *moved);
uint32_t nor_up(void);
/* Listed files, oldest first. */
int nor_files(void);
void nor_file(int i, uint32_t *file, uint32_t *size);
/* Total usable payload bytes and currently used bytes of non-deleted files. */
uint64_t nor_total(void);
uint64_t nor_used(void);

/* Not the log's: the whole chip, whatever is on it, unmounted; work a buffer of len bytes.
 * nor_wipe erases all of it and reads it back, each block up to NOR_WIPE_TRIES times: 0, or the error it ended at.
 * nor_blank: 0 if n bytes from addr are all erased, 1 if not, < 0 not read. */
#define NOR_WIPE_TRIES 3
int nor_wipe(const struct nor_ops *o, uint32_t nsec, uint8_t *work, uint32_t len);
int nor_blank(const struct nor_ops *o, uint32_t addr, uint32_t n, uint8_t *work, uint32_t len);

#endif
