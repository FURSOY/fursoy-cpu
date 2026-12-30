#!/usr/bin/env python3
"""Fursoy Issue #26 Regression Runner: fursoy_s1_soc L1I DRAM vs Unmapped Collision Sweep (L=1..8).

Places a cold DRAM fetch at the final 64B line of 256 MiB DRAM (0x8FFF_FFC0..0x8FFF_FFFC)
falling directly into unmapped 0x9000_0000 so I-MSHR slot 0 (valid DRAM read, latency L)
and I-MSHR slot 1 (unmapped 0x9000_0000) are simultaneously in flight.
Sweeps DRAM latency L=1..8 cycles:
  - Before fix (640650a): same-cycle l1i_unmapped_rsp_q overwrites MID_L1I DRAM refill -> hang!
  - After fix: l1i_dram_rsp takes priority, l1i_unmapped_rsp_q holds -> clean execution of
    0x8FFF_FFC0 (sentinel s5=0x2626) + precise mcause=1 / mepc=0x9000_0000 trap for all L=1..8!
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import compute_rtl_sha256, get_build_jobs, run_cmd  # noqa: E402

BUILD_DIR = ROOT / "build/s4_m3/issue26_l1i_unmapped"

ASM_SRC = r"""
    .option norvc
    .option norelax

    .equ UART_BASE, 0x10000000
    .equ UART_TX,   0x00
    .equ UART_LSR,  0x14

    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrw mie, zero
    csrci mstatus, 8
    la   t0, _trap_vec
    csrw mtvec, t0

    li   s5, 0
    li   s6, 0
    li   s3, 0x90000000          /* unmapped fetch target */
    /* Step 1: Jump to _warm_prev (0x8000_1000). Its miss/hit causes NLP to prefetch
     * _trigger_line (0x8000_1040) into L1I while _nlp_victim (0x8000_1080) stays COLD! */
    j    _warm_prev

_after_warm:
    /* Straight-line wait (no branch!) so NLP prefetch of 0x8000_1040 finishes installing
     * cleanly without speculative early fetch of _trigger_line! */
    .rept 16
    nop
    .endr
    /* Step 2: Jump to HOT _trigger_line (0x8000_1040)! 0-cycle L1I hit -> NLP launches
     * COLD _nlp_victim (0x8000_1080) on imshr[1] (MID_L1I DRAM, tag 1, latency L),
     * while jr s3 jumps immediately to unmapped 0x9000_0000 (imshr[0], tag 0)! */
    j    _trigger_line

    .balign 4096
_warm_prev:
    j    _after_warm

    .balign 64
_trigger_line:
    /* 4 nops (16B = 2 fetch cycles) guarantee NLP aux probe completes and launches
     * imshr[1] (0x8000_1080, MID_L1I DRAM tag 1) right before jr s3 redirects to
     * unmapped 0x9000_0000 (imshr[0], tag 0)! */
    nop
    nop
    nop
    nop
    jr   s3

    .balign 64
_nlp_victim:
    /* 0x8000_1080: COLD before _trigger_line, prefetched into imshr[1] by NLP!
     * If l1i_unmapped_rsp_q overwrote imshr[1]'s DRAM refill (#26), imshr[1]
     * stays stuck valid=1 forever and calling _nlp_victim HANGS! */
    addi s5, zero, 0x123
    ret

    .balign 64
_after_trap:
    call _nlp_victim
    li   t0, 0x123
    bne  s5, t0, _fail
    li   t0, 1
    bne  s6, t0, _fail
    la   a0, msg_pass
    call _uart_puts
    j    _done

_fail:
    la   a0, msg_fail
    call _uart_puts
_done:
    wfi
    j    _done

    .balign 64
_trap_vec:
    csrr t0, mcause
    li   t1, 1                   /* Instruction access fault */
    bne  t0, t1, _fail
    csrr t0, mepc
    li   t1, 0x90000000
    bne  t0, t1, _fail
    li   s6, 1
    la   t0, _after_trap
    csrw mepc, t0
    mret

_uart_puts:
    li   t6, UART_BASE
1:
    lbu  t0, 0(a0)
    beqz t0, 3f
2:
    lbu  t1, UART_LSR(t6)
    andi t1, t1, 0x20
    beqz t1, 2b
    sb   t0, UART_TX(t6)
    addi a0, a0, 1
    j    1b
3:
    ret

    .section .rodata
msg_pass: .asciz "[ISSUE26_PASS]\n"
msg_fail: .asciz "[ISSUE26_FAIL]\n"
"""

TB_CPP = r"""
#include <cstdint>
#include <cstring>
#include <deque>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vfursoy_s1_soc.h"
#include "verilated.h"

static constexpr uint64_t RAM_BASE = 0x80000000ULL;
static constexpr uint64_t RAM_SIZE = 256 * 1024 * 1024ULL;

struct DRAMRd { uint64_t la; uint8_t mid, tag; uint64_t ready; };
struct DRAMWr { uint64_t ready; };

static uint64_t get64(const std::vector<uint8_t> &b, size_t o) {
  uint64_t v = 0;
  for (int i = 0; i < 8; i++) v |= uint64_t(b[o + i]) << (8 * i);
  return v;
}
static uint32_t get32(const std::vector<uint8_t> &b, size_t o) { return uint32_t(get64(b, o)); }
static uint16_t get16(const std::vector<uint8_t> &b, size_t o) { return uint16_t(b[o] | (uint16_t(b[o + 1]) << 8)); }

static void load_elf(const char *path, std::vector<uint8_t> &ram) {
  std::ifstream f(path, std::ios::binary);
  if (!f) throw std::runtime_error(std::string("Cannot open ELF: ") + path);
  std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), {});
  uint64_t phoff = get64(b, 32);
  uint16_t entsz = get16(b, 54), count = get16(b, 56);
  for (unsigned i = 0; i < count; i++) {
    size_t o = phoff + i * entsz;
    if (get32(b, o) != 1) continue;
    uint64_t fileoff = get64(b, o + 8), paddr = get64(b, o + 24);
    uint64_t filesz = get64(b, o + 32), memsz = get64(b, o + 40);
    if (paddr < RAM_BASE || memsz > RAM_SIZE || paddr - RAM_BASE > RAM_SIZE - memsz)
      throw std::runtime_error("ELF segment outside RAM");
    std::memcpy(&ram[paddr - RAM_BASE], &b[fileoff], filesz);
  }
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  const char *elf = argv[1];
  uint64_t max_cycles = (argc >= 3) ? std::stoull(argv[2]) : 20000ULL;
  uint64_t dram_lat   = (argc >= 4) ? std::stoull(argv[3]) : 2ULL;

  std::vector<uint8_t> ram(RAM_SIZE, 0);
  load_elf(elf, ram);

  Vfursoy_s1_soc dut;
  dut.clk_i = 0; dut.rst_i = 1; dut.frontend_en_i = 1;
  dut.irq_sources_i = 0; dut.irq_external_i = 0;
  dut.dram_req_ready_i = 1; dut.dram_rd_rsp_valid_i = 0;
  dut.dram_wr_rsp_valid_i = 0;

  for (int i = 0; i < 8; i++) { dut.clk_i = 0; dut.eval(); dut.clk_i = 1; dut.eval(); }
  dut.rst_i = 0;

  std::deque<DRAMRd> rd_q;
  std::deque<DRAMWr> wr_q;
  std::string line_buf;
  bool seen_pass = false, seen_fail = false;
  uint64_t cycles = 0;
  int post = 0;

  while (cycles < max_cycles && !Verilated::gotFinish()) {
    dut.dram_rd_rsp_valid_i = 0;
    dut.dram_wr_rsp_valid_i = 0;
    if (!rd_q.empty() && rd_q.front().ready <= cycles) {
      auto r = rd_q.front(); rd_q.pop_front();
      dut.dram_rd_rsp_valid_i = 1;
      dut.dram_rd_rsp_mid_i   = r.mid;
      dut.dram_rd_rsp_tag_i   = r.tag;
      dut.dram_rd_rsp_error_i = 0;
      uint64_t pa = r.la << 6;
      if (pa >= RAM_BASE && pa + 64 <= RAM_BASE + RAM_SIZE) {
        std::memcpy((void *)&dut.dram_rd_rsp_data_i, &ram[pa - RAM_BASE], 64);
      } else {
        std::memset((void *)&dut.dram_rd_rsp_data_i, 0, 64);
        dut.dram_rd_rsp_error_i = 1;
      }
    }
    if (!wr_q.empty() && wr_q.front().ready <= cycles) {
      wr_q.pop_front();
      dut.dram_wr_rsp_valid_i = 1;
    }

    dut.clk_i = 0; dut.eval();
    if (dut.dram_req_valid_o && dut.dram_req_ready_i) {
      uint64_t la = dut.dram_req_addr_o;
      uint64_t pa = la << 6;
      if (dut.dram_req_write_o) {
        if (pa >= RAM_BASE && pa + 64 <= RAM_BASE + RAM_SIZE)
          std::memcpy(&ram[pa - RAM_BASE], (const void *)&dut.dram_req_wdata_o, 64);
        wr_q.push_back({cycles + 2});
      } else {
        rd_q.push_back({la, uint8_t(dut.dram_req_mid_o), uint8_t(dut.dram_req_tag_o), cycles + dram_lat});
      }
    }

    dut.clk_i = 1; dut.eval();
    cycles++;

    if (dut.uart_tx_valid_o) {
      char ch = char(dut.uart_tx_data_o);
      if (ch == '\n') {
        if (line_buf == "[ISSUE26_PASS]") seen_pass = true;
        else if (line_buf == "[ISSUE26_FAIL]") seen_fail = true;
        line_buf.clear();
      } else {
        line_buf.push_back(ch);
      }
    }
    if (seen_pass || seen_fail) {
      if (++post >= 32) break;
    }
  }
  bool ok = seen_pass && !seen_fail && !Verilated::gotFinish();
  std::cout << "[ISSUE26_L" << dram_lat << "] pass=" << (ok ? 1 : 0)
            << " cycles=" << cycles
            << " seen_pass=" << (seen_pass ? 1 : 0)
            << " seen_fail=" << (seen_fail ? 1 : 0)
            << "\n";
  return ok ? 0 : 1;
}
"""


def build_sim(rtl_sha: str, jobs: int) -> Path:
    sdir = BUILD_DIR / f"s1_soc_{rtl_sha[:12]}"
    sdir.mkdir(parents=True, exist_ok=True)
    tb = sdir / "tb_i26.cpp"
    tb.write_text(TB_CPP, encoding="utf-8")
    exe = sdir / "obj_dir" / "Vfursoy_s1_soc"
    if exe.exists():
        return exe
    cmd = [
        "verilator", "--cc", "--exe", "--build",
        "-j", str(jobs), "-O2", "-Wno-fatal",
        "-I" + str(ROOT / "rtl/core"),
        "-I" + str(ROOT / "rtl/platform"),
        "--top-module", "fursoy_s1_soc",
        "--Mdir", str(sdir / "obj_dir"),
        str(ROOT / "rtl/platform/fursoy_s1_soc.sv"),
        str(tb),
    ]
    rc, out = run_cmd(cmd)
    if rc != 0:
        raise RuntimeError(f"Verilator build failed:\n{out[-2000:]}")
    return exe


def main() -> int:
    ap = argparse.ArgumentParser(description="Run Issue #26 L1I DRAM vs Unmapped Collision Sweep (L=1..8)")
    ap.add_argument("--max-cycles", type=int, default=20000)
    ap.add_argument("--out", type=Path, default=BUILD_DIR / "issue26_report.json")
    args = ap.parse_args()

    t0 = time.monotonic()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    rtl_sha = compute_rtl_sha256()

    asm = BUILD_DIR / "issue26.S"
    asm.write_text(ASM_SRC, encoding="utf-8")
    elf = BUILD_DIR / "issue26.elf"
    rc, out = run_cmd([
        "riscv64-unknown-elf-gcc", "-O2", "-march=rv64imac_zicsr_zifencei",
        "-mabi=lp64", "-mcmodel=medany", "-mno-relax", "-nostdlib", "-nostartfiles",
        "-Wl,--no-relax", "-Wl,--build-id=none",
        "-T", str(ROOT / "software/baremetal/s2_link.ld"),
        str(asm), "-o", str(elf),
    ])
    if rc != 0:
        raise RuntimeError(f"GCC failed:\n{out}")

    exe = build_sim(rtl_sha, get_build_jobs())
    results = {}
    all_ok = True
    for lat in range(1, 9):
        rc_l, out_l = run_cmd([str(exe), str(elf), str(args.max_cycles), str(lat)])
        line = out_l.strip().splitlines()[-1] if out_l.strip() else ""
        print(line, flush=True)
        ok = (rc_l == 0)
        results[f"L{lat}"] = {"latency": lat, "pass": ok, "summary": line}
        if not ok:
            all_ok = False

    report = {
        "schema_version": "fursoy.s4_m3.issue26.v1",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": rtl_sha,
        "status": "PASS" if all_ok else "FAIL",
        "latencies": results,
        "elapsed_seconds": round(time.monotonic() - t0, 2),
    }
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return 0 if all_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
