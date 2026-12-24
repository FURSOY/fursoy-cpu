#!/usr/bin/env python3
"""Fursoy S4-M1b Guard A 50k+ Cycle Independent ROB Golden Model Verification Runner.

Builds and executes tb/s4_rob_golden_tb.cpp against rtl/core/fursoy_s1_rob.sv
with RVV_EN=0 (default) and verifies 0 mismatches across directed torture cases
and 55,000+ randomized cycles.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUILD_DIR = ROOT / "build/s4_m1b/rob_golden"


def main() -> int:
    ap = argparse.ArgumentParser(description="Run S4-M1b Guard A ROB 50k+ C++ Golden Model")
    ap.add_argument("--cycles", type=int, default=55000)
    ap.add_argument("--out", type=Path, default=BUILD_DIR / "rob_golden_report.json")
    args = ap.parse_args()

    mdir = BUILD_DIR / "obj_dir"
    mdir.mkdir(parents=True, exist_ok=True)
    t0 = time.monotonic()
    cmd = [
        "verilator",
        "--cc", "--exe", "--build", "-j", "4",
        "--assert", "-Wall",
        "-Wno-DECLFILENAME",
        "-I" + str(ROOT / "rtl/core"),
        "--top-module", "fursoy_s1_rob",
        "-Mdir", str(mdir),
        str(ROOT / "rtl/core/fursoy_s1_pkg.sv"),
        str(ROOT / "rtl/core/fursoy_s1_rob.sv"),
        str(ROOT / "tb/s4_rob_golden_tb.cpp"),
    ]
    res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if res.returncode != 0:
        print(res.stdout)
        print(res.stderr, file=sys.stderr)
        return 1

    exe = mdir / "Vfursoy_s1_rob"
    run = subprocess.run([str(exe), "--cycles", str(args.cycles)], cwd=ROOT, capture_output=True, text=True)
    if run.returncode != 0:
        print(run.stdout)
        print(run.stderr, file=sys.stderr)
        return 1

    data = json.loads(run.stdout.strip().splitlines()[-1])
    data["suite"] = "s4_m1b_rob_golden_guard_a"
    data["wall_seconds"] = round(time.monotonic() - t0, 2)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    print(
        f"[S4-ROB-GOLDEN] status={data['status']} | cycles={data['cycles']} | "
        f"retires={data['total_retires']} | traps={data['total_traps']} | replays={data['total_replays']} | "
        f"rec={data['total_recoveries']} | rec+older_exc={data['same_cyc_rec_plus_older_exc']} | "
        f"replay+exc={data['same_cyc_replay_plus_exc']} | multi_exc={data['multi_port_exc_cycles']} | "
        f"mismatches={data['mismatches']} | {data['wall_seconds']}s",
        flush=True,
    )
    return 0 if data["status"] == "pass" else 1


if __name__ == "__main__":
    sys.exit(main())
