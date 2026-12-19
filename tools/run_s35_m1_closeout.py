#!/usr/bin/env python3
"""Fursoy Slice-3.5 Milestone S35-M1 Single-SHA Closeout Rollup Generator.

Aggregates verified L1..L4 evidence into results/s35-m1-closeout.json:
  - Frozen Slice-3 RTL provenance (rtl_sha256 == f4e1ff8f..., core_only_rtl_sha256 == df511b8e...)
  - FPGA RTL SHA-256 (fpga/rtl/*.sv)
  - Layer 1: run_s1_lint + dual-mode N=1/N=2 shadow & -DSYNTHESIS lint + sv2v dry-run
  - Layer 2: 13/13 SRAM differential equivalence + 4 shell bridge unit suites
  - Layer 3: N=1, SMP_COHERENCE_EN=1 coherent VirtIO-blk DMA (S2SwmrScoreboard<1>)
  - Layer 4: Unmodified Linux 6.6.50 + OpenSBI v1.5.1 + Alpine v3.21 1 GiB ext4
             N=2 AXI4-shell boot + -DSYNTHESIS early-boot smoke + host e2fsck/debugfs audit
"""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import subprocess
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s1_rtl_manifest import CORE_RTL, compute_manifest_sha256  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

EXPECTED_FROZEN_RTL_SHA256 = "f4e1ff8f1d943c0870a0c5fd48b710e15afa2867e4dd0ba9d1e7ca441c8f826b"
EXPECTED_CORE_ONLY_SHA256 = "df511b8effd13bb8613e7180d382360c33c657f364e8b12197f1e4120ed2224f"
EXPECTED_CORE_MANIFEST_SHA256 = "e92cb0334644771c22851187895de6a5dc0f3ff2b8b8331ec7917eb1a0ad4bb6"


def compute_core_only_sha256() -> str:
    h = hashlib.sha256()
    for p in sorted(CORE_RTL, key=lambda x: str(x.relative_to(ROOT))):
        h.update(str(p.relative_to(ROOT)).encode("utf-8"))
        h.update(b"\0")
        h.update(p.read_bytes())
        h.update(b"\0")
    return h.hexdigest()


def load_json(p: Path) -> dict[str, Any]:
    if not p.exists():
        raise RuntimeError(f"Missing required S35-M1 artifact: {p}")
    return json.loads(p.read_text(encoding="utf-8"))


def compute_fpga_rtl_sha256() -> str:
    h = hashlib.sha256()
    for p in sorted((ROOT / "fpga" / "rtl").glob("*.sv")):
        rel = str(p.relative_to(ROOT)).replace("\\", "/")
        h.update(rel.encode() + b"\0" + p.read_bytes() + b"\0")
    return h.hexdigest()


def relativize_paths(obj: Any) -> Any:
    prefix = str(ROOT).rstrip("/") + "/"
    if isinstance(obj, dict):
        return {k: relativize_paths(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [relativize_paths(v) for v in obj]
    if isinstance(obj, str) and obj.startswith(prefix):
        return obj[len(prefix):]
    return obj


def main() -> int:
    rtl_sha = compute_rtl_sha256()
    core_sha = compute_core_only_sha256()
    core_manifest_sha = compute_manifest_sha256(CORE_RTL)
    if rtl_sha != EXPECTED_FROZEN_RTL_SHA256:
        raise RuntimeError(f"INVARIANT I35-1 VIOLATION: rtl_sha256={rtl_sha} != {EXPECTED_FROZEN_RTL_SHA256}")
    if core_sha != EXPECTED_CORE_ONLY_SHA256:
        raise RuntimeError(f"INVARIANT I35-1 VIOLATION: core_only_rtl_sha256={core_sha} != {EXPECTED_CORE_ONLY_SHA256}")
    if core_manifest_sha != EXPECTED_CORE_MANIFEST_SHA256:
        raise RuntimeError(f"INVARIANT I35-1 VIOLATION: core_rtl_manifest_sha256={core_manifest_sha} != {EXPECTED_CORE_MANIFEST_SHA256}")

    # Verify zero diff under rtl/ vs baseline b2cd1fc
    diff_rtl = subprocess.check_output(["git", "diff", "b2cd1fc", "--", "rtl/"], cwd=ROOT, text=True)
    if diff_rtl.strip():
        raise RuntimeError(f"INVARIANT I35-1 VIOLATION: non-empty git diff under rtl/!")

    units = load_json(ROOT / "build/s35_m1/s35_m1_units.json")
    n1_dma = load_json(ROOT / "build/s35_m1/n1_dma/s35_m1_n1_dma.json")
    sw = load_json(ROOT / "build/s35_m1/software/s35_m1_software_manifest.json")
    boot = load_json(ROOT / "build/s35_m1/shell_boot/s35_m1_shell_boot.json")
    s1_lint = load_json(ROOT / "build/s35_m1/s1_lint_check.json")

    fpga_sha = compute_fpga_rtl_sha256()
    if units.get("fpga_rtl_sha256") != fpga_sha:
        raise RuntimeError("FPGA RTL SHA mismatch vs s35_m1_units.json!")
    if boot.get("fpga_rtl_sha256") != fpga_sha:
        raise RuntimeError("FPGA RTL SHA mismatch vs s35_m1_shell_boot.json!")
    if n1_dma.get("rtl_sha256") != rtl_sha or boot.get("rtl_sha256") != rtl_sha:
        raise RuntimeError("RTL SHA provenance mismatch across S35-M1 artifacts!")

    l1 = units["layer1"]
    l2 = units["layer2"]
    synth_sm = boot["synthesis_mode_smoke"]
    full_bt = boot["full_n2_alpine_shell_boot"]

    exit_gates = {
        "G1_zero_rtl_edits_i35_1": (rtl_sha == EXPECTED_FROZEN_RTL_SHA256 and core_sha == EXPECTED_CORE_ONLY_SHA256 and len(diff_rtl) == 0),
        "G2_s1_lint_and_dual_mode_shell_lint": bool(
            s1_lint.get("pass")
            and l1["n1_shadow"]["pass"]
            and l1["n2_shadow"]["pass"]
            and l1["n1_synthesis"]["pass"]
            and l1["n2_synthesis"]["pass"]
            and l1["sv2v_dry_run"]["pass"]
        ),
        "G3_sram_13_macros_diff_equiv": bool(
            l2["sram_diff_13_macros"]["pass"]
            and l2["sram_diff_13_macros"]["macros"] == 13
            and l2["sram_diff_13_macros"]["checks_per_macro"] >= 50000
            and l2["sram_diff_13_macros"]["mismatches"] == 0
        ),
        "G4_shell_bridges_unit_suite": bool(l2["shell_bridges"]["pass"]),
        "G5_n1_coh1_virtio_dma_scoreboard": bool(
            n1_dma["status"] == "PASS"
            and n1_dma["num_harts"] == 1
            and n1_dma["smp_coherence_en"] == 1
            and n1_dma["disk_t2_ok"]
            and n1_dma["swmr_violations"] == 0
            and n1_dma["meta_violations"] == 0
            and n1_dma["inclusion_violations"] == 0
            and n1_dma["data_violations"] == 0
        ),
        "G6_unmodified_linux_6_6_50_and_alpine_1gib_ext4": bool(
            sw["linux"]["patches_applied"] == 0
            and sw["linux"]["patch_0001_dropped"]
            and sw["linux"]["vmlinux_rvc"]["rvc"]
            and sw["opensbi"]["unmodified_clean"]
            and sw["alpine"]["image_bytes"] == 1024 * 1024 * 1024
            and sw["alpine"]["swapfile_bytes"] == 256 * 1024 * 1024
            and sw["alpine"]["gcc_present"]
            and sw["alpine"]["openrc_present"]
            and sw["alpine"]["e2fsck_rc"] == 0
        ),
        "G7_synthesis_mode_verilator_early_smoke": bool(
            synth_sm["pass"]
            and synth_sm["saw_opensbi"]
            and synth_sm["saw_linux"]
            and synth_sm["tx_overflow_cnt"] == 0
        ),
        "G8_n2_axi4_shell_alpine_boot_misalign_uart_ext4": bool(
            full_bt["pass"]
            and full_bt["m0_blocked_when_running"]
            and full_bt["pcis_load_beats"] > 0
            and full_bt["pcis_dump_beats"] > 0
            and full_bt["dram_idle"]
            and full_bt["blk_idle"]
            and full_bt["tx_overflow_cnt"] == 0
            and full_bt["dram_err_cnt"] == 0
            and full_bt["blk_err_cnt"] == 0
            and full_bt["required_markers_passed"] == full_bt["required_markers_total"]
            and full_bt["forbidden_errors_count"] == 0
            and full_bt["host_ext4_audit"]["e2fsck_rc"] == 0
            and full_bt["host_ext4_audit"]["exact_match"]
        ),
    }

    all_pass = all(exit_gates.values())
    if not all_pass:
        raise RuntimeError(f"S35-M1 exit gate(s) failed: {exit_gates}")

    closeout = relativize_paths({
        "milestone": "S35-M1",
        "title": "Pre-FPGA Shell, Pure-SV BRAM Wrappers, N=1 COH=1 DMA & Unmodified Linux 6.6.50 + Alpine 1 GiB ext4 N=2 AXI4-Shell Boot",
        "status": "VERIFIED",
        "generated_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "governing_contract": "docs/architecture/slice35-v1.md",
        "rtl_zero_diff_vs_slice3_freeze": True,
        "rtl_sha256": rtl_sha,
        "core_only_rtl_sha256": core_sha,
        "core_rtl_manifest_sha256": core_manifest_sha,
        "fpga_rtl_sha256": fpga_sha,
        "fpga_rtl_files": sorted(str(p.relative_to(ROOT)) for p in (ROOT / "fpga/rtl").glob("*.sv")),
        "exit_gates": exit_gates,
        "layer1_lint_and_sv2v": {
            "s1_lint": s1_lint,
            **l1,
        },
        "layer2_units": l2,
        "layer3_n1_coh1_dma": n1_dma,
        "software_stack": sw,
        "layer4_n2_axi4_shell_boot": boot,
    })
    out_p = ROOT / "results/s35-m1-closeout.json"
    out_p.write_text(json.dumps(closeout, indent=2) + "\n", encoding="utf-8")
    print(f"[S35-M1 CLOSEOUT ALL 8/8 GATES PASS] -> {out_p.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
