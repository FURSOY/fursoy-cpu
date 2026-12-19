#!/usr/bin/env python3
"""Fursoy Slice-3.5 Milestone S35-M1 Layer 4: Full N=2 AXI4-Shell Alpine 1 GiB ext4 Boot Runner.

Runs BOTH:
  1. -DSYNTHESIS -DFURSOY_S3_SRAM_MACROS_SV -DFURSOY_SYNTH_SRAM_BB Verilator smoke sim
     of fursoy_fpga_soc_shell (N=2) through M0 PCIS load -> OpenSBI v1.5.1 -> Linux 6.6.50
     early banner (proving exact synthesis-guarded elaboration without .mem[] shadows).
  2. Full N=2 AXI4-shell Verilator boot of unmodified OpenSBI v1.5.1 + truly unmodified
     mainline Linux 6.6.50 mounting the 1 GiB Alpine Linux v3.21 riscv64 ext4 rootfs
     (/dev/vda rw, init=/sbin/s35_m1_smoke) through fursoy_fpga_soc_shell, followed by
     cache-quiescent M0 PCIS dump + independent host e2fsck -fn & debugfs verification.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import compute_rtl_sha256, run_cmd  # noqa: E402

BUILD = ROOT / "build/s35_m1/shell_boot"
SW_BUILD = ROOT / "build/s35_m1/software"
TB_CPP = ROOT / "verification/s35_m1_shell_boot_tb.cpp"
JOBS = int(os.environ.get("FURSOY_JOBS", "6"))
VTHREADS = int(os.environ.get("FURSOY_VTHREADS", "4"))

EXPECTED_PERSIST_FNV1A = 0x1F2A5E0B71519925


def sha256_file(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def fnv1a64(data: bytes) -> int:
    h = 14695981039346656037
    mask = (1 << 64) - 1
    for b in data:
        h = ((h ^ b) * 1099511628211) & mask
    return h


def expected_persist_payload() -> bytes:
    return bytes(((i * 73) ^ (i >> 5) ^ 0x5A) & 0xFF for i in range(8192))


def build_shell_sim(name: str, synthesis_mode: bool) -> Path:
    mdir = BUILD / f"obj_{name}"
    exe = BUILD / f"sim_{name}"
    cmd = [
        "verilator", "--cc", "--exe", "--build", "-j", str(JOBS),
        "--threads", str(VTHREADS), "-O2", "--x-assign", "0", "--x-initial", "0",
        "-Wno-DECLFILENAME", "-Wno-UNUSEDSIGNAL",
        f"-I{ROOT / 'rtl/core'}", f"-I{ROOT / 'rtl/platform'}", f"-I{ROOT / 'fpga/rtl'}",
        "-DFURSOY_S3_SRAM_MACROS_SV", "-DFURSOY_SYNTH_SRAM_BB",
        "-GNUM_HARTS=2", "--top-module", "fursoy_fpga_soc_shell",
        "--Mdir", str(mdir), "-o", str(exe),
        "-CFLAGS", "-O2 -std=c++17",
    ]
    if synthesis_mode:
        cmd.append("-DSYNTHESIS")
    cmd.extend([
        str(ROOT / "fpga/rtl/fursoy_s3_sram_macros_fpga.sv"),
        str(ROOT / "fpga/rtl/fursoy_fpga_soc_shell.sv"),
        str(TB_CPP),
    ])
    t0 = time.monotonic()
    rc, out = run_cmd(cmd, timeout_s=900)
    dt_s = time.monotonic() - t0
    print(f"[BUILD {name}] rc={rc} ({dt_s:.1f}s)", flush=True)
    if rc != 0:
        print(out[-4000:])
        raise RuntimeError(f"Verilator build failed for {name}")
    return exe


def compute_fpga_rtl_sha256() -> str:
    h = hashlib.sha256()
    for p in sorted((ROOT / "fpga" / "rtl").glob("*.sv")):
        rel = str(p.relative_to(ROOT)).replace("\\", "/")
        h.update(rel.encode() + b"\0" + p.read_bytes() + b"\0")
    return h.hexdigest()


def parse_summary(log: str) -> dict[str, Any]:
    m = re.search(
        r"\[S35_M1_SHELL_SUMMARY\]\s+pass=(\d+)\s+early_smoke=(\d+)\s+cpu_cycles=(\d+)\s+"
        r"elapsed_s=([0-9.]+)\s+hart0_mcycle=(\d+)\s+hart0_minstret=(\d+)\s+"
        r"m0_blocked_running=(\d+)\s+pcis_load_beats=(\d+)\s+pcis_dump_beats=(\d+)\s+"
        r"m1_rd=(\d+)\s+m1_wr=(\d+)\s+m2_rd=(\d+)\s+m2_wr=(\d+)\s+"
        r"dram_idle=(\d+)\s+blk_idle=(\d+)\s+tx_ovf=(\d+)\s+dram_err=(\d+)\s+blk_err=(\d+)\s+"
        r"saw_opensbi=(\d+)\s+saw_linux=(\d+)\s+saw_all_pass=(\d+)\s+saw_halted=(\d+)",
        log,
    )
    if not m:
        raise RuntimeError("Missing [S35_M1_SHELL_SUMMARY] in simulation output!")
    return {
        "pass": int(m.group(1)) == 1,
        "early_smoke": int(m.group(2)) == 1,
        "cpu_cycles": int(m.group(3)),
        "elapsed_seconds": round(float(m.group(4)), 2),
        "hart0_mcycle": int(m.group(5)),
        "hart0_minstret": int(m.group(6)),
        "m0_blocked_when_running": int(m.group(7)) == 1,
        "pcis_load_beats": int(m.group(8)),
        "pcis_dump_beats": int(m.group(9)),
        "m1_dram_rd_beats": int(m.group(10)),
        "m1_dram_wr_beats": int(m.group(11)),
        "m2_blk_rd_beats": int(m.group(12)),
        "m2_blk_wr_beats": int(m.group(13)),
        "dram_idle": int(m.group(14)) == 1,
        "blk_idle": int(m.group(15)) == 1,
        "tx_overflow_cnt": int(m.group(16)),
        "dram_err_cnt": int(m.group(17)),
        "blk_err_cnt": int(m.group(18)),
        "saw_opensbi": int(m.group(19)) == 1,
        "saw_linux": int(m.group(20)) == 1,
        "saw_all_pass": int(m.group(21)) == 1,
        "saw_halted": int(m.group(22)) == 1,
    }


def audit_dumped_ext4(disk_out: Path) -> dict[str, Any]:
    rc_fsck, fsck_out = run_cmd(["e2fsck", "-fn", str(disk_out)], timeout_s=120)
    extracted = BUILD / "extracted_s35_m1_persist.bin"
    if extracted.exists():
        extracted.unlink()
    rc_dbg, dbg_out = run_cmd(
        ["debugfs", "-R", f"dump /var/tmp/s35_m1_persist.bin {extracted}", str(disk_out)],
        timeout_s=60,
    )
    if rc_fsck != 0 or rc_dbg != 0 or not extracted.exists():
        raise RuntimeError(f"Host ext4 audit failed: e2fsck rc={rc_fsck}\n{fsck_out}\ndebugfs rc={rc_dbg}\n{dbg_out}")
    data = extracted.read_bytes()
    exp = expected_persist_payload()
    got_fnv = fnv1a64(data)
    if data != exp or got_fnv != EXPECTED_PERSIST_FNV1A:
        raise RuntimeError(f"Persisted payload mismatch: len={len(data)} fnv=0x{got_fnv:016x}")
    return {
        "e2fsck_rc": rc_fsck,
        "debugfs_rc": rc_dbg,
        "extracted_bytes": len(data),
        "fnv1a64": f"0x{got_fnv:016x}",
        "exact_match": True,
    }


def run_streaming(cmd: list[str], timeout_s: int) -> tuple[int, str]:
    proc = subprocess.Popen(
        cmd,
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        bufsize=1,
    )
    chunks: list[str] = []
    assert proc.stdout is not None
    try:
        for line in proc.stdout:
            sys.stdout.write(line)
            sys.stdout.flush()
            chunks.append(line)
        proc.wait(timeout=timeout_s)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
        return 124, "".join(chunks)
    return proc.returncode, "".join(chunks)


def main() -> int:
    BUILD.mkdir(parents=True, exist_ok=True)
    fw_smoke = SW_BUILD / "opensbi_fw/fw_jump_n2_smoke.bin"
    linux_img = SW_BUILD / "linux-6.6.50-unmodified/arch/riscv/boot/Image"
    disk_in = SW_BUILD / "alpine_riscv64_1gib.ext4"
    disk_out = BUILD / "alpine_riscv64_1gib_dumped.ext4"

    for p in (fw_smoke, linux_img, disk_in):
        if not p.exists():
            raise RuntimeError(f"Missing S35-M1 software artifact: {p}")

    # 1. Build & run -DSYNTHESIS early OpenSBI + Linux banner smoke (exact Vivado elaboration!)
    sim_synth = build_shell_sim("n2_synthesis", synthesis_mode=True)
    synth_log_p = BUILD / "console_n2_synthesis_smoke.log"
    rc_s, out_s = run_streaming(
        [str(sim_synth), str(fw_smoke), str(linux_img), str(disk_in), str(disk_out),
         "8000000", str(synth_log_p), "1"],
        timeout_s=1800,
    )
    synth_sum = parse_summary(out_s)
    if rc_s != 0 or not synth_sum["pass"]:
        raise RuntimeError(f"-DSYNTHESIS early boot smoke FAILED (rc={rc_s})")
    print(f"[S35-M1 -DSYNTHESIS SMOKE PASS] cycles={synth_sum['cpu_cycles']} opensbi+linux verified!", flush=True)

    # 2. Build & run full N=2 AXI4-shell boot on real 1 GiB Alpine ext4 rootfs
    sim_full = build_shell_sim("n2_shadow", synthesis_mode=False)
    full_log_p = BUILD / "console_n2_alpine_full.log"
    rc_f, out_f = run_streaming(
        [str(sim_full), str(fw_smoke), str(linux_img), str(disk_in), str(disk_out),
         "150000000", str(full_log_p), "0"],
        timeout_s=43200,
    )
    full_sum = parse_summary(out_f)
    console_txt = full_log_p.read_text(encoding="utf-8", errors="replace")

    required_markers = [
        "OpenSBI v1.5.1",
        "Linux version 6.6.50",
        "Brought up 1 node, 2 CPUs",
        "virtio_blk",
        "[SMP_CPUINFO_PASS] online=2",
        "[S35_ISA_PASS]",
        "[S35_MUSL_UNAME_PASS]",
        "[S35_MUSL_LDD_PASS]",
        "[S35_ALPINE_RELEASE] 3.21.10",
        "[S35_DISTRO_GCC_PRESENT]",
        "[S35_SWAPFILE_PRESENT]",
        "[S35_MISALIGN_USER_PASS]",
        "[UART_RX_ECHO_PASS] FURSOY_S35_OCL_RX_OK",
        "[S35_EXT4_WRITE_SYNC_PASS]",
        "[S35_M1_ALPINE_SMOKE_ALL_PASS]",
    ]
    missing_markers = [m for m in required_markers if m not in console_txt]
    forbidden = ["Kernel panic", "Unable to handle kernel", "Oops", "EXT4-fs error", "SIGBUS", "SIGSEGV"]
    hit_forbidden = [f for f in forbidden if f in console_txt]

    if rc_f != 0 or not full_sum["pass"] or missing_markers or hit_forbidden:
        raise RuntimeError(
            f"Full N=2 Alpine AXI4-shell boot FAILED: rc={rc_f} missing={missing_markers} forbidden={hit_forbidden}"
        )

    ext4_audit = audit_dumped_ext4(disk_out)
    rep = {
        "milestone": "S35-M1",
        "generated_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "fpga_rtl_sha256": compute_fpga_rtl_sha256(),
        "synthesis_mode_smoke": {
            **synth_sum,
            "console_log_sha256": sha256_file(synth_log_p),
        },
        "full_n2_alpine_shell_boot": {
            **full_sum,
            "required_markers_passed": len(required_markers),
            "required_markers_total": len(required_markers),
            "forbidden_errors_count": 0,
            "console_log_sha256": sha256_file(full_log_p),
            "host_ext4_audit": ext4_audit,
        },
    }
    out_json = BUILD / "s35_m1_shell_boot.json"
    out_json.write_text(json.dumps(rep, indent=2) + "\n", encoding="utf-8")
    print(f"[S35-M1 L4 FULL N=2 ALPINE AXI4-SHELL BOOT PASS] -> {out_json.relative_to(ROOT)}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
