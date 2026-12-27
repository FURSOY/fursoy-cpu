// =============================================================================
// Fursoy Slice-4 M3 Guard C Zicbom + Svpbmt NC/IO SMP Coherence & DMA Testbench
// =============================================================================
// Runs N-hart fursoy_s2_soc with:
//   - 100%-cycle S2SwmrScoreboard (0 SWMR/meta/inclusion/data violations)
//   - Direct backing DRAM (ram[]) oracle hooks proving cbo.clean, cbo.flush,
//     cbo.inval (Guard C), and Svpbmt NC/IO stores actually reach DRAM!
//   - Full VirtIO-blk backing store for DMA-vs-CBO coherence torture.
// =============================================================================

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
static constexpr uint64_t DISK_SECTORS = 64ULL;
static constexpr uint64_t DISK_BYTES = DISK_SECTORS * 512ULL;

// Backing DRAM oracle addresses (must match C test!)
static constexpr uint64_t ORACLE_CLEAN_PA = 0x80500000ULL;
static constexpr uint64_t ORACLE_FLUSH_PA = 0x80500040ULL;
static constexpr uint64_t ORACLE_INVAL_PA = 0x80500080ULL;
static constexpr uint64_t ORACLE_NC_PA    = 0x805000C0ULL;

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

struct BlkRspInFlight {
  uint64_t ready_cycle;
  bool error;
  std::array<uint8_t, 64> data;
};

static uint64_t get64(const std::vector<uint8_t> &b, size_t o) {
  uint64_t v = 0;
  for (int i = 0; i < 8; i++) v |= uint64_t(b[o + i]) << (8 * i);
  return v;
}
static uint32_t get32(const std::vector<uint8_t> &b, size_t o) { return uint32_t(get64(b, o) & 0xffffffff); }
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

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  if (argc < 2) {
    std::cerr << "Usage: " << argv[0] << " <elf_path> [max_cycles]\n";
    return 1;
  }
  const char *elf_path = argv[1];
  uint64_t max_cycles = (argc >= 3) ? std::stoull(argv[2], nullptr, 0) : 1000000ULL;

  std::vector<uint8_t> ram(RAM_SIZE, 0);
  std::vector<uint8_t> disk(DISK_BYTES, 0);
  for (uint64_t i = 0; i < DISK_BYTES; i++) {
    disk[i] = uint8_t((i * 131ULL + 0x5AULL) & 0xFFULL);
  }
  load_elf(elf_path, ram);

  Vfursoy_s2_soc dut;
  S2SwmrScoreboard<NUM_HARTS> sb;
  sb.bind(dut.rootp);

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
  std::memset((void *)&dut.dram_rd_rsp_data_i, 0, 64);
  dut.dram_wr_rsp_valid_i = 0;
  dut.dram_wr_rsp_hart_i = 0;
  dut.blk_capacity_sectors_i = DISK_SECTORS;
  dut.blk_req_ready_i = 1;
  dut.blk_rsp_valid_i = 0;
  dut.blk_rsp_error_i = 0;
  std::memset((void *)&dut.blk_rsp_rdata_i, 0, 64);

  for (int i = 0; i < 16; i++) {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
  }
  dut.rst_i = 0;

  std::deque<DRAMRdInFlight> rd_q;
  std::deque<DRAMWrInFlight> wr_q;
  std::deque<BlkRspInFlight> blk_q;

  uint64_t cycles = 0;
  uint64_t blk_rd_beats = 0, blk_wr_beats = 0;
  bool sb_ok = true;
  bool seen_all_pass = false;
  bool seen_fail = false;
  bool oracle_clean_ok = false;
  bool oracle_flush_ok = false;
  bool oracle_inval_ok = false;
  bool oracle_nc_ok = false;
  std::string line_buf;
  uint64_t post_pass_drain = 0;
  std::array<uint64_t, NUM_HARTS> hart_commits{};

  while (cycles < max_cycles) {
    dut.dram_rd_rsp_valid_i = 0;
    dut.dram_rd_rsp_error_i = 0;
    if (!rd_q.empty() && rd_q.front().ready_cycle <= cycles) {
      const auto &r = rd_q.front();
      uint64_t ba = r.line_addr << 6;
      dut.dram_rd_rsp_valid_i = 1;
      dut.dram_rd_rsp_hart_i = r.hart;
      dut.dram_rd_rsp_mid_i = r.mid;
      dut.dram_rd_rsp_tag_i = r.tag;
      if (ba >= RAM_BASE && (ba + 64ULL) <= (RAM_BASE + RAM_SIZE)) {
        std::memcpy((void *)&dut.dram_rd_rsp_data_i, &ram[ba - RAM_BASE], 64);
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
                        uint8_t(dut.dram_req_tag_o), cycles + 3});
      }
    }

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
            blk_wr_beats++;
          } else {
            std::memcpy(br.data.data(), &disk[off], 64);
            blk_rd_beats++;
          }
        }
      }
      blk_q.push_back(br);
    }

    dut.clk_i = 1;
    dut.eval();
    cycles++;

    if (!sb.check_cycle(cycles)) {
      std::cerr << "[SB ERROR] cycle=" << cycles << ": " << sb.stats.first_error << "\n";
      sb_ok = false;
      break;
    }

    for (int h = 0; h < NUM_HARTS; h++) {
      uint8_t rv = dut.retire_valid_o[h];
      hart_commits[h] += ((rv & 1u) ? 1 : 0) + ((rv & 2u) ? 1 : 0);
    }

    if (dut.uart_tx_valid_o) {
      char ch = char(dut.uart_tx_data_o);
      if (ch == '\n') {
        std::cout << "[UART] " << line_buf << "\n";
        if (line_buf == "[ORACLE_CLEAN]") {
          uint64_t v = get64(ram, ORACLE_CLEAN_PA - RAM_BASE);
          oracle_clean_ok = (v == 0xC1EA000012345678ULL);
          if (!oracle_clean_ok) std::cerr << "[ORACLE FAIL] CLEAN ram=0x" << std::hex << v << std::dec << "\n";
        } else if (line_buf == "[ORACLE_FLUSH]") {
          uint64_t v = get64(ram, ORACLE_FLUSH_PA - RAM_BASE);
          oracle_flush_ok = (v == 0xF105000087654321ULL);
          if (!oracle_flush_ok) std::cerr << "[ORACLE FAIL] FLUSH ram=0x" << std::hex << v << std::dec << "\n";
        } else if (line_buf == "[ORACLE_INVAL]") {
          uint64_t v = get64(ram, ORACLE_INVAL_PA - RAM_BASE);
          oracle_inval_ok = (v == 0x10FA0000CAFEBABEULL);
          if (!oracle_inval_ok) std::cerr << "[ORACLE FAIL] INVAL ram=0x" << std::hex << v << std::dec << "\n";
        } else if (line_buf == "[ORACLE_NC]") {
          uint64_t v = get64(ram, ORACLE_NC_PA - RAM_BASE);
          oracle_nc_ok = (v == 0x0C570000DEADBEEFULL);
          if (!oracle_nc_ok) std::cerr << "[ORACLE FAIL] NC ram=0x" << std::hex << v << std::dec << "\n";
        } else if (line_buf == "[S4_M3_ZICBOM_SMP_PASS]") {
          seen_all_pass = true;
        } else if (line_buf.rfind("FAIL:", 0) == 0) {
          seen_fail = true;
        }
        line_buf.clear();
      } else {
        line_buf.push_back(ch);
      }
    }

    if (seen_all_pass || seen_fail) {
      post_pass_drain++;
      if (post_pass_drain >= 64) break;
    }
  }

  bool oracle_ok = oracle_clean_ok && oracle_flush_ok && oracle_inval_ok && oracle_nc_ok;
  bool passed = sb_ok && seen_all_pass && !seen_fail && oracle_ok &&
                (sb.stats.swmr_violations == 0) && (sb.stats.metadata_violations == 0) &&
                (sb.stats.inclusion_violations == 0) && (sb.stats.data_coherence_violations == 0);

  std::cout << "[S4_M3_ZICBOM_SMP_SUMMARY] N=" << NUM_HARTS
            << " pass=" << (passed ? 1 : 0)
            << " cycles=" << cycles
            << " oracle_ok=" << (oracle_ok ? 1 : 0)
            << " blk_rd_beats=" << blk_rd_beats
            << " blk_wr_beats=" << blk_wr_beats
            << " swmr_viol=" << sb.stats.swmr_violations
            << " meta_viol=" << sb.stats.metadata_violations
            << " incl_viol=" << sb.stats.inclusion_violations
            << " data_viol=" << sb.stats.data_coherence_violations
            << "\n";
  return passed ? 0 : 1;
}
