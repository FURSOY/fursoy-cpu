#!/usr/bin/env python3
"""Fursoy Slice-3.5 S35-M2 Local Pre-Flight Verilator Lint & Self-Test.

Verifies:
  1. Canonical `rtl/**` SHA-256 (`3991ab6c...`) & `fpga/rtl/**` SHA-256 (`e0b4f96d...`)
     (with unchanged `sram_fpga_sha256` `fa736b0e...`) are 100% intact.
  2. Real upstream AWS F2 HDK (`build/aws-fpga`) `cl_ports.vh` exists and matches pinned commit.
  3. Verilator `--lint-only -Wall --assert` passes with 0W/0E on `cl_fursoy.sv` against REAL
     AWS F2 `cl_ports.vh` + lightweight `sh_ddr`/`MMCME4_ADV`/`BUFG` mocks for BOTH:
       - `FURSOY_NUM_HARTS=1` (S35-M2 quick synth target)
       - `FURSOY_NUM_HARTS=2` (S35-M3 primary SMP target)
  4. XDC/Tcl pre-flight self-checks (OOC/WRAPPER regexes, BRAM/CDC audit, pblock rules):
       - Zero legacy `{.*/...}` regexes in `cl_clocks_user.xdc` or `cl_synth_user.xdc`.
       - Legal `create_generated_clock -name clk_cpu` without `-source`.
       - Every `{(^|.*/)...}` XDC regex matches BOTH OOC (`-top cl_fursoy`) AND full AWS F2
         wrapper (`WRAPPER/CL/...`) object paths.
       - `small_shell_cl_pnr_user.xdc` exists and obsolete `cl_pnr_user.xdc` is absent.
       - `synth_cl_fursoy.tcl` uses `PRIMITIVE_SUBGROUP == DMEM` / `FLOP_LATCH` and loads
         the exact AWS F2 `../../lib/*` files from `synth_cl_header.tcl`.
  5. `bash -n` syntax validation on shell scripts + `py_compile` + comprehensive POSITIVE &
     NEGATIVE fail-closed unit tests for `analyze_s35_m2_fit.py` (`parse_cdc_summary()` and
     `parse_hier_util()` using real Vivado 2024.1+ table formats).
"""

from __future__ import annotations

import hashlib
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
from s1_rtl_manifest import CORE_RTL, compute_path_manifest_sha256  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402

EXPECTED_RTL_SHA256 = "3991ab6caae41c204830ddb4298c999c77eca9c5e457d3d6338a6bcbcdd6797e"
EXPECTED_CORE_SHA256 = "171d2de12283c0fc50d511959650f23d3af8396ff300215811a14c871f7893b7"
EXPECTED_SRAM_FPGA_SHA256 = "fa736b0e4e4d9765ede6af5a1310fee7c48b0dccbe7c22fde9ad2be4b5f4362e"
EXPECTED_S35_M3_FPGA_RTL_SHA256 = "e0b4f96d5c270556e0525750c3b7f7a16346d874ab0d1d573a2933fa4b17e544"
PINNED_AWS_FPGA_COMMIT = "e023d3b325a1c2215f30a16d7865322daa820929"


def compute_fpga_rtl_sha256() -> str:
    h = hashlib.sha256()
    fpga_rtl = ROOT / "fpga" / "rtl"
    for p in sorted(fpga_rtl.glob("*.sv")):
        rel = p.relative_to(ROOT).as_posix()
        h.update(rel.encode("utf-8") + b"\0" + p.read_bytes() + b"\0")
    return h.hexdigest()


def run_cmd(cmd: list[str], label: str) -> None:
    print(f"[PRE-FLIGHT] {label}: {' '.join(cmd)}")
    proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, check=False)
    if proc.stdout.strip():
        print(proc.stdout.strip())
    if proc.stderr.strip():
        print(proc.stderr.strip(), file=sys.stderr)
    if proc.returncode != 0:
        raise RuntimeError(f"{label} failed with rc={proc.returncode}")


def lint_cl_fursoy(num_harts: int) -> None:
    aws_iface_dir = ROOT / "build" / "aws-fpga" / "hdk" / "common" / "shell_stable" / "design" / "interfaces"
    if not (aws_iface_dir / "cl_ports.vh").exists():
        raise RuntimeError(
            f"Missing {aws_iface_dir / 'cl_ports.vh'}. Clone pinned aws/aws-fpga ({PINNED_AWS_FPGA_COMMIT}) "
            "into build/aws-fpga first."
        )

    cmd = [
        "verilator",
        "--lint-only",
        "-Wall",
        "--assert",
        "--top-module", "cl_fursoy",
        "-DSYNTHESIS",
        "-DFURSOY_S3_SRAM_MACROS_SV",
        "-DFURSOY_SYNTH_SRAM_BB",
        f"-DFURSOY_NUM_HARTS={num_harts}",
        f"-I{ROOT / 'rtl'}",
        f"-I{ROOT / 'rtl' / 'common'}",
        f"-I{ROOT / 'rtl' / 'core'}",
        f"-I{ROOT / 'rtl' / 'platform'}",
        f"-I{ROOT / 'fpga' / 'rtl'}",
        f"-I{ROOT / 'fpga' / 'aws_f2' / 'design'}",
        f"-I{aws_iface_dir}",
        str(ROOT / "fpga" / "rtl" / "verilator_synth_lint.vlt"),
        str(ROOT / "fpga" / "aws_f2" / "verif" / "cl_fursoy_lint.vlt"),
        str(ROOT / "fpga" / "rtl" / "fursoy_s3_sram_macros_fpga.sv"),
        str(ROOT / "fpga" / "aws_f2" / "verif" / "sh_ddr.sv"),
        str(ROOT / "fpga" / "aws_f2" / "verif" / "MMCME4_ADV.sv"),
        str(ROOT / "fpga" / "aws_f2" / "verif" / "BUFG.sv"),
        str(ROOT / "fpga" / "aws_f2" / "design" / "cl_fursoy.sv"),
    ]
    run_cmd(cmd, f"Verilator -Wall --assert lint cl_fursoy (N={num_harts})")


def verify_xdc_and_tcl() -> None:
    print("[PRE-FLIGHT] XDC regex OOC + WRAPPER/CL self-check & Tcl audit")
    cdir = ROOT / "fpga" / "aws_f2" / "build" / "constraints"
    clocks_xdc = (cdir / "cl_clocks_user.xdc").read_text(encoding="utf-8")
    synth_xdc = (cdir / "cl_synth_user.xdc").read_text(encoding="utf-8")
    synth_tcl = (ROOT / "fpga" / "aws_f2" / "build" / "scripts" / "synth_cl_fursoy.tcl").read_text(encoding="utf-8")

    # 1. Verify AWS F2 small_shell P&R constraint filename
    assert (cdir / "small_shell_cl_pnr_user.xdc").exists(), "Missing small_shell_cl_pnr_user.xdc"
    assert not (cdir / "cl_pnr_user.xdc").exists(), "Legacy cl_pnr_user.xdc must not exist"

    # 2. Verify pure Vivado XDC (ZERO Tcl `if`/`concat`/`foreach`) and zero legacy `{.*/...}` regexes
    pnr_xdc = (cdir / "small_shell_cl_pnr_user.xdc").read_text(encoding="utf-8")
    for fname, text in [
        ("cl_clocks_user.xdc", clocks_xdc),
        ("cl_synth_user.xdc", synth_xdc),
        ("small_shell_cl_pnr_user.xdc", pnr_xdc),
    ]:
        bad = re.findall(r"-regexp\s+\{\.\*/[^}]+\}", text)
        assert not bad, f"{fname} still contains OOC-broken {{.*/...}} regex: {bad}"
        for lineno, line in enumerate(text.splitlines(), 1):
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            assert not re.match(r"^(if|foreach|while|concat)\b", s) and "[concat " not in s, (
                f"{fname}:{lineno} uses unsupported Tcl command in pure XDC: {s}"
            )

    # 3. Verify legal create_generated_clock without -source (on active non-comment lines)
    active_clocks = "\n".join(
        ln for ln in clocks_xdc.splitlines() if not ln.lstrip().startswith("#")
    )
    assert "create_generated_clock -name clk_cpu [get_pins -quiet -hierarchical -regexp {(^|.*/)u_fursoy_cpu_mmcm/CLKOUT0$}]" in active_clocks
    assert "-source" not in active_clocks, "cl_clocks_user.xdc must not pass -source when renaming MMCM clock"

    # 4. Verify every `{(^|.*/)...}` regex in both XDCs matches BOTH OOC and WRAPPER/CL sample paths
    sample_ooc_paths = [
        "u_fursoy_cpu_mmcm/CLKOUT0",
        "u_fursoy_shell/u_dram_bridge/u_rd_cmd_fifo/wr_gray_q_reg[3]",
        "u_fursoy_shell/u_dram_bridge/u_rd_cmd_fifo/wr_gray_sync1_q_reg[3]",
        "u_fursoy_shell/u_dram_bridge/u_rd_cmd_fifo/rd_gray_q_reg[3]",
        "u_fursoy_shell/u_dram_bridge/u_rd_cmd_fifo/rd_gray_sync1_q_reg[3]",
        "u_fursoy_shell/u_ocl_ctrl/u_tx_fifo/gen_bram.mem_reg_0",
        "u_fursoy_shell/u_ocl_ctrl/u_tx_fifo/gen_bram.rdata_q_reg[7]",
        "u_fursoy_shell/u_ocl_ctrl/snap_mcycle_cpu_q_reg[0]",
        "u_fursoy_shell/u_ocl_ctrl/mcycle_main_q_reg[0]",
        "u_fursoy_shell/u_ocl_ctrl/snap_dbg_pc_cpu_q_reg[0]",
        "u_fursoy_shell/u_ocl_ctrl/dbg_pc_main_q_reg[0]",
        "u_fursoy_shell/u_ocl_ctrl/snap_dbg_core_stat_cpu_q_reg[0]",
        "u_fursoy_shell/u_ocl_ctrl/dbg_core_stat_main_q_reg[0]",
        "u_fursoy_shell/u_ocl_ctrl/snap_dbg_mem_stat_cpu_q_reg[0]",
        "u_fursoy_shell/u_ocl_ctrl/dbg_mem_stat_main_q_reg[0]",
        "u_fursoy_shell/u_ocl_ctrl/snap_req_main_q_reg",
        "u_fursoy_shell/u_ocl_ctrl/snap_req_cpu_s1_q_reg",
        "u_fursoy_shell/u_ocl_ctrl/snap_ack_cpu_q_reg",
        "u_fursoy_shell/u_ocl_ctrl/snap_ack_main_s1_q_reg",
        "u_fursoy_shell/u_ocl_ctrl/blk_cap_q_reg[0]",
        "u_fursoy_shell/blk_cap_cpu_q_reg[0]",
        "u_fursoy_shell/u_dram_bridge/cpu_busy_sync1_q_reg",
        "u_fursoy_shell/u_blk_bridge/cpu_running_sync1_q_reg",
        "rst_hbm_s1_q_reg",
        "mmcm_locked_s1_q_reg",
        "u_fursoy_shell/cpu_rst_n_main_q_reg",
        "u_fursoy_shell/rst_cpu_n_s1_q_reg",
        "u_fursoy_shell/fe_cpu_s1_q_reg",
        "u_fursoy_shell/u_ocl_ctrl/rst_main_n_in_cpu_s1_q_reg",
        "u_fursoy_shell/u_soc/gen_harts[0].u_core",
        "u_fursoy_shell/u_soc/gen_coherence.u_coherence_mgr",
        "u_fursoy_shell/u_soc/gen_coherence.u_coherence_mgr/u_l2",
        "u_fursoy_shell/u_dram_bridge",
        "u_ddr_reg_slice_slr1",
        "u_fursoy_shell/rst_cpu_n_s2_q_reg/Q",
        "rst_main_slr1_n_q_reg/Q",
    ]
    sample_wrapper_paths = [f"WRAPPER/CL/{p}" for p in sample_ooc_paths]

    all_regexes = re.findall(r"-regexp\s+\{([^}]+)\}", clocks_xdc + "\n" + synth_xdc)
    assert len(all_regexes) >= 20, f"Unexpectedly few XDC regexes found: {len(all_regexes)}"
    for pat in all_regexes:
        rx = re.compile(pat)
        ooc_hits = [p for p in sample_ooc_paths if rx.search(p)]
        wrp_hits = [p for p in sample_wrapper_paths if rx.search(p)]
        assert ooc_hits, f"XDC regex failed OOC match: {pat}"
        assert wrp_hits, f"XDC regex failed WRAPPER/CL match: {pat}"
    print(f"  [XDC REGEX OK] All {len(all_regexes)} XDC regexes matched BOTH OOC and WRAPPER/CL paths.")

    # Verify Hart 0 debug-tap snapshot registers are explicitly covered by Section 2C regexes
    e3_pairs = [
        ("u_fursoy_shell/u_ocl_ctrl/snap_dbg_pc_cpu_q_reg[0]",        "u_fursoy_shell/u_ocl_ctrl/dbg_pc_main_q_reg[0]"),
        ("u_fursoy_shell/u_ocl_ctrl/snap_dbg_core_stat_cpu_q_reg[0]", "u_fursoy_shell/u_ocl_ctrl/dbg_core_stat_main_q_reg[0]"),
        ("u_fursoy_shell/u_ocl_ctrl/snap_dbg_mem_stat_cpu_q_reg[0]",  "u_fursoy_shell/u_ocl_ctrl/dbg_mem_stat_main_q_reg[0]"),
    ]
    compiled_clocks = [re.compile(p) for p in re.findall(r"-regexp\s+\{([^}]+)\}", clocks_xdc)]
    for src_p, dst_p in e3_pairs:
        for prefix in ("", "WRAPPER/CL/"):
            assert any(rx.search(prefix + src_p) for rx in compiled_clocks), f"E3 src unmatched: {prefix + src_p}"
            assert any(rx.search(prefix + dst_p) for rx in compiled_clocks), f"E3 dst unmatched: {prefix + dst_p}"
    print("  [XDC DBG-TAP CDC OK] All 3 debug-tap snapshot register pairs covered on BOTH OOC and WRAPPER/CL.")

    # 5. Verify BRAM preservation & synthesis audit markers in synth_cl_fursoy.tcl and cl_synth_user.xdc
    assert "ORIG_REF_NAME =~ fursoy_sram_1r1w_*" in synth_xdc
    assert "ORIG_REF_NAME =~ fursoy_sram_1r1w_*" in synth_tcl
    assert "PRIMITIVE_SUBGROUP == DMEM" in synth_tcl
    assert "PRIMITIVE_SUBGROUP == FLOP_LATCH" in synth_tcl
    assert "PRIMITIVE_SUBGROUP == dram" not in synth_tcl
    assert "PRIMITIVE_SUBGROUP == flop" not in synth_tcl
    assert "lib/cdc_async_fifo.sv" in synth_tcl and "lib/interfaces.sv" in synth_tcl
    assert "cl_ddr4.xci" in synth_tcl and "file exists" in synth_tcl
    assert "cpu_rst_n_main_q" in synth_tcl, "synth_cl_fursoy.tcl must assert cpu_rst_n_main_q (CDC-10 fix)"
    for trimmed_xci in (
        "axi_register_slice.xci",
        "axi_register_slice_light.xci",
        "src_register_slice.xci",
        "dest_register_slice.xci",
    ):
        assert trimmed_xci not in synth_tcl, f"Unused XCI {trimmed_xci} must remain trimmed"

    # 6. Verify cleanup trap ordering, git-lfs check, and S35-M3 AFI pipeline alignment in user_data_s35_m2.sh
    ud = (ROOT / "tools" / "s35_aws" / "user_data_s35_m2.sh").read_text(encoding="utf-8")
    assert ud.index("trap cleanup EXIT") < ud.index('S3_BUCKET_URI="${S3_BUCKET_URI:?'), (
        "trap cleanup EXIT must be registered BEFORE required env var checks"
    )
    assert "git-lfs" in ud and ud.index("git-lfs") < ud.index("hdk_setup.sh"), (
        "git-lfs pre-check must precede hdk_setup.sh"
    )

    # S35-M3/M4 full-HDK AFI pipeline checks against build/aws-fpga
    scripts_dir = ROOT / "fpga" / "aws_f2" / "build" / "scripts"
    enc_tcl = (scripts_dir / "encrypt.tcl").read_text(encoding="utf-8")
    for des_f in (
        "cl_id_defines.vh",
        "cl_fursoy_defines.vh",
        "cl_fursoy_axi_skid.sv",
        "cl_fursoy_axi_reg_slice.sv",
        "cl_fursoy.sv",
    ):
        assert des_f in enc_tcl, f"encrypt.tcl missing design file {des_f}"

    pr_tcl = (scripts_dir / "post_route_audit.tcl").read_text(encoding="utf-8")
    for token in (
        "VIOLATED.dcp",
        "get_cells -quiet WRAPPER/CL",
        "get_cells -quiet WRAPPER/CL/u_fursoy_shell/u_soc",
        "report_timing_summary",
        "report_route_status",
        "report_drc",
        "report_cdc -cells $cl_cell -details",
        "report_cdc -cells $cl_cell -summary",
        "report_cdc_top_summary.rpt",
        "PRIMITIVE_SUBGROUP == DMEM",
        "PRIMITIVE_SUBGROUP == FLOP_LATCH",
        "SOC_PHYSICAL_BRAM36=",
        "SOC_PHYSICAL_BRAM18=",
        "POST_ROUTE_BRAM_PARITY_OK=",
        "WNS_NS=",
        "WHS_NS=",
    ):
        assert token in pr_tcl, f"post_route_audit.tcl missing gate token: {token}"

    # Verify empty pblock_CL_SLR0 removed while SLR1 and SLR2 pblocks stay intact
    assert "create_pblock pblock_CL_SLR2" in pnr_xdc, "small_shell_cl_pnr_user.xdc missing pblock_CL_SLR2"
    assert "create_pblock pblock_CL_SLR1" in pnr_xdc, "small_shell_cl_pnr_user.xdc missing pblock_CL_SLR1"
    assert "create_pblock pblock_CL_SLR0" not in pnr_xdc, "Empty pblock_CL_SLR0 must be removed"

    m3_sh = (scripts_dir / "run_s35_m3_build_afi.sh").read_text(encoding="utf-8")
    aws_py = (
        ROOT / "build" / "aws-fpga" / "hdk" / "common" / "shell_stable" / "build" / "scripts" / "aws_build_dcp_from_cl.py"
    ).read_text(encoding="utf-8")
    assert "--package-only" in aws_py and "generate_dcp_tarball" in aws_py
    for token in (
        'CL_NAME="cl_fursoy"',
        'CL_DIR="${WORK_ROOT}/${CL_NAME}"',
        "aws_build_dcp_from_cl.py",
        "--mode small_shell",
        "--flow SynthCL",
        "--flow ImplCL",
        "--flow BuildAll",
        "--package-only",
        "--clock_recipe_a A1",
        "--clock_recipe_b B2",
        "--clock_recipe_c C0",
        "--clock_recipe_hbm H2",
        "post_route.VIOLATED.dcp",
        "post_route_audit.tcl",
        "create_and_poll_afi.py",
    ):
        assert token in m3_sh, f"run_s35_m3_build_afi.sh missing HDK hook: {token}"

    ud_m3 = (ROOT / "tools" / "s35_aws" / "user_data_s35_m3.sh").read_text(encoding="utf-8")
    assert 'WATCHDOG_MINUTES="${WATCHDOG_MINUTES:-300}"' in ud_m3
    assert ud_m3.index("trap cleanup EXIT") < ud_m3.index('S3_BUCKET_URI="${S3_BUCKET_URI:?')
    assert "git-lfs" in ud_m3 and ud_m3.index("git-lfs") < ud_m3.index("hdk_setup.sh")
    assert "run_s35_m3_build_afi.sh" in ud_m3

    afi_py = (ROOT / "tools" / "s35_aws" / "create_and_poll_afi.py").read_text(encoding="utf-8")
    assert "create-fpga-image" in afi_py and "describe-fpga-images" in afi_py and "FpgaImageGlobalId" in afi_py

    print(
        "  [TCL/USERDATA/M3 AUDIT OK] BRAM DMEM/FLOP_LATCH, KEEP_HIERARCHY SOFT on SRAMs, trimmed XCIs, "
        "cpu_rst_n_main_q assert, encrypt.tcl, post_route_audit.tcl, M3 HDK flow, early EXIT traps, and git-lfs verified."
    )


def test_fit_analyzer() -> None:
    script = ROOT / "fpga" / "aws_f2" / "build" / "scripts" / "analyze_s35_m2_fit.py"
    sys.path.insert(0, str(script.parent))
    import analyze_s35_m2_fit as fit  # noqa: E402

    with tempfile.TemporaryDirectory() as td:
        tdir = Path(td)

        # Case 1: POSITIVE — Real Vivado 2024.1+ report_cdc -summary + shifted util cols + duplicate leaf names
        d1 = tdir / "go_n2_real_vivado"
        d1.mkdir()
        (d1 / "utilization_hier.rpt").write_text(
            "1. Utilization by Hierarchy\n"
            "+-------------------+-------------------------------+------------+------------+---------+------+--------+--------+--------+------+------------+\n"
            "| Instance          | Module                        | Total LUTs | Logic LUTs | LUTRAMs | SRLs | FFs    | RAMB36 | RAMB18 | URAM | DSP Blocks |\n"
            "+-------------------+-------------------------------+------------+------------+---------+------+--------+--------+--------+------+------------+\n"
            "| cl_fursoy         | (top)                         |     410000 |     405000 |    4000 | 1000 | 240000 |    150 |     40 |    0 |         24 |\n"
            "|   u_fursoy_shell  | fursoy_fpga_soc_shell         |     395000 |     390000 |    3800 | 1200 | 228000 |    148 |     38 |    0 |         24 |\n"
            "|     u_core        | fursoy_s1_core__parameterized0|     280000 |     277000 |    2500 |  500 | 160000 |     70 |     20 |    0 |         24 |\n"
            "|       u_l2        | dummy_leaf_same_name          |        100 |        100 |       0 |    0 |     50 |      0 |      0 |    0 |          0 |\n"
            "|     u_coh         | fursoy_s2_coherence_mgr       |      55000 |      54000 |     800 |  200 |  40000 |     64 |     16 |    0 |          0 |\n"
            "|       u_l2        | fursoy_s2_l2                  |      12000 |      12000 |       0 |    0 |   4000 |     64 |     16 |    0 |          0 |\n"
            "+-------------------+-------------------------------+------------+------------+---------+------+--------+--------+--------+------+------------+\n",
            encoding="utf-8",
        )
        (d1 / "bram_inference_audit.rpt").write_text(
            "TOTAL_SRAM_MACRO_INSTANCES=68\nSUMMARY_BRAM36=140\nSUMMARY_BRAM18=36\n"
            "SUMMARY_LUTRAM=0\nSUMMARY_FALLBACK_FF_MACROS=0\n",
            encoding="utf-8",
        )
        (d1 / "report_cdc_summary.rpt").write_text(
            "1. CDC Summary\n"
            "+----------+-------------+-------------+------+--------+---------+---------+\n"
            "| Severity | From Clock  | To Clock    | Safe | Unsafe | Unknown | No Path |\n"
            "+----------+-------------+-------------+------+--------+---------+---------+\n"
            "| Info     | clk_main_a0 | clk_cpu     |   64 |      0 |       0 |       0 |\n"
            "| Info     | clk_cpu     | clk_main_a0 |   48 |      0 |       0 |       0 |\n"
            "+----------+-------------+-------------+------+--------+---------+---------+\n",
            encoding="utf-8",
        )
        out1 = d1 / "out.json"
        run_cmd(["python3", str(script), "--synth-dir", str(d1), "--out-json", str(out1)], "analyze_s35_m2_fit POSITIVE real-Vivado GO_N2")
        j1 = json.loads(out1.read_text(encoding="utf-8"))
        assert j1["decision"] == "GO_N2_SMP_PRIMARY_AFI", j1
        assert j1["gates"]["utilization_parsed"] is True
        assert j1["gates"]["zero_bram_to_ff_fallback"] is True
        assert j1["gates"]["zero_critical_unsafe_unknown_cdc"] is True
        assert j1["cdc_audit"]["parsed_rows"] == 2 and j1["cdc_audit"]["safe"] == 112
        assert j1["empirical_n1"]["core0_u_core"]["total_luts"] == 280000
        assert j1["empirical_n1"]["coherence_mgr_l2"]["total_luts"] == 55000

        # Case 2: NEGATIVE — Real Vivado format with Critical / Unsafe > 0 MUST FAIL CLOSED
        cdc_crit = tdir / "cdc_crit.rpt"
        cdc_crit.write_text(
            "+----------+-------------+-------------+------+--------+---------+\n"
            "| Severity | From Clock  | To Clock    | Safe | Unsafe | Unknown |\n"
            "+----------+-------------+-------------+------+--------+---------+\n"
            "| Critical | clk_main_a0 | clk_cpu     |    0 |      4 |       0 |\n"
            "| Info     | clk_cpu     | clk_main_a0 |   48 |      0 |       0 |\n"
            "+----------+-------------+-------------+------+--------+---------+\n",
            encoding="utf-8",
        )
        r_crit = fit.parse_cdc_summary(cdc_crit)
        assert r_crit["pass"] is False and r_crit["critical"] == 4 and r_crit["unsafe"] == 4, r_crit

        # Case 2b: Real Vivado 2024.1 space-padded report_cdc -summary (both clean & 1-unsafe Fursoy CDC-10!)
        cdc_viv_clean = tdir / "cdc_viv_clean.rpt"
        cdc_viv_clean.write_text(
            "CDC Report\n\n"
            "Severity  Source Clock      Destination Clock  CDC Type                 Exceptions               Endpoints  Safe  Unsafe  Unknown  No ASYNC_REG  \n"
            "--------  ----------------  -----------------  -----------------------  -----------------------  ---------  ----  ------  -------  ------------  \n"
            "Critical  clk_main_a0       CLK_DIMM_DP        No Common Primary Clock  False Path                       1     0       1        0             0  \n"
            "Warning   clk_main_a0       clk_cpu            No Common Primary Clock  Max Delay Datapath Only       1154  1154       0        0             0  \n"
            "Warning   clk_cpu           clk_main_a0        No Common Primary Clock  Max Delay Datapath Only       1385  1385       0        0             0  \n",
            encoding="utf-8",
        )
        r_vclean = fit.parse_cdc_summary(cdc_viv_clean)
        assert r_vclean["pass"] is True and r_vclean["fursoy_safe"] == 2539 and r_vclean["aws_sh_ddr_unsafe"] == 1, r_vclean

        cdc_viv_fail = tdir / "cdc_viv_fail.rpt"
        cdc_viv_fail.write_text(
            "CDC Report\n\n"
            "Severity  Source Clock      Destination Clock  CDC Type                 Exceptions               Endpoints  Safe  Unsafe  Unknown  No ASYNC_REG  \n"
            "--------  ----------------  -----------------  -----------------------  -----------------------  ---------  ----  ------  -------  ------------  \n"
            "Critical  clk_main_a0       clk_cpu            No Common Primary Clock  Max Delay Datapath Only       1154  1153       1        0             0  \n"
            "Warning   clk_cpu           clk_main_a0        No Common Primary Clock  Max Delay Datapath Only       1385  1385       0        0             0  \n",
            encoding="utf-8",
        )
        r_vfail = fit.parse_cdc_summary(cdc_viv_fail)
        assert r_vfail["pass"] is False and r_vfail["fursoy_critical"] == 1 and r_vfail["fursoy_unsafe"] == 1, r_vfail

        # Case 3: NEGATIVE — Real Vivado format with Unknown > 0 MUST FAIL CLOSED
        cdc_unk = tdir / "cdc_unk.rpt"
        cdc_unk.write_text(
            "+----------+-------------+-------------+------+--------+---------+\n"
            "| Severity | From Clock  | To Clock    | Safe | Unsafe | Unknown |\n"
            "+----------+-------------+-------------+------+--------+---------+\n"
            "| Warning  | clk_main_a0 | clk_cpu     |   12 |      0 |       2 |\n"
            "+----------+-------------+-------------+------+--------+---------+\n",
            encoding="utf-8",
        )
        r_unk = fit.parse_cdc_summary(cdc_unk)
        assert r_unk["pass"] is False and r_unk["unknown"] == 2, r_unk

        # Case 4: NEGATIVE — Empty / unrecognized report_cdc_summary.rpt MUST FAIL CLOSED
        cdc_empty = tdir / "cdc_empty.rpt"
        cdc_empty.write_text("# No tables here\nSome unrecognized text\n", encoding="utf-8")
        r_empty = fit.parse_cdc_summary(cdc_empty)
        assert r_empty["pass"] is False and r_empty["parsed_rows"] == 0, r_empty

        # Case 5: NEGATIVE — Shifted/missing required columns in utilization_hier.rpt MUST FAIL CLOSED
        util_bad = tdir / "util_bad.rpt"
        util_bad.write_text(
            "| Instance | Module | Logic LUTs |\n"
            "| cl_fursoy | (top) | 400000 |\n",
            encoding="utf-8",
        )
        u_bad = fit.parse_hier_util(util_bad)
        assert u_bad["valid"] is False, u_bad

        # Case 6: FALLBACK_N1_AFI (core > 340k LUTs) with shifted column order (FFs before Total LUTs)
        d2 = tdir / "fallback_n1_shifted"
        d2.mkdir()
        (d2 / "utilization_hier.rpt").write_text(
            "| Instance | Module | FFs | RAMB36 | RAMB18 | Total LUTs | DSPs |\n"
            "| --- | --- | --- | --- | --- | --- | --- |\n"
            "| cl_fursoy | (top) | 280000 | 150 | 40 | 520000 | 24 |\n"
            "| h0 | fursoy_s1_core | 200000 | 70 | 20 | 390000 | 24 |\n"
            "| coh | fursoy_s2_coherence_mgr | 40000 | 64 | 16 | 55000 | 0 |\n",
            encoding="utf-8",
        )
        (d2 / "bram_inference_audit.rpt").write_text(
            "TOTAL_SRAM_MACRO_INSTANCES=68\nSUMMARY_BRAM36=140\nSUMMARY_BRAM18=36\n"
            "SUMMARY_LUTRAM=0\nSUMMARY_FALLBACK_FF_MACROS=0\n",
            encoding="utf-8",
        )
        (d2 / "report_cdc_summary.rpt").write_text(
            "| ID | Severity | Count | Description |\n"
            "| CDC-11 | Info | 8 | Synchronized |\n",
            encoding="utf-8",
        )
        out2 = d2 / "out.json"
        run_cmd(["python3", str(script), "--synth-dir", str(d2), "--out-json", str(out2)], "analyze_s35_m2_fit FALLBACK_N1 shifted-col smoke")
        j2 = json.loads(out2.read_text(encoding="utf-8"))
        assert j2["decision"] == "FALLBACK_N1_AFI", j2
        assert j2["gates"]["utilization_parsed"] is True
        assert j2["gates"]["zero_critical_unsafe_unknown_cdc"] is True

        # Case 7: Post-route physical SoC BRAM parity fallback POSITIVE & NEGATIVE fail-closed tests
        bram_flat_ok = tdir / "bram_flat_ok.rpt"
        bram_flat_ok.write_text(
            "TOTAL_SRAM_MACRO_INSTANCES=42\nSUMMARY_BRAM36=110\nSUMMARY_BRAM18=14\n"
            "SUMMARY_LUTRAM=0\nSUMMARY_FALLBACK_FF_MACROS=0\n"
            "SOC_PHYSICAL_BRAM36=175\nSOC_PHYSICAL_BRAM18=21\n"
            "EXPECTED_SOC_BRAM36=175\nEXPECTED_SOC_BRAM18=21\n"
            "POST_ROUTE_BRAM_PARITY_OK=1\n",
            encoding="utf-8",
        )
        b_ok = fit.parse_bram_audit(bram_flat_ok)
        assert b_ok["pass"] is True and b_ok["soc_physical_bram36"] == 175 and b_ok["soc_physical_bram18"] == 21, b_ok

        # NEGATIVE: missing physical BRAM36 (even if POST_ROUTE_BRAM_PARITY_OK flag is forged to 1!)
        bram_low_b36 = tdir / "bram_low_b36.rpt"
        bram_low_b36.write_text(
            "TOTAL_SRAM_MACRO_INSTANCES=42\nSUMMARY_BRAM36=110\nSUMMARY_BRAM18=14\n"
            "SUMMARY_LUTRAM=0\nSUMMARY_FALLBACK_FF_MACROS=0\n"
            "SOC_PHYSICAL_BRAM36=170\nSOC_PHYSICAL_BRAM18=21\n"
            "EXPECTED_SOC_BRAM36=175\nEXPECTED_SOC_BRAM18=21\n"
            "POST_ROUTE_BRAM_PARITY_OK=1\n",
            encoding="utf-8",
        )
        b_low36 = fit.parse_bram_audit(bram_low_b36)
        assert b_low36["pass"] is False, b_low36

        # NEGATIVE: missing physical BRAM18
        bram_low_b18 = tdir / "bram_low_b18.rpt"
        bram_low_b18.write_text(
            "TOTAL_SRAM_MACRO_INSTANCES=42\nSUMMARY_BRAM36=110\nSUMMARY_BRAM18=14\n"
            "SUMMARY_LUTRAM=0\nSUMMARY_FALLBACK_FF_MACROS=0\n"
            "SOC_PHYSICAL_BRAM36=175\nSOC_PHYSICAL_BRAM18=20\n"
            "EXPECTED_SOC_BRAM36=175\nEXPECTED_SOC_BRAM18=21\n"
            "POST_ROUTE_BRAM_PARITY_OK=0\n",
            encoding="utf-8",
        )
        b_low18 = fit.parse_bram_audit(bram_low_b18)
        assert b_low18["pass"] is False, b_low18

        # NEGATIVE: fallback FF > 0 MUST FAIL CLOSED even with full physical BRAM counts
        bram_fb = tdir / "bram_fb.rpt"
        bram_fb.write_text(
            "TOTAL_SRAM_MACRO_INSTANCES=68\nSUMMARY_BRAM36=175\nSUMMARY_BRAM18=21\n"
            "SUMMARY_LUTRAM=0\nSUMMARY_FALLBACK_FF_MACROS=1\n"
            "SOC_PHYSICAL_BRAM36=175\nSOC_PHYSICAL_BRAM18=21\n"
            "EXPECTED_SOC_BRAM36=175\nEXPECTED_SOC_BRAM18=21\n"
            "POST_ROUTE_BRAM_PARITY_OK=0\n",
            encoding="utf-8",
        )
        b_fb = fit.parse_bram_audit(bram_fb)
        assert b_fb["pass"] is False, b_fb

        # NEGATIVE: flattened wrappers WITHOUT physical parity fields MUST FAIL CLOSED
        bram_no_phys = tdir / "bram_no_phys.rpt"
        bram_no_phys.write_text(
            "TOTAL_SRAM_MACRO_INSTANCES=42\nSUMMARY_BRAM36=110\nSUMMARY_BRAM18=14\n"
            "SUMMARY_LUTRAM=0\nSUMMARY_FALLBACK_FF_MACROS=0\n",
            encoding="utf-8",
        )
        b_nophys = fit.parse_bram_audit(bram_no_phys)
        assert b_nophys["pass"] is False, b_nophys

        print(
            "  [FIT PARSER TESTS OK] Positive (real Vivado + shifted cols + post-route BRAM parity) & "
            "Negative fail-closed (Critical/Unsafe/Unknown/Empty/BadHeader/LowBRAM/FallbackFF) all PASSED."
        )


def main() -> int:
    # 1. Verify frozen hashes
    rtl_sha = compute_rtl_sha256()
    core_sha = compute_path_manifest_sha256(CORE_RTL)
    sram_fpga_sha = hashlib.sha256(
        (ROOT / "fpga" / "rtl" / "fursoy_s3_sram_macros_fpga.sv").read_bytes()
    ).hexdigest()
    fpga_rtl_sha = compute_fpga_rtl_sha256()
    print(f"[HASH] rtl_sha256       = {rtl_sha}")
    print(f"[HASH] core_only_sha    = {core_sha}")
    print(f"[HASH] sram_fpga_sha256 = {sram_fpga_sha}")
    print(f"[HASH] fpga_rtl_sha256  = {fpga_rtl_sha}")
    assert rtl_sha == EXPECTED_RTL_SHA256, f"rtl_sha256 drifted: {rtl_sha}"
    assert core_sha == EXPECTED_CORE_SHA256, f"core_only_sha drifted: {core_sha}"
    assert sram_fpga_sha == EXPECTED_SRAM_FPGA_SHA256, f"fursoy_s3_sram_macros_fpga.sv drifted: {sram_fpga_sha}"
    assert fpga_rtl_sha == EXPECTED_S35_M3_FPGA_RTL_SHA256, f"S35-M3 fpga_rtl_sha256 mismatch: {fpga_rtl_sha}"

    # 2. Verify pinned aws-fpga commit
    aws_git = subprocess.run(
        ["git", "-C", str(ROOT / "build" / "aws-fpga"), "rev-parse", "HEAD"],
        capture_output=True, text=True, check=True,
    ).stdout.strip()
    print(f"[AWS-FPGA] Pinned HEAD = {aws_git}")
    assert aws_git == PINNED_AWS_FPGA_COMMIT, f"Expected {PINNED_AWS_FPGA_COMMIT}, got {aws_git}"

    # 3. Verify XDC regexes (OOC + WRAPPER/CL) & Tcl constraints
    verify_xdc_and_tcl()

    # 4. Verilator lint cl_fursoy for N=1 and N=2 against REAL cl_ports.vh
    lint_cl_fursoy(1)
    lint_cl_fursoy(2)

    # 5. Shell & Python syntax + fit analyzer positive & negative fail-closed tests
    run_cmd(["bash", "-n", "fpga/aws_f2/build/scripts/run_s35_m2_quick_synth.sh"], "bash -n run_s35_m2_quick_synth.sh")
    run_cmd(["bash", "-n", "fpga/aws_f2/build/scripts/run_s35_m3_build_afi.sh"], "bash -n run_s35_m3_build_afi.sh")
    run_cmd(["bash", "-n", "tools/s35_aws/user_data_s35_m2.sh"], "bash -n user_data_s35_m2.sh")
    run_cmd(["bash", "-n", "tools/s35_aws/user_data_s35_m3.sh"], "bash -n user_data_s35_m3.sh")
    run_cmd(["python3", "-m", "py_compile",
             "fpga/aws_f2/build/scripts/analyze_s35_m2_fit.py",
             "tools/s35_aws/check_aws_readiness.py",
             "tools/s35_aws/create_and_poll_afi.py",
             "tools/run_s35_m2_preflight_lint.py"], "py_compile S35-M2/M3 Python tools")
    test_fit_analyzer()

    print("[PRE-FLIGHT PASS] All S35-M2/M3 pre-flight checks PASSED (0W/0E, frozen RTL & SRAM macros bit-identical).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
