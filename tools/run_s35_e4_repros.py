#!/usr/bin/env python3
"""Fursoy Slice-3.5 Port-1 Buffer Recovery Verilator Test & 50k-Cycle Diff Fuzz Runner.

Compiles `rtl/core/fursoy_s1_port1_buffers.sv` with Verilator (`--assert -Wall`) against
`tb/s35_e4_port1_buffers_tb.cpp` (independent C++ golden-reference model) and executes:
  - repro4a (bubble-compact):   mul_q & alu1_q bubble freeze on recover_valid_i=1, pop=0
  - repro4b (pop-recover-race): mul_q & alu1_q squashed q[1] resurrection on recover_valid_i=1, pop=1
  - repro4c (idle-occupancy):   p1_buf_idle_o false-1 when surviving entry sits in q[1]/q[2]
  - repro4d (squashed-head-wb): wb_valid_o firing for squashed head entry during recover_valid_i=1
  - repro4e (push-compact):     surviving q[2] overwritten on recover_valid_i=1, pop=0 + surviving push
  - fuzz_50k:       50,000-cycle golden-reference differential fuzz (0 mismatches allowed)

Returns exit code 0 iff ALL cases pass; non-zero on any failure (RED on untouched f900f9e,
compacting recovery logic).
"""

from __future__ import annotations

import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build" / "s35_e4_repros"
OBJ_DIR = BUILD_DIR / "obj_dir"
SIM_BIN = BUILD_DIR / "s35_e4_sim"
TB_CPP = ROOT / "tb" / "s35_e4_port1_buffers_tb.cpp"
JOBS = os.environ.get("FURSOY_JOBS", "6")
REBUILD = os.environ.get("FURSOY_REBUILD", "1") == "1"


def main() -> int:
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    rtl_sha = compute_rtl_sha256()
    print(f"[INFO] rtl_sha256={rtl_sha}", flush=True)

    if REBUILD or not SIM_BIN.exists():
        cmd = [
            "verilator",
            "--cc", "--exe", "--build",
            "-j", str(JOBS),
            "-Wall", "--assert",
            "-Wno-DECLFILENAME",
            "-O2",
            "--x-assign", "0", "--x-initial", "0",
            f"-I{ROOT / 'rtl' / 'core'}",
            "--top-module", "fursoy_s1_port1_buffers",
            "--Mdir", str(OBJ_DIR),
            "-o", str(SIM_BIN),
            "-CFLAGS", "-O2 -std=c++17",
            str(ROOT / "rtl" / "core" / "fursoy_s1_pkg.sv"),
            str(ROOT / "rtl" / "core" / "fursoy_s1_port1_buffers.sv"),
            str(TB_CPP),
        ]
        t0 = time.monotonic()
        print(f"[BUILD] Verilating fursoy_s1_port1_buffers (-Wall --assert -j {JOBS}) ...", flush=True)
        proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, check=False)
        dt = time.monotonic() - t0
        if proc.returncode != 0:
            print(proc.stdout)
            print(proc.stderr, file=sys.stderr)
            raise RuntimeError(f"Verilator build failed (rc={proc.returncode})")
        print(f"[BUILD] Done in {dt:.2f}s -> {SIM_BIN.relative_to(ROOT)}", flush=True)

    cases = [
        "repro4a_mul_bubble_freeze",
        "repro4a_alu1_bubble_freeze",
        "repro4b_mul_pop_resurrect",
        "repro4b_alu1_pop_resurrect",
        "repro4c_mul_idle_false_high",
        "repro4c_alu1_idle_false_high",
        "repro4d_div_squashed_wb",
        "repro4d_mul_squashed_head_wb",
        "repro4d_alu1_squashed_head_wb",
        "repro4e_mul_q2_overwrite",
        "repro4e_alu1_q2_overwrite",
        "fuzz_50k_golden_diff",
    ]
    passed = 0
    failed = 0
    t0 = time.monotonic()
    for name in cases:
        res = subprocess.run([str(SIM_BIN), "--case", name], cwd=ROOT, capture_output=True, text=True, check=False)
        out = (res.stdout or "").strip()
        err = (res.stderr or "").strip()
        if res.returncode == 0:
            passed += 1
            for ln in out.splitlines():
                if ln.startswith("[E4_CASE]"):
                    print(ln, flush=True)
        else:
            failed += 1
            printed = False
            for ln in out.splitlines():
                if ln.startswith("[E4_CASE]") or "%Fatal" in ln:
                    print(ln, flush=True)
                    printed = True
            if not printed:
                print(f"[E4_CASE] name={name} status=FATAL rc={res.returncode} err={err.splitlines()[0] if err else ''}", flush=True)
            elif err:
                print(f"  stderr: {err.splitlines()[0]}", flush=True)
    dt = time.monotonic() - t0
    print(f"[S35_E4_RUNNER] passed={passed} failed={failed} total={len(cases)} elapsed={dt:.2f}s", flush=True)
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
