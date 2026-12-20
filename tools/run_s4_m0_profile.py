#!/usr/bin/env python3
"""Fursoy Slice-4 Milestone S4-M0 Comprehensive HPM Attribution & 64B-Malloc SMP Runner.

Phases (run individually via --phase or all together):
  1. coremark_ab:
     - Builds Vs4_m0_hpm_s1 (fursoy_s1_soc + verification/s4_m0_hpm_probes.vlt + s4_m0_hpm_s1_tb.cpp)
     - Compiles fresh CoreMark S1 (10-iter) ELFs using 64B-aligned bench_libc.c:
         (a) non-RVC -O3 -funroll-loops (paired sim-speed baseline)
         (b) RVC     -O3 -funroll-loops (exact -4.98% RVC gap attribution)
         (c) RVC     -O2 (no -funroll-loops, matching Alpine gcc -O2 flags)
     - Runs all three sequentially (uncontended wall time!) with full HPM + S4-M0 events.
  2. embench:
     - Compiles & runs all 19/19 Embench-IoT v2.0 kernels (non-RVC AND RVC) on Vs4_m0_hpm_s1
       using bounded parallelism (-j4) for exact RVC vs non-RVC geomean & top stall buckets.
  3. smp64b:
     - Compiles matched MEM_MALLOC CoreMark SMP N=1, 2, 4 (10-iter/ctx) with 64B-aligned
       bench_libc.c and runs on fursoy_s2_soc (N=1, 2, 4; rd_lat=2, wr_lat=1) to verify
       honest <= 4.00x scaling and record paired wall times.
  4. linux_hpm:
     - Builds Vs4_m0_linux_hpm (fursoy_s2_soc N=1 + s4_m0_hpm_probes.vlt + s4_m0_linux_hpm_tb.cpp)
     - Runs bounded 6,000,000-cycle OpenSBI v1.5.1 + mainline Linux 6.6.50 RV64GC boot window
       measuring cycle-exact CPI, L1I IMSHR-active % (>10% gate), and M-mode misaligned-trap
       handler cycles (>=0.2% Zicclsm gate).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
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

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import run_s25_benchmarks as b25  # noqa: E402
import run_s3b_m1_codesize_coremark as cm_rvc  # noqa: E402
from s2_verilator_lib import (  # noqa: E402
    compute_rtl_sha256,
    ensure_soc_lib,
    get_build_jobs,
    get_verilator_root,
    link_verilator_tb,
    run_cmd,
)

BUILD_DIR = ROOT / "build/s4_m0"
ELF_DIR = BUILD_DIR / "elfs"
S1_MDIR = BUILD_DIR / "s1_hpm_lib"
S1_BIN = BUILD_DIR / "bin/Vs4_m0_hpm_s1"
LINUX_MDIR = BUILD_DIR / "s2_n1_hpm_lib"
LINUX_BIN = BUILD_DIR / "bin/Vs4_m0_linux_hpm"
PROBE_VLT = ROOT / "verification/s4_m0_hpm_probes.vlt"
S1_TB_CPP = ROOT / "verification/s4_m0_hpm_s1_tb.cpp"
LINUX_TB_CPP = ROOT / "verification/s4_m0_linux_hpm_tb.cpp"

FW_JUMP_N1 = ROOT / "build/s35_m5/fw_jump_n1_fpga.bin"
LINUX_IMAGE = ROOT / "build/linux-6.6.50-s3b/arch/riscv/boot/Image"
if not LINUX_IMAGE.exists():
    LINUX_IMAGE = ROOT / "build/s35_m5/Image"


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def ensure_s1_hpm_bin() -> Path:
    rtl_sha = compute_rtl_sha256()
    meta_path = S1_MDIR / "meta.json"
    if S1_BIN.exists() and meta_path.exists():
        try:
            m = json.loads(meta_path.read_text(encoding="utf-8"))
            if m.get("rtl_sha256") == rtl_sha and m.get("tb_mtime") == int(S1_TB_CPP.stat().st_mtime):
                return S1_BIN
        except Exception:
            pass

    S1_MDIR.mkdir(parents=True, exist_ok=True)
    S1_BIN.parent.mkdir(parents=True, exist_ok=True)
    jobs = get_build_jobs()
    vcmd = [
        "verilator",
        "--cc",
        "--exe",
        "--build",
        "-j",
        str(jobs),
        "--Mdir",
        str(S1_MDIR),
        "-o",
        str(S1_BIN),
        "--top-module",
        "fursoy_s1_soc",
        "-Irtl/core",
        "-Irtl/platform",
        "-Wno-WIDTHEXPAND",
        "-Wno-WIDTHTRUNC",
        "-Wno-UNUSEDSIGNAL",
        "-Wno-UNUSEDPARAM",
        "-Wno-CASEINCOMPLETE",
        "-Wno-BLKSEQ",
        "-CFLAGS",
        "-std=c++17 -O3",
        str(PROBE_VLT),
        "rtl/platform/fursoy_s1_soc.sv",
        str(S1_TB_CPP),
    ]
    print(f"[S4-M0] Building Vs4_m0_hpm_s1 (-j{jobs})...", flush=True)
    t0 = time.monotonic()
    rc, out = run_cmd(vcmd, timeout_s=600)
    if rc != 0:
        raise RuntimeError(f"Verilator build of Vs4_m0_hpm_s1 failed (rc={rc}):\n{out[-3000:]}")
    meta_path.write_text(
        json.dumps({"rtl_sha256": rtl_sha, "tb_mtime": int(S1_TB_CPP.stat().st_mtime)}, indent=2),
        encoding="utf-8",
    )
    print(f"[S4-M0] Built Vs4_m0_hpm_s1 in {time.monotonic() - t0:.1f}s", flush=True)
    return S1_BIN


def ensure_linux_hpm_bin() -> Path:
    rtl_sha = compute_rtl_sha256()
    meta_path = LINUX_MDIR / "meta.json"
    if LINUX_BIN.exists() and meta_path.exists():
        try:
            m = json.loads(meta_path.read_text(encoding="utf-8"))
            if m.get("rtl_sha256") == rtl_sha and m.get("tb_mtime") == int(LINUX_TB_CPP.stat().st_mtime):
                return LINUX_BIN
        except Exception:
            pass

    LINUX_MDIR.mkdir(parents=True, exist_ok=True)
    LINUX_BIN.parent.mkdir(parents=True, exist_ok=True)
    jobs = get_build_jobs()
    vcmd = [
        "verilator",
        "--cc",
        "--exe",
        "--build",
        "-j",
        str(jobs),
        "--threads",
        "2",
        "--Mdir",
        str(LINUX_MDIR),
        "-o",
        str(LINUX_BIN),
        "--top-module",
        "fursoy_s2_soc",
        "-GNUM_HARTS=1",
        "-GSMP_COHERENCE_EN=1",
        "-Irtl/core",
        "-Irtl/platform",
        "-Wno-WIDTHEXPAND",
        "-Wno-WIDTHTRUNC",
        "-Wno-UNUSEDSIGNAL",
        "-Wno-UNUSEDPARAM",
        "-Wno-CASEINCOMPLETE",
        "-Wno-BLKSEQ",
        "-CFLAGS",
        "-std=c++17 -O3",
        str(PROBE_VLT),
        "rtl/platform/fursoy_s2_soc.sv",
        str(LINUX_TB_CPP),
    ]
    print(f"[S4-M0] Building Vs4_m0_linux_hpm (N=1, --threads 2, -j{jobs})...", flush=True)
    t0 = time.monotonic()
    rc, out = run_cmd(vcmd, timeout_s=600)
    if rc != 0:
        raise RuntimeError(f"Verilator build of Vs4_m0_linux_hpm failed (rc={rc}):\n{out[-3000:]}")
    meta_path.write_text(
        json.dumps({"rtl_sha256": rtl_sha, "tb_mtime": int(LINUX_TB_CPP.stat().st_mtime)}, indent=2),
        encoding="utf-8",
    )
    print(f"[S4-M0] Built Vs4_m0_linux_hpm in {time.monotonic() - t0:.1f}s", flush=True)
    return LINUX_BIN


def compile_coremark_elf(
    tag: str,
    march: str,
    opt: str,
    unroll: bool,
    num_contexts: int = 1,
    iters: int = 10,
    mem_method: str = "MEM_MALLOC",
    multithread_macro: int | None = None,
) -> Path:
    tc = b25.get_gcc_info()
    cm_src = b25.SRC_DIR / "coremark"
    odir = BUILD_DIR / "obj" / tag
    shutil.rmtree(odir, ignore_errors=True)
    odir.mkdir(parents=True, exist_ok=True)
    ELF_DIR.mkdir(parents=True, exist_ok=True)
    elf = ELF_DIR / f"{tag}.elf"

    mt_val = multithread_macro if multithread_macro is not None else num_contexts
    cflags = [
        *cm_rvc.make_cflags(tc, march, opt),
        "-fno-common",
        *(["-funroll-loops"] if unroll else []),
        f"-I{b25.COREMARK_PORT_DIR}",
        f"-I{cm_src}",
        "-DPERFORMANCE_RUN=1",
        f"-DITERATIONS={iters}",
        f"-DMULTITHREAD={mt_val}",
        f"-DFURSOY_NUM_CONTEXTS={num_contexts}",
        f"-DMEM_METHOD={mem_method}",
        f'-DCOMPILER_VERSION="{tc["cc_version"]}"',
        f'-DCOMPILER_FLAGS="-march={march} -mabi=lp64d {opt}{" -funroll-loops" if unroll else ""}"',
    ]
    tus = [
        b25.BENCH_COMMON_DIR / "crt0.S",
        b25.BENCH_COMMON_DIR / "bench_libc.c",
        b25.COREMARK_PORT_DIR / "core_portme.c",
        cm_src / "core_list_join.c",
        cm_src / "core_main.c",
        cm_src / "core_matrix.c",
        cm_src / "core_state.c",
        cm_src / "core_util.c",
    ]
    objs: list[Path] = []
    for src in tus:
        obj = odir / f"{src.stem}.o"
        rc, out = run_cmd([tc["cc"], *cflags, "-c", str(src), "-o", str(obj)], timeout_s=60)
        if rc != 0:
            raise RuntimeError(f"Compile {src} ({tag}) failed:\n{out}")
        objs.append(obj)

    libgcc = cm_rvc.get_libgcc(march)
    lcmd = [
        tc["cc"],
        f"-march={march}",
        "-mabi=lp64d",
        "-mcmodel=medany",
        "-nostdlib",
        "-static",
        "-no-pie",
        "-Wl,--build-id=none",
        f"-Wl,-T,{b25.BENCH_LINK_LD}",
        *[str(o) for o in objs],
        libgcc,
        "-o",
        str(elf),
    ]
    rc, out = run_cmd(lcmd, timeout_s=60)
    if rc != 0:
        raise RuntimeError(f"Link {elf} failed:\n{out}")
    return elf


def compile_embench_elf(name: str, march: str, suffix: str) -> Path:
    tc = b25.get_gcc_info()
    eb_root = b25.SRC_DIR / "embench-iot"
    src_dir = eb_root / "src" / name
    sup_dir = eb_root / "support"
    odir = BUILD_DIR / "obj" / f"embench_{suffix}_{name}"
    shutil.rmtree(odir, ignore_errors=True)
    odir.mkdir(parents=True, exist_ok=True)
    ELF_DIR.mkdir(parents=True, exist_ok=True)
    elf = ELF_DIR / f"embench_{suffix}_{name}.elf"

    # Match run_s3b_m1_codesize_coremark.py flags identically
    cflags = [
        *cm_rvc.make_cflags(tc, march, "-O2"),
        f"-I{b25.EMBENCH_PORT_DIR}",
        f"-I{sup_dir}",
        f"-I{src_dir}",
        "-DHAVE_BOARDSUPPORT_H",
        "-DCPU_MHZ=1",
        "-DGLOBAL_SCALE_FACTOR=1",
        "-DWARMUP_HEAT=1",
    ]
    tus = [
        b25.BENCH_COMMON_DIR / "crt0.S",
        b25.BENCH_COMMON_DIR / "bench_libc.c",
        b25.EMBENCH_PORT_DIR / "boardsupport.c",
        sup_dir / "main.c",
        sup_dir / "beebsc.c",
        *sorted(src_dir.glob("*.c")),
    ]
    objs: list[Path] = []
    for idx, src in enumerate(tus):
        obj = odir / f"{idx:02d}_{src.stem}.o"
        rc, out = run_cmd([tc["cc"], *cflags, "-c", str(src), "-o", str(obj)], timeout_s=60)
        if rc != 0:
            raise RuntimeError(f"Compile {src} ({name}/{suffix}) failed:\n{out}")
        objs.append(obj)

    libgcc = cm_rvc.get_libgcc(march)
    lcmd = [
        tc["cc"],
        f"-march={march}",
        "-mabi=lp64d",
        "-mcmodel=medany",
        "-nostdlib",
        "-static",
        "-no-pie",
        "-Wl,--build-id=none",
        f"-Wl,-T,{b25.BENCH_LINK_LD}",
        *[str(o) for o in objs],
        libgcc,
        "-o",
        str(elf),
    ]
    rc, out = run_cmd(lcmd, timeout_s=60)
    if rc != 0:
        raise RuntimeError(f"Link {elf} failed:\n{out}")
    return elf


def run_s1_hpm(exe: Path, elf: Path, max_cycles: int = 30_000_000, rd_lat: int = 2, wr_lat: int = 1) -> dict[str, Any]:
    t0 = time.monotonic()
    rc, out = run_cmd([str(exe), str(elf), str(max_cycles), str(rd_lat), str(wr_lat)], timeout_s=1800)
    wall = round(time.monotonic() - t0, 3)
    if rc != 0:
        raise RuntimeError(f"Vs4_m0_hpm_s1 failed on {elf} (rc={rc}):\n{out[-1500:]}")
    res = b25.extract_json(out)
    res["runner_wall_seconds"] = wall
    return res


def run_phase_coremark_ab() -> dict[str, Any]:
    exe = ensure_s1_hpm_bin()
    configs = [
        ("coremark_s1_non_rvc_o3", "rv64imafd_zba_zbb",  "-O3", True,  False),
        ("coremark_s1_rvc_o3",     "rv64imafdc_zba_zbb", "-O3", True,  True),
        ("coremark_s1_rvc_o2",     "rv64imafdc_zba_zbb", "-O2", False, True),
    ]
    out: dict[str, Any] = {}
    for tag, march, opt, unroll, expect_rvc in configs:
        elf = compile_coremark_elf(tag, march, opt, unroll, num_contexts=1, iters=10, mem_method="MEM_STACK")
        has_rvc = cm_rvc.has_rvc_elf_flag(elf)
        if has_rvc != expect_rvc:
            raise RuntimeError(f"RVC ELF flag mismatch on {tag}: got {has_rvc}, expect {expect_rvc}")
        text_sz = cm_rvc.get_text_size_bytes(elf)
        print(f"[S4-M0] Running {tag} (text={text_sz} B, march={march}, {opt})...", flush=True)
        raw = run_s1_hpm(exe, elf, max_cycles=30_000_000, rd_lat=2, wr_lat=1)
        cm = b25.parse_and_verify_coremark(raw, expected_contexts=1, expected_iters=10)
        if cm["status"] != "pass" or not cm["crc_validated"]:
            raise RuntimeError(f"CoreMark {tag} failed CRC/status: {cm}")
        cm["text_bytes"] = text_sz
        cm["march"] = march
        cm["opt"] = opt
        cm["unroll"] = unroll
        cm["wall_seconds"] = raw["wall_seconds"]
        cm["cpi_conservation_errors"] = raw["cpi_conservation_errors"]
        cm["probe_cpi_sync_errors"] = raw["probe_cpi_sync_errors"]
        cm["rename_conservation_ok"] = raw["rename_conservation_ok"]
        cm["cpi_breakdown"] = raw["cpi_breakdown"]
        cm["pipeline_stats"] = raw["pipeline_stats"]
        cm["rename_stall_attribution"] = raw["rename_stall_attribution"]
        cm["frontend_bpu_attribution"] = raw["frontend_bpu_attribution"]
        cm["memory_lsu_attribution"] = raw["memory_lsu_attribution"]
        cm["s4_m0_rvc_and_trap_attribution"] = raw["s4_m0_rvc_and_trap_attribution"]
        print(
            f"  [PASS] {tag:24s} | CM/MHz={cm['coremark_per_mhz']:.4f} | IPC={cm['ipc']:.4f} | "
            f"cyc={cm['cycles']} | wall={cm['wall_seconds']:.1f}s | "
            f"f3_hold={raw['s4_m0_rvc_and_trap_attribution']['rvc_f3_hold']} "
            f"split={raw['s4_m0_rvc_and_trap_attribution']['rvc_split_solo']} "
            f"phant={raw['s4_m0_rvc_and_trap_attribution']['rvc_f3_phantom']} "
            f"ejal={raw['frontend_bpu_attribution']['bpu_early_jal']}",
            flush=True,
        )
        out[tag] = cm
    p = BUILD_DIR / "coremark_ab.json"
    p.write_text(json.dumps(out, indent=2) + "\n", encoding="utf-8")
    return out


def run_phase_embench(workers: int = 4) -> dict[str, Any]:
    exe = ensure_s1_hpm_bin()
    eb_root = b25.SRC_DIR / "embench-iot/src"
    names = sorted(d.name for d in eb_root.iterdir() if d.is_dir() and list(d.glob("*.c")))
    print(f"[S4-M0] Compiling & profiling {len(names)} Embench-IoT kernels (non-RVC + RVC, workers={workers})...", flush=True)

    jobs_list: list[tuple[str, str, Path]] = []
    for name in names:
        e_nr = compile_embench_elf(name, "rv64imafd_zba_zbb", "non_rvc")
        e_rv = compile_embench_elf(name, "rv64imafdc_zba_zbb", "rvc")
        jobs_list.append(("non_rvc", name, e_nr))
        jobs_list.append(("rvc", name, e_rv))

    def _run_one(item: tuple[str, str, Path]) -> tuple[str, str, dict[str, Any]]:
        variant, name, elf = item
        raw = run_s1_hpm(exe, elf, max_cycles=30_000_000, rd_lat=2, wr_lat=1)
        # Verify Embench marker
        verified = any("verify_benchmark=1" in ln or "[EMBENCH_PASS]" in ln for ln in raw.get("uart_lines", []))
        if raw["status"] != "pass":
            raise RuntimeError(f"Embench {name} ({variant}) failed: {raw.get('uart_lines', [])[-5:]}")
        entry = {
            "status": raw["status"],
            "verified_marker": verified,
            "cycles": raw["window_mcycle"],
            "instret": raw["window_minstret"],
            "ipc": raw["window_ipc"],
            "wall_seconds": raw["wall_seconds"],
            "cpi_conservation_errors": raw["cpi_conservation_errors"],
            "probe_cpi_sync_errors": raw["probe_cpi_sync_errors"],
            "cpi_breakdown": raw["cpi_breakdown"],
            "pipeline_stats": raw["pipeline_stats"],
            "rename_slot0_stalls": raw["rename_stall_attribution"]["slot0_stall_by_resource"],
            "frontend_bpu": {
                k: raw["frontend_bpu_attribution"][k]
                for k in ("l1i_hits", "l1i_misses", "itlb_misses", "bpu_early_jal", "recover_valid_events", "mispred_by_cause")
            },
            "memory_lsu": {
                k: raw["memory_lsu_attribution"][k]
                for k in ("l1d_hits", "l1d_misses", "slf_exact_fwd", "slf_partial_or_not_ready", "retire_replay", "l1d_bank_conflicts", "dtlb_misses")
            },
            "s4_m0_rvc_and_trap": raw["s4_m0_rvc_and_trap_attribution"],
        }
        return variant, name, entry

    results: dict[str, dict[str, Any]] = {"non_rvc": {}, "rvc": {}}
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        futs = [ex.submit(_run_one, it) for it in jobs_list]
        for f in concurrent.futures.as_completed(futs):
            variant, name, entry = f.result()
            results[variant][name] = entry
            print(f"  [EMBENCH {variant:7s}] {name:16s} IPC={entry['ipc']:.4f} cyc={entry['cycles']:8d} f3_hold={entry['s4_m0_rvc_and_trap']['rvc_f3_hold']:6d}", flush=True)

    gm_nr = math.exp(sum(math.log(v["ipc"]) for v in results["non_rvc"].values()) / len(names))
    gm_rv = math.exp(sum(math.log(v["ipc"]) for v in results["rvc"].values()) / len(names))
    summary = {
        "count": len(names),
        "non_rvc_geomean_ipc": round(gm_nr, 4),
        "rvc_geomean_ipc": round(gm_rv, 4),
        "rvc_vs_non_rvc_ratio_pct": round(100.0 * gm_rv / gm_nr, 2),
        "non_rvc": dict(sorted(results["non_rvc"].items())),
        "rvc": dict(sorted(results["rvc"].items())),
    }
    p = BUILD_DIR / "embench_ab.json"
    p.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(f"[S4-M0] Embench-19 geomean: non-RVC={gm_nr:.4f}, RVC={gm_rv:.4f} ({summary['rvc_vs_non_rvc_ratio_pct']}%)", flush=True)
    return summary


def run_phase_smp64b() -> dict[str, Any]:
    # Compile matched MEM_MALLOC CoreMark N=1,2,4 with 64B-aligned bench_libc.c
    tb_cpp = ROOT / "verification/s25_bench_s2_tb.cpp"
    if not tb_cpp.exists():
        # Find existing s2 bench TB used by run_s25_benchmarks / run_s3a_m3_closeout
        cands = list((ROOT / "verification").glob("*bench*s2*.cpp")) + list((ROOT / "tb").glob("*bench*s2*.cpp"))
        if not cands:
            raise RuntimeError("Could not locate S2 benchmark TB cpp")
        tb_cpp = cands[0]

    smp_out: dict[str, Any] = {}
    for n in (1, 2, 4):
        elf = compile_coremark_elf(
            f"coremark_s2_n{n}_64b_i10",
            "rv64imafd_zba_zbb",
            "-O3",
            True,
            num_contexts=n,
            iters=10,
            mem_method="MEM_MALLOC",
            multithread_macro=4,
        )
        threads = 2 if n >= 2 else 1
        soc_mdir, soc_lib, global_objs, _, _ = ensure_soc_lib(num_harts=n, threads=threads, smp_coherence_en=1)
        exe = BUILD_DIR / f"bin/Vs4_m0_bench_s2_n{n}"
        link_verilator_tb(n, tb_cpp, soc_mdir, soc_lib, global_objs, exe, threads=threads)
        print(f"[S4-M0] Running 64B-aligned CoreMark SMP N={n} (10-iter/ctx, rd=2, wr=1)...", flush=True)
        t0 = time.monotonic()
        rc, out = run_cmd([str(exe), str(elf), "40000000", "2", "1"], timeout_s=3600)
        wall = round(time.monotonic() - t0, 3)
        if rc != 0:
            raise RuntimeError(f"CoreMark SMP N={n} failed (rc={rc}):\n{out[-1500:]}")
        raw = b25.extract_json(out)
        parsed = b25.parse_and_verify_coremark(raw, expected_contexts=n, expected_iters=10)
        parsed["num_harts"] = n
        parsed["mem_method"] = "MEM_MALLOC_64B"
        parsed["wall_seconds"] = wall
        parsed["dram_reads"] = raw.get("dram_reads")
        parsed["dram_writes"] = raw.get("dram_writes")
        parsed["per_hart_commits"] = raw.get("per_hart_commits") or raw.get("hart_commits")
        if parsed["status"] != "pass" or not parsed["crc_validated"]:
            raise RuntimeError(f"CoreMark SMP N={n} CRC fail: {parsed}")
        print(f"  [PASS] SMP N={n}: cyc={parsed['cycles']} CM/MHz={parsed['coremark_per_mhz']:.4f} wall={wall:.1f}s", flush=True)
        smp_out[f"n{n}"] = parsed

    s12 = round(smp_out["n2"]["coremark_per_mhz"] / smp_out["n1"]["coremark_per_mhz"], 4)
    s14 = round(smp_out["n4"]["coremark_per_mhz"] / smp_out["n1"]["coremark_per_mhz"], 4)
    smp_out["scaling"] = {
        "n1_to_n2": s12,
        "n1_to_n4": s14,
        "meets_honest_le_4_00x": s14 <= 4.0001,
    }
    p = BUILD_DIR / "smp64b_coremark.json"
    p.write_text(json.dumps(smp_out, indent=2) + "\n", encoding="utf-8")
    print(f"[S4-M0] 64B-aligned SMP scaling: N=1->2 = {s12}x, N=1->4 = {s14}x", flush=True)
    return smp_out


def run_phase_linux_hpm(max_cycles: int = 6_000_000) -> dict[str, Any]:
    exe = ensure_linux_hpm_bin()
    print(f"[S4-M0] Running bounded N=1 Linux 6.6.50 RV64GC HPM profile ({max_cycles:,} cyc)...", flush=True)
    t0 = time.monotonic()
    rc, out = run_cmd([str(exe), str(FW_JUMP_N1), str(LINUX_IMAGE), str(max_cycles), "2", "1"], timeout_s=3600)
    wall = round(time.monotonic() - t0, 2)
    if rc != 0:
        raise RuntimeError(f"Vs4_m0_linux_hpm failed (rc={rc}):\n{out[-2000:]}")
    res = b25.extract_json(out)
    res["runner_wall_seconds"] = wall
    p = BUILD_DIR / "linux_hpm.json"
    p.write_text(json.dumps(res, indent=2) + "\n", encoding="utf-8")
    ls = res["linux_smode_window"]
    print(
        f"[S4-M0] Linux S-mode window ({ls['cycles']:,} cyc, wall={wall:.1f}s): IPC={ls['ipc']:.4f} | "
        f"L1I_IMSHR={ls['l1i_imshr_active_pct']:.2f}% (FE_starve={ls['c_fe_starve_pct']:.2f}%) | "
        f"misalign_traps={ls['trap_misalign_ld']}+{ls['trap_misalign_st']} handler_cyc={ls['misalign_handler_cycles']} ({ls['misalign_handler_pct']:.4f}%)",
        flush=True,
    )
    return res


def main() -> int:
    ap = argparse.ArgumentParser(description="Fursoy S4-M0 Profiling & 64B-Malloc SMP Runner")
    ap.add_argument(
        "--phase",
        choices=["all", "coremark_ab", "embench", "smp64b", "linux_hpm"],
        default="all",
    )
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--linux-cycles", type=int, default=6_000_000)
    args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    if args.phase in ("all", "coremark_ab"):
        run_phase_coremark_ab()
    if args.phase in ("all", "smp64b"):
        run_phase_smp64b()
    if args.phase in ("all", "embench"):
        run_phase_embench(workers=args.workers)
    if args.phase in ("all", "linux_hpm"):
        run_phase_linux_hpm(max_cycles=args.linux_cycles)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
