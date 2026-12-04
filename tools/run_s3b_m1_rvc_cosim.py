#!/usr/bin/env python3
"""
Fursoy Slice-3B (S3B-M1) RV64C (C + Zcd) Differential Co-Simulation Runner.

Runs:
  1. All 8 canonical Slice-1 Sail co-sim suites (non-regression with RVC-enabled Sail config).
  2. 3 dedicated RV64C architectural & microarchitectural stress suites verified 1-to-1
     against sail-riscv v0.16 (tools/sail/fursoy_s3b_rvc_sail_config.json):
     - rvc_01_all_ops_and_hints: Every RV64DC instruction (C0/C1/C2 + Zcd) + legal HINTs.
     - rvc_02_parcel_alignment_and_crossline: Dense mixed 16b/32b streams, 4-RVC-per-8B blocks,
       intra-line 8B-straddling 32b ops, cross-64B-line 32b ALU/LD/ST/BR/JAL/JALR in hot loops
       exercising split_hold_q, f3_skip_hw0_q, f3_phantom_redirect, BPU slot_hw[1:0], RAS +2/+4.
     - rvc_03_crosspage_fault_and_traps: Sv39 cross-4KiB-page 32-bit split-fetch page fault
       (PC=0x...FFE valid, PC+2=0x...000 unmapped -> exact epc=PC, tval=PC+2, cause=12 in BOTH
       M-mode and delegated S-mode!), C.EBREAK at 2-byte PC, all illegal 16b encodings
       (mtval={48'd0, inst16}), C.FLD/FSD/FLDSP/FSDSP with FS=0 (mtval={48'd0, inst16}),
       mepc[1]/sepc[1] RW + MRET/SRET to 2-byte aligned PC, C.JALR link PC+2.

Writes report strictly to build/s3b_m1/sail_cosim_rvc.json (never dirties frozen results/).
"""

from __future__ import annotations

import json
import re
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
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s3b_m1/sail_cosim_rvc"
REPORT_PATH = ROOT / "build/s3b_m1/sail_cosim_rvc.json"
RVC_SAIL_CFG = ROOT / "tools/sail/fursoy_s3b_rvc_sail_config.json"
PMP_SAIL_CFG = ROOT / "tools/sail/fursoy_s3b_m2_sail_config.json"

SAIL_EXC_FETCH_RE = re.compile(r"^handling\s+exc#(\S+)\s+at\s+priv\s+(?:H?)([MSU])")


RVC_WORKLOADS: dict[str, str] = {
    "rvc_01_all_ops_and_hints": s1.COMMON_HTIF_MACROS + r"""
.option push
.option rvc
.section .text.init
.globl _start
_start:
    # Enable FS=01 (Initial) + MPP=3 (mstatus = 0x3800) so Zcd C.FLD/C.FSD/C.FLDSP/C.FSDSP execute
    li   t0, 0x00003800
    csrw mstatus, t0
    csrw fcsr, zero

    la   sp, rvc_stack_base
    la   s0, rvc_data_buf
    la   s1, rvc_fp_buf

    # ---- Quadrant C0 ----
    c.addi4spn a0, sp, 16
    c.addi4spn a1, sp, 1020
    li   a2, 0x1122334455667788
    li   a3, 0x99aabbccddeeff01
    c.sd a2, 0(s0)
    c.sw a3, 8(s0)
    c.ld a4, 0(s0)
    c.lw a5, 8(s0)
    c.fld fa0, 0(s1)
    c.fld fa1, 8(s1)
    c.fsd fa0, 16(s0)
    c.fsd fa1, 24(s0)
    c.fld fa2, 16(s0)
    c.fld fa3, 24(s0)

    # ---- Quadrant C1 ----
    c.nop
    c.li s0, 19
    c.li s1, -17
    c.addi s0, 13
    c.addi s0, -5
    c.addiw s1, 31
    c.addiw s1, -32
    c.addiw s1, 0           # sext.w
    c.lui a0, 1
    c.lui a1, 0x1f          # positive 6-bit imm
    c.lui a2, 0xfffff       # negative (-1 << 12)
    c.addi16sp sp, 16
    c.addi16sp sp, -32
    c.addi16sp sp, 16
    c.srli a0, 3
    c.srai a2, 4
    c.andi s0, 0x15
    c.andi s0, -3
    c.sub  s0, a0
    c.xor  s0, a1
    c.or   s0, a2
    c.and  s0, a3
    c.subw s1, a4
    c.addw s1, a5

    # Legal C1 HINTs (must NOT trap, must leave arch state clean)
    .hword 0x0005           # c.nop with nzimm=1 (C.ADDI x0, 1 HINT)
    .hword 0x0501           # C.ADDI x10, 0 HINT
    .hword 0x407d           # C.LI x0, -1 HINT
    .hword 0x6005           # C.LUI x0, 1 HINT
    .hword 0x8001           # C.SRLI x8, 0 HINT
    .hword 0x8401           # C.SRAI x8, 0 HINT

    # ---- Quadrant C2 ----
    c.slli s0, 5
    c.slli s1, 33
    c.sdsp s0, 0(sp)
    c.swsp s1, 8(sp)
    c.ldsp t2, 0(sp)
    c.lwsp t3, 8(sp)
    c.fsdsp fa0, 16(sp)
    c.fldsp f0, 16(sp)      # f0 is LEGAL for C.FLDSP!
    c.fldsp f31, 16(sp)
    c.fsdsp f0, 24(sp)
    c.ldsp t4, 24(sp)
    c.mv   t5, t2
    c.add  t5, t3

    # Legal C2 HINTs
    .hword 0x0002           # C.SLLI x0, 0 HINT
    .hword 0x0006           # C.SLLI x0, 1 HINT
    .hword 0x0502           # C.SLLI x10, 0 HINT
    .hword 0x802a           # C.MV x0, x10 HINT
    .hword 0x902a           # C.ADD x0, x10 HINT

    # ---- C.J, C.BEQZ, C.BNEZ, C.JALR (+2 link!), C.JR ----
    c.li a0, 0
    c.beqz a0, 1f
    c.li a1, 19             # skipped
1:  c.li a0, 5
    c.bnez a0, 2f
    c.li a1, 18             # skipped
2:  c.j 3f
    c.li a1, 17             # skipped
3:  la   t6, rvc_leaf_2b
    c.jalr t6               # ra = PC + 2 (2-byte aligned if PC[1]==0!)
    c.addi a0, 7
    HTIF_EXIT 0

.balign 4
    c.nop                   # force rvc_leaf_2b onto PC[1] == 1 (2-byte aligned!)
rvc_leaf_2b:
    c.addi a0, 11
    c.add  a0, ra           # verify exact PC + 2 link value!
    c.jr   ra

.section .data
.balign 64
rvc_data_buf:
    .zero 64
rvc_fp_buf:
    .quad 0x3ff8000000000000
    .quad 0xc029000000000000
.balign 64
    .zero 1024
rvc_stack_base:
    .zero 1024
.option pop
""",

    "rvc_02_parcel_alignment_and_crossline": s1.COMMON_HTIF_MACROS + r"""
.option push
.option rvc
.section .text.init
.globl _start
_start:
    la   sp, align_scratch
    c.li s0, 0
    c.li s1, 12

    # 1. Loop with 4 consecutive 16-bit RVC instructions inside a single 8B fetch block
.balign 64
loop_4rvc:
    c.addi s0, 1
    c.addi s0, 2
    c.addi s0, 3
    c.addi s1, -1
    c.bnez s1, loop_4rvc

    # 2. Intra-line 8B straddle (32-bit instruction at PC[2:0] == 6 inside same 64B line)
.balign 64
    c.li s1, 10
loop_8b_straddle:
    c.nop                   # +0 (2B)
    c.nop                   # +2 (2B)
    c.nop                   # +4 (2B)
    .option norvc
    addi s0, s0, 5          # +6 (4B -> straddles 8B boundary into +8..+9!)
    addi s1, s1, -1         # +10 (4B -> straddles into +12..+13)
    bne  s1, zero, loop_8b_straddle  # +14 (4B -> straddles into +16..+17!)
    .option rvc

    # 3. Cross-64B-line 32-bit ALU instruction (PC[5:0] == 0x3E -> split_hold_q!)
    c.li s1, 8
.balign 64
    .rept 31
    c.nop
    .endr
    # Exactly at offset 0x3E of 64B cache line!
loop_64b_alu:
    .option norvc
    addi s0, s0, 13         # 0x3E..0x41 (crosses 64B line!)
    .option rvc
    c.addi s1, -1
    c.bnez s1, loop_64b_alu

    # 4. Cross-64B-line 32-bit TAKEN BRANCH in hot loop (BPU trains on 0x3E -> tests split_hold_q + f3_phantom_redirect!)
    c.li s1, 12
    c.j  cross_br_entry
.balign 64
cross_br_entry:
    c.addi s0, 1            # 0x00
    c.addi s1, -1           # 0x02
    .rept 29
    c.nop                   # 0x04..0x3D
    .endr
    # Exactly at offset 0x3E!
    .option norvc
    bne s1, zero, cross_br_entry  # 0x3E..0x41 (cross-64B-line backward taken branch!)
    .option rvc

    # 5. Cross-64B-line 32-bit JAL (tests split_hold_q + early_jal_redirect!)
    c.li s1, 6
    c.j  cross_jal_top
.balign 64
cross_jal_top:
    c.addi s0, 3
    c.addi s1, -1
    c.beqz s1, cross_jal_done
    .rept 28
    c.nop
    .endr
    .option norvc
    jal  zero, cross_jal_top      # 0x3E..0x41 (cross-64B-line 32-bit JAL!)
    .option rvc
cross_jal_done:

    # 6. Cross-64B-line 32-bit JALR call + C.JR return (tests split_hold_q + JALR + RAS!)
    c.li s1, 6
    la   t0, rvc_callee_odd
    c.j  cross_jalr_top
.balign 64
cross_jalr_top:
    c.addi s1, -1
    c.beqz s1, cross_jalr_done
    .rept 29
    c.nop
    .endr
    .option norvc
    jalr ra, 0(t0)                # 0x3E..0x41 (cross-64B-line 32-bit JALR!)
    .option rvc
    c.addi s0, 2
    c.j  cross_jalr_top

.balign 4
    c.nop
rvc_callee_odd:                   # PC[1] == 1
    c.addi s0, 9
    c.jr   ra

cross_jalr_done:
    # 7. Rapid nested C.JALR / C.JR calls at all 4 halfword offsets hw=0,1,2,3 (RAS +2 verification!)
    c.li s1, 8
    la   t0, rvc_sub_a
    la   t1, rvc_sub_b
.balign 8
ras_loop:
    c.jalr t0               # hw=0 -> ra = +2
    c.jalr t0               # hw=1 -> ra = +4
    c.jalr t0               # hw=2 -> ra = +6
    c.jalr t1               # hw=3 -> ra = +8 (next 8B block!)
    c.addi s1, -1
    c.bnez s1, ras_loop

    HTIF_EXIT 0

.balign 4
rvc_sub_a:
    c.addi s0, 4
    c.jr   ra

.balign 4
    c.nop
rvc_sub_b:
    c.addi s0, 5
    c.jr   ra

.section .data
.balign 64
align_scratch:
    .zero 256
.option pop
""",

    "rvc_03_crosspage_fault_and_traps": s1.COMMON_HTIF_MACROS + r"""
.option push
.option rvc
.section .text.init
.globl _start
_start:
    # S3B-M2a (Invariant I5): permissive PMP entry 0 before entering S-mode
    li   t0, -1
    csrw pmpaddr0, t0
    li   t0, 0x1f
    csrw pmpcfg0, t0
    la   t0, m_trap_handler
    csrw mtvec, t0
    la   t0, s_trap_handler
    csrw stvec, t0
    li   s10, 0             # trap counter

    # 1. Verify mepc[1] & sepc[1] writable (IALIGN=16) and MRET/SRET to 2-byte aligned PC!
    la   t0, mret_target_odd
    csrw mepc, t0
    csrr s0, mepc           # must keep bit 1 = 1!
    li   t1, (3 << 11)      # MPP = M
    csrw mstatus, t1
    mret

.balign 4
    c.nop                   # force PC[1] == 1
mret_target_odd:
    c.li s1, 17
    c.addi s1, 5

    # 2. C.EBREAK at 2-byte aligned PC (cause=3, mepc=PC)
    .hword 0x9002           # c.ebreak
    c.addi s1, 1

    # 3. Illegal 16-bit RVC encodings (cause=2, mtval={48'd0, inst16})
    .hword 0x0000           # illegal all-zeros
    .hword 0x0004           # C.ADDI4SPN nzuimm=0
    .hword 0x8000           # C0 funct3=100 reserved
    .hword 0x2005           # C.ADDIW rd=0
    .hword 0x6101           # C.ADDI16SP nzimm=0
    .hword 0x6501           # C.LUI rd=10, nzimm=0
    .hword 0x9c41           # C1 ALU 110 reserved
    .hword 0x9c61           # C1 ALU 111 reserved
    .hword 0x4002           # C.LWSP rd=0
    .hword 0x6002           # C.LDSP rd=0
    .hword 0x8002           # C.JR rs1=0

    # 4. Zcd C.FLD / C.FSD / C.FLDSP / C.FSDSP with mstatus.FS == 0 -> illegal (cause=2, mtval=inst16!)
    li   t0, 0x00006000
    csrc mstatus, t0        # FS = 00 (Off)
    .hword 0x2000           # c.fld f8, 0(x8)
    .hword 0xa000           # c.fsd f8, 0(x8)
    .hword 0x2002           # c.fldsp f0, 0(sp)
    .hword 0xa002           # c.fsdsp f0, 0(sp)

    # 5. Sv39 Cross-4KiB-Page 32-Bit Split-Fetch Page Fault!
    #    Map:
    #      - 0x80000000..0x8000FFFF (code + data + page tables, 16x 4KiB leaf PTEs, R/W/X/A/D)
    #      - 0x80020000 (Page A, 4KiB leaf PTE, R/W/X/A/D)
    #      - 0x80021000 (Page B, UNMAPPED -> V=0!)
    #    Place C.NOP at 0x80020FFC and 32-bit ADDI (low16 at 0x80020FFE, high16 at 0x80021000).
    #    Test A: Delegated to M-mode (medeleg=0) -> mcause=12, mepc=0x80020FFE, mtval=0x80021000!
    #    Test B: Delegated to S-mode (medeleg=1<<12) -> scause=12, sepc=0x80020FFE, stval=0x80021000!

    # Populate Page A tail at 0x80020FFC..0x80020FFF
    li   t0, 0x80020FFC
    li   t1, 0x0001         # c.nop at 0x80020FFC
    sh   t1, 0(t0)
    li   t1, 0x0513         # low 16 bits of 32-bit `addi a0, a0, 1` (0x00150513) at 0x80020FFE!
    sh   t1, 2(t0)
    fence.i

    # Build 3-level Sv39 page tables at sv39_l2, sv39_l1, sv39_l0
    la   t0, sv39_l2
    la   t1, sv39_l1
    srli t2, t1, 12
    slli t2, t2, 10
    ori  t2, t2, 0x01       # V=1 non-leaf
    sd   t2, 16(t0)         # VPN[2] = 2 (0x8000_0000)

    la   t3, sv39_l0
    srli t2, t3, 12
    slli t2, t2, 10
    ori  t2, t2, 0x01       # V=1 non-leaf
    sd   t2, 0(t1)          # VPN[1] = 0 (0x8000_0000..0x801F_FFFF)

    # Map VPN[0] = 0..32 (0x8000_0000..0x8002_0000) as RWXAD leaf PTEs, leaving VPN[0]=33 (0x8002_1000) UNMAPPED (0)!
    li   t4, 0
    li   t5, 33
1:  li   t2, 0x80000
    add  t2, t2, t4
    slli t2, t2, 10
    ori  t2, t2, 0xDF       # D=1, A=1, G=0, U=0, X=1, W=1, R=1, V=1 (0xCF for S-mode: D=1,A=1,X=1,W=1,R=1,V=1 -> 0xCF)
    andi t2, t2, -17        # clear U=0 -> 0xCF
    slli t6, t4, 3
    add  t6, t3, t6
    sd   t2, 0(t6)
    addi t4, t4, 1
    blt  t4, t5, 1b

    # Enable Sv39 satp
    la   t0, sv39_l2
    srli t0, t0, 12
    li   t1, 8
    slli t1, t1, 60
    or   t0, t0, t1
    csrw satp, t0
    sfence.vma

    # Test A: M-mode trap on cross-page split fetch from S-mode (medeleg = 0)
    csrw medeleg, zero
    li   t0, 0x80020FFC
    csrw mepc, t0
    li   t1, (1 << 11)      # MPP = S
    csrw mstatus, t1
    mret                    # enters S-mode at 0x80020FFC -> executes c.nop -> faults on 0x80020FFE/0x80021000!

after_crosspage_m:
    # Verify sepc[1] writable + SRET to 2-byte aligned PC AND delegated S-mode cross-page split fault!
    li   t0, (1 << 12)      # delegate cause 12 (Instruction Page Fault) to S-mode
    csrw medeleg, t0
    la   t0, s_enter_crosspage
    csrw mepc, t0
    li   t1, (1 << 11)      # MPP = S
    csrw mstatus, t1
    mret

s_enter_crosspage:
    # Write 2-byte-aligned address into sepc and read it back
    la   t0, sret_target_odd
    csrw sepc, t0
    csrr s2, sepc           # must preserve bit 1 = 1!
    li   t1, (1 << 8)       # SPP = S
    csrs sstatus, t1
    sret

.balign 4
    c.nop
sret_target_odd:
    c.addi s1, 3
    # Jump to 0x80020FFC in S-mode -> delegated S-mode Instruction Page Fault (scause=12, sepc=0x80020FFE, stval=0x80021000)!
    li   t0, 0x80020FFC
    c.jr t0

after_crosspage_s:
    ecall                   # return to M-mode via m_trap_handler -> exit

.balign 4
s_trap_handler:
    csrr s4, scause
    csrr s5, sepc
    csrr s6, stval
    addi s10, s10, 1
    la   t0, after_crosspage_s
    csrw sepc, t0
    sret

.balign 4
m_trap_handler:
    csrr t0, mcause
    csrr t1, mepc
    csrr t2, mtval
    addi s10, s10, 1
    li   t3, 12
    beq  t0, t3, 2f         # cross-page fetch fault -> jump to after_crosspage_m
    li   t3, 9
    beq  t0, t3, 3f         # S-mode ecall -> finish cleanly!
    # Illegal (cause=2) or C.EBREAK (cause=3) on 16-bit RVC instruction -> advance mepc by +2!
    addi t1, t1, 2
    csrw mepc, t1
    mret
2:
    mv   s7, t0             # mcause = 12
    mv   s8, t1             # mepc   = 0x80020FFE
    mv   s9, t2             # mtval  = 0x80021000
    la   t4, after_crosspage_m
    csrw mepc, t4
    li   t5, (3 << 11)      # return to M-mode
    csrw mstatus, t5
    mret
3:
    csrw satp, zero
    sfence.vma
    HTIF_EXIT 0

.section .data
.balign 4096
sv39_l2:
    .zero 4096
sv39_l1:
    .zero 4096
sv39_l0:
    .zero 4096
.option pop
""",
    "rvc_04_dual_slot_phantom_bpu": s1.COMMON_HTIF_MACROS + r"""
.option push
.option norvc
.section .text.init
.globl _start
_start:
    csrw mstatus, zero
    li   sp, 0x80020000
    # S3B-M1 Fix 1 [P0-1]: Active dual-slot (slot0 phantom + slot1 real taken/NT/J/JR) BPU hazard test.
    # Train BOTH slot0 (hw=0 -> target_A) and slot1 (hw=2 -> target_B) strongly taken in the SAME 8B block,
    # then enter via a 32-bit straddling ADDI at (blk-2) so f3_skip_hw0_q skips hw=0 while F0/F1 BPU
    # still fires a phantom slot0 redirect to target_A!
    li   a5, 0
    li   a4, 0
    li   s0, 0
    li   s1, 0

    # --- Phase 1: Train slot0 (dual_blk1 hw=0 -> target_A1) strongly taken (6x) ---
    li   t6, 6
    la   t2, dual_blk1
1:
    jalr ra, t2, 0
    addi t6, t6, -1
    bnez t6, 1b

    # --- Phase 2: Train slot1 (dual_blk1+4 hw=2 -> target_B1) strongly taken (6x) ---
    li   t6, 6
    la   t3, dual_blk1_s1
2:
    jalr ra, t3, 0
    addi t6, t6, -1
    bnez t6, 2b

    # --- Phase 3A: Trigger [P0-1] Hazard (slot0 phantom target_A1 + slot1 REAL TAKEN target_B1) ---
    li   a5, 0
    li   s0, 0
    li   s1, 0
    la   t2, dual_blk1_straddle
    jalr ra, t2, 0          # MUST return from target_B1 with a5 == 0x11 (NEVER 0xBAD!)
    li   t5, 0x11
    bne  a5, t5, p01_fail

    # --- Phase 3B: Trigger [P0-1] Hazard (slot0 phantom target_A1 + slot1 REAL NOT-TAKEN fall-through) ---
    li   a4, 0
    li   a5, 0
    li   s0, 0
    li   s1, 1
    la   t2, dual_blk1_straddle
    jalr ra, t2, 0          # MUST fall through with a4 == 7, a5 == 0 (NEVER 0xBAD!)
    li   t5, 7
    bne  a4, t5, p01_fail
    bnez a5, p01_fail

    # --- Phase 4: Train slot0 (dual_blk2 hw=0 -> target_A2) + slot1 C.J (dual_blk2+4 -> target_C2) ---
    li   s0, 0
    li   t6, 6
    la   t2, dual_blk2
3:
    jalr ra, t2, 0
    addi t6, t6, -1
    bnez t6, 3b
    li   t6, 6
    la   t3, dual_blk2_s1
4:
    jalr ra, t3, 0
    addi t6, t6, -1
    bnez t6, 4b

    # Trigger [P0-1] Hazard with slot1 C.J
    li   a5, 0
    li   s0, 0
    la   t2, dual_blk2_straddle
    jalr ra, t2, 0          # MUST hit target_C2 (a5 == 0x22, NEVER 0xBAD!)
    li   t5, 0x22
    bne  a5, t5, p01_fail

    # --- Phase 5: Train slot0 (dual_blk3 hw=0 -> target_A3) + slot1 C.JR t4 (dual_blk3+4 -> target_D3) ---
    li   s0, 0
    la   t4, target_D3
    li   t6, 6
    la   t2, dual_blk3
5:
    jalr ra, t2, 0
    addi t6, t6, -1
    bnez t6, 5b
    li   t6, 6
    la   t3, dual_blk3_s1
6:
    jalr ra, t3, 0
    addi t6, t6, -1
    bnez t6, 6b

    # Trigger [P0-1] Hazard with slot1 C.JR
    li   a5, 0
    li   s0, 0
    la   t4, target_D3
    la   t2, dual_blk3_straddle
    jalr ra, t2, 0          # MUST hit target_D3 (a5 == 0x33, NEVER 0xBAD!)
    li   t5, 0x33
    bne  a5, t5, p01_fail

    HTIF_EXIT 0

p01_fail:
    HTIF_EXIT 1

.option rvc
# --- Block 1: slot0 = c.beqz s0, target_A1 (+16); slot1 = c.beqz s1, target_B1 (+24) ---
.balign 8
    .half 0x0001            # blk-8: c.nop
    .half 0x0001            # blk-6: c.nop
    .half 0x0001            # blk-4: c.nop
dual_blk1_straddle:
    .half 0x0293            # blk-2: low16 of 32-bit addi t0, sp, -896 (0xC801_0293)
dual_blk1:
    .half 0xC801            # blk+0 (hw0): c.beqz s0, +16 (target_A1 = dual_blk1+16)
    .half 0x0001            # blk+2 (hw1): c.nop
dual_blk1_s1:
    c.beqz s1, target_B1    # blk+4 (hw2): real branch to target_B1
    c.addi a4, 7            # blk+6 (hw3): fall-through marker
    c.jr   ra               # blk+8
    c.nop                   # blk+10
    c.nop                   # blk+12
    c.nop                   # blk+14
target_A1:                  # blk+16 (exact +16 from dual_blk1!)
    li     a5, 0xBAD        # 4B: poison marker if phantom taken
    c.jr   ra               # +20
    c.nop                   # +22
    c.nop                   # +24
    c.nop                   # +26
target_B1:                  # blk+28
    li     a5, 0x11
    c.jr   ra

# --- Block 2: slot0 = c.beqz s0, target_A2 (+16); slot1 = c.j target_C2 ---
.balign 8
    .half 0x0001
    .half 0x0001
    .half 0x0001
dual_blk2_straddle:
    .half 0x0293            # low16 of 0xC801_0293 (addi t0, sp, -896)
dual_blk2:
    .half 0xC801            # hw0: c.beqz s0, +16 (target_A2)
    .half 0x0001            # hw1: c.nop
dual_blk2_s1:
    c.j    target_C2        # hw2: real C.J to target_C2
    c.nop                   # hw3
    c.nop                   # +8
    c.nop                   # +10
    c.nop                   # +12
    c.nop                   # +14
target_A2:                  # +16
    li     a5, 0xBAD
    c.jr   ra
    c.nop
    c.nop
    c.nop
target_C2:
    li     a5, 0x22
    c.jr   ra

# --- Block 3: slot0 = c.beqz s0, target_A3 (+16); slot1 = c.jr t4 (target_D3) ---
.balign 8
    .half 0x0001
    .half 0x0001
    .half 0x0001
dual_blk3_straddle:
    .half 0x0293            # low16 of 0xC801_0293 (addi t0, sp, -896)
dual_blk3:
    .half 0xC801            # hw0: c.beqz s0, +16 (target_A3)
    .half 0x0001            # hw1: c.nop
dual_blk3_s1:
    c.jr   t4               # hw2: real C.JR to target_D3
    c.nop                   # hw3
    c.nop                   # +8
    c.nop                   # +10
    c.nop                   # +12
    c.nop                   # +14
target_A3:                  # +16
    li     a5, 0xBAD
    c.jr   ra
    c.nop
    c.nop
    c.nop
target_D3:
    li     a5, 0x33
    c.jr   ra
.option pop
""",
}


def parse_sail_trace_rvc(log_text: str) -> list[dict]:
    """Parse Sail trace, including fetch-fault traps that precede a step line."""
    steps: list[dict] = []
    cur: dict | None = None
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
    in_fetch_exc = False
    for raw in log_text.splitlines():
        line = raw.strip()
        if not line:
            continue
        m = s1.SAIL_STEP_RE.match(line)
        if m:
            if cur is not None:
                steps.append(cur)
            in_fetch_exc = False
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

        em = SAIL_EXC_FETCH_RE.match(line)
        if em:
            # Fetch exceptions (0x1 / 0xc / 0x0) emit handling exc# BEFORE/WITHOUT a [step] line
            exc_name = em.group(1)
            exc_priv = s1.priv_str_to_int(em.group(2))
            if cur is not None and not cur["trapped"] and exc_name not in (
                "fetch-page-fault", "fetch-access-fault", "fetch-misaligned", "0xc", "0x1", "0x0"
            ):
                cur["trapped"] = True
                cur["exc_name"] = exc_name
                cur["exc_priv"] = exc_priv
            else:
                if cur is not None:
                    steps.append(cur)
                in_fetch_exc = True
                cur = {
                    "step": -1,
                    "priv": exc_priv,
                    "pc": None,  # populated from mepc/sepc CSR update below
                    "insn": 0,
                    "disasm": f"fetch_exc({exc_name})",
                    "gpr_writes": [],
                    "fpr_writes": [],
                    "vrf_writes": [],
                    "trapped": True,
                    "exc_name": exc_name,
                    "exc_priv": exc_priv,
                    "csr_state": dict(state),
                }
            continue

        if cur is None:
            cm = s1.SAIL_CSR_RE.match(line)
            if cm:
                name = cm.group(1)
                val = int(cm.group(3), 16)
                if name in state:
                    state[name] = val
                elif name == "fcsr":
                    state["fflags"] = val & 0x1F
                    state["frm"] = (val >> 5) & 0x7
            continue

        if (gm := s1.SAIL_GPR_RE.match(line)):
            cur["gpr_writes"].append((int(gm.group(1)), int(gm.group(2), 16)))
        elif (fm := s1.SAIL_FPR_RE.match(line)):
            cur["fpr_writes"].append((int(fm.group(1)), int(fm.group(2), 16)))
        elif (vm := s1.SAIL_VRF_RE.match(line)):
            cur["vrf_writes"].append((int(vm.group(1)), vm.group(2).lower().zfill(64)))
        elif (cm := s1.SAIL_CSR_RE.match(line)):
            name = cm.group(1)
            val = int(cm.group(3), 16)
            if name in state:
                state[name] = val
            elif name == "sstatus":
                sstatus_mask = 0x00000000000C6122
                state["mstatus"] = (state["mstatus"] & ~sstatus_mask) | (val & sstatus_mask)
            elif name == "fcsr":
                state["fflags"] = val & 0x1F
                state["frm"] = (val >> 5) & 0x7
            cur["csr_state"] = dict(state)
            if in_fetch_exc and cur["pc"] is None and name in ("mepc", "sepc"):
                cur["pc"] = val

    if cur is not None:
        steps.append(cur)
    return steps


def compare_traces_strict(name: str, sail_steps: list[dict], fursoy_events: list[dict]) -> dict:
    """Compare traces 1-to-1, additionally enforcing exact mtval/stval on causes 1 & 12."""
    res = s1.compare_traces(name, sail_steps, fursoy_events)
    if not res["matched"]:
        return res

    # Additional strict check on causes 1 & 12 (fetch access/page fault tval = PC+2 on cross-page!)
    extra_mismatches: list[str] = []
    fetch_faults_checked = 0
    for idx, s in enumerate(sail_steps):
        if not s["trapped"]:
            continue
        f = fursoy_events[idx]
        exp_priv = s["exc_priv"]
        if exp_priv == 1:
            scause = int(f["scause"], 16)
            if scause in (1, 12):
                fetch_faults_checked += 1
                if int(f["stval"], 16) != s["csr_state"]["stval"]:
                    extra_mismatches.append(
                        f"step {idx} S-mode fetch fault stval mismatch (cause={scause}): "
                        f"sail=0x{s['csr_state']['stval']:x} vs fursoy=0x{int(f['stval'], 16):x}"
                    )
                    break
        else:
            mcause = int(f["mcause"], 16)
            if mcause in (1, 12):
                fetch_faults_checked += 1
                if int(f["mtval"], 16) != s["csr_state"]["mtval"]:
                    extra_mismatches.append(
                        f"step {idx} M-mode fetch fault mtval mismatch (cause={mcause}): "
                        f"sail=0x{s['csr_state']['mtval']:x} vs fursoy=0x{int(f['mtval'], 16):x}"
                    )
                    break

    res["fetch_faults_checked"] = fetch_faults_checked
    if extra_mismatches:
        res["matched"] = False
        res["mismatches"].extend(extra_mismatches)
    return res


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
        "-T",
        str(ld_path),
        str(asm_path),
        "-o",
        str(elf_path),
    ]
    res = subprocess.run(gcc_cmd, cwd=ROOT, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"GCC failed on {name}:\n{res.stdout}\n{res.stderr}")

    htif_pc = s1.get_symbol_address(elf_path, "_htif_halt")
    segs = s1.parse_elf_segments(elf_path, BUILD_DIR, name)

    sail_cfg = RVC_SAIL_CFG if "rvv" in name else PMP_SAIL_CFG
    sail_log_path = BUILD_DIR / f"{name}.sail.log"
    sail_cmd = [
        str(s1.SAIL_BIN),
        "--config",
        str(sail_cfg),
        "--trace-instr",
        "--trace-reg",
        "--trace-exception",
        "--trace-output",
        str(sail_log_path),
        str(elf_path),
    ]
    sres = subprocess.run(sail_cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
    if sres.returncode != 0:
        raise RuntimeError(f"Sail failed on {name}:\n{sres.stdout}\n{sres.stderr}")

    sail_steps = parse_sail_trace_rvc(sail_log_path.read_text(encoding="utf-8", errors="replace"))
    trimmed_sail: list[dict] = []
    for st in sail_steps:
        if st["pc"] == htif_pc:
            break
        trimmed_sail.append(st)

    fur_trace_path = BUILD_DIR / f"{name}.fursoy.jsonl"
    tb_cmd = [
        str(tb_exe),
        "--trace-out",
        str(fur_trace_path),
        "--htif-pc",
        f"{htif_pc:x}",
        "--max-cycles",
        "400000",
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
    return compare_traces_strict(name, trimmed_sail, fur_events)


def main() -> int:
    t0 = time.time()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    ld_path = BUILD_DIR / "link.ld"
    ld_path.write_text(s1.LINKER_SCRIPT, encoding="utf-8")

    tb_exe = f25._ensure_verilator_tb()
    results = []
    all_passed = True

    # 1. Run 3 dedicated RVC suites first
    for name, src in RVC_WORKLOADS.items():
        print(f"\n[S3B-M1 RVC-COSIM] Running '{name}'...")
        cmp_res = run_suite(tb_exe, ld_path, name, src, "rv64imafdcv_zba_zbb_zicsr_zifencei")
        results.append(cmp_res)
        status = "PASS" if cmp_res["matched"] else "FAIL"
        print(
            f"  [{status}] {name}: steps={cmp_res['sail_steps']} "
            f"gprs={cmp_res['gprs_checked']} fprs={cmp_res['fprs_checked']} "
            f"traps={cmp_res['traps_checked']} fetch_faults={cmp_res.get('fetch_faults_checked', 0)}"
        )
        if not cmp_res["matched"]:
            all_passed = False
            for m in cmp_res["mismatches"]:
                print(f"    MISMATCH: {m}")

    # 2. Run all 8 baseline Slice-1 Sail co-sim suites (non-regression with RVC Sail config)
    for name, src in s1.WORKLOADS.items():
        print(f"\n[S3B-M1 BASE-COSIM] Running '{name}'...")
        cmp_res = run_suite(tb_exe, ld_path, name, src, "rv64imafdv_zba_zbb_zicsr_zifencei")
        results.append(cmp_res)
        status = "PASS" if cmp_res["matched"] else "FAIL"
        print(
            f"  [{status}] {name}: steps={cmp_res['sail_steps']} "
            f"gprs={cmp_res['gprs_checked']} fprs={cmp_res['fprs_checked']} "
            f"vrfs={cmp_res['vrfs_checked']} traps={cmp_res['traps_checked']}"
        )
        if not cmp_res["matched"]:
            all_passed = False
            for m in cmp_res["mismatches"]:
                print(f"    MISMATCH: {m}")

    report = {
        "milestone": "S3B-M1",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "sail_config": str(RVC_SAIL_CFG.relative_to(ROOT)),
        "passed": all_passed,
        "suites_passed": sum(1 for r in results if r["matched"]),
        "suites_total": len(results),
        "total_steps_verified": sum(r["sail_steps"] for r in results),
        "total_traps_verified": sum(r["traps_checked"] for r in results),
        "elapsed_s": round(time.time() - t0, 2),
        "suites": results,
    }
    REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"\n[S3B-M1 RVC-COSIM] {report['suites_passed']}/{report['suites_total']} suites PASS "
          f"({report['total_steps_verified']} steps, {report['total_traps_verified']} traps) in {report['elapsed_s']}s")
    return 0 if all_passed else 1


if __name__ == "__main__":
    sys.exit(main())
