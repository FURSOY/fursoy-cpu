#!/usr/bin/env python3
"""
Fursoy Slice-4 M3 Sail-RISCV v0.16 Differential Co-Simulation Suite (8 Mandatory Extensions).

Verifies 1-to-1 instruction/register/CSR/trap lockstep against official sail_riscv_sim v0.16
(tools/sail/fursoy_s4_sail_config.json) across all 8 S4-M3 scalar RVA22/23 extensions:
  1. m3_01_zbs_zicond_hint : Zbs (8 ops, P0/P1 dual-issue), Zicond (czero.eqz/nez),
                             Zihintpause (pause), Zicbop (prefetch.i/r/w incl. unmapped/PMP-denied)
  2. m3_02_zcb             : All 12 RV64 Zcb instructions + reserved illegal-insn traps (mcause=2, 16b mtval)
  3. m3_03_svinval         : sinval.vma, sfence.w.inval, sfence.inval.ir (M/S/U, TVM=0/1, Sv39 PTE flush)
  4. m3_04_svpbmt          : menvcfg.PBMTE=0/1, leaf 00/01/10/11, non-leaf !=00, NC/IO DRAM ld/st/AMO/LR/SC/fetch
  5. m3_05_zicbom          : menvcfg/senvcfg CBCFE/CBIE WARL (10->00), M/S/U traps, CBIE=00/01/11,
                             Sv39 R-only/D=0/X-only+MXR/unmapped, 64B partial-overlap PMP, MMIO no-op, unaligned mtval

Writes report to build/s4_m3/isa_cosim_report.json.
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

import run_s1_sail_cosim as base  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s4_m3/isa_cosim"
REPORT_PATH = ROOT / "build/s4_m3/isa_cosim_report.json"
SAIL_CFG = ROOT / "tools/sail/fursoy_s4_sail_config.json"

M3_MARCH = "rv64imafdc_zicsr_zifencei_zihintpause_zicbom_zicbop_zicboz_zicond_zba_zbb_zbs_zcb"

M3_WORKLOADS: dict[str, str] = {
    "m3_01_zbs_zicond_hint": base.COMMON_HTIF_MACROS + r"""
.section .text.init
.option norvc
.globl _start
_start:
    # Setup M-mode trap handler (should NOT be invoked by Zihintpause/Zicbop!)
    la   t0, _trap_handler
    csrw mtvec, t0
    li   s11, 0               # trap counter

    # 1. Zbs: all 8 ops across edge bit indices (0, 1, 31, 32, 62, 63) + high rs2 bits
    li   a0, 0x0123456789abcdef
    li   a1, 0
    li   a2, 63
    li   a3, 0x123456780000001f   # low 6 bits = 31, upper bits nonzero
    li   a4, 0xdeadbeef00000020   # low 6 bits = 32

    bset  s0, a0, a1
    bset  s1, a0, a2
    bset  s2, a0, a3
    bset  s3, a0, a4
    bclr  s4, a0, a1
    bclr  s5, a0, a2
    bclr  s6, a0, a3
    bclr  s7, a0, a4
    binv  s8, a0, a1
    binv  s9, a0, a2
    binv  s10, a0, a3
    bext  t0, a0, a1
    bext  t1, a0, a2
    bext  t2, a0, a3
    bext  t3, a0, a4

    bseti t4, a0, 0
    bseti t5, a0, 63
    bseti t6, a0, 32
    bclri a5, a0, 0
    bclri a6, a0, 62
    bclri a7, a0, 31
    binvi t0, t4, 1
    binvi t1, t5, 62
    bexti t2, a0, 0
    bexti t3, a0, 3
    bexti t4, a0, 63
    bexti t5, t5, 63

    # Dual-issue Port-0/Port-1 symmetry stress (independent pairs)
    bset  t0, s0, a3
    bclr  t1, s1, a4
    binv  t2, s2, a2
    bext  t3, s3, a1
    czero.eqz t4, s4, zero
    czero.nez t5, s5, zero

    # 2. Zicond: czero.eqz & czero.nez edge cases
    li   a0, 0xfedcba9876543210
    li   a1, 0
    li   a2, 1
    li   a3, -1
    li   a4, 1
    slli a4, a4, 63

    czero.eqz s0, a0, a1      # -> 0
    czero.eqz s1, a0, a2      # -> a0
    czero.eqz s2, a0, a3      # -> a0
    czero.eqz s3, a0, a4      # -> a0
    czero.nez s4, a0, a1      # -> a0
    czero.nez s5, a0, a2      # -> 0
    czero.nez s6, a0, a3      # -> 0
    czero.nez s7, a0, a4      # -> 0
    # rd == rs1, rd == rs2, rd == x0
    mv   t0, a0
    czero.eqz t0, t0, a1
    mv   t1, a0
    czero.nez t1, t1, a1
    czero.eqz zero, a0, a2
    czero.nez zero, a0, a1

    # 3. Zihintpause (pause = 0x0100000F) in M-mode
    pause
    addi s0, s0, 7
    pause
    pause

    # 4. Zicbop: prefetch.i/r/w on valid DRAM, unaligned, and unmapped PA (0x4000_0000) -> 0 traps
    la   t0, scratch_buf
    prefetch.i 0(t0)
    prefetch.r 32(t0)
    prefetch.w -32(t0)
    li   t1, 0x40000003       # unmapped + unaligned
    prefetch.i 0(t1)
    prefetch.r 0(t1)
    prefetch.w 0(t1)

    # 4b. Issue #37 (mconfigptr 0xF15): M-mode read==0, M-mode write traps mcause=2
    li   s10, 0               # expected mcause=2 trap counter
    li   t2, 0x5A5A5A5A
    csrr s2, 0xf15            # mconfigptr M-mode read -> 0 (no trap)
    csrw 0xf15, t2            # mconfigptr M-mode write -> mcause=2 (trap #1)

    # 5. Drop to S-mode with PMP denying scratch_denied; verify pause + prefetch.* do NOT trap,
    #    and mconfigptr DO trap mcause=2 in S-mode & U-mode!
    la   t0, scratch_denied
    srli t0, t0, 2
    ori  t0, t0, 7            # NAPOT 64B region
    csrw pmpaddr0, t0
    li   t0, -1
    srli t0, t0, 10
    csrw pmpaddr1, t0         # NAPOT all memory
    # pmpcfg0: entry0 = NAPOT no-RWX (0x18), entry1 = NAPOT RWX (0x1F)
    li   t0, 0x1F18
    csrw pmpcfg0, t0

    li   t0, (1 << 11)        # MPP = S-mode
    csrw mstatus, t0
    la   t0, _smode_entry
    csrw mepc, t0
    mret

_smode_entry:
    pause
    la   t0, scratch_denied
    prefetch.i 0(t0)          # PMP-denied: MUST NOT trap!
    prefetch.r 0(t0)          # PMP-denied: MUST NOT trap!
    prefetch.w 0(t0)          # PMP-denied: MUST NOT trap!
    bseti s8, s8, 5
    czero.nez s9, s8, zero
    # S-mode read of M-only mconfigptr MUST trap mcause=2 (trap #2)
    csrr t3, 0xf15
    ecall                     # S-mode ecall (cause=9) -> transition to U-mode

_umode_entry:
    # U-mode read of M-only mconfigptr MUST trap mcause=2 (trap #3)
    csrr t3, 0xf15
    ecall                     # U-mode ecall (cause=8) -> finish

_trap_handler:
    csrr t0, mcause
    li   t1, 2                # Expected illegal instruction trap
    beq  t0, t1, _handle_illegal
    li   t1, 9                # Supervisor ecall -> drop to U-mode
    beq  t0, t1, _to_umode
    li   t1, 8                # User ecall -> finish in M-mode
    beq  t0, t1, _to_done
    j    _unexpected_trap

_handle_illegal:
    addi s10, s10, 1
    csrr t0, mepc
    addi t0, t0, 4
    csrw mepc, t0
    mret

_to_umode:
    li   t0, (3 << 11)        # clear MPP -> 00 (U-mode)
    csrc mstatus, t0
    la   t0, _umode_entry
    csrw mepc, t0
    mret

_to_done:
    li   t0, (3 << 11)        # return to M-mode
    csrs mstatus, t0
    la   t0, _done_ok
    csrw mepc, t0
    mret

_unexpected_trap:
    addi s11, s11, 1
    HTIF_EXIT 1

_done_ok:
    bnez s2, _unexpected_trap
    li   t0, 3
    bne  s10, t0, _unexpected_trap
    bnez s11, _unexpected_trap
    HTIF_EXIT 0

.section .data
.balign 64
scratch_buf:
    .quad 0x1122334455667788, 0x99aabbccddeeff00
.balign 64
scratch_denied:
    .quad 0xdeadbeefcafebabe, 0
""",

    "m3_02_zcb": base.COMMON_HTIF_MACROS + r"""
.section .text.init
.globl _start
_start:
    .option norvc
    la   t0, _zcb_trap_handler
    csrw mtvec, t0
    li   s11, 0               # illegal trap counter

    # Initialize data buffer with signed/unsigned edge bytes & halfwords
    la   s0, zcb_buf
    li   t0, 0x807f01ff0081fe5a
    sd   t0, 0(s0)
    li   t1, 0x123456789abcdef0
    sd   t1, 8(s0)

    .option rvc
    # 1. c.lbu across uimm offsets 0, 1, 2, 3
    c.lbu s1, 0(s0)
    c.lbu a0, 1(s0)
    c.lbu a1, 2(s0)
    c.lbu a2, 3(s0)

    # 2. c.lhu & c.lh across uimm offsets 0, 2 (positive and negative sign extension)
    c.lhu a3, 0(s0)
    c.lhu a4, 2(s0)
    c.lh  a5, 0(s0)
    c.lh  s1, 2(s0)
    addi  s0, s0, 4
    c.lhu a0, 0(s0)
    c.lh  a1, 0(s0)
    c.lhu a2, 2(s0)
    c.lh  a3, 2(s0)

    # 3. c.sb & c.sh across offsets 0..3 / 0,2
    la   s0, zcb_out
    li   a0, 0xdeadbeef123456ab
    li   a1, 0xcafebabe876543cd
    c.sb a0, 0(s0)
    c.sb a1, 1(s0)
    c.sb a0, 2(s0)
    c.sb a1, 3(s0)
    addi s0, s0, 4
    c.sh a0, 0(s0)
    c.sh a1, 2(s0)
    addi s0, s0, -4
    ld   t0, 0(s0)

    # 4. Unary Zcb ops: c.zext.b, c.sext.b, c.zext.h, c.sext.h, c.zext.w, c.not
    li   a0, 0x1234567887654381
    c.zext.b a0
    li   a1, 0x1234567887654381
    c.sext.b a1
    li   a2, 0x123456788765437f
    c.sext.b a2
    li   a3, 0x1234567887658001
    c.zext.h a3
    li   a4, 0x1234567887658001
    c.sext.h a4
    li   a5, 0x1234567887657fff
    c.sext.h a5
    li   s0, 0xffffffff80000001
    c.zext.w s0
    li   s1, 0x0f0f0f0ff0f0f0f0
    c.not s1

    # 5. c.mul (positive, negative, large 64-bit)
    li   a0, -123456789
    li   a1, 987654321
    c.mul a0, a1
    li   a2, 0x123456789abcdef0
    li   a3, 0x0fedcba987654321
    c.mul a2, a3
    c.mul a0, a2

    # 6. Reserved Zcb encodings MUST trap mcause=2 with exact 16-bit mtval!
    .option norvc
    .half 0x9c79              # reserved unary slot (funct2=11, rs2'=110)
    .half 0x9c7d              # reserved unary slot (funct2=11, rs2'=111)
    .half 0x8c40              # reserved c.sh slot (funct6=100011, bit[6]=1)
    .half 0x9ff9              # reserved unary slot (funct2=11, rs2'=110, rd'=x15)
    .half 0x9ffd              # reserved unary slot (funct2=11, rs2'=111, rd'=x15)
    .balign 4
    nop
    # Verify exact trap count == 5
    li   t0, 5
    bne  s11, t0, _zcb_fail
    HTIF_EXIT 0

_zcb_fail:
    HTIF_EXIT 1

.balign 4
_zcb_trap_handler:
    csrr t0, mcause
    li   t1, 2
    bne  t0, t1, _zcb_fail
    csrr t2, mtval            # record in GPR for Sail comparison
    addi s11, s11, 1
    csrr t0, mepc
    addi t0, t0, 2            # advance past 16-bit illegal instruction
    csrw mepc, t0
    mret

.section .data
.balign 64
zcb_buf:
    .quad 0, 0
zcb_out:
    .quad 0, 0
""",

    "m3_03_svinval": base.COMMON_HTIF_MACROS + r"""
.section .text.init
.option norvc
.option arch, +svinval
.globl _start
_start:
    la   t0, _svinval_mtrap
    csrw mtvec, t0
    li   s10, 0               # trap bitmask
    li   s11, 0               # trap count

    # Build minimal Sv39 1GiB gigapage for 0x8000_0000 (code/data) + 4KiB leaf page for VA 0x4000_0000
    # L2[2] = 1GiB gigapage PA 0x8000_0000 (R/W/X/A/D/V = 0xCF, U=0 for S-mode exec)
    la   t0, pt_l2
    li   t1, (0x80000000 >> 12) << 10
    ori  t1, t1, 0xCF
    sd   t1, 16(t0)           # L2[2] -> VA 0x8000_0000..0xBFFF_FFFF

    # L2[1] -> pt_l1 (non-leaf V=1)
    la   t1, pt_l1
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01
    sd   t1, 8(t0)            # L2[1] -> VA 0x4000_0000..0x7FFF_FFFF

    # L1[0] -> pt_l0 (non-leaf V=1)
    la   t0, pt_l1
    la   t1, pt_l0
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01
    sd   t1, 0(t0)

    # L0[0] -> page_a (R/W/A/D/V/U = 0xD7)
    la   t0, pt_l0
    la   t1, page_a
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0xD7
    sd   t1, 0(t0)

    # Populate page_a & page_b
    la   t0, page_a
    li   t1, 0x1111222233334444
    sd   t1, 0(t0)
    la   t0, page_b
    li   t1, 0xaaaabbbbccccdddd
    sd   t1, 0(t0)

    # Open PMP all-memory for S/U
    li   t0, -1
    srli t0, t0, 10
    csrw pmpaddr0, t0
    li   t0, 0x1F
    csrw pmpcfg0, t0

    # 1. M-mode Svinval instructions succeed
    sfence.w.inval
    sinval.vma zero, zero
    sfence.inval.ir

    # Enable Sv39 satp
    la   t0, pt_l2
    srli t0, t0, 12
    li   t1, (8 << 60) | (1 << 44)  # Sv39, ASID=1
    or   t0, t0, t1
    csrw satp, t0
    sfence.vma zero, zero

    # Enter S-mode with TVM=0, SUM=1
    li   t0, (1 << 11) | (1 << 18)  # MPP=S, SUM=1
    csrw mstatus, t0
    la   t0, _smode_tvm0
    csrw mepc, t0
    mret

_smode_tvm0:
    # Load VA 0x4000_0000 -> caches page_a in DTLB
    li   s0, 0x40000000
    ld   a0, 0(s0)            # 0x1111222233334444

    # Remap L0[0] -> page_b
    la   t0, pt_l0
    la   t1, page_b
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0xD7
    sd   t1, 0(t0)

    # Flush via Svinval sequence (targeted VA + ASID=1)
    li   t2, 1
    sfence.w.inval
    sinval.vma s0, t2
    sfence.inval.ir

    # Reload VA 0x4000_0000 -> MUST observe page_b!
    ld   a1, 0(s0)            # 0xaaaabbbbccccdddd
    ecall                     # S-mode ecall -> M-mode sets TVM=1

_smode_tvm1:
    # With mstatus.TVM=1: sfence.w.inval & sfence.inval.ir MUST SUCCEED; sinval.vma MUST TRAP mcause=2!
    sfence.w.inval
    sfence.inval.ir
    sinval.vma zero, zero     # MUST trap mcause=2!
    ecall                     # S-mode ecall -> M-mode drops to U-mode

_umode_entry:
    # In U-mode: ALL THREE must trap mcause=2!
    sfence.w.inval            # trap 1
    sinval.vma zero, zero     # trap 2
    sfence.inval.ir           # trap 3
    ecall                     # U-mode ecall -> finish

.balign 4
_svinval_mtrap:
    csrr t0, mcause
    csrr t1, mepc
    li   t2, 2
    beq  t0, t2, _handle_illegal
    li   t2, 9                # S-mode ecall
    beq  t0, t2, _handle_secall
    li   t2, 8                # U-mode ecall
    beq  t0, t2, _handle_uecall
    HTIF_EXIT 1

_handle_illegal:
    addi s11, s11, 1
    addi t1, t1, 4
    csrw mepc, t1
    mret

_handle_secall:
    addi s10, s10, 1
    li   t2, 1
    beq  s10, t2, _go_tvm1
    # s10 == 2 -> set U=1 on L2[2] and drop to U-mode
    la   t0, pt_l2
    li   t1, (0x80000000 >> 12) << 10
    ori  t1, t1, 0xDF
    sd   t1, 16(t0)
    sfence.vma zero, zero
    li   t0, 0                # MPP=U, TVM=0
    csrw mstatus, t0
    la   t0, _umode_entry
    csrw mepc, t0
    mret

_go_tvm1:
    li   t0, (1 << 11) | (1 << 20) | (1 << 18) # MPP=S, TVM=1, SUM=1
    csrw mstatus, t0
    la   t0, _smode_tvm1
    csrw mepc, t0
    mret

_handle_uecall:
    # Expect exactly 4 illegal traps: 1 (sinval.vma TVM=1) + 3 (U-mode)
    li   t0, 4
    bne  s11, t0, _fail_svinval
    HTIF_EXIT 0

_fail_svinval:
    HTIF_EXIT 1

.section .data
.balign 4096
pt_l2:   .space 4096
.balign 4096
pt_l1:   .space 4096
.balign 4096
pt_l0:   .space 4096
.balign 4096
page_a:  .space 4096
.balign 4096
page_b:  .space 4096
""",

    "m3_04_svpbmt": base.COMMON_HTIF_MACROS + r"""
.section .text.init
.option norvc
.globl _start
_start:
    la   t0, _pbmt_mtrap
    csrw mtvec, t0
    li   s11, 0               # fault count

    # 1. Verify menvcfg.PBMTE (bit 62) reset=0, writable 1/0; senvcfg bit 62 RO-0
    csrr s0, menvcfg
    li   t0, (1 << 62)
    csrs menvcfg, t0
    csrr s1, menvcfg
    csrs senvcfg, t0
    csrr s2, senvcfg          # bit 62 MUST stay 0
    csrc menvcfg, t0
    csrr s3, menvcfg          # bit 62 MUST be 0

    # Open PMP all-memory + enable FP (mstatus.FS=Dirty)
    li   t0, -1
    srli t0, t0, 10
    csrw pmpaddr0, t0
    li   t0, 0x1F
    csrw pmpcfg0, t0

    # Setup Sv39 tables:
    # L2[2] = 1GiB gigapage PA 0x8000_0000 (PMA=00)
    la   t0, pt_l2
    li   t1, (0x80000000 >> 12) << 10
    ori  t1, t1, 0xCF         # R/W/X/A/D/V
    sd   t1, 16(t0)

    # L2[1] -> pt_l1 (non-leaf PBMT=00)
    la   t1, pt_l1
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01
    sd   t1, 8(t0)

    # L2[3] -> pt_l1_bad (non-leaf with PBMT=01 -> MUST page-fault even with PBMTE=1!)
    la   t1, pt_l1
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01
    li   t2, (1 << 61)
    or   t1, t1, t2
    sd   t1, 24(t0)           # VA 0xC000_0000

    # L1[0] -> pt_l0
    la   t0, pt_l1
    la   t1, pt_l0
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01
    sd   t1, 0(t0)

    # pt_l0 entries all alias pbmt_page (4KiB) with different PBMT encodings:
    # VA 0x4000_0000 (idx 0): PBMT=00 (PMA)
    # VA 0x4000_1000 (idx 1): PBMT=01 (NC)
    # VA 0x4000_2000 (idx 2): PBMT=10 (IO)
    # VA 0x4000_3000 (idx 3): PBMT=11 (Reserved -> MUST page-fault!)
    # VA 0x4000_4000 (idx 4): PBMT=01 (NC) executable code page!
    la   t0, pt_l0
    la   t1, pbmt_page
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0xCF         # R/W/X/A/D/V
    sd   t1, 0(t0)            # idx 0: PMA

    li   t2, (1 << 61)
    or   t3, t1, t2
    sd   t3, 8(t0)            # idx 1: NC

    li   t2, (2 << 61)
    or   t3, t1, t2
    sd   t3, 16(t0)           # idx 2: IO

    li   t2, (3 << 61)
    or   t3, t1, t2
    sd   t3, 24(t0)           # idx 3: Reserved

    la   t1, nc_code_page
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0xCF
    li   t2, (1 << 61)
    or   t3, t1, t2
    sd   t3, 32(t0)           # idx 4: NC exec

    # Enable Sv39
    la   t0, pt_l2
    srli t0, t0, 12
    li   t1, (8 << 60)
    or   t0, t0, t1
    csrw satp, t0
    sfence.vma zero, zero

    # Drop to S-mode with PBMTE=0 first (FS=Dirty)
    li   t0, (1 << 11) | (3 << 13)
    csrw mstatus, t0
    la   t0, _s_pbmte0
    csrw mepc, t0
    mret

_s_pbmte0:
    # With PBMTE=0: NC (0x4000_1000) & IO (0x4000_2000) MUST load/store page-fault!
    li   a0, 0x40001000
    ld   t0, 0(a0)            # trap 1: mcause=13
    sd   t0, 0(a0)            # trap 2: mcause=15
    li   a1, 0x40002000
    ld   t0, 0(a1)            # trap 3: mcause=13
    ecall                     # -> M-mode enables PBMTE=1

_s_pbmte1:
    # With PBMTE=1:
    # (a) Reserved PBMT=11 (0x4000_3000) & Non-leaf PBMT=01 (0xC000_0000) MUST page-fault!
    li   a0, 0x40003000
    ld   t0, 0(a0)            # trap 4: mcause=13
    li   a0, 0xC0000000
    ld   t0, 0(a0)            # trap 5: mcause=13

    # (b) Cached (PMA) write -> NC & IO reads MUST see latest data (cache flush coherency!)
    li   s4, 0x40000000       # PMA
    li   s5, 0x40001000       # NC
    li   s6, 0x40002000       # IO

    li   t0, 0x1122334455667788
    sd   t0, 0(s4)            # dirty in L1D via PMA
    ld   a0, 0(s5)            # NC read -> must see 0x1122334455667788
    ld   a1, 0(s6)            # IO read -> must see 0x1122334455667788

    # (c) NC sub-word stores/loads (sb/sh/sw/sd/lb/lh/lw/lbu/lhu/lwu) + FP (fsw/flw/fsd/fld)
    li   t1, 0x89abcdef01234567
    sd   t1, 8(s5)
    ld   a2, 8(s4)            # PMA read after NC store -> must see 0x89abcdef01234567
    li   t2, 0xfe
    sb   t2, 16(s5)
    lb   a3, 16(s5)           # sign-extended -2
    lbu  a4, 16(s5)           # zero-extended 0xfe
    li   t2, 0x8123
    sh   t2, 18(s6)
    lh   a5, 18(s6)
    lhu  a6, 18(s6)
    li   t2, 0x80005678
    sw   t2, 20(s5)
    lw   a7, 20(s5)
    lwu  t3, 20(s5)

    # FP NC load/store (FLW NaN-boxing + FLD)
    li   t4, 0x3f800000       # 1.0f
    fmv.w.x f1, t4
    fsw  f1, 24(s5)
    flw  f2, 24(s5)
    fmv.x.w t5, f2
    li   t4, 0x400921fb54442d18
    fmv.d.x f3, t4
    fsd  f3, 32(s6)
    fld  f4, 32(s6)
    fmv.x.d t6, f4

    # AMO & LR/SC on NC page
    li   t0, 100
    sd   t0, 40(s5)
    li   t1, 23
    addi s7, s5, 40
    amoadd.d t2, t1, (s7)
    ld   t3, 40(s4)           # must see 123 via PMA
    lr.d t4, (s7)
    addi t4, t4, 7
    sc.d t5, t4, (s7)
    ld   t6, 40(s4)           # must see 130 via PMA

    # (d) Instruction fetch from NC page (VA 0x4000_4000)
    li   t0, 0x40004000
    jalr ra, 0(t0)

    ecall                     # done!

.balign 4
_pbmt_mtrap:
    csrr t0, mcause
    csrr t1, mepc
    csrr t2, mtval
    li   t3, 9                # S-mode ecall
    beq  t0, t3, _pbmt_secall
    li   t3, 13               # load page fault
    beq  t0, t3, _pbmt_pf
    li   t3, 15               # store page fault
    beq  t0, t3, _pbmt_pf
    HTIF_EXIT 1

_pbmt_pf:
    addi s11, s11, 1
    addi t1, t1, 4
    csrw mepc, t1
    mret

_pbmt_secall:
    li   t3, 3
    beq  s11, t3, _enable_pbmte
    li   t3, 5
    bne  s11, t3, _pbmt_fail
    HTIF_EXIT 0

_enable_pbmte:
    li   t0, (1 << 62)
    csrs menvcfg, t0          # serializes + enables PBMTE=1
    sfence.vma zero, zero
    li   t0, (1 << 11) | (3 << 13)
    csrw mstatus, t0
    la   t0, _s_pbmte1
    csrw mepc, t0
    mret

_pbmt_fail:
    HTIF_EXIT 1

.section .text.nc_page,"ax",@progbits
.balign 4096
nc_code_page:
    li   a0, 0x5a5a
    addi a0, a0, 1
    ret

.section .data
.balign 4096
pt_l2:     .space 4096
.balign 4096
pt_l1:     .space 4096
.balign 4096
pt_l0:     .space 4096
.balign 4096
pbmt_page: .space 4096
""",

    "m3_05_zicbom": base.COMMON_HTIF_MACROS + r"""
.section .text.init
.option norvc
.globl _start
_start:
    la   t0, _cbo_mtrap
    csrw mtvec, t0
    li   s11, 0               # trap counter
    li   s10, 0               # phase counter

    # 1. menvcfg & senvcfg WARL test for CBIE[5:4] (2'b10 -> 2'b00 per Sail Xenvcfg_ClearPermissions)
    li   t0, 0xE0             # CBZE=1, CBCFE=1, CBIE=2'b10 (reserved -> cleared to 00)
    csrw menvcfg, t0
    csrr s0, menvcfg
    li   t0, 0xD0             # CBZE=1, CBCFE=1, CBIE=2'b01 (flush)
    csrw menvcfg, t0
    csrr s1, menvcfg
    li   t0, 0xF0             # CBZE=1, CBCFE=1, CBIE=2'b11 (inval)
    csrw menvcfg, t0
    csrr s2, menvcfg
    li   t0, 0xE0
    csrw senvcfg, t0
    csrr s3, senvcfg
    li   t0, 0xF0
    csrw senvcfg, t0
    csrr s4, senvcfg
    csrw menvcfg, zero
    csrw senvcfg, zero

    # 2. M-mode: cbo.clean/flush/inval succeed even with menvcfg=0!
    la   s5, cbo_dram_line
    li   t0, 0x123456789abcdef0
    sd   t0, 0(s5)
    addi t1, s5, 7            # unaligned offset inside 64B block
    cbo.clean 0(t1)
    ld   a0, 0(s5)
    li   t0, 0x2233445566778899
    sd   t0, 0(s5)
    cbo.flush 0(t1)
    ld   a1, 0(s5)
    li   t0, 0x33445566778899aa
    sd   t0, 0(s5)
    cbo.inval 0(t1)           # Guard C: clean+inval preserves dirty data!
    ld   a2, 0(s5)

    # Valid MMIO PMA (CLINT 0x0200_4000, UART 0x1000_0000) -> architectural no-op (0 traps!)
    li   t0, 0x02004000
    cbo.clean 0(t0)
    cbo.flush 0(t0)
    cbo.inval 0(t0)
    li   t0, 0x10000007
    cbo.clean 0(t0)
    cbo.flush 0(t0)
    cbo.inval 0(t0)

    # Unmapped PA (0x4000_0007) -> MUST trap mcause=7 with mtval=0x4000_0007!
    li   t0, 0x40000007
    cbo.clean 0(t0)           # trap 1: mcause=7, mtval=0x4000_0007
    cbo.flush 0(t0)           # trap 2: mcause=7, mtval=0x4000_0007
    cbo.inval 0(t0)           # trap 3: mcause=7, mtval=0x4000_0007

    # 3. Setup Sv39 + 64B partial-overlap PMP for S-mode & U-mode tests
    # PMP0: NAPOT 32B denying upper half [cbo_pmp_partial+32 .. +63] (A=NAPOT, RWX=0 -> 0x18)
    la   t0, cbo_pmp_partial
    addi t0, t0, 32
    srli t0, t0, 2
    ori  t0, t0, 3            # 32B NAPOT (2^(2+3) = 32B)
    csrw pmpaddr0, t0
    # PMP1: NAPOT 64B Read-Only on cbo_pmp_ro (A=NAPOT, R=1 -> 0x19)
    la   t0, cbo_pmp_ro
    srli t0, t0, 2
    ori  t0, t0, 7            # 64B NAPOT
    csrw pmpaddr1, t0
    # PMP2: NAPOT all memory RWX (0x1F)
    li   t0, -1
    srli t0, t0, 10
    csrw pmpaddr2, t0
    li   t0, 0x1F1918
    csrw pmpcfg0, t0

    # Sv39 tables:
    # L2[2] = 1GiB gigapage PA 0x8000_0000 (R/W/X/A/D/V = 0xCF, U=0 for S-mode exec)
    la   t0, pt_l2
    li   t1, (0x80000000 >> 12) << 10
    ori  t1, t1, 0xCF
    sd   t1, 16(t0)
    # L2[1] -> pt_l1 -> pt_l0:
    #   VA 0x4000_0000 (idx 0): Read-Only, D=0, U=1 (R=1,W=0,X=0,U=1,A=1,D=0,V=1 -> 0x53)
    #   VA 0x4000_1000 (idx 1): Exec-Only, D=0, U=1 (R=0,W=0,X=1,U=1,A=1,D=0,V=1 -> 0x59)
    #   VA 0x4000_2000 (idx 2): Unmapped (V=0)
    la   t1, pt_l1
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01
    sd   t1, 8(t0)
    la   t0, pt_l1
    la   t1, pt_l0
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01
    sd   t1, 0(t0)
    la   t0, pt_l0
    la   t1, cbo_sv39_page
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t2, t1, 0x53         # R-only, U=1, A=1, D=0
    sd   t2, 0(t0)
    ori  t2, t1, 0x59         # X-only, U=1, A=1, D=0
    sd   t2, 8(t0)
    sd   zero, 16(t0)         # Unmapped

    la   t0, pt_l2
    srli t0, t0, 12
    li   t1, (8 << 60)
    or   t0, t0, t1
    csrw satp, t0
    sfence.vma zero, zero

    # Phase 0: S-mode with menvcfg=0 (CBCFE=0, CBIE=00) -> all 3 trap mcause=2!
    csrw menvcfg, zero
    li   t0, (1 << 11) | (1 << 18)  # MPP=S, SUM=1
    csrw mstatus, t0
    la   t0, _s_phase0
    csrw mepc, t0
    mret

_s_phase0:
    la   t0, cbo_dram_line
    cbo.clean 0(t0)           # trap 4: mcause=2
    cbo.flush 0(t0)           # trap 5: mcause=2
    cbo.inval 0(t0)           # trap 6: mcause=2
    ecall                     # -> M-mode sets menvcfg CBCFE=1, CBIE=01

_s_phase1:
    # S-mode with CBCFE=1, CBIE=01 (flush):
    # (a) Normal dirty line clean/flush/inval(flush)
    la   s5, cbo_dram_line
    li   t0, 0x5566778899aabbcc
    sd   t0, 0(s5)
    cbo.clean 0(s5)
    cbo.flush 0(s5)
    li   t0, 0x66778899aabbccdd
    sd   t0, 0(s5)
    cbo.inval 0(s5)           # CBIE=01 -> flush preserves dirty data!
    ld   a3, 0(s5)

    # (b) PMP 64B Read-Only (cbo_pmp_ro) -> ALL 3 SUCCEED!
    la   t0, cbo_pmp_ro
    addi t0, t0, 9
    cbo.clean 0(t0)
    cbo.flush 0(t0)
    cbo.inval 0(t0)

    # (c) PMP 64B partial-overlap (upper 32B denied, VA at +7 in allowed lower 32B) -> ALL 3 TRAP mcause=7!
    la   t0, cbo_pmp_partial
    addi t0, t0, 7
    cbo.clean 0(t0)           # trap 7: mcause=7, mtval=cbo_pmp_partial+7
    cbo.flush 0(t0)           # trap 8: mcause=7
    cbo.inval 0(t0)           # trap 9: mcause=7

    # (d) Sv39 R-only D=0 (VA 0x4000_0013) -> ALL 3 SUCCEED!
    li   t0, 0x40000013
    cbo.clean 0(t0)
    cbo.flush 0(t0)
    cbo.inval 0(t0)

    # (e) Sv39 X-only with MXR=0 (VA 0x4000_1015) -> ALL 3 TRAP mcause=15, mtval=0x4000_1015!
    li   t0, 0x40001015
    cbo.clean 0(t0)           # trap 10: mcause=15
    cbo.flush 0(t0)           # trap 11: mcause=15
    cbo.inval 0(t0)           # trap 12: mcause=15

    # (f) Sv39 Unmapped (VA 0x4000_2019) -> TRAP mcause=15, mtval=0x4000_2019!
    li   t0, 0x40002019
    cbo.clean 0(t0)           # trap 13: mcause=15

    ecall                     # -> M-mode sets MXR=1, CBIE=11

_s_phase2:
    # S-mode with MXR=1, CBCFE=1, CBIE=11: X-only page NOW SUCCEEDS!
    li   t0, 0x40001015
    cbo.clean 0(t0)
    cbo.flush 0(t0)
    cbo.inval 0(t0)
    ecall                     # -> M-mode drops to U-mode (menvcfg=0xF0, senvcfg=0x00)

_u_phase3:
    # U-mode with menvcfg=0xF0, senvcfg=0x00 -> ALL 3 TRAP mcause=2!
    la   t0, cbo_dram_line
    cbo.clean 0(t0)           # trap 14: mcause=2
    cbo.flush 0(t0)           # trap 15: mcause=2
    cbo.inval 0(t0)           # trap 16: mcause=2
    ecall                     # -> M-mode sets senvcfg=0xF0

_u_phase4:
    # U-mode with menvcfg=0xF0, senvcfg=0xF0 -> ALL 3 SUCCEED on DRAM & R-only Sv39!
    la   t0, cbo_dram_line
    cbo.clean 0(t0)
    cbo.flush 0(t0)
    cbo.inval 0(t0)
    li   t0, 0x40000013
    cbo.clean 0(t0)
    cbo.flush 0(t0)
    cbo.inval 0(t0)
    ecall                     # finish!

.balign 4
_cbo_mtrap:
    csrr t0, mcause
    csrr t1, mepc
    csrr t2, mtval
    li   t3, 9
    beq  t0, t3, _cbo_ecall
    li   t3, 8
    beq  t0, t3, _cbo_ecall
    # Expected synchronous traps: 2 (illegal), 7 (store access), 15 (store page)
    li   t3, 2
    beq  t0, t3, _cbo_rec_trap
    li   t3, 7
    beq  t0, t3, _cbo_rec_trap
    li   t3, 15
    beq  t0, t3, _cbo_rec_trap
    HTIF_EXIT 1

_cbo_rec_trap:
    addi s11, s11, 1
    addi t1, t1, 4
    csrw mepc, t1
    mret

_cbo_ecall:
    addi s10, s10, 1
    li   t3, 1
    beq  s10, t3, _go_p1
    li   t3, 2
    beq  s10, t3, _go_p2
    li   t3, 3
    beq  s10, t3, _go_p3
    li   t3, 4
    beq  s10, t3, _go_p4
    # s10 == 5 -> verify exact trap count == 16
    li   t3, 16
    bne  s11, t3, _cbo_fail
    HTIF_EXIT 0

_go_p1:
    li   t0, 0x50             # CBCFE=1, CBIE=01
    csrw menvcfg, t0
    li   t0, (1 << 11) | (1 << 18)  # MPP=S, SUM=1
    csrw mstatus, t0
    la   t0, _s_phase1
    csrw mepc, t0
    mret

_go_p2:
    li   t0, 0x70             # CBCFE=1, CBIE=11
    csrw menvcfg, t0
    li   t0, (1 << 11) | (1 << 18) | (1 << 19)  # MPP=S, SUM=1, MXR=1
    csrw mstatus, t0
    la   t0, _s_phase2
    csrw mepc, t0
    mret

_go_p3:
    # Set U=1 on L2[2] for U-mode code & data access
    la   t0, pt_l2
    li   t1, (0x80000000 >> 12) << 10
    ori  t1, t1, 0xDF
    sd   t1, 16(t0)
    sfence.vma zero, zero
    li   t0, 0xF0
    csrw menvcfg, t0
    csrw senvcfg, zero
    li   t0, 0                # MPP=U
    csrw mstatus, t0
    la   t0, _u_phase3
    csrw mepc, t0
    mret

_go_p4:
    li   t0, 0xF0
    csrw menvcfg, t0
    csrw senvcfg, t0
    li   t0, 0                # MPP=U
    csrw mstatus, t0
    la   t0, _u_phase4
    csrw mepc, t0
    mret

_cbo_fail:
    HTIF_EXIT 1

.section .data
.balign 4096
pt_l2:           .space 4096
.balign 4096
pt_l1:           .space 4096
.balign 4096
pt_l0:           .space 4096
.balign 4096
cbo_sv39_page:   .space 4096
.balign 64
cbo_dram_line:   .space 64
.balign 64
cbo_pmp_ro:      .space 64
.balign 64
cbo_pmp_partial: .space 64
""",
}


def main() -> int:
    t0 = time.time()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    ld_path = BUILD_DIR / "link.ld"
    ld_path.write_text(base.LINKER_SCRIPT, encoding="utf-8")

    tb_exe = base.build_verilator_tb(rvv_en=False)
    results = []
    all_passed = True

    for name, src in M3_WORKLOADS.items():
        print(f"\n[S4-M3 SAIL-COSIM] Running '{name}'...")
        asm_path = BUILD_DIR / f"{name}.S"
        elf_path = BUILD_DIR / f"{name}.elf"
        asm_path.write_text(src, encoding="utf-8")

        gcc_cmd = [
            "riscv64-unknown-elf-gcc",
            f"-march={M3_MARCH}",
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

        htif_pc = base.get_symbol_address(elf_path, "_htif_halt")
        segs = base.parse_elf_segments(elf_path, BUILD_DIR, name)

        sail_log_path = BUILD_DIR / f"{name}.sail.log"
        sail_cmd = [
            str(base.SAIL_BIN),
            "--config",
            str(SAIL_CFG),
            "--trace-instr",
            "--trace-arch-regs",
            "--trace-csr",
            "--trace-exception",
            "--trace-output",
            str(sail_log_path),
            str(elf_path),
        ]
        sail_res = subprocess.run(sail_cmd, cwd=ROOT, capture_output=True, text=True, timeout=60)
        if sail_res.returncode != 0 or "SUCCESS" not in (sail_res.stdout + sail_res.stderr):
            raise RuntimeError(
                f"Sail failed on {name} (rc={sail_res.returncode}):\n{sail_res.stdout}\n{sail_res.stderr}"
            )

        fur_trace_path = BUILD_DIR / f"{name}.fursoy.jsonl"
        tb_cmd = [
            str(tb_exe),
            "--trace-out",
            str(fur_trace_path),
            "--htif-pc",
            f"{htif_pc:x}",
            "--max-cycles",
            "200000",
        ]
        for paddr, seg_path in segs:
            tb_cmd.extend(["--seg", f"{paddr:x}:{seg_path}"])
        tb_res = subprocess.run(tb_cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
        if tb_res.returncode != 0:
            raise RuntimeError(
                f"Fursoy TB failed on {name} (rc={tb_res.returncode}):\n{tb_res.stdout}\n{tb_res.stderr}"
            )

        sail_steps = base.parse_sail_trace(sail_log_path.read_text(encoding="utf-8"))
        fur_events = [
            json.loads(line)
            for line in fur_trace_path.read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        summary = base.compare_traces(name, sail_steps, fur_events)
        results.append(summary)
        if summary["matched"]:
            print(
                f"  [PASS] {name}: {summary['sail_steps']} instructions matched 1-to-1 "
                f"(GPR={summary['gprs_checked']}, FPR={summary['fprs_checked']}, "
                f"Traps={summary['traps_checked']}, 0 mismatches)"
            )
        else:
            all_passed = False
            print(f"  [FAIL] {name}: {summary['mismatches'][0]}")

    report = {
        "schema_version": "fursoy.s4_m3.isa_cosim.v1",
        "status": "pass" if all_passed else "fail",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "sail_config": str(SAIL_CFG.relative_to(ROOT)),
        "sail_version": subprocess.run([str(base.SAIL_BIN), "--version"], capture_output=True, text=True).stdout.strip(),
        "elapsed_seconds": round(time.time() - t0, 2),
        "workloads": results,
    }
    REPORT_PATH.parent.mkdir(parents=True, exist_ok=True)
    REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    print(f"\n[S4-M3 SAIL-COSIM] {'PASS' if all_passed else 'FAIL'} ({report['elapsed_seconds']}s) -> {REPORT_PATH}")
    return 0 if all_passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
