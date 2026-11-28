#!/usr/bin/env python3
"""Fursoy Slice-3A Milestone S3A-M2c: Canonical 500 MHz Sync-SRAM L2 & Coherence Manager OpenSTA Runner.

Synthesizes and times strictly sequentially (1 Yosys/ABC process at a time):
  1. fursoy_s2_l2 (NUM_HARTS=4, L2_SETS=512, -DFURSOY_SYNTH_SRAM_BB) against
     Nangate45 Typical + canonical 1-cycle sync-SRAM Liberty
     (tools/synth/lib/fursoy_s3_sram_sync.lib: tCQ=1.000ns, tSetup=0.200ns,
      tHold=0.050ns, 0 comb read arcs, 16x 512x256 Data + 2x 512x164 Tag + 1x 512x80_bm8 Meta = 19 SRAMs).
  2. fursoy_s2_coherence_mgr (NUM_HARTS=4, L2_SETS=512, inclusive of u_l2, -DFURSOY_SYNTH_SRAM_BB).

Canonical constraints:
  - Period: 2.000 ns (500 MHz), clock uncertainty: 0.05 ns, I/O delay: 0.20 ns
  - 0 set_false_path / 0 set_multicycle_path / 0 Warning 1216 / 0 Warning 441
  - 0 $div / 0 $mod / 0 $mul / 0 unexpected blackboxes
  - Explicit SRAM_LAUNCH (-from) and SRAM_CAPTURE (-to) >= 0.000 ns for both blocks
  - Peak Yosys RSS < 8 GiB (< 8,192 MiB)
  - fursoy_s2_coherence_mgr inclusive logic area <= 950 kGE (down from 3,831.60 kGE)

Writes results/s3a-m2c-closeout.json.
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
from run_s2_synth import normalize_comb_sensitivity  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s3a_m2c_sta"
REPORT_PATH = ROOT / "results/s3a-m2c-closeout.json"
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
    "fursoy_sram_1r1w_512x256",
    "fursoy_sram_1r1w_512x164",
    "fursoy_sram_1r1w_512x80_bm8",
}

# (cell_name, area_um2, addr_width, data_width, wmask_width_or_None)
SYNC_SRAM_LIB_SPECS: list[tuple[str, float, int, int, int | None]] = [
    ("fursoy_sram_1r1w_64x176", 4200.0, 6, 176, 4),
    ("fursoy_sram_1r1w_64x256", 5800.0, 6, 256, 4),
    ("fursoy_sram_1r1w_256x256", 18500.0, 8, 256, 2),
    ("fursoy_sram_1r1w_1024x4", 2100.0, 10, 4, 2),
    ("fursoy_sram_1r1w_256x32", 3400.0, 8, 32, 2),
    ("fursoy_sram_1r1w_64x80", 2400.0, 6, 80, None),
    ("fursoy_sram_1r1w_64x64_bm8", 2100.0, 6, 64, 8),
    ("fursoy_sram_1r1w_64x256_bm32", 5800.0, 6, 256, 32),
    ("fursoy_sram_1r1w_512x256", 34000.0, 9, 256, None),
    ("fursoy_sram_1r1w_512x164", 22500.0, 9, 164, 4),
    ("fursoy_sram_1r1w_512x80_bm8", 12000.0, 9, 80, 8),
]


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def generate_sync_sram_lib_text() -> str:
    """Deterministically generate canonical 1-cycle sync-SRAM Liberty text (all 11 macros)."""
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
    for w in (2, 4, 6, 8, 9, 10, 32, 64, 80, 164, 176, 256):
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


def audit_netlist_and_log(synth_log: Path, net_file: Path, top_name: str, allow_sram: bool = True) -> dict[str, Any]:
    txt = synth_log.read_text(errors="ignore")
    mul_cells = len(re.findall(r"\$mul\b", txt))
    div_cells = len(re.findall(r"\$div\b", txt))
    mod_cells = len(re.findall(r"\$mod\b", txt))

    net_txt = net_file.read_text(errors="ignore") if net_file.exists() else ""
    macro_counts: dict[str, int] = {}
    sram_inst_names: list[str] = []
    if allow_sram:
        for mname in sorted(ALLOWED_SRAM_MACROS):
            matches = re.findall(rf"^\s*{re.escape(mname)}\s+([^\s(]+)\s*\(", net_txt, flags=re.M)
            if matches:
                macro_counts[mname] = len(matches)
                sram_inst_names.extend(matches)

    stat_idx = txt.rfind("Printing statistics.")
    stat_tail = txt[stat_idx:] if stat_idx >= 0 else ""
    if "=== design hierarchy ===" in stat_tail:
        stat_tail = stat_tail.split("=== design hierarchy ===")[-1]
    # Scope $memwr/$mem2bits check strictly to post-synthesis statistics & gate netlist
    memwr_cells = len(re.findall(r"\$memwr\b|\$mem2bits\b", stat_tail)) + len(
        re.findall(r"\$memwr\b|\$mem2bits\b", net_txt)
    )

    unexpected_bb: list[str] = []
    if stat_idx >= 0:
        for line in stat_tail.splitlines():
            m = re.match(r"^\s*([A-Za-z0-9_$.]+)\s+\d+\s*$", line)
            if not m:
                continue
            cname = m.group(1)
            if cname.startswith("fursoy_") and cname != top_name:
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
    if "=== design hierarchy ===" in tail:
        tail = tail.split("=== design hierarchy ===")[-1]
    m_cells = re.search(r"Number of cells:\s*(\d+)", tail)
    m_area = re.search(r"Chip area for (?:top )?module[^:]*:\s*([0-9.]+)", tail)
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


def run_sync_sram_block(
    name: str,
    sv_paths: list[Path],
    description: str,
    baseline_kge: float,
    baseline_dffs: int,
    abc_d_primary: int = 500,
    abc_d_fallback: int = 600,
    flatten: bool = False,
    timeout_s: int = 720,
    primary_timeout_s: int = 600,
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
    input_shas["fursoy_s3_sram_sync.lib"] = s25.sha256_file(SRAM_LIB_PATH)

    if not force and meta_file.exists():
        try:
            old = json.loads(meta_file.read_text(encoding="utf-8"))
            if old.get("input_shas") == input_shas and old.get("status") == "ok":
                if synth_log.exists() and net_file.exists():
                    old.update(audit_netlist_and_log(synth_log, net_file, name, allow_sram=True))
                    meta_file.write_text(json.dumps(old, indent=2) + "\n", encoding="utf-8")
                print(
                    f"  [CACHED] {name:24s} | logic={old['yosys']['logic_kge']:7.2f}kGE | "
                    f"WNS={old['sta']['wns_ns']:+.3f}ns | memwr={old.get('yosys_memwr_cells')}",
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

    abc_script_p = (
        f"+strash;balance;&get,-n;&nf,-D,{abc_d_primary};&put;"
        f"buffer,-N,32,-S,90;upsize,-D,{abc_d_primary};stime,-p"
    )
    abc_script_fb = (
        f"+strash;balance;&get,-n;&nf,-D,{abc_d_fallback};&put;"
        f"buffer,-N,32,-S,90;upsize,-D,{abc_d_fallback};stime,-p"
    )
    synth_flags = "-noabc -flatten" if flatten else "-noabc -noshare"

    def _ys(abc_scr: str) -> str:
        return (
            f"read_liberty -lib {LIB_PATH}; "
            f"read_liberty -lib {SRAM_LIB_PATH}; "
            f"read_verilog -defer {v_file}; "
            f"chparam -set NUM_HARTS 4 -set L2_SETS 512 {name}; "
            f"hierarchy -check -top {name}; "
            f"synth -top {name} {synth_flags}; "
            f"dfflibmap -liberty {LIB_PATH}; "
            f"abc -constr {CONSTR_PATH} -liberty {LIB_PATH} -script {abc_scr}; "
            f"opt_clean -purge; "
            f"write_verilog -noattr -noexpr {net_file}; "
            f"stat -liberty {LIB_PATH} -liberty {SRAM_LIB_PATH}"
        )

    print(
        f"  [SYNTH] {name:24s} (NUM_HARTS=4, L2_SETS=512, abc_d{abc_d_primary}, sync-SRAM tCQ=1.000ns)...",
        flush=True,
    )
    mapping_mode = f"abc_d{abc_d_primary}"
    rc, to, synth_s, peak_kib = s25.run_monitored(
        ["yosys", "-p", _ys(abc_script_p)], synth_log, timeout_s=primary_timeout_s
    )
    if to or rc != 0 or not net_file.exists():
        print(f"  [RETRY] {name:24s} (abc_d{abc_d_fallback} fallback)...", flush=True)
        mapping_mode = f"abc_d{abc_d_fallback}"
        rc, to, synth_s, peak_kib = s25.run_monitored(
            ["yosys", "-p", _ys(abc_script_fb)], synth_log, timeout_s=timeout_s
        )
        if to or rc != 0 or not net_file.exists():
            raise RuntimeError(f"Yosys failed/timed out on {name} (rc={rc}, to={to})")

    audit = audit_netlist_and_log(synth_log, net_file, name)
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
    rc_sta, to_sta, sta_s, _ = s25.run_monitored(
        [str(STA_BIN), "-no_init", "-exit", str(sta_tcl)], sta_log, timeout_s=180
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
        "description": description,
        "input_shas": input_shas,
        "status": "ok",
        "mapping_mode": mapping_mode,
        "synth_seconds": round(synth_s, 2),
        "sta_seconds": round(sta_s, 2),
        "total_runtime_seconds": round(synth_s + sta_s, 2),
        "peak_rss_kib": int(peak_kib),
        "peak_rss_mib": round(peak_kib / 1024.0, 1),
        "baseline_s25_m4": {
            "logic_kge": baseline_kge,
            "dffs": baseline_dffs,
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
    sl_s = f"{sl_slk:+.3f}ns" if sl_slk is not None else "N/A"
    sc_s = f"{sc_slk:+.3f}ns" if sc_slk is not None else "N/A"
    print(
        f"  [DONE]  {name:24s} | {mapping_mode:10s} | logic={yosys_stats['logic_kge']:7.2f}kGE | "
        f"tot={yosys_stats['total_kge_incl_sram']:7.2f}kGE | DFFs={yosys_stats['dff_count']:6d} | "
        f"WNS={wns:+.3f}ns | SL={sl_s} | SC={sc_s} | Fmax={fmax:6.1f}MHz | "
        f"Time={res['total_runtime_seconds']:5.1f}s | RSS={res['peak_rss_mib']:6.1f}MiB | "
        f"SRAMs={sta_sram_cell_cnt} | W1216={w1216} W441={w441}",
        flush=True,
    )
    return res


def run_uart_block(timeout_s: int = 180, force: bool = False) -> dict[str, Any]:
    """Synthesize and time fursoy_s0_uart under canonical Nangate45 500 MHz constraints."""
    name = "fursoy_s0_uart"
    sv_path = ROOT / "rtl/platform/fursoy_s0_uart.sv"
    mdir = BUILD_DIR / "modules" / name
    mdir.mkdir(parents=True, exist_ok=True)
    v_file = mdir / f"{name}.v"
    net_file = mdir / f"{name}_netlist.v"
    synth_log = mdir / f"{name}_synth.log"
    sta_tcl = mdir / f"{name}_sta.tcl"
    sta_log = mdir / f"{name}_sta.log"
    meta_file = mdir / f"{name}_meta.json"

    input_shas = {sv_path.name: s25.sha256_file(sv_path)}
    if not force and meta_file.exists():
        try:
            old = json.loads(meta_file.read_text(encoding="utf-8"))
            if old.get("input_shas") == input_shas and old.get("status") == "ok":
                if synth_log.exists() and net_file.exists():
                    old.update(audit_netlist_and_log(synth_log, net_file, name, allow_sram=False))
                    meta_file.write_text(json.dumps(old, indent=2) + "\n", encoding="utf-8")
                print(
                    f"  [CACHED] {name:24s} | logic={old['yosys']['logic_kge']:7.2f}kGE | "
                    f"WNS={old['sta']['wns_ns']:+.3f}ns | memwr={old.get('yosys_memwr_cells')}",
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
            str(sv_path),
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=True,
        timeout=120,
    )
    v_file.write_text(normalize_comb_sensitivity(sv_res.stdout), encoding="utf-8")

    abc_script = (
        "+strash;balance;&get,-n;&nf,-D,1000;&put;"
        "buffer,-N,32,-S,90;upsize,-D,1000;stime,-p"
    )
    ys_cmd = (
        f"read_liberty -lib {LIB_PATH}; "
        f"read_verilog -defer {v_file}; "
        f"hierarchy -check -top {name}; "
        f"synth -top {name} -noabc -noshare; "
        f"dfflibmap -liberty {LIB_PATH}; "
        f"abc -constr {CONSTR_PATH} -liberty {LIB_PATH} -script {abc_script}; "
        f"opt_clean -purge; "
        f"write_verilog -noattr -noexpr {net_file}; "
        f"stat -liberty {LIB_PATH}"
    )

    print(f"  [SYNTH] {name:24s} (default BASE_ADDR, abc_d1000, 0 blackboxes)...", flush=True)
    rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", ys_cmd], synth_log, timeout_s=timeout_s)
    if to or rc != 0 or not net_file.exists():
        raise RuntimeError(f"Yosys failed/timed out on {name} (rc={rc}, to={to})")

    audit = audit_netlist_and_log(synth_log, net_file, name, allow_sram=False)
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
    rc_sta, to_sta, sta_s, _ = s25.run_monitored(
        [str(STA_BIN), "-no_init", "-exit", str(sta_tcl)], sta_log, timeout_s=120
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
        "params": {"BASE_ADDR": "64'h0000_0000_1000_0000"},
        "description": "Lite-16550A MMIO UART (4 KiB aperture, DLAB latches, THRE IRQ)",
        "sv_path": str(sv_path.relative_to(ROOT)),
        "input_shas": input_shas,
        "status": "ok",
        "mapping_mode": "abc_d1000",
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
        f"  [DONE]  {name:24s} | abc_d1000  | logic={yosys_stats['logic_kge']:7.2f}kGE | "
        f"tot={yosys_stats['total_kge_incl_sram']:7.2f}kGE | DFFs={yosys_stats['dff_count']:6d} | "
        f"WNS={wns:+.3f}ns | SL=    N/A | SC=    N/A | Fmax={fmax:6.1f}MHz | "
        f"Time={res['total_runtime_seconds']:5.1f}s | RSS={res['peak_rss_mib']:6.1f}MiB | "
        f"SRAMs=0 | W1216={w1216} W441={w441}",
        flush=True,
    )
    return res


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--only", default="", help="l2,cmgr,uart")
    ap.add_argument("--timeout", type=int, default=720)
    ap.add_argument("--litmus-json", type=Path, default=None, help="Optional 10k litmus JSON to embed")
    ap.add_argument("--stream-json", type=Path, default=None, help="Optional STREAM sanity JSON to embed")
    args = ap.parse_args()

    ensure_sync_sram_lib()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    tc = s25.check_toolchain()
    only_set = {x.strip() for x in args.only.split(",") if x.strip()}

    print("=" * 140)
    print("Fursoy S3A-M2c Canonical 500 MHz OpenSTA (fursoy_s2_l2 + fursoy_s2_coherence_mgr Sync-SRAM + fursoy_s0_uart)")
    print("=" * 140)

    l2_res: dict[str, Any] | None = None
    cmgr_res: dict[str, Any] | None = None
    uart_res: dict[str, Any] | None = None

    if not only_set or "l2" in only_set:
        l2_res = run_sync_sram_block(
            name="fursoy_s2_l2",
            sv_paths=[ROOT / "rtl/core/fursoy_s3_sram_macros.sv", ROOT / "rtl/platform/fursoy_s2_l2.sv"],
            description="256 KiB 8-Way Sync-SRAM L2 (16x 512x256 Data + 2x 512x164 Tag + 1x 512x80_bm8 Meta)",
            baseline_kge=3269.96,
            baseline_dffs=212480,
            abc_d_primary=500,
            abc_d_fallback=600,
            flatten=False,
            timeout_s=args.timeout,
            force=args.force,
        )
    else:
        mf = BUILD_DIR / "modules/fursoy_s2_l2/fursoy_s2_l2_meta.json"
        if mf.exists():
            l2_res = json.loads(mf.read_text(encoding="utf-8"))

    if not only_set or "cmgr" in only_set:
        cmgr_res = run_sync_sram_block(
            name="fursoy_s2_coherence_mgr",
            sv_paths=[
                ROOT / "rtl/core/fursoy_s1_pkg.sv",
                ROOT / "rtl/core/fursoy_s3_sram_macros.sv",
                ROOT / "rtl/platform/fursoy_s2_l2.sv",
                ROOT / "rtl/platform/fursoy_s2_coherence_mgr.sv",
            ],
            description="4-Hart Inclusive MESI Coherence Manager (inclusive of sync-SRAM u_l2)",
            baseline_kge=3831.60,
            baseline_dffs=224327,
            abc_d_primary=500,
            abc_d_fallback=600,
            flatten=False,
            timeout_s=args.timeout,
            force=args.force,
        )
    else:
        mf = BUILD_DIR / "modules/fursoy_s2_coherence_mgr/fursoy_s2_coherence_mgr_meta.json"
        if mf.exists():
            cmgr_res = json.loads(mf.read_text(encoding="utf-8"))

    if not only_set or "uart" in only_set:
        uart_res = run_uart_block(timeout_s=min(args.timeout, 180), force=args.force)
    else:
        mf = BUILD_DIR / "modules/fursoy_s0_uart/fursoy_s0_uart_meta.json"
        if mf.exists():
            uart_res = json.loads(mf.read_text(encoding="utf-8"))

    if not l2_res or not cmgr_res or not uart_res:
        print("Partial run completed (--only); skipping full closeout report.")
        return 0

    def _check_block(r: dict[str, Any], expected_srams: int, max_logic_kge: float | None = None) -> bool:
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

    l2_ok = _check_block(l2_res, expected_srams=19)
    cmgr_ok = _check_block(cmgr_res, expected_srams=19, max_logic_kge=950.0)
    uart_ok = _check_block(uart_res, expected_srams=0)

    m2b_close = json.loads((ROOT / "results/s3a-m2b-closeout.json").read_text(encoding="utf-8"))
    core_summary = m2b_close["summary"]

    all_ok = l2_ok and cmgr_ok and uart_ok

    print("\n" + "=" * 145)
    print(
        f"{'Module':24s} {'Cells':>8s} {'DFFs':>7s} {'Logic kGE':>10s} {'Tot kGE':>9s} {'Arr(ns)':>8s} "
        f"{'Blk WNS':>8s} {'SL WNS':>8s} {'SC WNS':>8s} {'Fmax':>8s} {'Time(s)':>8s} {'RSS(MiB)':>9s} {'SRAMs':>6s} {'W1216/441':>9s} {'Gate':>6s}"
    )
    print("-" * 145)
    for r, ok in [(l2_res, l2_ok), (cmgr_res, cmgr_ok), (uart_res, uart_ok)]:
        y = r["yosys"]
        st = r["sta"]
        sl = r.get("sram_launch_path", {}).get("slack_ns") if r.get("sram_launch_path") else None
        sc = r.get("sram_capture_path", {}).get("slack_ns") if r.get("sram_capture_path") else None
        sl_s = f"{sl:+8.3f}" if sl is not None else f"{'N/A':>8s}"
        sc_s = f"{sc:+8.3f}" if sc is not None else f"{'N/A':>8s}"
        print(
            f"{r['name']:24s} {y['cell_count']:8d} {y['dff_count']:7d} {y['logic_kge']:10.2f} {y['total_kge_incl_sram']:9.2f} "
            f"{st['max_delay_ns']:8.3f} {st['wns_ns']:+8.3f} {sl_s} {sc_s} {r['est_fmax_mhz']:8.1f} "
            f"{r['total_runtime_seconds']:8.1f} {r['peak_rss_mib']:9.1f} {r['sta_sram_cell_count']:6d} "
            f"{r['warning_1216_count']:4d}/{r['warning_441_count']:<4d} {'PASS' if ok else 'FAIL':>6s}"
        )
    print("=" * 145)
    cmgr_delta_pct = round(100.0 * (cmgr_res["yosys"]["logic_kge"] - 3831.60) / 3831.60, 2)
    l2_delta_pct = round(100.0 * (l2_res["yosys"]["logic_kge"] - 3269.96) / 3269.96, 2)
    print(
        f"fursoy_s2_l2 logic_kge={l2_res['yosys']['logic_kge']:.2f} kGE ({l2_delta_pct:+.2f}% vs 3,269.96 kGE) | "
        f"fursoy_s2_coherence_mgr inclusive logic_kge={cmgr_res['yosys']['logic_kge']:.2f} kGE ({cmgr_delta_pct:+.2f}% vs 3,831.60 kGE; gate <= 950.00 kGE) | "
        f"fursoy_s0_uart logic_kge={uart_res['yosys']['logic_kge']:.2f} kGE (WNS={uart_res['sta']['wns_ns']:+.3f} ns)"
    )

    uncore_met = 3 + int(l2_ok) + int(cmgr_ok) + int(uart_ok)
    report: dict[str, Any] = {
        "milestone": "S3A-M2c",
        "status": "PASS" if all_ok else "FAIL",
        "generated_utc": utc_now_iso(),
        "rtl_sha256": compute_rtl_sha256(),
        "toolchain": tc,
        "constraints": {
            "stdcell_library": "NangateOpenCellLibrary_typical.lib",
            "sram_library": "tools/synth/lib/fursoy_s3_sram_sync.lib",
            "sram_lib_sha256": s25.sha256_file(SRAM_LIB_PATH),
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
            "l2_sync_sram_met_500mhz": l2_ok,
            "coherence_mgr_sync_sram_met_500mhz": cmgr_ok,
            "uart_met_500mhz": uart_ok,
            "coherence_mgr_inclusive_logic_kge": cmgr_res["yosys"]["logic_kge"],
            "coherence_mgr_inclusive_total_kge_incl_sram": cmgr_res["yosys"]["total_kge_incl_sram"],
            "coherence_mgr_inclusive_gate_kge": 950.0,
            "coherence_mgr_meets_area_gate": cmgr_res["yosys"]["logic_kge"] <= 950.0,
            "coherence_mgr_logic_reduction_pct": cmgr_delta_pct,
            "l2_logic_kge": l2_res["yosys"]["logic_kge"],
            "l2_logic_reduction_pct": l2_delta_pct,
            "uart_logic_kge": uart_res["yosys"]["logic_kge"],
            "max_peak_rss_mib": max(l2_res["peak_rss_mib"], cmgr_res["peak_rss_mib"], uart_res["peak_rss_mib"]),
            "peak_rss_gate_mib": 8192.0,
            "total_warning_1216": l2_res["warning_1216_count"] + cmgr_res["warning_1216_count"] + uart_res["warning_1216_count"],
            "total_warning_441": l2_res["warning_441_count"] + cmgr_res["warning_441_count"] + uart_res["warning_441_count"],
            "unexpected_blackboxes_total": (
                len(l2_res["unexpected_blackboxes"])
                + len(cmgr_res["unexpected_blackboxes"])
                + len(uart_res["unexpected_blackboxes"])
            ),
            "combined_core_leaf_met_500mhz": core_summary["combined_core_leaf_met_500mhz"],
            "combined_core_leaf_total": core_summary["combined_core_leaf_total"],
            "combined_uncore_platform_met_500mhz": uncore_met,
            "combined_uncore_platform_total": 6,
            "uncore_platform_blocks": [
                "fursoy_s2_clint",
                "fursoy_s2_plic",
                "fursoy_s2_mmio_xbar",
                "fursoy_s0_uart",
                "fursoy_s2_l2",
                "fursoy_s2_coherence_mgr",
            ],
            "single_core_38_leaf_logic_kge": core_summary["logic_only_38_leaf_kge"],
            "single_core_38_leaf_total_kge_incl_sram": core_summary["total_incl_sram_38_leaf_kge"],
            "single_core_38_leaf_dffs": core_summary["total_38_leaf_dffs"],
        },
        "modules": {
            "fursoy_s2_l2": l2_res,
            "fursoy_s2_coherence_mgr": cmgr_res,
            "fursoy_s0_uart": uart_res,
        },
    }

    if args.stream_json and args.stream_json.exists():
        report["stream_sanity"] = json.loads(args.stream_json.read_text(encoding="utf-8"))
    if args.litmus_json and args.litmus_json.exists():
        report["rvwmo_litmus_10k"] = json.loads(args.litmus_json.read_text(encoding="utf-8"))

    REPORT_PATH.parent.mkdir(parents=True, exist_ok=True)
    REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {REPORT_PATH.relative_to(ROOT)} (status={report['status']}, rtl_sha256={report['rtl_sha256']})")
    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
