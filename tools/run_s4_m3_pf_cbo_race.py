#!/usr/bin/env python3
"""Fursoy S4-M3 P0 Regression Runner: L1D Prefetcher vs cbo_state_q Race.

Compiles software/baremetal/s4_m3_pf_cbo_race.S and executes it on BOTH:
  1. fursoy_s2_soc (NUM_HARTS=2, SMP_COHERENCE_EN=1, ENABLE_PREFETCH=1) + S2SwmrScoreboard + DRAM oracle
  2. fursoy_s1_soc (SMP_COHERENCE_EN=0, ENABLE_PREFETCH=1) + DRAM oracle
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s1_rtl_manifest import SOC_RTL  # noqa: E402
from s2_verilator_lib import (  # noqa: E402
    compute_rtl_sha256,
    ensure_soc_lib,
    get_build_jobs,
    get_verilator_threads,
    link_verilator_tb,
    run_cmd,
)

ASM_SRC = ROOT / "software/baremetal/s4_m3_pf_cbo_race.S"
LINK_LD = ROOT / "software/baremetal/s2_link.ld"
BUILD_DIR = ROOT / "build/s4_m3/pf_cbo_race"

TB_S2_CPP = r"""
#include <array>
#include <cstdint>
#include <cstring>
#include <deque>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vfursoy_s2_soc.h"
#include "verilated.h"
#include "s2_swmr_scoreboard.h"

#ifndef NUM_HARTS
#define NUM_HARTS 2
#endif

static constexpr uint64_t RAM_BASE = 0x80000000ULL;
static constexpr uint64_t RAM_SIZE = 256 * 1024 * 1024ULL;
static constexpr uint64_t PA_FLUSH_LINE = 0x80500100ULL;
static constexpr uint64_t EXPECT_FLUSH_VAL = 0xF105DEADBEEF1234ULL;

struct DRAMRd { uint64_t la; uint8_t hart, mid, tag; uint64_t ready; };
struct DRAMWr { uint8_t hart; uint64_t ready; };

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
  uint64_t max_cycles = (argc >= 3) ? std::stoull(argv[2]) : 200000ULL;
  uint64_t dram_lat   = (argc >= 4) ? std::stoull(argv[3]) : 6ULL;

  std::vector<uint8_t> ram(RAM_SIZE, 0);
  load_elf(elf, ram);

  Vfursoy_s2_soc dut;
  S2SwmrScoreboard<NUM_HARTS> sb;
  sb.bind(dut.rootp);

  dut.clk_i = 0; dut.rst_i = 1; dut.frontend_en_i = 1;
  dut.irq_sources_i = 0; dut.irq_external_i = 0;
  dut.uart_rx_valid_i = 0; dut.uart_rx_data_i = 0;
  dut.dram_req_ready_i = 1; dut.dram_rd_rsp_valid_i = 0;
  dut.dram_wr_rsp_valid_i = 0; dut.blk_req_ready_i = 1; dut.blk_rsp_valid_i = 0;

  for (int i = 0; i < 8; i++) {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
  }
  dut.rst_i = 0;

  std::deque<DRAMRd> rd_q;
  std::deque<DRAMWr> wr_q;
  std::string line_buf;
  bool sb_ok = true, oracle_ok = false, seen_pass = false, seen_fail = false;
  uint64_t cycles = 0;
  int post = 0;

  while (cycles < max_cycles && !Verilated::gotFinish()) {
    dut.dram_rd_rsp_valid_i = 0;
    dut.dram_wr_rsp_valid_i = 0;
    if (!rd_q.empty() && rd_q.front().ready <= cycles) {
      auto r = rd_q.front(); rd_q.pop_front();
      dut.dram_rd_rsp_valid_i = 1;
      dut.dram_rd_rsp_hart_i = r.hart;
      dut.dram_rd_rsp_mid_i  = r.mid;
      dut.dram_rd_rsp_tag_i  = r.tag;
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
      auto w = wr_q.front(); wr_q.pop_front();
      dut.dram_wr_rsp_valid_i = 1;
      dut.dram_wr_rsp_hart_i = w.hart;
    }

    dut.clk_i = 0; dut.eval();
    if (dut.dram_req_valid_o && dut.dram_req_ready_i) {
      uint64_t la = dut.dram_req_addr_o;
      uint64_t pa = la << 6;
      if (dut.dram_req_write_o) {
        if (pa >= RAM_BASE && pa + 64 <= RAM_BASE + RAM_SIZE)
          std::memcpy(&ram[pa - RAM_BASE], (const void *)&dut.dram_req_wdata_o, 64);
        wr_q.push_back({uint8_t(dut.dram_req_hart_o), cycles + 2});
      } else {
        rd_q.push_back({la, uint8_t(dut.dram_req_hart_o), uint8_t(dut.dram_req_mid_o),
                        uint8_t(dut.dram_req_tag_o), cycles + dram_lat});
      }
    }

    dut.clk_i = 1; dut.eval();
    cycles++;

    if (!sb.check_cycle(cycles)) {
      std::cerr << "[SB ERROR] cycle=" << cycles << ": " << sb.stats.first_error << "\n";
      sb_ok = false;
      break;
    }

    if (dut.uart_tx_valid_o) {
      char ch = char(dut.uart_tx_data_o);
      if (ch == '\n') {
        std::cout << "[UART_S2] " << line_buf << "\n";
        if (line_buf == "[PF_CBO_FLUSH_CHECK]") {
          uint64_t v = get64(ram, PA_FLUSH_LINE - RAM_BASE);
          oracle_ok = (v == EXPECT_FLUSH_VAL);
          if (!oracle_ok) std::cerr << "[ORACLE FAIL S2] ram=0x" << std::hex << v << std::dec << "\n";
        } else if (line_buf == "[ALL_PASS]") {
          seen_pass = true;
        } else if (line_buf.rfind("[FAIL", 0) == 0) {
          seen_fail = true;
        }
        line_buf.clear();
      } else {
        line_buf.push_back(ch);
      }
    }
    if (seen_pass || seen_fail) {
      if (++post >= 64) break;
    }
  }
  bool ok = sb_ok && oracle_ok && seen_pass && !seen_fail && !Verilated::gotFinish() &&
            sb.stats.swmr_violations == 0 && sb.stats.data_coherence_violations == 0;
  std::cout << "[S2_RESULT] pass=" << (ok ? 1 : 0)
            << " cycles=" << cycles
            << " oracle_ok=" << (oracle_ok ? 1 : 0)
            << " seen_pass=" << (seen_pass ? 1 : 0)
            << " seen_fail=" << (seen_fail ? 1 : 0)
            << " got_finish=" << (Verilated::gotFinish() ? 1 : 0)
            << " swmr_viol=" << sb.stats.swmr_violations
            << "\n";
  return ok ? 0 : 1;
}
"""

TB_S1_CPP = r"""
#include <array>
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
static constexpr uint64_t PA_FLUSH_LINE = 0x80500100ULL;
static constexpr uint64_t EXPECT_FLUSH_VAL = 0xF105DEADBEEF1234ULL;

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
  uint64_t max_cycles = (argc >= 3) ? std::stoull(argv[2]) : 200000ULL;
  uint64_t dram_lat   = (argc >= 4) ? std::stoull(argv[3]) : 6ULL;

  std::vector<uint8_t> ram(RAM_SIZE, 0);
  load_elf(elf, ram);

  Vfursoy_s1_soc dut;
  dut.clk_i = 0; dut.rst_i = 1; dut.frontend_en_i = 1;
  dut.irq_sources_i = 0; dut.irq_external_i = 0;
  dut.dram_req_ready_i = 1; dut.dram_rd_rsp_valid_i = 0;
  dut.dram_wr_rsp_valid_i = 0;

  for (int i = 0; i < 8; i++) {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
  }
  dut.rst_i = 0;

  std::deque<DRAMRd> rd_q;
  std::deque<DRAMWr> wr_q;
  std::string line_buf;
  bool oracle_ok = false, seen_pass = false, seen_fail = false;
  uint64_t cycles = 0;
  int post = 0;

  while (cycles < max_cycles && !Verilated::gotFinish()) {
    dut.dram_rd_rsp_valid_i = 0;
    dut.dram_wr_rsp_valid_i = 0;
    if (!rd_q.empty() && rd_q.front().ready <= cycles) {
      auto r = rd_q.front(); rd_q.pop_front();
      dut.dram_rd_rsp_valid_i = 1;
      dut.dram_rd_rsp_mid_i  = r.mid;
      dut.dram_rd_rsp_tag_i  = r.tag;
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
        std::cout << "[UART_S1] " << line_buf << "\n";
        if (line_buf == "[PF_CBO_FLUSH_CHECK]") {
          uint64_t v = get64(ram, PA_FLUSH_LINE - RAM_BASE);
          oracle_ok = (v == EXPECT_FLUSH_VAL);
          if (!oracle_ok) std::cerr << "[ORACLE FAIL S1] ram=0x" << std::hex << v << std::dec << "\n";
        } else if (line_buf == "[ALL_PASS]") {
          seen_pass = true;
        } else if (line_buf.rfind("[FAIL", 0) == 0) {
          seen_fail = true;
          std::cerr << "[S1_FAIL_CSR] mcause=0x" << std::hex << dut.csr_mcause_o
                    << " mepc=0x" << dut.csr_mepc_o << " mtval=0x" << dut.csr_mtval_o << std::dec << "\n";
        }
        line_buf.clear();
      } else {
        line_buf.push_back(ch);
      }
    }
    if (seen_pass || seen_fail) {
      if (++post >= 64) break;
    }
  }
  bool ok = oracle_ok && seen_pass && !seen_fail && !Verilated::gotFinish();
  std::cout << "[S1_RESULT] pass=" << (ok ? 1 : 0)
            << " cycles=" << cycles
            << " oracle_ok=" << (oracle_ok ? 1 : 0)
            << " seen_pass=" << (seen_pass ? 1 : 0)
            << " seen_fail=" << (seen_fail ? 1 : 0)
            << " got_finish=" << (Verilated::gotFinish() ? 1 : 0)
            << "\n";
  return ok ? 0 : 1;
}
"""


def build_s1_sim(rtl_sha: str, jobs: int) -> Path:
    s1_dir = BUILD_DIR / f"s1_soc_{rtl_sha[:12]}"
    s1_dir.mkdir(parents=True, exist_ok=True)
    tb_cpp = s1_dir / "tb_s1.cpp"
    tb_cpp.write_text(TB_S1_CPP, encoding="utf-8")
    exe = s1_dir / "obj_dir" / "Vfursoy_s1_soc"
    if exe.exists():
        return exe
    cmd = [
        "verilator",
        "--cc", "--exe", "--build",
        "-j", str(jobs),
        "-O2",
        "-Wno-fatal",
        "-I" + str(ROOT / "rtl/core"),
        "-I" + str(ROOT / "rtl/platform"),
        "--top-module", "fursoy_s1_soc",
        "--Mdir", str(s1_dir / "obj_dir"),
        str(ROOT / "rtl/platform/fursoy_s1_soc.sv"),
        str(tb_cpp),
    ]
    rc, out = run_cmd(cmd)
    if rc != 0:
        raise RuntimeError(f"Verilator S1 build failed:\n{out[-2000:]}")
    return exe


def main() -> int:
    ap = argparse.ArgumentParser(description="Run S4-M3 P0 L1D Prefetch vs cbo_state_q Race Test")
    ap.add_argument("--max-cycles", type=int, default=200000)
    ap.add_argument("--dram-lat", type=int, default=6)
    ap.add_argument("--out", type=Path, default=BUILD_DIR / "pf_cbo_race_report.json")
    args = ap.parse_args()

    t0 = time.monotonic()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    rtl_sha = compute_rtl_sha256()

    ld_script = BUILD_DIR / "pf_cbo_race.ld"
    ld_script.write_text(
        """OUTPUT_ARCH("riscv")
ENTRY(_start)
SECTIONS
{
  . = 0x80000000;
  .text.init : { *(.text.init) }
  .text : { *(.text .text.*) }
  . = 0x80200000;
  .smode_text : { *(.smode_text) }
  .rodata : { *(.rodata .rodata.*) }
  .data : { *(.data .data.*) }
  .bss : { *(.bss .bss.*) }
}
""",
        encoding="utf-8",
    )

    elf = BUILD_DIR / "s4_m3_pf_cbo_race.elf"
    gcc_cmd = [
        "riscv64-unknown-elf-gcc",
        "-O2",
        "-march=rv64imac_zicsr_zifencei_zicbom",
        "-mabi=lp64",
        "-mcmodel=medany",
        "-mno-relax",
        "-nostdlib",
        "-nostartfiles",
        "-Wl,--no-relax",
        "-Wl,--build-id=none",
        "-T", str(ld_script),
        str(ASM_SRC),
        "-o", str(elf),
    ]
    rc, out = run_cmd(gcc_cmd)
    if rc != 0:
        raise RuntimeError(f"GCC failed:\n{out}")

    jobs = get_build_jobs()
    threads = get_verilator_threads()

    # 1. Run on fursoy_s2_soc (SMP_COHERENCE_EN=1, NUM_HARTS=2)
    tb_s2_cpp = BUILD_DIR / "tb_s2.cpp"
    tb_s2_cpp.write_text(TB_S2_CPP, encoding="utf-8")
    soc_mdir, soc_lib, global_objs, _, _ = ensure_soc_lib(
        2, jobs=jobs, threads=threads, log_path=BUILD_DIR / "s2_build.log"
    )
    s2_bin, _ = link_verilator_tb(
        2, tb_s2_cpp, soc_mdir, soc_lib, global_objs,
        BUILD_DIR / f"Vs4_m3_pf_cbo_s2_n2_{rtl_sha[:12]}", threads,
        extra_include_dirs=[ROOT / "verification"],
    )
    rc_s2, out_s2 = run_cmd([str(s2_bin), str(elf), str(args.max_cycles), str(args.dram_lat)])
    print(out_s2, flush=True)

    # 2. Run on fursoy_s1_soc (SMP_COHERENCE_EN=0)
    s1_bin = build_s1_sim(rtl_sha, jobs)
    rc_s1, out_s1 = run_cmd([str(s1_bin), str(elf), str(args.max_cycles), str(args.dram_lat)])
    print(out_s1, flush=True)

    passed = (rc_s2 == 0) and (rc_s1 == 0)
    report = {
        "schema_version": "fursoy.s4_m3.pf_cbo_race.v1",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": rtl_sha,
        "dram_lat": args.dram_lat,
        "status": "PASS" if passed else "FAIL",
        "smp1_s2_soc": {
            "rc": rc_s2,
            "pass": rc_s2 == 0,
            "summary_line": next((l for l in out_s2.splitlines() if l.startswith("[S2_RESULT]")), ""),
            "fail_tags": [l for l in out_s2.splitlines() if "[FAIL" in l or "ORACLE FAIL" in l or "ASSERTION" in l or "SB ERROR" in l],
        },
        "smp0_s1_soc": {
            "rc": rc_s1,
            "pass": rc_s1 == 0,
            "summary_line": next((l for l in out_s1.splitlines() if l.startswith("[S1_RESULT]")), ""),
            "fail_tags": [l for l in out_s1.splitlines() if "[FAIL" in l or "ORACLE FAIL" in l or "ASSERTION" in l],
        },
        "elapsed_seconds": round(time.monotonic() - t0, 2),
    }
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=2), flush=True)
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
