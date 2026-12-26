#!/usr/bin/env python3
"""Fursoy Issue #11 Standalone >=1,000,000-Vector Differential FMA Runner."""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s4_fma_diff"


def main() -> int:
    ap = argparse.ArgumentParser(description="Run standalone >=1M-vector differential FMA testbench")
    ap.add_argument("--vectors", type=int, default=1050000, help="Total FMA vectors to test (>=1,000,000)")
    ap.add_argument("--jobs", type=int, default=6)
    ap.add_argument("--out", type=str, default=str(BUILD_DIR / "fma_diff_report.json"))
    args = ap.parse_args()

    t0 = time.monotonic()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    obj_dir = BUILD_DIR / "obj_dir"
    bin_path = obj_dir / "Vfursoy_s1_fma"

    rtl_sha = compute_rtl_sha256()
    print(f"[S4-FMA-DIFF] Building Vfursoy_s1_fma (rtl_sha256={rtl_sha[:12]}...)...", flush=True)
    vcmd = [
        "verilator", "--cc", "--exe", "--build",
        "-j", str(args.jobs),
        "-O3", "--x-assign", "fast", "--x-initial", "fast",
        "-Wall", "--assert",
        "--Mdir", str(obj_dir),
        "--top-module", "fursoy_s1_fma",
        "-I" + str(ROOT / "rtl/core"),
        "-CFLAGS", "-O3 -std=c++17 -fno-fast-math -ffp-contract=off -frounding-math",
        str(ROOT / "rtl/core/fursoy_s1_fma.sv"),
        str(ROOT / "tb/s4_fma_diff_tb.cpp"),
    ]
    subprocess.run(vcmd, check=True)

    print(f"[S4-FMA-DIFF] Running {args.vectors:,} vectors (SP+DP, 14 ops, 5 rounding modes + DYN)...", flush=True)
    t_run = time.monotonic()
    res = subprocess.run([str(bin_path), str(args.vectors)], capture_output=True, text=True)
    run_s = time.monotonic() - t_run
    if res.stderr:
        print(res.stderr, file=sys.stderr, end="")
    print(res.stdout.strip(), flush=True)
    if res.returncode != 0:
        return res.returncode

    data = json.loads(res.stdout.strip().splitlines()[-1])
    data["rtl_sha256"] = rtl_sha
    data["sim_seconds"] = round(run_s, 3)
    data["elapsed_seconds"] = round(time.monotonic() - t0, 3)
    out_p = Path(args.out)
    out_p.parent.mkdir(parents=True, exist_ok=True)
    out_p.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    print(
        f"[S4-FMA-DIFF] {data['status']} | vectors={data['vectors_checked']:,} "
        f"(SP={data['sp_vectors']:,}, DP={data['dp_vectors']:,}) | "
        f"mismatches={data['mismatches']} | {run_s:.2f}s -> {out_p}",
        flush=True,
    )
    return 0 if data["status"] == "PASS" and data["mismatches"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
