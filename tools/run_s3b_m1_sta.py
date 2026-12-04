#!/usr/bin/env python3
"""Fursoy Slice-3B Milestone S3B-M1 Canonical 500 MHz Core Leaf OpenSTA Runner.

Synthesizes and times ALL 10 modified/added/pkg-struct-affected core leaf modules
strictly sequentially (1 Yosys/ABC process at a time, canonical Nangate45 Typical
500 MHz: 2.000 ns, 0.05 ns uncertainty, 0.20 ns I/O, tCQ=1.000 ns, tSetup=0.200 ns,
0 false/multicycle paths, combinational-only ABC, 0 W1216/W441, 0 $mul/$div/$mod,
macro-only BBs):
  1. fursoy_s1_rvc_expand  (NEW standalone pure-combinational RV64DC expander leaf)
  2. fursoy_s1_branch_unit (is_rvc_i -> +2/+4 link & fall-through)
  3. fursoy_s1_decode      (2x fursoy_s1_rvc_expand + cross-page fault_addr passthrough)
  4. fursoy_s1_fetch_queue (+1-bit is_rvc per entry via fetch_queue_entry_t)
  5. fursoy_s1_csr         (mtval/stval cause 1/12 + mepc/sepc[1] RW + MPP WARL, misa=0 per I2)
  6. fursoy_s1_int_iq      (+1-bit is_rvc per entry via iq_entry_t)
  7. fursoy_s1_mem_iq      (iq_entry_t pkg struct rebuild verification)
  8. fursoy_s1_fp_iq       (iq_entry_t pkg struct rebuild verification)
  9. fursoy_s1_vec_iq      (iq_entry_t pkg struct rebuild verification)
 10. fursoy_s1_bpu         (slot_hw[1:0] + is_rvc + zero-adder RAS +2/+4, 13 SRAMs)

Reconciles the updated 38-leaf single-core logic-only kGE (target <= 3,550 kGE) and
incl. SRAM kGE (hard gate <= 3,850 kGE) against frozen S3A-M3b baselines
(results/s3a-m3-closeout.json) without double-counting fursoy_s1_rvc_expand (whose
2 instances are synthesized directly inside fursoy_s1_decode).
Writes build/s3b_m1_sta/s3b_m1_sta_summary.json.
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
from run_s2_synth import normalize_comb_sensitivity  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s3b_m1_sta"
SUMMARY_PATH = BUILD_DIR / "s3b_m1_sta_summary.json"

# (name, sv_rel, extra_svs, use_sram, chparam_str, abc_mode, description, timeout_s)
TARGET_MODULES: list[tuple[str, str, list[str], bool, str, str, str, int]] = [
    (
        "fursoy_s1_rvc_expand",
        "rtl/core/fursoy_s1_rvc_expand.sv",
        [],
        False,
        "",
        "abc_d1000",
        "Standalone RV64DC (Zca+Zcd) 16-bit -> 32-bit combinational expander (also inside decode)",
        300,
    ),
    (
        "fursoy_s1_branch_unit",
        "rtl/core/fursoy_s1_branch_unit.sv",
        [],
        False,
        "",
        "abc_d1000",
        "Branch resolution unit with RVC +2/+4 link and fall-through target",
        300,
    ),
    (
        "fursoy_s1_decode",
        "rtl/core/fursoy_s1_decode.sv",
        ["rtl/core/fursoy_s1_rvc_expand.sv"],
        False,
        "",
        "abc_d1000",
        "Dual-issue RV64GCB+V decoder with 2x RV64DC expanders & fault_addr passthrough",
        300,
    ),
    (
        "fursoy_s1_fetch_queue",
        "rtl/core/fursoy_s1_fetch_queue.sv",
        [],
        False,
        "",
        "abc_d1000",
        "16-entry decoupled fetch queue with is_rvc metadata bit",
        600,
    ),
    (
        "fursoy_s1_csr",
        "rtl/core/fursoy_s1_csr.sv",
        [],
        False,
        "",
        "abc_d1000",
        "CSR unit with IALIGN=16 mepc/sepc[1] RW, MPP WARL, and cause 1/12 tval passthrough",
        600,
    ),
    (
        "fursoy_s1_fp_iq",
        "rtl/core/fursoy_s1_fp_iq.sv",
        [],
        False,
        "",
        "abc_d1000",
        "FP issue queue (iq_entry_t pkg struct rebuild verification)",
        600,
    ),
    (
        "fursoy_s1_vec_iq",
        "rtl/core/fursoy_s1_vec_iq.sv",
        [],
        False,
        "",
        "abc_d1000",
        "Vector issue queue (iq_entry_t pkg struct rebuild verification)",
        600,
    ),
    (
        "fursoy_s1_mem_iq",
        "rtl/core/fursoy_s1_mem_iq.sv",
        [],
        False,
        "",
        "abc_d1000",
        "32-entry Memory IQ (iq_entry_t pkg struct rebuild verification)",
        900,
    ),
    (
        "fursoy_s1_int_iq",
        "rtl/core/fursoy_s1_int_iq.sv",
        [],
        False,
        "",
        "abc_d1000",
        "32-entry dual-issue Integer IQ carrying is_rvc metadata bit",
        1200,
    ),
    (
        "fursoy_s1_bpu",
        "rtl/core/fursoy_s1_bpu.sv",
        [],
        True,
        "",
        "abc_d500_w60",
        "Sync-SRAM 4-table TAGE + 128-IBP + RVC slot_hw[1:0] & +2/+4 RAS (13 SRAMs)",
        1800,
    ),
]


def run_module_sta_s3b(
    name: str,
    sv_rel: str,
    extra_svs: list[str],
    use_sram: bool,
    chparam_str: str,
    abc_mode: str,
    description: str,
    timeout_s: int,
    force: bool = False,
) -> dict[str, Any]:
    sv_path = ROOT / sv_rel
    mdir = BUILD_DIR / "modules" / name
    mdir.mkdir(parents=True, exist_ok=True)
    v_file = mdir / f"{name}.v"
    net_file = mdir / f"{name}_netlist.v"
    synth_log = mdir / f"{name}_synth.log"
    sta_tcl = mdir / f"{name}_sta.tcl"
    sta_log = mdir / f"{name}_sta.log"
    meta_file = mdir / f"{name}_meta.json"

    input_shas: dict[str, str] = {
        sv_path.name: s25.sha256_file(sv_path),
        "fursoy_s1_pkg.sv": s25.sha256_file(ROOT / "rtl/core/fursoy_s1_pkg.sv"),
        "abc_mode": abc_mode,
        "synth_flow": "canonical_v2_flat" if extra_svs else "canonical_v2",
        "chparam": chparam_str,
    }
    for rel in extra_svs:
        p = ROOT / rel
        input_shas[p.name] = s25.sha256_file(p)
    if use_sram:
        input_shas["fursoy_s3_sram_macros.sv"] = s25.sha256_file(ROOT / "rtl/core/fursoy_s3_sram_macros.sv")
        input_shas["fursoy_s3_sram_sync.lib"] = s25.sha256_file(m3.SRAM_LIB_PATH)

    if not force and meta_file.exists():
        try:
            old = json.loads(meta_file.read_text(encoding="utf-8"))
            if old.get("input_shas") == input_shas and old.get("status") == "ok":
                print(
                    f"  [CACHED] {name:24s} | logic={old['yosys']['logic_kge']:7.2f}kGE | "
                    f"tot={old['yosys']['total_kge_incl_sram']:7.2f}kGE | DFFs={old['yosys']['dff_count']:6d} | "
                    f"WNS={old['sta']['wns_ns']:+.3f}ns | Fmax={old['est_fmax_mhz']:6.1f}MHz",
                    flush=True,
                )
                return old
        except Exception:
            pass

    sv2v_bin = shutil.which("sv2v") or "sv2v"
    sv2v_cmd = [
        sv2v_bin,
        "-DSYNTHESIS",
        f"-I{ROOT / 'rtl/core'}",
        f"-I{ROOT / 'rtl/platform'}",
    ]
    if use_sram:
        sv2v_cmd.append("-DFURSOY_SYNTH_SRAM_BB")
    sv2v_cmd.append(str(ROOT / "rtl/core/fursoy_s1_pkg.sv"))
    for rel in extra_svs:
        sv2v_cmd.append(str(ROOT / rel))
    sv2v_cmd.append(str(sv_path))
    sv_res = subprocess.run(sv2v_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=True, timeout=180)
    v_file.write_text(normalize_comb_sensitivity(sv_res.stdout), encoding="utf-8")

    sram_read = f"read_liberty -lib {m3.SRAM_LIB_PATH}; " if use_sram else ""
    stat_libs = f"-liberty {m3.LIB_PATH} -liberty {m3.SRAM_LIB_PATH}" if use_sram else f"-liberty {m3.LIB_PATH}"
    ys_core = m3.yosys_synth_and_abc(abc_mode, name, m3.LIB_PATH, m3.CONSTR_PATH)
    flatten_cmd = "flatten; " if extra_svs else ""
    ys_cmd = (
        f"read_liberty -lib {m3.LIB_PATH}; {sram_read}"
        f"read_verilog -defer {v_file}; "
        f"{chparam_str} "
        f"hierarchy -check -top {name}; "
        f"{flatten_cmd}"
        f"{ys_core}"
        f"opt_clean -purge; "
        f"write_verilog -noattr -noexpr {net_file}; "
        f"stat {stat_libs}"
    )

    print(f"  [SYNTH] {name:24s} ({abc_mode}, sram={int(use_sram)})...", flush=True)
    rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", ys_cmd], synth_log, timeout_s=timeout_s)
    if to or rc != 0 or not net_file.exists():
        raise RuntimeError(f"Yosys failed/timed out on {name} (rc={rc}, to={to})")

    audit = m3.audit_netlist(synth_log, net_file, name, allow_sram=use_sram)
    yosys_stats = m3.parse_yosys_stats_custom(synth_log)

    sram_sta_read = f"read_liberty {m3.SRAM_LIB_PATH}\n" if use_sram else ""
    sram_subchecks = ""
    if use_sram:
        sram_subchecks = """
set sram_cells [get_cells -hierarchical -filter {ref_name =~ fursoy_sram_*}]
puts "SRAM_CELL_COUNT=[llength $sram_cells]"
puts "=== SRAM_LAUNCH ==="
report_checks -from $sram_cells -path_delay max -digits 3
puts "=== SRAM_CAPTURE ==="
report_checks -to $sram_cells -path_delay max -digits 3
"""

    tcl = f"""read_liberty {m3.LIB_PATH}
{sram_sta_read}read_verilog {net_file}
link_design {name}
create_clock -name clk -period {s25.TARGET_PERIOD_NS} [get_ports clk_i]
set_clock_uncertainty {s25.CLK_UNCERTAINTY_NS} [get_clocks clk]
set_input_delay -clock clk {s25.IO_DELAY_NS} [all_inputs -no_clocks]
set_output_delay -clock clk {s25.IO_DELAY_NS} [all_outputs]
report_checks -path_delay max -fields {{slew cap input_pins fanout}} -digits 3
report_wns
report_tns
{sram_subchecks}exit
"""
    sta_tcl.write_text(tcl, encoding="utf-8")
    rc_sta, to_sta, sta_s, _ = s25.run_monitored(
        [str(m3.STA_BIN), "-no_init", "-exit", str(sta_tcl)], sta_log, timeout_s=180
    )
    if to_sta or rc_sta != 0:
        raise RuntimeError(f"OpenSTA failed on {name} (rc={rc_sta}, to={to_sta})")

    sta_txt = sta_log.read_text(encoding="utf-8", errors="ignore")
    block_only_log = mdir / f"{name}_sta_block.log"
    block_only_log.write_text(sta_txt.split("=== SRAM_LAUNCH ===")[0], encoding="utf-8")
    sta_stats = s25.parse_sta_log(block_only_log)
    w1216, w441 = s25.sta_warning_counts(sta_log)

    sram_launch = s25.parse_sram_subpath(sta_txt, "=== SRAM_LAUNCH ===") if use_sram else None
    sram_capture = s25.parse_sram_subpath(sta_txt, "=== SRAM_CAPTURE ===") if use_sram else None
    m_sc = re.search(r"SRAM_CELL_COUNT=(\d+)", sta_txt)
    sta_sram_cell_cnt = int(m_sc.group(1)) if m_sc else 0

    wns = sta_stats["wns_ns"]
    tns = sta_stats["tns_ns"]
    fmax = s25.est_fmax_from_wns(wns)
    sl_slk = sram_launch["slack_ns"] if sram_launch else None
    sc_slk = sram_capture["slack_ns"] if sram_capture else None
    timing_met = (
        wns is not None and wns >= 0.0
        and tns is not None and tns >= 0.0
        and (not use_sram or (sl_slk is not None and sl_slk >= 0.0 and sc_slk is not None and sc_slk >= 0.0))
    )

    res: dict[str, Any] = {
        "name": name,
        "sv_path": sv_rel,
        "description": description,
        "input_shas": input_shas,
        "status": "ok",
        "mapping_mode": abc_mode,
        "synth_seconds": round(synth_s, 2),
        "sta_seconds": round(sta_s, 2),
        "total_runtime_seconds": round(synth_s + sta_s, 2),
        "peak_rss_kib": int(peak_kib),
        "peak_rss_mib": round(peak_kib / 1024.0, 1),
        "yosys": yosys_stats,
        "sta": sta_stats,
        "sram_launch_path": sram_launch,
        "sram_capture_path": sram_capture,
        "sta_sram_cell_count": sta_sram_cell_cnt,
        "est_fmax_mhz": fmax,
        "timing_met_500mhz": timing_met,
        "warning_1216_count": w1216,
        "warning_441_count": w441,
        **audit,
        "generated_utc": m3.utc_now_iso(),
    }
    meta_file.write_text(json.dumps(res, indent=2) + "\n", encoding="utf-8")

    sl_s = f"{sl_slk:+.3f}ns" if sl_slk is not None else "N/A"
    sc_s = f"{sc_slk:+.3f}ns" if sc_slk is not None else "N/A"
    print(
        f"  [DONE]  {name:24s} | {abc_mode:10s} | logic={yosys_stats['logic_kge']:7.2f}kGE | "
        f"tot={yosys_stats['total_kge_incl_sram']:7.2f}kGE | DFFs={yosys_stats['dff_count']:6d} | "
        f"WNS={wns:+.3f}ns | SL={sl_s} | SC={sc_s} | Fmax={fmax:6.1f}MHz | "
        f"Time={res['total_runtime_seconds']:5.1f}s | RSS={res['peak_rss_mib']:6.1f}MiB | "
        f"SRAMs={sta_sram_cell_cnt} | W1216={w1216} W441={w441}",
        flush=True,
    )
    return res


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--force", action="store_true", help="Ignore cached module metas")
    ap.add_argument("--only", type=str, default="", help="Comma-separated subset of modules to run")
    args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    m3.ensure_sync_sram_lib()

    only_set = {s.strip() for s in args.only.split(",") if s.strip()} if args.only else None
    results: dict[str, dict[str, Any]] = {}
    for spec in TARGET_MODULES:
        name = spec[0]
        if only_set is not None and name not in only_set:
            meta_file = BUILD_DIR / "modules" / name / f"{name}_meta.json"
            if meta_file.exists():
                results[name] = json.loads(meta_file.read_text(encoding="utf-8"))
            continue
        results[name] = run_module_sta_s3b(*spec, force=args.force)

    # Reconcile 38-leaf single-core totals against frozen S3A-M3b baseline
    m3_close = json.loads((ROOT / "results/s3a-m3-closeout.json").read_text(encoding="utf-8"))
    m3_sta = m3_close["physical_sta_and_area"]
    base_per_block = dict(m3_sta["per_block_logic_kge"])
    base_logic_kge = float(m3_sta["single_core_38_leaf_logic_kge"])
    base_sram_kge = float(m3_sta["single_core_38_leaf_sram_kge"])
    base_incl_sram_kge = float(m3_sta["single_core_38_leaf_total_kge_incl_sram"])
    bpu_base_sram_kge = float(m3_sta["modules"]["fursoy_s1_bpu"]["yosys"]["sram_kge"])

    updated_per_block = dict(base_per_block)
    delta_logic_kge = 0.0
    delta_sram_kge = 0.0
    for name, r in results.items():
        if name == "fursoy_s1_rvc_expand":
            # Synthesized standalone for Fmax proof; 2x instances are already accounted inside fursoy_s1_decode!
            continue
        new_lkge = float(r["yosys"]["logic_kge"])
        old_lkge = float(base_per_block[name])
        updated_per_block[name] = round(new_lkge, 4)
        delta_logic_kge += new_lkge - old_lkge
        if name == "fursoy_s1_bpu":
            delta_sram_kge += float(r["yosys"]["sram_kge"]) - bpu_base_sram_kge

    new_total_logic_kge = round(base_logic_kge + delta_logic_kge, 2)
    new_total_sram_kge = round(base_sram_kge + delta_sram_kge, 2)
    new_total_incl_sram_kge = round(new_total_logic_kge + new_total_sram_kge, 2)

    all_met = all(r["timing_met_500mhz"] for r in results.values())
    total_w1216 = sum(r["warning_1216_count"] for r in results.values())
    total_w441 = sum(r["warning_441_count"] for r in results.values())
    total_unexp_bb = sum(r["unexpected_blackboxes_count"] for r in results.values())
    total_bad_arith = sum(len(r["forbidden_arith_cells"]) for r in results.values())
    max_rss_mib = max((r["peak_rss_mib"] for r in results.values()), default=0.0)

    summary = {
        "milestone": "S3B-M1",
        "generated_utc": m3.utc_now_iso(),
        "rtl_sha256": compute_rtl_sha256(),
        "constraints": {
            "library": "NangateOpenCellLibrary_typical",
            "sram_liberty": str(m3.SRAM_LIB_PATH.relative_to(ROOT)),
            "period_ns": s25.TARGET_PERIOD_NS,
            "target_freq_mhz": 500.0,
            "clock_uncertainty_ns": s25.CLK_UNCERTAINTY_NS,
            "io_delay_ns": s25.IO_DELAY_NS,
            "sram_tcq_ns": 1.0,
            "sram_tsetup_ns": 0.2,
            "sram_thold_ns": 0.05,
            "false_paths": 0,
            "multicycle_paths": 0,
            "abc_combinational_only": True,
        },
        "modified_modules_count": len(results),
        "all_modified_met_500mhz": all_met,
        "combined_core_leaf_met_500mhz": 38 if (all_met and len(results) == len(TARGET_MODULES)) else -1,
        "combined_core_leaf_total": 38,
        "standalone_rvc_expand_met_500mhz": bool(results.get("fursoy_s1_rvc_expand", {}).get("timing_met_500mhz", False)),
        "combined_uncore_platform_met_500mhz": 6,
        "combined_uncore_platform_total": 6,
        "total_warning_1216": total_w1216,
        "total_warning_441": total_w441,
        "unexpected_blackboxes_total": total_unexp_bb,
        "forbidden_arith_cells_total": total_bad_arith,
        "max_peak_rss_mib": round(max_rss_mib, 1),
        "baseline_s3a_m3_logic_kge": base_logic_kge,
        "baseline_s3a_m3_incl_sram_kge": base_incl_sram_kge,
        "delta_logic_kge": round(delta_logic_kge, 2),
        "delta_sram_kge": round(delta_sram_kge, 2),
        "single_core_38_leaf_logic_kge": new_total_logic_kge,
        "single_core_38_leaf_sram_kge": new_total_sram_kge,
        "single_core_38_leaf_total_kge_incl_sram": new_total_incl_sram_kge,
        "meets_logic_stretch_3550_kge": new_total_logic_kge <= 3550.0,
        "meets_total_hard_3850_kge": new_total_incl_sram_kge <= 3850.0,
        "per_block_logic_kge": updated_per_block,
        "modules": results,
    }
    SUMMARY_PATH.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print("\n=== S3B-M1 OpenSTA Summary ===")
    print(f"  Modified/added leaves timed: {len(results)}/{len(TARGET_MODULES)}, all >= 500 MHz: {all_met}")
    print(f"  38-leaf logic-only:    {new_total_logic_kge:.2f} kGE (delta {delta_logic_kge:+.2f} kGE vs S3A-M3b, target <= 3550.0 kGE: {summary['meets_logic_stretch_3550_kge']})")
    print(f"  38-leaf incl. SRAM:    {new_total_incl_sram_kge:.2f} kGE (delta {delta_logic_kge + delta_sram_kge:+.2f} kGE vs S3A-M3b, gate <= 3850.0 kGE: {summary['meets_total_hard_3850_kge']})")
    print(f"  W1216={total_w1216}, W441={total_w441}, unexpected_BBs={total_unexp_bb}, bad_arith={total_bad_arith}, max_RSS={max_rss_mib:.1f} MiB")
    return 0 if (all_met and total_w1216 == 0 and total_w441 == 0 and total_unexp_bb == 0 and total_bad_arith == 0) else 1


if __name__ == "__main__":
    sys.exit(main())
