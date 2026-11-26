// =============================================================================
// Fursoy Slice-3A (S3A-M1a): Standalone fursoy_s1_vrat Unit Verification TB
// =============================================================================
// Verifies pre-ranked next-8 free-slot cache + compact 32-entry fursoy_s1_vrat_meta
// against an independent golden model across LMUL=1/2/4/8 allocation, pool
// exhaustion, out-of-order branch recovery, single-cycle ARAT flush with
// simultaneous retirement, and 3-seed randomized torture (zero leaks/duplicates).
// =============================================================================

#include <array>
#include <bitset>
#include <cassert>
#include <cstdint>
#include <deque>
#include <iostream>
#include <memory>
#include <random>
#include <vector>

#include "Vfursoy_s1_vrat.h"
#include "verilated.h"

struct GoldenRobMeta {
    bool     valid = false;
    uint8_t  vd = 0;
    uint8_t  ngroups = 0;
    uint8_t  pnew[8]{};
    uint8_t  pold[8]{};
};

class VratTB {
public:
    std::unique_ptr<Vfursoy_s1_vrat> dut;

    VratTB() : dut(std::make_unique<Vfursoy_s1_vrat>()) {
        clear_inputs();
        dut->clk_i = 0;
        dut->rst_i = 0;
        dut->eval();
    }

    void clear_inputs() {
        dut->flush_valid_i       = 0;
        dut->alloc_valid_i       = 0;
        dut->alloc_dest_valid_i  = 0;
        dut->alloc_vd_i          = 0;
        dut->alloc_vs1_i         = 0;
        dut->alloc_vs2_i         = 0;
        dut->alloc_vd_cnt_i      = 1;
        dut->alloc_vs1_cnt_i     = 1;
        dut->alloc_vs2_cnt_i     = 1;
        dut->alloc_rob_idx_i     = 0;
        dut->alloc_slot_is_1_i   = 0;
        dut->chkpt_alloc_valid_i = 0;
        dut->chkpt_alloc_id_i[0] = 0;
        dut->chkpt_alloc_id_i[1] = 0;
        dut->wb_v_mask_i         = 0;
        dut->retire_valid_i      = 0;
        dut->retire_rob_idx_i[0] = 0;
        dut->retire_rob_idx_i[1] = 0;
        dut->recover_valid_i     = 0;
        dut->recover_chkpt_id_i  = 0;
        dut->recover_rob_valid_i = 0;
        dut->recover_rob_idx_i[0]= 0;
        dut->recover_rob_idx_i[1]= 0;
    }

    void step() {
        dut->clk_i = 1; dut->eval();
        dut->clk_i = 0; dut->eval();
    }

    void reset() {
        clear_inputs();
        dut->rst_i = 1;
        for (int i = 0; i < 3; i++) step();
        dut->rst_i = 0;
        dut->eval();
    }
};

static uint32_t popcount32(uint32_t x) {
    return __builtin_popcount(x);
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    VratTB tb;

    const std::vector<uint64_t> seeds = {42, 20260920, 20261009};
    uint64_t total_allocs = 0, total_retires = 0, total_recovers = 0, total_flushes = 0;

    for (uint64_t seed : seeds) {
        tb.reset();
        std::mt19937_64 rng(seed);

        std::array<uint8_t, 32> srat{}, arat{};
        std::array<std::array<uint8_t, 32>, 16> chkpt_srat{};
        for (int r = 0; r < 32; r++) {
            srat[r] = r;
            arat[r] = r;
            for (int c = 0; c < 16; c++) chkpt_srat[c][r] = r;
        }
        uint32_t fl_free = 0xFFFFFFFFU;
        uint64_t vrf_ready = ~0ULL;

        // Simulated in-order ROB FIFO of rob_idx
        std::deque<uint8_t> rob_q;
        std::array<GoldenRobMeta, 128> rob_meta{};
        uint8_t next_rob = 0;

        struct BranchInfo { uint8_t chkpt_id; size_t rob_pos_len; };
        std::deque<BranchInfo> br_q;
        uint8_t next_chkpt = 0;
        std::deque<uint8_t> recover_drain_q;

        uint64_t seed_allocs = 0;
        for (int cyc = 0; cyc < 15000; cyc++) {
            tb.clear_inputs();

            // Check ARAT & free count against golden BEFORE cycle
            tb.dut->eval();
            for (int r = 0; r < 32; r++) {
                assert(tb.dut->arat_vec_o[r] == arat[r]);
            }
            assert(tb.dut->fl_free_count_o == popcount32(fl_free));

            // Accounting invariant: every dynamic preg 32..63 is accounted for exactly once
            // (either in fl_free, in arat, or in an unretired/undrained rob_meta.pnew)
            uint32_t seen_dyn = fl_free;
            for (int r = 0; r < 32; r++) {
                if (arat[r] >= 32) {
                    uint32_t bit = 1U << (arat[r] - 32);
                    assert((seen_dyn & bit) == 0 && "Duplicate preg between fl_free and ARAT!");
                    seen_dyn |= bit;
                }
            }
            for (uint8_t ridx : rob_q) {
                if (rob_meta[ridx].valid) {
                    for (int g = 0; g < rob_meta[ridx].ngroups; g++) {
                        uint8_t pn = rob_meta[ridx].pnew[g];
                        assert(pn >= 32);
                        uint32_t bit = 1U << (pn - 32);
                        assert((seen_dyn & bit) == 0 && "Duplicate preg in active ROB!");
                        seen_dyn |= bit;
                    }
                }
            }
            for (uint8_t ridx : recover_drain_q) {
                if (rob_meta[ridx].valid) {
                    for (int g = 0; g < rob_meta[ridx].ngroups; g++) {
                        uint8_t pn = rob_meta[ridx].pnew[g];
                        uint32_t bit = 1U << (pn - 32);
                        assert((seen_dyn & bit) == 0 && "Duplicate preg in recovery drain!");
                        seen_dyn |= bit;
                    }
                }
            }
            assert(seen_dyn == 0xFFFFFFFFU && "Dynamic preg leaked!");

            // Decide events this cycle
            bool do_flush = (recover_drain_q.empty() && (rng() % 400 == 0));
            bool do_recover_trigger = (!do_flush && recover_drain_q.empty() && !br_q.empty() && (rng() % 120 == 0));

            // Retirement (up to 2 from rob_q head, allowed even on flush cycle!)
            uint8_t ret_v = 0;
            uint8_t ret_idx[2] = {0, 0};
            if (recover_drain_q.empty() && !do_recover_trigger) {
                int max_ret = std::min<int>(2, (int)rob_q.size());
                int nret = (rng() % 10 < 7) ? (rng() % (max_ret + 1)) : 0;
                for (int s = 0; s < nret; s++) {
                    // Don't retire past oldest active branch checkpoint
                    if (!br_q.empty() && br_q.front().rob_pos_len == 0) {
                        br_q.pop_front();
                    }
                    ret_v |= (1U << s);
                    ret_idx[s] = rob_q.front();
                    rob_q.pop_front();
                    for (auto& b : br_q) {
                        if (b.rob_pos_len > 0) b.rob_pos_len--;
                    }
                    total_retires++;
                }
            }
            tb.dut->retire_valid_i      = ret_v;
            tb.dut->retire_rob_idx_i[0] = ret_idx[0];
            tb.dut->retire_rob_idx_i[1] = ret_idx[1];

            // Random WB mask
            uint64_t wb_mask = 0;
            for (int k = 0; k < 4; k++) {
                if (rng() % 3 == 0) wb_mask |= (1ULL << (rng() % 64));
            }
            tb.dut->wb_v_mask_i = wb_mask;

            // Recovery ROB drain (up to 2/cycle)
            uint8_t rec_rob_v = 0;
            uint8_t rec_rob_idx[2] = {0, 0};
            if (!do_flush && !recover_drain_q.empty()) {
                for (int s = 0; s < 2 && !recover_drain_q.empty(); s++) {
                    rec_rob_v |= (1U << s);
                    rec_rob_idx[s] = recover_drain_q.front();
                    recover_drain_q.pop_front();
                }
            }
            tb.dut->recover_rob_valid_i  = rec_rob_v;
            tb.dut->recover_rob_idx_i[0] = rec_rob_idx[0];
            tb.dut->recover_rob_idx_i[1] = rec_rob_idx[1];

            // Branch recovery trigger
            uint8_t rec_cid = 0;
            if (do_recover_trigger) {
                auto br = br_q.back();
                br_q.pop_back();
                rec_cid = br.chkpt_id;
                while (rob_q.size() > br.rob_pos_len) {
                    recover_drain_q.push_back(rob_q.back());
                    rob_q.pop_back();
                }
                tb.dut->recover_valid_i    = 1;
                tb.dut->recover_chkpt_id_i = rec_cid;
                total_recovers++;
            }

            // Flush
            if (do_flush) {
                tb.dut->flush_valid_i = 1;
                total_flushes++;
            }

            // Try allocation when not flushing/recovering
            bool alloc_fire = false;
            bool dest_v = false;
            uint8_t vd = 0, vs1 = 0, vs2 = 0, ng = 1;
            uint8_t ridx_alloc = next_rob;
            bool alloc_chkpt = false;
            uint8_t cid_alloc = next_chkpt;

            if (!do_flush && !do_recover_trigger && recover_drain_q.empty() && rob_q.size() < 100 && (rng() % 10 < 7)) {
                const uint8_t lmul_choices[4] = {1, 2, 4, 8};
                ng = lmul_choices[rng() % 4];
                dest_v = (rng() % 5 != 0);
                vd  = (rng() % (32 / ng)) * ng;
                vs1 = (rng() % (32 / ng)) * ng;
                vs2 = (rng() % (32 / ng)) * ng;

                tb.dut->alloc_dest_valid_i = dest_v ? 1 : 0;
                tb.dut->alloc_vd_i         = vd;
                tb.dut->alloc_vs1_i        = vs1;
                tb.dut->alloc_vs2_i        = vs2;
                tb.dut->alloc_vd_cnt_i     = ng;
                tb.dut->alloc_vs1_cnt_i    = ng;
                tb.dut->alloc_vs2_cnt_i    = ng;
                tb.dut->alloc_rob_idx_i    = ridx_alloc;
                tb.dut->eval();

                if (tb.dut->alloc_ready_o) {
                    alloc_fire = true;
                    tb.dut->alloc_valid_i = 1;
                    // Verify every allocated pnew is distinct & free in golden fl_free!
                    uint32_t used_now = 0;
                    for (int g = 0; g < ng; g++) {
                        assert(tb.dut->alloc_old_vd_map_o[g] == srat[(vd + g) & 31]);
                        assert(tb.dut->alloc_vs1_map_o[g]    == srat[(vs1 + g) & 31]);
                        assert(tb.dut->alloc_vs2_map_o[g]    == srat[(vs2 + g) & 31]);
                        if (dest_v) {
                            uint8_t pn = tb.dut->alloc_vd_map_o[g];
                            assert(pn >= 32 && pn < 64);
                            uint32_t bit = 1U << (pn - 32);
                            assert((fl_free & bit) != 0 && "VRAT allocated non-free preg!");
                            assert((used_now & bit) == 0 && "VRAT allocated duplicate preg within LMUL group!");
                            used_now |= bit;
                        }
                    }

                    // Occasionally snapshot a branch checkpoint in slot 1 (after uop0)
                    if (br_q.size() < 12 && (rng() % 12 == 0)) {
                        alloc_chkpt = true;
                        tb.dut->chkpt_alloc_valid_i = 2; // slot 1 branch after slot 0 vec
                        tb.dut->chkpt_alloc_id_i[1] = cid_alloc;
                    }
                }
            }

            // Capture combinational outputs for golden update BEFORE clock edge
            tb.dut->eval();
            uint8_t cap_pnew[8]{}, cap_pold[8]{};
            for (int g = 0; g < 8; g++) {
                cap_pnew[g] = tb.dut->alloc_vd_map_o[g];
                cap_pold[g] = tb.dut->alloc_old_vd_map_o[g];
            }

            // Step DUT
            tb.step();

            // Update Golden Model identically to RTL semantics
            // 1. ARAT & retire free
            uint32_t retire_free = 0;
            for (int s = 0; s < 2; s++) {
                if (ret_v & (1U << s)) {
                    auto& m = rob_meta[ret_idx[s]];
                    if (m.valid) {
                        for (int g = 0; g < m.ngroups; g++) {
                            arat[(m.vd + g) & 31] = m.pnew[g];
                            if (m.pold[g] >= 32) retire_free |= (1U << (m.pold[g] - 32));
                        }
                        m.valid = false;
                    }
                }
            }

            if (do_flush) {
                srat = arat;
                fl_free = 0xFFFFFFFFU;
                for (int r = 0; r < 32; r++) {
                    if (arat[r] >= 32) fl_free &= ~(1U << (arat[r] - 32));
                }
                vrf_ready = ~0ULL;
                rob_q.clear();
                br_q.clear();
                recover_drain_q.clear();
                for (auto& m : rob_meta) m.valid = false;
            } else {
                uint32_t rec_free = 0;
                uint64_t rec_rdy = 0;
                for (int s = 0; s < 2; s++) {
                    if (rec_rob_v & (1U << s)) {
                        auto& m = rob_meta[rec_rob_idx[s]];
                        if (m.valid) {
                            for (int g = 0; g < m.ngroups; g++) {
                                if (m.pnew[g] >= 32) rec_free |= (1U << (m.pnew[g] - 32));
                                rec_rdy |= (1ULL << m.pnew[g]);
                            }
                            m.valid = false;
                        }
                    }
                }

                uint32_t alloc_free = 0;
                if (alloc_fire && dest_v) {
                    for (int g = 0; g < ng; g++) alloc_free |= (1U << (cap_pnew[g] - 32));
                }

                fl_free = (fl_free & ~alloc_free) | retire_free | rec_free;
                vrf_ready = (vrf_ready | wb_mask | rec_rdy);
                if (alloc_fire && dest_v) {
                    for (int g = 0; g < ng; g++) vrf_ready &= ~(1ULL << cap_pnew[g]);
                }

                if (do_recover_trigger) {
                    srat = chkpt_srat[rec_cid];
                } else {
                    if (alloc_fire) {
                        if (dest_v) {
                            for (int g = 0; g < ng; g++) srat[(vd + g) & 31] = cap_pnew[g];
                            rob_meta[ridx_alloc].valid   = true;
                            rob_meta[ridx_alloc].vd      = vd;
                            rob_meta[ridx_alloc].ngroups = ng;
                            for (int g = 0; g < 8; g++) {
                                rob_meta[ridx_alloc].pnew[g] = cap_pnew[g];
                                rob_meta[ridx_alloc].pold[g] = cap_pold[g];
                            }
                        } else {
                            rob_meta[ridx_alloc].valid = false;
                        }
                        rob_q.push_back(ridx_alloc);
                        next_rob = (next_rob + 1) & 127;
                        seed_allocs++;
                        total_allocs++;
                    }
                    if (alloc_chkpt) {
                        chkpt_srat[cid_alloc] = srat;
                        br_q.push_back({cid_alloc, rob_q.size()});
                        next_chkpt = (next_chkpt + 1) & 15;
                    }
                }
            }
        }
        std::cout << "  [PASS] Seed " << seed << ": " << seed_allocs << " LMUL allocs verified (0 leaks/duplicates)\n";
    }

    std::cout << "ALL fursoy_s1_vrat UNIT TESTS PASS (allocs=" << total_allocs
              << " retires=" << total_retires << " recovers=" << total_recovers
              << " flushes=" << total_flushes << ")\n";
    return 0;
}
