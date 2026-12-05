#!/usr/bin/env python3
"""
Fursoy Slice-3B (S3B-M2b) Official RISCOF (riscv-arch-test) Full S3B-M2 Compliance Runner (L3).

Runs ALL official riscv-arch-test suites supported by Fursoy S3B-M2 (352/352 tests) against
sail-riscv v0.16 (tools/sail/fursoy_s3b_m2b_sail_config.json):
  - Baseline S3B-M2a 351 tests: I, M, A, F, D, C (Zca), D_Zcd, B (Zba+Zbb),
    Zifencei, hints, privilege, vm_sv39, pmp (63/63 16-entry G=0), vm_pmp/sv39 (4/4)
  - NEW Zicboz CMO suite (rv64i_m/CMO/src/cbo.zero-01.S): 1/1 PASS
    (cbo.inval/clean/flush require Zicbom, explicitly excluded per frozen slice3-v1.md §4.2)

Writes report strictly to build/s3b_m2b/riscof_s3b_m2.json.
"""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import run_s25_riscof as base  # noqa: E402
import run_s3b_m2a_riscof as m2a  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256, get_build_jobs  # noqa: E402

S3B_DIR = ROOT / "build/s3b_m2b/riscof"
REPORT_PATH = ROOT / "build/s3b_m2b/riscof_s3b_m2.json"
SAIL_M2B_CFG = ROOT / "tools/sail/fursoy_s3b_m2b_sail_config.json"

ENABLED_SUITES = list(m2a.ENABLED_SUITES) + ["CMO"]

EXCLUDED_SUITES_JUSTIFICATION = {
    k: v for k, v in m2a.EXCLUDED_SUITES_JUSTIFICATION.items() if k != "CMO"
}
EXCLUDED_SUITES_JUSTIFICATION["CMO_Zicbom_Zicbop"] = (
    "Only Zicboz (cbo.zero-01.S) is specified by frozen slice3-v1.md §4.2; "
    "Zicbom (cbo.inval/clean/flush) and Zicbop (prefetch.*) are out of scope."
)

MODEL_TEST_H_M2B = m2a.MODEL_TEST_H_PMP.replace(
    "#define RVMODEL_NUM_PMPS 16\n",
    "#define RVMODEL_NUM_PMPS 16\n#define RVMODEL_CBZ_BLOCKSIZE 64\n",
)

FURSOY_ISA_YAML_M2B = m2a.FURSOY_ISA_YAML_PMP.replace(
    "ISA: RV64IMAFDCSUZicsr_Zifencei_Zca_Zcd_Zba_Zbb",
    "ISA: RV64IMAFDCSUZicboz_Zicsr_Zifencei_Zca_Zcd_Zba_Zbb",
)

RISCOF_FURSOY_PLUGIN_M2B = m2a.RISCOF_FURSOY_PLUGIN_PMP.replace(
    "-march=rv64imafdc_zicsr_zifencei_zba_zbb",
    "-march=rv64imafdc_zicsr_zifencei_zba_zbb_zicboz",
).replace(
    '__version__ = "s3b-m2a"',
    '__version__ = "s3b-m2b"',
)

RISCOF_SAIL_PLUGIN_M2B = m2a.RISCOF_SAIL_PLUGIN_PMP.replace(
    "-march=rv64imafdc_zicsr_zifencei_zba_zbb",
    "-march=rv64imafdc_zicsr_zifencei_zba_zbb_zicboz",
)


def write_sail_riscof_m2b_config(out_path: Path) -> None:
    cfg = json.loads(SAIL_M2B_CFG.read_text(encoding="utf-8"))
    out_path.write_text(json.dumps(cfg, indent=2) + "\n", encoding="utf-8")
    chk = subprocess.run([str(base.SAIL_BIN), "--config", str(out_path), "--validate-config"], capture_output=True, text=True)
    if chk.returncode != 0:
        raise RuntimeError(f"Sail S3B-M2b config validation failed:\n{chk.stdout}\n{chk.stderr}")


def setup_plugins_and_suite(tb_exe: Path) -> tuple[Path, Path, Path]:
    plugins_dir = S3B_DIR / "plugins"
    dut_dir = plugins_dir / "fursoy"
    ref_dir = plugins_dir / "sail_cSim"
    for d in (dut_dir / "env", ref_dir / "env"):
        d.mkdir(parents=True, exist_ok=True)

    (dut_dir / "env/model_test.h").write_text(MODEL_TEST_H_M2B, encoding="utf-8")
    (dut_dir / "env/link.ld").write_text(base.LINK_LD, encoding="utf-8")
    (ref_dir / "env/model_test.h").write_text(MODEL_TEST_H_M2B, encoding="utf-8")
    (ref_dir / "env/link.ld").write_text(base.LINK_LD, encoding="utf-8")

    (dut_dir / "fursoy_isa.yaml").write_text(FURSOY_ISA_YAML_M2B, encoding="utf-8")
    (dut_dir / "fursoy_platform.yaml").write_text(base.FURSOY_PLATFORM_YAML, encoding="utf-8")
    helper_py = dut_dir / "run_dut_elf.py"
    helper_py.write_text(base.FURSOY_RUN_HELPER, encoding="utf-8")
    (dut_dir / "riscof_fursoy.py").write_text(RISCOF_FURSOY_PLUGIN_M2B, encoding="utf-8")

    sail_cfg = ref_dir / "fursoy_riscof_s3b_m2b_sail_config.json"
    write_sail_riscof_m2b_config(sail_cfg)
    (ref_dir / "__init__.py").write_text("", encoding="utf-8")
    (ref_dir / "riscof_sail_cSim.py").write_text(RISCOF_SAIL_PLUGIN_M2B, encoding="utf-8")

    jobs = get_build_jobs()
    cfg_ini = plugins_dir / "config.ini"
    cfg_ini.write_text(
        f"""[RISCOF]
ReferencePlugin=sail_cSim
ReferencePluginPath={ref_dir}
DUTPlugin=fursoy
DUTPluginPath={dut_dir}

[fursoy]
pluginpath={dut_dir}
ispec={dut_dir}/fursoy_isa.yaml
pspec={dut_dir}/fursoy_platform.yaml
tb_exe={tb_exe}
helper_py={helper_py}
jobs={jobs}

[sail_cSim]
pluginpath={ref_dir}
sail_bin={base.SAIL_BIN}
sail_cfg={sail_cfg}
jobs={jobs}
""",
        encoding="utf-8",
    )

    enabled_suite_dir = S3B_DIR / "enabled_suite"
    if enabled_suite_dir.exists():
        shutil.rmtree(enabled_suite_dir)
    enabled_suite_dir.mkdir(parents=True, exist_ok=True)
    for s in ENABLED_SUITES:
        src = base.ARCH_SUITE_ROOT / s
        if not src.exists():
            raise RuntimeError(f"Expected riscv-arch-test suite missing: {src}")
        if s == "vm_pmp":
            dst_sv39 = enabled_suite_dir / "vm_pmp/src/sv39"
            shutil.copytree(src / "src/sv39", dst_sv39)
        elif s == "pmp":
            shutil.copytree(src, enabled_suite_dir / s)
            for fname in m2a.PMP_64_ONLY_TESTS:
                p = enabled_suite_dir / s / "src" / fname
                if p.exists():
                    p.unlink()
        elif s == "CMO":
            dst_cmo = enabled_suite_dir / "CMO/src"
            dst_cmo.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src / "src/cbo.zero-01.S", dst_cmo / "cbo.zero-01.S")
        else:
            shutil.copytree(src, enabled_suite_dir / s)

    work_dir = S3B_DIR / "work"
    return cfg_ini, enabled_suite_dir, work_dir


def main() -> int:
    t0 = time.time()
    if not base.RISCOF_BIN.exists() or not base.ARCH_SUITE_ROOT.exists():
        print("ERROR: RISCOF environment not initialized under build/riscof_env/", file=sys.stderr)
        return 1

    tb_exe = base.build_dut_tb()
    cfg_ini, enabled_suite_dir, work_dir = setup_plugins_and_suite(tb_exe)
    if work_dir.exists():
        shutil.rmtree(work_dir)

    print("[S3B-M2b RISCOF] Running official RISCOF 352-test suite (S3B-M2a 351 + CMO cbo.zero-01.S)...")
    cmd = [
        str(base.RISCOF_BIN),
        "run",
        f"--config={cfg_ini}",
        f"--suite={enabled_suite_dir}",
        f"--env={base.ARCH_ENV_DIR}",
        f"--work-dir={work_dir}",
        "--no-browser",
    ]
    res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    print(res.stdout)
    if res.stderr:
        print(res.stderr, file=sys.stderr)

    log_path = S3B_DIR / "riscof_s3b_m2_run.log"
    log_path.write_text(res.stdout + "\n" + res.stderr, encoding="utf-8")

    sys.path.insert(0, str(base.RISCOF_ENV / "venv/lib/python3.12/site-packages"))
    base.ENABLED_SUITES = ENABLED_SUITES
    per_suite, failures, excluded_within_enabled = base.parse_signature_results(work_dir)

    total_tests = sum(v["total"] for v in per_suite.values())
    total_passed = sum(v["passed"] for v in per_suite.values())
    total_failed = sum(v["failed"] for v in per_suite.values())

    riscof_ver = subprocess.run([str(base.RISCOF_BIN), "--version"], capture_output=True, text=True).stdout.strip()
    arch_sha = subprocess.run(
        ["git", "-C", str(base.ARCH_TEST_DIR), "rev-parse", "HEAD"], capture_output=True, text=True
    ).stdout.strip()
    arch_desc = subprocess.run(
        ["git", "-C", str(base.ARCH_TEST_DIR), "describe", "--tags", "--always"], capture_output=True, text=True
    ).stdout.strip()
    sail_ver = subprocess.run([str(base.SAIL_BIN), "--version"], capture_output=True, text=True).stdout.strip()

    all_pass = (res.returncode == 0) and (total_tests == 352) and (total_failed == 0) and (total_passed == 352)

    report = {
        "schema_version": "fursoy.s3b_m2b.riscof.v1",
        "milestone": "S3B-M2b",
        "status": "pass" if all_pass else "fail",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "sail_config": str(SAIL_M2B_CFG.relative_to(ROOT)),
        "versions": {
            "riscof": riscof_ver,
            "riscv_arch_test_sha": arch_sha,
            "riscv_arch_test_desc": arch_desc,
            "sail_riscv": sail_ver,
        },
        "enabled_suites": ENABLED_SUITES,
        "excluded_suites_justification": EXCLUDED_SUITES_JUSTIFICATION,
        "excluded_within_enabled_suites": excluded_within_enabled,
        "pmp_64_only_excluded": sorted(m2a.PMP_64_ONLY_TESTS),
        "totals": {
            "total": total_tests,
            "passed": total_passed,
            "failed": total_failed,
        },
        "per_suite": per_suite,
        "failures": failures,
        "elapsed_seconds": round(time.time() - t0, 2),
        "riscof_returncode": res.returncode,
        "log_path": str(log_path.relative_to(ROOT)),
    }
    REPORT_PATH.parent.mkdir(parents=True, exist_ok=True)
    REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    print(f"\n[S3B-M2b RISCOF] Total: {total_passed}/{total_tests} PASS, {total_failed} FAIL ({report['elapsed_seconds']}s)")
    for s, info in per_suite.items():
        print(f"  {s:12s}: {info['passed']}/{info['total']} PASS (failed={info['failed']})")
    if failures:
        print(f"  FAILURES ({len(failures)}): {failures[:10]}")
    print(f"[S3B-M2b RISCOF] Report written to {REPORT_PATH}")
    return 0 if all_pass else 1


if __name__ == "__main__":
    raise SystemExit(main())
