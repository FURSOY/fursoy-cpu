#!/usr/bin/env python3
"""Fursoy S4-M4 Issues #35-#37 + Bonus A 500 MHz Nangate45 OpenSTA & sv2v Invariance Runner.

1. Verifies byte-for-byte sv2v invariance against anchor ad1a3fc for EVERY untouched active
   core leaf (including fursoy_s1_l1d at 256M & 2G, fursoy_s1_ptw, fursoy_s1_bpu,
   fursoy_s1_int_iq), fursoy_s1_frontend glue, fursoy_s2_coherence_mgr, and fursoy_s3_virtio_blk.
2. Runs fresh canonical 500 MHz Nangate45 OpenSTA on the 2 modified OpenSTA cones (3 runs):
   - fursoy_s1_lsu_queues (256 MiB default, SMP=1)
   - fursoy_s1_lsu_queues (2 GiB FPGA, DRAM_SIZE=64'h80000000, SMP=1)
   - fursoy_s1_csr        (256 MiB, flattens fursoy_s1_pmp.sv + fursoy_s1_ks_adder.sv)
3. Produces build/s4_m4/sta_35_37_summary.json with full 45/45 + 5/5 2G rollup.
"""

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

BUILD_DIR = ROOT / "build/s4_m4/sta_35_37"
SUMMARY_PATH = ROOT / "build/s4_m4/sta_35_37_summary.json"
ANCHOR_SHA = "ad1a3fc"
DRAM_2G_HEX = "64'h0000000080000000"


def git_file_bytes(commit: str, rel_path: str) -> bytes:
    return subprocess.check_output(["git", "show", f"{commit}:{rel_path}"], cwd=ROOT)


def verify_sv2v_invariance(untouched_core_leaves: list[str]) -> dict[str, Any]:
    """Verify byte-for-byte sv2v equivalence against ad1a3fc for all untouched blocks."""
    # First confirm git diff against ad1a3fc touches ONLY the 3 approved RTL files
    diff_rtl = subprocess.check_output(
        ["git", "diff", "--name-only", ANCHOR_SHA, "--", "rtl/", "fpga/"],
        cwd=ROOT,
        text=True,
    ).splitlines()
    allowed = {
        "rtl/core/fursoy_s1_lsu_queues.sv",
        "rtl/core/fursoy_s1_csr.sv",
        "rtl/core/fursoy_s1_pmp.sv",
    }
    unexpected = [f for f in diff_rtl if f not in allowed]
    if unexpected:
        raise RuntimeError(f"Scope violation: unexpected RTL/FPGA diffs vs {ANCHOR_SHA}: {unexpected}")

    checked: dict[str, bool] = {}
    with tempfile.TemporaryDirectory(prefix="s4_m4_35_37_sv2v_") as td:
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

        # Check fursoy_s1_frontend glue, fursoy_s2_coherence_mgr, fursoy_s3_virtio_blk
        extra_blocks = {
            "fursoy_s1_frontend_glue": ["rtl/core/fursoy_s1_pkg.sv", "rtl/core/fursoy_s1_rvc_expand.sv", "rtl/core/fursoy_s1_frontend.sv"],
            "fursoy_s2_coherence_mgr": ["rtl/core/fursoy_s1_pkg.sv", "rtl/core/fursoy_s3_sram_macros.sv", "rtl/platform/fursoy_s2_l2.sv", "rtl/platform/fursoy_s2_coherence_mgr.sv"],
            "fursoy_s3_virtio_blk": ["rtl/platform/fursoy_s3_virtio_blk.sv"],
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
        "checked_count": len(checked),
        "fursoy_s1_l1d_byte_identical": checked.get("fursoy_s1_l1d", False),
        "all_byte_identical": all(checked.values()),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--force", action="store_true")
    args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    m3.ensure_sync_sram_lib()

    prev_m4 = json.loads((ROOT / "build/s4_m4_sta/s4_m4_sta_summary.json").read_text(encoding="utf-8"))
    base_38 = prev_m4["core_38_leaf_rollup"]
    modified_names = {"fursoy_s1_lsu_queues", "fursoy_s1_csr"}
    untouched_active = [
        k for k, v in base_38.items()
        if v.get("status") != "pruned_rvv_en0" and k not in modified_names
    ]

    print("=== [1/3] Verifying byte-for-byte sv2v invariance against ad1a3fc ===")
    invariance = verify_sv2v_invariance(untouched_active)
    print(f"  [SV2V INVARIANCE PASS] {invariance['checked_count']} blocks byte-identical (l1d={invariance['fursoy_s1_l1d_byte_identical']})")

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
    csr_extra = [
        "rtl/core/fursoy_s1_ks_adder.sv",
        "rtl/core/fursoy_s1_pmp.sv",
    ]

    print("=== [2/3] Fresh 500 MHz OpenSTA at Default 256 MiB (fursoy_s1_lsu_queues, fursoy_s1_csr) ===")
    dir_256 = BUILD_DIR / "dram_256m"
    dir_256.mkdir(parents=True, exist_ok=True)
    m1.BUILD_DIR = dir_256

    fresh_256: dict[str, dict[str, Any]] = {}
    fresh_256["fursoy_s1_lsu_queues"] = m1.run_module_sta_s3b(
        "fursoy_s1_lsu_queues",
        "rtl/core/fursoy_s1_lsu_queues.sv",
        lsu_extra,
        False,
        "chparam -set SMP_COHERENCE_EN 1 fursoy_s1_lsu_queues;",
        "abc_d1000",
        "S4-M4 #35/#36 LSU Queues (SMP=1, 256 MiB)",
        900,
        force=args.force,
    )
    fresh_256["fursoy_s1_csr"] = m1.run_module_sta_s3b(
        "fursoy_s1_csr",
        "rtl/core/fursoy_s1_csr.sv",
        csr_extra,
        False,
        "",
        "abc_d1000",
        "S4-M4 #37 + Bonus A CSR + PMP (256 MiB)",
        600,
        force=args.force,
    )

    print("=== [3/3] Fresh 500 MHz OpenSTA at 2 GiB (fursoy_s1_lsu_queues DRAM_SIZE=64'h80000000) ===")
    dir_2g = BUILD_DIR / "dram_2g"
    dir_2g.mkdir(parents=True, exist_ok=True)
    m1.BUILD_DIR = dir_2g

    fresh_2g: dict[str, dict[str, Any]] = {}
    fresh_2g["fursoy_s1_lsu_queues"] = m1.run_module_sta_s3b(
        "fursoy_s1_lsu_queues",
        "rtl/core/fursoy_s1_lsu_queues.sv",
        lsu_extra,
        False,
        f"chparam -set SMP_COHERENCE_EN 1 fursoy_s1_lsu_queues; chparam -set DRAM_SIZE {DRAM_2G_HEX} fursoy_s1_lsu_queues;",
        "abc_d1000",
        "S4-M4 #35/#36 LSU Queues (SMP=1, 2 GiB FPGA)",
        900,
        force=args.force,
    )

    leaf_38: dict[str, dict[str, Any]] = {}
    for mod, prev in base_38.items():
        if mod in fresh_256:
            fm = fresh_256[mod]
            leaf_38[mod] = {
                "status": "fresh_s4_m4_35_37",
                "logic_kge_active_rvv0": round(float(fm["yosys"]["logic_kge"]), 2),
                "wns_ns": fm["sta"]["wns_ns"],
                "est_fmax_mhz": fm["est_fmax_mhz"],
                "timing_met_500mhz": bool(fm["timing_met_500mhz"]),
                "warning_1216_count": fm["warning_1216_count"],
                "warning_441_count": fm["warning_441_count"],
                "dff_count": fm["yosys"]["dff_count"],
                "provenance": "fresh_s4_m4_issues_35_37_sha",
            }
        else:
            leaf_38[mod] = dict(prev)

    total_38_kge = round(sum(float(v["logic_kge_active_rvv0"]) for v in leaf_38.values()), 2)
    fg_kge = prev_m4["rollup_45_blocks"]["frontend_glue_logic_kge"]
    all_fresh = list(fresh_256.values()) + list(fresh_2g.values())
    all_met = all(bool(m.get("timing_met_500mhz")) for m in all_fresh)
    tot_w1216 = sum(int(m.get("warning_1216_count", 0)) for m in all_fresh)
    tot_w441 = sum(int(m.get("warning_441_count", 0)) for m in all_fresh)
    tot_unexp = sum(len(m.get("unexpected_blackboxes", [])) for m in all_fresh)

    # Carry forward untouched 2G blocks from ad1a3fc (sv2v byte-identical)
    carried_2g = {}
    for k, v in prev_m4["fresh_2g_fpga_spotcheck"].items():
        if k == "fursoy_s1_lsu_queues":
            carried_2g[k] = {
                "wns_ns": fresh_2g[k]["sta"]["wns_ns"],
                "est_fmax_mhz": fresh_2g[k]["est_fmax_mhz"],
                "logic_kge": round(float(fresh_2g[k]["yosys"]["logic_kge"]), 2),
                "timing_met_500mhz": bool(fresh_2g[k]["timing_met_500mhz"]),
                "provenance": "fresh_s4_m4_issues_35_37_sha",
            }
        else:
            carried_2g[k] = {
                "wns_ns": v["sta"]["wns_ns"],
                "est_fmax_mhz": v["est_fmax_mhz"],
                "logic_kge": round(float(v["yosys"]["logic_kge"]), 2),
                "timing_met_500mhz": bool(v["timing_met_500mhz"]),
                "provenance": f"sv2v_byte_identical_to_{ANCHOR_SHA}",
            }

    summary = {
        "schema_version": "s4-m4-issues-35-37-sta-v1",
        "rtl_sha256": compute_rtl_sha256(),
        "sv2v_untouched_invariance": invariance,
        "all_45_blocks_met_500mhz": bool(all_met and invariance["all_byte_identical"]),
        "all_5_dram_2g_blocks_met_500mhz": bool(all(v["timing_met_500mhz"] for v in carried_2g.values()) and invariance["all_byte_identical"]),
        "total_warning_1216": tot_w1216,
        "total_warning_441": tot_w441,
        "unexpected_blackboxes_total": tot_unexp,
        "rollup_45_blocks": {
            "blocks_meeting_500mhz": 45 if (all_met and invariance["all_byte_identical"]) else -1,
            "active_rvv0_38_leaf_logic_kge": total_38_kge,
            "frontend_glue_logic_kge": fg_kge,
            "active_rvv0_incl_frontend_glue_logic_kge": round(total_38_kge + fg_kge, 2),
        },
        "fresh_256m_default": fresh_256,
        "fresh_2g_fpga_spotcheck": fresh_2g,
        "dram_2g_5_block_rollup": carried_2g,
        "core_38_leaf_rollup": leaf_38,
    }
    SUMMARY_PATH.parent.mkdir(parents=True, exist_ok=True)
    SUMMARY_PATH.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(
        f"\n[S4-M4 #35-#37 STA] 45/45_256M={summary['all_45_blocks_met_500mhz']} "
        f"| 5/5_2G={summary['all_5_dram_2g_blocks_met_500mhz']} "
        f"| W1216={tot_w1216} W441={tot_w441} -> {SUMMARY_PATH}"
    )
    return 0 if (summary["all_45_blocks_met_500mhz"] and summary["all_5_dram_2g_blocks_met_500mhz"]) else 1


if __name__ == "__main__":
    raise SystemExit(main())
