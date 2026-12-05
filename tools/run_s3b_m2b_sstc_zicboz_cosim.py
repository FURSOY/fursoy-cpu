#!/usr/bin/env python3
"""
Fursoy Slice-3B (S3B-M2b) Sstc + Zicboz (cbo.zero) Architectural Sail Lockstep Runner (L3).

Verifies 1-to-1 instruction/register/CSR/trap lockstep against sail-riscv v0.16 using
tools/sail/fursoy_s3b_m2b_sail_config.json (Sstc=true, Zicboz=true, Zic64b=true,
pmp.count=16, G=0, misa=0x800000000014112D):
  1. sstc_01_csr_gating_and_irq:
     - menvcfg (0x30A) WARL = 0x8000_0000_0000_0081; senvcfg (0x10A) WARL = 0x81
     - stimecmp (0x14D) M-mode RW
     - S-mode stimecmp access gating: traps cause=2 when !menvcfg.STCE or !mcounteren.TM;
       succeeds when menvcfg.STCE==1 && mcounteren.TM==1
     - U-mode stimecmp access ALWAYS traps cause=2 (even with STCE=1, mcounteren.TM=1, scounteren.TM=1)
     - mip.STIP software RW when STCE=0; read-only hardware-driven when STCE=1 (stimecmp=0 -> STIP=1,
       stimecmp=-1 -> STIP=0); STCE 1->0 preserves last STIP state matching Sail v0.16
     - Delegated S-mode Sstc timer IRQ (scause=0x8000000000000005), cleared via stimecmp=-1 + sret
  2. zicboz_01_priv_gating_and_zeroing:
     - Unimplemented CMO opcodes (cbo.inval/clean/flush) trap Illegal Instruction (cause=2)
     - M-mode cbo.zero allowed with CBZE=0 (aligned +0, unaligned +0x23, +0x3F); zeroes all 64B,
       preserves adjacent +/-64B lines, immediate younger load sees 0 (no stale SLF bypass)
     - S-mode cbo.zero gating on menvcfg.CBZE (0->cause=2, 1->success)
     - U-mode cbo.zero gating on menvcfg.CBZE && senvcfg.CBZE (all 4 combinations)
     - MMIO unaligned address (0x10000023) -> Store/AMO Access Fault (cause=7, mtval=0x10000023)
  3. zicboz_02_pmp_partial_and_sv39_faults:
     - Partial-64B PMP overlap: 4B NA4 R-only at line+0x3C, cbo.zero(line+0x05) in S-mode ->
       Store/AMO Access Fault (cause=7, mtval=line+0x05 raw unaligned rs1), line untouched
     - MPRV=1, MPP=S partial-64B PMP denial -> cause=7, mtval=line+0x09
     - Locked L=1 4B NA4 R-only at line+0x00 in M-mode, cbo.zero(line+0x3B) -> cause=7, mtval=line+0x3B
     - Sv39 Store Page Fault (cause=15, tval=raw unaligned rs1): W=0, D=0, U=1 with SUM=0;
       writable W=1,D=1 page succeeds at unaligned VA+0x2B; Sv39 PA hitting partial-64B PMP -> cause=7

Writes report strictly to build/s3b_m2b/sstc_zicboz_cosim.json.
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

BUILD_DIR = ROOT / "build/s3b_m2b/sstc_zicboz_cosim"
REPORT_PATH = ROOT / "build/s3b_m2b/sstc_zicboz_cosim.json"
M2B_SAIL_CFG = ROOT / "tools/sail/fursoy_s3b_m2b_sail_config.json"


WORKLOADS: dict[str, str] = {
    "sstc_01_csr_gating_and_irq": s1.COMMON_HTIF_MACROS + r"""
.option push
.option norvc
.section .text.init
.globl _start
_start:
    la   t0, m_trap_handler
    csrw mtvec, t0
    csrw medeleg, zero
    li   t0, 0x222
    csrw mideleg, t0        # expose STIP/SSIP/SEIP via sip (avoids Sail CLINT mtimecmp=0 MTIP bit 7)
    li   s10, 0             # M-mode trap counter
    li   s11, 0             # S-mode timer IRQ counter

    # Allow all memory in PMP entry 0 (NAPOT RWX) for S/U tests
    li   t0, -1
    csrw pmpaddr0, t0
    li   t0, 0x1f
    csrw pmpcfg0, t0

    # 1. menvcfg (0x30a) and senvcfg (0x10a) WARL masks
    li   t0, -1
    csrw 0x30a, t0
    csrr s0, 0x30a          # expect 0x8000_0000_0000_0081
    csrw 0x10a, t0
    csrr s1, 0x10a          # expect 0x0000_0000_0000_0081
    csrw 0x30a, zero
    csrw 0x10a, zero

    # 2. M-mode stimecmp (0x14d) RW (write before read; Sail resets stimecmp=0, RTL resets -1)
    li   t0, 0x123456789abcdef0
    csrw 0x14d, t0
    csrr s2, 0x14d
    li   t0, -1
    csrw 0x14d, t0
    csrr s3, 0x14d

    # 3. mip.STIP behavior: STCE=0 (SW RW) vs STCE=1 (HW RO) + STCE 1->0 transition
    #    (read via sip which aliases mip[9,5,1] & mideleg=0x222, isolating STIP from Sail's MTIP)
    csrw 0x30a, zero        # STCE = 0
    li   t0, 0x20
    csrs mip, t0            # SW set STIP
    csrr a0, sip            # expect 0x20
    csrc mip, t0            # SW clear STIP
    csrr a1, sip            # expect 0x00

    # Enable STCE=1 with stimecmp=-1 -> STIP=0, SW set ignored
    li   t1, 1
    slli t1, t1, 63
    csrw 0x30a, t1          # menvcfg.STCE = 1
    csrs mip, t0            # MUST be ignored while STCE=1
    csrr a2, sip            # STIP must be 0

    # Write stimecmp=0 (mtime >= 0) -> STIP becomes 1, SW clear ignored
    csrw 0x14d, zero
    csrr a3, sip            # STIP must be 1 (0x20)
    csrc mip, t0            # MUST be ignored while STCE=1
    csrr a4, sip            # STIP must stay 1 (0x20)

    # Transition STCE 1->0 while STIP=1 -> retains 1, then SW clear succeeds
    csrw 0x30a, zero
    csrr a5, sip            # STIP still 1 (matches Sail v0.16)
    csrc mip, t0            # SW clear now succeeds
    csrr a6, sip            # STIP = 0
    li   t0, -1
    csrw 0x14d, t0          # disarm stimecmp

    # 4a. S-mode stimecmp with STCE=0, mcounteren.TM=1 -> MUST trap cause=2
    li   t0, 2
    csrw mcounteren, t0
    csrw 0x30a, zero
    la   t0, s_case_4a
    csrw mepc, t0
    li   t1, (1 << 11)      # MPP=S
    csrw mstatus, t1
    mret
s_case_4a:
    csrr t2, 0x14d          # illegal (STCE=0) -> cause=2
    csrw 0x14d, zero        # illegal (STCE=0) -> cause=2
    ecall                   # return to M-mode (cause=9)

after_4a:
    # 4b. S-mode stimecmp with STCE=1, mcounteren.TM=0 -> MUST trap cause=2
    csrw mcounteren, zero
    li   t1, 1
    slli t1, t1, 63
    csrw 0x30a, t1          # STCE=1
    la   t0, s_case_4b
    csrw mepc, t0
    li   t1, (1 << 11)
    csrw mstatus, t1
    mret
s_case_4b:
    csrr t2, 0x14d          # illegal (TM=0) -> cause=2
    csrw 0x14d, zero        # illegal (TM=0) -> cause=2
    ecall

after_4b:
    # 4c. S-mode stimecmp with STCE=1, mcounteren.TM=1 -> SUCCEEDS!
    li   t0, 2
    csrw mcounteren, t0
    la   t0, s_case_4c
    csrw mepc, t0
    li   t1, (1 << 11)
    csrw mstatus, t1
    mret
s_case_4c:
    li   t3, 0x0fedcba987654321
    csrw 0x14d, t3
    csrr s4, 0x14d
    li   t3, -1
    csrw 0x14d, t3
    ecall

after_4c:
    # 5. U-mode stimecmp with STCE=1, mcounteren.TM=1, scounteren.TM=1 -> ALWAYS traps cause=2!
    li   t0, 2
    csrw scounteren, t0
    la   t0, u_case_5
    csrw mepc, t0
    csrw mstatus, zero      # MPP=U
    mret
u_case_5:
    csrr t2, 0x14d          # illegal in U-mode -> cause=2
    csrw 0x14d, zero        # illegal in U-mode -> cause=2
    ecall                   # return to M-mode (cause=8)

after_5:
    # 6. Delegated S-mode Sstc Timer Interrupt (scause = 0x8000_0000_0000_0005)
    li   t0, 0x222
    csrw mideleg, t0        # delegate SSIP/STIP/SEIP to S-mode
    la   t0, s_irq_handler
    csrw stvec, t0
    li   t0, 0x20
    csrw sie, t0            # enable STIE in S-mode
    li   t0, -1
    csrw 0x14d, t0          # disarmed before entering S-mode
    la   t0, s_irq_body
    csrw mepc, t0
    li   t1, (1 << 11) | (1 << 5)   # MPP=S, MPIE=0, SPIE=1 (we enable SIE explicitly in S-mode)
    csrw mstatus, t1
    mret

s_irq_body:
    csrsi sstatus, 2        # sstatus.SIE = 1
    csrw 0x14d, zero        # stimecmp = 0 -> mtime >= 0 -> fires STIP immediately!
    nop
    nop
    nop
    nop
    csrci sstatus, 2
    csrr s5, sip            # expect bit 5 cleared (0) after handler wrote stimecmp=-1
    ecall

after_6:
    # Check expected counts:
    # s10: 6 illegal-inst traps (2+2+2) + 5 ecalls = 11 M-mode traps; s11 = 1 S-mode timer IRQ
    li   t0, 1
    bne  s11, t0, fail
    li   t0, 11
    bne  s10, t0, fail
    HTIF_EXIT 0

fail:
    HTIF_EXIT 1

.align 4
s_irq_handler:
    csrr t0, scause
    csrr s9, sepc           # expose exact interrupted PC to Sail lockstep!
    li   t1, 1
    slli t1, t1, 63
    ori  t1, t1, 5          # 0x8000_0000_0000_0005 (Supervisor Timer Interrupt)
    bne  t0, t1, fail
    li   t2, -1
    csrw 0x14d, t2          # clear STIP by setting stimecmp = MAX_UINT64
    addi s11, s11, 1
    sret

.align 4
m_trap_handler:
    addi s10, s10, 1
    csrr t0, mcause
    csrr t1, mepc
    li   t2, 2              # illegal instruction -> skip +4
    beq  t0, t2, m_skip4
    # ecall from S (9) or U (8) -> advance to next stage based on trap count
    li   t2, 3
    beq  s10, t2, jmp_4a
    li   t2, 6
    beq  s10, t2, jmp_4b
    li   t2, 7
    beq  s10, t2, jmp_4c
    li   t2, 10
    beq  s10, t2, jmp_5
    li   t2, 11
    beq  s10, t2, jmp_6
    j    fail
jmp_4a:
    la   t1, after_4a
    j    m_ret_m
jmp_4b:
    la   t1, after_4b
    j    m_ret_m
jmp_4c:
    la   t1, after_4c
    j    m_ret_m
jmp_5:
    la   t1, after_5
    j    m_ret_m
jmp_6:
    la   t1, after_6
m_ret_m:
    csrw mepc, t1
    li   t2, (3 << 11)      # MPP=M
    csrw mstatus, t2
    mret
m_skip4:
    addi t1, t1, 4
    csrw mepc, t1
    mret
.option pop
""",

    "zicboz_01_priv_gating_and_zeroing": s1.COMMON_HTIF_MACROS + r"""
.option push
.option norvc
.section .text.init
.globl _start
_start:
    la   t0, m_trap_handler
    csrw mtvec, t0
    csrw medeleg, zero
    li   s10, 0             # trap counter

    # Allow all memory in PMP entry 0 (NAPOT RWX)
    li   t0, -1
    csrw pmpaddr0, t0
    li   t0, 0x1f
    csrw pmpcfg0, t0

    # Fill 3 contiguous 64B lines [adj0, target, adj1] with distinct non-zero patterns
    la   s0, line_adj0
    la   s1, line_target
    la   s2, line_adj1
    li   t0, 0x1111222233334444
    li   t1, 0xaaaa5555bbbb6666
    li   t2, 0x9999888877776666
    li   t3, 0
    li   t4, 64
fill_loop:
    add  t5, s0, t3
    sd   t0, 0(t5)
    add  t5, s1, t3
    sd   t1, 0(t5)
    add  t5, s2, t3
    sd   t2, 0(t5)
    addi t3, t3, 8
    blt  t3, t4, fill_loop

    # 1. Unimplemented Zicbom opcodes MUST trap cause=2 (Illegal Instruction)
    mv   a0, s1
    .word 0x0005200f        # cbo.inval (a0) -> cause=2
    .word 0x0015200f        # cbo.clean (a0) -> cause=2
    .word 0x0025200f        # cbo.flush (a0) -> cause=2

    # 2. M-mode cbo.zero with menvcfg.CBZE=0, senvcfg.CBZE=0 -> MUST SUCCEED!
    #    Use unaligned offset +0x23 and immediately read back all 8 DWs (checks SQ blocking)
    csrw 0x30a, zero
    csrw 0x10a, zero
    addi a0, s1, 0x23
    .word 0x0045200f        # cbo.zero (a0)
    ld   t0, 0(s1)
    ld   t1, 8(s1)
    ld   t2, 16(s1)
    ld   t3, 24(s1)
    ld   t4, 32(s1)
    ld   t5, 40(s1)
    ld   t6, 48(s1)
    ld   a1, 56(s1)
    or   a2, t0, t1
    or   a2, a2, t2
    or   a2, a2, t3
    or   a2, a2, t4
    or   a2, a2, t5
    or   a2, a2, t6
    or   a2, a2, a1
    bnez a2, fail
    # Adjacent lines MUST be completely untouched
    ld   a3, 0(s0)
    ld   a4, 56(s0)
    ld   a5, 0(s2)
    ld   a6, 56(s2)

    # Refill line_target with non-zero pattern for S-mode tests
    li   t1, 0xdeadbeefcafebabe
    sd   t1, 0(s1)
    sd   t1, 56(s1)

    # 3a. S-mode cbo.zero with menvcfg.CBZE=0, senvcfg.CBZE=1 -> traps cause=2!
    csrw 0x30a, zero
    li   t0, 0x80
    csrw 0x10a, t0          # senvcfg.CBZE = 1
    la   t0, s_cbze_off
    csrw mepc, t0
    li   t1, (1 << 11)      # MPP=S
    csrw mstatus, t1
    mret
s_cbze_off:
    addi a0, s1, 0x3f
    .word 0x0045200f        # cbo.zero (a0) -> cause=2 (menvcfg.CBZE==0)
    ld   s3, 0(s1)          # MUST still be 0xdeadbeefcafebabe!
    ecall

after_3a:
    # 3b. S-mode cbo.zero with menvcfg.CBZE=1, senvcfg.CBZE=0 -> SUCCEEDS!
    li   t0, 0x80
    csrw 0x30a, t0          # menvcfg.CBZE = 1
    csrw 0x10a, zero        # senvcfg.CBZE = 0
    la   t0, s_cbze_on
    csrw mepc, t0
    li   t1, (1 << 11)
    csrw mstatus, t1
    mret
s_cbze_on:
    addi a0, s1, 0x3f
    .word 0x0045200f        # cbo.zero (a0) -> succeeds!
    ld   s4, 0(s1)          # 0
    ld   s5, 56(s1)         # 0
    ecall

after_3b:
    # Refill line_target for U-mode tests
    li   t1, 0x1234567887654321
    sd   t1, 0(s1)
    sd   t1, 24(s1)
    sd   t1, 56(s1)

    # 4a. U-mode with menvcfg.CBZE=1, senvcfg.CBZE=0 -> traps cause=2!
    li   t0, 0x80
    csrw 0x30a, t0
    csrw 0x10a, zero
    la   t0, u_cbze_deny1
    csrw mepc, t0
    csrw mstatus, zero      # MPP=U
    mret
u_cbze_deny1:
    mv   a0, s1
    .word 0x0045200f        # cause=2
    ld   s6, 24(s1)         # still 0x1234567887654321
    ecall

after_4a:
    # 4b. U-mode with menvcfg.CBZE=0, senvcfg.CBZE=1 -> traps cause=2!
    csrw 0x30a, zero
    li   t0, 0x80
    csrw 0x10a, t0
    la   t0, u_cbze_deny2
    csrw mepc, t0
    csrw mstatus, zero
    mret
u_cbze_deny2:
    addi a0, s1, 0x17
    .word 0x0045200f        # cause=2
    ld   s7, 24(s1)         # still 0x1234567887654321
    ecall

after_4b:
    # 4c. U-mode with menvcfg.CBZE=1, senvcfg.CBZE=1 -> SUCCEEDS!
    li   t0, 0x80
    csrw 0x30a, t0
    csrw 0x10a, t0
    la   t0, u_cbze_allow
    csrw mepc, t0
    csrw mstatus, zero
    mret
u_cbze_allow:
    addi a0, s1, 0x11
    .word 0x0045200f        # succeeds!
    ld   s8, 0(s1)          # 0
    ld   s9, 24(s1)         # 0
    ld   t0, 56(s1)         # 0
    or   t1, s8, s9
    or   t1, t1, t0
    bnez t1, fail
    ecall

after_4c:
    # 5. M-mode cbo.zero on unaligned MMIO address 0x10000023 -> Store/AMO Access Fault (cause=7, mtval=0x10000023)
    li   a0, 0x10000023
    .word 0x0045200f        # cause=7, mtval=0x10000023

    # Expected traps: 3 (Zicbom) + 1 (3a ill) + 1 (3a ecall) + 1 (3b ecall)
    #                 + 1 (4a ill) + 1 (4a ecall) + 1 (4b ill) + 1 (4b ecall)
    #                 + 1 (4c ecall) + 1 (MMIO cause=7) = 12
    li   t0, 12
    bne  s10, t0, fail
    HTIF_EXIT 0

fail:
    HTIF_EXIT 1

.align 4
m_trap_handler:
    addi s10, s10, 1
    csrr t0, mcause
    csrr t1, mepc
    csrr a7, mtval          # expose mtval in GPR so Sail lockstep checks exact raw rs1!
    li   t2, 2
    beq  t0, t2, m_skip4
    li   t2, 7
    beq  t0, t2, m_skip4
    # ecalls
    li   t2, 5
    beq  s10, t2, j_3a
    li   t2, 6
    beq  s10, t2, j_3b
    li   t2, 8
    beq  s10, t2, j_4a
    li   t2, 10
    beq  s10, t2, j_4b
    li   t2, 11
    beq  s10, t2, j_4c
    j    fail
j_3a: la t1, after_3a; j m_ret_m
j_3b: la t1, after_3b; j m_ret_m
j_4a: la t1, after_4a; j m_ret_m
j_4b: la t1, after_4b; j m_ret_m
j_4c: la t1, after_4c
m_ret_m:
    csrw mepc, t1
    li   t2, (3 << 11)
    csrw mstatus, t2
    mret
m_skip4:
    addi t1, t1, 4
    csrw mepc, t1
    mret

.section .data
.align 6
line_adj0:
    .fill 8, 8, 0
.align 6
line_target:
    .fill 8, 8, 0
.align 6
line_adj1:
    .fill 8, 8, 0
.option pop
""",

    "zicboz_02_pmp_partial_and_sv39_faults": s1.COMMON_HTIF_MACROS + r"""
.option push
.option norvc
.section .text.init
.globl _start
_start:
    la   t0, m_trap_handler
    csrw mtvec, t0
    csrw medeleg, zero
    li   s10, 0             # trap counter

    # Enable menvcfg.CBZE=1, senvcfg.CBZE=1
    li   t0, 0x80
    csrw 0x30a, t0
    csrw 0x10a, t0

    # Fill test lines with non-zero sentinels
    la   s0, pmp_part_line
    li   t0, 0x7777666655554444
    sd   t0, 0(s0)
    sd   t0, 56(s0)

    la   s1, sv39_page_rw
    li   t0, 0x3333222211110000
    sd   t0, 0(s1)
    sd   t0, 56(s1)

    la   s2, sv39_page_ro
    li   t0, 0xbbbbccccddddeeee
    sd   t0, 0(s2)

    la   s3, sv39_page_nodirty
    li   t0, 0x1234abcd5678ef01
    sd   t0, 0(s3)

    la   s4, sv39_page_user
    li   t0, 0x9876fedc5432ba10
    sd   t0, 0(s4)

    # 1. Partial-64B PMP overlap:
    #    Entry 0: 4B NA4 R-only (0x11) at pmp_part_line + 0x3C (last 4B of 64B line)
    #    Entry 1: NAPOT all-space RWX (0x1f)
    addi t0, s0, 0x3c
    srli t0, t0, 2
    csrw pmpaddr0, t0
    li   t0, -1
    csrw pmpaddr1, t0
    li   t0, 0x1f11
    csrw pmpcfg0, t0

    # 1a. S-mode cbo.zero(pmp_part_line + 0x05) -> overlaps NA4 R-only at +0x3C -> cause=7, mtval=pmp_part_line+0x05!
    la   t0, s_pmp_part
    csrw mepc, t0
    li   t1, (1 << 11)      # MPP=S
    csrw mstatus, t1
    mret
s_pmp_part:
    addi a0, s0, 0x05
    .word 0x0045200f        # cbo.zero (a0) -> Store Access Fault (cause=7), mtval=s0+5
    ld   s5, 0(s0)          # MUST stay 0x7777666655554444!
    ld   s6, 56(s0)         # MUST stay 0x7777666655554444!
    ecall

after_1a:
    # 1b. M-mode with MPRV=1, MPP=S -> cbo.zero(pmp_part_line + 0x09) -> cause=7, mtval=s0+9!
    li   t1, (1 << 17) | (1 << 11) # MPRV=1, MPP=S
    csrw mstatus, t1
    addi a0, s0, 0x09
    .word 0x0045200f        # cause=7, mtval=s0+9
    csrw mstatus, zero      # clear MPRV
    ld   t0, 0(s0)
    beqz t0, fail

    # 2. Build Sv39 1-level (1 GiB gigapage for 0x8000_0000 code) + 4 KiB leaf pages at VA 0x4000_0000+
    #    VPN[2]=2 (0x8000_0000): 1 GiB leaf RWXAD (ppn2=2 -> 0x8000_0000)
    #    VPN[2]=1 (0x4000_0000): pointer to pt_l1 -> pt_l0 -> 5x 4 KiB pages:
    #      VA 0x4000_0000 -> sv39_page_rw      (R=1,W=1,A=1,D=1)
    #      VA 0x4000_1000 -> sv39_page_ro      (R=1,W=0,A=1,D=1)
    #      VA 0x4000_2000 -> sv39_page_nodirty (R=1,W=1,A=1,D=0)
    #      VA 0x4000_3000 -> sv39_page_user    (R=1,W=1,U=1,A=1,D=1)
    #      VA 0x4000_4000 -> pmp_part_line page (R=1,W=1,A=1,D=1 -> PA hits partial-64B PMP!)
    la   t0, pt_l2
    li   t1, (0x80000000 >> 12) << 10
    ori  t1, t1, 0xcf       # V|R|W|X|A|D
    sd   t1, 16(t0)         # entry 2 -> 0x8000_0000

    la   t1, pt_l1
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01       # V (non-leaf)
    sd   t1, 8(t0)          # entry 1 -> 0x4000_0000

    la   t0, pt_l1
    la   t1, pt_l0
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01       # V (non-leaf)
    sd   t1, 0(t0)          # entry 0

    la   t0, pt_l0
    # [0] VA 0x4000_0000 -> sv39_page_rw (V|R|W|A|D = 0xc7)
    srli t1, s1, 12
    slli t1, t1, 10
    ori  t1, t1, 0xc7
    sd   t1, 0(t0)
    # [1] VA 0x4000_1000 -> sv39_page_ro (V|R|A|D = 0xc3)
    srli t1, s2, 12
    slli t1, t1, 10
    ori  t1, t1, 0xc3
    sd   t1, 8(t0)
    # [2] VA 0x4000_2000 -> sv39_page_nodirty (V|R|W|A = 0x47, D=0!)
    srli t1, s3, 12
    slli t1, t1, 10
    ori  t1, t1, 0x47
    sd   t1, 16(t0)
    # [3] VA 0x4000_3000 -> sv39_page_user (V|R|W|U|A|D = 0xd7)
    srli t1, s4, 12
    slli t1, t1, 10
    ori  t1, t1, 0xd7
    sd   t1, 24(t0)
    # [4] VA 0x4000_4000 -> pmp_part_page (V|R|W|A|D = 0xc7)
    srli t1, s0, 12
    slli t1, t1, 10
    ori  t1, t1, 0xc7
    sd   t1, 32(t0)

    # Enable Sv39 satp
    la   t0, pt_l2
    srli t0, t0, 12
    li   t1, 8
    slli t1, t1, 60
    or   t0, t0, t1
    csrw satp, t0
    sfence.vma zero, zero

    # Enter S-mode (SUM=0) and exercise all 5 Sv39 pages
    la   t0, s_sv39_tests
    csrw mepc, t0
    li   t1, (1 << 11)      # MPP=S, SUM=0
    csrw mstatus, t1
    mret

s_sv39_tests:
    # 2a. Writable page (VA 0x4000_002b) -> SUCCEEDS and zeroes all 64B!
    li   a0, 0x4000002b
    .word 0x0045200f
    li   a1, 0x40000000
    ld   t0, 0(a1)
    ld   t1, 56(a1)
    or   t2, t0, t1
    bnez t2, fail

    # 2b. Read-only page (VA 0x4000_1017) -> Store Page Fault (cause=15, mtval=0x4000_1017)
    li   a0, 0x40001017
    .word 0x0045200f

    # 2c. Dirty=0 page (VA 0x4000_2033) -> Store Page Fault (cause=15, mtval=0x4000_2033)
    li   a0, 0x40002033
    .word 0x0045200f

    # 2d. User page with SUM=0 (VA 0x4000_300f) -> Store Page Fault (cause=15, mtval=0x4000_300f)
    li   a0, 0x4000300f
    .word 0x0045200f

    # 2e. Writable Sv39 page whose PA hits partial-64B PMP NA4 at +0x3C -> Store Access Fault (cause=7, mtval=0x4000_401d)
    li   a0, 0x4000401d
    .word 0x0045200f

    ecall

after_2:
    csrw satp, zero
    sfence.vma zero, zero
    # Confirm faulting Sv39 pages were NOT zeroed
    ld   t0, 0(s2)
    beqz t0, fail
    ld   t0, 0(s3)
    beqz t0, fail
    ld   t0, 0(s4)
    beqz t0, fail
    ld   t0, 0(s0)
    beqz t0, fail

    # 3. Locked L=1 4B NA4 R-only at pmp_part_line + 0x00 -> M-mode cbo.zero(s0 + 0x3b) MUST fault cause=7!
    srli t0, s0, 2
    csrw pmpaddr0, t0
    li   t0, 0x1f91         # entry0 = L|NA4|R (0x91), entry1 = NAPOT RWX (0x1f)
    csrw pmpcfg0, t0
    addi a0, s0, 0x3b
    .word 0x0045200f        # cause=7, mtval=s0+0x3b
    ld   t0, 56(s0)
    beqz t0, fail

    # Expected traps: 1 (1a cause=7) + 1 (1a ecall) + 1 (1b MPRV cause=7)
    #                 + 3 (2b/2c/2d cause=15) + 1 (2e cause=7) + 1 (2 ecall) + 1 (3 L=1 cause=7) = 9
    li   t0, 9
    bne  s10, t0, fail
    HTIF_EXIT 0

fail:
    HTIF_EXIT 1

.align 4
m_trap_handler:
    addi s10, s10, 1
    csrr t0, mcause
    csrr t1, mepc
    csrr s7, mcause         # expose mcause & mtval in GPRs for strict Sail lockstep!
    csrr s8, mtval
    li   t2, 7
    beq  t0, t2, m_skip4
    li   t2, 15
    beq  t0, t2, m_skip4
    li   t2, 2
    beq  s10, t2, j_1a
    li   t2, 8
    beq  s10, t2, j_2
    j    fail
j_1a: la t1, after_1a; j m_ret_m
j_2:  la t1, after_2
m_ret_m:
    csrw mepc, t1
    li   t2, (3 << 11)
    csrw mstatus, t2
    mret
m_skip4:
    addi t1, t1, 4
    csrw mepc, t1
    mret

.section .data
.align 12
pt_l2:
    .fill 512, 8, 0
.align 12
pt_l1:
    .fill 512, 8, 0
.align 12
pt_l0:
    .fill 512, 8, 0
.align 12
pmp_part_line:
    .fill 512, 8, 0
.align 12
sv39_page_rw:
    .fill 512, 8, 0
.align 12
sv39_page_ro:
    .fill 512, 8, 0
.align 12
sv39_page_nodirty:
    .fill 512, 8, 0
.align 12
sv39_page_user:
    .fill 512, 8, 0
.option pop
""",
}


def parse_sail_trace_with_irq(log_text: str) -> tuple[list[dict], int]:
    """Parse Sail trace, keeping pre-interrupt CSR state on the retired instruction before an async IRQ."""
    steps: list[dict] = []
    cur: dict | None = None
    in_async_irq = False
    async_irqs = 0
    state = {
        "mstatus": 0x0000000A00001800,
        "frm": 0,
        "fflags": 0,
        "vl": 0,
        "vtype": 0x8000000000000000,
        "vstart": 0,
        "satp": 0,
        "mcause": 0,
        "mepc": 0,
        "mtval": 0,
        "scause": 0,
        "sepc": 0,
        "stval": 0,
    }
    for raw in log_text.splitlines():
        line = raw.strip()
        if not line:
            continue
        m = s1.SAIL_STEP_RE.match(line)
        if m:
            if cur is not None:
                steps.append(cur)
            in_async_irq = False
            cur = {
                "step": int(m.group(1)),
                "priv": s1.priv_str_to_int(m.group(2)),
                "pc": int(m.group(3), 16),
                "insn": int(m.group(4), 16),
                "disasm": m.group(5).strip(),
                "gpr_writes": [],
                "fpr_writes": [],
                "vrf_writes": [],
                "trapped": False,
                "exc_name": None,
                "exc_priv": None,
                "csr_state": dict(state),
            }
            continue
        if line.startswith("handling int#"):
            # Async interrupt occurs strictly AFTER cur retired; freeze cur's CSR state
            # and apply the interrupt's CSR updates (mstatus/scause/sepc) to the next step.
            in_async_irq = True
            async_irqs += 1
            continue
        if cur is None:
            continue
        if not in_async_irq:
            gm = s1.SAIL_GPR_RE.match(line)
            if gm:
                cur["gpr_writes"].append((int(gm.group(1)), int(gm.group(2), 16)))
                continue
            fm = s1.SAIL_FPR_RE.match(line)
            if fm:
                cur["fpr_writes"].append((int(fm.group(1)), int(fm.group(2), 16)))
                continue
            em = s1.SAIL_EXC_RE.match(line)
            if em:
                cur["trapped"] = True
                cur["exc_name"] = em.group(1)
                cur["exc_priv"] = s1.priv_str_to_int(em.group(2))
                continue
        cm = s1.SAIL_CSR_RE.match(line)
        if cm:
            cname = cm.group(1)
            cval = int(cm.group(3), 16)
            if cname in state:
                state[cname] = cval
                if not in_async_irq:
                    cur["csr_state"][cname] = cval
            elif cname == "sstatus":
                sstatus_mask = 0x8000_0000_000D_E762
                state["mstatus"] = (state["mstatus"] & ~sstatus_mask) | (cval & sstatus_mask)
                if not in_async_irq:
                    cur["csr_state"]["mstatus"] = state["mstatus"]
    if cur is not None:
        steps.append(cur)
    return steps, async_irqs


def run_suite_m2b(tb_exe: Path, ld_path: Path, name: str, src: str, march: str) -> dict:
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
        "--config", str(M2B_SAIL_CFG),
        "--trace-instr",
        "--trace-reg",
        "--trace-exception",
        "--trace-output", str(sail_log_path),
        str(elf_path),
    ]
    sres = subprocess.run(sail_cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
    if sres.returncode != 0:
        raise RuntimeError(f"Sail failed on {name}:\n{sres.stdout}\n{sres.stderr}")

    sail_steps, async_irqs = parse_sail_trace_with_irq(sail_log_path.read_text(encoding="utf-8", errors="replace"))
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
    cmp_res = rvc.compare_traces_strict(name, trimmed_sail, fur_events)
    cmp_res["async_irqs_checked"] = async_irqs
    return cmp_res


def main() -> int:
    t0 = time.time()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    rtl_sha = compute_rtl_sha256()

    chk = subprocess.run(
        [str(s1.SAIL_BIN), "--config", str(M2B_SAIL_CFG), "--validate-config"],
        capture_output=True, text=True,
    )
    if chk.returncode != 0:
        print(f"Sail S3B-M2b config validation failed:\n{chk.stdout}\n{chk.stderr}", file=sys.stderr)
        return 1

    ld_path = BUILD_DIR / "link.ld"
    ld_path.write_text(s1.LINKER_SCRIPT, encoding="utf-8")

    print("[S3B-M2b Sail Co-Sim] Ensuring Verilator lockstep testbench...", flush=True)
    tb_exe = f25._ensure_verilator_tb()

    results = []
    all_pass = True
    for name, src in WORKLOADS.items():
        print(f"\n[S3B-M2b Sail Co-Sim] Running '{name}'...", flush=True)
        cmp_res = run_suite_m2b(
            tb_exe, ld_path, name, src, "rv64imafdc_zba_zbb_zicsr_zifencei_zicboz"
        )
        results.append(cmp_res)
        status = "PASS" if cmp_res["matched"] else "FAIL"
        print(
            f"  [{status}] {name}: steps={cmp_res['sail_steps']} "
            f"gprs={cmp_res['gprs_checked']} traps={cmp_res['traps_checked']} "
            f"irqs={cmp_res.get('async_irqs_checked', 0)}",
            flush=True,
        )
        if not cmp_res["matched"]:
            all_pass = False
            for m in cmp_res["mismatches"][:10]:
                print(f"    MISMATCH: {m}", flush=True)

    report = {
        "schema_version": "fursoy.s3b_m2b.sstc_zicboz_cosim.v1",
        "milestone": "S3B-M2b",
        "status": "pass" if all_pass else "fail",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": rtl_sha,
        "sail_config": str(M2B_SAIL_CFG.relative_to(ROOT)),
        "passed": all_pass,
        "suites_passed": sum(1 for r in results if r["matched"]),
        "suites_total": len(results),
        "total_steps_verified": sum(r["sail_steps"] for r in results),
        "total_traps_verified": sum(r["traps_checked"] for r in results),
        "total_irqs_verified": sum(r.get("async_irqs_checked", 0) for r in results),
        "elapsed_s": round(time.time() - t0, 2),
        "suites": results,
    }
    REPORT_PATH.parent.mkdir(parents=True, exist_ok=True)
    REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(
        f"\n[S3B-M2b Sail Co-Sim] {report['suites_passed']}/{report['suites_total']} PASS "
        f"(steps={report['total_steps_verified']}, traps={report['total_traps_verified']}, "
        f"irqs={report['total_irqs_verified']}, {report['elapsed_s']}s)",
        flush=True,
    )
    print(f"[S3B-M2b Sail Co-Sim] Report written to {REPORT_PATH}", flush=True)
    return 0 if all_pass else 1


if __name__ == "__main__":
    raise SystemExit(main())
