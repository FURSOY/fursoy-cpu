// =============================================================================
// Fursoy Slice-4 Milestone S4-M0 Bounded N=1 Linux 6.6.50 RV64GC HPM Profiler
// =============================================================================
// Boots unmodified upstream OpenSBI v1.5.1 (fw_jump_n1_fpga.bin) + mainline
// Linux 6.6.50 RV64GC (Image) on fursoy_s2_soc (NUM_HARTS=1) for a bounded
// cycle budget (default 6,000,000 cycles) and captures cycle-exact Hart-0 HPM:
//   - 8-bucket CPI conservation (cpi_conservation_errors == 0)
//   - L1I misses, L1I IMSHR-active cycles (for >10% L1I CPI gate), ITLB misses
//   - L1D misses, DTLB misses, SLF blocks, BPU mispredicts (BTB/TAGE/RAS/JALR)
//   - RVC frontend F3 holds, cross-line split_hold solo-issue, phantom/early-JAL
//   - Exact Zicclsm misaligned load/store trap counts (cause=4/6) AND exact
//     cycles spent in M-mode OpenSBI misaligned-trap handler (from trap entry
//     until priv_mode exits M-mode), split across total run vs S-mode Linux phase.
// =============================================================================

#include <array>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <deque>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vfursoy_s2_soc.h"
#include "Vfursoy_s2_soc___024root.h"
#include "verilated.h"

static constexpr uint64_t RAM_BASE    = 0x80000000ULL;
static constexpr uint64_t RAM_SIZE    = 256 * 1024 * 1024ULL;
static constexpr uint64_t KERNEL_BASE = 0x80200000ULL;

static size_t load_raw_bin(const char *path, std::vector<uint8_t> &ram, uint64_t load_addr) {
  std::ifstream f(path, std::ios::binary);
  if (!f) throw std::runtime_error(std::string("Cannot open binary: ") + path);
  std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), {});
  if (b.empty() || load_addr < RAM_BASE || load_addr - RAM_BASE + b.size() > RAM_SIZE) {
    throw std::runtime_error(std::string("Invalid binary load bounds: ") + path);
  }
  std::memcpy(&ram[load_addr - RAM_BASE], b.data(), b.size());
  return b.size();
}

static std::string json_escape(const std::string &s) {
  std::string out;
  out.reserve(s.size() + 8);
  for (char c : s) {
    if (c == '\\') out += "\\\\";
    else if (c == '"') out += "\\\"";
    else if (c == '\r') continue;
    else if (static_cast<unsigned char>(c) < 0x20) continue;
    else out.push_back(c);
  }
  return out;
}

struct DRAMRdInFlight {
  uint64_t line_addr;
  uint8_t hart;
  uint8_t mid;
  uint8_t tag;
  uint64_t ready_cycle;
};

struct DRAMWrInFlight {
  uint8_t hart;
  uint64_t ready_cycle;
};

struct PhaseStats {
  uint64_t cycles = 0;
  uint64_t minstret = 0;
  std::array<uint64_t, 8> cpi{};
  uint64_t priv_m_cycles = 0;
  uint64_t priv_s_cycles = 0;
  uint64_t priv_u_cycles = 0;

  uint64_t l1i_hits = 0;
  uint64_t l1i_misses = 0;
  uint64_t l1i_imshr_active_cycles = 0;
  uint64_t itlb_misses = 0;

  uint64_t l1d_hits = 0;
  uint64_t l1d_misses = 0;
  uint64_t dtlb_misses = 0;
  uint64_t slf_exact = 0;
  uint64_t slf_partial = 0;
  uint64_t retire_replay = 0;

  uint64_t bpu_early_jal = 0;
  uint64_t mispred_btb = 0;
  uint64_t mispred_tage = 0;
  uint64_t mispred_ras = 0;
  uint64_t mispred_jalr = 0;

  uint64_t rvc_f3_hold = 0;
  uint64_t rvc_split_solo = 0;
  uint64_t rvc_f3_phantom = 0;
  uint64_t f3_step_active = 0;

  uint64_t stall_rob = 0;
  uint64_t stall_intiq = 0;
  uint64_t stall_lq = 0;
  uint64_t stall_sq = 0;

  uint64_t trap_misalign_ld = 0;
  uint64_t trap_misalign_st = 0;
  uint64_t trap_sync_total = 0;
  uint64_t misalign_handler_cycles = 0;
};

static void print_phase(const char *name, const PhaseStats &p, bool comma) {
  double ipc = p.cycles ? double(p.minstret) / double(p.cycles) : 0.0;
  double l1i_imshr_pct = p.cycles ? 100.0 * double(p.l1i_imshr_active_cycles) / double(p.cycles) : 0.0;
  double fe_starve_pct = p.cycles ? 100.0 * double(p.cpi[6]) / double(p.cycles) : 0.0;
  double misalign_pct  = p.cycles ? 100.0 * double(p.misalign_handler_cycles) / double(p.cycles) : 0.0;
  std::cout << "  \"" << name << "\": {\n"
            << "    \"cycles\": " << p.cycles << ",\n"
            << "    \"minstret\": " << p.minstret << ",\n"
            << "    \"ipc\": " << std::fixed << std::setprecision(4) << ipc << ",\n"
            << "    \"priv_cycles\": {\"M\": " << p.priv_m_cycles << ", \"S\": " << p.priv_s_cycles << ", \"U\": " << p.priv_u_cycles << "},\n"
            << "    \"cpi_breakdown\": {\n"
            << "      \"C_serialize\": " << p.cpi[0] << ",\n"
            << "      \"C_br_recover\": " << p.cpi[1] << ",\n"
            << "      \"C_productive\": " << p.cpi[2] << ",\n"
            << "      \"C_mem_stall\": " << p.cpi[3] << ",\n"
            << "      \"C_be_rename\": " << p.cpi[4] << ",\n"
            << "      \"C_be_sched\": " << p.cpi[5] << ",\n"
            << "      \"C_fe_starve\": " << p.cpi[6] << ",\n"
            << "      \"C_idle_other\": " << p.cpi[7] << "\n"
            << "    },\n"
            << "    \"l1i_hits\": " << p.l1i_hits << ",\n"
            << "    \"l1i_misses\": " << p.l1i_misses << ",\n"
            << "    \"l1i_imshr_active_cycles\": " << p.l1i_imshr_active_cycles << ",\n"
            << "    \"l1i_imshr_active_pct\": " << std::setprecision(4) << l1i_imshr_pct << ",\n"
            << "    \"c_fe_starve_pct\": " << std::setprecision(4) << fe_starve_pct << ",\n"
            << "    \"itlb_misses\": " << p.itlb_misses << ",\n"
            << "    \"l1d_hits\": " << p.l1d_hits << ",\n"
            << "    \"l1d_misses\": " << p.l1d_misses << ",\n"
            << "    \"dtlb_misses\": " << p.dtlb_misses << ",\n"
            << "    \"slf_exact\": " << p.slf_exact << ",\n"
            << "    \"slf_partial\": " << p.slf_partial << ",\n"
            << "    \"retire_replay\": " << p.retire_replay << ",\n"
            << "    \"bpu_early_jal\": " << p.bpu_early_jal << ",\n"
            << "    \"mispred_btb\": " << p.mispred_btb << ",\n"
            << "    \"mispred_tage\": " << p.mispred_tage << ",\n"
            << "    \"mispred_ras\": " << p.mispred_ras << ",\n"
            << "    \"mispred_jalr\": " << p.mispred_jalr << ",\n"
            << "    \"rvc_f3_hold\": " << p.rvc_f3_hold << ",\n"
            << "    \"rvc_split_solo\": " << p.rvc_split_solo << ",\n"
            << "    \"rvc_f3_phantom\": " << p.rvc_f3_phantom << ",\n"
            << "    \"f3_step_active\": " << p.f3_step_active << ",\n"
            << "    \"stall_rob\": " << p.stall_rob << ",\n"
            << "    \"stall_intiq\": " << p.stall_intiq << ",\n"
            << "    \"stall_lq\": " << p.stall_lq << ",\n"
            << "    \"stall_sq\": " << p.stall_sq << ",\n"
            << "    \"trap_misalign_ld\": " << p.trap_misalign_ld << ",\n"
            << "    \"trap_misalign_st\": " << p.trap_misalign_st << ",\n"
            << "    \"trap_sync_total\": " << p.trap_sync_total << ",\n"
            << "    \"misalign_handler_cycles\": " << p.misalign_handler_cycles << ",\n"
            << "    \"misalign_handler_pct\": " << std::setprecision(5) << misalign_pct << "\n"
            << "  }" << (comma ? "," : "") << "\n";
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  if (argc < 3) {
    std::cerr << "Usage: " << argv[0] << " <fw_jump.bin> <linux_Image> [max_cycles] [dram_rd_lat] [dram_wr_lat]\n";
    return 1;
  }
  const char *fw_path  = argv[1];
  const char *img_path = argv[2];
  uint64_t max_cycles  = (argc >= 4) ? std::stoull(argv[3], nullptr, 0) : 6000000ULL;
  uint64_t dram_rd_lat = (argc >= 5) ? std::stoull(argv[4], nullptr, 0) : 2ULL;
  uint64_t dram_wr_lat = (argc >= 6) ? std::stoull(argv[5], nullptr, 0) : 1ULL;

  std::vector<uint8_t> ram(RAM_SIZE, 0);
  load_raw_bin(fw_path, ram, RAM_BASE);
  load_raw_bin(img_path, ram, KERNEL_BASE);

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
  dut.dram_rd_rsp_error_i = 0;
  std::memset((void *)&dut.dram_rd_rsp_data_i, 0, sizeof(dut.dram_rd_rsp_data_i));
  dut.dram_wr_rsp_valid_i = 0;
  dut.dram_wr_rsp_hart_i = 0;
  dut.blk_capacity_sectors_i = 0;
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

  const auto t0 = std::chrono::steady_clock::now();
  PhaseStats total_st{};
  PhaseStats linux_st{}; // cycles after first S-mode entry (post-OpenSBI handoff)

  bool seen_opensbi = false;
  bool seen_linux = false;
  bool in_linux = false;
  bool in_misalign_handler = false;
  uint64_t cpi_conservation_errors = 0;
  std::string cur_line;
  std::vector<std::string> uart_lines;

  auto sample_into = [&](PhaseStats &p, uint8_t priv, uint8_t owner, uint8_t ret_cnt, bool misalign_act) {
    p.cycles++;
    p.minstret += ret_cnt;
    for (int k = 0; k < 8; k++) {
      if ((owner >> k) & 1u) { p.cpi[k]++; break; }
    }
    if (priv == 3) p.priv_m_cycles++;
    else if (priv == 1) p.priv_s_cycles++;
    else if (priv == 0) p.priv_u_cycles++;

    p.l1i_hits   += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__fe_event_l1i_hits;
    p.l1i_misses += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__fe_event_l1i_misses;
    if (r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__fe_event_l1i_imshr_occ != 0)
      p.l1i_imshr_active_cycles++;
    p.itlb_misses += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__fe_event_itlb_misses;

    p.l1d_hits      += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__be_event_l1d_hits;
    p.l1d_misses    += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__be_event_l1d_misses;
    p.dtlb_misses   += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__be_event_dtlb_misses;
    p.slf_exact     += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__be_event_load_fwd_exact;
    p.slf_partial   += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__be_event_load_fwd_partial;
    p.retire_replay += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__retire_replay;

    p.bpu_early_jal += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__fe_event_early_jal;
    p.mispred_btb   += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__be_event_bpu_miss_btb;
    p.mispred_tage  += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__be_event_bpu_miss_tage;
    p.mispred_ras   += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__be_event_bpu_miss_ras;
    p.mispred_jalr  += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__be_event_bpu_miss_jalr;

    p.rvc_f3_hold    += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__fe_event_rvc_f3_hold;
    p.rvc_split_solo += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__fe_event_rvc_split_solo;
    p.rvc_f3_phantom += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__fe_event_rvc_f3_phantom;
    p.f3_step_active += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_frontend__DOT__f3_step_active_q;

    p.stall_rob   += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__ev_stall_rob_full;
    p.stall_intiq += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__ev_stall_intiq_full;
    p.stall_lq    += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__ev_stall_lq_full;
    p.stall_sq    += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__ev_stall_sq_full;

    p.trap_misalign_ld += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_hpm__DOT__ev_trap_misalign_ld_q;
    p.trap_misalign_st += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_hpm__DOT__ev_trap_misalign_st_q;
    p.trap_sync_total  += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_hpm__DOT__ev_trap_sync_total_q;
    if (misalign_act) p.misalign_handler_cycles++;
  };

  for (uint64_t cycles = 0; cycles < max_cycles; cycles++) {
    dut.clk_i = 0;

    if (!wr_q.empty() && wr_q.front().ready_cycle <= cycles) {
      dut.dram_wr_rsp_valid_i = 1;
      dut.dram_wr_rsp_hart_i  = wr_q.front().hart;
      wr_q.pop_front();
    } else {
      dut.dram_wr_rsp_valid_i = 0;
    }

    if (!rd_q.empty() && rd_q.front().ready_cycle <= cycles) {
      DRAMRdInFlight rsp = rd_q.front();
      rd_q.pop_front();
      dut.dram_rd_rsp_valid_i = 1;
      dut.dram_rd_rsp_hart_i  = rsp.hart;
      dut.dram_rd_rsp_mid_i   = rsp.mid;
      dut.dram_rd_rsp_tag_i   = rsp.tag;
      uint64_t byte_addr = rsp.line_addr << 6;
      if (byte_addr >= RAM_BASE && byte_addr + 64 <= RAM_BASE + RAM_SIZE) {
        std::memcpy((void *)&dut.dram_rd_rsp_data_i, &ram[byte_addr - RAM_BASE], 64);
        dut.dram_rd_rsp_error_i = 0;
      } else {
        std::memset((void *)&dut.dram_rd_rsp_data_i, 0, 64);
        dut.dram_rd_rsp_error_i = 1;
      }
    } else {
      dut.dram_rd_rsp_valid_i = 0;
      dut.dram_rd_rsp_error_i = 0;
    }

    dut.eval();

    if (dut.dram_req_valid_o && dut.dram_req_ready_i) {
      uint64_t line_addr = dut.dram_req_addr_o;
      uint64_t byte_addr = line_addr << 6;
      uint8_t rh = uint8_t(dut.dram_req_hart_o);
      if (dut.dram_req_write_o) {
        if (byte_addr >= RAM_BASE && byte_addr + 64 <= RAM_BASE + RAM_SIZE) {
          std::memcpy(&ram[byte_addr - RAM_BASE], (const void *)&dut.dram_req_wdata_o, 64);
        }
        wr_q.push_back({rh, cycles + dram_wr_lat});
      } else {
        rd_q.push_back({line_addr, rh, uint8_t(dut.dram_req_mid_o), uint8_t(dut.dram_req_tag_o), cycles + dram_rd_lat});
      }
    }

    // Pre-posedge HPM sampling (exact phase alignment with fursoy_s1_hpm)
    uint8_t priv   = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__csr_priv_mode_o;
    uint8_t owner  = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_hpm__DOT__cpi_owner;
    uint8_t rv     = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__retire_valid_o;
    uint8_t ret_c  = uint8_t((rv & 1u) + ((rv >> 1) & 1u));
    bool exc_now   = (r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__retire_exception_o != 0);
    uint8_t ecause = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__retire_exc_cause_o;

    if (priv == 1 && !in_linux) in_linux = true;
    if (in_misalign_handler && priv != 3) in_misalign_handler = false;
    if (exc_now && (ecause == 4 || ecause == 6)) in_misalign_handler = true;

    sample_into(total_st, priv, owner, ret_c, in_misalign_handler);
    if (in_linux) sample_into(linux_st, priv, owner, ret_c, in_misalign_handler);

    dut.clk_i = 1;
    dut.eval();

    if (dut.uart_tx_valid_o) {
      char ch = static_cast<char>(dut.uart_tx_data_o & 0xFFu);
      if (ch == '\n') {
        if (!seen_opensbi && cur_line.find("OpenSBI") != std::string::npos) {
          seen_opensbi = true;
          std::cerr << "[LINUX_HPM] seen_opensbi at cyc=" << cycles << "\n" << std::flush;
        }
        if (!seen_linux && cur_line.find("Linux version") != std::string::npos) {
          seen_linux = true;
          std::cerr << "[LINUX_HPM] seen_linux at cyc=" << cycles << "\n" << std::flush;
        }
        if (uart_lines.size() < 200) uart_lines.push_back(cur_line);
        cur_line.clear();
      } else if (ch != '\r') {
        cur_line.push_back(ch);
      }
    }
  }

  // Final CPI conservation check against hardware u_hpm registers
  uint64_t hw_mcycle = r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_hpm__DOT__mcycle_q;
  uint64_t hw_cpi_sum = 0;
  for (int k = 0; k < 8; k++) {
    hw_cpi_sum += r->fursoy_s2_soc__DOT__gen_harts__BRA__0__KET____DOT__u_core__DOT__u_hpm__DOT__cpi_category_q[k];
  }
  if (hw_cpi_sum != hw_mcycle) cpi_conservation_errors++;

  double wall_s = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();

  std::cout << "{\n"
            << "  \"status\": \"" << ((seen_opensbi && seen_linux && cpi_conservation_errors == 0) ? "pass" : "fail") << "\",\n"
            << "  \"soc\": \"fursoy_s2_soc_n1\",\n"
            << "  \"max_cycles\": " << max_cycles << ",\n"
            << "  \"dram_rd_lat\": " << dram_rd_lat << ",\n"
            << "  \"dram_wr_lat\": " << dram_wr_lat << ",\n"
            << "  \"wall_seconds\": " << std::fixed << std::setprecision(2) << wall_s << ",\n"
            << "  \"seen_opensbi\": " << (seen_opensbi ? "true" : "false") << ",\n"
            << "  \"seen_linux\": " << (seen_linux ? "true" : "false") << ",\n"
            << "  \"hw_mcycle\": " << hw_mcycle << ",\n"
            << "  \"cpi_conservation_errors\": " << cpi_conservation_errors << ",\n";
  print_phase("total_boot_window", total_st, true);
  print_phase("linux_smode_window", linux_st, true);
  std::cout << "  \"uart_tail\": [\n";
  size_t start_u = uart_lines.size() > 25 ? uart_lines.size() - 25 : 0;
  for (size_t i = start_u; i < uart_lines.size(); i++) {
    std::cout << "    \"" << json_escape(uart_lines[i]) << "\"" << (i + 1 < uart_lines.size() ? "," : "") << "\n";
  }
  std::cout << "  ]\n}\n";
  return (seen_opensbi && seen_linux && cpi_conservation_errors == 0) ? 0 : 1;
}
