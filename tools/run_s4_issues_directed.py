#!/usr/bin/env python3
"""Fursoy Post-S4-M2 Directed Regression Runner for Issues #9, #10, #12, #14, #24.

Compiles and runs all 4 directed bare-metal ELF suites on fursoy_s2_soc (NUM_HARTS=2)
with full 100%-cycle S2SwmrScoreboard verification.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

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

LINK_LD = ROOT / "software/baremetal/s2_link.ld"
TB_CPP = ROOT / "verification/s2_m2_tb.cpp"
BUILD_DIR = ROOT / "build/s4_m2_issues_directed"

SUITES: list[dict[str, Any]] = [
    {
        "name": "issue12_mmio_fp",
        "issue": "#12",
        "src": ROOT / "software/baremetal/s4_issue12_mmio_fp.S",
        "march": "rv64imafdc_zicsr_zifencei",
        "mabi": "lp64d",
        "max_cycles": 200000,
        "required_tags": [
            "[ISSUE12_PHASE_A_INIT_FPRF0_PASS]",
            "[ISSUE12_PHASE_B_RECYCLED_FPRF0_PASS]",
            "[ALL_PASS]",
        ],
        "fail_tag": "[FAIL_ISSUE12]",
        "active_harts": 1,
    },
    {
        "name": "issue10_hpm_ser",
        "issue": "#10",
        "src": ROOT / "software/baremetal/s4_issue10_hpm_ser.S",
        "march": "rv64imac_zicsr_zifencei",
        "mabi": "lp64",
        "max_cycles": 100000,
        "required_tags": [
            "[ISSUE10_HPM_SER_PASS]",
            "[ALL_PASS]",
        ],
        "fail_tag": "[FAIL_ISSUE10]",
        "active_harts": 1,
    },
    {
        "name": "issue24_fence_sv39",
        "issue": "#24",
        "src": ROOT / "software/baremetal/s4_issue24_fence_sv39.S",
        "march": "rv64imac_zicsr_zifencei",
        "mabi": "lp64",
        "max_cycles": 300000,
        "required_tags": [
            "[ISSUE24_VA0_UNMAPPED_SM_PASS]",
            "[ISSUE24_VA0_UNMAPPED_UM_PASS]",
            "[ISSUE24_VA0_CANARY_SM_UM_PASS]",
            "[ALL_PASS]",
        ],
        "fail_tag": "[FAIL_H0_ISSUE24]",
        "active_harts": 1,
    },
    {
        "name": "issue9_14_smp",
        "issue": "#9+#14",
        "src": ROOT / "software/baremetal/s4_issue9_14_smp.S",
        "march": "rv64imac_zicsr_zifencei",
        "mabi": "lp64",
        "max_cycles": 2000000,
        "required_tags": [
            "[ISSUE9_LRSC_DIRTY_EVICT_PASS]",
            "[ISSUE9_CORR_DIRTY_EVICT_PASS]",
            "[ISSUE14_LRSC_MSHR_DRAIN_PASS]",
            "[ISSUE14_CORR_MSHR_DRAIN_PASS]",
            "[ALL_PASS]",
        ],
        "fail_tag": "[FAIL_H0_ISSUE9_14]",
        "active_harts": 2,
    },
]


def main() -> int:
    ap = argparse.ArgumentParser(description="Run Post-S4-M2 directed tests for Issues #9, #10, #12, #14, #24")
    ap.add_argument("--only", type=str, default="", help="Comma-separated subset of suite names")
    ap.add_argument("--out", type=Path, default=BUILD_DIR / "directed_report.json")
    args = ap.parse_args()

    t0 = time.monotonic()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    rtl_sha = compute_rtl_sha256()

    only_set = {s.strip() for s in args.only.split(",") if s.strip()} if args.only else None
    selected = [s for s in SUITES if only_set is None or s["name"] in only_set]

    jobs = get_build_jobs()
    threads = get_verilator_threads()
    soc_mdir, soc_lib, global_objs, soc_s, rebuilt = ensure_soc_lib(
        2, jobs=jobs, threads=threads, log_path=BUILD_DIR / "build.log"
    )
    sim_bin, link_s = link_verilator_tb(
        2, TB_CPP, soc_mdir, soc_lib, global_objs,
        BUILD_DIR / f"Vs4_issues_n2_t{threads}", threads,
        extra_include_dirs=[ROOT / "verification"],
    )

    results: dict[str, Any] = {}
    all_pass = True

    for suite in selected:
        name = suite["name"]
        elf_path = BUILD_DIR / f"{name}.elf"
        gcc_cmd = [
            "riscv64-unknown-elf-gcc",
            "-O2",
            f"-march={suite['march']}",
            f"-mabi={suite['mabi']}",
            "-mcmodel=medany",
            "-mno-relax",
            "-nostdlib",
            "-nostartfiles",
            "-Wl,--no-relax",
            "-Wl,--build-id=none",
            "-T", str(LINK_LD),
            str(suite["src"]),
            "-o", str(elf_path),
        ]
        rc, out = run_cmd(gcc_cmd)
        if rc != 0:
            raise RuntimeError(f"GCC failed for {name}:\n{out}")

        print(f"\n=== [{suite['issue']}] Running {name} (max_cycles={suite['max_cycles']:,}) ===", flush=True)
        ts0 = time.monotonic()
        rc, sim_out = run_cmd([str(sim_bin), str(elf_path), str(suite["max_cycles"])])
        sim_s = round(time.monotonic() - ts0, 2)
        (BUILD_DIR / f"{name}.log").write_text(sim_out, encoding="utf-8")

        for line in sim_out.splitlines():
            if line.startswith("[UART]") or "ASSERTION" in line or "FATAL" in line:
                print(f"  {line}", flush=True)

        json_start = sim_out.rfind('{\n  "status":')
        tb_data = json.loads(sim_out[json_start:]) if json_start != -1 else {"status": "fail"}

        tags_seen = {tag: (tag in sim_out) for tag in suite["required_tags"]}
        tags_ok = all(tags_seen.values()) and (suite["fail_tag"] not in sim_out)
        sb_ok = (
            tb_data.get("sb_ok") is True
            and tb_data.get("swmr_violations") == 0
            and tb_data.get("metadata_violations") == 0
            and tb_data.get("inclusion_violations") == 0
            and tb_data.get("data_coherence_violations") == 0
            and int(tb_data.get("cycles", 0)) > 0
            and tb_data.get("sb_cycle_checks") == tb_data.get("cycles")
        )
        fatal_hit = ("ASSERTION FAILED" in sim_out) or ("%Error" in sim_out) or ("$fatal" in sim_out)
        commits = tb_data.get("per_hart_commits", [])
        harts_ok = (len(commits) == 2) and all(int(commits[h]) > 50 for h in range(suite["active_harts"]))
        passed = tags_ok and sb_ok and harts_ok and not fatal_hit

        results[name] = {
            "issue": suite["issue"],
            "status": "PASS" if passed else "FAIL",
            "cycles": tb_data.get("cycles"),
            "max_cycles": suite["max_cycles"],
            "tags_seen": tags_seen,
            "tags_ok": tags_ok,
            "sb_ok": sb_ok,
            "swmr_violations": tb_data.get("swmr_violations"),
            "metadata_violations": tb_data.get("metadata_violations"),
            "inclusion_violations": tb_data.get("inclusion_violations"),
            "data_coherence_violations": tb_data.get("data_coherence_violations"),
            "sb_cycle_checks": tb_data.get("sb_cycle_checks"),
            "per_hart_commits": commits,
            "fatal_hit": fatal_hit,
            "sim_seconds": sim_s,
        }
        print(
            f"  [RESULT] {name:20s} | {results[name]['status']} | cycles={results[name]['cycles']} "
            f"| sb_ok={sb_ok} | commits={commits} | {sim_s}s",
            flush=True,
        )
        if not passed:
            all_pass = False

    report = {
        "schema_version": "fursoy.s4_m2.issues_directed.v1",
        "status": "PASS" if all_pass else "FAIL",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": rtl_sha,
        "suites": results,
        "elapsed_seconds": round(time.monotonic() - t0, 2),
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"\n[S4-ISSUES-DIRECTED] OVERALL={report['status']} -> {args.out}", flush=True)
    return 0 if all_pass else 1


if __name__ == "__main__":
    raise SystemExit(main())
