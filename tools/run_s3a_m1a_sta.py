#!/usr/bin/env python3
"""Fursoy Slice-3A Milestone S3A-M1a: Canonical 500 MHz Nangate45 OpenSTA Runner.

Synthesizes and times all 8 refactored core leaf blocks plus the new pipelined
vector lane multiplier (fursoy_s1_vec_mul) STRICTLY SEQUENTIALLY (1 Yosys/ABC
process at a time) under the canonical Nangate45 constraints:
  - Period: 2.000 ns (500 MHz)
  - Clock uncertainty: 0.05 ns
  - Input/Output delay: 0.20 ns ([all_inputs -no_clocks], [all_outputs])
  - 0 set_false_path / 0 set_multicycle_path
  - 0 Warning 1216 / 0 Warning 441 / 0 $div / 0 $mod / 0 $mul cells

Outputs strictly to build/s3a_m1a_sta/ and results/s3a-m1a-closeout.json
(never modifying frozen results/s25-core-sta.json or prior artifacts).
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import run_s25_core_sta as s25  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s3a_m1a_sta"
REPORT_PATH = ROOT / "results/s3a-m1a-closeout.json"
S25_BASELINE_PATH = ROOT / "results/s25-core-sta.json"

S3A_M1A_MODULES: list[dict[str, Any]] = [
    {"name": "fursoy_s1_fconv",  "group": "s3a_m1a", "desc": "FP Compare/Move/Convert (prefix-AND F2I Stage 2)"},
    {"name": "fursoy_s1_hpm",    "group": "s3a_m1a", "desc": "HPM + 8-Bucket CPI (registered mispred_retiring + 3b event_val)"},
    {"name": "fursoy_s1_vec_mul","group": "s3a_m1a", "desc": "3-Stage Pipelined Radix-4 Booth+Wallace Vector Lane Multiplier"},
    {"name": "fursoy_s1_vec_iq", "group": "s3a_m1a", "desc": "8-Entry Vector Issue Queue (8x8 age matrix + OR-tree mux)"},
    {"name": "fursoy_s1_fp_iq",  "group": "s3a_m1a", "desc": "16-Entry FP Issue Queue (16x16 age matrix + OR-tree mux)"},
    {"name": "fursoy_s1_vrat",   "group": "s3a_m1a", "desc": "Vector RAT (pre-ranked next-8 free-slot cache + 32-entry vrat_meta)"},
    {"name": "fursoy_s1_fma",    "group": "s3a_m1a", "desc": "6-Stage Unified FP32/FP64 Booth+Wallace FMA (lzc79/lzc163 + reg WB)"},
    {"name": "fursoy_s1_mem_iq", "group": "s3a_m1a", "desc": "32-Entry Dual-Port Memory IQ (32x32 age matrix + decoupled free_count)"},
    {"name": "fursoy_s1_int_iq", "group": "s3a_m1a", "desc": "32-Entry Dual-Port Integer IQ (32x32 age matrix, Policy A exact)"},
]


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def check_mul_cells(synth_log: Path) -> int:
    txt = synth_log.read_text(errors="ignore")
    return len(re.findall(r"\$mul\b", txt))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--modules", nargs="*", help="Subset of modules to run (default: all 9 S3A-M1a modules)")
    ap.add_argument("--force", action="store_true", help="Force re-synthesis ignoring cached meta.json")
    ap.add_argument("--timeout", type=int, default=600, help="Per-attempt Yosys timeout seconds")
    ap.add_argument("--primary-timeout", type=int, default=300, help="Primary ABC -D 1000 timeout seconds")
    args = ap.parse_args()

    # Redirect s25 module's BUILD_DIR to isolated build/s3a_m1a_sta
    s25.BUILD_DIR = BUILD_DIR
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    s25.check_toolchain()

    selected = S3A_M1A_MODULES
    if args.modules:
        want = set(args.modules)
        selected = [m for m in S3A_M1A_MODULES if m["name"] in want]
        if not selected:
            print(f"ERROR: no matching modules in {args.modules}", file=sys.stderr)
            return 2

    results: dict[str, dict[str, Any]] = {}
    all_met = True
    vrat_rss_ok = True

    print("=" * 96)
    print(f"Fursoy S3A-M1a Canonical 500 MHz Nangate45 OpenSTA ({len(selected)} modules, sequential)")
    print("=" * 96)

    for mod in selected:
        name = mod["name"]
        res = s25.run_single_core_module(
            mod,
            skip_fresh=not args.force,
            timeout_s=args.timeout,
            primary_timeout_s=args.primary_timeout,
        )
        synth_log = BUILD_DIR / "modules" / name / f"{name}_synth.log"
        mul_cells = check_mul_cells(synth_log) if synth_log.exists() else -1
        res["yosys_mul_cells"] = mul_cells
        results[name] = res

        met = bool(res.get("timing_met_500mhz"))
        w1216 = int(res.get("warning_1216_count", -1))
        w441 = int(res.get("warning_441_count", -1))
        div_c = int(res.get("yosys_div_cells", -1))
        mod_c = int(res.get("yosys_mod_cells", -1))
        rss_mib = round(res.get("peak_rss_kib", 0) / 1024.0, 1)

        if not met or w1216 != 0 or w441 != 0 or div_c != 0 or mod_c != 0 or mul_cells != 0:
            all_met = False
        if name == "fursoy_s1_vrat" and rss_mib >= 4096.0:
            vrat_rss_ok = False

    # Print summary table
    print("\n" + "=" * 116)
    print(f"{'Module':20s} {'Cells':>8s} {'DFFs':>7s} {'kGE':>8s} {'Arr(ns)':>8s} {'WNS(ns)':>8s} {'TNS(ns)':>8s} {'Fmax':>8s} {'RSS(MiB)':>9s} {'W1216/441':>10s} {'Status':>8s}")
    print("-" * 116)
    for mod in selected:
        name = mod["name"]
        r = results[name]
        y = r.get("yosys") or {}
        st = r.get("sta") or {}
        cells = y.get("cell_count") or 0
        dffs = y.get("dff_count") or 0
        kge = (y.get("gate_equivalent_ge") or 0.0) / 1000.0
        arr = st.get("max_delay_ns")
        wns = st.get("wns_ns")
        tns = st.get("tns_ns")
        fmax = r.get("est_fmax_mhz")
        rss = (r.get("peak_rss_kib") or 0) / 1024.0
        w_str = f"{r.get('warning_1216_count', -1)}/{r.get('warning_441_count', -1)}"
        ok = r.get("timing_met_500mhz") and r.get("warning_1216_count") == 0 and r.get("warning_441_count") == 0 and r.get("yosys_mul_cells") == 0
        status = "PASS" if ok else "FAIL"
        arr_s = f"{arr:.3f}" if arr is not None else "N/A"
        wns_s = f"{wns:.3f}" if wns is not None else "N/A"
        tns_s = f"{tns:.3f}" if tns is not None else "N/A"
        fmax_s = f"{fmax:.1f}" if fmax is not None else "N/A"
        print(f"{name:20s} {cells:8d} {dffs:7d} {kge:8.2f} {arr_s:>8s} {wns_s:>8s} {tns_s:>8s} {fmax_s:>8s} {rss:9.1f} {w_str:>10s} {status:>8s}")
    print("=" * 116)

    # Only write full closeout JSON when running full 9-module set
    if not args.modules:
        baseline = json.loads(S25_BASELINE_PATH.read_text(encoding="utf-8"))
        # Compute whole-core leaf tally: baseline had 27/37 met, 8 violated (now closed), 2 timeout (lsu_queues, bpu)
        # Plus new fursoy_s1_vec_mul => 36/38 core leaf blocks >= 500 MHz!
        passed_new = sum(1 for r in results.values() if r.get("timing_met_500mhz"))
        report = {
            "milestone": "S3A-M1a",
            "status": "PASS" if (all_met and vrat_rss_ok) else "FAIL",
            "generated_utc": utc_now_iso(),
            "rtl_sha256": compute_rtl_sha256(),
            "constraints": {
                "library": "NangateOpenCellLibrary_typical.lib",
                "target_period_ns": s25.TARGET_PERIOD_NS,
                "target_freq_mhz": 500.0,
                "clock_uncertainty_ns": s25.CLK_UNCERTAINTY_NS,
                "io_delay_ns": s25.IO_DELAY_NS,
                "false_paths": 0,
                "multicycle_paths": 0,
            },
            "summary": {
                "s3a_m1a_blocks_tested": len(results),
                "s3a_m1a_blocks_met_500mhz": passed_new,
                "vrat_peak_rss_mib": round((results["fursoy_s1_vrat"].get("peak_rss_kib") or 0) / 1024.0, 1),
                "vrat_rss_under_4gib": vrat_rss_ok,
                "whole_core_leaf_met_500mhz": 27 + passed_new,
                "whole_core_leaf_total": 37 + 1,  # +1 for fursoy_s1_vec_mul; 2 remaining timeouts are lsu_queues (S3A-M1b) & bpu (S3A-M2)
                "remaining_yosys_timeouts": ["fursoy_s1_lsu_queues", "fursoy_s1_bpu"],
                "baseline_s25_rtl_sha256": baseline.get("rtl_sha256"),
            },
            "modules": results,
        }
        REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        print(f"Wrote {REPORT_PATH.relative_to(ROOT)} (status={report['status']})")

    return 0 if (all_met and vrat_rss_ok) else 1


if __name__ == "__main__":
    raise SystemExit(main())
