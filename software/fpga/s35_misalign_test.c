/*
 * Fursoy Slice-3.5 Directed Userspace Misaligned Load/Store Emulation Test
 * =========================================================================
 * Exercises unaligned 16-bit (lh/lhu/sh), 32-bit (lw/lwu/sw), and 64-bit
 * (ld/sd) loads & stores in U-mode across word, cache-line (64B), and 4 KiB
 * Sv39 page boundaries to prove unmodified OpenSBI v1.5.1
 * (lib/sbi/sbi_trap_ldst.c: MPRV + MXR + Sv39 + 16-entry PMP) emulates every
 * misaligned trap with exact byte fidelity and zero SIGBUS/SIGSEGV.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

static uint16_t do_lhu(const void *p) {
    uint16_t v;
    __asm__ volatile("lhu %0, 0(%1)" : "=r"(v) : "r"(p) : "memory");
    return v;
}
static int16_t do_lh(const void *p) {
    int64_t v;
    __asm__ volatile("lh %0, 0(%1)" : "=r"(v) : "r"(p) : "memory");
    return (int16_t)v;
}
static uint32_t do_lwu(const void *p) {
    uint32_t v;
    __asm__ volatile("lwu %0, 0(%1)" : "=r"(v) : "r"(p) : "memory");
    return v;
}
static int32_t do_lw(const void *p) {
    int64_t v;
    __asm__ volatile("lw %0, 0(%1)" : "=r"(v) : "r"(p) : "memory");
    return (int32_t)v;
}
static uint64_t do_ld(const void *p) {
    uint64_t v;
    __asm__ volatile("ld %0, 0(%1)" : "=r"(v) : "r"(p) : "memory");
    return v;
}
static void do_sh(void *p, uint16_t v) {
    __asm__ volatile("sh %0, 0(%1)" :: "r"(v), "r"(p) : "memory");
}
static void do_sw(void *p, uint32_t v) {
    __asm__ volatile("sw %0, 0(%1)" :: "r"(v), "r"(p) : "memory");
}
static void do_sd(void *p, uint64_t v) {
    __asm__ volatile("sd %0, 0(%1)" :: "r"(v), "r"(p) : "memory");
}

static uint64_t ref_read_le(const uint8_t *buf, size_t off, size_t n) {
    uint64_t v = 0;
    for (size_t i = 0; i < n; i++) v |= ((uint64_t)buf[off + i]) << (i * 8);
    return v;
}

int main(void) {
    const size_t sz = 8192; /* 2 contiguous 4 KiB Sv39 pages */
    uint8_t *buf = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (buf == MAP_FAILED) {
        perror("mmap");
        return 1;
    }

    for (size_t i = 0; i < sz; i++) {
        buf[i] = (uint8_t)(((i * 131u) ^ (i >> 3) ^ 0xA5u) & 0xFFu);
    }

    /* Test offsets covering: word-unaligned, 64B cache-line straddle, and 4 KiB page straddle! */
    const size_t bases[] = { 0, 60, 4088 };
    int checks = 0;

    for (size_t bi = 0; bi < sizeof(bases)/sizeof(bases[0]); bi++) {
        for (size_t off = bases[bi]; off < bases[bi] + 16; off++) {
            /* 16-bit */
            uint16_t exp16 = (uint16_t)ref_read_le(buf, off, 2);
            uint16_t got16u = do_lhu(buf + off);
            int16_t  got16s = do_lh(buf + off);
            if (got16u != exp16 || got16s != (int16_t)exp16) {
                fprintf(stderr, "[MISALIGN_FAIL] 16b load off=%zu got=%04x exp=%04x\n", off, got16u, exp16);
                return 2;
            }
            checks += 2;

            /* 32-bit */
            uint32_t exp32 = (uint32_t)ref_read_le(buf, off, 4);
            uint32_t got32u = do_lwu(buf + off);
            int32_t  got32s = do_lw(buf + off);
            if (got32u != exp32 || got32s != (int32_t)exp32) {
                fprintf(stderr, "[MISALIGN_FAIL] 32b load off=%zu got=%08x exp=%08x\n", off, got32u, exp32);
                return 3;
            }
            checks += 2;

            /* 64-bit */
            uint64_t exp64 = ref_read_le(buf, off, 8);
            uint64_t got64 = do_ld(buf + off);
            if (got64 != exp64) {
                fprintf(stderr, "[MISALIGN_FAIL] 64b load off=%zu got=%016llx exp=%016llx\n",
                        off, (unsigned long long)got64, (unsigned long long)exp64);
                return 4;
            }
            checks += 1;
        }
    }

    /* Unaligned stores across word, 64B line, and 4 KiB page boundaries (4095, 4093, 4091) */
    const size_t st_offs[] = { 1, 3, 5, 63, 4095, 4093, 4091 };
    for (size_t i = 0; i < sizeof(st_offs)/sizeof(st_offs[0]); i++) {
        size_t off = st_offs[i];
        uint16_t v16 = (uint16_t)(0xBEE0u + i);
        do_sh(buf + off, v16);
        if ((uint16_t)ref_read_le(buf, off, 2) != v16 || do_lhu(buf + off) != v16) {
            fprintf(stderr, "[MISALIGN_FAIL] sh off=%zu\n", off);
            return 5;
        }

        uint32_t v32 = 0xCAFE0000u + (uint32_t)(i * 0x111u);
        do_sw(buf + off, v32);
        if ((uint32_t)ref_read_le(buf, off, 4) != v32 || do_lwu(buf + off) != v32) {
            fprintf(stderr, "[MISALIGN_FAIL] sw off=%zu\n", off);
            return 6;
        }

        uint64_t v64 = 0x1122334455667700ULL + i;
        do_sd(buf + off, v64);
        if (ref_read_le(buf, off, 8) != v64 || do_ld(buf + off) != v64) {
            fprintf(stderr, "[MISALIGN_FAIL] sd off=%zu\n", off);
            return 7;
        }
        checks += 6;
    }

    printf("[S35_MISALIGN_USER_PASS] checks=%d page_straddle_ok=1\n", checks);
    fflush(stdout);
    munmap(buf, sz);
    return 0;
}
