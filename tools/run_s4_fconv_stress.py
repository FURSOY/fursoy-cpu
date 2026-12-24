#!/usr/bin/env python3
"""Fursoy S4-M1 FCONV IEEE-754 Edge-Case + P0 int2fp / P4 fconv / FMA Backpressure + Branch-Recovery Sail 0.16 Lockstep Test."""
from __future__ import annotations

import json
import random
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import run_s1_sail_cosim as s1  # noqa: E402

OUT_DIR = ROOT / "build/s4_m1b/fconv_stress"
SAIL_CFG = ROOT / "tools/sail/fursoy_s4_sail_config.json"


def gen_asm() -> str:
    rng = random.Random(0x54F0C047)
    lines = [
        s1.COMMON_HTIF_MACROS,
        ".section .text.init",
        ".globl _start",
        "_start:",
        "    # Enable FP (mstatus.FS = Dirty = 3<<13)",
        "    li   t0, (3 << 13)",
        "    csrw mstatus, t0",
        "    la   s0, f64_table",
        "    la   s1, f32_table",
        "    la   s2, i64_table",
    ]

    # 1. Exhaustive edge-case fcvt.{w,wu,l,lu}.{d,s} + fcvt.s.d + fcvt.d.s across all 5 rounding modes
    f64_vals = [
        0x0000000000000000, 0x8000000000000000,
        0x0000000000000001, 0x8000000000000001,
        0x000FFFFFFFFFFFFF, 0x0010000000000000,
        0x3810000000000000, 0x380FFFFF80000000, 0x380FFFFFC0000000,
        0x3800000000000000, 0x37F0000000000000, 0x3700000000000000,
        0x36A0000000000000, 0x369FFFFFFFFFFFFF, 0x3690000000000000,
        0x3680000000000000, 0xB6A0000000000000, 0xB80FFFFFC0000000,
        0x47EFFFFFEFFFFFFF, 0x47EFFFFFF0000000, 0x47F0000000000000, 0xC7F0000000000000,
        0x3FE0000000000000, 0xBFE0000000000000,
        0x3FEFFFFFFFFFFFFF, 0x3FF0000000000000,
        0x3FF8000000000000, 0xBFF8000000000000,
        0x4004000000000000, 0xC004000000000000,
        0x41DFFFFFFFC00000, 0x41DFFFFFFFE00000, 0x41E0000000000000,
        0xC1E0000000000000, 0xC1E0000000200000,
        0x41EFFFFFFFE00000, 0x41F0000000000000,
        0x4330000000000000, 0x4340000000000000,
        0x43DFFFFFFFFFFFFF, 0x43E0000000000000,
        0xC3E0000000000000, 0xC3E0000000000001,
        0x43EFFFFFFFFFFFFF, 0x43F0000000000000,
        0x4400000000000000, 0x4630000000000000, 0x7FEFFFFFFFFFFFFF,
        0x7FF0000000000000, 0xFFF0000000000000,
        0x7FF8000000000000, 0x7FF8000000000001, 0xFFF8000000001234,
    ]
    for _ in range(24):
        exp = rng.choice([0, 1, 895, 896, 897, 900, 910, 1022, 1023, 1024, 1054, 1055, 1075, 1085, 1086, 1087, 1150, 2046])
        f64_vals.append((rng.randint(0, 1) << 63) | (exp << 52) | rng.getrandbits(52))

    f32_vals = [
        0x00000000, 0x80000000, 0x00000001, 0x80000001, 0x007FFFFF, 0x00800000,
        0x3F000000, 0xBF000000, 0x3FC00000, 0xBFC00000, 0x40200000, 0xC0200000,
        0x4EFFFFFF, 0x4F000000, 0xCF000000, 0xCF000001, 0x4F7FFFFF, 0x4F800000,
        0x5EFFFFFF, 0x5F000000, 0xDF000000, 0xDF000001, 0x5F7FFFFF, 0x5F800000,
        0x7F7FFFFF, 0x7F800000, 0xFF800000, 0x7FC00000, 0x7F800001, 0xFFC00123,
    ]
    for _ in range(16):
        exp = rng.choice([0, 1, 126, 127, 128, 150, 158, 159, 189, 190, 191, 220, 254])
        f32_vals.append((rng.randint(0, 1) << 31) | (exp << 23) | rng.getrandbits(23))

    i64_vals = [
        0, 1, 0xFFFFFFFFFFFFFFFF, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF80000000,
        0xFFFFFFFF, 0x100000000, 0x001FFFFF_FFFFFFFF, 0x00200000_00000001,
        0x7FFFFFFFFFFFFFFF, 0x8000000000000000, 0x8000000000000001, 0xFFFFFFFFFFFFFFFE,
        0x5555555555555555, 0xAAAAAAAAAAAAAAAA, 0x01000001_00000000, 0x01000001_80000000,
    ]

    rms = ["rne", "rtz", "rdn", "rup", "rmm"]

    lines += [
        f"    li   s3, {len(f64_vals)}",
        "    mv   s4, s0",
        "1:",
        "    fld  f0, 0(s4)",
        "    addi s4, s4, 8",
    ]
    for rm in rms:
        lines += [
            f"    fcvt.w.d  t0, f0, {rm}",
            f"    fcvt.wu.d t1, f0, {rm}",
            f"    fcvt.l.d  t2, f0, {rm}",
            f"    fcvt.lu.d t3, f0, {rm}",
            f"    fcvt.s.d  f1, f0, {rm}",
            "    fmv.x.w   t4, f1",
            "    csrrw     t5, fflags, zero",
        ]
    lines += [
        "    addi s3, s3, -1",
        "    bnez s3, 1b",
        f"    li   s3, {len(f32_vals)}",
        "    mv   s4, s1",
        "2:",
        "    flw  f0, 0(s4)",
        "    addi s4, s4, 4",
        "    fcvt.d.s f2, f0",
        "    fmv.x.d  t6, f2",
    ]
    for rm in rms:
        lines += [
            f"    fcvt.w.s  t0, f0, {rm}",
            f"    fcvt.wu.s t1, f0, {rm}",
            f"    fcvt.l.s  t2, f0, {rm}",
            f"    fcvt.lu.s t3, f0, {rm}",
            "    csrrw     t5, fflags, zero",
        ]
    lines += [
        "    addi s3, s3, -1",
        "    bnez s3, 2b",
        f"    li   s3, {len(i64_vals)}",
        "    mv   s4, s2",
        "3:",
        "    ld   a0, 0(s4)",
        "    addi s4, s4, 8",
    ]
    for rm in rms:
        lines += [
            f"    fcvt.s.w  f1, a0, {rm}",
            f"    fcvt.s.wu f2, a0, {rm}",
            f"    fcvt.s.l  f3, a0, {rm}",
            f"    fcvt.s.lu f4, a0, {rm}",
            "    fcvt.d.w  f5, a0",
            "    fcvt.d.wu f6, a0",
            f"    fcvt.d.l  f7, a0, {rm}",
            f"    fcvt.d.lu f8, a0, {rm}",
            "    csrrw     t5, fflags, zero",
        ]
    lines += [
        "    addi s3, s3, -1",
        "    bnez s3, 3b",
    ]

    # 2. FIFO saturation + speculative branch mispredict partial-squash stress
    lines += [
        "    li   s5, 32",
        "    li   s6, 0x5A5A5A5A",
        "    fld  f10, 0(s0)",
        "    fld  f11, 80(s0)",
        "    fld  f12, 160(s0)",
        "4:",
        "    fcvt.d.l  f1, s5, rne",
        "    fcvt.d.lu f2, s6, rtz",
        "    fcvt.s.l  f3, s5, rup",
        "    fcvt.d.w  f4, s6",
        "    fcvt.l.d  t0, f1, rne",
        "    fcvt.lu.d t1, f2, rtz",
        "    fcvt.w.d  t2, f11, rne",
        "    fcvt.wu.d t3, f12, rmm",
        "    fmv.x.d   t4, f1",
        "    fmv.d.x   f5, t0",
        "    andi a1, s6, 1",
        "    srli a2, s6, 1",
        "    li   a3, 0xB400",
        "    beqz a1, 5f",
        "    xor  a2, a2, a3",
        "    fcvt.d.l  f6, a2, rne",
        "    fcvt.l.d  t5, f6, rtz",
        "    fcvt.s.d  f7, f6, rne",
        "    fcvt.w.s  t6, f7, rne",
        "    fcvt.d.s  f8, f7",
        "    fcvt.lu.d a4, f8, rup",
        "    j    6f",
        "5:",
        "    fcvt.d.lu f6, a2, rdn",
        "    fcvt.lu.d t5, f6, rmm",
        "    fcvt.s.d  f7, f6, rtz",
        "    fcvt.wu.s t6, f7, rne",
        "    fcvt.d.s  f8, f7",
        "    fcvt.l.d  a4, f8, rne",
        "6:",
        "    mv   s6, a2",
        "    addi s5, s5, -1",
        "    bnez s5, 4b",
    ]

    # 3. P2-1 Simultaneous P0 int2fp + P4 fconv + FMA backpressure stress!
    # Floods independent FMAs (monopolizing FPRF WB port) alongside simultaneous
    # P0 int2fp (fcvt.d.l/fmv.d.x) AND P4 fconv (fcvt.s.d/fsgnj.d/fcvt.l.d) +
    # P0 ALU traffic (monopolizing PRF P0 WB port) to maximally stress BOTH
    # FPRF_FIFO_DEPTH=8 (busy>=2) and F2I_FIFO_DEPTH=4 (busy>=1) skid windows!
    lines += [
        "    li   s5, 48",
        "    li   s6, 0x13579BDF",
        "    fld  f13, 176(s0)  # 1.0",
        "    fld  f14, 184(s0)  # 1.5",
        "    fld  f15, 200(s0)  # 2.5",
        "    li   a5, 0x3FF0000000000000",
        "7:",
        "    # Interleaved FMA + P0 int2fp + P4 fconv (FPRF & F2I writeback contention)",
        "    fmadd.d f16, f13, f14, f15",
        "    fcvt.d.l f17, s6, rne",
        "    fcvt.s.d f18, f14, rne",
        "    fmadd.d f19, f14, f15, f13",
        "    fmv.d.x  f20, a5",
        "    fsgnj.d  f21, f15, f14",
        "    fmadd.d f22, f15, f13, f14",
        "    fcvt.d.lu f23, s5, rtz",
        "    fcvt.s.d f24, f15, rup",
        "    fmadd.d f25, f13, f13, f15",
        "    fcvt.d.w f26, s6",
        "    fmin.d   f27, f14, f15",
        "    # Simultaneous P0 ALU + P4 f2i burst (contends for PRF P0 WB port)",
        "    add      t0, s5, s6",
        "    fcvt.l.d t1, f16, rne",
        "    xor      t2, t0, s6",
        "    fcvt.lu.d t3, f17, rtz",
        "    sub      t4, t2, s5",
        "    fcvt.w.d t5, f19, rne",
        "    or       t6, t4, t1",
        "    fmv.x.d  a0, f20",
        "    add      a1, t6, a0",
        "    fcvt.wu.d a2, f22, rmm",
        "    fle.d    a3, f21, f27",
        "    feq.d    a4, f23, f26",
        "    # Consume all results so nothing is dead-eliminated",
        "    add      s6, s6, t1",
        "    xor      s6, s6, t3",
        "    add      s6, s6, t5",
        "    add      s6, s6, a1",
        "    xor      s6, s6, a2",
        "    add      s6, s6, a3",
        "    add      s6, s6, a4",
        "    fadd.d   f13, f16, f25",
        "    fcvt.d.s f14, f18",
        "    fcvt.d.s f15, f24",
        "    csrrw    t0, fflags, zero",
        "    # Keep f13..f15 finite across iterations",
        "    fld      f13, 176(s0)",
        "    fld      f14, 184(s0)",
        "    fld      f15, 200(s0)",
        "    addi     s5, s5, -1",
        "    bnez     s5, 7b",
        "    HTIF_EXIT 0",
        "",
        ".section .rodata",
        ".align 3",
        "f64_table:",
    ]
    for v in f64_vals:
        lines.append(f"    .quad 0x{v:016x}")
    lines.append(".align 2")
    lines.append("f32_table:")
    for v in f32_vals:
        lines.append(f"    .word 0x{v:08x}")
    lines.append(".align 3")
    lines.append("i64_table:")
    for v in i64_vals:
        lines.append(f"    .quad 0x{v:016x}")
    return "\n".join(lines) + "\n"


def main() -> int:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    # Ensure core Sail-cosim Verilator binary is built against current RTL
    tb_exe = s1.build_verilator_tb(rvv_en=False)

    ld_path = OUT_DIR / "link.ld"
    ld_path.write_text(s1.LINKER_SCRIPT, encoding="utf-8")
    asm_path = OUT_DIR / "fconv_stress.S"
    elf_path = OUT_DIR / "fconv_stress.elf"
    asm_path.write_text(gen_asm(), encoding="utf-8")

    subprocess.run([
        "riscv64-unknown-elf-gcc", "-march=rv64imafd_zicsr", "-mabi=lp64d",
        "-mcmodel=medany", "-mno-relax", "-nostdlib", "-nostartfiles",
        "-Wl,--no-relax", "-Wl,--build-id=none", "-T", str(ld_path),
        str(asm_path), "-o", str(elf_path),
    ], check=True)

    htif_pc = s1.get_symbol_address(elf_path, "_htif_halt")
    segs = s1.parse_elf_segments(elf_path, OUT_DIR, "fconv_stress")

    sail_log = OUT_DIR / "fconv_stress.sail.log"
    res = subprocess.run([
        str(s1.SAIL_BIN), "--config", str(SAIL_CFG),
        "--trace-instr", "--trace-arch-regs", "--trace-csr", "--trace-exception",
        "--trace-output", str(sail_log), str(elf_path),
    ], capture_output=True, text=True, check=True)
    assert "SUCCESS" in (res.stdout + res.stderr), res.stdout + res.stderr

    fur_trace = OUT_DIR / "fconv_stress.fursoy.jsonl"
    tb_cmd = [str(tb_exe), "--trace-out", str(fur_trace), "--htif-pc", f"{htif_pc:x}", "--max-cycles", "600000"]
    for paddr, sp in segs:
        tb_cmd.extend(["--seg", f"{paddr:x}:{sp}"])
    subprocess.run(tb_cmd, check=True)

    sail_steps = s1.parse_sail_trace(sail_log.read_text(encoding="utf-8"))
    fur_events = [json.loads(line) for line in fur_trace.read_text(encoding="utf-8").splitlines() if line.strip()]
    summary = s1.compare_traces("s4_m1b_fconv_stress", sail_steps, fur_events)
    (OUT_DIR / "fconv_stress_report.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary, indent=2))
    return 0 if summary["matched"] else 1


if __name__ == "__main__":
    sys.exit(main())
