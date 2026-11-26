// =============================================================================
// Fursoy Slice-3A (S3A-M1a): Standalone fursoy_s1_int_iq (Age-Matrix Policy A)
// Unit Verification TB — Program-Order ROB Allocation + 3-Seed Randomized Torture
// =============================================================================
// Verifies the S3A-M1a 32x32 allocation-order age-matrix IntIQ with all Phase B4
// SystemVerilog assertions enabled (--assert) against an independent golden model.
// =============================================================================

#include <cassert>
#include <cstdint>
#include <iostream>
#include <memory>
#include <random>
#include <vector>

#include "Vfursoy_s1_int_iq.h"
#include "verilated.h"

constexpr uint8_t UOP_ALU_INT = 0;
constexpr uint8_t UOP_BRANCH  = 4;
constexpr uint8_t UOP_MUL     = 7;
constexpr uint8_t UOP_DIV     = 8;

inline uint8_t calc_rob_dist(uint8_t idx, uint8_t head) {
    return (idx >= head) ? (idx - head) : ((128 - head) + idx);
}

inline uint8_t get_uop_rob_idx(const VlWide<12>& uop) {
    return (uop[8] >> 13) & 0x7F;
}

struct GoldenEntry {
    bool     valid = false;
    uint64_t alloc_seq = 0;
    uint8_t  uop_class = 0;
    uint8_t  rob_idx = 0;
    uint8_t  prs1 = 0;
    bool     prs1_ready = false;
    uint8_t  prs2 = 0;
    bool     prs2_ready = false;
    uint8_t  port_mask = 3;
};

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    auto dut = std::make_unique<Vfursoy_s1_int_iq>();

    auto step = [&]() {
        dut->clk_i = 1; dut->eval();
        dut->clk_i = 0; dut->eval();
    };

    auto reset = [&]() {
        dut->rst_i = 1; dut->flush_valid_i = 0; dut->recover_valid_i = 0;
        dut->rename_ack_i = 0; dut->uop0_valid_i = 0; dut->uop1_valid_i = 0;
        dut->wb0_valid_i = 0; dut->wb1_valid_i = 0; dut->wb2_valid_i = 0; dut->wb3_valid_i = 0;
        dut->can_issue_mul_i = 1; dut->can_issue_alu1_i = 1; dut->can_issue_div_i = 1;
        dut->fconv_fprf_busy_i = 0; dut->rob_head_i = 0;
        for (int i = 0; i < 4; i++) step();
        dut->rst_i = 0; dut->eval();
    };

    const std::vector<uint64_t> seeds = {42, 20260920, 20261009};
    for (uint64_t seed : seeds) {
        reset();
        std::mt19937_64 rng(seed);
        GoldenEntry g[32]{};
        uint8_t rob_head = 0, rob_tail = 0;
        uint64_t seq = 1;
        uint64_t allocs = 0, issues = 0;

        auto rob_occ = [&]() -> int { return calc_rob_dist(rob_tail, rob_head); };

        for (uint64_t cyc = 0; cyc < 150000 && (allocs < 25000 || issues < 25000); cyc++) {
            // Advance rob_head only if head entry is NOT still in IQ
            if (rob_occ() > 0 && (rng() % 3 == 0)) {
                bool head_in_iq = false;
                for (int i = 0; i < 32; i++) if (g[i].valid && g[i].rob_idx == rob_head) head_in_iq = true;
                if (!head_in_iq) rob_head = (rob_head + 1) & 127;
            }
            dut->rob_head_i = rob_head;

            bool can_mul  = (rng() % 10 < 8);
            bool can_div  = (rng() % 10 < 7);
            bool can_alu1 = (rng() % 10 < 8);
            dut->can_issue_mul_i  = can_mul;
            dut->can_issue_div_i  = can_div;
            dut->can_issue_alu1_i = can_alu1;

            bool rdy0[32]{}, rdy1[32]{};
            for (int i = 0; i < 32; i++) {
                if (g[i].valid && g[i].prs1_ready && g[i].prs2_ready) {
                    rdy0[i] = (g[i].port_mask & 1) != 0;
                    bool c = (g[i].uop_class == UOP_MUL) ? can_mul :
                             (g[i].uop_class == UOP_DIV) ? can_div : can_alu1;
                    rdy1[i] = ((g[i].port_mask & 2) != 0) && c;
                }
            }

            // Golden Policy A exact oldest-2 & bipartite matching (by alloc_seq == ROB age)
            int u0 = -1, u1 = -1;
            for (int i = 0; i < 32; i++) {
                if ((rdy0[i] || rdy1[i]) && (u0 == -1 || g[i].alloc_seq < g[u0].alloc_seq)) u0 = i;
            }
            if (u0 != -1) {
                for (int i = 0; i < 32; i++) {
                    if (i != u0 && (rdy0[i] || rdy1[i]) && (u1 == -1 || g[i].alloc_seq < g[u1].alloc_seq)) u1 = i;
                }
            }

            int exp_p0 = -1, exp_p1 = -1;
            if (u0 != -1) {
                if (g[u0].port_mask == 1) {
                    exp_p0 = u0;
                    for (int i = 0; i < 32; i++) if (rdy1[i] && (exp_p1 == -1 || g[i].alloc_seq < g[exp_p1].alloc_seq)) exp_p1 = i;
                } else if (g[u0].port_mask == 2) {
                    exp_p1 = u0;
                    for (int i = 0; i < 32; i++) if (rdy0[i] && (exp_p0 == -1 || g[i].alloc_seq < g[exp_p0].alloc_seq)) exp_p0 = i;
                } else {
                    if (u1 != -1 && g[u1].port_mask == 1 && rdy1[u0]) {
                        exp_p0 = u1; exp_p1 = u0;
                    } else {
                        exp_p0 = u0;
                        for (int i = 0; i < 32; i++) if (i != u0 && rdy1[i] && (exp_p1 == -1 || g[i].alloc_seq < g[exp_p1].alloc_seq)) exp_p1 = i;
                    }
                }
            }

            // Recovery / flush
            bool do_flush = (rng() % 800 == 0);
            bool do_rec   = !do_flush && (rob_occ() > 4) && (rng() % 200 == 0);
            uint8_t rec_idx = (rob_head + (rng() % std::max(1, rob_occ()))) & 127;
            dut->flush_valid_i     = do_flush ? 1 : 0;
            dut->recover_valid_i   = do_rec ? 1 : 0;
            dut->recover_rob_idx_i = rec_idx;

            // WB wakeups
            bool w0 = (rng() % 10 < 3), w1 = (rng() % 10 < 3), w2 = (rng() % 10 < 3);
            uint8_t wp0 = (rng() % 63) + 1, wp1 = (rng() % 63) + 1, wp2 = (rng() % 63) + 1;
            bool w2_exc = (rng() % 10 == 0);
            dut->wb0_valid_i = w0; dut->wb0_comp_ack_i = 1; dut->wb0_pnew_i = wp0;
            dut->wb1_valid_i = w1; dut->wb1_comp_ack_i = 1; dut->wb1_pnew_i = wp1;
            dut->wb2_valid_i = w2; dut->wb2_comp_ack_i = 1; dut->wb2_comp_exception_i = w2_exc; dut->wb2_pnew_i = wp2;

            dut->eval();

            // Check issue outputs
            assert(dut->issue0_valid_o == (!do_flush && exp_p0 != -1 ? 1 : 0));
            if (!do_flush && exp_p0 != -1) {
                assert(get_uop_rob_idx(dut->issue0_uop_o) == g[exp_p0].rob_idx);
                issues++;
            }
            assert(dut->issue1_valid_o == (!do_flush && exp_p1 != -1 ? 1 : 0));
            if (!do_flush && exp_p1 != -1) {
                assert(get_uop_rob_idx(dut->issue1_uop_o) == g[exp_p1].rob_idx);
                issues++;
            }

            // Free count & parallel LSB/MSB slot prediction
            int free_cnt = 0, slot_lo = -1, slot_hi = -1;
            for (int i = 0; i < 32; i++) if (!g[i].valid) { free_cnt++; if (slot_lo == -1) slot_lo = i; slot_hi = i; }
            uint8_t exp_rdy = do_flush ? 0 : ((free_cnt >= 1 ? 1 : 0) | (free_cnt >= 2 ? 2 : 0));
            assert(dut->dispatch_ready_o == exp_rdy);

            // Allocations (strict program-order rob_idx from rob_tail!)
            auto gen_cls = [&]() -> uint8_t {
                uint32_t r = rng() % 10;
                return (r < 6) ? UOP_ALU_INT : (r < 8) ? UOP_BRANCH : (r < 9) ? UOP_MUL : UOP_DIV;
            };
            bool a0 = !do_flush && !do_rec && (exp_rdy & 1) && (rob_occ() < 120) && (rng() % 10 < 6);
            bool a1 = a0 && (exp_rdy & 2) && (rob_occ() < 119) && (rng() % 10 < 5);

            uint8_t c0 = 0, c1 = 0, p1_0 = 0, p2_0 = 0, p1_1 = 0, p2_1 = 0, r0 = 0, r1 = 0;
            bool p1r_0 = false, p2r_0 = false, p1r_1 = false, p2r_1 = false;
            dut->uop0_valid_i = 0; dut->uop1_valid_i = 0; dut->rename_ack_i = 0;
            if (a0) {
                c0 = gen_cls(); p1_0 = (rng() % 63) + 1; p2_0 = (rng() % 63) + 1;
                p1r_0 = (rng() % 3 == 0); p2r_0 = (rng() % 3 == 0);
                r0 = rob_tail; rob_tail = (rob_tail + 1) & 127;
                dut->uop0_valid_i = 1; dut->uop0_class_i = c0; dut->uop0_rob_idx_i = r0;
                dut->uop0_prs1_i = p1_0; dut->uop0_prs1_ready_i = p1r_0;
                dut->uop0_prs2_i = p2_0; dut->uop0_prs2_ready_i = p2r_0;
                dut->uop0_is_branch_i = (c0 == UOP_BRANCH);
                dut->rename_ack_i |= 1;
            }
            if (a1) {
                c1 = gen_cls(); p1_1 = (rng() % 63) + 1; p2_1 = (rng() % 63) + 1;
                p1r_1 = (rng() % 3 == 0); p2r_1 = (rng() % 3 == 0);
                r1 = rob_tail; rob_tail = (rob_tail + 1) & 127;
                dut->uop1_valid_i = 1; dut->uop1_class_i = c1; dut->uop1_rob_idx_i = r1;
                dut->uop1_prs1_i = p1_1; dut->uop1_prs1_ready_i = p1r_1;
                dut->uop1_prs2_i = p2_1; dut->uop1_prs2_ready_i = p2r_1;
                dut->uop1_is_branch_i = (c1 == UOP_BRANCH);
                dut->rename_ack_i |= 2;
            }

            step();

            // Golden state update
            if (do_flush) {
                for (int i = 0; i < 32; i++) g[i].valid = false;
                rob_tail = rob_head;
            } else {
                if (exp_p0 != -1) g[exp_p0].valid = false;
                if (exp_p1 != -1) g[exp_p1].valid = false;
                if (do_rec) {
                    uint8_t rd = calc_rob_dist(rec_idx, rob_head);
                    for (int i = 0; i < 32; i++) if (g[i].valid && calc_rob_dist(g[i].rob_idx, rob_head) > rd) g[i].valid = false;
                    rob_tail = (rec_idx + 1) & 127;
                }
                for (int i = 0; i < 32; i++) {
                    if (g[i].valid) {
                        if (w0) { if (g[i].prs1 == wp0) g[i].prs1_ready = true; if (g[i].prs2 == wp0) g[i].prs2_ready = true; }
                        if (w1) { if (g[i].prs1 == wp1) g[i].prs1_ready = true; if (g[i].prs2 == wp1) g[i].prs2_ready = true; }
                        if (w2 && !w2_exc) { if (g[i].prs1 == wp2) g[i].prs1_ready = true; if (g[i].prs2 == wp2) g[i].prs2_ready = true; }
                    }
                }
                if (a0) {
                    auto& e = g[slot_lo];
                    e.valid = true; e.alloc_seq = seq++; e.uop_class = c0; e.rob_idx = r0;
                    e.prs1 = p1_0; e.prs1_ready = p1r_0 || (w0 && p1_0 == wp0) || (w1 && p1_0 == wp1) || (w2 && !w2_exc && p1_0 == wp2);
                    e.prs2 = p2_0; e.prs2_ready = p2r_0 || (w0 && p2_0 == wp0) || (w1 && p2_0 == wp1) || (w2 && !w2_exc && p2_0 == wp2);
                    e.port_mask = (c0 == UOP_BRANCH) ? 1 : (c0 == UOP_MUL || c0 == UOP_DIV) ? 2 : 3;
                    allocs++;
                }
                if (a1) {
                    auto& e = g[slot_hi];
                    e.valid = true; e.alloc_seq = seq++; e.uop_class = c1; e.rob_idx = r1;
                    e.prs1 = p1_1; e.prs1_ready = p1r_1 || (w0 && p1_1 == wp0) || (w1 && p1_1 == wp1) || (w2 && !w2_exc && p1_1 == wp2);
                    e.prs2 = p2_1; e.prs2_ready = p2r_1 || (w0 && p2_1 == wp0) || (w1 && p2_1 == wp1) || (w2 && !w2_exc && p2_1 == wp2);
                    e.port_mask = (c1 == UOP_BRANCH) ? 1 : (c1 == UOP_MUL || c1 == UOP_DIV) ? 2 : 3;
                    allocs++;
                }
            }
        }
        assert(allocs >= 25000 && issues >= 25000);
        std::cout << "  [PASS] Seed " << seed << ": allocs=" << allocs << " issues=" << issues << " (0 mismatches, Phase B4 assertions active)\n";
    }
    std::cout << "ALL fursoy_s1_int_iq S3A-M1a UNIT TESTS PASS\n";
    return 0;
}
