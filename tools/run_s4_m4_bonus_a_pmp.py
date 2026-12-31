#!/usr/bin/env python3
"""
Fursoy Slice-4 M4 Bonus A Sail-RISCV v0.16 Differential Co-Simulation Test.

Verifies Priv 1.13 PMP WARL-0 unimplemented CSRs in 1-to-1 instruction/CSR/trap lockstep
against Sail-RISCV v0.16 using a derived build-time config (pmp.count=64, usable_count=16)
without modifying tracked tools/sail/fursoy_s4_sail_config.json:
  - M-mode write/read of even pmpcfg4,6,8,10,12,14 (0x3A4..0x3AE): 0 traps, readback 0
  - M-mode write/read of pmpaddr16,31,32,47,48,63 (0x3C0..0x3EF): 0 traps, readback 0
  - Existing live pmpcfg0/pmpaddr0 undisturbed across high PMP writes
  - M-mode read/write of odd pmpcfg1,3,5,7,15 (0x3A1..0x3AF) and 0x3F0: trap mcause=2
  - S-mode and U-mode reads of pmpcfg4 (0x3A4), pmpaddr16 (0x3C0), pmpaddr63 (0x3EF): trap mcause=2
"""

from __future__ import annotations

import argparse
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

BUILD_DIR = ROOT / "build/s4_m4/bonus_a_pmp"
BASE_SAIL_CFG = ROOT / "tools/sail/fursoy_s4_sail_config.json"
DEFAULT_OUT = ROOT / "build/s4_m4/bonus_a_pmp_report.json"

MARCH = "rv64imafdc_zicsr_zifencei"

ASM_SRC = base.COMMON_HTIF_MACROS + r"""
.section .text.init
.option norvc
.globl _start
_start:
    la   t0, _trap_handler
    csrw mtvec, t0
    csrw mstatus, zero        # Align reset MPP across Sail & Fursoy
    li   s11, 0               # trap counter

    # Configure a live PMP entry (pmpaddr0 + pmpcfg0 = NAPOT all-memory RWX)
    # so S-mode and U-mode execution works cleanly and we verify live PMP is undisturbed.
    li   t0, 0x003fffffffffffff
    csrw pmpaddr0, t0
    li   t1, 0x1f             # A=NAPOT, R=1, W=1, X=1
    csrw pmpcfg0, t1
    csrr s0, pmpcfg0
    csrr s1, pmpaddr0

    # 1. M-mode write & read even pmpcfg4,6,8,10,12,14 (0x3A4..0x3AE) -> WARL-0, 0 traps
    li   t2, -1
    csrw 0x3a4, t2
    csrr a0, 0x3a4
    bnez a0, _fail

    csrw 0x3a6, t2
    csrr a1, 0x3a6
    bnez a1, _fail

    csrw 0x3a8, t2
    csrr a2, 0x3a8
    bnez a2, _fail

    csrw 0x3aa, t2
    csrr a3, 0x3aa
    bnez a3, _fail

    csrw 0x3ac, t2
    csrr a4, 0x3ac
    bnez a4, _fail

    csrw 0x3ae, t2
    csrr a5, 0x3ae
    bnez a5, _fail

    # 2. M-mode write & read pmpaddr16,31,32,47,48,63 (0x3C0..0x3EF) -> WARL-0, 0 traps
    csrw 0x3c0, t2
    csrr a0, 0x3c0
    bnez a0, _fail

    csrw 0x3cf, t2
    csrr a1, 0x3cf
    bnez a1, _fail

    csrw 0x3d0, t2
    csrr a2, 0x3d0
    bnez a2, _fail

    csrw 0x3df, t2
    csrr a3, 0x3df
    bnez a3, _fail

    csrw 0x3e0, t2
    csrr a4, 0x3e0
    bnez a4, _fail

    csrw 0x3ef, t2
    csrr a5, 0x3ef
    bnez a5, _fail

    # Verify 0 traps so far and live pmpcfg0/pmpaddr0 undisturbed
    bnez s11, _fail
    csrr t3, pmpcfg0
    bne  t3, s0, _fail
    csrr t4, pmpaddr0
    bne  t4, s1, _fail

    # 3. Odd pmpcfg1,3,5,7,15 (0x3A1,0x3A3,0x3A5,0x3A7,0x3AF) + out-of-range 0x3F0 MUST trap mcause=2
    csrr t0, 0x3a1
    csrw 0x3a1, zero
    csrr t0, 0x3a3
    csrr t0, 0x3a5
    csrw 0x3a5, t2
    csrr t0, 0x3a7
    csrr t0, 0x3af
    csrw 0x3af, t2
    csrr t0, 0x3f0
    li   t1, 9
    bne  s11, t1, _fail

    # 4. S-mode access to pmpcfg4 (0x3A4), pmpaddr16 (0x3C0), pmpaddr63 (0x3EF) MUST trap mcause=2
    csrr t0, mstatus
    li   t1, ~(3 << 11)
    and  t0, t0, t1
    li   t1, (1 << 11)        # MPP = S
    or   t0, t0, t1
    csrw mstatus, t0
    la   t0, _s_mode_entry
    csrw mepc, t0
    mret

_s_mode_entry:
    csrr t0, 0x3a4            # trap #10 (mcause=2)
    csrr t0, 0x3c0            # trap #11 (mcause=2)
    csrr t0, 0x3ef            # trap #12 (mcause=2)
    ecall                     # trap #13 (mcause=9, return to M-mode)

_after_s_mode:
    li   t1, 13
    bne  s11, t1, _fail

    # 5. U-mode access to pmpcfg4 (0x3A4), pmpaddr16 (0x3C0), pmpaddr63 (0x3EF) MUST trap mcause=2
    csrr t0, mstatus
    li   t1, ~(3 << 11)       # MPP = U
    and  t0, t0, t1
    csrw mstatus, t0
    la   t0, _u_mode_entry
    csrw mepc, t0
    mret

_u_mode_entry:
    csrr t0, 0x3a4            # trap #14 (mcause=2)
    csrr t0, 0x3c0            # trap #15 (mcause=2)
    csrr t0, 0x3ef            # trap #16 (mcause=2)
    ecall                     # trap #17 (mcause=8, return to M-mode)

_after_u_mode:
    li   t1, 17
    bne  s11, t1, _fail

    HTIF_EXIT 0

_fail:
    HTIF_EXIT 1

.align 4
_trap_handler:
    addi s11, s11, 1
    csrr t5, mcause
    li   t6, 9                # S-mode ecall -> jump to _after_s_mode in M-mode
    beq  t5, t6, _ret_from_s
    li   t6, 8                # U-mode ecall -> jump to _after_u_mode in M-mode
    beq  t5, t6, _ret_from_u
    li   t6, 2                # Expected illegal instruction
    bne  t5, t6, _fail
    csrr t5, mepc
    addi t5, t5, 4
    csrw mepc, t5
    mret

_ret_from_s:
    csrr t5, mstatus
    li   t6, (3 << 11)        # MPP = M
    or   t5, t5, t6
    csrw mstatus, t5
    la   t5, _after_s_mode
    csrw mepc, t5
    mret

_ret_from_u:
    csrr t5, mstatus
    li   t6, (3 << 11)        # MPP = M
    or   t5, t5, t6
    csrw mstatus, t5
    la   t5, _after_u_mode
    csrw mepc, t5
    mret
"""


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT)
    args = ap.parse_args()

    t0 = time.time()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    ld_path = BUILD_DIR / "link.ld"
    ld_path.write_text(base.LINKER_SCRIPT, encoding="utf-8")

    # Derive build-time Sail config (pmp.count=64, usable_count=16) without modifying tracked config
    cfg = json.loads(BASE_SAIL_CFG.read_text(encoding="utf-8"))
    cfg["memory"]["pmp"]["count"] = 64
    cfg["memory"]["pmp"]["usable_count"] = 16
    derived_cfg = BUILD_DIR / "sail_cfg_pmp64_usable16.json"
    derived_cfg.write_text(json.dumps(cfg, indent=2) + "\n", encoding="utf-8")

    tb_exe = base.build_verilator_tb(rvv_en=False)
    name = "bonus_a_pmp_warl0"
    asm_path = BUILD_DIR / f"{name}.S"
    elf_path = BUILD_DIR / f"{name}.elf"
    asm_path.write_text(ASM_SRC, encoding="utf-8")

    gcc_cmd = [
        "riscv64-unknown-elf-gcc",
        f"-march={MARCH}",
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
        raise RuntimeError(f"GCC failed:\n{res.stdout}\n{res.stderr}")

    htif_pc = base.get_symbol_address(elf_path, "_htif_halt")
    segs = base.parse_elf_segments(elf_path, BUILD_DIR, name)

    sail_log_path = BUILD_DIR / f"{name}.sail.log"
    sail_cmd = [
        str(base.SAIL_BIN),
        "--config",
        str(derived_cfg),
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
            f"Sail failed (rc={sail_res.returncode}):\n{sail_res.stdout}\n{sail_res.stderr}"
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
            f"Fursoy TB failed (rc={tb_res.returncode}):\n{tb_res.stdout}\n{tb_res.stderr}"
        )

    sail_steps = base.parse_sail_trace(sail_log_path.read_text(encoding="utf-8"))
    fur_events = [
        json.loads(line)
        for line in fur_trace_path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    summary = base.compare_traces(name, sail_steps, fur_events)
    matched = bool(summary["matched"])

    if matched:
        print(
            f"[PASS] {name}: {summary['sail_steps']} instructions matched 1-to-1 "
            f"(GPR={summary['gprs_checked']}, Traps={summary['traps_checked']}, 0 mismatches)"
        )
    else:
        print(f"[FAIL] {name}: {summary['mismatches'][0]}")

    report = {
        "schema_version": "fursoy.s4_m4.bonus_a_pmp.v1",
        "status": "pass" if matched else "fail",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "sail_config_derived": "pmp.count=64, usable_count=16 (derived in build/ from tools/sail/fursoy_s4_sail_config.json)",
        "elapsed_seconds": round(time.time() - t0, 2),
        "workload": summary,
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return 0 if matched else 1


if __name__ == "__main__":
    raise SystemExit(main())
