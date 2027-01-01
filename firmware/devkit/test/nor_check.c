// Host check of the SPI NOR ring log (src/nor_log.c) on a strict simulated GD25Q64 / W25Q128:
// enforces NOR 1->0 bit programming rules (no 0->1 without 4 KB erase), tests basic R/W,
// partial mid-file flushes, multi-wrap ring eviction, DELETE & persisted up pointer,
// power cuts at EVERY erase/program op (torn erase, torn payload, torn header),
// transient & permanent SPI bit-flips, and realistic lr_store.c batch workloads.
//   cc -O1 -Wall -Wextra -Werror -fsanitize=address,undefined -o /tmp/nor_check test/nor_check.c && /tmp/nor_check

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../src/nor_log.c"

#define SIM_MAX_SECS 300
static uint32_t sim_nsecs = 16;
static uint8_t mem[SIM_MAX_SECS * NOR_SECTOR];
static uint32_t erase_cnt[SIM_MAX_SECS];
static long ops_n;
static long cut_at = -1;
static int cut_mode = 0; /* 0=half-done, 1=garbage-erase, 2=bad-payload-crc */
static bool dead;
static int glitch_reads_left;
static uint32_t glitch_addr = INV;
static long skip_page_at, skip_page_n; /* the skip_page_at-th page program from now on is ignored, and the next n-1 */
static long skip_hdr_n;                /* the next n header programs are ignored */
static uint8_t stuck_zero;             /* and these bits come out 0 in its first byte instead, when set */

static void sim_reset(uint32_t nsec)
{
    assert(nsec <= SIM_MAX_SECS);
    sim_nsecs = nsec;
    memset(mem, 0xFF, nsec * NOR_SECTOR);
    memset(erase_cnt, 0, sizeof(erase_cnt));
    memset(nor_err, 0, sizeof(nor_err));
    ops_n = 0;
    cut_at = -1;
    cut_mode = 0;
    dead = false;
    glitch_reads_left = 0;
    glitch_addr = INV;
    skip_page_at = skip_page_n = skip_hdr_n = 0;
    stuck_zero = 0;
}

static bool hit_cut(void)
{
    if (dead) return false;
    ops_n++;
    if (cut_at >= 0 && ops_n == cut_at) {
        dead = true;
        return true;
    }
    return false;
}

static int sim_read(uint32_t addr, void *buf, uint32_t n)
{
    assert(addr + n <= sim_nsecs * NOR_SECTOR);
    if (dead) return -EIO;
    memcpy(buf, mem + addr, n);
    if (glitch_reads_left > 0 && (glitch_addr == INV || (addr <= glitch_addr && glitch_addr < addr + n))) {
        glitch_reads_left--;
        uint32_t off = (glitch_addr == INV) ? 0 : (glitch_addr - addr);
        ((uint8_t *)buf)[off] ^= 0x04;
    }
    return 0;
}

static int sim_program(uint32_t addr, const void *buf, uint32_t n)
{
    assert(addr + n <= sim_nsecs * NOR_SECTOR);
    if (dead) return -EIO;
    if (n == NOR_HDR && skip_hdr_n > 0) {
        skip_hdr_n--;
        return 0;
    }
    bool torn = hit_cut();
    const uint8_t *src = (const uint8_t *)buf;
    uint32_t limit = torn ? (n / 2) : n;
    for (uint32_t i = 0; i < limit; i++) {
        if ((i == 0 || (addr + i) % 256 == 0) && skip_page_n > 0 && --skip_page_at <= 0) {
            skip_page_n--;
            mem[addr + i] &= (uint8_t)~stuck_zero;
            i += 255 - (addr + i) % 256;
            continue;
        }
        /* Strict SPI NOR physics: a bit may only transition 1 -> 0 without an erase! */
        assert((mem[addr + i] & src[i]) == src[i]);
        mem[addr + i] &= src[i];
    }
    if (torn) {
        if (cut_mode == 2 && limit < n) {
            /* Simulate partial bit fade on remaining bytes */
            mem[addr + limit] &= 0x55;
        }
        return -EIO;
    }
    return 0;
}

static int sim_erase(uint32_t sec)
{
    assert(sec < sim_nsecs);
    if (dead) return -EIO;
    bool torn = hit_cut();
    erase_cnt[sec]++;
    if (torn) {
        if (cut_mode == 1) {
            /* Half-erased garbage */
            for (uint32_t i = 0; i < NOR_SECTOR; i += 2) {
                mem[sec * NOR_SECTOR + i] = 0xFF;
            }
        } else {
            memset(mem + sec * NOR_SECTOR, 0xFF, NOR_SECTOR / 2);
        }
        return -EIO;
    }
    memset(mem + sec * NOR_SECTOR, 0xFF, NOR_SECTOR);
    return 0;
}

static int stuck_block = -1, block_erases;  /* a block that keeps a bit at 0 for stuck_times erases */
static int stuck_times;

static int sim_erase_block(uint32_t addr)
{
    assert(addr % NOR_BLOCK == 0 && addr + NOR_BLOCK <= sim_nsecs * NOR_SECTOR);
    if (dead) return -EIO;
    bool torn = hit_cut();
    block_erases++;
    memset(mem + addr, 0xFF, torn ? NOR_BLOCK / 2 : NOR_BLOCK);
    if ((int)(addr / NOR_BLOCK) == stuck_block && stuck_times > 0) {
        stuck_times--;
        mem[addr + NOR_BLOCK - 1] = 0xFE;
    }
    return torn ? -EIO : 0;
}

static const struct nor_ops sim_ops = {sim_read, sim_program, sim_erase, sim_erase_block};

static void fill_pattern(uint8_t *buf, uint32_t file, uint32_t off, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++) {
        uint32_t v = (file * 2654435761u) ^ ((off + i) * 40503u);
        buf[i] = (uint8_t)((v >> 8) ^ (v & 0xFF));
    }
}

static void verify_file_exact(uint32_t file, uint32_t expected_size)
{
    uint8_t got[4096], exp[4096];
    uint32_t off = 0;
    while (off < expected_size) {
        uint32_t want = (off % 3 == 0) ? 777 : 4096;
        int r = nor_read(file, off, got, want);
        assert(r > 0);
        assert(off + (uint32_t)r <= expected_size);
        fill_pattern(exp, file, off, (uint32_t)r);
        assert(memcmp(got, exp, (size_t)r) == 0);
        off += (uint32_t)r;
    }
    assert(nor_read(file, expected_size, got, 16) == 0);
}

static void test_basic_rw_and_remount(void)
{
    sim_reset(16);
    assert(nor_mount(&sim_ops, 16, 0) == 0);
    assert(nor_files() == 0);
    assert(nor_total() == 15ull * NOR_DATA);

    uint32_t sizes[] = {13, NOR_DATA, NOR_DATA + 1, 15000, 300};
    for (int i = 0; i < 5; i++) {
        uint32_t fid = 0x00010000u + (uint32_t)i;
        uint8_t *buf = malloc(sizes[i]);
        fill_pattern(buf, fid, 0, sizes[i]);
        assert(nor_append(fid, buf, sizes[i]) == (int)sizes[i]);
        /* Read before flush (including RAM-buffered tail!) */
        verify_file_exact(fid, sizes[i]);
        assert(nor_flush() == 0);
        free(buf);
    }

    assert(nor_files() == 5);
    for (int i = 0; i < 5; i++) {
        uint32_t f, s;
        nor_file(i, &f, &s);
        assert(f == 0x00010000u + (uint32_t)i);
        assert(s == sizes[i]);
        verify_file_exact(f, s);
    }

    /* Remount from flash and verify 100% byte-for-byte persistence */
    assert(nor_mount(&sim_ops, 16, 0) == 0);
    assert(nor_files() == 5);
    for (int i = 0; i < 5; i++) {
        uint32_t f, s;
        nor_file(i, &f, &s);
        assert(f == 0x00010000u + (uint32_t)i);
        assert(s == sizes[i]);
        verify_file_exact(f, s);
    }
    printf("PASS test_basic_rw_and_remount\n");
}

static void test_partial_mid_file_flushes(void)
{
    sim_reset(16);
    assert(nor_mount(&sim_ops, 16, 0) == 0);
    uint32_t fid = 0x00020001u;
    uint32_t chunks[] = {100, 500, 4072, 17, 2500, 999};
    uint32_t total = 0;
    for (int i = 0; i < 6; i++) {
        uint8_t *buf = malloc(chunks[i]);
        fill_pattern(buf, fid, total, chunks[i]);
        assert(nor_append(fid, buf, chunks[i]) == (int)chunks[i]);
        assert(nor_flush() == 0);
        total += chunks[i];
        free(buf);
    }
    verify_file_exact(fid, total);
    assert(nor_mount(&sim_ops, 16, 0) == 0);
    assert(nor_files() == 1);
    verify_file_exact(fid, total);
    printf("PASS test_partial_mid_file_flushes\n");
}

static void test_wrap_around_and_eviction(void)
{
    sim_reset(16); /* 15 usable sectors = ~61 KB */
    assert(nor_mount(&sim_ops, 16, 0) == 0);
    /* Write 30 files x 9000 B (~270 KB = >4 full chip wraps!) */
    uint8_t buf[9000];
    for (uint32_t i = 1; i <= 30; i++) {
        uint32_t fid = 0x00030000u + i;
        fill_pattern(buf, fid, 0, sizeof(buf));
        assert(nor_append(fid, buf, sizeof(buf)) == (int)sizeof(buf));
        assert(nor_flush() == 0);
    }
    assert(nor_err[NOR_LOST] > 0);
    int nf = nor_files();
    assert(nf >= 4 && nf <= 6);
    for (int i = 0; i < nf; i++) {
        uint32_t f, s;
        nor_file(i, &f, &s);
        assert(s == sizeof(buf));
        verify_file_exact(f, s);
    }
    /* Remount and confirm exact same surviving files */
    assert(nor_mount(&sim_ops, 16, 0) == 0);
    assert(nor_files() == nf);
    for (int i = 0; i < nf; i++) {
        uint32_t f, s;
        nor_file(i, &f, &s);
        assert(s == sizeof(buf));
        verify_file_exact(f, s);
    }
    printf("PASS test_wrap_around_and_eviction (surviving=%d files, lost=%u)\n", nf, nor_err[NOR_LOST]);
}

static void test_delete_and_up_pointer(void)
{
    sim_reset(16);
    assert(nor_mount(&sim_ops, 16, 0) == 0);
    uint8_t buf[5000];
    for (uint32_t i = 1; i <= 4; i++) {
        uint32_t fid = 0x00040000u + i;
        fill_pattern(buf, fid, 0, sizeof(buf));
        assert(nor_append(fid, buf, sizeof(buf)) == (int)sizeof(buf));
        if (i < 4) assert(nor_flush() == 0);
    }
    /* File 4 still has unflushed bytes -> delete must return -EBUSY */
    bool moved = false;
    assert(nor_delete(0x00040004u, &moved) == -EBUSY);
    assert(nor_flush() == 0);

    /* Delete file 2 first (not oldest) -> up should NOT move */
    assert(nor_delete(0x00040002u, &moved) == 0);
    assert(!moved);
    assert(nor_up() == 0);
    assert(nor_files() == 3);

    /* Now delete file 1 (oldest) -> up jumps past BOTH 1 and 2! */
    assert(nor_delete(0x00040001u, &moved) == 0);
    assert(moved);
    assert(nor_up() == 0x00040002u);
    assert(nor_files() == 2);

    /* Cannot append to deleted or older file */
    assert(nor_append(0x00040002u, buf, 10) == -EROFS);
    assert(nor_append(0x00040003u, buf, 10) == -EROFS);

    /* Remount with persisted up = 0x00040002u -> only files 3 and 4 remain */
    uint32_t saved_up = nor_up();
    assert(nor_mount(&sim_ops, 16, saved_up) == 0);
    assert(nor_files() == 2);
    uint32_t f0, s0, f1, s1;
    nor_file(0, &f0, &s0);
    nor_file(1, &f1, &s1);
    assert(f0 == 0x00040003u && s0 == sizeof(buf));
    assert(f1 == 0x00040004u && s1 == sizeof(buf));
    verify_file_exact(f0, s0);
    verify_file_exact(f1, s1);
    printf("PASS test_delete_and_up_pointer\n");
}

static void test_power_cut_every_op(void)
{
    /* First run cleanly to count total flash ops across a wrap */
    sim_reset(10);
    assert(nor_mount(&sim_ops, 10, 0) == 0);
    uint8_t buf[6000];
    for (uint32_t i = 1; i <= 8; i++) {
        uint32_t fid = 0x00050000u + i;
        fill_pattern(buf, fid, 0, sizeof(buf));
        assert(nor_append(fid, buf, sizeof(buf)) == (int)sizeof(buf));
        assert(nor_flush() == 0);
    }
    long total_ops = ops_n;
    assert(total_ops > 30);

    for (int mode = 0; mode < 3; mode++) {
        for (long c = 1; c <= total_ops; c++) {
            sim_reset(10);
            cut_at = c;
            cut_mode = mode;
            assert(nor_mount(&sim_ops, 10, 0) == 0);
            for (uint32_t i = 1; i <= 8; i++) {
                uint32_t fid = 0x00050000u + i;
                fill_pattern(buf, fid, 0, sizeof(buf));
                int r = nor_append(fid, buf, sizeof(buf));
                if (r < 0) break;
                if (nor_flush() < 0) break;
            }
            /* Power comes back! Remount must succeed and EVERY listed file must verify byte-for-byte! */
            dead = false;
            cut_at = -1;
            assert(nor_mount(&sim_ops, 10, 0) == 0);
            int nf = nor_files();
            for (int k = 0; k < nf; k++) {
                uint32_t f, s;
                nor_file(k, &f, &s);
                verify_file_exact(f, s);
            }
            /* And we must be able to continue writing a new file cleanly after recovery! */
            uint32_t next_fid = 0x00060000u;
            fill_pattern(buf, next_fid, 0, 5000);
            assert(nor_append(next_fid, buf, 5000) == 5000);
            assert(nor_flush() == 0);
            verify_file_exact(next_fid, 5000);
            assert(nor_mount(&sim_ops, 10, 0) == 0);
            verify_file_exact(next_fid, 5000);
        }
    }
    printf("PASS test_power_cut_every_op (%ld cut points x 3 tear modes = %ld recoveries)\n", total_ops, total_ops * 3);
}

static void test_spi_glitch_and_crc(void)
{
    sim_reset(16);
    assert(nor_mount(&sim_ops, 16, 0) == 0);
    uint8_t buf[3000];
    fill_pattern(buf, 0x00070001u, 0, sizeof(buf));
    assert(nor_append(0x00070001u, buf, sizeof(buf)) == (int)sizeof(buf));
    assert(nor_flush() == 0);

    /* Transient single-read SPI glitch on header during mount -> retry recovers cleanly! */
    glitch_reads_left = 1;
    glitch_addr = 4; /* seq byte in sector 0 */
    assert(nor_mount(&sim_ops, 16, 0) == 0);
    assert(nor_files() == 1);

    /* Transient single-read SPI glitch on payload during read -> retry recovers cleanly! */
    glitch_reads_left = 1;
    glitch_addr = NOR_HDR + 100;
    verify_file_exact(0x00070001u, sizeof(buf));
    assert(nor_err[NOR_CRC] == 0);

    /* Permanent bit flip in NOR flash payload -> CRC32 catches it and returns -EIO! */
    mem[NOR_HDR + 200] ^= 0x80;
    rd_sec = INV;
    uint8_t out[64];
    assert(nor_read(0x00070001u, 0, out, sizeof(out)) == -EIO);
    assert(nor_err[NOR_CRC] == 1);
    printf("PASS test_spi_glitch_and_crc\n");
}

/* The chip skips a page program without an error (R2C, 12-30: 256 B of 0xFF inside a sector, its header valid, the
 * file unreadable past it): whichever of a sector's 17 (16 pages and the header) it is, all of the file reads back,
 * before and after a remount. */
static void test_skipped_page_program(void)
{
    static uint8_t buf[3 * NOR_DATA];
    for (int bits = 0; bits < 2; bits++) {
        for (long at = 1; at <= 3 * 17; at++) {
            sim_reset(16);
            assert(nor_mount(&sim_ops, 16, 0) == 0);
            fill_pattern(buf, 0x00090001u, 0, sizeof(buf));
            skip_page_at = at, skip_page_n = 1, stuck_zero = bits ? 0xFF : 0;
            assert(nor_append(0x00090001u, buf, sizeof(buf)) == (int)sizeof(buf));
            assert(nor_flush() == 0);
            assert(skip_page_n == 0 && nor_err[NOR_REWRITES] == 1 && nor_err[NOR_FAILS] == 0);
            verify_file_exact(0x00090001u, sizeof(buf));
            assert(nor_mount(&sim_ops, 16, 0) == 0 && nor_files() == 1);
            verify_file_exact(0x00090001u, sizeof(buf));
            assert(nor_err[NOR_CRC] == 0);
        }
    }
    printf("PASS test_skipped_page_program\n");
}

/* The next sector's payload or header is missed every time it is tried */
static void miss_all_tries(bool header, long pages)
{
    if (header) {
        skip_hdr_n = WRITE_TRIES;
    } else {
        skip_page_at = 1, skip_page_n = pages * WRITE_TRIES;
    }
}

/* A sector that takes none of its tries is an error and nothing moves on (it had said OK and gone on: mount's walk
 * back stopped at the sector without a header, every file before it -ENOENT; or, its header there and its payload not,
 * the file unreadable past it). What was there before stays, what comes after is written, before and after a remount. */
static void test_write_tries_run_out(void)
{
    enum { A = 0x000A0001u, B, C, D };
    static uint8_t a[NOR_DATA], b[3 * NOR_DATA], c[NOR_DATA + 100], d[NOR_DATA];
    fill_pattern(a, A, 0, sizeof(a));
    fill_pattern(b, B, 0, sizeof(b));
    fill_pattern(c, C, 0, sizeof(c));
    fill_pattern(d, D, 0, sizeof(d));
    for (int header = 0; header < 2; header++) {
        for (int again = 0; again < 2; again++) { /* B goes on after the error, or ends there as lr_store.c has it */
            uint32_t b_size = again ? sizeof(b) : NOR_DATA;
            sim_reset(16);
            assert(nor_mount(&sim_ops, 16, 0) == 0);
            assert(nor_append(A, a, sizeof(a)) == (int)sizeof(a));
            assert(nor_append(B, b, NOR_DATA) == NOR_DATA);

            uint32_t seq = next_seq, sec = wsec;
            miss_all_tries(header, 16);
            assert(nor_append(B, b + NOR_DATA, NOR_DATA) == -EIO);
            assert(skip_page_n == 0 && skip_hdr_n == 0);
            assert(nor_err[NOR_REWRITES] == WRITE_TRIES - 1 && nor_err[NOR_FAILS] == 1);
            assert(next_seq == seq && wsec == sec && !wsec_erased && rd_sec == INV);
            verify_file_exact(A, sizeof(a));
            verify_file_exact(B, NOR_DATA);
            uint8_t past[1];
            assert(nor_read(B, NOR_DATA, past, 1) == 0);

            if (again) {
                assert(nor_append(B, b + NOR_DATA, 2 * NOR_DATA) == 2 * NOR_DATA);
            }
            assert(nor_flush() == 0);

            /* A new file's first sector: no file is left of it, not one of 0 B in the list either */
            miss_all_tries(header, 16);
            assert(nor_append(C, c, NOR_DATA) == -EIO);
            assert(nor_files() == 2 && nor_read(C, 0, past, 1) == -ENOENT);
            assert(nor_append(C, c, sizeof(c)) == (int)sizeof(c));

            /* The open sector's flush: kept in RAM and written with the next one */
            miss_all_tries(header, 1);
            assert(nor_flush() == -EIO && skip_page_n == 0 && skip_hdr_n == 0);
            verify_file_exact(C, sizeof(c));
            assert(nor_append(D, d, sizeof(d)) == (int)sizeof(d));
            assert(nor_flush() == 0 && nor_err[NOR_FAILS] == 3);

            for (int mount = 0; mount < 2; mount++) {
                assert(nor_files() == 4);
                verify_file_exact(A, sizeof(a));
                verify_file_exact(B, b_size);
                verify_file_exact(C, sizeof(c));
                verify_file_exact(D, sizeof(d));
                assert(nor_mount(&sim_ops, 16, 0) == 0);
            }
            assert(nor_err[NOR_CRC] == 0 && nor_err[NOR_LOST] == 0);

            /* Power off right after the error: all before it is there */
            miss_all_tries(header, 16);
            assert(nor_append(D + 1, d, sizeof(d)) == -EIO);
            assert(nor_mount(&sim_ops, 16, 0) == 0 && nor_files() == 4);
            verify_file_exact(A, sizeof(a));
            verify_file_exact(B, b_size);
            verify_file_exact(C, sizeof(c));
            verify_file_exact(D, sizeof(d));
        }
    }
    printf("PASS test_write_tries_run_out\n");
}

/* files[] full: the oldest file goes only once the new one's first sector is written. A new file that never gets there
 * leaves the oldest listed, so a phone's DELETE of the next one does not take the uploaded pointer past it. */
static void test_full_list_keeps_oldest_until_written(void)
{
    enum { N = NOR_MAX_FILES };
    static uint8_t d[NOR_DATA];
    for (int header = 0; header < 2; header++) {
        for (int flushed = 0; flushed < 2; flushed++) { /* the first sector full, or cut short by a flush */
            uint32_t len = flushed ? 100 : NOR_DATA;
            sim_reset(300);
            assert(nor_mount(&sim_ops, 300, 0) == 0);
            for (uint32_t f = 1; f <= N; f++) {
                fill_pattern(d, f, 0, 100);
                assert(nor_append(f, d, 100) == 100 && nor_flush() == 0);
            }
            assert(nor_files() == N && nor_err[NOR_LOST] == 0);

            fill_pattern(d, N + 1, 0, sizeof(d));
            miss_all_tries(header, flushed ? 1 : 16);
            if (flushed) {
                assert(nor_append(N + 1, d, len) == (int)len && nor_flush() == -EIO);
            } else {
                assert(nor_append(N + 1, d, len) == -EIO && nor_files() == N);
            }
            assert(skip_page_n == 0 && skip_hdr_n == 0 && nor_err[NOR_LOST] == 0);
            verify_file_exact(1, 100);

            bool moved = true;
            assert(nor_delete(2, &moved) == 0 && !moved && nor_up() == 0);
            assert(nor_mount(&sim_ops, 300, nor_up()) == 0 && nor_files() == N);
            for (uint32_t f = 1; f <= N; f++) {
                verify_file_exact(f, 100);
            }

            /* One that is written takes the oldest's place, once */
            assert(nor_append(N + 1, d, len) == (int)len && nor_flush() == 0);
            assert(nor_files() == N && nor_err[NOR_LOST] == 1);
            assert(nor_read(1, 0, d, 1) == -ENOENT);
            verify_file_exact(2, 100);
            verify_file_exact(N + 1, len);
        }
    }
    printf("PASS test_full_list_keeps_oldest_until_written\n");
}

static void test_realistic_lr_store_workload(void)
{
    sim_reset(64); /* 256 KB chip, 4096 B batches like lr_store.c */
    uint32_t saved_up = 0;
    assert(nor_mount(&sim_ops, 64, saved_up) == 0);
    uint8_t batch[4096];

    for (uint32_t boot = 1; boot <= 3; boot++) {
        for (uint32_t seg = 0; seg < 6; seg++) {
            uint32_t fid = (boot << 16) | seg;
            uint32_t off = 0;
            for (int b = 0; b < 8; b++) {
                fill_pattern(batch, fid, off, 4096);
                assert(nor_append(fid, batch, 4096) == 4096);
                off += 4096;
            }
            assert(nor_flush() == 0);
            /* Phone syncs and deletes oldest file once > 3 files exist */
            if (nor_files() > 3) {
                uint32_t old_f, old_s;
                nor_file(0, &old_f, &old_s);
                verify_file_exact(old_f, old_s);
                bool moved = false;
                assert(nor_delete(old_f, &moved) == 0);
                if (moved) saved_up = nor_up();
            }
        }
        /* Reboot & remount */
        assert(nor_mount(&sim_ops, 64, saved_up) == 0);
        for (int i = 0; i < nor_files(); i++) {
            uint32_t f, s;
            nor_file(i, &f, &s);
            verify_file_exact(f, s);
        }
    }
    printf("PASS test_realistic_lr_store_workload (files=%d, up=0x%08X, lost=%u)\n",
           nor_files(), saved_up, nor_err[NOR_LOST]);
}

/* nor_wipe: every byte of the chip, blocks outside the log too, the last byte looked at; cut short at every block and
 * begun again; a block that comes clean late, and one that never does */
static void test_wipe(void)
{
    static uint8_t work[4096];
    for (int cut = 1; cut <= 5; cut++) {
        sim_reset(64);  /* 4 blocks */
        memset(mem, 0x5A, 64 * NOR_SECTOR);
        cut_at = cut;
        int err = nor_wipe(&sim_ops, 64, work, sizeof(work));
        assert(!err == (cut == 5));
        dead = false, cut_at = -1;
        assert(cut == 5 || nor_blank(&sim_ops, 0, 64 * NOR_SECTOR, work, sizeof(work)) == 1);
        assert(!nor_wipe(&sim_ops, 64, work, sizeof(work)));
        assert(!nor_blank(&sim_ops, 0, 64 * NOR_SECTOR, work, sizeof(work)));
    }
    stuck_block = 3, stuck_times = NOR_WIPE_TRIES - 1, block_erases = 0;
    assert(!nor_wipe(&sim_ops, 64, work, sizeof(work)) && block_erases == 4 + NOR_WIPE_TRIES - 1);
    stuck_times = NOR_WIPE_TRIES;
    assert(nor_wipe(&sim_ops, 64, work, sizeof(work)) == -EIO);
    stuck_block = -1;
    /* the log on the wiped chip: empty, and it takes a file */
    assert(!nor_wipe(&sim_ops, 64, work, sizeof(work)) && !nor_mount(&sim_ops, 64, 0) && nor_files() == 0);
    assert(nor_append(0x10001, "abc", 3) == 3 && !nor_flush() && nor_files() == 1);
    assert(nor_blank(&sim_ops, 0, 64 * NOR_SECTOR, work, sizeof(work)) == 1);
}

int main(void)
{
    test_wipe();
    test_basic_rw_and_remount();
    test_partial_mid_file_flushes();
    test_wrap_around_and_eviction();
    test_delete_and_up_pointer();
    test_power_cut_every_op();
    test_spi_glitch_and_crc();
    test_skipped_page_program();
    test_write_tries_run_out();
    test_full_list_keeps_oldest_until_written();
    test_realistic_lr_store_workload();
    printf("ALL SPI NOR RING-LOG TESTS PASSED!\n");
    return 0;
}
