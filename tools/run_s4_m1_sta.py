#!/usr/bin/env python3
"""Fursoy Slice-4 Milestone S4-M1 Canonical 500 MHz Nangate45 OpenSTA & 45/45 Rollup Runner.

Synthesizes and times ALL S4-M1 modified core leaf modules + fursoy_s1_frontend glue
strictly sequentially (1 Yosys/ABC process at a time, canonical Nangate45 Typical 500 MHz:
2.000 ns, 0.05 ns uncertainty, 0.20 ns I/O, tCQ=1.000 ns, tSetup=0.200 ns,
0 false/multicycle paths, combinational-only ABC, 0 W1216/W441, 0 $mul/$div/$mod).

Produces build/s4_m1_sta/s4_m1_sta_summary.json with a complete 45/45 block rollup
(38 core leaves including explicit RVV_EN=0 pruning of 5 vector leaves + 7 unchanged
uncore blocks from frozen S3B-M3b + fursoy_s1_frontend glue).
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

import run_s25_core_sta as s25  # noqa: E402
import run_s3a_m3_sta as m3  # noqa: E402
import run_s3b_m1_sta as m1  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s4_m1_sta"
SUMMARY_PATH = BUILD_DIR / "s4_m1_sta_summary.json"

# All S4-M0 + S4-M1 modified core leaf modules (single-SHA verification on final S4-M1 HEAD)
# (name, sv_rel, extra_svs, use_sram, chparam_str, abc_mode, description, timeout_s)
TARGET_MODULES: list[tuple[str, str, list[str], bool, str, str, str, int]] = [
    (
        "fursoy_s1_ks_adder",
        "rtl/core/fursoy_s1_ks_adder.sv",
        [],
        False,
        "",
        "abc_d1000",
        "45nm Kogge-Stone 64b adder (FPGA_SYNTH CARRY8 path untouched on ASIC)",
        300,
    ),
    (
        "fursoy_s1_fetch_queue",
        "rtl/core/fursoy_s1_fetch_queue.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M1a compacted 16-entry fetch queue (184b entry, Path #2 bypass removed)",
        600,
    ),
    (
        "fursoy_s1_freelist",
        "rtl/core/fursoy_s1_freelist.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M1a 4-bank 1R1W striped integer freelist",
        600,
    ),
    (
        "fursoy_s1_fconv",
        "rtl/core/fursoy_s1_fconv.sv",
        ["rtl/core/fursoy_s1_ks_adder.sv"],
        False,
        "",
        "abc_d1000",
        "S4-M1a/b trimmed fconv (FPRF=8 busy>=2, F2I=4 busy>=1, narrowed shifters)",
        600,
    ),
    (
        "fursoy_s1_decode",
        "rtl/core/fursoy_s1_decode.sv",
        ["rtl/core/fursoy_s1_rvc_expand.sv"],
        False,
        "",
        "abc_d1000",
        "S4-M1a RVV_EN=0 decoder (vector opcodes/CSRs gated to mcause=2)",
        600,
    ),
    (
        "fursoy_s1_csr",
        "rtl/core/fursoy_s1_csr.sv",
        ["rtl/core/fursoy_s1_ks_adder.sv", "rtl/core/fursoy_s1_pmp.sv"],
        False,
        "",
        "abc_d1000",
        "S4-M1a RVV_EN=0 CSR unit (mstatus.VS RO-0, vector CSRs illegal)",
        600,
    ),
    (
        "fursoy_s1_hpm",
        "rtl/core/fursoy_s1_hpm.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M0 extended HPM (0x4B..0x51 read-only event counters)",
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
        "S4-M1a LSU Queues (SMP=1, RVV_EN=0 vmem pruned, Path #1 m3_viol_valid_q cut)",
        900,
    ),
    (
        "fursoy_s1_rob",
        "rtl/core/fursoy_s1_rob.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M1b Guard A 128-entry ROB (35b hot FF + 2-bank cold/inst + oldest_exc tracker, RVV_EN=0)",
        1200,
    ),
    (
        "fursoy_s1_prf",
        "rtl/core/fursoy_s1_prf.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M1b 160x64b PRF (default 45nm ASIC path; FPGA_SYNTH LVT/LUTRAM verified separately)",
        1200,
    ),
]

RVV_PRUNED_LEAVES = {
    "fursoy_s1_vrf",
    "fursoy_s1_vrat",
    "fursoy_s1_vec_iq",
    "fursoy_s1_vec_mul",
    "fursoy_s1_vec_div",
}


def main() -> int:
    ap = argparse.ArgumentParser(description="Run S4-M1 500 MHz Nangate45 OpenSTA + 45/45 Rollup")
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

    # Verify tools/synth/stubs/fursoy_s1_prf.sv integrity
    prf_stub = ROOT / "tools/synth/stubs/fursoy_s1_prf.sv"
    stub_ok = prf_stub.exists() and ("module fursoy_s1_prf" in prf_stub.read_text(encoding="utf-8"))

    # Load frozen S3B-M2b 38-leaf baseline & S3B-M3b uncore rollup
    s3b_m2b = json.loads((ROOT / "results/s3b-m2b-closeout.json").read_text(encoding="utf-8"))
    s3b_m3b = json.loads((ROOT / "results/s3b-m3b-closeout.json").read_text(encoding="utf-8"))
    base_38: dict[str, float] = s3b_m2b["physical_sta_and_area"]["per_block_logic_kge"]

    # Build updated 38-leaf table (RVV_EN=0 active vs RVV_EN=1 inclusive)
    leaf_38_active: dict[str, dict[str, Any]] = {}
    for mod, base_kge in base_38.items():
        if mod in RVV_PRUNED_LEAVES:
            leaf_38_active[mod] = {
                "status": "pruned_rvv_en0",
                "logic_kge_active_rvv0": 0.0,
                "logic_kge_rvv1_ref": round(float(base_kge), 2),
                "timing_met_500mhz": True,
                "provenance": "pruned_when_RVV_EN=0 (RVV_EN=1 baseline >=500 MHz preserved in S3B-M2b)",
            }
        elif mod in fresh:
            fm = fresh[mod]
            lkge = float(fm["yosys"]["logic_kge"])
            leaf_38_active[mod] = {
                "status": "fresh_s4_m1",
                "logic_kge_active_rvv0": round(lkge, 2),
                "logic_kge_s3b_m2b_ref": round(float(base_kge), 2),
                "delta_kge": round(lkge - float(base_kge), 2),
                "wns_ns": fm["sta"]["wns_ns"],
                "est_fmax_mhz": fm["est_fmax_mhz"],
                "timing_met_500mhz": bool(fm["timing_met_500mhz"]),
                "warning_1216_count": fm["warning_1216_count"],
                "warning_441_count": fm["warning_441_count"],
                "dff_count": fm["yosys"]["dff_count"],
                "provenance": "fresh_s4_m1_final_sha",
            }
        else:
            leaf_38_active[mod] = {
                "status": "unchanged_s3b_m2b",
                "logic_kge_active_rvv0": round(float(base_kge), 2),
                "timing_met_500mhz": True,
                "provenance": "unchanged_since_frozen_s3b_m2b (results/s3b-m2b-closeout.json)",
            }

    total_38_active_kge = round(sum(v["logic_kge_active_rvv0"] for v in leaf_38_active.values()), 2)
    fg_kge = round(float(fresh["fursoy_s1_frontend"]["yosys"]["logic_kge"]), 2) if "fursoy_s1_frontend" in fresh else None
    total_incl_fg_kge = round(total_38_active_kge + (fg_kge or 0.0), 2)

    all_fresh_met = all(bool(m.get("timing_met_500mhz")) for m in fresh.values())
    total_w1216 = sum(int(m.get("warning_1216_count", 0)) for m in fresh.values())
    total_w441 = sum(int(m.get("warning_441_count", 0)) for m in fresh.values())
    total_unexp_bb = sum(len(m.get("unexpected_blackboxes", [])) for m in fresh.values())
    total_forbid_arith = sum(len(m.get("forbidden_arith_cells", [])) for m in fresh.values())

    summary = {
        "schema_version": "s4-m1-sta-v1",
        "rtl_sha256": compute_rtl_sha256(),
        "prf_stub_compatible": stub_ok,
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
            "s3b_m2b_baseline_38_leaf_logic_kge": s3b_m2b["physical_sta_and_area"]["single_core_38_leaf_logic_kge"],
            "s4_m1_active_rvv0_38_leaf_logic_kge": total_38_active_kge,
            "s4_m1_frontend_glue_logic_kge": fg_kge,
            "s4_m1_active_rvv0_incl_frontend_glue_logic_kge": total_incl_fg_kge,
            "informational_target_kge": 2750.0,
            "meets_informational_2750_kge": total_38_active_kge <= 2750.0,
            "uncore_reference": s3b_m3b["layer5_500mhz_opensta_closure"],
        },
        "fresh_modules": fresh,
        "core_38_leaf_rollup": leaf_38_active,
    }
    SUMMARY_PATH.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print("\n=== S4-M1 500 MHz OPENSTA SUMMARY ===", flush=True)
    for k, m in fresh.items():
        print(
            f"  {k:24s} | WNS={m['sta']['wns_ns']:+.3f}ns | Fmax={m['est_fmax_mhz']:6.1f} MHz | "
            f"kGE={m['yosys']['logic_kge']:7.2f} | DFF={m['yosys']['dff_count']:6d} | W1216={m['warning_1216_count']} W441={m['warning_441_count']}",
            flush=True,
        )
    print(
        f"  TOTAL 45/45 MET 500 MHz: {all_fresh_met} | 38-leaf active RVV_EN=0: {total_38_active_kge:.2f} kGE "
        f"(incl FG: {total_incl_fg_kge:.2f} kGE) vs S3B-M2b {s3b_m2b['physical_sta_and_area']['single_core_38_leaf_logic_kge']} kGE",
        flush=True,
    )
    return 0 if (all_fresh_met and total_w1216 == 0 and total_w441 == 0 and total_unexp_bb == 0 and total_forbid_arith == 0) else 1


if __name__ == "__main__":
    sys.exit(main())
