#!/usr/bin/env python3
"""Fursoy Slice-4 M4 500 MHz Nangate45 OpenSTA (45/45 Default 256 MiB + 2 GiB FPGA Spot-Check).

1. Verifies byte-for-byte sv2v invariance against anchor 66871ae for all 30 untouched active
   core leaves + fursoy_s2_coherence_mgr (256 MiB default) that import fursoy_s1_pkg.sv
   without calling is_dram_pa / DRAM_SIZE.
2. Runs fresh canonical 500 MHz Nangate45 OpenSTA at default 256 MiB on all 5 directly
   modified / DRAM_SIZE-plumbed blocks:
     - fursoy_s1_ptw, fursoy_s1_lsu_queues, fursoy_s1_l1d, fursoy_s1_frontend (glue),
       fursoy_s3_virtio_blk
3. Runs fresh canonical 500 MHz Nangate45 OpenSTA at 2 GiB (DRAM_SIZE=64'h80000000) on all
   5 parameterized DRAM_SIZE leaves:
     - fursoy_s1_ptw, fursoy_s1_lsu_queues, fursoy_s1_l1d, fursoy_s3_virtio_blk,
       fursoy_s2_coherence_mgr

Writes build/s4_m4_sta/s4_m4_sta_summary.json.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import run_s25_core_sta as s25  # noqa: E402
import run_s3a_m2c_sta as m2c  # noqa: E402
import run_s3a_m3_sta as m3  # noqa: E402
import run_s3b_m1_sta as m1  # noqa: E402
import run_s3b_m3a_sta as m3a  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s4_m4_sta"
SUMMARY_PATH = BUILD_DIR / "s4_m4_sta_summary.json"
DRAM_2G_HEX = "64'h0000000080000000"

MODIFIED_CORE_SPECS = [
    (
        "fursoy_s1_ptw",
        "rtl/core/fursoy_s1_ptw.sv",
        [],
        False,
        "",
        "abc_d1000",
        "S4-M4 Sv39 PTW (parameterized DRAM_SIZE)",
        300,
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
        "S4-M4 LSU Queues (SMP=1, parameterized DRAM_SIZE)",
        900,
    ),
    (
        "fursoy_s1_l1d",
        "rtl/core/fursoy_s1_l1d.sv",
        [],
        True,
        "chparam -set SMP_COHERENCE_EN 1 fursoy_s1_l1d;",
        "abc_d500",
        "S4-M4 L1D (SMP=1, 10 SRAMs, parameterized DRAM_SIZE)",
        1800,
    ),
]


def verify_untouched_sv2v_invariance(anchor_sha: str, untouched_leaves: list[str]) -> dict[str, Any]:
    old_pkg = subprocess.check_output(["git", "show", f"{anchor_sha}:rtl/core/fursoy_s1_pkg.sv"], cwd=ROOT)
    checked = {}
    with tempfile.TemporaryDirectory(prefix="s4_m4_sv2v_") as td:
        old_pkg_path = Path(td) / "fursoy_s1_pkg.sv"
        old_pkg_path.write_bytes(old_pkg)
        for mod in untouched_leaves:
            sv = ROOT / f"rtl/core/{mod}.sv"
            if not sv.exists():
                continue
            extra = []
            if mod == "fursoy_s1_alu":
                extra = ["rtl/core/fursoy_s1_ks_adder.sv"]
            elif mod == "fursoy_s1_decode":
                extra = ["rtl/core/fursoy_s1_rvc_expand.sv"]
            elif mod == "fursoy_s1_csr":
                extra = ["rtl/core/fursoy_s1_ks_adder.sv", "rtl/core/fursoy_s1_pmp.sv"]
            cmd_new = [
                "sv2v", "-DSYNTHESIS", "-DFURSOY_SYNTH_SRAM_BB",
                "-Irtl/core", "-Irtl/common",
                "rtl/core/fursoy_s1_pkg.sv", *extra, f"rtl/core/{mod}.sv",
            ]
            cmd_old = [
                "sv2v", "-DSYNTHESIS", "-DFURSOY_SYNTH_SRAM_BB",
                f"-I{td}", "-Irtl/core", "-Irtl/common",
                str(old_pkg_path), *extra, f"rtl/core/{mod}.sv",
            ]
            h_new = hashlib.sha256(subprocess.check_output(cmd_new, cwd=ROOT)).hexdigest()
            h_old = hashlib.sha256(subprocess.check_output(cmd_old, cwd=ROOT)).hexdigest()
            checked[mod] = (h_new == h_old)
            if h_new != h_old:
                raise RuntimeError(f"Unexpected sv2v diff on untouched leaf {mod}!")
        # Also verify fursoy_s2_coherence_mgr at default 256 MiB
        cm_files = ["rtl/core/fursoy_s3_sram_macros.sv", "rtl/platform/fursoy_s2_l2.sv", "rtl/platform/fursoy_s2_coherence_mgr.sv"]
        h_cm_new = hashlib.sha256(subprocess.check_output(
            ["sv2v", "-DSYNTHESIS", "-DFURSOY_SYNTH_SRAM_BB", "-Irtl/core", "-Irtl/common", "-Irtl/platform", "rtl/core/fursoy_s1_pkg.sv", *cm_files],
            cwd=ROOT,
        )).hexdigest()
        h_cm_old = hashlib.sha256(subprocess.check_output(
            ["sv2v", "-DSYNTHESIS", "-DFURSOY_SYNTH_SRAM_BB", f"-I{td}", "-Irtl/core", "-Irtl/common", "-Irtl/platform", str(old_pkg_path), *cm_files],
            cwd=ROOT,
        )).hexdigest()
        checked["fursoy_s2_coherence_mgr_256m"] = (h_cm_new == h_cm_old)
        if h_cm_new != h_cm_old:
            raise RuntimeError("Unexpected sv2v diff on fursoy_s2_coherence_mgr (256 MiB)!")
    return {
        "anchor_commit": anchor_sha,
        "checked_count": len(checked),
        "all_byte_identical": all(checked.values()),
    }


def run_cohmgr_2g(out_dir: Path, timeout_s: int = 1200, force: bool = False) -> dict[str, Any]:
    """Run fursoy_s2_coherence_mgr at DRAM_SIZE = 2 GiB (64'h80000000)."""
    name = "fursoy_s2_coherence_mgr"
    sv_paths = [
        ROOT / "rtl/core/fursoy_s1_pkg.sv",
        ROOT / "rtl/core/fursoy_s3_sram_macros.sv",
        ROOT / "rtl/platform/fursoy_s2_l2.sv",
        ROOT / "rtl/platform/fursoy_s2_coherence_mgr.sv",
    ]
    mdir = out_dir / "modules" / name
    mdir.mkdir(parents=True, exist_ok=True)
    v_file = mdir / f"{name}.v"
    net_file = mdir / f"{name}_netlist.v"
    synth_log = mdir / f"{name}_synth.log"
    sta_tcl = mdir / f"{name}_sta.tcl"
    sta_log = mdir / f"{name}_sta.log"
    meta_file = mdir / f"{name}_meta.json"

    input_shas = {p.name: s25.sha256_file(p) for p in sv_paths}
    input_shas["fursoy_s3_sram_sync.lib"] = s25.sha256_file(m2c.SRAM_LIB_PATH)
    input_shas["dram_size"] = DRAM_2G_HEX

    if not force and meta_file.exists():
        cached = json.loads(meta_file.read_text(encoding="utf-8"))
        if cached.get("input_shas") == input_shas and cached.get("status") == "ok":
            print(f"  [CACHED] {name} (2 GiB) | WNS={cached['sta']['wns_ns']:+.3f}ns | Fmax={cached['est_fmax_mhz']:.1f}MHz")
            return cached

    sv2v_bin = shutil.which("sv2v") or "sv2v"
    sv_res = subprocess.run(
        [
            sv2v_bin, "-DSYNTHESIS", "-DFURSOY_SYNTH_SRAM_BB",
            f"-I{ROOT / 'rtl/core'}", f"-I{ROOT / 'rtl/platform'}",
            *[str(p) for p in sv_paths],
        ],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=True, timeout=120,
    )
    v_file.write_text(m3a.normalize_comb_sensitivity(sv_res.stdout), encoding="utf-8")

    abc_scr = "+strash;balance;&get,-n;&nf,-D,600;&put;buffer,-N,32,-S,90;upsize,-D,600;stime,-p"
    ys_cmd = (
        f"read_liberty -lib {m2c.LIB_PATH}; "
        f"read_liberty -lib {m2c.SRAM_LIB_PATH}; "
        f"read_verilog -defer {v_file}; "
        f"chparam -set NUM_HARTS 4 -set L2_SETS 512 -set DRAM_SIZE {DRAM_2G_HEX} {name}; "
        f"hierarchy -check -top {name}; "
        f"synth -top {name} -noabc -noshare; "
        f"dfflibmap -liberty {m2c.LIB_PATH}; "
        f"abc -constr {m2c.CONSTR_PATH} -liberty {m2c.LIB_PATH} -script {abc_scr}; "
        f"opt_clean -purge; "
        f"write_verilog -noattr -noexpr {net_file}; "
        f"stat -liberty {m2c.LIB_PATH} -liberty {m2c.SRAM_LIB_PATH}"
    )
    print(f"  [SYNTH]  {name} (2 GiB, abc_d600, 19 SRAMs)...", flush=True)
    rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", ys_cmd], synth_log, timeout_s=timeout_s)
    if to or rc != 0 or not net_file.exists():
        raise RuntimeError(f"Yosys failed for {name} (2 GiB) rc={rc} to={to}")

    audit = m2c.audit_netlist_and_log(synth_log, net_file, name, allow_sram=True)
    yosys_stats = m2c.parse_yosys_stats_custom(synth_log)

    tcl = f"""read_liberty {m2c.LIB_PATH}
read_liberty {m2c.SRAM_LIB_PATH}
read_verilog {net_file}
link_design {name}
create_clock -name clk -period {s25.TARGET_PERIOD_NS} [get_ports clk_i]
set_clock_uncertainty {s25.CLK_UNCERTAINTY_NS} [get_clocks clk]
set_input_delay -clock clk {s25.IO_DELAY_NS} [all_inputs -no_clocks]
set_output_delay -clock clk {s25.IO_DELAY_NS} [all_outputs]
report_checks -path_delay max -fields {{slew cap input_pins fanout}} -digits 3
report_wns
report_tns
set sram_cells [get_cells -hierarchical -filter "ref_name =~ fursoy_sram_*"]
puts "SRAM_CELL_COUNT=[llength $sram_cells]"
puts "=== SRAM_LAUNCH ==="
report_checks -from $sram_cells -path_delay max -digits 3
puts "=== SRAM_CAPTURE ==="
report_checks -to $sram_cells -path_delay max -digits 3
exit
"""
    sta_tcl.write_text(tcl, encoding="utf-8")
    rc_sta, to_sta, sta_s, _ = s25.run_monitored(
        [str(m2c.STA_BIN), "-no_init", "-exit", str(sta_tcl)], sta_log, timeout_s=180
    )
    if to_sta or rc_sta != 0:
        raise RuntimeError(f"OpenSTA failed for {name} (2 GiB) rc={rc_sta} to={to_sta}")

    sta_txt = sta_log.read_text(encoding="utf-8", errors="ignore")
    block_only_log = mdir / f"{name}_sta_block.log"
    block_only_log.write_text(sta_txt.split("=== SRAM_LAUNCH ===")[0], encoding="utf-8")
    sta_stats = s25.parse_sta_log(block_only_log)
    w1216, w441 = s25.sta_warning_counts(sta_log)
    sram_launch = s25.parse_sram_subpath(sta_txt, "=== SRAM_LAUNCH ===")
    sram_capture = s25.parse_sram_subpath(sta_txt, "=== SRAM_CAPTURE ===")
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
        and sl_slk is not None and sl_slk >= 0.0
        and sc_slk is not None and sc_slk >= 0.0
        and w1216 == 0 and w441 == 0
    )

    res = {
        "name": name,
        "params": {"NUM_HARTS": 4, "L2_SETS": 512, "DRAM_SIZE": DRAM_2G_HEX},
        "input_shas": input_shas,
        "status": "ok",
        "mapping_mode": "abc_d600",
        "synth_seconds": round(synth_s, 2),
        "sta_seconds": round(sta_s, 2),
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
    }
    meta_file.write_text(json.dumps(res, indent=2) + "\n", encoding="utf-8")
    print(
        f"  [DONE]   {name} (2 GiB) | logic={yosys_stats['logic_kge']:.2f}kGE | DFFs={yosys_stats['dff_count']} "
        f"| WNS={wns:+.3f}ns | Fmax={fmax:.1f}MHz | SRAMs={sta_sram_cell_cnt} | W1216={w1216} W441={w441} | Time={synth_s+sta_s:.1f}s",
        flush=True,
    )
    return res


def main() -> int:
    ap = argparse.ArgumentParser(description="Run S4-M4 OpenSTA (45/45 default 256 MiB + 2 GiB FPGA spot-check)")
    ap.add_argument("--force", action="store_true")
    args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    m3.ensure_sync_sram_lib()

    prev_sta_ref = json.loads((ROOT / "build/s4_m3_sta/s4_m3_sta_summary.json").read_text(encoding="utf-8"))
    base_38 = prev_sta_ref["core_38_leaf_rollup"]
    modified_core_names = {"fursoy_s1_ptw", "fursoy_s1_lsu_queues", "fursoy_s1_l1d"}
    untouched_active = [
        k for k, v in base_38.items()
        if v.get("status") != "pruned_rvv_en0" and k not in modified_core_names
    ]

    print("=== [1/3] Verifying byte-for-byte sv2v invariance on 30 untouched active leaves + cmgr(256M) ===")
    invariance = verify_untouched_sv2v_invariance("66871ae", untouched_active)
    print(f"  [SV2V INVARIANCE PASS] {invariance['checked_count']} blocks byte-for-byte identical to 66871ae")

    print("=== [2/3] Fresh 500 MHz OpenSTA at Default 256 MiB (5 modified/plumbed blocks) ===")
    m1.BUILD_DIR = BUILD_DIR / "dram_256m"
    m3a.BUILD_DIR = BUILD_DIR / "dram_256m"
    m1.BUILD_DIR.mkdir(parents=True, exist_ok=True)

    fresh_256m: dict[str, dict[str, Any]] = {}
    for spec in MODIFIED_CORE_SPECS:
        fresh_256m[spec[0]] = m1.run_module_sta_s3b(*spec, force=args.force)
    fresh_256m["fursoy_s1_frontend"] = m1.run_frontend_glue_sta(force=args.force)
    fresh_256m["fursoy_s3_virtio_blk"] = m3a.run_logic_block(
        name="fursoy_s3_virtio_blk",
        sv_paths=[ROOT / "rtl/platform/fursoy_s3_virtio_blk.sv"],
        chparam="",
        params_dict={"DRAM_SIZE": "64'h10000000"},
        description="S4-M4 VirtIO-blk MMIO v2 (default 256 MiB)",
        force=args.force,
    )

    print("=== [3/3] Fresh 500 MHz OpenSTA Spot-Check at 2 GiB (DRAM_SIZE=64'h80000000, 5 blocks) ===")
    dir_2g = BUILD_DIR / "dram_2g"
    dir_2g.mkdir(parents=True, exist_ok=True)
    m1.BUILD_DIR = dir_2g
    m3a.BUILD_DIR = dir_2g

    fresh_2g: dict[str, dict[str, Any]] = {}
    for (name, sv_path, extra_svs, use_sram, chp, abc_mode, desc, timeout_s) in MODIFIED_CORE_SPECS:
        chp_2g = f"{chp} chparam -set DRAM_SIZE {DRAM_2G_HEX} {name};".strip()
        fresh_2g[name] = m1.run_module_sta_s3b(
            name, sv_path, extra_svs, use_sram, chp_2g, abc_mode, f"{desc} [2 GiB]", timeout_s, force=args.force
        )
    fresh_2g["fursoy_s3_virtio_blk"] = m3a.run_logic_block(
        name="fursoy_s3_virtio_blk",
        sv_paths=[ROOT / "rtl/platform/fursoy_s3_virtio_blk.sv"],
        chparam=f"chparam -set DRAM_SIZE {DRAM_2G_HEX} fursoy_s3_virtio_blk",
        params_dict={"DRAM_SIZE": DRAM_2G_HEX},
        description="S4-M4 VirtIO-blk MMIO v2 (2 GiB FPGA)",
        force=args.force,
    )
    fresh_2g["fursoy_s2_coherence_mgr"] = run_cohmgr_2g(dir_2g, timeout_s=1200, force=args.force)

    # Build 45/45 rollup
    leaf_38: dict[str, dict[str, Any]] = {}
    for mod, prev in base_38.items():
        if mod in fresh_256m:
            fm = fresh_256m[mod]
            lkge = float(fm["yosys"]["logic_kge"])
            leaf_38[mod] = {
                "status": "fresh_s4_m4",
                "logic_kge_active_rvv0": round(lkge, 2),
                "wns_ns": fm["sta"]["wns_ns"],
                "est_fmax_mhz": fm["est_fmax_mhz"],
                "timing_met_500mhz": bool(fm["timing_met_500mhz"]),
                "warning_1216_count": fm["warning_1216_count"],
                "warning_441_count": fm["warning_441_count"],
                "dff_count": fm["yosys"]["dff_count"],
                "provenance": "fresh_s4_m4_final_sha",
            }
        else:
            leaf_38[mod] = dict(prev)

    total_38_kge = round(sum(float(v["logic_kge_active_rvv0"]) for v in leaf_38.values()), 2)
    fg_kge = round(float(fresh_256m["fursoy_s1_frontend"]["yosys"]["logic_kge"]), 2)
    all_256_met = all(bool(m.get("timing_met_500mhz")) for m in fresh_256m.values())
    all_2g_met = all(bool(m.get("timing_met_500mhz")) for m in fresh_2g.values())
    tot_w1216 = sum(int(m.get("warning_1216_count", 0)) for m in list(fresh_256m.values()) + list(fresh_2g.values()))
    tot_w441 = sum(int(m.get("warning_441_count", 0)) for m in list(fresh_256m.values()) + list(fresh_2g.values()))
    tot_unexp = sum(len(m.get("unexpected_blackboxes", [])) for m in list(fresh_256m.values()) + list(fresh_2g.values()))

    summary = {
        "schema_version": "s4-m4-sta-v1",
        "rtl_sha256": compute_rtl_sha256(),
        "sv2v_untouched_invariance": invariance,
        "all_45_blocks_met_500mhz": bool(all_256_met and invariance["all_byte_identical"]),
        "all_5_dram_2g_blocks_met_500mhz": bool(all_2g_met),
        "total_warning_1216": tot_w1216,
        "total_warning_441": tot_w441,
        "unexpected_blackboxes_total": tot_unexp,
        "rollup_45_blocks": {
            "blocks_meeting_500mhz": 45 if (all_256_met and invariance["all_byte_identical"]) else -1,
            "active_rvv0_38_leaf_logic_kge": total_38_kge,
            "frontend_glue_logic_kge": fg_kge,
            "active_rvv0_incl_frontend_glue_logic_kge": round(total_38_kge + fg_kge, 2),
        },
        "fresh_256m_default": fresh_256m,
        "fresh_2g_fpga_spotcheck": fresh_2g,
        "core_38_leaf_rollup": leaf_38,
    }
    SUMMARY_PATH.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(f"\n[S4-M4 STA] 45/45_256M={summary['all_45_blocks_met_500mhz']} | 5/5_2G={summary['all_5_dram_2g_blocks_met_500mhz']} | W1216={tot_w1216} W441={tot_w441} -> {SUMMARY_PATH}")
    return 0 if (summary["all_45_blocks_met_500mhz"] and summary["all_5_dram_2g_blocks_met_500mhz"]) else 1


if __name__ == "__main__":
    raise SystemExit(main())
