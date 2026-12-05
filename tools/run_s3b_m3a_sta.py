#!/usr/bin/env python3
"""Fursoy Slice-3B Milestone S3B-M3a: Canonical 500 MHz Uncore OpenSTA Runner.

Synthesizes and times strictly sequentially (1 Yosys/ABC process at a time)
all added/modified platform blocks for S3B-M3a under canonical Nangate45 Typical
+ 1-cycle sync-SRAM Liberty constraints:
  1. fursoy_s3_virtio_blk (default BASE_ADDR/DRAM params, 0 blackboxes)
  2. fursoy_s2_mmio_xbar  (NUM_HARTS=4, 4 slaves incl. TGT_VIRTIO, 0 blackboxes)
  3. fursoy_s2_plic       (NUM_HARTS=4, 32 IRQ sources incl. Source 2 VirtIO-blk, 0 blackboxes)
  4. fursoy_s2_coherence_mgr (NUM_HARTS=4, L2_SETS=512, coherent DMA port, inclusive of u_l2,
                              -DFURSOY_SYNTH_SRAM_BB, 19 sync-SRAM macros, <= 950 kGE)

Canonical constraints:
  - Period: 2.000 ns (500 MHz), clock uncertainty: 0.05 ns, I/O delay: 0.20 ns
  - 0 set_false_path / 0 set_multicycle_path / 0 Warning 1216 / 0 Warning 441
  - 0 $div / 0 $mod / 0 $mul / 0 $memwr / 0 unexpected blackboxes
  - Explicit SRAM_LAUNCH (-from) and SRAM_CAPTURE (-to) >= 0.000 ns for coherence_mgr
  - Peak Yosys RSS < 8 GiB (< 8,192 MiB)
  - fursoy_s2_coherence_mgr inclusive logic area <= 950.0 kGE

Writes build/s3b_m3a_sta/s3b_m3a_sta.json.
"""

from __future__ import annotations

import argparse
import datetime as dt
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
import run_s3a_m2c_sta as m2c  # noqa: E402
from run_s2_synth import normalize_comb_sensitivity  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s3b_m3a_sta"
OUT_JSON = BUILD_DIR / "s3b_m3a_sta.json"


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def run_logic_block(
    name: str,
    sv_paths: list[Path],
    chparam: str,
    params_dict: dict[str, Any],
    description: str,
    abc_d_primary: int = 800,
    abc_d_fallback: int = 1000,
    timeout_s: int = 360,
    force: bool = False,
) -> dict[str, Any]:
    mdir = BUILD_DIR / "modules" / name
    mdir.mkdir(parents=True, exist_ok=True)
    v_file = mdir / f"{name}.v"
    net_file = mdir / f"{name}_netlist.v"
    synth_log = mdir / f"{name}_synth.log"
    sta_tcl = mdir / f"{name}_sta.tcl"
    sta_log = mdir / f"{name}_sta.log"
    meta_file = mdir / f"{name}_meta.json"

    input_shas = {p.name: s25.sha256_file(p) for p in sv_paths}
    if not force and meta_file.exists():
        try:
            old = json.loads(meta_file.read_text(encoding="utf-8"))
            if old.get("input_shas") == input_shas and old.get("status") == "ok":
                if synth_log.exists() and net_file.exists():
                    old.update(m2c.audit_netlist_and_log(synth_log, net_file, name, allow_sram=False))
                    meta_file.write_text(json.dumps(old, indent=2) + "\n", encoding="utf-8")
                print(
                    f"  [CACHED] {name:24s} | logic={old['yosys']['logic_kge']:7.2f}kGE | "
                    f"WNS={old['sta']['wns_ns']:+.3f}ns | Fmax={old['est_fmax_mhz']:6.1f}MHz",
                    flush=True,
                )
                return old
        except Exception:
            pass

    sv2v_bin = shutil.which("sv2v") or "sv2v"
    sv_res = subprocess.run(
        [
            sv2v_bin,
            "-DSYNTHESIS",
            f"-I{ROOT / 'rtl/core'}",
            f"-I{ROOT / 'rtl/platform'}",
            *[str(p) for p in sv_paths],
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=True,
        timeout=120,
    )
    v_file.write_text(normalize_comb_sensitivity(sv_res.stdout), encoding="utf-8")

    abc_p = (
        f"+strash;balance;&get,-n;&nf,-D,{abc_d_primary};&put;"
        f"buffer,-N,32,-S,90;upsize,-D,{abc_d_primary};stime,-p"
    )
    abc_fb = (
        f"+strash;balance;&get,-n;&nf,-D,{abc_d_fallback};&put;"
        f"buffer,-N,32,-S,90;upsize,-D,{abc_d_fallback};stime,-p"
    )

    def _ys(abc_scr: str) -> str:
        chp = f"{chparam}; " if chparam else ""
        return (
            f"read_liberty -lib {m2c.LIB_PATH}; "
            f"read_verilog -defer {v_file}; "
            f"{chp}"
            f"hierarchy -check -top {name}; "
            f"synth -top {name} -noabc -noshare; "
            f"dfflibmap -liberty {m2c.LIB_PATH}; "
            f"abc -constr {m2c.CONSTR_PATH} -liberty {m2c.LIB_PATH} -script {abc_scr}; "
            f"opt_clean -purge; "
            f"write_verilog -noattr -noexpr {net_file}; "
            f"stat -liberty {m2c.LIB_PATH}"
        )

    print(f"  [SYNTH]  {name:24s} (abc_d{abc_d_primary}, 0 blackboxes)...", flush=True)
    mapping_mode = f"abc_d{abc_d_primary}"
    rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", _ys(abc_p)], synth_log, timeout_s=timeout_s)
    if to or rc != 0 or not net_file.exists():
        print(f"  [RETRY]  {name:24s} (abc_d{abc_d_fallback} fallback)...", flush=True)
        mapping_mode = f"abc_d{abc_d_fallback}"
        rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", _ys(abc_fb)], synth_log, timeout_s=timeout_s)
        if to or rc != 0 or not net_file.exists():
            raise RuntimeError(f"Yosys failed/timed out on {name} (rc={rc}, to={to})")

    audit = m2c.audit_netlist_and_log(synth_log, net_file, name, allow_sram=False)
    yosys_stats = m2c.parse_yosys_stats_custom(synth_log)

    tcl = f"""read_liberty {m2c.LIB_PATH}
read_verilog {net_file}
link_design {name}
create_clock -name clk -period {s25.TARGET_PERIOD_NS} [get_ports clk_i]
set_clock_uncertainty {s25.CLK_UNCERTAINTY_NS} [get_clocks clk]
set_input_delay -clock clk {s25.IO_DELAY_NS} [all_inputs -no_clocks]
set_output_delay -clock clk {s25.IO_DELAY_NS} [all_outputs]
report_checks -path_delay max -fields {{slew cap input_pins fanout}} -digits 3
report_wns
report_tns
exit
"""
    sta_tcl.write_text(tcl, encoding="utf-8")
    rc_sta, to_sta, sta_s, _ = s25.run_monitored(
        [str(m2c.STA_BIN), "-no_init", "-exit", str(sta_tcl)], sta_log, timeout_s=180
    )
    if to_sta or rc_sta != 0:
        raise RuntimeError(f"OpenSTA failed on {name} (rc={rc_sta}, to={to_sta})")

    sta_stats = s25.parse_sta_log(sta_log)
    w1216, w441 = s25.sta_warning_counts(sta_log)
    wns = sta_stats["wns_ns"]
    tns = sta_stats["tns_ns"]
    fmax = s25.est_fmax_from_wns(wns)
    timing_met = wns is not None and wns >= 0.0 and tns is not None and tns >= 0.0

    res = {
        "name": name,
        "params": params_dict,
        "description": description,
        "input_shas": input_shas,
        "status": "ok",
        "mapping_mode": mapping_mode,
        "synth_seconds": round(synth_s, 2),
        "sta_seconds": round(sta_s, 2),
        "total_runtime_seconds": round(synth_s + sta_s, 2),
        "peak_rss_kib": int(peak_kib),
        "peak_rss_mib": round(peak_kib / 1024.0, 1),
        "yosys": yosys_stats,
        "sta": sta_stats,
        "sta_sram_cell_count": 0,
        "est_fmax_mhz": fmax,
        "timing_met_500mhz": timing_met,
        "warning_1216_count": w1216,
        "warning_441_count": w441,
        **audit,
        "generated_utc": utc_now_iso(),
    }
    meta_file.write_text(json.dumps(res, indent=2) + "\n", encoding="utf-8")
    print(
        f"  [DONE]   {name:24s} | {mapping_mode:10s} | logic={yosys_stats['logic_kge']:7.2f}kGE | "
        f"DFFs={yosys_stats['dff_count']:6d} | WNS={wns:+.3f}ns | Fmax={fmax:6.1f}MHz | "
        f"Time={res['total_runtime_seconds']:5.1f}s | RSS={res['peak_rss_mib']:6.1f}MiB | "
        f"W1216={w1216} W441={w441}",
        flush=True,
    )
    return res


def run_cohmgr_block(timeout_s: int = 720, force: bool = False) -> dict[str, Any]:
    name = "fursoy_s2_coherence_mgr"
    sv_paths = [
        ROOT / "rtl/core/fursoy_s1_pkg.sv",
        ROOT / "rtl/core/fursoy_s3_sram_macros.sv",
        ROOT / "rtl/platform/fursoy_s2_l2.sv",
        ROOT / "rtl/platform/fursoy_s2_coherence_mgr.sv",
    ]
    mdir = BUILD_DIR / "modules" / name
    mdir.mkdir(parents=True, exist_ok=True)
    v_file = mdir / f"{name}.v"
    net_file = mdir / f"{name}_netlist.v"
    synth_log = mdir / f"{name}_synth.log"
    sta_tcl = mdir / f"{name}_sta.tcl"
    sta_log = mdir / f"{name}_sta.log"
    meta_file = mdir / f"{name}_meta.json"

    input_shas = {p.name: s25.sha256_file(p) for p in sv_paths}
    input_shas["fursoy_s3_sram_sync.lib"] = s25.sha256_file(m2c.SRAM_LIB_PATH)

    if not force and meta_file.exists():
        try:
            old = json.loads(meta_file.read_text(encoding="utf-8"))
            if old.get("input_shas") == input_shas and old.get("status") == "ok":
                if synth_log.exists() and net_file.exists():
                    old.update(m2c.audit_netlist_and_log(synth_log, net_file, name, allow_sram=True))
                    meta_file.write_text(json.dumps(old, indent=2) + "\n", encoding="utf-8")
                print(
                    f"  [CACHED] {name:24s} | logic={old['yosys']['logic_kge']:7.2f}kGE | "
                    f"WNS={old['sta']['wns_ns']:+.3f}ns | Fmax={old['est_fmax_mhz']:6.1f}MHz",
                    flush=True,
                )
                return old
        except Exception:
            pass

    sv2v_bin = shutil.which("sv2v") or "sv2v"
    sv_res = subprocess.run(
        [
            sv2v_bin,
            "-DSYNTHESIS",
            "-DFURSOY_SYNTH_SRAM_BB",
            f"-I{ROOT / 'rtl/core'}",
            f"-I{ROOT / 'rtl/platform'}",
            *[str(p) for p in sv_paths],
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=True,
        timeout=120,
    )
    v_file.write_text(normalize_comb_sensitivity(sv_res.stdout), encoding="utf-8")

    abc_p = "+strash;balance;&get,-n;&nf,-D,500;&put;buffer,-N,32,-S,90;upsize,-D,500;stime,-p"
    abc_fb = "+strash;balance;&get,-n;&nf,-D,600;&put;buffer,-N,32,-S,90;upsize,-D,600;stime,-p"

    def _ys(abc_scr: str) -> str:
        return (
            f"read_liberty -lib {m2c.LIB_PATH}; "
            f"read_liberty -lib {m2c.SRAM_LIB_PATH}; "
            f"read_verilog -defer {v_file}; "
            f"chparam -set NUM_HARTS 4 -set L2_SETS 512 {name}; "
            f"hierarchy -check -top {name}; "
            f"synth -top {name} -noabc -noshare; "
            f"dfflibmap -liberty {m2c.LIB_PATH}; "
            f"abc -constr {m2c.CONSTR_PATH} -liberty {m2c.LIB_PATH} -script {abc_scr}; "
            f"opt_clean -purge; "
            f"write_verilog -noattr -noexpr {net_file}; "
            f"stat -liberty {m2c.LIB_PATH} -liberty {m2c.SRAM_LIB_PATH}"
        )

    print(
        f"  [SYNTH]  {name:24s} (NUM_HARTS=4, L2_SETS=512, coherent DMA, abc_d500, sync-SRAM)...",
        flush=True,
    )
    mapping_mode = "abc_d500"
    rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", _ys(abc_p)], synth_log, timeout_s=min(timeout_s, 600))
    if to or rc != 0 or not net_file.exists():
        print(f"  [RETRY]  {name:24s} (abc_d600 fallback)...", flush=True)
        mapping_mode = "abc_d600"
        rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", _ys(abc_fb)], synth_log, timeout_s=timeout_s)
        if to or rc != 0 or not net_file.exists():
            raise RuntimeError(f"Yosys failed/timed out on {name} (rc={rc}, to={to})")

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
        raise RuntimeError(f"OpenSTA failed on {name} (rc={rc_sta}, to={to_sta})")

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
    )

    res = {
        "name": name,
        "params": {"NUM_HARTS": 4, "L2_SETS": 512},
        "description": "4-Hart Inclusive MESI Coherence Manager + Coherent VirtIO DMA Port (inclusive of sync-SRAM u_l2)",
        "input_shas": input_shas,
        "status": "ok",
        "mapping_mode": mapping_mode,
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
        "generated_utc": utc_now_iso(),
    }
    meta_file.write_text(json.dumps(res, indent=2) + "\n", encoding="utf-8")
    sl_s = f"{sl_slk:+.3f}ns" if sl_slk is not None else "N/A"
    sc_s = f"{sc_slk:+.3f}ns" if sc_slk is not None else "N/A"
    print(
        f"  [DONE]   {name:24s} | {mapping_mode:10s} | logic={yosys_stats['logic_kge']:7.2f}kGE | "
        f"tot={yosys_stats['total_kge_incl_sram']:7.2f}kGE | DFFs={yosys_stats['dff_count']:6d} | "
        f"WNS={wns:+.3f}ns | SL={sl_s} | SC={sc_s} | Fmax={fmax:6.1f}MHz | "
        f"Time={res['total_runtime_seconds']:5.1f}s | RSS={res['peak_rss_mib']:6.1f}MiB | "
        f"SRAMs={sta_sram_cell_cnt} | W1216={w1216} W441={w441}",
        flush=True,
    )
    return res


def check_block(r: dict[str, Any], expected_srams: int, max_logic_kge: float | None = None) -> bool:
    ok = (
        r["timing_met_500mhz"]
        and r["warning_1216_count"] == 0
        and r["warning_441_count"] == 0
        and r["yosys_mul_cells"] == 0
        and r["yosys_div_cells"] == 0
        and r["yosys_mod_cells"] == 0
        and r["yosys_memwr_cells"] == 0
        and len(r["unexpected_blackboxes"]) == 0
        and r["sta_sram_cell_count"] == expected_srams
        and r["peak_rss_mib"] < 8192.0
    )
    if max_logic_kge is not None:
        ok = ok and (r["yosys"]["logic_kge"] <= max_logic_kge)
    return ok


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--only", default="", help="virtio,xbar,plic,cmgr")
    ap.add_argument("--timeout", type=int, default=720)
    args = ap.parse_args()

    m2c.ensure_sync_sram_lib()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    tc = s25.check_toolchain()
    only_set = {x.strip() for x in args.only.split(",") if x.strip()}

    print("=" * 145)
    print("Fursoy S3B-M3a Canonical 500 MHz Uncore OpenSTA (virtio_blk, mmio_xbar, plic, coherence_mgr)")
    print("=" * 145)

    blocks: list[tuple[str, dict[str, Any], int, float | None]] = []

    if not only_set or "virtio" in only_set:
        r = run_logic_block(
            name="fursoy_s3_virtio_blk",
            sv_paths=[ROOT / "rtl/platform/fursoy_s3_virtio_blk.sv"],
            chparam="",
            params_dict={"BASE_ADDR": "64'h1000_1000", "DRAM_BASE_ADDR": "64'h8000_0000", "DRAM_SIZE": "256 MiB"},
            description="Coherent VirtIO-blk MMIO v2 Controller (64-entry split virtqueue, arbitrary byte alignment)",
            abc_d_primary=800,
            abc_d_fallback=1000,
            timeout_s=min(args.timeout, 360),
            force=args.force,
        )
        blocks.append(("fursoy_s3_virtio_blk", r, 0, None))

    if not only_set or "xbar" in only_set:
        r = run_logic_block(
            name="fursoy_s2_mmio_xbar",
            sv_paths=[ROOT / "rtl/platform/fursoy_s2_mmio_xbar.sv"],
            chparam="chparam -set NUM_HARTS 4 fursoy_s2_mmio_xbar",
            params_dict={"NUM_HARTS": 4, "SLAVES": 4},
            description="4-Hart Registered MMIO Crossbar (CLINT, PLIC, UART16550, VirtIO-blk)",
            abc_d_primary=800,
            abc_d_fallback=1000,
            timeout_s=min(args.timeout, 240),
            force=args.force,
        )
        blocks.append(("fursoy_s2_mmio_xbar", r, 0, None))

    if not only_set or "plic" in only_set:
        r = run_logic_block(
            name="fursoy_s2_plic",
            sv_paths=[ROOT / "rtl/platform/fursoy_s2_plic.sv"],
            chparam="chparam -set NUM_HARTS 4 fursoy_s2_plic",
            params_dict={"NUM_HARTS": 4, "SOURCES": 32},
            description="4-Hart 8-Context PLIC (Source 1 UART, Source 2 VirtIO-blk)",
            abc_d_primary=800,
            abc_d_fallback=1000,
            timeout_s=min(args.timeout, 240),
            force=args.force,
        )
        blocks.append(("fursoy_s2_plic", r, 0, None))

    if not only_set or "cmgr" in only_set:
        r = run_cohmgr_block(timeout_s=args.timeout, force=args.force)
        blocks.append(("fursoy_s2_coherence_mgr", r, 19, 950.0))

    if only_set:
        print("Partial run completed (--only); skipping full JSON write.")
        return 0

    all_ok = True
    results_map: dict[str, Any] = {}
    print("\n" + "=" * 145)
    print(
        f"{'Module':24s} {'Cells':>8s} {'DFFs':>7s} {'Logic kGE':>10s} {'Tot kGE':>9s} {'Arr(ns)':>8s} "
        f"{'Blk WNS':>8s} {'SL WNS':>8s} {'SC WNS':>8s} {'Fmax':>8s} {'Time(s)':>8s} {'RSS(MiB)':>9s} {'SRAMs':>6s} {'W1216/441':>9s} {'Gate':>6s}"
    )
    print("-" * 145)
    for name, r, exp_srams, max_kge in blocks:
        ok = check_block(r, expected_srams=exp_srams, max_logic_kge=max_kge)
        r["gate_pass"] = ok
        results_map[name] = r
        all_ok = all_ok and ok
        y = r["yosys"]
        st = r["sta"]
        sl = r.get("sram_launch_path", {}).get("slack_ns") if r.get("sram_launch_path") else None
        sc = r.get("sram_capture_path", {}).get("slack_ns") if r.get("sram_capture_path") else None
        sl_s = f"{sl:+8.3f}" if sl is not None else f"{'N/A':>8s}"
        sc_s = f"{sc:+8.3f}" if sc is not None else f"{'N/A':>8s}"
        print(
            f"{name:24s} {y['cell_count']:8d} {y['dff_count']:7d} {y['logic_kge']:10.2f} {y['total_kge_incl_sram']:9.2f} "
            f"{st['max_delay_ns']:8.3f} {st['wns_ns']:+8.3f} {sl_s} {sc_s} {r['est_fmax_mhz']:8.1f} "
            f"{r['total_runtime_seconds']:8.1f} {r['peak_rss_mib']:9.1f} {r['sta_sram_cell_count']:6d} "
            f"{r['warning_1216_count']:4d}/{r['warning_441_count']:<4d} {'PASS' if ok else 'FAIL':>6s}"
        )
    print("=" * 145)

    cmgr = results_map["fursoy_s2_coherence_mgr"]
    report = {
        "milestone": "S3B-M3a",
        "status": "PASS" if all_ok else "FAIL",
        "generated_utc": utc_now_iso(),
        "rtl_sha256": compute_rtl_sha256(),
        "toolchain": tc,
        "constraints": {
            "stdcell_library": "NangateOpenCellLibrary_typical.lib",
            "sram_library": "tools/synth/lib/fursoy_s3_sram_sync.lib",
            "sram_lib_sha256": s25.sha256_file(m2c.SRAM_LIB_PATH),
            "sram_tcq_ns": 1.000,
            "sram_tsetup_ns": 0.200,
            "sram_thold_ns": 0.050,
            "target_period_ns": 2.000,
            "target_freq_mhz": 500.0,
            "clock_uncertainty_ns": 0.05,
            "io_delay_ns": 0.20,
            "false_paths": 0,
            "multicycle_paths": 0,
        },
        "summary": {
            "all_blocks_met_500mhz": all_ok,
            "blocks_passed": sum(1 for _, r, _, _ in blocks if r["gate_pass"]),
            "blocks_total": len(blocks),
            "coherence_mgr_inclusive_logic_kge": cmgr["yosys"]["logic_kge"],
            "coherence_mgr_gate_kge": 950.0,
            "coherence_mgr_meets_area_gate": cmgr["yosys"]["logic_kge"] <= 950.0,
            "virtio_blk_logic_kge": results_map["fursoy_s3_virtio_blk"]["yosys"]["logic_kge"],
            "mmio_xbar_logic_kge": results_map["fursoy_s2_mmio_xbar"]["yosys"]["logic_kge"],
            "plic_logic_kge": results_map["fursoy_s2_plic"]["yosys"]["logic_kge"],
            "max_peak_rss_mib": max(r["peak_rss_mib"] for _, r, _, _ in blocks),
            "total_warning_1216": sum(r["warning_1216_count"] for _, r, _, _ in blocks),
            "total_warning_441": sum(r["warning_441_count"] for _, r, _, _ in blocks),
            "unexpected_blackboxes_total": sum(len(r["unexpected_blackboxes"]) for _, r, _, _ in blocks),
        },
        "blocks": results_map,
    }
    OUT_JSON.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {OUT_JSON.relative_to(ROOT)} (status={report['status']})")
    return 0 if all_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
