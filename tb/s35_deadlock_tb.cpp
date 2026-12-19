// =============================================================================
// Fursoy Slice-3.5 Directed Verilator Deadlock Reproducer Testbench
// =============================================================================
// Instantiates frozen fursoy_s2_soc (NUM_HARTS=1, SMP_COHERENCE_EN=1) with
// FPGA SRAM macros (fpga/rtl/fursoy_s3_sram_macros_fpga.sv) and read-only
// white-box probes (tb/s35_deadlock_probes.vlt) — ZERO edits to rtl/**.
//
// Detects & reports:
//   - Rank 1: LSU/TRT 1-cycle registered dtlb_miss_alloc_o overrun silent drop
//   - Rank 2: L1D amo_line_lock_q way-unreserved eviction & store_m2_wbb_fire leak
//   - Run-4 signature static retirement freeze (d_minstret==0 for >=10k cycles,
//     wfi_sleep==0, dram_idle==1, blk_idle==1)
// =============================================================================

#include <array>
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vfursoy_s2_soc.h"
#include "Vfursoy_s2_soc___024root.h"
#include "verilated.h"

static constexpr uint64_t RAM_BASE     = 0x80000000ULL;
static constexpr uint64_t RAM_SIZE     = 256 * 1024 * 1024ULL;
static constexpr uint64_t DISK_SECTORS = 64;

struct DRAMRdInFlight {
  uint64_t line_addr;
  uint8_t  hart;
  uint8_t  mid;
  uint8_t  tag;
  uint64_t ready_cycle;
};

struct DRAMWrInFlight {
  uint8_t  hart;
  uint64_t ready_cycle;
};

struct BlkRspInFlight {
  uint64_t ready_cycle;
  bool     error;
  std::array<uint32_t, 16> data;
};

static uint64_t get64(const std::vector<uint8_t> &b, size_t o) {
  uint64_t v = 0;
  for (int i = 0; i < 8; i++) v |= uint64_t(b[o + i]) << (8 * i);
  return v;
}
static uint32_t get32(const std::vector<uint8_t> &b, size_t o) { return uint32_t(get64(b, o) & 0xffffffffULL); }
static uint16_t get16(const std::vector<uint8_t> &b, size_t o) { return uint16_t(b[o] | (uint16_t(b[o + 1]) << 8)); }

static void load_elf(const char *path, std::vector<uint8_t> &ram) {
  std::ifstream f(path, std::ios::binary);
  if (!f) throw std::runtime_error(std::string("Cannot open ELF: ") + path);
  std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), {});
  if (b.size() < 64 || get32(b, 0) != 0x464c457f || b[4] != 2 || b[5] != 1 || get16(b, 18) != 243) {
    throw std::runtime_error(std::string("Invalid RISC-V ELF64: ") + path);
  }
  uint64_t phoff = get64(b, 32);
  uint16_t entsz = get16(b, 54), count = get16(b, 56);
  for (unsigned i = 0; i < count; i++) {
    size_t o = phoff + i * entsz;
    if (get32(b, o) != 1) continue;
    uint64_t fileoff = get64(b, o + 8);
    uint64_t paddr   = get64(b, o + 24);
    uint64_t filesz  = get64(b, o + 32);
    uint64_t memsz   = get64(b, o + 40);
    if (paddr < RAM_BASE || memsz > RAM_SIZE || paddr - RAM_BASE > RAM_SIZE - memsz || fileoff + filesz > b.size()) {
      throw std::runtime_error("ELF segment outside RAM bounds");
    }
    std::memcpy(&ram[paddr - RAM_BASE], &b[fileoff], filesz);
  }
}

static uint32_t trt_valid_mask_of(const Vfursoy_s2_soc___024root *r) {
  uint32_t mask = 0;
  for (int i = 0; i < 32; i++) {
    uint64_t ent = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_trt__DOT__entries_q[i];
    if ((ent >> 46) & 1ULL) mask |= (1u << i);
  }
  return mask;
}

static int popcount32(uint32_t x) {
  int c = 0;
  while (x) { x &= (x - 1); c++; }
  return c;
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  if (argc < 3) {
    std::cerr << "Usage: " << argv[0]
              << " <case_name> <elf> [--max-cycles N] [--stall-limit N] [--dram-rd-lat N] [--trace-amo]\n";
    return 2;
  }
  std::string case_name = argv[1];
  const char *elf_path  = argv[2];
  uint64_t max_cycles   = 200000ULL;
  uint64_t stall_limit  = 10000ULL;
  uint64_t dram_rd_lat  = 10ULL;
  bool     trace_amo    = false;

  for (int i = 3; i < argc; i++) {
    std::string a = argv[i];
    if (a == "--max-cycles" && i + 1 < argc) {
      max_cycles = std::stoull(argv[++i], nullptr, 0);
    } else if (a == "--stall-limit" && i + 1 < argc) {
      stall_limit = std::stoull(argv[++i], nullptr, 0);
    } else if (a == "--dram-rd-lat" && i + 1 < argc) {
      dram_rd_lat = std::stoull(argv[++i], nullptr, 0);
    } else if (a == "--trace-amo") {
      trace_amo = true;
    }
  }

  std::vector<uint8_t> ram(RAM_SIZE, 0);
  load_elf(elf_path, ram);
  std::vector<uint8_t> disk(DISK_SECTORS * 512, 0x5A);

  Vfursoy_s2_soc dut;
  Vfursoy_s2_soc___024root *r = dut.rootp;

  dut.clk_i = 0;
  dut.rst_i = 1;
  dut.frontend_en_i = 1;
  dut.irq_sources_i = 0;
  dut.irq_external_i = 0;
  dut.uart_rx_valid_i = 0;
  dut.uart_rx_data_i = 0;
  dut.dram_req_ready_i = 1;
  dut.dram_rd_rsp_valid_i = 0;
  dut.dram_rd_rsp_hart_i = 0;
  dut.dram_rd_rsp_mid_i = 0;
  dut.dram_rd_rsp_tag_i = 0;
  std::memset((void *)&dut.dram_rd_rsp_data_i, 0, sizeof(dut.dram_rd_rsp_data_i));
  dut.dram_rd_rsp_error_i = 0;
  dut.dram_wr_rsp_valid_i = 0;
  dut.dram_wr_rsp_hart_i = 0;
  dut.blk_capacity_sectors_i = DISK_SECTORS;
  dut.blk_req_ready_i = 1;
  dut.blk_rsp_valid_i = 0;
  std::memset((void *)&dut.blk_rsp_rdata_i, 0, sizeof(dut.blk_rsp_rdata_i));
  dut.blk_rsp_error_i = 0;
  dut.eval();

  for (int i = 0; i < 10; i++) {
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
  }
  dut.rst_i = 0;

  std::deque<DRAMRdInFlight> rd_q;
  std::deque<DRAMWrInFlight> wr_q;
  std::deque<BlkRspInFlight> blk_q;

  uint64_t cycles = 0;
  uint64_t last_minstret = 0;
  uint64_t stall_cycles = 0;
  uint64_t snoop_stall_cycles = 0;
  uint64_t trt_drop_events = 0;
  uint64_t first_trt_drop_cyc = 0;
  uint64_t amo_evict_events = 0;
  uint64_t first_amo_evict_cyc = 0;
  uint64_t amo_wbb_leak_events = 0;
  uint64_t first_amo_leak_cyc = 0;
  uint64_t amo_snoop_block_events = 0;
  uint64_t first_amo_snoop_block_cyc = 0;
  uint64_t max_trt_occ = 0;
  uint8_t  prev_amo_lock = 0;
  uint8_t  prev_amo_state = 0;
  uint8_t  prev_pf_q = 0;
  uint32_t trace_amo_lines = 0;

  bool seen_pass = false;
  bool seen_fail = false;
  bool deadlock_detected = false;
  std::string line_buf;

  while (cycles < max_cycles) {
    // 1. Drive DRAM responses
    dut.dram_rd_rsp_valid_i = 0;
    dut.dram_rd_rsp_error_i = 0;
    if (!rd_q.empty() && rd_q.front().ready_cycle <= cycles) {
      const auto &req = rd_q.front();
      uint64_t ba = req.line_addr << 6;
      dut.dram_rd_rsp_valid_i = 1;
      dut.dram_rd_rsp_hart_i = req.hart;
      dut.dram_rd_rsp_mid_i = req.mid;
      dut.dram_rd_rsp_tag_i = req.tag;
      if (ba >= RAM_BASE && (ba + 64ULL) <= (RAM_BASE + RAM_SIZE)) {
        std::memcpy((void *)&dut.dram_rd_rsp_data_i, &ram[ba - RAM_BASE], 64);
        dut.dram_rd_rsp_error_i = 0;
      } else {
        std::memset((void *)&dut.dram_rd_rsp_data_i, 0, 64);
        dut.dram_rd_rsp_error_i = 1;
      }
      rd_q.pop_front();
    }

    dut.dram_wr_rsp_valid_i = 0;
    if (!wr_q.empty() && wr_q.front().ready_cycle <= cycles) {
      dut.dram_wr_rsp_valid_i = 1;
      dut.dram_wr_rsp_hart_i = wr_q.front().hart;
      wr_q.pop_front();
    }

    // 2. Drive VirtIO-blk responses
    dut.blk_rsp_valid_i = 0;
    dut.blk_rsp_error_i = 0;
    if (!blk_q.empty() && blk_q.front().ready_cycle <= cycles) {
      dut.blk_rsp_valid_i = 1;
      dut.blk_rsp_error_i = blk_q.front().error ? 1 : 0;
      std::memcpy((void *)&dut.blk_rsp_rdata_i, blk_q.front().data.data(), 64);
      blk_q.pop_front();
    }

    dut.clk_i = 0;
    dut.eval();

    // Pre-posedge white-box event sampling (combinational inputs & handshake signals)
    uint32_t trt_vmask = trt_valid_mask_of(r);
    uint64_t trt_occ = uint64_t(popcount32(trt_vmask));
    if (trt_occ > max_trt_occ) max_trt_occ = trt_occ;

    const auto trt_alloc_req  = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_trt__DOT__alloc_req_i;
    const auto trt_free_found = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_trt__DOT__free_found;
    const auto trt_flush      = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_trt__DOT__flush_valid_i;
    const auto trt_squashed   = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_trt__DOT__alloc_squashed;

    if (trt_alloc_req && !trt_free_found && !trt_flush && !trt_squashed) {
      trt_drop_events++;
      if (trt_drop_events == 1) {
        first_trt_drop_cyc = cycles;
        std::printf(
            "[EVENT][%s] TRT_SILENT_DROP cyc=%" PRIu64
            " trt_valid_mask=0x%08x(occ=%d) ptw_inflight=0x%08x ptw_pending=0x%08x"
            " alloc_is_store=%u q_idx=%u vpn=0x%07x dtlb_miss_alloc=%u p2_busy=%u p3_busy=%u p3_retry=%u\n",
            case_name.c_str(), cycles, trt_vmask, popcount32(trt_vmask),
            r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_trt__DOT__ptw_inflight_q,
            r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_trt__DOT__ptw_pending_q,
            unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_trt__DOT__alloc_is_store_i),
            unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_trt__DOT__alloc_q_idx_i),
            unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_trt__DOT__alloc_vpn_i),
            unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__dtlb_miss_alloc_o),
            unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__port2_busy_o),
            unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__port3_busy_o),
            unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__p3_dtlb_retry_q));
      }
    }

    const auto amo_lock     = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__amo_line_lock_q;
    const auto amo_addr     = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__amo_lock_addr_q;
    const auto wbb_alloc    = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__wbb_alloc_fire;
    const auto wbb_addr     = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__wbb_alloc_line_addr;
    const auto st_wbb_fire  = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__store_m2_wbb_fire;
    const auto st_m2_line   = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__store_m2_line;
    const auto snoop_val    = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__snoop_req_valid_i;
    const auto snoop_rdy    = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__snoop_req_ready_o;

    const auto cur_amo_state = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__amo_state_q;
    const auto cur_pf_q      = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__pf_q_valid_q;
    const auto cur_pf_m1     = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__pf_m1_launch;
    const auto cur_pf_m2     = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__pf_m2_valid_q;
    if (trace_amo && trace_amo_lines < 200 &&
        (amo_lock != prev_amo_lock || cur_amo_state != prev_amo_state || cur_pf_q != prev_pf_q || cur_pf_m1 || cur_pf_m2)) {
      trace_amo_lines++;
      std::printf("[TRACE_AMO][%s] cyc=%" PRIu64 " lock=%u amo_st=%u pf_q=0x%x pf_m1=%u pf_m2=%u(0x%014" PRIx64 ") mshr=%u qsc=%u amo_pa=0x%014" PRIx64 "\n",
                  case_name.c_str(), cycles, unsigned(amo_lock), unsigned(cur_amo_state),
                  unsigned(cur_pf_q), unsigned(cur_pf_m1), unsigned(cur_pf_m2),
                  uint64_t(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__pf_m2_line_q) << 6,
                  unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__mshr_occ_o),
                  unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__l1d_quiescent_o),
                  uint64_t(amo_addr) << 6);
    }
    prev_amo_lock  = amo_lock;
    prev_amo_state = cur_amo_state;
    prev_pf_q      = cur_pf_q;

    if (amo_lock && wbb_alloc && (wbb_addr == amo_addr)) {
      amo_evict_events++;
      if (amo_evict_events == 1) {
        first_amo_evict_cyc = cycles;
        std::printf("[EVENT][%s] AMO_LOCKED_LINE_EVICTED_TO_WBB cyc=%" PRIu64
                    " amo_lock_pa=0x%014" PRIx64 " pf_m2=%u pf_m2_pa=0x%014" PRIx64
                    " amo_state=%u mshr_occ=%u\n",
                    case_name.c_str(), cycles, uint64_t(amo_addr) << 6,
                    unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__pf_m2_valid_q),
                    uint64_t(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__pf_m2_line_q) << 6,
                    unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__amo_state_q),
                    unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__mshr_occ_o));
      }
    }

    if (amo_lock && st_wbb_fire && (st_m2_line == amo_addr)) {
      amo_wbb_leak_events++;
      if (amo_wbb_leak_events == 1) {
        first_amo_leak_cyc = cycles;
        std::printf("[EVENT][%s] AMO_LOCK_LEAK_ON_STORE_M2_WBB_FIRE cyc=%" PRIu64
                    " store_pa=0x%014" PRIx64 " store_m2_wr_fire=%u amo_line_lock_q=%u\n",
                    case_name.c_str(), cycles, uint64_t(st_m2_line) << 6,
                    unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__store_m2_wr_fire),
                    unsigned(amo_lock));
      }
    }

    if (amo_lock && snoop_val && !snoop_rdy) {
      amo_snoop_block_events++;
      snoop_stall_cycles++;
      if (amo_snoop_block_events == 1) {
        first_amo_snoop_block_cyc = cycles;
        std::printf("[EVENT][%s] SNOOP_BLOCKED_BY_AMO_LINE_LOCK cyc=%" PRIu64
                    " amo_lock_pa=0x%014" PRIx64 " snoop_req_valid=%u snoop_req_ready=%u\n",
                    case_name.c_str(), cycles, uint64_t(amo_addr) << 6,
                    unsigned(snoop_val), unsigned(snoop_rdy));
      }
    } else {
      snoop_stall_cycles = 0;
    }

    // Sample DRAM request before posedge
    if (dut.dram_req_valid_o && dut.dram_req_ready_i) {
      uint64_t la = dut.dram_req_addr_o;
      uint64_t ba = la << 6;
      if (dut.dram_req_write_o) {
        if (ba >= RAM_BASE && (ba + 64ULL) <= (RAM_BASE + RAM_SIZE)) {
          std::memcpy(&ram[ba - RAM_BASE], (const void *)&dut.dram_req_wdata_o, 64);
        }
        wr_q.push_back({uint8_t(dut.dram_req_hart_o), cycles + 2});
      } else {
        rd_q.push_back({la, uint8_t(dut.dram_req_hart_o), uint8_t(dut.dram_req_mid_o),
                        uint8_t(dut.dram_req_tag_o), cycles + dram_rd_lat});
      }
    }

    // Sample VirtIO-blk backing-store request before posedge
    if (dut.blk_req_valid_o && dut.blk_req_ready_i) {
      BlkRspInFlight br{};
      br.ready_cycle = cycles + 2;
      br.error = false;
      br.data.fill(0);
      if (!dut.blk_req_flush_o) {
        uint64_t sec = dut.blk_req_sector_o;
        uint32_t beat = dut.blk_req_beat_o;
        if (sec >= DISK_SECTORS || beat >= 8) {
          br.error = true;
        } else {
          uint64_t off = sec * 512 + beat * 64;
          if (dut.blk_req_write_o) {
            std::memcpy(&disk[off], (const void *)&dut.blk_req_wdata_o, 64);
          } else {
            std::memcpy(br.data.data(), &disk[off], 64);
          }
        }
      }
      blk_q.push_back(br);
    }

    dut.clk_i = 1;
    dut.eval();
    cycles++;

    // UART capture
    if (dut.uart_tx_valid_o) {
      char ch = static_cast<char>(dut.uart_tx_data_o);
      if (ch == '\n') {
        std::printf("[UART][%s] %s\n", case_name.c_str(), line_buf.c_str());
        if (line_buf.find("REPRO_PASS") != std::string::npos) seen_pass = true;
        if (line_buf.find("REPRO_FAIL") != std::string::npos) seen_fail = true;
        line_buf.clear();
      } else if (ch != '\r') {
        line_buf.push_back(ch);
      }
    }

    if (seen_pass || seen_fail) break;

    uint64_t cur_minstret = dut.minstret_o[0];
    if (cur_minstret == last_minstret) {
      stall_cycles++;
    } else {
      last_minstret = cur_minstret;
      stall_cycles = 0;
    }

    if (stall_cycles >= stall_limit || snoop_stall_cycles >= stall_limit) {
      deadlock_detected = true;
      break;
    }
  }

  // Final Run-4 forensics snapshot
  bool dram_idle = rd_q.empty() && wr_q.empty() && (dut.dram_req_valid_o == 0);
  bool blk_idle  = blk_q.empty() && (dut.blk_req_valid_o == 0);
  uint32_t final_trt_vmask = trt_valid_mask_of(r);
  uint64_t mstatus = dut.csr_mstatus_o[0];
  unsigned sie_bit = unsigned((mstatus >> 1) & 1ULL);
  unsigned mie_bit = unsigned((mstatus >> 3) & 1ULL);

  if (deadlock_detected) {
    std::printf(
        "[FREEZE_SNAPSHOT][%s] cyc=%" PRIu64 " mcycle=%" PRIu64 " minstret=%" PRIu64
        " d_minstret=0_for=%" PRIu64 " snoop_blocked_for=%" PRIu64 " wfi=%u priv=%u sie=%u mie=%u dram_idle=%u blk_idle=%u\n"
        "  ROB: count=%u head=%u recovering=%u reconstructing=%u\n"
        "  PTW/TRT: ptw_state=%u trt_valid=0x%08x ptw_inflight=0x%08x ptw_pending=0x%08x max_trt_occ=%" PRIu64 "\n"
        "  LQ: valid=0x%04x pa_valid=0x%04x wait_trans=0x%04x completed=0x%04x\n"
        "  SQ: valid=0x%04x pa_valid=0x%04x wait_trans=0x%04x completed=0x%04x committed=0x%04x fence=0x%04x amo=0x%04x drain_hd=%u\n"
        "  L1D/AMO: amo_lock=%u amo_addr=0x%014" PRIx64 " amo_state=%u sc_state=%u mmio_state=%u"
        " quiescent=%u snoop_val=%u snoop_rdy=%u mshr_occ=%u\n",
        case_name.c_str(), cycles, uint64_t(dut.mcycle_o[0]), uint64_t(dut.minstret_o[0]),
        stall_cycles, snoop_stall_cycles, unsigned(dut.wfi_sleep_o & 1u), unsigned(dut.csr_priv_mode_o[0]),
        sie_bit, mie_bit, unsigned(dram_idle), unsigned(blk_idle),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_substrate__DOT__u_rob__DOT__count_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_substrate__DOT__u_rob__DOT__head_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_substrate__DOT__u_rob__DOT__recovering_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__int_reconstructing),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_frontend__DOT__u_ptw__DOT__ptw_state_q),
        final_trt_vmask,
        r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_trt__DOT__ptw_inflight_q,
        r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_trt__DOT__ptw_pending_q,
        max_trt_occ,
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__lq_valid_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__lq_pa_valid_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__lq_wait_trans_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__lq_completed_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__u_sq_ctrl__DOT__sq_valid_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__u_sq_ctrl__DOT__sq_pa_valid_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__u_sq_ctrl__DOT__sq_wait_trans_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__u_sq_ctrl__DOT__sq_completed_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__u_sq_ctrl__DOT__sq_committed_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__u_sq_ctrl__DOT__sq_is_fence_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__u_sq_ctrl__DOT__sq_is_amo_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__u_sq_ctrl__DOT__sq_drain_head_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__amo_line_lock_q),
        uint64_t(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__amo_lock_addr_q) << 6,
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__amo_state_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__sc_state_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_lsu_queues__DOT__mmio_state_q),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__l1d_quiescent_o),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__snoop_req_valid_i),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__snoop_req_ready_o),
        unsigned(r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__mshr_occ_o));
  }

  const char *status = "FAIL";
  int exit_code = 1;
  bool any_viol = (trt_drop_events > 0) || (amo_evict_events > 0) || (amo_wbb_leak_events > 0);
  if (deadlock_detected) {
    status = "DEADLOCK_REPRODUCED";
    exit_code = 1;
  } else if (seen_pass && !seen_fail && !any_viol) {
    status = "PASS";
    exit_code = 0;
  } else if (seen_pass && any_viol) {
    status = "VIOLATION_DETECTED";
    exit_code = 1;
  }

  std::printf(
      "[S35_REPRO_SUMMARY] case=%s status=%s cycles=%" PRIu64 " mcycle=%" PRIu64 " minstret=%" PRIu64
      " wfi=%u dram_idle=%u blk_idle=%u max_trt_occ=%" PRIu64
      " trt_drops=%" PRIu64 "(first=%" PRIu64 ")"
      " amo_evicts=%" PRIu64 "(first=%" PRIu64 ")"
      " amo_wbb_leaks=%" PRIu64 "(first=%" PRIu64 ")"
      " amo_snoop_blocks=%" PRIu64 "(first=%" PRIu64 ")\n",
      case_name.c_str(), status, cycles, uint64_t(dut.mcycle_o[0]), uint64_t(dut.minstret_o[0]),
      unsigned(dut.wfi_sleep_o & 1u), unsigned(dram_idle), unsigned(blk_idle),
      max_trt_occ,
      trt_drop_events, first_trt_drop_cyc,
      amo_evict_events, first_amo_evict_cyc,
      amo_wbb_leak_events, first_amo_leak_cyc,
      amo_snoop_block_events, first_amo_snoop_block_cyc);

  return exit_code;
}
