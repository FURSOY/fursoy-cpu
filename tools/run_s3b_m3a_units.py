#!/usr/bin/env python3
"""Fursoy Slice-3B Milestone S3B-M3a: Standalone Independent-Golden Unit & Torture Runner.

Builds and executes with Verilator --assert -Wall:
  1. fursoy_s3_virtio_blk: MMIO v2 register map/config/errors, GET_ID, FLUSH,
     aligned/unaligned/chained IN & OUT, 64B-crossing headers, used.ring[7]
     straddle & >64-entry wraparound, OOB/capacity IOERR, UNSUPP, mid-DMA reset.
  2. fursoy_s2_coherence_mgr (NUM_HARTS=4, L2_SETS=512): Explicit verification of
     all 4 Mandatory Coherent DMA Rules (slice3-v1.md §4.3) + 5-seed 4-hart+DMA
     hot-set contention torture.

Writes build/s3b_m3a_units/s3b_m3a_units.json.
"""

from __future__ import annotations

import datetime as dt
import json
import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s3b_m3a_units"
OUT_JSON = BUILD_DIR / "s3b_m3a_units.json"


def run_step(label: str, cmd: list[str]) -> tuple[float, str]:
    print(f"[{label}] {' '.join(cmd)}", flush=True)
    t0 = time.monotonic()
    res = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    elapsed = time.monotonic() - t0
    if res.stdout:
        print(res.stdout, end="", flush=True)
    if res.returncode != 0:
        raise RuntimeError(f"{label} failed with rc={res.returncode} ({elapsed:.1f}s)")
    print(f"[{label}] PASS ({elapsed:.1f}s)", flush=True)
    return elapsed, res.stdout


def main() -> int:
    jobs = os.environ.get("FURSOY_JOBS", "6")
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    suites: dict[str, dict] = {}

    vblk_mdir = BUILD_DIR / "obj_virtio_blk"
    run_step(
        "BUILD fursoy_s3_virtio_blk",
        [
            "verilator", "--cc", "--exe", "--build", "-O3", "-j", jobs,
            "--assert", "-Wall", "-Wno-DECLFILENAME",
            "-Irtl/platform",
            "--top-module", "fursoy_s3_virtio_blk",
            "-Mdir", str(vblk_mdir),
            "-CFLAGS", "-std=c++17 -O3",
            str(ROOT / "rtl/platform/fursoy_s3_virtio_blk.sv"),
            str(ROOT / "verification/s3b_m3a_virtio_blk_tb.cpp"),
        ],
    )
    dt_v, out_v = run_step("RUN fursoy_s3_virtio_blk", [str(vblk_mdir / "Vfursoy_s3_virtio_blk")])
    suites["fursoy_s3_virtio_blk"] = {
        "status": "PASS",
        "runtime_seconds": round(dt_v, 2),
        "summary": out_v.strip().splitlines()[-1] if out_v.strip() else "",
    }

    cmgr_mdir = BUILD_DIR / "obj_cmgr_dma"
    run_step(
        "BUILD fursoy_s2_coherence_mgr (DMA)",
        [
            "verilator", "--cc", "--exe", "--build", "-O3", "-j", jobs,
            "--assert", "-Wall", "-Wno-DECLFILENAME",
            "-Irtl/core", "-Irtl/platform",
            "-GNUM_HARTS=4", "-GL2_SETS=512",
            "--top-module", "fursoy_s2_coherence_mgr",
            "-Mdir", str(cmgr_mdir),
            "-CFLAGS", "-std=c++17 -O3",
            str(ROOT / "rtl/platform/fursoy_s2_coherence_mgr.sv"),
            str(ROOT / "verification/s3b_m3a_cmgr_dma_tb.cpp"),
        ],
    )
    dt_c, out_c = run_step("RUN fursoy_s2_coherence_mgr (DMA)", [str(cmgr_mdir / "Vfursoy_s2_coherence_mgr")])
    suites["fursoy_s2_coherence_mgr_dma"] = {
        "status": "PASS",
        "runtime_seconds": round(dt_c, 2),
        "summary": out_c.strip().splitlines()[-1] if out_c.strip() else "",
    }

    report = {
        "milestone": "S3B-M3a",
        "status": "PASS",
        "generated_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "suites": suites,
    }
    OUT_JSON.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"[S3B-M3a UNITS] ALL 2/2 SUITES PASS -> {OUT_JSON.relative_to(ROOT)}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
