#!/usr/bin/env python3
"""
Fursoy Slice-3B (S3B-M2a) Official RISCOF (riscv-arch-test) PMP + RVC Compliance Runner (L3).

Runs ALL official riscv-arch-test suites supported by Fursoy S3B-M2a against
sail-riscv v0.16 (tools/sail/fursoy_s3b_m2_sail_config.json):
  - Baseline S3B-M1 284 tests: I, M, A, F, D, C (Zca), D_Zcd, B (Zba+Zbb),
    Zifencei, hints, privilege, vm_sv39
  - NEW PMP suite (rv64i_m/pmp): all 16-entry G=0 PMP tests (excluding only
    pmpf_cfg_wr.S [Zfh], pmpzcb_legal_lwxr.S [Zcb], pmpzicbo_prefetch.S [Zicbop],
    and 64-entry-only pmpm_all_entries_check-01..04.S filtered by pmp-writable=16)
  - NEW VM+PMP Sv39 suite (rv64i_m/vm_pmp/src/sv39): all 4 Sv39+PMP tests

Writes report strictly to build/s3b_m2a/riscof_pmp.json.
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
import run_s3b_m1_riscof as s3b_m1  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256, get_build_jobs  # noqa: E402

S3B_DIR = ROOT / "build/s3b_m2a/riscof"
REPORT_PATH = ROOT / "build/s3b_m2a/riscof_pmp.json"
SAIL_M2_CFG = ROOT / "tools/sail/fursoy_s3b_m2_sail_config.json"

ENABLED_SUITES = [
    "I",
    "M",
    "A",
    "F",
    "D",
    "C",
    "D_Zcd",
    "B",
    "Zifencei",
    "hints",
    "privilege",
    "vm_sv39",
    "pmp",
    "vm_pmp",
]

EXCLUDED_SUITES_JUSTIFICATION = {
    k: v for k, v in s3b_m1.EXCLUDED_SUITES_JUSTIFICATION.items() if k not in ("pmp", "vm_pmp")
}

MODEL_TEST_H_PMP = base.MODEL_TEST_H.replace(
    "#define RVMODEL_BOOT",
    "#define RVMODEL_PMP_GRAIN 0\n#define RVMODEL_NUM_PMPS 16\n#define RVMODEL_BOOT",
)

# Truthful Fursoy S3B-M2a ISA YAML: misa = 0x800000000014112D, 16-entry G=0 PMP
FURSOY_ISA_YAML_PMP = s3b_m1.FURSOY_ISA_YAML_RVC.replace(
    "  physical_addr_sz: 56\n",
    "  physical_addr_sz: 56\n  pmp_granularity: 0\n",
)

# 64-PMP-only tests (RVTEST_CASE explicitly requires verify (PMP['pmp-writable'] == 64);
# Fursoy implements 16 PMP entries per frozen slice3-v1.md §4.2 & pmp-v1.md).
PMP_64_ONLY_TESTS = {
    "pmpm_all_entries_check-01.S",
    "pmpm_all_entries_check-02.S",
    "pmpm_all_entries_check-03.S",
    "pmpm_all_entries_check-04.S",
}

RISCOF_FURSOY_PLUGIN_PMP = s3b_m1.RISCOF_FURSOY_PLUGIN_RVC.replace(
    '__version__ = "s3b-m1"',
    '__version__ = "s3b-m2a"',
)

RISCOF_SAIL_PLUGIN_PMP = s3b_m1.RISCOF_SAIL_PLUGIN_RVC


def write_sail_riscof_pmp_config(out_path: Path) -> None:
    cfg = json.loads(SAIL_M2_CFG.read_text(encoding="utf-8"))
    cfg["base"]["medeleg"]["delegatable_bits"]["value"] = "0x0000_0000_0000_b3ff"
    cfg["base"]["mideleg"]["delegatable_bits"]["value"] = "0x0000_0000_0000_0222"
    cfg["base"]["xtval_nonzero"]["software_breakpoint"] = False
    cfg["memory"]["pmp"]["grain"] = 0
    cfg["memory"]["pmp"]["count"] = 16
    cfg["memory"]["pmp"]["usable_count"] = 16
    exts = cfg["extensions"]
    for name in (
        "H", "Sdtrig",
        "Sha", "Shcounterenw", "Shvsatpa", "Shvstvala", "Shvstvecd", "Shgatpa", "Shtvala",
        "Svadu", "Svpbmt", "Svnapot", "Svrsw60t59b", "Sv48", "Sv57", "Zicclsm",
        "Zbs", "Zbc", "Zicond", "Zfa", "Zfh", "Zfhmin", "Zfbfmin",
        "Zvfh", "Zvfhmin", "Zvfbfmin", "Zvfbfwma",
    ):
        if name in exts and isinstance(exts[name], dict) and "supported" in exts[name]:
            exts[name]["supported"] = False
    exts["Stateen"]["Smstateen"]["supported"] = False
    exts["Stateen"]["Ssstateen"]["supported"] = False
    exts["Stateen"]["mstateen0"]["CONTEXT"] = "CSRBit_ReadOnlyZero"
    exts["Svade"]["supported"] = True
    exts["Sv39"]["supported"] = True
    exts["Svbare"]["supported"] = True
    exts["Zca"]["supported"] = True
    exts["Zcd"]["supported"] = True
    out_path.write_text(json.dumps(cfg, indent=2) + "\n", encoding="utf-8")

    chk = subprocess.run([str(base.SAIL_BIN), "--config", str(out_path), "--validate-config"], capture_output=True, text=True)
    if chk.returncode != 0:
        raise RuntimeError(f"Sail PMP config validation failed:\n{chk.stdout}\n{chk.stderr}")


def setup_plugins_and_suite(tb_exe: Path) -> tuple[Path, Path, Path]:
    plugins_dir = S3B_DIR / "plugins"
    dut_dir = plugins_dir / "fursoy"
    ref_dir = plugins_dir / "sail_cSim"
    for d in (dut_dir / "env", ref_dir / "env"):
        d.mkdir(parents=True, exist_ok=True)

    (dut_dir / "env/model_test.h").write_text(MODEL_TEST_H_PMP, encoding="utf-8")
    (dut_dir / "env/link.ld").write_text(base.LINK_LD, encoding="utf-8")
    (ref_dir / "env/model_test.h").write_text(MODEL_TEST_H_PMP, encoding="utf-8")
    (ref_dir / "env/link.ld").write_text(base.LINK_LD, encoding="utf-8")

    (dut_dir / "fursoy_isa.yaml").write_text(FURSOY_ISA_YAML_PMP, encoding="utf-8")
    (dut_dir / "fursoy_platform.yaml").write_text(base.FURSOY_PLATFORM_YAML, encoding="utf-8")
    helper_py = dut_dir / "run_dut_elf.py"
    helper_py.write_text(base.FURSOY_RUN_HELPER, encoding="utf-8")
    (dut_dir / "riscof_fursoy.py").write_text(RISCOF_FURSOY_PLUGIN_PMP, encoding="utf-8")

    sail_cfg = ref_dir / "fursoy_riscof_pmp_sail_config.json"
    write_sail_riscof_pmp_config(sail_cfg)
    (ref_dir / "__init__.py").write_text("", encoding="utf-8")
    (ref_dir / "riscof_sail_cSim.py").write_text(RISCOF_SAIL_PLUGIN_PMP, encoding="utf-8")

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
            # Only copy sv39/ (exclude sv48/ and sv57/ which Fursoy does not implement)
            dst_sv39 = enabled_suite_dir / "vm_pmp/src/sv39"
            shutil.copytree(src / "src/sv39", dst_sv39)
        elif s == "pmp":
            shutil.copytree(src, enabled_suite_dir / s)
            for fname in PMP_64_ONLY_TESTS:
                p = enabled_suite_dir / s / "src" / fname
                if p.exists():
                    p.unlink()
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

    print("[S3B-M2a RISCOF] Running official RISCOF PMP + RVC + Sv39 compliance suite...")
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

    log_path = S3B_DIR / "riscof_pmp_run.log"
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

    all_pass = (res.returncode == 0) and (total_tests == 351) and (total_failed == 0) and (total_passed == 351)

    report = {
        "schema_version": "fursoy.s3b_m2a.riscof.v1",
        "milestone": "S3B-M2a",
        "status": "pass" if all_pass else "fail",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "sail_config": str(SAIL_M2_CFG.relative_to(ROOT)),
        "versions": {
            "riscof": riscof_ver,
            "riscv_arch_test_commit": arch_sha,
            "riscv_arch_test_tag": arch_desc,
            "sail_riscv": sail_ver,
        },
        "isa_string": "RV64IMAFDCSUZicsr_Zifencei_Zca_Zcd_Zba_Zbb",
        "pmp_entries": 16,
        "pmp_granularity": 0,
        "riscof_exit_code": res.returncode,
        "passed": all_pass,
        "tests_passed": total_passed,
        "tests_failed": total_failed,
        "tests_total": total_tests,
        "per_suite": per_suite,
        "failures": failures,
        "excluded_64_entry_pmp_tests": sorted(PMP_64_ONLY_TESTS),
        "excluded_within_enabled_suites": excluded_within_enabled,
        "excluded_suites_justification": EXCLUDED_SUITES_JUSTIFICATION,
        "elapsed_s": round(time.time() - t0, 2),
    }
    REPORT_PATH.parent.mkdir(parents=True, exist_ok=True)
    REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    print("\n" + "=" * 80)
    print(f"S3B-M2a RISCOF PMP+RVC SUMMARY ({total_passed}/{total_tests} PASS, {total_failed} FAIL, rc={res.returncode})")
    print("=" * 80)
    for s in ENABLED_SUITES:
        st = per_suite.get(s, {"passed": 0, "failed": 0, "total": 0})
        print(f"  {s:14s}: {st['passed']:3d} / {st['total']:3d} PASS ({st['failed']} fail)")
    if failures:
        print("\nFAILURES:")
        for ft in failures[:30]:
            print(f"  [FAIL] {ft['suite']}/{ft['test']}: {ft['reason']}")
    print(f"\nReport written: {REPORT_PATH.relative_to(ROOT)} (elapsed {report['elapsed_s']}s)")
    return 0 if all_pass else 1


if __name__ == "__main__":
    raise SystemExit(main())
