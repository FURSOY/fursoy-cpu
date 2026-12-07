// =============================================================================
// Fursoy Slice-3B Milestone S3B-M3b Full RV64GC SMP Linux + OpenSBI + ext4 TB
// =============================================================================
// Boots unmodified upstream OpenSBI v1.5.1 (fw_jump.bin) + mainline Linux 6.6.50
// (RV64GC: RVC + FPU + Zba/Zbb + Zicboz + Sstc + 16-entry PMP + SMP N=2/4) on
// fursoy_s2_soc with:
//   - 256 MiB DRAM controller
//   - RW VirtIO-blk 64B-beat backing-store disk image (ext4 persisted to disk_out)
//   - Interactive 16550A UART RX FIFO byte injector triggered on [UART_RX_READY]
//   - Live unbuffered UART TX console + OpenSBI/Linux/ext4/UART-RX/FPU detectors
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
#include "verilated.h"

#ifndef NUM_HARTS
#define NUM_HARTS 2
#endif

static constexpr uint64_t RAM_BASE     = 0x80000000ULL;
static constexpr uint64_t RAM_SIZE     = 256 * 1024 * 1024ULL; // 256 MiB DRAM
static constexpr uint64_t KERNEL_BASE  = 0x80200000ULL;
static constexpr uint64_t FDT_RELOC    = 0x82200000ULL;

static size_t load_raw_bin(const char *path, std::vector<uint8_t> &ram, uint64_t load_addr) {
  std::ifstream f(path, std::ios::binary);
  if (!f) throw std::runtime_error(std::string("Cannot open binary: ") + path);
  std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), {});
  if (b.empty()) throw std::runtime_error(std::string("Empty binary: ") + path);
  if (load_addr < RAM_BASE || load_addr - RAM_BASE + b.size() > RAM_SIZE) {
    throw std::runtime_error(std::string("Binary outside DRAM aperture: ") + path);
  }
  std::memcpy(&ram[load_addr - RAM_BASE], b.data(), b.size());
  return b.size();
}

static std::vector<uint8_t> load_disk_image(const char *path) {
  std::ifstream f(path, std::ios::binary);
  if (!f) throw std::runtime_error(std::string("Cannot open disk image: ") + path);
  std::vector<uint8_t> d((std::istreambuf_iterator<char>(f)), {});
  if (d.empty() || (d.size() % 512) != 0) {
    throw std::runtime_error(std::string("Disk image size must be non-zero multiple of 512B: ") + path);
  }
  return d;
}

static void save_disk_image(const char *path, const std::vector<uint8_t> &d) {
  std::ofstream f(path, std::ios::binary | std::ios::trunc);
  if (!f) throw std::runtime_error(std::string("Cannot write output disk image: ") + path);
  f.write(reinterpret_cast<const char *>(d.data()), static_cast<std::streamsize>(d.size()));
  f.flush();
  if (!f) throw std::runtime_error(std::string("Error flushing output disk image: ") + path);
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

struct BlkRspInFlight {
  uint64_t ready_cycle;
  bool error;
  std::array<uint32_t, 16> data;
};

struct ConsoleMatcher {
  std::string tail;
  void push(char c) {
    tail.push_back(c);
    if (tail.size() > 1024) tail.erase(0, tail.size() - 512);
  }
  bool ends_with(const char *s) const {
    size_t n = std::strlen(s);
    return tail.size() >= n && tail.compare(tail.size() - n, n, s) == 0;
  }
};

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  if (argc < 5) {
    std::cerr << "Usage: " << argv[0]
              << " <fw_jump.bin> <kernel_img> <ext4_disk_in> <ext4_disk_out>"
              << " [max_cycles] [console_log] [smoke_mode=0|1]\n";
    return 1;
  }

  const char *fw_bin_path      = argv[1];
  const char *kernel_img_path  = argv[2];
  const char *disk_in_path     = argv[3];
  const char *disk_out_path    = argv[4];
  uint64_t max_cycles          = (argc >= 6) ? std::stoull(argv[5], nullptr, 0) : 150000000ULL;
  const char *console_log_path = (argc >= 7 && std::strlen(argv[6]) > 0) ? argv[6] : nullptr;
  bool smoke_mode              = (argc >= 8) && (std::atoi(argv[7]) != 0);

  try {
    std::vector<uint8_t> ram(RAM_SIZE, 0);
    size_t fw_sz = load_raw_bin(fw_bin_path, ram, RAM_BASE);
    if (RAM_BASE + fw_sz > KERNEL_BASE) {
      throw std::runtime_error("OpenSBI fw_jump.bin overlaps Linux Image at 0x8020_0000");
    }
    size_t kernel_sz = load_raw_bin(kernel_img_path, ram, KERNEL_BASE);
    if (KERNEL_BASE + kernel_sz > FDT_RELOC) {
      throw std::runtime_error("Linux Image overlaps OpenSBI FDT relocation aperture at 0x8220_0000");
    }

    std::vector<uint8_t> disk = load_disk_image(disk_in_path);
    const uint64_t disk_sectors = disk.size() / 512ULL;

    std::cerr << "[S3B-M3b TB] NUM_HARTS=" << NUM_HARTS
              << " mode=" << (smoke_mode ? "smoke" : "full")
              << " max_cycles=" << max_cycles << "\n"
              << "[S3B-M3b TB] OpenSBI fw_jump=" << fw_sz << "B @0x80000000"
              << " Linux Image=" << kernel_sz << "B @0x80200000"
              << " ext4 disk=" << disk.size() << "B (" << disk_sectors << " sectors)\n";

    std::ofstream console_log;
    if (console_log_path) console_log.open(console_log_path, std::ios::out | std::ios::trunc);

    Vfursoy_s2_soc dut;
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
    dut.blk_capacity_sectors_i = disk_sectors;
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
    std::deque<uint8_t> rx_pending_q;

    const auto wall_start = std::chrono::steady_clock::now();
    uint64_t cycles = 0;
    uint64_t last_progress_cycle = 0;
    constexpr uint64_t WATCHDOG_LIMIT = 500000ULL;

    std::array<uint64_t, NUM_HARTS> hart_commits{};
    std::array<uint64_t, NUM_HARTS> hart_smode_commits{};
    std::array<uint64_t, NUM_HARTS> hart_umode_commits{};
    std::array<bool, NUM_HARTS> hart_seen_smode{};
    std::array<bool, NUM_HARTS> hart_seen_umode{};
    std::array<uint64_t, NUM_HARTS> hart_last_pc{};

    ConsoleMatcher con;
    uint64_t uart_tx_bytes = 0;
    uint64_t uart_rx_bytes = 0;
    uint64_t uart_rx_backpressure_cycles = 0;
    uint64_t rx_start_cycle = 0;
    bool rx_payload_queued = false;

    uint64_t blk_rd_beats = 0;
    uint64_t blk_wr_beats = 0;
    uint64_t blk_flushes = 0;
    uint64_t blk_errors = 0;
    uint64_t virtio_irq_rises = 0;
    uint64_t uart_irq_rises = 0;
    bool prev_virtio_irq = false;
    bool prev_uart_irq = false;

    // OpenSBI + Linux + Slice-3B milestones
    bool seen_opensbi_banner   = false;
    bool seen_opensbi_pmp      = false;
    bool seen_sbi_handoff      = false;
    bool seen_linux_banner     = false;
    bool seen_virtio_blk       = false;
    bool seen_smp_brought_up   = false;
    bool seen_run_init         = false;
    bool seen_cpuinfo_pass     = false;
    bool seen_isa_pass         = false;
    bool seen_zicboz_pass      = false;
    bool seen_ext4_seed_pass   = false;
    bool seen_ext4_write_pass  = false;
    bool seen_ext4_persist_pass = false;
    bool seen_uart_rx_ready    = false;
    bool seen_uart_rx_echo_pass = false;
    bool seen_affinity_pass    = false;
    bool seen_pthreads_pass    = false;
    bool seen_fpu_preempt_pass = false;
    bool seen_all_pass         = false;

    // Fatal / error detectors
    bool seen_kernel_panic     = false;
    bool seen_oops             = false;
    bool seen_rcu_stall        = false;
    bool seen_ext4_error       = false;
    bool seen_userspace_fail   = false;
    bool watchdog_triggered    = false;

    uint64_t cyc_opensbi_banner = 0;
    uint64_t cyc_sbi_handoff    = 0;
    uint64_t cyc_linux_banner   = 0;
    uint64_t cyc_smp_brought_up = 0;
    uint64_t cyc_run_init       = 0;
    uint64_t cyc_all_pass       = 0;
    uint64_t post_event_drain   = 0;

    while (cycles < max_cycles) {
      dut.clk_i = 0;

      // 1. Drive DRAM responses
      if (!wr_q.empty() && wr_q.front().ready_cycle <= cycles) {
        dut.dram_wr_rsp_valid_i = 1;
        dut.dram_wr_rsp_hart_i = wr_q.front().hart;
        wr_q.pop_front();
      } else {
        dut.dram_wr_rsp_valid_i = 0;
      }

      if (!rd_q.empty() && rd_q.front().ready_cycle <= cycles) {
        DRAMRdInFlight rsp = rd_q.front();
        rd_q.pop_front();
        dut.dram_rd_rsp_valid_i = 1;
        dut.dram_rd_rsp_hart_i = rsp.hart;
        dut.dram_rd_rsp_mid_i = rsp.mid;
        dut.dram_rd_rsp_tag_i = rsp.tag;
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

      // 2. Drive VirtIO-blk backing-store responses
      if (!blk_q.empty() && blk_q.front().ready_cycle <= cycles) {
        dut.blk_rsp_valid_i = 1;
        dut.blk_rsp_error_i = blk_q.front().error ? 1 : 0;
        std::memcpy((void *)&dut.blk_rsp_rdata_i, blk_q.front().data.data(), 64);
        blk_q.pop_front();
      } else {
        dut.blk_rsp_valid_i = 0;
        dut.blk_rsp_error_i = 0;
      }

      // 3. Drive interactive UART RX byte respecting ready/valid backpressure
      //    (uart_rx_ready_o is purely registered !rx_full from previous posedge)
      bool rx_send = false;
      if (!rx_pending_q.empty() && cycles >= rx_start_cycle) {
        if (dut.uart_rx_ready_o) {
          rx_send = true;
          dut.uart_rx_valid_i = 1;
          dut.uart_rx_data_i  = rx_pending_q.front();
        } else {
          dut.uart_rx_valid_i = 0;
          dut.uart_rx_data_i  = 0;
          uart_rx_backpressure_cycles++;
        }
      } else {
        dut.uart_rx_valid_i = 0;
        dut.uart_rx_data_i  = 0;
      }

      dut.eval();

      // Sample DRAM request before posedge
      if (dut.dram_req_valid_o && dut.dram_req_ready_i) {
        uint64_t line_addr = dut.dram_req_addr_o;
        uint64_t byte_addr = line_addr << 6;
        uint8_t rh = uint8_t(dut.dram_req_hart_o);
        if (dut.dram_req_write_o) {
          if (byte_addr >= RAM_BASE && byte_addr + 64 <= RAM_BASE + RAM_SIZE) {
            std::memcpy(&ram[byte_addr - RAM_BASE], (const void *)&dut.dram_req_wdata_o, 64);
          }
          wr_q.push_back({rh, cycles + 1});
        } else {
          rd_q.push_back({line_addr, rh, uint8_t(dut.dram_req_mid_o), uint8_t(dut.dram_req_tag_o), cycles + 2});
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
          if (sec >= disk_sectors || beat >= 8) {
            br.error = true;
            blk_errors++;
          } else {
            uint64_t off = sec * 512ULL + uint64_t(beat) * 64ULL;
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

      if (rx_send) {
        rx_pending_q.pop_front();
        uart_rx_bytes++;
      }

      bool cur_virq = (dut.diag_virtio_irq_o != 0);
      if (cur_virq && !prev_virtio_irq) virtio_irq_rises++;
      prev_virtio_irq = cur_virq;

      bool cur_uirq = (dut.diag_uart_irq_o != 0);
      if (cur_uirq && !prev_uart_irq) uart_irq_rises++;
      prev_uart_irq = cur_uirq;

      bool any_commit = false;
      for (int h = 0; h < NUM_HARTS; h++) {
        uint8_t rv = dut.retire_valid_o[h];
        uint8_t priv = dut.csr_priv_mode_o[h] & 0x3u;
        for (int slot = 0; slot < 2; slot++) {
          if (rv & (1u << slot)) {
            any_commit = true;
            hart_commits[h]++;
            uint64_t pc = dut.retire_pc_o[h][slot];
            hart_last_pc[h] = pc;
            if (priv == 1u) {
              hart_smode_commits[h]++;
              if (!hart_seen_smode[h]) {
                hart_seen_smode[h] = true;
                std::cerr << "[S3B-M3b TB] hart" << h << " entered S-mode at cyc=" << cycles
                          << " pc=0x" << std::hex << pc << std::dec << "\n";
              }
              if (h == 0 && !seen_sbi_handoff && pc == KERNEL_BASE) {
                seen_sbi_handoff = true;
                cyc_sbi_handoff = cycles;
              }
            } else if (priv == 0u) {
              hart_umode_commits[h]++;
              hart_seen_umode[h] = true;
            }
          }
        }
      }

      if (any_commit) {
        last_progress_cycle = cycles;
      }

      if (dut.uart_tx_valid_o) {
        char ch = char(dut.uart_tx_data_o);
        uart_tx_bytes++;
        std::cout.put(ch);
        std::cout.flush();
        if (console_log.is_open()) {
          console_log.put(ch);
          console_log.flush();
        }
        con.push(ch);

        if (!seen_opensbi_banner && con.ends_with("OpenSBI v1.5.1")) {
          seen_opensbi_banner = true;
          cyc_opensbi_banner = cycles;
        }
        if (!seen_opensbi_pmp && con.ends_with("Boot HART PMP Count")) {
          seen_opensbi_pmp = true;
        }
        if (!seen_linux_banner && con.ends_with("Linux version 6.6.50")) {
          seen_linux_banner = true;
          cyc_linux_banner = cycles;
        }
        if (!seen_virtio_blk && (con.ends_with("virtio_blk") || con.ends_with("vda: ") || con.ends_with("vda\n"))) {
          seen_virtio_blk = true;
        }
        if (!seen_smp_brought_up && con.ends_with("Brought up ")) {
          seen_smp_brought_up = true;
          cyc_smp_brought_up = cycles;
        }
        if (!seen_run_init && con.ends_with("Run /init as init process")) {
          seen_run_init = true;
          cyc_run_init = cycles;
        }
        if (!seen_cpuinfo_pass && con.ends_with("[SMP_CPUINFO_PASS]")) seen_cpuinfo_pass = true;
        if (!seen_isa_pass && con.ends_with("[S3B_ISA_PASS]")) seen_isa_pass = true;
        if (!seen_zicboz_pass && con.ends_with("[S3B_ZICBOZ_PASS]")) seen_zicboz_pass = true;
        if (!seen_ext4_seed_pass && con.ends_with("[S3B_EXT4_SEED_PASS]")) seen_ext4_seed_pass = true;
        if (!seen_ext4_write_pass && con.ends_with("[S3B_EXT4_WRITE_PASS]")) seen_ext4_write_pass = true;
        if (!seen_ext4_persist_pass && con.ends_with("[S3B_EXT4_PERSIST_PASS]")) seen_ext4_persist_pass = true;
        if (!seen_uart_rx_ready && con.ends_with("[UART_RX_READY]")) {
          seen_uart_rx_ready = true;
          if (!rx_payload_queued) {
            rx_payload_queued = true;
            const char *msg = "FURSOY_RX_PING_42\n";
            for (const char *p = msg; *p != '\0'; ++p) {
              rx_pending_q.push_back(uint8_t(*p));
            }
            rx_start_cycle = cycles + 200ULL;
            std::cerr << "[S3B-M3b TB] Queued 18B interactive UART RX payload at cyc=" << cycles << "\n";
          }
        }
        if (!seen_uart_rx_echo_pass && con.ends_with("[UART_RX_ECHO_PASS]")) seen_uart_rx_echo_pass = true;
        if (!seen_affinity_pass && con.ends_with("[SMP_AFFINITY_PASS]")) seen_affinity_pass = true;
        if (!seen_pthreads_pass && con.ends_with("[SMP_PTHREADS_PASS]")) seen_pthreads_pass = true;
        if (!seen_fpu_preempt_pass && con.ends_with("[SMP_FPU_PREEMPT_PASS]")) seen_fpu_preempt_pass = true;
        if (!seen_all_pass && con.ends_with("[S3B_M3B_LINUX_ALL_PASS]")) {
          seen_all_pass = true;
          cyc_all_pass = cycles;
        }

        if (con.ends_with("Kernel panic")) seen_kernel_panic = true;
        if (con.ends_with("Oops:") || con.ends_with("Unable to handle kernel") || con.ends_with("BUG:")) {
          seen_oops = true;
        }
        if (con.ends_with("rcu_sched self-detected stall") || con.ends_with("INFO: rcu_")) {
          seen_rcu_stall = true;
        }
        if (con.ends_with("EXT4-fs error") || con.ends_with("I/O error, dev vda")) {
          seen_ext4_error = true;
        }
        if (con.ends_with("FURSOY_USERSPACE_FAIL") ||
            con.ends_with("[S3B_M3B_LINUX_FAIL]") ||
            con.ends_with("[SMP_TEST_FAIL]") ||
            con.ends_with("S3B_ZICBOZ_FAIL") ||
            con.ends_with("S3B_EXT4_FAIL") ||
            con.ends_with("S3B_UART_RX_FAIL")) {
          seen_userspace_fail = true;
        }
      }

      cycles++;

      bool fatal = seen_kernel_panic || seen_oops || seen_rcu_stall || seen_ext4_error || seen_userspace_fail;
      if (fatal || seen_all_pass) {
        post_event_drain++;
        if (post_event_drain >= 4000) break;
      }

      bool all_wfi = (dut.wfi_sleep_o == ((1u << NUM_HARTS) - 1u));
      if (!all_wfi && (cycles - last_progress_cycle) > WATCHDOG_LIMIT) {
        watchdog_triggered = true;
        std::cerr << "\n[S3B-M3b TB] WATCHDOG triggered at cycle " << cycles << "\n";
        break;
      }

      if ((cycles % 100000ULL) == 0ULL) {
        auto now = std::chrono::steady_clock::now();
        double dt = std::chrono::duration<double>(now - wall_start).count();
        uint64_t tot_c = 0;
        for (int h = 0; h < NUM_HARTS; h++) tot_c += hart_commits[h];
        std::cerr << "[S3B-M3b TB] cyc=" << cycles
                  << " commits=" << tot_c
                  << " hc=[";
        for (int h = 0; h < NUM_HARTS; h++) {
          if (h) std::cerr << ",";
          std::cerr << hart_commits[h];
        }
        std::cerr << "] pc=[";
        for (int h = 0; h < NUM_HARTS; h++) {
          if (h) std::cerr << ",";
          std::cerr << "0x" << std::hex << hart_last_pc[h] << std::dec;
        }
        std::cerr << "] priv=[";
        for (int h = 0; h < NUM_HARTS; h++) {
          if (h) std::cerr << ",";
          std::cerr << unsigned(dut.csr_priv_mode_o[h] & 0x3u);
        }
        std::cerr << "] wfi=0x" << std::hex << unsigned(dut.wfi_sleep_o)
                  << " tmr=0x" << unsigned(dut.diag_irq_timer_o) << std::dec
                  << " blk_rd=" << blk_rd_beats << " blk_wr=" << blk_wr_beats
                  << " rx=" << uart_rx_bytes << "B"
                  << " rate=" << std::fixed << std::setprecision(1) << (dt > 0 ? cycles / dt : 0.0) << " cyc/s"
                  << " uart=" << uart_tx_bytes << "B\n";
      }
    }

    // Persist modified VirtIO-blk backing store image for host-side e2fsck/debugfs verification
    save_disk_image(disk_out_path, disk);

    auto wall_end = std::chrono::steady_clock::now();
    double wall_s = std::chrono::duration<double>(wall_end - wall_start).count();
    uint64_t total_commits = 0;
    bool all_harts_smode = true;
    for (int h = 0; h < NUM_HARTS; h++) {
      total_commits += hart_commits[h];
      if (!hart_seen_smode[h]) all_harts_smode = false;
    }

    bool no_errors = !seen_kernel_panic && !seen_oops && !seen_rcu_stall && !seen_ext4_error &&
                     !seen_userspace_fail && !watchdog_triggered && (blk_errors == 0);
    bool passed = false;
    if (smoke_mode) {
      passed = no_errors && seen_opensbi_banner && seen_opensbi_pmp && seen_sbi_handoff &&
               seen_linux_banner && (cycles >= max_cycles || seen_all_pass);
    } else {
      passed = no_errors && seen_opensbi_banner && seen_opensbi_pmp && seen_sbi_handoff &&
               seen_linux_banner && all_harts_smode && seen_cpuinfo_pass && seen_isa_pass &&
               seen_zicboz_pass && seen_ext4_seed_pass && seen_ext4_write_pass &&
               seen_ext4_persist_pass && seen_uart_rx_echo_pass && seen_affinity_pass &&
               seen_pthreads_pass && seen_fpu_preempt_pass && seen_all_pass;
    }

    double cyc_per_s = (wall_s > 0.0) ? (double(cycles) / wall_s) : 0.0;
    std::cout << "\n{\n"
              << "  \"status\": \"" << (passed ? "pass" : "fail") << "\",\n"
              << "  \"mode\": \"" << (smoke_mode ? "smoke" : "full") << "\",\n"
              << "  \"num_harts\": " << NUM_HARTS << ",\n"
              << "  \"cycles\": " << cycles << ",\n"
              << "  \"wall_sec\": " << std::fixed << std::setprecision(2) << wall_s << ",\n"
              << "  \"cycles_per_sec\": " << std::fixed << std::setprecision(1) << cyc_per_s << ",\n"
              << "  \"total_commits\": " << total_commits << ",\n"
              << "  \"total_ipc\": " << std::fixed << std::setprecision(4)
              << (cycles > 0 ? double(total_commits) / double(cycles) : 0.0) << ",\n"
              << "  \"uart_tx_bytes\": " << uart_tx_bytes << ",\n"
              << "  \"uart_rx_bytes\": " << uart_rx_bytes << ",\n"
              << "  \"uart_rx_backpressure_cycles\": " << uart_rx_backpressure_cycles << ",\n"
              << "  \"uart_irq_rises\": " << uart_irq_rises << ",\n"
              << "  \"blk_rd_beats\": " << blk_rd_beats << ",\n"
              << "  \"blk_wr_beats\": " << blk_wr_beats << ",\n"
              << "  \"blk_flushes\": " << blk_flushes << ",\n"
              << "  \"blk_errors\": " << blk_errors << ",\n"
              << "  \"virtio_irq_rises\": " << virtio_irq_rises << ",\n"
              << "  \"seen_opensbi_banner\": " << (seen_opensbi_banner ? "true" : "false") << ",\n"
              << "  \"cyc_opensbi_banner\": " << cyc_opensbi_banner << ",\n"
              << "  \"seen_opensbi_pmp\": " << (seen_opensbi_pmp ? "true" : "false") << ",\n"
              << "  \"seen_sbi_handoff\": " << (seen_sbi_handoff ? "true" : "false") << ",\n"
              << "  \"cyc_sbi_handoff\": " << cyc_sbi_handoff << ",\n"
              << "  \"seen_linux_banner\": " << (seen_linux_banner ? "true" : "false") << ",\n"
              << "  \"cyc_linux_banner\": " << cyc_linux_banner << ",\n"
              << "  \"seen_virtio_blk\": " << (seen_virtio_blk ? "true" : "false") << ",\n"
              << "  \"seen_smp_brought_up\": " << (seen_smp_brought_up ? "true" : "false") << ",\n"
              << "  \"cyc_smp_brought_up\": " << cyc_smp_brought_up << ",\n"
              << "  \"all_harts_smode\": " << (all_harts_smode ? "true" : "false") << ",\n"
              << "  \"seen_run_init\": " << (seen_run_init ? "true" : "false") << ",\n"
              << "  \"cyc_run_init\": " << cyc_run_init << ",\n"
              << "  \"seen_cpuinfo_pass\": " << (seen_cpuinfo_pass ? "true" : "false") << ",\n"
              << "  \"seen_isa_pass\": " << (seen_isa_pass ? "true" : "false") << ",\n"
              << "  \"seen_zicboz_pass\": " << (seen_zicboz_pass ? "true" : "false") << ",\n"
              << "  \"seen_ext4_seed_pass\": " << (seen_ext4_seed_pass ? "true" : "false") << ",\n"
              << "  \"seen_ext4_write_pass\": " << (seen_ext4_write_pass ? "true" : "false") << ",\n"
              << "  \"seen_ext4_persist_pass\": " << (seen_ext4_persist_pass ? "true" : "false") << ",\n"
              << "  \"seen_uart_rx_ready\": " << (seen_uart_rx_ready ? "true" : "false") << ",\n"
              << "  \"seen_uart_rx_echo_pass\": " << (seen_uart_rx_echo_pass ? "true" : "false") << ",\n"
              << "  \"seen_affinity_pass\": " << (seen_affinity_pass ? "true" : "false") << ",\n"
              << "  \"seen_pthreads_pass\": " << (seen_pthreads_pass ? "true" : "false") << ",\n"
              << "  \"seen_fpu_preempt_pass\": " << (seen_fpu_preempt_pass ? "true" : "false") << ",\n"
              << "  \"seen_all_pass\": " << (seen_all_pass ? "true" : "false") << ",\n"
              << "  \"cyc_all_pass\": " << cyc_all_pass << ",\n"
              << "  \"seen_kernel_panic\": " << (seen_kernel_panic ? "true" : "false") << ",\n"
              << "  \"seen_oops\": " << (seen_oops ? "true" : "false") << ",\n"
              << "  \"seen_rcu_stall\": " << (seen_rcu_stall ? "true" : "false") << ",\n"
              << "  \"seen_ext4_error\": " << (seen_ext4_error ? "true" : "false") << ",\n"
              << "  \"seen_userspace_fail\": " << (seen_userspace_fail ? "true" : "false") << ",\n"
              << "  \"watchdog_triggered\": " << (watchdog_triggered ? "true" : "false") << ",\n"
              << "  \"per_hart_commits\": [";
    for (int h = 0; h < NUM_HARTS; h++) std::cout << (h ? ", " : "") << hart_commits[h];
    std::cout << "],\n  \"per_hart_ipc\": [";
    for (int h = 0; h < NUM_HARTS; h++) {
      std::cout << (h ? ", " : "") << std::fixed << std::setprecision(4)
                << (cycles > 0 ? double(hart_commits[h]) / double(cycles) : 0.0);
    }
    std::cout << "],\n  \"per_hart_smode_commits\": [";
    for (int h = 0; h < NUM_HARTS; h++) std::cout << (h ? ", " : "") << hart_smode_commits[h];
    std::cout << "],\n  \"per_hart_umode_commits\": [";
    for (int h = 0; h < NUM_HARTS; h++) std::cout << (h ? ", " : "") << hart_umode_commits[h];
    std::cout << "]\n}\n";
    return passed ? 0 : 1;
  } catch (const std::exception &e) {
    std::cerr << "[S3B-M3b TB ERROR] " << e.what() << "\n";
    return 1;
  }
}
