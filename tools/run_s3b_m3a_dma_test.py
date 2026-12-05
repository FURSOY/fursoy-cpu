#!/usr/bin/env python3
"""Fursoy Slice-3B (S3B-M3a) Bare-Metal SMP Coherent VirtIO-blk DMA-vs-CPU Torture Runner.

Compiles a multi-hart bare-metal C+ASM suite and executes it on BOTH N=2 and N=4
under Vfursoy_s2_soc + live S2SwmrScoreboard (0 SWMR/meta/inclusion/data violations):
  T1: VirtIO-blk MMIO v2 register map/config + GET_ID + FLUSH + PLIC IRQ 2 claim/complete
  T2: Dirty L1D (Hart 1 MESI_M, 0 SW flush) -> VirtIO OUT (2 sectors) -> exact match in disk image + IN verify
  T3: Stale L1D (all N harts S/M) + active LR.D (with positive control!) -> VirtIO IN -> SC.D MUST fail &
      all N harts read fresh disk sector 4 with ZERO SW cache invalidation
  T4: Partial-line DIR_M RMW (Rule 2): Hart 1 dirties bytes 0..7 & 48..63 in MESI_M; VirtIO GET_ID DMA
      writes bytes 16..35 of the EXACT SAME 64B line -> bytes 0..7 & 48..63 preserved, bytes 16..35 updated
  T5: DMA-into-code-page L1I invalidation (Rule 3): all N harts execute CODE_PAGE (returns 0x111 -> cached
      in every hart's L1I), VirtIO IN overwrites CODE_PAGE from disk sector 6 (returns 0x222), all N harts
      call CODE_PAGE with ZERO fence.i -> every hart returns 0x222!
  T6: Out-of-DRAM descriptor IOERR + 16-round chained unaligned OUT/IN (incl. used.ring[7] straddle &
      PLIC IRQ 2) concurrent with multi-hart AMO/LR-SC/store memory stress.

Writes build/s3b_m3a_dma/s3b_m3a_dma.json.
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

BUILD_ROOT = ROOT / "build/s3b_m3a_dma"
OUT_JSON = BUILD_ROOT / "s3b_m3a_dma.json"
LINK_LD = ROOT / "software/baremetal/s2_link.ld"
TB_CPP = ROOT / "verification/s3b_m3a_dma_tb.cpp"

START_ASM = r"""
    .option norvc
    .option norelax

    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrr a0, mhartid
    li   t0, NUM_HARTS
    bgeu a0, t0, _hang

    /* Per-hart 16 KiB stack at 0x80400000 + (hartid+1)*0x4000 */
    addi t1, a0, 1
    slli t1, t1, 14
    li   t2, 0x80400000
    add  sp, t2, t1

    /* Disable interrupts & install M-mode trap handler */
    csrw mie, zero
    csrci mstatus, 8
    la   t0, m_trap_entry
    csrw mtvec, t0

    /* Open NAPOT all-memory PMP entry 0 */
    li   t0, -1
    csrw pmpaddr0, t0
    li   t0, 0x1f
    csrw pmpcfg0, t0

    /* Hart 0 clears BSS before releasing secondary harts */
    bnez a0, _wait_bss
    la   t0, __bss_start
    la   t1, __bss_end
_clr_bss:
    bgeu t0, t1, _bss_done
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    _clr_bss
_bss_done:
    fence rw, rw
    li   t0, 0x80500000
    li   t1, 1
    sd   t1, 0(t0)
    j    _enter_c

_wait_bss:
    li   t0, 0x80500000
_spin_bss:
    ld   t1, 0(t0)
    beqz t1, _spin_bss
    fence rw, rw

_enter_c:
    call smp_main
_hang:
    wfi
    j    _hang

    .align 4
    .globl m_trap_entry
m_trap_entry:
    addi sp, sp, -128
    sd   ra,  0(sp)
    sd   t0,  8(sp)
    sd   t1, 16(sp)
    sd   t2, 24(sp)
    sd   a0, 32(sp)
    sd   a1, 40(sp)
    sd   a2, 48(sp)
    sd   a3, 56(sp)
    sd   a4, 64(sp)
    sd   a5, 72(sp)
    sd   a6, 80(sp)
    sd   a7, 88(sp)
    csrr a0, mcause
    csrr a1, mepc
    csrr a2, mtval
    call m_trap_handler
    ld   ra,  0(sp)
    ld   t0,  8(sp)
    ld   t1, 16(sp)
    ld   t2, 24(sp)
    ld   a0, 32(sp)
    ld   a1, 40(sp)
    ld   a2, 48(sp)
    ld   a3, 56(sp)
    ld   a4, 64(sp)
    ld   a5, 72(sp)
    ld   a6, 80(sp)
    ld   a7, 88(sp)
    addi sp, sp, 128
    mret
"""

TEST_C = r"""
#include <stdint.h>

#ifndef NUM_HARTS
#define NUM_HARTS 2
#endif

#define UART_THR         0x10000000ULL
#define VIRTIO_BASE      0x10001000ULL
#define PLIC_BASE        0x0C000000ULL

#define PLIC_PRIO(src)   (*(volatile uint32_t *)(PLIC_BASE + 4ULL * (src)))
#define PLIC_EN_M(h)     (*(volatile uint32_t *)(PLIC_BASE + 0x2000ULL + 0x100ULL * (h)))
#define PLIC_THR_M(h)    (*(volatile uint32_t *)(PLIC_BASE + 0x200000ULL + 0x2000ULL * (h)))
#define PLIC_CLAIM_M(h)  (*(volatile uint32_t *)(PLIC_BASE + 0x200004ULL + 0x2000ULL * (h)))

#define VIO_REG(off)     (*(volatile uint32_t *)(VIRTIO_BASE + (off)))

#define DESC_F_NEXT      1u
#define DESC_F_WRITE     2u
#define BLK_T_IN         0u
#define BLK_T_OUT        1u
#define BLK_T_FLUSH      4u
#define BLK_T_GET_ID     8u
#define BLK_S_OK         0u
#define BLK_S_IOERR      1u

#define VQ_SIZE          64u
#define VQ_DESC_PA       0x80580000ULL
#define VQ_AVAIL_PA      0x80581000ULL
#define VQ_USED_PA       0x80582000ULL
#define VQ_HDR_PA        0x80583038ULL  /* Crosses 64B line boundary! */
#define VQ_ST_PA         0x80583107ULL  /* Odd byte offset! */
#define VQ_ID_PA         0x80583203ULL

#define BUF_OUT_PA       0x80600000ULL  /* 2 sectors (1024B) */
#define BUF_VERIFY_PA    0x80610000ULL  /* 2 sectors (1024B) */
#define BUF_IN_PA        0x80620000ULL  /* 1 sector  (512B)  */
#define LINE_RMW_PA      0x80630000ULL  /* 64B line for Rule 2 partial DIR_M RMW */
#define CODE_PAGE_PA     0x80640000ULL  /* 512B code page for Rule 3 L1I inval */
#define STRESS_A_PA      0x80650000ULL  /* Concurrent multi-hart AMO/store stress */
#define STRESS_IO_PA     0x80660000ULL  /* 16-round chained unaligned OUT/IN buffers */

/* Dedicated 64B-spaced sync variables (sets 0, 2, 3, 4.. to avoid set 1 conflict with BUF_IN+0x40!) */
#define T3_ARMED_PA      0x80502000ULL
#define T3_DMA_DONE_PA   0x80502080ULL
#define T6_STOP_PA       0x805020C0ULL
#define BAR_BASE_PA      0x80510000ULL

static volatile uint64_t g_irq2_count = 0;
static volatile uint64_t g_fail_flag  = 0;

static uint16_t g_avail_idx = 0;
static uint16_t g_seen_used = 0;

static void uart_putc(char c) {
    *(volatile uint8_t *)UART_THR = (uint8_t)c;
}

static void uart_puts(const char *s) {
    while (*s) uart_putc(*s++);
}

static void fail(const char *tag) {
    g_fail_flag = 1;
    uart_puts("FAIL:");
    uart_puts(tag);
    uart_puts("\n");
    for (;;) __asm__ volatile("wfi");
}

static inline uint64_t amoadd_d(volatile uint64_t *p, uint64_t v) {
    uint64_t old;
    __asm__ volatile("amoadd.d.aqrl %0, %2, (%1)" : "=r"(old) : "r"(p), "r"(v) : "memory");
    return old;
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

void m_trap_handler(uint64_t mcause, uint64_t mepc, uint64_t mtval) {
    (void)mepc;
    (void)mtval;
    if (mcause == 0x800000000000000BULL) {
        uint32_t src = PLIC_CLAIM_M(0);
        if (src == 2u) {
            uint32_t ist = VIO_REG(0x060);
            if (ist) VIO_REG(0x064) = ist;
            g_irq2_count++;
        }
        if (src) PLIC_CLAIM_M(0) = src;
        return;
    }
    fail("UNEXPECTED_TRAP");
}

struct virtq_desc {
    uint64_t addr;
    uint32_t len;
    uint16_t flags;
    uint16_t next;
} __attribute__((packed));

struct virtio_blk_hdr {
    uint32_t type;
    uint32_t reserved;
    uint64_t sector;
} __attribute__((packed));

static void vio_init(void) {
    if (VIO_REG(0x000) != 0x74726976u) fail("VIO_MAGIC");
    if (VIO_REG(0x004) != 2u)          fail("VIO_VER");
    if (VIO_REG(0x008) != 2u)          fail("VIO_DEVID");
    if (VIO_REG(0x00C) != 0x46555253u) fail("VIO_VENDOR");
    if (VIO_REG(0x034) != VQ_SIZE)     fail("VIO_QMAX");
    if (*(volatile uint64_t *)(VIRTIO_BASE + 0x100) != 64ULL) fail("VIO_CAP");
    if (VIO_REG(0x114) != 512u)        fail("VIO_BLKSZ");

    /* Zero virtqueue memory */
    volatile uint64_t *p = (volatile uint64_t *)VQ_DESC_PA;
    for (uint32_t i = 0; i < (0x3000 / 8); i++) p[i] = 0;

    VIO_REG(0x070) = 0u;
    while (VIO_REG(0x070) != 0u) {}
    VIO_REG(0x070) = 1u;
    VIO_REG(0x070) = 3u;

    VIO_REG(0x014) = 0u; uint32_t f0 = VIO_REG(0x010);
    VIO_REG(0x014) = 1u; uint32_t f1 = VIO_REG(0x010);
    if (f0 != 0x00000240u || f1 != 0x00000001u) fail("VIO_FEAT");
    VIO_REG(0x024) = 0u; VIO_REG(0x020) = f0;
    VIO_REG(0x024) = 1u; VIO_REG(0x020) = f1;
    VIO_REG(0x070) = 0x0Bu;

    VIO_REG(0x030) = 0u;
    VIO_REG(0x038) = VQ_SIZE;
    VIO_REG(0x080) = (uint32_t)VQ_DESC_PA;
    VIO_REG(0x084) = (uint32_t)(VQ_DESC_PA >> 32);
    VIO_REG(0x090) = (uint32_t)VQ_AVAIL_PA;
    VIO_REG(0x094) = (uint32_t)(VQ_AVAIL_PA >> 32);
    VIO_REG(0x0A0) = (uint32_t)VQ_USED_PA;
    VIO_REG(0x0A4) = (uint32_t)(VQ_USED_PA >> 32);
    VIO_REG(0x044) = 1u;
    VIO_REG(0x070) = 0x0Fu;

    /* Enable PLIC IRQ 2 on Hart 0 M-mode */
    PLIC_PRIO(2)  = 1u;
    PLIC_THR_M(0) = 0u;
    PLIC_EN_M(0)  = (1u << 2);
    uint64_t mie_v = (1ULL << 11);
    __asm__ volatile("csrs mie, %0" :: "r"(mie_v));
    __asm__ volatile("csrsi mstatus, 8");
}

struct desc_item {
    uint64_t addr;
    uint32_t len;
    uint16_t flags;
};

static uint8_t vio_submit_sync(uint32_t type, uint64_t sector,
                               const struct desc_item *data_descs, uint32_t n_data,
                               uint32_t *out_used_len) {
    volatile struct virtio_blk_hdr *hdr = (volatile struct virtio_blk_hdr *)VQ_HDR_PA;
    hdr->type = type;
    hdr->reserved = 0u;
    hdr->sector = sector;
    *(volatile uint8_t *)VQ_ST_PA = 0xFFu;

    uint32_t total = 2u + n_data;
    uint16_t base = (uint16_t)((g_avail_idx * 5u) & (VQ_SIZE - 1u));
    volatile struct virtq_desc *dt = (volatile struct virtq_desc *)VQ_DESC_PA;

    /* Descriptor 0: Header */
    dt[base].addr  = VQ_HDR_PA;
    dt[base].len   = 16u;
    dt[base].flags = DESC_F_NEXT;
    dt[base].next  = (uint16_t)((base + 1u) & (VQ_SIZE - 1u));

    /* Data descriptors */
    for (uint32_t i = 0; i < n_data; i++) {
        uint16_t idx = (uint16_t)((base + 1u + i) & (VQ_SIZE - 1u));
        dt[idx].addr  = data_descs[i].addr;
        dt[idx].len   = data_descs[i].len;
        dt[idx].flags = (uint16_t)(data_descs[i].flags | DESC_F_NEXT);
        dt[idx].next  = (uint16_t)((idx + 1u) & (VQ_SIZE - 1u));
    }

    /* Final descriptor: 1B status */
    uint16_t st_idx = (uint16_t)((base + total - 1u) & (VQ_SIZE - 1u));
    dt[st_idx].addr  = VQ_ST_PA;
    dt[st_idx].len   = 1u;
    dt[st_idx].flags = DESC_F_WRITE;
    dt[st_idx].next  = 0u;

    uint16_t aslot = (uint16_t)(g_avail_idx & (VQ_SIZE - 1u));
    *(volatile uint16_t *)(VQ_AVAIL_PA + 4ULL + (uint64_t)aslot * 2ULL) = base;
    __asm__ volatile("fence w, w" ::: "memory");
    g_avail_idx++;
    *(volatile uint16_t *)(VQ_AVAIL_PA + 2ULL) = g_avail_idx;
    __asm__ volatile("fence w, o" ::: "memory");

    uint64_t irq_before = g_irq2_count;
    VIO_REG(0x050) = 0u; /* QueueNotify */

    /* Wait for PLIC IRQ 2 AND used.idx advance */
    while (g_irq2_count == irq_before) {}
    volatile uint16_t *used_idx_p = (volatile uint16_t *)(VQ_USED_PA + 2ULL);
    while (*used_idx_p == g_seen_used) {}
    __asm__ volatile("fence r, r" ::: "memory");

    uint16_t uslot = (uint16_t)(g_seen_used & (VQ_SIZE - 1u));
    uint32_t uid  = *(volatile uint32_t *)(VQ_USED_PA + 4ULL + (uint64_t)uslot * 8ULL);
    uint32_t ulen = *(volatile uint32_t *)(VQ_USED_PA + 8ULL + (uint64_t)uslot * 8ULL);
    if (uid != base) fail("USED_ID_MISMATCH");
    if (out_used_len) *out_used_len = ulen;
    g_seen_used++;
    return *(volatile uint8_t *)VQ_ST_PA;
}

static uint64_t expected_t2_word(uint32_t w) {
    return 0xD1A7000000000000ULL | ((uint64_t)w << 16) | (uint64_t)(w * 3u + 7u);
}

static uint64_t expected_t3_word(uint32_t w) {
    return 0x5EC4000000000000ULL | ((uint64_t)w << 16) | (uint64_t)(w ^ 0xA5A5u);
}

void smp_main(uint64_t hart) {
    uint32_t round = 0;

    /* -----------------------------------------------------------------------
     * T1: VirtIO MMIO v2 Init + GET_ID + FLUSH + PLIC IRQ 2
     * ----------------------------------------------------------------------- */
    if (hart == 0) {
        vio_init();
        struct desc_item d_id = { VQ_ID_PA, 20u, DESC_F_WRITE };
        uint32_t ulen = 0;
        uint8_t st = vio_submit_sync(BLK_T_GET_ID, 0, &d_id, 1, &ulen);
        if (st != BLK_S_OK || ulen != 21u) fail("T1_GETID_ST");
        const char *exp_id = "fursoy-vblk0";
        volatile uint8_t *id_p = (volatile uint8_t *)VQ_ID_PA;
        for (int i = 0; i < 12; i++) {
            if (id_p[i] != (uint8_t)exp_id[i]) fail("T1_GETID_DATA");
        }
        st = vio_submit_sync(BLK_T_FLUSH, 0, 0, 0, &ulen);
        if (st != BLK_S_OK) fail("T1_FLUSH");
        uart_puts("T1_PASS\n");
    }
    barrier(round++);

    /* -----------------------------------------------------------------------
     * T2: Dirty L1D (Hart 1 MESI_M, ZERO SW flush!) -> VirtIO OUT (2 sectors)
     * ----------------------------------------------------------------------- */
    if (hart == 1) {
        volatile uint64_t *p = (volatile uint64_t *)BUF_OUT_PA;
        for (uint32_t w = 0; w < 128u; w++) p[w] = expected_t2_word(w);
        /* NO cache flush! Lines stay dirty in Hart 1's L1D MESI_M! */
    }
    barrier(round++);

    if (hart == 0) {
        struct desc_item d_out[2] = {
            { BUF_OUT_PA,       512u, 0u },
            { BUF_OUT_PA + 512, 512u, 0u }
        };
        if (vio_submit_sync(BLK_T_OUT, 2ULL, d_out, 2, 0) != BLK_S_OK) fail("T2_OUT");
        struct desc_item d_in = { BUF_VERIFY_PA, 1024u, DESC_F_WRITE };
        if (vio_submit_sync(BLK_T_IN, 2ULL, &d_in, 1, 0) != BLK_S_OK) fail("T2_IN");
        volatile uint64_t *v = (volatile uint64_t *)BUF_VERIFY_PA;
        for (uint32_t w = 0; w < 128u; w++) {
            if (v[w] != expected_t2_word(w)) fail("T2_VERIFY");
        }
        uart_puts("T2_PASS\n");
    }
    barrier(round++);

    /* -----------------------------------------------------------------------
     * T3: Stale L1D (S/M across all harts) + Active LR.D -> VirtIO IN (sector 4)
     *     -> SC.D MUST fail & all N harts read fresh sector 4 with ZERO SW inval!
     * ----------------------------------------------------------------------- */
    if (hart == 0) {
        volatile uint64_t *p = (volatile uint64_t *)BUF_IN_PA;
        for (uint32_t w = 0; w < 64u; w++) p[w] = 0x5555555555555555ULL;
        *(volatile uint64_t *)T3_ARMED_PA    = 0ULL;
        *(volatile uint64_t *)T3_DMA_DONE_PA = 0ULL;
    }
    barrier(round++);

    /* Every hart populates L1D with stale 0x55... copies */
    {
        volatile uint64_t *p = (volatile uint64_t *)BUF_IN_PA;
        uint64_t acc = 0;
        for (uint32_t w = 0; w < 64u; w++) acc ^= p[w];
        if (acc != 0ULL) fail("T3_STALE_PRELOAD");
    }
    barrier(round++);

    if (hart == 1) {
        /* Positive control: LR.D + unrelated store to T3_ARMED + SC.D MUST SUCCEED */
        uint64_t tmp = 0, sc_ctrl = 1;
        volatile uint64_t *res_p = (volatile uint64_t *)(BUF_IN_PA + 0x40ULL);
        __asm__ volatile("lr.d %0, (%1)" : "=r"(tmp) : "r"(res_p) : "memory");
        *(volatile uint64_t *)T3_ARMED_PA = 0ULL;
        __asm__ volatile("sc.d %0, %2, (%1)" : "=r"(sc_ctrl) : "r"(res_p), "r"(0x1111111111111111ULL) : "memory");
        if (sc_ctrl != 0ULL) fail("T3_CTRL_SC_FAILED");

        /* Dirty word 0 in MESI_M, then arm LR.D on BUF_IN + 0x40 (now MESI_M!) */
        *(volatile uint64_t *)BUF_IN_PA = 0xDEADBEEF12345678ULL;
        __asm__ volatile("lr.d %0, (%1)" : "=r"(tmp) : "r"(res_p) : "memory");
        __asm__ volatile("fence w, w" ::: "memory");
        *(volatile uint64_t *)T3_ARMED_PA = 1ULL;

        /* Wait for Hart 0's coherent VirtIO DMA IN to overwrite BUF_IN */
        while (*(volatile uint64_t *)T3_DMA_DONE_PA == 0ULL) {}
        __asm__ volatile("fence r, rw" ::: "memory");

        /* SC.D MUST FAIL because coherent DMA snooped & invalidated BUF_IN + 0x40! */
        uint64_t sc_res = 0;
        __asm__ volatile("sc.d %0, %2, (%1)" : "=r"(sc_res) : "r"(res_p), "r"(0xBAD0BAD0ULL) : "memory");
        if (sc_res == 0ULL) fail("T3_DMA_DID_NOT_BREAK_LRSC");
    } else if (hart == 0) {
        while (*(volatile uint64_t *)T3_ARMED_PA == 0ULL) {}
        struct desc_item d_in = { BUF_IN_PA, 512u, DESC_F_WRITE };
        if (vio_submit_sync(BLK_T_IN, 4ULL, &d_in, 1, 0) != BLK_S_OK) fail("T3_IN");
        __asm__ volatile("fence rw, rw" ::: "memory");
        *(volatile uint64_t *)T3_DMA_DONE_PA = 1ULL;
    }
    barrier(round++);

    /* ALL N harts verify fresh sector 4 with ZERO SW cache invalidation! */
    {
        volatile uint64_t *p = (volatile uint64_t *)BUF_IN_PA;
        for (uint32_t w = 0; w < 64u; w++) {
            if (p[w] != expected_t3_word(w)) fail("T3_FRESH_DATA");
        }
    }
    barrier(round++);
    if (hart == 0) uart_puts("T3_PASS\n");

    /* -----------------------------------------------------------------------
     * T4 (Rule 2): Partial-line DIR_M RMW (Hart 1 dirties bytes 0..7 & 48..63
     *              in MESI_M; VirtIO GET_ID DMA writes bytes 16..35 of SAME line!)
     * ----------------------------------------------------------------------- */
    if (hart == 1) {
        volatile uint64_t *l = (volatile uint64_t *)LINE_RMW_PA;
        l[0] = 0xCAFEBABE12345678ULL;
        l[1] = 0x0123456789ABCDEFULL;
        l[2] = 0xAAAAAAAAAAAAAAAAULL;
        l[3] = 0xBBBBBBBBBBBBBBBBULL;
        l[4] = 0xCCCCCCCCCCCCCCCCULL;
        l[5] = 0xDDDDDDDDDDDDDDDDULL;
        l[6] = 0x1122334455667788ULL;
        l[7] = 0x99AABBCCDDEEFF00ULL;
        /* Keep dirty in Hart 1's L1D MESI_M! */
    }
    barrier(round++);

    if (hart == 0) {
        struct desc_item d_rmw = { LINE_RMW_PA + 16ULL, 20u, DESC_F_WRITE };
        if (vio_submit_sync(BLK_T_GET_ID, 0ULL, &d_rmw, 1, 0) != BLK_S_OK) fail("T4_GETID");
    }
    barrier(round++);

    /* ALL N harts verify untouched dirty CPU bytes AND DMA-written bytes 16..35! */
    {
        volatile uint64_t *l = (volatile uint64_t *)LINE_RMW_PA;
        volatile uint8_t  *b = (volatile uint8_t  *)LINE_RMW_PA;
        if (l[0] != 0xCAFEBABE12345678ULL) fail("T4_CPU_LO0_LOST");
        if (l[1] != 0x0123456789ABCDEFULL) fail("T4_CPU_LO1_LOST");
        if (l[6] != 0x1122334455667788ULL) fail("T4_CPU_HI6_LOST");
        if (l[7] != 0x99AABBCCDDEEFF00ULL) fail("T4_CPU_HI7_LOST");
        const char *exp_id = "fursoy-vblk0";
        for (int i = 0; i < 12; i++) {
            if (b[16 + i] != (uint8_t)exp_id[i]) fail("T4_DMA_BYTES");
        }
        if (b[36] != 0xCCu || b[37] != 0xCCu || b[38] != 0xCCu || b[39] != 0xCCu) fail("T4_OVERWRITE_PAST35");
    }
    barrier(round++);
    if (hart == 0) uart_puts("T4_PASS\n");

    /* -----------------------------------------------------------------------
     * T5 (Rule 3): DMA-into-code-page Coherent L1I Invalidation!
     * ----------------------------------------------------------------------- */
    if (hart == 0) {
        volatile uint32_t *cp = (volatile uint32_t *)CODE_PAGE_PA;
        cp[0] = 0x11100513u; /* addi a0, zero, 0x111 */
        cp[1] = 0x00008067u; /* ret */
        __asm__ volatile("fence.i" ::: "memory");
    }
    barrier(round++);

    /* Every hart executes CODE_PAGE -> caches v1 (0x111) in every hart's L1I */
    {
        uint64_t (*fn)(void) = (uint64_t (*)(void))CODE_PAGE_PA;
        if (fn() != 0x111ULL) fail("T5_V1");
    }
    barrier(round++);

    if (hart == 0) {
        struct desc_item d_code = { CODE_PAGE_PA, 512u, DESC_F_WRITE };
        if (vio_submit_sync(BLK_T_IN, 6ULL, &d_code, 1, 0) != BLK_S_OK) fail("T5_DMA_IN");
    }
    barrier(round++);

    /* ZERO fence.i! Hardware Rule 3 l1i_inval_valid_o MUST have invalidated CODE_PAGE in all L1Is! */
    {
        uint64_t (*fn)(void) = (uint64_t (*)(void))CODE_PAGE_PA;
        if (fn() != 0x222ULL) fail("T5_V2_STALE_L1I");
    }
    barrier(round++);
    if (hart == 0) uart_puts("T5_PASS\n");

    /* -----------------------------------------------------------------------
     * T6: Out-of-DRAM IOERR + 16-Round Chained Unaligned OUT/IN (incl. used.ring[7]
     *     straddle) CONCURRENT with Multi-Hart AMO/LR-SC/Store Stress!
     * ----------------------------------------------------------------------- */
    if (hart == 0) {
        /* Rule 4 / OOB buffer rejection */
        struct desc_item d_oob = { 0x10000000ULL, 512u, DESC_F_WRITE };
        if (vio_submit_sync(BLK_T_IN, 0ULL, &d_oob, 1, 0) != BLK_S_IOERR) fail("T6_OOB_IOERR");

        *(volatile uint64_t *)T6_STOP_PA = 0ULL;
        volatile uint64_t *sa = (volatile uint64_t *)STRESS_A_PA;
        for (int i = 0; i < 16; i++) sa[i * 8] = 0ULL;
    }
    barrier(round++);

    if (hart != 0) {
        /* Secondary harts hammer shared DRAM lines concurrently with Hart 0's VirtIO DMA! */
        volatile uint64_t *cnt_p = (volatile uint64_t *)STRESS_A_PA;
        volatile uint64_t *scratch = (volatile uint64_t *)(STRESS_A_PA + 64ULL * (hart + 1));
        uint64_t iter = 0;
        while (*(volatile uint64_t *)T6_STOP_PA == 0ULL) {
            amoadd_d(cnt_p, 1ULL);
            scratch[0] = (hart << 32) | iter;
            scratch[7] = ~((hart << 32) | iter);
            iter++;
        }
    } else {
        /* Hart 0 runs 16 chained unaligned OUT -> IN round-trips (hits used.ring[7], [15] straddles!) */
        for (uint32_t r = 0; r < 16u; r++) {
            uint64_t sec = 16ULL + (uint64_t)(r * 2u);
            uint64_t off_o1 = STRESS_IO_PA + 0x0000ULL + (r & 15u) + 1u; /* unaligned */
            uint64_t off_o2 = STRESS_IO_PA + 0x0400ULL + 0x3Du;          /* crosses line */
            uint64_t off_i1 = STRESS_IO_PA + 0x1000ULL + ((r * 3u) & 31u) + 3u;
            uint64_t off_i2 = STRESS_IO_PA + 0x1400ULL + 0x3Bu;

            volatile uint8_t *po1 = (volatile uint8_t *)off_o1;
            volatile uint8_t *po2 = (volatile uint8_t *)off_o2;
            for (uint32_t k = 0; k < 137u; k++) po1[k] = (uint8_t)((r * 29u + k * 7u + 3u) & 0xFFu);
            for (uint32_t k = 0; k < 375u; k++) po2[k] = (uint8_t)((r * 29u + (k + 137u) * 7u + 3u) & 0xFFu);

            struct desc_item dout[2] = { { off_o1, 137u, 0u }, { off_o2, 375u, 0u } };
            if (vio_submit_sync(BLK_T_OUT, sec, dout, 2, 0) != BLK_S_OK) fail("T6_OUT");

            struct desc_item din[2] = { { off_i1, 211u, DESC_F_WRITE }, { off_i2, 301u, DESC_F_WRITE } };
            if (vio_submit_sync(BLK_T_IN, sec, din, 2, 0) != BLK_S_OK) fail("T6_IN");

            volatile uint8_t *pi1 = (volatile uint8_t *)off_i1;
            volatile uint8_t *pi2 = (volatile uint8_t *)off_i2;
            for (uint32_t k = 0; k < 211u; k++) {
                uint8_t exp = (uint8_t)((r * 29u + k * 7u + 3u) & 0xFFu);
                if (pi1[k] != exp) fail("T6_CMP1");
            }
            for (uint32_t k = 0; k < 301u; k++) {
                uint8_t exp = (uint8_t)((r * 29u + (k + 211u) * 7u + 3u) & 0xFFu);
                if (pi2[k] != exp) fail("T6_CMP2");
            }
        }
        __asm__ volatile("fence rw, rw" ::: "memory");
        *(volatile uint64_t *)T6_STOP_PA = 1ULL;
    }
    barrier(round++);

    if (hart == 0) {
        if (*(volatile uint64_t *)STRESS_A_PA == 0ULL) fail("T6_NO_CONCURRENT_AMO");
        uart_puts("T6_PASS\n");
        uart_puts("S3B_M3A_ALL_PASS\n");
    }
    barrier(round++);
}
"""


def compile_elf(num_harts: int) -> Path:
    bdir = BUILD_ROOT / f"elf_n{num_harts}"
    bdir.mkdir(parents=True, exist_ok=True)
    s_file = bdir / "start.S"
    c_file = bdir / "main.c"
    elf = bdir / f"s3b_m3a_dma_n{num_harts}.elf"
    s_file.write_text(START_ASM, encoding="utf-8")
    c_file.write_text(TEST_C, encoding="utf-8")
    rc, out = run_cmd(
        [
            "riscv64-unknown-elf-gcc",
            "-march=rv64gc",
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
        exe_path=BUILD_ROOT / f"sim_n{num_harts}/s3b_m3a_dma_n{num_harts}",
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
        r"\[S3B_M3A_DMA_SUMMARY\]\s+N=(\d+)\s+pass=(\d+)\s+cycles=(\d+)\s+disk_t2_ok=(\d+)\s+"
        r"blk_rd_beats=(\d+)\s+blk_wr_beats=(\d+)\s+blk_flushes=(\d+)\s+virtio_irqs=(\d+)\s+"
        r"swmr_viol=(\d+)\s+meta_viol=(\d+)\s+incl_viol=(\d+)\s+data_viol=(\d+)",
        out,
    )
    if rc != 0 or not m or int(m.group(2)) != 1:
        raise RuntimeError(f"S3B-M3a SMP DMA test FAILED for N={num_harts} (rc={rc})")
    return {
        "num_harts": int(m.group(1)),
        "status": "PASS",
        "cycles": int(m.group(3)),
        "runtime_seconds": round(dt_s, 2),
        "disk_t2_ok": int(m.group(4)) == 1,
        "blk_rd_beats": int(m.group(5)),
        "blk_wr_beats": int(m.group(6)),
        "blk_flushes": int(m.group(7)),
        "virtio_irqs": int(m.group(8)),
        "swmr_violations": int(m.group(9)),
        "meta_violations": int(m.group(10)),
        "inclusion_violations": int(m.group(11)),
        "data_violations": int(m.group(12)),
    }


def main() -> int:
    BUILD_ROOT.mkdir(parents=True, exist_ok=True)
    results = {}
    for nh, cyc in [(2, 800000), (4, 1200000)]:
        print(f"=== Running S3B-M3a SMP Coherent VirtIO-blk DMA Torture (N={nh}) ===", flush=True)
        results[f"n{nh}"] = run_for_harts(nh, cyc)

    report = {
        "milestone": "S3B-M3a",
        "status": "PASS",
        "generated_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "runs": results,
    }
    OUT_JSON.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"[S3B-M3a SMP DMA] ALL N=2 & N=4 PASS -> {OUT_JSON.relative_to(ROOT)}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
