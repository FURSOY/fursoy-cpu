#!/usr/bin/env python3
"""Fursoy Slice-3A Milestone S3A-M3a Pre-Upgrade HPM Sub-Stall Attribution Runner.

Runs the non-invasive Verilator probe harness (verification/s3a_m3_hpm_probes.vlt
+ verification/s3a_m3_hpm_s1_tb.cpp, ZERO RTL edits) on the frozen S3A-M2
sync-SRAM RTL across:
  - Official EEMBC CoreMark S1 10-iter (exact 5-CRC validation)
  - All 19/19 official Embench-IoT v2.0 kernels (exact verify_benchmark==1)

Using the exact same unmodified benchmark ELFs and DRAM latency parameters
(rd_lat=2, wr_lat=1) as Slice-2.5 (results/s25-benchmarks.json), and writes the
canonical pre-upgrade attribution baseline to results/s3a-m3-hpm-baseline.json.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import json
import math
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

from run_s25_benchmarks import (
    CPU_REF_MHZ,
    DRAM_RD_LAT,
    DRAM_WR_LAT,
    ELF_DIR,
    extract_json,
    parse_and_verify_coremark,
    verify_no_rvc,
)
from s2_verilator_lib import (
    ROOT,
    compute_rtl_sha256,
    get_build_jobs,
    get_verilator_root,
    run_cmd,
)

STUDY_BUILD_DIR = ROOT / "build/s3a_m3_hpm"
S1_HPM_MDIR = STUDY_BUILD_DIR / "s1_soc_lib"
S1_HPM_BIN = STUDY_BUILD_DIR / "bin/Vs3a_m3_hpm_s1"
CACHE_DIR = STUDY_BUILD_DIR / "cache"
PROBE_VLT = ROOT / "verification/s3a_m3_hpm_probes.vlt"
TB_CPP = ROOT / "verification/s3a_m3_hpm_s1_tb.cpp"
S25_REF_JSON = ROOT / "results/s25-benchmarks.json"
DEFAULT_OUT_JSON = ROOT / "results/s3a-m3-hpm-baseline.json"

RES_NAMES = [
    "rob_full",
    "intiq_full",
    "memiq_full",
    "lq_full",
    "sq_full",
    "chkpt_full",
    "int_freelist_empty",
    "fp_freelist_empty",
    "fpiq_full",
    "vec_stall",
    "sys_blocked",
    "serialize",
]


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def get_git_head() -> str:
    rc, out = run_cmd(["git", "rev-parse", "HEAD"], timeout_s=30)
    return out.strip() if rc == 0 else "unknown"


def parse_global_objs(classes_mk: Path) -> list[str]:
    mk_text = classes_mk.read_text(encoding="utf-8")
    g_objs: list[str] = []
    in_g = False
    for line in mk_text.splitlines():
        s = line.strip()
        if s.startswith("VM_GLOBAL_FAST") or s.startswith("VM_GLOBAL_SLOW"):
            in_g = s.endswith("\\")
            continue
        if in_g:
            tok = s.rstrip("\\").strip()
            if tok:
                g_objs.append(f"{tok}.o")
            if not s.endswith("\\"):
                in_g = False
    return g_objs or ["verilated.o", "verilated_threads.o"]


def ensure_hpm_s1_bin(jobs: int) -> Path:
    rtl_sha = compute_rtl_sha256()
    vlt_sha = sha256_file(PROBE_VLT)
    meta_path = S1_HPM_MDIR / "s3a_m3_hpm_meta.json"
    lib_path = S1_HPM_MDIR / "Vfursoy_s1_soc__ALL.a"
    classes_mk = S1_HPM_MDIR / "Vfursoy_s1_soc_classes.mk"
    expected_meta = {
        "top": "fursoy_s1_soc",
        "rtl_sha256": rtl_sha,
        "probes_vlt_sha256": vlt_sha,
    }

    rebuilt = True
    if meta_path.exists() and lib_path.exists() and classes_mk.exists():
        try:
            if json.loads(meta_path.read_text(encoding="utf-8")) == expected_meta:
                rebuilt = False
        except (OSError, json.JSONDecodeError):
            rebuilt = True

    if rebuilt:
        shutil.rmtree(S1_HPM_MDIR, ignore_errors=True)
        S1_HPM_MDIR.mkdir(parents=True, exist_ok=True)
        v_cmd = [
            "verilator",
            "--cc",
            "--build",
            "-O3",
            "-j",
            str(jobs),
            "--assert",
            "-Wall",
            "-Wno-DECLFILENAME",
            "-Wno-fatal",
            "-Irtl/core",
            "-Irtl/platform",
            "--top-module",
            "fursoy_s1_soc",
            "-Mdir",
            str(S1_HPM_MDIR),
            "-CFLAGS",
            "-std=c++17 -O3",
            str(PROBE_VLT),
            str(ROOT / "rtl/platform/fursoy_s1_soc.sv"),
        ]
        print(f"[S3A-M3a] Building probed Vfursoy_s1_soc__ALL.a (jobs={jobs})...", flush=True)
        rc, out = run_cmd(v_cmd, timeout_s=3600)
        STUDY_BUILD_DIR.mkdir(parents=True, exist_ok=True)
        (STUDY_BUILD_DIR / "s1_hpm_build.log").write_text(out, encoding="utf-8")
        if rc != 0 or not lib_path.exists():
            raise RuntimeError(f"Probed Vfursoy_s1_soc build failed:\n{out[-2500:]}")

        g_objs = parse_global_objs(classes_mk)
        rc, mk_out = run_cmd(
            ["make", "-C", str(S1_HPM_MDIR), "-f", "Vfursoy_s1_soc.mk", "-j", str(jobs), *g_objs],
            timeout_s=600,
        )
        if rc != 0:
            raise RuntimeError(f"Probed Vfursoy_s1_soc runtime objs failed:\n{mk_out[-2000:]}")
        meta_path.write_text(json.dumps(expected_meta, indent=2) + "\n", encoding="utf-8")

    g_objs = parse_global_objs(classes_mk)
    S1_HPM_BIN.parent.mkdir(parents=True, exist_ok=True)
    vroot = get_verilator_root()
    cmd = [
        "g++",
        "-std=c++17",
        "-O3",
        "-faligned-new",
        "-DVM_COVERAGE=0",
        "-DVM_SC=0",
        "-DVM_TRACE=0",
        "-DVM_TRACE_FST=0",
        "-DVM_TRACE_VCD=0",
        f"-I{S1_HPM_MDIR}",
        f"-I{vroot / 'include'}",
        f"-I{vroot / 'include' / 'vltstd'}",
        str(TB_CPP),
        str(lib_path),
        *[str(S1_HPM_MDIR / o) for o in g_objs],
        "-pthread",
        "-lpthread",
        "-latomic",
        "-o",
        str(S1_HPM_BIN),
    ]
    print(f"[S3A-M3a] Linking {S1_HPM_BIN.relative_to(ROOT)}...", flush=True)
    rc, out = run_cmd(cmd, timeout_s=300)
    if rc != 0:
        raise RuntimeError(f"Link Vs3a_m3_hpm_s1 failed:\n{out[-2500:]}")
    return S1_HPM_BIN


def run_hpm_tb(exe: Path, elf: Path, max_cycles: int) -> dict[str, Any]:
    cmd = [str(exe), str(elf), str(max_cycles), str(DRAM_RD_LAT), str(DRAM_WR_LAT)]
    t0 = time.monotonic()
    res = subprocess.run(
        cmd,
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        errors="replace",
        timeout=7200,
    )
    wall_s = time.monotonic() - t0
    if res.returncode != 0 and res.stderr:
        print(f"[TB STDERR {elf.name}]\n{res.stderr[-1500:]}", flush=True)
    data = extract_json(res.stdout)
    data["runner_rc"] = res.returncode
    data["runner_wall_seconds"] = round(wall_s, 3)
    return data


def pct(num: float, den: float) -> float:
    return round((100.0 * num / den), 3) if den > 0 else 0.0


def build_derived_rates(tb_out: dict[str, Any]) -> dict[str, Any]:
    cyc = float(tb_out["window_mcycle"])
    cpi = tb_out["cpi_breakdown"]
    ren = tb_out["rename_stall_attribution"]
    bpu = tb_out["frontend_bpu_attribution"]
    mem = tb_out["memory_lsu_attribution"]
    pipe = tb_out["pipeline_stats"]

    cpi_pct = {k: pct(v, cyc) for k, v in cpi.items()}

    ren_excl = ren["cpi_be_rename_by_resource_exclusive"]
    ren_tot = ren["cpi_be_rename_by_resource_total"]
    ren_pct_of_cyc_excl = {k: pct(v, cyc) for k, v in ren_excl.items()}
    ren_pct_of_cyc_tot = {k: pct(v, cyc) for k, v in ren_tot.items()}

    s1_hw = ren["slot1_half_width_stall"]
    f0_lk = float(bpu["bpu_f0_lookups"])
    f1_v = float(bpu["bpu_f1_valid_cycles"])
    l1i_tot = float(bpu["l1i_hits"] + bpu["l1i_misses"])
    l1d_tot = float(mem["l1d_hits"] + mem["l1d_misses"])
    ctrl_tot = float(bpu["retired_ctrl_total"])
    mispred_sum = (
        bpu["mispred_by_cause"]["btb"]
        + bpu["mispred_by_cause"]["tage_cond"]
        + bpu["mispred_by_cause"]["ras_ret"]
        + bpu["mispred_by_cause"]["jalr_ind"]
    )
    instret = float(tb_out["window_minstret"])

    return {
        "cpi_pct": cpi_pct,
        "cpi_be_rename_exclusive_pct_of_cycles": ren_pct_of_cyc_excl,
        "cpi_be_rename_total_pct_of_cycles": ren_pct_of_cyc_tot,
        "slot1_half_width_pct_of_cycles": pct(s1_hw["total_cycles"], cyc),
        "dual_store_dispatch_limit_pct_of_cycles": pct(s1_hw["dual_store_dispatch_limit"], cyc),
        "dual_store_sole_blocker_pct_of_cycles": pct(s1_hw["dual_store_sole_blocker"], cyc),
        "retire_width_pct": {
            "retire_0": pct(pipe["retire_0_cycles"], cyc),
            "retire_1": pct(pipe["retire_1_cycles"], cyc),
            "retire_2": pct(pipe["retire_2_cycles"], cyc),
        },
        "bpu_rates": {
            "ubtb_f0_hit_rate_pct": pct(bpu["ubtb_f0_hits"], f0_lk),
            "ubtb_f1_hit_rate_pct": pct(bpu["ubtb_f1_hits"], f1_v),
            "f1_override_pct_of_cycles": pct(bpu["bpu_f1_override_cycles"], cyc),
            "btb_hit_rate_pct": pct(bpu["btb_hits"], float(bpu["btb_queries"])),
            "l1i_hit_rate_pct": pct(bpu["l1i_hits"], l1i_tot),
            "mpki_recover_events": round(1000.0 * bpu["recover_valid_events"] / instret, 3) if instret else 0.0,
            "mpki_by_cause_sum": round(1000.0 * mispred_sum / instret, 3) if instret else 0.0,
            "branch_mispred_rate_pct": pct(bpu["recover_valid_events"], ctrl_tot),
        },
        "lsu_rates": {
            "l1d_hit_rate_pct": pct(mem["l1d_hits"], l1d_tot),
            "l1d_mpki": round(1000.0 * mem["l1d_misses"] / instret, 3) if instret else 0.0,
            "mshr_full_pct_of_cycles": pct(mem["mshr_full_cycles"], cyc),
            "mshr_full_miss_blocked_pct_of_cycles": pct(mem["mshr_full_miss_blocked_cycles"], cyc),
            "wbb_full_pct_of_cycles": pct(mem["wbb_full_cycles"], cyc),
            "slf_partial_pct_of_loads": pct(mem["slf_partial_or_not_ready"], float(mem["load_issued"])),
            "slf_exact_pct_of_loads": pct(mem["slf_exact_fwd"], float(mem["load_issued"])),
        },
    }


def cache_read(cache_key: str, sig: dict[str, str]) -> dict[str, Any] | None:
    p = CACHE_DIR / f"{cache_key}.json"
    if not p.exists():
        return None
    try:
        blob = json.loads(p.read_text(encoding="utf-8"))
        if blob.get("cache_sig") == sig and isinstance(blob.get("result"), dict):
            return blob["result"]
    except (OSError, json.JSONDecodeError):
        return None
    return None


def cache_write(cache_key: str, sig: dict[str, str], result: dict[str, Any]) -> None:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    p = CACHE_DIR / f"{cache_key}.json"
    tmp = p.with_suffix(".tmp")
    tmp.write_text(json.dumps({"cache_sig": sig, "result": result}, indent=2) + "\n", encoding="utf-8")
    tmp.replace(p)


def run_coremark_job(exe: Path, elf: Path, s25_cm: dict[str, Any], base_sig: dict[str, str]) -> dict[str, Any]:
    verify_no_rvc(elf)
    elf_sha = sha256_file(elf)
    sig = {**base_sig, "elf_sha256": elf_sha}
    cached = cache_read("coremark_s1_10iter", sig)
    if cached is not None:
        return cached

    tb_out = run_hpm_tb(exe, elf, max_cycles=15_000_000)
    if (
        tb_out.get("status") != "pass"
        or tb_out.get("cpi_conservation_errors", 1) != 0
        or tb_out.get("probe_cpi_sync_errors", 1) != 0
        or not tb_out.get("rename_conservation_ok", False)
    ):
        raise RuntimeError(
            f"CoreMark S1 HPM TB integrity check failed: status={tb_out.get('status')}, "
            f"cpi_errs={tb_out.get('cpi_conservation_errors')}, "
            f"sync_errs={tb_out.get('probe_cpi_sync_errors')}, "
            f"ren_ok={tb_out.get('rename_conservation_ok')}"
        )
    parsed = parse_and_verify_coremark(tb_out, expected_contexts=1, expected_iters=10)

    s25_ipc = float(s25_cm["ipc"])
    s25_cm_mhz = float(s25_cm["coremark_per_mhz"])
    s25_cyc = int(s25_cm["cycles"])
    cur_ipc = float(parsed["ipc"])
    cur_cm_mhz = float(parsed["coremark_per_mhz"])
    cur_cyc = int(parsed["cycles"])

    parsed["elf_path"] = str(elf.relative_to(ROOT))
    parsed["elf_sha256"] = elf_sha
    parsed["window_mcycle"] = tb_out["window_mcycle"]
    parsed["window_minstret"] = tb_out["window_minstret"]
    parsed["window_ipc"] = tb_out["window_ipc"]
    parsed["probe_cpi_sync_errors"] = tb_out["probe_cpi_sync_errors"]
    parsed["rename_conservation_ok"] = tb_out["rename_conservation_ok"]
    parsed["vs_s25"] = {
        "s25_cycles": s25_cyc,
        "s25_ipc": s25_ipc,
        "s25_coremark_per_mhz": s25_cm_mhz,
        "delta_cycles": cur_cyc - s25_cyc,
        "delta_cycles_pct": round(100.0 * (cur_cyc - s25_cyc) / s25_cyc, 3),
        "delta_ipc": round(cur_ipc - s25_ipc, 4),
        "delta_ipc_pct": round(100.0 * (cur_ipc - s25_ipc) / s25_ipc, 3),
        "delta_cm_per_mhz_pct": round(100.0 * (cur_cm_mhz - s25_cm_mhz) / s25_cm_mhz, 3),
    }
    parsed["pipeline_stats"] = tb_out["pipeline_stats"]
    parsed["rename_stall_attribution"] = tb_out["rename_stall_attribution"]
    parsed["frontend_bpu_attribution"] = tb_out["frontend_bpu_attribution"]
    parsed["memory_lsu_attribution"] = tb_out["memory_lsu_attribution"]
    parsed["derived_rates"] = build_derived_rates(tb_out)
    cache_write("coremark_s1_10iter", sig, parsed)
    return parsed


def run_embench_job(exe: Path, bench: str, s25_entry: dict[str, Any], base_sig: dict[str, str]) -> tuple[str, dict[str, Any]]:
    elf = ELF_DIR / f"embench_{bench}.elf"
    if not elf.exists():
        raise RuntimeError(f"Missing prebuilt Embench ELF: {elf}")
    verify_no_rvc(elf)
    elf_sha = sha256_file(elf)
    sig = {**base_sig, "elf_sha256": elf_sha}
    cached = cache_read(f"embench_{bench}", sig)
    if cached is not None:
        return bench, cached

    tb_out = run_hpm_tb(exe, elf, max_cycles=20_000_000)
    lines = tb_out.get("uart_lines", [])
    text = "\n".join(lines)
    m = re.search(r"\[EMBENCH_RESULT\] gsf=(\d+) cycles=(\d+) instret=(\d+)", text)
    if (
        tb_out.get("status") != "pass"
        or tb_out.get("exit_rc") != 0
        or not m
        or tb_out.get("cpi_conservation_errors", 1) != 0
        or tb_out.get("probe_cpi_sync_errors", 1) != 0
        or not tb_out.get("rename_conservation_ok", False)
    ):
        raise RuntimeError(
            f"Embench '{bench}' FAILED: status={tb_out.get('status')}, exit_rc={tb_out.get('exit_rc')}, "
            f"cpi_errs={tb_out.get('cpi_conservation_errors')}, sync_errs={tb_out.get('probe_cpi_sync_errors')}, "
            f"ren_ok={tb_out.get('rename_conservation_ok')}, uart_tail={lines[-5:]}"
        )

    gsf = int(m.group(1))
    cycles = int(m.group(2))
    instret = int(m.group(3))
    ipc = instret / cycles
    baseline_ms = float(s25_entry["baseline_cortex_m4_16mhz_ms"])
    speed_per_mhz = (baseline_ms * 1000.0 * gsf) / cycles
    speed_500mhz = speed_per_mhz * CPU_REF_MHZ

    s25_cyc = int(s25_entry["cycles"])
    s25_ipc = float(s25_entry["ipc"])
    s25_spd = float(s25_entry["speed_per_mhz_vs_m4"])

    entry = {
        "status": "pass",
        "verify_benchmark": 1,
        "elf_path": str(elf.relative_to(ROOT)),
        "elf_sha256": elf_sha,
        "gsf": gsf,
        "cycles": cycles,
        "instret": instret,
        "ipc": round(ipc, 4),
        "window_mcycle": tb_out["window_mcycle"],
        "window_minstret": tb_out["window_minstret"],
        "window_ipc": tb_out["window_ipc"],
        "baseline_cortex_m4_16mhz_ms": baseline_ms,
        "speed_per_mhz_vs_m4": round(speed_per_mhz, 4),
        "speed_at_500mhz_vs_1mhz_m4": round(speed_500mhz, 2),
        "cpi_checks": tb_out["cpi_checks"],
        "cpi_conservation_errors": tb_out["cpi_conservation_errors"],
        "probe_cpi_sync_errors": tb_out["probe_cpi_sync_errors"],
        "rename_conservation_ok": tb_out["rename_conservation_ok"],
        "cpi_breakdown": tb_out["cpi_breakdown"],
        "window_dram_reads": tb_out["window_dram_reads"],
        "window_dram_writes": tb_out["window_dram_writes"],
        "wall_seconds": tb_out["wall_seconds"],
        "vs_s25": {
            "s25_cycles": s25_cyc,
            "s25_ipc": s25_ipc,
            "s25_speed_per_mhz": s25_spd,
            "delta_cycles": cycles - s25_cyc,
            "delta_cycles_pct": round(100.0 * (cycles - s25_cyc) / s25_cyc, 3),
            "delta_ipc": round(ipc - s25_ipc, 4),
            "delta_ipc_pct": round(100.0 * (ipc - s25_ipc) / s25_ipc, 3),
            "delta_speed_pct": round(100.0 * (speed_per_mhz - s25_spd) / s25_spd, 3),
        },
        "pipeline_stats": tb_out["pipeline_stats"],
        "rename_stall_attribution": tb_out["rename_stall_attribution"],
        "frontend_bpu_attribution": tb_out["frontend_bpu_attribution"],
        "memory_lsu_attribution": tb_out["memory_lsu_attribution"],
        "derived_rates": build_derived_rates(tb_out),
    }
    cache_write(f"embench_{bench}", sig, entry)
    return bench, entry


def geomean(vals: list[float]) -> float:
    return math.exp(sum(math.log(v) for v in vals) / len(vals))


def summarize_embench_aggregate(embench_results: dict[str, dict[str, Any]], s25_embench: dict[str, Any]) -> dict[str, Any]:
    names = sorted(embench_results.keys())
    n = len(names)
    ipcs = [float(embench_results[k]["ipc"]) for k in names]
    spds = [float(embench_results[k]["speed_per_mhz_vs_m4"]) for k in names]
    gm_ipc = geomean(ipcs)
    gm_spd = geomean(spds)
    s25_gm_ipc = float(s25_embench["geomean_ipc"])
    s25_gm_spd = float(s25_embench["geomean_speed_per_mhz_vs_cortex_m4"])

    # Unweighted mean percentages across all 19 Embench kernels (matches geomean equal-kernel weighting)
    cpi_keys = list(embench_results[names[0]]["cpi_breakdown"].keys())
    mean_cpi_pct = {
        k: round(sum(embench_results[b]["derived_rates"]["cpi_pct"][k] for b in names) / n, 3)
        for k in cpi_keys
    }

    excl_keys = list(embench_results[names[0]]["rename_stall_attribution"]["cpi_be_rename_by_resource_exclusive"].keys())
    mean_ren_excl_pct = {
        k: round(
            sum(embench_results[b]["derived_rates"]["cpi_be_rename_exclusive_pct_of_cycles"][k] for b in names) / n, 3
        )
        for k in excl_keys
    }
    mean_ren_tot_pct = {
        k: round(
            sum(embench_results[b]["derived_rates"]["cpi_be_rename_total_pct_of_cycles"][k] for b in names) / n, 3
        )
        for k in RES_NAMES
    }

    # Cycle-weighted totals across all 19 kernels
    tot_cyc = sum(int(embench_results[b]["window_mcycle"]) for b in names)
    tot_inst = sum(int(embench_results[b]["window_minstret"]) for b in names)
    tot_cpi = {k: sum(int(embench_results[b]["cpi_breakdown"][k]) for b in names) for k in cpi_keys}
    tot_ren_excl = {
        k: sum(int(embench_results[b]["rename_stall_attribution"]["cpi_be_rename_by_resource_exclusive"][k]) for b in names)
        for k in excl_keys
    }
    tot_dual_store = sum(
        int(embench_results[b]["rename_stall_attribution"]["slot1_half_width_stall"]["dual_store_dispatch_limit"])
        for b in names
    )
    tot_dual_store_sole = sum(
        int(embench_results[b]["rename_stall_attribution"]["slot1_half_width_stall"]["dual_store_sole_blocker"])
        for b in names
    )
    tot_f1_ov = sum(int(embench_results[b]["frontend_bpu_attribution"]["bpu_f1_override_cycles"]) for b in names)
    tot_mshr_blk = sum(int(embench_results[b]["memory_lsu_attribution"]["mshr_full_miss_blocked_cycles"]) for b in names)
    tot_slf_part = sum(int(embench_results[b]["memory_lsu_attribution"]["slf_partial_or_not_ready"]) for b in names)
    tot_replay = sum(int(embench_results[b]["memory_lsu_attribution"]["retire_replay"]) for b in names)

    mean_dual_store_pct = round(
        sum(embench_results[b]["derived_rates"]["dual_store_dispatch_limit_pct_of_cycles"] for b in names) / n, 3
    )
    mean_dual_store_sole_pct = round(
        sum(embench_results[b]["derived_rates"]["dual_store_sole_blocker_pct_of_cycles"] for b in names) / n, 3
    )
    mean_f1_ov_pct = round(
        sum(embench_results[b]["derived_rates"]["bpu_rates"]["f1_override_pct_of_cycles"] for b in names) / n, 3
    )
    mean_mshr_full_pct = round(
        sum(embench_results[b]["derived_rates"]["lsu_rates"]["mshr_full_pct_of_cycles"] for b in names) / n, 3
    )
    mean_mshr_blk_pct = round(
        sum(embench_results[b]["derived_rates"]["lsu_rates"]["mshr_full_miss_blocked_pct_of_cycles"] for b in names) / n,
        3,
    )

    return {
        "benchmark_count": n,
        "all_verified_pass": all(embench_results[b]["status"] == "pass" for b in names),
        "total_cpi_conservation_errors": sum(int(embench_results[b]["cpi_conservation_errors"]) for b in names),
        "total_probe_cpi_sync_errors": sum(int(embench_results[b]["probe_cpi_sync_errors"]) for b in names),
        "geomean_ipc": round(gm_ipc, 4),
        "geomean_speed_per_mhz_vs_m4": round(gm_spd, 4),
        "geomean_speed_at_500mhz_vs_1mhz_m4": round(gm_spd * CPU_REF_MHZ, 2),
        "vs_s25": {
            "s25_geomean_ipc": s25_gm_ipc,
            "s25_geomean_speed_per_mhz": s25_gm_spd,
            "delta_geomean_ipc": round(gm_ipc - s25_gm_ipc, 4),
            "delta_geomean_ipc_pct": round(100.0 * (gm_ipc - s25_gm_ipc) / s25_gm_ipc, 3),
            "delta_geomean_speed_pct": round(100.0 * (gm_spd - s25_gm_spd) / s25_gm_spd, 3),
        },
        "unweighted_mean_cpi_pct": mean_cpi_pct,
        "unweighted_mean_cpi_be_rename_exclusive_pct_of_cycles": mean_ren_excl_pct,
        "unweighted_mean_cpi_be_rename_total_pct_of_cycles": mean_ren_tot_pct,
        "unweighted_mean_dual_store_dispatch_limit_pct_of_cycles": mean_dual_store_pct,
        "unweighted_mean_dual_store_sole_blocker_pct_of_cycles": mean_dual_store_sole_pct,
        "unweighted_mean_bpu_f1_override_pct_of_cycles": mean_f1_ov_pct,
        "unweighted_mean_mshr_full_pct_of_cycles": mean_mshr_full_pct,
        "unweighted_mean_mshr_full_miss_blocked_pct_of_cycles": mean_mshr_blk_pct,
        "cycle_weighted_totals": {
            "total_roi_cycles": tot_cyc,
            "total_roi_instret": tot_inst,
            "weighted_ipc": round(tot_inst / tot_cyc, 4) if tot_cyc else 0.0,
            "cpi_breakdown": tot_cpi,
            "cpi_pct": {k: pct(v, tot_cyc) for k, v in tot_cpi.items()},
            "cpi_be_rename_exclusive": tot_ren_excl,
            "cpi_be_rename_exclusive_pct_of_cycles": {k: pct(v, tot_cyc) for k, v in tot_ren_excl.items()},
            "dual_store_dispatch_limit_cycles": tot_dual_store,
            "dual_store_sole_blocker_cycles": tot_dual_store_sole,
            "bpu_f1_override_cycles": tot_f1_ov,
            "mshr_full_miss_blocked_cycles": tot_mshr_blk,
            "slf_partial_or_not_ready": tot_slf_part,
            "retire_replay": tot_replay,
        },
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="S3A-M3a Pre-Upgrade HPM Sub-Stall Attribution Study")
    ap.add_argument("--jobs", type=int, default=min(12, os.cpu_count() or 6), help="Parallel build/run workers")
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT_JSON, help="Output JSON artifact path")
    args = ap.parse_args()

    t_all = time.monotonic()
    s25_ref = json.loads(S25_REF_JSON.read_text(encoding="utf-8"))
    s25_cm = s25_ref["suites"]["coremark"]["s1_single_core"]
    s25_embench = s25_ref["suites"]["embench_iot"]
    s25_emb_kernels: dict[str, dict[str, Any]] = s25_embench["benchmarks"]
    bench_names = sorted(s25_emb_kernels.keys())
    if len(bench_names) != 19:
        raise RuntimeError(f"Expected 19 Embench-IoT kernels in {S25_REF_JSON}, found {len(bench_names)}")

    rtl_sha = compute_rtl_sha256()
    vlt_sha = sha256_file(PROBE_VLT)
    tb_sha = sha256_file(TB_CPP)
    base_sig = {"rtl_sha256": rtl_sha, "probes_vlt_sha256": vlt_sha, "tb_cpp_sha256": tb_sha}
    git_head = get_git_head()
    exe = ensure_hpm_s1_bin(args.jobs)

    cm_elf = ELF_DIR / "coremark_s1_i10.elf"
    if not cm_elf.exists():
        raise RuntimeError(f"Missing prebuilt CoreMark S1 10-iter ELF: {cm_elf}")

    print(
        f"[S3A-M3a] Launching CoreMark S1 10-iter + {len(bench_names)} Embench-IoT kernels "
        f"(workers={args.jobs}, rtl_sha256={rtl_sha[:12]}...)...",
        flush=True,
    )

    embench_results: dict[str, dict[str, Any]] = {}
    coremark_result: dict[str, Any] | None = None

    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as ex:
        cm_fut = ex.submit(run_coremark_job, exe, cm_elf, s25_cm, base_sig)
        emb_futs = {
            ex.submit(run_embench_job, exe, b, s25_emb_kernels[b], base_sig): b
            for b in bench_names
        }

        for fut in concurrent.futures.as_completed([cm_fut, *emb_futs.keys()]):
            if fut is cm_fut:
                coremark_result = fut.result()
                print(
                    f"  [DONE] coremark_s1_i10: cyc={coremark_result['cycles']:,} "
                    f"IPC={coremark_result['ipc']:.4f} ({coremark_result['vs_s25']['delta_ipc_pct']:+.2f}% vs S2.5) "
                    f"CM/MHz={coremark_result['coremark_per_mhz']:.4f} "
                    f"({coremark_result['wall_seconds']:.1f}s)",
                    flush=True,
                )
            else:
                b, res = fut.result()
                embench_results[b] = res
                print(
                    f"  [DONE] embench/{b:15s}: cyc={res['cycles']:8,d} "
                    f"IPC={res['ipc']:.4f} ({res['vs_s25']['delta_ipc_pct']:+.2f}% vs S2.5) "
                    f"ren={res['derived_rates']['cpi_pct']['C_be_rename']:5.1f}% "
                    f"br={res['derived_rates']['cpi_pct']['C_br_recover']:5.1f}% "
                    f"mem={res['derived_rates']['cpi_pct']['C_mem_stall']:5.1f}% "
                    f"({res['wall_seconds']:.1f}s)",
                    flush=True,
                )

    assert coremark_result is not None
    embench_ordered = {b: embench_results[b] for b in bench_names}
    embench_agg = summarize_embench_aggregate(embench_ordered, s25_embench)

    total_cpi_errs = int(coremark_result["cpi_conservation_errors"]) + int(
        embench_agg["total_cpi_conservation_errors"]
    )
    total_sync_errs = int(coremark_result["probe_cpi_sync_errors"]) + int(
        embench_agg["total_probe_cpi_sync_errors"]
    )

    report = {
        "schema_version": "s3a-m3a-hpm-baseline-v1",
        "milestone": "S3A-M3a",
        "generated_utc": utc_now_iso(),
        "git_head": git_head,
        "rtl_sha256": rtl_sha,
        "probes_vlt_sha256": sha256_file(PROBE_VLT),
        "tb_cpp_sha256": sha256_file(TB_CPP),
        "reference_baseline_json": str(S25_REF_JSON.relative_to(ROOT)),
        "sim_config": {
            "soc": "fursoy_s1_soc",
            "cpu_ref_mhz": CPU_REF_MHZ,
            "dram_rd_lat_cycles": DRAM_RD_LAT,
            "dram_wr_lat_cycles": DRAM_WR_LAT,
            "zero_rtl_edits": True,
            "probe_mechanism": "verilator public_flat_rd config (verification/s3a_m3_hpm_probes.vlt)",
        },
        "integrity_summary": {
            "all_benchmarks_passed": bool(coremark_result["status"] == "pass" and embench_agg["all_verified_pass"]),
            "coremark_crcs_validated": bool(coremark_result["crc_validated"]),
            "embench_count": embench_agg["benchmark_count"],
            "total_cpi_conservation_errors": total_cpi_errs,
            "total_probe_cpi_sync_errors": total_sync_errs,
            "all_rename_conserved": bool(
                coremark_result["rename_conservation_ok"]
                and all(embench_ordered[b]["rename_conservation_ok"] for b in bench_names)
            ),
            "wall_seconds_total": round(time.monotonic() - t_all, 2),
        },
        "coremark_s1_10iter": coremark_result,
        "embench_iot": {
            "summary": embench_agg,
            "benchmarks": embench_ordered,
        },
    }

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"\n[S3A-M3a] Wrote {args.out.relative_to(ROOT)} in {report['integrity_summary']['wall_seconds_total']:.1f}s")
    print(
        f"[S3A-M3a] CoreMark S1 10-iter: IPC={coremark_result['ipc']:.4f} "
        f"({coremark_result['vs_s25']['delta_ipc_pct']:+.2f}% vs S2.5), "
        f"CM/MHz={coremark_result['coremark_per_mhz']:.4f} (S2.5={s25_cm['coremark_per_mhz']})"
    )
    print(
        f"[S3A-M3a] Embench-IoT (19/19): geomean IPC={embench_agg['geomean_ipc']:.4f} "
        f"({embench_agg['vs_s25']['delta_geomean_ipc_pct']:+.2f}% vs S2.5={s25_embench['geomean_ipc']}), "
        f"Speed/MHz={embench_agg['geomean_speed_per_mhz_vs_m4']:.4f}x"
    )
    print(
        f"[S3A-M3a] Integrity: cpi_conservation_errors={total_cpi_errs}, "
        f"probe_cpi_sync_errors={total_sync_errs}, all_rename_conserved={report['integrity_summary']['all_rename_conserved']}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
