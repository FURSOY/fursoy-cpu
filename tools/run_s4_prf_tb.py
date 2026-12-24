#!/usr/bin/env python3
"""Fursoy S4-M1b Standalone PRF 50k-Cycle Randomized Verification Runner.

Builds and executes tb/s4_prf_tb.cpp against rtl/core/fursoy_s1_prf.sv under
BOTH:
  1. Default / 45nm ASIC storage path
  2. -DFPGA_SYNTH 4-write-bank LVT + warm-reset mask + 1R1W distributed RAM path
Verifies 0 mismatches across 55,000+ randomized cycles, WAW/RAW collisions,
p0 hardwiring, exception/ack write gating, and mid-run warm resets.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUILD_DIR = ROOT / "build/s4_m1b/prf_tb"


def run_mode(name: str, extra_flags: list[str], cycles: int) -> dict:
    mdir = BUILD_DIR / name
    mdir.mkdir(parents=True, exist_ok=True)
    t0 = time.monotonic()
    cmd = [
        "verilator",
        "--cc", "--exe", "--build", "-j", "4",
        "--assert", "-Wall",
        "-Wno-DECLFILENAME",
        "-I" + str(ROOT / "rtl/core"),
        "--top-module", "fursoy_s1_prf",
        "-Mdir", str(mdir),
        *extra_flags,
        str(ROOT / "rtl/core/fursoy_s1_pkg.sv"),
        str(ROOT / "rtl/core/fursoy_s1_prf.sv"),
        str(ROOT / "tb/s4_prf_tb.cpp"),
    ]
    res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if res.returncode != 0:
        print(res.stdout)
        print(res.stderr, file=sys.stderr)
        raise RuntimeError(f"Verilator build failed for {name}")

    exe = mdir / "Vfursoy_s1_prf"
    run = subprocess.run([str(exe), "--cycles", str(cycles)], cwd=ROOT, capture_output=True, text=True)
    if run.returncode != 0:
        print(run.stdout)
        print(run.stderr, file=sys.stderr)
        raise RuntimeError(f"PRF TB failed for {name}")

    data = json.loads(run.stdout.strip().splitlines()[-1])
    data["mode"] = name
    data["wall_seconds"] = round(time.monotonic() - t0, 2)
    print(f"[S4-PRF-TB] {name:12s} | status={data['status']} | cycles={data['cycles']} | checks={data['checks']} | "
          f"waw={data['waw_collisions']} | raw={data['raw_bypasses']} | warm_rst={data['warm_resets']} | "
          f"mismatches={data['mismatches']} | {data['wall_seconds']}s", flush=True)
    return data


def main() -> int:
    ap = argparse.ArgumentParser(description="Run S4-M1b PRF 50k+ randomized TB (default + FPGA_SYNTH)")
    ap.add_argument("--cycles", type=int, default=55000)
    ap.add_argument("--out", type=Path, default=BUILD_DIR / "prf_tb_report.json")
    args = ap.parse_args()

    r_default = run_mode("default", [], args.cycles)
    r_fpga = run_mode("fpga_synth", ["-DFPGA_SYNTH"], args.cycles)
    all_pass = (r_default["status"] == "pass" and r_fpga["status"] == "pass")
    report = {
        "suite": "s4_m1b_prf_tb",
        "status": "pass" if all_pass else "fail",
        "modes": {"default": r_default, "fpga_synth": r_fpga},
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return 0 if all_pass else 1


if __name__ == "__main__":
    sys.exit(main())
