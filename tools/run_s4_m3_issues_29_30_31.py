#!/usr/bin/env python3
"""Fursoy Post-S4-M3 Directed Regression Runner for Issues #29, #30, and #31.

Runs on fursoy_s2_soc (NUM_HARTS=2, 100%-cycle S2SwmrScoreboard) + standalone s3a_m2b_l1d_tb (SMP=1):
  - Issue #29:
      (a) Standalone s3a_m2b_l1d_tb (SMP=1): asserts SNOOP_GETS acceptance <= 10 cyc during 4-waiter refills.
      (b) 2-hart streaming 4-load-per-line L2-hit read loop vs remote SNOOP_GETS + stop-flag invalidation
          with per-hart progress watchdogs (both harts must continuously retire, zero starvation).
  - Issue #30:
      2-hart amoadd.d counter + spinlock + continuous L1D prefetch misses + frequent CLINT timer IRQs
      + misaligned-load-after-amoadd.d flush variant across DRAM latencies 2..11 (0 lost updates, 0 E2 $fatal).
  - Issue #31:
      (a) Mispredicted branch over misaligned lr.d during contended lr.d/sc.d vs remote amoadd.d (latencies 2..11).
      (b) Mispredicted branch over misaligned sc.d (0 L3266 $fatal assertions).
      (c) Sv39 S-mode page-faulting lr.d and PMP-denied lr.d followed by unpaired sc.d asserting rd == 1.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import (  # noqa: E402
    compute_rtl_sha256,
    ensure_soc_lib,
    get_build_jobs,
    get_verilator_threads,
    link_verilator_tb,
    run_cmd,
)

BUILD_DIR = ROOT / "build/s4_m3/issues_29_30_31"
LINK_LD = ROOT / "software/baremetal/s2_link.ld"

# Custom TB with configurable DRAM latency + per-hart progress watchdog + 100%-cycle S2SwmrScoreboard
TB_SMP_LAT_CPP = r"""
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
  uint64_t max_cycles   = (argc >= 3) ? std::stoull(argv[2]) : 500000ULL;
  uint64_t dram_lat     = (argc >= 4) ? std::stoull(argv[3]) : 4ULL;
  uint64_t hart_wdog    = (argc >= 5) ? std::stoull(argv[4]) : 0ULL; // 0 = disabled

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

  for (int i = 0; i < 8; i++) { dut.clk_i = 0; dut.eval(); dut.clk_i = 1; dut.eval(); }
  dut.rst_i = 0;

  std::deque<DRAMRd> rd_q;
  std::deque<DRAMWr> wr_q;
  std::string line_buf;
  bool sb_ok = true, seen_pass = false, seen_fail = false, wdog_fail = false;
  uint64_t cycles = 0;
  uint64_t hart_commits[NUM_HARTS] = {0};
  uint64_t hart_last_prog[NUM_HARTS] = {0};
  uint64_t hart_max_gap[NUM_HARTS] = {0};
  int post = 0;

  while (cycles < max_cycles && !Verilated::gotFinish()) {
    dut.dram_rd_rsp_valid_i = 0;
    dut.dram_wr_rsp_valid_i = 0;
    if (!rd_q.empty() && rd_q.front().ready <= cycles) {
      auto r = rd_q.front(); rd_q.pop_front();
      dut.dram_rd_rsp_valid_i = 1;
      dut.dram_rd_rsp_hart_i  = r.hart;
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
      auto w = wr_q.front(); wr_q.pop_front();
      dut.dram_wr_rsp_valid_i = 1;
      dut.dram_wr_rsp_hart_i  = w.hart;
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

    for (int h = 0; h < NUM_HARTS; h++) {
      uint8_t rv = dut.retire_valid_o[h];
      int cnt = ((rv & 1u) ? 1 : 0) + ((rv & 2u) ? 1 : 0);
      if (cnt > 0) {
        uint64_t gap = cycles - hart_last_prog[h];
        if (gap > hart_max_gap[h]) hart_max_gap[h] = gap;
        hart_last_prog[h] = cycles;
        hart_commits[h] += cnt;
      } else if (hart_wdog > 0 && !seen_pass && (cycles - hart_last_prog[h]) > hart_wdog) {
        std::cerr << "[PER_HART_WATCHDOG FAIL] hart=" << h << " stalled for "
                  << (cycles - hart_last_prog[h]) << " cycles at cycle=" << cycles << "\n";
        wdog_fail = true;
      }
    }
    if (wdog_fail) break;

    if (dut.uart_tx_valid_o) {
      char ch = char(dut.uart_tx_data_o);
      if (ch == '\n') {
        std::cout << "[UART] " << line_buf << "\n";
        if (line_buf == "[ALL_PASS]") seen_pass = true;
        else if (line_buf.rfind("[FAIL", 0) == 0) seen_fail = true;
        line_buf.clear();
      } else {
        line_buf.push_back(ch);
      }
    }
    if (seen_pass || seen_fail) {
      if (++post >= 64) break;
    }
  }

  bool ok = sb_ok && seen_pass && !seen_fail && !wdog_fail && !Verilated::gotFinish() &&
            sb.stats.swmr_violations == 0 && sb.stats.metadata_violations == 0 &&
            sb.stats.inclusion_violations == 0 && sb.stats.data_coherence_violations == 0;
  std::cout << "[SMP_SUMMARY] pass=" << (ok ? 1 : 0)
            << " lat=" << dram_lat
            << " cycles=" << cycles
            << " h0_commits=" << hart_commits[0]
            << " h1_commits=" << hart_commits[1]
            << " h0_max_gap=" << hart_max_gap[0]
            << " h1_max_gap=" << hart_max_gap[1]
            << " swmr_viol=" << sb.stats.swmr_violations
            << " data_viol=" << sb.stats.data_coherence_violations
            << "\n";
  return ok ? 0 : 1;
}
"""

# ---------------------------------------------------------------------------
# Issue #29 2-Hart Streaming 4-Load-Per-Line L2-Hit vs Remote SNOOP_GETS + Stop Flag
# ---------------------------------------------------------------------------
ASM_ISSUE29 = r"""
    .option norvc
    .option norelax

    .equ UART_THR,    0x10000000
    .equ PRIV_RAM,    0x80400000
    .equ LINE_BAR0,   0x80500000
    .equ LINE_BAR1,   0x80500040
    .equ LINE_STOP,   0x80500080
    .equ LINE_DIRTY,  0x805000C0
    .equ LINE_ACK,    0x80500100
    .equ STREAM_BASE, 0x80520000   /* 64 KiB = 1024 lines (exceeds 16 KiB L1D -> L2 hits!) */

    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrr s0, mhartid
    li   t0, 2
    bgeu s0, t0, _fail

    slli t1, s0, 14
    li   t2, PRIV_RAM + 0x4000
    add  sp, t2, t1
    csrw mie, zero
    csrci mstatus, 8
    la   t0, _fail
    csrw mtvec, t0

    /* Hart 0 initializes 512 lines (32 KiB: fits in 128 KiB L2, overflows 16 KiB L1D!) */
    bnez s0, _sync0
    li   t0, STREAM_BASE
    li   t1, 512
    li   t2, 1
1:
    sd   t2, 0(t0)
    sd   t2, 8(t0)
    sd   t2, 16(t0)
    sd   t2, 24(t0)
    addi t0, t0, 64
    addi t2, t2, 1
    addi t1, t1, -1
    bnez t1, 1b
    sd   zero, 0(sp)
    li   t0, LINE_STOP
    sd   zero, 0(t0)
    li   t0, LINE_ACK
    sd   zero, 0(t0)
    fence rw, rw

_sync0:
    li   a0, LINE_BAR0
    call barrier_2h

    /* 16 rounds:
     *   Hart 0 dirties LINE_DIRTY = round, then streams 4 loads/line across 32 KiB
     *   (creating continuous 4-waiter L2-hit MSHR refills!) while polling LINE_STOP == round.
     *   Hart 1 reads LINE_DIRTY (triggers SNOOP_GETS into Hart 0 while Hart 0 is draining
     *   4-waiter MSHRs!), checks exact value == round, and writes LINE_STOP = round (SNOOP_GETM!). */
    li   s1, 1
    li   s2, 16
    li   s3, LINE_DIRTY
    li   s4, LINE_STOP
    li   s5, LINE_ACK
    bnez s0, _h1_loop

_h0_round:
    sd   s1, 0(s3)              /* dirty LINE_DIRTY = round (MESI_M in Hart 0 L1D!) */
    fence rw, w
    li   t0, STREAM_BASE
    li   t1, 320                /* 20 KiB > 16 KiB L1D -> continuous L2-hit 4-waiter refills */
_h0_stream:
    ld   a0, 0(t0)
    ld   a1, 8(t0)
    ld   a2, 16(t0)
    ld   a3, 24(t0)
    ld   t2, 0(s4)              /* poll stop_flag */
    beq  t2, s1, _h0_next
    addi t0, t0, 64
    addi t1, t1, -1
    bnez t1, _h0_stream
    /* Keep streaming until Hart 1 sets LINE_STOP == round */
    li   t0, STREAM_BASE
    li   t1, 320
    j    _h0_stream

_h0_next:
    sd   s1, 0(s5)              /* ACK round complete */
    fence rw, w
    addi s1, s1, 1
    ble  s1, s2, _h0_round
    j    _done_rounds

_h1_loop:
    /* Brief wait for Hart 0 to enter streaming loop */
    li   t0, 64
2:  addi t0, t0, -1
    bnez t0, 2b
    /* Read LINE_DIRTY -> issues SNOOP_GETS to Hart 0 while Hart 0 streams 4-waiter refills! */
_h1_poll_dirty:
    ld   t1, 0(s3)
    bne  t1, s1, _h1_poll_dirty
    /* Now write LINE_STOP = round -> issues SNOOP_GETM to stop Hart 0! */
    fence r, w
    sd   s1, 0(s4)
    fence rw, w
_h1_wait_ack:
    ld   t2, 0(s5)
    bne  t2, s1, _h1_wait_ack
    addi s1, s1, 1
    ble  s1, s2, _h1_loop

_done_rounds:
    li   a0, LINE_BAR1
    call barrier_2h
    bnez s0, _park
    la   a0, msg_pass
    call uart_puts
_park:
    wfi
    j    _park

_fail:
    bnez s0, _park
    la   a0, msg_fail
    call uart_puts
    j    _park

barrier_2h:
    li   t0, 1
    amoadd.w.aqrl zero, t0, (a0)
1:  lw   t1, 0(a0)
    li   t2, 2
    blt  t1, t2, 1b
    fence rw, rw
    ret

uart_puts:
    li   t5, UART_THR
1:  lbu  t6, 0(a0)
    beqz t6, 2f
    sb   t6, 0(t5)
    addi a0, a0, 1
    j    1b
2:  ret

    .section .rodata
msg_pass: .asciz "[ISSUE29_SMP_PASS]\n[ALL_PASS]\n"
msg_fail: .asciz "[FAIL_ISSUE29]\n"
"""

# ---------------------------------------------------------------------------
# Issue #30 2-Hart AMO + Prefetch + Frequent Timer IRQ + Misaligned-Load-After-AMO
# ---------------------------------------------------------------------------
ASM_ISSUE30 = r"""
    .option norvc
    .option norelax

    .equ UART_THR,      0x10000000
    .equ CLINT_MTIME,   0x0200BFF8
    .equ CLINT_MTIMECMP,0x02004000
    .equ PRIV_RAM,      0x80400000
    .equ LINE_BAR0,     0x80500000
    .equ LINE_BAR1,     0x80500040
    .equ LINE_BAR2,     0x80500080
    .equ LINE_BAR3,     0x805000C0
    .equ LINE_CNT,      0x80500100
    .equ LINE_LOCK,     0x80500140
    .equ LINE_LCNT,     0x80500180
    .equ LINE_MCNT,     0x805001C0
    .equ PF_STREAM,     0x80540000

    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrr s0, mhartid
    li   t0, 2
    bgeu s0, t0, _fail

    slli t1, s0, 14
    li   t2, PRIV_RAM + 0x4000
    add  sp, t2, t1

    csrw mie, zero
    csrci mstatus, 8
    la   t0, _trap_vec
    csrw mtvec, t0

    /* Disarm CLINT timer initially */
    li   t0, CLINT_MTIMECMP
    slli t1, s0, 3
    add  s11, t0, t1            /* s11 = &mtimecmp[hart] */
    li   t2, -1
    sd   t2, 0(s11)

    li   s9, 0                  /* timer IRQ count */
    li   s10, 0                 /* misaligned load trap count */

    bnez s0, _sync0
    li   t0, LINE_CNT
    sd   zero, 0(t0)
    li   t0, LINE_LOCK
    sd   zero, 0(t0)
    li   t0, LINE_LCNT
    sd   zero, 0(t0)
    li   t0, LINE_MCNT
    sd   zero, 0(t0)
    fence rw, rw

_sync0:
    li   a0, LINE_BAR0
    call barrier_2h

    /* Arm frequent CLINT timer IRQs (+160 cycles) and enable MTIE + MIE */
    li   t0, CLINT_MTIME
    ld   t1, 0(t0)
    addi t1, t1, 160
    sd   t1, 0(s11)
    li   t0, (1 << 7)           /* MTIE */
    csrs mie, t0
    csrsi mstatus, 8            /* MIE */

    /* Phase 1: 64 rounds/hart of amoadd.d + strided cold prefetch loads under frequent IRQs */
    li   s1, 64
    li   s2, LINE_CNT
    li   s3, PF_STREAM
    slli t0, s0, 14             /* per-hart stream offset */
    add  s3, s3, t0
_p1_loop:
    ld   t0, 0(s3)
    ld   t1, 64(s3)
    ld   t2, 128(s3)
    li   t3, 1
    amoadd.d.aqrl zero, t3, (s2)
    addi s3, s3, 192
    addi s1, s1, -1
    bnez s1, _p1_loop

    li   a0, LINE_BAR1
    call barrier_2h

    /* Phase 2: 32 rounds/hart spinlock critical section under frequent IRQs */
    li   s1, 32
    li   s2, LINE_LOCK
    li   s3, LINE_LCNT
_p2_loop:
    li   t0, 1
_p2_acq:
    amoswap.d.aq t1, t0, (s2)
    bnez t1, _p2_acq
    ld   t2, 0(s3)
    addi t2, t2, 1
    sd   t2, 0(s3)
    amoswap.d.rl zero, zero, (s2)
    addi s1, s1, -1
    bnez s1, _p2_loop

    li   a0, LINE_BAR2
    call barrier_2h

    /* Phase 3: EXACT Issue #30 killer! amoadd.d immediately followed by misaligned load
     * (mcause=4 flush on the very cycle amo_line_lock_q==1 && store_drain_valid_i==1!)
     * interleaved with strided prefetch misses and remote peer amoadd.d! */
    li   s1, 48
    li   s2, LINE_MCNT
    li   s3, PF_STREAM + 0x8000
    slli t0, s0, 14
    add  s3, s3, t0
    addi s4, sp, 1              /* misaligned address (+1) */
_p3_loop:
    ld   t0, 0(s3)
    ld   t1, 64(s3)
    li   t3, 1
    amoadd.d.aqrl zero, t3, (s2)
    ld   t4, 0(s4)              /* precise mcause=4 flush immediately after amoadd.d! */
    addi s3, s3, 128
    addi s1, s1, -1
    bnez s1, _p3_loop

    /* Disarm timer IRQ */
    csrci mstatus, 8
    csrw mie, zero
    li   t0, -1
    sd   t0, 0(s11)

    li   a0, LINE_BAR3
    call barrier_2h

    /* Verify exact sums on Hart 0 (and s10 == 48 misaligned traps on each hart!) */
    li   t0, 48
    bne  s10, t0, _fail
    bnez s0, _park

    li   t0, LINE_CNT
    ld   t1, 0(t0)
    li   t2, 128
    bne  t1, t2, _fail

    li   t0, LINE_LCNT
    ld   t1, 0(t0)
    li   t2, 64
    bne  t1, t2, _fail

    li   t0, LINE_MCNT
    ld   t1, 0(t0)
    li   t2, 96
    bne  t1, t2, _fail

    la   a0, msg_pass
    call uart_puts

_park:
    wfi
    j    _park

    .balign 4
_trap_vec:
    csrr t5, mcause
    bltz t5, _irq_handler
    li   t6, 4                  /* Load address misaligned */
    bne  t5, t6, _fail
    addi s10, s10, 1
    csrr t5, mepc
    addi t5, t5, 4
    csrw mepc, t5
    mret

_irq_handler:
    addi s9, s9, 1
    li   t5, CLINT_MTIME
    ld   t6, 0(t5)
    addi t6, t6, 160
    sd   t6, 0(s11)
    mret

_fail:
    csrci mstatus, 8
    bnez s0, _park
    la   a0, msg_fail
    call uart_puts
    j    _park

barrier_2h:
    li   t0, 1
    amoadd.w.aqrl zero, t0, (a0)
1:  lw   t1, 0(a0)
    li   t2, 2
    blt  t1, t2, 1b
    fence rw, rw
    ret

uart_puts:
    li   t5, UART_THR
1:  lbu  t6, 0(a0)
    beqz t6, 2f
    sb   t6, 0(t5)
    addi a0, a0, 1
    j    1b
2:  ret

    .section .rodata
msg_pass: .asciz "[ISSUE30_AMO_FLUSH_PASS]\n[ALL_PASS]\n"
msg_fail: .asciz "[FAIL_ISSUE30]\n"
"""

# ---------------------------------------------------------------------------
# Issue #31 3-Case Suite: Speculative Misaligned LR/SC + Page-Fault/PMP-Denied LR
# ---------------------------------------------------------------------------
ASM_ISSUE31 = r"""
    .option norvc
    .option norelax

    .equ UART_THR,    0x10000000
    .equ PRIV_RAM,    0x80400000
    .equ PT_L2,       0x80440000
    .equ PT_L1,       0x80441000
    .equ LINE_BAR0,   0x80500000
    .equ LINE_BAR1,   0x80500040
    .equ LINE_BAR2,   0x80500080
    .equ LINE_LRSC,   0x80500100
    .equ LINE_UNPAIR, 0x80500140
    .equ PA_PMP_DENY, 0x80510000
    .equ VA_UNMAPPED, 0x90000000

    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrr s0, mhartid
    li   t0, 2
    bgeu s0, t0, _fail

    slli t1, s0, 14
    li   t2, PRIV_RAM + 0x4000
    add  sp, t2, t1
    csrw mie, zero
    csrci mstatus, 8
    la   t0, _trap_vec
    csrw mtvec, t0

    bnez s0, _sync0
    li   t0, LINE_LRSC
    sd   zero, 0(t0)
    li   t0, LINE_UNPAIR
    sd   zero, 0(t0)
    fence rw, rw

_sync0:
    li   a0, LINE_BAR0
    call barrier_2h

    /* =========================================================================
     * Case A: Mispredicted branch over misaligned lr.d during contended
     *         lr.d/sc.d loop (Hart 0: 64 incs) vs remote amoadd.d (Hart 1: 64 incs)
     * ========================================================================= */
    li   s2, LINE_LRSC
    addi s3, s2, 1              /* misaligned address */
    bnez s0, _case_a_h1

    li   s1, 64
    li   s4, 1
_case_a_h0:
    /* Alternating branch condition so BPU mispredicts over misaligned lr.d! */
    li   t6, 0x55AA55AA
    xor  t5, s1, t6
    andi t5, t5, 1
_case_a_retry:
    lr.d t0, (s2)
    /* Always-taken branch (computed via mul delay) over speculative misaligned lr.d! */
    mul  t4, s4, s4
    bnez t4, 1f
    lr.d zero, (s3)             /* SPECULATIVE MISALIGNED LR.D — must NOT corrupt res_pa_q! */
1:
    addi t0, t0, 1
    sc.d t1, t0, (s2)
    bnez t1, _case_a_retry
    addi s1, s1, -1
    bnez s1, _case_a_h0
    j    _case_a_sync

_case_a_h1:
    li   s1, 64
    li   t0, 1
_case_a_h1_loop:
    amoadd.d.aqrl zero, t0, (s2)
    addi s1, s1, -1
    bnez s1, _case_a_h1_loop

_case_a_sync:
    li   a0, LINE_BAR1
    call barrier_2h

    bnez s0, _park
    ld   t0, 0(s2)
    li   t1, 128
    bne  t0, t1, _fail
    la   a0, msg_a_pass
    call uart_puts

    /* =========================================================================
     * Case B: Mispredicted branch over misaligned sc.d (64 rounds, 0 L3266 $fatal!)
     * ========================================================================= */
    li   s1, 64
    li   s4, 1
_case_b_loop:
    lr.d t0, (s2)
    /* Delay branch resolution with 2 muls so misaligned sc.d enters AGU/SQ/comp speculatively! */
    mul  t4, s4, s4
    mul  t4, t4, s4
    bnez t4, 2f
    sc.d t1, t0, (s3)           /* SPECULATIVE MISALIGNED SC.D — must NOT fire L3266 $fatal! */
2:
    sc.d t2, t0, (s2)
    addi s1, s1, -1
    bnez s1, _case_b_loop

    la   a0, msg_b_pass
    call uart_puts

    /* =========================================================================
     * Case C: Sv39 S-mode page-faulting lr.d (mcause=13) AND PMP-denied lr.d (mcause=5)
     *         each followed by unpaired sc.d -> MUST fail (rd == 1)!
     * ========================================================================= */
    /* Configure PMP:
     *   pmp0: NAPOT 4 KiB at PA_PMP_DENY (0x8051_0000..0x8051_0FFF) -> R=0,W=0,X=0 (DENY!)
     *   pmp1: NAPOT all-memory -> RWX (ALLOW everything else!) */
    li   t0, PA_PMP_DENY
    srli t0, t0, 2
    ori  t0, t0, 0x1FF          /* 4 KiB NAPOT: (base >> 2) | ((4096/8)-1) = 0x1FF */
    csrw pmpaddr0, t0
    li   t0, -1
    srli t0, t0, 10
    csrw pmpaddr1, t0
    li   t0, (0x1F << 8) | 0x18 /* pmp0cfg=NAPOT no-RWX (0x18), pmp1cfg=NAPOT RWX (0x1F) */
    csrw pmpcfg0, t0

    /* Build identity Sv39 tables for 0x0000_0000..0x3FFF_FFFF and 0x8000_0000..0x80FF_FFFF;
     * leave VA_UNMAPPED (0x9000_0000) UNMAPPED! */
    li   t0, PT_L2
    li   t1, PT_L2 + 0x2000
3:  sd   zero, 0(t0)
    addi t0, t0, 8
    bltu t0, t1, 3b

    li   t0, PT_L2
    li   t1, 0x000000CF         /* 1 GiB identity gigapage for UART */
    sd   t1, 0(t0)
    li   t1, PT_L1
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01
    sd   t1, 16(t0)             /* VPN2=2 -> PT_L1 */

    li   t0, PT_L1
    li   t2, 0
    li   t3, 8
4:  li   t4, 0x80000000
    slli t5, t2, 21
    add  t4, t4, t5
    srli t4, t4, 12
    slli t4, t4, 10
    ori  t4, t4, 0xCF           /* 2 MiB identity megapage RWX */
    slli t5, t2, 3
    add  t5, t0, t5
    sd   t4, 0(t5)
    addi t2, t2, 1
    bltu t2, t3, 4b

    li   t0, PT_L2
    srli t0, t0, 12
    li   t1, 8
    slli t1, t1, 60
    or   t0, t0, t1
    csrw satp, t0
    sfence.vma

    /* Drop to S-mode at _case_c_smode */
    csrr t0, mstatus
    li   t1, ~(3 << 11)
    and  t0, t0, t1
    li   t1, (1 << 11)
    or   t0, t0, t1
    csrw mstatus, t0
    la   t0, _case_c_smode
    csrw mepc, t0
    li   s8, 0                  /* trap_count */
    li   s9, 0                  /* last_mcause */
    mret

_case_c_smode:
    /* First clear any existing reservation via a dummy sc.d */
    li   s5, LINE_UNPAIR
    sc.d zero, zero, (s5)

    /* Subtest C1: Trapping Sv39 page-faulting lr.d on VA_UNMAPPED -> mcause=13 ->
     * immediately followed by unpaired sc.d on valid LINE_UNPAIR (MUST fail rd==1!) */
    li   s6, VA_UNMAPPED
    lr.d t0, (s6)               /* traps mcause=13; M-mode trap handler skips mepc+=4 */
    li   t1, 0xBEEF
    sc.d t2, t1, (s5)           /* MUST FAIL (t2 == 1) and NOT overwrite LINE_UNPAIR! */
    beqz t2, _fail
    ld   t3, 0(s5)
    bnez t3, _fail

    /* Subtest C2: Trapping PMP-denied lr.d on PA_PMP_DENY -> mcause=5 ->
     * immediately followed by unpaired sc.d on valid LINE_UNPAIR (MUST fail rd==1!) */
    li   s6, PA_PMP_DENY
    lr.d t0, (s6)               /* traps mcause=5; M-mode trap handler skips mepc+=4 */
    li   t1, 0xCAFE
    sc.d t2, t1, (s5)           /* MUST FAIL (t2 == 1) and NOT overwrite LINE_UNPAIR! */
    beqz t2, _fail
    ld   t3, 0(s5)
    bnez t3, _fail

    /* Subtest C3: Speculative (under mispredicted branch) Sv39 page-faulting & PMP-denied lr.d
     * followed by unpaired sc.d -> MUST fail (rd == 1)! */
    li   s4, 1
    mul  t4, s4, s4
    bnez t4, 5f
    lr.d t0, (s6)               /* speculative PMP-denied lr.d */
5:
    li   t1, 0xDEAD
    sc.d t2, t1, (s5)           /* MUST FAIL (t2 == 1)! */
    beqz t2, _fail

    la   a0, msg_c_pass
    call uart_puts
    la   a0, msg_all_pass
    call uart_puts
    j    _park

    .balign 4
_trap_vec:
    csrr t5, mcause
    li   t6, 13                 /* Load page fault */
    beq  t5, t6, _skip_fault
    li   t6, 5                  /* Load access fault (PMP deny) */
    beq  t5, t6, _skip_fault
    j    _fail
_skip_fault:
    addi s8, s8, 1
    mv   s9, t5
    csrr t5, mepc
    addi t5, t5, 4
    csrw mepc, t5
    mret

_fail:
    bnez s0, _park
    la   a0, msg_fail
    call uart_puts
_park:
    wfi
    j    _park

barrier_2h:
    li   t0, 1
    amoadd.w.aqrl zero, t0, (a0)
1:  lw   t1, 0(a0)
    li   t2, 2
    blt  t1, t2, 1b
    fence rw, rw
    ret

uart_puts:
    li   t5, UART_THR
1:  lbu  t6, 0(a0)
    beqz t6, 2f
    sb   t6, 0(t5)
    addi a0, a0, 1
    j    1b
2:  ret

    .section .rodata
msg_a_pass:   .asciz "[I31_A_MISPRED_MISALIGN_LR_PASS]\n"
msg_b_pass:   .asciz "[I31_B_MISPRED_MISALIGN_SC_PASS]\n"
msg_c_pass:   .asciz "[I31_C_FAULT_LR_NO_RES_PASS]\n"
msg_all_pass: .asciz "[ALL_PASS]\n"
msg_fail:     .asciz "[FAIL_ISSUE31]\n"
"""


def compile_asm(name: str, src_text: str) -> Path:
    src = BUILD_DIR / f"{name}.S"
    elf = BUILD_DIR / f"{name}.elf"
    src.write_text(src_text, encoding="utf-8")
    rc, out = run_cmd([
        "riscv64-unknown-elf-gcc", "-O2", "-march=rv64imac_zicsr_zifencei",
        "-mabi=lp64", "-mcmodel=medany", "-mno-relax", "-nostdlib", "-nostartfiles",
        "-Wl,--no-relax", "-Wl,--build-id=none", "-T", str(LINK_LD),
        str(src), "-o", str(elf),
    ])
    if rc != 0:
        raise RuntimeError(f"GCC failed for {name}:\n{out}")
    return elf


def run_l1d_unit_smp1(rtl_sha: str, jobs: int) -> dict:
    udir = BUILD_DIR / f"l1d_unit_smp1_{rtl_sha[:12]}"
    udir.mkdir(parents=True, exist_ok=True)
    exe = udir / "obj_dir" / "Vfursoy_s1_l1d"
    if not exe.exists():
        cmd = [
            "verilator", "--cc", "--exe", "--build",
            "-j", str(jobs), "-O2", "--assert", "-Wno-fatal",
            "-GSMP_COHERENCE_EN=1'b1",
            "-CFLAGS", "-DTEST_SMP_EN=1",
            "-I" + str(ROOT / "rtl/core"),
            "--top-module", "fursoy_s1_l1d",
            "--Mdir", str(udir / "obj_dir"),
            str(ROOT / "rtl/core/fursoy_s1_l1d.sv"),
            str(ROOT / "verification/s3a_m2b_l1d_tb.cpp"),
        ]
        rc, out = run_cmd(cmd)
        if rc != 0:
            raise RuntimeError(f"s3a_m2b_l1d_tb build failed:\n{out[-2000:]}")
    rc, out = run_cmd([str(exe)])
    print(out, flush=True)
    t8 = next((l.strip() for l in out.splitlines() if "Test 8" in l), "")
    return {"pass": rc == 0 and "Test 8" in t8, "rc": rc, "test8_line": t8}


def main() -> int:
    ap = argparse.ArgumentParser(description="Run Post-S4-M3 Directed Tests for Issues #29, #30, #31")
    ap.add_argument("--out", type=Path, default=BUILD_DIR / "issues_29_30_31_report.json")
    args = ap.parse_args()

    t0 = time.monotonic()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    rtl_sha = compute_rtl_sha256()
    jobs = get_build_jobs()
    threads = get_verilator_threads()

    # 1. Standalone s3a_m2b_l1d_tb (SMP=1) with Issue #29 Test 8
    print("=== [1/4] Standalone s3a_m2b_l1d_tb (SMP=1, Issue #29 SNOOP_GETS <= 10 cyc) ===", flush=True)
    l1d_unit = run_l1d_unit_smp1(rtl_sha, jobs)

    # Build/link shared N=2 latency-sweep + per-hart-watchdog TB
    tb_cpp = BUILD_DIR / "tb_smp_lat.cpp"
    tb_cpp.write_text(TB_SMP_LAT_CPP, encoding="utf-8")
    soc_mdir, soc_lib, global_objs, _, _ = ensure_soc_lib(
        2, jobs=jobs, threads=threads, log_path=BUILD_DIR / "s2_build.log"
    )
    sim_bin, _ = link_verilator_tb(
        2, tb_cpp, soc_mdir, soc_lib, global_objs,
        BUILD_DIR / f"Vs4_m3_issues_29_30_31_n2_{rtl_sha[:12]}", threads,
        extra_include_dirs=[ROOT / "verification"],
    )

    # 2. Issue #29 2-hart streaming 4-waiter L2-hit + per-hart watchdogs
    print("=== [2/4] Issue #29 2-Hart Streaming L2-Hit vs Remote SNOOP_GETS + Per-Hart Watchdogs ===", flush=True)
    elf29 = compile_asm("issue29", ASM_ISSUE29)
    rc29, out29 = run_cmd([str(sim_bin), str(elf29), "600000", "4", "25000"])
    print(out29, flush=True)
    sum29 = next((l for l in out29.splitlines() if l.startswith("[SMP_SUMMARY]")), "")

    # 3. Issue #30 2-hart AMO + prefetch + timer IRQ + misaligned-load-after-AMO across latencies 2..11
    print("=== [3/4] Issue #30 2-Hart AMO + Flush Sweep (DRAM latencies 2..11, parallel) ===", flush=True)
    elf30 = compile_asm("issue30", ASM_ISSUE30)
    res30 = {}
    ok30 = True
    def _run30(lat: int):
        return lat, run_cmd([str(sim_bin), str(elf30), "600000", str(lat), "0"])
    with ThreadPoolExecutor(max_workers=5) as ex:
        for lat, (rc_l, out_l) in ex.map(_run30, range(2, 12)):
            sline = next((l for l in out_l.splitlines() if l.startswith("[SMP_SUMMARY]")), "")
            print(f"  [I30 L={lat}] {sline}", flush=True)
            res30[f"L{lat}"] = {"pass": rc_l == 0, "summary": sline}
            if rc_l != 0:
                print(out_l, flush=True)
                ok30 = False

    # 4. Issue #31 3-case suite (latencies 2..11)
    print("=== [4/4] Issue #31 3-Case Speculative LR/SC & Faulting LR Sweep (DRAM latencies 2..11, parallel) ===", flush=True)
    elf31 = compile_asm("issue31", ASM_ISSUE31)
    res31 = {}
    ok31 = True
    def _run31(lat: int):
        return lat, run_cmd([str(sim_bin), str(elf31), "400000", str(lat), "0"])
    with ThreadPoolExecutor(max_workers=5) as ex:
        for lat, (rc_l, out_l) in ex.map(_run31, range(2, 12)):
            sline = next((l for l in out_l.splitlines() if l.startswith("[SMP_SUMMARY]")), "")
            tags_ok = all(t in out_l for t in (
                "[I31_A_MISPRED_MISALIGN_LR_PASS]",
                "[I31_B_MISPRED_MISALIGN_SC_PASS]",
                "[I31_C_FAULT_LR_NO_RES_PASS]",
            ))
            passed_l = (rc_l == 0) and tags_ok
            print(f"  [I31 L={lat}] tags_ok={tags_ok} {sline}", flush=True)
            res31[f"L{lat}"] = {"pass": passed_l, "tags_ok": tags_ok, "summary": sline}
            if not passed_l:
                print(out_l, flush=True)
                ok31 = False

    all_ok = l1d_unit["pass"] and (rc29 == 0) and ok30 and ok31
    report = {
        "schema_version": "fursoy.s4_m3.issues_29_30_31.v1",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": rtl_sha,
        "status": "PASS" if all_ok else "FAIL",
        "issue29_l1d_unit_smp1": l1d_unit,
        "issue29_smp_2hart": {"pass": rc29 == 0, "summary": sum29},
        "issue30_amo_flush_lat_2_11": {"pass": ok30, "latencies": res30},
        "issue31_spec_lrsc_lat_2_11": {"pass": ok31, "latencies": res31},
        "elapsed_seconds": round(time.monotonic() - t0, 2),
    }
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps({"status": report["status"], "elapsed_seconds": report["elapsed_seconds"]}, indent=2), flush=True)
    return 0 if all_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
