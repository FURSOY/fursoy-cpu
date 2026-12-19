#!/usr/bin/env python3
"""Fursoy Slice-3.5 S35-M5 Local Pre-Flight Verification Suite.

Verifies:
  1. Canonical `rtl/**` SHA-256 (`3991ab6c...`) & `fpga/rtl/**` SHA-256 (`e0b4f96d...`)
     are 100% intact.
  2. `software/fpga/host/fursoy_f2_ctl.c` compiles cleanly with `-Wall -Wextra -Werror -O2`
     (and cleans the source dir afterward so no binary artifact pollutes git).
  3. Comprehensive mock-PCI unit tests backed by 4 KiB BAR0 + 6 GiB sparse BAR4 mmap files:
     - Exact BAR0 OCL register offsets (0x00..0x38), REG_MAGIC enforcement, 64-bit telemetry
     - `set-blk-cap` RW under reset + fail-closed refusal when running or > 2 GiB
     - Fail-closed BAR4 safety guard negative matrix (8 distinct violation modes!)
     - Positive BAR4 load `--verify` & `dump-file` round-trip at BOTH `0x0000_0000` (M1 DRAM)
       and `0x1_0000_0000` (+4 GiB M2 VirtIO-blk window) with exact SHA-256 & byte parity
     - UART TX drain, RX push (incl. refusal under reset), and `console` daemon smoke
  4. `tools/s35_aws/prepare_s35_m5_bundle.py`: builds & verifies clean `build/s35_m5/`
     N=1 25MHz OpenSBI + unmodified Linux 6.6.50 + 1 GiB Alpine ext4 (`e2fsck -fn rc==0`,
     full POSIX CoreMark C sources staged, ZERO prebuilt CoreMark binary).
  5. `bash -n`, `py_compile`, and cloud-safety invariant checks (`WATCHDOG_MINUTES:-150`,
     early `trap cleanup EXIT`, `set +eu` in `cleanup()`).
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(ROOT / "tools" / "s35_aws"))
from s1_rtl_manifest import CORE_RTL, compute_path_manifest_sha256  # noqa: E402
from s2_verilator_lib import compute_rtl_sha256  # noqa: E402
import run_s35_m5_fpga as m5  # noqa: E402

EXPECTED_RTL_SHA256 = "3991ab6caae41c204830ddb4298c999c77eca9c5e457d3d6338a6bcbcdd6797e"
EXPECTED_CORE_SHA256 = "171d2de12283c0fc50d511959650f23d3af8396ff300215811a14c871f7893b7"
EXPECTED_FPGA_RTL_SHA256 = "e0b4f96d5c270556e0525750c3b7f7a16346d874ab0d1d573a2933fa4b17e544"

# Exact BAR0 register offsets (must match fursoy_fpga_ocl_uart_ctrl.sv)
REG_CTRL          = 0x00
REG_STAT          = 0x04
REG_UART_TX       = 0x08
REG_UART_RX       = 0x0C
REG_TX_OVF        = 0x10
REG_BLK_CAP_LO    = 0x14
REG_BLK_CAP_HI    = 0x18
REG_DRAM_ERR      = 0x1C
REG_BLK_ERR       = 0x20
REG_MCYCLE_LO     = 0x24
REG_MCYCLE_HI     = 0x28
REG_MINSTRET_LO   = 0x2C
REG_MINSTRET_HI   = 0x30
REG_MAGIC         = 0x34
REG_DIAG          = 0x38
REG_DBG_PC_LO     = 0x40
REG_DBG_PC_HI     = 0x44
REG_DBG_CORE_STAT = 0x48
REG_DBG_MEM_STAT  = 0x4C

SHELL_MAGIC = 0x46555235
STAT_SAFE_N1 = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 6) | (1 << 8)


def compute_fpga_rtl_sha256() -> str:
    h = hashlib.sha256()
    for p in sorted((ROOT / "fpga" / "rtl").glob("*.sv")):
        rel = p.relative_to(ROOT).as_posix()
        h.update(rel.encode("utf-8") + b"\0" + p.read_bytes() + b"\0")
    return h.hexdigest()


def run_cmd(cmd: list[str], label: str, expect_ok: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, check=False)
    if expect_ok and proc.returncode != 0:
        raise RuntimeError(f"{label} failed (rc={proc.returncode}):\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
    if not expect_ok and proc.returncode == 0:
        raise RuntimeError(f"{label} unexpectedly SUCCEEDED (expected fail-closed non-zero!):\n{proc.stdout}")
    return proc


def write_u32(path: Path, off: int, val: int) -> None:
    with path.open("r+b") as f:
        f.seek(off)
        f.write(struct.pack("<I", val & 0xFFFFFFFF))


def read_u32(path: Path, off: int) -> int:
    with path.open("rb") as f:
        f.seek(off)
        return struct.unpack("<I", f.read(4))[0]


def run_mock_pci_tests(ctl_bin: Path) -> None:
    print("[S35-M5 TEST] Running mock-PCI BAR0/BAR4 unit & fail-closed safety guard tests...")
    with tempfile.TemporaryDirectory() as td:
        tdir = Path(td)
        bar0 = tdir / "bar0.bin"
        bar4 = tdir / "bar4.bin"

        # 4 KiB BAR0 + 6 GiB sparse BAR4 (0 disk blocks until touched; tests real +4 GiB offset!)
        bar0.write_bytes(b"\x00" * 4096)
        with bar4.open("wb") as f:
            f.truncate(0x1_8000_0000)

        base = [str(ctl_bin), "--bar0-file", str(bar0), "--bar4-file", str(bar4)]

        # 1. Wrong REG_MAGIC must fail closed
        write_u32(bar0, REG_MAGIC, 0xDEADBEEF)
        run_cmd(base + ["status"], "Reject bad REG_MAGIC", expect_ok=False)

        # 2. Populate valid BAR0 register map & verify JSON decode
        write_u32(bar0, REG_MAGIC, SHELL_MAGIC)
        write_u32(bar0, REG_CTRL, 0x00000003)  # cpu_rst=1, frontend_en=1
        write_u32(bar0, REG_STAT, STAT_SAFE_N1)
        write_u32(bar0, REG_TX_OVF, 0)
        write_u32(bar0, REG_DRAM_ERR, 0)
        write_u32(bar0, REG_BLK_ERR, 0)
        write_u32(bar0, REG_MCYCLE_LO, 0x89ABCDEF)
        write_u32(bar0, REG_MCYCLE_HI, 0x01234567)
        write_u32(bar0, REG_MINSTRET_LO, 0x11223344)
        write_u32(bar0, REG_MINSTRET_HI, 0x00000005)
        write_u32(bar0, REG_DIAG, 0x00000001)
        # Hart 0 Debug-Tap registers (0x40..0x4C) with distinct non-trivial bitfields
        write_u32(bar0, REG_DBG_PC_LO, 0x80201234)
        write_u32(bar0, REG_DBG_PC_HI, 0xFFFFFFFF)
        exp_core_stat = (
            (1 << 0)           # rob_empty=1
            | (0 << 1)         # rob_full=0
            | (0x5A << 2)      # rob_count=90
            | (1 << 10)        # priv_mode=1 (S-mode)
            | (1 << 12)        # sstatus_sie=1
            | (1 << 13)        # lq_wait_trans_any=1
            | (0 << 14)        # sq_wait_trans_any=0
            | (1 << 15)        # sq_empty=1
            | (0 << 16)        # l1d_quiescent=0
            | (1 << 17)        # amo_line_lock_q=1
            | (5 << 18)        # amo_state_q=5
            | (2 << 21)        # sc_state_q=2
            | (3 << 23)        # ptw_state=3
            | (1 << 26)        # trt_any_valid=1
            | (1 << 27)        # l1d_mshr_valid_any=1
        )
        exp_mem_stat = (
            (1 << 0)           # itlb_busy=1
            | (0 << 1)         # l1i_mshr_valid_any=0
            | (1 << 2)         # l1d_wbb_valid_any=1
            | (1 << 3)         # coh_dmshr_valid_any=1
            | (0 << 4)         # coh_snoop_active=0
            | (1 << 5)         # coh_dma_busy=1
            | (1 << 6)         # port2_busy=1
            | (0 << 7)         # port3_busy=0
            | (1 << 8)         # p3_dtlb_retry_q=1
            | (1 << 9)         # dtlb_miss_alloc_o=1
            | (13 << 10)       # lq_count=13
        )
        write_u32(bar0, REG_DBG_CORE_STAT, exp_core_stat)
        write_u32(bar0, REG_DBG_MEM_STAT, exp_mem_stat)

        st = json.loads(run_cmd(base + ["status", "--json"], "status --json").stdout)
        assert st["magic"] == "0x46555235", st
        assert st["num_harts"] == 1 and st["bar4_safe"] is True, st
        assert st["hart0_mcycle"] == 0x0123456789ABCDEF, st
        assert st["hart0_minstret"] == 0x0000000511223344, st
        assert st["diag_wfi_sleep"] == 1 and st["diag_retire_exc"] == 0, st
        assert st["dbg_pc"] == "0xffffffff80201234", st
        assert st["dbg_core_stat_raw"] == f"0x{exp_core_stat:08x}", st
        assert st["dbg_mem_stat_raw"] == f"0x{exp_mem_stat:08x}", st
        dc = st["dbg_core_stat"]
        assert dc == {
            "rob_empty": 1, "rob_full": 0, "rob_count": 0x5A, "priv_mode": 1,
            "sstatus_sie": 1, "lq_wait_trans_any": 1, "sq_wait_trans_any": 0,
            "sq_empty": 1, "l1d_quiescent": 0, "amo_line_lock_q": 1,
            "amo_state_q": 5, "sc_state_q": 2, "ptw_state": 3,
            "trt_any_valid": 1, "l1d_mshr_valid_any": 1,
        }, dc
        dm = st["dbg_mem_stat"]
        assert dm == {
            "itlb_busy": 1, "l1i_mshr_valid_any": 0, "l1d_wbb_valid_any": 1,
            "coh_dmshr_valid_any": 1, "coh_snoop_active": 0, "coh_dma_busy": 1,
            "port2_busy": 1, "port3_busy": 0, "p3_dtlb_retry_q": 1,
            "dtlb_miss_alloc_o": 1, "lq_count": 13,
        }, dm

        # 3. set-blk-cap under reset succeeds; >2 GiB fails; while running fails
        run_cmd(base + ["set-blk-cap", "2097152"], "set-blk-cap 2097152")
        assert read_u32(bar0, REG_BLK_CAP_LO) == 2097152
        assert read_u32(bar0, REG_BLK_CAP_HI) == 0
        run_cmd(base + ["set-blk-cap", "5000000"], "set-blk-cap >2GiB reject", expect_ok=False)

        # 4. Prepare multi-pattern test payload & test POSITIVE BAR4 load+verify+dump (M1 DRAM & M2 +4 GiB)
        payload = bytes((i * 131 + 17) & 0xFF for i in range(65536 + 37))
        payload_path = tdir / "payload.bin"
        payload_path.write_bytes(payload)
        exp_sha = hashlib.sha256(payload).hexdigest()

        # M1 DRAM @ 0x0020_0000
        out_m1 = run_cmd(
            base + ["load-file", "--bar4-offset", "0x200000", "--file", str(payload_path), "--bar4-window", "dram", "--verify"],
            "BAR4 M1 DRAM load+verify",
        ).stdout
        assert exp_sha in out_m1, out_m1
        dump_m1 = tdir / "dump_m1.bin"
        out_dm1 = run_cmd(
            base + ["dump-file", "--bar4-offset", "0x200000", "--size", str(len(payload)), "--bar4-window", "dram", "--out", str(dump_m1)],
            "BAR4 M1 DRAM dump",
        ).stdout
        assert exp_sha in out_dm1 and dump_m1.read_bytes() == payload

        # M2 VirtIO-blk @ 0x1_0000_0000 (+4 GiB exact 64-bit mmap offset!)
        out_m2 = run_cmd(
            base + ["load-file", "--bar4-offset", "0x100000000", "--file", str(payload_path), "--bar4-window", "blk", "--verify"],
            "BAR4 M2 +4GiB VirtIO-blk load+verify",
        ).stdout
        assert exp_sha in out_m2, out_m2
        dump_m2 = tdir / "dump_m2.bin"
        out_dm2 = run_cmd(
            base + ["dump-file", "--bar4-offset", "0x100000000", "--size", str(len(payload)), "--bar4-window", "blk", "--out", str(dump_m2)],
            "BAR4 M2 +4GiB VirtIO-blk dump",
        ).stdout
        assert exp_sha in out_dm2 and dump_m2.read_bytes() == payload

        # 5. NEGATIVE FAIL-CLOSED BAR4 SAFETY MATRIX (8 violation cases!)
        unsafe_cases = [
            ("ctrl_cpu_rst=0", 0x00000002, STAT_SAFE_N1),
            ("stat_cpu_rst=0", 0x00000003, STAT_SAFE_N1 & ~(1 << 0)),
            ("mmcm_locked=0",  0x00000003, STAT_SAFE_N1 & ~(1 << 1)),
            ("ddr_ready=0",    0x00000003, STAT_SAFE_N1 & ~(1 << 2)),
            ("blk_idle=0",     0x00000003, STAT_SAFE_N1 & ~(1 << 3)),
            ("dram_idle=0",    0x00000003, STAT_SAFE_N1 & ~(1 << 6)),
        ]
        for name, cval, sval in unsafe_cases:
            write_u32(bar0, REG_CTRL, cval)
            write_u32(bar0, REG_STAT, sval)
            run_cmd(
                base + ["load-file", "--bar4-offset", "0x0", "--file", str(payload_path), "--bar4-window", "dram"],
                f"BAR4 load refused when {name}",
                expect_ok=False,
            )
            run_cmd(
                base + ["dump-file", "--bar4-offset", "0x100000000", "--size", "4096", "--bar4-window", "blk", "--out", str(tdir / "bad.bin")],
                f"BAR4 dump refused when {name}",
                expect_ok=False,
            )

        # Restore safe state and test OOB BAR4 window bounds rejection
        write_u32(bar0, REG_CTRL, 0x00000003)
        write_u32(bar0, REG_STAT, STAT_SAFE_N1)
        run_cmd(
            base + ["load-file", "--bar4-offset", "0x0FFFF000", "--file", str(payload_path), "--bar4-window", "dram"],
            "BAR4 DRAM OOB spill rejected",
            expect_ok=False,
        )
        run_cmd(
            base + ["load-file", "--bar4-offset", "0x17FFFF000", "--file", str(payload_path), "--bar4-window", "blk"],
            "BAR4 VirtIO-blk OOB spill rejected",
            expect_ok=False,
        )

        # 6. UART RX refusal under reset, then RX push + TX drain when running
        run_cmd(base + ["uart-send", "--text", "X"], "UART RX refused under cpu_rst=1", expect_ok=False)

        write_u32(bar0, REG_CTRL, 0x00000002)  # running
        write_u32(bar0, REG_STAT, STAT_SAFE_N1 & ~(1 << 0))
        run_cmd(base + ["set-blk-cap", "100"], "set-blk-cap refused while running", expect_ok=False)
        run_cmd(base + ["uart-send", "--text", "A"], "UART RX push byte 'A'")
        assert (read_u32(bar0, REG_UART_RX) & 0xFF) == ord("A")

        write_u32(bar0, REG_UART_TX, (1 << 31) | ord("Z"))
        tx_out = run_cmd(base + ["uart-drain", "--max-bytes", "1"], "UART TX drain 1 byte").stdout
        assert tx_out == "Z", repr(tx_out)

        # 7. Console daemon smoke (drains TX, forwards RX from stdin, exits cleanly on SIGTERM)
        con_log = tdir / "console.log"
        write_u32(bar0, REG_UART_TX, (1 << 31) | ord("Q"))
        proc = subprocess.Popen(
            base + ["console", "--log", str(con_log)],
            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        )
        assert proc.stdin is not None
        proc.stdin.write(b"K")
        proc.stdin.flush()
        time.sleep(0.05)
        write_u32(bar0, REG_UART_TX, 0)  # simulate TX FIFO drained
        proc.send_signal(signal.SIGTERM)
        proc.wait(timeout=5)
        assert proc.returncode == 0
        assert (read_u32(bar0, REG_UART_RX) & 0xFF) == ord("K")
        assert b"Q" in con_log.read_bytes()

        # 8. Verify microsecond-scaled RX timeout & non-zero exit propagation
        #    When REG_STAT.rx_full (bit 7) stays 1, BOTH `uart-send` and `console` MUST
        #    wait >= rx_timeout_ms and exit non-zero (never silently return 0!).
        write_u32(bar0, REG_STAT, (STAT_SAFE_N1 & ~(1 << 0)) | (1 << 7))  # running + rx_full=1
        t0 = time.monotonic()
        run_cmd(
            base + ["uart-send", "--rx-timeout-ms", "40", "--text", "X"],
            "uart-send fails closed when rx_full=1",
            expect_ok=False,
        )
        dt_send = time.monotonic() - t0
        assert dt_send >= 0.035, f"uart-send RX timeout returned too fast ({dt_send:.4f}s < 0.035s)"

        con_err_log = tdir / "console_rx_err.log"
        write_u32(bar0, REG_UART_TX, 0)
        t0 = time.monotonic()
        proc2 = subprocess.Popen(
            base + ["console", "--log", str(con_err_log), "--rx-timeout-ms", "50"],
            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        )
        assert proc2.stdin is not None
        proc2.stdin.write(b"Z")
        proc2.stdin.flush()
        _, err2 = proc2.communicate(timeout=5)
        dt_con = time.monotonic() - t0
        assert proc2.returncode != 0, f"console unexpectedly returned 0 on RX timeout! stderr={err2!r}"
        assert dt_con >= 0.045, f"console RX timeout returned too fast ({dt_con:.4f}s < 0.045s)"

        # 9. BAR4 `zero` / `zero-dram` ECC scrub positive & fail-closed negative matrix
        write_u32(bar0, REG_CTRL, 0x00000003)
        write_u32(bar0, REG_STAT, STAT_SAFE_N1)

        # Pre-fill M1 [0x0, 128 KiB) with 0xA5 and M2 [0x1_0000_0000, +64 KiB) with distinct 0x5A pattern
        m1_scrub_len = 128 * 1024
        m2_guard_pat = bytes(((i * 37 + 0x5A) & 0xFF) for i in range(65536))
        with bar4.open("r+b") as f:
            f.seek(0)
            f.write(b"\xA5" * m1_scrub_len)
            f.seek(0x1_0000_0000)
            f.write(m2_guard_pat)

        out_z = run_cmd(
            base + ["zero", "--offset", "0x0", "--size", str(m1_scrub_len), "--bar4-window", "dram", "--verify"],
            "BAR4 M1 zero-scrub + verify",
        ).stdout
        assert "BAR4_ZERO_OK" in out_z and f"size={m1_scrub_len}" in out_z and "verify=1" in out_z, out_z
        assert m5.parse_zero_elapsed_ms(out_z) >= 0

        # Verify every byte in M1 [0x0, 128 KiB) is 0x00 AND M2 (+4 GiB) is 100% untouched!
        with bar4.open("rb") as f:
            f.seek(0)
            assert f.read(m1_scrub_len) == (b"\x00" * m1_scrub_len), "M1 range not fully zeroed!"
            f.seek(0x1_0000_0000)
            assert f.read(len(m2_guard_pat)) == m2_guard_pat, "M2 disk region was modified by M1 zero-scrub!"

        # Also test `zero-dram` alias with explicit sub-range (0x1000, 4096) after dirtying it
        with bar4.open("r+b") as f:
            f.seek(0x1000)
            f.write(b"\xCC" * 4096)
        out_zd = run_cmd(
            base + ["zero-dram", "--offset", "0x1000", "--size", "4096", "--verify"],
            "BAR4 zero-dram alias + verify",
        ).stdout
        assert "BAR4_ZERO_OK" in out_zd and "offset=0x1000" in out_zd and "size=4096" in out_zd, out_zd
        with bar4.open("rb") as f:
            f.seek(0x1000)
            assert f.read(4096) == (b"\x00" * 4096), "zero-dram alias failed to zero target range!"
            f.seek(0x1_0000_0000)
            assert f.read(len(m2_guard_pat)) == m2_guard_pat, "M2 disk region modified by zero-dram alias!"

        # Fail-closed negative checks for `zero`: all 6 bar4_safe violations
        for name, cval, sval in unsafe_cases:
            write_u32(bar0, REG_CTRL, cval)
            write_u32(bar0, REG_STAT, sval)
            run_cmd(
                base + ["zero", "--offset", "0x0", "--size", "4096", "--bar4-window", "dram"],
                f"BAR4 zero refused when {name}",
                expect_ok=False,
            )

        # Restore safe state and verify alignment, zero-size, invalid-window, and OOB rejections
        write_u32(bar0, REG_CTRL, 0x00000003)
        write_u32(bar0, REG_STAT, STAT_SAFE_N1)
        for label, extra in [
            ("zero unaligned offset", ["zero", "--offset", "0x20", "--size", "4096", "--bar4-window", "dram"]),
            ("zero unaligned size", ["zero", "--offset", "0x0", "--size", "100", "--bar4-window", "dram"]),
            ("zero size==0", ["zero", "--offset", "0x0", "--size", "0", "--bar4-window", "dram"]),
            ("zero M1 OOB spill", ["zero", "--offset", "0x0FFFF000", "--size", "8192", "--bar4-window", "dram"]),
            ("zero M2 addr in dram window", ["zero", "--offset", "0x100000000", "--size", "4096", "--bar4-window", "dram"]),
            ("zero-dram refuses M2 addr", ["zero-dram", "--offset", "0x100000000", "--size", "4096"]),
            ("zero-dram rejects --bar4-window", ["zero-dram", "--bar4-window", "blk", "--offset", "0x100000000", "--size", "4096"]),
            ("zero invalid window mode", ["zero", "--offset", "0x0", "--size", "4096", "--bar4-window", "bogus"]),
        ]:
            run_cmd(base + extra, f"BAR4 {label} rejected", expect_ok=False)

    print("  [MOCK-PCI PASS] Register map, fail-closed BAR4 guards, M1/M2 (+4GiB) SHA-256 round-trip, M1 zero-scrub (M2 untouched), UART, console & RX-timeout error propagation all PASSED.")


def test_m5_orchestrator_helpers() -> None:
    print("[S35-M5 TEST] Running orchestrator helper unit tests (dmesg, shutdown regex, bridge health, CoreMark parser)...")
    # 1. Shutdown regex matches unmodified Linux 6.6.50 poweroff AND halt
    assert re.search(m5.SHUTDOWN_REGEX, "[   42.123456] reboot: Power down") is not None
    assert re.search(m5.SHUTDOWN_REGEX, "reboot: System halted") is not None
    assert re.search(m5.SHUTDOWN_REGEX, "alpine login: boot complete") is None

    # 2. check_dmesg_clean() positive & negative (including fatal_signal)
    clean = "[    0.000000] Linux version 6.6.50\n[    1.234567] EXT4-fs (vda): mounted filesystem\n"
    c_clean = m5.check_dmesg_clean(clean)
    assert all(v == 0 for v in c_clean.values()), c_clean

    for key, sample in [
        ("panic", "Kernel panic - not syncing: Attempted to kill init!"),
        ("oops", "Internal error: Oops: 00000000"),
        ("oops", "BUG: scheduling while atomic"),
        ("oom", "Out of memory: Killed process 42"),
        ("ext4_err", "EXT4-fs error (device vda): ext4_lookup"),
        ("rcu_stall", "rcu: INFO: rcu_sched self-detected stall on CPU"),
        ("fatal_signal", "test[99]: unhandled signal 11 code 0x1 at 0x0"),
        ("fatal_signal", "Program terminated with signal SIGSEGV"),
        ("fatal_signal", "Caught SIGBUS on unaligned bus fault"),
        ("fatal_signal", "Illegal instruction (SIGILL)"),
    ]:
        res = m5.check_dmesg_clean(sample)
        assert res[key] >= 1, f"Expected {key}>=1 for {sample!r}, got {res}"

    # 3. assert_bridge_health() fails closed on any non-zero error counter
    m5.assert_bridge_health({"tx_overflow_cnt": 0, "dram_err_cnt": 0, "blk_err_cnt": 0}, "clean")
    for field in ("tx_overflow_cnt", "dram_err_cnt", "blk_err_cnt"):
        bad = {"tx_overflow_cnt": 0, "dram_err_cnt": 0, "blk_err_cnt": 0}
        bad[field] = 1
        raised = False
        try:
            m5.assert_bridge_health(bad, f"bad-{field}")
        except AssertionError:
            raised = True
        assert raised, f"assert_bridge_health failed to reject {field}=1!"

    # 4. parse_coremark_iterations() extracts actual runtime iterations & fails closed
    sample_cm = "2K performance run parameters for coremark.\nCoreMark Size    : 666\nTotal ticks      : 123456\nIterations       : 3000\nCorrect operation validated.\n"
    assert m5.parse_coremark_iterations(sample_cm) == 3000
    for bad_cm in ("Correct operation validated.\n", "Iterations       : 0\n"):
        raised = False
        try:
            m5.parse_coremark_iterations(bad_cm)
        except AssertionError:
            raised = True
        assert raised, f"parse_coremark_iterations failed to reject {bad_cm!r}"

    # 5. Baremetal RV64I UART stub length & opcode sanity for --diag-probe
    assert len(m5.BAREMETAL_UART_STUB_WORDS) == 16
    assert m5.BAREMETAL_UART_STUB_WORDS[0] == 0x100002B7  # lui t0, 0x10000

    # 6. parse_zero_elapsed_ms positive & fail-closed negative
    assert m5.parse_zero_elapsed_ms("BAR4_ZERO_OK offset=0x0 size=268435456 verify=0 elapsed_ms=1923") == 1923
    raised = False
    try:
        m5.parse_zero_elapsed_ms("BAR4_ZERO_FAIL")
    except AssertionError:
        raised = True
    assert raised, "parse_zero_elapsed_ms failed to reject malformed line!"

    print("  [HELPERS PASS] Shutdown regex, dmesg fatal-signal checks, bridge-health assertions, CoreMark parser, zero-scrub parser & diag stub all PASSED.")


def verify_m5_ext4_image(img_path: Path) -> None:
    print("[S35-M5 TEST] Independently auditing staged ext4 image via debugfs (dense /swapfile, /bin/bash, python3 unittest)...")
    # 1. Dense /swapfile: Size == 268435456, Blockcount >= 524288 (512B sectors), SWAPSPACE2 header in ext4 image
    st_swap = run_cmd(["debugfs", "-R", "stat /swapfile", str(img_path)], "debugfs stat /swapfile").stdout
    m_sz = re.search(r"Size:\s*(\d+)", st_swap)
    m_bc = re.search(r"Blockcount:\s*(\d+)", st_swap)
    assert m_sz and m_bc, f"Failed to parse debugfs stat /swapfile:\n{st_swap}"
    sz = int(m_sz.group(1))
    bc = int(m_bc.group(1))
    assert sz == 256 * 1024 * 1024, f"/swapfile Size={sz} != 268435456"
    assert bc >= 524288, f"/swapfile Blockcount={bc} < 524288 (sparse holes detected!)"
    m_ext = re.search(r"\(0(?:-\d+)?\):(\d+)", st_swap)
    assert m_ext, f"Failed to parse /swapfile extent 0 block:\n{st_swap}"
    blk0 = int(m_ext.group(1))
    with img_path.open("rb") as f:
        f.seek(blk0 * 4096 + 4086)
        sig = f.read(10)
    assert sig == b"SWAPSPACE2", f"/swapfile ext4 block {blk0} missing SWAPSPACE2 magic: {sig!r}"

    # 2. /bin/bash and python3 stdlib unittest present in rootfs
    st_bash = run_cmd(["debugfs", "-R", "stat /bin/bash", str(img_path)], "debugfs stat /bin/bash").stdout
    assert "Type: regular" in st_bash, f"/bin/bash missing or not regular file:\n{st_bash}"
    ls_ut = run_cmd(["debugfs", "-R", "ls /usr/lib/python3.12/unittest", str(img_path)], "debugfs ls python3 unittest").stdout
    assert "case.py" in ls_ut and "__init__.py" in ls_ut, f"python3 unittest stdlib incomplete:\n{ls_ut}"

    print(f"  [EXT4 AUDIT PASS] /swapfile Size={sz} Blockcount={bc} (>=524288, dense, SWAPSPACE2 @ blk {blk0}), /bin/bash & python3.12 unittest verified.")


def main() -> int:
    # 1. Frozen RTL & FPGA RTL hash check
    rtl_sha = compute_rtl_sha256()
    core_sha = compute_path_manifest_sha256(CORE_RTL)
    fpga_sha = compute_fpga_rtl_sha256()
    print(f"[HASH] rtl_sha256      = {rtl_sha}")
    print(f"[HASH] core_only_sha   = {core_sha}")
    print(f"[HASH] fpga_rtl_sha256 = {fpga_sha}")
    assert rtl_sha == EXPECTED_RTL_SHA256, f"rtl_sha256 drifted: {rtl_sha}"
    assert core_sha == EXPECTED_CORE_SHA256, f"core_only_sha drifted: {core_sha}"
    assert fpga_sha == EXPECTED_FPGA_RTL_SHA256, f"fpga_rtl_sha256 drifted: {fpga_sha}"

    # 2. Build fursoy_f2_ctl with strict -Wall -Wextra -Werror, copy to build/s35_m5/, and clean source dir
    build_dir = ROOT / "build" / "s35_m5"
    build_dir.mkdir(parents=True, exist_ok=True)
    run_cmd(["make", "-C", "software/fpga/host", "clean", "all"], "Compile fursoy_f2_ctl (-Wall -Wextra -Werror)")
    ctl_bin = build_dir / "fursoy_f2_ctl"
    shutil.copy2(ROOT / "software/fpga/host/fursoy_f2_ctl", ctl_bin)
    run_cmd(["make", "-C", "software/fpga/host", "clean"], "Clean compiled binary from software/fpga/host")
    print(f"  [BUILD OK] Compiled {ctl_bin} with 0 warnings / 0 errors.")

    # 3. Mock-PCI BAR0/BAR4 unit & fail-closed safety guard tests + orchestrator helper unit tests
    run_mock_pci_tests(ctl_bin)
    test_m5_orchestrator_helpers()

    # 4. Syntax & cloud-safety checks on S35-M5 scripts
    run_cmd(["bash", "-n", "tools/s35_aws/user_data_s35_m5.sh"], "bash -n user_data_s35_m5.sh")
    run_cmd(
        ["python3", "-m", "py_compile",
         "tools/s35_aws/prepare_s35_m5_bundle.py",
         "tools/s35_aws/run_s35_m5_fpga.py",
         "tools/run_s35_m5_preflight.py"],
        "py_compile S35-M5 Python tools",
    )
    ud = (ROOT / "tools/s35_aws/user_data_s35_m5.sh").read_text(encoding="utf-8")
    assert 'WATCHDOG_MINUTES="${WATCHDOG_MINUTES:-150}"' in ud
    assert ud.index("trap cleanup EXIT") < ud.index('S3_BUCKET_URI="${S3_BUCKET_URI:?')
    assert "set +eu" in ud and 'export HOME="${HOME:-/root}"' in ud
    # Verify non-interactive AWS F2 SDK & e2fsprogs provisioning + fpga-clear-local-image
    for tok in (
        "e023d3b325a1c2215f30a16d7865322daa820929",
        "mkall_fpga_mgmt_tools.sh",
        "install_fpga_mgmt_tools.sh",
        "e2fsprogs",
        "fpga-clear-local-image",
    ):
        assert tok in ud, f"user_data_s35_m5.sh missing required token: {tok}"
    m5_src = (ROOT / "tools/s35_aws/run_s35_m5_fpga.py").read_text(encoding="utf-8")
    assert m5_src.index('["fpga-clear-local-image"') < m5_src.index('["fpga-load-local-image"')
    assert "finally:" in m5_src and "s35_m5_run_summary.json" in m5_src
    assert "--diag-probe" in m5_src and "DIAG_PROBE" in ud and "failure_status" in m5_src
    # Verify M1 DRAM ECC zero-scrub runs before Probe 2, Boot #1, and Boot #2 (without touching M2!)
    assert m5_src.count("ctl.zero_dram(0x0, M1_DRAM_BYTES") == 3, "Expected ctl.zero_dram in Probe 2, Boot #1, and Boot #2!"
    assert m5_src.index('p2["m1_dram_scrub"] = ctl.zero_dram(') < m5_src.index('p2["load_fw"] = ctl.load_file(')
    assert m5_src.index('summary["m1_dram_scrub_boot1"] = ctl.zero_dram(') < m5_src.index('summary["load_fw"] = ctl.load_file(')
    b2_idx = m5_src.index('summary["m1_dram_scrub_boot2"] = ctl.zero_dram(')
    assert b2_idx < m5_src.rindex('ctl.load_file(0x0000_0000, args.fw_bin, "dram", verify=True)')
    assert 'load_file(0x1_0000_0000' not in m5_src[b2_idx:], "Boot #2 must never reload M2 VirtIO-blk disk!"
    assert '"--bar4-window", "dram"' in m5_src
    assert "m1_dram_scrub_bytes" in m5_src and "boot1_post_release_telemetry" in m5_src
    print("  [SCRIPTS OK] bash -n, py_compile, 150m watchdog, early EXIT trap, non-interactive SDK/e2fsprogs, M1 ECC scrub (Probe2/Boot1/Boot2), diag-probe & try/finally summary verified.")

    # 5. Prepare & validate clean S35-M5 N=1 25MHz software bundle (OpenSBI + Linux 6.6.50 + 1 GiB Alpine ext4)
    p = run_cmd(["python3", "-u", "tools/s35_aws/prepare_s35_m5_bundle.py"], "prepare_s35_m5_bundle.py")
    print(p.stdout.strip())
    verify_m5_ext4_image(build_dir / "alpine_riscv64_1gib_m5.ext4")

    print("[S35-M5 PRE-FLIGHT PASS] All local S35-M5 host runtime, BAR4 safety, script, and software bundle checks PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
