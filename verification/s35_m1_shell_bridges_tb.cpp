// =============================================================================
// Fursoy S35-M1 FPGA Shell Bridge Unit Verification Suite
// =============================================================================
// Tests the complete FPGA shell bridge stack independently of CPU execution:
//   1. fursoy_fpga_dram_axi_bridge: async CDC (25 MHz <-> 250 MHz), 0x8000_0000
//      base subtraction, 256 MiB bounds clamping & OOB rejection, dual AW+W
//      backpressure stall handling, 8-tag concurrent read ordering.
//   2. fursoy_fpga_blk_axi_bridge: async CDC, [0x01_0000_0000..0x01_7FFF_FFFF]
//      mapping, EXPLICIT high-bit wrap OOB guard (e.g. sector = 0x1_0000_0000
//      and sector = 0x0040_0000), FLUSH drain, and blk_idle_main_o accuracy.
//   3. fursoy_fpga_axi_xbar_3to1: strict M0 gating on cpu_rst == 1 (blocked when
//      cpu_rst == 0), concurrent M1+M2 arbitration, B/R ID routing, multi-beat M0.
//   4. fursoy_fpga_ocl_uart_ctrl: 16 KiB TX FIFO burst capture + overflow counter
//      verification, 4 KiB RX FIFO push/backpressure, REG_MAGIC/REG_STAT/REG_CTRL.
// =============================================================================

#include <array>
#include <cstdint>
#include <deque>
#include <iostream>
#include <map>
#include <random>
#include <vector>

#include "Vfursoy_fpga_dram_axi_bridge.h"
#include "Vfursoy_fpga_blk_axi_bridge.h"
#include "Vfursoy_fpga_axi_xbar_3to1.h"
#include "Vfursoy_fpga_ocl_uart_ctrl.h"
#include "verilated.h"

static int g_fails = 0;
#define CHECK(cond, msg) do { if (!(cond)) { std::cerr << "[FAIL] " << msg << "\n"; g_fails++; } } while (0)

static void set_wide512(VlWide<16> &dst, uint64_t seed) {
    for (int i = 0; i < 16; i++) dst[i] = static_cast<uint32_t>((seed * 2654435761ULL) ^ (i * 0x9E3779B9U));
}

static bool eq_wide512(const VlWide<16> &a, const VlWide<16> &b) {
    for (int i = 0; i < 16; i++) if (a[i] != b[i]) return false;
    return true;
}

// =============================================================================
// Test 1: fursoy_fpga_dram_axi_bridge
// =============================================================================
static void test_dram_bridge() {
    Vfursoy_fpga_dram_axi_bridge dut;
    std::mt19937_64 rng(0xD2A40001ULL);

    dut.clk_cpu_i = 0; dut.rst_cpu_i = 1;
    dut.clk_main_i = 0; dut.rst_main_i = 1; dut.soft_rst_main_i = 0;
    dut.dram_req_valid_i = 0; dut.dram_req_write_i = 0; dut.dram_req_addr_i = 0;
    dut.dram_req_mid_i = 0; dut.dram_req_tag_i = 0;
    dut.dram_rd_rsp_ready_i = 1;
    dut.m_axi_awready_i = 0; dut.m_axi_wready_i = 0; dut.m_axi_bvalid_i = 0;
    dut.m_axi_bid_i = 0; dut.m_axi_bresp_i = 0;
    dut.m_axi_arready_i = 0; dut.m_axi_rvalid_i = 0; dut.m_axi_rid_i = 0;
    dut.m_axi_rresp_i = 0; dut.m_axi_rlast_i = 1;
    for (int i = 0; i < 16; i++) { dut.dram_req_wdata_i[i] = 0; dut.m_axi_rdata_i[i] = 0; }
    dut.eval();

    std::map<uint64_t, std::array<uint32_t, 16>> mem;
    struct RdPend { uint8_t id; uint64_t addr; int delay; };
    std::deque<RdPend> rd_q;
    std::deque<uint64_t> aw_q;
    std::deque<std::array<uint32_t, 16>> w_q;
    std::deque<int> b_q;

    auto tick = [&](int main_ticks) {
        for (int m = 0; m < main_ticks; m++) {
            // Randomized independent AWREADY / WREADY backpressure!
            dut.m_axi_awready_i = (rng() % 3) != 0;
            dut.m_axi_wready_i  = (rng() % 3) != 0;
            dut.m_axi_arready_i = (rng() % 2) != 0;

            bool r_drive = !rd_q.empty() && rd_q.front().delay <= 0;
            dut.m_axi_rvalid_i = r_drive ? 1 : 0;
            if (r_drive) {
                dut.m_axi_rid_i = rd_q.front().id;
                dut.m_axi_rresp_i = 0;
                dut.m_axi_rlast_i = 1;
                auto it = mem.find(rd_q.front().addr);
                for (int i = 0; i < 16; i++) dut.m_axi_rdata_i[i] = (it != mem.end()) ? it->second[i] : 0;
            }
            bool b_drive = !b_q.empty() && b_q.front() <= 0;
            dut.m_axi_bvalid_i = b_drive ? 1 : 0;
            dut.m_axi_bid_i = 0; dut.m_axi_bresp_i = 0;

            dut.eval();
            bool do_aw = !dut.rst_main_i && dut.m_axi_awvalid_o && dut.m_axi_awready_i;
            uint64_t cap_aw_addr = dut.m_axi_awaddr_o;
            bool do_w  = !dut.rst_main_i && dut.m_axi_wvalid_o && dut.m_axi_wready_i;
            std::array<uint32_t, 16> cap_w_data{};
            if (do_w) for (int i = 0; i < 16; i++) cap_w_data[i] = dut.m_axi_wdata_o[i];
            bool do_ar = !dut.rst_main_i && dut.m_axi_arvalid_o && dut.m_axi_arready_i;
            uint8_t cap_ar_id = static_cast<uint8_t>(dut.m_axi_arid_o);
            uint64_t cap_ar_addr = dut.m_axi_araddr_o;
            bool do_r  = !dut.rst_main_i && r_drive && dut.m_axi_rready_o;
            bool do_b  = !dut.rst_main_i && b_drive && dut.m_axi_bready_o;

            dut.clk_main_i = 1; dut.eval();
            if (!dut.rst_main_i) {
                if (do_aw) {
                    CHECK(cap_aw_addr < 0x10000000ULL, "DRAM M1 AW addr exceeded 256 MiB!");
                    aw_q.push_back(cap_aw_addr);
                }
                if (do_w) {
                    w_q.push_back(cap_w_data);
                }
                while (!aw_q.empty() && !w_q.empty()) {
                    mem[aw_q.front()] = w_q.front();
                    aw_q.pop_front(); w_q.pop_front();
                    b_q.push_back(2 + (rng() % 4));
                }
                if (do_ar) {
                    CHECK(cap_ar_addr < 0x10000000ULL, "DRAM M1 AR addr exceeded 256 MiB!");
                    rd_q.push_back({cap_ar_id, cap_ar_addr, 2 + static_cast<int>(rng() % 5)});
                }
                if (do_r) rd_q.pop_front();
                if (do_b) b_q.pop_front();
                for (auto &e : rd_q) if (e.delay > 0) e.delay--;
                for (auto &d : b_q) if (d > 0) d--;
            }
            dut.clk_main_i = 0; dut.eval();
        }
        dut.clk_cpu_i = 1; dut.eval();
        dut.clk_cpu_i = 0; dut.eval();
    };

    for (int i = 0; i < 12; i++) tick(5);
    dut.rst_main_i = 0;
    for (int i = 0; i < 8; i++) tick(5);
    dut.rst_cpu_i = 0;
    for (int i = 0; i < 8; i++) tick(5);

    // 1A. Write 64 lines & read back with 8 concurrent tags under asymmetric AW/W backpressure
    std::map<uint64_t, std::array<uint32_t, 16>> golden;
    for (int i = 0; i < 64; i++) {
        uint64_t rel_line = (rng() & 0x3FFFFFULL);
        uint64_t cpu_line = (0x80000000ULL >> 6) + rel_line;
        VlWide<16> wd; set_wide512(wd, 0x1000 + i);
        std::array<uint32_t, 16> arr{};
        for (int k = 0; k < 16; k++) { dut.dram_req_wdata_i[k] = wd[k]; arr[k] = wd[k]; }
        dut.dram_req_valid_i = 1; dut.dram_req_write_i = 1;
        dut.dram_req_addr_i = cpu_line;
        dut.eval();
        while (!dut.dram_req_ready_o) tick(5);
        tick(5);
        dut.dram_req_valid_i = 0;
        int wait = 0;
        while (!dut.dram_wr_rsp_valid_o && wait++ < 100) tick(5);
        CHECK(dut.dram_wr_rsp_valid_o, "DRAM write rsp timeout");
        golden[rel_line << 6] = arr;
    }

    // 1B. Pipelined 8-tag reads (draining responses continuously during launch + wait!)
    std::vector<uint64_t> addrs;
    for (auto &kv : golden) addrs.push_back(kv.first);
    for (size_t base = 0; base < addrs.size(); base += 8) {
        size_t batch = std::min<size_t>(8, addrs.size() - base);
        std::map<uint8_t, uint64_t> inflight;
        auto check_rd_rsp = [&]() {
            if (dut.dram_rd_rsp_valid_o) {
                uint8_t tag3 = ((dut.dram_rd_rsp_mid_o & 1) << 2) | (dut.dram_rd_rsp_tag_o & 3);
                CHECK(inflight.count(tag3), "DRAM unexpected rd tag");
                CHECK(dut.dram_rd_rsp_error_o == 0, "DRAM unexpected rd error");
                uint64_t rel = inflight[tag3];
                for (int k = 0; k < 16; k++) CHECK(dut.dram_rd_rsp_data_o[k] == golden[rel][k], "DRAM rd data mismatch");
                inflight.erase(tag3);
            }
        };
        for (size_t j = 0; j < batch; j++) {
            uint64_t rel = addrs[base + j];
            dut.dram_req_valid_i = 1; dut.dram_req_write_i = 0;
            dut.dram_req_addr_i = (0x80000000ULL + rel) >> 6;
            dut.dram_req_mid_i = (j >> 2) & 1;
            dut.dram_req_tag_i = j & 3;
            dut.eval();
            while (!dut.dram_req_ready_o) { check_rd_rsp(); tick(5); }
            inflight[static_cast<uint8_t>(j)] = rel;
            check_rd_rsp();
            tick(5);
        }
        dut.dram_req_valid_i = 0;
        int wait = 0;
        while (!inflight.empty() && wait++ < 200) {
            check_rd_rsp();
            tick(5);
        }
        CHECK(inflight.empty(), "DRAM pipelined reads did not complete");
    }

    // 1C. OOB read & write checks (below 0x8000_0000 and >= 0x9000_0000)
    uint32_t err_before = dut.err_cnt_cpu_o;
    uint64_t oob_addrs[3] = {0x7FFFFFC0ULL >> 6, 0x90000000ULL >> 6, 0x180000000ULL >> 6};
    for (uint64_t oa : oob_addrs) {
        dut.dram_req_valid_i = 1; dut.dram_req_write_i = 0; dut.dram_req_addr_i = oa;
        dut.dram_req_mid_i = 1; dut.dram_req_tag_i = 2;
        tick(5);
        dut.dram_req_valid_i = 0;
        CHECK(dut.dram_rd_rsp_valid_o && dut.dram_rd_rsp_error_o == 1, "DRAM OOB read did not error");
        tick(5);
    }
    CHECK(dut.err_cnt_cpu_o == err_before + 3, "DRAM OOB error counter mismatch");
    for (int i = 0; i < 12; i++) tick(5);
    CHECK(dut.dram_idle_main_o == 1, "DRAM idle should be 1 after all ops drained");
    std::cout << "[UNIT PASS] fursoy_fpga_dram_axi_bridge (64 writes + 8-tag reads + 3 OOB checks + dram_idle)\n";
}

// =============================================================================
// Test 2: fursoy_fpga_blk_axi_bridge (incl. high-bit sector wrap guard & blk_idle)
// =============================================================================
static void test_blk_bridge() {
    Vfursoy_fpga_blk_axi_bridge dut;
    dut.clk_cpu_i = 0; dut.rst_cpu_i = 1;
    dut.clk_main_i = 0; dut.rst_main_i = 1; dut.soft_rst_main_i = 0;
    dut.blk_capacity_sectors_i = 2097152ULL; // 1 GiB
    dut.blk_req_valid_i = 0; dut.blk_req_write_i = 0; dut.blk_req_flush_i = 0;
    dut.blk_req_sector_i = 0; dut.blk_req_beat_i = 0;
    dut.m_axi_awready_i = 1; dut.m_axi_wready_i = 1; dut.m_axi_bvalid_i = 0;
    dut.m_axi_bid_i = 0; dut.m_axi_bresp_i = 0;
    dut.m_axi_arready_i = 1; dut.m_axi_rvalid_i = 0; dut.m_axi_rid_i = 0;
    dut.m_axi_rresp_i = 0; dut.m_axi_rlast_i = 1;
    for (int i = 0; i < 16; i++) { dut.blk_req_wdata_i[i] = 0; dut.m_axi_rdata_i[i] = 0; }
    dut.eval();

    std::map<uint64_t, std::array<uint32_t, 16>> ddr;
    uint64_t last_aw = 0; bool have_aw = false;
    std::array<uint32_t, 16> last_w{}; bool have_w = false;
    bool pend_b = false, pend_r = false;
    uint64_t pend_r_addr = 0;

    auto tick = [&](int n) {
        for (int m = 0; m < n; m++) {
            dut.m_axi_bvalid_i = pend_b ? 1 : 0;
            dut.m_axi_rvalid_i = pend_r ? 1 : 0;
            if (pend_r) {
                auto it = ddr.find(pend_r_addr);
                for (int i = 0; i < 16; i++) dut.m_axi_rdata_i[i] = (it != ddr.end()) ? it->second[i] : 0;
            }
            dut.eval();
            bool do_aw = !dut.rst_main_i && dut.m_axi_awvalid_o && dut.m_axi_awready_i;
            uint64_t cap_aw = dut.m_axi_awaddr_o;
            bool do_w  = !dut.rst_main_i && dut.m_axi_wvalid_o && dut.m_axi_wready_i;
            std::array<uint32_t, 16> cap_w{};
            if (do_w) for (int i = 0; i < 16; i++) cap_w[i] = dut.m_axi_wdata_o[i];
            bool do_b  = !dut.rst_main_i && pend_b && dut.m_axi_bready_o;
            bool do_ar = !dut.rst_main_i && dut.m_axi_arvalid_o && dut.m_axi_arready_i;
            uint64_t cap_ar = dut.m_axi_araddr_o;
            bool do_r  = !dut.rst_main_i && pend_r && dut.m_axi_rready_o;

            dut.clk_main_i = 1; dut.eval();
            if (!dut.rst_main_i) {
                if (do_aw) {
                    CHECK(cap_aw >= 0x100000000ULL && cap_aw < 0x180000000ULL, "BLK AW OOB!");
                    last_aw = cap_aw; have_aw = true;
                }
                if (do_w) {
                    last_w = cap_w; have_w = true;
                }
                if (have_aw && have_w) { ddr[last_aw] = last_w; have_aw = have_w = false; pend_b = true; }
                else if (do_b) pend_b = false;

                if (do_ar) {
                    CHECK(cap_ar >= 0x100000000ULL && cap_ar < 0x180000000ULL, "BLK AR OOB!");
                    pend_r = true; pend_r_addr = cap_ar;
                } else if (do_r) pend_r = false;
            }
            dut.clk_main_i = 0; dut.eval();
        }
        dut.clk_cpu_i = 1; dut.eval();
        dut.clk_cpu_i = 0; dut.eval();
    };

    for (int i = 0; i < 10; i++) tick(5);
    dut.rst_main_i = 0; dut.rst_cpu_i = 0;
    for (int i = 0; i < 10; i++) tick(5);
    CHECK(dut.blk_idle_main_o == 1, "BLK idle should be 1 after reset");

    // 2A. Valid sector write + readback + flush
    VlWide<16> wd; set_wide512(wd, 0xB10C42ULL);
    for (int i = 0; i < 16; i++) dut.blk_req_wdata_i[i] = wd[i];
    dut.blk_req_valid_i = 1; dut.blk_req_write_i = 1; dut.blk_req_flush_i = 0;
    dut.blk_req_sector_i = 12345; dut.blk_req_beat_i = 5;
    tick(5); dut.blk_req_valid_i = 0;
    int wait = 0;
    while (!dut.blk_rsp_valid_o && wait++ < 100) tick(5);
    CHECK(dut.blk_rsp_valid_o && dut.blk_rsp_error_o == 0, "BLK write failed");
    uint64_t exp_addr = 0x100000000ULL + (12345ULL << 9) + (5ULL << 6);
    CHECK(ddr.count(exp_addr) == 1, "BLK DDR address mapping mismatch");
    tick(5);

    // Readback
    dut.blk_req_valid_i = 1; dut.blk_req_write_i = 0; dut.blk_req_flush_i = 0;
    dut.blk_req_sector_i = 12345; dut.blk_req_beat_i = 5;
    tick(5); dut.blk_req_valid_i = 0;
    wait = 0;
    while (!dut.blk_rsp_valid_o && wait++ < 100) tick(5);
    CHECK(dut.blk_rsp_valid_o && dut.blk_rsp_error_o == 0 && eq_wide512(dut.blk_rsp_rdata_o, wd), "BLK readback mismatch");
    tick(5);

    // Flush + idle check
    dut.blk_req_valid_i = 1; dut.blk_req_write_i = 0; dut.blk_req_flush_i = 1;
    tick(5); dut.blk_req_valid_i = 0;
    wait = 0;
    while (!dut.blk_rsp_valid_o && wait++ < 100) tick(5);
    CHECK(dut.blk_rsp_valid_o && dut.blk_rsp_error_o == 0, "BLK flush failed");
    for (int i = 0; i < 8; i++) tick(5);
    CHECK(dut.blk_idle_main_o == 1, "BLK idle should return 1 after flush");

    // 2B. High-bit wrap OOB guard checks (BEFORE << 9!)
    dut.blk_capacity_sectors_i = 0xFFFFFFFFFFFFFFFFULL; // Even if cap is huge, 2 GiB guard MUST catch!
    uint64_t bad_sectors[4] = {0x00400000ULL, 0x0000000100000000ULL, 0x8000000000000001ULL, 0xFFFFFFFFFFFFFFFFULL};
    for (uint64_t bs : bad_sectors) {
        dut.blk_req_valid_i = 1; dut.blk_req_write_i = 1; dut.blk_req_flush_i = 0;
        dut.blk_req_sector_i = bs; dut.blk_req_beat_i = 0;
        tick(5); dut.blk_req_valid_i = 0;
        CHECK(dut.blk_rsp_valid_o && dut.blk_rsp_error_o == 1, "BLK high-bit wrap OOB was NOT rejected!");
        tick(5);
    }
    CHECK(dut.err_cnt_cpu_o == 4, "BLK OOB error count mismatch");
    std::cout << "[UNIT PASS] fursoy_fpga_blk_axi_bridge (RW + flush + blk_idle + 4 high-bit wrap OOB guards)\n";
}

// =============================================================================
// Test 3: fursoy_fpga_axi_xbar_3to1
// =============================================================================
static void test_axi_xbar() {
    Vfursoy_fpga_axi_xbar_3to1 dut;
    dut.clk_i = 0; dut.rst_i = 1; dut.cpu_rst_active_i = 1;
    dut.m0_awvalid_i = 0; dut.m0_wvalid_i = 0; dut.m0_bready_i = 1; dut.m0_arvalid_i = 0; dut.m0_rready_i = 1;
    dut.m1_awvalid_i = 0; dut.m1_wvalid_i = 0; dut.m1_bready_i = 1; dut.m1_arvalid_i = 0; dut.m1_rready_i = 1;
    dut.m2_awvalid_i = 0; dut.m2_wvalid_i = 0; dut.m2_bready_i = 1; dut.m2_arvalid_i = 0; dut.m2_rready_i = 1;
    dut.s_awready_i = 1; dut.s_wready_i = 1; dut.s_bvalid_i = 0; dut.s_arready_i = 1; dut.s_rvalid_i = 0;
    dut.s_bid_i = 0; dut.s_bresp_i = 0; dut.s_rid_i = 0; dut.s_rresp_i = 0; dut.s_rlast_i = 1;
    dut.eval();
    auto step = [&]() { dut.clk_i = 1; dut.eval(); dut.clk_i = 0; dut.eval(); };
    for (int i = 0; i < 4; i++) step();
    dut.rst_i = 0;

    // 3A. M0 permitted when cpu_rst_active_i == 1, M1/M2 blocked
    dut.cpu_rst_active_i = 1;
    dut.m0_arvalid_i = 1; dut.m0_arid_i = 5; dut.m0_araddr_i = 0x12340;
    dut.m1_arvalid_i = 1; dut.m1_arid_i = 3; dut.m1_araddr_i = 0x56780;
    dut.eval();
    CHECK(dut.s_arvalid_o && dut.m0_arready_o && !dut.m1_arready_o && dut.s_arid_o == ((0 << 4) | 5), "Xbar M0 priority during cpu_rst failed");
    step();

    // 3B. M0 strictly blocked when cpu_rst_active_i == 0; M1 & M2 round-robin
    dut.cpu_rst_active_i = 0;
    dut.m0_arvalid_i = 1; dut.m1_arvalid_i = 1; dut.m2_arvalid_i = 1;
    dut.m1_arid_i = 3; dut.m2_arid_i = 7;
    dut.eval();
    CHECK(!dut.m0_arready_o && dut.m1_arready_o && dut.s_arid_o == ((1 << 4) | 3), "Xbar M1 grant failed");
    step();
    dut.eval();
    CHECK(!dut.m0_arready_o && dut.m2_arready_o && dut.s_arid_o == ((2 << 4) | 7), "Xbar M2 RR grant failed");
    step();

    // 3C. R/B ID routing back to M1 and M2
    dut.m0_arvalid_i = 0; dut.m1_arvalid_i = 0; dut.m2_arvalid_i = 0;
    dut.s_rvalid_i = 1; dut.s_rid_i = (2 << 4) | 7;
    dut.eval();
    CHECK(dut.m2_rvalid_o && !dut.m1_rvalid_o && !dut.m0_rvalid_o && dut.m2_rid_o == 7, "Xbar R demux failed");
    dut.s_rvalid_i = 0;
    dut.s_bvalid_i = 1; dut.s_bid_i = (1 << 4) | 2;
    dut.eval();
    CHECK(dut.m1_bvalid_o && !dut.m2_bvalid_o && !dut.m0_bvalid_o && dut.m1_bid_o == 2, "Xbar B demux failed");
    std::cout << "[UNIT PASS] fursoy_fpga_axi_xbar_3to1 (M0 cpu_rst gating + M1/M2 RR + B/R demux)\n";
}

// =============================================================================
// Test 4: fursoy_fpga_ocl_uart_ctrl (16 KiB TX FIFO burst + overflow + RX FIFO)
// =============================================================================
static void test_ocl_uart() {
    Vfursoy_fpga_ocl_uart_ctrl dut;
    dut.clk_main_i = 0; dut.rst_main_i = 1;
    dut.clk_cpu_i = 0; dut.rst_cpu_i = 1;
    dut.mmcm_locked_i = 1; dut.ddr_ready_i = 1; dut.dram_idle_main_i = 1; dut.blk_idle_main_i = 1;
    dut.s_ocl_awvalid_i = 0; dut.s_ocl_wvalid_i = 0; dut.s_ocl_bready_i = 1;
    dut.s_ocl_arvalid_i = 0; dut.s_ocl_rready_i = 1; dut.s_ocl_wstrb_i = 0xF;
    dut.uart_tx_valid_i = 0; dut.uart_tx_data_i = 0; dut.uart_rx_ready_i = 1;
    dut.hart0_mcycle_cpu_i = 0x1122334455667788ULL;
    dut.hart0_minstret_cpu_i = 0xAABBCCDDEEFF0011ULL;
    dut.dram_err_cnt_cpu_i = 0; dut.blk_err_cnt_cpu_i = 0;
    dut.wfi_sleep_cpu_i = 0; dut.retire_exc_cpu_i = 0;
    dut.eval();

    auto tick_main = [&]() { dut.clk_main_i = 1; dut.eval(); dut.clk_main_i = 0; dut.eval(); };
    auto tick_both = [&]() { tick_main(); tick_main(); dut.clk_cpu_i = 1; dut.eval(); dut.clk_cpu_i = 0; dut.eval(); };

    auto ocl_wr = [&](uint32_t addr, uint32_t val) {
        dut.s_ocl_awvalid_i = 1; dut.s_ocl_awaddr_i = addr;
        dut.s_ocl_wvalid_i = 1; dut.s_ocl_wdata_i = val;
        tick_main();
        dut.s_ocl_awvalid_i = 0; dut.s_ocl_wvalid_i = 0;
        while (!dut.s_ocl_bvalid_o) tick_main();
        tick_main();
    };
    auto ocl_rd = [&](uint32_t addr) -> uint32_t {
        dut.s_ocl_arvalid_i = 1; dut.s_ocl_araddr_i = addr;
        tick_main();
        dut.s_ocl_arvalid_i = 0;
        while (!dut.s_ocl_rvalid_o) tick_main();
        uint32_t v = dut.s_ocl_rdata_o;
        tick_main();
        return v;
    };

    for (int i = 0; i < 8; i++) tick_both();
    dut.rst_main_i = 0;
    for (int i = 0; i < 8; i++) tick_both();

    // Verify default cpu_rst == 1, REG_STAT[6] dram_idle wiring, and MAGIC == "FUR5"
    CHECK(ocl_rd(0x34) == 0x46555235U, "OCL REG_MAGIC mismatch");
    CHECK(dut.cpu_rst_main_o == 1, "OCL cpu_rst should default to 1");
    CHECK((ocl_rd(0x04) & (1U << 6)) != 0, "OCL REG_STAT[6] dram_idle should be 1");
    dut.dram_idle_main_i = 0;
    CHECK((ocl_rd(0x04) & (1U << 6)) == 0, "OCL REG_STAT[6] dram_idle should track 0");
    dut.dram_idle_main_i = 1;

    // Skewed OCL AW-before-W (2-cycle skew) and W-before-AW (2-cycle skew) write tests
    {
        // AW-before-W (2 cycles) -> write REG_BLK_CAP_LO (0x14) = 0xCAFE1234
        dut.s_ocl_awvalid_i = 1; dut.s_ocl_awaddr_i = 0x14;
        dut.s_ocl_wvalid_i = 0;  dut.s_ocl_wdata_i = 0;
        tick_main();
        dut.s_ocl_awvalid_i = 0; // AW accepted & held in aw_hold_q
        tick_main();
        tick_main();
        CHECK(dut.s_ocl_bvalid_o == 0, "OCL BVALID fired before W arrived!");
        dut.s_ocl_wvalid_i = 1; dut.s_ocl_wdata_i = 0xCAFE1234U;
        tick_main();
        dut.s_ocl_wvalid_i = 0;
        while (!dut.s_ocl_bvalid_o) tick_main();
        tick_main();
        CHECK(ocl_rd(0x14) == 0xCAFE1234U, "OCL AW-before-W skewed write mismatch");

        // W-before-AW (2 cycles) -> write REG_BLK_CAP_HI (0x18) = 0x5678BEEF
        dut.s_ocl_wvalid_i = 1; dut.s_ocl_wdata_i = 0x5678BEEFU;
        dut.s_ocl_awvalid_i = 0; dut.s_ocl_awaddr_i = 0;
        tick_main();
        dut.s_ocl_wvalid_i = 0; // W accepted & held in w_hold_q
        tick_main();
        tick_main();
        CHECK(dut.s_ocl_bvalid_o == 0, "OCL BVALID fired before AW arrived!");
        dut.s_ocl_awvalid_i = 1; dut.s_ocl_awaddr_i = 0x18;
        tick_main();
        dut.s_ocl_awvalid_i = 0;
        while (!dut.s_ocl_bvalid_o) tick_main();
        tick_main();
        CHECK(ocl_rd(0x18) == 0x5678BEEFU, "OCL W-before-AW skewed write mismatch");
    }

    ocl_wr(0x00, 0x2); // Release cpu_rst (bit 0 = 0, frontend_en = 1)
    CHECK(dut.cpu_rst_main_o == 0, "OCL cpu_rst release failed");
    dut.rst_cpu_i = 0;
    for (int i = 0; i < 10; i++) tick_both();

    // Burst-write 512 bytes from CPU UART TX without draining, then drain and verify exact order + 0 overflows
    for (int i = 0; i < 512; i++) {
        dut.uart_tx_valid_i = 1;
        dut.uart_tx_data_i = static_cast<uint8_t>((i * 7 + 13) & 0xFF);
        dut.clk_cpu_i = 1; dut.eval(); dut.clk_cpu_i = 0; dut.eval();
    }
    dut.uart_tx_valid_i = 0;
    for (int i = 0; i < 16; i++) tick_both();
    for (int i = 0; i < 512; i++) {
        uint32_t r = ocl_rd(0x08);
        CHECK((r & 0x80000000U) != 0, "OCL TX FIFO unexpectedly empty");
        CHECK((r & 0xFFU) == static_cast<uint32_t>((i * 7 + 13) & 0xFF), "OCL TX byte mismatch");
    }
    CHECK((ocl_rd(0x08) & 0x80000000U) == 0, "OCL TX FIFO should be empty after drain");
    CHECK(ocl_rd(0x10) == 0, "OCL TX overflow counter should be 0");

    // Verify RX FIFO push -> CPU receive
    ocl_wr(0x0C, 'A'); ocl_wr(0x0C, 'Z');
    std::vector<uint8_t> rx_got;
    for (int i = 0; i < 40 && rx_got.size() < 2; i++) {
        dut.clk_cpu_i = 1; dut.eval();
        if (dut.uart_rx_valid_o) rx_got.push_back(dut.uart_rx_data_o);
        dut.clk_cpu_i = 0; dut.eval();
        tick_main();
    }
    CHECK(rx_got.size() == 2 && rx_got[0] == 'A' && rx_got[1] == 'Z', "OCL RX FIFO mismatch");

    // Multi-boot soft-reset RX test: push 16 unread bytes in Boot #1, soft-reset
    // cpu_rst = 1 -> 0 (with rst_main_i == 0), verify 0 stale Boot #1 bytes replay in Boot #2!
    {
        dut.uart_rx_ready_i = 0; // Hold unread in u_rx_fifo during Boot #1
        for (int k = 0; k < 16; k++) ocl_wr(0x0C, 0xB0U + k);
        for (int i = 0; i < 8; i++) tick_both();

        // Assert soft CPU reset (rst_main_i stays 0!)
        ocl_wr(0x00, 0x3);
        CHECK(dut.cpu_rst_main_o == 1, "OCL soft cpu_rst assert failed");
        dut.rst_cpu_i = 1;
        for (int i = 0; i < 6; i++) tick_both();
        // Attempt write while cpu_rst == 1 -> MUST be dropped cleanly!
        ocl_wr(0x0C, 0xEEU);
        for (int i = 0; i < 6; i++) tick_both();

        // Release soft CPU reset for Boot #2 with uart_rx_ready_i = 1
        dut.uart_rx_ready_i = 1;
        ocl_wr(0x00, 0x2);
        CHECK(dut.cpu_rst_main_o == 0, "OCL Boot #2 cpu_rst release failed");
        dut.rst_cpu_i = 0;
        int stale_rx = 0;
        for (int i = 0; i < 32; i++) {
            dut.clk_cpu_i = 1; dut.eval();
            if (dut.uart_rx_valid_o) stale_rx++;
            dut.clk_cpu_i = 0; dut.eval();
            tick_main();
        }
        CHECK(stale_rx == 0, "RX_SOFT_RST REGRESSION: stale Boot #1 RX bytes replayed into Boot #2!");
        CHECK((ocl_rd(0x04) & (1U << 7)) == 0, "OCL RX FIFO wr_ready not clean in Boot #2");

        // Push 4 fresh Boot #2 bytes and verify exact order
        const char *b2 = "BOO2";
        for (int k = 0; k < 4; k++) ocl_wr(0x0C, static_cast<uint8_t>(b2[k]));
        std::vector<uint8_t> rx_b2;
        for (int i = 0; i < 64 && rx_b2.size() < 4; i++) {
            dut.clk_cpu_i = 1; dut.eval();
            if (dut.uart_rx_valid_o) rx_b2.push_back(dut.uart_rx_data_o);
            dut.clk_cpu_i = 0; dut.eval();
            tick_main();
        }
        CHECK(rx_b2.size() == 4 && rx_b2[0] == 'B' && rx_b2[1] == 'O' && rx_b2[2] == 'O' && rx_b2[3] == '2',
              "OCL Boot #2 fresh RX bytes mismatch");
    }

    // Deliberately overflow 16 KiB TX FIFO (16384 + 16 bytes) and verify sticky tx_overflow_cnt > 0
    // AND pure clk_main REG_STAT[5] (tx_full_main) == 1!
    for (int i = 0; i < 16400; i++) {
        dut.uart_tx_valid_i = 1; dut.uart_tx_data_i = static_cast<uint8_t>(i & 0xFF);
        dut.clk_cpu_i = 1; dut.eval(); dut.clk_cpu_i = 0; dut.eval();
    }
    dut.uart_tx_valid_i = 0;
    for (int i = 0; i < 20; i++) tick_both();
    CHECK((ocl_rd(0x04) & (1U << 5)) != 0, "TX_FULL: REG_STAT[5] tx_full_main did not assert when >= 16384");
    CHECK(ocl_rd(0x10) >= 16, "OCL TX sticky overflow counter did not increment on >16 KiB burst!");
    std::cout << "[UNIT PASS] fursoy_fpga_ocl_uart_ctrl (16 KiB TX + overflow + RX + multi-boot soft-rst + skewed AW/W)\n";
}

// =============================================================================
// Test 5: Abrupt Mid-Transaction Soft Reset Drain + AXI4 Stability + M0 Unlock + Boot #2
// =============================================================================
static void test_abrupt_soft_reset_drain() {
    Vfursoy_fpga_dram_axi_bridge dram;
    Vfursoy_fpga_blk_axi_bridge  blk;
    Vfursoy_fpga_axi_xbar_3to1   xbar;

    // Zero-init all ports
    dram.clk_cpu_i = 0; dram.rst_cpu_i = 1; dram.clk_main_i = 0; dram.rst_main_i = 1; dram.soft_rst_main_i = 1;
    dram.dram_req_valid_i = 0; dram.dram_req_write_i = 0; dram.dram_req_addr_i = 0;
    dram.dram_req_mid_i = 0; dram.dram_req_tag_i = 0; dram.dram_rd_rsp_ready_i = 1;
    for (int i = 0; i < 16; i++) dram.dram_req_wdata_i[i] = 0;

    blk.clk_cpu_i = 0; blk.rst_cpu_i = 1; blk.clk_main_i = 0; blk.rst_main_i = 1; blk.soft_rst_main_i = 1;
    blk.blk_capacity_sectors_i = 4096;
    blk.blk_req_valid_i = 0; blk.blk_req_write_i = 0; blk.blk_req_flush_i = 0;
    blk.blk_req_sector_i = 0; blk.blk_req_beat_i = 0;
    for (int i = 0; i < 16; i++) blk.blk_req_wdata_i[i] = 0;

    xbar.clk_i = 0; xbar.rst_i = 1; xbar.cpu_rst_active_i = 1;
    xbar.m0_awvalid_i = 0; xbar.m0_awid_i = 0; xbar.m0_awaddr_i = 0; xbar.m0_awlen_i = 0; xbar.m0_awsize_i = 6; xbar.m0_awburst_i = 1;
    xbar.m0_wvalid_i = 0; xbar.m0_wstrb_i = 0xFFFFFFFFFFFFFFFFULL; xbar.m0_wlast_i = 1;
    xbar.m0_bready_i = 1; xbar.m0_arvalid_i = 0; xbar.m0_arid_i = 0; xbar.m0_araddr_i = 0; xbar.m0_arlen_i = 0; xbar.m0_arsize_i = 6; xbar.m0_arburst_i = 1;
    xbar.m0_rready_i = 1;
    for (int i = 0; i < 16; i++) xbar.m0_wdata_i[i] = 0;

    // Simple behavioral single sh_ddr slave with controllable AW/W/AR stalls
    std::map<uint64_t, std::array<uint32_t, 16>> ddr;
    struct AwP { uint8_t id; uint64_t addr; };
    struct RdP { uint8_t id; uint64_t addr; int delay; };
    struct BP  { uint8_t id; int delay; };
    std::deque<AwP> s_aw_q;
    std::deque<RdP> s_rd_q;
    std::deque<BP>  s_b_q;
    bool stall_aw = false, stall_w = false, stall_ar = false;
    bool cpu_rst_main = true;

    auto connect = [&]() {
        bool m0_en = cpu_rst_main && dram.dram_idle_main_o && blk.blk_idle_main_o;
        xbar.cpu_rst_active_i = m0_en ? 1 : 0;

        // M1 (dram) -> xbar
        xbar.m1_awvalid_i = dram.m_axi_awvalid_o; xbar.m1_awid_i = dram.m_axi_awid_o;
        xbar.m1_awaddr_i  = dram.m_axi_awaddr_o;  xbar.m1_awlen_i = dram.m_axi_awlen_o;
        xbar.m1_awsize_i  = dram.m_axi_awsize_o;  xbar.m1_awburst_i = dram.m_axi_awburst_o;
        xbar.m1_wvalid_i  = dram.m_axi_wvalid_o;  xbar.m1_wstrb_i = dram.m_axi_wstrb_o; xbar.m1_wlast_i = dram.m_axi_wlast_o;
        for (int i = 0; i < 16; i++) xbar.m1_wdata_i[i] = dram.m_axi_wdata_o[i];
        xbar.m1_bready_i  = dram.m_axi_bready_o;
        xbar.m1_arvalid_i = dram.m_axi_arvalid_o; xbar.m1_arid_i = dram.m_axi_arid_o;
        xbar.m1_araddr_i  = dram.m_axi_araddr_o;  xbar.m1_arlen_i = dram.m_axi_arlen_o;
        xbar.m1_arsize_i  = dram.m_axi_arsize_o;  xbar.m1_arburst_i = dram.m_axi_arburst_o;
        xbar.m1_rready_i  = dram.m_axi_rready_o;

        // M2 (blk) -> xbar
        xbar.m2_awvalid_i = blk.m_axi_awvalid_o;  xbar.m2_awid_i = blk.m_axi_awid_o;
        xbar.m2_awaddr_i  = blk.m_axi_awaddr_o;   xbar.m2_awlen_i = blk.m_axi_awlen_o;
        xbar.m2_awsize_i  = blk.m_axi_awsize_o;   xbar.m2_awburst_i = blk.m_axi_awburst_o;
        xbar.m2_wvalid_i  = blk.m_axi_wvalid_o;   xbar.m2_wstrb_i = blk.m_axi_wstrb_o; xbar.m2_wlast_i = blk.m_axi_wlast_o;
        for (int i = 0; i < 16; i++) xbar.m2_wdata_i[i] = blk.m_axi_wdata_o[i];
        xbar.m2_bready_i  = blk.m_axi_bready_o;
        xbar.m2_arvalid_i = blk.m_axi_arvalid_o;  xbar.m2_arid_i = blk.m_axi_arid_o;
        xbar.m2_araddr_i  = blk.m_axi_araddr_o;   xbar.m2_arlen_i = blk.m_axi_arlen_o;
        xbar.m2_arsize_i  = blk.m_axi_arsize_o;   xbar.m2_arburst_i = blk.m_axi_arburst_o;
        xbar.m2_rready_i  = blk.m_axi_rready_o;

        // Slave -> xbar
        xbar.s_awready_i = stall_aw ? 0 : 1;
        xbar.s_wready_i  = (stall_w || s_aw_q.empty()) ? 0 : 1;
        xbar.s_arready_i = stall_ar ? 0 : 1;
        bool r_v = !s_rd_q.empty() && s_rd_q.front().delay <= 0;
        xbar.s_rvalid_i = r_v ? 1 : 0;
        xbar.s_rid_i    = r_v ? s_rd_q.front().id : 0;
        xbar.s_rresp_i  = 0; xbar.s_rlast_i = 1;
        if (r_v) {
            auto it = ddr.find(s_rd_q.front().addr);
            for (int i = 0; i < 16; i++) xbar.s_rdata_i[i] = (it != ddr.end()) ? it->second[i] : 0;
        }
        bool b_v = !s_b_q.empty() && s_b_q.front().delay <= 0;
        xbar.s_bvalid_i = b_v ? 1 : 0;
        xbar.s_bid_i    = b_v ? s_b_q.front().id : 0;
        xbar.s_bresp_i  = 0;

        xbar.eval();

        // xbar -> M1/M2 responses & readys
        dram.m_axi_awready_i = xbar.m1_awready_o; dram.m_axi_wready_i = xbar.m1_wready_o;
        dram.m_axi_bvalid_i  = xbar.m1_bvalid_o;  dram.m_axi_bid_i    = xbar.m1_bid_o; dram.m_axi_bresp_i = xbar.m1_bresp_o;
        dram.m_axi_arready_i = xbar.m1_arready_o;
        dram.m_axi_rvalid_i  = xbar.m1_rvalid_o;  dram.m_axi_rid_i    = xbar.m1_rid_o; dram.m_axi_rresp_i = xbar.m1_rresp_o; dram.m_axi_rlast_i = xbar.m1_rlast_o;
        for (int i = 0; i < 16; i++) dram.m_axi_rdata_i[i] = xbar.m1_rdata_o[i];

        blk.m_axi_awready_i  = xbar.m2_awready_o; blk.m_axi_wready_i  = xbar.m2_wready_o;
        blk.m_axi_bvalid_i   = xbar.m2_bvalid_o;  blk.m_axi_bid_i     = xbar.m2_bid_o;  blk.m_axi_bresp_i = xbar.m2_bresp_o;
        blk.m_axi_arready_i  = xbar.m2_arready_o;
        blk.m_axi_rvalid_i   = xbar.m2_rvalid_o;  blk.m_axi_rid_i     = xbar.m2_rid_o;  blk.m_axi_rresp_i = xbar.m2_rresp_o;  blk.m_axi_rlast_i = xbar.m2_rlast_o;
        for (int i = 0; i < 16; i++) blk.m_axi_rdata_i[i] = xbar.m2_rdata_o[i];

        dram.eval(); blk.eval(); xbar.eval();
    };

    auto step_main = [&]() {
        connect();
        bool do_aw = !xbar.rst_i && xbar.s_awvalid_o && xbar.s_awready_i;
        uint8_t c_awid = static_cast<uint8_t>(xbar.s_awid_o); uint64_t c_awaddr = xbar.s_awaddr_o;
        bool do_w  = !xbar.rst_i && xbar.s_wvalid_o && xbar.s_wready_i;
        std::array<uint32_t, 16> c_w{};
        if (do_w) for (int i = 0; i < 16; i++) c_w[i] = xbar.s_wdata_o[i];
        bool do_ar = !xbar.rst_i && xbar.s_arvalid_o && xbar.s_arready_i;
        uint8_t c_arid = static_cast<uint8_t>(xbar.s_arid_o); uint64_t c_araddr = xbar.s_araddr_o;
        bool do_r  = !xbar.rst_i && xbar.s_rvalid_i && xbar.s_rready_o;
        bool do_b  = !xbar.rst_i && xbar.s_bvalid_i && xbar.s_bready_o;

        dram.clk_main_i = 1; blk.clk_main_i = 1; xbar.clk_i = 1;
        dram.eval(); blk.eval(); xbar.eval();
        if (!xbar.rst_i) {
            if (do_aw) s_aw_q.push_back({c_awid, c_awaddr});
            if (do_w && !s_aw_q.empty()) {
                ddr[s_aw_q.front().addr] = c_w;
                s_b_q.push_back({s_aw_q.front().id, 2});
                s_aw_q.pop_front();
            }
            if (do_ar) s_rd_q.push_back({c_arid, c_araddr, 2});
            if (do_r && !s_rd_q.empty()) s_rd_q.pop_front();
            if (do_b && !s_b_q.empty())  s_b_q.pop_front();
            for (auto &e : s_rd_q) if (e.delay > 0) e.delay--;
            for (auto &e : s_b_q)  if (e.delay > 0) e.delay--;
        }
        dram.clk_main_i = 0; blk.clk_main_i = 0; xbar.clk_i = 0;
        connect();
    };

    auto step_cpu = [&]() {
        step_main(); step_main();
        dram.clk_cpu_i = 1; blk.clk_cpu_i = 1; dram.eval(); blk.eval();
        dram.clk_cpu_i = 0; blk.clk_cpu_i = 0; connect();
    };

    // Release hard reset, then release soft reset for Boot #1
    for (int i = 0; i < 6; i++) step_cpu();
    dram.rst_main_i = 0; blk.rst_main_i = 0; xbar.rst_i = 0;
    for (int i = 0; i < 6; i++) step_cpu();
    CHECK(dram.dram_idle_main_o == 1 && blk.blk_idle_main_o == 1, "SOFT_RST_DRAIN: bridges should start idle");

    cpu_rst_main = false;
    dram.soft_rst_main_i = 0; blk.soft_rst_main_i = 0;
    dram.rst_cpu_i = 0;       blk.rst_cpu_i = 0;
    for (int i = 0; i < 6; i++) step_cpu();

    // Stall slave AW/W/AR, then launch M1 write + M1 read + M2 write concurrently!
    stall_aw = true; stall_w = true; stall_ar = true;
    VlWide<16> wd1, wd2; set_wide512(wd1, 0xAAAA1111ULL); set_wide512(wd2, 0xBBBB2222ULL);
    for (int i = 0; i < 16; i++) { dram.dram_req_wdata_i[i] = wd1[i]; blk.blk_req_wdata_i[i] = wd2[i]; }
    dram.dram_req_valid_i = 1; dram.dram_req_write_i = 1; dram.dram_req_addr_i = (0x80001000ULL >> 6);
    blk.blk_req_valid_i   = 1; blk.blk_req_write_i   = 1; blk.blk_req_flush_i = 0; blk.blk_req_sector_i = 7; blk.blk_req_beat_i = 2;
    step_cpu();
    dram.dram_req_valid_i = 1; dram.dram_req_write_i = 0; dram.dram_req_addr_i = (0x80002000ULL >> 6);
    dram.dram_req_mid_i = 1; dram.dram_req_tag_i = 3;
    blk.blk_req_valid_i = 0;
    step_cpu();
    dram.dram_req_valid_i = 0;

    // Wait until BOTH M1 (AW+W+AR) and M2 (AW+W) are actively asserted & stalled on AXI4!
    for (int w = 0; w < 20 && !(dram.m_axi_awvalid_o && dram.m_axi_wvalid_o && dram.m_axi_arvalid_o &&
                                blk.m_axi_awvalid_o  && blk.m_axi_wvalid_o); w++) step_main();
    CHECK(dram.m_axi_awvalid_o && dram.m_axi_wvalid_o && dram.m_axi_arvalid_o, "SOFT_RST_DRAIN: M1 stalled setup failed");
    CHECK(blk.m_axi_awvalid_o  && blk.m_axi_wvalid_o, "SOFT_RST_DRAIN: M2 stalled setup failed");

    // Capture exact AXI4 payloads before abrupt soft reset
    uint64_t m1_aw_a0 = dram.m_axi_awaddr_o, m1_ar_a0 = dram.m_axi_araddr_o, m2_aw_a0 = blk.m_axi_awaddr_o;
    uint8_t  m1_ar_id0 = dram.m_axi_arid_o;
    uint32_t m1_w0 = dram.m_axi_wdata_o[0], m2_w0 = blk.m_axi_wdata_o[0];

    // ABRUPT SOFT RESET MID-STALLED-TRANSACTION (rst_main_i stays 0!)
    cpu_rst_main = true;
    dram.soft_rst_main_i = 1; blk.soft_rst_main_i = 1;
    dram.rst_cpu_i = 1;       blk.rst_cpu_i = 1;

    // Hold slave stalled for 6 cycles: verify AXI4 §A3.2.1 payload stability & M0 still blocked!
    xbar.m0_awvalid_i = 1; xbar.m0_awaddr_i = 0x4000;
    for (int c = 0; c < 6; c++) {
        step_main();
        CHECK(dram.m_axi_awvalid_o && dram.m_axi_awaddr_o == m1_aw_a0, "SOFT_RST_DRAIN AXI4 VIOLATION: M1 AW dropped/mutated during soft reset!");
        CHECK(dram.m_axi_wvalid_o  && dram.m_axi_wdata_o[0] == m1_w0,  "SOFT_RST_DRAIN AXI4 VIOLATION: M1 W dropped/mutated during soft reset!");
        CHECK(dram.m_axi_arvalid_o && dram.m_axi_araddr_o == m1_ar_a0 && dram.m_axi_arid_o == m1_ar_id0, "SOFT_RST_DRAIN AXI4 VIOLATION: M1 AR dropped/mutated!");
        CHECK(blk.m_axi_awvalid_o  && blk.m_axi_awaddr_o == m2_aw_a0,  "SOFT_RST_DRAIN AXI4 VIOLATION: M2 AW dropped/mutated during soft reset!");
        CHECK(blk.m_axi_wvalid_o   && blk.m_axi_wdata_o[0] == m2_w0,   "SOFT_RST_DRAIN AXI4 VIOLATION: M2 W dropped/mutated during soft reset!");
        CHECK(xbar.m0_awready_o == 0, "SOFT_RST_DRAIN: M0 was unlocked BEFORE M1/M2 finished draining!");
    }
    xbar.m0_awvalid_i = 0;

    // Unstall AW & AR first while keeping W stalled for 3 cycles (stressing xbar wq_owner_q!), then unstall W
    stall_aw = false; stall_ar = false;
    for (int c = 0; c < 3; c++) step_main();
    stall_w = false;

    // Drain completely until both bridges report idle (with cpu_rst_ack_main == 1)
    int dw = 0;
    while (!(dram.dram_idle_main_o && blk.blk_idle_main_o) && dw++ < 60) step_cpu();
    CHECK(dram.dram_idle_main_o == 1 && blk.blk_idle_main_o == 1, "SOFT_RST_DRAIN: Bridges failed to drain to idle after abrupt soft reset!");
    CHECK(s_aw_q.empty() && s_rd_q.empty() && s_b_q.empty(), "SOFT_RST_DRAIN: Orphaned sh_ddr transactions after soft reset drain!");

    // Immediately verify M0 PCIS write + read works cleanly through xbar (ZERO wq_owner_q deadlock!)
    VlWide<16> m0_wd; set_wide512(m0_wd, 0x00C0FFEEULL);
    for (int i = 0; i < 16; i++) xbar.m0_wdata_i[i] = m0_wd[i];
    xbar.m0_awvalid_i = 1; xbar.m0_awid_i = 1; xbar.m0_awaddr_i = 0x8000;
    xbar.m0_wvalid_i  = 1;
    bool aw_ok = false, w_ok = false;
    for (int g = 0; g < 16 && (!aw_ok || !w_ok); g++) {
        xbar.m0_awvalid_i = aw_ok ? 0 : 1;
        xbar.m0_wvalid_i  = w_ok  ? 0 : 1;
        connect();
        bool ta = !aw_ok && xbar.m0_awready_o;
        bool tw = !w_ok  && xbar.m0_wready_o;
        step_main();
        if (ta) aw_ok = true;
        if (tw) w_ok  = true;
    }
    xbar.m0_awvalid_i = 0; xbar.m0_wvalid_i = 0;
    CHECK(aw_ok && w_ok, "SOFT_RST_DRAIN DEADLOCK: M0 PCIS write stalled after abrupt soft reset!");
    int bw = 0; while (!xbar.m0_bvalid_o && bw++ < 20) step_main();
    CHECK(xbar.m0_bvalid_o == 1, "SOFT_RST_DRAIN: M0 PCIS BVALID timeout after soft reset!");
    step_main();

    xbar.m0_arvalid_i = 1; xbar.m0_arid_i = 2; xbar.m0_araddr_i = 0x8000;
    int arw = 0; bool ar_ok = false;
    while (!ar_ok && arw++ < 16) { connect(); ar_ok = (xbar.m0_arready_o != 0); step_main(); }
    xbar.m0_arvalid_i = 0;
    CHECK(ar_ok, "SOFT_RST_DRAIN: M0 PCIS AR stalled after soft reset!");
    int rw = 0; while (!xbar.m0_rvalid_o && rw++ < 20) step_main();
    CHECK(xbar.m0_rvalid_o && eq_wide512(xbar.m0_rdata_o, m0_wd), "SOFT_RST_DRAIN: M0 PCIS readback mismatch!");
    step_main();

    // Boot #2: release soft reset, verify ZERO stale responses & fresh M1/M2 read/write work cleanly!
    cpu_rst_main = false;
    dram.soft_rst_main_i = 0; blk.soft_rst_main_i = 0;
    dram.rst_cpu_i = 0;       blk.rst_cpu_i = 0;
    for (int i = 0; i < 8; i++) {
        step_cpu();
        CHECK(!dram.dram_rd_rsp_valid_o && !dram.dram_wr_rsp_valid_o && !blk.blk_rsp_valid_o,
              "SOFT_RST_DRAIN: Stale Boot #1 response leaked into Boot #2!");
    }
    // Boot #2 M1 read of 0x80008000 (written by M0 PCIS!)
    dram.dram_req_valid_i = 1; dram.dram_req_write_i = 0; dram.dram_req_addr_i = (0x80008000ULL >> 6);
    dram.dram_req_mid_i = 0; dram.dram_req_tag_i = 1;
    step_cpu(); dram.dram_req_valid_i = 0;
    int b2w = 0; while (!dram.dram_rd_rsp_valid_o && b2w++ < 40) step_cpu();
    CHECK(dram.dram_rd_rsp_valid_o && !dram.dram_rd_rsp_error_o && eq_wide512(dram.dram_rd_rsp_data_o, m0_wd),
          "SOFT_RST_DRAIN: Boot #2 M1 readback of M0-loaded line failed!");
    // Boot #2 M2 read of sector 7 beat 2 (completed during Boot #1 drain!)
    blk.blk_req_valid_i = 1; blk.blk_req_write_i = 0; blk.blk_req_flush_i = 0; blk.blk_req_sector_i = 7; blk.blk_req_beat_i = 2;
    step_cpu(); blk.blk_req_valid_i = 0;
    b2w = 0; while (!blk.blk_rsp_valid_o && b2w++ < 40) step_cpu();
    CHECK(blk.blk_rsp_valid_o && !blk.blk_rsp_error_o && eq_wide512(blk.blk_rsp_rdata_o, wd2),
          "SOFT_RST_DRAIN: Boot #2 M2 readback failed!");
    std::cout << "[UNIT PASS] abrupt_soft_reset_drain (AXI4 payload stability + M1/M2 drain + M0 PCIS unlock + Boot #2 clean)\n";
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    test_dram_bridge();
    test_blk_bridge();
    test_axi_xbar();
    test_ocl_uart();
    test_abrupt_soft_reset_drain();
    std::cout << "[S35-M1 SHELL BRIDGES] total_fails=" << g_fails << "\n";
    return (g_fails == 0) ? 0 : 1;
}
