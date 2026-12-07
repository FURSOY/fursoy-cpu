/* Fursoy Slice-3B (S3B-M3b) RV64GC Userspace Verification Helper
 * Compiled as static RV64GC (-march=rv64gc -mabi=lp64d) binary.
 * Performs all Slice-3B userspace checks in a single process invocation:
 *   1. /proc/cpuinfo online CPUs + RV64GC + Sstc + Zicboz (!V) verification
 *   2. Zicboz verification: 16-page mmap zero-fill (triggers Linux 6.6.50 S-mode
 *      cbo.zero clear_page()) + U-mode cbo.zero senvcfg.CBZE=0 SIGILL check
 *   3. VirtIO-blk /dev/vda ext4 mount, seed.txt check, 8 KiB persist write+fsync,
 *      umount, remount, byte-for-byte & FNV-1a verification, clean umount
 *   4. Interactive 16550A UART RX FIFO via PLIC IRQ 1 (/dev/ttyS0)
 *   5. /proc/interrupts dump (riscv-timer/sstc, ttyS0 PLIC IRQ 1, virtio0 PLIC IRQ 2)
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <termios.h>
#include <unistd.h>

static sigjmp_buf g_sigill_jmp;
static volatile sig_atomic_t g_got_sigill = 0;

static void sigill_handler(int sig) {
    (void)sig;
    g_got_sigill = 1;
    siglongjmp(g_sigill_jmp, 1);
}

static uint64_t fnv1a64(const uint8_t *buf, size_t n) {
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < n; i++) {
        h ^= (uint64_t)buf[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static void fill_persist_pattern(uint8_t *buf, size_t n) {
    for (size_t i = 0; i < n; i++) {
        buf[i] = (uint8_t)(((i * 73u) ^ (i >> 5) ^ 0x5Au) & 0xFFu);
    }
}

static void ensure_basic_mounts(void) {
    mkdir("/proc", 0755);
    mkdir("/sys", 0755);
    mkdir("/dev", 0755);
    mkdir("/mnt", 0755);
    mkdir("/tmp", 0777);
    (void)mount("proc", "/proc", "proc", 0, NULL);
    (void)mount("sysfs", "/sys", "sysfs", 0, NULL);
    (void)mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
    struct stat st;
    if (stat("/dev/vda", &st) != 0) {
        FILE *fp = fopen("/sys/block/vda/dev", "r");
        if (fp) {
            unsigned maj = 0, min = 0;
            if (fscanf(fp, "%u:%u", &maj, &min) == 2) {
                (void)mknod("/dev/vda", S_IFBLK | 0660, makedev(maj, min));
            }
            fclose(fp);
        }
    }
}

static int check_cpuinfo(void) {
    printf("[S3B 01] Checking /proc/cpuinfo\n");
    FILE *fp = fopen("/proc/cpuinfo", "r");
    if (!fp) {
        fprintf(stderr, "S3B_CPUINFO_FAIL: fopen /proc/cpuinfo errno=%d\n", errno);
        return 1;
    }
    char line[256];
    char isa_line[256] = {0};
    int cpu_count = 0;
    while (fgets(line, sizeof(line), fp) != NULL) {
        fputs(line, stdout);
        if (strncmp(line, "processor", 9) == 0) {
            cpu_count++;
        } else if (isa_line[0] == '\0' && strncmp(line, "isa", 3) == 0) {
            size_t len = strlen(line);
            while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) line[--len] = '\0';
            snprintf(isa_line, sizeof(isa_line), "%s", line);
        }
    }
    fclose(fp);
    fflush(stdout);

    if (cpu_count < 2) {
        fprintf(stderr, "S3B_CPUINFO_FAIL: expected >= 2 CPUs, got %d\n", cpu_count);
        return 1;
    }
    printf("[SMP_CPUINFO_PASS] online=%d\n", cpu_count);

    if (!strstr(isa_line, "rv64imafdc") || !strstr(isa_line, "sstc") || !strstr(isa_line, "zicboz")) {
        fprintf(stderr, "S3B_ISA_FAIL: missing rv64imafdc/sstc/zicboz in '%s'\n", isa_line);
        return 1;
    }
    /* Ensure vector extension 'v' is NOT advertised in base ISA letters */
    const char *p = strstr(isa_line, "rv64imafdc");
    if (p) {
        p += strlen("rv64imafdc");
        while (*p >= 'a' && *p <= 'z') {
            if (*p == 'v') {
                fprintf(stderr, "S3B_ISA_FAIL: unexpected vector extension v in '%s'\n", isa_line);
                return 1;
            }
            p++;
        }
    }
    printf("[S3B_ISA_PASS] %s\n", isa_line);
    fflush(stdout);
    return 0;
}

static int test_zicboz(void) {
    printf("[S3B 02] Verifying Zicboz (S-mode clear_page + U-mode senvcfg.CBZE gating)\n");
    /* 1. Trigger 16 anonymous page faults -> Linux 6.6.50 Zicboz clear_page() executes 1024 S-mode cbo.zero */
    const size_t sz = 16u * 4096u;
    uint8_t *pages = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (pages == MAP_FAILED) {
        fprintf(stderr, "S3B_ZICBOZ_FAIL: mmap failed errno=%d\n", errno);
        return 1;
    }
    for (size_t i = 0; i < sz; i++) {
        if (pages[i] != 0) {
            fprintf(stderr, "S3B_ZICBOZ_FAIL: clear_page non-zero at offset %zu (0x%02x)\n", i, pages[i]);
            munmap(pages, sz);
            return 1;
        }
    }
    munmap(pages, sz);

    /* 2. Test U-mode cbo.zero: under Linux 6.6.50 senvcfg.CBZE=0 -> must trap cleanly with SIGILL;
     *    if a future kernel enables senvcfg.CBZE=1 -> must zero exact 64B line. */
    uint8_t buf[192] __attribute__((aligned(64)));
    memset(buf, 0xA5, sizeof(buf));
    void *mid = &buf[64];

    struct sigaction sa, old_sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = sigill_handler;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGILL, &sa, &old_sa);

    g_got_sigill = 0;
    if (sigsetjmp(g_sigill_jmp, 1) == 0) {
        __asm__ volatile(".insn i 0x0f, 2, x0, %0, 4" :: "r"(mid) : "memory");
    }
    sigaction(SIGILL, &old_sa, NULL);

    if (g_got_sigill) {
        /* Buffer must be untouched when cbo.zero trapped as Illegal Instruction */
        for (int i = 0; i < 192; i++) {
            if (buf[i] != 0xA5) {
                fprintf(stderr, "S3B_ZICBOZ_FAIL: trapped cbo.zero modified byte %d\n", i);
                return 1;
            }
        }
        printf("[S3B_ZICBOZ_PASS] smode_clear_page_bytes=%zu umode_senvcfg_cbze=sigill_enforced\n", sz);
    } else {
        for (int i = 0; i < 64; i++) {
            if (buf[i] != 0xA5 || buf[128 + i] != 0xA5 || buf[64 + i] != 0x00) {
                fprintf(stderr, "S3B_ZICBOZ_FAIL: umode cbo.zero mismatch at %d\n", i);
                return 1;
            }
        }
        printf("[S3B_ZICBOZ_PASS] smode_clear_page_bytes=%zu umode_senvcfg_cbze=enabled_64B\n", sz);
    }
    fflush(stdout);
    return 0;
}

static int test_ext4_full(void) {
    printf("[S3B 03] Mounting /dev/vda (VirtIO-blk ext4) at /mnt\n");
    if (mount("/dev/vda", "/mnt", "ext4", 0, NULL) != 0) {
        fprintf(stderr, "S3B_EXT4_FAIL: mount /dev/vda /mnt failed errno=%d\n", errno);
        return 1;
    }

    const char *expected_seed = "FURSOY_SLICE3B_EXT4_SEED_V1_OK\n";
    int fd = open("/mnt/seed.txt", O_RDONLY);
    if (fd < 0) {
        fprintf(stderr, "S3B_EXT4_FAIL: open /mnt/seed.txt failed errno=%d\n", errno);
        umount("/mnt");
        return 1;
    }
    char rbuf[128];
    ssize_t rn = read(fd, rbuf, sizeof(rbuf) - 1);
    close(fd);
    if (rn < 0) {
        fprintf(stderr, "S3B_EXT4_FAIL: read /mnt/seed.txt failed errno=%d\n", errno);
        umount("/mnt");
        return 1;
    }
    rbuf[rn] = '\0';
    if (strcmp(rbuf, expected_seed) != 0) {
        fprintf(stderr, "S3B_EXT4_FAIL: seed mismatch got='%s'\n", rbuf);
        umount("/mnt");
        return 1;
    }
    printf("[S3B_EXT4_SEED_PASS] seed_bytes=%zd\n", rn);

    static uint8_t payload[8192];
    fill_persist_pattern(payload, sizeof(payload));
    uint64_t cksum = fnv1a64(payload, sizeof(payload));

    fd = open("/mnt/fursoy_persist.bin", O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        fprintf(stderr, "S3B_EXT4_FAIL: create /mnt/fursoy_persist.bin failed errno=%d\n", errno);
        umount("/mnt");
        return 1;
    }
    size_t written = 0;
    while (written < sizeof(payload)) {
        ssize_t w = write(fd, payload + written, sizeof(payload) - written);
        if (w <= 0) {
            fprintf(stderr, "S3B_EXT4_FAIL: write failed errno=%d\n", errno);
            close(fd);
            umount("/mnt");
            return 1;
        }
        written += (size_t)w;
    }
    if (fsync(fd) != 0) {
        fprintf(stderr, "S3B_EXT4_FAIL: fsync failed errno=%d\n", errno);
        close(fd);
        umount("/mnt");
        return 1;
    }
    close(fd);
    sync();
    printf("[S3B_EXT4_WRITE_PASS] bytes=%zu fnv1a64=0x%016llx\n",
           written, (unsigned long long)cksum);
    fflush(stdout);

    if (umount("/mnt") != 0) {
        fprintf(stderr, "S3B_EXT4_FAIL: umount /mnt (pass 1) failed errno=%d\n", errno);
        return 1;
    }
    if (mount("/dev/vda", "/mnt", "ext4", 0, NULL) != 0) {
        fprintf(stderr, "S3B_EXT4_FAIL: remount /dev/vda /mnt failed errno=%d\n", errno);
        return 1;
    }

    static uint8_t got[8192];
    fd = open("/mnt/fursoy_persist.bin", O_RDONLY);
    if (fd < 0) {
        fprintf(stderr, "S3B_EXT4_FAIL: reopen /mnt/fursoy_persist.bin failed errno=%d\n", errno);
        umount("/mnt");
        return 1;
    }
    size_t total = 0;
    while (total < sizeof(got)) {
        ssize_t r = read(fd, got + total, sizeof(got) - total);
        if (r <= 0) break;
        total += (size_t)r;
    }
    close(fd);

    if (umount("/mnt") != 0) {
        fprintf(stderr, "S3B_EXT4_FAIL: umount /mnt (pass 2) failed errno=%d\n", errno);
        return 1;
    }

    if (total != sizeof(payload)) {
        fprintf(stderr, "S3B_EXT4_FAIL: short read %zu != %zu\n", total, sizeof(payload));
        return 1;
    }
    uint64_t got_ck = fnv1a64(got, sizeof(got));
    if (memcmp(got, payload, sizeof(payload)) != 0 || got_ck != cksum) {
        fprintf(stderr, "S3B_EXT4_FAIL: persist mismatch got_ck=0x%016llx exp_ck=0x%016llx\n",
                (unsigned long long)got_ck, (unsigned long long)cksum);
        return 1;
    }
    printf("[S3B_EXT4_PERSIST_PASS] remount_bytes=%zu fnv1a64=0x%016llx\n",
           total, (unsigned long long)got_ck);
    fflush(stdout);
    return 0;
}

static int test_uart_rx(void) {
    printf("[S3B 04] Interactive UART RX FIFO test (/dev/ttyS0, PLIC IRQ 1)\n");
    int fd = open("/dev/ttyS0", O_RDWR);
    if (fd < 0) fd = 0;

    struct termios orig_tio, tio;
    int have_tio = (tcgetattr(fd, &orig_tio) == 0);
    if (have_tio) {
        tio = orig_tio;
        tio.c_lflag &= ~(tcflag_t)(ICANON | ECHO | ISIG);
        tio.c_iflag &= ~(tcflag_t)(ICRNL | IXON);
        tio.c_cc[VMIN]  = 1;
        tio.c_cc[VTIME] = 0;
        tcsetattr(fd, TCSANOW, &tio);
    }

    printf("[UART_RX_READY]\n");
    fflush(stdout);

    char line[64];
    size_t pos = 0;
    while (pos + 1 < sizeof(line)) {
        char c = 0;
        ssize_t r = read(fd, &c, 1);
        if (r == 1) {
            if (c == '\r' || c == '\n') {
                if (pos > 0) break;
                continue;
            }
            line[pos++] = c;
        } else if (r < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    line[pos] = '\0';
    if (have_tio) tcsetattr(fd, TCSANOW, &orig_tio);
    if (fd > 2) close(fd);

    if (strcmp(line, "FURSOY_RX_PING_42") != 0) {
        fprintf(stderr, "S3B_UART_RX_FAIL: expected 'FURSOY_RX_PING_42' got '%s' (len=%zu)\n", line, pos);
        return 1;
    }
    printf("[UART_RX_ECHO_PASS] %s\n", line);
    fflush(stdout);
    return 0;
}

static void dump_interrupts(void) {
    printf("[S3B 05] /proc/interrupts\n");
    FILE *fp = fopen("/proc/interrupts", "r");
    if (!fp) return;
    char buf[256];
    while (fgets(buf, sizeof(buf), fp) != NULL) {
        fputs(buf, stdout);
    }
    fclose(fp);
    fflush(stdout);
}

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;
    ensure_basic_mounts();
    if (check_cpuinfo() != 0) return 1;
    if (test_zicboz() != 0) return 1;
    if (test_ext4_full() != 0) return 1;
    if (test_uart_rx() != 0) return 1;
    dump_interrupts();
    return 0;
}
