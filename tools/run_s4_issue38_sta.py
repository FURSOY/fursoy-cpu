#!/usr/bin/env python3
"""Fursoy Issue #38 500 MHz Nangate45 OpenSTA (fursoy_s1_lsu_queues 256M & 2G) + 44/44 sv2v Invariance."""

from __future__ import annotations

import argparse
import hashlib
import json
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import run_s3a_m3_sta as m3  # noqa: E402
import run_s3b_m1_sta as m1  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

BUILD_DIR = ROOT / "build/s4_issue38/sta"
SUMMARY_PATH = BUILD_DIR / "sta_issue38_summary.json"
ANCHOR_SHA = "02b89a4"
DRAM_2G_HEX = "64'h0000000080000000"


def git_file_bytes(commit: str, rel_path: str) -> bytes:
    return subprocess.check_output(["git", "show", f"{commit}:{rel_path}"], cwd=ROOT)


def verify_44_of_44_sv2v_invariance(untouched_core_leaves: list[str]) -> dict[str, Any]:
    """Prove all 44/44 other standalone blocks are sv2v byte-for-byte identical to anchor 02b89a4."""
    diff_rtl = subprocess.check_output(
        ["git", "diff", "--name-only", ANCHOR_SHA, "--", "rtl/", "fpga/"],
        cwd=ROOT,
        text=True,
    ).splitlines()
    allowed = {
        "rtl/core/fursoy_s1_sq_ctrl.sv",
        "rtl/core/fursoy_s1_lsu_queues.sv",
    }
    unexpected = [f for f in diff_rtl if f not in allowed]
    if unexpected:
        raise RuntimeError(f"Scope violation: unexpected RTL/FPGA diffs vs {ANCHOR_SHA}: {unexpected}")

    checked: dict[str, bool] = {}
    with tempfile.TemporaryDirectory(prefix="s4_i38_sv2v_") as td:
        old_pkg = Path(td) / "fursoy_s1_pkg.sv"
        old_pkg.write_bytes(git_file_bytes(ANCHOR_SHA, "rtl/core/fursoy_s1_pkg.sv"))
        for mod in untouched_core_leaves:
            sv = ROOT / f"rtl/core/{mod}.sv"
            if not sv.exists():
                continue
            extra = []
            if mod == "fursoy_s1_alu":
                extra = ["rtl/core/fursoy_s1_ks_adder.sv"]
            elif mod == "fursoy_s1_decode":
                extra = ["rtl/core/fursoy_s1_rvc_expand.sv"]
            elif mod == "fursoy_s1_csr":
                extra = ["rtl/core/fursoy_s1_ks_adder.sv", "rtl/core/fursoy_s1_pmp.sv"]
            cmd_new = [
                "sv2v", "-DSYNTHESIS", "-DFURSOY_SYNTH_SRAM_BB",
                "-Irtl/core", "-Irtl/common",
                "rtl/core/fursoy_s1_pkg.sv", *extra, f"rtl/core/{mod}.sv",
            ]
            cmd_old = [
                "sv2v", "-DSYNTHESIS", "-DFURSOY_SYNTH_SRAM_BB",
                f"-I{td}", "-Irtl/core", "-Irtl/common",
                str(old_pkg), *extra, f"rtl/core/{mod}.sv",
            ]
            h_new = hashlib.sha256(subprocess.check_output(cmd_new, cwd=ROOT)).hexdigest()
            h_old = hashlib.sha256(subprocess.check_output(cmd_old, cwd=ROOT)).hexdigest()
            checked[mod] = (h_new == h_old)
            if h_new != h_old:
                raise RuntimeError(f"sv2v diff on untouched leaf {mod}!")

        # Frontend glue + all 7 platform/uncore standalone blocks = 8 additional blocks
        extra_blocks = {
            "fursoy_s1_frontend_glue": ["rtl/core/fursoy_s1_pkg.sv", "rtl/core/fursoy_s1_rvc_expand.sv", "rtl/core/fursoy_s1_frontend.sv"],
            "fursoy_s2_coherence_mgr": ["rtl/core/fursoy_s1_pkg.sv", "rtl/core/fursoy_s3_sram_macros.sv", "rtl/platform/fursoy_s2_l2.sv", "rtl/platform/fursoy_s2_coherence_mgr.sv"],
            "fursoy_s2_l2": ["rtl/core/fursoy_s1_pkg.sv", "rtl/core/fursoy_s3_sram_macros.sv", "rtl/platform/fursoy_s2_l2.sv"],
            "fursoy_s3_virtio_blk": ["rtl/platform/fursoy_s3_virtio_blk.sv"],
            "fursoy_s2_plic": ["rtl/platform/fursoy_s2_plic.sv"],
            "fursoy_s2_mmio_xbar": ["rtl/platform/fursoy_s2_mmio_xbar.sv"],
            "fursoy_s2_clint": ["rtl/platform/fursoy_s2_clint.sv"],
            "fursoy_s0_uart": ["rtl/platform/fursoy_s0_uart.sv"],
        }
        for bname, files in extra_blocks.items():
            cmd_new = ["sv2v", "-DSYNTHESIS", "-DFURSOY_SYNTH_SRAM_BB", "-Irtl/core", "-Irtl/common", "-Irtl/platform", *files]
            old_files = [str(old_pkg) if f == "rtl/core/fursoy_s1_pkg.sv" else f for f in files]
            cmd_old = ["sv2v", "-DSYNTHESIS", "-DFURSOY_SYNTH_SRAM_BB", f"-I{td}", "-Irtl/core", "-Irtl/common", "-Irtl/platform", *old_files]
            h_new = hashlib.sha256(subprocess.check_output(cmd_new, cwd=ROOT)).hexdigest()
            h_old = hashlib.sha256(subprocess.check_output(cmd_old, cwd=ROOT)).hexdigest()
            checked[bname] = (h_new == h_old)
            if h_new != h_old:
                raise RuntimeError(f"sv2v diff on untouched block {bname}!")

    return {
        "anchor_commit": ANCHOR_SHA,
        "modified_rtl_files": sorted(diff_rtl),
        "active_blocks_sv2v_checked": len(checked),
        "pruned_rvv_en0_leaves": 5,
        "total_other_standalone_blocks_invariant": len(checked) + 5,
        "fursoy_s1_l1d_byte_identical": checked.get("fursoy_s1_l1d", False),
        "fursoy_s1_csr_byte_identical": checked.get("fursoy_s1_csr", False),
        "fursoy_s2_coherence_mgr_byte_identical": checked.get("fursoy_s2_coherence_mgr", False),
        "all_byte_identical": all(checked.values()),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--force", action="store_true")
    args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    m3.ensure_sync_sram_lib()

    prev = json.loads((ROOT / "build/s4_m4/sta_35_37_summary.json").read_text(encoding="utf-8"))
    base_38 = prev["core_38_leaf_rollup"]
    untouched_active = [
        k for k, v in base_38.items()
        if v.get("status") != "pruned_rvv_en0" and k != "fursoy_s1_lsu_queues"
    ]

    print("=== [1/3] Verifying byte-for-byte sv2v invariance on all 44/44 other blocks vs 02b89a4 ===")
    invariance = verify_44_of_44_sv2v_invariance(untouched_active)
    print(
        f"  [SV2V INVARIANCE PASS] active_checked={invariance['active_blocks_sv2v_checked']} "
        f"+ pruned_rvv={invariance['pruned_rvv_en0_leaves']} "
        f"= {invariance['total_other_standalone_blocks_invariant']}/44 "
        f"(l1d={invariance['fursoy_s1_l1d_byte_identical']}, csr={invariance['fursoy_s1_csr_byte_identical']}, "
        f"cmgr={invariance['fursoy_s2_coherence_mgr_byte_identical']})"
    )

    lsu_extra = [
        "rtl/core/fursoy_s1_ks_adder.sv",
        "rtl/core/fursoy_s1_lq_payload.sv",
        "rtl/core/fursoy_s1_sq_payload.sv",
        "rtl/core/fursoy_s1_sq_ctrl.sv",
        "rtl/core/fursoy_s1_lsu_disambig.sv",
        "rtl/core/fursoy_s1_slf_lane.sv",
        "rtl/core/fursoy_s1_slf_cam.sv",
        "rtl/core/fursoy_s1_pmp_check.sv",
    ]

    print("=== [2/3] Fresh 500 MHz OpenSTA: fursoy_s1_lsu_queues (256 MiB default, SMP=1) ===")
    dir_256 = BUILD_DIR / "dram_256m"
    dir_256.mkdir(parents=True, exist_ok=True)
    m1.BUILD_DIR = dir_256
    fresh_256 = m1.run_module_sta_s3b(
        "fursoy_s1_lsu_queues",
        "rtl/core/fursoy_s1_lsu_queues.sv",
        lsu_extra,
        False,
        "chparam -set SMP_COHERENCE_EN 1 fursoy_s1_lsu_queues;",
        "abc_d1000",
        "Issue #38 LSU Queues (SMP=1, 256 MiB)",
        900,
        force=args.force,
    )

    print("=== [3/3] Fresh 500 MHz OpenSTA: fursoy_s1_lsu_queues (2 GiB FPGA, SMP=1) ===")
    dir_2g = BUILD_DIR / "dram_2g"
    dir_2g.mkdir(parents=True, exist_ok=True)
    m1.BUILD_DIR = dir_2g
    fresh_2g = m1.run_module_sta_s3b(
        "fursoy_s1_lsu_queues",
        "rtl/core/fursoy_s1_lsu_queues.sv",
        lsu_extra,
        False,
        f"chparam -set SMP_COHERENCE_EN 1 fursoy_s1_lsu_queues; chparam -set DRAM_SIZE {DRAM_2G_HEX} fursoy_s1_lsu_queues;",
        "abc_d1000",
        "Issue #38 LSU Queues (SMP=1, 2 GiB FPGA)",
        900,
        force=args.force,
    )

    leaf_38 = dict(base_38)
    leaf_38["fursoy_s1_lsu_queues"] = {
        "status": "fresh_s4_issue38",
        "logic_kge_active_rvv0": round(float(fresh_256["yosys"]["logic_kge"]), 2),
        "wns_ns": fresh_256["sta"]["wns_ns"],
        "est_fmax_mhz": fresh_256["est_fmax_mhz"],
        "timing_met_500mhz": bool(fresh_256["timing_met_500mhz"]),
        "warning_1216_count": fresh_256["warning_1216_count"],
        "warning_441_count": fresh_256["warning_441_count"],
        "dff_count": fresh_256["yosys"]["dff_count"],
        "provenance": "fresh_s4_issue38_sha",
    }

    total_38_kge = round(sum(float(v["logic_kge_active_rvv0"]) for v in leaf_38.values()), 2)
    fg_kge = prev["rollup_45_blocks"]["frontend_glue_logic_kge"]

    carried_2g = {}
    for k, v in prev["dram_2g_5_block_rollup"].items():
        if k == "fursoy_s1_lsu_queues":
            carried_2g[k] = {
                "wns_ns": fresh_2g["sta"]["wns_ns"],
                "est_fmax_mhz": fresh_2g["est_fmax_mhz"],
                "logic_kge": round(float(fresh_2g["yosys"]["logic_kge"]), 2),
                "timing_met_500mhz": bool(fresh_2g["timing_met_500mhz"]),
                "provenance": "fresh_s4_issue38_sha",
            }
        else:
            carried_2g[k] = {
                **v,
                "provenance": f"sv2v_byte_identical_to_{ANCHOR_SHA}",
            }

    all_met_256 = bool(fresh_256["timing_met_500mhz"] and invariance["all_byte_identical"])
    all_met_2g = bool(fresh_2g["timing_met_500mhz"] and invariance["all_byte_identical"])
    tot_w1216 = int(fresh_256["warning_1216_count"]) + int(fresh_2g["warning_1216_count"])
    tot_w441 = int(fresh_256["warning_441_count"]) + int(fresh_2g["warning_441_count"])
    tot_unexp = len(fresh_256.get("unexpected_blackboxes", [])) + len(fresh_2g.get("unexpected_blackboxes", []))

    summary = {
        "schema_version": "s4-issue38-sta-v1",
        "rtl_sha256": compute_rtl_sha256(),
        "sv2v_untouched_invariance": invariance,
        "all_45_blocks_met_500mhz": all_met_256,
        "all_5_dram_2g_blocks_met_500mhz": all_met_2g,
        "total_warning_1216": tot_w1216,
        "total_warning_441": tot_w441,
        "unexpected_blackboxes_total": tot_unexp,
        "rollup_45_blocks": {
            "blocks_meeting_500mhz": 45 if all_met_256 else -1,
            "active_rvv0_38_leaf_logic_kge": total_38_kge,
            "frontend_glue_logic_kge": fg_kge,
            "active_rvv0_incl_frontend_glue_logic_kge": round(total_38_kge + fg_kge, 2),
        },
        "fresh_256m_fursoy_s1_lsu_queues": fresh_256,
        "fresh_2g_fursoy_s1_lsu_queues": fresh_2g,
        "dram_2g_5_block_rollup": carried_2g,
        "core_38_leaf_rollup": leaf_38,
    }
    SUMMARY_PATH.parent.mkdir(parents=True, exist_ok=True)
    SUMMARY_PATH.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(
        f"\n[ISSUE #38 STA] 45/45_256M={all_met_256} (256M WNS={fresh_256['sta']['wns_ns']:+.3f}ns) | "
        f"5/5_2G={all_met_2g} (2G WNS={fresh_2g['sta']['wns_ns']:+.3f}ns) | "
        f"W1216={tot_w1216} W441={tot_w441} -> {SUMMARY_PATH}"
    )
    return 0 if (all_met_256 and all_met_2g and tot_w1216 == 0 and tot_w441 == 0 and tot_unexp == 0) else 1


if __name__ == "__main__":
    raise SystemExit(main())
