#!/usr/bin/env python3
"""Fursoy Slice-3.5 Milestone S35-M1 Layer 1 (Lint/sv2v) & Layer 2 (SRAM Diff + Shell Bridges) Runner."""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "build" / "s35_m1"
JOBS = os.environ.get("FURSOY_JOBS", "6")


def run(cmd: list[str], cwd: Path = ROOT, label: str = "") -> tuple[int, str, float]:
    t0 = time.monotonic()
    res = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    dt = time.monotonic() - t0
    if label:
        print(f"[{label}] rc={res.returncode} ({dt:.2f}s)")
    if res.returncode != 0:
        print(res.stdout[-4000:])
    return res.returncode, res.stdout, dt


def compute_fpga_rtl_sha256() -> str:
    h = hashlib.sha256()
    for p in sorted((ROOT / "fpga" / "rtl").glob("*.sv")):
        rel = str(p.relative_to(ROOT)).replace("\\", "/")
        h.update(rel.encode() + b"\0" + p.read_bytes() + b"\0")
    return h.hexdigest()


def main() -> int:
    BUILD.mkdir(parents=True, exist_ok=True)
    out: dict = {
        "milestone": "S35-M1",
        "generated_utc": datetime.now(timezone.utc).isoformat(),
        "fpga_rtl_sha256": compute_fpga_rtl_sha256(),
        "layer1": {},
        "layer2": {},
    }

    # =========================================================================
    # Layer 1: Dual-mode Verilator Lint (N=1, N=2; shadow & -DSYNTHESIS) + sv2v
    # =========================================================================
    lint_cases = [
        ("n1_shadow", 1, False),
        ("n2_shadow", 2, False),
        ("n1_synthesis", 1, True),
        ("n2_synthesis", 2, True),
    ]
    for name, nh, synth in lint_cases:
        cmd = [
            "verilator", "--lint-only", "-Wall", "--assert", "-Wno-DECLFILENAME",
            f"-I{ROOT / 'rtl/core'}", f"-I{ROOT / 'rtl/platform'}", f"-I{ROOT / 'fpga/rtl'}",
            "-DFURSOY_S3_SRAM_MACROS_SV", "-DFURSOY_SYNTH_SRAM_BB",
            f"-GNUM_HARTS={nh}", "--top-module", "fursoy_fpga_soc_shell",
        ]
        if synth:
            cmd.append("-DSYNTHESIS")
            cmd.append(str(ROOT / "fpga/rtl/verilator_synth_lint.vlt"))
        cmd.extend([
            str(ROOT / "fpga/rtl/fursoy_s3_sram_macros_fpga.sv"),
            str(ROOT / "fpga/rtl/fursoy_fpga_soc_shell.sv"),
        ])
        rc, log, dt = run(cmd, label=f"L1:{name}")
        out["layer1"][name] = {"pass": rc == 0, "rc": rc, "seconds": round(dt, 2)}
        if rc != 0:
            return 1

    # sv2v dry-run keeping fursoy_s3_sram_macros_fpga.sv outside sv2v
    sv2v_out = BUILD / "fursoy_fpga_soc_shell_sv2v.v"
    t0 = time.monotonic()
    sv_res = subprocess.run(
        [
            "sv2v", "-DSYNTHESIS", "-DFURSOY_SYNTH_SRAM_BB",
            f"-I{ROOT / 'rtl/core'}", f"-I{ROOT / 'rtl/platform'}", f"-I{ROOT / 'fpga/rtl'}",
            str(ROOT / "fpga/rtl/fursoy_fpga_soc_shell.sv"),
        ],
        cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    dt_sv2v = time.monotonic() - t0
    sv2v_out.write_text(sv_res.stdout, encoding="utf-8")
    print(f"[L1:sv2v] rc={sv_res.returncode} ({dt_sv2v:.2f}s) bytes={len(sv_res.stdout)}")
    if sv_res.returncode != 0:
        print(sv_res.stderr[-2000:])
        return 1
    out["layer1"]["sv2v_dry_run"] = {
        "pass": True,
        "rc": 0,
        "seconds": round(dt_sv2v, 2),
        "output_bytes": len(sv_res.stdout),
    }

    # =========================================================================
    # Layer 2A: 13/13 SRAM Differential Equivalence (Vref_sram vs Vfpga_sram)
    # =========================================================================
    sram_dir = BUILD / "sram_diff"
    sram_dir.mkdir(parents=True, exist_ok=True)

    rc, _, _ = run([
        "verilator", "--cc", "--prefix", "Vref_sram", "--Mdir", str(sram_dir / "obj_ref"),
        "-Wno-DECLFILENAME", "-Irtl/core",
        "--top-module", "s35_m1_sram_bank_top",
        "rtl/core/fursoy_s3_sram_macros.sv", "verification/s35_m1_sram_bank_top.sv",
    ], label="L2A:verilate_ref")
    if rc != 0:
        return 1

    rc, _, _ = run([
        "verilator", "--cc", "--prefix", "Vfpga_sram", "--Mdir", str(sram_dir / "obj_fpga"),
        "-Wno-DECLFILENAME", "-Ifpga/rtl", "-DFURSOY_S3_SRAM_MACROS_SV", "-DFURSOY_SYNTH_SRAM_BB",
        "--top-module", "s35_m1_sram_bank_top",
        "fpga/rtl/fursoy_s3_sram_macros_fpga.sv", "verification/s35_m1_sram_bank_top.sv",
    ], label="L2A:verilate_fpga")
    if rc != 0:
        return 1

    rc, _, _ = run(["make", f"-j{JOBS}", "-C", str(sram_dir / "obj_ref"), "-f", "Vref_sram.mk", "Vref_sram__ALL.a"], label="L2A:build_ref")
    if rc != 0:
        return 1
    rc, _, _ = run(["make", f"-j{JOBS}", "-C", str(sram_dir / "obj_fpga"), "-f", "Vfpga_sram.mk", "Vfpga_sram__ALL.a"], label="L2A:build_fpga")
    if rc != 0:
        return 1

    # Find Verilator include dir
    vroot = subprocess.check_output(["verilator", "--getenv", "VERILATOR_ROOT"], text=True).strip()
    sram_bin = sram_dir / "s35_m1_sram_diff"
    rc, _, _ = run([
        "g++", "-O2", "-std=c++17",
        f"-I{vroot}/include", f"-I{vroot}/include/vltstd",
        f"-I{sram_dir / 'obj_ref'}", f"-I{sram_dir / 'obj_fpga'}",
        "verification/s35_m1_sram_diff_tb.cpp",
        f"{vroot}/include/verilated.cpp",
        f"{vroot}/include/verilated_threads.cpp",
        str(sram_dir / "obj_ref" / "Vref_sram__ALL.a"),
        str(sram_dir / "obj_fpga" / "Vfpga_sram__ALL.a"),
        "-lpthread", "-o", str(sram_bin),
    ], label="L2A:link")
    if rc != 0:
        return 1

    rc, log, dt = run([str(sram_bin)], label="L2A:run")
    print(log.strip())
    if rc != 0:
        return 1
    m = re.search(r"macros=(\d+) checks_per_macro=(\d+) total_macro_checks=(\d+) rdw_collisions=(\d+) mismatches=(\d+)", log)
    out["layer2"]["sram_diff_13_macros"] = {
        "pass": rc == 0 and m is not None and int(m.group(5)) == 0,
        "macros": int(m.group(1)) if m else 0,
        "checks_per_macro": int(m.group(2)) if m else 0,
        "total_macro_checks": int(m.group(3)) if m else 0,
        "rdw_collisions": int(m.group(4)) if m else 0,
        "mismatches": int(m.group(5)) if m else -1,
        "seconds": round(dt, 2),
    }

    # =========================================================================
    # Layer 2B: FPGA Shell Bridge Unit Tests (DRAM, BLK, XBAR, OCL UART)
    # =========================================================================
    br_dir = BUILD / "shell_bridges"
    br_dir.mkdir(parents=True, exist_ok=True)
    mods = [
        ("fursoy_fpga_dram_axi_bridge", "fpga/rtl/fursoy_fpga_dram_axi_bridge.sv"),
        ("fursoy_fpga_blk_axi_bridge",  "fpga/rtl/fursoy_fpga_blk_axi_bridge.sv"),
        ("fursoy_fpga_axi_xbar_3to1",   "fpga/rtl/fursoy_fpga_axi_xbar_3to1.sv"),
        ("fursoy_fpga_ocl_uart_ctrl",   "fpga/rtl/fursoy_fpga_ocl_uart_ctrl.sv"),
    ]
    inc_flags = [f"-I{vroot}/include", f"-I{vroot}/include/vltstd"]
    archives = []
    for mod, sv in mods:
        mdir = br_dir / f"obj_{mod}"
        rc, _, _ = run([
            "verilator", "--cc", "-Wall", "--assert", "-Wno-DECLFILENAME",
            f"-Ifpga/rtl", "--Mdir", str(mdir), "--top-module", mod, sv,
        ], label=f"L2B:verilate_{mod}")
        if rc != 0:
            return 1
        rc, _, _ = run(["make", f"-j{JOBS}", "-C", str(mdir), "-f", f"V{mod}.mk", f"V{mod}__ALL.a"], label=f"L2B:build_{mod}")
        if rc != 0:
            return 1
        inc_flags.append(f"-I{mdir}")
        archives.append(str(mdir / f"V{mod}__ALL.a"))

    br_bin = br_dir / "s35_m1_shell_bridges"
    rc, _, _ = run([
        "g++", "-O2", "-std=c++17", *inc_flags,
        "verification/s35_m1_shell_bridges_tb.cpp",
        f"{vroot}/include/verilated.cpp",
        f"{vroot}/include/verilated_threads.cpp",
        *archives, "-lpthread", "-o", str(br_bin),
    ], label="L2B:link")
    if rc != 0:
        return 1

    rc, log, dt = run([str(br_bin)], label="L2B:run")
    print(log.strip())
    if rc != 0:
        return 1
    out["layer2"]["shell_bridges"] = {
        "pass": rc == 0 and "total_fails=0" in log,
        "seconds": round(dt, 2),
        "summary_lines": [ln for ln in log.splitlines() if ln.strip()],
    }

    rep_path = BUILD / "s35_m1_units.json"
    rep_path.write_text(json.dumps(out, indent=2) + "\n", encoding="utf-8")
    print(f"[S35-M1 L1+L2 ALL PASS] wrote {rep_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
