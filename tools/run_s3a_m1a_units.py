#!/usr/bin/env python3
"""Build and run Fursoy S3A-M1a standalone unit testbenches (vec_mul, vrat, int_iq, mem_iq)."""

from __future__ import annotations

import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "build/s3a_m1a_units"
JOBS = os.environ.get("FURSOY_JOBS", "6")

TESTS = [
    ("vec_mul", "fursoy_s1_vec_mul", ["rtl/core/fursoy_s1_vec_mul.sv"], "verification/s3a_m1a_vec_mul_tb.cpp"),
    ("vrat",    "fursoy_s1_vrat",    ["rtl/core/fursoy_s1_pkg.sv", "rtl/core/fursoy_s1_vrat.sv"], "verification/s3a_m1a_vrat_tb.cpp"),
    ("int_iq",  "fursoy_s1_int_iq",  ["rtl/core/fursoy_s1_pkg.sv", "rtl/core/fursoy_s1_int_iq.sv"], "verification/s3a_m1a_intiq_tb.cpp"),
    ("mem_iq",  "fursoy_s1_mem_iq",  ["rtl/core/fursoy_s1_pkg.sv", "rtl/core/fursoy_s1_mem_iq.sv"], "verification/s3a_m1a_memiq_tb.cpp"),
]


def main() -> int:
    BUILD.mkdir(parents=True, exist_ok=True)
    for name, top, rtl_files, tb in TESTS:
        mdir = BUILD / name
        mdir.mkdir(parents=True, exist_ok=True)
        exe = mdir / f"V{name}"
        cmd = [
            "verilator", "--cc", "--exe", "--build", "--assert", "-Wall",
            "-O3", "-j", JOBS,
            "--top-module", top,
            "-Irtl/core",
            "--Mdir", str(mdir),
            *[str(ROOT / f) for f in rtl_files],
            str(ROOT / tb),
            "-o", exe.name,
        ]
        print(f"\n>>> [UNIT BUILD] {name} ({top})...", flush=True)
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
    print("\nALL S3A-M1a STANDALONE UNIT TESTS PASSED (4/4)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
