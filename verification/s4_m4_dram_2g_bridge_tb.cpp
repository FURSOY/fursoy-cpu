// =============================================================================
// Fursoy S4-M4 2 GiB FPGA DRAM AXI4 CDC Bridge Standalone Verification TB
// =============================================================================
// Exercises fursoy_fpga_dram_axi_bridge at CPU_DRAM_SIZE = 2 GiB
// ([0x8000_0000 .. 0xFFFF_FFFF] -> sh_ddr [0x0000_0000 .. 0x7FFF_FFFF]):
//   - Directed boundary bursts at 0x8000_0000, 0x8FFF_FFC0, 0x9000_0000,
//     0xC000_0000, 0xE000_0000, 0xFFFF_FFC0 (top 64B line of 2 GiB).
//   - 64 randomized 25-bit line writes + 8-tag pipelined reads under
//     asymmetric AWREADY/WREADY/ARREADY backpressure (REG_DRAM_ERR == 0).
//   - OOB reads & writes at 0x7FFF_FFC0, 0x1_0000_0000, 0x1_8000_0000 ->
//     error == 1, err_cnt_cpu_o increments, zero AXI4 bus leaks.
// =============================================================================

#include <algorithm>
#include <array>
#include <cstdint>
#include <deque>
#include <iostream>
#include <map>
#include <random>
#include <vector>

#include "Vfursoy_fpga_dram_axi_bridge.h"
#include "verilated.h"

static int g_fails = 0;
#define CHECK(cond, msg) do { if (!(cond)) { std::cerr << "[FAIL] " << msg << "\n"; g_fails++; } } while (0)

static void set_wide512(VlWide<16> &dst, uint64_t seed) {
    for (int i = 0; i < 16; i++) {
        dst[i] = static_cast<uint32_t>((seed * 2654435761ULL) ^ (uint64_t(i) * 0x9E3779B9ULL));
    }
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    Vfursoy_fpga_dram_axi_bridge dut;
    std::mt19937_64 rng(0x544D3432ULL);

    static constexpr uint64_t kDramBase = 0x80000000ULL;
    static constexpr uint64_t kDramSize = 0x80000000ULL; // 2 GiB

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
    uint64_t axi_aw_cnt = 0, axi_ar_cnt = 0;

    auto tick = [&](int main_ticks) {
        for (int m = 0; m < main_ticks; m++) {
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
                    axi_aw_cnt++;
                    CHECK(cap_aw_addr < kDramSize, "DRAM M1 AW addr exceeded 2 GiB!");
                    CHECK((cap_aw_addr & 63ULL) == 0, "DRAM M1 AW addr not 64B aligned!");
                    aw_q.push_back(cap_aw_addr);
                }
                if (do_w) {
                    w_q.push_back(cap_w_data);
                }
                while (!aw_q.empty() && !w_q.empty()) {
                    mem[aw_q.front()] = w_q.front();
                    aw_q.pop_front(); w_q.pop_front();
                    b_q.push_back(2 + static_cast<int>(rng() % 4));
                }
                if (do_ar) {
                    axi_ar_cnt++;
                    CHECK(cap_ar_addr < kDramSize, "DRAM M1 AR addr exceeded 2 GiB!");
                    CHECK((cap_ar_addr & 63ULL) == 0, "DRAM M1 AR addr not 64B aligned!");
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

    // 1. Directed boundary lines + 64 randomized 25-bit lines across full 2 GiB
    std::vector<uint64_t> test_cpu_addrs = {
        0x80000000ULL, // base -> 0x0000_0000
        0x8FFFFFC0ULL, // old 256 MiB top -> 0x0FFF_FFC0
        0x90000000ULL, // past old 256 MiB -> 0x1000_0000
        0xC0000000ULL, // 1 GiB -> 0x4000_0000
        0xE0000000ULL, // 1.5 GiB -> 0x6000_0000
        0xFFFF0000ULL, // near top -> 0x7FFF_0000
        0xFFFFFFC0ULL  // top 64B line of 2 GiB -> 0x7FFF_FFC0
    };
    for (int i = 0; i < 64; i++) {
        uint64_t rel_line = rng() & 0x1FFFFFFULL; // full 25-bit line index (2 GiB)
        test_cpu_addrs.push_back(kDramBase + (rel_line << 6));
    }

    std::map<uint64_t, std::array<uint32_t, 16>> golden;
    for (size_t i = 0; i < test_cpu_addrs.size(); i++) {
        uint64_t cpu_pa = test_cpu_addrs[i];
        uint64_t expected_axi = cpu_pa - kDramBase;
        VlWide<16> wd; set_wide512(wd, 0xA000 + i);
        std::array<uint32_t, 16> arr{};
        for (int k = 0; k < 16; k++) { dut.dram_req_wdata_i[k] = wd[k]; arr[k] = wd[k]; }

        dut.dram_req_valid_i = 1; dut.dram_req_write_i = 1;
        dut.dram_req_addr_i = cpu_pa >> 6;
        dut.eval();
        while (!dut.dram_req_ready_o) tick(5);
        tick(5);
        dut.dram_req_valid_i = 0;
        int wait = 0;
        while (!dut.dram_wr_rsp_valid_o && wait++ < 120) tick(5);
        CHECK(dut.dram_wr_rsp_valid_o, "2 GiB DRAM write rsp timeout");
        CHECK(mem.count(expected_axi) == 1, "AXI write did not land at exact (cpu_pa - 0x8000_0000) offset!");
        golden[expected_axi] = arr;
    }

    // 2. Pipelined 8-tag reads across all written 2 GiB addresses
    std::vector<uint64_t> addrs;
    for (auto &kv : golden) addrs.push_back(kv.first);
    for (size_t base = 0; base < addrs.size(); base += 8) {
        size_t batch = std::min<size_t>(8, addrs.size() - base);
        std::map<uint8_t, uint64_t> inflight;
        auto check_rd_rsp = [&]() {
            if (dut.dram_rd_rsp_valid_o) {
                uint8_t tag3 = ((dut.dram_rd_rsp_mid_o & 1) << 2) | (dut.dram_rd_rsp_tag_o & 3);
                CHECK(inflight.count(tag3), "2 GiB DRAM unexpected rd tag");
                CHECK(dut.dram_rd_rsp_error_o == 0, "2 GiB DRAM unexpected rd error");
                uint64_t rel = inflight[tag3];
                for (int k = 0; k < 16; k++) {
                    CHECK(dut.dram_rd_rsp_data_o[k] == golden[rel][k], "2 GiB DRAM rd data mismatch");
                }
                inflight.erase(tag3);
            }
        };
        for (size_t j = 0; j < batch; j++) {
            uint64_t rel = addrs[base + j];
            dut.dram_req_valid_i = 1; dut.dram_req_write_i = 0;
            dut.dram_req_addr_i = (kDramBase + rel) >> 6;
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
        while (!inflight.empty() && wait++ < 250) {
            check_rd_rsp();
            tick(5);
        }
        CHECK(inflight.empty(), "2 GiB DRAM pipelined reads did not complete");
    }
    CHECK(dut.err_cnt_cpu_o == 0, "err_cnt_cpu_o non-zero after valid 2 GiB traffic");

    // 3. OOB read & write checks (0x7FFF_FFC0, 0x1_0000_0000, 0x1_8000_0000) -> ZERO AXI leaks!
    uint64_t aw_before = axi_aw_cnt;
    uint64_t ar_before = axi_ar_cnt;
    uint64_t oob_addrs[3] = {0x7FFFFFC0ULL >> 6, 0x100000000ULL >> 6, 0x180000000ULL >> 6};
    for (uint64_t oa : oob_addrs) {
        // OOB Read
        dut.dram_req_valid_i = 1; dut.dram_req_write_i = 0; dut.dram_req_addr_i = oa;
        dut.dram_req_mid_i = 1; dut.dram_req_tag_i = 2;
        tick(5);
        dut.dram_req_valid_i = 0;
        CHECK(dut.dram_rd_rsp_valid_o && dut.dram_rd_rsp_error_o == 1, "2 GiB DRAM OOB read did not error");
        tick(5);
        // OOB Write
        dut.dram_req_valid_i = 1; dut.dram_req_write_i = 1; dut.dram_req_addr_i = oa;
        tick(5);
        dut.dram_req_valid_i = 0;
        CHECK(dut.dram_wr_rsp_valid_o == 1, "2 GiB DRAM OOB write did not ack");
        tick(5);
    }
    CHECK(dut.err_cnt_cpu_o == 6, "2 GiB DRAM OOB error counter mismatch (expected 6)");
    CHECK(axi_aw_cnt == aw_before && axi_ar_cnt == ar_before, "OOB request leaked onto AXI4 bus!");

    for (int i = 0; i < 16; i++) tick(5);
    CHECK(dut.dram_idle_main_o == 1, "dram_idle_main_o should be 1 after all ops drained");

    if (g_fails != 0) {
        std::cerr << "[FAIL] s4_m4_dram_2g_bridge_tb failed with " << g_fails << " errors\n";
        return 1;
    }
    std::cout << "[S4_M4_BRIDGE_2G_PASS] directed=7 rand=64 oob_rd=3 oob_wr=3 err_cnt="
              << dut.err_cnt_cpu_o << " axi_aw=" << axi_aw_cnt << " axi_ar=" << axi_ar_cnt
              << " dram_idle=" << int(dut.dram_idle_main_o) << "\n";
    return 0;
}
