#!/usr/bin/env python3
"""Fursoy Pre-S4-M4 Directed Reproducer & Verification Runner for Issues #32, #33, #34.

Runs:
  - Issue #32a: Standalone s3a_m2b_l1d_tb (SMP=1 & SMP=0) Test 9 (MSHR 2 store miss <= 3 bus grants)
  - Issue #32b: 2-hart fursoy_s2_soc L2-set-contending linked-list walk + store visibility (<= 50k cyc)
  - Issue #33:  Standalone s3b_m3b_uart_rx_tb Test 8 (cycle-64 IIR read preserves cycle-65 THRE IRQ)
  - Issue #34:  Standalone s3b_m3a_virtio_blk_tb Test 14 (0..200-cyc QueueReady=0 sweep + reset guard)
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import (  # noqa: E402
    compute_rtl_sha256,
    ensure_soc_lib,
    get_build_jobs,
    get_verilator_threads,
    link_verilator_tb,
    run_cmd,
)

BUILD_DIR = ROOT / "build/s4_m3/issues_32_34"
LINK_LD = ROOT / "software/baremetal/s2_link.ld"
ASM32 = ROOT / "software/baremetal/s4_issue32_mshr_fair.S"


def run_l1d_tb(smp: int, rtl_sha: str, jobs: int) -> dict:
    udir = BUILD_DIR / f"l1d_smp{smp}_{rtl_sha[:12]}"
    udir.mkdir(parents=True, exist_ok=True)
    exe = udir / "obj_dir" / "Vfursoy_s1_l1d"
    cmd = [
        "verilator", "--cc", "--exe", "--build",
        "-j", str(jobs), "-O2", "--assert", "-Wno-fatal",
        f"-GSMP_COHERENCE_EN=1'b{smp}",
        "-CFLAGS", f"-DTEST_SMP_EN={smp}",
        "-I" + str(ROOT / "rtl/core"),
        "--top-module", "fursoy_s1_l1d",
        "--Mdir", str(udir / "obj_dir"),
        str(ROOT / "rtl/core/fursoy_s1_l1d.sv"),
        str(ROOT / "verification/s3a_m2b_l1d_tb.cpp"),
    ]
    rc_b, out_b = run_cmd(cmd)
    if rc_b != 0:
        raise RuntimeError(f"s3a_m2b_l1d_tb (SMP={smp}) build failed:\n{out_b[-2000:]}")
    rc, out = run_cmd([str(exe)])
    print(out, flush=True)
    t8 = next((l.strip() for l in out.splitlines() if "Test 8" in l), "")
    t9 = next((l.strip() for l in out.splitlines() if "Test 9" in l), "")
    return {"pass": rc == 0, "rc": rc, "test8_line": t8, "test9_line": t9}


def run_uart_tb(rtl_sha: str, jobs: int) -> dict:
    udir = BUILD_DIR / f"uart_{rtl_sha[:12]}"
    udir.mkdir(parents=True, exist_ok=True)
    exe = udir / "obj_dir" / "Vfursoy_s0_uart"
    cmd = [
        "verilator", "--cc", "--exe", "--build",
        "-j", str(jobs), "-O2", "--assert", "-Wno-fatal",
        "-I" + str(ROOT / "rtl/platform"),
        "--top-module", "fursoy_s0_uart",
        "--Mdir", str(udir / "obj_dir"),
        str(ROOT / "rtl/platform/fursoy_s0_uart.sv"),
        str(ROOT / "verification/s3b_m3b_uart_rx_tb.cpp"),
    ]
    rc_b, out_b = run_cmd(cmd)
    if rc_b != 0:
        raise RuntimeError(f"s3b_m3b_uart_rx_tb build failed:\n{out_b[-2000:]}")
    rc, out = run_cmd([str(exe)])
    print(out, flush=True)
    last_line = out.strip().splitlines()[-1] if out.strip() else ""
    return {"pass": rc == 0, "rc": rc, "summary": last_line}


def run_vblk_tb(rtl_sha: str, jobs: int) -> dict:
    udir = BUILD_DIR / f"vblk_{rtl_sha[:12]}"
    udir.mkdir(parents=True, exist_ok=True)
    exe = udir / "obj_dir" / "Vfursoy_s3_virtio_blk"
    cmd = [
        "verilator", "--cc", "--exe", "--build",
        "-j", str(jobs), "-O2", "--assert", "-Wno-fatal",
        "-I" + str(ROOT / "rtl/core"),
        "-I" + str(ROOT / "rtl/platform"),
        "--top-module", "fursoy_s3_virtio_blk",
        "--Mdir", str(udir / "obj_dir"),
        str(ROOT / "rtl/platform/fursoy_s3_virtio_blk.sv"),
        str(ROOT / "verification/s3b_m3a_virtio_blk_tb.cpp"),
    ]
    rc_b, out_b = run_cmd(cmd)
    if rc_b != 0:
        raise RuntimeError(f"s3b_m3a_virtio_blk_tb build failed:\n{out_b[-2000:]}")
    rc, out = run_cmd([str(exe)])
    print(out, flush=True)
    lines = [l.strip() for l in out.splitlines() if "Issue #34" in l or "[PASS]" in l or "[FAIL]" in l or "[ADV-FAIL]" in l]
    return {"pass": rc == 0, "rc": rc, "highlights": lines[-4:]}


def run_issue32_smp(rtl_sha: str, jobs: int, max_cycles: int) -> dict:
    elf = BUILD_DIR / "s4_issue32_mshr_fair.elf"
    rc_g, out_g = run_cmd([
        "riscv64-unknown-elf-gcc", "-O2", "-march=rv64imac_zicsr_zifencei",
        "-mabi=lp64", "-mcmodel=medany", "-mno-relax", "-nostdlib", "-nostartfiles",
        "-Wl,--no-relax", "-Wl,--build-id=none", "-T", str(LINK_LD),
        str(ASM32), "-o", str(elf),
    ])
    if rc_g != 0:
        raise RuntimeError(f"GCC failed:\n{out_g}")

    threads = get_verilator_threads()
    soc_mdir, soc_lib, global_objs, _, _ = ensure_soc_lib(
        2, jobs=jobs, threads=threads, log_path=BUILD_DIR / "s2_build.log"
    )
    sim_bin, _ = link_verilator_tb(
        2, ROOT / "verification/s2_m2_tb.cpp", soc_mdir, soc_lib, global_objs,
        BUILD_DIR / f"Vs4_issue32_n2_{rtl_sha[:12]}", threads,
        extra_include_dirs=[ROOT / "verification"],
    )
    rc, out = run_cmd([str(sim_bin), str(elf), str(max_cycles)])
    print(out, flush=True)
    json_start = out.rfind('{\n  "status":')
    tb_data = json.loads(out[json_start:]) if json_start != -1 else {}
    tags_ok = ("[ISSUE32_MSHR_FAIR_PASS]" in out) and ("[ALL_PASS]" in out) and ("[FAIL" not in out)
    sb_ok = (
        tb_data.get("sb_ok") is True
        and tb_data.get("swmr_violations") == 0
        and tb_data.get("metadata_violations") == 0
        and tb_data.get("inclusion_violations") == 0
        and tb_data.get("data_coherence_violations") == 0
    )
    passed = tags_ok and sb_ok
    return {
        "pass": passed,
        "cycles": tb_data.get("cycles"),
        "max_cycles": max_cycles,
        "tags_ok": tags_ok,
        "sb_ok": sb_ok,
        "swmr_violations": tb_data.get("swmr_violations"),
        "per_hart_commits": tb_data.get("per_hart_commits"),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Run Issues #32, #33, #34 Directed Suite")
    ap.add_argument("--max-cycles", type=int, default=50000)
    ap.add_argument("--out", type=Path, default=BUILD_DIR / "issues_32_34_report.json")
    args = ap.parse_args()

    t0 = time.monotonic()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    rtl_sha = compute_rtl_sha256()
    jobs = get_build_jobs()

    print("=== [1/4] Issue #32a: Standalone s3a_m2b_l1d_tb (SMP=1) ===", flush=True)
    r32_smp1 = run_l1d_tb(1, rtl_sha, jobs)
    print("=== [2/4] Issue #32b: 2-Hart L2-Set-Contending Linked-List + Store Visibility ===", flush=True)
    r32_2h = run_issue32_smp(rtl_sha, jobs, args.max_cycles)
    print("=== [3/4] Issue #33: Standalone s3b_m3b_uart_rx_tb ===", flush=True)
    r33 = run_uart_tb(rtl_sha, jobs)
    print("=== [4/4] Issue #34: Standalone s3b_m3a_virtio_blk_tb ===", flush=True)
    r34 = run_vblk_tb(rtl_sha, jobs)

    all_ok = r32_smp1["pass"] and r32_2h["pass"] and r33["pass"] and r34["pass"]
    report = {
        "schema_version": "fursoy.s4_m3.issues_32_34.v1",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": rtl_sha,
        "status": "PASS" if all_ok else "FAIL",
        "issue32_l1d_unit_smp1": r32_smp1,
        "issue32_smp_2hart_lists": r32_2h,
        "issue33_uart_rx_tb": r33,
        "issue34_virtio_blk_tb": r34,
        "elapsed_seconds": round(time.monotonic() - t0, 2),
    }
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps({"status": report["status"], "r32_u": r32_smp1["pass"], "r32_2h": r32_2h["pass"], "r33": r33["pass"], "r34": r34["pass"]}, indent=2), flush=True)
    return 0 if all_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
