#!/usr/bin/env python3
"""
Fursoy Slice-3B (S3B-M1) Official RISCOF (riscv-arch-test) RVC Compliance Runner.

Runs official riscv-arch-test suites with RV64C (Zca + Zcd) enabled (284/284 tests):
  I (50), M (13), A (18), F (18), D (27), C/Zca (33), D_Zcd (4), B (Zba+Zbb, 32),
  Zifencei (1), hints (31), privilege (21, incl. misalign1-cjalr-01 & misalign1-cjr-01),
  vm_sv39 (36).
Note: 12 additional tests under C/src/ require Zcb (clbu/clh/clhu/cmul/cnot/csb/
csext.*/csh/czext.*), which is deferred to S3B-M3 per frozen slice3-v1.md §4.3.

Against:
  - DUT: Fursoy Slice-3B RTL (fursoy_s1_core via verification/s25_riscof_tb.cpp)
  - REF: Prebuilt sail-riscv v0.16 (Zca=true, Zcd=true)

Writes report strictly to build/s3b_m1/riscof_rvc.json (never modifies frozen results/).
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
from s2_verilator_lib import compute_rtl_sha256, get_build_jobs  # noqa: E402

S3B_DIR = ROOT / "build/s3b_m1/riscof"
REPORT_PATH = ROOT / "build/s3b_m1/riscof_rvc.json"
SAIL_RVC_CFG = ROOT / "tools/sail/fursoy_s3b_rvc_sail_config.json"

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
]

EXCLUDED_SUITES_JUSTIFICATION = {
    k: v for k, v in base.EXCLUDED_SUITES_JUSTIFICATION.items() if k not in ("C", "D_Zcd")
}

# Note on misa.reset-val below: populated strictly to satisfy riscv-config's
# RV64IMAFDCSU schema validator for RISCOF test selection. Per frozen
# docs/architecture/slice3-v1.md §2 Invariant I2 (L62), rtl/core/fursoy_s1_csr.sv
# keeps misa=64'd0 in S3B-M1 until S3B-M2 flips misa=64'h8000_0000_0014_112D.
# Zero of the 284 enabled riscv-arch-test cases rely on a non-zero runtime misa value.
FURSOY_ISA_YAML_RVC = base.FURSOY_ISA_YAML.replace(
    "ISA: RV64IMAFDSUZicsr_Zifencei_Zba_Zbb",
    "ISA: RV64IMAFDCSUZicsr_Zifencei_Zca_Zcd_Zba_Zbb",
).replace(
    "reset-val: 0x8000000000141129",
    "reset-val: 0x800000000014112d",
).replace(
    "[0x0141129, 0x0000000]",
    "[0x014112d, 0x0000000]",
)

RISCOF_FURSOY_PLUGIN_RVC = base.RISCOF_FURSOY_PLUGIN.replace(
    "-march=rv64imafd_zicsr_zifencei_zba_zbb",
    "-march=rv64imafdc_zicsr_zifencei_zba_zbb",
).replace(
    '__version__ = "s2.5-m2a"',
    '__version__ = "s3b-m1"',
)

RISCOF_SAIL_PLUGIN_RVC = base.RISCOF_SAIL_PLUGIN.replace(
    "-march=rv64imafd_zicsr_zifencei_zba_zbb",
    "-march=rv64imafdc_zicsr_zifencei_zba_zbb",
)


def write_sail_riscof_rvc_config(out_path: Path) -> None:
    cfg = json.loads(SAIL_RVC_CFG.read_text(encoding="utf-8"))
    cfg["base"]["medeleg"]["delegatable_bits"]["value"] = "0x0000_0000_0000_b3ff"
    cfg["base"]["mideleg"]["delegatable_bits"]["value"] = "0x0000_0000_0000_0222"
    cfg["base"]["xtval_nonzero"]["software_breakpoint"] = False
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
        raise RuntimeError(f"Sail RVC config validation failed:\n{chk.stdout}\n{chk.stderr}")


def setup_plugins_and_suite(tb_exe: Path) -> tuple[Path, Path, Path]:
    plugins_dir = S3B_DIR / "plugins"
    dut_dir = plugins_dir / "fursoy"
    ref_dir = plugins_dir / "sail_cSim"
    for d in (dut_dir / "env", ref_dir / "env"):
        d.mkdir(parents=True, exist_ok=True)

    (dut_dir / "env/model_test.h").write_text(base.MODEL_TEST_H, encoding="utf-8")
    (dut_dir / "env/link.ld").write_text(base.LINK_LD, encoding="utf-8")
    (ref_dir / "env/model_test.h").write_text(base.MODEL_TEST_H, encoding="utf-8")
    (ref_dir / "env/link.ld").write_text(base.LINK_LD, encoding="utf-8")

    (dut_dir / "fursoy_isa.yaml").write_text(FURSOY_ISA_YAML_RVC, encoding="utf-8")
    (dut_dir / "fursoy_platform.yaml").write_text(base.FURSOY_PLATFORM_YAML, encoding="utf-8")
    helper_py = dut_dir / "run_dut_elf.py"
    helper_py.write_text(base.FURSOY_RUN_HELPER, encoding="utf-8")
    (dut_dir / "riscof_fursoy.py").write_text(RISCOF_FURSOY_PLUGIN_RVC, encoding="utf-8")

    sail_cfg = ref_dir / "fursoy_riscof_rvc_sail_config.json"
    write_sail_riscof_rvc_config(sail_cfg)
    (ref_dir / "__init__.py").write_text("", encoding="utf-8")
    (ref_dir / "riscof_sail_cSim.py").write_text(RISCOF_SAIL_PLUGIN_RVC, encoding="utf-8")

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

    print("[S3B-M1 RISCOF] Running official RISCOF RVC compliance suite (284/284 target)...")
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
    log_path = S3B_DIR / "riscof_rvc_run.log"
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

    excluded_suites_counts = {}
    for s, reason in EXCLUDED_SUITES_JUSTIFICATION.items():
        d = base.ARCH_SUITE_ROOT / s / "src"
        cnt = len(list(d.glob("*.S"))) if d.exists() else 0
        excluded_suites_counts[s] = {"test_count": cnt, "reason": reason}

    overall_pass = (res.returncode == 0) and (total_failed == 0) and (total_tests == 284)
    report = {
        "milestone": "S3B-M1",
        "status": "pass" if overall_pass else "fail",
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
        "elapsed_seconds": round(time.time() - t0, 2),
        "rtl_sha256": compute_rtl_sha256(),
        "versions": {
            "riscof": riscof_ver,
            "riscv_arch_test_commit": arch_sha,
            "riscv_arch_test_tag": arch_desc,
            "sail_riscv": sail_ver,
        },
        "isa_string": "RV64IMAFDCSUZicsr_Zifencei_Zca_Zcd_Zba_Zbb",
        "hw_data_misaligned_support": False,
        "riscof_exit_code": res.returncode,
        "summary": {
            "total_tests": total_tests,
            "passed": total_passed,
            "failed": total_failed,
            "pass_rate_pct": round(100.0 * total_passed / total_tests, 2) if total_tests else 0.0,
        },
        "per_suite": per_suite,
        "failures": failures,
        "excluded_suites": excluded_suites_counts,
        "excluded_within_enabled_suites": {
            "count": len(excluded_within_enabled),
            "reason": (
                "Automatically filtered by riscof/riscv-config for non-implemented sub-extensions: "
                "12 Zcb tests in C/src (deferred to S3B-M3 per slice3-v1.md §4.3) plus Zbs/Zbc inside B"
            ),
            "tests": excluded_within_enabled,
        },
    }
    REPORT_PATH.parent.mkdir(parents=True, exist_ok=True)
    REPORT_PATH.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    print("\n" + "=" * 80)
    print(f"S3B-M1 RISCOF RVC COMPLIANCE SUMMARY ({total_passed}/{total_tests} PASS, {total_failed} FAIL, rc={res.returncode})")
    print("=" * 80)
    for s in ENABLED_SUITES:
        st = per_suite.get(s, {"passed": 0, "failed": 0, "total": 0})
        print(f"  {s:14s}: {st['passed']:3d} / {st['total']:3d} PASS ({st['failed']} fail)")
    if failures:
        print("\nFAILURES:")
        for f in failures[:30]:
            print(f"  [FAIL] {f['suite']}/{f['test']}: {f['reason']}")
    print(f"\nReport written: {REPORT_PATH.relative_to(ROOT)} (elapsed {report['elapsed_seconds']}s)")
    return 0 if overall_pass else 1


if __name__ == "__main__":
    sys.exit(main())
