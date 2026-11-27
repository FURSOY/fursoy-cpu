#!/usr/bin/env python3
"""Build and run Fursoy S3A-M2b standalone fursoy_s1_l1d sync-SRAM unit & torture TB (SMP=0 and SMP=1)."""

from __future__ import annotations

import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "build/s3a_m2b_units"
JOBS = os.environ.get("FURSOY_JOBS", "6")

CONFIGS = [
    ("l1d_up",  0),
    ("l1d_smp", 1),
]


def main() -> int:
    BUILD.mkdir(parents=True, exist_ok=True)
    for name, smp_en in CONFIGS:
        mdir = BUILD / name
        mdir.mkdir(parents=True, exist_ok=True)
        exe = mdir / f"V{name}"
        cmd = [
            "verilator", "--cc", "--exe", "--build", "--assert", "-Wall",
            "-O3", "-j", JOBS,
            "--top-module", "fursoy_s1_l1d",
            f"-GSMP_COHERENCE_EN=1'b{smp_en}",
            "-CFLAGS", f"-DTEST_SMP_EN={smp_en}",
            "-Irtl/core",
            "--Mdir", str(mdir),
            str(ROOT / "rtl/core/fursoy_s1_pkg.sv"),
            str(ROOT / "rtl/core/fursoy_s3_sram_macros.sv"),
            str(ROOT / "rtl/core/fursoy_s1_l1d.sv"),
            str(ROOT / "verification/s3a_m2b_l1d_tb.cpp"),
            "-o", exe.name,
        ]
        print(f"\n>>> [UNIT BUILD] {name} (fursoy_s1_l1d, SMP_COHERENCE_EN={smp_en})...", flush=True)
        t0 = time.time()
        res = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        (mdir / "build.log").write_text(res.stdout, encoding="utf-8")
        if res.returncode != 0:
            print(res.stdout, file=sys.stderr)
            return res.returncode
        print(f"    built in {time.time() - t0:.1f}s; running...", flush=True)
        run = subprocess.run([str(exe)], cwd=ROOT)
        if run.returncode != 0:
            print(f"ERROR: unit test {name} failed (rc={run.returncode})", file=sys.stderr)
            return run.returncode
    print("\nALL S3A-M2b STANDALONE L1D SYNC-SRAM UNIT & TORTURE TESTS PASSED (2/2 CONFIGS)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
