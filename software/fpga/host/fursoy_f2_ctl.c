/*
 * fursoy_f2_ctl — Hardened AWS EC2 F2 Small-Shell Host Runtime & Loader
 *
 * Interfaces directly with Fursoy Slice-3.5 `cl_fursoy` over Linux PCI sysfs:
 *   - BAR0 (`resource0`):    OCL 32-bit AXI4-Lite control/status/UART/telemetry
 *   - BAR4 (`resource4_wc`): PCIS 512-bit AXI4 DDR4 load/dump (M1 DRAM + M2 Disk)
 *
 * Non-negotiable safety invariant:
 *   - Refuses ANY BAR4 access unless REG_CTRL.cpu_rst==1 AND
 *     REG_STAT.{cpu_rst,mmcm_locked,ddr_ready,dram_idle,blk_idle} are ALL 1,
 *     preventing AWS Small-Shell 8us PCIS hangs while the SoC is active.
 *   - Supports `--bar0-file` & `--bar4-file` for zero-hardware local mock-PCI tests.
 */
#define _POSIX_C_SOURCE 200809L

#include "fursoy_f2_regs.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* ============================================================================
 * Minimal Self-Contained SHA-256 (Zero External OpenSSL Dependency)
 * ========================================================================== */
typedef struct {
    uint32_t state[8];
    uint64_t bitlen;
    uint8_t  data[64];
    size_t   datalen;
} sha256_ctx_t;

static const uint32_t SHA256_K[64] = {
    0x428a2f98U, 0x71374491U, 0xb5c0fbcfU, 0xe9b5dba5U,
    0x3956c25bU, 0x59f111f1U, 0x923f82a4U, 0xab1c5ed5U,
    0xd807aa98U, 0x12835b01U, 0x243185beU, 0x550c7dc3U,
    0x72be5d74U, 0x80deb1feU, 0x9bdc06a7U, 0xc19bf174U,
    0xe49b69c1U, 0xefbe4786U, 0x0fc19dc6U, 0x240ca1ccU,
    0x2de92c6fU, 0x4a7484aaU, 0x5cb0a9dcU, 0x76f988daU,
    0x983e5152U, 0xa831c66dU, 0xb00327c8U, 0xbf597fc7U,
    0xc6e00bf3U, 0xd5a79147U, 0x06ca6351U, 0x14292967U,
    0x27b70a85U, 0x2e1b2138U, 0x4d2c6dfcU, 0x53380d13U,
    0x650a7354U, 0x766a0abbU, 0x81c2c92eU, 0x92722c85U,
    0xa2bfe8a1U, 0xa81a664bU, 0xc24b8b70U, 0xc76c51a3U,
    0xd192e819U, 0xd6990624U, 0xf40e3585U, 0x106aa070U,
    0x19a4c116U, 0x1e376c08U, 0x2748774cU, 0x34b0bcb5U,
    0x391c0cb3U, 0x4ed8aa4aU, 0x5b9cca4fU, 0x682e6ff3U,
    0x748f82eeU, 0x78a5636fU, 0x84c87814U, 0x8cc70208U,
    0x90befffaU, 0xa4506cebU, 0xbef9a3f7U, 0xc67178f2U
};

static inline uint32_t rotr32(uint32_t x, uint32_t n) {
    return (x >> n) | (x << (32U - n));
}

static void sha256_transform(sha256_ctx_t *ctx, const uint8_t data[64]) {
    uint32_t m[64];
    for (int i = 0; i < 16; ++i) {
        m[i] = ((uint32_t)data[i * 4] << 24) |
               ((uint32_t)data[i * 4 + 1] << 16) |
               ((uint32_t)data[i * 4 + 2] << 8) |
               ((uint32_t)data[i * 4 + 3]);
    }
    for (int i = 16; i < 64; ++i) {
        uint32_t s0 = rotr32(m[i - 15], 7) ^ rotr32(m[i - 15], 18) ^ (m[i - 15] >> 3);
        uint32_t s1 = rotr32(m[i - 2], 17) ^ rotr32(m[i - 2], 19) ^ (m[i - 2] >> 10);
        m[i] = m[i - 16] + s0 + m[i - 7] + s1;
    }
    uint32_t a = ctx->state[0], b = ctx->state[1], c = ctx->state[2], d = ctx->state[3];
    uint32_t e = ctx->state[4], f = ctx->state[5], g = ctx->state[6], h = ctx->state[7];
    for (int i = 0; i < 64; ++i) {
        uint32_t s1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = h + s1 + ch + SHA256_K[i] + m[i];
        uint32_t s0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t t2 = s0 + maj;
        h = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += d;
    ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static void sha256_init(sha256_ctx_t *ctx) {
    ctx->datalen = 0;
    ctx->bitlen = 0;
    ctx->state[0] = 0x6a09e667U; ctx->state[1] = 0xbb67ae85U;
    ctx->state[2] = 0x3c6ef372U; ctx->state[3] = 0xa54ff53aU;
    ctx->state[4] = 0x510e527fU; ctx->state[5] = 0x9b05688cU;
    ctx->state[6] = 0x1f83d9abU; ctx->state[7] = 0x5be0cd19U;
}

static void sha256_update(sha256_ctx_t *ctx, const uint8_t *buf, size_t len) {
    for (size_t i = 0; i < len; ++i) {
        ctx->data[ctx->datalen++] = buf[i];
        if (ctx->datalen == 64) {
            sha256_transform(ctx, ctx->data);
            ctx->bitlen += 512;
            ctx->datalen = 0;
        }
    }
}

static void sha256_final_hex(sha256_ctx_t *ctx, char out_hex[65]) {
    size_t i = ctx->datalen;
    ctx->data[i++] = 0x80;
    if (i > 56) {
        while (i < 64) ctx->data[i++] = 0;
        sha256_transform(ctx, ctx->data);
        i = 0;
    }
    while (i < 56) ctx->data[i++] = 0;
    ctx->bitlen += (uint64_t)ctx->datalen * 8ULL;
    for (int j = 0; j < 8; ++j) {
        ctx->data[63 - j] = (uint8_t)(ctx->bitlen >> (j * 8));
    }
    sha256_transform(ctx, ctx->data);
    static const char HEX[] = "0123456789abcdef";
    for (int w = 0; w < 8; ++w) {
        uint32_t v = ctx->state[w];
        for (int b = 0; b < 4; ++b) {
            uint8_t byte = (uint8_t)((v >> ((3 - b) * 8)) & 0xFFU);
            out_hex[(w * 4 + b) * 2]     = HEX[byte >> 4];
            out_hex[(w * 4 + b) * 2 + 1] = HEX[byte & 0x0FU];
        }
    }
    out_hex[64] = '\0';
}

/* ============================================================================
 * PCI Device Context & Low-Level MMIO Helpers
 * ========================================================================== */
typedef struct {
    char             bdf[64];
    char             bar0_path[256];
    char             bar4_path[256];
    bool             mock_mode;
    int              bar0_fd;
    volatile uint8_t *bar0_map;
    size_t           bar0_size;
} fursoy_dev_t;

static volatile sig_atomic_t g_stop_console = 0;

static void handle_stop_signal(int sig) {
    (void)sig;
    g_stop_console = 1;
}

static bool read_sysfs_hex(const char *path, uint32_t *val) {
    FILE *f = fopen(path, "r");
    if (!f) return false;
    unsigned int tmp = 0;
    int n = fscanf(f, "%x", &tmp);
    fclose(f);
    if (n != 1) return false;
    *val = (uint32_t)tmp;
    return true;
}

static int discover_fursoy_bdf(char *out_bdf, size_t out_len) {
    const char *base = "/sys/bus/pci/devices";
    DIR *dir = opendir(base);
    if (!dir) {
        fprintf(stderr, "ERROR: cannot open %s: %s\n", base, strerror(errno));
        return -1;
    }
    struct dirent *ent;
    int found = -1;
    while ((ent = readdir(dir)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        char vpath[320], dpath[320];
        uint32_t vid = 0, did = 0;
        snprintf(vpath, sizeof(vpath), "%s/%s/vendor", base, ent->d_name);
        snprintf(dpath, sizeof(dpath), "%s/%s/device", base, ent->d_name);
        if (read_sysfs_hex(vpath, &vid) && read_sysfs_hex(dpath, &did)) {
            if (vid == FURSOY_PCI_VENDOR_ID && did == FURSOY_PCI_DEVICE_ID) {
                size_t dlen = strlen(ent->d_name);
                if (dlen + 1 <= out_len) {
                    memcpy(out_bdf, ent->d_name, dlen + 1);
                    found = 0;
                    break;
                }
            }
        }
    }
    closedir(dir);
    if (found != 0) {
        fprintf(stderr, "ERROR: no AWS F2 PCI device found matching %04x:%04x\n",
                FURSOY_PCI_VENDOR_ID, FURSOY_PCI_DEVICE_ID);
    }
    return found;
}

static inline uint32_t bar0_read32(const fursoy_dev_t *dev, uint32_t off) {
    uint32_t v = *(const volatile uint32_t *)(dev->bar0_map + off);
    __sync_synchronize();
    return v;
}

static inline void bar0_write32(const fursoy_dev_t *dev, uint32_t off, uint32_t val) {
    __sync_synchronize();
    *(volatile uint32_t *)(dev->bar0_map + off) = val;
    __sync_synchronize();
}

static int dev_open(fursoy_dev_t *dev, const char *bdf_opt,
                    const char *bar0_file, const char *bar4_file) {
    memset(dev, 0, sizeof(*dev));
    dev->bar0_fd = -1;

    if (bar0_file && bar0_file[0]) {
        dev->mock_mode = true;
        snprintf(dev->bdf, sizeof(dev->bdf), "mock");
        snprintf(dev->bar0_path, sizeof(dev->bar0_path), "%s", bar0_file);
        if (bar4_file && bar4_file[0]) {
            snprintf(dev->bar4_path, sizeof(dev->bar4_path), "%s", bar4_file);
        }
    } else {
        if (bdf_opt && bdf_opt[0]) {
            snprintf(dev->bdf, sizeof(dev->bdf), "%s", bdf_opt);
        } else if (discover_fursoy_bdf(dev->bdf, sizeof(dev->bdf)) != 0) {
            return -1;
        }
        /* Ensure PCI memory space is enabled if sysfs enable == 0 */
        char en_path[320];
        snprintf(en_path, sizeof(en_path), "/sys/bus/pci/devices/%s/enable", dev->bdf);
        FILE *ef = fopen(en_path, "r");
        if (ef) {
            int enabled = 0;
            if (fscanf(ef, "%d", &enabled) == 1 && enabled == 0) {
                fclose(ef);
                ef = fopen(en_path, "w");
                if (ef) {
                    fputs("1\n", ef);
                    fclose(ef);
                }
            } else {
                fclose(ef);
            }
        }
        snprintf(dev->bar0_path, sizeof(dev->bar0_path),
                 "/sys/bus/pci/devices/%s/resource0", dev->bdf);
        snprintf(dev->bar4_path, sizeof(dev->bar4_path),
                 "/sys/bus/pci/devices/%s/resource4_wc", dev->bdf);
        if (access(dev->bar4_path, R_OK | W_OK) != 0) {
            snprintf(dev->bar4_path, sizeof(dev->bar4_path),
                     "/sys/bus/pci/devices/%s/resource4", dev->bdf);
        }
    }

    dev->bar0_fd = open(dev->bar0_path, O_RDWR | O_SYNC);
    if (dev->bar0_fd < 0) {
        fprintf(stderr, "ERROR: open BAR0 %s failed: %s\n", dev->bar0_path, strerror(errno));
        return -1;
    }
    struct stat st;
    if (fstat(dev->bar0_fd, &st) != 0 || st.st_size < (off_t)FURSOY_BAR0_MAP_SIZE) {
        fprintf(stderr, "ERROR: BAR0 %s size too small (%lld bytes)\n",
                dev->bar0_path, (long long)(st.st_size));
        close(dev->bar0_fd);
        dev->bar0_fd = -1;
        return -1;
    }
    dev->bar0_size = FURSOY_BAR0_MAP_SIZE;
    void *m = mmap(NULL, dev->bar0_size, PROT_READ | PROT_WRITE, MAP_SHARED, dev->bar0_fd, 0);
    if (m == MAP_FAILED) {
        fprintf(stderr, "ERROR: mmap BAR0 %s failed: %s\n", dev->bar0_path, strerror(errno));
        close(dev->bar0_fd);
        dev->bar0_fd = -1;
        return -1;
    }
    dev->bar0_map = (volatile uint8_t *)m;

    uint32_t magic = bar0_read32(dev, FURSOY_REG_MAGIC);
    if (magic != FURSOY_SHELL_MAGIC) {
        fprintf(stderr, "ERROR: BAR0 REG_MAGIC mismatch: got 0x%08x expected 0x%08x (%s)\n",
                magic, FURSOY_SHELL_MAGIC, dev->bar0_path);
        munmap((void *)dev->bar0_map, dev->bar0_size);
        close(dev->bar0_fd);
        dev->bar0_map = NULL;
        dev->bar0_fd = -1;
        return -1;
    }
    return 0;
}

static void dev_close(fursoy_dev_t *dev) {
    if (dev->bar0_map) {
        munmap((void *)dev->bar0_map, dev->bar0_size);
        dev->bar0_map = NULL;
    }
    if (dev->bar0_fd >= 0) {
        close(dev->bar0_fd);
        dev->bar0_fd = -1;
    }
}

/* ============================================================================
 * Mandatory Fail-Closed BAR4 Safety Guard (AWS Small-Shell 8us PCIS Protection)
 * ========================================================================== */
static int assert_bar4_safe(const fursoy_dev_t *dev, const char *phase) {
    uint32_t ctrl = bar0_read32(dev, FURSOY_REG_CTRL);
    uint32_t stat = bar0_read32(dev, FURSOY_REG_STAT);
    bool ctrl_rst = (ctrl & FURSOY_CTRL_CPU_RST) != 0;
    bool stat_ok  = (stat & FURSOY_STAT_BAR4_SAFE_MASK) == FURSOY_STAT_BAR4_SAFE_MASK;
    if (!ctrl_rst || !stat_ok) {
        fprintf(stderr,
                "BAR4_SAFETY_ABORT (%s): Refusing BAR4 PCIS access! "
                "REG_CTRL=0x%08x (cpu_rst=%u) REG_STAT=0x%08x "
                "(cpu_rst=%u mmcm_locked=%u ddr_ready=%u blk_idle=%u dram_idle=%u)\n",
                phase, ctrl, (unsigned)ctrl_rst, stat,
                (stat & FURSOY_STAT_CPU_RST) ? 1U : 0U,
                (stat & FURSOY_STAT_MMCM_LOCKED) ? 1U : 0U,
                (stat & FURSOY_STAT_DDR_READY) ? 1U : 0U,
                (stat & FURSOY_STAT_BLK_IDLE) ? 1U : 0U,
                (stat & FURSOY_STAT_DRAM_IDLE) ? 1U : 0U);
        return -1;
    }
    return 0;
}

static int check_bar4_bounds(uint64_t off, uint64_t len, const char *win_mode) {
    if (len == 0) {
        fprintf(stderr, "ERROR: BAR4 transfer size must be > 0\n");
        return -1;
    }
    if (off + len < off) {
        fprintf(stderr, "ERROR: BAR4 offset + length overflow\n");
        return -1;
    }
    bool in_dram = ((off + len) <= (FURSOY_BAR4_DRAM_BASE + FURSOY_BAR4_DRAM_SIZE));
    bool in_blk  = (off >= FURSOY_BAR4_BLK_BASE) &&
                   ((off + len) <= (FURSOY_BAR4_BLK_BASE + FURSOY_BAR4_BLK_SIZE));
    if (win_mode && strcmp(win_mode, "dram") == 0) {
        if (!in_dram) {
            fprintf(stderr, "ERROR: BAR4 range [0x%" PRIx64 ", +0x%" PRIx64 ") outside M1 DRAM [0x0, 256MiB)\n",
                    off, len);
            return -1;
        }
        return 0;
    }
    if (win_mode && strcmp(win_mode, "blk") == 0) {
        if (!in_blk) {
            fprintf(stderr, "ERROR: BAR4 range [0x%" PRIx64 ", +0x%" PRIx64 ") outside M2 VirtIO-blk [0x1_0000_0000, +2GiB)\n",
                    off, len);
            return -1;
        }
        return 0;
    }
    if (win_mode != NULL) {
        fprintf(stderr, "ERROR: unknown BAR4 window mode '%s' (expected 'dram' or 'blk')\n", win_mode);
        return -1;
    }
    if (!in_dram && !in_blk) {
        fprintf(stderr, "ERROR: BAR4 range [0x%" PRIx64 ", +0x%" PRIx64 ") outside allowed M1 DRAM and M2 VirtIO-blk windows\n",
                off, len);
        return -1;
    }
    return 0;
}

static void mmio_copy_to_bar4(volatile uint8_t *dst, const uint8_t *src, size_t n) {
    size_t i = 0;
    while (i + 8 <= n && (((uintptr_t)(dst + i) & 7U) == 0)) {
        uint64_t w;
        memcpy(&w, src + i, 8);
        *(volatile uint64_t *)(dst + i) = w;
        i += 8;
    }
    while (i < n) {
        dst[i] = src[i];
        i++;
    }
    __sync_synchronize();
}

static void mmio_copy_from_bar4(uint8_t *dst, const volatile uint8_t *src, size_t n) {
    __sync_synchronize();
    size_t i = 0;
    while (i + 8 <= n && (((uintptr_t)(src + i) & 7U) == 0)) {
        uint64_t w = *(const volatile uint64_t *)(src + i);
        memcpy(dst + i, &w, 8);
        i += 8;
    }
    while (i < n) {
        dst[i] = src[i];
        i++;
    }
    __sync_synchronize();
}

/* ============================================================================
 * Subcommand Implementations
 * ========================================================================== */
static int cmd_status(const fursoy_dev_t *dev, bool as_json) {
    uint32_t ctrl      = bar0_read32(dev, FURSOY_REG_CTRL);
    uint32_t stat      = bar0_read32(dev, FURSOY_REG_STAT);
    uint32_t magic     = bar0_read32(dev, FURSOY_REG_MAGIC);
    uint32_t tx_ovf    = bar0_read32(dev, FURSOY_REG_TX_OVF);
    uint32_t cap_lo    = bar0_read32(dev, FURSOY_REG_BLK_CAP_LO);
    uint32_t cap_hi    = bar0_read32(dev, FURSOY_REG_BLK_CAP_HI);
    uint32_t dram_err  = bar0_read32(dev, FURSOY_REG_DRAM_ERR);
    uint32_t blk_err   = bar0_read32(dev, FURSOY_REG_BLK_ERR);
    uint32_t mcyc_lo   = bar0_read32(dev, FURSOY_REG_MCYCLE_LO);
    uint32_t mcyc_hi   = bar0_read32(dev, FURSOY_REG_MCYCLE_HI);
    uint32_t mins_lo   = bar0_read32(dev, FURSOY_REG_MINSTRET_LO);
    uint32_t mins_hi   = bar0_read32(dev, FURSOY_REG_MINSTRET_HI);
    uint32_t diag      = bar0_read32(dev, FURSOY_REG_DIAG);
    uint32_t dbg_pc_lo = bar0_read32(dev, FURSOY_REG_DBG_PC_LO);
    uint32_t dbg_pc_hi = bar0_read32(dev, FURSOY_REG_DBG_PC_HI);
    uint32_t dbg_core  = bar0_read32(dev, FURSOY_REG_DBG_CORE_STAT);
    uint32_t dbg_mem   = bar0_read32(dev, FURSOY_REG_DBG_MEM_STAT);

    uint64_t blk_cap   = ((uint64_t)cap_hi << 32) | cap_lo;
    uint64_t mcycle    = ((uint64_t)mcyc_hi << 32) | mcyc_lo;
    uint64_t minstret  = ((uint64_t)mins_hi << 32) | mins_lo;
    uint64_t dbg_pc    = ((uint64_t)dbg_pc_hi << 32) | dbg_pc_lo;

    unsigned cpu_rst     = (stat & FURSOY_STAT_CPU_RST) ? 1U : 0U;
    unsigned mmcm_locked = (stat & FURSOY_STAT_MMCM_LOCKED) ? 1U : 0U;
    unsigned ddr_ready   = (stat & FURSOY_STAT_DDR_READY) ? 1U : 0U;
    unsigned blk_idle    = (stat & FURSOY_STAT_BLK_IDLE) ? 1U : 0U;
    unsigned tx_empty    = (stat & FURSOY_STAT_TX_EMPTY) ? 1U : 0U;
    unsigned tx_full     = (stat & FURSOY_STAT_TX_FULL) ? 1U : 0U;
    unsigned dram_idle   = (stat & FURSOY_STAT_DRAM_IDLE) ? 1U : 0U;
    unsigned rx_full     = (stat & FURSOY_STAT_RX_FULL) ? 1U : 0U;
    unsigned num_harts   = (stat >> FURSOY_STAT_HARTS_SHIFT) & FURSOY_STAT_HARTS_MASK;
    unsigned tx_count    = (stat >> FURSOY_STAT_TXCNT_SHIFT) & FURSOY_STAT_TXCNT_MASK;
    bool bar4_safe       = ((ctrl & FURSOY_CTRL_CPU_RST) != 0) &&
                           ((stat & FURSOY_STAT_BAR4_SAFE_MASK) == FURSOY_STAT_BAR4_SAFE_MASK);

    if (as_json) {
        printf("{\n"
               "  \"bdf\": \"%s\",\n"
               "  \"magic\": \"0x%08x\",\n"
               "  \"reg_ctrl\": \"0x%08x\",\n"
               "  \"reg_stat\": \"0x%08x\",\n"
               "  \"ctrl_cpu_rst\": %u,\n"
               "  \"ctrl_frontend_en\": %u,\n"
               "  \"cpu_rst\": %u,\n"
               "  \"mmcm_locked\": %u,\n"
               "  \"ddr_ready\": %u,\n"
               "  \"dram_idle\": %u,\n"
               "  \"blk_idle\": %u,\n"
               "  \"bar4_safe\": %s,\n"
               "  \"num_harts\": %u,\n"
               "  \"tx_empty\": %u,\n"
               "  \"tx_full\": %u,\n"
               "  \"tx_count\": %u,\n"
               "  \"rx_full\": %u,\n"
               "  \"tx_overflow_cnt\": %u,\n"
               "  \"dram_err_cnt\": %u,\n"
               "  \"blk_err_cnt\": %u,\n"
               "  \"blk_capacity_sectors\": %" PRIu64 ",\n"
               "  \"hart0_mcycle\": %" PRIu64 ",\n"
               "  \"hart0_minstret\": %" PRIu64 ",\n"
               "  \"diag_wfi_sleep\": %u,\n"
               "  \"diag_retire_exc\": %u,\n"
               "  \"dbg_pc\": \"0x%016" PRIx64 "\",\n"
               "  \"dbg_core_stat_raw\": \"0x%08x\",\n"
               "  \"dbg_mem_stat_raw\": \"0x%08x\",\n"
               "  \"dbg_core_stat\": {\n"
               "    \"rob_empty\": %u,\n"
               "    \"rob_full\": %u,\n"
               "    \"rob_count\": %u,\n"
               "    \"priv_mode\": %u,\n"
               "    \"sstatus_sie\": %u,\n"
               "    \"lq_wait_trans_any\": %u,\n"
               "    \"sq_wait_trans_any\": %u,\n"
               "    \"sq_empty\": %u,\n"
               "    \"l1d_quiescent\": %u,\n"
               "    \"amo_line_lock_q\": %u,\n"
               "    \"amo_state_q\": %u,\n"
               "    \"sc_state_q\": %u,\n"
               "    \"ptw_state\": %u,\n"
               "    \"trt_any_valid\": %u,\n"
               "    \"l1d_mshr_valid_any\": %u\n"
               "  },\n"
               "  \"dbg_mem_stat\": {\n"
               "    \"itlb_busy\": %u,\n"
               "    \"l1i_mshr_valid_any\": %u,\n"
               "    \"l1d_wbb_valid_any\": %u,\n"
               "    \"coh_dmshr_valid_any\": %u,\n"
               "    \"coh_snoop_active\": %u,\n"
               "    \"coh_dma_busy\": %u,\n"
               "    \"port2_busy\": %u,\n"
               "    \"port3_busy\": %u,\n"
               "    \"p3_dtlb_retry_q\": %u,\n"
               "    \"dtlb_miss_alloc_o\": %u,\n"
               "    \"lq_count\": %u\n"
               "  }\n"
               "}\n",
               dev->bdf, magic, ctrl, stat,
               (ctrl & FURSOY_CTRL_CPU_RST) ? 1U : 0U,
               (ctrl & FURSOY_CTRL_FRONTEND_EN) ? 1U : 0U,
               cpu_rst, mmcm_locked, ddr_ready, dram_idle, blk_idle,
               bar4_safe ? "true" : "false",
               num_harts, tx_empty, tx_full, tx_count, rx_full,
               tx_ovf, dram_err, blk_err, blk_cap, mcycle, minstret,
               diag & 0x0FU, (diag >> 4) & 0x0FU,
               dbg_pc, dbg_core, dbg_mem,
               (dbg_core & FURSOY_DBG_CORE_ROB_EMPTY) ? 1U : 0U,
               (dbg_core & FURSOY_DBG_CORE_ROB_FULL) ? 1U : 0U,
               (dbg_core >> FURSOY_DBG_CORE_ROB_COUNT_SHIFT) & FURSOY_DBG_CORE_ROB_COUNT_MASK,
               (dbg_core >> FURSOY_DBG_CORE_PRIV_SHIFT) & FURSOY_DBG_CORE_PRIV_MASK,
               (dbg_core & FURSOY_DBG_CORE_SSTATUS_SIE) ? 1U : 0U,
               (dbg_core & FURSOY_DBG_CORE_LQ_WAIT_TRANS) ? 1U : 0U,
               (dbg_core & FURSOY_DBG_CORE_SQ_WAIT_TRANS) ? 1U : 0U,
               (dbg_core & FURSOY_DBG_CORE_SQ_EMPTY) ? 1U : 0U,
               (dbg_core & FURSOY_DBG_CORE_L1D_QUIESCENT) ? 1U : 0U,
               (dbg_core & FURSOY_DBG_CORE_AMO_LINE_LOCK) ? 1U : 0U,
               (dbg_core >> FURSOY_DBG_CORE_AMO_STATE_SHIFT) & FURSOY_DBG_CORE_AMO_STATE_MASK,
               (dbg_core >> FURSOY_DBG_CORE_SC_STATE_SHIFT) & FURSOY_DBG_CORE_SC_STATE_MASK,
               (dbg_core >> FURSOY_DBG_CORE_PTW_STATE_SHIFT) & FURSOY_DBG_CORE_PTW_STATE_MASK,
               (dbg_core & FURSOY_DBG_CORE_TRT_ANY_VALID) ? 1U : 0U,
               (dbg_core & FURSOY_DBG_CORE_L1D_MSHR_VALID) ? 1U : 0U,
               (dbg_mem & FURSOY_DBG_MEM_ITLB_BUSY) ? 1U : 0U,
               (dbg_mem & FURSOY_DBG_MEM_L1I_MSHR_VALID) ? 1U : 0U,
               (dbg_mem & FURSOY_DBG_MEM_L1D_WBB_VALID) ? 1U : 0U,
               (dbg_mem & FURSOY_DBG_MEM_COH_DMSHR_VALID) ? 1U : 0U,
               (dbg_mem & FURSOY_DBG_MEM_COH_SNOOP_ACTIVE) ? 1U : 0U,
               (dbg_mem & FURSOY_DBG_MEM_COH_DMA_BUSY) ? 1U : 0U,
               (dbg_mem & FURSOY_DBG_MEM_PORT2_BUSY) ? 1U : 0U,
               (dbg_mem & FURSOY_DBG_MEM_PORT3_BUSY) ? 1U : 0U,
               (dbg_mem & FURSOY_DBG_MEM_P3_DTLB_RETRY) ? 1U : 0U,
               (dbg_mem & FURSOY_DBG_MEM_DTLB_MISS_ALLOC) ? 1U : 0U,
               (dbg_mem >> FURSOY_DBG_MEM_LQ_COUNT_SHIFT) & FURSOY_DBG_MEM_LQ_COUNT_MASK);
    } else {
        printf("bdf=%s magic=0x%08x harts=%u ctrl=0x%08x stat=0x%08x "
               "cpu_rst=%u mmcm=%u ddr=%u dram_idle=%u blk_idle=%u bar4_safe=%u "
               "tx_cnt=%u tx_ovf=%u dram_err=%u blk_err=%u blk_cap=%" PRIu64 " "
               "mcycle=%" PRIu64 " minstret=%" PRIu64 " "
               "dbg_pc=0x%016" PRIx64 " dbg_core=0x%08x dbg_mem=0x%08x\n",
               dev->bdf, magic, num_harts, ctrl, stat,
               cpu_rst, mmcm_locked, ddr_ready, dram_idle, blk_idle,
               bar4_safe ? 1U : 0U, tx_count, tx_ovf, dram_err, blk_err,
               blk_cap, mcycle, minstret, dbg_pc, dbg_core, dbg_mem);
    }
    return 0;
}

static int cmd_reset(const fursoy_dev_t *dev, bool assert_rst, int wait_ms) {
    uint32_t val = FURSOY_CTRL_FRONTEND_EN | (assert_rst ? FURSOY_CTRL_CPU_RST : 0U);
    bar0_write32(dev, FURSOY_REG_CTRL, val);

    if (assert_rst && wait_ms > 0) {
        int waited = 0;
        while (waited <= wait_ms) {
            uint32_t stat = bar0_read32(dev, FURSOY_REG_STAT);
            if ((stat & (FURSOY_STAT_CPU_RST | FURSOY_STAT_DRAM_IDLE | FURSOY_STAT_BLK_IDLE)) ==
                (FURSOY_STAT_CPU_RST | FURSOY_STAT_DRAM_IDLE | FURSOY_STAT_BLK_IDLE)) {
                printf("RESET_ASSERTED_QUIESCENT stat=0x%08x waited_ms=%d\n", stat, waited);
                return 0;
            }
            struct timespec ts = {0, 1000000L}; /* 1 ms */
            nanosleep(&ts, NULL);
            waited += 1;
        }
        uint32_t stat = bar0_read32(dev, FURSOY_REG_STAT);
        fprintf(stderr, "ERROR: timed out after %d ms waiting for dram_idle && blk_idle (stat=0x%08x)\n",
                wait_ms, stat);
        return -1;
    }

    uint32_t stat = bar0_read32(dev, FURSOY_REG_STAT);
    printf("RESET_%s ctrl=0x%08x stat=0x%08x\n", assert_rst ? "ASSERTED" : "RELEASED", val, stat);
    return 0;
}

static int cmd_set_blk_cap(const fursoy_dev_t *dev, uint64_t sectors) {
    uint32_t ctrl = bar0_read32(dev, FURSOY_REG_CTRL);
    uint32_t stat = bar0_read32(dev, FURSOY_REG_STAT);
    if (((ctrl & FURSOY_CTRL_CPU_RST) == 0) || ((stat & FURSOY_STAT_CPU_RST) == 0)) {
        fprintf(stderr, "ERROR: refusing set-blk-cap while cpu_rst==0 (ctrl=0x%08x stat=0x%08x)\n",
                ctrl, stat);
        return -1;
    }
    if (sectors > FURSOY_BLK_MAX_SECTORS) {
        fprintf(stderr, "ERROR: blk_capacity_sectors %" PRIu64 " exceeds 2 GiB max (%" PRIu64 ")\n",
                sectors, (uint64_t)FURSOY_BLK_MAX_SECTORS);
        return -1;
    }
    bar0_write32(dev, FURSOY_REG_BLK_CAP_LO, (uint32_t)(sectors & 0xFFFFFFFFULL));
    bar0_write32(dev, FURSOY_REG_BLK_CAP_HI, (uint32_t)(sectors >> 32));
    uint64_t rb = ((uint64_t)bar0_read32(dev, FURSOY_REG_BLK_CAP_HI) << 32) |
                   bar0_read32(dev, FURSOY_REG_BLK_CAP_LO);
    if (rb != sectors) {
        fprintf(stderr, "ERROR: blk_cap readback mismatch: wrote %" PRIu64 ", read %" PRIu64 "\n",
                sectors, rb);
        return -1;
    }
    printf("BLK_CAP_SET sectors=%" PRIu64 "\n", rb);
    return 0;
}

static int cmd_load_file(const fursoy_dev_t *dev, uint64_t bar4_off,
                         const char *file_path, const char *win_mode, bool verify) {
    struct stat fst;
    if (stat(file_path, &fst) != 0 || fst.st_size <= 0) {
        fprintf(stderr, "ERROR: stat %s failed or empty file: %s\n", file_path, strerror(errno));
        return -1;
    }
    uint64_t total_len = (uint64_t)fst.st_size;
    if (check_bar4_bounds(bar4_off, total_len, win_mode) != 0) return -1;
    if (assert_bar4_safe(dev, "pre-load") != 0) return -1;

    int src_fd = open(file_path, O_RDONLY);
    if (src_fd < 0) {
        fprintf(stderr, "ERROR: open %s failed: %s\n", file_path, strerror(errno));
        return -1;
    }
    int bar4_fd = open(dev->bar4_path, O_RDWR | O_SYNC);
    if (bar4_fd < 0) {
        fprintf(stderr, "ERROR: open BAR4 %s failed: %s\n", dev->bar4_path, strerror(errno));
        close(src_fd);
        return -1;
    }

    const size_t CHUNK = 16U * 1024U * 1024U; /* 16 MiB page-aligned streaming window */
    uint8_t *io_buf = (uint8_t *)malloc(CHUNK);
    uint8_t *rb_buf = verify ? (uint8_t *)malloc(CHUNK) : NULL;
    if (!io_buf || (verify && !rb_buf)) {
        fprintf(stderr, "ERROR: OOM allocating BAR4 transfer buffer\n");
        free(io_buf); free(rb_buf); close(bar4_fd); close(src_fd);
        return -1;
    }

    sha256_ctx_t src_sha, rb_sha;
    sha256_init(&src_sha);
    sha256_init(&rb_sha);

    int rc = 0;
    uint64_t done = 0;
    while (done < total_len) {
        if (assert_bar4_safe(dev, "chunk-load") != 0) { rc = -1; break; }
        size_t to_read = (total_len - done > CHUNK) ? CHUNK : (size_t)(total_len - done);
        size_t got = 0;
        while (got < to_read) {
            size_t rem = to_read - got;
            if (rem > CHUNK - got) rem = CHUNK - got;
            ssize_t r = read(src_fd, io_buf + got, rem);
            if (r <= 0) {
                fprintf(stderr, "ERROR: short read on %s at %" PRIu64 "\n", file_path, done + got);
                rc = -1; break;
            }
            got += (size_t)r;
        }
        if (rc != 0) break;

        uint64_t cur_off = bar4_off + done;
        uint64_t map_base = cur_off & ~0xFFFULL;
        size_t   page_delta = (size_t)(cur_off - map_base);
        size_t   map_len = (page_delta + to_read + 0xFFFU) & ~0xFFFU;

        void *m = mmap(NULL, map_len, PROT_READ | PROT_WRITE, MAP_SHARED, bar4_fd, (off_t)map_base);
        if (m == MAP_FAILED) {
            fprintf(stderr, "ERROR: mmap BAR4 %s off=0x%" PRIx64 " len=%zu failed: %s\n",
                    dev->bar4_path, map_base, map_len, strerror(errno));
            rc = -1; break;
        }
        volatile uint8_t *dst = (volatile uint8_t *)m + page_delta;
        mmio_copy_to_bar4(dst, io_buf, to_read);
        sha256_update(&src_sha, io_buf, to_read);

        if (verify) {
            mmio_copy_from_bar4(rb_buf, dst, to_read);
            sha256_update(&rb_sha, rb_buf, to_read);
            if (memcmp(io_buf, rb_buf, to_read) != 0) {
                fprintf(stderr, "ERROR: BAR4 readback mismatch at off=0x%" PRIx64 "\n", cur_off);
                munmap(m, map_len);
                rc = -1; break;
            }
        }
        munmap(m, map_len);
        done += to_read;
    }

    free(io_buf);
    free(rb_buf);
    close(bar4_fd);
    close(src_fd);

    if (rc == 0 && assert_bar4_safe(dev, "post-load") != 0) rc = -1;
    if (rc != 0) return -1;

    char src_hex[65], rb_hex[65];
    sha256_final_hex(&src_sha, src_hex);
    if (verify) {
        sha256_final_hex(&rb_sha, rb_hex);
        if (strcmp(src_hex, rb_hex) != 0) {
            fprintf(stderr, "ERROR: SHA-256 mismatch src=%s rb=%s\n", src_hex, rb_hex);
            return -1;
        }
        printf("BAR4_LOAD_OK bar4_off=0x%" PRIx64 " bytes=%" PRIu64 " verify=1 sha256=%s\n",
               bar4_off, total_len, src_hex);
    } else {
        printf("BAR4_LOAD_OK bar4_off=0x%" PRIx64 " bytes=%" PRIu64 " verify=0 sha256=%s\n",
               bar4_off, total_len, src_hex);
    }
    return 0;
}

static int cmd_dump_file(const fursoy_dev_t *dev, uint64_t bar4_off,
                         uint64_t total_len, const char *out_path, const char *win_mode) {
    if (check_bar4_bounds(bar4_off, total_len, win_mode) != 0) return -1;
    if (assert_bar4_safe(dev, "pre-dump") != 0) return -1;

    int out_fd = open(out_path, O_CREAT | O_TRUNC | O_WRONLY, 0644);
    if (out_fd < 0) {
        fprintf(stderr, "ERROR: open output %s failed: %s\n", out_path, strerror(errno));
        return -1;
    }
    int bar4_fd = open(dev->bar4_path, O_RDWR | O_SYNC);
    if (bar4_fd < 0) {
        fprintf(stderr, "ERROR: open BAR4 %s failed: %s\n", dev->bar4_path, strerror(errno));
        close(out_fd);
        return -1;
    }

    const size_t CHUNK = 16U * 1024U * 1024U;
    uint8_t *io_buf = (uint8_t *)malloc(CHUNK);
    if (!io_buf) {
        fprintf(stderr, "ERROR: OOM allocating dump buffer\n");
        close(bar4_fd); close(out_fd);
        return -1;
    }

    sha256_ctx_t sha;
    sha256_init(&sha);
    int rc = 0;
    uint64_t done = 0;
    while (done < total_len) {
        if (assert_bar4_safe(dev, "chunk-dump") != 0) { rc = -1; break; }
        size_t n = (total_len - done > CHUNK) ? CHUNK : (size_t)(total_len - done);
        uint64_t cur_off = bar4_off + done;
        uint64_t map_base = cur_off & ~0xFFFULL;
        size_t   page_delta = (size_t)(cur_off - map_base);
        size_t   map_len = (page_delta + n + 0xFFFU) & ~0xFFFU;

        void *m = mmap(NULL, map_len, PROT_READ, MAP_SHARED, bar4_fd, (off_t)map_base);
        if (m == MAP_FAILED) {
            fprintf(stderr, "ERROR: mmap BAR4 %s off=0x%" PRIx64 " len=%zu failed: %s\n",
                    dev->bar4_path, map_base, map_len, strerror(errno));
            rc = -1; break;
        }
        mmio_copy_from_bar4(io_buf, (const volatile uint8_t *)m + page_delta, n);
        munmap(m, map_len);

        sha256_update(&sha, io_buf, n);
        size_t written = 0;
        while (written < n) {
            ssize_t w = write(out_fd, io_buf + written, n - written);
            if (w <= 0) {
                fprintf(stderr, "ERROR: write %s failed: %s\n", out_path, strerror(errno));
                rc = -1; break;
            }
            written += (size_t)w;
        }
        if (rc != 0) break;
        done += n;
    }

    free(io_buf);
    close(bar4_fd);
    close(out_fd);

    if (rc == 0 && assert_bar4_safe(dev, "post-dump") != 0) rc = -1;
    if (rc != 0) return -1;

    char hex[65];
    sha256_final_hex(&sha, hex);
    printf("BAR4_DUMP_OK bar4_off=0x%" PRIx64 " bytes=%" PRIu64 " out=%s sha256=%s\n",
           bar4_off, total_len, out_path, hex);
    return 0;
}

static uint64_t monotonic_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)(ts.tv_nsec / 1000L);
}

static int cmd_zero_bar4(const fursoy_dev_t *dev, uint64_t bar4_off,
                         uint64_t total_len, const char *win_mode, bool verify) {
    if ((bar4_off & 63ULL) != 0 || (total_len & 63ULL) != 0) {
        fprintf(stderr,
                "ERROR: BAR4 zero offset (0x%" PRIx64 ") and size (%" PRIu64
                ") must be 64-byte ECC-line aligned\n",
                bar4_off, total_len);
        return -1;
    }
    if (check_bar4_bounds(bar4_off, total_len, win_mode) != 0) return -1;
    if (assert_bar4_safe(dev, "pre-zero") != 0) return -1;

    int bar4_fd = open(dev->bar4_path, O_RDWR | O_SYNC);
    if (bar4_fd < 0) {
        fprintf(stderr, "ERROR: open BAR4 %s failed: %s\n", dev->bar4_path, strerror(errno));
        return -1;
    }

    const size_t CHUNK = 16U * 1024U * 1024U; /* 16 MiB page-aligned streaming window */
    uint8_t *rb_buf = verify ? (uint8_t *)malloc(CHUNK) : NULL;
    if (verify && !rb_buf) {
        fprintf(stderr, "ERROR: OOM allocating BAR4 zero-verify buffer\n");
        close(bar4_fd);
        return -1;
    }

    uint64_t t0_us = monotonic_us();
    int rc = 0;
    uint64_t done = 0;
    while (done < total_len) {
        if (assert_bar4_safe(dev, "chunk-zero") != 0) { rc = -1; break; }
        size_t n = (total_len - done > CHUNK) ? CHUNK : (size_t)(total_len - done);
        uint64_t cur_off = bar4_off + done;
        uint64_t map_base = cur_off & ~0xFFFULL;
        size_t   page_delta = (size_t)(cur_off - map_base);
        size_t   map_len = (page_delta + n + 0xFFFU) & ~0xFFFU;

        void *m = mmap(NULL, map_len, PROT_READ | PROT_WRITE, MAP_SHARED, bar4_fd, (off_t)map_base);
        if (m == MAP_FAILED) {
            fprintf(stderr, "ERROR: mmap BAR4 %s off=0x%" PRIx64 " len=%zu failed: %s\n",
                    dev->bar4_path, map_base, map_len, strerror(errno));
            rc = -1; break;
        }
        volatile uint8_t *dst = (volatile uint8_t *)m + page_delta;
        for (size_t off = 0; off < n; off += 8) {
            *(volatile uint64_t *)(dst + off) = 0ULL;
        }
        __sync_synchronize();

        if (verify) {
            mmio_copy_from_bar4(rb_buf, dst, n);
            for (size_t off = 0; off < n; ++off) {
                if (rb_buf[off] != 0) {
                    fprintf(stderr,
                            "ERROR: BAR4 zero-verify non-zero byte 0x%02x at off=0x%" PRIx64 "\n",
                            rb_buf[off], cur_off + off);
                    rc = -1; break;
                }
            }
        }
        munmap(m, map_len);
        if (rc != 0) break;
        done += n;
    }

    free(rb_buf);
    close(bar4_fd);

    if (rc == 0 && assert_bar4_safe(dev, "post-zero") != 0) rc = -1;
    if (rc != 0) return -1;

    uint64_t elapsed_ms = (monotonic_us() - t0_us) / 1000ULL;
    printf("BAR4_ZERO_OK offset=0x%" PRIx64 " size=%" PRIu64 " verify=%d elapsed_ms=%" PRIu64 "\n",
           bar4_off, total_len, verify ? 1 : 0, elapsed_ms);
    return 0;
}

static size_t drain_uart_tx(const fursoy_dev_t *dev, FILE *log_fp, bool to_stdout, size_t max_bytes) {
    size_t count = 0;
    uint8_t buf[1024];
    while (max_bytes == 0 || count < max_bytes) {
        size_t batch = 0;
        while (batch < sizeof(buf) && (max_bytes == 0 || (count + batch) < max_bytes)) {
            uint32_t v = bar0_read32(dev, FURSOY_REG_UART_TX);
            if ((v & FURSOY_UART_TX_VALID) == 0) break;
            buf[batch++] = (uint8_t)(v & FURSOY_UART_TX_DATA_MASK);
        }
        if (batch == 0) break;
        if (log_fp) {
            fwrite(buf, 1, batch, log_fp);
            fflush(log_fp);
        }
        if (to_stdout) {
            fwrite(buf, 1, batch, stdout);
            fflush(stdout);
        }
        count += batch;
    }
    return count;
}

static int push_uart_rx_bytes(const fursoy_dev_t *dev, const uint8_t *bytes, size_t len, int timeout_ms) {
    uint32_t stat = bar0_read32(dev, FURSOY_REG_STAT);
    if ((stat & FURSOY_STAT_CPU_RST) != 0) {
        fprintf(stderr, "ERROR: refusing UART RX push while cpu_rst==1 (stat=0x%08x)\n", stat);
        return -1;
    }
    uint64_t limit_us = (timeout_ms > 0) ? ((uint64_t)timeout_ms * 1000ULL) : 0ULL;
    for (size_t i = 0; i < len; ++i) {
        uint64_t t0_us = monotonic_us();
        while ((bar0_read32(dev, FURSOY_REG_STAT) & FURSOY_STAT_RX_FULL) != 0) {
            if ((monotonic_us() - t0_us) >= limit_us) {
                fprintf(stderr, "ERROR: UART RX FIFO full timeout (%d ms) at byte %zu/%zu\n",
                        timeout_ms, i, len);
                return -1;
            }
            struct timespec ts = {0, 100000L}; /* 100 us */
            nanosleep(&ts, NULL);
        }
        bar0_write32(dev, FURSOY_REG_UART_RX, (uint32_t)bytes[i]);
    }
    return 0;
}

static int cmd_console(const fursoy_dev_t *dev, const char *log_path, int rx_timeout_ms) {
    FILE *log_fp = NULL;
    if (log_path && log_path[0]) {
        log_fp = fopen(log_path, "ab");
        if (!log_fp) {
            fprintf(stderr, "ERROR: open console log %s failed: %s\n", log_path, strerror(errno));
            return -1;
        }
    }

    signal(SIGINT, handle_stop_signal);
    signal(SIGTERM, handle_stop_signal);

    int stdin_flags = fcntl(STDIN_FILENO, F_GETFL, 0);
    if (stdin_flags >= 0) {
        fcntl(STDIN_FILENO, F_SETFL, stdin_flags | O_NONBLOCK);
    }
    bool stdin_open = true;
    int console_rc = 0;

    while (!g_stop_console) {
        size_t drained = drain_uart_tx(dev, log_fp, true, 4096);
        if (stdin_open) {
            struct pollfd pfd = { .fd = STDIN_FILENO, .events = POLLIN };
            int pr = poll(&pfd, 1, 0);
            if (pr > 0) {
                if (pfd.revents & POLLIN) {
                    uint8_t rx_buf[256];
                    ssize_t r = read(STDIN_FILENO, rx_buf, sizeof(rx_buf));
                    if (r > 0) {
                        if (push_uart_rx_bytes(dev, rx_buf, (size_t)r, rx_timeout_ms) != 0) {
                            console_rc = -1;
                            break;
                        }
                    } else if (r == 0) {
                        stdin_open = false;
                    }
                } else if (pfd.revents & (POLLHUP | POLLERR)) {
                    stdin_open = false;
                }
            }
        }
        if (drained == 0) {
            struct timespec ts = {0, 200000L}; /* 200 us poll interval */
            nanosleep(&ts, NULL);
        }
    }

    /* Final bounded drain (16 KiB hardware TX FIFO depth) before exit */
    drain_uart_tx(dev, log_fp, true, 16384);
    if (log_fp) fclose(log_fp);
    return console_rc;
}

/* ============================================================================
 * CLI Entry Point
 * ========================================================================== */
static void usage(const char *prog) {
    fprintf(stderr,
        "Usage: %s [--bdf BDF | --bar0-file PATH --bar4-file PATH] <cmd> [args]\n"
        "Commands:\n"
        "  status [--json]\n"
        "  reset <assert|release> [--wait-quiescent-ms N]\n"
        "  set-blk-cap <sectors>\n"
        "  load-file --bar4-offset HEX --file PATH [--verify] [--bar4-window dram|blk]\n"
        "  dump-file --bar4-offset HEX --size BYTES --out PATH [--bar4-window dram|blk]\n"
        "  zero --offset HEX --size BYTES [--verify] [--bar4-window dram|blk]\n"
        "  zero-dram [--offset HEX] [--size BYTES] [--verify]\n"
        "  uart-drain [--max-bytes N]\n"
        "  uart-send --text STR [--rx-timeout-ms N]\n"
        "  console [--log PATH] [--rx-timeout-ms N]\n",
        prog);
}

static uint64_t parse_u64(const char *s) {
    char *end = NULL;
    errno = 0;
    unsigned long long v = strtoull(s, &end, 0);
    if (errno != 0 || !end || *end != '\0') {
        fprintf(stderr, "ERROR: invalid integer: %s\n", s);
        exit(2);
    }
    return (uint64_t)v;
}

int main(int argc, char **argv) {
    const char *bdf = NULL;
    const char *bar0_file = NULL;
    const char *bar4_file = NULL;

    int i = 1;
    while (i < argc && strncmp(argv[i], "--", 2) == 0) {
        if (strcmp(argv[i], "--bdf") == 0 && i + 1 < argc) {
            bdf = argv[++i];
        } else if (strcmp(argv[i], "--bar0-file") == 0 && i + 1 < argc) {
            bar0_file = argv[++i];
        } else if (strcmp(argv[i], "--bar4-file") == 0 && i + 1 < argc) {
            bar4_file = argv[++i];
        } else if (strcmp(argv[i], "--help") == 0) {
            usage(argv[0]);
            return 0;
        } else {
            fprintf(stderr, "ERROR: unknown global option %s\n", argv[i]);
            usage(argv[0]);
            return 2;
        }
        i++;
    }
    if (i >= argc) {
        usage(argv[0]);
        return 2;
    }
    const char *cmd = argv[i++];

    fursoy_dev_t dev;
    if (dev_open(&dev, bdf, bar0_file, bar4_file) != 0) {
        return 1;
    }

    int rc = 0;
    if (strcmp(cmd, "status") == 0) {
        bool as_json = (i < argc && strcmp(argv[i], "--json") == 0);
        rc = cmd_status(&dev, as_json);
    } else if (strcmp(cmd, "reset") == 0) {
        if (i >= argc) { usage(argv[0]); rc = 2; }
        else {
            bool assert_rst = false;
            if (strcmp(argv[i], "assert") == 0) assert_rst = true;
            else if (strcmp(argv[i], "release") == 0) assert_rst = false;
            else { fprintf(stderr, "ERROR: reset expects assert|release\n"); rc = 2; }
            int wait_ms = 0;
            i++;
            while (rc == 0 && i < argc) {
                if (strcmp(argv[i], "--wait-quiescent-ms") == 0 && i + 1 < argc) {
                    wait_ms = (int)parse_u64(argv[++i]);
                } else {
                    fprintf(stderr, "ERROR: unknown reset option %s\n", argv[i]);
                    rc = 2;
                }
                i++;
            }
            if (rc == 0) rc = cmd_reset(&dev, assert_rst, wait_ms);
        }
    } else if (strcmp(cmd, "set-blk-cap") == 0) {
        if (i >= argc) { usage(argv[0]); rc = 2; }
        else rc = cmd_set_blk_cap(&dev, parse_u64(argv[i]));
    } else if (strcmp(cmd, "load-file") == 0) {
        uint64_t off = 0; bool have_off = false;
        const char *fpath = NULL; const char *win = NULL; bool verify = false;
        while (i < argc) {
            if (strcmp(argv[i], "--bar4-offset") == 0 && i + 1 < argc) { off = parse_u64(argv[++i]); have_off = true; }
            else if (strcmp(argv[i], "--file") == 0 && i + 1 < argc) { fpath = argv[++i]; }
            else if (strcmp(argv[i], "--bar4-window") == 0 && i + 1 < argc) { win = argv[++i]; }
            else if (strcmp(argv[i], "--verify") == 0) { verify = true; }
            else { fprintf(stderr, "ERROR: unknown load-file option %s\n", argv[i]); rc = 2; break; }
            i++;
        }
        if (rc == 0 && (!have_off || !fpath)) { usage(argv[0]); rc = 2; }
        if (rc == 0) rc = cmd_load_file(&dev, off, fpath, win, verify);
    } else if (strcmp(cmd, "dump-file") == 0) {
        uint64_t off = 0, sz = 0; bool have_off = false, have_sz = false;
        const char *outp = NULL; const char *win = NULL;
        while (i < argc) {
            if (strcmp(argv[i], "--bar4-offset") == 0 && i + 1 < argc) { off = parse_u64(argv[++i]); have_off = true; }
            else if (strcmp(argv[i], "--size") == 0 && i + 1 < argc) { sz = parse_u64(argv[++i]); have_sz = true; }
            else if (strcmp(argv[i], "--out") == 0 && i + 1 < argc) { outp = argv[++i]; }
            else if (strcmp(argv[i], "--bar4-window") == 0 && i + 1 < argc) { win = argv[++i]; }
            else { fprintf(stderr, "ERROR: unknown dump-file option %s\n", argv[i]); rc = 2; break; }
            i++;
        }
        if (rc == 0 && (!have_off || !have_sz || !outp)) { usage(argv[0]); rc = 2; }
        if (rc == 0) rc = cmd_dump_file(&dev, off, sz, outp, win);
    } else if (strcmp(cmd, "zero") == 0 || strcmp(cmd, "zero-dram") == 0) {
        bool is_dram_alias = (strcmp(cmd, "zero-dram") == 0);
        uint64_t off = is_dram_alias ? FURSOY_BAR4_DRAM_BASE : 0;
        uint64_t sz = is_dram_alias ? FURSOY_BAR4_DRAM_SIZE : 0;
        bool have_off = is_dram_alias, have_sz = is_dram_alias;
        const char *win = is_dram_alias ? "dram" : NULL;
        bool verify = false;
        while (i < argc) {
            if ((strcmp(argv[i], "--offset") == 0 || strcmp(argv[i], "--bar4-offset") == 0) && i + 1 < argc) {
                off = parse_u64(argv[++i]); have_off = true;
            } else if (strcmp(argv[i], "--size") == 0 && i + 1 < argc) {
                sz = parse_u64(argv[++i]); have_sz = true;
            } else if (!is_dram_alias && strcmp(argv[i], "--bar4-window") == 0 && i + 1 < argc) {
                win = argv[++i];
            } else if (strcmp(argv[i], "--verify") == 0) {
                verify = true;
            } else {
                fprintf(stderr, "ERROR: unknown %s option %s\n", cmd, argv[i]);
                rc = 2; break;
            }
            i++;
        }
        if (rc == 0 && (!have_off || !have_sz)) { usage(argv[0]); rc = 2; }
        if (rc == 0) rc = cmd_zero_bar4(&dev, off, sz, win, verify);
    } else if (strcmp(cmd, "uart-drain") == 0) {
        size_t max_b = 0;
        if (i + 1 < argc && strcmp(argv[i], "--max-bytes") == 0) max_b = (size_t)parse_u64(argv[i + 1]);
        (void)drain_uart_tx(&dev, NULL, true, max_b);
    } else if (strcmp(cmd, "uart-send") == 0) {
        const char *txt = NULL;
        int rx_tmo = 2000;
        while (i < argc) {
            if (strcmp(argv[i], "--text") == 0 && i + 1 < argc) { txt = argv[++i]; }
            else if (strcmp(argv[i], "--rx-timeout-ms") == 0 && i + 1 < argc) { rx_tmo = (int)parse_u64(argv[++i]); }
            else { fprintf(stderr, "ERROR: unknown uart-send option %s\n", argv[i]); rc = 2; break; }
            i++;
        }
        if (rc == 0 && !txt) { usage(argv[0]); rc = 2; }
        if (rc == 0) rc = push_uart_rx_bytes(&dev, (const uint8_t *)txt, strlen(txt), rx_tmo);
    } else if (strcmp(cmd, "console") == 0) {
        const char *logp = NULL;
        int rx_tmo = 2000;
        while (i < argc) {
            if (strcmp(argv[i], "--log") == 0 && i + 1 < argc) { logp = argv[++i]; }
            else if (strcmp(argv[i], "--rx-timeout-ms") == 0 && i + 1 < argc) { rx_tmo = (int)parse_u64(argv[++i]); }
            else { fprintf(stderr, "ERROR: unknown console option %s\n", argv[i]); rc = 2; break; }
            i++;
        }
        if (rc == 0) rc = cmd_console(&dev, logp, rx_tmo);
    } else {
        fprintf(stderr, "ERROR: unknown command %s\n", cmd);
        usage(argv[0]);
        rc = 2;
    }

    dev_close(&dev);
    return (rc == 0) ? 0 : 1;
}
