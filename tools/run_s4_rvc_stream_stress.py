#!/usr/bin/env python3
"""Fursoy S4-M2 Directed RVC Streaming Aligner, 4-Halfword BPU De-Aliasing,
Symmetric P0/P1 Branch & Speculative Load-Wakeup Sail 0.16 Lockstep Stress Suite.

Exercises every S4-M2 microarchitectural corner case 1-to-1 against sail-riscv v0.16:
  1. s4_rvc_4hw_bpu_dealias: Back-to-back 16-bit branches in the SAME 4B half
     (hw0 cond + hw1 c.j/c.bnez/c.jr; hw2 cond + hw3 c.j/c.bnez/c.jr) with
     alternating T/NT patterns, plus all 4 halfword offsets hw[0..3] in hot loops.
  2. s4_rvc_cross64_and_straddle: 32-bit ALU/LD/ST/BR/JAL/JALR crossing 64B cache-line
     boundaries (PC[5:0]==0x3E) AND intra-line 8B boundaries (PC[2:0]==6), plus c.jr
     returning into PC[2:0]==2 and PC[2:0]==6 (f3_skip_hw0_q + 8-hw f3_buf_q cut-through).
  3. s4_p0p1_dual_br_and_spec_ld: Dense independent & dependent conditional branches
     executing concurrently on Port 0 + Port 1 (older/younger dual mispredict priority)
     paired with L1D hit/miss load-to-ALU-to-branch chains (3-cyc spec M1 load wakeup
     + spec_failed_q kill/replay + same-cycle M2 bypass load retirement).
"""

from __future__ import annotations

import json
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

BUILD_DIR = ROOT / "build/s4_m2/rvc_stream_stress"
REPORT_PATH = BUILD_DIR / "s4_rvc_stream_stress.json"

WORKLOADS: dict[str, str] = {
    "s4_rvc_4hw_bpu_dealias": s1.COMMON_HTIF_MACROS + r"""
.option push
.option rvc
.section .text.init
.globl _start
_start:
    c.li s0, 0              # checksum accumulator
    li   s1, 48             # outer iteration counter
    li   a2, 0x5A3C1967     # deterministic pseudo-random bit pattern

    # ---- Test 1: Same lower 4B half (hw0 cond + hw1 c.j / c.bnez) ----
.balign 64
t1_loop:
    c.andi a0, 1            # toggle a0 from lfsr bit
    c.srli a2, 1
    c.addi s1, -1
    c.mv   a0, a2
    c.andi a0, 1
    c.mv   a1, a2
    c.andi a1, 2
    .balign 8
    # Exactly at hw0 (+0) and hw1 (+2) of an 8B block!
    c.beqz a0, t1_hw0_taken # hw0: alternating T/NT branch
    c.j    t1_hw1_taken     # hw1: unconditional jump right in the same 4B half!
    c.addi s0, 31           # unreachable
t1_hw0_taken:
    c.addi s0, 7
    c.j    t1_join
t1_hw1_taken:
    c.addi s0, 13
t1_join:
    # ---- Test 2: Same upper 4B half (hw2 cond + hw3 c.j) ----
    .balign 8
    c.addi s0, 1            # hw0 (+0)
    c.addi s0, 2            # hw1 (+2)
    c.beqz a1, t2_hw2_taken # hw2 (+4): alternating T/NT branch
    c.j    t2_hw3_taken     # hw3 (+6): unconditional jump in same upper 4B half!
    c.addi s0, 29           # unreachable
t2_hw2_taken:
    c.addi s0, 5
    c.j    t2_join
t2_hw3_taken:
    c.addi s0, 11
t2_join:
    # ---- Test 3: Back-to-back 4 conditional branches across hw0, hw1, hw2, hw3 ----
    c.mv   a3, s1
    c.andi a3, 1
    c.mv   a4, s1
    c.srli a4, 1
    c.andi a4, 1
    c.mv   a5, s1
    c.srli a5, 2
    c.andi a5, 1
    .balign 8
    c.bnez a3, t3_h0        # hw0
    c.bnez a4, t3_h1        # hw1
    c.bnez a5, t3_h2        # hw2
    c.j    t3_h3            # hw3
t3_h0:
    c.addi s0, 1
    c.j    t3_done
t3_h1:
    c.addi s0, 2
    c.j    t3_done
t3_h2:
    c.addi s0, 4
    c.j    t3_done
t3_h3:
    c.addi s0, 8
t3_done:
    # Mix a2 so pattern stays non-trivial
    c.xor  a2, s0
    c.mv   a4, a2
    c.slli a4, 3
    c.xor  a2, a4
    c.bnez s1, t1_loop

    # ---- Test 4: hw0 cond + hw1 c.jr (same 4B half) and hw2 cond + hw3 c.jr ----
    c.li s1, 16
t4_loop:
    la   t1, t4_callee_lo
    c.jalr t1
    la   t1, t4_callee_hi
    c.jalr t1
    c.addi s1, -1
    c.bnez s1, t4_loop

    HTIF_EXIT 0

.balign 8
t4_callee_lo:
    c.andi a0, 1            # wait: use s1[0]
    c.mv   a0, s1
    c.andi a0, 1
    .balign 8
    c.beqz a0, t4_lo_alt    # hw0
    c.jr   ra               # hw1: return right in the same 4B half!
t4_lo_alt:
    c.addi s0, 19
    c.jr   ra

.balign 8
t4_callee_hi:
    c.mv   a0, s1
    c.srli a0, 1
    c.andi a0, 1
    .balign 8
    c.addi s0, 3            # hw0
    c.addi s0, 4            # hw1
    c.beqz a0, t4_hi_alt    # hw2
    c.jr   ra               # hw3: return in same upper 4B half!
t4_hi_alt:
    c.addi s0, 23
    c.jr   ra
.option pop
""",

    "s4_rvc_cross64_and_straddle": s1.COMMON_HTIF_MACROS + r"""
.option push
.option rvc
.section .text.init
.globl _start
_start:
    la   sp, scratch_mem
    c.li s0, 0
    c.li s1, 20

    # ---- Test 1: Chain of 32b ops straddling every 8B boundary AND 64B boundary ----
.balign 64
    c.nop                   # +0
    c.nop                   # +2
    c.nop                   # +4
straddle_loop:
    .option norvc
    addi s0, s0, 1          # +6..+9 (straddles 8B)
    addi s0, s0, 2          # +10..+13
    addi s0, s0, 3          # +14..+17 (straddles 16B)
    sd   s0, 0(sp)          # +18..+21
    ld   t0, 0(sp)          # +22..+25 (straddles 24B)
    add  s0, s0, t0         # +26..+29
    addi s0, s0, 5          # +30..+33 (straddles 32B)
    addi s0, s0, 7          # +34..+37
    addi s0, s0, 11         # +38..+41 (straddles 40B)
    addi s0, s0, 13         # +42..+45
    addi s0, s0, 17         # +46..+49 (straddles 48B)
    addi s0, s0, 19         # +50..+53
    addi s0, s0, 23         # +54..+57 (straddles 56B)
    addi s1, s1, -1         # +58..+61
    bne  s1, zero, straddle_loop  # +62..+65 (0x3E..0x41 CROSSES 64B CACHE LINE!)
    .option rvc

    # ---- Test 2: Return targets landing at PC[2:0] == 2 and PC[2:0] == 6 (f3_skip_hw0_q) ----
    c.li s1, 16
    la   t2, tiny_ret_hw2
    la   t3, tiny_ret_hw6
ret_align_loop:
    .balign 8
    c.jalr t2               # PC+0 (2B) -> ra = PC+2 (hw1!)
    .option norvc
    addi s0, s0, 9          # PC+2..+5 (32b right after hw1 return!)
    .option rvc
    c.jalr t3               # PC+6 (2B) -> ra = PC+8 (hw0)
    .balign 8
    c.nop                   # PC+0
    c.nop                   # PC+2
    c.jalr t2               # PC+4 -> ra = PC+6 (hw3! 32b straddling next!)
    .option norvc
    addi s0, s0, 15         # PC+6..+9 (straddles 8B right at return target!)
    .option rvc
    c.addi s1, -1
    c.bnez s1, ret_align_loop

    # ---- Test 3: Cross-64B-line JAL and JALR calls back-to-back ----
    c.li s1, 12
    la   t4, cross_callee
    c.j  cross_jal_entry
.balign 64
cross_jal_entry:
    c.addi s1, -1
    c.beqz s1, cross_done
    .rept 29
    c.nop
    .endr
    .option norvc
    jalr ra, 0(t4)          # 0x3E..0x41 cross-64B JALR!
    .option rvc
    c.addi s0, 5
    .balign 64
    .rept 31
    c.nop
    .endr
    .option norvc
    jal  zero, cross_jal_entry  # 0x3E..0x41 cross-64B JAL!
    .option rvc

cross_done:
    HTIF_EXIT 0

.balign 8
    c.nop                   # force tiny_ret_hw2 to PC[2:0] == 2
tiny_ret_hw2:
    c.addi s0, 3
    c.jr   ra

.balign 8
    c.nop
    c.nop
    c.nop                   # force tiny_ret_hw6 to PC[2:0] == 6
tiny_ret_hw6:
    .option norvc
    addi s0, s0, 7          # straddles 8B right at callee entry!
    .option rvc
    c.jr   ra

.balign 64
    .rept 31
    c.nop
    .endr
cross_callee:
    .option norvc
    addi s0, s0, 29         # callee entry itself straddles 64B line at 0x3E!
    .option rvc
    c.jr   ra

.section .data
.balign 64
scratch_mem:
    .zero 256
.option pop
""",

    "s4_p0p1_dual_br_and_spec_ld": s1.COMMON_HTIF_MACROS + r"""
.option push
.option rvc
.section .text.init
.globl _start
_start:
    la   s2, ld_table
    c.li s0, 0
    c.li s1, 0

    # Initialize 64 cache-line-strided entries (forces L1D misses on first pass, L1D hits on second!)
    li   t0, 64
    mv   t1, s2
init_loop:
    sd   t0, 0(t1)
    addi t1, t1, 64
    addi t0, t0, -1
    bnez t0, init_loop

    # Pass 0..2: Exercise L1D misses (spec_failed_q kill/replay) AND L1D hits (3-cyc spec M1 load wakeup)
    # feeding back-to-back independent conditional branches (dual P0/P1 branch execution & dual mispredicts!)
    li   s3, 3
pass_loop:
    li   t0, 64
    mv   t1, s2
    li   t2, 0x13579BDF
body_loop:
    ld   a0, 0(t1)          # L1D miss on pass 0 (spec kill), L1D hit on pass 1-2 (3-cyc spec wake!)
    addi a1, a0, 3          # 1-cyc spec dependent ALU
    xor  a2, a1, t2         # 2-cyc spec dependent ALU chain!
    andi a3, a2, 1          # feeds Branch A
    andi a4, a1, 2          # feeds Branch B (independent, dual-issue on P0 & P1!)
    # Dual independent conditional branches back-to-back (triggers simultaneous P0 + P1 mispredicts!)
    beqz a3, br_a_taken
    addi s0, s0, 5
br_a_taken:
    bnez a4, br_b_taken
    addi s1, s1, 9
br_b_taken:
    # Store-to-load forward + bypass load directly at ROB head
    add  a5, s0, s1
    sd   a5, 8(t1)
    ld   a6, 8(t1)          # SLF hit
    add  s0, s0, a6
    # Update PRNG and stride by 64B (different cache lines)
    slli t3, t2, 7
    xor  t2, t2, t3
    srli t3, t2, 9
    xor  t2, t2, t3
    addi t1, t1, 64
    addi t0, t0, -1
    bnez t0, body_loop

    addi s3, s3, -1
    bnez s3, pass_loop

    # Exercise back-to-back BTB-hit JALs on P0/P1 interleaved with conditional branches
    li   t0, 24
jal_loop:
    c.j  j_mid1
    c.addi s0, 17
j_mid1:
    c.addi s0, 1
    c.j  j_mid2
    c.addi s0, 19
j_mid2:
    c.addi s0, 2
    addi t0, t0, -1
    bnez t0, jal_loop

    HTIF_EXIT 0

.section .data
.balign 64
ld_table:
    .zero 4096
.option pop
""",
}


def main() -> int:
    t0 = time.time()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    rvc.BUILD_DIR = BUILD_DIR
    ld_path = BUILD_DIR / "link.ld"
    ld_path.write_text(s1.LINKER_SCRIPT, encoding="utf-8")

    tb_exe = f25._ensure_verilator_tb()
    results = []
    all_passed = True

    for name, src in WORKLOADS.items():
        print(f"\n[S4-M2 RVC-STREAM-STRESS] Running '{name}'...", flush=True)
        cmp_res = rvc.run_suite(tb_exe, ld_path, name, src, "rv64imafdc_zba_zbb_zicsr_zifencei")
        results.append(cmp_res)
        status = "PASS" if cmp_res["matched"] else "FAIL"
        print(
            f"  [{status}] {name}: steps={cmp_res['sail_steps']} "
            f"gprs={cmp_res['gprs_checked']} fprs={cmp_res['fprs_checked']} "
            f"traps={cmp_res['traps_checked']}",
            flush=True,
        )
        if not cmp_res["matched"]:
            all_passed = False
            for m in cmp_res["mismatches"]:
                print(f"    MISMATCH: {m}", flush=True)

    report = {
        "milestone": "S4-M2",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "passed": all_passed,
        "suites_passed": sum(1 for r in results if r["matched"]),
        "suites_total": len(results),
        "total_steps_verified": sum(r["sail_steps"] for r in results),
        "elapsed_s": round(time.time() - t0, 2),
        "suites": results,
    }
    REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(
        f"\n[S4-M2 RVC-STREAM-STRESS] {report['suites_passed']}/{report['suites_total']} PASS "
        f"({report['total_steps_verified']} steps) in {report['elapsed_s']}s",
        flush=True,
    )
    return 0 if all_passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
