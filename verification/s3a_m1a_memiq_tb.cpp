// =============================================================================
// Fursoy Slice-3A (S3A-M1a): Standalone fursoy_s1_mem_iq (32-Entry Dual-Port
// Age-Matrix + Decoupled free_count) Unit Verification TB
// =============================================================================

#include <cassert>
#include <cstdint>
#include <iostream>
#include <memory>
#include <random>
#include <vector>

#include "Vfursoy_s1_mem_iq.h"
#include "verilated.h"

constexpr uint8_t UOP_LOAD  = 9;
constexpr uint8_t UOP_STORE = 10;
constexpr uint8_t UOP_AMO   = 11;
constexpr uint8_t UOP_FENCE = 12;

inline uint8_t calc_rob_dist(uint8_t idx, uint8_t head) {
    return (idx >= head) ? (idx - head) : ((128 - head) + idx);
}

struct GoldenMemEntry {
    bool     valid = false;
    uint64_t alloc_seq = 0;
    uint8_t  uop_class = 0;
    uint8_t  rob_idx = 0;
    uint8_t  prs1 = 0;
    bool     prs1_ready = false;
};

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    auto dut = std::make_unique<Vfursoy_s1_mem_iq>();

    auto step = [&]() {
        dut->clk_i = 1; dut->eval();
        dut->clk_i = 0; dut->eval();
    };
    auto reset = [&]() {
        dut->rst_i = 1; dut->flush_valid_i = 0; dut->recover_valid_i = 0;
        dut->rename_ack_i = 0; dut->uop0_valid_i = 0; dut->uop1_valid_i = 0;
        dut->wb0_valid_i = 0; dut->wb1_valid_i = 0; dut->wb2_valid_i = 0; dut->wb3_valid_i = 0;
        dut->port2_busy_i = 0; dut->port3_busy_i = 0; dut->rob_head_i = 0;
        for (int i = 0; i < 4; i++) step();
        dut->rst_i = 0; dut->eval();
    };

    const std::vector<uint64_t> seeds = {42, 20260920, 20261009};
    for (uint64_t seed : seeds) {
        reset();
        std::mt19937_64 rng(seed);
        GoldenMemEntry g[32]{};
        uint8_t rob_head = 0, rob_tail = 0;
        uint64_t seq = 1, allocs = 0, issues = 0;

        auto rob_occ = [&]() -> int { return calc_rob_dist(rob_tail, rob_head); };

        for (uint64_t cyc = 0; cyc < 150000 && (allocs < 25000 || issues < 25000); cyc++) {
            if (rob_occ() > 0 && (rng() % 3 == 0)) {
                bool head_in_iq = false;
                for (int i = 0; i < 32; i++) if (g[i].valid && g[i].rob_idx == rob_head) head_in_iq = true;
                if (!head_in_iq) rob_head = (rob_head + 1) & 127;
            }
            dut->rob_head_i = rob_head;

            bool p2_busy = (rng() % 10 < 3);
            bool p3_busy = (rng() % 10 < 3);
            dut->port2_busy_i = p2_busy;
            dut->port3_busy_i = p3_busy;

            bool do_flush = (rng() % 800 == 0);
            bool do_rec   = !do_flush && (rob_occ() > 4) && (rng() % 200 == 0);
            uint8_t rec_idx = (rob_head + (rng() % std::max(1, rob_occ()))) & 127;
            dut->flush_valid_i     = do_flush ? 1 : 0;
            dut->recover_valid_i   = do_rec ? 1 : 0;
            dut->recover_rob_idx_i = rec_idx;

            bool w0 = (rng() % 10 < 3), w1 = (rng() % 10 < 3), w2 = (rng() % 10 < 3);
            uint8_t wp0 = (rng() % 63) + 1, wp1 = (rng() % 63) + 1, wp2 = (rng() % 63) + 1;
            bool w2_exc = (rng() % 10 == 0);
            dut->wb0_valid_i = w0; dut->wb0_comp_ack_i = 1; dut->wb0_pnew_i = wp0;
            dut->wb1_valid_i = w1; dut->wb1_comp_ack_i = 1; dut->wb1_pnew_i = wp1;
            dut->wb2_valid_i = w2; dut->wb2_comp_ack_i = 1; dut->wb2_comp_exception_i = w2_exc; dut->wb2_pnew_i = wp2;

            // Golden Table 5.2 oldest-2 selection
            int c0 = -1, c1 = -1;
            for (int i = 0; i < 32; i++) {
                if (g[i].valid && g[i].prs1_ready && (c0 == -1 || g[i].alloc_seq < g[c0].alloc_seq)) c0 = i;
            }
            if (c0 != -1) {
                for (int i = 0; i < 32; i++) {
                    if (i != c0 && g[i].valid && g[i].prs1_ready && (c1 == -1 || g[i].alloc_seq < g[c1].alloc_seq)) c1 = i;
                }
            }

            int p2 = -1, p3 = -1;
            if (c0 != -1 && c1 != -1) {
                bool l0 = (g[c0].uop_class == UOP_LOAD), s0 = (g[c0].uop_class == UOP_STORE), ser0 = (g[c0].uop_class == UOP_AMO || g[c0].uop_class == UOP_FENCE);
                bool l1 = (g[c1].uop_class == UOP_LOAD), s1 = (g[c1].uop_class == UOP_STORE);
                if (ser0)           { p2 = c0; }
                else if (s0 && l1)  { p2 = c0; p3 = c1; }
                else if (l0 && s1)  { p2 = c1; p3 = c0; }
                else if (l0 && l1)  { p2 = c0; p3 = c1; }
                else                { p2 = c0; }
            } else if (c0 != -1) {
                if (g[c0].uop_class == UOP_LOAD && p2_busy && !p3_busy) p3 = c0;
                else p2 = c0;
            }

            auto is_sq = [&](int slot) -> bool {
                return do_rec && slot != -1 && (calc_rob_dist(g[slot].rob_idx, rob_head) > calc_rob_dist(rec_idx, rob_head));
            };
            bool fire0 = (p2 != -1) && !p2_busy && !do_flush && !is_sq(p2);
            bool fire1 = (p3 != -1) && !p3_busy && !do_flush && !is_sq(p3);

            dut->eval();
            assert(dut->issue0_valid_o == (fire0 ? 1 : 0));
            assert(dut->issue1_valid_o == (fire1 ? 1 : 0));
            if (fire0) issues++;
            if (fire1) issues++;

            // Decoupled free_count_o: strictly !valid
            int free_cnt = 0, slot_lo = -1, slot_hi = -1;
            for (int i = 0; i < 32; i++) if (!g[i].valid) { free_cnt++; if (slot_lo == -1) slot_lo = i; slot_hi = i; }
            assert(dut->free_count_o == free_cnt);
            assert(dut->count_o == (32 - free_cnt));
            uint8_t exp_rdy = do_flush ? 0 : ((free_cnt >= 1 ? 1 : 0) | (free_cnt >= 2 ? 2 : 0));
            assert(dut->mem_ready_o == exp_rdy);

            auto gen_cls = [&]() -> uint8_t {
                uint32_t r = rng() % 10;
                return (r < 5) ? UOP_LOAD : (r < 8) ? UOP_STORE : (r < 9) ? UOP_AMO : UOP_FENCE;
            };
            bool a0 = !do_flush && !do_rec && (exp_rdy & 1) && (rob_occ() < 120) && (rng() % 10 < 6);
            bool a1 = a0 && (exp_rdy & 2) && (rob_occ() < 119) && (rng() % 10 < 5);

            uint8_t cl0 = 0, cl1 = 0, ps1_0 = 0, ps1_1 = 0, r0 = 0, r1 = 0;
            bool pr1_0 = false, pr1_1 = false;
            dut->uop0_valid_i = 0; dut->uop1_valid_i = 0; dut->rename_ack_i = 0;
            if (a0) {
                cl0 = gen_cls(); ps1_0 = (rng() % 63) + 1; pr1_0 = (rng() % 3 == 0);
                r0 = rob_tail; rob_tail = (rob_tail + 1) & 127;
                dut->uop0_valid_i = 1; dut->uop0_class_i = cl0; dut->uop0_rob_idx_i = r0;
                dut->uop0_prs1_i = ps1_0; dut->uop0_prs1_ready_i = pr1_0;
                dut->rename_ack_i |= 1;
            }
            if (a1) {
                cl1 = gen_cls(); ps1_1 = (rng() % 63) + 1; pr1_1 = (rng() % 3 == 0);
                r1 = rob_tail; rob_tail = (rob_tail + 1) & 127;
                dut->uop1_valid_i = 1; dut->uop1_class_i = cl1; dut->uop1_rob_idx_i = r1;
                dut->uop1_prs1_i = ps1_1; dut->uop1_prs1_ready_i = pr1_1;
                dut->rename_ack_i |= 2;
            }

            step();

            if (do_flush) {
                for (int i = 0; i < 32; i++) g[i].valid = false;
                rob_tail = rob_head;
            } else {
                if (fire0) g[p2].valid = false;
                if (fire1) g[p3].valid = false;
                if (do_rec) {
                    uint8_t rd = calc_rob_dist(rec_idx, rob_head);
                    for (int i = 0; i < 32; i++) if (g[i].valid && calc_rob_dist(g[i].rob_idx, rob_head) > rd) g[i].valid = false;
                    rob_tail = (rec_idx + 1) & 127;
                }
                for (int i = 0; i < 32; i++) {
                    if (g[i].valid) {
                        if (w0 && g[i].prs1 == wp0) g[i].prs1_ready = true;
                        if (w1 && g[i].prs1 == wp1) g[i].prs1_ready = true;
                        if (w2 && !w2_exc && g[i].prs1 == wp2) g[i].prs1_ready = true;
                    }
                }
                if (a0) {
                    g[slot_lo] = {true, seq++, cl0, r0, ps1_0,
                                  pr1_0 || (w0 && ps1_0 == wp0) || (w1 && ps1_0 == wp1) || (w2 && !w2_exc && ps1_0 == wp2)};
                    allocs++;
                }
                if (a1) {
                    g[slot_hi] = {true, seq++, cl1, r1, ps1_1,
                                  pr1_1 || (w0 && ps1_1 == wp0) || (w1 && ps1_1 == wp1) || (w2 && !w2_exc && ps1_1 == wp2)};
                    allocs++;
                }
            }
        }
        assert(allocs >= 25000 && issues >= 25000);
        std::cout << "  [PASS] Seed " << seed << ": allocs=" << allocs << " issues=" << issues << " (0 mismatches, PROP_M7_03 active)\n";
    }
    std::cout << "ALL fursoy_s1_mem_iq S3A-M1a UNIT TESTS PASS\n";
    return 0;
}
