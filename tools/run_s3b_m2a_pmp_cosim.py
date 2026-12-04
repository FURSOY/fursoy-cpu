#!/usr/bin/env python3
"""
Fursoy Slice-3B (S3B-M2a) Architectural PMP + Truthful misa Sail Lockstep Runner (L3).

Verifies 1-to-1 instruction/register/trap lockstep against sail-riscv v0.16 using
tools/sail/fursoy_s3b_m2_sail_config.json (pmp.count=16, G=0, misa=0x800000000014112D,
PMP_ClearPermissions WARL):
  1. pmp_01_misa_and_csr_warl:
     - Truthful misa == 0x800000000014112D (read-only WARL on writes)
     - All 16 pmpaddr0..15 + pmpcfg0/pmpcfg2 RW, [63:54]=0, [6:5]=0
     - PMP_ClearPermissions WARL (R=0,W=1 clears {X,W,R})
     - Odd pmpcfg1 (0x3a1) & pmpcfg3 (0x3a3) -> Illegal Instruction (cause=2)
     - S-mode PMP CSR access -> Illegal Instruction (cause=2)
     - L-lock on pmpcfg/pmpaddr + TOR predecessor lock on pmpaddr[i-1]
     - Immediate PMP CSR write visibility WITHOUT SFENCE.VMA
  2. pmp_02_modes_priv_mprv_and_ops:
     - OFF/TOR/NA4/NAPOT across M/S/U modes (S/U default deny, M L=0 bypass, M L=1 enforce)
     - Load (5), Store (7), AMO (7, requires R&&W), SC (7), SLF-denied load (5)
     - MMIO Load/Store PMP denial (5/7)
     - mstatus.MPRV=1 with MPP=S and MPP=U
     - 8B ld/sd straddling 4B NA4 boundary in S-mode AND M-mode L=0 (immediate fault)
  3. pmp_03_ifetch_rvc_straddle_and_ptw:
     - IFetch Access Fault (1) in S-mode, U-mode, and M-mode L=1
     - RVC 32-bit instruction straddling 4B NA4 boundary: epc=PC, tval=PC+2 (M & delegated S)
     - Post-taken-branch masking: taken c.j at end of X=1 region before X=0 region does NOT fault
     - Sv39 PTW PMP denial on PTE page -> Instruction/Load/Store Access Fault (1/5/7, NOT 12/13/15)
     - Sv39 translated PA PMP denial -> Instruction/Load/Store Access Fault (1/5/7)

Writes report strictly to build/s3b_m2a/pmp_cosim.json.
"""

from __future__ import annotations

import json
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import run_s1_sail_cosim as s1  # noqa: E402
import run_s25_sail_fuzz as f25  # noqa: E402
import run_s3b_m1_rvc_cosim as rvc  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s3b_m2a/pmp_cosim"
REPORT_PATH = ROOT / "build/s3b_m2a/pmp_cosim.json"
M2_SAIL_CFG = ROOT / "tools/sail/fursoy_s3b_m2_sail_config.json"


PMP_WORKLOADS: dict[str, str] = {
    "pmp_01_misa_and_csr_warl": s1.COMMON_HTIF_MACROS + r"""
.option push
.option norvc
.section .text.init
.globl _start
_start:
    la   t0, m_trap_handler
    csrw mtvec, t0
    csrw medeleg, zero
    li   s10, 0             # trap counter

    # 1. Truthful misa == 0x800000000014112D, read-only WARL
    csrr s0, misa
    li   t0, -1
    csrw misa, t0
    csrr s1, misa
    csrw misa, zero
    csrr s2, misa

    # 2. All 16 pmpaddr0..15 RW + [63:54] hardwired 0
    li   t0, -1
    csrw pmpaddr0,  t0
    csrw pmpaddr1,  t0
    csrw pmpaddr2,  t0
    csrw pmpaddr3,  t0
    csrw pmpaddr4,  t0
    csrw pmpaddr5,  t0
    csrw pmpaddr6,  t0
    csrw pmpaddr7,  t0
    csrw pmpaddr8,  t0
    csrw pmpaddr9,  t0
    csrw pmpaddr10, t0
    csrw pmpaddr11, t0
    csrw pmpaddr12, t0
    csrw pmpaddr13, t0
    csrw pmpaddr14, t0
    csrw pmpaddr15, t0
    csrr a0, pmpaddr0
    csrr a1, pmpaddr7
    csrr a2, pmpaddr8
    csrr a3, pmpaddr15

    # Reset pmpaddr0..15 to known distinct patterns
    li   t0, 0x1001
    csrw pmpaddr0, t0
    li   t0, 0x2002
    csrw pmpaddr1, t0
    li   t0, 0x3003
    csrw pmpaddr2, t0
    li   t0, 0x4004
    csrw pmpaddr15, t0
    csrr a4, pmpaddr0
    csrr a5, pmpaddr15

    # 3. PMP_ClearPermissions WARL (R=0, W=1 clears {X, W, R}; reserved [6:5]=0)
    #    byte0=0x06(R0W1X1->0x00), byte1=0x1e(NAPOT R0W1X1->0x18),
    #    byte2=0x1a(NAPOT R0W1X0->0x18), byte3=0x6f(resv[6:5]->0x0f),
    #    byte4=0x17(NA4 RWX->0x17), byte5=0x12(NA4 R0W1->0x10),
    #    byte6=0x0e(TOR R0W1X1->0x08), byte7=0x1f(NAPOT RWX->0x1f)
    li   t0, 0x1f0e12176f1a1e06
    csrw pmpcfg0, t0
    csrr s3, pmpcfg0
    csrw pmpcfg2, t0
    csrr s4, pmpcfg2
    csrw pmpcfg0, zero
    csrw pmpcfg2, zero

    # 4. Odd pmpcfg1 (0x3a1) and pmpcfg3 (0x3a3) -> Illegal Instruction (cause=2)
    .word 0x3a102573        # csrr a0, 0x3a1
    .word 0x3a101073        # csrw 0x3a1, zero
    .word 0x3a302573        # csrr a0, 0x3a3
    .word 0x3a301073        # csrw 0x3a3, zero

    # 5. Immediate visibility of PMP CSR write WITHOUT sfence.vma + S-mode CSR illegal
    #    Entry 0: NAPOT RWX covering all memory (pmpaddr0 = -1, cfg0 = 0x1f)
    li   t0, -1
    csrw pmpaddr0, t0
    li   t0, 0x1f
    csrw pmpcfg0, t0

    # Enter S-mode: attempt csrr pmpcfg0 -> must trap cause=2!
    la   t0, smode_csr_test
    csrw mepc, t0
    li   t1, (1 << 11)      # MPP = S
    csrw mstatus, t1
    mret

smode_csr_test:
    csrr a6, pmpcfg0        # illegal in S-mode -> cause=2 (handler advances mepc+4)
    csrr a7, pmpaddr0       # illegal in S-mode -> cause=2
    ecall                   # return to M-mode (cause=9 -> handler jumps to after_smode_csr)

after_smode_csr:
    # Immediate PMP write visibility WITHOUT sfence.vma:
    # Restrict target_word_a (4B NA4) in entry 0 to R-only (0x11), entry 1 = all-space RWX (0x1f)
    la   t0, target_word_a
    srli t0, t0, 2
    csrw pmpaddr0, t0
    li   t0, -1
    csrw pmpaddr1, t0
    li   t0, 0x1f11         # entry0=NA4 R-only, entry1=NAPOT RWX
    csrw pmpcfg0, t0
    # NO sfence.vma! Drop straight into S-mode and store to target_word_a -> must fault (cause=7)
    la   t0, smode_imm_vis
    csrw mepc, t0
    li   t1, (1 << 11)
    csrw mstatus, t1
    mret

smode_imm_vis:
    la   t2, target_word_a
    lw   s5, 0(t2)          # allowed (R=1)
    sw   s5, 0(t2)          # MUST fault cause=7 immediately!
    ecall                   # return to M-mode -> after_imm_vis

after_imm_vis:
    # 6. L-lock & TOR predecessor lock (use entries 4 & 5 so code/data in entry 15 stays RWX)
    li   t0, -1
    csrw pmpaddr15, t0
    li   t0, (0x1f << 56)   # entry 15 = NAPOT RWX
    csrw pmpcfg2, t0
    csrw pmpcfg0, zero

    la   t0, tor_lo_buf
    srli t0, t0, 2
    csrw pmpaddr4, t0       # predecessor for TOR entry 5
    la   t1, tor_hi_buf
    srli t1, t1, 2
    csrw pmpaddr5, t1       # top of TOR entry 5
    # Lock entry 5 as TOR R-only (L=1, A=01, R=1 -> 0x89 at byte 5 = shift 40)
    li   t2, 0x89
    slli t2, t2, 40
    csrw pmpcfg0, t2

    # Try to mutate locked pmpaddr4 (TOR predecessor!), pmpaddr5, and pmpcfg0[5] -> MUST be ignored!
    li   t3, 0x123456
    csrw pmpaddr4, t3
    csrw pmpaddr5, t3
    csrw pmpcfg0, zero
    csrr s6, pmpaddr4
    csrr s7, pmpaddr5
    csrr s8, pmpcfg0

    # Verify M-mode write to locked R-only TOR region [tor_lo_buf, tor_hi_buf) faults cause=7!
    la   t0, tor_lo_buf
    lw   s9, 0(t0)          # M-mode read allowed (L=1, R=1)
    sw   s9, 0(t0)          # M-mode write MUST fault cause=7 (L=1, W=0)!

    HTIF_EXIT 0

.balign 4
m_trap_handler:
    addi s10, s10, 1
    csrr t4, mcause
    csrr t5, mepc
    csrr t6, mtval
    li   a7, 9              # S-mode ecall?
    beq  t4, a7, .Lret_m
    addi t5, t5, 4
    csrw mepc, t5
    mret
.Lret_m:
    # Return to M-mode after S-mode ecall
    li   t3, (3 << 11)
    csrs mstatus, t3
    # Distinguish first vs second S-mode ecall using mepc
    la   t3, smode_imm_vis
    bltu t5, t3, 1f
    la   t5, after_imm_vis
    csrw mepc, t5
    mret
1:  la   t5, after_smode_csr
    csrw mepc, t5
    mret

.section .data
.balign 64
target_word_a:
    .word 0x11223344
    .word 0x55667788
.balign 64
tor_lo_buf:
    .word 0xCAFEBABE
    .word 0xDEADBEEF
tor_hi_buf:
    .word 0x0
.option pop
""",

    "pmp_02_modes_priv_mprv_and_ops": s1.COMMON_HTIF_MACROS + r"""
.option push
.option norvc
.section .text.init
.globl _start
_start:
    la   t0, m_trap_handler
    csrw mtvec, t0
    csrw medeleg, zero
    li   s10, 0             # trap counter
    li   s11, 0             # cause checksum

    # 1. Default S-mode & U-mode DENY when all pmpcfg == 0 (no matching entry)
    csrw pmpcfg0, zero
    csrw pmpcfg2, zero
    la   t0, s_default_deny_entry
    csrw mepc, t0
    li   t1, (1 << 11)      # MPP = S
    csrw mstatus, t1
    mret                    # immediate IFetch Access Fault (cause=1, mtval=s_default_deny_entry)!

after_s_default_deny:
    la   t0, s_default_deny_entry
    csrw mepc, t0
    li   t1, 0              # MPP = U
    csrw mstatus, t1
    mret                    # immediate IFetch Access Fault (cause=1) in U-mode!

after_u_default_deny:
    # 2. Configure rich PMP table:
    #    Entry 0: NA4 on na4_word (4 bytes), L=0, R=1, W=0, X=0 (cfg=0x11) -> tests R-only, store fault, AMO fault, SC fault, 8B partial overlap!
    #    Entry 1: NAPOT 64B on slf_buf (align 64 -> pmpaddr = (pa>>2) | 7), L=0, R=0, W=1? No, R=0,W=0,X=0 (0x18) -> tests SLF denial & load/store fault!
    #    Entry 2: NAPOT 4KiB on MMIO 0x0200_0000 (pmpaddr = (0x02000000>>2) | 0x1ff), L=0, R=0, W=0, X=0 (0x18) -> tests MMIO load/store fault!
    #    Entry 3: NAPOT all-space RWX (pmpaddr=-1, cfg=0x1f) -> background for code/stack/other data
    la   t0, na4_word
    srli t0, t0, 2
    csrw pmpaddr0, t0

    la   t0, slf_buf
    srli t0, t0, 2
    ori  t0, t0, 7          # 64B NAPOT (k=3 trailing ones: 2^(3+3)=64B)
    csrw pmpaddr1, t0

    li   t0, (0x02000000 >> 2) | 0x1ff
    csrw pmpaddr2, t0

    li   t0, -1
    csrw pmpaddr3, t0

    li   t0, 0x1f181811     # e0=NA4 R, e1=NAPOT none, e2=NAPOT none, e3=NAPOT RWX
    csrw pmpcfg0, t0

    # 3. M-mode L=0 partial overlap on NA4 MUST STILL FAULT (matches Sail v0.16!)
    la   s0, na4_word
    lw   a0, 0(s0)          # 4B fully inside NA4 -> M-mode L=0 allows!
    sw   a0, 0(s0)          # 4B fully inside NA4 -> M-mode L=0 bypasses W=0 and allows!
    ld   a1, 0(s0)          # 8B straddles 4B NA4 -> MUST FAULT cause=5 even in M-mode L=0!
    sd   a0, 0(s0)          # 8B straddles 4B NA4 -> MUST FAULT cause=7 even in M-mode L=0!

    # 4. M-mode MPRV=1 with MPP=S (01) and MPP=U (00)
    #    Entry 0 is R-only, Entry 1 is none (0x18), Entry 3 is RWX.
    #    In M-mode with MPRV=1, MPP=S: ld from slf_buf -> cause=5; sw to na4_word -> cause=7; lw from na4_word -> OK!
    li   t0, (1 << 17) | (1 << 11)  # MPRV=1, MPP=S
    csrw mstatus, t0
    lw   a2, 0(s0)          # allowed (R=1 in S-mode)
    sw   a2, 0(s0)          # MUST fault cause=7 (W=0 in S-mode)
    la   s1, slf_buf
    ld   a3, 0(s1)          # MUST fault cause=5 (R=0 in S-mode)
    # Now MPRV=1, MPP=U (00):
    li   t0, (1 << 17)      # MPRV=1, MPP=U
    csrw mstatus, t0
    sw   a2, 0(s0)          # MUST fault cause=7
    ld   a3, 0(s1)          # MUST fault cause=5
    csrw mstatus, zero      # clear MPRV

    # 5. Pre-populate slf_buf in M-mode (L=0 bypasses entry 1!) then enter S-mode
    #    to test: Load fault (5), Store fault (7), AMO fault (7 on R-only), SC fault (7 on R-only),
    #    8B NA4 straddle (5/7), SLF-denied load (5), MMIO load/store fault (5/7)
    li   t0, 0x123456789ABCDEF0
    sd   t0, 0(s1)
    la   t0, smode_ops_test
    csrw mepc, t0
    li   t1, (1 << 11)      # MPP = S
    csrw mstatus, t1
    mret

smode_ops_test:
    la   s0, na4_word
    la   s1, slf_buf
    la   s2, ok_buf

    # (a) NA4 R-only: lw OK, sw -> cause=7, amoadd.w -> cause=7 (requires R&&W), lr.w OK, sc.w -> cause=7
    lw   a4, 0(s0)
    sw   a4, 0(s0)          # fault 7
    amoadd.w a5, a4, (s0)   # fault 7 (AMO needs R&&W)
    lr.w a5, (s0)           # allowed (R=1)
    sc.w a6, a4, (s0)       # fault 7 (SC needs W=1!)
    # (b) 8B straddling 4B NA4 in S-mode: ld -> cause=5, sd -> cause=7
    ld   a5, 0(s0)          # fault 5
    sd   a4, 0(s0)          # fault 7
    # (c) Store-to-Load Forwarding (SLF) & none-region load/store:
    #     Back-to-back store + load to ok_buf (allowed) then denied slf_buf
    li   t0, 0x55AA112233447788
    sd   t0, 0(s2)
    ld   a5, 0(s2)          # allowed SLF!
    sd   t0, 0(s1)          # fault 7 on slf_buf
    ld   a6, 0(s1)          # fault 5 on slf_buf
    # (d) MMIO region 0x0200_0000 (CLINT msip[0]) denied by entry 2 (cfg=0x18):
    li   s3, 0x02000000
    lw   a6, 0(s3)          # fault 5 (MMIO load)
    sw   zero, 0(s3)        # fault 7 (MMIO store)
    ecall                   # return to M-mode -> after_smode_ops

after_smode_ops:
    # 6. U-mode data checks: verify same faults in U-mode (priv=0)
    la   t0, umode_ops_test
    csrw mepc, t0
    csrw mstatus, zero      # MPP = U
    mret

umode_ops_test:
    la   s0, na4_word
    lw   a4, 0(s0)          # allowed (R=1)
    sw   a4, 0(s0)          # fault 7
    ecall                   # cause=8 -> return to M-mode -> done!

after_umode_ops:
    HTIF_EXIT 0

.balign 4
s_default_deny_entry:
    nop
    nop

.balign 4
m_trap_handler:
    addi s10, s10, 1
    csrr t4, mcause
    csrr t5, mepc
    csrr t6, mtval
    slli s11, s11, 4
    xor  s11, s11, t4

    # Default-deny IFetch tests (mepc == s_default_deny_entry)
    la   t3, s_default_deny_entry
    beq  t5, t3, .Ldef_deny_ret

    # S-mode ecall (cause=9) -> after_smode_ops
    li   t3, 9
    beq  t4, t3, .Lfrom_s_ecall

    # U-mode ecall (cause=8) -> after_umode_ops
    li   t3, 8
    beq  t4, t3, .Lfrom_u_ecall

    # Normal data fault: skip faulting 4-byte instruction
    addi t5, t5, 4
    csrw mepc, t5
    mret

.Ldef_deny_ret:
    # Check MPP in mstatus to distinguish S vs U default-deny test
    csrr t2, mstatus
    srli t2, t2, 11
    andi t2, t2, 3
    li   t3, (3 << 11)
    csrs mstatus, t3        # return to M-mode
    beqz t2, 1f
    la   t5, after_s_default_deny
    csrw mepc, t5
    mret
1:  la   t5, after_u_default_deny
    csrw mepc, t5
    mret

.Lfrom_s_ecall:
    li   t3, (3 << 11)
    csrs mstatus, t3
    la   t5, after_smode_ops
    csrw mepc, t5
    mret

.Lfrom_u_ecall:
    li   t3, (3 << 11)
    csrs mstatus, t3
    la   t5, after_umode_ops
    csrw mepc, t5
    mret

.section .data
.balign 64
na4_word:
    .word 0x13579BDF
    .word 0x2468ACE0
.balign 64
slf_buf:
    .zero 64
.balign 64
ok_buf:
    .zero 64
.option pop
""",

    "pmp_03_ifetch_rvc_straddle_and_ptw": s1.COMMON_HTIF_MACROS + r"""
.option push
.option rvc
.section .text.init
.globl _start
_start:
    la   t0, m_trap_handler
    csrw mtvec, t0
    la   t0, s_trap_handler
    csrw stvec, t0
    csrw medeleg, zero
    li   s10, 0             # trap counter

    # -------------------------------------------------------------------------
    # 1. RVC 32-bit instruction straddling 4B PMP boundary (PC in X=1, PC+2 in X=0)
    #    Place a 16B code island at rvc_island (16B aligned):
    #      +0x00: c.nop        (2B)
    #      +0x02: addi a0, a0, 7 (4B -> low16 at +0x02, high16 at +0x04!)
    #      +0x06: c.j  rvc_pass_land (2B)
    #    Configure:
    #      Entry 0: NA4 at rvc_island + 0x00 -> X=1, R=1 (cfg=0x15)
    #      Entry 1: NA4 at rvc_island + 0x04 -> X=0, R=1 (cfg=0x11)  <-- DENY EXECUTE ON 2ND HALFWORD!
    #      Entry 2: NAPOT all-space RWX (cfg=0x1f)
    #    Execute in S-mode -> c.nop at +0x00 succeeds, then 32b addi at +0x02 MUST fault:
    #      Test 1A (medeleg=0):    mcause=1, mepc=rvc_island+2, mtval=rvc_island+4!
    #      Test 1B (medeleg=1<<1): scause=1, sepc=rvc_island+2, stval=rvc_island+4!
    # -------------------------------------------------------------------------
    la   t0, rvc_island
    srli t1, t0, 2
    csrw pmpaddr0, t1
    addi t1, t1, 1          # +4 bytes
    csrw pmpaddr1, t1
    li   t1, -1
    csrw pmpaddr2, t1
    li   t1, 0x1f1115       # e0=NA4 RX, e1=NA4 R-only (no X), e2=NAPOT RWX
    csrw pmpcfg0, t1

    # Test 1A: M-mode trap
    li   a0, 10
    la   t0, rvc_island
    csrw mepc, t0
    li   t1, (1 << 11)      # MPP = S
    csrw mstatus, t1
    mret

after_straddle_m:
    # Test 1B: Delegated S-mode trap (medeleg = 1 << 1)
    li   t0, (1 << 1)
    csrw medeleg, t0
    la   t0, rvc_island
    csrw mepc, t0
    li   t1, (1 << 11)      # MPP = S
    csrw mstatus, t1
    mret

after_straddle_s:
    csrw medeleg, zero

    # Test 1C: Now grant X=1 on rvc_island + 0x04 (cfg1=0x15) -> straddling 32b addi MUST SUCCEED!
    li   t1, 0x1f1515
    csrw pmpcfg0, t1
    la   t0, rvc_island
    csrw mepc, t0
    li   t1, (1 << 11)
    csrw mstatus, t1
    mret

after_straddle_ok:
    # -------------------------------------------------------------------------
    # 2. Post-Taken-Branch Masking:
    #    Place `c.nop` (+0x00) and `c.j post_br_target` (+0x02) in X=1 NA4 (entry 0),
    #    with immediately following 4B word (+0x04) in X=0 NA4 (entry 1)!
    #    Taken c.j MUST redirect cleanly to post_br_target with ZERO fault!
    # -------------------------------------------------------------------------
    la   t0, branch_edge_island
    srli t1, t0, 2
    csrw pmpaddr0, t1
    addi t1, t1, 1          # +4 bytes (NO EXECUTE!)
    csrw pmpaddr1, t1
    li   t1, -1
    csrw pmpaddr2, t1
    li   t1, 0x1f1115
    csrw pmpcfg0, t1

    la   t0, branch_edge_island
    csrw mepc, t0
    li   t1, (1 << 11)
    csrw mstatus, t1
    mret

after_post_br_ok:
    # -------------------------------------------------------------------------
    # 3. Sv39 PTW PMP Access Fault vs Page Fault + Translated PA PMP Denial
    #    Build 3-level Sv39 tables:
    #      - 0x8000_0000..0x8000_FFFF identity mapped (4KiB leaves, RWXAD)
    #      - VA 0x4000_0000 -> PA ptw_target_page (RWXAD leaf inside sv39_l0_restricted!)
    #    First test: Put sv39_l0_restricted (4KiB aligned) in PMP entry 0 with R=0 (cfg=0x18, 4KiB NAPOT)!
    #    Entry 1: NAPOT all-space RWX (0x1f).
    #    In S-mode:
    #      - Load VA 0x4000_0000 -> PTW reads sv39_l0_restricted -> PMP DENY -> Load Access Fault (cause=5, NOT 13!)
    #      - Store VA 0x4000_0000 -> Store Access Fault (cause=7, NOT 15!)
    #      - Fetch VA 0x4000_0000 -> Instruction Access Fault (cause=1, NOT 12!)
    #    Second test: Allow sv39_l0_restricted, instead restrict ptw_target_page (4KiB NAPOT) to R-only (0x19):
    #      - Load VA 0x4000_0000 -> OK!
    #      - Store VA 0x4000_0000 -> Store Access Fault (cause=7)!
    #      - Fetch VA 0x4000_0000 -> Instruction Access Fault (cause=1)!
    # -------------------------------------------------------------------------
    csrw pmpcfg0, zero
    li   t0, -1
    csrw pmpaddr2, t0
    li   t0, 0x1f0000       # entry 2 = all-space RWX
    csrw pmpcfg0, t0

    # Populate ptw_target_page[0] with `ret` (0x00008067)
    la   t0, ptw_target_page
    li   t1, 0x00008067
    sw   t1, 0(t0)
    li   t1, 0x55667788
    sw   t1, 8(t0)
    fence.i

    # sv39_l2[2] -> sv39_l1_80 (for 0x8000_0000 identity)
    la   t0, sv39_l2
    la   t1, sv39_l1_80
    srli t2, t1, 12
    slli t2, t2, 10
    ori  t2, t2, 0x01
    sd   t2, 16(t0)

    la   t3, sv39_l0_80
    srli t2, t3, 12
    slli t2, t2, 10
    ori  t2, t2, 0x01
    sd   t2, 0(t1)

    # Identity map 32 pages 0x8000_0000..0x8001_FFFF (RWXAD = 0xCF)
    li   t4, 0
    li   t5, 32
1:  li   t2, 0x80000
    add  t2, t2, t4
    slli t2, t2, 10
    ori  t2, t2, 0xCF
    slli t6, t4, 3
    add  t6, t3, t6
    sd   t2, 0(t6)
    addi t4, t4, 1
    blt  t4, t5, 1b

    # sv39_l2[1] -> sv39_l1_40 -> sv39_l0_restricted -> ptw_target_page (VA 0x4000_0000)
    la   t1, sv39_l1_40
    srli t2, t1, 12
    slli t2, t2, 10
    ori  t2, t2, 0x01
    sd   t2, 8(t0)          # VPN[2] = 1 (0x4000_0000)

    la   t3, sv39_l0_restricted
    srli t2, t3, 12
    slli t2, t2, 10
    ori  t2, t2, 0x01
    sd   t2, 0(t1)          # VPN[1] = 0

    la   t4, ptw_target_page
    srli t2, t4, 12
    slli t2, t2, 10
    ori  t2, t2, 0xCF       # RWXAD
    sd   t2, 0(t3)          # VPN[0] = 0

    # Enable Sv39 satp
    la   t0, sv39_l2
    srli t0, t0, 12
    li   t1, 8
    slli t1, t1, 60
    or   t0, t0, t1
    csrw satp, t0
    sfence.vma

    # Test 3A: Deny PMP on sv39_l0_restricted (4KiB NAPOT: (pa>>2)|0x1ff, cfg=0x18)
    la   t0, sv39_l0_restricted
    srli t0, t0, 2
    ori  t0, t0, 0x1ff
    csrw pmpaddr0, t0
    li   t0, 0x1f0018       # e0=4KiB none, e2=all-space RWX
    csrw pmpcfg0, t0
    sfence.vma

    la   t0, smode_ptw_deny_test
    csrw mepc, t0
    li   t1, (1 << 11)
    csrw mstatus, t1
    mret

after_ptw_deny:
    # Test 3B: Allow sv39_l0_restricted; restrict ptw_target_page (4KiB NAPOT) to R-only (cfg=0x19)
    la   t0, ptw_target_page
    srli t0, t0, 2
    ori  t0, t0, 0x1ff
    csrw pmpaddr0, t0
    li   t0, 0x1f0019       # e0=4KiB R-only, e2=all-space RWX
    csrw pmpcfg0, t0
    sfence.vma

    la   t0, smode_pa_deny_test
    csrw mepc, t0
    li   t1, (1 << 11)
    csrw mstatus, t1
    mret

after_pa_deny:
    csrw satp, zero
    sfence.vma
    HTIF_EXIT 0

# ---- S-mode test fragments ----
.balign 16
rvc_island:
    c.nop                   # +0x00 (2B, in NA4 entry 0 X=1)
    .hword 0x0513           # +0x02: low 16 bits of `addi a0, a0, 7` (0x00750513)
    .hword 0x0075           # +0x04: high 16 bits (in NA4 entry 1!)
    ecall                   # +0x06: returns to M-mode after Test 1C succeeds!

.balign 16
branch_edge_island:
    c.nop                   # +0x00 (2B, in NA4 entry 0 X=1)
    c.j  post_br_target     # +0x02 (2B, taken branch right before X=0 NA4 entry 1!)
    .word 0x00000013        # +0x04 (in NA4 entry 1 X=0 — MUST NOT FAULT!)
post_br_target:
    c.addi a0, 3
    ecall                   # returns to M-mode -> after_post_br_ok

.balign 4
.option norvc
smode_ptw_deny_test:
    li   s0, 0x40000000
    lw   a1, 8(s0)          # PTW PMP deny -> Load Access Fault (cause=5, mtval=0x40000008)
    sw   a1, 8(s0)          # PTW PMP deny -> Store Access Fault (cause=7, mtval=0x40000008)
    jalr ra, s0, 0          # PTW PMP deny -> Instruction Access Fault (cause=1, mepc=0x40000000, mtval=0x40000000)
    ecall                   # -> after_ptw_deny

smode_pa_deny_test:
    li   s0, 0x40000000
    lw   a2, 8(s0)          # PA PMP R=1 -> succeeds (0x55667788)
    sw   a2, 8(s0)          # PA PMP W=0 -> Store Access Fault (cause=7)
    jalr ra, s0, 0          # PA PMP X=0 -> Instruction Access Fault (cause=1)
    ecall                   # -> after_pa_deny

.balign 4
s_trap_handler:
    addi s10, s10, 1
    csrr s4, scause
    csrr s5, sepc
    csrr s6, stval
    # S-mode delegated fetch fault from rvc_island+2 -> return via ecall to M-mode
    la   t0, s_done_deleg
    csrw sepc, t0
    sret
s_done_deleg:
    ecall

.balign 4
m_trap_handler:
    addi s10, s10, 1
    csrr t4, mcause
    csrr t5, mepc
    csrr t6, mtval

    # Check if this is Instruction Access Fault (cause=1)
    li   t3, 1
    beq  t4, t3, .Lm_ifetch_fault

    # Check if S-mode ecall (cause=9)
    li   t3, 9
    beq  t4, t3, .Lm_secall

    # Otherwise load/store access fault (5 or 7) in 32-bit S-mode code: skip 4 bytes
    addi t5, t5, 4
    csrw mepc, t5
    mret

.Lm_ifetch_fault:
    # Distinguish rvc_island+2 vs VA 0x40000000
    li   t3, 0x40000000
    beq  t5, t3, .Lm_ifetch_40
    # Return to M-mode after_straddle_m
    li   t3, (3 << 11)
    csrs mstatus, t3
    la   t5, after_straddle_m
    csrw mepc, t5
    mret
.Lm_ifetch_40:
    # Return in S-mode to ra (instruction right after jalr ra, s0, 0)
    csrw mepc, ra
    mret

.Lm_secall:
    li   t3, (3 << 11)
    csrs mstatus, t3
    la   t3, s_done_deleg
    beq  t5, t3, .Lret_straddle_s
    la   t3, rvc_island + 6
    beq  t5, t3, .Lret_straddle_ok
    la   t3, post_br_target + 2
    beq  t5, t3, .Lret_post_br
    la   t3, smode_pa_deny_test
    bgeu t5, t3, .Lret_pa_deny
    la   t5, after_ptw_deny
    csrw mepc, t5
    mret
.Lret_straddle_s:
    la   t5, after_straddle_s
    csrw mepc, t5
    mret
.Lret_straddle_ok:
    la   t5, after_straddle_ok
    csrw mepc, t5
    mret
.Lret_post_br:
    la   t5, after_post_br_ok
    csrw mepc, t5
    mret
.Lret_pa_deny:
    la   t5, after_pa_deny
    csrw mepc, t5
    mret

.section .bss
.balign 4096
sv39_l2:
    .zero 4096
.balign 4096
sv39_l1_80:
    .zero 4096
.balign 4096
sv39_l0_80:
    .zero 4096
.balign 4096
sv39_l1_40:
    .zero 4096
.balign 4096
sv39_l0_restricted:
    .zero 4096
.balign 4096
ptw_target_page:
    .zero 4096
.option pop
""",
}


def run_suite(tb_exe: Path, ld_path: Path, name: str, src: str, march: str) -> dict:
    asm_path = BUILD_DIR / f"{name}.S"
    elf_path = BUILD_DIR / f"{name}.elf"
    asm_path.write_text(src, encoding="utf-8")

    gcc_cmd = [
        "riscv64-unknown-elf-gcc",
        f"-march={march}",
        "-mabi=lp64d",
        "-mcmodel=medany",
        "-mno-relax",
        "-nostdlib",
        "-nostartfiles",
        "-Wl,--no-relax",
        "-Wl,--build-id=none",
        "-T", str(ld_path),
        str(asm_path),
        "-o", str(elf_path),
    ]
    res = subprocess.run(gcc_cmd, cwd=ROOT, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"GCC failed on {name}:\n{res.stdout}\n{res.stderr}")

    htif_pc = s1.get_symbol_address(elf_path, "_htif_halt")
    segs = s1.parse_elf_segments(elf_path, BUILD_DIR, name)

    sail_log_path = BUILD_DIR / f"{name}.sail.log"
    sail_cmd = [
        str(s1.SAIL_BIN),
        "--config", str(M2_SAIL_CFG),
        "--trace-instr",
        "--trace-reg",
        "--trace-exception",
        "--trace-output", str(sail_log_path),
        str(elf_path),
    ]
    sres = subprocess.run(sail_cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
    if sres.returncode != 0:
        raise RuntimeError(f"Sail failed on {name}:\n{sres.stdout}\n{sres.stderr}")

    sail_steps = rvc.parse_sail_trace_rvc(sail_log_path.read_text(encoding="utf-8", errors="replace"))
    trimmed_sail = []
    for st in sail_steps:
        if st["pc"] == htif_pc:
            break
        trimmed_sail.append(st)

    fur_trace_path = BUILD_DIR / f"{name}.fursoy.jsonl"
    tb_cmd = [
        str(tb_exe),
        "--trace-out", str(fur_trace_path),
        "--htif-pc", f"{htif_pc:x}",
        "--max-cycles", "400000",
    ]
    for paddr, seg_path in segs:
        tb_cmd.extend(["--seg", f"{paddr:x}:{seg_path}"])
    fres = subprocess.run(tb_cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
    if fres.returncode != 0:
        raise RuntimeError(f"Fursoy TB failed on {name}:\n{fres.stdout}\n{fres.stderr}")

    fur_events = [
        json.loads(line)
        for line in fur_trace_path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    return rvc.compare_traces_strict(name, trimmed_sail, fur_events)


def main() -> int:
    t0 = time.time()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    ld_path = BUILD_DIR / "link.ld"
    ld_path.write_text(s1.LINKER_SCRIPT, encoding="utf-8")

    tb_exe = f25._ensure_verilator_tb()
    results = []
    all_passed = True

    for name, src in PMP_WORKLOADS.items():
        print(f"\n[S3B-M2a PMP-COSIM] Running '{name}'...")
        cmp_res = run_suite(tb_exe, ld_path, name, src, "rv64imafdc_zba_zbb_zicsr_zifencei")
        results.append(cmp_res)
        status = "PASS" if cmp_res["matched"] else "FAIL"
        print(
            f"  [{status}] {name}: steps={cmp_res['sail_steps']} "
            f"gprs={cmp_res['gprs_checked']} traps={cmp_res['traps_checked']} "
            f"fetch_faults={cmp_res.get('fetch_faults_checked', 0)}"
        )
        if not cmp_res["matched"]:
            all_passed = False
            for m in cmp_res["mismatches"]:
                print(f"    MISMATCH: {m}")

    report = {
        "schema_version": "fursoy.s3b_m2a.pmp_cosim.v1",
        "milestone": "S3B-M2a",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "sail_config": str(M2_SAIL_CFG.relative_to(ROOT)),
        "passed": all_passed,
        "suites_passed": sum(1 for r in results if r["matched"]),
        "suites_total": len(results),
        "total_steps_verified": sum(r["sail_steps"] for r in results),
        "total_traps_verified": sum(r["traps_checked"] for r in results),
        "elapsed_s": round(time.time() - t0, 2),
        "suites": results,
    }
    REPORT_PATH.parent.mkdir(parents=True, exist_ok=True)
    REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(
        f"\n[S3B-M2a PMP-COSIM] {report['suites_passed']}/{report['suites_total']} suites PASS "
        f"({report['total_steps_verified']} steps, {report['total_traps_verified']} traps) in {report['elapsed_s']}s"
    )
    return 0 if all_passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
