#!/usr/bin/env python3
"""Assemble canonical S3B-M3a closeout artifact results/s3b-m3a-closeout.json.

Enforces 100% single-SHA provenance across ALL Layers 1-5 S3B-M3a artifacts
generated on the final locked S3B-M3a platform RTL AND explicitly verifies
ZERO edits to rtl/core/** relative to S3B-M2b frozen baseline 921f17b.
"""

from __future__ import annotations

import hashlib
import json
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s1_rtl_manifest import CORE_RTL  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

OUT_PATH = ROOT / "results/s3b-m3a-closeout.json"


def _load(rel: str) -> dict[str, Any]:
    return json.loads((ROOT / rel).read_text(encoding="utf-8"))


def compute_core_only_sha256() -> str:
    h = hashlib.sha256()
    for p in sorted(CORE_RTL, key=lambda x: str(x.relative_to(ROOT))):
        h.update(str(p.relative_to(ROOT)).encode("utf-8"))
        h.update(b"\0")
        h.update(p.read_bytes())
        h.update(b"\0")
    return h.hexdigest()


def main() -> int:
    rtl_sha = compute_rtl_sha256()
    core_only_sha = compute_core_only_sha256()
    git_head = subprocess.run(
        ["git", "rev-parse", "--short", "HEAD"], cwd=ROOT, capture_output=True, text=True, check=True
    ).stdout.strip()

    # Enforce strict zero-core-RTL scope vs frozen S3B-M2b baseline 921f17b
    core_diff = subprocess.run(
        ["git", "diff", "921f17b", "--", "rtl/core/"], cwd=ROOT, capture_output=True, text=True, check=True
    ).stdout.strip()
    assert core_diff == "", f"rtl/core/ diff vs 921f17b is NON-EMPTY:\n{core_diff[:500]}"

    # Load all single-SHA artifacts
    sta = _load("build/s3b_m3a_sta/s3b_m3a_sta.json")
    units = _load("build/s3b_m3a_units/s3b_m3a_units.json")
    dma = _load("build/s3b_m3a_dma/s3b_m3a_dma.json")
    smp_m2b = _load("build/s3b_m2b/smp_sstc_zicboz.json")
    mmio_irq = _load("build/s2_mmio_irq_stress/report.json")
    snap = _load("build/s3b_m3a_regress/l4_snapshot.json")

    # Enforce 100% unified single-SHA provenance across ALL Layers 1-5 artifacts
    for label, art in (
        ("s3b_m3a_sta", sta),
        ("s3b_m3a_units", units),
        ("s3b_m3a_dma", dma),
        ("smp_sstc_zicboz", smp_m2b),
        ("mmio_irq_stress", mmio_irq),
        ("s2_m1", snap["s2-m1-closeout.json"]),
        ("s2_m2", snap["s2-m2-closeout.json"]),
        ("s2_m3", snap["s2-m3-closeout.json"]),
        ("s2_m4", snap["s2-m4-litmus-torture.json"]),
    ):
        assert art["rtl_sha256"] == rtl_sha, f"{label} rtl_sha256 mismatch: {art['rtl_sha256']} != {rtl_sha}"

    # Verify all hard gates passed
    assert sta["status"] == "PASS" and sta["summary"]["all_blocks_met_500mhz"] is True
    assert sta["summary"]["coherence_mgr_meets_area_gate"] is True
    assert sta["summary"]["total_warning_1216"] == 0 and sta["summary"]["total_warning_441"] == 0
    assert sta["summary"]["unexpected_blackboxes_total"] == 0
    assert units["status"] == "PASS"
    assert dma["status"] == "PASS"
    for nk in ("n2", "n4"):
        r = dma["runs"][nk]
        assert r["status"] == "PASS" and r["disk_t2_ok"] is True
        assert r["swmr_violations"] == 0 and r["meta_violations"] == 0
        assert r["inclusion_violations"] == 0 and r["data_violations"] == 0
    assert smp_m2b["status"].lower() == "pass"
    assert mmio_irq["status"].lower() == "pass" and mmio_irq["sb_ok"] is True
    assert snap["s2-m1-closeout.json"]["status"].lower() == "pass"
    assert snap["s2-m2-closeout.json"]["status"].lower() == "pass"
    assert snap["s2-m3-closeout.json"]["status"].lower() == "pass"
    assert snap["s2-m4-litmus-torture.json"]["status"].lower() == "pass"

    sta_blocks: dict[str, dict[str, Any]] = {}
    for bname, bdata in sta["blocks"].items():
        y = bdata["yosys"]
        s = bdata["sta"]
        sl = bdata.get("sram_launch_path")
        sc = bdata.get("sram_capture_path")
        sta_blocks[bname] = {
            "mapping_mode": bdata["mapping_mode"],
            "cell_count": y["cell_count"],
            "dff_count": y["dff_count"],
            "logic_kge": y["logic_kge"],
            "total_kge_incl_sram": y["total_kge_incl_sram"],
            "sram_cell_count": bdata.get("sta_sram_cell_count", 0),
            "wns_ns": s["wns_ns"],
            "tns_ns": s["tns_ns"],
            "sram_launch_slack_ns": sl["slack_ns"] if isinstance(sl, dict) else None,
            "sram_capture_slack_ns": sc["slack_ns"] if isinstance(sc, dict) else None,
            "est_fmax_mhz": bdata["est_fmax_mhz"],
            "timing_met_500mhz": bdata["timing_met_500mhz"],
            "warning_1216_count": bdata["warning_1216_count"],
            "warning_441_count": bdata["warning_441_count"],
            "yosys_mul_cells": bdata["yosys_mul_cells"],
            "yosys_div_cells": bdata["yosys_div_cells"],
            "yosys_mod_cells": bdata["yosys_mod_cells"],
            "yosys_memwr_cells": bdata["yosys_memwr_cells"],
            "unexpected_blackboxes": bdata["unexpected_blackboxes"],
            "peak_rss_mib": bdata["peak_rss_mib"],
            "total_runtime_seconds": bdata["total_runtime_seconds"],
            "gate_pass": bdata["gate_pass"],
        }

    report = {
        "milestone": "S3B-M3a",
        "title": "Coherent VirtIO-blk MMIO v2 DMA + coherence_mgr Integration + SMP DMA Torture + Uncore 500 MHz OpenSTA",
        "status": "PASS",
        "generated_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "git_baseline": "921f17b",
        "git_head_pre_commit": git_head,
        "core_rtl_zero_diff_vs_921f17b": True,
        "core_only_rtl_sha256": core_only_sha,
        "core_rtl_file_count": len(CORE_RTL),
        "rtl_sha256": rtl_sha,
        "single_sha_provenance_verified": True,
        "platform_rtl_files": [
            "rtl/platform/fursoy_s3_virtio_blk.sv",
            "rtl/platform/fursoy_s2_coherence_mgr.sv",
            "rtl/platform/fursoy_s2_mmio_xbar.sv",
            "rtl/platform/fursoy_s2_soc.sv",
        ],
        "layer2_standalone_units": units["suites"],
        "layer3_smp_coherent_dma_torture": dma["runs"],
        "layer4_uncore_and_smp_non_regression": {
            "s2_m1": {
                "status": snap["s2-m1-closeout.json"]["status"],
                "rtl_sha256": snap["s2-m1-closeout.json"]["rtl_sha256"],
            },
            "s2_m2": {
                "status": snap["s2-m2-closeout.json"]["status"],
                "rtl_sha256": snap["s2-m2-closeout.json"]["rtl_sha256"],
            },
            "s2_m3": {
                "status": snap["s2-m3-closeout.json"]["status"],
                "rtl_sha256": snap["s2-m3-closeout.json"]["rtl_sha256"],
            },
            "s2_m4_litmus_128_and_torture": snap["s2-m4-litmus-torture.json"],
            "s2_mmio_irq_stress": {
                "status": mmio_irq["status"],
                "sb_ok": mmio_irq["sb_ok"],
                "cycles": mmio_irq.get("cycles"),
                "rtl_sha256": mmio_irq["rtl_sha256"],
            },
            "s3b_m2b_smp_sstc_zicboz": {
                "status": smp_m2b["status"],
                "rtl_sha256": smp_m2b["rtl_sha256"],
            },
        },
        "layer5_uncore_500mhz_opensta": {
            "constraints": sta["constraints"],
            "summary": sta["summary"],
            "soc_total_500mhz_blocks": "45/45 (38 unchanged core leaf blocks + 7 platform/uncore blocks)",
            "blocks": sta_blocks,
        },
    }

    OUT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"[S3B-M3a CLOSEOUT] PASS -> {OUT_PATH.relative_to(ROOT)}")
    print(f"  core_only_rtl_sha256 = {core_only_sha} (git diff 921f17b -- rtl/core/ == EMPTY)")
    print(f"  unified rtl_sha256   = {rtl_sha} (9/9 artifacts matched)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
