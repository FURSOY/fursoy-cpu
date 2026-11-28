#!/usr/bin/env python3
"""Fursoy Slice-3A Milestone S3A-M2c: Independent-Golden Unit & Torture Runner.

Builds and executes with Verilator --assert -Wall:
  1. fursoy_s2_l2 (NUM_HARTS=4, L2_SETS=512): Strict Invariant I1 1-cycle proof,
     same-set RDW forwarding, 8-way Tree-PLRU + pin masks, 6 random torture seeds (24k cyc).
  2. fursoy_s2_coherence_mgr (NUM_HARTS=4, L2_SETS=512): 4-hart independent-golden MESI
     + DRAM contention across 2 hot sets (5 random seeds: dirty victim evictions, PutM,
     upgrades, L1I/PTW snoops, C2 vs DMSHR_GRANT 1R1W arbitration, 0 SV assert failures).
"""

from __future__ import annotations

import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUILD_DIR = ROOT / "build/s3a_m2c_units"


def run_step(label: str, cmd: list[str]) -> None:
    print(f"[{label}] {' '.join(cmd)}", flush=True)
    t0 = time.monotonic()
    res = subprocess.run(cmd, cwd=ROOT)
    dt = time.monotonic() - t0
    if res.returncode != 0:
        raise RuntimeError(f"{label} failed with rc={res.returncode} ({dt:.1f}s)")
    print(f"[{label}] PASS ({dt:.1f}s)", flush=True)


def main() -> int:
    jobs = os.environ.get("FURSOY_JOBS", "6")
    BUILD_DIR.mkdir(parents=True, exist_ok=True)

    l2_mdir = BUILD_DIR / "obj_l2"
    run_step(
        "BUILD fursoy_s2_l2",
        [
            "verilator",
            "--cc",
            "--exe",
            "--build",
            "-O3",
            "-j",
            jobs,
            "--assert",
            "-Wall",
            "-Wno-DECLFILENAME",
            "-Irtl/core",
            "-Irtl/platform",
            "-GNUM_HARTS=4",
            "-GL2_SETS=512",
            "--top-module",
            "fursoy_s2_l2",
            "-Mdir",
            str(l2_mdir),
            "-CFLAGS",
            "-std=c++17 -O3",
            str(ROOT / "rtl/platform/fursoy_s2_l2.sv"),
            str(ROOT / "verification/s3a_m2c_l2_tb.cpp"),
        ],
    )
    run_step("RUN fursoy_s2_l2", [str(l2_mdir / "Vfursoy_s2_l2")])

    cmgr_mdir = BUILD_DIR / "obj_cmgr"
    run_step(
        "BUILD fursoy_s2_coherence_mgr",
        [
            "verilator",
            "--cc",
            "--exe",
            "--build",
            "-O3",
            "-j",
            jobs,
            "--assert",
            "-Wall",
            "-Wno-DECLFILENAME",
            "-Irtl/core",
            "-Irtl/platform",
            "-GNUM_HARTS=4",
            "-GL2_SETS=512",
            "--top-module",
            "fursoy_s2_coherence_mgr",
            "-Mdir",
            str(cmgr_mdir),
            "-CFLAGS",
            "-std=c++17 -O3",
            str(ROOT / "rtl/platform/fursoy_s2_coherence_mgr.sv"),
            str(ROOT / "verification/s3a_m2c_cmgr_tb.cpp"),
        ],
    )
    run_step("RUN fursoy_s2_coherence_mgr", [str(cmgr_mdir / "Vfursoy_s2_coherence_mgr")])

    print("[S3A-M2c UNITS] ALL 2/2 SUITES PASS", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
