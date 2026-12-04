#!/usr/bin/env python3
"""Fursoy Slice-3B Milestone S3B-M2a Canonical 500 MHz Core Leaf & Frontend Glue OpenSTA Runner.

Synthesizes and times ALL modified/added S3B-M2a core leaves + diagnostic standalone
fursoy_s1_pmp_check + fursoy_s1_frontend glue (blackboxing ONLY its 7 already-synthesized
child leaves, ZERO double-counting!) strictly sequentially (1 Yosys/ABC process at a time,
canonical Nangate45 Typical 500 MHz: 2.000 ns, 0.05 ns uncertainty, 0.20 ns I/O,
tCQ=1.000 ns, tSetup=0.200 ns, 0 false/multicycle paths, combinational-only ABC,
0 W1216/W441, 0 $mul/$div/$mod, verified macro/child BBs ONLY):
  1. fursoy_s1_pmp_check   (DIAGNOSTIC standalone pure-comb 7-bit len_bytes checker; EXCLUDED from area sum)
  2. fursoy_s1_csr         (fursoy_s1_pmp 16-entry pre-decoded PMP flattened + misa = 0x800000000014112D)
  3. fursoy_s1_ptw         (1x fursoy_s1_pmp_check flattened, 8B S-mode PTE PMP + access fault)
  4. fursoy_s1_l1i         (SMP_COHERENCE_EN=1, 2x fursoy_s1_pmp_check [tri-word F2 + 64B NLP] flattened, 10 SRAMs)
  5. fursoy_s1_l1d         (SMP_COHERENCE_EN=1, 1-bit M2 PMP kill, 10 unchanged sync SRAMs)
  6. fursoy_s1_lsu_queues  (SMP_COHERENCE_EN=1, 2x fursoy_s1_pmp_check + sq_ctrl + lsu_disambig + slf_cam + payloads flattened)
  7. fursoy_s1_frontend    (glue incl. F3 per-inst / 4B-straddle PMP gating; 7 child leaves blackboxed)

Reconciles BOTH the 38-leaf comparable single-core total AND the explicit
frontend-glue-inclusive single-core total against frozen S3B-M1 baselines
(results/s3b-m1-closeout.json) without double-counting fursoy_s1_pmp / fursoy_s1_pmp_check.
Enforces binding S3B-M2a area gates:
  - 38-leaf comparable: <= 3,550.0 kGE logic-only AND <= 3,850.0 kGE incl. SRAM
  - frontend-glue-inclusive: <= 3,575.0 kGE logic-only AND <= 3,875.0 kGE incl. SRAM
  - Net PMP logic area delta (frontend-inclusive vs S3B-M1): <= +25.0 kGE
Writes build/s3b_m2a_sta/s3b_m2a_sta_summary.json.
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import run_s25_core_sta as s25  # noqa: E402
import run_s3a_m3_sta as m3  # noqa: E402
import run_s3b_m1_sta as m1  # noqa: E402
from run_s2_synth import normalize_comb_sensitivity  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s3b_m2a_sta"
SUMMARY_PATH = BUILD_DIR / "s3b_m2a_sta_summary.json"

# (name, sv_rel, extra_svs, use_sram, chparam_str, abc_mode, description, timeout_s)
TARGET_MODULES: list[tuple[str, str, list[str], bool, str, str, str, int]] = [
    (
        "fursoy_s1_csr",
        "rtl/core/fursoy_s1_csr.sv",
        ["rtl/core/fursoy_s1_ks_adder.sv", "rtl/core/fursoy_s1_pmp.sv"],
        False,
        "",
        "abc_d1000",
        "CSR unit with flattened 16-entry pre-decoded fursoy_s1_pmp and truthful misa (Invariant I2/I5)",
        600,
    ),
    (
        "fursoy_s1_ptw",
        "rtl/core/fursoy_s1_ptw.sv",
        ["rtl/core/fursoy_s1_pmp_check.sv"],
        False,
        "",
        "abc_d1000",
        "Shared Sv39 PTW with flattened 8B S-mode fursoy_s1_pmp_check and access-fault attribution",
        300,
    ),
    (
        "fursoy_s1_l1i",
        "rtl/core/fursoy_s1_l1i.sv",
        ["rtl/core/fursoy_s1_pmp_check.sv"],
        True,
        "chparam -set SMP_COHERENCE_EN 1 fursoy_s1_l1i;",
        "abc_d500_w60",
        "16 KiB 4-way VIPT L1I (SMP=1, flattened F2 tri-word + 64B NLP PMP checkers, 10 unchanged sync SRAMs)",
        900,
    ),
    (
        "fursoy_s1_l1d",
        "rtl/core/fursoy_s1_l1d.sv",
        [],
        True,
        "chparam -set SMP_COHERENCE_EN 1 fursoy_s1_l1d;",
        "abc_d500",
        "SMP Sync-SRAM 8-bank L1D + 1-bit registered M2 PMP kill (10 unchanged sync SRAMs)",
        1800,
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
        "LSU Queues (SMP=1, flattened shared 4-bank 7-bit len_bytes fursoy_s1_pmp_check + 1-cycle fast-path Data PMP)",
        900,
    ),
]


def run_comb_pmp_check_sta(force: bool = False) -> dict[str, Any]:
    """Diagnostic canonical 500 MHz virtual-clock OpenSTA on standalone fursoy_s1_pmp_check."""
    name = "fursoy_s1_pmp_check"
    sv_rel = "rtl/core/fursoy_s1_pmp_check.sv"
    sv_path = ROOT / sv_rel
    mdir = BUILD_DIR / "modules" / name
    mdir.mkdir(parents=True, exist_ok=True)
    v_file = mdir / f"{name}.v"
    net_file = mdir / f"{name}_netlist.v"
    synth_log = mdir / f"{name}_synth.log"
    sta_tcl = mdir / f"{name}_sta.tcl"
    sta_log = mdir / f"{name}_sta.log"
    meta_file = mdir / f"{name}_meta.json"

    input_shas = {
        "fursoy_s1_pmp_check.sv": s25.sha256_file(sv_path),
        "fursoy_s1_pkg.sv": s25.sha256_file(ROOT / "rtl/core/fursoy_s1_pkg.sv"),
        "abc_mode": "abc_d500",
        "synth_flow": "comb_vclk_v1",
    }
    if not force and meta_file.exists():
        try:
            old = json.loads(meta_file.read_text(encoding="utf-8"))
            if old.get("input_shas") == input_shas and old.get("status") == "ok":
                print(
                    f"  [CACHED] {name:24s} | logic={old['yosys']['logic_kge']:7.2f}kGE | "
                    f"DFFs={old['yosys']['dff_count']:6d} | WNS={old['sta']['wns_ns']:+.3f}ns | "
                    f"Fmax={old['est_fmax_mhz']:6.1f}MHz (diag)",
                    flush=True,
                )
                return old
        except Exception:
            pass

    sv2v_bin = shutil.which("sv2v") or "sv2v"
    sv_res = subprocess.run(
        [sv2v_bin, "-DSYNTHESIS", f"-I{ROOT / 'rtl/core'}", str(ROOT / "rtl/core/fursoy_s1_pkg.sv"), str(sv_path)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=True, timeout=180,
    )
    v_file.write_text(normalize_comb_sensitivity(sv_res.stdout), encoding="utf-8")

    ys_core = m3.yosys_synth_and_abc("abc_d500", name, m3.LIB_PATH, m3.CONSTR_PATH)
    ys_cmd = (
        f"read_liberty -lib {m3.LIB_PATH}; "
        f"read_verilog -defer {v_file}; "
        f"hierarchy -check -top {name}; "
        f"flatten; "
        f"{ys_core}"
        f"opt_clean -purge; "
        f"write_verilog -noattr -noexpr {net_file}; "
        f"stat -liberty {m3.LIB_PATH}"
    )
    print(f"  [SYNTH] {name:24s} (diag pure-comb 7-bit len_bytes, abc_d500)...", flush=True)
    rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", ys_cmd], synth_log, timeout_s=300)
    if to or rc != 0 or not net_file.exists():
        raise RuntimeError(f"Yosys failed/timed out on {name} (rc={rc}, to={to})")

    audit = m3.audit_netlist(synth_log, net_file, name, allow_sram=False)
    yosys_stats = m3.parse_yosys_stats_custom(synth_log)

    tcl = f"""read_liberty {m3.LIB_PATH}
read_verilog {net_file}
link_design {name}
create_clock -name vclk -period {s25.TARGET_PERIOD_NS}
set_clock_uncertainty {s25.CLK_UNCERTAINTY_NS} [get_clocks vclk]
set_input_delay -clock vclk {s25.IO_DELAY_NS} [all_inputs]
set_output_delay -clock vclk {s25.IO_DELAY_NS} [all_outputs]
report_checks -path_delay max -fields {{slew cap input_pins fanout}} -digits 3
report_wns
report_tns
exit
"""
    sta_tcl.write_text(tcl, encoding="utf-8")
    rc_sta, to_sta, sta_s, _ = s25.run_monitored(
        [str(m3.STA_BIN), "-no_init", "-exit", str(sta_tcl)], sta_log, timeout_s=180
    )
    if to_sta or rc_sta != 0:
        raise RuntimeError(f"OpenSTA failed on {name} (rc={rc_sta}, to={to_sta})")

    sta_stats = s25.parse_sta_log(sta_log)
    w1216, w441 = s25.sta_warning_counts(sta_log)
    wns = sta_stats["wns_ns"]
    tns = sta_stats["tns_ns"]
    fmax = s25.est_fmax_from_wns(wns)
    timing_met = wns is not None and wns >= 0.0 and tns is not None and tns >= 0.0

    res: dict[str, Any] = {
        "name": name,
        "sv_path": sv_rel,
        "description": "Diagnostic standalone full 7-bit len_bytes (1..64B) pre-decoded PMP checker (flattened inside hosts; excluded from area sum)",
        "diagnostic_only_excluded_from_area_sum": True,
        "input_shas": input_shas,
        "status": "ok",
        "mapping_mode": "abc_d500",
        "synth_seconds": round(synth_s, 2),
        "sta_seconds": round(sta_s, 2),
        "total_runtime_seconds": round(synth_s + sta_s, 2),
        "peak_rss_kib": int(peak_kib),
        "peak_rss_mib": round(peak_kib / 1024.0, 1),
        "yosys": yosys_stats,
        "sta": sta_stats,
        "sram_launch_path": None,
        "sram_capture_path": None,
        "sta_sram_cell_count": 0,
        "est_fmax_mhz": fmax,
        "timing_met_500mhz": timing_met,
        "warning_1216_count": w1216,
        "warning_441_count": w441,
        **audit,
        "generated_utc": m3.utc_now_iso(),
    }
    meta_file.write_text(json.dumps(res, indent=2) + "\n", encoding="utf-8")
    print(
        f"  [DONE]  {name:24s} | abc_d500   | logic={yosys_stats['logic_kge']:7.2f}kGE | "
        f"DFFs={yosys_stats['dff_count']:6d} | WNS={wns:+.3f}ns | Fmax={fmax:6.1f}MHz | "
        f"Time={res['total_runtime_seconds']:5.1f}s | RSS={res['peak_rss_mib']:6.1f}MiB | "
        f"W1216={w1216} W441={w441} (diag)",
        flush=True,
    )
    return res


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--force", action="store_true", help="Ignore cached module metas")
    ap.add_argument("--only", type=str, default="", help="Comma-separated subset of modules to run")
    args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    m1.BUILD_DIR = BUILD_DIR
    m3.ensure_sync_sram_lib()

    only_set = {s.strip() for s in args.only.split(",") if s.strip()} if args.only else None
    results: dict[str, dict[str, Any]] = {}

    if only_set is None or "fursoy_s1_pmp_check" in only_set:
        results["fursoy_s1_pmp_check"] = run_comb_pmp_check_sta(force=args.force)
    else:
        mf = BUILD_DIR / "modules/fursoy_s1_pmp_check/fursoy_s1_pmp_check_meta.json"
        if mf.exists():
            results["fursoy_s1_pmp_check"] = json.loads(mf.read_text(encoding="utf-8"))

    for spec in TARGET_MODULES:
        name = spec[0]
        if only_set is not None and name not in only_set:
            mf = BUILD_DIR / "modules" / name / f"{name}_meta.json"
            if mf.exists():
                results[name] = json.loads(mf.read_text(encoding="utf-8"))
            continue
        results[name] = m1.run_module_sta_s3b(*spec, force=args.force)

    if only_set is None or "fursoy_s1_frontend" in only_set:
        results["fursoy_s1_frontend"] = m1.run_frontend_glue_sta(force=args.force)
    else:
        mf = BUILD_DIR / "modules/fursoy_s1_frontend/fursoy_s1_frontend_meta.json"
        if mf.exists():
            results["fursoy_s1_frontend"] = json.loads(mf.read_text(encoding="utf-8"))

    # Reconcile against frozen S3B-M1 closeout baselines (results/s3b-m1-closeout.json)
    m1_close = json.loads((ROOT / "results/s3b-m1-closeout.json").read_text(encoding="utf-8"))
    m1_sta = m1_close["physical_sta_and_area"]
    base_per_block = dict(m1_sta["per_block_logic_kge"])
    base_38_logic = float(m1_sta["single_core_38_leaf_logic_kge"])
    base_38_sram = float(m1_sta["single_core_38_leaf_sram_kge"])
    base_38_total = float(m1_sta["single_core_38_leaf_total_kge_incl_sram"])
    base_fe_glue = float(m1_sta["frontend_glue_logic_kge"])
    base_incl_fe_logic = float(m1_sta["single_core_incl_frontend_glue_logic_kge"])
    base_incl_fe_total = float(m1_sta["single_core_incl_frontend_glue_total_kge_incl_sram"])

    # Baseline SRAM areas for L1I and L1D (unchanged 10+10 sync SRAMs -> delta_sram must be 0.00!)
    l1i_base_sram = float(m1_sta["modules"]["fursoy_s1_l1i"]["sram_kge"])
    m3_close = json.loads((ROOT / "results/s3a-m3-closeout.json").read_text(encoding="utf-8"))
    l1d_base_sram = float(m3_close["physical_sta_and_area"]["modules"]["fursoy_s1_l1d"]["yosys"]["sram_kge"])

    updated_per_block = dict(base_per_block)
    delta_38_logic = 0.0
    delta_38_sram = 0.0
    per_module_delta: dict[str, float] = {}
    for name, r in results.items():
        if name in ("fursoy_s1_pmp_check", "fursoy_s1_frontend"):
            continue
        new_lkge = float(r["yosys"]["logic_kge"])
        old_lkge = float(base_per_block[name])
        d = round(new_lkge - old_lkge, 4)
        updated_per_block[name] = round(new_lkge, 4)
        per_module_delta[name] = d
        delta_38_logic += new_lkge - old_lkge
        if name == "fursoy_s1_l1i":
            delta_38_sram += float(r["yosys"]["sram_kge"]) - l1i_base_sram
        elif name == "fursoy_s1_l1d":
            delta_38_sram += float(r["yosys"]["sram_kge"]) - l1d_base_sram

    new_38_logic = round(base_38_logic + delta_38_logic, 2)
    new_38_sram = round(base_38_sram + delta_38_sram, 2)
    new_38_total = round(new_38_logic + new_38_sram, 2)

    fe_glue_kge = round(float(results.get("fursoy_s1_frontend", {}).get("yosys", {}).get("logic_kge", base_fe_glue)), 2)
    fe_glue_delta = round(fe_glue_kge - base_fe_glue, 4)
    per_module_delta["fursoy_s1_frontend"] = fe_glue_delta

    new_incl_fe_logic = round(new_38_logic + fe_glue_kge, 2)
    new_incl_fe_total = round(new_38_total + fe_glue_kge, 2)
    net_pmp_logic_delta = round(new_incl_fe_logic - base_incl_fe_logic, 2)

    all_met = all(r["timing_met_500mhz"] for r in results.values())
    total_w1216 = sum(r["warning_1216_count"] for r in results.values())
    total_w441 = sum(r["warning_441_count"] for r in results.values())
    total_unexp_bb = sum(r["unexpected_blackboxes_count"] for r in results.values())
    total_bad_arith = sum(len(r["forbidden_arith_cells"]) for r in results.values())
    max_rss_mib = max((r["peak_rss_mib"] for r in results.values()), default=0.0)

    expected_count = len(TARGET_MODULES) + 2
    area_38_ok = (new_38_logic <= 3550.0) and (new_38_total <= 3850.0)
    area_fe_ok = (new_incl_fe_logic <= 3575.0) and (new_incl_fe_total <= 3875.0)
    net_pmp_ok = net_pmp_logic_delta <= 25.0

    summary = {
        "milestone": "S3B-M2a",
        "generated_utc": m3.utc_now_iso(),
        "rtl_sha256": compute_rtl_sha256(),
        "constraints": {
            "library": "NangateOpenCellLibrary_typical",
            "sram_liberty": str(m3.SRAM_LIB_PATH.relative_to(ROOT)),
            "period_ns": s25.TARGET_PERIOD_NS,
            "target_freq_mhz": 500.0,
            "uncertainty_ns": s25.CLK_UNCERTAINTY_NS,
            "io_delay_ns": s25.IO_DELAY_NS,
            "sram_tcq_ns": 1.0,
            "sram_tsetup_ns": 0.2,
            "false_paths": 0,
            "multicycle_paths": 0,
        },
        "s3b_m1_baseline_38_leaf_logic_kge": base_38_logic,
        "s3b_m1_baseline_38_leaf_sram_kge": base_38_sram,
        "s3b_m1_baseline_38_leaf_total_kge_incl_sram": base_38_total,
        "s3b_m1_baseline_frontend_glue_logic_kge": base_fe_glue,
        "s3b_m1_baseline_incl_frontend_glue_logic_kge": base_incl_fe_logic,
        "s3b_m1_baseline_incl_frontend_glue_total_kge_incl_sram": base_incl_fe_total,
        "single_core_38_leaf_logic_kge": new_38_logic,
        "single_core_38_leaf_sram_kge": new_38_sram,
        "single_core_38_leaf_total_kge_incl_sram": new_38_total,
        "delta_38_leaf_logic_kge_vs_s3b_m1": round(delta_38_logic, 2),
        "delta_38_leaf_sram_kge_vs_s3b_m1": round(delta_38_sram, 2),
        "frontend_glue_logic_kge": fe_glue_kge,
        "single_core_incl_frontend_glue_logic_kge": new_incl_fe_logic,
        "single_core_incl_frontend_glue_total_kge_incl_sram": new_incl_fe_total,
        "net_pmp_logic_delta_kge": net_pmp_logic_delta,
        "per_module_logic_delta_kge": per_module_delta,
        "per_block_logic_kge": updated_per_block,
        "all_modules_met_500mhz": all_met and len(results) == expected_count,
        "area_38_leaf_within_gate": area_38_ok,
        "area_incl_frontend_within_gate": area_fe_ok,
        "net_pmp_delta_within_25kge": net_pmp_ok,
        "modules_timed_count": len(results),
        "modules_expected_count": expected_count,
        "total_warning_1216": total_w1216,
        "total_warning_441": total_w441,
        "total_unexpected_blackboxes": total_unexp_bb,
        "total_forbidden_arith_cells": total_bad_arith,
        "max_peak_rss_mib": max_rss_mib,
        "modules": results,
    }
    SUMMARY_PATH.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")

    print("\n=== S3B-M2a 500 MHz OpenSTA & Area Summary ===")
    print(f"Modules timed         : {len(results)}/{expected_count} (all_met_500mhz={all_met})")
    print(f"38-leaf comparable    : logic={new_38_logic:.2f} kGE (gate<=3550), sram={new_38_sram:.2f} kGE, tot={new_38_total:.2f} kGE (gate<=3850)")
    print(f"Frontend-inclusive    : logic={new_incl_fe_logic:.2f} kGE (gate<=3575), tot={new_incl_fe_total:.2f} kGE (gate<=3875)")
    print(f"Net PMP logic delta   : {net_pmp_logic_delta:+.2f} kGE (gate<=+25.00 kGE)")
    print(f"Per-module deltas     : {per_module_delta}")
    print(f"Hygiene               : W1216={total_w1216}, W441={total_w441}, unexpBB={total_unexp_bb}, badArith={total_bad_arith}")
    print(f"Summary written to    : {SUMMARY_PATH}")

    ok = (
        summary["all_modules_met_500mhz"]
        and area_38_ok
        and area_fe_ok
        and net_pmp_ok
        and total_w1216 == 0
        and total_w441 == 0
        and total_unexp_bb == 0
        and total_bad_arith == 0
    )
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
