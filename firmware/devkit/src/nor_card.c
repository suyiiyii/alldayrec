/* CONFIG_LR_NOR: a bare SPI NOR flash (GD25Q64ESIG 8 MB / W25Q128JVSIQ 16 MB) on SPIM3 in place of the SD card.
 * Exposes the ring log (nor_log.c) as a Zephyr file system at /SD: with the same /LR/BBBBSSSS.BIN and /LR/BOOT
 * paths and sdcard.h API as nand_card.c and sdcard.c. Callers hold write_sdcard_mutex. */
#include "sdcard.h"
#include "lr_log.h"
#include "nor_log.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <hal/nrf_gpio.h>
#include <zephyr/device.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/drivers/pinctrl.h>
#include <zephyr/drivers/spi.h>
#include <zephyr/fs/fs.h>
#include <zephyr/fs/fs_sys.h>
#include <zephyr/kernel.h>
#include <zephyr/logging/log.h>
#include <zephyr/pm/device.h>
#include <zephyr/settings/settings.h>
#include <zephyr/sys/byteorder.h>

LOG_MODULE_REGISTER(nor, CONFIG_LOG_DEFAULT_LEVEL);

#define NOR_SPI DT_NODELABEL(spi3)
static const struct device *spi = DEVICE_DT_GET(NOR_SPI);
static const struct spi_config cfg = {
    .frequency = CONFIG_LR_NOR_SPI_HZ,
    .operation = SPI_OP_MODE_MASTER | SPI_WORD_SET(8) | SPI_TRANSFER_MSB,
    .cs = {.gpio = GPIO_DT_SPEC_GET_BY_IDX(NOR_SPI, cs_gpios, 0)},
};

bool lr_sd_blank, lr_sd_foreign;
uint32_t lr_sd_sectors;
uint8_t lr_sd_cid[16], lr_sd_csd[16];
uint32_t lr_sd_err[LR_SD_ERR_N];

static uint8_t jedec_id[3];
static bool dpd, mounted;

static int xfer(const uint8_t *cmd, size_t clen, const void *tx, size_t tlen, void *rx, size_t rlen)
{
    const struct spi_buf t[2] = {{.buf = (void *)cmd, .len = clen}, {.buf = (void *)tx, .len = tlen}};
    const struct spi_buf r[2] = {{.buf = NULL, .len = clen}, {.buf = rx, .len = rlen}};
    const struct spi_buf_set ts = {t, tx ? 2 : 1}, rs = {r, 2};
    int err = rx ? spi_transceive(spi, &cfg, &ts, &rs) : spi_write(spi, &cfg, &ts);
    return err ? -ECOMM : 0;
}

static int op(uint8_t c)
{
    return xfer(&c, 1, NULL, 0, NULL, 0);
}

/* Release SPIM3 from PM suspend (restores pinctrl default; next transfer runs nrfx_spim_init). */
static void spi_resume(void)
{
#ifdef CONFIG_LR_SPIM3_PM
    (void)pm_device_action_run(spi, PM_DEVICE_ACTION_RESUME);
#endif
}

/* Suspend SPIM3 so nrfx_spim_uninit() runs nRF52840 Errata 195 reset (0x4002F004 = 1, ~1.2 mA idle leak). */
static void spi_suspend(void)
{
#ifdef CONFIG_LR_SPIM3_PM
    gpio_pin_set_dt(&cfg.cs.gpio, 0);
    (void)pm_device_action_run(spi, PM_DEVICE_ACTION_SUSPEND);
#endif
}

/* Release from Deep Power-Down (ABh): GD25Q64E tRES1 max 20 us, W25Q128JV max 3 us. */
static void wake(void)
{
    spi_resume();
    if (dpd) {
        op(0xAB);
        k_usleep(50);
        dpd = false;
    }
}

/* Enter Deep Power-Down (B9h) when idle (~1 uA standby instead of ~15-50 uA) and suspend SPIM3. */
static void doze(void)
{
    if (!device_is_ready(spi)) {
        return;
    }
#ifdef CONFIG_LR_SPIM3_PM
    enum pm_device_state st;
    if (pm_device_state_get(spi, &st) == 0 && st == PM_DEVICE_STATE_SUSPENDED) {
        if (dpd) {
            return;
        }
        spi_resume();
    }
#endif
    if (!dpd && !op(0xB9)) {
        dpd = true;
    }
    spi_suspend();
}

static int read_sr1(uint8_t *sr)
{
    const uint8_t c = 0x05;
    return xfer(&c, 1, NULL, 0, sr, 1);
}

/* Poll WIP bit (SR1 bit 0). Yield with k_msleep(2) for long erases so BLE and PDM/Opus never stall! */
static int wait_ready(int timeout_ms, bool yield)
{
    int64_t t0 = k_uptime_get();
    for (;;) {
        uint8_t sr = 0;
        int err = read_sr1(&sr);
        if (err || !(sr & 0x01u)) {
            return err;
        }
        if (k_uptime_get() - t0 > timeout_ms) {
            nor_err[NOR_TIMEOUTS]++;
            return -ETIMEDOUT;
        }
        if (yield) {
            k_msleep(2);
        } else {
#ifdef CONFIG_LR_SPIM3_PM
            k_usleep(250);
#else
            k_busy_wait(50);
#endif
        }
    }
}

static int n_read(uint32_t addr, void *buf, uint32_t n)
{
    wake();
    /* Standard Read (03h) supports up to 50-80 MHz on GD25Q64E / W25Q128JV; SPIM3 runs at <= 16 MHz. */
    const uint8_t c[4] = {0x03, (uint8_t)(addr >> 16), (uint8_t)(addr >> 8), (uint8_t)addr};
    return xfer(c, 4, NULL, 0, buf, n);
}

static int n_program(uint32_t addr, const void *buf, uint32_t n)
{
    const uint8_t *p = (const uint8_t *)buf;
    wake();
    while (n > 0) {
        /* Page Program (02h) cannot cross a 256-byte page boundary. */
        uint32_t page_rem = 256u - (addr & 0xFFu);
        uint32_t chunk = n < page_rem ? n : page_rem;
        const uint8_t c[4] = {0x02, (uint8_t)(addr >> 16), (uint8_t)(addr >> 8), (uint8_t)addr};
        int err = op(0x06) ?: xfer(c, 4, p, chunk, NULL, 0) ?: wait_ready(10, false);
        if (err) {
            return err;
        }
        addr += chunk;
        p += chunk;
        n -= chunk;
    }
    return 0;
}

static int n_erase(uint32_t sector)
{
    uint32_t addr = sector * NOR_SECTOR;
    const uint8_t c[4] = {0x20, (uint8_t)(addr >> 16), (uint8_t)(addr >> 8), (uint8_t)addr};
    wake();
    /* 4 KB Sector Erase (20h): typical 45 ms, max 300-400 ms; yield while waiting. */
    return op(0x06) ?: xfer(c, 4, NULL, 0, NULL, 0) ?: wait_ready(600, true);
}

static int n_erase_block(uint32_t addr)
{
    const uint8_t c[4] = {0xD8, (uint8_t)(addr >> 16), (uint8_t)(addr >> 8), (uint8_t)addr};
    wake();
    /* 64 KB Block Erase (D8h): typical 150-250 ms, max 2-3 s over temperature and wear. */
    return op(0x06) ?: xfer(c, 4, NULL, 0, NULL, 0) ?: wait_ready(5000, true);
}

static const struct nor_ops ops = {n_read, n_program, n_erase, n_erase_block};

static int chip_init(uint32_t *nsectors)
{
    const uint8_t id_cmd = 0x9F;
    spi_resume();
    dpd = false;
    op(0xAB);
    k_usleep(50);
    int err = xfer(&id_cmd, 1, NULL, 0, jedec_id, 3);
    if (err) {
        return err;
    }
    /* Supported JEDEC SPI NOR capacities: 0x16=4MB (1024), 0x17=8MB (2048, GD25Q64E/W25Q64), 0x18=16MB (4096, W25Q128). */
    if (jedec_id[0] == 0x00 || jedec_id[0] == 0xFF || jedec_id[2] < 0x16 || jedec_id[2] > 0x18) {
        LOG_ERR("unsupported SPI NOR JEDEC: %02x %02x %02x", jedec_id[0], jedec_id[1], jedec_id[2]);
        return -ENODEV;
    }
    uint32_t bytes = 1u << jedec_id[2];
    *nsectors = bytes / NOR_SECTOR;
    if (*nsectors > NOR_MAX_SECTORS) {
        *nsectors = NOR_MAX_SECTORS;
    }

    /* Clear any block-protect bits (BP0..BP4 in SR1) if set. */
    uint8_t sr1 = 0;
    err = read_sr1(&sr1);
    if (!err && (sr1 & 0x7Cu)) {
        const uint8_t wrsr[2] = {0x01, 0x00};
        err = op(0x06) ?: xfer(wrsr, 2, NULL, 0, NULL, 0) ?: wait_ready(50, true);
    }
    return err;
}

static void count_errors(void)
{
    static uint32_t seen[NOR_ERR_N];
    static const uint8_t to[NOR_ERR_N] = {LR_SD_CRC, LR_SD_OTHER, LR_SD_TIMEOUT, LR_SD_ERR_N, LR_SD_RETRIED};
    for (int i = 0; i < NOR_ERR_N; i++) {
        uint32_t d = nor_err[i] - seen[i];
        seen[i] = nor_err[i];
        if (d && to[i] < LR_SD_ERR_N) {
            lr_sd_err[to[i]] += d;
        } else if (d && i == NOR_LOST) {
            lr_log(LR_CARD_FULL, 2, d, 0);
        }
    }
}

#define UP_KEY "lr/nor_up"

static int up_loaded(const char *key, size_t len, settings_read_cb read, void *arg, void *param)
{
    if (len == sizeof(uint32_t)) {
        read(arg, param, len);
    }
    return 0;
}

enum { OTHER, LOGFILE, BOOT };
struct nfile {
    bool used, wr;
    uint8_t kind;
    uint32_t file, pos;
};
static struct nfile nfiles[4];
static int dir_at;

static int kind_of(const struct fs_mount_t *mp, const char *path, uint32_t *file)
{
    const char *p = path + mp->mountp_len;
    if (!strncmp(p, "/LR/", 4) && strlen(p + 4) == 12 && !strcmp(p + 12, ".BIN")) {
        *file = strtoul(p + 4, NULL, 16);
        return LOGFILE;
    }
    return strcmp(p, "/LR/BOOT") ? OTHER : BOOT;
}

static uint32_t size_of(uint32_t file)
{
    for (int i = 0; i < nor_files(); i++) {
        uint32_t f, s;
        nor_file(i, &f, &s);
        if (f == file) {
            return s;
        }
    }
    return UINT32_MAX;
}

static int nfs_open(struct fs_file_t *fp, const char *path, fs_mode_t flags)
{
    struct nfile *f = NULL;
    for (int i = 0; i < ARRAY_SIZE(nfiles) && !f; i++) {
        f = nfiles[i].used ? NULL : &nfiles[i];
    }
    if (!f) {
        return -ENFILE;
    }
    *f = (struct nfile){.used = true, .wr = flags & FS_O_WRITE};
    f->kind = kind_of(fp->mp, path, &f->file);
    uint32_t size = f->kind == LOGFILE ? size_of(f->file) : 0;
    if (size == UINT32_MAX && !(flags & FS_O_CREATE)) {
        f->used = false;
        return -ENOENT;
    }
    f->pos = flags & FS_O_APPEND && size != UINT32_MAX ? size : 0;
    fp->filep = f;
    return 0;
}

static ssize_t nfs_read(struct fs_file_t *fp, void *dest, size_t n)
{
    struct nfile *f = fp->filep;
    int got = 0;
    if (f->kind == LOGFILE) {
        got = nor_read(f->file, f->pos, dest, (uint32_t)n);
    } else if (f->kind == BOOT && f->pos < 2 && n >= 2) {
        uint32_t newest = 0;
        for (int i = 0; i < nor_files(); i++) {
            uint32_t file, s;
            nor_file(i, &file, &s);
            newest = MAX(newest, file >> 16);
        }
        sys_put_le16((uint16_t)MIN(newest, 0xFFFFu), dest);
        got = 2;
    }
    f->pos += MAX(got, 0);
    count_errors();
    doze();
    return got;
}

static ssize_t nfs_write(struct fs_file_t *fp, const void *src, size_t n)
{
    struct nfile *f = fp->filep;
    int put = f->kind == LOGFILE ? nor_append(f->file, src, (uint32_t)n) : (int)n;
    f->pos += MAX(put, 0);
    count_errors();
    return put;
}

static int nfs_lseek(struct fs_file_t *fp, off_t off, int whence)
{
    struct nfile *f = fp->filep;
    off_t base = whence == FS_SEEK_CUR ? f->pos : whence == FS_SEEK_END && f->kind == LOGFILE ? size_of(f->file) : 0;
    f->pos = (uint32_t)(base + off);
    return 0;
}

static off_t nfs_tell(struct fs_file_t *fp)
{
    return ((struct nfile *)fp->filep)->pos;
}

static int nfs_sync(struct fs_file_t *fp)
{
    doze();
    return 0;
}

static int nfs_close(struct fs_file_t *fp)
{
    struct nfile *f = fp->filep;
    int err = f->kind == LOGFILE && f->wr ? nor_flush() : 0;
    f->used = false;
    count_errors();
    doze();
    return err;
}

static int nfs_opendir(struct fs_dir_t *dp, const char *path)
{
    if (strcmp(path + dp->mp->mountp_len, "/LR")) {
        return -ENOENT;
    }
    dir_at = 0;
    dp->dirp = &dir_at;
    return 0;
}

static int nfs_readdir(struct fs_dir_t *dp, struct fs_dirent *e)
{
    e->name[0] = 0;
    if (dir_at < nor_files()) {
        uint32_t file, size;
        nor_file(dir_at++, &file, &size);
        e->type = FS_DIR_ENTRY_FILE;
        e->size = size;
        snprintf(e->name, sizeof(e->name), "%08X.BIN", file);
    }
    return 0;
}

static int nfs_closedir(struct fs_dir_t *dp)
{
    return 0;
}

static int nfs_mount(struct fs_mount_t *mp)
{
    uint32_t nsectors = 0, up = 0;
    int64_t t0 = k_uptime_get();
    int err = chip_init(&nsectors);
    if (!err) {
        settings_subsys_init();
        settings_load_subtree_direct(UP_KEY, up_loaded, &up);
        err = nor_mount(&ops, nsectors, up);
    }
    lr_sd_sectors = err ? 0 : (uint32_t)(nor_total() / 512u);
    mounted = !err;
    uint32_t id24 = ((uint32_t)jedec_id[0] << 16) | ((uint32_t)jedec_id[1] << 8) | jedec_id[2];
    LOG_INF("NOR %06x: err=%d, %u sectors, %d files, %u ms", id24, err, nsectors, nor_files(), (uint32_t)(k_uptime_get() - t0));
    lr_log(LR_CARD_ID, jedec_id[0], id24, (uint32_t)(k_uptime_get() - t0));
    lr_log(LR_CARD_SIZE, 3, lr_sd_sectors, nor_files());  /* x 3: SPI NOR */
    count_errors();
    doze();
    return err;
}

static int nfs_unmount(struct fs_mount_t *mp)
{
    int err = mounted ? nor_flush() : 0;
    mounted = false;
    doze();
    return err;
}

static int nfs_unlink(struct fs_mount_t *mp, const char *path)
{
    uint32_t file;
    bool moved = false;
    if (kind_of(mp, path, &file) != LOGFILE) {
        return 0;
    }
    int err = nor_delete(file, &moved);
    if (moved) {
        uint32_t up = nor_up();
        settings_save_one(UP_KEY, &up, sizeof(up));
    }
    return err;
}

static int nfs_mkdir(struct fs_mount_t *mp, const char *path)
{
    return 0;
}

static int nfs_statvfs(struct fs_mount_t *mp, const char *path, struct fs_statvfs *st)
{
    st->f_bsize = st->f_frsize = NOR_DATA;
    st->f_blocks = (unsigned long)(nor_total() / NOR_DATA);
    st->f_bfree = (unsigned long)((nor_total() - MIN(nor_used(), nor_total())) / NOR_DATA);
    return 0;
}

static const struct fs_file_system_t nfs = {
    .open = nfs_open,
    .read = nfs_read,
    .write = nfs_write,
    .lseek = nfs_lseek,
    .tell = nfs_tell,
    .sync = nfs_sync,
    .close = nfs_close,
    .opendir = nfs_opendir,
    .readdir = nfs_readdir,
    .closedir = nfs_closedir,
    .mount = nfs_mount,
    .unmount = nfs_unmount,
    .unlink = nfs_unlink,
    .mkdir = nfs_mkdir,
    .statvfs = nfs_statvfs,
};

static struct fs_mount_t mount_point = {.type = FS_TYPE_EXTERNAL_BASE, .mnt_point = "/SD:"};

#define NOR_LINE(node, prop, idx) NRF_GET_PIN(DT_PROP_BY_IDX(node, prop, idx)),
static const uint32_t lines[] = {
    DT_FOREACH_PROP_ELEM(DT_CHILD(DT_NODELABEL(nand_spi_default), group1), psels, NOR_LINE)
    NRF_GPIO_PIN_MAP(DT_PROP(DT_GPIO_CTLR_BY_IDX(NOR_SPI, cs_gpios, 0), port), DT_GPIO_PIN_BY_IDX(NOR_SPI, cs_gpios, 0)),
};

void sd_lines_release(void)
{
    for (int i = 0; i < ARRAY_SIZE(lines); i++) {
        nrf_gpio_cfg_default(lines[i]);
    }
}

void sd_power_off(void)
{
    unmount_sd_card();
    doze();
}

static int mount_once(void)
{
    static bool registered;
    if (!registered) {
        int err = fs_register(FS_TYPE_EXTERNAL_BASE, &nfs);
        if (err) {
            return err;
        }
        registered = true;
    }
    if (mounted) {
        return 0;
    }
    int err = fs_mount(&mount_point);
    lr_log(LR_MOUNT, 0, err, 0);
    return err;
}

int mount_sd_card(void)
{
    return mount_once();
}

int mount_sd_card_once(void)
{
    return mount_once();
}

int mount_sd_card_reset(void)
{
    unmount_sd_card();
    return mount_once();
}

void unmount_sd_card(void)
{
    if (mounted) {
        fs_unmount(&mount_point);
    }
    mounted = false;
}

int format_sd_card(uint32_t kb, void *work, uint32_t len, bool force)
{
    if (!force) {
        return -EEXIST;
    }
    // Logical format of the ring. Advance its durable deletion frontier only
    // after flushing, then verify recovery from flash before reporting success.
    if ((mounted && fs_unmount(&mount_point)) || mount_sd_card_reset()) {
        return -EIO;
    }
    if (!kb || kb != lr_sd_sectors / 2) {
        return -EINVAL;
    }
    while (nor_files()) {
        uint32_t file, size;
        bool moved;
        nor_file(0, &file, &size);
        if (nor_delete(file, &moved)) {
            return -EIO;
        }
    }
    uint32_t up = nor_up();
    if (settings_save_one(UP_KEY, &up, sizeof(up)) || fs_unmount(&mount_point) ||
        mount_sd_card_reset() || nor_files()) {
        return -EIO;
    }
    return 0;
}

#ifdef CONFIG_LR_TENANT_AUTH
int sd_wipe(uint8_t *work, uint32_t len)
{
    uint32_t nsectors = 0;
    unmount_sd_card();
    int err = chip_init(&nsectors) ?: nor_wipe(&ops, nsectors, work, len);
    doze();
    return err;
}

int sd_blank(uint8_t *work, uint32_t len)
{
    uint32_t n = lr_sd_sectors ? 1u << jedec_id[2] : 0;
    int err = n ? nor_blank(&ops, 0, n, work, len) : -ENODEV;
    doze();
    return err;
}
#endif

void sd_idle_clocks(void)
{
}

void sd_off()
{
    unmount_sd_card();
}

void sd_on()
{
    mount_sd_card();
}

bool is_sd_on()
{
    return mounted;
}
