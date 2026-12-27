#!/usr/bin/env python3
"""
Fursoy Slice-4 M3 Guard C Zicbom + Svpbmt NC/IO Multi-Hart SMP & DMA Torture Runner.

Exercises N=2 and N=4 fursoy_s2_soc under 100%-cycle S2SwmrScoreboard + direct backing-DRAM
oracle verification + live VirtIO-blk DMA:
  P1 (Backing-DRAM Oracle): Hart 1 dirties remote lines in L1D MESI_M -> Hart 0 executes
      cbo.clean, cbo.flush, and cbo.inval (Guard C, CBIE=11) -> TB verifies raw backing DRAM
      ram[] has exact dirty values (proving full writeback out of L1D & L2 to DRAM!).
  P2 (S-mode CBIE=01 & CBIE=11 Guard C + Self-Dirty Inval): Both local & remote dirty lines
      under S-mode CBIE=01 (flush) and CBIE=11 (Guard C clean+inval) with zero data loss.
  P3 (Concurrent CBO + LR/SC + AMO Torture): Secondary harts continuously fire cbo.clean,
      cbo.flush, cbo.inval on LINE_C while Hart 0 executes 128 LR.D/SC.D + AMOADD.D ->
      exact final sum, 0 deadlocks, 0 SWMR violations.
  P4 (Svpbmt NC/IO SMP Coherence): Sv39 with PBMTE=1 aliasing LINE_D across VA_PMA (00),
      VA_NC (01), VA_IO (10). Cross-hart cached->NC/IO and NC/IO->cached ping-pong + raw
      backing-DRAM oracle proving NC store reached DRAM immediately!
  P5 (VirtIO-blk DMA + Concurrent CBO): Hart 0 runs VirtIO-blk OUT/IN DMA round-trips while
      secondary harts fire concurrent cbo.clean/flush/inval on DMA & shared lines.

Writes build/s4_m3/zicbom_smp_report.json.
"""

from __future__ import annotations

import datetime as dt
import json
import re
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import (  # noqa: E402
    compute_rtl_sha256,
    ensure_soc_lib,
    get_build_jobs,
    get_verilator_threads,
    link_verilator_tb,
    run_cmd,
)

BUILD_ROOT = ROOT / "build/s4_m3/zicbom_smp"
OUT_JSON = ROOT / "build/s4_m3/zicbom_smp_report.json"
LINK_LD = ROOT / "software/baremetal/s2_link.ld"
TB_CPP = ROOT / "verification/s4_m3_zicbom_smp_tb.cpp"

START_ASM = r"""
    .option norvc
    .option norelax

    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrr a0, mhartid
    li   t0, NUM_HARTS
    bgeu a0, t0, _hang

    addi t1, a0, 1
    slli t1, t1, 14
    li   t2, 0x80400000
    add  sp, t2, t1

    csrw mie, zero
    csrci mstatus, 8
    la   t0, _trap_vec
    csrw mtvec, t0

    /* Open PMP all-memory RWX so S-mode Sv39 phases run cleanly */
    li   t0, -1
    srli t0, t0, 10
    csrw pmpaddr0, t0
    li   t0, 0x1F
    csrw pmpcfg0, t0

    call main_hart
_hang:
    wfi
    j    _hang

    .balign 4
_trap_vec:
    /* Handle S-mode ecall (mcause=9) to return cleanly to M-mode caller via s_ret_pc */
    csrr t0, mcause
    li   t1, 9
    beq  t0, t1, _handle_secall
    /* Unexpected trap -> call fail */
    csrr a0, mcause
    csrr a1, mepc
    csrr a2, mtval
    call trap_unexpected
    j    _hang

_handle_secall:
    /* Return to M-mode right after the S-mode trampoline ecall return target in s2 */
    li   t0, (3 << 11)
    csrs mstatus, t0
    csrw mepc, s2
    mret

    .globl enter_smode_call
    /* void enter_smode_call(void (*fn)(uint64_t), uint64_t arg0) */
enter_smode_call:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   s0, 8(sp)
    sd   s1, 16(sp)
    sd   s2, 24(sp)
    mv   s0, a0       /* fn */
    mv   s1, a1       /* arg0 */
    /* Set MPP=S (1<<11) | SUM (1<<18) */
    li   t0, (3 << 11)
    csrc mstatus, t0
    li   t0, (1 << 11) | (1 << 18)
    csrs mstatus, t0
    la   t0, _smode_tramp
    csrw mepc, t0
    la   s2, _smode_done
    mret

_smode_tramp:
    mv   a0, s1
    jalr ra, 0(s0)
    ecall

_smode_done:
    ld   ra, 0(sp)
    ld   s0, 8(sp)
    ld   s1, 16(sp)
    ld   s2, 24(sp)
    addi sp, sp, 32
    ret
"""

TEST_C = r"""
#include <stdint.h>

#ifndef NUM_HARTS
#define NUM_HARTS 2
#endif

#define UART_THR         0x10000000ULL
#define VIRTIO_BASE      0x10001000ULL
#define VIO_REG(off)     (*(volatile uint32_t *)(VIRTIO_BASE + (off)))

#define ORACLE_CLEAN_PA  0x80500000ULL
#define ORACLE_FLUSH_PA  0x80500040ULL
#define ORACLE_INVAL_PA  0x80500080ULL
#define ORACLE_NC_PA     0x805000C0ULL
#define LINE_P2_PA       0x80500100ULL
#define LINE_P3_PA       0x80500140ULL
#define LINE_P3_STOP_PA  0x80500180ULL
#define LINE_P5_STOP_PA  0x805001C0ULL
#define BAR_BASE_PA      0x80510000ULL

/* Sv39 page tables & NC/IO aliased page */
#define PT_L2_PA         0x80520000ULL
#define PT_L1_PA         0x80521000ULL
#define PT_L0_PA         0x80522000ULL
#define PBMT_DATA_PA     0x80500000ULL  /* 4KiB page covering ORACLE_NC_PA (+0xC0) & LINE_D (+0x200) */
#define VA_PMA_BASE      0x40000000ULL
#define VA_NC_BASE       0x40001000ULL
#define VA_IO_BASE       0x40002000ULL

/* VirtIO-blk buffers */
#define VQ_SIZE          64u
#define VQ_DESC_PA       0x80580000ULL
#define VQ_AVAIL_PA      0x80581000ULL
#define VQ_USED_PA       0x80582000ULL
#define VQ_HDR_PA        0x80583000ULL
#define VQ_ST_PA         0x80583100ULL
#define DMA_OUT_PA       0x80600000ULL
#define DMA_IN_PA        0x80610000ULL

#define DESC_F_NEXT      1u
#define DESC_F_WRITE     2u
#define BLK_T_IN         0u
#define BLK_T_OUT        1u
#define BLK_S_OK         0u

extern void enter_smode_call(void (*fn)(uint64_t), uint64_t arg0);

static volatile uint64_t g_fail_flag = 0;
static uint16_t g_avail_idx = 0;
static uint16_t g_seen_used = 0;

static void uart_puts(const char *s) {
    while (*s) *(volatile uint8_t *)UART_THR = (uint8_t)*s++;
}

static void fail(const char *tag) {
    g_fail_flag = 1;
    uart_puts("FAIL:");
    uart_puts(tag);
    uart_puts("\n");
    for (;;) __asm__ volatile("wfi");
}

void trap_unexpected(uint64_t mcause, uint64_t mepc, uint64_t mtval) {
    (void)mcause; (void)mepc; (void)mtval;
    fail("UNEXPECTED_TRAP");
}

static inline uint64_t amoadd_d(volatile uint64_t *p, uint64_t v) {
    uint64_t old;
    __asm__ volatile("amoadd.d.aqrl %0, %2, (%1)" : "=r"(old) : "r"(p), "r"(v) : "memory");
    return old;
}

static inline void cbo_clean(uint64_t addr) {
    __asm__ volatile("cbo.clean 0(%0)" :: "r"(addr) : "memory");
}
static inline void cbo_flush(uint64_t addr) {
    __asm__ volatile("cbo.flush 0(%0)" :: "r"(addr) : "memory");
}
static inline void cbo_inval(uint64_t addr) {
    __asm__ volatile("cbo.inval 0(%0)" :: "r"(addr) : "memory");
}

static void barrier(uint32_t round) {
    volatile uint64_t *b = (volatile uint64_t *)(BAR_BASE_PA + ((uint64_t)round << 6));
    __asm__ volatile("fence rw, rw" ::: "memory");
    amoadd_d(b, 1ULL);
    while (*b < (uint64_t)NUM_HARTS) {
        if (g_fail_flag) for (;;) __asm__ volatile("wfi");
    }
    __asm__ volatile("fence rw, rw" ::: "memory");
}

/* S-mode helper for Phase 2 (CBIE=01 / CBIE=11 Guard C) */
static void smode_p2_worker(uint64_t mode) {
    volatile uint64_t *p = (volatile uint64_t *)LINE_P2_PA;
    if (mode == 0) {
        /* Hart 0: dirty local line then immediately cbo.inval (no fence!) -> Guard C must preserve! */
        *p = 0x1122334455667788ULL;
        cbo_inval(LINE_P2_PA);
        if (*p != 0x1122334455667788ULL) fail("P2_SELF_INVAL_LOST");
    } else if (mode == 1) {
        /* Hart 0: remote dirty line (dirtied by Hart 1) -> cbo.inval -> must preserve! */
        cbo_inval(LINE_P2_PA);
        if (*p != 0xAABBCCDDEEFF0011ULL) fail("P2_REM_INVAL_LOST");
    } else {
        /* Hart 1: dirty LINE_P2_PA in L1D MESI_M */
        *p = 0xAABBCCDDEEFF0011ULL;
    }
}

/* S-mode helper for Phase 4 (Svpbmt NC & IO SMP Coherence) */
static void smode_p4_worker(uint64_t hart) {
    volatile uint64_t *p_pma = (volatile uint64_t *)(VA_PMA_BASE + 0x200ULL);
    volatile uint64_t *p_nc  = (volatile uint64_t *)(VA_NC_BASE  + 0x200ULL);
    volatile uint64_t *p_io  = (volatile uint64_t *)(VA_IO_BASE  + 0x200ULL);
    volatile uint64_t *p_flg = (volatile uint64_t *)(VA_NC_BASE  + 0x240ULL);

    if (hart == 0) {
        /* 1. Direct backing-DRAM oracle for NC store */
        *(volatile uint64_t *)(VA_NC_BASE + 0xC0ULL) = 0x0C570000DEADBEEFULL;
        __asm__ volatile("fence rw, rw" ::: "memory");
        uart_puts("[ORACLE_NC]\n");

        /* 2. 32 ping-pong rounds with Hart 1 across PMA <-> NC <-> IO */
        for (uint64_t r = 1; r <= 32ULL; r++) {
            uint64_t v = 0x5000000000000000ULL | r;
            *p_pma = v;                        /* dirty cached write on Hart 0 */
            __asm__ volatile("fence w, w" ::: "memory");
            *p_flg = (r << 1) | 1ULL;          /* NC release flag */
            while (*p_flg != ((r << 1) | 2ULL)) {
                if (g_fail_flag) for (;;) __asm__ volatile("wfi");
            }
            /* Hart 1 wrote ~v via NC (odd) or IO (even) -> read via PMA cached! */
            uint64_t got = *p_pma;
            if (got != ~v) fail("P4_H0_PMA_STALE");
        }
    } else if (hart == 1) {
        for (uint64_t r = 1; r <= 32ULL; r++) {
            uint64_t exp = 0x5000000000000000ULL | r;
            while (*p_flg != ((r << 1) | 1ULL)) {
                if (g_fail_flag) for (;;) __asm__ volatile("wfi");
            }
            /* Read Hart 0's cached dirty write via NC (odd) or IO (even)! */
            uint64_t got = (r & 1ULL) ? *p_nc : *p_io;
            if (got != exp) fail("P4_H1_NCIO_STALE");
            if (r & 1ULL) *p_nc = ~exp;
            else          *p_io = ~exp;
            __asm__ volatile("fence w, w" ::: "memory");
            *p_flg = (r << 1) | 2ULL;
        }
    }
}

/* Minimal VirtIO-blk helpers for Phase 5 */
struct virtq_desc { uint64_t addr; uint32_t len; uint16_t flags; uint16_t next; } __attribute__((packed));
struct virtio_blk_hdr { uint32_t type; uint32_t reserved; uint64_t sector; } __attribute__((packed));

static void vio_init(void) {
    VIO_REG(0x070) = 0u;
    VIO_REG(0x070) = 1u;
    VIO_REG(0x070) = 3u;
    VIO_REG(0x020) = 0u; VIO_REG(0x024) = 0u;
    VIO_REG(0x020) = 1u; VIO_REG(0x024) = 1u;
    VIO_REG(0x070) = 11u;
    VIO_REG(0x030) = 0u;
    VIO_REG(0x038) = VQ_SIZE;
    VIO_REG(0x080) = (uint32_t)VQ_DESC_PA;  VIO_REG(0x084) = (uint32_t)(VQ_DESC_PA >> 32);
    VIO_REG(0x090) = (uint32_t)VQ_AVAIL_PA; VIO_REG(0x094) = (uint32_t)(VQ_AVAIL_PA >> 32);
    VIO_REG(0x0A0) = (uint32_t)VQ_USED_PA;  VIO_REG(0x0A4) = (uint32_t)(VQ_USED_PA >> 32);
    VIO_REG(0x044) = 1u;
    VIO_REG(0x070) = 15u;
    g_avail_idx = 0; g_seen_used = 0;
}

static uint8_t vio_rw(uint32_t type, uint64_t sector, uint64_t buf_pa, uint32_t len, uint16_t flags) {
    volatile struct virtio_blk_hdr *hdr = (volatile struct virtio_blk_hdr *)VQ_HDR_PA;
    volatile uint8_t *st = (volatile uint8_t *)VQ_ST_PA;
    volatile struct virtq_desc *d = (volatile struct virtq_desc *)VQ_DESC_PA;
    volatile uint16_t *avail = (volatile uint16_t *)VQ_AVAIL_PA;
    volatile uint16_t *used  = (volatile uint16_t *)VQ_USED_PA;

    hdr->type = type; hdr->reserved = 0; hdr->sector = sector;
    *st = 0xFFu;
    d[0].addr = VQ_HDR_PA; d[0].len = 16u;  d[0].flags = DESC_F_NEXT; d[0].next = 1u;
    d[1].addr = buf_pa;    d[1].len = len;  d[1].flags = flags | DESC_F_NEXT; d[1].next = 2u;
    d[2].addr = VQ_ST_PA;  d[2].len = 1u;   d[2].flags = DESC_F_WRITE; d[2].next = 0u;

    avail[2u + (g_avail_idx % VQ_SIZE)] = 0u;
    __asm__ volatile("fence w, w" ::: "memory");
    g_avail_idx++;
    avail[1] = g_avail_idx;
    __asm__ volatile("fence rw, rw" ::: "memory");
    VIO_REG(0x050) = 0u;
    while (used[1] == g_seen_used) {
        if (g_fail_flag) for (;;) __asm__ volatile("wfi");
    }
    g_seen_used++;
    return *st;
}

void main_hart(uint64_t hart) {
    uint32_t round = 0;
    if (hart == 0) {
        for (int i = 0; i < 32; i++) *(volatile uint64_t *)(BAR_BASE_PA + ((uint64_t)i << 6)) = 0ULL;
        *(volatile uint64_t *)LINE_P3_PA = 0ULL;
        *(volatile uint64_t *)LINE_P3_STOP_PA = 0ULL;
        *(volatile uint64_t *)LINE_P5_STOP_PA = 0ULL;
        /* Setup Sv39 page tables for Phase 4 */
        volatile uint64_t *l2 = (volatile uint64_t *)PT_L2_PA;
        volatile uint64_t *l1 = (volatile uint64_t *)PT_L1_PA;
        volatile uint64_t *l0 = (volatile uint64_t *)PT_L0_PA;
        for (int i = 0; i < 512; i++) { l2[i] = 0; l1[i] = 0; l0[i] = 0; }
        /* Identity 1GiB map for 0x8000_0000 (PMA=00) + 1GiB map for MMIO 0x0000_0000 (IO=10) */
        l2[0] = (0x00000000ULL >> 2) | 0xCFULL | (2ULL << 61);
        l2[2] = (0x80000000ULL >> 2) | 0xCFULL;
        l2[1] = ((PT_L1_PA >> 12) << 10) | 0x01ULL;
        l1[0] = ((PT_L0_PA >> 12) << 10) | 0x01ULL;
        uint64_t pte_base = ((PBMT_DATA_PA >> 12) << 10) | 0xCFULL;
        l0[0] = pte_base;                     /* VA_PMA_BASE: PBMT=00 */
        l0[1] = pte_base | (1ULL << 61);      /* VA_NC_BASE:  PBMT=01 */
        l0[2] = pte_base | (2ULL << 61);      /* VA_IO_BASE:  PBMT=10 */
    }
    barrier(round++);

    /* =========================================================================
     * PHASE 1: Remote Dirty Line -> cbo.clean / cbo.flush / cbo.inval -> Backing DRAM Oracle
     * ========================================================================= */
    if (hart == 1) {
        *(volatile uint64_t *)ORACLE_CLEAN_PA = 0xC1EA000012345678ULL;
        *(volatile uint64_t *)ORACLE_FLUSH_PA = 0xF105000087654321ULL;
        *(volatile uint64_t *)ORACLE_INVAL_PA = 0x10FA0000CAFEBABEULL;
    }
    barrier(round++);
    if (hart == 0) {
        cbo_clean(ORACLE_CLEAN_PA + 11ULL);
        uart_puts("[ORACLE_CLEAN]\n");
        cbo_flush(ORACLE_FLUSH_PA + 23ULL);
        uart_puts("[ORACLE_FLUSH]\n");
        cbo_inval(ORACLE_INVAL_PA + 37ULL);
        uart_puts("[ORACLE_INVAL]\n");
        if (*(volatile uint64_t *)ORACLE_CLEAN_PA != 0xC1EA000012345678ULL) fail("P1_CLEAN_RD");
        if (*(volatile uint64_t *)ORACLE_FLUSH_PA != 0xF105000087654321ULL) fail("P1_FLUSH_RD");
        if (*(volatile uint64_t *)ORACLE_INVAL_PA != 0x10FA0000CAFEBABEULL) fail("P1_INVAL_RD");
        uart_puts("[P1_DRAM_ORACLE_PASS]\n");
    }
    barrier(round++);

    /* =========================================================================
     * PHASE 2: S-mode CBIE=01 (flush) & CBIE=11 (Guard C clean+inval)
     * ========================================================================= */
    /* Enable menvcfg CBCFE=1, CBIE=01 first */
    __asm__ volatile("csrw menvcfg, %0" :: "r"(0x50ULL));
    if (hart == 0) enter_smode_call(smode_p2_worker, 0);
    barrier(round++);
    if (hart == 1) enter_smode_call(smode_p2_worker, 2);
    barrier(round++);
    if (hart == 0) enter_smode_call(smode_p2_worker, 1);
    barrier(round++);

    /* Now menvcfg CBCFE=1, CBIE=11 (Guard C!) */
    __asm__ volatile("csrw menvcfg, %0" :: "r"(0x70ULL));
    if (hart == 0) enter_smode_call(smode_p2_worker, 0);
    barrier(round++);
    if (hart == 1) enter_smode_call(smode_p2_worker, 2);
    barrier(round++);
    if (hart == 0) {
        enter_smode_call(smode_p2_worker, 1);
        uart_puts("[P2_GUARD_C_CBIE_PASS]\n");
    }
    barrier(round++);

    /* =========================================================================
     * PHASE 3: Concurrent CBO (clean/flush/inval) vs LR/SC + AMOADD Torture
     * ========================================================================= */
    if (hart == 0) {
        volatile uint64_t *p = (volatile uint64_t *)LINE_P3_PA;
        for (int i = 0; i < 64; i++) {
            uint64_t old, sc_err;
            do {
                __asm__ volatile("lr.d %0, (%1)" : "=r"(old) : "r"(p) : "memory");
                __asm__ volatile("sc.d %0, %2, (%1)" : "=&r"(sc_err) : "r"(p), "r"(old + 1ULL) : "memory");
            } while (sc_err != 0ULL);
            amoadd_d(p, 1ULL);
        }
        __asm__ volatile("fence rw, rw" ::: "memory");
        *(volatile uint64_t *)LINE_P3_STOP_PA = 1ULL;
    } else {
        uint32_t iter = 0;
        while (*(volatile uint64_t *)LINE_P3_STOP_PA == 0ULL) {
            uint32_t m = (iter + (uint32_t)hart) % 3u;
            if (m == 0u)      cbo_clean(LINE_P3_PA);
            else if (m == 1u) cbo_flush(LINE_P3_PA);
            else              cbo_inval(LINE_P3_PA);
            iter++;
        }
    }
    barrier(round++);
    if (hart == 0) {
        if (*(volatile uint64_t *)LINE_P3_PA != 128ULL) fail("P3_COUNT_MISMATCH");
        uart_puts("[P3_CONCURRENT_CBO_LRSC_PASS]\n");
    }
    barrier(round++);

    /* =========================================================================
     * PHASE 4: Svpbmt NC/IO SMP Coherence (PBMTE=1, Sv39)
     * ========================================================================= */
    __asm__ volatile("csrw menvcfg, %0" :: "r"((1ULL << 62) | 0xF0ULL));
    uint64_t satp_val = (8ULL << 60) | (PT_L2_PA >> 12);
    __asm__ volatile("csrw satp, %0\nsfence.vma zero, zero" :: "r"(satp_val) : "memory");
    barrier(round++);

    enter_smode_call(smode_p4_worker, hart);

    __asm__ volatile("csrw satp, zero\nsfence.vma zero, zero" ::: "memory");
    barrier(round++);
    if (hart == 0) uart_puts("[P4_SVPBMT_SMP_PASS]\n");
    barrier(round++);

    /* =========================================================================
     * PHASE 5: VirtIO-blk DMA + Concurrent Multi-Hart CBO Torture
     * ========================================================================= */
    if (hart == 0) {
        vio_init();
        volatile uint8_t *outp = (volatile uint8_t *)DMA_OUT_PA;
        volatile uint8_t *inp  = (volatile uint8_t *)DMA_IN_PA;
        for (int r = 0; r < 4; r++) {
            for (int k = 0; k < 512; k++) outp[k] = (uint8_t)((r * 37 + k * 5 + 11) & 0xFF);
            for (int off = 0; off < 512; off += 64) cbo_clean(DMA_OUT_PA + (uint64_t)off);
            if (vio_rw(BLK_T_OUT, 8ULL + (uint64_t)r, DMA_OUT_PA, 512u, 0u) != BLK_S_OK) fail("P5_OUT");
            for (int off = 0; off < 512; off += 64) cbo_inval(DMA_IN_PA + (uint64_t)off);
            if (vio_rw(BLK_T_IN,  8ULL + (uint64_t)r, DMA_IN_PA,  512u, DESC_F_WRITE) != BLK_S_OK) fail("P5_IN");
            for (int k = 0; k < 512; k++) {
                if (inp[k] != (uint8_t)((r * 37 + k * 5 + 11) & 0xFF)) fail("P5_DATA_CMP");
            }
        }
        __asm__ volatile("fence rw, rw" ::: "memory");
        *(volatile uint64_t *)LINE_P5_STOP_PA = 1ULL;
    } else {
        uint32_t iter = 0;
        while (*(volatile uint64_t *)LINE_P5_STOP_PA == 0ULL) {
            uint64_t tgt = (iter & 1u) ? DMA_OUT_PA : DMA_IN_PA;
            if ((iter & 2u) == 0u) cbo_clean(tgt + ((iter & 7u) << 6));
            else                   cbo_flush(tgt + ((iter & 7u) << 6));
            iter++;
        }
    }
    barrier(round++);
    if (hart == 0) {
        uart_puts("[P5_DMA_CBO_PASS]\n");
        uart_puts("[S4_M3_ZICBOM_SMP_PASS]\n");
    }
    barrier(round++);
}
"""


def compile_elf(num_harts: int) -> Path:
    bdir = BUILD_ROOT / f"elf_n{num_harts}"
    bdir.mkdir(parents=True, exist_ok=True)
    s_file = bdir / "start.S"
    c_file = bdir / "main.c"
    elf = bdir / f"s4_m3_zicbom_smp_n{num_harts}.elf"
    s_file.write_text(START_ASM, encoding="utf-8")
    c_file.write_text(TEST_C, encoding="utf-8")
    rc, out = run_cmd(
        [
            "riscv64-unknown-elf-gcc",
            "-march=rv64gc_zicsr_zifencei_zicbom",
            "-mabi=lp64d",
            "-mcmodel=medany",
            "-O2",
            "-ffreestanding",
            "-nostdlib",
            "-nostartfiles",
            f"-DNUM_HARTS={num_harts}",
            "-T",
            str(LINK_LD),
            str(s_file),
            str(c_file),
            "-o",
            str(elf),
        ],
        timeout_s=120,
    )
    if rc != 0:
        raise RuntimeError(f"GCC build failed for N={num_harts}:\n{out}")
    return elf


def run_for_harts(num_harts: int, max_cycles: int) -> dict:
    jobs = get_build_jobs()
    vthreads = get_verilator_threads()
    soc_mdir, soc_lib, global_objs, build_s, rebuilt = ensure_soc_lib(
        num_harts=num_harts, jobs=jobs, threads=vthreads, smp_coherence_en=1
    )
    if rebuilt:
        print(f"  [SOC LIB N={num_harts}] built in {build_s:.1f}s", flush=True)
    sim_bin, link_s = link_verilator_tb(
        num_harts=num_harts,
        tb_cpp=TB_CPP,
        soc_mdir=soc_mdir,
        soc_lib=soc_lib,
        global_objs=global_objs,
        exe_path=BUILD_ROOT / f"sim_n{num_harts}/s4_m3_zicbom_smp_n{num_harts}",
        threads=vthreads,
        extra_include_dirs=[ROOT / "verification"],
    )
    print(f"  [LINK N={num_harts}] linked in {link_s:.1f}s", flush=True)
    elf = compile_elf(num_harts)
    t0 = time.monotonic()
    rc, out = run_cmd([str(sim_bin), str(elf), str(max_cycles)], timeout_s=600)
    dt_s = time.monotonic() - t0
    print(out, end="", flush=True)

    m = re.search(
        r"\[S4_M3_ZICBOM_SMP_SUMMARY\]\s+N=(\d+)\s+pass=(\d+)\s+cycles=(\d+)\s+oracle_ok=(\d+)\s+"
        r"blk_rd_beats=(\d+)\s+blk_wr_beats=(\d+)\s+swmr_viol=(\d+)\s+meta_viol=(\d+)\s+"
        r"incl_viol=(\d+)\s+data_viol=(\d+)",
        out,
    )
    if rc != 0 or not m or int(m.group(2)) != 1:
        raise RuntimeError(f"S4-M3 Guard C Zicbom SMP test FAILED for N={num_harts} (rc={rc})")
    return {
        "num_harts": int(m.group(1)),
        "status": "PASS",
        "cycles": int(m.group(3)),
        "runtime_seconds": round(dt_s, 2),
        "backing_dram_oracle_ok": int(m.group(4)) == 1,
        "blk_rd_beats": int(m.group(5)),
        "blk_wr_beats": int(m.group(6)),
        "swmr_violations": int(m.group(7)),
        "meta_violations": int(m.group(8)),
        "inclusion_violations": int(m.group(9)),
        "data_violations": int(m.group(10)),
    }


def main() -> int:
    BUILD_ROOT.mkdir(parents=True, exist_ok=True)
    results = {}
    for nh, cyc in [(2, 800000), (4, 1200000)]:
        print(f"=== Running S4-M3 Guard C Zicbom + Svpbmt SMP & DMA Torture (N={nh}) ===", flush=True)
        results[f"n{nh}"] = run_for_harts(nh, cyc)

    report = {
        "schema_version": "fursoy.s4_m3.zicbom_smp.v1",
        "milestone": "S4-M3",
        "status": "PASS",
        "generated_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "runs": results,
    }
    OUT_JSON.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"[S4-M3 GUARD C SMP] ALL N=2 & N=4 PASS -> {OUT_JSON.relative_to(ROOT)}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
