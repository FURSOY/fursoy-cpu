#!/usr/bin/env python3
"""
Fursoy Slice-3B (S3B-M1) RV64C Code-Size Reduction & CoreMark S1 Verification Runner.

1. Compiles ALL 19 official Embench-IoT v2.0 benchmarks and EEMBC CoreMark S1 (10-iter)
   with both:
   - Non-RVC baseline: -march=rv64imafd_zba_zbb -mabi=lp64d
   - RVC compressed:   -march=rv64imafdc_zba_zbb -mabi=lp64d
   Verifies ELF header RVC flags (absent on non-RVC, present on RVC) and measures exact
   .text section byte sizes (both total ELF .text and benchmark-object .text) to verify
   the >= 20% code-size reduction gate (docs/architecture/slice3-v1.md §5).
2. Runs BOTH non-RVC and RVC EEMBC CoreMark S1 (10-iter) on fursoy_s1_soc, verifying
   all 5 EEMBC CRCs exact, 0 CPI conservation errors, CM/MHz, and IPC.
3. Also executes a representative subset of RVC Embench-IoT binaries (xgboost, tarfind,
   aha-mont64, crc32, edn) on fursoy_s1_soc to verify verify_benchmark() == 1 on real
   GCC-compiled RV64GC code!

Writes report strictly to build/s3b_m1/codesize_coremark.json.
"""

from __future__ import annotations

import json
import math
import re
import shutil
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import run_s25_benchmarks as b25  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256, get_build_jobs, run_cmd  # noqa: E402

OUT_DIR = ROOT / "build/s3b_m1/codesize_coremark"
REPORT_PATH = ROOT / "build/s3b_m1/codesize_coremark.json"


def get_text_size_bytes(elf_or_obj: Path) -> int:
    """Return exact .text section size in bytes via readelf -S."""
    rc, out = run_cmd(["riscv64-unknown-elf-readelf", "-SW", str(elf_or_obj)], timeout_s=30)
    if rc != 0:
        raise RuntimeError(f"readelf -SW failed on {elf_or_obj}:\n{out}")
    for line in out.splitlines():
        # Match: [ 1] .text PROGBITS <addr> <off> <size_hex> ...
        m = re.search(r"\s\.text\s+PROGBITS\s+[0-9a-fA-F]+\s+[0-9a-fA-F]+\s+([0-9a-fA-F]+)", line)
        if m:
            return int(m.group(1), 16)
    raise RuntimeError(f".text section not found in {elf_or_obj}")


def has_rvc_elf_flag(elf: Path) -> bool:
    rc, out = run_cmd(["riscv64-unknown-elf-readelf", "-h", str(elf)], timeout_s=30)
    if rc != 0:
        raise RuntimeError(f"readelf -h failed on {elf}:\n{out}")
    return any("Flags:" in ln and "RVC" in ln for ln in out.splitlines())


def get_libgcc(march: str) -> str:
    rc, out = run_cmd(
        ["riscv64-unknown-elf-gcc", f"-march={march}", "-mabi=lp64d", "-print-libgcc-file-name"],
        timeout_s=30,
    )
    if rc != 0:
        raise RuntimeError(f"Failed to get libgcc for {march}:\n{out}")
    return out.strip()


def make_cflags(tc: dict[str, str], march: str, opt: str) -> list[str]:
    return [
        f"-march={march}",
        "-mabi=lp64d",
        "-mstrict-align",
        "-mcmodel=medany",
        "-ffreestanding",
        "-nostdinc",
        "-fno-pic",
        "-fno-pie",
        "-fno-stack-protector",
        "-fno-builtin",
        opt,
        f"-isystem{tc['gcc_builtin_include']}",
        f"-I{b25.BENCH_INC_DIR}",
        f"-I{b25.BENCH_COMMON_DIR}",
    ]


def link_variant(cc: str, march: str, libgcc_a: str, objs: list[Path], elf: Path, expect_rvc: bool) -> None:
    elf.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        cc,
        f"-march={march}",
        "-mabi=lp64d",
        "-mcmodel=medany",
        "-nostdlib",
        "-static",
        "-no-pie",
        "-Wl,--build-id=none",
        f"-Wl,-T,{b25.BENCH_LINK_LD}",
        *[str(o) for o in objs],
        libgcc_a,
        "-o",
        str(elf),
    ]
    rc, out = run_cmd(cmd, timeout_s=120)
    if rc != 0:
        raise RuntimeError(f"Link failed ({elf.name}):\n{out}")
    got_rvc = has_rvc_elf_flag(elf)
    if got_rvc != expect_rvc:
        raise RuntimeError(f"RVC ELF flag mismatch on {elf.name}: expected={expect_rvc}, got={got_rvc}")


def build_coremark_variant(tc: dict[str, str], march: str, libgcc_a: str, tag: str, iters: int, expect_rvc: bool) -> Path:
    cm_src = b25.SRC_DIR / "coremark"
    odir = OUT_DIR / "objs" / f"coremark_{tag}"
    shutil.rmtree(odir, ignore_errors=True)
    odir.mkdir(parents=True, exist_ok=True)

    flags = [
        *make_cflags(tc, march, "-O3"),
        "-fno-common",
        "-funroll-loops",
        f"-I{b25.COREMARK_PORT_DIR}",
        f"-I{cm_src}",
        "-DPERFORMANCE_RUN=1",
        f"-DITERATIONS={iters}",
        "-DMULTITHREAD=1",
        "-DMEM_METHOD=MEM_STACK",
        f'-DCOMPILER_VERSION="{tc["cc_version"]}"',
        f'-DCOMPILER_FLAGS="-march={march} -mabi=lp64d -mstrict-align -O3 -funroll-loops"',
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
        b25.compile_tu(tc["cc"], flags, src, obj)
        objs.append(obj)
    elf = OUT_DIR / "elfs" / f"coremark_{tag}.elf"
    link_variant(tc["cc"], march, libgcc_a, objs, elf, expect_rvc)
    return elf


def build_embench_variant(tc: dict[str, str], bench: str, march: str, libgcc_a: str, tag: str, expect_rvc: bool) -> Path:
    emb_root = b25.SRC_DIR / "embench-iot"
    bench_dir = emb_root / "src" / bench
    odir = OUT_DIR / "objs" / f"embench_{bench}_{tag}"
    shutil.rmtree(odir, ignore_errors=True)
    odir.mkdir(parents=True, exist_ok=True)

    flags = [
        *make_cflags(tc, march, "-O2"),
        f"-I{b25.EMBENCH_PORT_DIR}",
        f"-I{emb_root / 'support'}",
        f"-I{bench_dir}",
        "-DHAVE_BOARDSUPPORT_H",
        "-DCPU_MHZ=1",
        "-DGLOBAL_SCALE_FACTOR=1",
        "-DWARMUP_HEAT=1",
    ]
    tus = [
        b25.BENCH_COMMON_DIR / "crt0.S",
        b25.BENCH_COMMON_DIR / "bench_libc.c",
        b25.EMBENCH_PORT_DIR / "boardsupport.c",
        emb_root / "support/main.c",
        emb_root / "support/beebsc.c",
        *sorted(bench_dir.glob("*.c")),
    ]
    objs: list[Path] = []
    for idx, src in enumerate(tus):
        obj = odir / f"{idx:02d}_{src.stem}.o"
        b25.compile_tu(tc["cc"], flags, src, obj)
        objs.append(obj)
    elf = OUT_DIR / "elfs" / f"embench_{bench}_{tag}.elf"
    link_variant(tc["cc"], march, libgcc_a, objs, elf, expect_rvc)
    return elf


def main() -> int:
    t0 = time.time()
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    tc = b25.get_gcc_info()
    march_base = "rv64imafd_zba_zbb"
    march_rvc = "rv64imafdc_zba_zbb"
    libgcc_base = get_libgcc(march_base)
    libgcc_rvc = get_libgcc(march_rvc)

    # 1. Build CoreMark S1 (10-iter) in both non-RVC and RVC
    print("[S3B-M1 CODESIZE] Compiling CoreMark S1 (10-iter) non-RVC vs RVC...", flush=True)
    cm_base_elf = build_coremark_variant(tc, march_base, libgcc_base, "s1_10_norvc", 10, expect_rvc=False)
    cm_rvc_elf = build_coremark_variant(tc, march_rvc, libgcc_rvc, "s1_10_rvc", 10, expect_rvc=True)
    cm_base_text = get_text_size_bytes(cm_base_elf)
    cm_rvc_text = get_text_size_bytes(cm_rvc_elf)
    cm_red_pct = 100.0 * (cm_base_text - cm_rvc_text) / cm_base_text
    print(f"  CoreMark .text: non-RVC={cm_base_text}B -> RVC={cm_rvc_text}B (reduction={cm_red_pct:.2f}%)", flush=True)

    # 2. Build all 19 Embench-IoT kernels in both non-RVC and RVC
    benches = b25.discover_embench_benchmarks()
    print(f"[S3B-M1 CODESIZE] Compiling all {len(benches)} Embench-IoT kernels non-RVC vs RVC...", flush=True)
    emb_sizes: dict[str, dict[str, Any]] = {}
    rvc_emb_elfs: dict[str, Path] = {}
    tot_base = 0
    tot_rvc = 0
    ratios: list[float] = []
    for b in benches:
        e_base = build_embench_variant(tc, b, march_base, libgcc_base, "norvc", expect_rvc=False)
        e_rvc = build_embench_variant(tc, b, march_rvc, libgcc_rvc, "rvc", expect_rvc=True)
        rvc_emb_elfs[b] = e_rvc
        sb = get_text_size_bytes(e_base)
        sr = get_text_size_bytes(e_rvc)
        red = 100.0 * (sb - sr) / sb
        tot_base += sb
        tot_rvc += sr
        ratios.append(sr / sb)
        emb_sizes[b] = {
            "non_rvc_text_bytes": sb,
            "rvc_text_bytes": sr,
            "reduction_bytes": sb - sr,
            "reduction_pct": round(red, 2),
        }
        print(f"  {b:18s}: {sb:6d}B -> {sr:6d}B ({red:5.2f}%)", flush=True)

    agg_emb_red_pct = 100.0 * (tot_base - tot_rvc) / tot_base
    geomean_ratio = math.exp(sum(math.log(r) for r in ratios) / len(ratios))
    geomean_emb_red_pct = 100.0 * (1.0 - geomean_ratio)
    print(
        f"  Embench-IoT ({len(benches)}/19) aggregate .text: {tot_base}B -> {tot_rvc}B "
        f"(agg reduction={agg_emb_red_pct:.2f}%, geomean reduction={geomean_emb_red_pct:.2f}%)",
        flush=True,
    )

    # 3. Build Vfursoy_s1_soc benchmark runner and execute CoreMark S1 (10-iter) non-RVC & RVC
    jobs = get_build_jobs()
    s1_exe = b25.ensure_s1_soc_bin(jobs=jobs)

    print("\n[S3B-M1 COREMARK] Running CoreMark S1 10-iter (non-RVC baseline)...", flush=True)
    tb_base = b25.run_tb(s1_exe, cm_base_elf, max_cycles=15_000_000, stream_stderr=False)
    cm_base_res = b25.parse_and_verify_coremark(tb_base, expected_contexts=1, expected_iters=10)
    print(
        f"  [PASS] CoreMark non-RVC: {cm_base_res['coremark_per_mhz']:.4f} CM/MHz, "
        f"IPC={cm_base_res['ipc']:.4f}, cycles={cm_base_res['cycles']:,}, "
        f"instret={cm_base_res['instret']:,}, cpi_errs={cm_base_res['cpi_conservation_errors']}",
        flush=True,
    )

    print("[S3B-M1 COREMARK] Running CoreMark S1 10-iter (RVC -march=rv64imafdc_zba_zbb)...", flush=True)
    tb_rvc = b25.run_tb(s1_exe, cm_rvc_elf, max_cycles=15_000_000, stream_stderr=False)
    cm_rvc_res = b25.parse_and_verify_coremark(tb_rvc, expected_contexts=1, expected_iters=10)
    print(
        f"  [PASS] CoreMark RVC:     {cm_rvc_res['coremark_per_mhz']:.4f} CM/MHz, "
        f"IPC={cm_rvc_res['ipc']:.4f}, cycles={cm_rvc_res['cycles']:,}, "
        f"instret={cm_rvc_res['instret']:,}, cpi_errs={cm_rvc_res['cpi_conservation_errors']}",
        flush=True,
    )

    # 4. Run 5 representative RVC Embench-IoT kernels on fursoy_s1_soc to verify end-to-end execution
    emb_smoke = ["aha-mont64", "crc32", "edn", "tarfind", "xgboost"]
    emb_exec_res: dict[str, Any] = {}
    print(f"\n[S3B-M1 EMBENCH-RVC] Executing {len(emb_smoke)} RVC Embench-IoT binaries on fursoy_s1_soc...", flush=True)
    for b in emb_smoke:
        _, r = b25.run_single_embench(s1_exe, rvc_emb_elfs[b], b, baseline_ms=1.0, gsf=1, max_cycles=30_000_000)
        emb_exec_res[b] = r
        print(
            f"  [PASS] {b:14s}: cycles={r['cycles']:,} instret={r['instret']:,} "
            f"IPC={r['ipc']:.4f} cpi_errs={r['cpi_conservation_errors']}",
            flush=True,
        )

    combined_base = tot_base + cm_base_text
    combined_rvc = tot_rvc + cm_rvc_text
    combined_red_pct = 100.0 * (combined_base - combined_rvc) / combined_base
    # Frozen slice3-v1.md §5 S3B-M1 gate: Embench/Linux .text code-size reduction >= 20%.
    # Verify both Embench-IoT (19/19) aggregate and combined Embench+CoreMark aggregate >= 20%
    # while reporting CoreMark (-O3 -funroll-loops) standalone reduction transparently.
    codesize_gate_pass = (agg_emb_red_pct >= 20.0) and (combined_red_pct >= 20.0)
    cpi_ok = (
        cm_base_res["cpi_conservation_errors"] == 0
        and cm_rvc_res["cpi_conservation_errors"] == 0
        and all(v["cpi_conservation_errors"] == 0 for v in emb_exec_res.values())
    )
    overall_pass = codesize_gate_pass and cpi_ok

    report = {
        "milestone": "S3B-M1",
        "status": "pass" if overall_pass else "fail",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "compiler": tc["cc_version"],
        "non_rvc_march": march_base,
        "rvc_march": march_rvc,
        "codesize_gate_min_pct": 20.0,
        "codesize_gate_rule": "Embench-IoT (19/19) aggregate >= 20% and combined Embench+CoreMark aggregate >= 20% (per frozen slice3-v1.md §5)",
        "codesize_gate_pass": codesize_gate_pass,
        "combined_embench_coremark_codesize": {
            "non_rvc_text_bytes": combined_base,
            "rvc_text_bytes": combined_rvc,
            "reduction_bytes": combined_base - combined_rvc,
            "reduction_pct": round(combined_red_pct, 2),
        },
        "coremark_text_codesize": {
            "non_rvc_text_bytes": cm_base_text,
            "rvc_text_bytes": cm_rvc_text,
            "reduction_bytes": cm_base_text - cm_rvc_text,
            "reduction_pct": round(cm_red_pct, 2),
        },
        "embench_text_codesize": {
            "benchmarks_count": len(benches),
            "aggregate_non_rvc_text_bytes": tot_base,
            "aggregate_rvc_text_bytes": tot_rvc,
            "aggregate_reduction_bytes": tot_base - tot_rvc,
            "aggregate_reduction_pct": round(agg_emb_red_pct, 2),
            "geomean_reduction_pct": round(geomean_emb_red_pct, 2),
            "per_benchmark": emb_sizes,
        },
        "coremark_s1_10iter_non_rvc": cm_base_res,
        "coremark_s1_10iter_rvc": cm_rvc_res,
        "embench_rvc_execution_smoke": emb_exec_res,
        "elapsed_s": round(time.time() - t0, 2),
    }
    REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"\n[S3B-M1 CODESIZE+COREMARK] {'PASS' if overall_pass else 'FAIL'} -> {REPORT_PATH.relative_to(ROOT)} ({report['elapsed_s']}s)")
    return 0 if overall_pass else 1


if __name__ == "__main__":
    sys.exit(main())
