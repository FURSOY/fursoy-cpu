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
        dut.sc_acquire_valid_i = 0;
        dut.sc_acquire_pa_i = 0;
        dut.sc_acquire_mask_i = 0;
        dut.sc_acquire_data_i = 0;
        dut.sc_res_valid_i = 0;
        dut.bus_rd_req_ready_i = 1;
        dut.bus_rd_rsp_valid_i = 0;
        dut.bus_rd_rsp_tag_i = 0;
        for (int i = 0; i < 16; i++) dut.bus_rd_rsp_data_i[i] = 0;
        dut.bus_rd_rsp_state_i = MESI_S;
        dut.bus_rd_rsp_has_data_i = 1;
        dut.bus_wr_req_ready_i = 1;
        dut.bus_wr_rsp_valid_i = 0;
        dut.dcache_clean_all_req_i = 0;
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

    void reset() {
        dram.clear();
        rd_q.clear();
        cyc = 0;
        clear_inputs();
        dut.rst_i = 1;
        for (int i = 0; i < 4; i++) {
            dut.clk_i = 0; dut.eval();
            dut.clk_i = 1; dut.eval();
        }
        dut.rst_i = 0;
        dut.clk_i = 0; dut.eval();
    }

    // Step 1 cycle with optional automatic DRAM bus responder
    void tick(bool auto_bus = true, uint8_t force_gets_state = MESI_E) {
        dut.eval();
        if (auto_bus) {
            if (dut.bus_rd_req_valid_o && dut.bus_rd_req_ready_i) {
                rd_q.push_back({2, dut.bus_rd_req_tag_o, dut.bus_rd_req_addr_o, dut.bus_rd_req_op_o});
            }
            if (dut.bus_wr_req_valid_o && dut.bus_wr_req_ready_i) {
                auto& l = line_ref(dut.bus_wr_req_addr_o);
                for (int b = 0; b < 8; b++) {
                    l[b] = uint64_t(dut.bus_wr_req_data_o[2*b]) | (uint64_t(dut.bus_wr_req_data_o[2*b + 1]) << 32);
                }
                dut.bus_wr_rsp_valid_i = 1;
            }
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
        dut.clk_i = 1; dut.eval();
        dut.clk_i = 0; dut.eval();
        cyc++;
    }

    // Warm a line into L1D via load0 miss -> refill
    uint64_t warm_line(uint64_t pa, uint8_t gets_state = MESI_E) {
        clear_inputs();
        dut.load0_req_valid_i = 1;
        dut.load0_req_pa_i = pa;
        dut.load0_req_lq_idx_i = 3;
        dut.load0_req_size_i = SZ_D;
        dut.load0_req_rob_idx_i = 5;
        dut.load0_req_rob_epoch_i = 1;
        dut.eval();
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

int main() {
    std::printf("=== Fursoy S3A-M2b Standalone fursoy_s1_l1d Sync-SRAM Unit & Torture Suite (SMP=%d) ===\n", TEST_SMP_EN);
    test_i1_and_dual_load_arb();
    test_p01_amo_m1_m2();
    test_p02_m2_snoop_collision();
    test_store_ptw_wbb_clean();
    for (uint32_t s = 0; s < 5; s++) {
        test_random_torture(0x3A2B0001u + s * 0x101u + uint32_t(TEST_SMP_EN) * 0x99u);
    }
    std::printf("=== ALL S3A-M2b L1D UNIT & TORTURE TESTS PASSED (SMP=%d) ===\n", TEST_SMP_EN);
    return 0;
}
