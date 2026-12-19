#!/usr/bin/env python3
"""Fursoy Slice-3.5 Directed Verilator Deadlock Reproducers (Red-Then-Green Gate).

Compiles untouched fursoy_s2_soc (NUM_HARTS=1, SMP_COHERENCE_EN=1) against
fpga/rtl/fursoy_s3_sram_macros_fpga.sv using the exact S35-M1/M3 zero-rtl/
defines (-DFURSOY_S3_SRAM_MACROS_SV -DFURSOY_SYNTH_SRAM_BB) and read-only
probes (tb/s35_deadlock_probes.vlt).

Reproducer Cases:
  1. repro1a_trt_lq_drop        — Rank 1: 1 squashed in-flight PTW + 32 live
                                  DTLB misses (16 LQ + 16 SQ) overrunning
                                  TRT_DEPTH=32 via unregistered dtlb_miss_alloc_o
                                  / p3_retry_fire -> orphaned LQ entry freeze.
  2. repro1b_trt_sq_drop        — Rank 1: 1 squashed in-flight PTW + 16 LQ +
                                  16 SQ misses ending in single-port AGU0 store
                                  overrun -> orphaned SQ entry freeze.
  3. repro2a_amo_lock_wbb_leak  — Rank 2A: L1D amo_line_lock_q way-unreserved
                                  dirty eviction into WBB by prefetcher during
                                  AMO window -> store_m2_wbb_fire leaks
                                  amo_line_lock_q=1 -> fence rw,rw freeze.
  4. repro2b_amo_lock_dma_snoop — Rank 2B: Leaked amo_line_lock_q=1 blocks
                                  coherence_mgr VirtIO-blk DMA snoop
                                  (snoop_req_valid_i=1, snoop_req_ready_o=0).

Exit semantics:
  - Exits 0 ONLY when ALL cases report PASS with 0 deadlocks and 0 TRT-drop /
    AMO-lock violations.
  - On untouched frozen Slice-3 RTL (1deee72), deadlocks are reproduced loudly
    and the script exits non-zero.
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import compute_rtl_sha256, run_cmd  # noqa: E402

BUILD_ROOT = ROOT / "build/s35_deadlock_repros"
LINK_LD = ROOT / "software/baremetal/s2_link.ld"
TB_CPP = ROOT / "tb/s35_deadlock_tb.cpp"
PROBES_VLT = ROOT / "tb/s35_deadlock_probes.vlt"
JOBS = int(os.environ.get("FURSOY_JOBS", "6"))

# -----------------------------------------------------------------------------
# Common Baremetal Startup + Trap Handler
# -----------------------------------------------------------------------------
START_ASM = r"""
    .option norvc
    .option norelax
    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrr a0, mhartid
    bnez a0, _hang
    li   sp, 0x80404000
    csrw mie, zero
    csrci mstatus, 8
    la   t0, m_trap_entry
    csrw mtvec, t0
    li   t0, -1
    csrw pmpaddr0, t0
    li   t0, 0x1f
    csrw pmpcfg0, t0
    la   t0, __bss_start
    la   t1, __bss_end
_clr_bss:
    bgeu t0, t1, _bss_done
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    _clr_bss
_bss_done:
    fence rw, rw
    call repro_main
_hang:
    wfi
    j    _hang

    .align 4
    .globl m_trap_entry
m_trap_entry:
    li   t0, 0x10000000
    li   t1, 'M'
    sb   t1, 0(t0)
    li   t1, '!'
    sb   t1, 0(t0)
    li   t1, '\n'
    sb   t1, 0(t0)
1:  wfi
    j    1b

    .align 4
    .globl s_trap_entry
s_trap_entry:
    li   t0, 0x10000000
    li   t1, 'S'
    sb   t1, 0(t0)
    li   t1, '!'
    sb   t1, 0(t0)
    li   t1, '\n'
    sb   t1, 0(t0)
1:  wfi
    j    1b
"""

# -----------------------------------------------------------------------------
# Repro 1 (Rank 1): Sv39 S-mode (SIE=0) TRT_DEPTH=32 Overrun
#   mode=0 (repro1a_trt_lq_drop): interleaved 16x(sd, ld) -> 32nd miss is LQ
#   mode=1 (repro1b_trt_sq_drop): 16x ld then 16x sd     -> 32nd miss is SQ
# -----------------------------------------------------------------------------
REPRO1_ASM = r"""
    .option norvc
    .option norelax
    .text
    .align 6
    .globl repro1_burst_lq
repro1_burst_lq:
    /* a0 = wrong-path VA (0x40000000 on trigger, warm stack ptr on BPU train)
       a1 = mode (0 = train bnez NOT-TAKEN, 1 = full trigger)
       a2 = multiplier (7) */
    addi sp, sp, -96
    sd   s0,  0(sp); sd s1,  8(sp); sd s2, 16(sp); sd s3, 24(sp)
    sd   s4, 32(sp); sd s5, 40(sp); sd s6, 48(sp); sd s7, 56(sp)
    sd   s8, 64(sp); sd s9, 72(sp); sd s10,80(sp); sd s11,88(sp)
    beqz a1, .L_lq_branch_gate

    /* Pre-load 16 base pointers at offset 0xFF8 of odd pages so 0(r) and 8(r) hit 32 distinct VPNs! */
    li   t0, 0x40001ff8
    mv   s0, t0;  li t1, 0x2000
    add  s1,  s0,  t1
    add  s2,  s1,  t1
    add  s3,  s2,  t1
    add  s4,  s3,  t1
    add  s5,  s4,  t1
    add  s6,  s5,  t1
    add  s7,  s6,  t1
    add  s8,  s7,  t1
    add  s9,  s8,  t1
    add  s10, s9,  t1
    add  s11, s10, t1
    add  a3,  s11, t1
    add  a4,  a3,  t1
    add  a5,  a4,  t1
    add  a6,  a5,  t1

    /* Evict PT_L2 (0x80100000), PT_L1 (0x80101000), PT_L0 (0x80102000) from L1D and 8-way 256 KiB L2
       so the squashed 3-level Sv39 PTW walk truly misses L2->DRAM (~78+ cycles @ dram_rd_lat=16)! */
    li   t4, 0x80600000
    li   t5, 12
    li   t0, 0x1000
    li   t1, 0x8000
.L_evict_pt_lq:
    add  t3, t4, t0
    add  t2, t3, t0
    ld   t6, 0(t4)
    ld   t6, 0(t3)
    ld   t6, 0(t2)
    add  t4, t4, t1
    addi t5, t5, -1
    bnez t5, .L_evict_pt_lq
    fence rw, rw

    sfence.vma zero, zero

.L_lq_branch_gate:
    /* Trained strongly NOT-TAKEN by 8 calls with a1==0. On trigger (a1==1), 3 dependent muls (~9 cyc)
       resolve bnez TAKEN AFTER wrong-path ld t3, 0(a0) allocates TRT[0] & launches a cold DRAM PTW! */
    mul  t2, a1, a2
    mul  t2, t2, a2
    mul  t2, t2, a2
    bnez t2, .L_real_lq
    ld   t3, 0(a0)
    addi t3, t3, 1
    j    .L_ret_lq

    .align 6
.L_real_lq:
    /* 16 stores + 16 loads = 32 distinct uncached 4 KiB VPNs (interleaved sd/ld dual-issue).
       With TRT[0] occupied by the squashed in-flight PTW walk, only 31 slots remain ->
       the 32nd miss (load via p3_retry_fire / dtlb_miss_alloc_o) hits alloc_req_i && !free_found! */
    sd   zero, 0(s0);   ld   t0, 8(s0)
    sd   zero, 0(s1);   ld   t1, 8(s1)
    sd   zero, 0(s2);   ld   t2, 8(s2)
    sd   zero, 0(s3);   ld   t3, 8(s3)
    sd   zero, 0(s4);   ld   t4, 8(s4)
    sd   zero, 0(s5);   ld   t5, 8(s5)
    sd   zero, 0(s6);   ld   t6, 8(s6)
    sd   zero, 0(s7);   ld   t0, 8(s7)
    sd   zero, 0(s8);   ld   t1, 8(s8)
    sd   zero, 0(s9);   ld   t2, 8(s9)
    sd   zero, 0(s10);  ld   t3, 8(s10)
    sd   zero, 0(s11);  ld   t4, 8(s11)
    sd   zero, 0(a3);   ld   t5, 8(a3)
    sd   zero, 0(a4);   ld   t6, 8(a4)
    sd   zero, 0(a5);   ld   t0, 8(a5)
    sd   zero, 0(a6);   ld   t1, 8(a6)
    fence rw, rw
.L_ret_lq:
    ld   s0,  0(sp); ld s1,  8(sp); ld s2, 16(sp); ld s3, 24(sp)
    ld   s4, 32(sp); ld s5, 40(sp); ld s6, 48(sp); ld s7, 56(sp)
    ld   s8, 64(sp); ld s9, 72(sp); ld s10,80(sp); ld s11,88(sp)
    addi sp, sp, 96
    ret

    .align 6
    .globl repro1_burst_sq
repro1_burst_sq:
    addi sp, sp, -96
    sd   s0,  0(sp); sd s1,  8(sp); sd s2, 16(sp); sd s3, 24(sp)
    sd   s4, 32(sp); sd s5, 40(sp); sd s6, 48(sp); sd s7, 56(sp)
    sd   s8, 64(sp); sd s9, 72(sp); sd s10,80(sp); sd s11,88(sp)
    beqz a1, .L_sq_branch_gate

    li   t0, 0x40001ff8
    mv   s0, t0;  li t1, 0x2000
    add  s1,  s0,  t1
    add  s2,  s1,  t1
    add  s3,  s2,  t1
    add  s4,  s3,  t1
    add  s5,  s4,  t1
    add  s6,  s5,  t1
    add  s7,  s6,  t1
    add  s8,  s7,  t1
    add  s9,  s8,  t1
    add  s10, s9,  t1
    add  s11, s10, t1
    add  a3,  s11, t1
    add  a4,  a3,  t1
    add  a5,  a4,  t1
    add  a6,  a5,  t1

    li   t4, 0x80600000
    li   t5, 12
    li   t0, 0x1000
    li   t1, 0x8000
.L_evict_pt_sq:
    add  t3, t4, t0
    add  t2, t3, t0
    ld   t6, 0(t4)
    ld   t6, 0(t3)
    ld   t6, 0(t2)
    add  t4, t4, t1
    addi t5, t5, -1
    bnez t5, .L_evict_pt_sq
    fence rw, rw

    sfence.vma zero, zero

.L_sq_branch_gate:
    mul  t2, a1, a2
    mul  t2, t2, a2
    mul  t2, t2, a2
    bnez t2, .L_real_sq
    ld   t3, 0(a0)
    addi t3, t3, 1
    j    .L_ret_sq

    .align 6
.L_real_sq:
    /* 16 independent loads followed by 16 independent stores: the final back-to-back stores
       issue strictly single-port on AGU0, hitting the pure single-port 31/32 -> 32/32
       1-cycle registered dtlb_miss_alloc_o overrun and orphaning the 16th store in SQ! */
    ld   t0, 8(s0)
    ld   t1, 8(s1)
    ld   t2, 8(s2)
    ld   t3, 8(s3)
    ld   t4, 8(s4)
    ld   t5, 8(s5)
    ld   t6, 8(s6)
    ld   t0, 8(s7)
    ld   t1, 8(s8)
    ld   t2, 8(s9)
    ld   t3, 8(s10)
    ld   t4, 8(s11)
    ld   t5, 8(a3)
    ld   t6, 8(a4)
    ld   t0, 8(a5)
    ld   t1, 8(a6)
    sd   zero, 0(s0)
    sd   zero, 0(s1)
    sd   zero, 0(s2)
    sd   zero, 0(s3)
    sd   zero, 0(s4)
    sd   zero, 0(s5)
    sd   zero, 0(s6)
    sd   zero, 0(s7)
    sd   zero, 0(s8)
    sd   zero, 0(s9)
    sd   zero, 0(s10)
    sd   zero, 0(s11)
    sd   zero, 0(a3)
    sd   zero, 0(a4)
    sd   zero, 0(a5)
    sd   zero, 0(a6)
    fence rw, rw
.L_ret_sq:
    ld   s0,  0(sp); ld s1,  8(sp); ld s2, 16(sp); ld s3, 24(sp)
    ld   s4, 32(sp); ld s5, 40(sp); ld s6, 48(sp); ld s7, 56(sp)
    ld   s8, 64(sp); ld s9, 72(sp); ld s10,80(sp); ld s11,88(sp)
    addi sp, sp, 96
    ret
"""

REPRO1_C = r"""
#include <stdint.h>

#define UART_THR     0x10000000ULL
#define PT_L2_PA     0x80100000ULL
#define PT_L1_PA     0x80101000ULL
#define PT_L0_PA     0x80102000ULL
#define DATA_PA_BASE 0x80200000ULL
#define DATA_VA_BASE 0x40000000ULL

extern void s_trap_entry(void);
extern void repro1_burst_lq(uint64_t va0, uint64_t a1, uint64_t a2);
extern void repro1_burst_sq(uint64_t va0, uint64_t a1, uint64_t a2);

static void uart_puts(const char *s) {
    while (*s) *(volatile uint8_t *)UART_THR = (uint8_t)*s++;
}

static void smode_entry(void) {
    __asm__ volatile("csrw stvec, %0" :: "r"(s_trap_entry));
    __asm__ volatile("csrci sstatus, 2"); /* SIE = 0 */
    volatile uint64_t dummy = 0;
    for (int iter = 0; iter < 4; iter++) {
        /* Train bnez strongly NOT-TAKEN before each trigger pass */
        for (int t = 0; t < 8; t++) {
#if REPRO1_MODE == 0
            repro1_burst_lq((uint64_t)&dummy, 0ULL, 7ULL);
#else
            repro1_burst_sq((uint64_t)&dummy, 0ULL, 7ULL);
#endif
        }
#if REPRO1_MODE == 0
        repro1_burst_lq(DATA_VA_BASE, 1ULL, 7ULL);
#else
        repro1_burst_sq(DATA_VA_BASE, 1ULL, 7ULL);
#endif
    }
    uart_puts("REPRO_PASS\n");
    for (;;) __asm__ volatile("wfi");
}

void repro_main(void) {
    uint64_t *l2 = (uint64_t *)PT_L2_PA;
    uint64_t *l1 = (uint64_t *)PT_L1_PA;
    uint64_t *l0 = (uint64_t *)PT_L0_PA;
    for (int i = 0; i < 512; i++) { l2[i] = 0; l1[i] = 0; l0[i] = 0; }

    /* Identity 1 GiB leaf for MMIO (0x0000_0000..0x3FFF_FFFF) */
    l2[0] = ((0x00000000ULL >> 12) << 10) | 0xC7ULL;
    /* L2[1] -> L1 (VA 0x4000_0000..0x7FFF_FFFF) */
    l2[1] = ((PT_L1_PA >> 12) << 10) | 0x01ULL;
    /* Identity 1 GiB leaf for RAM/code/stack/PT (0x8000_0000..0xBFFF_FFFF) */
    l2[2] = ((0x80000000ULL >> 12) << 10) | 0xCFULL;

    /* L1[0] -> L0 (VA 0x4000_0000..0x401F_FFFF) */
    l1[0] = ((PT_L0_PA >> 12) << 10) | 0x01ULL;

    /* Map 64 distinct 4 KiB pages at VA 0x4000_0000 + k*0x1000 */
    for (uint64_t k = 0; k < 64ULL; k++) {
        uint64_t pa = DATA_PA_BASE + (k << 12);
        l0[k] = ((pa >> 12) << 10) | 0xC7ULL;
    }

    uint64_t satp = (8ULL << 60) | (PT_L2_PA >> 12);
    __asm__ volatile("fence rw, rw" ::: "memory");
    __asm__ volatile("csrw satp, %0" :: "r"(satp));
    __asm__ volatile("sfence.vma zero, zero" ::: "memory");

    /* Drop to S-mode with SIE=0, SPIE=0 */
    uint64_t mstatus = 0;
    __asm__ volatile("csrr %0, mstatus" : "=r"(mstatus));
    mstatus &= ~((3ULL << 11) | (1ULL << 7) | (1ULL << 5) | (1ULL << 3) | (1ULL << 1));
    mstatus |= (1ULL << 11); /* MPP = S-mode */
    __asm__ volatile("csrw mstatus, %0" :: "r"(mstatus));
    __asm__ volatile("csrw mepc, %0" :: "r"(smode_entry));
    __asm__ volatile("mret");
}
"""

# -----------------------------------------------------------------------------
# Repro 2 (Rank 2): L1D amo_line_lock_q Way-Unreserved Dirty Eviction & WBB Leak
#   mode=0 (repro2a_amo_lock_wbb_leak):  AMO refill (MESI_M) + 4 same-set
#                                        prefetches -> WBB eviction ->
#                                        store_m2_wbb_fire leak -> fence rw,rw
#   mode=1 (repro2b_amo_lock_dma_snoop): Same WBB leak followed by VirtIO-blk
#                                        DMA snoop to cached line -> snoop blocked!
# -----------------------------------------------------------------------------
REPRO2_ASM = r"""
    .option norvc
    .option norelax
    .text
    .align 6
    .globl repro2_trigger_seq
repro2_trigger_seq:
    /* a0=P0+0xF80, a1=P1+0xF80, a2=P2+0xF80, a3=P3+0xF80, a4=A (cold target, offset 0xFC0),
       a5=vio_notify_addr (0 if fence mode), a6=used_idx_pa */
    /* Strategy:
       1. Gate a0..a3 on a zero-valued 3-cycle mul (t6 = 0) so amoadd.d is ALREADY dispatched,
          translated (sq_hd_pa_valid=1, sq_hd_data_valid=1), and sitting right behind ld t3 in ROB!
       2. All 4 addresses a0..a3 have offset 0xF80 (bank 0, PA[5:3]==0), so L1D bank-conflict
          arbitration serializes ld t0, ld t1, ld t2, ld t3 strictly 1-per-cycle on Port 0 ->
          keeping load0_m1_launch / m2_l0_q.valid continuously busy (suppressing pf_m1_launch!)
          while pushing P0+0xFC0, P1+0xFC0, P2+0xFC0, P3+0xFC0 into pf_q[0..3]!
       3. The exact cycle ld t3 leaves M2 (m2_l0_q.valid==0 -> l1d_quiescent_i==1), amoadd.d is
          already at ROB head -> amo_cand_ready==1 wins Tag P0 over pf_m1_launch!
       4. During AMO_WAIT_REFILL: P0 (L2 hit) + P1, P2 (DRAM misses) move PLRU to A's way and
          drop mshr_free_count to 1 (<2), pausing P3 in pf_q until the EXACT cycle A refills
          (amo_line_lock_q<=1, dirty=1, mshr_free_count->2), whereupon P3 fires on AMO_COMPUTE
          and evicts locked dirty A into WBB -> store_m2_wbb_fire leaks amo_line_lock_q=1! */
    /* Staggered 1-cycle dependency ladder across 5 DISTINCT L1D banks (0, 1, 2, 3, 4):
       zero bank-conflict stall -> ld t0, ld t1, ld t2, ld t3, ld t6 fire on EXACT consecutive
       cycles (M1 at C, C+1, C+2, C+3, C+4) -> pf_m1_launch stays 0 until ALL 4 prefetches
       P0, P1, P2, P3 sit in pf_q == 0xf right when amoadd.d reaches ROB head! */
    li   t5, 1
    mul  t6, zero, t5
    mul  t6, t6, t5
    mul  t6, t6, t5
    mul  t6, t6, t5
    add  a0, a0, t6
    add  t6, t6, zero
    add  a1, a1, t6
    add  t6, t6, zero
    add  a2, a2, t6
    add  t6, t6, zero
    add  a3, a3, t6
    ld   t0, 0(a0)
    ld   t0, 8(a1)
    ld   t0, 16(a2)
    sd   zero, 32(sp)
    ld   t0, 24(a3)
    sd   zero, 40(sp)
    amoadd.d t4, t5, (a4)
    beqz a5, .L_do_fence
    /* Mode 2B: kick VirtIO-blk coherent DMA without executing fence/flush so leaked amo_line_lock_q
       directly stalls coherence_mgr snoop_req_valid_i against L1D snoop_req_ready_o==0! */
    sw   zero, 0(a5)
    /* Poll VirtIO used->idx (passed in a6) — DMA cannot complete while L1D snoop is blocked! */
.L_poll_used:
    lhu  t6, 0(a6)
    beqz t6, .L_poll_used
    ret
.L_do_fence:
    /* Mode 2A: fence rw,rw waits forever for l1d_quiescent_i==1 (blocked by leaked amo_line_lock_q==1!) */
    fence rw, rw
    ret
"""

REPRO2_C = r"""
#include <stdint.h>

#define UART_THR    0x10000000ULL
#define VIRTIO_BASE 0x10001000ULL
#define VIO_REG(o)  (*(volatile uint32_t *)(VIRTIO_BASE + (o)))

#define P0_BASE     0x80300000ULL
#define P1_BASE     0x80301000ULL
#define P2_BASE     0x80302000ULL
#define P3_BASE     0x80303000ULL
#define FILL_BASE   0x80310000ULL
#define AMO_BASE    0x80500000ULL

#define VQ_SIZE     64u
#define VQ_DESC_PA  0x80580000ULL
#define VQ_AVAIL_PA 0x80581000ULL
#define VQ_USED_PA  0x80582000ULL
#define VQ_HDR_PA   0x80583000ULL
#define VQ_ST_PA    0x80583100ULL
#define DMA_BUF_PA  0x80590000ULL

struct virtq_desc { uint64_t addr; uint32_t len; uint16_t flags; uint16_t next; };
struct virtq_avail { uint16_t flags; uint16_t idx; uint16_t ring[VQ_SIZE]; uint16_t used_event; };
struct virtq_used_elem { uint32_t id; uint32_t len; };
struct virtq_used { uint16_t flags; uint16_t idx; struct virtq_used_elem ring[VQ_SIZE]; uint16_t avail_event; };
struct blk_req_hdr { uint32_t type; uint32_t reserved; uint64_t sector; };

extern void repro2_trigger_seq(uint64_t p0, uint64_t p1, uint64_t p2, uint64_t p3,
                               uint64_t amo_pa, uint64_t vio_notify_pa, uint64_t used_idx_pa);

static void uart_puts(const char *s) {
    while (*s) *(volatile uint8_t *)UART_THR = (uint8_t)*s++;
}

static void vio_prep_pending_dma(void) {
    VIO_REG(0x070) = 0u;
    VIO_REG(0x070) = 1u | 2u;
    VIO_REG(0x014) = 0u; uint32_t f0 = VIO_REG(0x010);
    VIO_REG(0x014) = 1u; uint32_t f1 = VIO_REG(0x010);
    VIO_REG(0x024) = 0u; VIO_REG(0x020) = f0;
    VIO_REG(0x024) = 1u; VIO_REG(0x020) = f1;
    VIO_REG(0x070) = 1u | 2u | 8u;
    VIO_REG(0x030) = 0u;
    VIO_REG(0x038) = VQ_SIZE;
    VIO_REG(0x080) = (uint32_t)(VQ_DESC_PA & 0xFFFFFFFFULL);
    VIO_REG(0x084) = (uint32_t)(VQ_DESC_PA >> 32);
    VIO_REG(0x090) = (uint32_t)(VQ_AVAIL_PA & 0xFFFFFFFFULL);
    VIO_REG(0x094) = (uint32_t)(VQ_AVAIL_PA >> 32);
    VIO_REG(0x0A0) = (uint32_t)(VQ_USED_PA & 0xFFFFFFFFULL);
    VIO_REG(0x0A4) = (uint32_t)(VQ_USED_PA >> 32);
    VIO_REG(0x044) = 1u;
    VIO_REG(0x070) = 1u | 2u | 8u | 4u;

    /* Prepare a BLK_T_IN request targeting DMA_BUF_PA (which is cached in L1D -> forces snoop!) */
    volatile struct virtq_desc  *desc  = (volatile struct virtq_desc  *)VQ_DESC_PA;
    volatile struct virtq_avail *avail = (volatile struct virtq_avail *)VQ_AVAIL_PA;
    volatile struct virtq_used  *used  = (volatile struct virtq_used  *)VQ_USED_PA;
    volatile struct blk_req_hdr *hdr   = (volatile struct blk_req_hdr *)VQ_HDR_PA;
    volatile uint8_t            *st    = (volatile uint8_t            *)VQ_ST_PA;

    hdr->type = 0u; /* BLK_T_IN */
    hdr->reserved = 0u;
    hdr->sector = 0ULL;
    *st = 0xFFu;
    used->idx = 0u;
    desc[0].addr = VQ_HDR_PA;  desc[0].len = 16u;  desc[0].flags = 1u; desc[0].next = 1u;
    desc[1].addr = DMA_BUF_PA; desc[1].len = 512u; desc[1].flags = 3u; desc[1].next = 2u;
    desc[2].addr = VQ_ST_PA;   desc[2].len = 1u;   desc[2].flags = 2u; desc[2].next = 0u;
    avail->ring[0] = 0u;
    avail->idx = 1u;
    /* Touch DMA_BUF_PA so it is resident in L1D (MESI_M) -> DMA write MUST snoop L1D! */
    *(volatile uint64_t *)DMA_BUF_PA = 0x1122334455667788ULL;
    __asm__ volatile("fence rw, rw" ::: "memory");
}

static uint64_t touch_ro(uint64_t addr) {
    return *(volatile uint64_t *)addr;
}

void repro_main(void) {
    volatile uint64_t sink = 0;
#if REPRO2_MODE == 1
    vio_prep_pending_dma();
#endif

    for (uint64_t attempt = 0; attempt < 4ULL; attempt++) {
        uint64_t base_off = attempt * 0x10000ULL;
        uint64_t p0 = P0_BASE + base_off;
        uint64_t p1 = P1_BASE + base_off;
        uint64_t p2 = P2_BASE + base_off;
        uint64_t p3 = P3_BASE + base_off;
        uint64_t amo_pa = AMO_BASE + attempt * 0x1000ULL + 0xFC0ULL;

        /* 1. Warm ONLY P0+0xFC0 (set 63) into L2 (fast ~6-cycle L2 hit!).
              Leave P1+0xFC0, P2+0xFC0, P3+0xFC0, and amo_pa COLD in DRAM (~26+ cycles each)!
              During AMO_WAIT_REFILL:
                - A (mshr[0], way W0) -> DRAM miss (first in -> first out!)
                - P0+0xFC0 (mshr[1], way W2) -> fast L2 hit -> frees mshr[1]
                - P1+0xFC0 (mshr[2], way W1) -> DRAM miss (occupies mshr[2])
                - P2+0xFC0 (mshr[1], way W3) -> DRAM miss (occupies mshr[1], PLRU now points to W0!)
                - Now mshr_free_count == 1 < 2 -> hardware pauses P3+0xFC0 in pf_q!
                - The exact cycle A refills into W0 (amo_line_lock_q<=1, dirty=1, MESI_M),
                  mshr[0] frees -> mshr_free_count becomes 2 -> P3+0xFC0 immediately launches
                  on AMO_COMPUTE and evicts locked dirty A from W0 into WBB!! */
        /* Warm ONLY P0+0xFC0 into L2 (fast ~6-cycle L2 hit!), while amo_pa, P1, P2, P3+0xFC0
           stay COLD in DRAM (~25+ cycles)!
           With all 4 prefetches in pf_q when amoadd.d enters AMO_WAIT_REFILL:
             - A (DRAM, T+24) allocates W2
             - P0 (L2 hit, T+7) allocates W0, refills at T+7 freeing its MSHR
             - P1 (DRAM, T+27) allocates W3
             - P2 (DRAM, T+32) allocates W1 at T+9 -> PLRU now points to W2 (A!) and mshr=3
             - mshr_free=1 (<2) freezes P3 in pf_q until A refills at T+24 (lock<=1, mshr 3->2)!
             - At T+25 (AMO_COMPUTE, P1 still 2 cyc away -> zero sram_m1_global_stall!),
               P3 fires pf_m1_launch -> evicts locked dirty A (W2) into WBB at T+26! */
        sink ^= touch_ro(p0 + 0xFC0ULL);
        __asm__ volatile("fence rw, rw" ::: "memory");

        /* Reset pf_tbl_q[p0] (same pf_tr_idx, different page_tag) so p0 trains fresh at conf=2! */
        sink ^= touch_ro(p0 + 0x40000ULL);
        __asm__ volatile("fence rw, rw" ::: "memory");

        /* 2. Fill all 4 ways of L1D set 63 with 4 clean lines (evicts P0+0xFC0 from L1D into L2,
              and sets PLRU to point to W0). */
        for (uint64_t w = 0; w < 4ULL; w++) {
            sink ^= touch_ro(FILL_BASE + base_off + (w << 12) + 0xFC0ULL);
        }
        __asm__ volatile("fence rw, rw" ::: "memory");

        /* 3. Train 4 independent streams on 4 DISTINCT L1D sets (62, 61, 60, 59) using strides
              +1, +2, +3, +4 to conf=2 -> prefetches ONLY their pre-set-63 lines into 4 disjoint
              sets (ZERO set conflicts!), leaving P0..P3+0xFC0 untouched until trigger! */
        sink ^= touch_ro(p0 + 0xF00ULL);
        sink ^= touch_ro(p0 + 0xF40ULL); /* stride +1, conf=2 -> prefetches p0+0xF80 (set 62) */
        for (volatile int d = 0; d < 24; d++) { __asm__ volatile("nop"); }

        sink ^= touch_ro(p1 + 0xDC0ULL);
        sink ^= touch_ro(p1 + 0xE40ULL);
        sink ^= touch_ro(p1 + 0xEC0ULL); /* stride +2, conf=2 -> prefetches p1+0xF40 (set 61) */
        for (volatile int d = 0; d < 24; d++) { __asm__ volatile("nop"); }

        sink ^= touch_ro(p2 + 0xCC0ULL);
        sink ^= touch_ro(p2 + 0xD80ULL);
        sink ^= touch_ro(p2 + 0xE40ULL); /* stride +3, conf=2 -> prefetches p2+0xF00 (set 60) */
        for (volatile int d = 0; d < 24; d++) { __asm__ volatile("nop"); }

        sink ^= touch_ro(p3 + 0xBC0ULL);
        sink ^= touch_ro(p3 + 0xCC0ULL);
        sink ^= touch_ro(p3 + 0xDC0ULL); /* stride +4, conf=2 -> prefetches p3+0xEC0 (set 59) */
        for (volatile int d = 0; d < 48; d++) { __asm__ volatile("nop"); }
        __asm__ volatile("fence rw, rw" ::: "memory");

        /* 4. Fire the trigger sequence! */
#if REPRO2_MODE == 0
        repro2_trigger_seq(p0 + 0xF80ULL, p1 + 0xF40ULL, p2 + 0xF00ULL, p3 + 0xEC0ULL, amo_pa, 0ULL, 0ULL);
#else
        repro2_trigger_seq(p0 + 0xF80ULL, p1 + 0xF40ULL, p2 + 0xF00ULL, p3 + 0xEC0ULL, amo_pa, VIRTIO_BASE + 0x050ULL, VQ_USED_PA + 2ULL);
#endif
    }
    (void)sink;
    uart_puts("REPRO_PASS\n");
    for (;;) __asm__ volatile("wfi");
}
"""


def build_elf(name: str, asm_extra: str, c_src: str, extra_defs: list[str]) -> Path:
    cdir = BUILD_ROOT / name
    cdir.mkdir(parents=True, exist_ok=True)
    start_s = cdir / "start.S"
    extra_s = cdir / "extra.S"
    main_c = cdir / "main.c"
    elf = cdir / f"{name}.elf"

    start_s.write_text(START_ASM, encoding="utf-8")
    extra_s.write_text(asm_extra, encoding="utf-8")
    main_c.write_text(c_src, encoding="utf-8")

    cmd = [
        "riscv64-unknown-elf-gcc", "-march=rv64gc", "-mabi=lp64d", "-mcmodel=medany",
        "-O2", "-ffreestanding", "-nostdlib", "-nostartfiles",
        *extra_defs,
        "-T", str(LINK_LD), str(start_s), str(extra_s), str(main_c),
        "-o", str(elf),
    ]
    rc, out = run_cmd(cmd, timeout_s=120)
    if rc != 0:
        raise RuntimeError(f"GCC failed for {name}:\n{out}")
    return elf


def build_sim() -> Path:
    BUILD_ROOT.mkdir(parents=True, exist_ok=True)
    mdir = BUILD_ROOT / "obj_sim"
    exe = BUILD_ROOT / "s35_deadlock_sim"
    need_build = (not exe.exists()) or (os.environ.get("FURSOY_REBUILD") == "1")
    if not need_build:
        exe_mtime = exe.stat().st_mtime
        for src in (TB_CPP, PROBES_VLT, ROOT / "fpga/rtl/fursoy_s3_sram_macros_fpga.sv"):
            if src.stat().st_mtime > exe_mtime:
                need_build = True
                break
    if need_build:
        cmd = [
            "verilator", "--cc", "--exe", "--build", "-j", str(JOBS), "--threads", "2",
            "-O2", "--assert", "--x-assign", "0", "--x-initial", "0",
            "-Wno-DECLFILENAME", "-Wno-UNUSEDSIGNAL",
            f"-I{ROOT / 'rtl/core'}", f"-I{ROOT / 'rtl/platform'}", f"-I{ROOT / 'fpga/rtl'}",
            "-DFURSOY_S3_SRAM_MACROS_SV", "-DFURSOY_SYNTH_SRAM_BB",
            "-GNUM_HARTS=1", "-GSMP_COHERENCE_EN=1'b1",
            "--top-module", "fursoy_s2_soc",
            "--Mdir", str(mdir), "-o", str(exe),
            "-CFLAGS", "-O2 -std=c++17",
            str(PROBES_VLT),
            str(ROOT / "fpga/rtl/fursoy_s3_sram_macros_fpga.sv"),
            str(ROOT / "rtl/platform/fursoy_s2_soc.sv"),
            str(TB_CPP),
        ]
        print(f"[BUILD] Verilating fursoy_s2_soc (N=1, COH=1, FPGA SRAMs, -j {JOBS}) ...", flush=True)
        t0 = time.monotonic()
        rc, out = run_cmd(cmd, timeout_s=900)
        if rc != 0:
            raise RuntimeError(f"Verilator build failed (rc={rc}):\n{out[-4000:]}")
        print(f"[BUILD] Done in {time.monotonic() - t0:.1f}s -> {exe.relative_to(ROOT)}", flush=True)
    return exe


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dram-rd-lat", type=int, default=16, help="DRAM read latency cycles (default 16)")
    ap.add_argument("--max-cycles", type=int, default=200000, help="Max simulation cycles per case")
    ap.add_argument("--stall-limit", type=int, default=10000, help="Consecutive d_minstret==0 cycles to declare deadlock")
    ap.add_argument("--trace-amo", action="store_true", help="Print amo_line_lock_q transitions")
    ap.add_argument("--only", choices=["all", "1a", "1b", "2a", "2b"], default="all")
    args = ap.parse_args()

    print(f"[INFO] rtl_sha256={compute_rtl_sha256()}", flush=True)
    exe = build_sim()

    cases = [
        ("1a", "repro1a_trt_lq_drop", REPRO1_ASM, REPRO1_C, ["-DREPRO1_MODE=0"], args.dram_rd_lat),
        ("1b", "repro1b_trt_sq_drop", REPRO1_ASM, REPRO1_C, ["-DREPRO1_MODE=1"], args.dram_rd_lat),
        ("2a", "repro2a_amo_lock_wbb_leak", REPRO2_ASM, REPRO2_C, ["-DREPRO2_MODE=0"], args.dram_rd_lat),
        ("2b", "repro2b_amo_lock_dma_snoop", REPRO2_ASM, REPRO2_C, ["-DREPRO2_MODE=1"], args.dram_rd_lat),
    ]

    results: list[tuple[str, str, int, str]] = []
    all_pass = True

    for short_id, cname, asm_src, c_src, defs, rd_lat in cases:
        if args.only != "all" and args.only != short_id:
            continue
        elf = build_elf(cname, asm_src, c_src, defs)
        cmd = [
            str(exe), cname, str(elf),
            "--max-cycles", str(args.max_cycles),
            "--stall-limit", str(args.stall_limit),
            "--dram-rd-lat", str(rd_lat),
        ]
        if args.trace_amo:
            cmd.append("--trace-amo")
        print(f"\n=== Running {cname} (dram_rd_lat={rd_lat}) ===", flush=True)
        t0 = time.monotonic()
        rc, out = run_cmd(cmd, timeout_s=180)
        dt_s = time.monotonic() - t0
        print(out, end="", flush=True)
        m = re.search(r"\[S35_REPRO_SUMMARY\]\s+case=(\S+)\s+status=(\S+)\s+(.*)", out)
        status = m.group(2) if m else f"ERR(rc={rc})"
        tail = m.group(3) if m else ""
        results.append((cname, status, rc, f"{dt_s:.2f}s {tail}"))
        if rc != 0 or status != "PASS":
            all_pass = False

    print("\n================ S35 DEADLOCK REPRO SUMMARY ================")
    for cname, status, rc, info in results:
        print(f"  {cname:28s}  {status:20s}  rc={rc}  {info}")
    print("============================================================")
    return 0 if all_pass else 1


if __name__ == "__main__":
    raise SystemExit(main())
