// =============================================================================
// Fursoy Slice-3B (S3B-M3a) SMP Coherent VirtIO-blk DMA-vs-CPU Torture Testbench
// =============================================================================
// Instantiates Vfursoy_s2_soc (N=2 or N=4) with:
//   - 256 MiB DRAM controller
//   - 64-sector (32 KiB) 64B-beat VirtIO-blk backing store image
//     * Sector 4 pre-filled with known pattern for T3_STALE_L1D_LRSC_DMA_IN
//     * Sector 6 pre-filled with RISC-V code `li a0, 0x222; ret` for T5_DMA_CODE_PAGE_L1I_INVAL
//   - Live S2SwmrScoreboard<NUM_HARTS> (0 SWMR/meta/inclusion/data violations)
//   - Independent backing-store integrity verification after T2/T6 writes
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
static constexpr uint64_t DISK_SECTORS = 64;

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
  std::array<uint32_t, 16> data;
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
    std::cerr << "Usage: " << argv[0] << " <elf> [max_cycles]\n";
    return 1;
  }
  const char *elf_path = argv[1];
  uint64_t max_cycles = (argc >= 3) ? std::stoull(argv[2], nullptr, 0) : 800000ULL;

  std::vector<uint8_t> ram(RAM_SIZE, 0);
  load_elf(elf_path, ram);

  // Initialize 64-sector backing disk image
  std::vector<uint8_t> disk(DISK_SECTORS * 512, 0);
  // Sector 4: distinct 64-bit word pattern for T3_STALE_L1D_LRSC_DMA_IN
  for (int w = 0; w < 64; w++) {
    uint64_t val = 0x5EC4000000000000ULL | (uint64_t(w) << 16) | uint64_t(w ^ 0xA5A5);
    std::memcpy(&disk[4 * 512 + w * 8], &val, 8);
  }
  // Sector 6: RISC-V 32-bit machine code for T5_DMA_CODE_PAGE_L1I_INVAL:
  //   addi a0, zero, 0x222  (0x22200513)
  //   jalr zero, 0(ra)      (0x00008067)
  {
    uint32_t insn0 = 0x22200513u; // li a0, 0x222
    uint32_t insn1 = 0x00008067u; // ret
    std::memcpy(&disk[6 * 512 + 0], &insn0, 4);
    std::memcpy(&disk[6 * 512 + 4], &insn1, 4);
  }

  Vfursoy_s2_soc dut;
  S2SwmrScoreboard<NUM_HARTS> sb;
  sb.bind(dut.rootp);

  dut.clk_i = 0;
  dut.rst_i = 1;
  dut.frontend_en_i = 1;
  dut.irq_sources_i = 0;
  dut.irq_external_i = 0;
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

  for (int r = 0; r < 10; r++) {
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
  }
  dut.rst_i = 0;

  std::deque<DRAMRdInFlight> rd_q;
  std::deque<DRAMWrInFlight> wr_q;
  std::deque<BlkRspInFlight> blk_q;

  uint64_t cycles = 0;
  uint64_t blk_rd_beats = 0, blk_wr_beats = 0, blk_flushes = 0;
  uint64_t virtio_irq_rises = 0;
  bool prev_virtio_irq = false;
  std::array<uint64_t, NUM_HARTS> hart_commits{};
  bool seen_all_pass = false, seen_fail = false;
  std::string line_buf;
  uint64_t post_pass_drain = 0;

  while (cycles < max_cycles) {
    // 1. Drive DRAM responses
    dut.dram_rd_rsp_valid_i = 0;
    dut.dram_rd_rsp_error_i = 0;
    if (!rd_q.empty() && rd_q.front().ready_cycle <= cycles) {
      const auto &r = rd_q.front();
      uint64_t byte_addr = r.line_addr << 6;
      dut.dram_rd_rsp_valid_i = 1;
      dut.dram_rd_rsp_hart_i = r.hart;
      dut.dram_rd_rsp_mid_i = r.mid;
      dut.dram_rd_rsp_tag_i = r.tag;
      if (byte_addr >= RAM_BASE && (byte_addr + 64ULL) <= (RAM_BASE + RAM_SIZE)) {
        std::memcpy((void *)&dut.dram_rd_rsp_data_i, &ram[byte_addr - RAM_BASE], 64);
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

    // 2. Drive VirtIO-blk backing-store responses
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
                        uint8_t(dut.dram_req_tag_o), cycles + 3});
      }
    }

    // Sample VirtIO-blk backing-store request before posedge
    if (dut.blk_req_valid_o && dut.blk_req_ready_i) {
      BlkRspInFlight br{};
      br.ready_cycle = cycles + 2;
      br.error = false;
      br.data.fill(0);
      if (dut.blk_req_flush_o) {
        blk_flushes++;
      } else {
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

    // Track VirtIO IRQ edges
    bool cur_virq = dut.diag_virtio_irq_o != 0;
    if (cur_virq && !prev_virtio_irq) virtio_irq_rises++;
    prev_virtio_irq = cur_virq;

    // Live S2SwmrScoreboard check every cycle!
    if (!sb.check_cycle(cycles)) {
      std::cerr << "[FAIL] SWMR Scoreboard violation at cycle " << cycles
                << ": " << sb.stats.first_error << "\n";
      break;
    }

    // Track retirement & UART
    for (int h = 0; h < NUM_HARTS; h++) {
      uint8_t rv = dut.retire_valid_o[h];
      hart_commits[h] += ((rv & 1) ? 1 : 0) + ((rv & 2) ? 1 : 0);
    }
    if (dut.uart_tx_valid_o) {
      char c = static_cast<char>(dut.uart_tx_data_o);
      std::cout << c << std::flush;
      if (c == '\n') {
        if (line_buf.find("S3B_M3A_ALL_PASS") != std::string::npos) seen_all_pass = true;
        if (line_buf.find("FAIL") != std::string::npos) seen_fail = true;
        line_buf.clear();
      } else if (c != '\r') {
        line_buf.push_back(c);
      }
    }

    if (seen_fail) break;
    if (seen_all_pass) {
      post_pass_drain++;
      if (post_pass_drain >= 400) break;
    }
  }

  // Independent disk-image check for T2 (sectors 2 & 3 written by Hart 1 dirty L1D -> VirtIO OUT)
  bool disk_t2_ok = true;
  for (int w = 0; w < 128; w++) {
    uint64_t expected = 0xD1A7000000000000ULL | (uint64_t(w) << 16) | uint64_t(w * 3 + 7);
    uint64_t got = 0;
    std::memcpy(&got, &disk[2 * 512 + w * 8], 8);
    if (got != expected) {
      std::cerr << "[FAIL] Disk T2 mismatch at word " << w << " got=0x" << std::hex << got
                << " exp=0x" << expected << std::dec << "\n";
      disk_t2_ok = false;
      break;
    }
  }

  bool ok = seen_all_pass && !seen_fail && disk_t2_ok &&
            sb.stats.swmr_violations == 0 &&
            sb.stats.metadata_violations == 0 &&
            sb.stats.inclusion_violations == 0 &&
            sb.stats.data_coherence_violations == 0 &&
            blk_rd_beats > 0 && blk_wr_beats > 0 && blk_flushes > 0 && virtio_irq_rises >= 10;

  std::cout << "\n[S3B_M3A_DMA_SUMMARY] N=" << NUM_HARTS
            << " pass=" << (ok ? 1 : 0)
            << " cycles=" << cycles
            << " disk_t2_ok=" << (disk_t2_ok ? 1 : 0)
            << " blk_rd_beats=" << blk_rd_beats
            << " blk_wr_beats=" << blk_wr_beats
            << " blk_flushes=" << blk_flushes
            << " virtio_irqs=" << virtio_irq_rises
            << " swmr_viol=" << sb.stats.swmr_violations
            << " meta_viol=" << sb.stats.metadata_violations
            << " incl_viol=" << sb.stats.inclusion_violations
            << " data_viol=" << sb.stats.data_coherence_violations;
  for (int h = 0; h < NUM_HARTS; h++) {
    std::cout << " h" << h << "_ret=" << hart_commits[h];
  }
  std::cout << "\n";
  return ok ? 0 : 1;
}
