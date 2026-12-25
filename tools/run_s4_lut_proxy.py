#!/usr/bin/env python3
"""Fursoy Slice-4 (S4-M0..M3) Calibrated Local Yosys LUT6 Proxy.

Synthesizes key u_core submodules locally using sv2v + Yosys 0.33 (mem2reg +
explicit proc/memory_map/techmap + abc -lut 6 -fast, strictly 1 process at a
time to respect 16 GiB WSL2 RAM) and calibrates each module's Yosys 6-input
$lut count against the empirical Vivado 2024.1 VU47P utilization reports:
  - S35-M3v2 post-synth depth-2 submodule table (u_core = 448,116 LUTs)
  - S35-M3v4 post-route parent hierarchy       (u_core = 442,094 LUTs)

Usage:
  python3 tools/run_s4_lut_proxy.py
  python3 tools/run_s4_lut_proxy.py --modules fursoy_s1_rob fursoy_s1_fetch_queue
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

SRAM_LIB = ROOT / "tools/synth/lib/fursoy_s3_sram_sync.lib"
BUILD_DIR = ROOT / "build/s4_m0/lut_proxy"
OUT_JSON = ROOT / "build/s4_m0/lut_proxy_calibration.json"

VU47P_S35_M3V2_UCORE_LUTS = 448116
VU47P_S35_M3V4_UCORE_LUTS = 442094
VU47P_POST_ROUTE_SCALE = VU47P_S35_M3V4_UCORE_LUTS / VU47P_S35_M3V2_UCORE_LUTS

# Each entry: (module_name, extra_svs, uses_sram_bb, chparam_tcl, vu47p_m3v2_luts, group, timeout_s)
MODULES: list[tuple[str, list[str], bool, str, int | None, str, int]] = [
    ("fursoy_s1_rob",         [], False, "", 83058, "s4_m1_target", 300),
    ("fursoy_s1_fetch_queue", [], False, "", 36871, "s4_m1_target", 180),
    ("fursoy_s1_fconv",       ["rtl/core/fursoy_s1_ks_adder.sv"], False, "", 25308, "s4_m1_target", 180),
    ("fursoy_s1_prf",         [], False, "", 24786, "s4_m1_target", 240),
    ("fursoy_s1_freelist",    [], False, "", 11568, "s4_m1_target", 120),
    ("fursoy_s1_vrf",         [], True,  "", 20253, "rvv_prune",    180),
    ("fursoy_s1_vrat",        ["rtl/core/fursoy_s1_vrat_meta.sv"], False, "", 8550, "rvv_prune", 360),
    ("fursoy_s1_vec_iq",      [], False, "", 7076,  "rvv_prune",    120),
    ("fursoy_s1_vec_div",     ["rtl/core/fursoy_s1_ks_adder.sv"], False, "", 3070, "rvv_prune", 120),
    ("fursoy_s1_vec_mul",     ["rtl/core/fursoy_s1_ks_adder.sv"], False, "", 980,  "rvv_prune", 120),
    ("fursoy_s1_int_iq",      [], False, "", 16540, "s4_m2_watch",  180),
    ("fursoy_s1_bpu",         [], True,  "", 21398, "s4_m2_watch",  480),
    ("fursoy_s1_l1i",         ["rtl/core/fursoy_s1_pmp_check.sv"], True, "", 9919, "s4_m2_watch", 180),
    ("fursoy_s1_frontend",    ["rtl/core/fursoy_s1_ks_adder.sv"], False, "chparam -set SMP_COHERENCE_EN 1 fursoy_s1_frontend;", None, "s4_m2_watch", 240),
    ("fursoy_s1_csr",         ["rtl/core/fursoy_s1_ks_adder.sv", "rtl/core/fursoy_s1_pmp.sv"], False, "", 4516, "s4_m3_watch", 180),
    ("fursoy_s1_hpm",         [], False, "", 3718,  "s4_m0_watch",  180),
    ("fursoy_s1_decode",      ["rtl/core/fursoy_s1_rvc_expand.sv"], False, "", None, "s4_m3_watch", 120),
    ("fursoy_s1_alu",         ["rtl/core/fursoy_s1_ks_adder.sv"], False, "", None, "s4_m3_watch", 120),
    ("fursoy_s1_ks_adder",    [], False, "", None,  "s4_m1_carry8", 60),
    ("fursoy_s1_mem_iq",      [], False, "", None,  "lsu_sub",      180),
    ("fursoy_s1_dtlb",        [], False, "", None,  "lsu_sub",      180),
    ("fursoy_s1_l1d",         [], True,  "chparam -set SMP_COHERENCE_EN 1 fursoy_s1_l1d;", None, "lsu_sub", 300),
    (
        "fursoy_s1_lsu_queues",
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
        None,
        "lsu_sub",
        300,
    ),
]


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_vmhwm_kib(pid: int) -> int:
    try:
        with open(f"/proc/{pid}/status", "r", encoding="utf-8") as f:
            for ln in f:
                if ln.startswith("VmHWM:"):
                    return int(ln.split()[1])
    except OSError:
        pass
    return 0


def run_monitored(cmd: list[str], log_path: Path, timeout_s: int) -> tuple[int, bool, float, int]:
    log_path.parent.mkdir(parents=True, exist_ok=True)
    t0 = time.monotonic()
    peak_kib = 0
    timed_out = False
    with log_path.open("w", encoding="utf-8") as lf:
        p = subprocess.Popen(cmd, cwd=ROOT, stdout=lf, stderr=subprocess.STDOUT, start_new_session=True)
        while True:
            rc = p.poll()
            vm = read_vmhwm_kib(p.pid)
            if vm > peak_kib:
                peak_kib = vm
            if rc is not None:
                break
            if time.monotonic() - t0 > timeout_s:
                timed_out = True
                try:
                    os.killpg(p.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                p.wait()
                rc = -9
                break
            time.sleep(0.2)
    return int(rc), timed_out, round(time.monotonic() - t0, 2), peak_kib


def parse_yosys_stat(log_text: str, top_mod: str) -> dict[str, Any]:
    # Extract the final "=== <top_mod> ===" statistics block
    idx = log_text.rfind(f"=== {top_mod} ===")
    if idx < 0:
        idx = log_text.rfind("Number of cells:")
    blk = log_text[idx:] if idx >= 0 else log_text
    luts = 0
    dffs = 0
    srams = 0
    cells_by_type: dict[str, int] = {}
    in_cells = False
    for ln in blk.splitlines():
        if "Number of cells:" in ln:
            in_cells = True
            continue
        if in_cells:
            if not ln.strip() or ln.startswith("End of script") or ln.startswith("Chip area"):
                break
            m = re.match(r"^\s+(\S+)\s+(\d+)\s*$", ln)
            if m:
                ctype, cnt = m.group(1), int(m.group(2))
                cells_by_type[ctype] = cnt
                if ctype == "$lut":
                    luts += cnt
                elif "DFF" in ctype or "SDFF" in ctype or "ADFF" in ctype:
                    dffs += cnt
                elif ctype.startswith("fursoy_sram_"):
                    srams += cnt
    return {"yosys_lut6": luts, "yosys_dff": dffs, "sram_macros": srams, "cells": cells_by_type}


def synth_one(entry: tuple[str, list[str], bool, str, int | None, str, int]) -> dict[str, Any]:
    name, extra_svs, uses_sram_bb, chparam_tcl, vu47p_ref, group, timeout_s = entry
    mdir = BUILD_DIR / name
    mdir.mkdir(parents=True, exist_ok=True)
    v_file = mdir / f"{name}.v"
    log_file = mdir / f"{name}_lut6.log"

    sv2v_bin = shutil.which("sv2v") or "sv2v"
    if name == "fursoy_s1_frontend":
        # Blackbox the 7 already-tracked child leaves so fq_hist + F3 RVC aligner glue are measured directly!
        import run_s3b_m1_sta as m1_sta  # noqa: E402
        from run_s2_synth import normalize_comb_sensitivity  # noqa: E402

        sv2v_cmd = [
            sv2v_bin, "-DSYNTHESIS", "-DFURSOY_SYNTH_SRAM_BB",
            f"-I{ROOT / 'rtl/core'}", f"-I{ROOT / 'rtl/platform'}",
            str(ROOT / "rtl/core/fursoy_s1_pkg.sv"),
            str(ROOT / "rtl/core/fursoy_s1_ks_adder.sv"),
            str(ROOT / "rtl/core/fursoy_s1_frontend.sv"),
        ]
        sv_res = subprocess.run(sv2v_cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=180)
        if sv_res.returncode != 0:
            raise RuntimeError(f"sv2v failed for {name}:\n{sv_res.stderr[:1200]}")
        raw_v = mdir / f"{name}_raw.v"
        raw_v.write_text(normalize_comb_sensitivity(sv_res.stdout), encoding="utf-8")
        child_set = set(m1_sta.FRONTEND_CHILD_LEAVES)
        ports_map = m1_sta._extract_module_ports_from_verilog(raw_v, child_set)
        m1_sta._build_frontend_glue_verilog(raw_v, ports_map, v_file)
    else:
        sv_inputs = [str(ROOT / "rtl/core/fursoy_s1_pkg.sv")]
        if uses_sram_bb:
            sv_inputs.append(str(ROOT / "rtl/core/fursoy_s3_sram_macros.sv"))
        for rel in extra_svs:
            sv_inputs.append(str(ROOT / rel))
        sv_inputs.append(str(ROOT / "rtl/core" / f"{name}.sv"))

        sv2v_cmd = [sv2v_bin, "-DSYNTHESIS", f"-I{ROOT / 'rtl/core'}"]
        if uses_sram_bb:
            sv2v_cmd.append("-DFURSOY_SYNTH_SRAM_BB")
        sv2v_cmd.extend(sv_inputs)

        sv_res = subprocess.run(sv2v_cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=180)
        if sv_res.returncode != 0:
            raise RuntimeError(f"sv2v failed for {name}:\n{sv_res.stderr[:1200]}")
        v_file.write_text(sv_res.stdout, encoding="utf-8")

    # Fast Yosys 0.33 LUT6 proxy (try -mem2reg first; fall back to synth -noabc if 2D array rejects -mem2reg)
    def _build_script(use_mem2reg: bool) -> str:
        y_parts = []
        if uses_sram_bb:
            y_parts.append(f"read_liberty -lib {SRAM_LIB};")
        if use_mem2reg:
            y_parts.append(f"read_verilog -mem2reg {v_file};")
            if chparam_tcl:
                y_parts.append(chparam_tcl)
            y_parts.append(
                f"hierarchy -check -top {name}; "
                "flatten; "
                "proc_clean; proc_rmdead; proc_init; proc_arst; proc_rom; "
                "proc_mux; proc_dlatch; proc_dff; proc_memwr; proc_clean; opt_clean; "
                "memory -nomap; opt_clean; memory_map; opt_clean; "
                "techmap; opt_clean; "
                "abc -lut 6 -fast; opt_clean; "
                "stat"
            )
        else:
            y_parts.append(f"read_verilog {v_file};")
            if chparam_tcl:
                y_parts.append(chparam_tcl)
            y_parts.append(
                f"synth -top {name} -noabc; "
                "abc -lut 6 -fast; opt_clean; "
                "stat"
            )
        return " ".join(y_parts)

    rc, timed_out, elapsed_s, peak_kib = run_monitored(["yosys", "-p", _build_script(True)], log_file, timeout_s)
    if rc != 0 and not timed_out and "Invalid array access" in log_file.read_text(encoding="utf-8", errors="ignore"):
        rc, timed_out, elapsed_s, peak_kib = run_monitored(["yosys", "-p", _build_script(False)], log_file, timeout_s)
    if rc != 0 or timed_out:
        return {
            "module": name,
            "group": group,
            "status": "timeout" if timed_out else "error",
            "rc": rc,
            "elapsed_s": elapsed_s,
            "peak_rss_mib": round(peak_kib / 1024.0, 1),
            "vu47p_m3v2_luts": vu47p_ref,
        }

    stats = parse_yosys_stat(log_file.read_text(encoding="utf-8"), name)
    y_luts = stats["yosys_lut6"]
    ratio = round(vu47p_ref / y_luts, 4) if (vu47p_ref is not None and y_luts > 0) else None
    row = {
        "module": name,
        "group": group,
        "status": "ok",
        "yosys_lut6": y_luts,
        "yosys_dff": stats["yosys_dff"],
        "sram_macros": stats["sram_macros"],
        "vu47p_m3v2_luts": vu47p_ref,
        "vu47p_to_yosys_ratio": ratio,
        "elapsed_s": elapsed_s,
        "peak_rss_mib": round(peak_kib / 1024.0, 1),
    }
    print(
        f"  [LUT6] {name:22s} | yosys={y_luts:7d} | dff={stats['yosys_dff']:6d} | "
        f"vu47p={str(vu47p_ref) if vu47p_ref is not None else '-':>7s} | "
        f"ratio={f'{ratio:.3f}' if ratio is not None else '   - ':>6s} | {elapsed_s:5.1f}s | {row['peak_rss_mib']:6.1f} MiB",
        flush=True,
    )
    return row


def main() -> int:
    ap = argparse.ArgumentParser(description="Fursoy Slice-4 Calibrated Yosys LUT6 Proxy")
    ap.add_argument("--modules", nargs="*", default=None, help="Optional subset of module names")
    ap.add_argument("--merge", action="store_true", help="Merge --modules results into existing --out JSON")
    ap.add_argument("--out", type=Path, default=OUT_JSON, help="Output calibration JSON path")
    args = ap.parse_args()

    selected = MODULES
    if args.modules:
        wanted = set(args.modules)
        selected = [m for m in MODULES if m[0] in wanted]
        if not selected:
            print(f"No matching modules for {args.modules}", file=sys.stderr)
            return 2

    rtl_sha = compute_rtl_sha256()
    print(f"[S4-LUT-PROXY] Starting {len(selected)} modules (rtl_sha256={rtl_sha[:12]}...)", flush=True)
    t0 = time.monotonic()
    new_rows = [synth_one(m) for m in selected]
    wall_s = round(time.monotonic() - t0, 2)

    if args.merge and args.out.exists():
        prev = json.loads(args.out.read_text(encoding="utf-8"))
        by_mod = {r["module"]: r for r in prev.get("modules", [])}
        for r in new_rows:
            by_mod[r["module"]] = r
        rows = [by_mod[m[0]] for m in MODULES if m[0] in by_mod]
        wall_s = round(float(prev.get("elapsed_seconds", 0.0)) + wall_s, 2)
    else:
        rows = new_rows

    # Aggregate calibrated metrics
    cal_rows = [r for r in rows if r["status"] == "ok" and r["vu47p_m3v2_luts"] is not None]
    sum_yosys_cal = sum(r["yosys_lut6"] for r in cal_rows)
    sum_vu47p_cal = sum(r["vu47p_m3v2_luts"] for r in cal_rows)
    agg_ratio = round(sum_vu47p_cal / sum_yosys_cal, 4) if sum_yosys_cal > 0 else None

    lsu_rows = [r for r in rows if r["status"] == "ok" and r["group"] == "lsu_sub"]
    lsu_yosys_sum = sum(r["yosys_lut6"] for r in lsu_rows)
    lsu_ratio = round(128656 / lsu_yosys_sum, 4) if lsu_yosys_sum > 0 else None

    rvv_rows = [r for r in rows if r["status"] == "ok" and r["group"] == "rvv_prune"]
    rvv_yosys_sum = sum(r["yosys_lut6"] for r in rvv_rows)
    rvv_vu47p_sum = sum(r["vu47p_m3v2_luts"] or 0 for r in rvv_rows)

    summary = {
        "schema_version": "s4-lut-proxy-v1",
        "generated_utc": utc_now_iso(),
        "rtl_sha256": rtl_sha,
        "yosys_flow": "sv2v -DSYNTHESIS (-DFURSOY_SYNTH_SRAM_BB) -> read_verilog -mem2reg -> flatten -> explicit proc/memory_map/techmap -> abc -lut 6 -fast",
        "vu47p_reference": {
            "s35_m3v2_post_synth_u_core_luts": VU47P_S35_M3V2_UCORE_LUTS,
            "s35_m3v4_post_route_u_core_luts": VU47P_S35_M3V4_UCORE_LUTS,
            "post_route_vs_post_synth_scale": round(VU47P_POST_ROUTE_SCALE, 5),
        },
        "elapsed_seconds": wall_s,
        "all_ok": all(r["status"] == "ok" for r in rows),
        "calibrated_direct_modules_count": len(cal_rows),
        "calibrated_direct_yosys_lut6_sum": sum_yosys_cal,
        "calibrated_direct_vu47p_m3v2_luts_sum": sum_vu47p_cal,
        "calibrated_direct_coverage_pct_of_ucore": round(100.0 * sum_vu47p_cal / VU47P_S35_M3V2_UCORE_LUTS, 2),
        "aggregate_vu47p_to_yosys_ratio": agg_ratio,
        "lsu_submodules_yosys_lut6_sum": lsu_yosys_sum,
        "lsu_parent_vu47p_m3v2_luts": 128656,
        "lsu_vu47p_to_yosys_ratio": lsu_ratio,
        "rvv_submodules_yosys_lut6_sum": rvv_yosys_sum,
        "rvv_submodules_vu47p_m3v2_luts_sum": rvv_vu47p_sum,
        "modules": rows,
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(
        f"[S4-LUT-PROXY] DONE in {wall_s:.1f}s | all_ok={summary['all_ok']} | "
        f"direct_cal={len(cal_rows)} mods ({summary['calibrated_direct_coverage_pct_of_ucore']}% of u_core, agg_ratio={agg_ratio}) | "
        f"lsu_ratio={lsu_ratio} | wrote {args.out}",
        flush=True,
    )
    return 0 if summary["all_ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
