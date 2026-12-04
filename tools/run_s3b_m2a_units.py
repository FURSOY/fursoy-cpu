#!/usr/bin/env python3
"""Fursoy S3B-M2a Independent PMP Unit Verification Runner (L2)."""

from __future__ import annotations

import json
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import compute_rtl_sha256, get_build_jobs  # noqa: E402

BUILD_DIR = ROOT / "build/s3b_m2a/unit_pmp"
REPORT_PATH = ROOT / "build/s3b_m2a/unit_pmp.json"


def main() -> int:
    t0 = time.monotonic()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    mdir = BUILD_DIR / "obj_dir"
    exe = mdir / "Vs3b_m2a_pmp_harness"
    tb_json = BUILD_DIR / "tb_out.json"

    jobs = get_build_jobs()
    cmd = [
        "verilator",
        "--cc", "--exe", "--build",
        "-j", str(jobs),
        "-Wall", "--assert",
        "-Wno-DECLFILENAME",
        "-Irtl/core",
        "--Mdir", str(mdir),
        "--top-module", "s3b_m2a_pmp_harness",
        str(ROOT / "rtl/core/fursoy_s1_pkg.sv"),
        str(ROOT / "rtl/core/fursoy_s1_pmp.sv"),
        str(ROOT / "rtl/core/fursoy_s1_pmp_check.sv"),
        str(ROOT / "verification/s3b_m2a_pmp_harness.sv"),
        str(ROOT / "verification/s3b_m2a_pmp_tb.cpp"),
        "-CFLAGS", "-O2 -std=c++17",
    ]
    res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if res.returncode != 0:
        print(res.stdout)
        print(res.stderr, file=sys.stderr)
        return res.returncode

    run = subprocess.run([str(exe), "--json", str(tb_json)], cwd=ROOT, capture_output=True, text=True)
    print(run.stdout, end="")
    if run.stderr:
        print(run.stderr, file=sys.stderr)

    tb_data = json.loads(tb_json.read_text(encoding="utf-8")) if tb_json.exists() else {"status": "FAIL"}
    payload = {
        "schema_version": "fursoy.s3b_m2a.unit_pmp.v1",
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
        "rtl_sha256": compute_rtl_sha256(),
        "elapsed_s": round(time.monotonic() - t0, 2),
        **tb_data,
    }
    REPORT_PATH.parent.mkdir(parents=True, exist_ok=True)
    REPORT_PATH.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    return 0 if (run.returncode == 0 and payload.get("status") == "PASS") else 1


if __name__ == "__main__":
    raise SystemExit(main())
