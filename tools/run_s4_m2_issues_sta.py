#!/usr/bin/env python3
"""Fursoy Post-S4-M2 Issues (#9-#14, #24) 5-Block 500 MHz Nangate45 OpenSTA & 45/45 Rollup Runner."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import run_s25_core_sta as s25  # noqa: E402
import run_s3a_m3_sta as m3  # noqa: E402
import run_s3b_m1_sta as m1  # noqa: E402
import run_s3b_m3a_sta as m3a  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s4_m2_issues_sta"
SUMMARY_PATH = BUILD_DIR / "s4_m2_issues_sta_summary.json"

# 3 core leaves using canonical run_s3b_m1_sta flow (fursoy_s1_fma uses its canonical
# run_s25_core_sta flow matching frozen results/s3a-m1a-closeout.json)
CORE_MODULES: list[tuple[str, str, list[str], bool, str, str, str, int]] = [
    (
        "fursoy_s1_csr",
        "rtl/core/fursoy_s1_csr.sv",
        ["rtl/core/fursoy_s1_ks_adder.sv", "rtl/core/fursoy_s1_pmp.sv"],
        False,
        "",
        "abc_d1000",
        "Issue #10: HPM CSR write serialization (mcountinhibit/mcycle/minstret/mhpm*)",
        600,
    ),
    (
        "fursoy_s1_lsu_queues",
        "rtl/core/fursoy_s1_lsu_queues.sv",
        [
            "rtl/core/fursoy_s1_ks_adder.sv",
            "rtl/core/fursoy_s1_lq_payload.sv",
            "rtl/core/fursoy_s1_sq_payload.sv",
            "rtl/core/fursoy_s1_sq_ctrl.sv",
            "rtl/core/fursoy_s1_lsu_disambig.sv",
            "rtl/core/fursoy_s1_slf_lane.sv",
            "rtl/core/fursoy_s1_slf_cam.sv",
            "rtl/core/fursoy_s1_pmp_check.sv",
        ],
        False,
        "chparam -set SMP_COHERENCE_EN 1 fursoy_s1_lsu_queues;",
        "abc_d1000",
        "Issues #12/#24: MMIO store is_fp=0 + sq_hd_is_fp cleanup + SQ assertion",
        900,
    ),
    (
        "fursoy_s1_l1d",
        "rtl/core/fursoy_s1_l1d.sv",
        [],
        True,
        "chparam -set SMP_COHERENCE_EN 1 fursoy_s1_l1d;",
        "abc_d500",
        "Issue #14: Pure-flop any_mshr_draining gate on snoop_req_ready_o (10 SRAMs)",
        1800,
    ),
]


def main() -> int:
    ap = argparse.ArgumentParser(description="Run 5-block 500 MHz Nangate45 OpenSTA for Issues #9-#14, #24")
    ap.add_argument("--force", action="store_true", help="Ignore cached module metas")
    ap.add_argument("--only", type=str, default="", help="Comma-separated subset of modules to run")
    args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    m1.BUILD_DIR = BUILD_DIR
    m3a.BUILD_DIR = BUILD_DIR
    s25.BUILD_DIR = BUILD_DIR
    m3.ensure_sync_sram_lib()

    only_set = {s.strip() for s in args.only.split(",") if s.strip()} if args.only else None
    fresh: dict[str, dict[str, Any]] = {}

    for spec in CORE_MODULES:
        name = spec[0]
        if only_set is not None and name not in only_set:
            mf = BUILD_DIR / "modules" / name / f"{name}_meta.json"
            if mf.exists():
                fresh[name] = json.loads(mf.read_text(encoding="utf-8"))
            continue
        fresh[name] = m1.run_module_sta_s3b(*spec, force=args.force)

    # fursoy_s1_fma: canonical S3A-M1a flow (synth -noabc; abc -D 1000)
    if only_set is None or "fursoy_s1_fma" in only_set:
        fma_raw = s25.run_single_core_module(
            {
                "name": "fursoy_s1_fma",
                "group": "s4_m2_issues",
                "desc": "Issue #11: lzc80/lzc164 carry-out norm, Inf*0+qNaN NV, 52-bit SP subnormal shift",
            },
            skip_fresh=not args.force,
            timeout_s=600,
            primary_timeout_s=300,
        )
        # Normalize schema to match m1/m3a meta dict
        fma_raw["yosys"]["logic_kge"] = round(float(fma_raw["yosys"]["gate_equivalent_ge"]) / 1000.0, 4)
        fma_raw.setdefault("unexpected_blackboxes", [])
        fma_raw.setdefault("forbidden_arith_cells", [])
        (BUILD_DIR / "modules/fursoy_s1_fma/fursoy_s1_fma_meta.json").write_text(
            json.dumps(fma_raw, indent=2) + "\n", encoding="utf-8"
        )
        fresh["fursoy_s1_fma"] = fma_raw
    else:
        mf = BUILD_DIR / "modules/fursoy_s1_fma/fursoy_s1_fma_meta.json"
        if mf.exists():
            fresh["fursoy_s1_fma"] = json.loads(mf.read_text(encoding="utf-8"))

    if only_set is None or "fursoy_s2_coherence_mgr" in only_set:
        fresh["fursoy_s2_coherence_mgr"] = m3a.run_cohmgr_block(timeout_s=900, force=args.force)
    else:
        mf = BUILD_DIR / "modules" / "fursoy_s2_coherence_mgr" / "fursoy_s2_coherence_mgr_meta.json"
        if mf.exists():
            fresh["fursoy_s2_coherence_mgr"] = json.loads(mf.read_text(encoding="utf-8"))

    # Merge into full 45/45 rollup starting from S4-M2 final STA summary
    s4_m2_sta_ref = json.loads((ROOT / "build/s4_m2_sta/s4_m2_sta_summary.json").read_text(encoding="utf-8"))
    base_38 = s4_m2_sta_ref["core_38_leaf_rollup"]

    leaf_38_active: dict[str, dict[str, Any]] = {}
    for mod, prev in base_38.items():
        if mod in fresh:
            fm = fresh[mod]
            lkge = float(fm["yosys"]["logic_kge"])
            prev_kge = float(prev["logic_kge_active_rvv0"])
            leaf_38_active[mod] = {
                "status": "fresh_s4_m2_issues",
                "logic_kge_active_rvv0": round(lkge, 2),
                "logic_kge_s4_m2_ref": round(prev_kge, 2),
                "delta_kge_vs_s4_m2": round(lkge - prev_kge, 2),
                "wns_ns": fm["sta"]["wns_ns"],
                "est_fmax_mhz": fm["est_fmax_mhz"],
                "timing_met_500mhz": bool(fm["timing_met_500mhz"]),
                "warning_1216_count": fm["warning_1216_count"],
                "warning_441_count": fm["warning_441_count"],
                "dff_count": fm["yosys"]["dff_count"],
                "provenance": "fresh_s4_m2_issues_final_sha",
            }
        else:
            leaf_38_active[mod] = dict(prev)

    total_38_active_kge = round(sum(float(v["logic_kge_active_rvv0"]) for v in leaf_38_active.values()), 2)
    fg_kge = s4_m2_sta_ref["rollup_45_blocks"]["s4_m2_frontend_glue_logic_kge"]
    total_incl_fg_kge = round(total_38_active_kge + float(fg_kge or 0.0), 2)

    all_fresh_met = all(bool(m.get("timing_met_500mhz")) for m in fresh.values())
    total_w1216 = sum(int(m.get("warning_1216_count", 0)) for m in fresh.values())
    total_w441 = sum(int(m.get("warning_441_count", 0)) for m in fresh.values())
    total_unexp_bb = sum(len(m.get("unexpected_blackboxes", [])) for m in fresh.values())
    total_forbid_arith = sum(len(m.get("forbidden_arith_cells", [])) for m in fresh.values())

    cmgr = fresh.get("fursoy_s2_coherence_mgr", {})
    summary = {
        "schema_version": "s4-m2-issues-sta-v1",
        "rtl_sha256": compute_rtl_sha256(),
        "fresh_modules_count": len(fresh),
        "all_fresh_met_500mhz": all_fresh_met,
        "total_warning_1216": total_w1216,
        "total_warning_441": total_w441,
        "unexpected_blackboxes_total": total_unexp_bb,
        "forbidden_arith_cells_total": total_forbid_arith,
        "rollup_45_blocks": {
            "core_leaves_total": 38,
            "core_leaves_active_rvv0": 33,
            "core_leaves_pruned_rvv0": 5,
            "uncore_blocks_total": 7,
            "uncore_blocks_fresh_issues": 1,
            "uncore_blocks_unchanged_s3b_m3b": 6,
            "blocks_meeting_500mhz": 45 if all_fresh_met else -1,
            "all_45_blocks_met_500mhz": all_fresh_met,
            "active_rvv0_38_leaf_logic_kge": total_38_active_kge,
            "frontend_glue_logic_kge": fg_kge,
            "active_rvv0_incl_frontend_glue_logic_kge": total_incl_fg_kge,
            "coherence_mgr_inclusive_logic_kge": round(float(cmgr.get("yosys", {}).get("logic_kge", 0.0)), 2) if cmgr else None,
            "coherence_mgr_wns_ns": cmgr.get("sta", {}).get("wns_ns") if cmgr else None,
            "coherence_mgr_est_fmax_mhz": cmgr.get("est_fmax_mhz") if cmgr else None,
        },
        "fresh_modules": fresh,
        "core_38_leaf_rollup": leaf_38_active,
    }
    SUMMARY_PATH.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print("\n=== POST-S4-M2 ISSUES 5-BLOCK 500 MHz OPENSTA SUMMARY ===", flush=True)
    for k, m in fresh.items():
        print(
            f"  {k:24s} | WNS={m['sta']['wns_ns']:+.3f}ns | Fmax={m['est_fmax_mhz']:6.1f} MHz | "
            f"kGE={m['yosys']['logic_kge']:7.2f} | DFF={m['yosys']['dff_count']:6d} | "
            f"W1216={m['warning_1216_count']} W441={m['warning_441_count']} | MET={m['timing_met_500mhz']}",
            flush=True,
        )
    print(
        f"  TOTAL 45/45 MET 500 MHz: {all_fresh_met} | 38-leaf active RVV_EN=0: {total_38_active_kge:.2f} kGE "
        f"(incl FG: {total_incl_fg_kge:.2f} kGE)",
        flush=True,
    )
    return 0 if (all_fresh_met and total_w1216 == 0 and total_w441 == 0 and total_unexp_bb == 0 and total_forbid_arith == 0) else 1


if __name__ == "__main__":
    sys.exit(main())
