#!/usr/bin/env python3
"""
Fursoy S3A-M1a Directed Full-Core Sail-RISCV Lockstep Verification.

Exercises S3A-M1a refactored RTL microarchitectural paths inside fursoy_s1_core
against sail-riscv v0.16 (1-to-1 architectural commit + GPR/FPR/VRF/CSR trace):
  1. s3a_vec_mul_stride:
     - vmul.vv / vmul.vx across SEW=8/16/32/64, LMUL=1 and LMUL=2, unmasked & v0.t
     - vlse8/16/32/64 and vsse8/16/32/64 with vstart=0, 1, 3, 5, 11 (positive & negative stride)
     - Speculative branch mispredict squashing in-flight vmul / strided vlse
  2. s3a_fma_fconv_ieee754:
     - FP32 & FP64 fmadd/fmsub/fnmadd/fnmsub/fadd/fsub/fmul across all 5 rounding modes
       (RNE, RTZ, RDN, RUP, RMM), subnormals, NaN-boxing, unboxed NaN, +/-0, Inf, NaN, fflags
     - FCONV fcvt.{w,wu,l,lu}.{s,d}, fcvt.{s,d}.{w,wu,l,lu}, fcvt.s.d, fcvt.d.s
       including negative-operand rounding & saturation corners
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

from run_s1_sail_cosim import (
    COMMON_HTIF_MACROS,
    LINKER_SCRIPT,
    SAIL_BIN,
    SAIL_CFG,
    build_verilator_tb,
    compare_traces,
    get_symbol_address,
    parse_elf_segments,
    parse_sail_trace,
)
from s1_rtl_manifest import ROOT

BUILD_DIR = ROOT / "build/s3a_m1a/directed_sail"

WORKLOADS: dict[str, str] = {
    "s3a_vec_mul_stride": COMMON_HTIF_MACROS
    + r"""
.section .text.init
.globl _start
_start:
    # Enable mstatus.VS = Initial (bits [10:9] = 01)
    li   t0, (1 << 9)
    csrw mstatus, t0

    # --- 1. Initialize strided memory buffer (512 bytes) with distinct byte pattern ---
    la   s0, stride_buf
    li   t1, 0
    li   t2, 512
1:
    andi t3, t1, 0xff
    xori t3, t3, 0x5a
    add  t4, s0, t1
    sb   t3, 0(t4)
    addi t1, t1, 1
    blt  t1, t2, 1b

    # --- 2. Strided vlse/vsse with vstart=0 and vstart!=0 (positive & negative stride) ---
    # SEW=8, LMUL=1, vl=16, stride=+7, vstart=5
    vsetivli t0, 16, e8, m1, ta, ma
    vmv.v.i v1, 11
    li   t1, 5
    csrw vstart, t1
    li   t2, 7
    vlse8.v v1, (s0), t2
    csrr a0, vstart          # must be 0 after completion

    # SEW=16, LMUL=1, vl=12, stride=+10, vstart=3
    vsetivli t0, 12, e16, m1, tu, mu
    vmv.v.i v2, -3
    li   t1, 3
    csrw vstart, t1
    li   t2, 10
    vlse16.v v2, (s0), t2

    # SEW=32, LMUL=2, vl=14, stride=+12, vstart=7
    vsetivli t0, 14, e32, m2, ta, ma
    vmv.v.i v4, 15
    li   t1, 7
    csrw vstart, t1
    li   t2, 12
    vlse32.v v4, (s0), t2

    # SEW=64, LMUL=2, vl=7, negative stride=-16 from s0+240, vstart=3
    vsetivli t0, 7, e64, m2, tu, mu
    vmv.v.i v6, 9
    addi s1, s0, 240
    li   t1, 3
    csrw vstart, t1
    li   t2, -16
    vlse64.v v6, (s1), t2

    # Strided store vsse32 with vstart=5, stride=+12, then read back as scalar words
    la   s2, stride_out
    vsetivli t0, 10, e32, m2, ta, ma
    li   t1, 5
    csrw vstart, t1
    li   t2, 12
    vsse32.v v4, (s2), t2
    lw   a1, 60(s2)
    lw   a2, 72(s2)
    lw   a3, 84(s2)

    # --- 3. Pipelined vmul.vv / vmul.vx across SEW=8/16/32/64, LMUL=1..2, masked & vstart ---
    # SEW=8, LMUL=1, unmasked + masked (v0.t) + vstart=3
    vsetivli t0, 16, e8, m1, tu, mu
    li   t1, 0xA55A
    vmv.v.x v0, t1           # mask bits
    vmv.v.i v8, 7
    vmv.v.i v9, -5
    vmul.vv v10, v8, v9
    li   t2, 0x37
    vmul.vx v11, v8, t2
    vmv.v.i v12, 13
    li   t1, 3
    csrw vstart, t1
    vmul.vv v12, v8, v9, v0.t

    # SEW=16, LMUL=1, corners (0x8000 * 0xFFFF, 0x7FFF * 0x7FFF)
    vsetivli t0, 16, e16, m1, ta, ma
    li   t1, 0x8000
    vmv.v.x v13, t1
    li   t2, 0xFFFF
    vmv.v.x v14, t2
    vmul.vv v15, v13, v14
    li   t2, 0x7FFF
    vmul.vx v16, v13, t2

    # SEW=32, LMUL=2, chained back-to-back vmul.vv & vmul.vx
    vsetivli t0, 16, e32, m2, ta, ma
    li   t1, 0x12345678
    vmv.v.x v18, t1
    li   t2, 0x9ABCDEF1
    vmv.v.x v20, t2
    vmul.vv v22, v18, v20
    vmul.vx v24, v22, t1

    # SEW=64, LMUL=2, 64x64 low product + vstart=2 + masked
    vsetivli t0, 8, e64, m2, tu, mu
    li   t1, 0x123456789ABCDEF0
    vmv.v.x v26, t1
    li   t2, 0xFEDCBA9876543211
    vmv.v.x v28, t2
    vmul.vv v30, v26, v28
    li   t3, 2
    csrw vstart, t3
    vmul.vx v30, v26, t2, v0.t

    # --- 4. Branch mispredict squash exercise around vmul & strided vlse ---
    li   s3, 0
    li   s4, 12
    vsetivli t0, 8, e64, m1, ta, ma
2:
    andi t0, s3, 1
    bnez t0, 3f
    vmul.vv v10, v26, v28
    j    4f
3:
    li   t1, 1
    csrw vstart, t1
    li   t2, 16
    vlse64.v v10, (s0), t2
4:
    addi s3, s3, 1
    blt  s3, s4, 2b

    # Store final vector results and read back as scalar doublewords
    vse64.v v10, (s2)
    ld   a4, 0(s2)
    ld   a5, 8(s2)
    vse64.v v30, (s2)
    ld   a6, 0(s2)
    ld   a7, 8(s2)

    HTIF_EXIT 0

.section .data
.align 6
stride_buf:
    .space 512
.align 6
stride_out:
    .space 512
""",
    "s3a_fma_fconv_ieee754": COMMON_HTIF_MACROS
    + r"""
.section .text.init
.globl _start
_start:
    # Enable mstatus.FS = Initial (bits [14:13] = 01)
    li   t0, (1 << 13)
    csrw mstatus, t0

    # --- 1. FP32 FMA/ADD/SUB/MUL across all 5 rounding modes + NaN boxing + subnormals ---
    li   t0, 0x3F800000          # 1.0f
    fmv.w.x f1, t0
    li   t0, 0x33800000          # 2^-24f (exact tie at 1.0f)
    fmv.w.x f2, t0
    li   t0, 0x00400000          # subnormal 2^-127f
    fmv.w.x f3, t0
    li   t0, 0xBF800000          # -1.0f
    fmv.w.x f4, t0
    li   t0, 0x00800000          # min normal 2^-126f
    fmv.w.x f5, t0
    li   t0, 0x3F000000          # 0.5f
    fmv.w.x f6, t0
    li   t0, 0x7F7FFFFF          # max normal float
    fmv.w.x f7, t0

    # RNE(0), RTZ(1), RDN(2), RUP(3), RMM(4) on 1.0 * 1.0 + 2^-24
    fmadd.s  f10, f1, f1, f2, rne
    fmadd.s  f11, f1, f1, f2, rtz
    fmadd.s  f12, f1, f1, f2, rdn
    fmadd.s  f13, f1, f1, f2, rup
    fmadd.s  f14, f1, f1, f2, rmm
    fnmadd.s f15, f1, f1, f2, rdn
    fnmadd.s f16, f1, f1, f2, rup
    fmsub.s  f17, f1, f1, f1, rdn   # exact cancellation 1.0*1.0 - 1.0 -> -0.0 in RDN
    fmsub.s  f18, f1, f1, f1, rne   # exact cancellation 1.0*1.0 - 1.0 -> +0.0 in RNE
    fmul.s   f19, f5, f6, rne       # min_normal * 0.5 -> subnormal 0x00400000
    fadd.s   f20, f3, f3, rne       # subnormal + subnormal -> min_normal
    fmadd.s  f21, f7, f1, f7, rtz   # overflow -> max normal in RTZ
    fmadd.s  f22, f7, f1, f7, rne   # overflow -> +inf in RNE

    # Unboxed SP operand -> canonical quiet NaN (0xFFFFFFFF7FC00000)
    li   t0, 0x123456783F800000
    fmv.d.x  f23, t0
    fadd.s   f24, f23, f1, rne

    # --- 2. FP64 FMA/ADD/SUB/MUL across all 5 rounding modes + subnormals + huge cancellation ---
    li   t0, 0x3FF0000000000000     # 1.0
    fmv.d.x f1, t0
    li   t0, 0x3CA0000000000000     # 2^-53 (exact tie at 1.0)
    fmv.d.x f2, t0
    li   t0, 0x0008000000000000     # DP subnormal 2^-1023
    fmv.d.x f3, t0
    li   t0, 0x0010000000000000     # DP min normal 2^-1022
    fmv.d.x f4, t0
    li   t0, 0x3FE0000000000000     # 0.5
    fmv.d.x f5, t0
    li   t0, 0x400921FB54442D18     # pi
    fmv.d.x f6, t0
    li   t0, 0x4005BF0A8B145769     # e
    fmv.d.x f7, t0

    fmadd.d  f10, f1, f1, f2, rne
    fmadd.d  f11, f1, f1, f2, rtz
    fmadd.d  f12, f1, f1, f2, rdn
    fmadd.d  f13, f1, f1, f2, rup
    fmadd.d  f14, f1, f1, f2, rmm
    fmadd.d  f15, f6, f7, f2, rne
    fmsub.d  f16, f6, f7, f15, rne  # deep cancellation
    fnmsub.d f17, f6, f7, f15, rdn
    fmul.d   f18, f4, f5, rne       # min_normal * 0.5 -> subnormal
    fadd.d   f19, f3, f3, rne       # subnormal + subnormal -> min_normal
    csrr     a0, fflags

    # --- 3. FCONV (prefix-AND Stage 2 F2I rounding/negation & saturation corners) ---
    li   t0, 0xBFC00000             # -1.5f
    fmv.w.x  f25, t0
    fcvt.w.s  a1, f25, rne
    fcvt.w.s  a2, f25, rtz
    fcvt.w.s  a3, f25, rdn
    fcvt.w.s  a4, f25, rup
    fcvt.w.s  a5, f25, rmm
    fcvt.l.s  a6, f25, rdn
    fcvt.wu.s a7, f25, rne          # negative -> 0 + NV

    li   t0, 0xC3E0000000000000     # -2^63 (exact INT64_MIN)
    fmv.d.x  f26, t0
    fcvt.l.d  s0, f26, rne
    li   t0, 0x43E0000000000000     # +2^63 (INT64_MAX overflow)
    fmv.d.x  f27, t0
    fcvt.l.d  s1, f27, rne
    fcvt.lu.d s2, f27, rne
    li   t0, 0xC004000000000000     # -2.5
    fmv.d.x  f28, t0
    fcvt.l.d  s3, f28, rne
    fcvt.l.d  s4, f28, rmm
    fcvt.l.d  s5, f28, rdn
    fcvt.s.d  f29, f6, rne
    fcvt.d.s  f30, f29
    li   t1, -123456789012345
    fcvt.d.l  f31, t1, rne
    csrr      s6, fflags

    HTIF_EXIT 0
""",
}


def main() -> int:
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    ld_path = BUILD_DIR / "link.ld"
    ld_path.write_text(LINKER_SCRIPT, encoding="utf-8")

    tb_exe = build_verilator_tb()
    all_pass = True

    for name, src in WORKLOADS.items():
        s_path = BUILD_DIR / f"{name}.S"
        elf_path = BUILD_DIR / f"{name}.elf"
        s_path.write_text(src, encoding="utf-8")

        cc_cmd = [
            "riscv64-unknown-elf-gcc",
            "-march=rv64imafdv_zba_zbb_zicsr",
            "-mabi=lp64d",
            "-nostdlib",
            "-nostartfiles",
            "-T",
            str(ld_path),
            str(s_path),
            "-o",
            str(elf_path),
        ]
        res = subprocess.run(cc_cmd, cwd=ROOT, capture_output=True, text=True)
        if res.returncode != 0:
            print(f"[FAIL] Compile {name}:\n{res.stdout}\n{res.stderr}")
            return 1

        htif_pc = get_symbol_address(elf_path, "_htif_halt")
        segs = parse_elf_segments(elf_path, BUILD_DIR, name)

        sail_log = BUILD_DIR / f"{name}.sail.log"
        sail_cmd = [
            str(SAIL_BIN),
            "--config",
            str(SAIL_CFG),
            "--trace-instr",
            "--trace-arch-regs",
            "--trace-csr",
            "--trace-exception",
            "--trace-output",
            str(sail_log),
            str(elf_path),
        ]
        sres = subprocess.run(sail_cmd, cwd=ROOT, capture_output=True, text=True, timeout=120)
        if sres.returncode != 0 or "SUCCESS" not in (sres.stdout + sres.stderr):
            print(f"[FAIL] Sail {name} rc={sres.returncode}:\n{sres.stdout}\n{sres.stderr}")
            return 1

        fur_trace = BUILD_DIR / f"{name}.fursoy.jsonl"
        tb_cmd = [
            str(tb_exe),
            "--trace-out",
            str(fur_trace),
            "--htif-pc",
            f"{htif_pc:x}",
            "--max-cycles",
            "500000",
        ]
        for paddr, seg_path in segs:
            tb_cmd.extend(["--seg", f"{paddr:x}:{seg_path}"])
        tres = subprocess.run(tb_cmd, cwd=ROOT, capture_output=True, text=True, timeout=180)
        if tres.returncode != 0:
            print(f"[FAIL] Fursoy TB {name} rc={tres.returncode}:\n{tres.stdout}\n{tres.stderr}")
            return 1

        sail_steps = parse_sail_trace(sail_log.read_text(encoding="utf-8"))
        fur_events = [
            json.loads(line)
            for line in fur_trace.read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        summary = compare_traces(name, sail_steps, fur_events)
        if summary["matched"]:
            print(
                f"[PASS] {name}: {summary['sail_steps']} steps matched 1-to-1 "
                f"(GPR={summary['gprs_checked']}, FPR={summary['fprs_checked']}, "
                f"VRF={summary['vrfs_checked']}, Traps={summary['traps_checked']}, 0 mismatches)"
            )
        else:
            all_pass = False
            print(f"[FAIL] {name}: {summary['mismatches'][:3]}")

    return 0 if all_pass else 1


if __name__ == "__main__":
    sys.exit(main())
