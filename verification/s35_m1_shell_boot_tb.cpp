// =============================================================================
// Fursoy Slice-3.5 Milestone S35-M1 Full AWS F2-Compatible FPGA Shell Boot TB
// =============================================================================
// Exercises the COMPLETE fursoy_fpga_soc_shell (NUM_HARTS=2, SMP_COHERENCE_EN=1):
//   - Frozen fursoy_s2_soc + fpga/rtl/fursoy_s3_sram_macros_fpga.sv
//   - Async CDC (clk_main_i <-> clk_cpu_i)
//   - 3-to-1 512-bit AXI4 Interconnect -> single 64 GiB sh_ddr behavioral model
//     * M0: Host PCIS BAR4 load/dump (strictly while cpu_rst == 1; verified
//           blocked when cpu_rst == 0)
//     * M1: SoC DRAM [0x00_0000_0000 .. 0x00_0FFF_FFFF] (256 MiB)
//     * M2: VirtIO-blk [0x01_0000_0000 .. 0x01_7FFF_FFFF] (2 GiB window, 1 GiB image)
//   - BAR0 OCL AXI4-Lite control, 16 KiB TX / 4 KiB RX UART FIFOs, tx_ovf_cnt
//   - Exact quiescence protocol (I35-4): System halted/Power down -> blk_idle == 1
//     -> cpu_rst = 1 -> PCIS M0 readback dump -> host e2fsck -fn & debugfs audit
// =============================================================================

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <deque>
#include <fstream>
#include <iostream>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vfursoy_fpga_soc_shell.h"
#include "verilated.h"

static constexpr uint64_t DRAM_SIZE      = 256ULL * 1024 * 1024;
static constexpr uint64_t BLK_DDR_BASE   = 0x0000000100000000ULL;
static constexpr uint64_t BLK_DDR_END    = 0x0000000180000000ULL;
static constexpr uint64_t KERNEL_OFF     = 0x00200000ULL; // 0x8020_0000 - 0x8000_0000

struct SingleShDdrModel {
    std::vector<uint8_t> dram;
    std::vector<uint8_t> disk;
    std::set<uint64_t>   dirty_disk_lines;

    struct RdPend { uint8_t id; uint64_t addr; uint8_t beats_left; int delay; };
    struct WrPend { uint8_t id; uint64_t addr; uint8_t beats_left; };
    struct BPend  { uint8_t id; int delay; };

    std::deque<RdPend> rd_q;
    std::deque<WrPend> aw_q;
    std::deque<BPend>  b_q;
    uint64_t ddr_rd_beats = 0, ddr_wr_beats = 0;
    uint64_t m1_rd_beats = 0, m1_wr_beats = 0, m2_rd_beats = 0, m2_wr_beats = 0;

    explicit SingleShDdrModel(size_t disk_bytes) : dram(DRAM_SIZE, 0), disk(disk_bytes, 0) {}

    bool read_line(uint64_t addr, uint32_t out[16]) const {
        if (addr + 64 <= DRAM_SIZE) {
            std::memcpy(out, &dram[addr], 64);
            return true;
        }
        if (addr >= BLK_DDR_BASE && addr + 64 <= BLK_DDR_BASE + disk.size()) {
            std::memcpy(out, &disk[addr - BLK_DDR_BASE], 64);
            return true;
        }
        std::memset(out, 0, 64);
        return false;
    }

    bool write_line(uint64_t addr, const uint32_t in[16], uint64_t wstrb, bool track_dirty) {
        uint8_t *dst = nullptr;
        if (addr + 64 <= DRAM_SIZE) {
            dst = &dram[addr];
        } else if (addr >= BLK_DDR_BASE && addr + 64 <= BLK_DDR_BASE + disk.size()) {
            dst = &disk[addr - BLK_DDR_BASE];
            if (track_dirty) dirty_disk_lines.insert(addr);
        } else {
            return false;
        }
        const uint8_t *src = reinterpret_cast<const uint8_t *>(in);
        if (wstrb == 0xFFFFFFFFFFFFFFFFULL) {
            std::memcpy(dst, src, 64);
        } else {
            for (int i = 0; i < 64; i++) {
                if ((wstrb >> i) & 1ULL) dst[i] = src[i];
            }
        }
        return true;
    }

    void drive_outputs(Vfursoy_fpga_soc_shell &dut) {
        dut.m_ddr_arready_i = (rd_q.size() < 16) ? 1 : 0;
        dut.m_ddr_awready_i = (aw_q.size() < 16) ? 1 : 0;
        dut.m_ddr_wready_i  = (!aw_q.empty())    ? 1 : 0;

        bool r_valid = !rd_q.empty() && rd_q.front().delay <= 0;
        dut.m_ddr_rvalid_i = r_valid ? 1 : 0;
        if (r_valid) {
            auto &r = rd_q.front();
            dut.m_ddr_rid_i   = r.id;
            dut.m_ddr_rlast_i = (r.beats_left == 1) ? 1 : 0;
            uint32_t words[16];
            bool ok = read_line(r.addr, words);
            dut.m_ddr_rresp_i = ok ? 0 : 2;
            for (int i = 0; i < 16; i++) dut.m_ddr_rdata_i[i] = words[i];
        } else {
            dut.m_ddr_rid_i = 0; dut.m_ddr_rresp_i = 0; dut.m_ddr_rlast_i = 0;
        }

        bool b_valid = !b_q.empty() && b_q.front().delay <= 0;
        dut.m_ddr_bvalid_i = b_valid ? 1 : 0;
        dut.m_ddr_bid_i    = b_valid ? b_q.front().id : 0;
        dut.m_ddr_bresp_i  = 0;
    }

    struct PreCap {
        bool do_ar = false, do_aw = false, do_w = false, do_r = false, do_b = false;
        uint8_t ar_id = 0, ar_len = 0, aw_id = 0, aw_len = 0;
        uint64_t ar_addr = 0, aw_addr = 0, w_strb = 0;
        uint32_t w_words[16] = {0};
        bool w_last = false;
    } cap;

    void capture_pre_posedge(Vfursoy_fpga_soc_shell &dut) {
        cap = PreCap{};
        if (dut.rst_main_i) return;
        if (dut.m_ddr_arvalid_o && dut.m_ddr_arready_i) {
            cap.do_ar = true;
            cap.ar_id = static_cast<uint8_t>(dut.m_ddr_arid_o);
            cap.ar_addr = dut.m_ddr_araddr_o;
            cap.ar_len = dut.m_ddr_arlen_o;
        }
        if (dut.m_ddr_awvalid_o && dut.m_ddr_awready_i) {
            cap.do_aw = true;
            cap.aw_id = static_cast<uint8_t>(dut.m_ddr_awid_o);
            cap.aw_addr = dut.m_ddr_awaddr_o;
            cap.aw_len = dut.m_ddr_awlen_o;
        }
        if (dut.m_ddr_wvalid_o && dut.m_ddr_wready_i) {
            cap.do_w = true;
            for (int i = 0; i < 16; i++) cap.w_words[i] = dut.m_ddr_wdata_o[i];
            cap.w_strb = dut.m_ddr_wstrb_o;
            cap.w_last = dut.m_ddr_wlast_o != 0;
        }
        if (dut.m_ddr_rvalid_i && dut.m_ddr_rready_o) cap.do_r = true;
        if (dut.m_ddr_bvalid_i && dut.m_ddr_bready_o) cap.do_b = true;
    }

    void apply_post_posedge() {
        if (cap.do_ar) {
            uint8_t mid = (cap.ar_id >> 4) & 3;
            int lat = (mid == 0) ? 1 : 4;
            rd_q.push_back({cap.ar_id, cap.ar_addr, static_cast<uint8_t>(cap.ar_len + 1), lat});
        }
        if (cap.do_aw) {
            aw_q.push_back({cap.aw_id, cap.aw_addr, static_cast<uint8_t>(cap.aw_len + 1)});
        }
        if (cap.do_w && !aw_q.empty()) {
            auto &w = aw_q.front();
            uint8_t mid = (w.id >> 4) & 3;
            write_line(w.addr, cap.w_words, cap.w_strb, (mid == 2));
            ddr_wr_beats++;
            if (mid == 1) m1_wr_beats++;
            else if (mid == 2) m2_wr_beats++;
            w.addr += 64;
            w.beats_left--;
            if (cap.w_last || w.beats_left == 0) {
                b_q.push_back({w.id, (mid == 0) ? 1 : 2});
                aw_q.pop_front();
            }
        }
        if (cap.do_r && !rd_q.empty()) {
            auto &r = rd_q.front();
            uint8_t mid = (r.id >> 4) & 3;
            ddr_rd_beats++;
            if (mid == 1) m1_rd_beats++;
            else if (mid == 2) m2_rd_beats++;
            r.addr += 64;
            r.beats_left--;
            if (r.beats_left == 0) rd_q.pop_front();
        }
        if (cap.do_b && !b_q.empty()) {
            b_q.pop_front();
        }
        for (auto &r : rd_q) if (r.delay > 0) r.delay--;
        for (auto &b : b_q)  if (b.delay > 0) b.delay--;
    }
};

static std::vector<uint8_t> read_file_bytes(const char *path) {
    std::ifstream f(path, std::ios::binary);
    if (!f) throw std::runtime_error(std::string("Cannot open: ") + path);
    return std::vector<uint8_t>((std::istreambuf_iterator<char>(f)), {});
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    if (argc < 5) {
        std::cerr << "Usage: " << argv[0]
                  << " <fw_jump.bin> <kernel_Image> <disk_in.ext4> <disk_out.ext4>"
                  << " [max_cpu_cycles] [console_log] [early_smoke_only=0|1]\n";
        return 1;
    }

    const char *fw_path     = argv[1];
    const char *img_path    = argv[2];
    const char *disk_in_p   = argv[3];
    const char *disk_out_p  = argv[4];
    uint64_t max_cpu_cycles = (argc >= 6) ? std::stoull(argv[5], nullptr, 0) : 120000000ULL;
    const char *log_path    = (argc >= 7 && std::strlen(argv[6]) > 0) ? argv[6] : nullptr;
    bool early_smoke_only   = (argc >= 8) && (std::atoi(argv[7]) != 0);

    try {
        auto fw_bytes  = read_file_bytes(fw_path);
        auto img_bytes = read_file_bytes(img_path);
        std::ifstream df(disk_in_p, std::ios::binary | std::ios::ate);
        if (!df) throw std::runtime_error(std::string("Cannot open disk: ") + disk_in_p);
        size_t disk_size = static_cast<size_t>(df.tellg());
        df.seekg(0);

        SingleShDdrModel ddr(disk_size);
        df.read(reinterpret_cast<char *>(ddr.disk.data()), static_cast<std::streamsize>(disk_size));
        df.close();
        uint64_t disk_sectors = disk_size / 512ULL;

        std::ofstream clog;
        if (log_path) clog.open(log_path, std::ios::out | std::ios::trunc);

        Vfursoy_fpga_soc_shell dut;
        dut.clk_main_i = 0; dut.rst_main_i = 1;
        dut.clk_cpu_i  = 0; dut.mmcm_locked_i = 1; dut.ddr_ready_i = 1;
        dut.s_ocl_awvalid_i = 0; dut.s_ocl_awaddr_i = 0;
        dut.s_ocl_wvalid_i  = 0; dut.s_ocl_wdata_i = 0; dut.s_ocl_wstrb_i = 0xF;
        dut.s_ocl_bready_i  = 1;
        dut.s_ocl_arvalid_i = 0; dut.s_ocl_araddr_i = 0; dut.s_ocl_rready_i = 1;

        dut.s_pcis_awvalid_i = 0; dut.s_pcis_awid_i = 0; dut.s_pcis_awaddr_i = 0;
        dut.s_pcis_awlen_i = 0; dut.s_pcis_awsize_i = 6; dut.s_pcis_awburst_i = 1;
        dut.s_pcis_wvalid_i = 0; dut.s_pcis_wstrb_i = 0xFFFFFFFFFFFFFFFFULL; dut.s_pcis_wlast_i = 1;
        dut.s_pcis_bready_i = 1;
        dut.s_pcis_arvalid_i = 0; dut.s_pcis_arid_i = 0; dut.s_pcis_araddr_i = 0;
        dut.s_pcis_arlen_i = 0; dut.s_pcis_arsize_i = 6; dut.s_pcis_arburst_i = 1;
        dut.s_pcis_rready_i = 1;
        for (int i = 0; i < 16; i++) dut.s_pcis_wdata_i[i] = 0;
        dut.eval();

        // Main clock step (samples pre-posedge AXI state accurately before clk_main rising edge!)
        auto step_main = [&]() {
            ddr.drive_outputs(dut);
            dut.eval();
            ddr.capture_pre_posedge(dut);
            dut.clk_main_i = 1; dut.eval();
            ddr.apply_post_posedge();
            dut.clk_main_i = 0; dut.eval();
        };

        // Combined async step: 2 staggered clk_main ticks per 1 clk_cpu tick (4 evals/CPU cyc).
        // Exact phase ordering:
        //   0 deg: clk_main posedge #1 (clk_cpu=0)
        //  90 deg: clk_cpu  posedge #1 (clk_main=0)  <- completely staggered async CDC edge
        // 180 deg: clk_main posedge #2 (clk_cpu=1)
        // 270 deg: clk_main=0, clk_cpu=0 settle
        bool ddr_primed = false;
        auto step_cpu = [&]() {
            if (!ddr_primed) {
                ddr.drive_outputs(dut);
                dut.eval();
                ddr_primed = true;
            }
            // 0 deg: posedge clk_main #1
            ddr.capture_pre_posedge(dut);
            dut.clk_main_i = 1; dut.clk_cpu_i = 0; dut.eval();
            ddr.apply_post_posedge();
            ddr.drive_outputs(dut);
            // 90 deg: posedge clk_cpu (clk_main=0)
            dut.clk_main_i = 0; dut.clk_cpu_i = 1; dut.eval();
            // 180 deg: posedge clk_main #2 (clk_cpu=1)
            ddr.capture_pre_posedge(dut);
            dut.clk_main_i = 1; dut.clk_cpu_i = 1; dut.eval();
            ddr.apply_post_posedge();
            ddr.drive_outputs(dut);
            // 270 deg: both clocks low & settle
            dut.clk_main_i = 0; dut.clk_cpu_i = 0; dut.eval();
        };

        auto ocl_write = [&](uint32_t addr, uint32_t data) {
            ddr_primed = false;
            dut.s_ocl_awvalid_i = 1; dut.s_ocl_awaddr_i = addr;
            dut.s_ocl_wvalid_i  = 1; dut.s_ocl_wdata_i  = data;
            dut.eval();
            while (!(dut.s_ocl_awready_o && dut.s_ocl_wready_o)) step_main();
            step_main();
            dut.s_ocl_awvalid_i = 0; dut.s_ocl_wvalid_i = 0;
            while (!dut.s_ocl_bvalid_o) step_main();
            step_main();
        };

        auto ocl_read = [&](uint32_t addr) -> uint32_t {
            ddr_primed = false;
            dut.s_ocl_arvalid_i = 1; dut.s_ocl_araddr_i = addr;
            dut.eval();
            while (!dut.s_ocl_arready_o) step_main();
            step_main();
            dut.s_ocl_arvalid_i = 0;
            while (!dut.s_ocl_rvalid_o) step_main();
            uint32_t v = dut.s_ocl_rdata_o;
            step_main();
            return v;
        };

        // Real PCIS M0 512-bit AXI4 single-line write/read through u_axi_xbar -> sh_ddr!
        uint64_t pcis_load_beats = 0, pcis_dump_beats = 0;
        auto pcis_write64 = [&](uint64_t addr, const uint8_t *src, size_t nbytes) {
            uint8_t tmp[64] = {0};
            std::memcpy(tmp, src, std::min<size_t>(64, nbytes));
            uint32_t words[16];
            std::memcpy(words, tmp, 64);
            dut.s_pcis_awid_i = 1; dut.s_pcis_awaddr_i = addr;
            dut.s_pcis_awlen_i = 0; dut.s_pcis_awsize_i = 6; dut.s_pcis_awburst_i = 1;
            dut.s_pcis_wlast_i = 1; dut.s_pcis_wstrb_i = 0xFFFFFFFFFFFFFFFFULL;
            for (int i = 0; i < 16; i++) dut.s_pcis_wdata_i[i] = words[i];
            bool aw_done = false, w_done = false;
            int guard = 0;
            while ((!aw_done || !w_done) && guard++ < 64) {
                dut.s_pcis_awvalid_i = aw_done ? 0 : 1;
                dut.s_pcis_wvalid_i  = w_done  ? 0 : 1;
                ddr.drive_outputs(dut);
                dut.eval();
                bool take_aw = !aw_done && dut.s_pcis_awready_o;
                bool take_w  = !w_done  && dut.s_pcis_wready_o;
                ddr.capture_pre_posedge(dut);
                dut.clk_main_i = 1; dut.eval();
                ddr.apply_post_posedge();
                dut.clk_main_i = 0; dut.eval();
                if (take_aw) aw_done = true;
                if (take_w)  w_done  = true;
            }
            dut.s_pcis_awvalid_i = 0; dut.s_pcis_wvalid_i = 0;
            if (!aw_done || !w_done) throw std::runtime_error("PCIS M0 write stalled unexpectedly!");
            guard = 0;
            while (!dut.s_pcis_bvalid_o && guard++ < 64) step_main();
            if (!dut.s_pcis_bvalid_o) throw std::runtime_error("PCIS M0 BVALID timeout!");
            step_main();
            pcis_load_beats++;
        };

        auto pcis_read64 = [&](uint64_t addr, uint8_t dst[64]) {
            dut.s_pcis_arvalid_i = 1; dut.s_pcis_arid_i = 2; dut.s_pcis_araddr_i = addr;
            dut.s_pcis_arlen_i = 0; dut.s_pcis_arsize_i = 6; dut.s_pcis_arburst_i = 1;
            int guard = 0;
            bool ar_done = false;
            while (!ar_done && guard++ < 64) {
                ddr.drive_outputs(dut);
                dut.eval();
                bool take_ar = dut.s_pcis_arready_o != 0;
                ddr.capture_pre_posedge(dut);
                dut.clk_main_i = 1; dut.eval();
                ddr.apply_post_posedge();
                dut.clk_main_i = 0; dut.eval();
                if (take_ar) ar_done = true;
            }
            dut.s_pcis_arvalid_i = 0;
            if (!ar_done) throw std::runtime_error("PCIS M0 ARREADY timeout!");
            guard = 0;
            while (!dut.s_pcis_rvalid_o && guard++ < 64) step_main();
            if (!dut.s_pcis_rvalid_o) throw std::runtime_error("PCIS M0 RVALID timeout!");
            uint32_t words[16];
            for (int i = 0; i < 16; i++) words[i] = dut.s_pcis_rdata_o[i];
            std::memcpy(dst, words, 64);
            step_main();
            pcis_dump_beats++;
        };

        // 1. Reset release for shell (CPU stays held in reset because REG_CTRL[0] defaults to 1!)
        for (int i = 0; i < 10; i++) step_cpu();
        dut.rst_main_i = 0;
        for (int i = 0; i < 10; i++) step_cpu();

        uint32_t magic = ocl_read(0x34);
        if (magic != 0x46555235U) throw std::runtime_error("OCL REG_MAGIC mismatch!");
        uint32_t stat0 = ocl_read(0x04);
        if ((stat0 & 1U) == 0) throw std::runtime_error("CPU should be held in reset by default!");
        if ((stat0 & (1U << 3)) == 0 || (stat0 & (1U << 6)) == 0) {
            throw std::runtime_error("Both blk_idle (bit 3) and dram_idle (bit 6) must be 1 at boot!");
        }

        // Configure VirtIO-blk capacity via OCL while cpu_rst == 1
        ocl_write(0x14, static_cast<uint32_t>(disk_sectors & 0xFFFFFFFFULL));
        ocl_write(0x18, static_cast<uint32_t>(disk_sectors >> 32));
        for (int i = 0; i < 6; i++) step_cpu(); // latch blk_cap_cpu_q while rst_cpu == 1

        // 2. Load 100% of OpenSBI fw_jump.bin + 100% of Linux Image + ext4 superblock/first 64 KiB
        //    STRICTLY via real M0 PCIS 512-bit AXI4 transactions while cpu_rst == 1!
        std::cerr << "[S35-M1 SHELL TB] Loading fw_jump (" << fw_bytes.size()
                  << "B) + Linux Image (" << img_bytes.size()
                  << "B) + ext4 header (64 KiB) via M0 PCIS while cpu_rst=1...\n";
        for (size_t off = 0; off < fw_bytes.size(); off += 64) {
            pcis_write64(off, &fw_bytes[off], fw_bytes.size() - off);
        }
        for (size_t off = 0; off < img_bytes.size(); off += 64) {
            pcis_write64(KERNEL_OFF + off, &img_bytes[off], img_bytes.size() - off);
        }
        for (size_t off = 0; off < 65536; off += 64) {
            pcis_write64(BLK_DDR_BASE + off, &ddr.disk[off], 64);
        }
        std::cerr << "[S35-M1 SHELL TB] PCIS M0 load complete (" << pcis_load_beats
                  << " 64B beats). Releasing cpu_rst=0 via OCL REG_CTRL...\n";

        // 3. Release CPU reset via OCL REG_CTRL = 0x2 (bit0=0 release, bit1=1 frontend_en)
        ocl_write(0x00, 0x2U);
        for (int i = 0; i < 8; i++) step_cpu();

        // Verify M0 PCIS is strictly blocked while cpu_rst == 0!
        dut.s_pcis_arvalid_i = 1; dut.s_pcis_araddr_i = 0;
        dut.eval();
        bool m0_blocked_when_running = (dut.s_pcis_arready_o == 0);
        dut.s_pcis_arvalid_i = 0;
        if (!m0_blocked_when_running) {
            throw std::runtime_error("SECURITY BUG: PCIS M0 was NOT blocked when cpu_rst == 0!");
        }

        // 4. Execute boot loop draining 16 KiB OCL UART TX FIFO & injecting OCL RX payload
        std::string full_console;
        std::deque<uint8_t> rx_queue;
        bool rx_injected = false;
        bool saw_opensbi = false, saw_linux = false, saw_all_pass = false, saw_halted = false;
        uint64_t cpu_cyc = 0;
        const auto t_start = std::chrono::steady_clock::now();

        for (; cpu_cyc < max_cpu_cycles; cpu_cyc++) {
            step_cpu();

            // Periodically poll OCL UART TX FIFO & push RX bytes (every 256 CPU cycles; TX FIFO is 16 KiB)
            if ((cpu_cyc & 255ULL) == 0) {
                for (int burst = 0; burst < 64; burst++) {
                    uint32_t r = ocl_read(0x08);
                    if ((r & 0x80000000U) == 0) break;
                    char c = static_cast<char>(r & 0xFFU);
                    full_console.push_back(c);
                    std::cout << c;
                    if (clog.is_open()) clog << c;
                }
                std::cout.flush();
                if (clog.is_open()) clog.flush();

                if (!rx_injected && full_console.find("[UART_RX_READY]") != std::string::npos) {
                    rx_injected = true;
                    const char *msg = "FURSOY_S35_OCL_RX_OK\n";
                    for (const char *p = msg; *p; p++) rx_queue.push_back(static_cast<uint8_t>(*p));
                }
                if (!rx_queue.empty()) {
                    uint32_t st = ocl_read(0x04);
                    if ((st & (1U << 7)) == 0) { // rx_fifo_full_main (REG_STAT bit 7)
                        ocl_write(0x0C, rx_queue.front());
                        rx_queue.pop_front();
                    }
                }

                if (!saw_opensbi && full_console.find("OpenSBI v1.5.1") != std::string::npos) {
                    saw_opensbi = true;
                }
                if (!saw_linux && full_console.find("Linux version 6.6.50") != std::string::npos) {
                    saw_linux = true;
                    if (early_smoke_only) break;
                }
                if (!saw_all_pass && full_console.find("[S35_M1_ALPINE_SMOKE_ALL_PASS]") != std::string::npos) {
                    saw_all_pass = true;
                }
                if (saw_all_pass &&
                    (full_console.find("reboot: Power down") != std::string::npos ||
                     full_console.find("System halted") != std::string::npos)) {
                    saw_halted = true;
                    break;
                }
            }

            if (cpu_cyc > 0 && (cpu_cyc % 1000000ULL) == 0) {
                double el = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count();
                std::cerr << "\n[S35-M1 PROGRESS] cpu_cyc=" << cpu_cyc
                          << " (" << (cpu_cyc / std::max(el, 0.001)) << " cyc/s)"
                          << " hart0_instret=" << dut.diag_hart0_minstret_o
                          << " m1_rd=" << ddr.m1_rd_beats << " m2_rd=" << ddr.m2_rd_beats
                          << " m2_wr=" << ddr.m2_wr_beats << "\n" << std::flush;
            }
        }

        // Drain any trailing UART TX bytes
        for (int i = 0; i < 64; i++) step_cpu();
        for (int burst = 0; burst < 2048; burst++) {
            uint32_t r = ocl_read(0x08);
            if ((r & 0x80000000U) == 0) break;
            char c = static_cast<char>(r & 0xFFU);
            full_console.push_back(c);
            std::cout << c;
            if (clog.is_open()) clog << c;
        }
        std::cout.flush();
        if (clog.is_open()) clog.flush();

        // 5. Cache-Quiescence Protocol (I35-4): wait REG_STAT.blk_idle==1 && dram_idle==1 -> assert cpu_rst=1 -> PCIS dump!
        uint32_t blk_idle_ok = 0, dram_idle_ok = 0;
        for (int w = 0; w < 200; w++) {
            uint32_t st = ocl_read(0x04);
            if (((st & (1U << 3)) != 0) && ((st & (1U << 6)) != 0)) {
                blk_idle_ok = 1;
                dram_idle_ok = 1;
                break;
            }
            step_cpu();
        }
        uint32_t tx_ovf_cnt   = ocl_read(0x10);
        uint32_t dram_err_cnt = ocl_read(0x1C);
        uint32_t blk_err_cnt  = ocl_read(0x20);
        uint64_t ocl_mcycle   = uint64_t(ocl_read(0x24)) | (uint64_t(ocl_read(0x28)) << 32);
        uint64_t ocl_minstret = uint64_t(ocl_read(0x2C)) | (uint64_t(ocl_read(0x30)) << 32);

        // Assert cpu_rst = 1 via OCL and confirm both dram_idle & blk_idle remain 1 before PCIS M0 disk dump
        ocl_write(0x00, 0x3U);
        for (int i = 0; i < 16; i++) step_cpu();
        uint32_t st_post = ocl_read(0x04);
        if (((st_post & (1U << 3)) == 0) || ((st_post & (1U << 6)) == 0)) {
            blk_idle_ok = 0; dram_idle_ok = 0;
        }

        // Dump all dirty VirtIO-blk 64B lines + ext4 superblock strictly through real PCIS M0 AXI4 reads!
        std::vector<uint8_t> dumped_disk = ddr.disk;
        if (!early_smoke_only) {
            std::set<uint64_t> to_dump = ddr.dirty_disk_lines;
            for (uint64_t off = 0; off < 4096; off += 64) to_dump.insert(BLK_DDR_BASE + off);
            for (uint64_t addr : to_dump) {
                uint8_t line[64];
                pcis_read64(addr, line);
                uint64_t off = addr - BLK_DDR_BASE;
                if (off + 64 <= dumped_disk.size()) {
                    std::memcpy(&dumped_disk[off], line, 64);
                }
            }
            std::ofstream dof(disk_out_p, std::ios::binary | std::ios::trunc);
            if (!dof) throw std::runtime_error(std::string("Cannot write disk_out: ") + disk_out_p);
            dof.write(reinterpret_cast<const char *>(dumped_disk.data()), static_cast<std::streamsize>(dumped_disk.size()));
            dof.close();
        }

        double elapsed_s = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count();
        bool ok = early_smoke_only
            ? (saw_opensbi && saw_linux && tx_ovf_cnt == 0 && dram_err_cnt == 0 && blk_err_cnt == 0)
            : (saw_opensbi && saw_linux && saw_all_pass && saw_halted && blk_idle_ok == 1 && dram_idle_ok == 1 &&
               tx_ovf_cnt == 0 && dram_err_cnt == 0 && blk_err_cnt == 0 && m0_blocked_when_running);

        std::cerr << "\n[S35_M1_SHELL_SUMMARY] pass=" << (ok ? 1 : 0)
                  << " early_smoke=" << (early_smoke_only ? 1 : 0)
                  << " cpu_cycles=" << cpu_cyc
                  << " elapsed_s=" << elapsed_s
                  << " hart0_mcycle=" << ocl_mcycle
                  << " hart0_minstret=" << ocl_minstret
                  << " m0_blocked_running=" << (m0_blocked_when_running ? 1 : 0)
                  << " pcis_load_beats=" << pcis_load_beats
                  << " pcis_dump_beats=" << pcis_dump_beats
                  << " m1_rd=" << ddr.m1_rd_beats << " m1_wr=" << ddr.m1_wr_beats
                  << " m2_rd=" << ddr.m2_rd_beats << " m2_wr=" << ddr.m2_wr_beats
                  << " dram_idle=" << dram_idle_ok
                  << " blk_idle=" << blk_idle_ok
                  << " tx_ovf=" << tx_ovf_cnt
                  << " dram_err=" << dram_err_cnt
                  << " blk_err=" << blk_err_cnt
                  << " saw_opensbi=" << (saw_opensbi ? 1 : 0)
                  << " saw_linux=" << (saw_linux ? 1 : 0)
                  << " saw_all_pass=" << (saw_all_pass ? 1 : 0)
                  << " saw_halted=" << (saw_halted ? 1 : 0) << "\n";
        return ok ? 0 : 2;
    } catch (const std::exception &e) {
        std::cerr << "[S35-M1 SHELL TB FATAL] " << e.what() << "\n";
        return 1;
    }
}
