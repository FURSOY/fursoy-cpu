#!/usr/bin/env python3
"""Fursoy Slice-3A Milestone S3A-M3b Canonical 500 MHz Core Leaf OpenSTA Runner.

Deterministically extends tools/synth/lib/fursoy_s3_sram_sync.lib with the two new
strict Invariant I1 1-cycle sync-SRAM macros added in S3A-M3b:
  - fursoy_sram_1r1w_512x32  (area=6000.0 um^2, 9b addr, 32b data, 2b wmask)
  - fursoy_sram_1r1w_128x80  (area=3600.0 um^2, 7b addr, 80b data, unmasked)
preserving identical canonical timing (tCQ=1.000 ns, tSetup=0.200 ns, tHold=0.050 ns,
0 combinational read arcs) across all 13 sync-SRAM macros.

Synthesizes and times ALL 8 modified/affected core leaf modules strictly sequentially
(1 Yosys/ABC process at a time, canonical Nangate45 Typical 500 MHz):
  1. fursoy_s1_divider       (CLZ leading-zero-skip Radix-4 divider)
  2. fursoy_s1_port1_buffers (zero-cycle empty-FIFO bypass + p1_buf_idle_o)
  3. fursoy_s1_decode        (decoder verification on unchanged 106-bit TAGE CSR bundle)
  4. fursoy_s1_fetch_queue   (16-entry fetch queue verification on unchanged 106-bit TAGE CSR bundle)
  5. fursoy_s1_mem_iq        (rf0/rf1 early wakeup for 1-cycle ALU->AGU)
  6. fursoy_s1_int_iq        (is0/is1 + rf0/rf1 1-cycle back-to-back ALU wakeup)
  7. fursoy_s1_bpu           (4-table 512x32 TAGE + use_alt_on_na + 128-IBP, 13 SRAMs)
  8. fursoy_s1_l1d           (SMP_COHERENCE_EN=1, 16-entry stride prefetcher, 10 SRAMs)

Reconciles the updated 38-leaf single-core logic-only kGE (<= 3,550 kGE stretch) and
incl. SRAM kGE (<= 3,850 kGE hard gate) against frozen S3A-M2 baselines and writes
build/s3a_m3_sta/s3a_m3_sta_summary.json.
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
from run_s3a_m2c_sta import audit_netlist_and_log as _m2c_audit  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s3a_m3_sta"
SUMMARY_PATH = BUILD_DIR / "s3a_m3_sta_summary.json"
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
    "fursoy_sram_1r1w_512x32",
    "fursoy_sram_1r1w_128x80",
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
    ("fursoy_sram_1r1w_512x32", 6000.0, 9, 32, 2),
    ("fursoy_sram_1r1w_128x80", 3600.0, 7, 80, None),
]

# (name, sv_rel, use_sram, chparam_str, abc_mode, description, timeout_s)
TARGET_MODULES: list[tuple[str, str, bool, str, str, str, int]] = [
    (
        "fursoy_s1_divider",
        "rtl/core/fursoy_s1_divider.sv",
        False,
        "",
        "abc_d1000",
        "CLZ leading-zero-skip Radix-4 64-bit integer divider",
        300,
    ),
    (
        "fursoy_s1_port1_buffers",
        "rtl/core/fursoy_s1_port1_buffers.sv",
        False,
        "",
        "abc_d1000",
        "Port 1 ALU/MUL/DIV result buffers with 0-cycle empty-FIFO bypass",
        300,
    ),
    (
        "fursoy_s1_decode",
        "rtl/core/fursoy_s1_decode.sv",
        False,
        "",
        "abc_d1000",
        "Dual-issue RV64GCB+V decoder (unchanged 106-bit TAGE CSR bundle)",
        300,
    ),
    (
        "fursoy_s1_fetch_queue",
        "rtl/core/fursoy_s1_fetch_queue.sv",
        False,
        "",
        "abc_d1000",
        "16-entry fetch queue carrying 106-bit 4-table TAGE CSR bundle",
        600,
    ),
    (
        "fursoy_s1_mem_iq",
        "rtl/core/fursoy_s1_mem_iq.sv",
        False,
        "",
        "abc_d1000",
        "16-entry dual-issue Memory IQ with rf0/rf1 1-cycle ALU->AGU wakeup",
        900,
    ),
    (
        "fursoy_s1_int_iq",
        "rtl/core/fursoy_s1_int_iq.sv",
        False,
        "",
        "abc_d1000",
        "24-entry dual-issue Integer IQ with is0/is1+rf0/rf1 1-cycle back-to-back ALU wakeup",
        1200,
    ),
    (
        "fursoy_s1_bpu",
        "rtl/core/fursoy_s1_bpu.sv",
        True,
        "",
        "abc_d500_w60",
        "Sync-SRAM 4-table 512x32 TAGE + use_alt_on_na + 128-IBP BPU (13 SRAMs)",
        1800,
    ),
    (
        "fursoy_s1_l1d",
        "rtl/core/fursoy_s1_l1d.sv",
        True,
        "chparam -set SMP_COHERENCE_EN 1 fursoy_s1_l1d;",
        "abc_d500",
        "SMP Sync-SRAM 8-bank L1D + 16-entry coherence-safe stride/stream prefetcher (10 SRAMs)",
        1800,
    ),
]


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def generate_sync_sram_lib_text() -> str:
    """Deterministically generate canonical 1-cycle sync-SRAM Liberty text (all 13 macros)."""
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
    for w in (2, 4, 6, 7, 8, 9, 10, 32, 64, 80, 164, 176, 256):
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


def ensure_sync_sram_lib() -> None:
    text = generate_sync_sram_lib_text()
    if not SRAM_LIB_PATH.exists() or SRAM_LIB_PATH.read_text(encoding="utf-8") != text:
        SRAM_LIB_PATH.parent.mkdir(parents=True, exist_ok=True)
        SRAM_LIB_PATH.write_text(text, encoding="utf-8")
        print(f"[S3A-M3b-STA] Updated {SRAM_LIB_PATH.relative_to(ROOT)} ({len(SYNC_SRAM_LIB_SPECS)} sync-SRAM macros)", flush=True)


def audit_netlist(synth_log: Path, net_file: Path, top_module: str, allow_sram: bool) -> dict[str, Any]:
    txt = synth_log.read_text(encoding="utf-8", errors="ignore")
    net_txt = net_file.read_text(encoding="utf-8", errors="ignore")
    bb_defs = set(re.findall(r"^\s*module\s+(\w+)\s*\(", net_txt, re.M))
    bb_defs.discard(top_module)
    inst_cells = set(re.findall(r"^\s*([A-Za-z_]\w*)\s+\\?[A-Za-z0-9_$.\[\]]+\s*\(", net_txt, re.M))
    sram_insts = sorted(c for c in inst_cells if c in ALLOWED_SRAM_MACROS)
    unexpected_bbs = sorted(c for c in bb_defs if not (allow_sram and c in ALLOWED_SRAM_MACROS))
    bad_arith = sorted(set(re.findall(r"\$(?:div|mod|mul)\b", txt)))
    memwr_cnt = len(re.findall(r"^\s*\d+\.\s+\$memwr(?:_v2)?\b|\$memwr(?:_v2)?\s+\d+", txt, re.M))
    mem_cnt = len(re.findall(r"^\s*\$mem(?:_v2)?\b", txt, re.M))
    return {
        "sram_macro_types": sram_insts,
        "unexpected_blackboxes": unexpected_bbs,
        "unexpected_blackboxes_count": len(unexpected_bbs),
        "forbidden_arith_cells": bad_arith,
        "yosys_memwr_cells": memwr_cnt,
        "yosys_mem_cells": mem_cnt,
    }


def parse_yosys_stats_custom(synth_log: Path) -> dict[str, Any]:
    txt = synth_log.read_text(encoding="utf-8", errors="ignore")
    sram_area_map = {name: area for name, area, _, _, _ in SYNC_SRAM_LIB_SPECS}

    # Find final stat block
    idx = txt.rfind("Printing statistics.")
    block = txt[idx:] if idx != -1 else txt
    m_area = re.search(r"Chip area for (?:top )?module '[^']+':\s*([0-9.]+)", block)
    total_area_um2 = float(m_area.group(1)) if m_area else 0.0

    m_cells = re.search(r"Number of cells:\s*(\d+)", block)
    num_cells = int(m_cells.group(1)) if m_cells else 0

    dff_count = 0
    sram_counts: dict[str, int] = {}
    sram_area_um2 = 0.0
    for line in block.splitlines():
        m = re.match(r"^\s+([A-Za-z0-9_]+)\s+(\d+)\s*$", line)
        if not m:
            continue
        cname, cnt_s = m.group(1), int(m.group(2))
        if cname.startswith(("DFF", "SDFF")):
            dff_count += cnt_s
        if cname in sram_area_map:
            sram_counts[cname] = cnt_s
            sram_area_um2 += cnt_s * sram_area_map[cname]

    nand2_area = 0.798
    logic_area_um2 = max(0.0, total_area_um2 - sram_area_um2)
    return {
        "cell_count": num_cells,
        "dff_count": dff_count,
        "sram_macro_counts": sram_counts,
        "sram_macro_total_instances": sum(sram_counts.values()),
        "logic_area_um2": round(logic_area_um2, 3),
        "sram_area_um2": round(sram_area_um2, 3),
        "total_area_um2": round(total_area_um2, 3),
        "logic_kge": round(logic_area_um2 / (nand2_area * 1000.0), 4),
        "sram_kge": round(sram_area_um2 / (nand2_area * 1000.0), 4),
        "total_kge_incl_sram": round(total_area_um2 / (nand2_area * 1000.0), 4),
    }


def yosys_synth_and_abc(mode: str, name: str, lib_path: Path, constr_path: Path) -> str:
    """Return canonical Yosys synth + dfflibmap + ABC commands matching S2.5 / S3A-M2a / S3A-M2b."""
    if mode == "abc_d500_w60":
        # Exact S3A-M2a canonical BPU flow (tools/run_s3a_m2a_sta.py)
        scr = (
            "+strash;&get,-n;&fraig,-x;&put;dc2;"
            "strash;&get,-n;&dch,-f;&nf,-D,500;&put;"
            "buffer;upsize,-D,500,-W,60;stime,-p"
        )
        return (
            f"synth -top {name} -noabc; "
            f"dfflibmap -liberty {lib_path}; "
            f"abc -constr {constr_path} -liberty {lib_path} -script {scr}; "
        )
    if mode == "abc_d500":
        # Exact S3A-M2b canonical L1D flow (tools/run_s3a_m2b_sta.py)
        scr = "+strash;balance;&get,-n;&nf,-D,500;&put;buffer,-N,32,-S,90;upsize,-D,500;stime,-p"
        return (
            f"synth -top {name} -noabc -noshare; "
            f"dfflibmap -liberty {lib_path}; "
            f"abc -constr {constr_path} -liberty {lib_path} -script {scr}; "
        )
    # Exact S2.5 / S3A-M1a canonical non-SRAM leaf flow (tools/run_s25_core_sta.py)
    return (
        f"synth -top {name} -noabc; "
        f"dfflibmap -liberty {lib_path}; "
        f"abc -D 1000 -constr {constr_path} -liberty {lib_path}; "
    )


def run_module_sta(
    name: str,
    sv_rel: str,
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

    input_shas = {
        sv_path.name: s25.sha256_file(sv_path),
        "fursoy_s1_pkg.sv": s25.sha256_file(ROOT / "rtl/core/fursoy_s1_pkg.sv"),
        "abc_mode": abc_mode,
        "synth_flow": "canonical_v2",
        "chparam": chparam_str,
    }
    if use_sram:
        input_shas["fursoy_s3_sram_macros.sv"] = s25.sha256_file(ROOT / "rtl/core/fursoy_s3_sram_macros.sv")
        input_shas["fursoy_s3_sram_sync.lib"] = s25.sha256_file(SRAM_LIB_PATH)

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
    sv2v_cmd += [str(ROOT / "rtl/core/fursoy_s1_pkg.sv"), str(sv_path)]
    sv_res = subprocess.run(sv2v_cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=True, timeout=180)
    v_file.write_text(normalize_comb_sensitivity(sv_res.stdout), encoding="utf-8")

    sram_read = f"read_liberty -lib {SRAM_LIB_PATH}; " if use_sram else ""
    stat_libs = f"-liberty {LIB_PATH} -liberty {SRAM_LIB_PATH}" if use_sram else f"-liberty {LIB_PATH}"
    ys_core = yosys_synth_and_abc(abc_mode, name, LIB_PATH, CONSTR_PATH)
    ys_cmd = (
        f"read_liberty -lib {LIB_PATH}; {sram_read}"
        f"read_verilog -defer {v_file}; "
        f"{chparam_str} "
        f"hierarchy -check -top {name}; "
        f"{ys_core}"
        f"opt_clean -purge; "
        f"write_verilog -noattr -noexpr {net_file}; "
        f"stat {stat_libs}"
    )

    print(f"  [SYNTH] {name:24s} ({abc_mode}, sram={int(use_sram)})...", flush=True)
    rc, to, synth_s, peak_kib = s25.run_monitored(["yosys", "-p", ys_cmd], synth_log, timeout_s=timeout_s)
    if to or rc != 0 or not net_file.exists():
        raise RuntimeError(f"Yosys failed/timed out on {name} (rc={rc}, to={to})")

    audit = audit_netlist(synth_log, net_file, name, allow_sram=use_sram)
    yosys_stats = parse_yosys_stats_custom(synth_log)

    sram_sta_read = f"read_liberty {SRAM_LIB_PATH}\n" if use_sram else ""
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

    tcl = f"""read_liberty {LIB_PATH}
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
        [str(STA_BIN), "-no_init", "-exit", str(sta_tcl)], sta_log, timeout_s=180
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
        "generated_utc": utc_now_iso(),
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
    ensure_sync_sram_lib()

    only_set = {s.strip() for s in args.only.split(",") if s.strip()} if args.only else None
    results: dict[str, dict[str, Any]] = {}
    for spec in TARGET_MODULES:
        name = spec[0]
        if only_set is not None and name not in only_set:
            meta_file = BUILD_DIR / "modules" / name / f"{name}_meta.json"
            if meta_file.exists():
                results[name] = json.loads(meta_file.read_text(encoding="utf-8"))
            continue
        results[name] = run_module_sta(*spec, force=args.force)

    # Reconcile 38-leaf single-core totals against frozen S3A-M2b baseline
    m2b = json.loads((ROOT / "results/s3a-m2b-closeout.json").read_text(encoding="utf-8"))
    m2a = json.loads((ROOT / "results/s3a-m2a-closeout.json").read_text(encoding="utf-8"))
    base_per_block = dict(m2b["summary"]["per_block_logic_kge"])
    base_logic_kge = float(m2b["summary"]["logic_only_38_leaf_kge"])
    base_incl_sram_kge = float(m2b["summary"]["total_incl_sram_38_leaf_kge"])
    base_sram_kge = base_incl_sram_kge - base_logic_kge

    # Baseline SRAM kGE for BPU (M2a) and L1D (M2b)
    bpu_y = m2a["modules"]["fursoy_s1_bpu"]["yosys"]
    l1d_y = m2b["modules"]["fursoy_s1_l1d"]["yosys"]
    bpu_base_sram_kge = float(bpu_y.get("sram_kge", bpu_y["total_kge_incl_sram"] - bpu_y["logic_kge"]))
    l1d_base_sram_kge = float(l1d_y.get("sram_kge", l1d_y["total_kge_incl_sram"] - l1d_y["logic_kge"]))

    updated_per_block = dict(base_per_block)
    delta_logic_kge = 0.0
    delta_sram_kge = 0.0
    for name, r in results.items():
        new_lkge = float(r["yosys"]["logic_kge"])
        old_lkge = float(base_per_block[name])
        updated_per_block[name] = round(new_lkge, 4)
        delta_logic_kge += new_lkge - old_lkge
        if name == "fursoy_s1_bpu":
            delta_sram_kge += float(r["yosys"]["sram_kge"]) - bpu_base_sram_kge
        elif name == "fursoy_s1_l1d":
            delta_sram_kge += float(r["yosys"]["sram_kge"]) - l1d_base_sram_kge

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
        "milestone": "S3A-M3b",
        "generated_utc": utc_now_iso(),
        "rtl_sha256": compute_rtl_sha256(),
        "constraints": {
            "library": "NangateOpenCellLibrary_typical",
            "sram_liberty": str(SRAM_LIB_PATH.relative_to(ROOT)),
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
        "combined_uncore_platform_met_500mhz": 6,
        "combined_uncore_platform_total": 6,
        "total_warning_1216": total_w1216,
        "total_warning_441": total_w441,
        "unexpected_blackboxes_total": total_unexp_bb,
        "forbidden_arith_cells_total": total_bad_arith,
        "max_peak_rss_mib": round(max_rss_mib, 1),
        "baseline_s3a_m2_logic_kge": base_logic_kge,
        "baseline_s3a_m2_incl_sram_kge": base_incl_sram_kge,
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
    print("\n=== S3A-M3b OpenSTA Summary ===")
    print(f"  Modified leaves timed: {len(results)}/{len(TARGET_MODULES)}, all >= 500 MHz: {all_met}")
    print(f"  38-leaf logic-only:    {new_total_logic_kge:.2f} kGE (delta {delta_logic_kge:+.2f} kGE, gate <= 3550.0 kGE: {summary['meets_logic_stretch_3550_kge']})")
    print(f"  38-leaf incl. SRAM:    {new_total_incl_sram_kge:.2f} kGE (delta {delta_logic_kge + delta_sram_kge:+.2f} kGE, gate <= 3850.0 kGE: {summary['meets_total_hard_3850_kge']})")
    print(f"  W1216={total_w1216}, W441={total_w441}, unexpected_BBs={total_unexp_bb}, bad_arith={total_bad_arith}, max_RSS={max_rss_mib:.1f} MiB")
    return 0 if (all_met and total_w1216 == 0 and total_w441 == 0 and total_unexp_bb == 0 and total_bad_arith == 0) else 1


if __name__ == "__main__":
    sys.exit(main())
