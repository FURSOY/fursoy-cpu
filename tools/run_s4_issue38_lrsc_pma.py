#!/usr/bin/env python3
"""
Fursoy Issue #38 (PMA RsrvNone Access Faults on Non-DRAM LR/SC) Reproducer & Verification Suite.

Part A — Sail-RISCV v0.16 Differential Lockstep (naturally aligned addresses ONLY;
         tools/sail/fursoy_s4_sail_config.json strictly untouched):
  - Aligned LR.W/LR.D & SC.W/SC.D (incl. unreserved SC) targeting:
      * CLINT mtimecmp (0x0200_4000), PLIC (0x0C00_0000), UART (0x1000_0000),
      * Boot ROM (0x0000_1000), unmapped holes (0x2000_0000, 0x9000_0000 @ 256M)
  - M-mode bare (incl. dual-load AGU0 + AGU1 slot pairing),
  - Sv39 S-mode & U-mode: DTLB hit, DTLB miss -> TRT delivery, RO/unmapped page
    confirming mcause=13/15 priority over 5/7,
  - Speculative reservation preservation: active DRAM LR.D -> mispredicted branch over
    faulting device LR.D/SC.D -> matching DRAM SC.D succeeds (rd==0) in Sail lockstep,
  - CLINT mtimecmp readback proving zero physical MMIO side effects.

Part B — RTL Self-Checking + N=2 SMP (100% S2SwmrScoreboard) + 2 GiB Check:
  - B1 (N=2 fursoy_s2_soc 256 MiB): Misaligned device LR/SC proving mcause 4/6 > 13/15 > 5/7
    with exact mtval=VA; concurrent 2-hart DRAM LR/SC + AMOADD + trapping device LR/SC +
    unreserved device SC with real CLINT/PLIC readback & 0 SWMR violations.
  - B2 (N=2 fursoy_s2_soc -GDRAM_SIZE=64'h80000000, lazy 2 GiB mmap, 100% SWMR):
    Upper-DRAM 0xF000_0000 & top 0xFFFF_FFC0 LR/SC succeed; OOB 0x7FFF_FFC0 & 0x1_0000_0000
    trap mcause=5/7 with 0 OOB DRAM bus leaks & 0 SWMR violations.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import run_s1_sail_cosim as base  # noqa: E402
from s2_verilator_lib import (  # noqa: E402
    compute_rtl_sha256,
    ensure_soc_lib,
    get_build_jobs,
    get_verilator_threads,
    link_verilator_tb,
)

BUILD_DIR = ROOT / "build/s4_issue38"
SAIL_CFG = ROOT / "tools/sail/fursoy_s4_sail_config.json"
LINK_LD = ROOT / "software/baremetal/s2_link.ld"
LITMUS_TB_CPP = ROOT / "verification/s2_m4_litmus_tb.cpp"

# =============================================================================
# PART A: MMIO-aware wrapper of s1_sail_cosim_tb.cpp (built in build/s4_issue38)
# =============================================================================
def build_mmio_cosim_tb() -> Path:
    """Build a minimal MMIO-responding Vfursoy_s1_core cosim TB in build/s4_issue38."""
    # Ensure base Vfursoy_s1_core (RVV_EN=0) is built and fresh
    base.build_verilator_tb(rvv_en=False)
    src = (ROOT / "verification/s1_sail_cosim_tb.cpp").read_text(encoding="utf-8")

    # Inject a tiny 1-cycle MMIO responder for CLINT mtimecmp (0x0200_4000) and generic MMIO
    # so untouched 02b89a4 actually executes device LR/SC (exposing the RED bug!) AND fixed RTL
    # can initialize & read back CLINT mtimecmp in exact 1-to-1 lockstep with Sail 0.16.
    member_anchor = "    uint64_t cycle_count = 0;"
    member_inject = (
        "    uint64_t cycle_count = 0;\n"
        "    uint64_t mmio_mtimecmp = 0xFFFFFFFFFFFFFFFFULL;\n"
        "    uint64_t mmio_txn_count = 0;\n"
        "    bool     mmio_rsp_pend = false;\n"
        "    uint64_t mmio_rsp_data = 0;"
    )
    assert member_anchor in src
    src = src.replace(member_anchor, member_inject, 1)

    reset_anchor = "        dut->bus_wr_rsp_valid_i     = 0;"
    reset_inject = (
        "        dut->bus_wr_rsp_valid_i     = 0;\n"
        "        dut->mmio_req_ready_i       = 1;\n"
        "        dut->mmio_rsp_valid_i       = 0;\n"
        "        dut->mmio_rsp_rdata_i       = 0;\n"
        "        mmio_mtimecmp = 0xFFFFFFFFFFFFFFFFULL;\n"
        "        mmio_txn_count = 0;\n"
        "        mmio_rsp_pend = false;\n"
        "        mmio_rsp_data = 0;"
    )
    assert reset_anchor in src
    src = src.replace(reset_anchor, reset_inject, 1)

    step_anchor = "        // 1. Clock Low Phase\n        dut->clk_i = 0;\n        dut->eval();"
    step_inject = (
        "        // 1. Clock Low Phase\n"
        "        dut->clk_i = 0;\n"
        "        // Drive pending 1-cycle MMIO response BEFORE eval() so retire_valid_o captures MMIO commits!\n"
        "        dut->mmio_req_ready_i = 1;\n"
        "        if (mmio_rsp_pend) {\n"
        "            dut->mmio_rsp_valid_i = 1;\n"
        "            dut->mmio_rsp_rdata_i = mmio_rsp_data;\n"
        "            mmio_rsp_pend = false;\n"
        "        } else {\n"
        "            dut->mmio_rsp_valid_i = 0;\n"
        "            dut->mmio_rsp_rdata_i = 0;\n"
        "        }\n"
        "        dut->eval();\n"
        "        if (dut->mmio_req_valid_o && dut->mmio_req_ready_i) {\n"
        "            mmio_txn_count++;\n"
        "            uint64_t maddr = dut->mmio_req_addr_o;\n"
        "            if (dut->mmio_req_write_o) {\n"
        "                if (maddr == 0x02004000ULL) mmio_mtimecmp = dut->mmio_req_wdata_o;\n"
        "                mmio_rsp_data = 0;\n"
        "            } else {\n"
        "                mmio_rsp_data = (maddr == 0x02004000ULL) ? mmio_mtimecmp : 0ULL;\n"
        "            }\n"
        "            mmio_rsp_pend = true;\n"
        "        }"
    )
    assert step_anchor in src
    src = src.replace(step_anchor, step_inject, 1)

    done_anchor = "    trace_ofs.close();"
    done_inject = (
        "    trace_ofs.close();\n"
        "    std::cout << \"[SAIL-COSIM-TB] mmio_txns=\" << tb.mmio_txn_count\n"
        "              << \" mtimecmp=0x\" << std::hex << tb.mmio_mtimecmp << std::dec << \"\\n\";"
    )
    assert done_anchor in src
    src = src.replace(done_anchor, done_inject, 1)

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    tb_cpp = BUILD_DIR / "s1_sail_cosim_mmio_tb.cpp"
    tb_cpp.write_text(src, encoding="utf-8")

    obj_dir = ROOT / "build/s1_sail_cosim/obj_dir"
    exe = BUILD_DIR / "Vfursoy_s1_core_mmio_cosim"
    # Link against the already-compiled Vfursoy_s1_core__ALL.a from build/s1_sail_cosim/obj_dir
    cmd = [
        "g++", "-std=c++17", "-O3",
        f"-I{obj_dir}",
        "-I/usr/share/verilator/include",
        "-I/usr/share/verilator/include/vltstd",
        str(tb_cpp),
        str(obj_dir / "Vfursoy_s1_core__ALL.a"),
        str(obj_dir / "verilated.o"),
        str(obj_dir / "verilated_threads.o"),
        "-lpthread", "-latomic",
        "-o", str(exe),
    ]
    res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"Failed linking MMIO cosim TB:\n{res.stdout}\n{res.stderr}")
    return exe


PART_A_ASM = base.COMMON_HTIF_MACROS + r"""
.section .text.init
.option norvc
.globl _start
_start:
    la   t0, _trap_handler
    csrw mtvec, t0
    csrw mstatus, zero            # Normalize reset MPP across Sail & Fursoy
    li   s11, 0                   # trap counter

    # Permissive PMP entry 0 (NAPOT all memory RWX) so S/U modes test PMA & Sv39 cleanly
    li   t0, 0x003fffffffffffff
    csrw pmpaddr0, t0
    li   t0, 0x1f
    csrw pmpcfg0, t0

    # Initialize CLINT mtimecmp (0x0200_4000) to known sentinel via normal SD (1 MMIO write)
    li   s0, 0x02004000
    li   s1, 0x1122334455667788
    sd   s1, 0(s0)

    # Helper macro: test aligned LR/SC on target address, verify rd sentinel untouched
    # Expected: every LR traps mcause=5, every SC traps mcause=7, mtval=VA
.macro TEST_DEV_LRSC addr_reg, exp_traps
    li   t2, 0xdeadbeef12345678
    li   t3, 0x0badc0de87654321
    mv   a1, t2
    sc.w a1, t3, 0(\addr_reg)     # unreserved SC.W -> mcause=7, a1 untouched
    bne  a1, t2, _fail
    mv   a2, t2
    sc.d a2, t3, 0(\addr_reg)     # unreserved SC.D -> mcause=7, a2 untouched
    bne  a2, t2, _fail
    mv   a3, t2
    lr.w a3, 0(\addr_reg)         # LR.W -> mcause=5, a3 untouched
    bne  a3, t2, _fail
    mv   a4, t2
    lr.d a4, 0(\addr_reg)         # LR.D -> mcause=5, a4 untouched
    bne  a4, t2, _fail
    li   t4, \exp_traps
    bne  s11, t4, _fail
.endm

    # === 1. M-mode bare: all 6 non-DRAM PMA targets ===
    li   a0, 0x02004000           # CLINT mtimecmp
    TEST_DEV_LRSC a0, 4
    li   a0, 0x0c000000           # PLIC
    TEST_DEV_LRSC a0, 8
    li   a0, 0x10000000           # UART
    TEST_DEV_LRSC a0, 12
    li   a0, 0x00001000           # Boot ROM
    TEST_DEV_LRSC a0, 16
    li   a0, 0x20000000           # Unmapped hole
    TEST_DEV_LRSC a0, 20
    li   a0, 0x90000000           # Unmapped above 256 MiB DRAM
    TEST_DEV_LRSC a0, 24

    # Dual-load AGU0 + AGU1 slot pairing (independent DRAM ld + non-DRAM lr in same fetch group)
    la   s2, dram_scratch
    li   a0, 0x02004000
    li   a5, 0x10000000
    li   t2, 0xdeadbeef12345678
    mv   a3, t2
    ld   t5, 0(s2)                # AGU0
    lr.d a3, 0(a0)                # AGU1 -> mcause=5, a3 untouched
    bne  a3, t2, _fail
    mv   a4, t2
    lr.w a4, 0(a5)                # AGU0 -> mcause=5, a4 untouched
    ld   t6, 8(s2)                # AGU1 (squashed by trap, re-executes cleanly after return)
    bne  a4, t2, _fail
    li   t4, 26
    bne  s11, t4, _fail

    # === 2. Setup Sv39 page tables for S-mode and U-mode ===
    # L2[2] -> 1 GiB gigapage identity 0x8000_0000 (U=1,R=1,W=1,X=1,A=1,D=1 = 0xDF)
    # L2[3] -> L1 -> L0 for VA 0xC000_0000..0xC000_6FFF:
    #   0xC000_0000 -> PA 0x0200_4000 (CLINT RW, U=1)
    #   0xC000_1000 -> PA 0x1000_0000 (UART  RW, U=1)
    #   0xC000_2000 -> PA 0x0C00_0000 (PLIC  RW, U=1)
    #   0xC000_3000 -> PA 0x0000_1000 (ROM   RW, U=1)
    #   0xC000_4000 -> PA 0x2000_0000 (UNMAP RW, U=1)
    #   0xC000_5000 -> PA 0x0200_4000 (CLINT RO: U=1,R=1,W=0,A=1,D=1 = 0xD3)
    #   0xC000_6000 -> V=0 (unmapped Sv39 page)
    la   t0, pt_l2
    li   t1, ((0x80000000 >> 12) << 10) | 0xCF   # S-mode exec (U=0,R=1,W=1,X=1,A=1,D=1)
    sd   t1, 16(t0)               # L2[2] = 0x8000_0000 gigapage
    la   t1, pt_l1
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01             # non-leaf V=1
    sd   t1, 24(t0)               # L2[3] -> pt_l1 (VA 0xC000_0000)

    la   t0, pt_l1
    la   t1, pt_l0
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01
    sd   t1, 0(t0)                # L1[0] -> pt_l0

    la   t0, pt_l0
    li   t1, ((0x02004000 >> 12) << 10) | 0xD7   # RW U A D V
    sd   t1, 0(t0)
    li   t1, ((0x10000000 >> 12) << 10) | 0xD7
    sd   t1, 8(t0)
    li   t1, ((0x0C000000 >> 12) << 10) | 0xD7
    sd   t1, 16(t0)
    li   t1, ((0x00001000 >> 12) << 10) | 0xD7
    sd   t1, 24(t0)
    li   t1, ((0x20000000 >> 12) << 10) | 0xD7
    sd   t1, 32(t0)
    li   t1, ((0x02004000 >> 12) << 10) | 0xD3   # RO (R=1,W=0) U A D V
    sd   t1, 40(t0)
    sd   zero, 48(t0)                             # V=0 unmapped

    # Enable Sv39 + SUM=1 (so S-mode can access U=1 pages)
    la   t0, pt_l2
    srli t0, t0, 12
    li   t1, (8 << 60)
    or   t0, t0, t1
    csrw satp, t0
    sfence.vma zero, zero

    # Enter S-mode with SUM=1 (mstatus.SUM = bit 18, MPP = 1)
    li   t0, (1 << 18) | (1 << 11)
    csrw mstatus, t0
    la   t0, _s_mode_entry
    csrw mepc, t0
    mret

_s_mode_entry:
    # 2a. S-mode DTLB HIT path on CLINT VA (0xC000_0000)
    li   a0, 0xC0000000
    ld   t5, 0(a0)                # Prime DTLB (and verify mtimecmp == s1)
    bne  t5, s1, _fail
    li   t2, 0xdeadbeef12345678
    mv   a1, t2
    lr.d a1, 0(a0)                # DTLB hit -> mcause=5, mtval=0xC000_0000
    bne  a1, t2, _fail
    mv   a2, t2
    sc.d a2, t2, 0(a0)            # DTLB hit -> mcause=7, mtval=0xC000_0000
    bne  a2, t2, _fail

    # 2b. S-mode DTLB MISS -> TRT delivery path (sfence.vma immediately before each!)
    li   a0, 0xC0001000           # UART
    sfence.vma zero, zero
    mv   a1, t2
    lr.w a1, 0(a0)                # TRT -> mcause=5
    bne  a1, t2, _fail
    sfence.vma zero, zero
    mv   a2, t2
    sc.w a2, t2, 0(a0)            # TRT -> mcause=7
    bne  a2, t2, _fail

    li   a0, 0xC0002000           # PLIC
    sfence.vma zero, zero
    mv   a1, t2
    lr.d a1, 0(a0)                # TRT -> mcause=5
    bne  a1, t2, _fail
    li   a0, 0xC0003000           # ROM
    sfence.vma zero, zero
    mv   a2, t2
    sc.d a2, t2, 0(a0)            # TRT -> mcause=7
    bne  a2, t2, _fail
    li   a0, 0xC0004000           # Unmapped PA 0x2000_0000
    sfence.vma zero, zero
    mv   a1, t2
    lr.d a1, 0(a0)                # TRT -> mcause=5
    bne  a1, t2, _fail

    # 2c. Sv39 Page Fault priority (13/15 > 5/7) on RO & unmapped device pages
    li   a0, 0xC0005000           # CLINT RO page
    sfence.vma zero, zero
    mv   a1, t2
    sc.d a1, t2, 0(a0)            # MUST trap mcause=15 (Store Page Fault), NOT 7!
    bne  a1, t2, _fail
    mv   a2, t2
    lr.d a2, 0(a0)                # R=1 valid -> MUST trap mcause=5 (Load Access Fault)
    bne  a2, t2, _fail

    li   a0, 0xC0006000           # Unmapped V=0 page
    mv   a1, t2
    lr.d a1, 0(a0)                # MUST trap mcause=13 (Load Page Fault), NOT 5!
    bne  a1, t2, _fail
    mv   a2, t2
    sc.d a2, t2, 0(a0)            # MUST trap mcause=15 (Store Page Fault), NOT 7!
    bne  a2, t2, _fail

    # Flush TLB cleanly before U-mode TRT test and return to M-mode via ecall
    sfence.vma zero, zero
    ecall                         # trap #38 (mcause=9)

_after_s_mode:
    li   t4, 38
    bne  s11, t4, _fail

    # === 3. Enter U-mode (MPP=0) with Sv39 active & cold DTLB ===
    la   t0, pt_l2
    li   t1, ((0x80000000 >> 12) << 10) | 0xDF   # Switch L2[2] to U=1 for U-mode exec
    sd   t1, 16(t0)
    sfence.vma zero, zero
    li   t0, 0
    csrw mstatus, t0
    la   t0, _u_mode_entry
    csrw mepc, t0
    mret

_u_mode_entry:
    li   t2, 0xdeadbeef12345678
    # U-mode DTLB miss -> TRT on UART VA
    li   a0, 0xC0001000
    mv   a1, t2
    lr.w a1, 0(a0)                # mcause=5
    bne  a1, t2, _fail
    mv   a2, t2
    sc.w a2, t2, 0(a0)            # DTLB hit -> mcause=7
    bne  a2, t2, _fail
    # U-mode RO & unmapped page priority (15 / 13)
    li   a0, 0xC0005000
    mv   a1, t2
    sc.d a1, t2, 0(a0)            # mcause=15
    bne  a1, t2, _fail
    li   a0, 0xC0006000
    mv   a2, t2
    lr.d a2, 0(a0)                # mcause=13
    bne  a2, t2, _fail
    ecall                         # trap #43 (mcause=8)

_after_u_mode:
    li   t4, 43
    bne  s11, t4, _fail
    csrw satp, zero
    sfence.vma zero, zero

    # === 4. Speculative Reservation Preservation (in Sail 0.16 lockstep) ===
    # Active DRAM LR.D -> cold forward branch (mispredicted not-taken) over faulting
    # device LR.D/SC.D -> correct target executes matching DRAM SC.D -> rd MUST == 0!
    la   s3, dram_res_line
    li   t0, 0xCAFEBABE00000001
    sd   t0, 0(s3)
    li   s4, 0x02004000
    li   s5, 0x10000000
    li   t1, 0x123456789abcdef0
    li   t2, 13
    lr.d t3, 0(s3)                # Establish active DRAM reservation
    divu t4, t1, t2               # Slow divider widens speculative window
    divu t5, t4, t2
    bnez t5, _spec_taken          # Cold forward branch -> speculatively enters wrong path below!
    # Wrong-path faulting device LR/SC (MUST NOT execute or clobber reservation!)
    lr.d t6, 0(s4)
    sc.d t6, t1, 0(s4)
    sc.w t6, t1, 0(s5)
_spec_taken:
    li   t6, 0xCAFEBABE00000002
    sc.d a0, t6, 0(s3)            # Matching DRAM SC.D MUST succeed (a0 == 0)!
    bnez a0, _fail
    ld   a1, 0(s3)
    bne  a1, t6, _fail

    # === 5. Final CLINT mtimecmp readback: prove ZERO physical MMIO corruption ===
    ld   a2, 0(s0)
    bne  a2, s1, _fail
    li   t4, 43
    bne  s11, t4, _fail

    HTIF_EXIT 0

_fail:
    HTIF_EXIT 1

.align 4
_trap_handler:
    addi s11, s11, 1
    csrr t5, mcause
    li   t6, 9                    # S-mode ecall -> return to _after_s_mode in M-mode
    beq  t5, t6, _ret_from_s
    li   t6, 8                    # U-mode ecall -> return to _after_u_mode in M-mode
    beq  t5, t6, _ret_from_u
    # Only expected trap causes: 5, 7, 13, 15 (Sail 0.16 verifies exact cause & mtval 1-to-1!)
    li   t6, 5
    beq  t5, t6, _adv
    li   t6, 7
    beq  t5, t6, _adv
    li   t6, 13
    beq  t5, t6, _adv
    li   t6, 15
    beq  t5, t6, _adv
    j    _fail
_adv:
    csrr t5, mtval                # Observe mtval in GPR so Sail lockstep checks exact VA!
    csrr t6, mepc
    addi t6, t6, 4
    csrw mepc, t6
    mret

_ret_from_s:
    li   t5, (3 << 11)
    csrw mstatus, t5
    la   t5, _after_s_mode
    csrw mepc, t5
    mret

_ret_from_u:
    li   t5, (3 << 11)
    csrw mstatus, t5
    la   t5, _after_u_mode
    csrw mepc, t5
    mret

.section .data
.balign 4096
pt_l2:           .space 4096
.balign 4096
pt_l1:           .space 4096
.balign 4096
pt_l0:           .space 4096
.balign 64
dram_scratch:    .quad 0x1111222233334444, 0x5555666677778888
.balign 64
dram_res_line:   .quad 0
"""


def run_part_a_sail_cosim() -> dict:
    print("=== [Part A] Sail 0.16 Differential Lockstep (Aligned Non-DRAM LR/SC + Speculative Res) ===")
    t0 = time.monotonic()
    work = BUILD_DIR / "part_a"
    work.mkdir(parents=True, exist_ok=True)
    ld_path = work / "link.ld"
    ld_path.write_text(base.LINKER_SCRIPT, encoding="utf-8")

    tb_exe = build_mmio_cosim_tb()
    name = "issue38_lrsc_pma_sail"
    asm_path = work / f"{name}.S"
    elf_path = work / f"{name}.elf"
    asm_path.write_text(PART_A_ASM, encoding="utf-8")

    gcc_cmd = [
        "riscv64-unknown-elf-gcc",
        "-march=rv64imafdc_zicsr_zifencei",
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
        raise RuntimeError(f"GCC failed for Part A:\n{res.stdout}\n{res.stderr}")

    htif_pc = base.get_symbol_address(elf_path, "_htif_halt")
    segs = base.parse_elf_segments(elf_path, work, name)

    sail_log_path = work / f"{name}.sail.log"
    sail_cmd = [
        str(base.SAIL_BIN),
        "--config", str(SAIL_CFG),
        "--trace-instr",
        "--trace-arch-regs",
        "--trace-csr",
        "--trace-exception",
        "--trace-output", str(sail_log_path),
        str(elf_path),
    ]
    sail_res = subprocess.run(sail_cmd, cwd=ROOT, capture_output=True, text=True, timeout=60)
    if sail_res.returncode != 0 or "SUCCESS" not in (sail_res.stdout + sail_res.stderr):
        raise RuntimeError(f"Sail 0.16 failed on Part A (rc={sail_res.returncode}):\n{sail_res.stdout}\n{sail_res.stderr}")

    fur_trace_path = work / f"{name}.fursoy.jsonl"
    tb_cmd = [
        str(tb_exe),
        "--trace-out", str(fur_trace_path),
        "--htif-pc", f"{htif_pc:x}",
        "--max-cycles", "250000",
    ]
    for paddr, seg_path in segs:
        tb_cmd.extend(["--seg", f"{paddr:x}:{seg_path}"])
    tb_res = subprocess.run(tb_cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
    print(tb_res.stdout.strip())
    if tb_res.stderr.strip():
        print(tb_res.stderr.strip(), file=sys.stderr)

    m_mmio = re.search(r"mmio_txns=(\d+)\s+mtimecmp=(0x[0-9a-fA-F]+)", tb_res.stdout)
    mmio_txns = int(m_mmio.group(1)) if m_mmio else -1
    mtimecmp_val = m_mmio.group(2) if m_mmio else "unknown"

    sail_steps = base.parse_sail_trace(sail_log_path.read_text(encoding="utf-8"))
    fur_events = [
        json.loads(line)
        for line in fur_trace_path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ] if fur_trace_path.exists() else []
    try:
        summary = base.compare_traces(name, sail_steps, fur_events)
    except RuntimeError as exc:
        summary = {
            "sail_steps": len(sail_steps),
            "gprs_checked": 0,
            "traps_checked": 0,
            "matched": False,
            "mismatches": [str(exc)],
        }
    matched = bool(summary["matched"]) and (tb_res.returncode == 0) and (mmio_txns == 3) and (mtimecmp_val.lower() == "0x1122334455667788")
    # Note: exact 3 legitimate MMIO txns = 1 initial SD + 1 S-mode DTLB-priming LD + 1 final readback LD
    if matched:
        print(
            f"  [PASS] Part A Sail 0.16 lockstep: {summary['sail_steps']} instructions matched 1-to-1 "
            f"(GPR={summary['gprs_checked']}, Traps={summary['traps_checked']}, mmio_txns={mmio_txns} [exact 3], "
            f"mtimecmp={mtimecmp_val}, 0 mismatches)"
        )
    else:
        first_err = summary["mismatches"][0] if summary["mismatches"] else f"rc={tb_res.returncode} mmio_txns={mmio_txns} mtimecmp={mtimecmp_val}"
        print(f"  [FAIL] Part A Sail 0.16 lockstep: {first_err}")

    return {
        "status": "PASS" if matched else "FAIL",
        "sail_steps": summary["sail_steps"],
        "gprs_checked": summary["gprs_checked"],
        "traps_checked": summary["traps_checked"],
        "mismatches_count": len(summary["mismatches"]),
        "first_mismatch": summary["mismatches"][0] if summary["mismatches"] else None,
        "mmio_txns": mmio_txns,
        "expected_legit_mmio_txns": 3,
        "final_mtimecmp": mtimecmp_val,
        "tb_returncode": tb_res.returncode,
        "elapsed_seconds": round(time.monotonic() - t0, 2),
    }


# =============================================================================
# PART B1: N=2 SMP fursoy_s2_soc (Misaligned 4/6 > 13/15 > 5/7 + Real CLINT/PLIC + SWMR)
# =============================================================================
PART_B_START_ASM = r"""
    .option norvc
    .option norelax

    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrr a0, mhartid
    li   t0, 2
    bgeu a0, t0, _hang

    addi t1, a0, 1
    slli t1, t1, 14
    li   t2, 0x80400000
    add  sp, t2, t1

    csrw mie, zero
    csrci mstatus, 8
    la   t0, _trap_vec
    csrw mtvec, t0

    /* Open PMP all-memory RWX */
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
    addi sp, sp, -32
    sd   t0, 0(sp)
    sd   t1, 8(sp)
    sd   t2, 16(sp)
    sd   t3, 24(sp)

    csrr t0, mcause
    li   t1, 9
    beq  t0, t1, _handle_secall

    /* Record trap per-hart into g_last_cause[hart], g_last_tval[hart], g_trap_cnt[hart] */
    csrr t2, mhartid
    slli t2, t2, 3
    la   t3, g_last_cause
    add  t3, t3, t2
    sd   t0, 0(t3)

    csrr t0, mtval
    la   t3, g_last_tval
    add  t3, t3, t2
    sd   t0, 0(t3)

    la   t3, g_trap_cnt
    add  t3, t3, t2
    ld   t0, 0(t3)
    addi t0, t0, 1
    sd   t0, 0(t3)

    csrr t0, mepc
    addi t0, t0, 4
    csrw mepc, t0

    ld   t0, 0(sp)
    ld   t1, 8(sp)
    ld   t2, 16(sp)
    ld   t3, 24(sp)
    addi sp, sp, 32
    mret

_handle_secall:
    ld   t0, 0(sp)
    ld   t1, 8(sp)
    ld   t2, 16(sp)
    ld   t3, 24(sp)
    addi sp, sp, 32
    li   t0, (3 << 11)
    csrs mstatus, t0
    csrw mepc, s2
    mret

    .globl enter_smode_call
enter_smode_call:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   s0, 8(sp)
    sd   s1, 16(sp)
    sd   s2, 24(sp)
    la   s2, _smode_ret
    csrr t0, mstatus
    li   t1, ~(3 << 11)
    and  t0, t0, t1
    li   t1, (1 << 11) | (1 << 18)   /* MPP=S, SUM=1 */
    or   t0, t0, t1
    csrw mstatus, t0
    csrw mepc, a0
    mv   a0, a1
    la   ra, _smode_ecall_trampoline
    mret
_smode_ecall_trampoline:
    ecall
_smode_ret:
    ld   ra, 0(sp)
    ld   s0, 8(sp)
    ld   s1, 16(sp)
    ld   s2, 24(sp)
    addi sp, sp, 32
    ret
"""

PART_B1_C = r"""
#include <stdint.h>

#define UART_THR         0x10000000ULL
#define CLINT_MTIMECMP1  0x02004008ULL
#define PLIC_PRIO3       0x0C00000CULL
#define BOOT_ROM         0x00001000ULL
#define UNMAP_HOLE       0x20000000ULL

#define PT_L2_PA         0x80500000ULL
#define PT_L1_PA         0x80501000ULL
#define PT_L0_PA         0x80502000ULL

#define VA_CLINT_RW      0xC0000000ULL
#define VA_CLINT_RO      0xC0001000ULL
#define VA_UNMAPPED      0xC0002000ULL

volatile uint64_t g_last_cause[2] = {0, 0};
volatile uint64_t g_last_tval[2]  = {0, 0};
volatile uint64_t g_trap_cnt[2]   = {0, 0};

static volatile uint64_t g_phase __attribute__((aligned(64))) = 0;
static volatile uint64_t g_h1_done __attribute__((aligned(64))) = 0;
static volatile uint64_t g_lrsc_cnt __attribute__((aligned(64))) = 0;
static volatile uint64_t g_amo_cnt __attribute__((aligned(64))) = 0;

extern uint64_t enter_smode_call(uint64_t (*fn)(uint64_t), uint64_t arg0);

static inline void uart_putc(char c) { *(volatile uint8_t *)UART_THR = (uint8_t)c; }
static void uart_puts(const char *s) { while (*s) uart_putc(*s++); }
static void uart_hex(uint64_t v) {
    uart_puts("0x");
    for (int i = 60; i >= 0; i -= 4) {
        uint64_t d = (v >> i) & 0xFULL;
        uart_putc((char)(d < 10 ? ('0' + d) : ('a' + d - 10)));
    }
}

static void fail(const char *tag, uint64_t a, uint64_t b) {
    uart_puts("[FAIL] "); uart_puts(tag);
    uart_puts(" a="); uart_hex(a);
    uart_puts(" b="); uart_hex(b);
    uart_puts("\n[LITMUS_FAIL]\n");
    while (1) asm volatile("wfi");
}

static void check_lrw(uint64_t hid, uint64_t addr, uint64_t exp_cause) {
    uint64_t before = g_trap_cnt[hid];
    uint64_t rd = 0xDEAD0001ULL;
    asm volatile("lr.w %0, (%1)" : "+r"(rd) : "r"(addr) : "memory");
    if (g_trap_cnt[hid] != before + 1 || g_last_cause[hid] != exp_cause || g_last_tval[hid] != addr || rd != 0xDEAD0001ULL) {
        fail("LRW_TRAP", (g_last_cause[hid] << 32) | (g_trap_cnt[hid] - before), addr);
    }
}

static void check_lrd(uint64_t hid, uint64_t addr, uint64_t exp_cause) {
    uint64_t before = g_trap_cnt[hid];
    uint64_t rd = 0xDEAD0002ULL;
    asm volatile("lr.d %0, (%1)" : "+r"(rd) : "r"(addr) : "memory");
    if (g_trap_cnt[hid] != before + 1 || g_last_cause[hid] != exp_cause || g_last_tval[hid] != addr || rd != 0xDEAD0002ULL) {
        fail("LRD_TRAP", (g_last_cause[hid] << 32) | (g_trap_cnt[hid] - before), addr);
    }
}

static void check_scw(uint64_t hid, uint64_t addr, uint64_t exp_cause) {
    uint64_t before = g_trap_cnt[hid];
    uint64_t rd = 0xDEAD0003ULL;
    uint64_t wv = 0xBAD0BEEFULL;
    asm volatile("sc.w %0, %2, (%1)" : "+r"(rd) : "r"(addr), "r"(wv) : "memory");
    if (g_trap_cnt[hid] != before + 1 || g_last_cause[hid] != exp_cause || g_last_tval[hid] != addr || rd != 0xDEAD0003ULL) {
        fail("SCW_TRAP", (g_last_cause[hid] << 32) | (g_trap_cnt[hid] - before), addr);
    }
}

static void check_scd(uint64_t hid, uint64_t addr, uint64_t exp_cause) {
    uint64_t before = g_trap_cnt[hid];
    uint64_t rd = 0xDEAD0004ULL;
    uint64_t wv = 0xBAD0CAFE12345678ULL;
    asm volatile("sc.d %0, %2, (%1)" : "+r"(rd) : "r"(addr), "r"(wv) : "memory");
    if (g_trap_cnt[hid] != before + 1 || g_last_cause[hid] != exp_cause || g_last_tval[hid] != addr || rd != 0xDEAD0004ULL) {
        fail("SCD_TRAP", (g_last_cause[hid] << 32) | (g_trap_cnt[hid] - before), addr);
    }
}

static uint64_t smode_priority_check(uint64_t arg) {
    (void)arg;
    /* 1. Misaligned on UNMAPPED Sv39 page: 4/6 MUST beat 13/15 (and 5/7)! */
    check_lrw(0, VA_UNMAPPED + 2ULL, 4);
    check_scw(0, VA_UNMAPPED + 2ULL, 6);
    check_lrd(0, VA_UNMAPPED + 4ULL, 4);
    check_scd(0, VA_UNMAPPED + 4ULL, 6);

    /* 2. Misaligned on RO device page: 4/6 MUST beat 15/5! */
    check_lrd(0, VA_CLINT_RO + 4ULL, 4);
    check_scd(0, VA_CLINT_RO + 4ULL, 6);

    /* 3. Aligned on UNMAPPED & RO device page: 13/15 MUST beat 5/7! */
    check_lrd(0, VA_UNMAPPED, 13);
    check_scd(0, VA_UNMAPPED, 15);
    check_scd(0, VA_CLINT_RO, 15);

    /* 4. Aligned on RW device page: PMA RsrvNone -> 5/7! */
    check_lrd(0, VA_CLINT_RW + 8ULL, 5);
    check_scd(0, VA_CLINT_RW + 8ULL, 7);

    return 0;
}

static void setup_sv39(void) {
    uint64_t *l2 = (uint64_t *)PT_L2_PA;
    uint64_t *l1 = (uint64_t *)PT_L1_PA;
    uint64_t *l0 = (uint64_t *)PT_L0_PA;
    for (int i = 0; i < 512; i++) { l2[i] = 0; l1[i] = 0; l0[i] = 0; }
    l2[2] = ((0x80000000ULL >> 12) << 10) | 0xCFULL; /* 1 GiB identity (U=0 for S-mode exec) */
    l2[3] = ((PT_L1_PA >> 12) << 10) | 0x01ULL;      /* 0xC000_0000 */
    l1[0] = ((PT_L0_PA >> 12) << 10) | 0x01ULL;
    l0[0] = ((0x02004000ULL >> 12) << 10) | 0xD7ULL; /* VA_CLINT_RW */
    l0[1] = ((0x02004000ULL >> 12) << 10) | 0xD3ULL; /* VA_CLINT_RO */
    l0[2] = 0ULL;                                    /* VA_UNMAPPED */
    uint64_t satp = (8ULL << 60) | (PT_L2_PA >> 12);
    asm volatile("csrw satp, %0; sfence.vma zero, zero" :: "r"(satp) : "memory");
}

static void smp_worker(uint64_t hid) {
    for (int i = 0; i < 200; i++) {
        /* 1. Shared DRAM LR.D/SC.D increment */
        uint64_t tmp, sc_res;
        do {
            asm volatile("lr.d %0, (%1)" : "=r"(tmp) : "r"(&g_lrsc_cnt) : "memory");
            asm volatile("sc.d %0, %2, (%1)" : "=r"(sc_res) : "r"(&g_lrsc_cnt), "r"(tmp + 1ULL) : "memory");
        } while (sc_res != 0);

        /* 2. Shared DRAM AMOADD.D increment */
        uint64_t old;
        asm volatile("amoadd.d %0, %2, (%1)" : "=r"(old) : "r"(&g_amo_cnt), "r"(1ULL) : "memory");

        /* 3. Interleave trapping non-DRAM LR/SC & unreserved device SC */
        if ((i & 7) == 0) {
            check_scd(hid, CLINT_MTIMECMP1, 7);
            check_lrd(hid, CLINT_MTIMECMP1, 5);
        } else if ((i & 7) == 2) {
            check_scw(hid, PLIC_PRIO3, 7);
            check_lrw(hid, PLIC_PRIO3, 5);
        } else if ((i & 7) == 4) {
            check_lrd(hid, BOOT_ROM, 5);
            check_scd(hid, UNMAP_HOLE, 7);
        }
    }
}

void main_hart(uint64_t hid) {
    const uint64_t SENTINEL_MTIMECMP = 0x55AA123456789ABCULL;
    const uint32_t SENTINEL_PLIC     = 5U;

    if (hid == 0) {
        /* Initialize real CLINT mtimecmp1 & PLIC prio3 sentinels */
        *(volatile uint64_t *)CLINT_MTIMECMP1 = SENTINEL_MTIMECMP;
        *(volatile uint32_t *)PLIC_PRIO3      = SENTINEL_PLIC;
        asm volatile("fence iorw, iorw" ::: "memory");

        /* B1a: M-mode bare misaligned device LR/SC (mcause=4/6 > 5/7) */
        check_lrw(0, CLINT_MTIMECMP1 + 2ULL, 4);
        check_scw(0, CLINT_MTIMECMP1 + 2ULL, 6);
        check_lrd(0, CLINT_MTIMECMP1 + 4ULL, 4);
        check_scd(0, CLINT_MTIMECMP1 + 4ULL, 6);
        check_lrw(0, PLIC_PRIO3 + 2ULL, 4);
        check_scw(0, PLIC_PRIO3 + 2ULL, 6);
        /* B1b: M-mode aligned device LR/SC -> 5/7 */
        check_scd(0, CLINT_MTIMECMP1, 7);
        check_lrd(0, CLINT_MTIMECMP1, 5);
        check_scw(0, PLIC_PRIO3, 7);
        check_lrw(0, PLIC_PRIO3, 5);
        uart_puts("[B1_MMODE_MISALIGN_AND_ALIGNED_PASS]\n");

        /* B1c: Sv39 priority chain 4/6 > 13/15 > 5/7 */
        setup_sv39();
        enter_smode_call(smode_priority_check, 0);
        asm volatile("csrw satp, zero; sfence.vma zero, zero" ::: "memory");
        uart_puts("[B1_SV39_PRIORITY_4_6_13_15_5_7_PASS]\n");

        /* B1d: N=2 SMP concurrent DRAM LR/SC + AMO + trapping device LR/SC */
        g_phase = 1;
        asm volatile("fence rw, w" ::: "memory");
        smp_worker(0);
        while (g_h1_done == 0) {}
        asm volatile("fence r, rw" ::: "memory");

        if (g_lrsc_cnt != 400ULL) fail("SMP_LRSC_CNT", g_lrsc_cnt, 400ULL);
        if (g_amo_cnt  != 400ULL) fail("SMP_AMO_CNT",  g_amo_cnt,  400ULL);

        /* Verify ZERO physical device corruption on real CLINT & PLIC */
        uint64_t got_mcmp = *(volatile uint64_t *)CLINT_MTIMECMP1;
        uint32_t got_plic = *(volatile uint32_t *)PLIC_PRIO3;
        if (got_mcmp != SENTINEL_MTIMECMP) fail("CLINT_CORRUPT", got_mcmp, SENTINEL_MTIMECMP);
        if (got_plic != SENTINEL_PLIC)     fail("PLIC_CORRUPT",  got_plic, SENTINEL_PLIC);

        uart_puts("[B1_SMP_AND_MMIO_INTACT_PASS]\n");
        uart_puts("[ALL_PASS]\n");
        uart_puts("[LITMUS_ALL_PASS]\n");
    } else {
        while (g_phase == 0) {}
        asm volatile("fence r, rw" ::: "memory");
        smp_worker(1);
        asm volatile("fence rw, w" ::: "memory");
        g_h1_done = 1;
    }
    while (1) asm volatile("wfi");
}
"""

# =============================================================================
# PART B2: 2 GiB (-GDRAM_SIZE=64'h80000000) Upper-DRAM LR/SC vs OOB 5/7
# =============================================================================
PART_B2_C = r"""
#include <stdint.h>

#define UART_THR         0x10000000ULL
#define UPPER_DRAM_PA    0xF0000000ULL
#define TOP_DRAM_PA      0xFFFFFFC0ULL
#define OOB_BELOW_PA     0x7FFFFFC0ULL
#define OOB_ABOVE_PA     0x100000000ULL

volatile uint64_t g_last_cause[2] = {0, 0};
volatile uint64_t g_last_tval[2]  = {0, 0};
volatile uint64_t g_trap_cnt[2]   = {0, 0};

static inline void uart_putc(char c) { *(volatile uint8_t *)UART_THR = (uint8_t)c; }
static void uart_puts(const char *s) { while (*s) uart_putc(*s++); }
static void uart_hex(uint64_t v) {
    uart_puts("0x");
    for (int i = 60; i >= 0; i -= 4) {
        uint64_t d = (v >> i) & 0xFULL;
        uart_putc((char)(d < 10 ? ('0' + d) : ('a' + d - 10)));
    }
}

static void fail(const char *tag, uint64_t a, uint64_t b) {
    uart_puts("[FAIL] "); uart_puts(tag);
    uart_puts(" a="); uart_hex(a);
    uart_puts(" b="); uart_hex(b);
    uart_puts("\n");
    while (1) asm volatile("wfi");
}

static void expect_trap(uint64_t addr, int is_sc, int is_d, uint64_t exp_cause) {
    uint64_t before = g_trap_cnt[0];
    uint64_t rd = 0xDEADCAFE12340000ULL;
    uint64_t wv = 0xBAD0F00DULL;
    if (!is_sc && !is_d)      asm volatile("lr.w %0, (%1)" : "+r"(rd) : "r"(addr) : "memory");
    else if (!is_sc && is_d)  asm volatile("lr.d %0, (%1)" : "+r"(rd) : "r"(addr) : "memory");
    else if (is_sc && !is_d)  asm volatile("sc.w %0, %2, (%1)" : "+r"(rd) : "r"(addr), "r"(wv) : "memory");
    else                      asm volatile("sc.d %0, %2, (%1)" : "+r"(rd) : "r"(addr), "r"(wv) : "memory");

    if (g_trap_cnt[0] != before + 1 || g_last_cause[0] != exp_cause || g_last_tval[0] != addr || rd != 0xDEADCAFE12340000ULL) {
        fail("B2_OOB_TRAP", (g_last_cause[0] << 32) | (g_trap_cnt[0] - before), addr);
    }
}

void main_hart(uint64_t hid) {
    if (hid != 0) {
        while (1) asm volatile("wfi");
    }

    /* 1. Upper-DRAM 0xF000_0000 & Top-of-DRAM 0xFFFF_FFC0: LR/SC MUST succeed! */
    volatile uint64_t *p_up  = (volatile uint64_t *)UPPER_DRAM_PA;
    volatile uint64_t *p_top = (volatile uint64_t *)TOP_DRAM_PA;
    *p_up  = 0x1111222233334444ULL;
    *p_top = 0xAAAABBBBCCCCDDDDULL;

    uint64_t v = 0, sc_res = 1;
    asm volatile("lr.d %0, (%1)" : "=r"(v) : "r"(p_up) : "memory");
    if (v != 0x1111222233334444ULL) fail("B2_UP_LRD_VAL", v, 0x1111222233334444ULL);
    asm volatile("sc.d %0, %2, (%1)" : "=r"(sc_res) : "r"(p_up), "r"(0x5555666677778888ULL) : "memory");
    if (sc_res != 0 || *p_up != 0x5555666677778888ULL) fail("B2_UP_SCD", sc_res, *p_up);

    uint32_t vw = 0;
    asm volatile("lr.w %0, (%1)" : "=r"(vw) : "r"(p_top) : "memory");
    if (vw != 0xCCCCDDDDU) fail("B2_TOP_LRW_VAL", vw, 0xCCCCDDDDU);
    asm volatile("sc.w %0, %2, (%1)" : "=r"(sc_res) : "r"(p_top), "r"(0x12345678U) : "memory");
    if (sc_res != 0 || (*(volatile uint32_t *)p_top) != 0x12345678U) fail("B2_TOP_SCW", sc_res, *(volatile uint32_t *)p_top);

    asm volatile("lr.d %0, (%1)" : "=r"(v) : "r"(p_top) : "memory");
    asm volatile("sc.d %0, %2, (%1)" : "=r"(sc_res) : "r"(p_top), "r"(0x9988776655443322ULL) : "memory");
    if (sc_res != 0 || *p_top != 0x9988776655443322ULL) fail("B2_TOP_SCD", sc_res, *p_top);

    uart_puts("[B2_UPPER_DRAM_LRSC_PASS]\n");

    /* 2. OOB boundaries 0x7FFF_FFC0 & 0x1_0000_0000: LR/SC MUST trap mcause=5/7! */
    expect_trap(OOB_BELOW_PA, 0, 0, 5);
    expect_trap(OOB_BELOW_PA, 0, 1, 5);
    expect_trap(OOB_BELOW_PA, 1, 0, 7);
    expect_trap(OOB_BELOW_PA, 1, 1, 7);

    expect_trap(OOB_ABOVE_PA, 0, 0, 5);
    expect_trap(OOB_ABOVE_PA, 0, 1, 5);
    expect_trap(OOB_ABOVE_PA, 1, 0, 7);
    expect_trap(OOB_ABOVE_PA, 1, 1, 7);

    uart_puts("[B2_OOB_2G_LRSC_TRAPS_PASS]\n");
    uart_puts("[ISSUE38_2G_PASS]\n");
    while (1) asm volatile("wfi");
}
"""

TB_2G_CPP = r"""
#include <array>
#include <cstdint>
#include <cstring>
#include <deque>
#include <fstream>
#include <iostream>
#include <string>
#include <sys/mman.h>
#include <vector>

#include "Vfursoy_s2_soc.h"
#include "verilated.h"
#include "s2_swmr_scoreboard.h"

#ifndef NUM_HARTS
#define NUM_HARTS 2
#endif

static constexpr uint64_t RAM_BASE = 0x80000000ULL;
static constexpr uint64_t RAM_SIZE = 0x80000000ULL;

struct DRAMRd { uint64_t la; uint8_t h, mid, tag; uint64_t rdy; };
struct DRAMWr { uint8_t h; uint64_t rdy; };

static uint64_t get64(const std::vector<uint8_t> &b, size_t o) {
    uint64_t v = 0; for (int i = 0; i < 8; i++) v |= uint64_t(b[o + i]) << (8 * i); return v;
}
static uint32_t get32(const std::vector<uint8_t> &b, size_t o) { return uint32_t(get64(b, o)); }
static uint16_t get16(const std::vector<uint8_t> &b, size_t o) { return uint16_t(b[o] | (uint16_t(b[o + 1]) << 8)); }

static void load_elf(const char *path, uint8_t *ram) {
    std::ifstream f(path, std::ios::binary);
    std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), {});
    uint64_t phoff = get64(b, 32);
    uint16_t entsz = get16(b, 54), count = get16(b, 56);
    for (unsigned i = 0; i < count; i++) {
        size_t o = phoff + i * entsz;
        if (get32(b, o) != 1) continue;
        uint64_t fo = get64(b, o + 8), pa = get64(b, o + 24), fs = get64(b, o + 32);
        std::memcpy(ram + (pa - RAM_BASE), &b[fo], fs);
    }
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    const char *elf = argv[1];
    uint64_t max_cycles = (argc >= 3) ? std::stoull(argv[2]) : 150000ULL;
    uint8_t *ram = static_cast<uint8_t *>(mmap(nullptr, RAM_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0));
    load_elf(elf, ram);

    Vfursoy_s2_soc dut;
    S2SwmrScoreboard<NUM_HARTS> sb;
    sb.bind(dut.rootp);

    dut.clk_i = 0; dut.rst_i = 1; dut.frontend_en_i = 1;
    dut.irq_sources_i = 0; dut.irq_external_i = 0;
    dut.dram_req_ready_i = 1; dut.dram_rd_rsp_valid_i = 0; dut.dram_wr_rsp_valid_i = 0;
    dut.blk_req_ready_i = 1; dut.blk_rsp_valid_i = 0;
    dut.eval();
    for (int r = 0; r < 10; r++) { dut.clk_i = 1; dut.eval(); dut.clk_i = 0; dut.eval(); }
    dut.rst_i = 0;

    std::deque<DRAMRd> rd_q;
    std::deque<DRAMWr> wr_q;
    uint64_t cycles = 0, oob_leaks = 0, high_txns = 0;
    bool sb_ok = true, seen_pass = false, seen_fail = false;
    std::string line;

    while (cycles < max_cycles) {
        dut.clk_i = 0;
        bool drive_rd = !rd_q.empty() && rd_q.front().rdy <= cycles;
        bool drive_wr = !wr_q.empty() && wr_q.front().rdy <= cycles;
        dut.dram_rd_rsp_valid_i = drive_rd ? 1 : 0;
        dut.dram_rd_rsp_error_i = 0;
        if (drive_rd) {
            auto &r = rd_q.front();
            dut.dram_rd_rsp_hart_i = r.h; dut.dram_rd_rsp_mid_i = r.mid; dut.dram_rd_rsp_tag_i = r.tag;
            uint64_t pa = r.la << 6;
            if (pa >= RAM_BASE && pa + 64 <= RAM_BASE + RAM_SIZE) std::memcpy((void *)&dut.dram_rd_rsp_data_i, ram + (pa - RAM_BASE), 64);
            else { std::memset((void *)&dut.dram_rd_rsp_data_i, 0, 64); dut.dram_rd_rsp_error_i = 1; }
        }
        dut.dram_wr_rsp_valid_i = drive_wr ? 1 : 0;
        if (drive_wr) dut.dram_wr_rsp_hart_i = wr_q.front().h;
        dut.eval();

        bool acc_req = dut.dram_req_valid_o && dut.dram_req_ready_i;
        bool is_wr = dut.dram_req_write_o;
        uint64_t la = dut.dram_req_addr_o;
        uint8_t h = dut.dram_req_hart_o, mid = dut.dram_req_mid_o, tag = dut.dram_req_tag_o;
        std::array<uint8_t, 64> wd{};
        if (acc_req && is_wr) std::memcpy(wd.data(), (const void *)&dut.dram_req_wdata_o, 64);
        bool acc_rd = drive_rd && dut.dram_rd_rsp_ready_o;

        dut.clk_i = 1; dut.eval(); cycles++;
        if (!sb.check_cycle(cycles)) { sb_ok = false; break; }
        if (acc_rd) rd_q.pop_front();
        if (drive_wr) wr_q.pop_front();
        if (acc_req) {
            uint64_t pa = la << 6;
            if (pa < RAM_BASE || pa + 64 > RAM_BASE + RAM_SIZE) oob_leaks++;
            else if (pa >= 0x90000000ULL) high_txns++;
            if (is_wr) {
                if (pa >= RAM_BASE && pa + 64 <= RAM_BASE + RAM_SIZE) std::memcpy(ram + (pa - RAM_BASE), wd.data(), 64);
                wr_q.push_back({h, cycles + 2});
            } else {
                rd_q.push_back({la, h, mid, tag, cycles + 4});
            }
        }
        if (dut.uart_tx_valid_o) {
            char c = static_cast<char>(dut.uart_tx_data_o);
            if (c == '\n') {
                std::cout << "[UART] " << line << "\n";
                if (line == "[ISSUE38_2G_PASS]") { seen_pass = true; break; }
                if (line.find("FAIL") != std::string::npos) { seen_fail = true; break; }
                line.clear();
            } else if (c != '\r') line.push_back(c);
        }
    }
    bool ok = seen_pass && !seen_fail && sb_ok && (oob_leaks == 0) && (high_txns > 0) && (sb.stats.swmr_violations == 0);
    std::cout << "[ISSUE38_2G_SUMMARY] pass=" << (ok ? 1 : 0) << " cycles=" << cycles
              << " high_txns=" << high_txns << " oob_leaks=" << oob_leaks
              << " swmr_viol=" << sb.stats.swmr_violations << "\n";
    munmap(ram, RAM_SIZE);
    return ok ? 0 : 1;
}
"""


def compile_bare_elf(work: Path, name: str, c_src: str) -> Path:
    work.mkdir(parents=True, exist_ok=True)
    s_path = work / f"{name}_start.S"
    c_path = work / f"{name}.c"
    elf = work / f"{name}.elf"
    s_path.write_text(PART_B_START_ASM, encoding="utf-8")
    c_path.write_text(c_src, encoding="utf-8")
    res = subprocess.run(
        [
            "riscv64-linux-gnu-gcc", "-march=rv64imafd_zba_zbb_zicsr_zifencei", "-mabi=lp64d",
            "-mcmodel=medany", "-O2", "-nostdlib", "-ffreestanding", "-static", "-Wl,--build-id=none",
            "-T", str(LINK_LD), str(s_path), str(c_path), "-o", str(elf),
        ],
        cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    if res.returncode != 0:
        raise RuntimeError(f"GCC failed for {name}:\n{res.stdout}")
    return elf


def run_part_b1_smp() -> dict:
    print("=== [Part B1] N=2 SMP (Misaligned 4/6 > 13/15 > 5/7 + Real CLINT/PLIC + 100% SWMR) ===")
    t0 = time.monotonic()
    work = BUILD_DIR / "part_b1"
    jobs = get_build_jobs()
    threads = get_verilator_threads()
    soc_mdir, soc_lib, g_objs, _, _ = ensure_soc_lib(num_harts=2, jobs=jobs, threads=threads, smp_coherence_en=1)
    sim_bin = work / "Vs2_issue38_b1"
    work.mkdir(parents=True, exist_ok=True)
    link_verilator_tb(2, LITMUS_TB_CPP, soc_mdir, soc_lib, g_objs, sim_bin, threads)

    elf = compile_bare_elf(work, "issue38_b1_smp", PART_B1_C)
    proc = subprocess.run([str(sim_bin), str(elf), "250000"], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    out = proc.stdout
    for ln in out.splitlines():
        if ln.startswith("[UART]") or "FAIL" in ln or "ASSERTION" in ln or '"cycles"' in ln or '"swmr_violations"' in ln:
            print(f"  [B1] {ln}")
    req = ["[B1_MMODE_MISALIGN_AND_ALIGNED_PASS]", "[B1_SV39_PRIORITY_4_6_13_15_5_7_PASS]", "[B1_SMP_AND_MMIO_INTACT_PASS]", "[ALL_PASS]"]
    tags_ok = all(t in out for t in req) and ("[FAIL]" not in out) and ("ASSERTION FAILED" not in out)
    m_cyc = re.search(r'"cycles"\s*:\s*(\d+)', out)
    m_sb = re.search(r'"sb_ok"\s*:\s*(true|false)', out)
    m_swmr = re.search(r'"swmr_violations"\s*:\s*(\d+)', out)
    cycles = int(m_cyc.group(1)) if m_cyc else 250000
    sb_ok = (m_sb.group(1) == "true") if m_sb else False
    swmr_v = int(m_swmr.group(1)) if m_swmr else -1
    passed = tags_ok and sb_ok and (swmr_v == 0) and (cycles < 250000)
    return {
        "status": "PASS" if passed else "FAIL",
        "cycles": cycles,
        "sb_ok": sb_ok,
        "swmr_violations": swmr_v,
        "tags_ok": tags_ok,
        "fail_lines": [ln for ln in out.splitlines() if "FAIL" in ln or "ASSERTION" in ln][:5],
        "elapsed_seconds": round(time.monotonic() - t0, 2),
    }


def run_part_b2_2g() -> dict:
    print("=== [Part B2] 2 GiB (-GDRAM_SIZE=64'h80000000) Upper-DRAM LR/SC vs OOB 5/7 (100% SWMR) ===")
    t0 = time.monotonic()
    work = BUILD_DIR / "part_b2"
    work.mkdir(parents=True, exist_ok=True)
    elf = compile_bare_elf(work, "issue38_b2_2g", PART_B2_C)

    tb_cpp = work / "tb_2g.cpp"
    tb_cpp.write_text(TB_2G_CPP, encoding="utf-8")
    shared_mdir = ROOT / "build/s4_m4/dram_2g/smp_2g/obj_s2_n2_2g"
    meta_file = shared_mdir / "rtl_sha256.txt"
    cur_sha = compute_rtl_sha256()
    sim_bin = work / "Vfursoy_s2_soc_issue38_2g"
    if not (shared_mdir / "Vfursoy_s2_soc__ALL.a").exists() or (meta_file.exists() and meta_file.read_text().strip() != cur_sha) or (not meta_file.exists() and cur_sha != "464ca0b2dffbb56fef76130a9f5ebbb33da1ff8610eb3782d54e733f09f121bc"):
        shared_mdir.mkdir(parents=True, exist_ok=True)
        jobs = get_build_jobs()
        vcmd = [
            "verilator", "--cc", "--build", "-O3", "-j", str(jobs),
            "--assert", "-Wno-fatal", "-Wno-WIDTH", "-Wno-UNOPTFLAT",
            "--top-module", "fursoy_s2_soc",
            "-GNUM_HARTS=2",
            "-GSMP_COHERENCE_EN=1'b1",
            "-GDRAM_SIZE=64'h80000000",
            f"-I{ROOT / 'rtl'}", f"-I{ROOT / 'rtl/common'}",
            f"-I{ROOT / 'rtl/core'}", f"-I{ROOT / 'rtl/platform'}",
            "-Mdir", str(shared_mdir),
            "-CFLAGS", f"-std=c++17 -O3 -DNUM_HARTS=2 -I{ROOT / 'verification'}",
            str(ROOT / "rtl/platform/fursoy_s2_soc.sv"),
        ]
        res = subprocess.run(vcmd, cwd=ROOT, capture_output=True, text=True)
        if res.returncode != 0:
            raise RuntimeError(f"Verilator 2G build failed:\n{res.stdout}\n{res.stderr}")
        meta_file.write_text(cur_sha + "\n", encoding="utf-8")

    # Link tb_2g.cpp cleanly against shared Vfursoy_s2_soc__ALL.a
    lcmd = [
        "g++", "-std=c++17", "-O3", "-DNUM_HARTS=2",
        f"-I{shared_mdir}", f"-I{ROOT / 'verification'}",
        "-I/usr/share/verilator/include", "-I/usr/share/verilator/include/vltstd",
        str(tb_cpp),
        str(shared_mdir / "Vfursoy_s2_soc__ALL.a"),
        str(shared_mdir / "verilated.o"),
        str(shared_mdir / "verilated_threads.o"),
        "-lpthread", "-latomic",
        "-o", str(sim_bin),
    ]
    lres = subprocess.run(lcmd, cwd=ROOT, capture_output=True, text=True)
    if lres.returncode != 0:
        raise RuntimeError(f"Link 2G TB failed:\n{lres.stdout}\n{lres.stderr}")
    run = subprocess.run([str(sim_bin), str(elf), "150000"], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    for ln in run.stdout.splitlines():
        if ln.startswith("[UART]") or ln.startswith("[ISSUE38_2G") or "FAIL" in ln or "ASSERTION" in ln:
            print(f"  [B2] {ln}")
    m = re.search(r"\[ISSUE38_2G_SUMMARY\] pass=(\d+) cycles=(\d+) high_txns=(\d+) oob_leaks=(\d+) swmr_viol=(\d+)", run.stdout)
    ok = bool(m and int(m.group(1)) == 1 and run.returncode == 0)
    return {
        "status": "PASS" if ok else "FAIL",
        "cycles": int(m.group(2)) if m else 150000,
        "high_txns": int(m.group(3)) if m else 0,
        "oob_leaks": int(m.group(4)) if m else -1,
        "swmr_violations": int(m.group(5)) if m else -1,
        "fail_lines": [ln for ln in run.stdout.splitlines() if "FAIL" in ln or "ASSERTION" in ln][:5],
        "elapsed_seconds": round(time.monotonic() - t0, 2),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Issue #38 Non-DRAM LR/SC PMA RsrvNone Suite")
    ap.add_argument("--out", type=Path, default=BUILD_DIR / "report.json")
    ap.add_argument("--skip-b2", action="store_true", help="Skip 2 GiB B2 build/run")
    args = ap.parse_args()

    t0 = time.monotonic()
    pa = run_part_a_sail_cosim()
    pb1 = run_part_b1_smp()
    pb2 = {"status": "SKIPPED"} if args.skip_b2 else run_part_b2_2g()

    overall = (pa["status"] == "PASS") and (pb1["status"] == "PASS") and (pb2["status"] in ("PASS", "SKIPPED"))
    report = {
        "schema_version": "fursoy.s4.issue38_lrsc_pma.v1",
        "timestamp_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "status": "PASS" if overall else "FAIL",
        "part_a_sail_016_aligned": pa,
        "part_b1_smp_misalign_and_mmio": pb1,
        "part_b2_2gib_dram_vs_oob": pb2,
        "elapsed_seconds": round(time.monotonic() - t0, 2),
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(
        f"[ISSUE #38] OVERALL={report['status']} | PartA={pa['status']} | "
        f"PartB1={pb1['status']} | PartB2={pb2['status']} -> {args.out}"
    )
    return 0 if overall else 1


if __name__ == "__main__":
    raise SystemExit(main())
