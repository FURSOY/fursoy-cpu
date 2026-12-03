#!/usr/bin/env python3
"""Fursoy Slice-3A Milestone S3A-M3b Layer-2 Standalone Unit & Torture Suite Runner.

Runs:
  1. New S3A-M3b CLZ Leading-Zero-Skip Divider unit/corner/abort/20k-random TB
     (verification/s3a_m3_div_tb.cpp)
  2. Updated S3A-M2b L1D Sync-SRAM + Stride Prefetcher unit/torture suite (SMP=0 & SMP=1)
     via tools/run_s3a_m2b_units.py
  3. Updated S3A-M2a BPU (6-table TAGE + 32-uBTB + 128-IBP + 32-RAS) + L1I + VRF suite
     via tools/run_s3a_m2a_units.py
  4. S3A-M1b & S3A-M1a standalone unit suites
"""

from __future__ import annotations

import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import compute_rtl_sha256, get_build_jobs  # noqa: E402

BUILD_DIR = ROOT / "build/s3a_m3_units"
SUMMARY_PATH = BUILD_DIR / "s3a_m3_units_summary.json"


def run_step(name: str, cmd: list[str], timeout_s: int = 900) -> dict:
    t0 = time.monotonic()
    print(f"[S3A-M3b-UNITS] Running {name}...", flush=True)
    res = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=timeout_s)
    dt_s = round(time.monotonic() - t0, 2)
    tail = "\n".join(res.stdout.splitlines()[-25:])
    print(tail, flush=True)
    if res.returncode != 0:
        raise RuntimeError(f"Unit suite '{name}' failed (rc={res.returncode})")
    return {"name": name, "status": "pass", "rc": 0, "wall_seconds": dt_s, "tail": tail}


def build_and_run_div_tb(jobs: int) -> dict:
    mdir = BUILD_DIR / "div_obj"
    mdir.mkdir(parents=True, exist_ok=True)
    exe = mdir / "Vs3a_m3_div_tb"
    t0 = time.monotonic()
    cmd_build = [
        "verilator",
        "--cc",
        "--exe",
        "--build",
        "-O3",
        "-j",
        str(jobs),
        "--assert",
        "-Wall",
        "-Wno-DECLFILENAME",
        "-Irtl/core",
        "--top-module",
        "fursoy_s1_divider",
        "-Mdir",
        str(mdir),
        "-o",
        str(exe),
        str(ROOT / "rtl/core/fursoy_s1_pkg.sv"),
        str(ROOT / "rtl/core/fursoy_s1_divider.sv"),
        str(ROOT / "verification/s3a_m3_div_tb.cpp"),
    ]
    print("[S3A-M3b-UNITS] Building & running s3a_m3_div_tb...", flush=True)
    b = subprocess.run(cmd_build, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=300)
    if b.returncode != 0:
        print(b.stdout[-2500:], flush=True)
        raise RuntimeError(f"Failed building s3a_m3_div_tb (rc={b.returncode})")
    r = subprocess.run([str(exe)], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=180)
    dt_s = round(time.monotonic() - t0, 2)
    print(r.stdout.strip(), flush=True)
    if r.returncode != 0:
        raise RuntimeError(f"s3a_m3_div_tb failed (rc={r.returncode})")
    return {"name": "s3a_m3_div_tb", "status": "pass", "rc": 0, "wall_seconds": dt_s, "output": r.stdout.strip()}


def main() -> int:
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    jobs = get_build_jobs()
    results = []
    results.append(build_and_run_div_tb(jobs))
    results.append(run_step("s3a_m2b_units_l1d_prefetch", [sys.executable, "-u", "tools/run_s3a_m2b_units.py"]))
    results.append(run_step("s3a_m2a_units_bpu_l1i_vrf", [sys.executable, "-u", "tools/run_s3a_m2a_units.py"]))
    results.append(run_step("s3a_m1b_units", [sys.executable, "-u", "tools/run_s3a_m1b_units.py"]))
    results.append(run_step("s3a_m1a_units", [sys.executable, "-u", "tools/run_s3a_m1a_units.py"]))
    summary = {
        "milestone": "S3A-M3b",
        "rtl_sha256": compute_rtl_sha256(),
        "status": "PASS",
        "suites": results,
    }
    SUMMARY_PATH.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(f"\n[S3A-M3b-UNITS] ALL {len(results)}/{len(results)} UNIT SUITES PASSED!", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
