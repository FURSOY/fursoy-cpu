#!/usr/bin/env python3
"""Fursoy Slice-4 M3 11-Block 500 MHz Nangate45 OpenSTA & 45/45 Rollup Runner.

Synthesizes and times EVERY S4-M3 modified core leaf, frontend glue, and uncore coherence
manager strictly sequentially (1 Yosys/ABC process at a time, canonical Nangate45 Typical
500 MHz: 2.000 ns, 0.05 ns uncertainty, 0.20 ns I/O, tCQ=1.000 ns, tSetup=0.200 ns,
0 false/multicycle paths, combinational-only ABC, 0 W1216/W441, 0 unexpected BBs):
  1. fursoy_s1_alu            (Zbs + Zicond symmetric P0/P1)
  2. fursoy_s1_decode         (Zbs + Zicond + Zcb via rvc_expand + Zihintpause + Zicbop + Svinval + Zicbom)
  3. fursoy_s1_ptw            (Svpbmt leaf/non-leaf reserved checks + PBMTE)
  4. fursoy_s1_itlb           (Svpbmt 2b pbmt + PBMTE hit check)
  5. fursoy_s1_dtlb           (Svpbmt 2b pbmt + PBMTE hit check)
  6. fursoy_s1_trt            (Svpbmt 2b pbmt delivery)
  7. fursoy_s1_csr            (menvcfg.PBMTE/CBCFE/CBIE, senvcfg.CBCFE/CBIE, Svinval SYS_SFENCE_INVAL)
  8. fursoy_s1_lsu_queues     (SMP=1, Guard C Zicbom + Svpbmt NC/IO controller + SQ ctrl)
  9. fursoy_s1_l1d            (SMP=1, 10 SRAMs, serialized Zicbom + NC_LOAD maintenance FSM)
 10. fursoy_s1_frontend       (Glue, 7 child BBs, menvcfg/senvcfg plumbing)
 11. fursoy_s2_coherence_mgr  (Uncore L2/directory, SRC_CBO_CLEAN + SRC_CBO_FLUSH)

Produces build/s4_m3_sta/s4_m3_sta_summary.json with complete 45/45 block rollup.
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
import run_s3b_m3a_sta as m3a  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s4_m3_sta"
SUMMARY_PATH = BUILD_DIR / "s4_m3_sta_summary.json"

CORE_MODULES: list[tuple[str, str, list[str], bool, str, str, str, int]] = [
    (
        "fursoy_s1_alu",
        "rtl/core/fursoy_s1_alu.sv",
        ["rtl/core/fursoy_s1_ks_adder.sv"],
        False,
        "",
        "abc_d1000",
        "S4-M3 ALU (Zbs bset/bclr/binv/bext + Zicond czero.eqz/nez, symmetric P0/P1)",
        300,
    ),
    (
        "fursoy_s1_decode",
        "rtl/core/fursoy_s1_decode.sv",
        ["rtl/core/fursoy_s1_rvc_expand.sv"],
        False,
        "",
        "abc_d1000",
        "S4-M3 Decode + RVC/Zcb expander (Zbs/Zicond/Zcb/Zihintpause/Zicbop/Svinval/Zicbom)",
        600,
    ),
    (
        "fursoy_s1_ptw",
        "rtl/core/fursoy_s1_ptw.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M3 Sv39 PTW (Svpbmt PBMTE leaf/non-leaf PTE checks)",
        300,
    ),
    (
        "fursoy_s1_itlb",
        "rtl/core/fursoy_s1_itlb.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M3 ITLB (Svpbmt 2b pbmt + PBMTE fault gate)",
        600,
    ),
    (
        "fursoy_s1_dtlb",
        "rtl/core/fursoy_s1_dtlb.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M3 DTLB (Svpbmt 2b pbmt + PBMTE fault gate)",
        600,
    ),
    (
        "fursoy_s1_trt",
        "rtl/core/fursoy_s1_trt.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M3 TRT (Svpbmt 2b pbmt delivery)",
        300,
    ),
    (
        "fursoy_s1_csr",
        "rtl/core/fursoy_s1_csr.sv",
        ["rtl/core/fursoy_s1_ks_adder.sv", "rtl/core/fursoy_s1_pmp.sv"],
        False,
        "",
        "abc_d1000",
        "S4-M3 CSR (menvcfg.PBMTE/CBCFE/CBIE, senvcfg.CBCFE/CBIE, Svinval)",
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
        "S4-M3 LSU Queues (SMP=1, Guard C Zicbom + Svpbmt NC/IO controller + SQ ctrl)",
        900,
    ),
    (
        "fursoy_s1_l1d",
        "rtl/core/fursoy_s1_l1d.sv",
        [],
        True,
        "chparam -set SMP_COHERENCE_EN 1 fursoy_s1_l1d;",
        "abc_d500",
        "S4-M3 L1D (SMP=1, 10 SRAMs, serialized Zicbom + NC_LOAD maintenance FSM)",
        1800,
    ),
]


def main() -> int:
    ap = argparse.ArgumentParser(description="Run S4-M3 11-block 500 MHz Nangate45 OpenSTA + 45/45 rollup")
    ap.add_argument("--force", action="store_true", help="Ignore cached module metas")
    ap.add_argument("--only", type=str, default="", help="Comma-separated subset of modules to run")
    args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    m1.BUILD_DIR = BUILD_DIR
    m3a.BUILD_DIR = BUILD_DIR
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

    if only_set is None or "fursoy_s1_frontend" in only_set:
        fresh["fursoy_s1_frontend"] = m1.run_frontend_glue_sta(force=args.force)
    else:
        mf = BUILD_DIR / "modules/fursoy_s1_frontend/fursoy_s1_frontend_meta.json"
        if mf.exists():
            fresh["fursoy_s1_frontend"] = json.loads(mf.read_text(encoding="utf-8"))

    if only_set is None or "fursoy_s2_coherence_mgr" in only_set:
        fresh["fursoy_s2_coherence_mgr"] = m3a.run_cohmgr_block(timeout_s=900, force=args.force)
    else:
        mf = BUILD_DIR / "modules/fursoy_s2_coherence_mgr/fursoy_s2_coherence_mgr_meta.json"
        if mf.exists():
            fresh["fursoy_s2_coherence_mgr"] = json.loads(mf.read_text(encoding="utf-8"))

    # Merge into full 45/45 rollup starting from Post-S4-M2 Issues STA summary
    prev_sta_ref = json.loads((ROOT / "build/s4_m2_issues_sta/s4_m2_issues_sta_summary.json").read_text(encoding="utf-8"))
    base_38 = prev_sta_ref["core_38_leaf_rollup"]

    leaf_38_active: dict[str, dict[str, Any]] = {}
    for mod, prev in base_38.items():
        if mod in fresh:
            fm = fresh[mod]
            lkge = float(fm["yosys"]["logic_kge"])
            prev_kge = float(prev["logic_kge_active_rvv0"])
            leaf_38_active[mod] = {
                "status": "fresh_s4_m3",
                "logic_kge_active_rvv0": round(lkge, 2),
                "logic_kge_prev_ref": round(prev_kge, 2),
                "delta_kge_vs_prev": round(lkge - prev_kge, 2),
                "wns_ns": fm["sta"]["wns_ns"],
                "est_fmax_mhz": fm["est_fmax_mhz"],
                "timing_met_500mhz": bool(fm["timing_met_500mhz"]),
                "warning_1216_count": fm["warning_1216_count"],
                "warning_441_count": fm["warning_441_count"],
                "dff_count": fm["yosys"]["dff_count"],
                "provenance": "fresh_s4_m3_final_sha",
            }
        else:
            leaf_38_active[mod] = dict(prev)

    total_38_active_kge = round(sum(float(v["logic_kge_active_rvv0"]) for v in leaf_38_active.values()), 2)
    fg_kge = (
        round(float(fresh["fursoy_s1_frontend"]["yosys"]["logic_kge"]), 2)
        if "fursoy_s1_frontend" in fresh
        else prev_sta_ref["rollup_45_blocks"]["frontend_glue_logic_kge"]
    )
    total_incl_fg_kge = round(total_38_active_kge + float(fg_kge or 0.0), 2)

    all_fresh_met = all(bool(m.get("timing_met_500mhz")) for m in fresh.values())
    total_w1216 = sum(int(m.get("warning_1216_count", 0)) for m in fresh.values())
    total_w441 = sum(int(m.get("warning_441_count", 0)) for m in fresh.values())
    total_unexp_bb = sum(len(m.get("unexpected_blackboxes", [])) for m in fresh.values())
    total_forbid_arith = sum(len(m.get("forbidden_arith_cells", [])) for m in fresh.values())

    cmgr = fresh.get("fursoy_s2_coherence_mgr", {})
    summary = {
        "schema_version": "s4-m3-sta-v1",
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
            "uncore_blocks_fresh_s4_m3": 1 if "fursoy_s2_coherence_mgr" in fresh else 0,
            "uncore_blocks_unchanged": 6,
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
    print("\n=== S4-M3 11-BLOCK 500 MHz OPENSTA SUMMARY ===", flush=True)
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
