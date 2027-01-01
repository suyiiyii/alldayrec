#include "nor_log.h"

#include <errno.h>
#include <string.h>

#define NOR_MAGIC 0x314E524Cu /* "LRN1" little-endian */
#define INV       0xFFFFFFFFu
#define WRITE_TRIES 3  /* a sector that reads back wrong is erased and written again */
#define MIN(a, b) ((a) < (b) ? (a) : (b))

uint32_t nor_err[NOR_ERR_N];

struct nor_hdr {
    uint32_t magic;
    uint32_t seq;
    uint32_t file;
    uint32_t off;
    uint16_t len;
    uint16_t hcrc;
    uint32_t dcrc;
};

struct nor_ent {
    uint32_t file;
    uint32_t first_sec;  /* physical sector holding off == 0 */
    uint32_t first_seq;
    uint32_t last_seq;   /* INV if only in RAM buffer so far */
    uint32_t size;       /* total bytes (committed + buffered if active write file) */
    uint32_t nsecs;      /* number of committed sectors belonging to this file */
    bool uniform_full;   /* true if all non-final committed sectors have len == NOR_DATA */
    bool deleted;
};

static const struct nor_ops *ops;
static uint32_t nsectors;
static uint32_t wsec;         /* next physical sector to write */
static bool wsec_erased;      /* true if wsec is already freshly erased */
static uint32_t next_seq;     /* next sequence number to assign (>= 1) */
static uint32_t up;           /* files <= up were uploaded/deleted (persisted in NVS) */
static uint32_t gone;         /* highest file deleted since mount (INV: none) */

static struct nor_ent files[NOR_MAX_FILES + 1];  /* + 1: a new file until its first sector is written (commit_open) */
static int nfiles;
static uint32_t wfile;        /* currently open write file (INV: none) */
static uint8_t pg[NOR_DATA];  /* open sector RAM write buffer */
static uint32_t pg_len;       /* bytes currently in pg[] */
static uint32_t pg_off;       /* file offset of pg[0] */

static uint8_t rd[NOR_DATA];  /* cached last read sector payload */
static uint32_t rd_sec;       /* physical sector cached in rd[] (INV: none) */
static uint32_t rd_seq;       /* seq of cached sector */
static uint16_t rd_len;       /* valid bytes in rd[] */
static uint32_t cur_file;     /* sequential read cursor */
static uint32_t cur_sec;
static uint32_t cur_off;
static uint16_t cur_len;

static void put32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}

static uint32_t get32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void put16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
}

static uint16_t get16(const uint8_t *p)
{
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint16_t crc16_ccitt(const uint8_t *p, uint32_t n)
{
    uint16_t c = 0xFFFFu;
    while (n--) {
        c ^= (uint16_t)(*p++) << 8;
        for (int i = 0; i < 8; i++) {
            c = (c & 0x8000u) ? (uint16_t)((c << 1) ^ 0x1021u) : (uint16_t)(c << 1);
        }
    }
    return c;
}

static uint32_t crc32_ieee(const uint8_t *p, uint32_t n)
{
    uint32_t c = 0xFFFFFFFFu;
    while (n--) {
        c ^= *p++;
        for (int i = 0; i < 8; i++) {
            c = (c & 1u) ? ((c >> 1) ^ 0xEDB88320u) : (c >> 1);
        }
    }
    return ~c;
}

static void pack_hdr(uint8_t out[NOR_HDR], const struct nor_hdr *h)
{
    put32(out + 0, h->magic);
    put32(out + 4, h->seq);
    put32(out + 8, h->file);
    put32(out + 12, h->off);
    put16(out + 16, h->len);
    put16(out + 18, crc16_ccitt(out, 18));
    put32(out + 20, h->dcrc);
}

static bool unpack_hdr(const uint8_t in[NOR_HDR], struct nor_hdr *h)
{
    h->magic = get32(in + 0);
    h->seq   = get32(in + 4);
    h->file  = get32(in + 8);
    h->off   = get32(in + 12);
    h->len   = get16(in + 16);
    h->hcrc  = get16(in + 18);
    h->dcrc  = get32(in + 20);
    if (h->magic != NOR_MAGIC) {
        return false;
    }
    if (h->seq == 0 || h->seq == INV) {
        return false;
    }
    if (h->len == 0 || h->len > NOR_DATA) {
        return false;
    }
    if (crc16_ccitt(in, 18) != h->hcrc) {
        return false;
    }
    return true;
}

static bool is_all_ff(const uint8_t *p, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++) {
        if (p[i] != 0xFFu) {
            return false;
        }
    }
    return true;
}

/* Read a 24 B sector header with 2-in-a-row agreement against transient SPI bit glitches. */
static int read_hdr_raw(uint32_t sec, uint8_t raw[NOR_HDR])
{
    uint8_t a[NOR_HDR], b[NOR_HDR];
    int err = 0;
    for (int i = 0; i < 3; i++) {
        err = ops->read(sec * NOR_SECTOR, a, NOR_HDR);
        if (err) {
            continue;
        }
        err = ops->read(sec * NOR_SECTOR, b, NOR_HDR);
        if (err) {
            continue;
        }
        if (memcmp(a, b, NOR_HDR) == 0) {
            memcpy(raw, a, NOR_HDR);
            return 0;
        }
    }
    return err ? err : -EIO;
}

/* Read and CRC32-verify payload of a sector into rd[]. */
static int load_sector(uint32_t sec, const struct nor_hdr *h)
{
    if (rd_sec == sec && rd_seq == h->seq && rd_len == h->len) {
        return 0;
    }
    int err = 0;
    for (int i = 0; i < 3; i++) {
        err = ops->read(sec * NOR_SECTOR + NOR_HDR, rd, h->len);
        if (err) {
            continue;
        }
        if (crc32_ieee(rd, h->len) == h->dcrc) {
            rd_sec = sec;
            rd_seq = h->seq;
            rd_len = h->len;
            return 0;
        }
        err = -EIO;
    }
    nor_err[NOR_CRC]++;
    rd_sec = INV;
    return err;
}

static int find_file(uint32_t file)
{
    for (int i = 0; i < nfiles; i++) {
        if (files[i].file == file) {
            return i;
        }
    }
    return -1;
}

static void drop_oldest_if_owns(uint32_t sec)
{
    /* Remove any oldest file(s) whose physical sectors include sec (e.g. frontier erase overwrote it). */
    while (nfiles > 0) {
        struct nor_ent *e = &files[0];
        if (e->nsecs == 0) {
            break;
        }
        /* Physical span of e is [e->first_sec .. (e->first_sec + e->nsecs - 1) % nsectors] */
        uint32_t rel = (sec + nsectors - e->first_sec) % nsectors;
        if (rel >= e->nsecs) {
            break;
        }
        if (!e->deleted) {
            nor_err[NOR_LOST]++;
        }
        if (cur_file == e->file) {
            cur_file = INV;
        }
        if (wfile == e->file) {
            wfile = INV;
            pg_len = 0;
        }
        memmove(&files[0], &files[1], (size_t)(nfiles - 1) * sizeof(files[0]));
        nfiles--;
    }
}

/* Drop one oldest file when files[] is past NOR_MAX_FILES. */
static void evict_file_slot(void)
{
    if (nfiles <= 0) {
        return;
    }
    if (!files[0].deleted) {
        nor_err[NOR_LOST]++;
    }
    if (cur_file == files[0].file) {
        cur_file = INV;
    }
    memmove(&files[0], &files[1], (size_t)(nfiles - 1) * sizeof(files[0]));
    nfiles--;
}

/* What was just programmed is on the chip (read into rd[], whose cached sector goes). */
static bool reads_back(uint32_t addr, const uint8_t *d, uint32_t n)
{
    rd_sec = INV;
    return !ops->read(addr, rd, n) && !memcmp(rd, d, n);
}

/* Commit pg[0..pg_len-1] to wsec, maintaining the frontier invariant. */
static int commit_open(void)
{
    if (pg_len == 0 || wfile == INV) {
        return 0;
    }
    int idx = find_file(wfile);
    if (idx < 0) {
        return -ENOENT;
    }

    uint32_t frontier = (wsec + 1u) % nsectors;

    /* 1. Maintain frontier: erase sector ahead of wsec BEFORE committing wsec. */
    uint8_t fraw[NOR_HDR];
    int err = read_hdr_raw(frontier, fraw);
    if (err || !is_all_ff(fraw, NOR_HDR)) {
        drop_oldest_if_owns(frontier);
        err = ops->erase(frontier);
        if (err) {
            nor_err[NOR_FAILS]++;
            return err;
        }
        if (rd_sec == frontier) {
            rd_sec = INV;
        }
    }

    /* 2. Ensure wsec itself is erased (only needed if not already erased when it was frontier). */
    if (!wsec_erased) {
        drop_oldest_if_owns(wsec);
        err = ops->erase(wsec);
        if (err) {
            nor_err[NOR_FAILS]++;
            return err;
        }
        if (rd_sec == wsec) {
            rd_sec = INV;
        }
        wsec_erased = true;
    }

    /* 3. Payload first (bytes 24..), the 24 B header last as the atomic commit, both read back: the chip now and then
     * misses a whole command (a write enable or a page program, 1 page in ~10,000 on R2C): 256 B stay 0xFF, no error,
     * and under a valid header the file could never be read past that sector again. One that reads back wrong is erased
     * and written again, pg[] still has it all; WRITE_TRIES of them wrong are an error. */
    struct nor_hdr h = {
        .magic = NOR_MAGIC,
        .seq   = next_seq,
        .file  = wfile,
        .off   = pg_off,
        .len   = (uint16_t)pg_len,
        .hcrc  = 0,
        .dcrc  = crc32_ieee(pg, pg_len),
    };
    uint8_t hbuf[NOR_HDR];
    pack_hdr(hbuf, &h);
    for (int tries = 1;; tries++) {
        bool ok = false;
        err = ops->program(wsec * NOR_SECTOR + NOR_HDR, pg, pg_len);
        if (!err && reads_back(wsec * NOR_SECTOR + NOR_HDR, pg, pg_len)) {
            err = ops->program(wsec * NOR_SECTOR, hbuf, NOR_HDR);
            ok = !err && reads_back(wsec * NOR_SECTOR, hbuf, NOR_HDR);
        }
        if (ok) {
            break;
        }
        if (!err && tries < WRITE_TRIES) {
            nor_err[NOR_REWRITES]++;
            err = ops->erase(wsec);
            if (!err) {
                continue;
            }
        }
        /* Nothing moves on: mount walks back sector by sector, one without a valid header would hide all before it.
         * shortcut: the next write tries this sector again, a worn-out one takes no more; skip it once mount can */
        nor_err[NOR_FAILS]++;
        rd_sec = INV;
        wsec_erased = false;
        return err ? err : -EIO;
    }

    /* Re-find idx in case drop_oldest_if_owns shifted files[]. */
    idx = find_file(wfile);
    if (idx >= 0) {
        struct nor_ent *e = &files[idx];
        if (e->nsecs == 0) {
            e->first_sec = wsec;
            e->first_seq = next_seq;
            e->uniform_full = true;
        } else if (e->last_seq != INV && pg_off != (uint32_t)e->nsecs * NOR_DATA) {
            e->uniform_full = false;
        }
        e->last_seq = next_seq;
        e->nsecs++;
        if (nfiles > NOR_MAX_FILES) {
            evict_file_slot(); /* only now: had the new file's first sector failed, the oldest would be lost for nothing */
        }
    }

    /* Cache newly committed sector for fast immediate readback (reads_back left the header in rd[]). */
    memcpy(rd, pg, pg_len);
    rd_sec = wsec;
    rd_seq = next_seq;
    rd_len = (uint16_t)pg_len;

    pg_off += pg_len;
    pg_len = 0;
    next_seq++;
    wsec = frontier;
    wsec_erased = true; /* frontier was just verified/erased in step 1 */
    return 0;
}

int nor_mount(const struct nor_ops *o, uint32_t nsec, uint32_t up_in)
{
    if (!o || !o->read || !o->program || !o->erase || nsec < 4 || nsec > NOR_MAX_SECTORS) {
        return -EINVAL;
    }
    ops = o;
    nsectors = nsec;
    up = up_in;
    gone = INV;
    nfiles = 0;
    wfile = INV;
    pg_len = 0;
    pg_off = 0;
    rd_sec = INV;
    cur_file = INV;

    /* Pass 1: Scan all 24 B headers to locate the highest valid sequence number. */
    uint32_t max_seq = 0;
    uint32_t max_sec = INV;
    for (uint32_t s = 0; s < nsectors; s++) {
        uint8_t raw[NOR_HDR];
        int err = read_hdr_raw(s, raw);
        if (err) {
            return err;
        }
        struct nor_hdr h;
        if (unpack_hdr(raw, &h) && h.seq > max_seq) {
            max_seq = h.seq;
            max_sec = s;
        }
    }

    if (max_sec == INV) {
        /* Empty / freshly erased chip. */
        wsec = 0;
        wsec_erased = false;
        next_seq = 1;
        return 0;
    }

    /* Verify newest tail sector(s) payload CRC32; back off if power cut tore the tail. */
    while (max_seq > 0) {
        uint8_t raw[NOR_HDR];
        struct nor_hdr h;
        if (read_hdr_raw(max_sec, raw) != 0 || !unpack_hdr(raw, &h) || h.seq != max_seq) {
            max_seq = 0;
            max_sec = INV;
            break;
        }
        if (load_sector(max_sec, &h) == 0) {
            break;
        }
        /* Tail sector payload failed CRC: step back one physical sector. */
        max_seq--;
        max_sec = (max_sec + nsectors - 1u) % nsectors;
    }

    if (max_sec == INV || max_seq == 0) {
        wsec = 0;
        wsec_erased = false;
        next_seq = 1;
        return 0;
    }

    /* Pass 2: Walk backward from max_sec along contiguous decreasing seqs to find oldest surviving sector. */
    uint32_t count = 1;
    uint32_t oldest_sec = max_sec;
    uint32_t expect = max_seq;
    while (count < nsectors - 1u && expect > 1u) {
        uint32_t prev = (oldest_sec + nsectors - 1u) % nsectors;
        uint8_t raw[NOR_HDR];
        struct nor_hdr h;
        if (read_hdr_raw(prev, raw) != 0 || !unpack_hdr(raw, &h) || h.seq != expect - 1u) {
            break;
        }
        oldest_sec = prev;
        expect--;
        count++;
    }

    /* Pass 3: Walk forward oldest -> newest to build contiguous files[]. */
    uint32_t skip_partial_file = INV;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t s = (oldest_sec + i) % nsectors;
        uint8_t raw[NOR_HDR];
        struct nor_hdr h;
        if (read_hdr_raw(s, raw) != 0 || !unpack_hdr(raw, &h)) {
            break;
        }
        if (h.file == skip_partial_file) {
            continue;
        }
        if (nfiles == 0 || files[nfiles - 1].file != h.file) {
            /* New file boundary: must begin at off == 0; otherwise its head was overwritten by wrap. */
            if (h.off != 0) {
                skip_partial_file = h.file;
                continue;
            }
            if (nfiles >= NOR_MAX_FILES) {
                evict_file_slot();
            }
            struct nor_ent *e = &files[nfiles++];
            *e = (struct nor_ent){
                .file         = h.file,
                .first_sec    = s,
                .first_seq    = h.seq,
                .last_seq     = h.seq,
                .size         = h.len,
                .nsecs        = 1,
                .uniform_full = true,
                .deleted      = (h.file <= up),
            };
        } else {
            struct nor_ent *e = &files[nfiles - 1];
            if (h.off != e->size) {
                /* Gap/inconsistency in this file: stop extending it. */
                continue;
            }
            if (h.off != (uint32_t)e->nsecs * NOR_DATA) {
                e->uniform_full = false;
            }
            e->last_seq = h.seq;
            e->size += h.len;
            e->nsecs++;
        }
    }

    /* Compact out files already <= up? Keep deleted entries only if needed; better drop leading deleted entries! */
    while (nfiles > 0 && files[0].deleted) {
        memmove(&files[0], &files[1], (size_t)(nfiles - 1) * sizeof(files[0]));
        nfiles--;
    }

    wsec = (max_sec + 1u) % nsectors;
    next_seq = max_seq + 1u;
    /* Check if wsec is already cleanly 0xFF (not trusting blindly: erase on first write if unsure). */
    wsec_erased = false;
    return 0;
}

int nor_append(uint32_t file, const void *d, uint32_t n)
{
    if (!ops || n == 0) {
        return 0;
    }
    if (file <= up || (gone != INV && file <= gone)) {
        return -EROFS;
    }

    if (wfile != file) {
        /* Flush any previous open file first. */
        if (wfile != INV && pg_len > 0) {
            int err = commit_open();
            if (err) {
                return err;
            }
        }
        int idx = find_file(file);
        if (idx >= 0) {
            /* Can only append to the very newest file. */
            if (idx != nfiles - 1 || files[idx].deleted) {
                return -EROFS;
            }
            wfile = file;
            pg_off = files[idx].size;
            pg_len = 0;
        } else {
            if (nfiles > 0 && file <= files[nfiles - 1].file) {
                return -EROFS;
            }
            struct nor_ent *e = &files[nfiles++];
            *e = (struct nor_ent){
                .file         = file,
                .first_sec    = wsec,
                .first_seq    = next_seq,
                .last_seq     = INV,
                .size         = 0,
                .nsecs        = 0,
                .uniform_full = true,
                .deleted      = false,
            };
            wfile = file;
            pg_off = 0;
            pg_len = 0;
        }
    }

    const uint8_t *src = (const uint8_t *)d;
    uint32_t left = n;
    while (left > 0) {
        uint32_t take = MIN(left, NOR_DATA - pg_len);
        memcpy(pg + pg_len, src, take);
        pg_len += take;
        src += take;
        left -= take;
        int idx = find_file(wfile);
        if (idx >= 0) {
            files[idx].size += take;
        }
        if (pg_len == NOR_DATA) {
            int err = commit_open();
            if (err) {
                /* Roll back uncommitted bytes from size accounting on write error, the file too when it has no other. */
                idx = find_file(wfile);
                if (idx >= 0 && files[idx].size >= pg_len) {
                    files[idx].size -= pg_len;
                }
                if (idx >= 0 && files[idx].nsecs == 0) {
                    nfiles--; /* the newest: only that one is written */
                    wfile = INV;
                }
                pg_len = 0;
                return err;
            }
        }
    }
    return (int)n;
}

int nor_flush(void)
{
    if (!ops) {
        return 0;
    }
    int err = commit_open();
    if (!err) {
        wfile = INV;
    }
    return err;
}

int nor_read(uint32_t file, uint32_t off, void *d, uint32_t n)
{
    if (!ops) {
        return -EIO;
    }
    int idx = find_file(file);
    if (idx < 0 || files[idx].deleted) {
        return -ENOENT;
    }
    struct nor_ent *e = &files[idx];
    if (off >= e->size) {
        return 0;
    }
    uint32_t want = MIN(n, e->size - off);

    /* Serve directly from open RAM buffer if reading the unflushed tail of wfile. */
    if (file == wfile && pg_len > 0 && off >= pg_off) {
        uint32_t boff = off - pg_off;
        uint32_t take = MIN(want, pg_len - boff);
        memcpy(d, pg + boff, take);
        return (int)take;
    }

    if (e->nsecs == 0) {
        return 0;
    }

    /* Fast path 1: uniform full sectors (the 99.9% case in lr_store.c). */
    uint32_t sec = INV;
    struct nor_hdr h;
    if (e->uniform_full) {
        uint32_t k = off / NOR_DATA;
        if (k < e->nsecs) {
            uint32_t cand = (e->first_sec + k) % nsectors;
            uint8_t raw[NOR_HDR];
            if (read_hdr_raw(cand, raw) == 0 && unpack_hdr(raw, &h) &&
                h.file == file && off >= h.off && off < h.off + h.len) {
                sec = cand;
            }
        }
    }

    /* Fast path 2: sequential read cursor. */
    if (sec == INV && cur_file == file) {
        if (off >= cur_off && off < cur_off + cur_len) {
            uint8_t raw[NOR_HDR];
            if (read_hdr_raw(cur_sec, raw) == 0 && unpack_hdr(raw, &h) &&
                h.file == file && off >= h.off && off < h.off + h.len) {
                sec = cur_sec;
            }
        } else if (off == cur_off + cur_len) {
            uint32_t nxt = (cur_sec + 1u) % nsectors;
            uint8_t raw[NOR_HDR];
            if (read_hdr_raw(nxt, raw) == 0 && unpack_hdr(raw, &h) &&
                h.file == file && off >= h.off && off < h.off + h.len) {
                sec = nxt;
            }
        }
    }

    /* Fallback: linear walk across this file's sectors (handles arbitrary partial mid-file flushes). */
    if (sec == INV) {
        for (uint32_t k = 0; k < e->nsecs; k++) {
            uint32_t cand = (e->first_sec + k) % nsectors;
            uint8_t raw[NOR_HDR];
            if (read_hdr_raw(cand, raw) != 0 || !unpack_hdr(raw, &h) || h.file != file) {
                return -EIO;
            }
            if (off >= h.off && off < h.off + h.len) {
                sec = cand;
                break;
            }
        }
    }

    if (sec == INV) {
        return -EIO;
    }

    int err = load_sector(sec, &h);
    if (err) {
        return err;
    }

    cur_file = file;
    cur_sec  = sec;
    cur_off  = h.off;
    cur_len  = h.len;

    uint32_t soff = off - h.off;
    uint32_t take = MIN(want, (uint32_t)h.len - soff);
    memcpy(d, rd + soff, take);
    return (int)take;
}

int nor_delete(uint32_t file, bool *moved)
{
    if (moved) {
        *moved = false;
    }
    if (file == wfile && pg_len > 0) {
        return -EBUSY;
    }
    int idx = find_file(file);
    if (idx < 0 || files[idx].deleted) {
        return -ENOENT;
    }
    if (file == wfile) {
        wfile = INV;
    }
    if (cur_file == file) {
        cur_file = INV;
    }
    files[idx].deleted = true;
    if (gone == INV || file > gone) {
        gone = file;
    }

    /* Advance persisted uploaded pointer across contiguous deleted oldest files. */
    uint32_t old_up = up;
    while (nfiles > 0 && files[0].deleted) {
        if (files[0].file > up) {
            up = files[0].file;
        }
        memmove(&files[0], &files[1], (size_t)(nfiles - 1) * sizeof(files[0]));
        nfiles--;
    }
    if (moved && up > old_up) {
        *moved = true;
    }
    return 0;
}

uint32_t nor_up(void)
{
    return up;
}

int nor_files(void)
{
    int cnt = 0;
    for (int i = 0; i < nfiles; i++) {
        if (!files[i].deleted) {
            cnt++;
        }
    }
    return cnt;
}

void nor_file(int i, uint32_t *file, uint32_t *size)
{
    int seen = 0;
    for (int k = 0; k < nfiles; k++) {
        if (files[k].deleted) {
            continue;
        }
        if (seen == i) {
            if (file) *file = files[k].file;
            if (size) *size = files[k].size;
            return;
        }
        seen++;
    }
    if (file) *file = 0;
    if (size) *size = 0;
}

uint64_t nor_total(void)
{
    return nsectors > 1 ? (uint64_t)(nsectors - 1u) * NOR_DATA : 0;
}

uint64_t nor_used(void)
{
    uint64_t u = 0;
    for (int i = 0; i < nfiles; i++) {
        if (!files[i].deleted) {
            u += files[i].size;
        }
    }
    return u;
}

int nor_blank(const struct nor_ops *o, uint32_t addr, uint32_t n, uint8_t *work, uint32_t len)
{
    while (n) {
        uint32_t k = MIN(n, len);
        int err = o->read(addr, work, k);
        if (err) {
            return err;
        }
        if (work[0] != 0xFF || memcmp(work, work + 1, k - 1)) {
            return 1;
        }
        addr += k;
        n -= k;
    }
    return 0;
}

/* Every block erased, also one that reads blank: an erase cut short may leave bits that only read so for now. */
int nor_wipe(const struct nor_ops *o, uint32_t nsec, uint8_t *work, uint32_t len)
{
    int err = 0;
    for (uint32_t addr = 0; !err && addr < nsec * NOR_SECTOR; addr += NOR_BLOCK) {
        for (int i = 0; i < NOR_WIPE_TRIES; i++) {
            err = o->erase_block(addr);
            err = err ? err : nor_blank(o, addr, NOR_BLOCK, work, len) ? -EIO : 0;
            if (!err) {
                break;
            }
        }
    }
    return err;
}
