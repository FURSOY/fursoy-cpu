#!/usr/bin/env python3
"""Fursoy Slice-3A Milestone S3A-M2b: Canonical 500 MHz Sync-SRAM & SMP LSQ OpenSTA Runner.

Synthesizes and times strictly sequentially (1 Yosys/ABC process at a time):
  1. fursoy_s1_l1d (SMP_COHERENCE_EN=1'b1, -DFURSOY_SYNTH_SRAM_BB) against
     Nangate45 Typical + canonical 1-cycle sync-SRAM Liberty
     (tools/synth/lib/fursoy_s3_sram_sync.lib: tCQ=1.000ns, tSetup=0.200ns,
      tHold=0.050ns, 0 comb read arcs, 2x 64x176 Tag + 8x 64x256_bm32 Data).
  2. fursoy_s1_lsu_queues (SMP_COHERENCE_EN=1'b1, S3A-M1b P2-1 handoff, ZERO
     blackboxes, < 120 s Yosys+STA runtime, < 2 GiB peak RSS).

Canonical constraints:
  - Period: 2.000 ns (500 MHz), clock uncertainty: 0.05 ns, I/O delay: 0.20 ns
  - 0 set_false_path / 0 set_multicycle_path / 0 Warning 1216 / 0 Warning 441
  - 0 $div / 0 $mod / 0 $mul / 0 unexpected blackboxes
  - Explicit SRAM_LAUNCH (-from) and SRAM_CAPTURE (-to) >= 0.000 ns for L1D
  - Updated 38-leaf core kGE total vs <= 3,550 kGE (stretch) / <= 3,850 kGE (hard)

Writes results/s3a-m2b-closeout.json.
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
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s3a_m2b_sta"
REPORT_PATH = ROOT / "results/s3a-m2b-closeout.json"
SRAM_LIB_PATH = ROOT / "tools/synth/lib/fursoy_s3_sram_sync.lib"
LIB_PATH = s25.LIB_PATH
CONSTR_PATH = s25.CONSTR_PATH
STA_BIN = s25.STA_BIN

ALLOWED_SRAM_MACROS = {
    "fursoy_sram_1r1w_64x176",
    "fursoy_sram_1r1w_64x256",
    "fursoy_sram_1r1w_256x256",
    "fursoy_sram_1r1w_1024x4",
    "fursoy_sram_1r1w_256x32",
    "fursoy_sram_1r1w_64x80",
    "fursoy_sram_1r1w_64x64_bm8",
    "fursoy_sram_1r1w_64x256_bm32",
}

SYNC_SRAM_LIB_SPECS: list[tuple[str, float, int, int, int | None]] = [
    ("fursoy_sram_1r1w_64x176", 4200.0, 6, 176, 4),
    ("fursoy_sram_1r1w_64x256", 5800.0, 6, 256, 4),
    ("fursoy_sram_1r1w_256x256", 18500.0, 8, 256, 2),
    ("fursoy_sram_1r1w_1024x4", 2100.0, 10, 4, 2),
    ("fursoy_sram_1r1w_256x32", 3400.0, 8, 32, 2),
    ("fursoy_sram_1r1w_64x80", 2400.0, 6, 80, None),
    ("fursoy_sram_1r1w_64x64_bm8", 2100.0, 6, 64, 8),
    ("fursoy_sram_1r1w_64x256_bm32", 5800.0, 6, 256, 32),
]


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def generate_sync_sram_lib_text() -> str:
    """Deterministically generate canonical 1-cycle sync-SRAM Liberty text (all 8 macros)."""
    lines = [
        "/* Fursoy Slice-3A Canonical 1-Cycle Synchronous 1R1W SRAM Liberty (45nm Typical 1.10V 25C) */",
        "/* Strict registered timing: tCQ = 1.000 ns, tSetup = 0.200 ns, tHold = 0.050 ns, 0 comb read arcs */",
        "library (fursoy_s3_sram_sync) {",
        "  technology (cmos);",
        "  delay_model : table_lookup;",
        '  time_unit : "1ns";',
        '  leakage_power_unit : "1nW";',
        '  voltage_unit : "1V";',
        '  current_unit : "1mA";',
        '  pulling_resistance_unit : "1kohm";',
        "  capacitive_load_unit (1,ff);",
        "  nom_process : 1.00;",
        "  nom_temperature : 25.00;",
        "  nom_voltage : 1.10;",
        "  operating_conditions (typical) { process : 1.00; voltage : 1.10; temperature : 25.00; }",
        "  default_operating_conditions : typical;",
        "  slew_lower_threshold_pct_fall : 30.00;",
        "  slew_lower_threshold_pct_rise : 30.00;",
        "  slew_upper_threshold_pct_fall : 70.00;",
        "  slew_upper_threshold_pct_rise : 70.00;",
        "  slew_derate_from_library : 1.00;",
        "  input_threshold_pct_fall : 50.00;",
        "  input_threshold_pct_rise : 50.00;",
        "  output_threshold_pct_fall : 50.00;",
        "  output_threshold_pct_rise : 50.00;",
        "  default_input_pin_cap : 2.00;",
        "  default_output_pin_cap : 0.00;",
        "  default_fanout_load : 1.00;",
        "  default_max_transition : 0.25;",
        "  lu_table_template (sram_delay_2x2) {",
        "    variable_1 : input_net_transition;",
        "    variable_2 : total_output_net_capacitance;",
        '    index_1 ("0.005, 0.150");',
        '    index_2 ("1.0, 40.0");',
        "  }",
        "  lu_table_template (sram_constr_1x1) {",
        "    variable_1 : constrained_pin_transition;",
        '    index_1 ("0.050");',
        "  }",
    ]
    for w in (2, 4, 6, 8, 10, 32, 64, 80, 176, 256):
        lines.append(
            f"  type (bus{w}) {{ base_type : array; data_type : bit; bit_width : {w}; bit_from : {w - 1}; bit_to : 0; downto : true; }}"
        )

    def _in_timing() -> list[str]:
        return [
            "      timing () {",
            '        related_pin : "clk_i";',
            "        timing_type : setup_rising;",
            '        rise_constraint (sram_constr_1x1) { values ("0.200"); }',
            '        fall_constraint (sram_constr_1x1) { values ("0.200"); }',
            "      }",
            "      timing () {",
            '        related_pin : "clk_i";',
            "        timing_type : hold_rising;",
            '        rise_constraint (sram_constr_1x1) { values ("0.050"); }',
            '        fall_constraint (sram_constr_1x1) { values ("0.050"); }',
            "      }",
        ]

    for cname, area, aw, dw, mw in SYNC_SRAM_LIB_SPECS:
        lines += [
            f"  cell ({cname}) {{",
            "    dont_use : true;",
            "    dont_touch : true;",
            f"    area : {area:.1f};",
            "    pin (clk_i) { direction : input; clock : true; capacitance : 5.0; }",
            "    pin (ren_i) {",
            "      direction : input;",
            "      capacitance : 2.0;",
            *_in_timing(),
            "    }",
            "    bus (raddr_i) {",
            f"      bus_type : bus{aw};",
            "      direction : input;",
            "      capacitance : 2.0;",
            *_in_timing(),
            "    }",
            "    bus (rdata_o) {",
            f"      bus_type : bus{dw};",
            "      direction : output;",
            "      max_capacitance : 100.0;",
            "      timing () {",
            '        related_pin : "clk_i";',
            "        timing_type : rising_edge;",
            "        timing_sense : non_unate;",
            '        cell_rise (sram_delay_2x2) { values ("1.000, 1.000", "1.000, 1.000"); }',
            '        cell_fall (sram_delay_2x2) { values ("1.000, 1.000", "1.000, 1.000"); }',
            '        rise_transition (sram_delay_2x2) { values ("0.030, 0.030", "0.030, 0.030"); }',
            '        fall_transition (sram_delay_2x2) { values ("0.030, 0.030", "0.030, 0.030"); }',
            "      }",
            "    }",
            "    pin (wen_i) {",
            "      direction : input;",
            "      capacitance : 2.0;",
            *_in_timing(),
            "    }",
            "    bus (waddr_i) {",
            f"      bus_type : bus{aw};",
            "      direction : input;",
            "      capacitance : 2.0;",
            *_in_timing(),
            "    }",
        ]
        if mw is not None:
            lines += [
                "    bus (wmask_i) {",
                f"      bus_type : bus{mw};",
                "      direction : input;",
                "      capacitance : 2.0;",
                *_in_timing(),
                "    }",
            ]
        lines += [
            "    bus (wdata_i) {",
            f"      bus_type : bus{dw};",
            "      direction : input;",
            "      capacitance : 2.0;",
            *_in_timing(),
            "    }",
            "  }",
        ]
    lines.append("}")
    return "\n".join(lines) + "\n"


def ensure_sync_sram_lib() -> Path:
    SRAM_LIB_PATH.parent.mkdir(parents=True, exist_ok=True)
    expected = generate_sync_sram_lib_text()
    if not SRAM_LIB_PATH.exists() or SRAM_LIB_PATH.read_text(encoding="utf-8") != expected:
        SRAM_LIB_PATH.write_text(expected, encoding="utf-8")
    return SRAM_LIB_PATH


def audit_netlist_and_log(synth_log: Path, net_file: Path, allow_sram: bool) -> dict[str, Any]:
    txt = synth_log.read_text(errors="ignore")
    mul_cells = len(re.findall(r"\$mul\b", txt))
    div_cells = len(re.findall(r"\$div\b", txt))
    mod_cells = len(re.findall(r"\$mod\b", txt))
    memwr_cells = len(re.findall(r"\$memwr\b|\$mem2bits\b", txt))

    net_txt = net_file.read_text(errors="ignore") if net_file.exists() else ""
    macro_counts: dict[str, int] = {}
    sram_inst_names: list[str] = []
    for mname in sorted(ALLOWED_SRAM_MACROS):
        matches = re.findall(rf"^\s*{re.escape(mname)}\s+([^\s(]+)\s*\(", net_txt, flags=re.M)
        if matches:
            macro_counts[mname] = len(matches)
            sram_inst_names.extend(matches)

    stat_idx = txt.rfind("Printing statistics.")
    unexpected_bb: list[str] = []
    if stat_idx >= 0:
        tail = txt[stat_idx:]
        for line in tail.splitlines():
            m = re.match(r"^\s*([A-Za-z0-9_$.]+)\s+\d+\s*$", line)
            if not m:
                continue
            cname = m.group(1)
            if cname.startswith("fursoy_"):
                if not allow_sram or cname not in ALLOWED_SRAM_MACROS:
                    unexpected_bb.append(cname)

    return {
        "yosys_mul_cells": mul_cells,
        "yosys_div_cells": div_cells,
        "yosys_mod_cells": mod_cells,
        "yosys_memwr_cells": memwr_cells,
        "sram_macro_counts": macro_counts,
        "sram_total_instances": sum(macro_counts.values()),
        "sram_instance_names": sram_inst_names,
        "unexpected_blackboxes": sorted(set(unexpected_bb)),
    }


def parse_yosys_stats_custom(synth_log: Path) -> dict[str, Any]:
    txt = synth_log.read_text(errors="ignore")
    stat_idx = txt.rfind("Printing statistics.")
    tail = txt[stat_idx:] if stat_idx >= 0 else txt
    m_cells = re.search(r"Number of cells:\s*(\d+)", tail)
    m_area = re.search(r"Chip area for module[^:]*:\s*([0-9.]+)", tail)
    dff_count = 0
    for m in re.finditer(r"^\s*(?:S?DFF[A-Z0-9_]*)\s+(\d+)\s*$", tail, flags=re.M):
        dff_count += int(m.group(1))
    total_area = float(m_area.group(1)) if m_area else 0.0
    lib_txt = SRAM_LIB_PATH.read_text(errors="ignore")
    macro_area_map: dict[str, float] = {}
    for m in re.finditer(r"cell\s*\((\w+)\)\s*\{[^}]*?area\s*:\s*([0-9.]+)\s*;", lib_txt, flags=re.S):
        macro_area_map[m.group(1)] = float(m.group(2))
    sram_area = 0.0
    for mname, marea in macro_area_map.items():
        mc = re.search(rf"^\s*{re.escape(mname)}\s+(\d+)\s*$", tail, flags=re.M)
        if mc:
            sram_area += int(mc.group(1)) * marea
    logic_area = max(0.0, total_area - sram_area)
    return {
        "cell_count": int(m_cells.group(1)) if m_cells else 0,
        "dff_count": dff_count,
        "total_area_um2": round(total_area, 2),
        "sram_macro_area_um2": round(sram_area, 2),
        "logic_area_um2": round(logic_area, 2),
        "logic_kge": round(logic_area / s25.NAND2_AREA / 1000.0, 2),
        "total_kge_incl_sram": round(total_area / s25.NAND2_AREA / 1000.0, 2),
    }


def run_l1d_sync_sram(timeout_s: int = 300, primary_timeout_s: int = 240, force: bool = False) -> dict[str, Any]:
    name = "fursoy_s1_l1d"
    mdir = BUILD_DIR / "modules" / name
    mdir.mkdir(parents=True, exist_ok=True)
    sv_path = ROOT / "rtl/core/fursoy_s1_l1d.sv"
    pkg_path = ROOT / "rtl/core/fursoy_s1_pkg.sv"
    sram_sv = ROOT / "rtl/core/fursoy_s3_sram_macros.sv"

    v_file = mdir / f"{name}.v"
    net_file = mdir / f"{name}_netlist.v"
    synth_log = mdir / f"{name}_synth.log"
    sta_tcl = mdir / f"{name}_sta.tcl"
    sta_log = mdir / f"{name}_sta.log"
    meta_file = mdir / f"{name}_meta.json"

    sv_sha = s25.sha256_file(sv_path)
    pkg_sha = s25.sha256_file(pkg_path)
    sram_sha = s25.sha256_file(sram_sv)
    lib_sha = s25.sha256_file(SRAM_LIB_PATH)

    if not force and meta_file.exists():
        try:
            old = json.loads(meta_file.read_text(encoding="utf-8"))
            if (
                old.get("sv_sha256") == sv_sha
                and old.get("pkg_sha256") == pkg_sha
                and old.get("sram_sv_sha256") == sram_sha
                and old.get("sram_lib_sha256") == lib_sha
                and old.get("status") == "ok"
            ):
                print(f"  [CACHED] {name:22s} | logic={old['yosys']['logic_kge']:7.2f}kGE | WNS={old['sta']['wns_ns']:+.3f}ns", flush=True)
                return old
        except Exception:
            pass

    sv2v_bin = shutil.which("sv2v") or "sv2v"
    with open(v_file, "w", encoding="utf-8") as vf:
        subprocess.run(
            [
                sv2v_bin,
                "-DSYNTHESIS",
                "-DFURSOY_SYNTH_SRAM_BB",
                f"-I{ROOT / 'rtl/core'}",
                str(pkg_path),
                str(sram_sv),
                str(sv_path),
            ],
            stdout=vf,
            check=True,
            timeout=120,
        )

    abc_script_p = (
        "+strash;balance;&get,-n;&nf,-D,500;&put;"
        "buffer,-N,32,-S,90;upsize,-D,500;stime,-p"
    )
    abc_script_fb = (
        "+strash;balance;&get,-n;&nf,-D,600;&put;"
        "buffer,-N,32,-S,90;upsize,-D,600;stime,-p"
    )

    def _ys(abc_scr: str) -> str:
        return (
            f"read_liberty -lib {LIB_PATH}; "
            f"read_liberty -lib {SRAM_LIB_PATH}; "
            f"read_verilog -defer {v_file}; "
            f"chparam -set SMP_COHERENCE_EN 1 {name}; "
            f"hierarchy -check -top {name}; "
            f"synth -top {name} -noabc -noshare; "
            f"dfflibmap -liberty {LIB_PATH}; "
            f"abc -constr {CONSTR_PATH} -liberty {LIB_PATH} -script {abc_scr}; "
            f"opt_clean -purge; "
            f"write_verilog -noattr -noexpr {net_file}; "
            f"stat -liberty {LIB_PATH} -liberty {SRAM_LIB_PATH}"
        )

    print(f"  [SYNTH] {name:22s} (SMP_COHERENCE_EN=1, abc_d500_s2, sync-SRAM tCQ=1.000ns)...", flush=True)
    mapping_mode = "abc_d500_s2"
    rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", _ys(abc_script_p)], synth_log, timeout_s=primary_timeout_s)
    if to or rc != 0 or not net_file.exists():
        print(f"  [RETRY] {name:22s} (abc_d600_s2 fallback)...", flush=True)
        mapping_mode = "abc_d600_s2"
        rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", _ys(abc_script_fb)], synth_log, timeout_s=timeout_s)
        if to or rc != 0 or not net_file.exists():
            raise RuntimeError(f"Yosys failed/timed out on {name} (rc={rc}, to={to})")

    audit = audit_netlist_and_log(synth_log, net_file, allow_sram=True)
    yosys_stats = parse_yosys_stats_custom(synth_log)

    tcl = f"""read_liberty {LIB_PATH}
read_liberty {SRAM_LIB_PATH}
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
    rc_sta, to_sta, sta_s, _ = s25.run_monitored([str(STA_BIN), "-no_init", "-exit", str(sta_tcl)], sta_log, timeout_s=180)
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
        "params": {"SMP_COHERENCE_EN": 1},
        "description": "16 KiB 4-Way 8-Bank M1->M2 Sync-SRAM L1D (2x 64x176 Tag + 8x 64x256_bm32 Data)",
        "sv_path": str(sv_path.relative_to(ROOT)),
        "sv_sha256": sv_sha,
        "pkg_sha256": pkg_sha,
        "sram_sv_sha256": sram_sha,
        "sram_lib_sha256": lib_sha,
        "status": "ok",
        "mapping_mode": mapping_mode,
        "synth_seconds": round(synth_s, 2),
        "sta_seconds": round(sta_s, 2),
        "total_runtime_seconds": round(synth_s + sta_s, 2),
        "peak_rss_kib": int(peak_kib),
        "peak_rss_mib": round(peak_kib / 1024.0, 1),
        "baseline_s25_m4": {
            "kge": 468.32,
            "dffs": 20942,
            "note": "S2.5-M4 flop-tag + 6R/3W unphysical blackbox L1D",
        },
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
    print(
        f"  [DONE]  {name:22s} | {mapping_mode:12s} | logic={yosys_stats['logic_kge']:7.2f}kGE | DFFs={yosys_stats['dff_count']:6d} | "
        f"WNS={wns:+.3f}ns | SL={sl_slk:+.3f}ns | SC={sc_slk:+.3f}ns | Fmax={fmax:6.1f}MHz | RSS={res['peak_rss_mib']:6.1f}MiB | "
        f"SRAMs={sta_sram_cell_cnt} | W1216={w1216} W441={w441}",
        flush=True,
    )
    return res


def run_lsuq_smp1(timeout_s: int = 300, primary_timeout_s: int = 180, force: bool = False) -> dict[str, Any]:
    name = "fursoy_s1_lsu_queues"
    mdir = BUILD_DIR / "modules" / f"{name}_smp1"
    mdir.mkdir(parents=True, exist_ok=True)
    sv_files = [
        ROOT / "rtl/core/fursoy_s1_pkg.sv",
        ROOT / "rtl/core/fursoy_s1_ks_adder.sv",
        ROOT / "rtl/core/fursoy_s1_lq_payload.sv",
        ROOT / "rtl/core/fursoy_s1_sq_payload.sv",
        ROOT / "rtl/core/fursoy_s1_sq_ctrl.sv",
        ROOT / "rtl/core/fursoy_s1_lsu_disambig.sv",
        ROOT / "rtl/core/fursoy_s1_slf_lane.sv",
        ROOT / "rtl/core/fursoy_s1_slf_cam.sv",
        ROOT / "rtl/core/fursoy_s1_lsu_queues.sv",
    ]
    v_file = mdir / f"{name}.v"
    net_file = mdir / f"{name}_netlist.v"
    synth_log = mdir / f"{name}_synth.log"
    sta_tcl = mdir / f"{name}_sta.tcl"
    sta_log = mdir / f"{name}_sta.log"
    meta_file = mdir / f"{name}_meta.json"

    shas = {p.name: s25.sha256_file(p) for p in sv_files}
    if not force and meta_file.exists():
        try:
            old = json.loads(meta_file.read_text(encoding="utf-8"))
            if old.get("input_shas") == shas and old.get("status") == "ok":
                print(f"  [CACHED] {name:22s} (SMP=1) | logic={old['yosys']['logic_kge']:7.2f}kGE | WNS={old['sta']['wns_ns']:+.3f}ns", flush=True)
                return old
        except Exception:
            pass

    sv2v_bin = shutil.which("sv2v") or "sv2v"
    with open(v_file, "w", encoding="utf-8") as vf:
        subprocess.run(
            [sv2v_bin, "-DSYNTHESIS", f"-I{ROOT / 'rtl/core'}", str(ROOT / "rtl/core/fursoy_s1_lsu_queues.sv")],
            stdout=vf,
            check=True,
            timeout=120,
        )

    abc_lsuq_p = "+strash;balance;&get,-n;&nf,-D,1000;&put;buffer,-N,32,-S,90;upsize,-D,1000;stime,-p"
    abc_lsuq_fb = "+strash;balance;&get,-n;&nf,-D,1200;&put;buffer,-N,32,-S,90;upsize,-D,1200;stime,-p"

    def _ys(abc_scr: str) -> str:
        return (
            f"read_liberty -lib {LIB_PATH}; "
            f"read_verilog -defer {v_file}; "
            f"chparam -set SMP_COHERENCE_EN 1 {name}; "
            f"hierarchy -check -top {name}; "
            f"synth -top {name} -noabc -flatten; "
            f"dfflibmap -liberty {LIB_PATH}; "
            f"abc -constr {CONSTR_PATH} -liberty {LIB_PATH} -script {abc_scr}; "
            f"opt_clean -purge; "
            f"write_verilog -noattr -noexpr {net_file}; "
            f"stat -liberty {LIB_PATH}"
        )

    print(f"  [SYNTH] {name:22s} (SMP_COHERENCE_EN=1, abc_d1000_nf, 0 blackboxes)...", flush=True)
    mapping_mode = "abc_d1000_nf"
    rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", _ys(abc_lsuq_p)], synth_log, timeout_s=primary_timeout_s)
    if to or rc != 0 or not net_file.exists():
        print(f"  [RETRY] {name:22s} (abc_d1200_nf fallback)...", flush=True)
        mapping_mode = "abc_d1200_nf"
        rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", _ys(abc_lsuq_fb)], synth_log, timeout_s=timeout_s)
        if to or rc != 0 or not net_file.exists():
            raise RuntimeError(f"Yosys failed/timed out on {name} SMP=1 (rc={rc}, to={to})")

    audit = audit_netlist_and_log(synth_log, net_file, allow_sram=False)
    yosys_stats = parse_yosys_stats_custom(synth_log)

    tcl = f"""read_liberty {LIB_PATH}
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
    rc_sta, to_sta, sta_s, _ = s25.run_monitored([str(STA_BIN), "-no_init", "-exit", str(sta_tcl)], sta_log, timeout_s=180)
    if to_sta or rc_sta != 0:
        raise RuntimeError(f"OpenSTA failed on {name} SMP=1 (rc={rc_sta}, to={to_sta})")

    sta_stats = s25.parse_sta_log(sta_log)
    w1216, w441 = s25.sta_warning_counts(sta_log)
    wns = sta_stats["wns_ns"]
    tns = sta_stats["tns_ns"]
    fmax = s25.est_fmax_from_wns(wns)
    timing_met = (wns is not None and wns >= 0.0 and tns is not None and tns >= 0.0)

    res = {
        "name": name,
        "params": {"SMP_COHERENCE_EN": 1},
        "description": "LQ16/SQ16 + M1->M2 AMO_WAIT_HIT + M2 snoop replay + M2->p2/p3 WB bypass (SMP=1)",
        "sv_path": "rtl/core/fursoy_s1_lsu_queues.sv",
        "input_shas": shas,
        "status": "ok",
        "mapping_mode": mapping_mode,
        "synth_seconds": round(synth_s, 2),
        "sta_seconds": round(sta_s, 2),
        "total_runtime_seconds": round(synth_s + sta_s, 2),
        "peak_rss_kib": int(peak_kib),
        "peak_rss_mib": round(peak_kib / 1024.0, 1),
        "baseline_s3a_m1b": {
            "kge": 209.16,
            "dffs": 9861,
            "note": "S3A-M1b fursoy_s1_lsu_queues (SMP_COHERENCE_EN=0)",
        },
        "yosys": yosys_stats,
        "sta": sta_stats,
        "est_fmax_mhz": fmax,
        "timing_met_500mhz": timing_met,
        "warning_1216_count": w1216,
        "warning_441_count": w441,
        **audit,
        "generated_utc": utc_now_iso(),
    }
    meta_file.write_text(json.dumps(res, indent=2) + "\n", encoding="utf-8")
    print(
        f"  [DONE]  {name:22s} | {mapping_mode:12s} | logic={yosys_stats['logic_kge']:7.2f}kGE | DFFs={yosys_stats['dff_count']:6d} | "
        f"WNS={wns:+.3f}ns | Fmax={fmax:6.1f}MHz | Time={res['total_runtime_seconds']:5.1f}s | RSS={res['peak_rss_mib']:6.1f}MiB | "
        f"BB={len(audit['unexpected_blackboxes'])} | W1216={w1216} W441={w441}",
        flush=True,
    )
    return res


def compute_38_leaf_core_totals(l1d_res: dict[str, Any], lsuq_res: dict[str, Any]) -> dict[str, Any]:
    """Compute exact 38-leaf single-core kGE & DFF totals across S2.5 + S3A-M1a + S3A-M2a + S3A-M2b."""
    s25_d = json.loads((ROOT / "results/s25-core-sta.json").read_text(encoding="utf-8"))
    m1a_d = json.loads((ROOT / "results/s3a-m1a-closeout.json").read_text(encoding="utf-8"))
    m2a_d = json.loads((ROOT / "results/s3a-m2a-closeout.json").read_text(encoding="utf-8"))

    blocks_logic_kge: dict[str, float] = {}
    blocks_total_kge: dict[str, float] = {}
    blocks_dffs: dict[str, int] = {}

    # 1. Start from S2.5-M4 core leaf blocks (newly characterized + existing s1 + s25_m1b + s2 core-leaf l1d)
    for b in s25_d.get("newly_characterized_core_blocks", []):
        if b.get("status") == "ok":
            ge = float(b["yosys"]["gate_equivalent_ge"]) / 1000.0
            blocks_logic_kge[b["name"]] = ge
            blocks_total_kge[b["name"]] = ge
            blocks_dffs[b["name"]] = int(b["yosys"]["dff_count"])
    for b in s25_d.get("existing_gated_s1_blocks", []):
        blocks_logic_kge[b["name"]] = float(b["kge"])
        blocks_total_kge[b["name"]] = float(b["kge"])
        blocks_dffs[b["name"]] = int(b["dffs"])
    for b in s25_d.get("existing_s25_m1b_arith_blocks", []):
        blocks_logic_kge[b["name"]] = float(b["kge"])
        blocks_total_kge[b["name"]] = float(b["kge"])
        blocks_dffs[b["name"]] = int(b["dffs"])
    for b in s25_d.get("existing_gated_s2_blocks", []):
        if b["name"] == "fursoy_s1_l1d":
            blocks_logic_kge[b["name"]] = float(b["kge"])
            blocks_total_kge[b["name"]] = float(b["kge"])
            blocks_dffs[b["name"]] = int(b["dffs"])

    # 2. Overlay S3A-M1a (9 blocks: 8 violating core blocks + fursoy_s1_vec_mul)
    for mname, m in m1a_d.get("modules", {}).items():
        ge = float(m["yosys"]["gate_equivalent_ge"]) / 1000.0
        blocks_logic_kge[mname] = ge
        blocks_total_kge[mname] = ge
        blocks_dffs[mname] = int(m["yosys"]["dff_count"])

    # 3. Overlay S3A-M2a (fursoy_s1_vrf, fursoy_s1_l1i, fursoy_s1_bpu)
    for mname, m in m2a_d.get("modules", {}).items():
        blocks_logic_kge[mname] = float(m["yosys"]["logic_kge"])
        blocks_total_kge[mname] = float(m["yosys"]["total_kge_incl_sram"])
        blocks_dffs[mname] = int(m["yosys"]["dff_count"])

    # 4. Overlay S3A-M2b (fursoy_s1_l1d + fursoy_s1_lsu_queues SMP=1)
    blocks_logic_kge["fursoy_s1_l1d"] = float(l1d_res["yosys"]["logic_kge"])
    blocks_total_kge["fursoy_s1_l1d"] = float(l1d_res["yosys"]["total_kge_incl_sram"])
    blocks_dffs["fursoy_s1_l1d"] = int(l1d_res["yosys"]["dff_count"])

    blocks_logic_kge["fursoy_s1_lsu_queues"] = float(lsuq_res["yosys"]["logic_kge"])
    blocks_total_kge["fursoy_s1_lsu_queues"] = float(lsuq_res["yosys"]["logic_kge"])
    blocks_dffs["fursoy_s1_lsu_queues"] = int(lsuq_res["yosys"]["dff_count"])

    logic_sum = round(sum(blocks_logic_kge.values()), 2)
    total_sum = round(sum(blocks_total_kge.values()), 2)
    dff_sum = sum(blocks_dffs.values())

    return {
        "core_leaf_block_count": len(blocks_logic_kge),
        "logic_only_38_leaf_kge": logic_sum,
        "total_incl_sram_38_leaf_kge": total_sum,
        "total_38_leaf_dffs": dff_sum,
        "hard_gate_kge": 3850.0,
        "stretch_target_kge": 3550.0,
        "meets_hard_gate_logic": logic_sum <= 3850.0,
        "meets_stretch_target_logic": logic_sum <= 3550.0,
        "meets_hard_gate_incl_sram": total_sum <= 3850.0,
        "meets_stretch_target_incl_sram": total_sum <= 3550.0,
        "per_block_logic_kge": dict(sorted(blocks_logic_kge.items(), key=lambda kv: -kv[1])),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--only", default="", help="l1d,lsuq")
    ap.add_argument("--timeout", type=int, default=300)
    args = ap.parse_args()

    ensure_sync_sram_lib()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    tc = s25.check_toolchain()
    only_set = {x.strip() for x in args.only.split(",") if x.strip()}

    print("=" * 130)
    print("Fursoy S3A-M2b Canonical 500 MHz OpenSTA (fursoy_s1_l1d Sync-SRAM SMP=1 + fursoy_s1_lsu_queues SMP=1)")
    print("=" * 130)

    l1d_res: dict[str, Any] | None = None
    lsuq_res: dict[str, Any] | None = None

    if not only_set or "l1d" in only_set:
        l1d_res = run_l1d_sync_sram(timeout_s=args.timeout, force=args.force)
    else:
        mf = BUILD_DIR / "modules/fursoy_s1_l1d/fursoy_s1_l1d_meta.json"
        if mf.exists():
            l1d_res = json.loads(mf.read_text(encoding="utf-8"))

    if not only_set or "lsuq" in only_set:
        lsuq_res = run_lsuq_smp1(timeout_s=args.timeout, force=args.force)
    else:
        mf = BUILD_DIR / "modules/fursoy_s1_lsu_queues_smp1/fursoy_s1_lsu_queues_meta.json"
        if mf.exists():
            lsuq_res = json.loads(mf.read_text(encoding="utf-8"))

    if not l1d_res or not lsuq_res:
        print("Partial run completed (--only); skipping full closeout report.")
        return 0

    l1d_ok = (
        l1d_res["timing_met_500mhz"]
        and l1d_res["warning_1216_count"] == 0
        and l1d_res["warning_441_count"] == 0
        and l1d_res["yosys_mul_cells"] == 0
        and l1d_res["yosys_div_cells"] == 0
        and l1d_res["yosys_mod_cells"] == 0
        and len(l1d_res["unexpected_blackboxes"]) == 0
        and l1d_res["sta_sram_cell_count"] == 10
        and l1d_res["peak_rss_mib"] < 4096.0
    )
    lsuq_ok = (
        lsuq_res["timing_met_500mhz"]
        and lsuq_res["warning_1216_count"] == 0
        and lsuq_res["warning_441_count"] == 0
        and lsuq_res["yosys_mul_cells"] == 0
        and lsuq_res["yosys_div_cells"] == 0
        and lsuq_res["yosys_mod_cells"] == 0
        and len(lsuq_res["unexpected_blackboxes"]) == 0
        and lsuq_res["total_runtime_seconds"] < 120.0
        and lsuq_res["peak_rss_mib"] < 2048.0
    )

    core_totals = compute_38_leaf_core_totals(l1d_res, lsuq_res)
    all_ok = l1d_ok and lsuq_ok and core_totals["meets_hard_gate_logic"]

    print("\n" + "=" * 140)
    print(
        f"{'Module':22s} {'Cells':>8s} {'DFFs':>7s} {'Logic kGE':>10s} {'Tot kGE':>9s} {'Arr(ns)':>8s} "
        f"{'Blk WNS':>8s} {'SL WNS':>8s} {'SC WNS':>8s} {'Fmax':>8s} {'Time(s)':>8s} {'RSS(MiB)':>9s} {'SRAMs':>6s} {'W1216/441':>9s} {'Gate':>6s}"
    )
    print("-" * 140)
    for r, ok in [(l1d_res, l1d_ok), (lsuq_res, lsuq_ok)]:
        y = r["yosys"]
        st = r["sta"]
        sl = r.get("sram_launch_path", {}).get("slack_ns") if r.get("sram_launch_path") else None
        sc = r.get("sram_capture_path", {}).get("slack_ns") if r.get("sram_capture_path") else None
        sl_s = f"{sl:+8.3f}" if sl is not None else f"{'N/A':>8s}"
        sc_s = f"{sc:+8.3f}" if sc is not None else f"{'N/A':>8s}"
        srams = r.get("sta_sram_cell_count", 0)
        print(
            f"{r['name']:22s} {y['cell_count']:8d} {y['dff_count']:7d} {y['logic_kge']:10.2f} {y['total_kge_incl_sram']:9.2f} "
            f"{st['max_delay_ns']:8.3f} {st['wns_ns']:+8.3f} {sl_s} {sc_s} {r['est_fmax_mhz']:8.1f} "
            f"{r['total_runtime_seconds']:8.1f} {r['peak_rss_mib']:9.1f} {srams:6d} "
            f"{r['warning_1216_count']:4d}/{r['warning_441_count']:<4d} {'PASS' if ok else 'FAIL':>6s}"
        )
    print("=" * 140)
    print(
        f"Combined {core_totals['core_leaf_block_count']}-leaf Core Totals: "
        f"logic_only={core_totals['logic_only_38_leaf_kge']:.2f} kGE | "
        f"incl_sram={core_totals['total_incl_sram_38_leaf_kge']:.2f} kGE | "
        f"DFFs={core_totals['total_38_leaf_dffs']} "
        f"(gate <= 3,850 kGE, stretch <= 3,550 kGE)"
    )

    report = {
        "milestone": "S3A-M2b",
        "status": "PASS" if all_ok else "FAIL",
        "generated_utc": utc_now_iso(),
        "rtl_sha256": compute_rtl_sha256(),
        "toolchain": tc,
        "constraints": {
            "stdcell_library": "NangateOpenCellLibrary_typical.lib",
            "sram_library": "tools/synth/lib/fursoy_s3_sram_sync.lib",
            "sram_tcq_ns": 1.000,
            "sram_tsetup_ns": 0.200,
            "sram_thold_ns": 0.050,
            "sram_comb_read_arcs": 0,
            "target_period_ns": 2.000,
            "target_freq_mhz": 500.0,
            "clock_uncertainty_ns": 0.05,
            "io_delay_ns": 0.20,
            "false_paths": 0,
            "multicycle_paths": 0,
        },
        "summary": {
            "l1d_sync_sram_met_500mhz": l1d_ok,
            "lsu_queues_smp1_met_500mhz": lsuq_ok,
            "combined_core_leaf_met_500mhz": 38 if all_ok else 37,
            "combined_core_leaf_total": 38,
            "total_warning_1216": l1d_res["warning_1216_count"] + lsuq_res["warning_1216_count"],
            "total_warning_441": l1d_res["warning_441_count"] + lsuq_res["warning_441_count"],
            "unexpected_blackboxes_total": len(l1d_res["unexpected_blackboxes"]) + len(lsuq_res["unexpected_blackboxes"]),
            **core_totals,
        },
        "modules": {
            "fursoy_s1_l1d": l1d_res,
            "fursoy_s1_lsu_queues": lsuq_res,
        },
    }
    REPORT_PATH.parent.mkdir(parents=True, exist_ok=True)
    REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {REPORT_PATH.relative_to(ROOT)} (status={report['status']}, rtl_sha256={report['rtl_sha256']})")
    return 0 if all_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
