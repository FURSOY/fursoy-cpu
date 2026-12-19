#!/usr/bin/env python3
"""Fursoy Slice-3.5 S35-M5 Real-FPGA Bring-Up, Native Build & Soak Orchestrator.

Runs on AWS EC2 `f2.6xlarge` with a loaded Fursoy F2 AFI (`N=1, 25 MHz`)
driving `software/fpga/host/fursoy_f2_ctl` per `docs/architecture/slice35-v1.md`:
  Gate 0: AFI load (`fpga-load-local-image`), `fpga-describe-local-image -S 0 -H`,
          PCI `0x1d0f:0xf035` + `REG_MAGIC == 0x46555235`, `bar4_safe` check.
  Gate 1: Unmodified OpenSBI v1.5.1 + unmodified Linux 6.6.50 + Alpine v3.21.10
          OpenRC boot & interactive login, 256 MiB swap active, ISA truth.
  Gate 2: Real-time clock (`sleep 10` vs host UTC) & hardware `delta_mcycle / wall_sec`
          within 25,000,000 Hz +/- 2%.
  Gate 3: Userspace misaligned emulation (`s35_misalign_test`), `apk`, `python3`,
          `bash`, `coreutils`, `gcc`.
  Gate 4: Build provenance native on-FPGA `gcc -O2` CoreMark build (verifies binary
          absent pre-build, compiles per-run random nonce, checks CRC pass,
          `readelf -h -A`, guest `sha256sum`).
  Gate 5: >= 64 MiB `ext4` persistence across clean Linux `sync && poweroff` ->
          quiesced `dram_idle && blk_idle` -> cold soft-reboot (WITHOUT reloading
          M2 BAR4 disk window!).
  Gate 6: Continuous >= 30-45 min hardware soak (`--soak-minutes`, default 35)
          with 5-min host-UTC + hardware `mcycle`/`tx_overflow_cnt` + guest
          `uptime`/`/proc/interrupts`/`/proc/meminfo` heartbeats, `0` OOM/panics.
  Gate 7: Quiesced BAR4 dump (`sync && poweroff` -> `System halted` ->
          `dram_idle && blk_idle` -> `cpu_rst = 1` -> `dump-file`) + independent
          host `e2fsck -fn` (`rc == 0`) + host `debugfs` SHA-256 verification of
          BOTH the on-FPGA compiled nonced CoreMark ELF and the 64 MiB file.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import secrets
import select
import signal
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any

M1_DRAM_BYTES = 256 * 1024 * 1024


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def run_host(cmd: list[str], check: bool = True, timeout: int = 600) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, check=False)
    if check and proc.returncode != 0:
        raise RuntimeError(
            f"Host command failed (rc={proc.returncode}): {' '.join(cmd)}\n"
            f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
        )
    return proc


def get_imds_meta(path: str) -> str:
    try:
        tok = subprocess.run(
            [
                "curl", "-sS", "-m", "2", "-X", "PUT",
                "http://169.254.169.254/latest/api/token",
                "-H", "X-aws-ec2-metadata-token-ttl-seconds: 60",
            ],
            capture_output=True, text=True, check=False,
        ).stdout.strip()
        if not tok:
            return ""
        return subprocess.run(
            [
                "curl", "-sS", "-m", "2",
                "-H", f"X-aws-ec2-metadata-token: {tok}",
                f"http://169.254.169.254/latest/meta-data/{path}",
            ],
            capture_output=True, text=True, check=False,
        ).stdout.strip()
    except Exception:
        return ""


class FursoyCtl:
    def __init__(self, ctl_bin: Path, bdf: str = "") -> None:
        self.ctl_bin = ctl_bin
        self.base_cmd = [str(ctl_bin)]
        if bdf:
            self.base_cmd += ["--bdf", bdf]

    def status(self) -> dict[str, Any]:
        proc = run_host(self.base_cmd + ["status", "--json"], timeout=30)
        return json.loads(proc.stdout)

    def reset_assert(self, wait_ms: int = 10000) -> str:
        proc = run_host(self.base_cmd + ["reset", "assert", "--wait-quiescent-ms", str(wait_ms)], timeout=30)
        return proc.stdout.strip()

    def reset_release(self) -> str:
        proc = run_host(self.base_cmd + ["reset", "release"], timeout=30)
        return proc.stdout.strip()

    def set_blk_cap(self, sectors: int) -> str:
        proc = run_host(self.base_cmd + ["set-blk-cap", str(sectors)], timeout=30)
        return proc.stdout.strip()

    def load_file(self, bar4_offset: int, path: Path, window: str, verify: bool = False) -> str:
        cmd = self.base_cmd + [
            "load-file",
            "--bar4-offset", hex(bar4_offset),
            "--file", str(path),
            "--bar4-window", window,
        ]
        if verify:
            cmd.append("--verify")
        proc = run_host(cmd, timeout=900)
        return proc.stdout.strip()

    def dump_file(self, bar4_offset: int, size: int, out_path: Path, window: str) -> str:
        cmd = self.base_cmd + [
            "dump-file",
            "--bar4-offset", hex(bar4_offset),
            "--size", str(size),
            "--bar4-window", window,
            "--out", str(out_path),
        ]
        proc = run_host(cmd, timeout=900)
        return proc.stdout.strip()

    def zero_dram(self, bar4_offset: int = 0x0, size: int = M1_DRAM_BYTES, verify: bool = False) -> str:
        cmd = self.base_cmd + [
            "zero",
            "--offset", hex(bar4_offset),
            "--size", str(size),
            "--bar4-window", "dram",
        ]
        if verify:
            cmd.append("--verify")
        proc = run_host(cmd, timeout=300)
        return proc.stdout.strip()

    def uart_drain(self, max_bytes: int = 4096) -> bytes:
        proc = subprocess.run(
            self.base_cmd + ["uart-drain", "--max-bytes", str(max_bytes)],
            capture_output=True,
            timeout=30,
            check=False,
        )
        return proc.stdout if proc.returncode == 0 else b""


class FursoyConsole:
    """Line-buffered non-blocking console bridge wrapping `fursoy_f2_ctl console`."""

    def __init__(self, ctl: FursoyCtl, log_path: Path) -> None:
        self.ctl = ctl
        self.log_path = log_path
        self.proc: subprocess.Popen[bytes] | None = None
        self.buf = ""
        self.cmd_seq = 0

    def start(self) -> None:
        cmd = self.ctl.base_cmd + ["console", "--log", str(self.log_path)]
        self.proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
        )
        assert self.proc.stdout is not None
        os.set_blocking(self.proc.stdout.fileno(), False)

    def stop(self) -> None:
        if self.proc is not None:
            if self.proc.poll() is None:
                self.proc.send_signal(signal.SIGTERM)
                try:
                    self.proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    self.proc.wait(timeout=5)
            self.proc = None

    def send_raw(self, text: str, chunk_bytes: int = 8, pace_s: float = 0.005) -> None:
        """Pace UART RX writes <= half of the 16-byte 16550A RX FIFO to prevent LSR.OE overruns."""
        assert self.proc is not None and self.proc.stdin is not None
        data = text.encode("utf-8")
        for off in range(0, len(data), chunk_bytes):
            self.proc.stdin.write(data[off : off + chunk_bytes])
            self.proc.stdin.flush()
            if pace_s > 0.0 and (off + chunk_bytes) < len(data):
                time.sleep(pace_s)

    def wait_for(self, pattern: str, timeout_s: float, regex: bool = False) -> str:
        assert self.proc is not None and self.proc.stdout is not None
        fd = self.proc.stdout.fileno()
        deadline = time.monotonic() + timeout_s
        rx = re.compile(pattern) if regex else None
        captured = ""
        while time.monotonic() < deadline:
            if rx is not None:
                m = rx.search(self.buf)
                if m:
                    end = m.end()
                    captured += self.buf[:end]
                    self.buf = self.buf[end:]
                    return captured
            else:
                idx = self.buf.find(pattern)
                if idx != -1:
                    end = idx + len(pattern)
                    captured += self.buf[:end]
                    self.buf = self.buf[end:]
                    return captured
            r, _, _ = select.select([fd], [], [], 0.25)
            if r:
                try:
                    chunk = os.read(fd, 8192)
                except BlockingIOError:
                    chunk = b""
                if chunk:
                    s = chunk.decode("utf-8", errors="replace")
                    self.buf += s
                    sys.stdout.write(s)
                    sys.stdout.flush()
                elif self.proc.poll() is not None:
                    raise RuntimeError(f"Console process exited unexpectedly (rc={self.proc.returncode})")
        raise TimeoutError(f"Timed out after {timeout_s}s waiting for pattern: {pattern!r}")

    def login_alpine(self, timeout_s: float = 300.0) -> str:
        boot_log = self.wait_for("fursoy-fpga login:", timeout_s=timeout_s)
        time.sleep(0.5)
        self.send_raw("root\n")
        self.wait_for("~#", timeout_s=60.0)
        # Disable line-wrap/color noise and confirm clean shell sync
        self.run_guest("stty -echo cols 200 2>/dev/null || true", timeout_s=30.0)
        return boot_log

    def run_guest(self, cmd: str, timeout_s: float = 300.0) -> tuple[int, str]:
        self.cmd_seq += 1
        tag = f"__FURSOY_DONE_{self.cmd_seq}__"
        wrapped = f"{cmd}\nprintf '\\n{tag}:%d\\n' $?\n"
        self.send_raw(wrapped)
        try:
            out = self.wait_for(rf"{tag}:(\d+)\r?\n", timeout_s=timeout_s, regex=True)
        except TimeoutError:
            # Capture live CPU delta + attempt Ctrl-C/ps/dmesg probe before failing
            try:
                st1 = self.ctl.status()
                time.sleep(2.0)
                st2 = self.ctl.status()
                print(
                    f"[TIMEOUT PROBE] 2s delta: d_mcycle={st2['hart0_mcycle'] - st1['hart0_mcycle']} "
                    f"d_minstret={st2['hart0_minstret'] - st1['hart0_minstret']} "
                    f"wfi1={st1['diag_wfi_sleep']} wfi2={st2['diag_wfi_sleep']} "
                    f"tx_cnt={st2['tx_count']} dram_err={st2['dram_err_cnt']} blk_err={st2['blk_err_cnt']}",
                    file=sys.stderr,
                    flush=True,
                )
                if "dbg_pc" in st2:
                    print(
                        f"[TIMEOUT PROBE DBG] pc1={st1.get('dbg_pc')} pc2={st2.get('dbg_pc')} "
                        f"core={json.dumps(st2.get('dbg_core_stat', {}), sort_keys=True)} "
                        f"mem={json.dumps(st2.get('dbg_mem_stat', {}), sort_keys=True)}",
                        file=sys.stderr,
                        flush=True,
                    )
                self.send_raw("\x03\necho __PROBE_ALIVE__; ps; dmesg | tail -n 25\n")
                try:
                    self.wait_for("__NEVER_MATCH_PROBE__", timeout_s=6.0)
                except TimeoutError:
                    pass
            except Exception as probe_exc:
                print(f"[TIMEOUT PROBE ERROR] {probe_exc!r}", file=sys.stderr, flush=True)
            raise
        m = re.search(rf"{tag}:(\d+)", out)
        assert m is not None
        rc = int(m.group(1))
        body = out[: m.start()]
        return rc, body


SHUTDOWN_REGEX = r"reboot:\s*(Power down|System halted)"


def check_dmesg_clean(dmesg_txt: str) -> dict[str, int]:
    checks = {
        "panic": len(re.findall(r"Kernel panic", dmesg_txt, re.I)),
        "oops": len(re.findall(r"\bOops\b|BUG:|Unable to handle kernel", dmesg_txt)),
        "oom": len(re.findall(r"Out of memory|oom-killer|invoked oom-killer", dmesg_txt, re.I)),
        "ext4_err": len(re.findall(r"EXT4-fs error|JBD2:.*error", dmesg_txt)),
        "rcu_stall": len(re.findall(r"rcu_sched.*stall|rcu_preempt.*stall", dmesg_txt, re.I)),
        "fatal_signal": len(re.findall(r"unhandled signal|SIGSEGV|SIGBUS|SIGILL", dmesg_txt)),
    }
    return checks


def assert_bridge_health(st: dict[str, Any], ctx: str) -> None:
    """Fail closed on any UART TX overflow, DRAM OOB/error, or VirtIO-blk bridge error."""
    tx_ovf = int(st.get("tx_overflow_cnt", -1))
    dram_err = int(st.get("dram_err_cnt", -1))
    blk_err = int(st.get("blk_err_cnt", -1))
    if tx_ovf != 0 or dram_err != 0 or blk_err != 0:
        raise AssertionError(
            f"Bridge health check failed ({ctx}): "
            f"tx_overflow_cnt={tx_ovf} dram_err_cnt={dram_err} blk_err_cnt={blk_err} | status={st}"
        )


def parse_coremark_iterations(cm_run: str) -> int:
    """Parse actual executed CoreMark Iterations from runtime output."""
    m = re.search(r"Iterations\s*:\s*(\d+)", cm_run)
    if not m:
        raise AssertionError(f"Failed to parse actual CoreMark Iterations from output:\n{cm_run}")
    val = int(m.group(1))
    if val <= 0:
        raise AssertionError(f"Invalid CoreMark Iterations={val}")
    return val


def parse_zero_elapsed_ms(out: str) -> int:
    """Parse elapsed_ms from `fursoy_f2_ctl zero` machine-readable output."""
    m = re.search(r"BAR4_ZERO_OK\b.*\belapsed_ms=(\d+)", out)
    if not m:
        raise AssertionError(f"Failed to parse BAR4_ZERO_OK elapsed_ms from output: {out!r}")
    return int(m.group(1))


def start_post_release_telemetry(
    ctl: FursoyCtl,
    label: str,
    samples_out: list[dict[str, Any]],
    stop_evt: threading.Event,
    checkpoints_s: tuple[float, ...] = (1.0, 3.0, 10.0),
) -> threading.Thread:
    """Sample BAR0 hardware registers at t=+1s, +3s, +10s after reset_release without blocking console."""
    t0 = time.monotonic()

    def _worker() -> None:
        for target_s in checkpoints_s:
            rem = target_s - (time.monotonic() - t0)
            if rem > 0 and stop_evt.wait(rem):
                return
            if stop_evt.is_set():
                return
            try:
                st = ctl.status()
                rec = {"t_sec": round(time.monotonic() - t0, 3), "status": st}
                samples_out.append(rec)
                print(
                    f"  [{label} t={rec['t_sec']:.2f}s] ctrl={st['reg_ctrl']} stat={st['reg_stat']} "
                    f"cpu_rst={st['cpu_rst']} mcycle={st['hart0_mcycle']} minstret={st['hart0_minstret']} "
                    f"dram_idle={st['dram_idle']} blk_idle={st['blk_idle']} tx_cnt={st['tx_count']} "
                    f"tx_ovf={st['tx_overflow_cnt']} dram_err={st['dram_err_cnt']} blk_err={st['blk_err_cnt']} "
                    f"wfi={st['diag_wfi_sleep']} exc={st['diag_retire_exc']}",
                    flush=True,
                )
            except Exception as exc:
                samples_out.append({"t_sec": round(time.monotonic() - t0, 3), "error": repr(exc)})

    th = threading.Thread(target=_worker, name=f"telemetry-{label}", daemon=True)
    th.start()
    return th


# Verified 64-byte RV64I baremetal UART stub at 0x8000_0000 (prints "HI\n" to 0x1000_0000 then spins)
BAREMETAL_UART_STUB_WORDS: tuple[int, ...] = (
    0x100002B7,  # lui  t0, 0x10000
    0x04800313,  # addi t1, x0, 0x48 ('H')
    0x00628023,  # sb   t1, 0(t0)
    0x04900313,  # addi t1, x0, 0x49 ('I')
    0x00628023,  # sb   t1, 0(t0)
    0x00A00313,  # addi t1, x0, 0x0a ('\n')
    0x00628023,  # sb   t1, 0(t0)
    0x00138393,  # addi t2, t2, 1
    0xFFDFF06F,  # jal  x0, -4
    0x00000013,  # nop
    0x00000013,  # nop
    0x00000013,  # nop
    0x00000013,  # nop
    0x00000013,  # nop
    0x00000013,  # nop
    0x00000013,  # nop
)


def capture_fpga_metrics(slot: int, out_path: Path) -> str:
    proc = run_host(["fpga-describe-local-image", "-S", str(slot), "-M"], check=False, timeout=30)
    txt = proc.stdout + (("\nSTDERR:\n" + proc.stderr) if proc.stderr else "")
    out_path.write_text(txt, encoding="utf-8")
    return txt


def run_diag_probe(args: argparse.Namespace, ctl: FursoyCtl, summary: dict[str, Any]) -> None:
    """Bounded hardware register diagnostic probe (Probe 1: baremetal 'HI\\n', Probe 2: fw_jump 15s)."""
    probe_report: dict[str, Any] = {}
    summary["diag_probe"] = probe_report

    # --- PROBE 1: Baremetal RV64I UART 'HI\n' Stub @ 0x8000_0000 ---
    print(f"=== [DIAG PROBE 1] Baremetal RV64I UART 'HI\\n' Stub ({utc_now()}) ===")
    stub_path = args.out_dir / "diag_uart_stub_64b.bin"
    stub_path.write_bytes(struct.pack("<16I", *BAREMETAL_UART_STUB_WORDS))
    p1: dict[str, Any] = {"samples": []}
    probe_report["probe1_baremetal_uart"] = p1
    p1["load_stub"] = ctl.load_file(0x0000_0000, stub_path, "dram", verify=True)
    p1["pre_release_status"] = ctl.status()
    p1["reset_release_out"] = ctl.reset_release()
    print(f"  [PROBE 1] {p1['reset_release_out']}")

    t0 = time.monotonic()
    uart_p1 = bytearray()
    for target_s in (0.5, 2.0):
        rem = target_s - (time.monotonic() - t0)
        if rem > 0:
            time.sleep(rem)
        st = ctl.status()
        uart_p1.extend(ctl.uart_drain(4096))
        rec = {"t_sec": round(time.monotonic() - t0, 3), "status": st, "uart_len_so_far": len(uart_p1)}
        p1["samples"].append(rec)
        print(
            f"  [PROBE 1 t={rec['t_sec']:.2f}s] ctrl={st['reg_ctrl']} stat={st['reg_stat']} "
            f"cpu_rst={st['cpu_rst']} mcycle={st['hart0_mcycle']} minstret={st['hart0_minstret']} "
            f"dram_idle={st['dram_idle']} blk_idle={st['blk_idle']} tx_cnt={st['tx_count']} "
            f"tx_ovf={st['tx_overflow_cnt']} dram_err={st['dram_err_cnt']} blk_err={st['blk_err_cnt']} "
            f"wfi={st['diag_wfi_sleep']} exc={st['diag_retire_exc']} uart_bytes={len(uart_p1)}"
        )
    uart_p1.extend(ctl.uart_drain(4096))
    p1["uart_bytes_hex"] = uart_p1.hex()
    p1["uart_bytes_repr"] = repr(bytes(uart_p1))
    (args.out_dir / "diag_probe1_uart.log").write_bytes(bytes(uart_p1))
    p1["fpga_metrics_M"] = capture_fpga_metrics(args.slot, args.out_dir / "fpga_metrics_probe1.txt")

    # Assert reset cleanly (do not crash if dram_idle stuck at 0 — record exact result!)
    proc_rst = run_host(
        ctl.base_cmd + ["reset", "assert", "--wait-quiescent-ms", "5000"],
        check=False,
        timeout=20,
    )
    p1["post_reset_assert_rc"] = proc_rst.returncode
    p1["post_reset_assert_out"] = (proc_rst.stdout + proc_rst.stderr).strip()
    p1["post_reset_status"] = ctl.status()
    print(f"  [PROBE 1 RESET] rc={proc_rst.returncode} out={p1['post_reset_assert_out']} uart={p1['uart_bytes_repr']}")

    # --- PROBE 2: OpenSBI fw_jump_n1_fpga.bin + Linux Image Short Probe (15s) ---
    print(f"=== [DIAG PROBE 2] fw_jump_n1_fpga.bin 15s Probe ({utc_now()}) ===")
    p2: dict[str, Any] = {"samples": []}
    probe_report["probe2_fw_jump_15s"] = p2
    if not p1["post_reset_status"].get("bar4_safe", False):
        print("  [PROBE 2] Hardware not bar4_safe after Probe 1 -> reloading AFI slot cleanly...")
        run_host(["fpga-clear-local-image", "-S", str(args.slot)], check=False, timeout=120)
        time.sleep(1.0)
        run_host(["fpga-load-local-image", "-S", str(args.slot), "-I", args.agfi], timeout=120)
        time.sleep(2.0)
        ctl.reset_assert(wait_ms=10000)
        t_cal = time.monotonic()
        while time.monotonic() - t_cal < 30.0:
            if ctl.status().get("bar4_safe"):
                break
            time.sleep(0.5)
        p2["reloaded_slot_before_probe2"] = True

    p2["m1_dram_scrub"] = ctl.zero_dram(0x0, M1_DRAM_BYTES, verify=False)
    p2["m1_dram_scrub_bytes"] = M1_DRAM_BYTES
    p2["m1_dram_scrub_elapsed_ms"] = parse_zero_elapsed_ms(p2["m1_dram_scrub"])
    summary["m1_dram_scrub_bytes"] = M1_DRAM_BYTES
    summary["m1_dram_scrub_elapsed_ms"] = p2["m1_dram_scrub_elapsed_ms"]
    print(f"  [PROBE 2 SCRUB] {p2['m1_dram_scrub']}")
    p2["load_fw"] = ctl.load_file(0x0000_0000, args.fw_bin, "dram", verify=True)
    p2["load_linux"] = ctl.load_file(0x0020_0000, args.linux_image, "dram", verify=True)
    p2["blk_cap"] = ctl.set_blk_cap(2097152)
    p2["pre_release_status"] = ctl.status()
    p2["reset_release_out"] = ctl.reset_release()
    print(f"  [PROBE 2] {p2['reset_release_out']}")

    t0 = time.monotonic()
    uart_p2 = bytearray()
    for target_s in (0.5, 2.0, 5.0, 15.0):
        rem = target_s - (time.monotonic() - t0)
        if rem > 0:
            time.sleep(rem)
        st = ctl.status()
        uart_p2.extend(ctl.uart_drain(16384))
        rec = {"t_sec": round(time.monotonic() - t0, 3), "status": st, "uart_len_so_far": len(uart_p2)}
        p2["samples"].append(rec)
        print(
            f"  [PROBE 2 t={rec['t_sec']:.2f}s] ctrl={st['reg_ctrl']} stat={st['reg_stat']} "
            f"cpu_rst={st['cpu_rst']} mcycle={st['hart0_mcycle']} minstret={st['hart0_minstret']} "
            f"dram_idle={st['dram_idle']} blk_idle={st['blk_idle']} tx_cnt={st['tx_count']} "
            f"tx_ovf={st['tx_overflow_cnt']} dram_err={st['dram_err_cnt']} blk_err={st['blk_err_cnt']} "
            f"wfi={st['diag_wfi_sleep']} exc={st['diag_retire_exc']} uart_bytes={len(uart_p2)}"
        )
    uart_p2.extend(ctl.uart_drain(16384))
    p2["uart_bytes_len"] = len(uart_p2)
    p2["uart_head_text"] = uart_p2[:2048].decode("utf-8", errors="replace")
    (args.out_dir / "diag_probe2_uart.log").write_bytes(bytes(uart_p2))
    p2["fpga_metrics_M"] = capture_fpga_metrics(args.slot, args.out_dir / "fpga_metrics_probe2.txt")

    proc_rst2 = run_host(
        ctl.base_cmd + ["reset", "assert", "--wait-quiescent-ms", "5000"],
        check=False,
        timeout=20,
    )
    p2["post_reset_assert_rc"] = proc_rst2.returncode
    p2["post_reset_assert_out"] = (proc_rst2.stdout + proc_rst2.stderr).strip()
    p2["post_reset_status"] = ctl.status()
    print(f"  [PROBE 2 RESET] rc={proc_rst2.returncode} out={p2['post_reset_assert_out']} uart_bytes={len(uart_p2)}")


def main() -> int:
    ap = argparse.ArgumentParser(description="Fursoy S35-M5 AWS EC2 F2 Bring-Up & Soak Runner")
    ap.add_argument("--ctl-bin", type=Path, required=True, help="Path to compiled fursoy_f2_ctl")
    ap.add_argument("--agfi", required=True, help="Target AWS F2 AGFI ID (agfi-...)")
    ap.add_argument("--afi", default="", help="Optional AWS F2 AFI ID (afi-...) for metadata")
    ap.add_argument("--slot", type=int, default=0)
    ap.add_argument("--bdf", default="")
    ap.add_argument("--fw-bin", type=Path, required=True)
    ap.add_argument("--linux-image", type=Path, required=True)
    ap.add_argument("--disk-image", type=Path, required=False, default=None)
    ap.add_argument("--out-dir", type=Path, required=True)
    ap.add_argument("--cpu-hz", type=int, default=25_000_000)
    ap.add_argument("--soak-minutes", type=float, default=35.0)
    ap.add_argument("--heartbeat-minutes", type=float, default=5.0)
    ap.add_argument("--coremark-iters", type=int, default=3000)
    ap.add_argument("--skip-fpga-load", action="store_true")
    ap.add_argument("--diag-probe", action="store_true", help="Run bounded hardware diagnostic probe only (no full soak)")
    args = ap.parse_args()

    args.out_dir.mkdir(parents=True, exist_ok=True)
    summary: dict[str, Any] = {
        "milestone": "S35-M5",
        "status": "RUNNING",
        "started_utc": utc_now(),
        "agfi": args.agfi,
        "afi": args.afi,
        "target_cpu_hz": args.cpu_hz,
        "soak_minutes_target": args.soak_minutes,
        "ec2_instance_id": get_imds_meta("instance-id"),
        "ec2_instance_type": get_imds_meta("instance-type"),
        "ec2_az": get_imds_meta("placement/availability-zone"),
        "gates": {},
        "heartbeats": [],
    }
    out_json = args.out_dir / "s35_m5_run_summary.json"
    exit_code = 1
    ctl: FursoyCtl | None = None

    try:
        # =====================================================================
        # GATE 0: Hardware Provenance, Clean Slot Load & BAR4 Safety Readiness
        # =====================================================================
        print(f"=== [S35-M5 GATE 0] AFI Load & Provenance ({utc_now()}) ===")
        if not args.skip_fpga_load:
            run_host(["fpga-clear-local-image", "-S", str(args.slot)], check=False, timeout=120)
            time.sleep(1.0)
            run_host(["fpga-load-local-image", "-S", str(args.slot), "-I", args.agfi], timeout=120)
            time.sleep(2.0)
        desc_out = run_host(["fpga-describe-local-image", "-S", str(args.slot), "-H"], timeout=60).stdout
        (args.out_dir / "fpga_describe_local_image.txt").write_text(desc_out, encoding="utf-8")
        print(desc_out)
        assert args.agfi in desc_out and "loaded" in desc_out.lower(), "AFI not loaded in slot 0!"

        ctl = FursoyCtl(args.ctl_bin, bdf=args.bdf)
        ctl.reset_assert(wait_ms=10000)
        # Wait up to 30s for MMCM lock & SH_DDR calibration
        t0_cal = time.monotonic()
        st0: dict[str, Any] = {}
        while time.monotonic() - t0_cal < 30.0:
            st0 = ctl.status()
            if st0["bar4_safe"]:
                break
            time.sleep(0.5)
        assert st0.get("bar4_safe") is True, f"Hardware not bar4_safe after 30s: {st0}"
        assert st0["magic"] == "0x46555235", f"Unexpected REG_MAGIC: {st0}"
        assert st0["num_harts"] == 1, f"Expected N=1 hart, got {st0}"
        assert_bridge_health(st0, "gate0_initial")
        summary["initial_status"] = st0
        summary["initial_fpga_metrics_M"] = capture_fpga_metrics(
            args.slot, args.out_dir / "fpga_metrics_initial.txt"
        )
        summary["gates"]["gate0_provenance_and_ddr_cal"] = True

        if args.diag_probe:
            run_diag_probe(args, ctl, summary)
            summary["status"] = "DIAG_PROBE_COMPLETE"
            summary["all_gates_pass"] = False
            exit_code = 0
            return exit_code

        assert args.disk_image is not None, "--disk-image is required for full S35-M5 run"
        # Load OpenSBI + Linux 6.6.50 + 1 GiB Alpine ext4 over BAR4 (strictly while bar4_safe)
        disk_bytes = args.disk_image.stat().st_size
        assert disk_bytes == 1024 * 1024 * 1024, f"Expected 1 GiB disk image, got {disk_bytes}"
        disk_sectors = disk_bytes // 512
        print(f"=== [S35-M5 SCRUB] Zero-scrubbing 256 MiB M1 DRAM ECC lines over BAR4 ({utc_now()}) ===")
        summary["m1_dram_scrub_boot1"] = ctl.zero_dram(0x0, M1_DRAM_BYTES, verify=False)
        summary["m1_dram_scrub_bytes"] = M1_DRAM_BYTES
        summary["m1_dram_scrub_elapsed_ms"] = parse_zero_elapsed_ms(summary["m1_dram_scrub_boot1"])
        print(f"  [BOOT1 SCRUB] {summary['m1_dram_scrub_boot1']}")

        print(f"=== [S35-M5 LOAD] Loading fw + Linux Image + 1 GiB Alpine ext4 over BAR4 ({utc_now()}) ===")
        summary["load_fw"] = ctl.load_file(0x0000_0000, args.fw_bin, "dram", verify=True)
        summary["load_linux"] = ctl.load_file(0x0020_0000, args.linux_image, "dram", verify=True)
        summary["load_disk"] = ctl.load_file(0x1_0000_0000, args.disk_image, "blk", verify=False)
        summary["blk_cap"] = ctl.set_blk_cap(disk_sectors)

        # =====================================================================
        # GATE 1: Cold Boot #1 — OpenSBI v1.5.1 + Unmodified Linux 6.6.50 + Alpine OpenRC
        # =====================================================================
        console1 = FursoyConsole(ctl, args.out_dir / "console_boot1.log")
        console1.start()
        try:
            print(f"=== [S35-M5 GATE 1] Releasing CPU reset for Cold Boot #1 ({utc_now()}) ===")
            boot1_t0 = time.monotonic()
            summary["boot1_reset_release"] = ctl.reset_release()
            boot1_tele: list[dict[str, Any]] = []
            summary["boot1_post_release_telemetry"] = boot1_tele
            b1_stop = threading.Event()
            b1_th = start_post_release_telemetry(ctl, "BOOT1", boot1_tele, b1_stop)
            try:
                boot1_banner = console1.login_alpine(timeout_s=360.0)
            finally:
                b1_stop.set()
                b1_th.join(timeout=5.0)
            boot1_sec = round(time.monotonic() - boot1_t0, 2)
            summary["boot1_wall_sec"] = boot1_sec
            assert "OpenSBI v1.5.1" in boot1_banner, "Missing OpenSBI v1.5.1 banner!"
            assert "Linux version 6.6.50" in boot1_banner, "Missing Linux 6.6.50 banner!"

            rc, uname_out = console1.run_guest("uname -a")
            assert rc == 0 and "6.6.50" in uname_out and "riscv64" in uname_out, uname_out
            rc, cpuinfo = console1.run_guest("cat /proc/cpuinfo")
            assert rc == 0 and "rv64imafdc" in cpuinfo and "sstc" in cpuinfo and "zicboz" in cpuinfo, cpuinfo
            rc, swap_out = console1.run_guest(
                "cat /proc/swaps && grep -E 'MemTotal|MemAvailable|SwapTotal|SwapFree' /proc/meminfo"
            )
            assert rc == 0 and "/swapfile" in swap_out, f"256 MiB swap not active:\n{swap_out}"
            rc, dmesg1 = console1.run_guest("dmesg")
            d1_err = check_dmesg_clean(dmesg1)
            assert all(v == 0 for v in d1_err.values()), f"Boot #1 dmesg errors: {d1_err}"
            assert_bridge_health(ctl.status(), "gate1_post_boot1")
            summary["uname"] = uname_out.strip()
            summary["cpuinfo_isa_lines"] = [ln.strip() for ln in cpuinfo.splitlines() if "isa" in ln.lower()]
            summary["swap_boot1"] = swap_out.strip()
            summary["gates"]["gate1_cold_boot_alpine_openrc"] = True

            # =================================================================
            # GATE 2: Real-Time Clock & Hardware Cycle Authenticity (25 MHz +/- 2%)
            # =================================================================
            print(f"=== [S35-M5 GATE 2] Real-Time Clock & Hardware mcycle Truth ({utc_now()}) ===")
            st_a = ctl.status()
            t_a = time.monotonic()
            rc, _ = console1.run_guest("sleep 10", timeout_s=30.0)
            t_b = time.monotonic()
            st_b = ctl.status()
            assert rc == 0
            assert_bridge_health(st_b, "gate2_post_sleep10")
            wall_dt = t_b - t_a
            d_mcycle = st_b["hart0_mcycle"] - st_a["hart0_mcycle"]
            measured_hz = d_mcycle / wall_dt if wall_dt > 0 else 0.0
            freq_err_pct = abs(measured_hz - args.cpu_hz) * 100.0 / args.cpu_hz
            summary["clock_truth"] = {
                "sleep_10_wall_sec": round(wall_dt, 4),
                "delta_mcycle": d_mcycle,
                "measured_hz": round(measured_hz, 2),
                "target_hz": args.cpu_hz,
                "freq_err_pct": round(freq_err_pct, 4),
            }
            assert 9.5 <= wall_dt <= 11.5, f"sleep 10 wall time out of bounds: {wall_dt}"
            assert freq_err_pct <= 2.0, f"Hardware mcycle frequency drift {freq_err_pct:.2f}% > 2%"
            summary["gates"]["gate2_realtime_clock_and_mcycle_truth"] = True

            # =================================================================
            # GATE 3: Real Distro Userspace (apk, bash, coreutils, unittest, misalign)
            # =================================================================
            print(f"=== [S35-M5 GATE 3] Misaligned Trap-and-Emulate & Distro Tooling ({utc_now()}) ===")
            rc, mis_out = console1.run_guest("/usr/local/bin/s35_misalign_test")
            assert rc == 0 and "PASS" in mis_out, f"s35_misalign_test failed (rc={rc}):\n{mis_out}"
            rc, apk_out = console1.run_guest(
                "apk info | wc -l && /bin/bash --version | head -n 1 && "
                "/bin/bash -c 'test -n \"$BASH_VERSION\" && echo BASH_OK' && "
                "printf 'c\\na\\nb\\n' | sort | tr '\\n' ',' && echo '' && "
                "gcc --version | head -n 1 && python3 --version"
            )
            assert rc == 0 and "BASH_OK" in apk_out and "a,b,c," in apk_out and "gcc" in apk_out.lower(), apk_out
            rc, py_wr = console1.run_guest(
                "cat > /tmp/test_fursoy_ut.py << 'EOF'\n"
                "import hashlib, json, math, unittest\n"
                "class TestFursoyDistro(unittest.TestCase):\n"
                "    def test_fp64(self):\n"
                "        self.assertAlmostEqual(sum(math.sin(i*0.01)**2 + math.cos(i*0.01)**2 for i in range(500)), 500.0, places=9)\n"
                "    def test_hash_json(self):\n"
                "        d = json.loads(json.dumps({'cpu': 'fursoy', 'isa': 'rv64gc'}))\n"
                "        self.assertEqual(d['cpu'], 'fursoy')\n"
                "        self.assertEqual(len(hashlib.sha256(b'fursoy-fpga').hexdigest()), 64)\n"
                "EOF",
                timeout_s=60.0,
            )
            assert rc == 0, f"Failed writing /tmp/test_fursoy_ut.py:\n{py_wr}"
            rc, py_ut = console1.run_guest(
                "PYTHONPATH=/tmp python3 -m unittest -v test_fursoy_ut && rm -f /tmp/test_fursoy_ut.py",
                timeout_s=240.0,
            )
            assert rc == 0 and "Ran 2 tests" in py_ut and "OK" in py_ut, f"python3 -m unittest failed:\n{py_ut}"
            summary["misalign_output"] = mis_out.strip()
            summary["distro_tools"] = apk_out.strip()
            summary["python_unittest"] = py_ut.strip()
            summary["gates"]["gate3_distro_tools_and_misaligned"] = True

            # =================================================================
            # GATE 4: Native On-FPGA `gcc -O2` CoreMark Compilation & Run (with per-run build provenance nonce)
            # =================================================================
            print(f"=== [S35-M5 GATE 4] Native On-FPGA gcc -O2 CoreMark ({utc_now()}) ===")
            nonce = f"FURSOY_S35M5_{secrets.token_hex(8).upper()}"
            rc, pre_chk = console1.run_guest("test ! -e /root/coremark/coremark.exe && echo PREBUILD_ABSENT_OK")
            assert rc == 0 and "PREBUILD_ABSENT_OK" in pre_chk, f"Prebuilt CoreMark existed! {pre_chk}"

            compile_cmd = (
                "cd /root/coremark && "
                f"gcc -O2 -DITERATIONS={args.coremark_iters} -DPERFORMANCE_RUN=1 "
                f"-DFLAGS_STR='\"-O2 NONCE={nonce}\"' "
                "core_main.c core_list_join.c core_matrix.c core_state.c core_util.c core_portme.c "
                "-o /root/coremark/coremark.exe -lrt"
            )
            cm_c0 = time.monotonic()
            rc, cm_build = console1.run_guest(compile_cmd, timeout_s=900.0)
            cm_build_sec = round(time.monotonic() - cm_c0, 2)
            assert rc == 0, f"Native CoreMark compile failed (rc={rc}):\n{cm_build}"

            rc, readelf_out = console1.run_guest("readelf -h -A /root/coremark/coremark.exe")
            assert rc == 0 and "RISC-V" in readelf_out and "RVC" in readelf_out and "double-float ABI" in readelf_out, readelf_out
            assert "_v1p0" not in readelf_out.lower(), f"Unexpected RVV attribute in CoreMark ELF:\n{readelf_out}"

            rc, cm_sha_out = console1.run_guest("sha256sum /root/coremark/coremark.exe")
            m_sha = re.search(r"([0-9a-f]{64})\s+/root/coremark/coremark\.exe", cm_sha_out)
            assert rc == 0 and m_sha is not None, cm_sha_out
            guest_coremark_sha256 = m_sha.group(1)

            rc, cm_run = console1.run_guest("/root/coremark/coremark.exe", timeout_s=600.0)
            assert rc == 0, f"CoreMark run failed (rc={rc}):\n{cm_run}"
            assert f"NONCE={nonce}" in cm_run, f"Nonce {nonce} missing from CoreMark output:\n{cm_run}"
            assert "Correct operation validated" in cm_run, f"CoreMark CRC validation failed:\n{cm_run}"
            cm_actual_iters = parse_coremark_iterations(cm_run)
            m_ips = re.search(r"Iterations/Sec\s*:\s*([0-9.]+)", cm_run)
            cm_ips = float(m_ips.group(1)) if m_ips else 0.0
            cm_per_mhz = round(cm_ips / (args.cpu_hz / 1e6), 4) if cm_ips else 0.0

            summary["native_coremark"] = {
                "nonce": nonce,
                "prebuilt_absent_verified": True,
                "compile_wall_sec": cm_build_sec,
                "requested_iterations": args.coremark_iters,
                "iterations": cm_actual_iters,
                "iterations_per_sec": cm_ips,
                "cm_per_mhz": cm_per_mhz,
                "guest_elf_sha256": guest_coremark_sha256,
                "readelf_excerpt": readelf_out.strip(),
                "run_output": cm_run.strip(),
            }
            summary["gates"]["gate4_native_gcc_coremark_nonced"] = True

            # =================================================================
            # GATE 5A: Write >= 64 MiB Persistence Payload & Clean Poweroff
            # =================================================================
            print(f"=== [S35-M5 GATE 5] 64 MiB ext4 Persistence + Cold Reboot ({utc_now()}) ===")
            persist_nonce = secrets.token_hex(16)
            write_64m_cmd = (
                f"python3 -c \""
                f"import hashlib; seed=b'{persist_nonce}'; "
                f"blk=(hashlib.sha256(seed).digest()*32768); "
                f"f=open('/root/s35_persist_64m.bin','wb'); "
                f"[f.write(blk) for _ in range(64)]; f.flush(); f.close()\" "
                "&& sync && sha256sum /root/s35_persist_64m.bin"
            )
            rc, p64_out = console1.run_guest(write_64m_cmd, timeout_s=300.0)
            m_p64 = re.search(r"([0-9a-f]{64})\s+/root/s35_persist_64m\.bin", p64_out)
            assert rc == 0 and m_p64 is not None, p64_out
            guest_persist_sha256 = m_p64.group(1)

            # Clean poweroff + quiescence before cold reboot (M2 VirtIO-blk stays untouched!)
            console1.send_raw("sync && poweroff\n")
            console1.wait_for(SHUTDOWN_REGEX, timeout_s=180.0, regex=True)
            time.sleep(1.0)
        finally:
            console1.stop()

        ctl.reset_assert(wait_ms=10000)
        st_r1 = ctl.status()
        assert st_r1["bar4_safe"], f"Pre-reboot quiesce failed: {st_r1}"
        assert_bridge_health(st_r1, "gate5_pre_reboot_quiesce")

        # Scrub ONLY M1 DRAM [0x0, 256 MiB) before reloading fw + Linux Image — NEVER touch M2 BAR4 VirtIO-blk window!
        print(f"=== [S35-M5 BOOT2 SCRUB] Zero-scrubbing 256 MiB M1 DRAM only (M2 disk untouched) ({utc_now()}) ===")
        summary["m1_dram_scrub_boot2"] = ctl.zero_dram(0x0, M1_DRAM_BYTES, verify=False)
        summary["m1_dram_scrub_boot2_elapsed_ms"] = parse_zero_elapsed_ms(summary["m1_dram_scrub_boot2"])
        print(f"  [BOOT2 SCRUB] {summary['m1_dram_scrub_boot2']}")
        ctl.load_file(0x0000_0000, args.fw_bin, "dram", verify=True)
        ctl.load_file(0x0020_0000, args.linux_image, "dram", verify=True)
        ctl.set_blk_cap(disk_sectors)

        # =====================================================================
        # GATE 5B + GATE 6: Cold Reboot #2 Persistence Verification + Continuous Soak
        # =====================================================================
        console2 = FursoyConsole(ctl, args.out_dir / "console_boot2_soak.log")
        console2.start()
        try:
            print(f"=== [S35-M5 GATE 5B] Cold Reboot #2 & Persistence Check ({utc_now()}) ===")
            ctl.reset_release()
            boot2_tele: list[dict[str, Any]] = []
            summary["boot2_post_release_telemetry"] = boot2_tele
            b2_stop = threading.Event()
            b2_th = start_post_release_telemetry(ctl, "BOOT2", boot2_tele, b2_stop)
            try:
                console2.login_alpine(timeout_s=360.0)
            finally:
                b2_stop.set()
                b2_th.join(timeout=5.0)
            assert_bridge_health(ctl.status(), "gate5_post_boot2")

            rc, p64_rb = console2.run_guest("sha256sum /root/s35_persist_64m.bin /root/coremark/coremark.exe", timeout_s=300.0)
            assert rc == 0, p64_rb
            assert guest_persist_sha256 in p64_rb, f"64 MiB file did not persist across reboot!\n{p64_rb}"
            assert guest_coremark_sha256 in p64_rb, f"CoreMark ELF did not persist across reboot!\n{p64_rb}"
            summary["persistence"] = {
                "persist_64m_sha256": guest_persist_sha256,
                "coremark_elf_sha256": guest_coremark_sha256,
                "reboot_verified": True,
            }
            summary["gates"]["gate5_64mib_ext4_reboot_persistence"] = True

            # Compile lightweight pthreads + FP64 + atomic stress natively for soak
            stress_src = (
                "cat > /root/s35_soak_stress.c << 'EOF'\n"
                "#include <pthread.h>\n#include <stdint.h>\n#include <stdio.h>\n#include <math.h>\n"
                "static volatile uint64_t g_cnt = 0;\n"
                "static void *worker(void *arg) {\n"
                "  int id = *(int*)arg; double acc = 1.0 + id * 0.125;\n"
                "  for (int i = 0; i < 500000; ++i) {\n"
                "    __atomic_fetch_add(&g_cnt, 1ULL, __ATOMIC_ACQ_REL);\n"
                "    acc = fma(acc, 0.999999, 0.000001 * (double)(i & 15));\n"
                "  }\n"
                "  if (!(acc > 0.0)) return (void*)1;\n"
                "  return NULL;\n"
                "}\n"
                "int main(void) {\n"
                "  pthread_t t[4]; int ids[4] = {0,1,2,3};\n"
                "  for (int i = 0; i < 4; ++i) pthread_create(&t[i], NULL, worker, &ids[i]);\n"
                "  for (int i = 0; i < 4; ++i) { void *r=NULL; pthread_join(t[i], &r); if (r) return 2; }\n"
                "  if (g_cnt != 2000000ULL) { printf(\"ATOMIC_FAIL %llu\\n\", (unsigned long long)g_cnt); return 3; }\n"
                "  printf(\"SOAK_ATOMIC_FP64_PASS cnt=%llu\\n\", (unsigned long long)g_cnt);\n"
                "  return 0;\n"
                "}\nEOF\n"
                "gcc -O2 -pthread /root/s35_soak_stress.c -lm -o /root/s35_soak_stress"
            )
            rc, st_comp = console2.run_guest(stress_src, timeout_s=360.0)
            assert rc == 0, f"Soak stress compile failed:\n{st_comp}"

            # Interactive UART RX stress (>= 4 KiB round-trip commands)
            rx_total = 0
            for k in range(32):
                payload = f"FURSOY_RX_STRESS_{k:02d}_" + ("A" * 120)
                rc, echo_out = console2.run_guest(f"printf '%s\\n' '{payload}'", timeout_s=30.0)
                assert rc == 0 and payload in echo_out, f"UART RX echo mismatch at iter {k}"
                rx_total += len(payload) + 20
            summary["uart_rx_stress_bytes"] = rx_total

            # Continuous Soak Loop (gcc rebuild + python3 + atomic/FP64 + ext4 I/O + misalign)
            print(f"=== [S35-M5 GATE 6] Starting {args.soak_minutes:.1f}-min Continuous Hardware Soak ({utc_now()}) ===")
            soak_start = time.monotonic()
            soak_end = soak_start + args.soak_minutes * 60.0
            next_hb = soak_start
            hb_interval = args.heartbeat_minutes * 60.0
            soak_iters = 0
            soak_gcc_rebuilds = 0
            soak_py_runs = 0
            peak_mem_used_kb = 0
            peak_swap_used_kb = 0
            st_soak_start = ctl.status()
            assert_bridge_health(st_soak_start, "gate6_soak_start")

            while time.monotonic() < soak_end:
                soak_iters += 1
                rc, s_out = console2.run_guest("/root/s35_soak_stress", timeout_s=300.0)
                assert rc == 0 and "SOAK_ATOMIC_FP64_PASS" in s_out, f"Soak iter {soak_iters} atomic/FP fail:\n{s_out}"

                rc, io_out = console2.run_guest(
                    "dd if=/dev/urandom of=/tmp/soak_io.bin bs=1M count=4 2>/dev/null && sync && "
                    "cp /tmp/soak_io.bin /root/soak_io_chk.bin && sync && "
                    "cmp /tmp/soak_io.bin /root/soak_io_chk.bin && rm -f /tmp/soak_io.bin /root/soak_io_chk.bin",
                    timeout_s=180.0,
                )
                assert rc == 0, f"Soak iter {soak_iters} ext4 I/O fail:\n{io_out}"

                # Periodic native gcc rebuild + python3 workload inside soak
                if soak_iters % 2 == 1:
                    rc, py_s = console2.run_guest(
                        f"python3 -c \"import hashlib, math; "
                        f"s=sum(math.sqrt(i+1.0) for i in range(4000)); "
                        f"h=hashlib.sha256(f'soak-{soak_iters}-{{s:.4f}}'.encode()).hexdigest(); "
                        f"assert len(h)==64; print('SOAK_PY_OK', h[:16])\"",
                        timeout_s=240.0,
                    )
                    assert rc == 0 and "SOAK_PY_OK" in py_s, f"Soak iter {soak_iters} python3 fail:\n{py_s}"
                    soak_py_runs += 1
                else:
                    rc, gcc_s = console2.run_guest(
                        "gcc -O2 -pthread /root/s35_soak_stress.c -lm -o /tmp/s35_soak_rebuild && "
                        "/tmp/s35_soak_rebuild && rm -f /tmp/s35_soak_rebuild",
                        timeout_s=360.0,
                    )
                    assert rc == 0 and "SOAK_ATOMIC_FP64_PASS" in gcc_s, f"Soak iter {soak_iters} gcc rebuild fail:\n{gcc_s}"
                    soak_gcc_rebuilds += 1

                if soak_iters % 3 == 0:
                    rc, mis2 = console2.run_guest("/usr/local/bin/s35_misalign_test", timeout_s=60.0)
                    assert rc == 0 and "PASS" in mis2, f"Soak iter {soak_iters} misalign fail:\n{mis2}"

                now_m = time.monotonic()
                if now_m >= next_hb or now_m >= soak_end:
                    hw_st = ctl.status()
                    assert_bridge_health(hw_st, f"gate6_heartbeat_iter_{soak_iters}")
                    rc, hb_txt = console2.run_guest(
                        "uptime && grep -E 'MemTotal|MemAvailable|SwapTotal|SwapFree' /proc/meminfo && cat /proc/interrupts",
                        timeout_s=60.0,
                    )
                    assert rc == 0, hb_txt
                    mt = re.search(r"MemTotal:\s+(\d+)", hb_txt)
                    ma = re.search(r"MemAvailable:\s+(\d+)", hb_txt)
                    st_tot = re.search(r"SwapTotal:\s+(\d+)", hb_txt)
                    st_fr = re.search(r"SwapFree:\s+(\d+)", hb_txt)
                    if mt and ma:
                        peak_mem_used_kb = max(peak_mem_used_kb, int(mt.group(1)) - int(ma.group(1)))
                    if st_tot and st_fr:
                        peak_swap_used_kb = max(peak_swap_used_kb, int(st_tot.group(1)) - int(st_fr.group(1)))
                    hb = {
                        "utc": utc_now(),
                        "elapsed_sec": round(now_m - soak_start, 1),
                        "soak_iter": soak_iters,
                        "gcc_rebuilds": soak_gcc_rebuilds,
                        "py_runs": soak_py_runs,
                        "hart0_mcycle": hw_st["hart0_mcycle"],
                        "hart0_minstret": hw_st["hart0_minstret"],
                        "tx_overflow_cnt": hw_st["tx_overflow_cnt"],
                        "dram_err_cnt": hw_st["dram_err_cnt"],
                        "blk_err_cnt": hw_st["blk_err_cnt"],
                        "guest_snapshot": hb_txt.strip(),
                    }
                    summary["heartbeats"].append(hb)
                    print(
                        f"[SOAK HB] utc={hb['utc']} elapsed={hb['elapsed_sec']}s iter={soak_iters} "
                        f"gcc={soak_gcc_rebuilds} py={soak_py_runs} mcycle={hb['hart0_mcycle']} "
                        f"tx_ovf={hb['tx_overflow_cnt']} dram_err={hb['dram_err_cnt']} blk_err={hb['blk_err_cnt']}",
                        flush=True,
                    )
                    next_hb = now_m + hb_interval

            st_soak_end = ctl.status()
            assert_bridge_health(st_soak_end, "gate6_soak_end")
            rc, dmesg2 = console2.run_guest("dmesg", timeout_s=60.0)
            d2_err = check_dmesg_clean(dmesg2)
            assert all(v == 0 for v in d2_err.values()), f"Soak dmesg errors: {d2_err}"
            (args.out_dir / "dmesg_post_soak.log").write_text(dmesg2, encoding="utf-8")

            summary["soak"] = {
                "duration_sec": round(time.monotonic() - soak_start, 2),
                "soak_iterations": soak_iters,
                "gcc_rebuilds": soak_gcc_rebuilds,
                "py_runs": soak_py_runs,
                "total_atomic_ops": (soak_iters + soak_gcc_rebuilds) * 2_000_000,
                "delta_mcycle": st_soak_end["hart0_mcycle"] - st_soak_start["hart0_mcycle"],
                "peak_mem_used_kb": peak_mem_used_kb,
                "peak_swap_used_kb": peak_swap_used_kb,
                "dmesg_error_counts": d2_err,
                "tx_overflow_cnt": st_soak_end["tx_overflow_cnt"],
                "dram_err_cnt": st_soak_end["dram_err_cnt"],
                "blk_err_cnt": st_soak_end["blk_err_cnt"],
            }
            summary["gates"]["gate6_continuous_soak_zero_errors"] = True

            # =================================================================
            # GATE 7A: Final Quiescence Protocol (`sync && poweroff`)
            # =================================================================
            print(f"=== [S35-M5 GATE 7] Final Quiescence, BAR4 Disk Dump & Host Forensics ({utc_now()}) ===")
            console2.send_raw("sync && poweroff\n")
            console2.wait_for(SHUTDOWN_REGEX, timeout_s=180.0, regex=True)
            time.sleep(1.0)
        finally:
            console2.stop()

        ctl.reset_assert(wait_ms=10000)
        st_final = ctl.status()
        assert st_final["bar4_safe"], f"Final quiesce failed: {st_final}"
        assert_bridge_health(st_final, "gate7_final_quiesce")
        summary["final_status"] = st_final

        # =====================================================================
        # GATE 7B: BAR4 Dump & Independent Host e2fsck + debugfs SHA-256 Forensics
        # =====================================================================
        dumped_disk = args.out_dir / "dumped_alpine_1gib.ext4"
        summary["dump_disk"] = ctl.dump_file(0x1_0000_0000, disk_bytes, dumped_disk, "blk")

        e2 = run_host(["e2fsck", "-fn", str(dumped_disk)], check=False, timeout=300)
        (args.out_dir / "host_e2fsck.log").write_text(e2.stdout + e2.stderr, encoding="utf-8")
        assert e2.returncode == 0, f"Host e2fsck -fn failed (rc={e2.returncode}):\n{e2.stdout}\n{e2.stderr}"

        ext_cm = args.out_dir / "extracted_coremark.exe"
        ext_64m = args.out_dir / "extracted_s35_persist_64m.bin"
        run_host(["debugfs", "-R", f"dump /root/coremark/coremark.exe {ext_cm}", str(dumped_disk)], timeout=120)
        run_host(["debugfs", "-R", f"dump /root/s35_persist_64m.bin {ext_64m}", str(dumped_disk)], timeout=120)

        host_cm_sha = sha256_file(ext_cm)
        host_64m_sha = sha256_file(ext_64m)
        assert host_cm_sha == guest_coremark_sha256, f"CoreMark ELF SHA mismatch! host={host_cm_sha} guest={guest_coremark_sha256}"
        assert host_64m_sha == guest_persist_sha256, f"64 MiB persist SHA mismatch! host={host_64m_sha} guest={guest_persist_sha256}"
        assert f"NONCE={nonce}".encode("utf-8") in ext_cm.read_bytes(), "Nonce missing inside extracted CoreMark ELF!"

        summary["host_forensics"] = {
            "e2fsck_rc": e2.returncode,
            "host_coremark_elf_sha256": host_cm_sha,
            "guest_coremark_elf_sha256": guest_coremark_sha256,
            "coremark_sha_exact_match": True,
            "coremark_nonce_in_extracted_elf": True,
            "host_persist_64m_sha256": host_64m_sha,
            "guest_persist_64m_sha256": guest_persist_sha256,
            "persist_64m_sha_exact_match": True,
        }
        summary["gates"]["gate7_quiesced_bar4_dump_e2fsck_debugfs"] = True
        summary["all_gates_pass"] = all(summary["gates"].values())
        summary["status"] = "PASS" if summary["all_gates_pass"] else "FAILED"

        # Remove bulky raw 1 GiB dump after host forensics succeed so S3 sync only uploads reports/logs
        dumped_disk.unlink(missing_ok=True)
        ext_64m.unlink(missing_ok=True)
        exit_code = 0
    except Exception as exc:
        summary["status"] = "FAILED"
        summary["all_gates_pass"] = False
        summary["error"] = f"{type(exc).__name__}: {exc}"
        if ctl is not None:
            try:
                summary["failure_status"] = ctl.status()
                print(f"[S35-M5 FAILURE STATUS] {json.dumps(summary['failure_status'])}", file=sys.stderr)
                if "dbg_pc" in summary["failure_status"]:
                    fs = summary["failure_status"]
                    print(
                        f"[S35-M5 FAILURE DBG-TAP] dbg_pc={fs['dbg_pc']} "
                        f"core={json.dumps(fs.get('dbg_core_stat', {}), sort_keys=True)} "
                        f"mem={json.dumps(fs.get('dbg_mem_stat', {}), sort_keys=True)}",
                        file=sys.stderr,
                    )
            except Exception as st_exc:
                summary["failure_status_error"] = repr(st_exc)
        try:
            summary["failure_fpga_metrics_M"] = capture_fpga_metrics(
                args.slot, args.out_dir / "fpga_metrics_failure.txt"
            )
        except Exception as m_exc:
            summary["failure_fpga_metrics_error"] = repr(m_exc)
        print(f"[S35-M5 ERROR] {summary['error']}", file=sys.stderr)
        exit_code = 1
    finally:
        summary["completed_utc"] = utc_now()
        out_json.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
        print(f"=== [S35-M5 SUMMARY status={summary['status']}] Wrote {out_json} ({summary['completed_utc']}) ===")
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
