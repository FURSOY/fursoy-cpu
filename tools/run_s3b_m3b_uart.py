#!/usr/bin/env python3
"""Fursoy S3B-M3b Stage 1: UART RX FIFO Unit TB + Legacy TX TB + Canonical 500 MHz OpenSTA."""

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

import run_s3b_m3a_sta as m3a_sta  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s3b_m3b_uart"
OUT_JSON = BUILD_DIR / "s3b_m3b_uart.json"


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

    # 1. Build & run new S3B-M3b UART RX FIFO standalone unit TB
    rx_mdir = BUILD_DIR / "obj_uart_rx"
    run_step(
        "BUILD fursoy_s0_uart RX TB",
        [
            "verilator", "--cc", "--exe", "--build", "-O3", "-j", jobs,
            "--assert", "-Wall", "-Wno-DECLFILENAME",
            "-Irtl/platform", "--top-module", "fursoy_s0_uart",
            "-Mdir", str(rx_mdir),
            "-CFLAGS", "-std=c++17 -O3",
            str(ROOT / "rtl/platform/fursoy_s0_uart.sv"),
            str(ROOT / "verification/s3b_m3b_uart_rx_tb.cpp"),
        ],
    )
    dt_rx, out_rx = run_step("RUN fursoy_s0_uart RX TB", [str(rx_mdir / "Vfursoy_s0_uart")])

    # 2. Run legacy 24-scenario UART TX regression TB (tools/run_uart_s0.py)
    dt_tx, out_tx = run_step("RUN legacy run_uart_s0.py", [sys.executable, "-u", str(ROOT / "tools/run_uart_s0.py")])

    # 3. Canonical 500 MHz Nangate45 OpenSTA on updated fursoy_s0_uart
    sta_res = m3a_sta.run_logic_block(
        name="fursoy_s0_uart",
        sv_paths=[ROOT / "rtl/platform/fursoy_s0_uart.sv"],
        chparam="",
        params_dict={"BASE_ADDR": "64'h0000_0000_1000_0000", "RX_FIFO_DEPTH": 16},
        description="Lite-16550A MMIO UART + 16-Byte Synthesizable Circular RX FIFO",
        abc_d_primary=800,
        abc_d_fallback=1000,
        timeout_s=180,
        force=True,
    )
    ok_sta = m3a_sta.check_block(sta_res, expected_srams=0)
    if not ok_sta:
        raise RuntimeError(f"fursoy_s0_uart failed 500 MHz OpenSTA gate: {sta_res}")

    report = {
        "milestone": "S3B-M3b",
        "status": "PASS",
        "generated_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "uart_rx_unit_tb": {
            "status": "PASS",
            "runtime_seconds": round(dt_rx, 2),
            "summary": out_rx.strip().splitlines()[-1] if out_rx.strip() else "",
        },
        "uart_s0_legacy_tb": {
            "status": "PASS",
            "runtime_seconds": round(dt_tx, 2),
        },
        "opensta_500mhz": sta_res,
    }
    OUT_JSON.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"[S3B-M3b UART] ALL PASS -> {OUT_JSON.relative_to(ROOT)}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
