// =============================================================================
// Fursoy S3A-M2b Standalone fursoy_s1_l1d Sync-SRAM Unit & Torture Testbench
// =============================================================================
// Verifies against an independent golden memory model (ZERO DUT-derived checks):
//   1. Strict Invariant I1: 0-cycle eval() produces load0/1_rsp_valid_o == 0;
//      exact 1-cycle M1->M2 sync Tag+Data SRAM hit delivery after posedge clk_i.
//   2. [P0-1] AMO M1->M2 Closure: load0_rsp_is_amo_o == 1, amo_line_lock blocks
//      snoops across M2 and until store_drain completes, COH_UPGRADE dataless
//      grant reads existing line from sync Data Bank SRAMs in Beat0->Beat1.
//   3. [P0-2] M2 Snoop-Collision Guard: invalidating snoop arriving during M2
//      sets load0/1_rsp_snoop_killed_o == 1 and squashes load0/1_rsp_hit_o == 0
//      for BOTH load0 and load1.
//   4. 1R1W Bank Arbitration Torture: cross-bank concurrent dual loads, same-DW
//      broadcast, same-bank age-priority + anti-starvation, store_drain + load
//      cross-bank concurrency & same-bank store priority, PTW dirty snoop hit
//      & miss handshake, WBB dirty victim 1-cycle 8-bank readout + snoop-WBB
//      hit, FENCE.I clean-all dirty sweep, and randomized multi-seed torture.
// =============================================================================

#include "Vfursoy_s1_l1d.h"
#include "verilated.h"
#include <array>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <random>
#include <vector>

#ifndef TEST_SMP_EN
#define TEST_SMP_EN 0
#endif

static constexpr uint8_t SZ_B = 0, SZ_H = 1, SZ_W = 2, SZ_D = 3;
static constexpr uint8_t MESI_I = 0, MESI_S = 1, MESI_E = 2, MESI_M = 3;
static constexpr uint8_t COH_GETS = 0, COH_GETM = 1, COH_UPGRADE = 2;

static uint64_t fmt_load(uint64_t dw, uint64_t pa, uint8_t sz, bool sext) {
    uint8_t off = pa & 7ULL;
    uint64_t sh = dw >> (off * 8);
    if (sz == SZ_B) {
        uint8_t v = sh & 0xFFULL;
        return sext ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t>(v))) : uint64_t(v);
    } else if (sz == SZ_H) {
        uint16_t v = sh & 0xFFFFULL;
        return sext ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(v))) : uint64_t(v);
    } else if (sz == SZ_W) {
        uint32_t v = sh & 0xFFFFFFFFULL;
        return sext ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(v))) : uint64_t(v);
    }
    return sh;
}

struct L1dHarness {
    Vfursoy_s1_l1d dut;
    std::map<uint64_t, std::array<uint64_t, 8>> dram;
    struct BusRd {
        int delay;
        uint8_t tag;
        uint64_t line_addr;
        uint8_t op;
    };
    std::vector<BusRd> rd_q;
    uint64_t cyc = 0;

    void clear_inputs() {
        dut.flush_valid_i = 0;
        dut.recover_valid_i = 0;
        dut.recover_rob_idx_i = 0;
        dut.rob_head_i = 0;
        dut.load0_req_valid_i = 0;
        dut.load0_req_lq_idx_i = 0;
        dut.load0_req_pa_i = 0;
        dut.load0_req_size_i = SZ_D;
        dut.load0_req_sign_ext_i = 0;
        dut.load0_req_pnew_i = 1;
        dut.load0_req_rob_idx_i = 0;
        dut.load0_req_rob_epoch_i = 1;
        dut.load0_req_is_amo_i = 0;
        dut.load1_req_valid_i = 0;
        dut.load1_req_lq_idx_i = 1;
        dut.load1_req_pa_i = 0;
        dut.load1_req_size_i = SZ_D;
        dut.load1_req_sign_ext_i = 0;
        dut.load1_req_pnew_i = 2;
        dut.load1_req_rob_idx_i = 1;
        dut.load1_req_rob_epoch_i = 1;
        dut.store_drain_valid_i = 0;
        dut.store_drain_sq_idx_i = 0;
        dut.store_drain_pa_i = 0;
        dut.store_drain_mask_i = 0;
        dut.store_drain_data_i = 0;
        dut.store_drain_is_cbo_zero_i = 0;
        dut.sc_acquire_valid_i = 0;
        dut.sc_acquire_pa_i = 0;
        dut.sc_acquire_mask_i = 0;
        dut.sc_acquire_data_i = 0;
        dut.sc_res_valid_i = 0;
        dut.bus_rd_req_ready_i = 1;
        dut.bus_wr_req_ready_i = 1;
        dut.dcache_clean_all_req_i = 0;
        dut.pmp_any_sub4k_i = 0;
        dut.snoop_req_valid_i = 0;
        dut.snoop_req_addr_i = 0;
        dut.snoop_req_type_i = 0;
        dut.snoop_rsp_ready_i = 1;
        dut.ptw_snoop_req_valid_i = 0;
        dut.ptw_snoop_pa_i = 0;
    }

    std::array<uint64_t, 8>& line_ref(uint64_t line_addr) {
        auto it = dram.find(line_addr);
        if (it == dram.end()) {
            std::array<uint64_t, 8> init{};
            for (int i = 0; i < 8; i++) init[i] = 0xA000000000000000ULL | (line_addr << 8) | uint64_t(i);
            it = dram.emplace(line_addr, init).first;
        }
        return it->second;
    }

    void clear_bus_rsp() {
        dut.bus_rd_rsp_valid_i = 0;
        dut.bus_rd_rsp_tag_i = 0;
        for (int i = 0; i < 16; i++) dut.bus_rd_rsp_data_i[i] = 0;
        dut.bus_rd_rsp_state_i = MESI_S;
        dut.bus_rd_rsp_has_data_i = 1;
        dut.bus_wr_rsp_valid_i = 0;
    }

    void reset() {
        dram.clear();
        rd_q.clear();
        cyc = 0;
        clear_inputs();
        clear_bus_rsp();
        dut.rst_i = 1;
        for (int i = 0; i < 4; i++) {
            dut.clk_i = 0; dut.eval();
            dut.clk_i = 1; dut.eval();
        }
        dut.rst_i = 0;
        dut.clk_i = 0; dut.eval();
    }

    // Step 1 cycle with physically faithful registered DRAM bus responder:
    // bus requests are sampled BEFORE posedge clk_i, and bus responses are
    // driven AFTER posedge clk_i so they are stable before load0/1_req_ready_o
    // is sampled on the next cycle.
    void tick(bool auto_bus = true, uint8_t force_gets_state = MESI_E) {
        dut.eval();
        bool next_wr_rsp = false;
        if (auto_bus) {
            if (dut.bus_rd_req_valid_o && dut.bus_rd_req_ready_i) {
                rd_q.push_back({2, dut.bus_rd_req_tag_o, dut.bus_rd_req_addr_o, dut.bus_rd_req_op_o});
            }
            if (dut.bus_wr_req_valid_o && dut.bus_wr_req_ready_i) {
                auto& l = line_ref(dut.bus_wr_req_addr_o);
                for (int b = 0; b < 8; b++) {
                    l[b] = uint64_t(dut.bus_wr_req_data_o[2*b]) | (uint64_t(dut.bus_wr_req_data_o[2*b + 1]) << 32);
                }
                next_wr_rsp = true;
            }
        }
        dut.clk_i = 1; dut.eval();
        dut.clk_i = 0;
        cyc++;
        clear_bus_rsp();
        if (auto_bus) {
            dut.bus_wr_rsp_valid_i = next_wr_rsp ? 1 : 0;
            bool sent_rd = false;
            for (auto it = rd_q.begin(); it != rd_q.end(); ) {
                it->delay--;
                if (!sent_rd && it->delay <= 0) {
                    dut.bus_rd_rsp_valid_i = 1;
                    dut.bus_rd_rsp_tag_i = it->tag;
                    if (TEST_SMP_EN && it->op == COH_UPGRADE) {
                        dut.bus_rd_rsp_state_i = MESI_M;
                        dut.bus_rd_rsp_has_data_i = 0;
                    } else {
                        auto& l = line_ref(it->line_addr);
                        for (int b = 0; b < 8; b++) {
                            dut.bus_rd_rsp_data_i[2*b]     = uint32_t(l[b] & 0xFFFFFFFFULL);
                            dut.bus_rd_rsp_data_i[2*b + 1] = uint32_t(l[b] >> 32);
                        }
                        dut.bus_rd_rsp_state_i = (it->op == COH_GETM) ? MESI_M : force_gets_state;
                        dut.bus_rd_rsp_has_data_i = 1;
                    }
                    sent_rd = true;
                    it = rd_q.erase(it);
                } else {
                    ++it;
                }
            }
        }
        dut.eval();
    }

    // Warm a line into L1D via load0 miss -> refill (respects valid/ready handshake during background prefetch refill)
    uint64_t warm_line(uint64_t pa, uint8_t gets_state = MESI_E) {
        for (int w = 0; w < 20; w++) {
            clear_inputs();
            dut.load0_req_valid_i = 1;
            dut.load0_req_pa_i = pa;
            dut.load0_req_lq_idx_i = 3;
            dut.load0_req_size_i = SZ_D;
            dut.load0_req_rob_idx_i = 5;
            dut.load0_req_rob_epoch_i = 1;
            dut.eval();
            if (dut.load0_req_ready_o == 1) break;
            tick(true, gets_state);
        }
        assert(dut.load0_req_ready_o == 1);
        // Invariant I1: NEVER 0-cycle response on Cycle 0!
        assert(dut.load0_rsp_valid_o == 0 && "Invariant I1 violated: 0-cycle comb load0_rsp_valid_o!");
        tick(true, gets_state);

        // Cycle M2: must report miss (hit=0, retry=0)
        clear_inputs();
        dut.eval();
        assert(dut.load0_rsp_valid_o == 1 && dut.load0_rsp_hit_o == 0 && dut.load0_rsp_retry_o == 0);
        for (int i = 0; i < 20; i++) {
            clear_inputs();
            dut.eval();
            if (dut.refill_comp_valid_o) {
                uint64_t v = dut.refill_comp_data_o;
                tick(true, gets_state);
                return v;
            }
            tick(true, gets_state);
        }
        assert(false && "warm_line timed out waiting for refill_comp_valid_o");
        return 0;
    }
};

// =============================================================================
// Test 1: Invariant I1 Strict 1-Cycle Sync SRAM + Cross-Bank / Same-DW / Conflict
// =============================================================================
static void test_i1_and_dual_load_arb() {
    L1dHarness h;
    h.reset();
    uint64_t pa0 = 0x80001000ULL; // Set 0, Bank 0
    uint64_t pa1 = 0x80001008ULL; // Set 0, Bank 1
    uint64_t pa2 = 0x80002000ULL; // Set 0, Bank 0 (distinct line, same bank!)
    auto& l0 = h.line_ref(pa0 >> 6);
    l0[0] = 0x1122334455667788ULL;
    l0[1] = 0xAABBCCDDEEFF0011ULL;
    auto& l2 = h.line_ref(pa2 >> 6);
    l2[0] = 0xCAFEBABE12345678ULL;

    assert(h.warm_line(pa0) == l0[0]);
    assert(h.warm_line(pa2) == l2[0]);

    // 1a. Cross-bank concurrent dual loads (Bank 0 + Bank 1): M1=0-rsp, M2=both hit!
    h.clear_inputs();
    h.dut.load0_req_valid_i = 1; h.dut.load0_req_pa_i = pa0; h.dut.load0_req_lq_idx_i = 2; h.dut.load0_req_rob_idx_i = 1;
    h.dut.load1_req_valid_i = 1; h.dut.load1_req_pa_i = pa1; h.dut.load1_req_lq_idx_i = 3; h.dut.load1_req_rob_idx_i = 2;
    h.dut.eval();
    assert(h.dut.load0_req_ready_o == 1 && h.dut.load1_req_ready_o == 1);
    assert(h.dut.load0_rsp_valid_o == 0 && h.dut.load1_rsp_valid_o == 0 && "Invariant I1 violated on dual hit!");
    h.tick();
    h.clear_inputs();
    h.dut.eval();
    assert(h.dut.load0_rsp_valid_o == 1 && h.dut.load0_rsp_hit_o == 1 && h.dut.load0_rsp_data_o == l0[0]);
    assert(h.dut.load1_rsp_valid_o == 1 && h.dut.load1_rsp_hit_o == 1 && h.dut.load1_rsp_data_o == l0[1]);
    h.tick();

    // 1b. Same-DW broadcast (both read pa0, different sub-word sizes!)
    h.clear_inputs();
    h.dut.load0_req_valid_i = 1; h.dut.load0_req_pa_i = pa0;     h.dut.load0_req_size_i = SZ_W; h.dut.load0_req_sign_ext_i = 0; h.dut.load0_req_lq_idx_i = 4;
    h.dut.load1_req_valid_i = 1; h.dut.load1_req_pa_i = pa0 + 4; h.dut.load1_req_size_i = SZ_W; h.dut.load1_req_sign_ext_i = 1; h.dut.load1_req_lq_idx_i = 5;
    h.dut.eval();
    assert(h.dut.load0_req_ready_o == 1 && h.dut.load1_req_ready_o == 1 && h.dut.event_bank_broadcast_o == 1);
    h.tick();
    h.clear_inputs();
    h.dut.eval();
    assert(h.dut.load0_rsp_valid_o && h.dut.load0_rsp_hit_o && h.dut.load0_rsp_data_o == fmt_load(l0[0], pa0, SZ_W, false));
    assert(h.dut.load1_rsp_valid_o && h.dut.load1_rsp_hit_o && h.dut.load1_rsp_data_o == fmt_load(l0[0], pa0 + 4, SZ_W, true));
    h.tick();

    // 1c. Same-bank distinct-DW conflict: older load1 (rob 1) beats younger load0 (rob 5)
    h.clear_inputs();
    h.dut.load0_req_valid_i = 1; h.dut.load0_req_pa_i = pa0; h.dut.load0_req_rob_idx_i = 5; h.dut.load0_req_lq_idx_i = 6;
    h.dut.load1_req_valid_i = 1; h.dut.load1_req_pa_i = pa2; h.dut.load1_req_rob_idx_i = 1; h.dut.load1_req_lq_idx_i = 7;
    h.dut.eval();
    assert(h.dut.load0_req_ready_o == 0 && h.dut.load1_req_ready_o == 1 && h.dut.event_bank_conflict_o == 1);
    h.tick();
    h.clear_inputs();
    h.dut.eval();
    assert(h.dut.load0_rsp_valid_o == 0 && h.dut.load1_rsp_valid_o == 1 && h.dut.load1_rsp_hit_o == 1 && h.dut.load1_rsp_data_o == l2[0]);
    h.tick();

    std::printf("  [PASS] Test 1 (SMP=%d): Invariant I1 1-cycle sync SRAM + dual-load cross-bank/broadcast/conflict\n", TEST_SMP_EN);
}

// =============================================================================
// Test 2: [P0-1] AMO M1->M2 Closure (Hit + Shared Upgrade + Snoop Lock)
// =============================================================================
static void test_p01_amo_m1_m2() {
    L1dHarness h;
    h.reset();
    uint64_t pa = 0x80003040ULL; // Set 1, Bank 0
    auto& line = h.line_ref(pa >> 6);
    line[0] = 0x0000000012345678ULL;
    assert(h.warm_line(pa, TEST_SMP_EN ? MESI_S : MESI_E) == line[0]);

    // Issue AMO read on load0_req_is_amo_i = 1
    h.clear_inputs();
    h.dut.load0_req_valid_i  = 1;
    h.dut.load0_req_is_amo_i = 1;
    h.dut.load0_req_pa_i     = pa;
    h.dut.load0_req_size_i   = SZ_D;
    h.dut.load0_req_lq_idx_i = 0;
    h.dut.load0_req_rob_idx_i = 0;
    h.dut.eval();
    assert(h.dut.load0_req_ready_o == 1);
    assert(h.dut.load0_rsp_valid_o == 0);
    h.tick();

    // Cycle M2: load0_rsp_is_amo_o MUST be 1, AND snoop_req_ready_o MUST be 0 (AMO M2 snoop lock!)
    h.clear_inputs();
    h.dut.snoop_req_valid_i = 1;
    h.dut.snoop_req_addr_i  = pa >> 6;
    h.dut.snoop_req_type_i  = 1; // SNOOP_INV
    h.dut.eval();
    assert(h.dut.load0_rsp_valid_o == 1 && h.dut.load0_rsp_is_amo_o == 1 && "[P0-1] load0_rsp_is_amo_o must assert in M2!");
    assert(h.dut.snoop_req_ready_o == 0 && "[P0-1] snoop_req_ready_o must stall during AMO M2!");
    if (TEST_SMP_EN) {
        // Warmed in MESI_S -> AMO must miss and issue COH_UPGRADE (dataless grant reading sync SRAM in Beat0->Beat1!)
        assert(h.dut.load0_rsp_hit_o == 0 && h.dut.load0_rsp_retry_o == 0);
        h.tick();
        bool got_refill = false;
        for (int i = 0; i < 20; i++) {
            h.clear_inputs();
            h.dut.snoop_req_valid_i = 1; h.dut.snoop_req_addr_i = pa >> 6; h.dut.snoop_req_type_i = 1;
            h.dut.eval();
            if (h.dut.refill_comp_valid_o) {
                assert(h.dut.refill_comp_data_o == line[0] && "COH_UPGRADE Beat0->Beat1 sync SRAM line readout mismatch!");
                assert(h.dut.snoop_req_ready_o == 0 && "amo_line_lock must hold snoop until AMO store drains!");
                got_refill = true;
                h.tick();
                break;
            }
            h.tick();
        }
        assert(got_refill && "AMO COH_UPGRADE refill never completed!");
    } else {
        assert(h.dut.load0_rsp_hit_o == 1 && h.dut.load0_rsp_data_o == line[0]);
        h.tick();
    }

    // Drain AMO updated store value -> releases amo_line_lock_q -> snoop can now proceed & return dirty data!
    uint64_t amo_new = 0x0000000099999999ULL;
    bool st_done = false;
    for (int i = 0; i < 10; i++) {
        h.clear_inputs();
        h.dut.store_drain_valid_i = 1;
        h.dut.store_drain_pa_i    = pa;
        h.dut.store_drain_mask_i  = 0xFF;
        h.dut.store_drain_data_i  = amo_new;
        h.dut.eval();
        if (h.dut.store_drain_done_o) { st_done = true; h.tick(); break; }
        h.tick();
    }
    assert(st_done && "AMO store drain did not complete!");

    // Now issue SNOOP_GETM -> must succeed and return amo_new!
    h.clear_inputs();
    h.dut.snoop_req_valid_i = 1; h.dut.snoop_req_addr_i = pa >> 6; h.dut.snoop_req_type_i = 3;
    h.dut.eval();
    assert(h.dut.snoop_req_ready_o == 1 && "amo_line_lock_q failed to release after AMO store drain!");
    h.tick();
    h.clear_inputs();
    bool saw_snoop_rsp = false;
    for (int i = 0; i < 5; i++) {
        h.dut.eval();
        if (h.dut.snoop_rsp_valid_o) {
            assert(h.dut.snoop_rsp_was_dirty_o == 1 && h.dut.snoop_rsp_has_data_o == 1);
            uint64_t dw0 = uint64_t(h.dut.snoop_rsp_data_o[0]) | (uint64_t(h.dut.snoop_rsp_data_o[1]) << 32);
            assert(dw0 == amo_new && "Snoop dirty readout after AMO mismatch!");
            saw_snoop_rsp = true;
            h.tick();
            break;
        }
        h.tick();
    }
    assert(saw_snoop_rsp);
    std::printf("  [PASS] Test 2 (SMP=%d): [P0-1] AMO M1->M2 hit/COH_UPGRADE + snoop lock + store unlock\n", TEST_SMP_EN);
}

// =============================================================================
// Test 3: [P0-2] M2 Snoop-Collision Guard on BOTH load0 and load1
// =============================================================================
static void test_p02_m2_snoop_collision() {
    L1dHarness h;
    h.reset();
    uint64_t pa0 = 0x80005080ULL; // Set 2, Bank 0
    uint64_t pa1 = 0x80005088ULL; // Set 2, Bank 1 (same line!)
    uint64_t pa_other = 0x800050C8ULL; // Set 3, Bank 1 (different line!)
    h.line_ref(pa0 >> 6)[0] = 0xDEADBEEF11111111ULL;
    h.line_ref(pa0 >> 6)[1] = 0xDEADBEEF22222222ULL;
    h.line_ref(pa_other >> 6)[1] = 0x5555666677778888ULL;
    h.warm_line(pa0);
    h.warm_line(pa_other);
    for (int d = 0; d < 20 && !h.dut.l1d_quiescent_o; d++) { h.clear_inputs(); h.tick(); }

    // 3a. Launch load0 (pa0) + load1 (pa_other) in M1, then inject SNOOP_INV on pa0 in M2!
    //     -> load0 MUST be snoop-killed (hit=0, snoop_killed=1), while load1 (different line) MUST hit cleanly!
    h.clear_inputs();
    h.dut.load0_req_valid_i = 1; h.dut.load0_req_pa_i = pa0;      h.dut.load0_req_lq_idx_i = 2; h.dut.load0_req_rob_idx_i = 1;
    h.dut.load1_req_valid_i = 1; h.dut.load1_req_pa_i = pa_other; h.dut.load1_req_lq_idx_i = 3; h.dut.load1_req_rob_idx_i = 2;
    h.dut.eval();
    assert(h.dut.load0_req_ready_o == 1 && h.dut.load1_req_ready_o == 1);
    h.tick();

    h.clear_inputs();
    h.dut.snoop_req_valid_i = 1;
    h.dut.snoop_req_addr_i  = pa0 >> 6;
    h.dut.snoop_req_type_i  = 1; // SNOOP_INV
    h.dut.eval();
    assert(h.dut.load0_rsp_valid_o == 1 && h.dut.load0_rsp_hit_o == 0 && h.dut.load0_rsp_snoop_killed_o == 1 &&
           "[P0-2] load0 in M2 MUST assert load0_rsp_snoop_killed_o and squash hit!");
    assert(h.dut.load1_rsp_valid_o == 1 && h.dut.load1_rsp_hit_o == 1 && h.dut.load1_rsp_snoop_killed_o == 0 &&
           "[P0-2] non-matching load1 must still hit cleanly!");
    h.tick();
    // Drain snoop_s0 -> snoop_rsp
    h.clear_inputs(); h.tick(); h.tick();

    // 3b. Re-warm pa0 and test load1 snoop_killed when BOTH load0 & load1 target pa0's line!
    h.warm_line(pa0);
    h.clear_inputs();
    h.dut.load0_req_valid_i = 1; h.dut.load0_req_pa_i = pa0; h.dut.load0_req_lq_idx_i = 4;
    h.dut.load1_req_valid_i = 1; h.dut.load1_req_pa_i = pa1; h.dut.load1_req_lq_idx_i = 5;
    h.tick();

    h.clear_inputs();
    h.dut.snoop_req_valid_i = 1; h.dut.snoop_req_addr_i = pa0 >> 6; h.dut.snoop_req_type_i = 3; // SNOOP_GETM (inv)
    h.dut.eval();
    assert(h.dut.load0_rsp_valid_o && !h.dut.load0_rsp_hit_o && h.dut.load0_rsp_snoop_killed_o);
    assert(h.dut.load1_rsp_valid_o && !h.dut.load1_rsp_hit_o && h.dut.load1_rsp_snoop_killed_o);
    h.tick();
    std::printf("  [PASS] Test 3 (SMP=%d): [P0-2] M2 snoop-collision guard squashes load0/load1 hits accurately\n", TEST_SMP_EN);
}

// =============================================================================
// Test 4: Store Drain, PTW Dirty Snoop Handshake, WBB Victim Readout & Clean-All
// =============================================================================
static void test_store_ptw_wbb_clean() {
    L1dHarness h;
    h.reset();
    // Populate all 4 ways of Set 4 with dirty lines + 5th line to force dirty WBB victim 8-bank sync readout!
    uint64_t set4_base = 0x80010100ULL; // Set 4 (0x100 >> 6 = 4)
    for (int w = 0; w < 4; w++) {
        uint64_t pa = set4_base + uint64_t(w) * 0x1000ULL;
        h.warm_line(pa, MESI_E);
        uint64_t st_val = 0xD100000000000000ULL | (uint64_t(w) << 32) | 0xBEEFULL;
        bool done = false;
        for (int cyc = 0; cyc < 10; cyc++) {
            h.clear_inputs();
            h.dut.store_drain_valid_i = 1;
            h.dut.store_drain_pa_i    = pa + 8; // Bank 1
            h.dut.store_drain_mask_i  = 0xFF;
            h.dut.store_drain_data_i  = st_val;
            h.dut.eval();
            if (h.dut.store_drain_done_o) { done = true; h.tick(); break; }
            h.tick();
        }
        assert(done);
    }

    // 4a. PTW dirty snoop HIT on way 2 (Bank 1)
    uint64_t ptw_pa_hit = set4_base + 2 * 0x1000ULL + 8;
    bool got_ptw = false;
    for (int i = 0; i < 10; i++) {
        h.clear_inputs();
        h.dut.ptw_snoop_req_valid_i = 1;
        h.dut.ptw_snoop_pa_i        = ptw_pa_hit;
        h.dut.eval();
        if (h.dut.ptw_snoop_rsp_valid_o) {
            assert(h.dut.ptw_snoop_dirty_hit_o == 1);
            assert(h.dut.ptw_snoop_data_o == (0xD100000000000000ULL | (2ULL << 32) | 0xBEEFULL));
            got_ptw = true;
            h.tick();
            break;
        }
        h.tick();
    }
    assert(got_ptw && "PTW dirty snoop hit did not respond!");

    // 4b. PTW snoop MISS on uncached line
    uint64_t ptw_pa_miss = 0x80099100ULL;
    got_ptw = false;
    for (int i = 0; i < 10; i++) {
        h.clear_inputs();
        h.dut.ptw_snoop_req_valid_i = 1;
        h.dut.ptw_snoop_pa_i        = ptw_pa_miss;
        h.dut.eval();
        if (h.dut.ptw_snoop_rsp_valid_o) {
            assert(h.dut.ptw_snoop_dirty_hit_o == 0);
            got_ptw = true;
            h.tick();
            break;
        }
        h.tick();
    }
    assert(got_ptw && "PTW dirty snoop miss did not respond!");

    // 4c. 5th line in Set 4 triggers dirty WBB eviction -> verify exact dirty data lands in DRAM!
    uint64_t pa5 = set4_base + 4 * 0x1000ULL;
    h.warm_line(pa5, MESI_E);
    // Let WBB drain to DRAM
    for (int i = 0; i < 20; i++) { h.clear_inputs(); h.tick(); }
    int evicted_matches = 0;
    for (int w = 0; w < 4; w++) {
        uint64_t la = (set4_base + uint64_t(w) * 0x1000ULL) >> 6;
        uint64_t expected = 0xD100000000000000ULL | (uint64_t(w) << 32) | 0xBEEFULL;
        if (h.line_ref(la)[1] == expected) evicted_matches++;
    }
    assert(evicted_matches == 1 && "Dirty WBB 1-cycle 8-bank victim readout did not write exact dirty line to DRAM!");

    // 4d. FENCE.I clean-all sweep (UP mode): must flush remaining 3 dirty lines to DRAM cleanly!
    if (!TEST_SMP_EN) {
        bool clean_done = false;
        for (int i = 0; i < 600; i++) {
            h.clear_inputs();
            h.dut.dcache_clean_all_req_i = 1;
            h.dut.eval();
            if (h.dut.dcache_clean_all_done_o) { clean_done = true; h.tick(); break; }
            h.tick();
        }
        assert(clean_done && "dcache_clean_all_req_i did not complete!");
        int total_flushed = 0;
        for (int w = 0; w < 4; w++) {
            uint64_t la = (set4_base + uint64_t(w) * 0x1000ULL) >> 6;
            uint64_t expected = 0xD100000000000000ULL | (uint64_t(w) << 32) | 0xBEEFULL;
            if (h.line_ref(la)[1] == expected) total_flushed++;
        }
        assert(total_flushed == 4 && "FENCE.I clean-all missed flushing a dirty line!");
    }

    std::printf("  [PASS] Test 4 (SMP=%d): Store drain + PTW snoop handshake + WBB 8-bank victim + Clean-All\n", TEST_SMP_EN);
}

// =============================================================================
// Test 4B ([P2-1] / [P0-1]): PTW Dirty-Snoop vs Concurrent m2_l0 / m2_l1
// Dirty-Victim Eviction & T-1 Already-Pending wbb_data_pend_q Race (Pre-Poisoned WBB)
// =============================================================================
static void test_p01_ptw_wbb_pending_race() {
    auto drain_store = [](L1dHarness& h, uint64_t pa, uint64_t val) {
        bool done = false;
        for (int cyc = 0; cyc < 16; cyc++) {
            h.clear_inputs();
            h.dut.store_drain_valid_i = 1;
            h.dut.store_drain_pa_i    = pa;
            h.dut.store_drain_mask_i  = 0xFF;
            h.dut.store_drain_data_i  = val;
            h.dut.eval();
            if (h.dut.store_drain_done_o) { done = true; h.tick(); break; }
            h.tick();
        }
        assert(done && "Helper drain_store timed out!");
    };

    auto touch_load0 = [](L1dHarness& h, uint64_t pa) {
        h.clear_inputs();
        h.dut.load0_req_valid_i = 1;
        h.dut.load0_req_pa_i    = pa;
        h.dut.load0_req_size_i  = SZ_D;
        h.dut.eval();
        assert(h.dut.load0_req_ready_o == 1);
        h.tick();
        h.clear_inputs();
        h.dut.eval();
        assert(h.dut.load0_rsp_valid_o == 1 && h.dut.load0_rsp_hit_o == 1);
        h.tick();
    };

    // Pre-poison BOTH WBB slots (0 & 1) with recognizable unrelated garbage data
    // by evicting two dirty dummy lines into WBB and letting them drain to DRAM.
    auto prepoison_wbb = [&](L1dHarness& h, uint64_t base_set_pa, uint64_t poison0, uint64_t poison1) {
        for (int w = 0; w < 4; w++) {
            uint64_t pa = base_set_pa + uint64_t(w) * 0x1000ULL;
            h.warm_line(pa, MESI_E);
            drain_store(h, pa + 8, (w == 0) ? poison0 : ((w == 1) ? poison1 : (poison0 ^ 0x5555ULL)));
        }
        // Evict 2 dirty lines through WBB slots 0 & 1 (hold bus_wr_req_ready_i=0 until both slots fill)
        h.warm_line(base_set_pa + 4 * 0x1000ULL, MESI_E);
        h.warm_line(base_set_pa + 5 * 0x1000ULL, MESI_E);
        for (int i = 0; i < 20; i++) { h.clear_inputs(); h.tick(); }
        assert(h.dut.wbb_full_o == 0);
    };

    // --- Subtest 4e: Concurrent m2_l0 dirty-victim eviction + continuous load stream (no starvation!) ---
    {
        L1dHarness h;
        h.reset();
        const uint64_t poison0 = 0xBAD0DEAD00001111ULL;
        const uint64_t poison1 = 0xBAD0DEAD00002222ULL;
        prepoison_wbb(h, 0x80020000ULL, poison0, poison1);

        // Fill Set 5 (0x140 >> 6 = 5) with 4 dirty PTE lines; touch ways 1,2,3 so Way 0 is PLRU victim
        const uint64_t set5_base = 0x80030140ULL;
        uint64_t pte_vals[4];
        for (int w = 0; w < 4; w++) {
            uint64_t pa = set5_base + uint64_t(w) * 0x1000ULL;
            pte_vals[w] = 0x00000000805700CFULL | (uint64_t(w + 1) << 40);
            h.warm_line(pa, MESI_E);
            drain_store(h, pa + 8, pte_vals[w]);
        }
        // Make Way 0 the exact PLRU victim (touch way 1, way 2, way 3 -> PLRU root=0, left=0 -> Way 0)
        touch_load0(h, set5_base + 1 * 0x1000ULL);
        touch_load0(h, set5_base + 2 * 0x1000ULL);
        touch_load0(h, set5_base + 3 * 0x1000ULL);
        // Warm an unrelated line on Set 8 to drive continuous background demand loads (anti-starvation check)
        const uint64_t bg_pa = 0x80040200ULL;
        h.warm_line(bg_pa, MESI_E);

        // Cycle T-1: Launch missing 5th line on load0 -> enters M2 on Cycle T and evicts Way 0 dirty PTE!
        const uint64_t miss_pa = set5_base + 4 * 0x1000ULL;
        h.clear_inputs();
        h.dut.bus_wr_req_ready_i = 0; // Hold WBB writeback so victim remains in WBB for PTW snoop!
        h.dut.load0_req_valid_i  = 1;
        h.dut.load0_req_pa_i     = miss_pa;
        h.dut.load0_req_lq_idx_i = 6;
        h.dut.eval();
        assert(h.dut.load0_req_ready_o == 1);
        h.tick();

        // Cycle T..T+12: On exact Cycle T (m2_l0_q.valid == 1 evicting Way 0), assert PTW snoop on Way 0 +8
        // while ALSO continuously driving back-to-back demand loads on bg_pa to prove zero PTW starvation!
        bool got_ptw = false;
        for (int cyc = 0; cyc < 16; cyc++) {
            h.clear_inputs();
            h.dut.bus_wr_req_ready_i    = 0;
            h.dut.ptw_snoop_req_valid_i = 1;
            h.dut.ptw_snoop_pa_i        = set5_base + 8; // Exact evicted dirty Way 0 PTE!
            h.dut.load0_req_valid_i     = 1;
            h.dut.load0_req_pa_i        = bg_pa;
            h.dut.load0_req_lq_idx_i    = 7;
            h.dut.load1_req_valid_i     = 1;
            h.dut.load1_req_pa_i        = bg_pa + 16;
            h.dut.load1_req_lq_idx_i    = 8;
            h.dut.eval();
            if (h.dut.ptw_snoop_rsp_valid_o) {
                assert(h.dut.ptw_snoop_dirty_hit_o == 1 &&
                       "[P0-1/m2_l0] PTW returned false miss on dirty evicted PTE!");
                assert(h.dut.ptw_snoop_data_o != poison0 && h.dut.ptw_snoop_data_o != poison1 &&
                       "[P0-1/m2_l0] PTW read stale poisoned WBB garbage while wbb_data_pend_q==1!");
                assert(h.dut.ptw_snoop_data_o == pte_vals[0] &&
                       "[P0-1/m2_l0] PTW dirty snoop data mismatch on concurrent m2_l0 eviction!");
                got_ptw = true;
                h.tick();
                break;
            }
            h.tick();
        }
        assert(got_ptw && "[P0-1/m2_l0] PTW dirty snoop starved or never responded!");
    }

    // --- Subtest 4f: Concurrent m2_l1 dirty-victim eviction of PTW-snooped PTE line ---
    {
        L1dHarness h;
        h.reset();
        const uint64_t poison0 = 0xBAD0CAFE00003333ULL;
        const uint64_t poison1 = 0xBAD0CAFE00004444ULL;
        prepoison_wbb(h, 0x80020000ULL, poison0, poison1);

        // Fill Set 6 (0x180 >> 6 = 6) with 4 dirty PTE lines; make Way 0 PLRU victim
        const uint64_t set6_base = 0x80050180ULL;
        uint64_t pte_vals[4];
        for (int w = 0; w < 4; w++) {
            uint64_t pa = set6_base + uint64_t(w) * 0x1000ULL;
            pte_vals[w] = 0x00000000806700DFULL | (uint64_t(w + 1) << 40);
            h.warm_line(pa, MESI_E);
            drain_store(h, pa + 8, pte_vals[w]);
        }
        touch_load0(h, set6_base + 1 * 0x1000ULL);
        touch_load0(h, set6_base + 2 * 0x1000ULL);
        touch_load0(h, set6_base + 3 * 0x1000ULL);

        // Cycle T-1: Launch missing 5th line on load1 ONLY -> enters m2_l1_q on Cycle T and evicts Way 0!
        const uint64_t miss_pa = set6_base + 4 * 0x1000ULL;
        h.clear_inputs();
        h.dut.bus_wr_req_ready_i = 0;
        h.dut.load1_req_valid_i  = 1;
        h.dut.load1_req_pa_i     = miss_pa;
        h.dut.load1_req_lq_idx_i = 9;
        h.dut.eval();
        assert(h.dut.load1_req_ready_o == 1);
        h.tick();

        // Cycle T..T+12: Assert PTW snoop on Way 0 +8 on exact Cycle T while m2_l1_q.valid == 1!
        bool got_ptw = false;
        for (int cyc = 0; cyc < 16; cyc++) {
            h.clear_inputs();
            h.dut.bus_wr_req_ready_i    = 0;
            h.dut.ptw_snoop_req_valid_i = 1;
            h.dut.ptw_snoop_pa_i        = set6_base + 8;
            h.dut.eval();
            if (h.dut.ptw_snoop_rsp_valid_o) {
                assert(h.dut.ptw_snoop_dirty_hit_o == 1 &&
                       "[P0-1/m2_l1] PTW returned false miss on dirty evicted PTE!");
                assert(h.dut.ptw_snoop_data_o != poison0 && h.dut.ptw_snoop_data_o != poison1 &&
                       "[P0-1/m2_l1] PTW read stale poisoned WBB garbage while wbb_data_pend_q==1!");
                assert(h.dut.ptw_snoop_data_o == pte_vals[0] &&
                       "[P0-1/m2_l1] PTW dirty snoop data mismatch on concurrent m2_l1 eviction!");
                got_ptw = true;
                h.tick();
                break;
            }
            h.tick();
        }
        assert(got_ptw && "[P0-1/m2_l1] PTW dirty snoop never responded!");
    }

    // --- Subtest 4g: T-1 already-pending wbb_data_pend_q==1 overlap with PTW snoop ---
    {
        L1dHarness h;
        h.reset();
        const uint64_t poison0 = 0xBAD0F00D00005555ULL;
        const uint64_t poison1 = 0xBAD0F00D00006666ULL;
        prepoison_wbb(h, 0x80020000ULL, poison0, poison1);

        // Fill Set 7 (0x1C0 >> 6 = 7) with 4 dirty PTE lines; make Way 0 PLRU victim
        const uint64_t set7_base = 0x800601C0ULL;
        uint64_t pte_vals[4];
        for (int w = 0; w < 4; w++) {
            uint64_t pa = set7_base + uint64_t(w) * 0x1000ULL;
            pte_vals[w] = 0x00000000807700EFULL | (uint64_t(w + 1) << 40);
            h.warm_line(pa, MESI_E);
            drain_store(h, pa + 8, pte_vals[w]);
        }
        touch_load0(h, set7_base + 1 * 0x1000ULL);
        touch_load0(h, set7_base + 2 * 0x1000ULL);
        touch_load0(h, set7_base + 3 * 0x1000ULL);

        // Cycle T-2: Launch missing 5th line on load0
        const uint64_t miss_pa = set7_base + 4 * 0x1000ULL;
        h.clear_inputs();
        h.dut.bus_wr_req_ready_i = 0;
        h.dut.load0_req_valid_i  = 1;
        h.dut.load0_req_pa_i     = miss_pa;
        h.dut.load0_req_lq_idx_i = 10;
        h.dut.eval();
        assert(h.dut.load0_req_ready_o == 1);
        h.tick();
        // Cycle T-1: m2_l0 misses and sets wbb_data_pend_q[slot] <= 1 (PTW not yet asserted)
        h.clear_inputs();
        h.dut.bus_wr_req_ready_i = 0;
        h.tick();

        // Cycle T: wbb_data_pend_q[slot] is ALREADY 1; assert PTW snoop on exact evicted Way 0 PTE!
        bool got_ptw = false;
        for (int cyc = 0; cyc < 16; cyc++) {
            h.clear_inputs();
            h.dut.bus_wr_req_ready_i    = 0;
            h.dut.ptw_snoop_req_valid_i = 1;
            h.dut.ptw_snoop_pa_i        = set7_base + 8;
            h.dut.eval();
            if (h.dut.ptw_snoop_rsp_valid_o) {
                assert(h.dut.ptw_snoop_dirty_hit_o == 1 &&
                       "[P0-1/T-1] PTW returned false miss on already-pending WBB victim!");
                assert(h.dut.ptw_snoop_data_o != poison0 && h.dut.ptw_snoop_data_o != poison1 &&
                       "[P0-1/T-1] PTW read stale poisoned WBB garbage!");
                assert(h.dut.ptw_snoop_data_o == pte_vals[0] &&
                       "[P0-1/T-1] PTW dirty snoop data mismatch on T-1 pending WBB!");
                got_ptw = true;
                h.tick();
                break;
            }
            h.tick();
        }
        assert(got_ptw && "[P0-1/T-1] PTW dirty snoop never responded!");
    }

    std::printf("  [PASS] Test 4B (SMP=%d): [P2-1]/[P0-1] PTW dirty snoop vs m2_l0/m2_l1/T-1 wbb_data_pend_q race (pre-poisoned WBB)\n", TEST_SMP_EN);
}

// =============================================================================
// Test 5: Multi-Seed Randomized 1R1W Bank Arbitration Torture (Independent Golden Mem)
// =============================================================================
static void test_random_torture(uint32_t seed) {
    L1dHarness h;
    h.reset();
    std::mt19937_64 rng(seed);

    // 16 cache lines across 4 sets (4 ways + conflict evictions!)
    std::map<uint64_t, std::array<uint64_t, 8>> golden;
    std::vector<uint64_t> lines;
    for (int s = 0; s < 4; s++) {
        for (int t = 0; t < 6; t++) {
            uint64_t pa = 0x80020000ULL + (uint64_t(t) << 12) + (uint64_t(s) << 6);
            lines.push_back(pa >> 6);
            auto& dl = h.line_ref(pa >> 6);
            for (int b = 0; b < 8; b++) dl[b] = rng();
            golden[pa >> 6] = dl;
        }
    }

    int loads_ok = 0, stores_ok = 0, ptws_ok = 0, snoops_ok = 0;
    for (int op = 0; op < 250; op++) {
        int kind = rng() % 10;
        uint64_t la = lines[rng() % lines.size()];
        uint64_t bank = rng() % 8;
        uint64_t pa = (la << 6) | (bank << 3);

        if (kind < 5) {
            // Single or dual load (with sub-word sizes)
            uint8_t sz0 = rng() % 4;
            uint64_t off0 = (sz0 == SZ_D) ? 0 : (sz0 == SZ_W ? (rng() % 2) * 4 : (sz0 == SZ_H ? (rng() % 4) * 2 : rng() % 8));
            bool sext0 = rng() & 1;
            uint64_t p0 = pa + off0;
            uint64_t exp0 = fmt_load(golden[la][bank], p0, sz0, sext0);

            bool do_dual = (rng() & 1);
            uint64_t la1 = lines[rng() % lines.size()];
            uint64_t bank1 = rng() % 8;
            uint64_t p1 = (la1 << 6) | (bank1 << 3);
            uint64_t exp1 = golden[la1][bank1];

            bool l0_acc = false, l1_acc = !do_dual;
            bool l0_done = false, l1_done = !do_dual;
            for (int cyc = 0; cyc < 40 && !(l0_done && l1_done); cyc++) {
                h.clear_inputs();
                if (!l0_acc) {
                    h.dut.load0_req_valid_i = 1; h.dut.load0_req_pa_i = p0; h.dut.load0_req_size_i = sz0;
                    h.dut.load0_req_sign_ext_i = sext0; h.dut.load0_req_lq_idx_i = 1; h.dut.load0_req_rob_idx_i = 1;
                }
                if (!l1_acc) {
                    h.dut.load1_req_valid_i = 1; h.dut.load1_req_pa_i = p1; h.dut.load1_req_size_i = SZ_D;
                    h.dut.load1_req_sign_ext_i = 0; h.dut.load1_req_lq_idx_i = 2; h.dut.load1_req_rob_idx_i = 2;
                }
                h.dut.eval();
                if (!l0_acc && h.dut.load0_req_ready_o) l0_acc = true;
                if (!l1_acc && h.dut.load1_req_ready_o) l1_acc = true;
                if (h.dut.load0_rsp_valid_o && h.dut.load0_rsp_lq_idx_o == 1) {
                    if (h.dut.load0_rsp_retry_o) { l0_acc = false; }
                    else if (h.dut.load0_rsp_hit_o) { assert(h.dut.load0_rsp_data_o == exp0); l0_done = true; loads_ok++; }
                }
                if (h.dut.load1_rsp_valid_o && h.dut.load1_rsp_lq_idx_o == 2) {
                    if (h.dut.load1_rsp_retry_o) { l1_acc = false; }
                    else if (h.dut.load1_rsp_hit_o) { assert(h.dut.load1_rsp_data_o == exp1); l1_done = true; loads_ok++; }
                }
                if (h.dut.refill_comp_valid_o) {
                    if (h.dut.refill_comp_lq_idx_o == 1 && !l0_done) { assert(h.dut.refill_comp_data_o == exp0); l0_done = true; loads_ok++; }
                    if (h.dut.refill_comp_lq_idx_o == 2 && !l1_done) { assert(h.dut.refill_comp_data_o == exp1); l1_done = true; loads_ok++; }
                }
                h.tick();
            }
            assert(l0_done && l1_done && "Random torture load timed out!");
        } else if (kind < 8) {
            // Byte-masked store drain
            uint8_t mask = uint8_t(1 + (rng() % 255));
            uint64_t val = rng();
            bool done = false;
            for (int cyc = 0; cyc < 40 && !done; cyc++) {
                h.clear_inputs();
                h.dut.store_drain_valid_i = 1;
                h.dut.store_drain_pa_i    = pa;
                h.dut.store_drain_mask_i  = mask;
                h.dut.store_drain_data_i  = val;
                h.dut.eval();
                if (h.dut.store_drain_done_o) { done = true; }
                h.tick();
            }
            assert(done && "Random torture store timed out!");
            for (int b = 0; b < 8; b++) {
                if ((mask >> b) & 1) {
                    golden[la][bank] = (golden[la][bank] & ~(0xFFULL << (b*8))) | (val & (0xFFULL << (b*8)));
                }
            }
            stores_ok++;
        } else if (kind == 8) {
            // PTW dirty snoop check: if hit, MUST match golden!
            bool done = false;
            for (int cyc = 0; cyc < 20 && !done; cyc++) {
                h.clear_inputs();
                h.dut.ptw_snoop_req_valid_i = 1;
                h.dut.ptw_snoop_pa_i        = pa;
                h.dut.eval();
                if (h.dut.ptw_snoop_rsp_valid_o) {
                    if (h.dut.ptw_snoop_dirty_hit_o) {
                        assert(h.dut.ptw_snoop_data_o == golden[la][bank] && "PTW dirty snoop data mismatch in torture!");
                    }
                    done = true;
                    ptws_ok++;
                }
                h.tick();
            }
            assert(done);
        } else {
            // External SNOOP_GETM (dirty writeback to DRAM on dirty hit)
            bool sent = false, got = false;
            for (int cyc = 0; cyc < 30 && !got; cyc++) {
                h.clear_inputs();
                if (!sent) {
                    h.dut.snoop_req_valid_i = 1; h.dut.snoop_req_addr_i = la; h.dut.snoop_req_type_i = 3;
                }
                h.dut.eval();
                if (!sent && h.dut.snoop_req_ready_o) sent = true;
                if (h.dut.snoop_rsp_valid_o) {
                    if (h.dut.snoop_rsp_has_data_o) {
                        auto& dl = h.line_ref(la);
                        for (int b = 0; b < 8; b++) {
                            uint64_t w = uint64_t(h.dut.snoop_rsp_data_o[2*b]) | (uint64_t(h.dut.snoop_rsp_data_o[2*b + 1]) << 32);
                            assert(w == golden[la][b] && "Snoop dirty readout diverged from golden!");
                            dl[b] = w;
                        }
                    }
                    got = true;
                    snoops_ok++;
                }
                h.tick();
            }
            assert(got);
        }
    }
    std::printf("  [PASS] Test 5 (SMP=%d, seed=0x%x): Random torture (%d loads, %d stores, %d ptws, %d snoops)\n",
                TEST_SMP_EN, seed, loads_ok, stores_ok, ptws_ok, snoops_ok);
}

// =============================================================================
// Test 6: S3A-M3b Coherence-Safe 16-Entry L1D Stride/Stream Prefetcher
//   - Sequential +1 stride detection, 1-cycle hit on L+2, degree-2 advance L+3/L+4
//   - Non-unit +3 stride detection -> 1-cycle hit on L+9
//   - Strict 4-KiB page-boundary abort (off 62,63 MUST NOT prefetch next page)
//   - Strict non-DRAM / MMIO denial (0x1000_0000 region never prefetched)
//   - Snoop invalidation coherence of a prefetched line
// =============================================================================
static void test_s3a_m3_stride_prefetcher() {
    L1dHarness h;
    h.reset();

    auto probe_hit = [&](uint64_t pa, uint64_t& got_data) -> bool {
        for (int tries = 0; tries < 8; tries++) {
            h.clear_inputs();
            h.dut.load0_req_valid_i = 1;
            h.dut.load0_req_pa_i = pa;
            h.dut.load0_req_lq_idx_i = 4;
            h.dut.load0_req_size_i = SZ_D;
            h.dut.load0_req_rob_idx_i = 6;
            h.dut.load0_req_rob_epoch_i = 1;
            h.dut.eval();
            if (h.dut.load0_req_ready_o) {
                h.tick();
                h.clear_inputs();
                h.dut.eval();
                assert(h.dut.load0_rsp_valid_o == 1);
                bool hit = (h.dut.load0_rsp_hit_o != 0);
                got_data = h.dut.load0_rsp_data_o;
                h.tick();
                return hit;
            }
            h.tick();
        }
        assert(false && "probe_hit timed out waiting for load0_req_ready_o");
        return false;
    };

    // 6a. Sequential +1 stride -> L+2 prefetched, demand hit advances degree-2 to L+3 & L+4
    uint64_t base_seq = 0x80040000ULL;
    assert(h.warm_line(base_seq + 0x00) == h.line_ref((base_seq + 0x00) >> 6)[0]);
    assert(h.warm_line(base_seq + 0x40) == h.line_ref((base_seq + 0x40) >> 6)[0]);
    for (int i = 0; i < 16; i++) { h.clear_inputs(); h.tick(); }

    uint64_t got = 0;
    bool hit2 = probe_hit(base_seq + 0x80, got);
    assert(hit2 && "Expected +1 sequential prefetch hit on L+2!");
    assert(got == h.line_ref((base_seq + 0x80) >> 6)[0]);

    for (int i = 0; i < 20; i++) { h.clear_inputs(); h.tick(); }
    bool hit3 = probe_hit(base_seq + 0xC0, got);
    assert(hit3 && "Expected degree-2 prefetch hit on L+3 after timely hit on L+2!");
    assert(got == h.line_ref((base_seq + 0xC0) >> 6)[0]);
    bool hit4 = probe_hit(base_seq + 0x100, got);
    assert(hit4 && "Expected degree-2 prefetch hit on L+4 after timely hit on L+2!");
    assert(got == h.line_ref((base_seq + 0x100) >> 6)[0]);

    // 6b. Non-unit +3 stride -> prefetches off 9 after misses at off 0, 3, 6
    uint64_t base_s3 = 0x80050000ULL;
    assert(h.warm_line(base_s3 + 0 * 64) == h.line_ref((base_s3 + 0 * 64) >> 6)[0]);
    assert(h.warm_line(base_s3 + 3 * 64) == h.line_ref((base_s3 + 3 * 64) >> 6)[0]);
    assert(h.warm_line(base_s3 + 6 * 64) == h.line_ref((base_s3 + 6 * 64) >> 6)[0]);
    for (int i = 0; i < 16; i++) { h.clear_inputs(); h.tick(); }
    bool hit_s3 = probe_hit(base_s3 + 9 * 64, got);
    assert(hit_s3 && "Expected +3 stride prefetch hit on off 9!");
    assert(got == h.line_ref((base_s3 + 9 * 64) >> 6)[0]);

    // 6c. 4-KiB page boundary abort: off 62, 63 MUST NOT prefetch next page 0x80061000
    uint64_t p_end = 0x80060F80ULL; // off 62
    uint64_t p_nxt = 0x80061000ULL; // next 4 KiB page!
    assert(h.warm_line(p_end) == h.line_ref(p_end >> 6)[0]);
    assert(h.warm_line(p_end + 0x40) == h.line_ref((p_end + 0x40) >> 6)[0]);
    for (int i = 0; i < 16; i++) {
        h.clear_inputs();
        h.dut.eval();
        if (h.dut.bus_rd_req_valid_o) {
            assert(h.dut.bus_rd_req_addr_o != (p_nxt >> 6) && "Prefetch crossed 4-KiB page boundary!");
        }
        h.tick();
    }
    bool hit_nxt = probe_hit(p_nxt, got);
    assert(!hit_nxt && "Next 4-KiB page must NOT be prefetched across page boundary!");
    for (int i = 0; i < 12; i++) { h.clear_inputs(); h.tick(); }

    // 6d. Non-DRAM / MMIO region (0x1000_0000) MUST NEVER trigger prefetch bus requests
    uint64_t mmio_base = 0x10000000ULL;
    assert(h.warm_line(mmio_base + 0x00) == h.line_ref((mmio_base + 0x00) >> 6)[0]);
    assert(h.warm_line(mmio_base + 0x40) == h.line_ref((mmio_base + 0x40) >> 6)[0]);
    for (int i = 0; i < 16; i++) {
        h.clear_inputs();
        h.dut.eval();
        assert(h.dut.bus_rd_req_valid_o == 0 && "Prefetcher issued illegal bus read to non-DRAM/MMIO!");
        h.tick();
    }

    // 6e. Snoop invalidation coherence of a prefetched line
    uint64_t base_coh = 0x80070000ULL;
    assert(h.warm_line(base_coh + 0x00) == h.line_ref((base_coh + 0x00) >> 6)[0]);
    assert(h.warm_line(base_coh + 0x40) == h.line_ref((base_coh + 0x40) >> 6)[0]);
    for (int i = 0; i < 16; i++) { h.clear_inputs(); h.tick(); }
    // Snoop-invalidate prefetched line base_coh + 0x80 and mutate DRAM backing value
    uint64_t inv_la = (base_coh + 0x80) >> 6;
    bool s_sent = false, s_done = false;
    for (int i = 0; i < 20 && !s_done; i++) {
        h.clear_inputs();
        if (!s_sent) {
            h.dut.snoop_req_valid_i = 1;
            h.dut.snoop_req_addr_i  = inv_la;
            h.dut.snoop_req_type_i  = 1; // SNOOP_INV
        }
        h.dut.eval();
        if (!s_sent && h.dut.snoop_req_ready_o) s_sent = true;
        if (h.dut.snoop_rsp_valid_o) s_done = true;
        h.tick();
    }
    assert(s_done && "Snoop invalidation of prefetched line timed out!");
    h.line_ref(inv_la)[0] = 0xDEADBEEFCAFE0001ULL;
    uint64_t fresh = h.warm_line(base_coh + 0x80);
    assert(fresh == 0xDEADBEEFCAFE0001ULL && "Stale prefetched line survived SNOOP_INV!");

    // 6f. [P1-1] Sub-4 KiB PMP prefetcher gate (pmp_any_sub4k_i == 1 suppresses COH_GETS prefetch)
    {
        uint64_t base_s4k = 0x80080000ULL;
        auto warm_with_sub4k = [&](uint64_t pa, bool sub4k) -> uint64_t {
            // Issue demand load while holding pmp_any_sub4k_i = sub4k on every cycle
            bool req_done = false, rsp_done = false;
            uint64_t val = 0;
            for (int cyc = 0; cyc < 40 && !rsp_done; cyc++) {
                h.clear_inputs();
                h.dut.pmp_any_sub4k_i = sub4k ? 1 : 0;
                if (!req_done) {
                    h.dut.load0_req_valid_i = 1;
                    h.dut.load0_req_pa_i = pa;
                    h.dut.load0_req_lq_idx_i = 5;
                    h.dut.load0_req_size_i = SZ_D;
                    h.dut.load0_req_rob_idx_i = 7;
                    h.dut.load0_req_rob_epoch_i = 1;
                }
                h.dut.eval();
                if (!req_done && h.dut.load0_req_ready_o) req_done = true;
                if (sub4k && h.dut.bus_rd_req_valid_o) {
                    // Only the explicit demand line may be requested on the bus while pmp_any_sub4k_i == 1!
                    assert(h.dut.bus_rd_req_addr_o == (pa >> 6) &&
                           "[P1-1] Prefetcher issued speculative COH_GETS while pmp_any_sub4k_i=1!");
                }
                if (h.dut.load0_rsp_valid_o && h.dut.load0_rsp_hit_o) {
                    val = h.dut.load0_rsp_data_o;
                    rsp_done = true;
                }
                if (h.dut.refill_comp_valid_o) {
                    val = h.dut.refill_comp_data_o;
                    rsp_done = true;
                }
                h.tick();
            }
            assert(rsp_done && "warm_with_sub4k timed out");
            return val;
        };

        assert(warm_with_sub4k(base_s4k + 0x00, true) == h.line_ref((base_s4k + 0x00) >> 6)[0]);
        assert(warm_with_sub4k(base_s4k + 0x40, true) == h.line_ref((base_s4k + 0x40) >> 6)[0]);
        assert(warm_with_sub4k(base_s4k + 0x80, true) == h.line_ref((base_s4k + 0x80) >> 6)[0]);
        for (int i = 0; i < 20; i++) {
            h.clear_inputs();
            h.dut.pmp_any_sub4k_i = 1;
            h.dut.eval();
            assert(h.dut.bus_rd_req_valid_o == 0 &&
                   "[P1-1] Prefetcher issued COH_GETS on trained stride while pmp_any_sub4k_i=1!");
            h.tick();
        }
        // Probe base_s4k + 0xC0 -> MUST MISS (not prefetched!)
        bool hit_blocked = probe_hit(base_s4k + 0xC0, got);
        assert(!hit_blocked && "[P1-1] Line base_s4k+0xC0 was prefetched despite pmp_any_sub4k_i=1!");
        for (int i = 0; i < 12; i++) { h.clear_inputs(); h.tick(); }

        // Clear pmp_any_sub4k_i = 0 on fresh DRAM page -> normal stride prefetching immediately resumes!
        uint64_t base_ok = 0x80090000ULL;
        assert(h.warm_line(base_ok + 0x00) == h.line_ref((base_ok + 0x00) >> 6)[0]);
        assert(h.warm_line(base_ok + 0x40) == h.line_ref((base_ok + 0x40) >> 6)[0]);
        for (int i = 0; i < 16; i++) { h.clear_inputs(); h.tick(); }
        bool hit_resumed = probe_hit(base_ok + 0x80, got);
        assert(hit_resumed && "[P1-1] Prefetcher failed to resume when pmp_any_sub4k_i=0!");
        assert(got == h.line_ref((base_ok + 0x80) >> 6)[0]);
    }

    std::printf("  [PASS] Test 6 (SMP=%d): S3A-M3b Stride Prefetcher (+1/+3 stride, 4KiB abort, MMIO denial, SNOOP_INV, [P1-1] pmp_any_sub4k gate)\n",
                TEST_SMP_EN);
}

// -----------------------------------------------------------------------------
// Test 7 (S3B-M2b): Zicboz cbo.zero 64B Cache-Block Zeroing (Hit-M, Hit-S
// COH_UPGRADE, Cold Miss COH_GETM, Dirty-Victim Eviction, WBB Hit)
// -----------------------------------------------------------------------------
static void test_s3b_m2b_cbo_zero() {
    L1dHarness h;
    h.reset();

    auto issue_cbo_zero = [&](uint64_t pa, bool *saw_upgrade, bool *saw_getm) {
        bool done = false;
        if (saw_upgrade) *saw_upgrade = false;
        if (saw_getm) *saw_getm = false;
        for (int cyc = 0; cyc < 120 && !done; cyc++) {
            h.clear_inputs();
            h.dut.store_drain_valid_i       = 1;
            h.dut.store_drain_sq_idx_i      = 2;
            h.dut.store_drain_pa_i          = pa;
            h.dut.store_drain_mask_i        = 0x01; // Intentionally non-0xFF; RTL must force 8'hFF
            h.dut.store_drain_data_i        = 0xDEADBEEFCAFEBABEULL; // Intentionally non-0; RTL must force 0
            h.dut.store_drain_is_cbo_zero_i = 1;
            h.dut.eval();
            if (h.dut.bus_rd_req_valid_o && h.dut.bus_rd_req_addr_o == (pa >> 6)) {
                if (h.dut.bus_rd_req_op_o == COH_UPGRADE && saw_upgrade) *saw_upgrade = true;
                if (h.dut.bus_rd_req_op_o == COH_GETM    && saw_getm)    *saw_getm    = true;
            }
            if (h.dut.store_drain_done_o) {
                done = true;
            }
            h.tick();
        }
        assert(done && "S3B-M2b cbo.zero timed out!");
    };

    auto read_word = [&](uint64_t pa) -> uint64_t {
        bool issued = false;
        for (int cyc = 0; cyc < 80; cyc++) {
            h.clear_inputs();
            if (!issued) {
                h.dut.load0_req_valid_i     = 1;
                h.dut.load0_req_pa_i        = pa;
                h.dut.load0_req_lq_idx_i    = 3;
                h.dut.load0_req_size_i      = SZ_D;
                h.dut.load0_req_rob_idx_i   = 5;
                h.dut.load0_req_rob_epoch_i = 1;
            }
            h.dut.eval();
            if (!issued && h.dut.load0_req_ready_o) issued = true;
            if (h.dut.load0_rsp_valid_o && h.dut.load0_rsp_hit_o) {
                uint64_t v = h.dut.load0_rsp_data_o;
                h.tick();
                return v;
            }
            if (h.dut.refill_comp_valid_o) {
                uint64_t v = h.dut.refill_comp_data_o;
                h.tick();
                return v;
            }
            h.tick();
        }
        assert(false && "read_word timed out in Test 7!");
        return 0;
    };

    auto verify_line_all_zero = [&](uint64_t line_pa) {
        for (int b = 0; b < 8; b++) {
            uint64_t got = read_word(line_pa + uint64_t(b) * 8ULL);
            if (got != 0ULL) {
                std::fprintf(stderr, "FAIL cbo.zero: PA=0x%llx bank %d expected 0 got 0x%016llx\n",
                             (unsigned long long)line_pa, b, (unsigned long long)got);
                std::abort();
            }
        }
    };

    auto verify_line_nonzero = [&](uint64_t line_pa) {
        uint64_t exp = h.line_ref(line_pa >> 6)[0];
        uint64_t got = read_word(line_pa);
        assert(got == exp && exp != 0ULL && "Adjacent line corrupted by cbo.zero!");
    };

    // 7a. Cold Miss (COH_GETM) with unaligned offset (+0x23) -> all 64B zeroed, adjacent lines intact
    const uint64_t line_cold = 0x80100040ULL;
    const uint64_t line_adj0 = 0x80100000ULL;
    const uint64_t line_adj1 = 0x80100080ULL;
    bool saw_upg = false, saw_getm = false;
    issue_cbo_zero(line_cold + 0x23ULL, &saw_upg, &saw_getm);
    if (TEST_SMP_EN) assert(saw_getm && "cbo.zero cold miss must issue COH_GETM in SMP!");
    verify_line_all_zero(line_cold);
    verify_line_nonzero(line_adj0);
    verify_line_nonzero(line_adj1);

    // 7b. Hit-in-M: write a non-zero store into line_hitm (dirty in M), then cbo.zero with unaligned +0x3F
    const uint64_t line_hitm = 0x80101000ULL;
    for (int cyc = 0; cyc < 80; cyc++) {
        h.clear_inputs();
        h.dut.store_drain_valid_i = 1;
        h.dut.store_drain_pa_i    = line_hitm + 0x18ULL;
        h.dut.store_drain_mask_i  = 0xFF;
        h.dut.store_drain_data_i  = 0x1122334455667788ULL;
        h.dut.eval();
        bool d = h.dut.store_drain_done_o;
        h.tick();
        if (d) break;
    }
    assert(read_word(line_hitm + 0x18ULL) == 0x1122334455667788ULL);
    issue_cbo_zero(line_hitm + 0x3FULL, &saw_upg, &saw_getm);
    assert(!saw_upg && !saw_getm && "cbo.zero hit-in-M must not issue bus request!");
    verify_line_all_zero(line_hitm);

    // 7c. Hit-in-S (SMP=1): load line in MESI_S, then cbo.zero -> must COH_UPGRADE and zero all 64B
    const uint64_t line_hits = 0x80102000ULL;
    uint64_t orig_s = h.warm_line(line_hits, MESI_S);
    assert(orig_s != 0ULL);
    issue_cbo_zero(line_hits + 0x0DULL, &saw_upg, &saw_getm);
    if (TEST_SMP_EN) assert(saw_upg && "cbo.zero hit-in-S must issue COH_UPGRADE in SMP!");
    verify_line_all_zero(line_hits);

    // 7d. Dirty-victim eviction + WBB hit: fill all 4 ways of Set 5 with dirty lines, evict Way 0 into WBB,
    //     and immediately hit WBB with cbo.zero (while bus_wr_req_ready_i is stalled) -> DRAM gets 8x0!
    const uint64_t set5_base = 0x80110000ULL + (5ULL << 6);
    for (int w = 0; w < 4; w++) {
        uint64_t lpa = set5_base + (uint64_t(w) << 12);
        for (int cyc = 0; cyc < 80; cyc++) {
            h.clear_inputs();
            h.dut.store_drain_valid_i = 1;
            h.dut.store_drain_pa_i    = lpa + 0x20ULL;
            h.dut.store_drain_mask_i  = 0xFF;
            h.dut.store_drain_data_i  = 0xA5A5000000000000ULL | uint64_t(w + 1);
            h.dut.eval();
            bool d = h.dut.store_drain_done_o;
            h.tick();
            if (d) break;
        }
    }
    // 5th line in Set 5 via cbo.zero -> evicts dirty victim into WBB and zeroes 5th line
    const uint64_t line_5th = set5_base + (4ULL << 12);
    issue_cbo_zero(line_5th + 0x11ULL, &saw_upg, &saw_getm);
    verify_line_all_zero(line_5th);

    // Verify backing data + dirty state for line_cold, line_hitm, line_hits, line_5th:
    // - UP (SMP=0): dcache_clean_all sweeps all dirty lines to DRAM -> DRAM has 8x0
    // - SMP (SMP=1): dcache_clean_all only drains WBB, so verify each line via SNOOP_GETM (2'b11)
    //   returning snoop_rsp_was_dirty_o==1, snoop_rsp_has_data_o==1, and 512 bits of 0!
    if (!TEST_SMP_EN) {
        bool clean_done = false;
        for (int cyc = 0; cyc < 4000 && !clean_done; cyc++) {
            h.clear_inputs();
            h.dut.dcache_clean_all_req_i = 1;
            h.dut.eval();
            if (h.dut.dcache_clean_all_done_o) clean_done = true;
            h.tick();
        }
        assert(clean_done && "dcache_clean_all timed out in Test 7!");
        for (int i = 0; i < 40; i++) { h.clear_inputs(); h.tick(); }
        for (uint64_t lpa : {line_cold, line_hitm, line_hits, line_5th}) {
            const auto &ln = h.line_ref(lpa >> 6);
            for (int b = 0; b < 8; b++) {
                assert(ln[b] == 0ULL && "DRAM backing store not zeroed after cbo.zero + clean!");
            }
        }
        // Evicted dirty victims in set 5 (ways 0..3) must retain their non-zero written words in DRAM
        for (int w = 0; w < 4; w++) {
            uint64_t lpa = set5_base + (uint64_t(w) << 12);
            const auto &ln = h.line_ref(lpa >> 6);
            assert(ln[4] == (0xA5A5000000000000ULL | uint64_t(w + 1)) &&
                   "Dirty victim corrupted during cbo.zero conflict eviction!");
        }
    } else {
        for (int i = 0; i < 40; i++) { h.clear_inputs(); h.tick(); }
        for (uint64_t lpa : {line_cold, line_hitm, line_hits, line_5th}) {
            bool snp_sent = false, snp_done = false;
            for (int cyc = 0; cyc < 40 && !snp_done; cyc++) {
                h.clear_inputs();
                if (!snp_sent) {
                    h.dut.snoop_req_valid_i = 1;
                    h.dut.snoop_req_addr_i  = lpa >> 6;
                    h.dut.snoop_req_type_i  = 3; // SNOOP_GETM (read + inv)
                }
                h.dut.eval();
                if (!snp_sent && h.dut.snoop_req_ready_o) snp_sent = true;
                if (h.dut.snoop_rsp_valid_o) {
                    assert(h.dut.snoop_rsp_has_data_o == 1 && "cbo.zero line missing data on SNOOP_GETM!");
                    assert(h.dut.snoop_rsp_was_dirty_o == 1 && "cbo.zero line not dirty on SNOOP_GETM!");
                    for (int w = 0; w < 16; w++) {
                        assert(h.dut.snoop_rsp_data_o[w] == 0u && "SNOOP_GETM data non-zero after cbo.zero!");
                    }
                    snp_done = true;
                }
                h.tick();
            }
            assert(snp_done && "SNOOP_GETM timed out in Test 7!");
        }
        // Confirm the evicted Set 5 victim retained its non-zero written word in DRAM
        int evicted_ok = 0;
        for (int w = 0; w < 4; w++) {
            uint64_t lpa = set5_base + (uint64_t(w) << 12);
            const auto &ln = h.line_ref(lpa >> 6);
            if (ln[4] == (0xA5A5000000000000ULL | uint64_t(w + 1))) evicted_ok++;
        }
        assert(evicted_ok >= 1 && "Expected at least one Set 5 dirty victim cleanly written back to DRAM!");
    }

    // 7e. Direct WBB hit by cbo.zero: hold bus_wr_req_ready_i=0 while evicting a dirty line into WBB,
    //     then issue cbo.zero to that exact victim line -> WBB entry becomes 512'd0 -> drain to DRAM!
    const uint64_t set6_base = 0x80120000ULL + (6ULL << 6);
    for (int w = 0; w < 4; w++) {
        uint64_t lpa = set6_base + (uint64_t(w) << 12);
        for (int cyc = 0; cyc < 80; cyc++) {
            h.clear_inputs();
            h.dut.store_drain_valid_i = 1;
            h.dut.store_drain_pa_i    = lpa + 0x08ULL;
            h.dut.store_drain_mask_i  = 0xFF;
            h.dut.store_drain_data_i  = 0x5A5A000000000000ULL | uint64_t(w + 1);
            h.dut.eval();
            bool d = h.dut.store_drain_done_o;
            h.tick();
            if (d) break;
        }
    }
    // Stall WBB drain while evicting Set 6 victim with a load miss to 5th line
    const uint64_t set6_5th = set6_base + (4ULL << 12);
    uint64_t evicted_wbb_line = 0;
    {
        bool ld_issued = false;
        for (int cyc = 0; cyc < 40; cyc++) {
            h.clear_inputs();
            h.dut.bus_wr_req_ready_i = 0; // hold WBB entry resident (not draining!)
            if (!ld_issued) {
                h.dut.load0_req_valid_i = 1;
                h.dut.load0_req_pa_i    = set6_5th;
                h.dut.load0_req_lq_idx_i = 1;
                h.dut.load0_req_size_i  = SZ_D;
                h.dut.load0_req_rob_idx_i = 2;
                h.dut.load0_req_rob_epoch_i = 1;
            }
            h.dut.eval();
            if (!ld_issued && h.dut.load0_req_ready_o) ld_issued = true;
            if (h.dut.bus_wr_req_valid_o) {
                evicted_wbb_line = h.dut.bus_wr_req_addr_o << 6;
                h.tick();
                break;
            }
            h.tick();
        }
    }
    assert(evicted_wbb_line != 0ULL && "Failed to trap dirty victim in WBB for Test 7e!");
    // Issue cbo.zero to evicted_wbb_line while bus_wr_req_ready_i stays 0 (hits WBB directly!)
    {
        bool cz_done = false;
        for (int cyc = 0; cyc < 40 && !cz_done; cyc++) {
            h.clear_inputs();
            h.dut.bus_wr_req_ready_i        = 0;
            h.dut.store_drain_valid_i       = 1;
            h.dut.store_drain_sq_idx_i      = 3;
            h.dut.store_drain_pa_i          = evicted_wbb_line + 0x15ULL;
            h.dut.store_drain_mask_i        = 0x01;
            h.dut.store_drain_data_i        = 0xBAD0ULL;
            h.dut.store_drain_is_cbo_zero_i = 1;
            h.dut.eval();
            if (h.dut.store_drain_done_o) cz_done = true;
            h.tick();
        }
        assert(cz_done && "cbo.zero WBB hit timed out in Test 7e!");
    }
    // Release WBB writeback and verify DRAM received all 8x0 for evicted_wbb_line!
    for (int i = 0; i < 40; i++) { h.clear_inputs(); h.tick(); }
    {
        const auto &ln = h.line_ref(evicted_wbb_line >> 6);
        for (int b = 0; b < 8; b++) {
            assert(ln[b] == 0ULL && "WBB hit cbo.zero did not zero all 512 bits before DRAM writeback!");
        }
    }

    std::printf("  [PASS] Test 7 (SMP=%d): S3B-M2b Zicboz cbo.zero (Cold Miss COH_GETM, Hit-M, Hit-S COH_UPGRADE, Dirty Eviction, WBB Hit)\n",
                TEST_SMP_EN);
}

static void test_issue29_snoop_gets_during_mshr_drain() {
    if (!TEST_SMP_EN) return;
    L1dHarness h;
    h.reset();

    // First bring line A (0x8050_0000) into L1D in Shared/Exclusive state so SNOOP_GETS has a target
    const uint64_t line_a = 0x80500000ULL;
    {
        bool sent = false, got_refill = false;
        for (int cyc = 0; cyc < 40 && !got_refill; cyc++) {
            h.clear_inputs();
            if (!sent) {
                h.dut.load0_req_valid_i = 1;
                h.dut.load0_req_pa_i    = line_a;
                h.dut.load0_req_lq_idx_i = 0;
                h.dut.load0_req_size_i  = SZ_D;
                h.dut.load0_req_rob_idx_i = 1;
                h.dut.load0_req_rob_epoch_i = 1;
            }
            h.dut.eval();
            if (!sent && h.dut.load0_req_ready_o) sent = true;
            if (h.dut.refill_comp_valid_o) got_refill = true;
            h.tick();
        }
        assert(got_refill && "Issue #29 setup: line_a refill timed out!");
    }

    // Continuously stream 4-waiter MSHR refills on distinct lines (line_b + k*64) while
    // presenting SNOOP_GETS on line_a during MSHR_DRAIN_WAITERS. Assert acceptance <= 10 cycles!
    int max_gets_wait = 0;
    int gets_accepted_during_drain = 0;
    for (int round = 0; round < 4; round++) {
        uint64_t line_b = 0x80510000ULL + uint64_t(round) * 64ULL;
        // Issue 4 loads to the same cold line_b (4 waiters on 1 MSHR!)
        int issued = 0;
        for (int cyc = 0; cyc < 20 && issued < 4; cyc++) {
            h.clear_inputs();
            h.dut.load0_req_valid_i = 1;
            h.dut.load0_req_pa_i    = line_b + uint64_t(issued) * 8ULL;
            h.dut.load0_req_lq_idx_i = uint8_t(issued + 1);
            h.dut.load0_req_size_i  = SZ_D;
            h.dut.load0_req_rob_idx_i = uint8_t(2 + issued);
            h.dut.load0_req_rob_epoch_i = 1;
            h.dut.eval();
            if (h.dut.load0_req_ready_o) issued++;
            h.tick();
        }
        assert(issued == 4 && "Issue #29: failed to issue 4 waiters on cold line_b!");

        // Wait until first waiter drains (MSHR_DRAIN_WAITERS active!), then assert SNOOP_GETS
        bool snoop_active = false;
        int wait_cyc = 0;
        bool snoop_acc = false;
        for (int cyc = 0; cyc < 40; cyc++) {
            h.clear_inputs();
            if (snoop_active && !snoop_acc) {
                h.dut.snoop_req_valid_i = 1;
                h.dut.snoop_req_addr_i  = line_a >> 6;
                h.dut.snoop_req_type_i  = 2; // SNOOP_GETS
            }
            h.dut.eval();
            if (!snoop_active && h.dut.refill_comp_valid_o) {
                // MSHR_DRAIN_WAITERS is now draining remaining 3 waiters!
                snoop_active = true;
                h.dut.snoop_req_valid_i = 1;
                h.dut.snoop_req_addr_i  = line_a >> 6;
                h.dut.snoop_req_type_i  = 2; // SNOOP_GETS
                h.dut.eval();
            }
            if (snoop_active && !snoop_acc) {
                if (h.dut.snoop_req_ready_o) {
                    snoop_acc = true;
                    if (wait_cyc > max_gets_wait) max_gets_wait = wait_cyc;
                    gets_accepted_during_drain++;
                } else {
                    wait_cyc++;
                }
            }
            h.tick();
            if (snoop_acc && h.dut.snoop_rsp_valid_o) break;
        }
        assert(snoop_acc && "Issue #29 FAIL: SNOOP_GETS starved during 4-waiter MSHR drain!");
        assert(wait_cyc <= 10 && "Issue #29 FAIL: SNOOP_GETS wait exceeded 10 cycles!");
    }
    assert(gets_accepted_during_drain == 4);
    std::printf("  [PASS] Test 8 (SMP=1, Issue #29): SNOOP_GETS accepted during 4-waiter MSHR drain (4/4 rounds, max_wait=%d <= 10 cyc)\n",
                max_gets_wait);
}

static void test_issue32_mshr_bus_fairness() {
    L1dHarness h;
    h.reset();

    // Hold bus_rd_req_ready_i=0 so MSHR 0 (load), MSHR 1 (load), and MSHR 2 (store)
    // all queue in MSHR_WAIT_BUS simultaneously.
    const uint64_t line0 = 0x80520000ULL;
    const uint64_t line1 = 0x80520040ULL;
    const uint64_t line2 = 0x80520080ULL; // store miss -> MSHR 2

    auto issue_load_miss_stalled = [&](uint64_t pa, uint8_t lq_idx, uint8_t rob_idx) {
        bool sent = false;
        for (int cyc = 0; cyc < 16 && !sent; cyc++) {
            h.clear_inputs();
            h.dut.bus_rd_req_ready_i = 0;
            h.dut.load0_req_valid_i = 1;
            h.dut.load0_req_pa_i    = pa;
            h.dut.load0_req_lq_idx_i = lq_idx;
            h.dut.load0_req_size_i  = SZ_D;
            h.dut.load0_req_rob_idx_i = rob_idx;
            h.dut.load0_req_rob_epoch_i = 1;
            h.dut.eval();
            if (h.dut.load0_req_ready_o) sent = true;
            h.tick();
        }
        assert(sent && "Issue #32 setup: load miss did not launch");
        // Advance 1 cycle so M2 allocates MSHR into MSHR_WAIT_BUS
        h.clear_inputs();
        h.dut.bus_rd_req_ready_i = 0;
        h.tick();
    };

    issue_load_miss_stalled(line0, 0, 1);
    issue_load_miss_stalled(line1, 1, 2);

    // Now allocate MSHR 2 via a store miss while bus_rd_req_ready_i stays 0
    {
        bool allocated = false;
        for (int cyc = 0; cyc < 16 && !allocated; cyc++) {
            h.clear_inputs();
            h.dut.bus_rd_req_ready_i  = 0;
            h.dut.store_drain_valid_i = 1;
            h.dut.store_drain_urgent_i = 1;
            h.dut.store_drain_sq_idx_i = 0;
            h.dut.store_drain_pa_i    = line2;
            h.dut.store_drain_mask_i  = 0xFF;
            h.dut.store_drain_data_i  = 0x123456789ABCDEF0ULL;
            h.dut.eval();
            if (h.dut.store_drain_ready_o) allocated = true;
            h.tick();
        }
        assert(allocated && "Issue #32 setup: store miss did not allocate MSHR 2");
    }

    // Now release bus_rd_req_ready_i=1 with continuous fresh load misses refilling slots 0/1
    // whenever either completes! Under fixed priority 0>1>2>3, MSHR 2 starves (>3 grants);
    // under RR arbitration, MSHR 2 MUST receive a bus grant within <= 3 bus grants!
    int total_grants = 0;
    int grants_before_mshr2 = -1;
    uint64_t next_fresh_line = 0x80530000ULL;
    uint8_t next_lq = 2;
    for (int cyc = 0; cyc < 80 && grants_before_mshr2 < 0; cyc++) {
        h.clear_inputs();
        // Throttle bus_rd_req_ready_i=1 every 4 cycles so fast refills finish and re-allocate MSHR 0/1!
        h.dut.bus_rd_req_ready_i = ((cyc % 4) == 0) ? 1 : 0;
        // Continuously feed fresh cold load misses so MSHR 0/1 immediately refill on completion
        h.dut.load0_req_valid_i = 1;
        h.dut.load0_req_pa_i    = next_fresh_line;
        h.dut.load0_req_lq_idx_i = next_lq;
        h.dut.load0_req_size_i  = SZ_D;
        h.dut.load0_req_rob_idx_i = uint8_t(3 + (next_lq & 0xF));
        h.dut.load0_req_rob_epoch_i = 1;
        h.dut.eval();
        if (h.dut.bus_rd_req_valid_o && h.dut.bus_rd_req_ready_i) {
            if (h.dut.bus_rd_req_tag_o == 2) {
                grants_before_mshr2 = total_grants;
            }
            total_grants++;
        }
        if (h.dut.load0_req_ready_o) {
            next_fresh_line += 64ULL;
            next_lq = uint8_t(2 + ((next_lq - 1) % 12));
        }
        h.tick();
    }
    if (grants_before_mshr2 < 0 || grants_before_mshr2 > 3) {
        std::fprintf(stderr, "  [FAIL] Test 9 (SMP=%d, Issue #32): MSHR 2 starved! grants_before_mshr2=%d total_grants=%d (expected <= 3)\n",
                     TEST_SMP_EN, grants_before_mshr2, total_grants);
        std::exit(1);
    }
    std::printf("  [PASS] Test 9 (SMP=%d, Issue #32): MSHR 2 store miss granted cleanly (grants_before_mshr2=%d <= 3)\n",
                TEST_SMP_EN, grants_before_mshr2);
}

int main() {
    std::printf("=== Fursoy S3A-M2b Standalone fursoy_s1_l1d Sync-SRAM Unit & Torture Suite (SMP=%d) ===\n", TEST_SMP_EN);
    test_i1_and_dual_load_arb();
    test_p01_amo_m1_m2();
    test_p02_m2_snoop_collision();
    test_store_ptw_wbb_clean();
    test_p01_ptw_wbb_pending_race();
    test_s3a_m3_stride_prefetcher();
    test_s3b_m2b_cbo_zero();
    test_issue29_snoop_gets_during_mshr_drain();
    test_issue32_mshr_bus_fairness();
    for (uint32_t s = 0; s < 5; s++) {
        test_random_torture(0x3A2B0001u + s * 0x101u + uint32_t(TEST_SMP_EN) * 0x99u);
    }
    std::printf("=== ALL S3A-M2b L1D UNIT & TORTURE TESTS PASSED (SMP=%d) ===\n", TEST_SMP_EN);
    return 0;
}
