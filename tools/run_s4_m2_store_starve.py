#!/usr/bin/env python3
"""Fursoy S4-M2 P0 Regression Runner: 2-Hart SMP Store-Drain Starvation Test.

Compiles software/baremetal/s4_m2_store_starve_test.S and executes it on
fursoy_s2_soc (NUM_HARTS=2) with full 100%-cycle S2SwmrScoreboard verification.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import (  # noqa: E402
    compute_rtl_sha256,
    ensure_soc_lib,
    get_build_jobs,
    get_verilator_threads,
    link_verilator_tb,
    run_cmd,
)

ASM_SRC = ROOT / "software/baremetal/s4_m2_store_starve_test.S"
LINK_LD = ROOT / "software/baremetal/s2_link.ld"
TB_CPP = ROOT / "verification/s2_m2_tb.cpp"
BUILD_DIR = ROOT / "build/s4_m2/store_starve"


def main() -> int:
    ap = argparse.ArgumentParser(description="Run S4-M2 P0 2-Hart Store-Drain Starvation Test")
    ap.add_argument("--max-cycles", type=int, default=200000, help="Bounded simulation cycle timeout")
    ap.add_argument("--out", type=Path, default=BUILD_DIR / "store_starve_result.json")
    args = ap.parse_args()

    t0 = time.monotonic()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    elf_path = BUILD_DIR / "s4_m2_store_starve_test.elf"

    gcc_cmd = [
        "riscv64-unknown-elf-gcc",
        "-O2",
        "-march=rv64imac_zicsr_zifencei",
        "-mabi=lp64",
        "-mcmodel=medany",
        "-mno-relax",
        "-nostdlib",
        "-nostartfiles",
        "-Wl,--no-relax",
        "-Wl,--build-id=none",
        "-T", str(LINK_LD),
        str(ASM_SRC),
        "-o", str(elf_path),
    ]
    rc, out = run_cmd(gcc_cmd)
    if rc != 0:
        raise RuntimeError(f"GCC failed:\n{out}")

    jobs = get_build_jobs()
    threads = get_verilator_threads()
    soc_mdir, soc_lib, global_objs, soc_s, rebuilt = ensure_soc_lib(
        2, jobs=jobs, threads=threads, log_path=BUILD_DIR / "build.log"
    )
    sim_bin, link_s = link_verilator_tb(
        2, TB_CPP, soc_mdir, soc_lib, global_objs,
        BUILD_DIR / f"Vs4_m2_store_starve_n2_t{threads}", threads,
        extra_include_dirs=[ROOT / "verification"],
    )

    t_sim0 = time.monotonic()
    rc, sim_out = run_cmd([str(sim_bin), str(elf_path), str(args.max_cycles)])
    sim_s = round(time.monotonic() - t_sim0, 2)
    (BUILD_DIR / "sim.log").write_text(sim_out, encoding="utf-8")
    print(sim_out, flush=True)

    json_start = sim_out.rfind('{\n  "status":')
    tb_data = json.loads(sim_out[json_start:]) if json_start != -1 else {"status": "fail"}

    required_tags = (
        "[P1_H0_LEAD_FENCE_PASS]",
        "[P2_H1_LEAD_FENCE_PASS]",
        "[P3_NO_FENCE_PINGPONG_PASS]",
        "[P4_LR_POLL_PASS]",
        "[P5_SAME_LINE_BARRIER_PASS]",
        "[P6_SPINLOCK_AMOSWAP_PASS]",
        "[ALL_PASS]",
    )
    tags_seen = {tag: (tag in sim_out) for tag in required_tags}
    tags_ok = all(tags_seen.values()) and ("[FAIL_H" not in sim_out)
    sb_ok = (
        tb_data.get("sb_ok") is True
        and tb_data.get("swmr_violations") == 0
        and tb_data.get("metadata_violations") == 0
        and tb_data.get("inclusion_violations") == 0
        and tb_data.get("data_coherence_violations") == 0
        and int(tb_data.get("cycles", 0)) > 0
        and tb_data.get("sb_cycle_checks") == tb_data.get("cycles")
    )
    timed_out = int(tb_data.get("cycles", 0)) >= args.max_cycles and not tags_seen["[ALL_PASS]"]
    commits = tb_data.get("per_hart_commits", [])
    harts_ok = (len(commits) == 2) and all(int(c) > 200 for c in commits)
    passed = tags_ok and sb_ok and harts_ok and not timed_out

    report = {
        "schema_version": "fursoy.s4_m2.store_starve.v1",
        "status": "pass" if passed else "fail",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "max_cycles": args.max_cycles,
        "cycles": tb_data.get("cycles"),
        "timed_out": timed_out,
        "tags_seen": tags_seen,
        "tags_ok": tags_ok,
        "sb_ok": sb_ok,
        "swmr_violations": tb_data.get("swmr_violations"),
        "metadata_violations": tb_data.get("metadata_violations"),
        "inclusion_violations": tb_data.get("inclusion_violations"),
        "data_coherence_violations": tb_data.get("data_coherence_violations"),
        "sb_cycle_checks": tb_data.get("sb_cycle_checks"),
        "per_hart_commits": commits,
        "sim_seconds": sim_s,
        "elapsed_seconds": round(time.monotonic() - t0, 2),
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(
        f"[S4-M2 STORE-STARVE] status={report['status'].upper()} | cycles={report['cycles']}/{args.max_cycles} "
        f"| timed_out={timed_out} | tags_ok={tags_ok} | sb_ok={sb_ok} | commits={commits} | {sim_s}s",
        flush=True,
    )
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
