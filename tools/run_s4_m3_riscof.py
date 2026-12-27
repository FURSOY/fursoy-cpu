#!/usr/bin/env python3
"""
Fursoy Slice-4 M3 Official RISCOF (riscv-arch-test) Compliance Runner.

Runs ALL official riscv-arch-test suites supported by Fursoy S4-M3 against
sail-riscv v0.16 (tools/sail/fursoy_s4_sail_config.json):
  - Baseline S3B-M2b 352 tests (I, M, A, F, D, C/Zca, D_Zcd, B/Zba+Zbb, Zifencei,
    hints, privilege, vm_sv39, pmp 63, vm_pmp/sv39 4, CMO cbo.zero-01.S)
  - NEW S4-M3 official RISCOF tests:
      * B/Zbs      (+8 tests: bclr/bclri/bext/bexti/binv/binvi/bset/bseti-01.S)
      * Zicond     (+2 tests: czero.eqz-01.S, czero.nez-01.S)
      * C/Zcb      (+12 tests: clbu/clh/clhu/cmul/cnot/csb/csext.b/csext.h/csh/czext.b/czext.h/czext.w-01.S)
      * pmp        (+2 tests: pmpzicbo_prefetch.S [Zicbop], pmpzcb_legal_lwxr.S [Zcb])
      * vm_sv39    (incl. vm_reserved_svpbmt_S_mode.S)

Writes report strictly to build/s4_m3/riscof_s4_m3.json.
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
import run_s3b_m2b_riscof as m2b  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256, get_build_jobs  # noqa: E402

S4_DIR = ROOT / "build/s4_m3/riscof"
REPORT_PATH = ROOT / "build/s4_m3/riscof_s4_m3.json"
SAIL_S4_CFG = ROOT / "tools/sail/fursoy_s4_sail_config.json"

ENABLED_SUITES = list(m2b.ENABLED_SUITES) + ["Zicond"]

FURSOY_ISA_YAML_S4M3 = m2b.FURSOY_ISA_YAML_M2B.replace(
    "ISA: RV64IMAFDCSUZicboz_Zicsr_Zifencei_Zca_Zcd_Zba_Zbb",
    "ISA: RV64IMAFDCSUZicbom_Zicbop_Zicboz_Zicsr_Zicond_Zifencei_Zihintpause_Zca_Zcb_Zcd_Zba_Zbb_Zbs",
)

M3_MARCH_STR = (
    "-march=rv64imafdc_zicsr_zifencei_zihintpause_zicbom_zicbop_zicboz_"
    "zicond_zba_zbb_zbs_zcb"
)

RISCOF_FURSOY_PLUGIN_S4M3 = m2b.RISCOF_FURSOY_PLUGIN_M2B.replace(
    "-march=rv64imafdc_zicsr_zifencei_zba_zbb_zicboz",
    M3_MARCH_STR,
).replace(
    '__version__ = "s3b-m2b"',
    '__version__ = "s4-m3"',
)

RISCOF_SAIL_PLUGIN_S4M3 = m2b.RISCOF_SAIL_PLUGIN_M2B.replace(
    "-march=rv64imafdc_zicsr_zifencei_zba_zbb_zicboz",
    M3_MARCH_STR,
)


def write_sail_riscof_s4m3_config(out_path: Path) -> None:
    cfg = json.loads(SAIL_S4_CFG.read_text(encoding="utf-8"))
    out_path.write_text(json.dumps(cfg, indent=2) + "\n", encoding="utf-8")
    chk = subprocess.run([str(base.SAIL_BIN), "--config", str(out_path), "--validate-config"], capture_output=True, text=True)
    if chk.returncode != 0:
        raise RuntimeError(f"Sail S4-M3 config validation failed:\n{chk.stdout}\n{chk.stderr}")


def setup_plugins_and_suite(tb_exe: Path) -> tuple[Path, Path, Path]:
    plugins_dir = S4_DIR / "plugins"
    dut_dir = plugins_dir / "fursoy"
    ref_dir = plugins_dir / "sail_cSim"
    for d in (dut_dir / "env", ref_dir / "env"):
        d.mkdir(parents=True, exist_ok=True)

    (dut_dir / "env/model_test.h").write_text(m2b.MODEL_TEST_H_M2B, encoding="utf-8")
    (dut_dir / "env/link.ld").write_text(base.LINK_LD, encoding="utf-8")
    (ref_dir / "env/model_test.h").write_text(m2b.MODEL_TEST_H_M2B, encoding="utf-8")
    (ref_dir / "env/link.ld").write_text(base.LINK_LD, encoding="utf-8")

    (dut_dir / "fursoy_isa.yaml").write_text(FURSOY_ISA_YAML_S4M3, encoding="utf-8")
    (dut_dir / "fursoy_platform.yaml").write_text(base.FURSOY_PLATFORM_YAML, encoding="utf-8")
    helper_py = dut_dir / "run_dut_elf.py"
    helper_py.write_text(base.FURSOY_RUN_HELPER, encoding="utf-8")
    (dut_dir / "riscof_fursoy.py").write_text(RISCOF_FURSOY_PLUGIN_S4M3, encoding="utf-8")

    sail_cfg = ref_dir / "fursoy_riscof_s4_m3_sail_config.json"
    write_sail_riscof_s4m3_config(sail_cfg)
    (ref_dir / "__init__.py").write_text("", encoding="utf-8")
    (ref_dir / "riscof_sail_cSim.py").write_text(RISCOF_SAIL_PLUGIN_S4M3, encoding="utf-8")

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

    enabled_suite_dir = S4_DIR / "enabled_suite"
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

    work_dir = S4_DIR / "work"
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

    print("[S4-M3 RISCOF] Running official RISCOF compliance suite (baseline 352 + Zbs/Zicond/Zcb/Zicbop/Svpbmt)...")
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

    log_path = S4_DIR / "riscof_s4_m3_run.log"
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

    all_pass = (res.returncode == 0) and (total_tests >= 374) and (total_failed == 0) and (total_passed == total_tests)

    report = {
        "schema_version": "fursoy.s4_m3.riscof.v1",
        "milestone": "S4-M3",
        "status": "pass" if all_pass else "fail",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "sail_config": str(SAIL_S4_CFG.relative_to(ROOT)),
        "versions": {
            "riscof": riscof_ver,
            "riscv_arch_test_sha": arch_sha,
            "riscv_arch_test_desc": arch_desc,
            "sail_riscv": sail_ver,
        },
        "enabled_suites": ENABLED_SUITES,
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

    print(f"\n[S4-M3 RISCOF] Total: {total_passed}/{total_tests} PASS, {total_failed} FAIL ({report['elapsed_seconds']}s)")
    for s, info in per_suite.items():
        print(f"  {s:12s}: {info['passed']}/{info['total']} PASS (failed={info['failed']})")
    if failures:
        print(f"  FAILURES ({len(failures)}): {failures[:10]}")
    print(f"[S4-M3 RISCOF] Report written to {REPORT_PATH}")
    return 0 if all_pass else 1


if __name__ == "__main__":
    raise SystemExit(main())
