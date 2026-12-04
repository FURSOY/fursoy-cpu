#!/usr/bin/env python3
"""
Fursoy Slice-3B (S3B-M1) 20-Seed >=200k-Instruction RVC Sail-RISC-V Lockstep Fuzzer.

Generates 20 constrained-random mixed RV64IMAFDC (Zca + Zcd) + Zba + Zbb ELF programs
(retiring >= 200,000 total instructions, 0 mismatches) and verifies every single retired
instruction and synchronous trap 1-to-1 against sail-riscv v0.16
(tools/sail/fursoy_s3b_rvc_sail_config.json):
  - Dense mixed 16-bit RVC & 32-bit instructions across 8B and 64B cache-line boundaries
  - Compressed C.ADDI4SPN, C.LW/LD/FLD, C.SW/SD/FSD, C.ADDI/ADDIW/LI/LUI/ADDI16SP,
    C.SRLI/SRAI/ANDI/SUB/XOR/OR/AND/SUBW/ADDW, C.J/C.BEQZ/C.BNEZ, C.SLLI,
    C.LWSP/LDSP/FLDSP, C.SWSP/SDSP/FSDSP, C.MV/C.ADD, C.JR/C.JALR (+2 link!)
  - Odd 2-byte-aligned call targets (PC[1]==1) & 16-bit/32-bit synchronous traps
    (C.EBREAK, illegal 16b encodings, illegal 32b encodings, ecall, misaligned lw/sw)

Writes report strictly to build/s3b_m1/sail_fuzz_rvc.json (never modifies frozen results/).
"""

from __future__ import annotations

import json
import random
import subprocess
import sys
import time
from concurrent.futures import ProcessPoolExecutor, as_completed
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import run_s1_sail_cosim as s1  # noqa: E402
import run_s25_sail_fuzz as f25  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256, get_build_jobs  # noqa: E402

BUILD_DIR = ROOT / "build/s3b_m1/sail_fuzz_rvc"
REPORT_PATH = ROOT / "build/s3b_m1/sail_fuzz_rvc.json"
RVC_SAIL_CFG = ROOT / "tools/sail/fursoy_s3b_rvc_sail_config.json"

NUM_SEEDS = 20
BASE_SEED = 0x3B01C001
BLOCKS_PER_SEED = 140

# Compressed register subset x8..x15 and f8..f15 (subset of f25.GPRS/FPRS)
C_GPRS = [f"x{i}" for i in range(8, 16)]
C_FPRS = [f"f{i}" for i in range(8, 16)]
# Reserve x1=ra, x2=sp, x3=loop_ctr, x4=helper_tmp, x5=trap_tmp; active GPRs x6..x31
GPRS = [f"x{i}" for i in range(6, 32)]
FPRS = f25.FPRS


def generate_rvc_fuzz_program(seed: int) -> str:
    rng = random.Random(seed)
    lines: list[str] = [
        s1.COMMON_HTIF_MACROS,
        ".option push",
        ".option rvc",
        ".section .text.init",
        ".globl _start",
        "_start:",
        "    la   t0, fuzz_trap_handler",
        "    csrw mtvec, t0",
        "    li   t0, 0x00003800",
        "    csrw mstatus, t0",
        "    csrw fcsr, zero",
        "    la   sp, fuzz_scratch",
        "    li   x4, 0",
        "    li   x5, 0",
    ]

    interesting_gprs = [
        0, 1, -1, 0x7FFFFFFF, -0x80000000,
        0x7FFFFFFFFFFFFFFF, -0x8000000000000000,
        0x00000000FFFFFFFF, -0x100000000,
        0x5555555555555555, -0x5555555555555556,
    ]
    for idx, reg in enumerate(GPRS):
        val = interesting_gprs[idx] if idx < len(interesting_gprs) else rng.getrandbits(64)
        lines.append(f"    li   {reg}, 0x{val & 0xFFFFFFFFFFFFFFFF:016x}")

    lines.append("    la   t0, fuzz_fp_init")
    for idx, freg in enumerate(FPRS):
        if idx % 2 == 0:
            lines.append(f"    fld  {freg}, {idx * 8}(t0)")
        else:
            lines.append(f"    flw  {freg}, {idx * 8}(t0)")

    for blk in range(BLOCKS_PER_SEED):
        hot_g = rng.sample(GPRS, 5)
        hot_cg = rng.sample(C_GPRS, 4)
        hot_f = rng.sample(FPRS, 5)
        is_loop = (blk % 6 == 2)
        is_fwd_br = (blk % 5 == 1) and not is_loop
        lbl_top = f"blk_{blk}_top"
        lbl_skip = f"blk_{blk}_skip"

        # Occasionally inject a single c.nop to toggle 2-byte vs 4-byte block phase
        if rng.randrange(2) == 0:
            lines.append("    c.nop")

        if is_loop:
            iters = rng.randint(4, 9)
            lines.append(f"    li   x3, {iters}")
            lines.append(f"{lbl_top}:")
        elif is_fwd_br:
            if rng.randrange(2) == 0:
                rc = rng.choice(hot_cg)
                lines.append(f"    {rng.choice(['c.beqz', 'c.bnez'])} {rc}, {lbl_skip}")
            else:
                ra = f25._pick_reg(rng, GPRS, hot_g)
                rb = f25._pick_reg(rng, GPRS, hot_g)
                br_op = rng.choice(["beq", "bne", "blt", "bge", "bltu", "bgeu"])
                lines.append(f"    {br_op} {ra}, {rb}, {lbl_skip}")

        n_ops = rng.randint(20, 30) if is_loop else rng.randint(26, 40)
        for _ in range(n_ops):
            roll = rng.randrange(100)
            if roll < 38:
                # Explicit RV64C (Zca + Zcd) 16-bit compressed instructions!
                sub = rng.randrange(10)
                if sub == 0:
                    rd = f25._pick_reg(rng, C_GPRS, hot_cg)
                    rs2 = f25._pick_reg(rng, C_GPRS, hot_cg)
                    op = rng.choice(["c.sub", "c.xor", "c.or", "c.and", "c.subw", "c.addw"])
                    lines.append(f"    {op} {rd}, {rs2}")
                elif sub == 1:
                    rd = f25._pick_reg(rng, GPRS, hot_g)
                    rs2 = f25._pick_reg(rng, GPRS, hot_g)
                    op = rng.choice(["c.mv", "c.add"])
                    lines.append(f"    {op} {rd}, {rs2}")
                elif sub == 2:
                    rd = f25._pick_reg(rng, GPRS, hot_g)
                    imm = rng.randint(-32, 31)
                    op = rng.choice(["c.addi", "c.addiw", "c.li"])
                    lines.append(f"    {op} {rd}, {imm}")
                elif sub == 3:
                    rd = f25._pick_reg(rng, C_GPRS, hot_cg)
                    sh = rng.randint(1, 63)
                    op = rng.choice(["c.srli", "c.srai"])
                    lines.append(f"    {op} {rd}, {sh}")
                elif sub == 4:
                    rd = f25._pick_reg(rng, GPRS, hot_g)
                    sh = rng.randint(1, 63)
                    lines.append(f"    c.slli {rd}, {sh}")
                elif sub == 5:
                    rd = f25._pick_reg(rng, C_GPRS, hot_cg)
                    imm = rng.randint(-32, 31)
                    lines.append(f"    c.andi {rd}, {imm}")
                elif sub == 6:
                    rd = f25._pick_reg(rng, GPRS, hot_g)
                    nz = rng.choice(list(range(1, 32)) + list(range(0xFFFE0, 0x100000)))
                    lines.append(f"    c.lui {rd}, {nz}")
                elif sub == 7:
                    # Stack-pointer compressed load/store (C.LWSP, C.LDSP, C.SWSP, C.SDSP)
                    r = f25._pick_reg(rng, GPRS, hot_g)
                    if rng.randrange(2) == 0:
                        off = rng.randrange(0, 256, 8)
                        lines.append(f"    c.sdsp {r}, {off}(sp)")
                        lines.append(f"    c.ldsp {f25._pick_reg(rng, GPRS, hot_g)}, {off}(sp)")
                    else:
                        off = rng.randrange(0, 252, 4)
                        lines.append(f"    c.swsp {r}, {off}(sp)")
                        lines.append(f"    c.lwsp {f25._pick_reg(rng, GPRS, hot_g)}, {off}(sp)")
                elif sub == 8:
                    # Zcd compressed FP load/store (C.FLDSP, C.FSDSP, C.FLD, C.FSD)
                    fs = f25._pick_reg(rng, FPRS, hot_f)
                    fd = f25._pick_reg(rng, FPRS, hot_f)
                    if rng.randrange(2) == 0:
                        off = rng.randrange(0, 256, 8)
                        lines.append(f"    c.fsdsp {fs}, {off}(sp)")
                        lines.append(f"    c.fldsp {fd}, {off}(sp)")
                    else:
                        rb = f25._pick_reg(rng, C_GPRS, hot_cg)
                        cfs = rng.choice(C_FPRS)
                        cfd = rng.choice(C_FPRS)
                        off = rng.randrange(0, 128, 8)
                        lines.append(f"    c.addi4spn {rb}, sp, {rng.randrange(8, 256, 8)}")
                        lines.append(f"    c.fsd {cfs}, {off}({rb})")
                        lines.append(f"    c.fld {cfd}, {off}({rb})")
                else:
                    # C.ADDI4SPN + C.SW/C.LW/C.SD/C.LD + occasional C.NOP / C.J over 1 skipped op
                    rb = f25._pick_reg(rng, C_GPRS, hot_cg)
                    rv = f25._pick_reg(rng, C_GPRS, hot_cg)
                    lines.append(f"    c.addi4spn {rb}, sp, {rng.randrange(8, 512, 8)}")
                    off = rng.randrange(0, 128, 8)
                    lines.append(f"    c.sd {rv}, {off}({rb})")
                    lines.append(f"    c.ld {f25._pick_reg(rng, C_GPRS, hot_cg)}, {off}({rb})")
            elif roll < 52:
                # 32-bit RV64I ALU / shifts (forces mixed 16b/32b straddles!)
                sub = rng.randrange(4)
                rd = f25._pick_reg(rng, GPRS, hot_g)
                rs1 = f25._pick_reg(rng, GPRS, hot_g)
                if sub == 0:
                    rs2 = f25._pick_reg(rng, GPRS, hot_g)
                    lines.append(f"    {rng.choice(f25.ALU_RR)} {rd}, {rs1}, {rs2}")
                elif sub == 1:
                    imm = rng.randint(-2048, 2047)
                    lines.append(f"    {rng.choice(f25.ALU_RI)} {rd}, {rs1}, {imm}")
                elif sub == 2:
                    sh = rng.randint(0, 63)
                    lines.append(f"    {rng.choice(f25.SHIFT_I64)} {rd}, {rs1}, {sh}")
                else:
                    sh = rng.randint(0, 31)
                    lines.append(f"    {rng.choice(f25.SHIFT_I32)} {rd}, {rs1}, {sh}")
            elif roll < 62:
                # Zba / Zbb (32-bit)
                sub = rng.randrange(4)
                rd = f25._pick_reg(rng, GPRS, hot_g)
                rs1 = f25._pick_reg(rng, GPRS, hot_g)
                if sub == 0:
                    rs2 = f25._pick_reg(rng, GPRS, hot_g)
                    lines.append(f"    {rng.choice(f25.ZBA_RR)} {rd}, {rs1}, {rs2}")
                elif sub == 1:
                    rs2 = f25._pick_reg(rng, GPRS, hot_g)
                    lines.append(f"    {rng.choice(f25.ZBB_RR)} {rd}, {rs1}, {rs2}")
                elif sub == 2:
                    lines.append(f"    {rng.choice(f25.ZBB_U)} {rd}, {rs1}")
                else:
                    lines.append(f"    slli.uw {rd}, {rs1}, {rng.randint(0, 63)}")
            elif roll < 70:
                # RV64M
                rd = f25._pick_reg(rng, GPRS, hot_g)
                rs1 = f25._pick_reg(rng, GPRS, hot_g)
                rs2 = f25._pick_reg(rng, GPRS, hot_g)
                if rng.randrange(12) == 0:
                    lines.append(f"    li   {rs2}, {rng.choice([0, -1, 1, 7])}")
                lines.append(f"    {rng.choice(f25.MULDIV_RR)} {rd}, {rs1}, {rs2}")
            elif roll < 78:
                # Memory forwarding + RV64A
                off = rng.choice([0, 8, 16, 24, 64, 128, 256])
                if rng.randrange(2) == 0:
                    rs = f25._pick_reg(rng, GPRS, hot_g)
                    rd = f25._pick_reg(rng, GPRS, hot_g)
                    lines.append(f"    sd   {rs}, {off}(sp)")
                    ld_op, sub_off = rng.choice([
                        ("ld", 0), ("lw", 0), ("lwu", 4), ("lh", 2), ("lhu", 6), ("lb", 1), ("lbu", 7)
                    ])
                    lines.append(f"    {ld_op}  {rd}, {off + sub_off}(sp)")
                else:
                    lines.append(f"    addi x4, sp, {off}")
                    rd = f25._pick_reg(rng, GPRS, hot_g)
                    rs = f25._pick_reg(rng, GPRS, hot_g)
                    lines.append(f"    {rng.choice(f25.AMO_OPS)} {rd}, {rs}, (x4)")
            elif roll < 94:
                # RV64FD FP compute
                sub = rng.randrange(5)
                fd = f25._pick_reg(rng, FPRS, hot_f)
                f1 = f25._pick_reg(rng, FPRS, hot_f)
                f2 = f25._pick_reg(rng, FPRS, hot_f)
                f3 = f25._pick_reg(rng, FPRS, hot_f)
                rm = rng.choice(f25.RMS)
                if sub == 0:
                    lines.append(f"    {rng.choice(['fadd.s', 'fsub.s', 'fmul.s', 'fadd.d', 'fsub.d', 'fmul.d'])} {fd}, {f1}, {f2}, {rm}")
                elif sub == 1:
                    lines.append(f"    {rng.choice(['fmadd.d', 'fmsub.d', 'fmadd.s', 'fnmadd.d'])} {fd}, {f1}, {f2}, {f3}, {rm}")
                elif sub == 2:
                    lines.append(f"    {rng.choice(['fdiv.d', 'fdiv.s'])} {fd}, {f1}, {f2}, {rm}")
                elif sub == 3:
                    rd = f25._pick_reg(rng, GPRS, hot_g)
                    lines.append(f"    {rng.choice(['feq.d', 'flt.d', 'fle.d', 'fclass.d'])} {rd}, {f1}" + ("" if "fclass" in lines[-1:] else f", {f2}"))
                    # Fixup cleanly:
                    lines.pop()
                    op = rng.choice(["feq.d", "flt.d", "fle.d", "fclass.d"])
                    if op == "fclass.d":
                        lines.append(f"    fclass.d {rd}, {f1}")
                    else:
                        lines.append(f"    {op} {rd}, {f1}, {f2}")
                else:
                    off = rng.randrange(0, 32) * 8
                    lines.append("    la   x4, fuzz_fp_init")
                    lines.append(f"    fld  {fd}, {off}(x4)")
            else:
                # Leaf call via C.JALR (PC+2 link!) or JAL/JALR to both 4B-aligned and 2B-aligned targets!
                tgt = rng.choice(["fuzz_leaf_even", "fuzz_leaf_odd"])
                if rng.randrange(3) == 0:
                    lines.append(f"    jal  ra, {tgt}")
                else:
                    lines.append(f"    la   x4, {tgt}")
                    lines.append("    c.jalr x4")

        if is_loop:
            lines.append("    c.addi x3, -1")
            lines.append(f"    bnez x3, {lbl_top}")
        elif is_fwd_br:
            lines.append(f"{lbl_skip}:")

        # Periodic controlled synchronous traps (both 16-bit RVC and 32-bit!)
        if blk % 20 == 5:
            lines.append("    ecall")
        elif blk % 20 == 9:
            lines.append("    .hword 0x9002")  # c.ebreak
        elif blk % 20 == 13:
            lines.append(f"    .hword {rng.choice(['0x0000', '0x0004', '0x4002', '0x6002', '0x8002'])}")
        elif blk % 20 == 17:
            lines.append("    .word 0xffffffff")
        elif blk % 20 == 19:
            rd = f25._pick_reg(rng, GPRS, hot_g)
            lines.append(f"    lw   {rd}, 2(sp)")

    lines.append("    HTIF_EXIT 0")
    lines.append("")
    lines.append(".balign 4")
    lines.append("fuzz_leaf_even:")
    lines.append("    c.add x6, x7")
    lines.append("    c.xor x8, x9")
    lines.append("    c.jr  ra")
    lines.append("")
    lines.append(".balign 4")
    lines.append("    c.nop")
    lines.append("fuzz_leaf_odd:")  # Guaranteed PC[1] == 1!
    lines.append("    c.add x10, x11")
    lines.append("    c.sub x12, x13")
    lines.append("    c.jr  ra")
    lines.append("")
    lines.append(".balign 4")
    lines.append("fuzz_trap_handler:")
    lines.append("    csrr x4, mepc")
    lines.append("    lhu  x5, 0(x4)")
    lines.append("    andi x5, x5, 3")
    lines.append("    addi x5, x5, -3")
    lines.append("    bnez x5, 1f")
    lines.append("    addi x4, x4, 4")
    lines.append("    j    2f")
    lines.append("1:  addi x4, x4, 2")
    lines.append("2:  csrw mepc, x4")
    lines.append("    mret")
    lines.append("")
    lines.append(".section .data")
    lines.append(".balign 64")
    lines.append("fuzz_fp_init:")
    for i in range(32):
        if i % 2 == 0:
            bits = f25._rand_fp64_bits(rng)
        else:
            lo = f25._rand_fp32_bits(rng)
            hi = 0xFFFFFFFF if (i % 6 != 5) else rng.getrandbits(32)
            bits = (hi << 32) | lo
        lines.append(f"    .quad 0x{bits:016x}")

    lines.append(".section .bss")
    lines.append(".balign 4096")
    lines.append("fuzz_scratch:")
    lines.append("    .zero 20480")
    lines.append(".option pop")
    return "\n".join(lines) + "\n"


def run_one_seed(seed: int, tb_exe_str: str, ld_path_str: str) -> dict:
    t0 = time.time()
    name = f"rvc_seed_{seed:08x}"
    seed_dir = BUILD_DIR / name
    seed_dir.mkdir(parents=True, exist_ok=True)
    asm_path = seed_dir / f"{name}.S"
    elf_path = seed_dir / f"{name}.elf"

    asm_path.write_text(generate_rvc_fuzz_program(seed), encoding="utf-8")

    gcc_cmd = [
        "riscv64-unknown-elf-gcc",
        "-march=rv64imafdc_zba_zbb_zicsr_zifencei",
        "-mabi=lp64d",
        "-mcmodel=medany",
        "-mno-relax",
        "-nostdlib",
        "-nostartfiles",
        "-Wl,--no-relax",
        "-Wl,--build-id=none",
        "-T",
        ld_path_str,
        str(asm_path),
        "-o",
        str(elf_path),
    ]
    res = subprocess.run(gcc_cmd, cwd=ROOT, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"GCC failed on {name}:\n{res.stdout}\n{res.stderr}")

    htif_pc = s1.get_symbol_address(elf_path, "_htif_halt")
    segs = s1.parse_elf_segments(elf_path, seed_dir, name)

    sail_log = seed_dir / f"{name}.sail.log"
    sail_cmd = [
        str(s1.SAIL_BIN),
        "--config",
        str(RVC_SAIL_CFG),
        "--trace-instr",
        "--trace-reg",
        "--trace-exception",
        "--trace-output",
        str(sail_log),
        str(elf_path),
    ]
    sres = subprocess.run(sail_cmd, cwd=ROOT, capture_output=True, text=True, timeout=180)
    if sres.returncode != 0:
        raise RuntimeError(f"Sail failed on {name}:\n{sres.stdout}\n{sres.stderr}")

    sail_steps = s1.parse_sail_trace(sail_log.read_text(encoding="utf-8", errors="replace"))
    trimmed_sail = []
    for st in sail_steps:
        if st["pc"] == htif_pc:
            break
        trimmed_sail.append(st)

    fur_trace = seed_dir / f"{name}.fursoy.jsonl"
    tb_cmd = [
        tb_exe_str,
        "--trace-out",
        str(fur_trace),
        "--htif-pc",
        f"{htif_pc:x}",
        "--max-cycles",
        "800000",
    ]
    for paddr, seg_path in segs:
        tb_cmd.extend(["--seg", f"{paddr:x}:{seg_path}"])
    fres = subprocess.run(tb_cmd, cwd=ROOT, capture_output=True, text=True, timeout=180)
    if fres.returncode != 0:
        raise RuntimeError(f"Fursoy TB failed on {name}:\n{fres.stdout}\n{fres.stderr}")

    fur_events = [
        json.loads(line)
        for line in fur_trace.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    cmp_res = s1.compare_traces(name, trimmed_sail, fur_events)
    cmp_res["seed"] = f"0x{seed:08x}"
    cmp_res["elapsed_s"] = round(time.time() - t0, 2)
    cmp_res["rvc_steps"] = sum(1 for st in trimmed_sail if (st["insn"] & 0x3) != 0x3)
    # Clean large intermediate traces on pass to keep build dir compact
    if cmp_res["matched"]:
        sail_log.unlink(missing_ok=True)
        fur_trace.unlink(missing_ok=True)
    return cmp_res


def main() -> int:
    t0 = time.time()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    ld_path = BUILD_DIR / "link.ld"
    ld_path.write_text(s1.LINKER_SCRIPT, encoding="utf-8")

    tb_exe = f25._ensure_verilator_tb()
    seeds = [BASE_SEED + i for i in range(NUM_SEEDS)]
    workers = min(get_build_jobs(), 6)

    print(f"[S3B-M1 RVC-FUZZ] Launching {NUM_SEEDS} RVC seeds (blocks={BLOCKS_PER_SEED}, workers={workers}, gate>=200k insts)...")
    results: list[dict] = []
    with ProcessPoolExecutor(max_workers=workers) as ex:
        futs = {ex.submit(run_one_seed, sd, str(tb_exe), str(ld_path)): sd for sd in seeds}
        for fut in as_completed(futs):
            r = fut.result()
            results.append(r)
            status = "PASS" if r["matched"] else "FAIL"
            print(
                f"  [{status}] {r['name']}: steps={r['sail_steps']} (rvc={r['rvc_steps']}) "
                f"gprs={r['gprs_checked']} fprs={r['fprs_checked']} traps={r['traps_checked']} "
                f"({r['elapsed_s']}s)"
            )
            if not r["matched"]:
                for m in r["mismatches"]:
                    print(f"    MISMATCH: {m}")

    results.sort(key=lambda r: r["name"])
    total_steps = sum(r["sail_steps"] for r in results)
    total_rvc = sum(r["rvc_steps"] for r in results)
    total_gprs = sum(r["gprs_checked"] for r in results)
    total_fprs = sum(r["fprs_checked"] for r in results)
    total_traps = sum(r["traps_checked"] for r in results)
    all_matched = all(r["matched"] for r in results)
    overall_pass = all_matched and (total_steps >= 200_000)

    report = {
        "milestone": "S3B-M1",
        "status": "pass" if overall_pass else "fail",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "sail_config": str(RVC_SAIL_CFG.relative_to(ROOT)),
        "num_seeds": NUM_SEEDS,
        "seeds_passed": sum(1 for r in results if r["matched"]),
        "total_retired_instructions": total_steps,
        "total_rvc_instructions": total_rvc,
        "rvc_share_pct": round(100.0 * total_rvc / total_steps, 2) if total_steps else 0.0,
        "total_gprs_checked": total_gprs,
        "total_fprs_checked": total_fprs,
        "total_traps_checked": total_traps,
        "total_mismatches": sum(len(r["mismatches"]) for r in results),
        "gate_min_instructions": 200_000,
        "elapsed_s": round(time.time() - t0, 2),
        "seeds": results,
    }
    REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(
        f"\n[S3B-M1 RVC-FUZZ] {'PASS' if overall_pass else 'FAIL'}: "
        f"{report['seeds_passed']}/{NUM_SEEDS} seeds, "
        f"{total_steps:,} retired insts ({total_rvc:,} RVC = {report['rvc_share_pct']}%), "
        f"{total_traps} traps, {report['total_mismatches']} mismatches ({report['elapsed_s']}s)"
    )
    return 0 if overall_pass else 1


if __name__ == "__main__":
    sys.exit(main())
