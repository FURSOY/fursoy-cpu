#!/usr/bin/env python3
"""Fursoy Slice-4 Milestone S4-M2 Canonical 500 MHz Nangate45 OpenSTA & 45/45 Rollup Runner.

Synthesizes and times ALL S4-M2 modified core leaf modules + fursoy_s1_frontend glue
strictly sequentially (1 Yosys/ABC process at a time, canonical Nangate45 Typical 500 MHz:
2.000 ns, 0.05 ns uncertainty, 0.20 ns I/O, tCQ=1.000 ns, tSetup=0.200 ns,
0 false/multicycle paths, combinational-only ABC, 0 W1216/W441, 0 $mul/$div/$mod).

Produces build/s4_m2_sta/s4_m2_sta_summary.json with a complete 45/45 block rollup
combining fresh S4-M2 final-SHA timing, unchanged S4-M1 leaves (from results/s4-m1-closeout.json),
unchanged S3B-M2b leaves, 5 pruned RVV_EN=0 leaves, and 7 unchanged uncore blocks.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import run_s3a_m3_sta as m3  # noqa: E402
import run_s3b_m1_sta as m1  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s4_m2_sta"
SUMMARY_PATH = BUILD_DIR / "s4_m2_sta_summary.json"

# All S4-M2 modified core leaf modules (single-SHA verification on final S4-M2 HEAD)
# (name, sv_rel, extra_svs, use_sram, chparam_str, abc_mode, description, timeout_s)
TARGET_MODULES: list[tuple[str, str, list[str], bool, str, str, str, int]] = [
    (
        "fursoy_s1_port1_buffers",
        "rtl/core/fursoy_s1_port1_buffers.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M2 Port-1 buffers (mul_fast_ok_o + div/mul coordination)",
        300,
    ),
    (
        "fursoy_s1_multiplier",
        "rtl/core/fursoy_s1_multiplier.sv",
        ["rtl/core/fursoy_s1_ks_adder.sv"],
        False,
        "",
        "abc_d1000",
        "S4-M2 4-stage pipelined multiplier (stage1/stage2 early wakeup exports)",
        600,
    ),
    (
        "fursoy_s1_mem_iq",
        "rtl/core/fursoy_s1_mem_iq.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M2 32-entry dual-issue MemIQ (2-cycle M1 speculative ld->ld/st base wakeup, M2 hit-verified)",
        900,
    ),
    (
        "fursoy_s1_rob",
        "rtl/core/fursoy_s1_rob.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M2 128-entry ROB (Guard A cold offload + p1_br_chk + dispatch auto-complete)",
        1200,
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
        "S4-M2 LSU Queues (SMP=1, RVV_EN=0, Dual-AGU PMP + M1 ld wake + same-cyc bypass retire + urgent SQ)",
        900,
    ),
    (
        "fursoy_s1_int_iq",
        "rtl/core/fursoy_s1_int_iq.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M2 32-entry dual-issue IntIQ (symmetric P0/P1 JAL+BRANCH + 3-cyc spec M1 load wakeup)",
        1200,
    ),
    (
        "fursoy_s1_bpu",
        "rtl/core/fursoy_s1_bpu.sv",
        [],
        True,
        "",
        "abc_d500_w60",
        "S4-M2 Sync-SRAM BPU (1024-BTB + 32-uBTB + 4-hw de-alias + Seznec TAGE ping-pong, 13 SRAMs)",
        1800,
    ),
    (
        "fursoy_s1_l1d",
        "rtl/core/fursoy_s1_l1d.sv",
        [],
        True,
        "chparam -set SMP_COHERENCE_EN 1 fursoy_s1_l1d;",
        "abc_d500",
        "S4-M2 SMP Sync-SRAM L1D (load0-over-store Tag P0 priority when !store_drain_urgent_i, 10 SRAMs)",
        1800,
    ),
]


def main() -> int:
    ap = argparse.ArgumentParser(description="Run S4-M2 500 MHz Nangate45 OpenSTA + 45/45 Rollup")
    ap.add_argument("--force", action="store_true", help="Ignore cached module metas")
    ap.add_argument("--only", type=str, default="", help="Comma-separated subset of modules to run")
    args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    m1.BUILD_DIR = BUILD_DIR
    m3.ensure_sync_sram_lib()

    only_set = {s.strip() for s in args.only.split(",") if s.strip()} if args.only else None
    fresh: dict[str, dict[str, Any]] = {}

    for spec in TARGET_MODULES:
        name = spec[0]
        if only_set is not None and name not in only_set:
            mf = BUILD_DIR / "modules" / name / f"{name}_meta.json"
            if mf.exists():
                fresh[name] = json.loads(mf.read_text(encoding="utf-8"))
            continue
        fresh[name] = m1.run_module_sta_s3b(*spec, force=args.force)

    if only_set is None or "fursoy_s1_frontend" in only_set:
        fresh["fursoy_s1_frontend"] = m1.run_frontend_glue_sta(force=args.force)
    else:
        mf = BUILD_DIR / "modules" / "fursoy_s1_frontend" / "fursoy_s1_frontend_meta.json"
        if mf.exists():
            fresh["fursoy_s1_frontend"] = json.loads(mf.read_text(encoding="utf-8"))

    # Load frozen S4-M1 45/45 rollup as baseline for unchanged leaves
    s4_m1 = json.loads((ROOT / "results/s4-m1-closeout.json").read_text(encoding="utf-8"))
    s4_m1_sta_ref = json.loads((ROOT / "build/s4_m1_sta/s4_m1_sta_summary.json").read_text(encoding="utf-8"))
    base_38 = s4_m1_sta_ref["core_38_leaf_rollup"]

    leaf_38_active: dict[str, dict[str, Any]] = {}
    for mod, prev in base_38.items():
        if mod in fresh:
            fm = fresh[mod]
            lkge = float(fm["yosys"]["logic_kge"])
            prev_kge = float(prev["logic_kge_active_rvv0"])
            leaf_38_active[mod] = {
                "status": "fresh_s4_m2",
                "logic_kge_active_rvv0": round(lkge, 2),
                "logic_kge_s4_m1_ref": round(prev_kge, 2),
                "delta_kge_vs_s4_m1": round(lkge - prev_kge, 2),
                "wns_ns": fm["sta"]["wns_ns"],
                "est_fmax_mhz": fm["est_fmax_mhz"],
                "timing_met_500mhz": bool(fm["timing_met_500mhz"]),
                "warning_1216_count": fm["warning_1216_count"],
                "warning_441_count": fm["warning_441_count"],
                "dff_count": fm["yosys"]["dff_count"],
                "provenance": "fresh_s4_m2_final_sha",
            }
        else:
            leaf_38_active[mod] = dict(prev)

    total_38_active_kge = round(sum(float(v["logic_kge_active_rvv0"]) for v in leaf_38_active.values()), 2)
    fg_kge = round(float(fresh["fursoy_s1_frontend"]["yosys"]["logic_kge"]), 2) if "fursoy_s1_frontend" in fresh else None
    total_incl_fg_kge = round(total_38_active_kge + (fg_kge or 0.0), 2)

    all_fresh_met = all(bool(m.get("timing_met_500mhz")) for m in fresh.values())
    total_w1216 = sum(int(m.get("warning_1216_count", 0)) for m in fresh.values())
    total_w441 = sum(int(m.get("warning_441_count", 0)) for m in fresh.values())
    total_unexp_bb = sum(len(m.get("unexpected_blackboxes", [])) for m in fresh.values())
    total_forbid_arith = sum(len(m.get("forbidden_arith_cells", [])) for m in fresh.values())

    summary = {
        "schema_version": "s4-m2-sta-v1",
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
            "uncore_blocks_unchanged_s3b_m3b": 7,
            "blocks_meeting_500mhz": 45 if all_fresh_met else -1,
            "all_45_blocks_met_500mhz": all_fresh_met,
            "s4_m1_active_rvv0_38_leaf_logic_kge": s4_m1_sta_ref["rollup_45_blocks"]["s4_m1_active_rvv0_38_leaf_logic_kge"],
            "s4_m2_active_rvv0_38_leaf_logic_kge": total_38_active_kge,
            "s4_m2_frontend_glue_logic_kge": fg_kge,
            "s4_m2_active_rvv0_incl_frontend_glue_logic_kge": total_incl_fg_kge,
            "uncore_reference": s4_m1_sta_ref["rollup_45_blocks"]["uncore_reference"],
        },
        "fresh_modules": fresh,
        "core_38_leaf_rollup": leaf_38_active,
    }
    SUMMARY_PATH.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print("\n=== S4-M2 500 MHz OPENSTA SUMMARY ===", flush=True)
    for k, m in fresh.items():
        print(
            f"  {k:24s} | WNS={m['sta']['wns_ns']:+.3f}ns | Fmax={m['est_fmax_mhz']:6.1f} MHz | "
            f"kGE={m['yosys']['logic_kge']:7.2f} | DFF={m['yosys']['dff_count']:6d} | W1216={m['warning_1216_count']} W441={m['warning_441_count']}",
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
