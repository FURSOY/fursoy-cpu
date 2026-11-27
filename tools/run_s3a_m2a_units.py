#!/usr/bin/env python3
"""Build and run Fursoy S3A-M2a standalone sync-SRAM unit & torture TBs (L1I, BPU, VRF)."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "build/s3a_m2a_units"
JOBS = os.environ.get("FURSOY_JOBS", "6")

UNITS = [
    (
        "s3a_m2a_l1i",
        "fursoy_s1_l1i",
        [
            ROOT / "rtl/core/fursoy_s1_pkg.sv",
            ROOT / "rtl/core/fursoy_s3_sram_macros.sv",
            ROOT / "rtl/core/fursoy_s1_l1i.sv",
        ],
        ROOT / "verification/s3a_m2a_l1i_tb.cpp",
    ),
    (
        "s3a_m2a_bpu",
        "fursoy_s1_bpu",
        [
            ROOT / "rtl/core/fursoy_s1_pkg.sv",
            ROOT / "rtl/core/fursoy_s3_sram_macros.sv",
            ROOT / "rtl/core/fursoy_s1_bpu.sv",
        ],
        ROOT / "verification/s3a_m2a_bpu_tb.cpp",
    ),
    (
        "s3a_m2a_vrf",
        "fursoy_s1_vrf",
        [
            ROOT / "rtl/core/fursoy_s1_pkg.sv",
            ROOT / "rtl/core/fursoy_s3_sram_macros.sv",
            ROOT / "rtl/core/fursoy_s1_vrf.sv",
        ],
        ROOT / "verification/s3a_m2a_vrf_tb.cpp",
    ),
]


def main() -> int:
    BUILD.mkdir(parents=True, exist_ok=True)
    for name, top, srcs, tb in UNITS:
        mdir = BUILD / name
        exe = mdir / f"V{top}"
        cmd = [
            "verilator",
            "--cc",
            "--exe",
            "--build",
            "-j",
            JOBS,
            "-O3",
            "-Wall",
            "--assert",
            f"-I{ROOT / 'rtl/core'}",
            "--top-module",
            top,
            "-Mdir",
            str(mdir),
            "-CFLAGS",
            "-std=c++17 -O3",
            *[str(s) for s in srcs],
            str(tb),
        ]
        print(f"\n>>> [UNIT BUILD] {name} ({top})...", flush=True)
        r = subprocess.run(cmd, cwd=ROOT)
        if r.returncode != 0:
            print(f"[FAIL] Build failed for {name}", file=sys.stderr)
            return r.returncode
        print(f">>> [UNIT RUN]   {name}...", flush=True)
        r = subprocess.run([str(exe)], cwd=ROOT)
        if r.returncode != 0:
            print(f"[FAIL] Unit TB failed for {name}", file=sys.stderr)
            return r.returncode
    print("\n[S3A-M2a UNITS] ALL 3/3 SYNC-SRAM UNIT TBs PASSED (L1I, BPU, VRF).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
