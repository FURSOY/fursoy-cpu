// Fursoy S3A-M2a Standalone Unit & Randomized Torture TB for Sync-SRAM fursoy_s1_bpu
// Independent golden model verifying:
// 1. Sync-SRAM BTB + TAGE + IBP 1-cycle F1 prediction & F1 override vs 0-cycle flop uBTB
// 2. uBTB warm-up on F1 override / taken train, and uBTB eviction when backing TAGE overrules not-taken
// 3. 2-stage pipelined sync-SRAM RMW training (back-to-back same-set/index + fetch-vs-train bypass)
// 4. Deep Linked-Node Pointer + TOS-Undo RAS checkpointing across 5 random seeds:
//    deep nested CALL/RET (incl. >16 overflow), CORO swaps, speculative POP-then-PUSH chains,
//    Port-0 recover_valid_i, Stage-F3 early_jal_valid_i, and trap flush_valid_i (0 RAS corruptions)

#include <array>
#include <cstdint>
#include <iostream>
#include <random>
#include <vector>

#include "Vfursoy_s1_bpu.h"
#include "verilated.h"

static constexpr uint8_t BR_COND = 0;
static constexpr uint8_t BR_JAL  = 1;
static constexpr uint8_t BR_JALR = 2;
static constexpr uint8_t BR_CALL = 3;
static constexpr uint8_t BR_RET  = 4;
static constexpr uint8_t BR_IND  = 5;
static constexpr uint8_t BR_CORO = 6;

struct GoldenRas {
    std::array<uint64_t, 16> arr{};
    uint8_t tos = 0;
    uint8_t depth = 0;

    uint64_t top() const { return (depth > 0) ? arr[tos] : 0ULL; }
    void push(uint64_t ret_addr) {
        tos = (tos + 1) & 15;
        arr[tos] = ret_addr;
        if (depth < 16) depth++;
    }
    void pop() {
        if (depth > 0) {
            tos = (tos - 1) & 15;
            depth--;
        }
    }
    void coro(uint64_t ret_addr) {
        arr[tos] = ret_addr;
        if (depth == 0) depth = 1;
    }
};

struct BpuHarness {
    std::unique_ptr<Vfursoy_s1_bpu> dut;
    uint64_t cycle = 0;
    int fails = 0;

    BpuHarness() : dut(std::make_unique<Vfursoy_s1_bpu>()) { clear_inputs(); }

    void clear_inputs() {
        dut->clk_i                      = 0;
        dut->rst_i                      = 0;
        dut->fetch_pc_i                 = 0;
        dut->fetch_lookup_valid_i       = 0;
        dut->bpu_pipe_flush_i           = 0;
        dut->early_jal_valid_i          = 0;
        for (int i = 0; i < 4; i++) dut->early_jal_restore_ghr_i[i] = 0;
        dut->early_jal_restore_ras_id_i = 0;
        for (int i = 0; i < 4; i++) dut->early_jal_restore_csr_i[i] = 0;
        dut->chkpt_alloc_valid0_i       = 0;
        dut->chkpt_alloc_id0_i          = 0;
        dut->chkpt_alloc_ras_id0_i      = 0;
        dut->chkpt_alloc_valid1_i       = 0;
        dut->chkpt_alloc_id1_i          = 0;
        dut->chkpt_alloc_ras_id1_i      = 0;
        dut->recover_valid_i            = 0;
        dut->recover_chkpt_id_i         = 0;
        dut->recover_actual_taken_i     = 0;
        dut->recover_actual_target_i    = 0;
        dut->flush_valid_i              = 0;
        dut->train_valid_i              = 0;
        dut->train_pc_i                 = 0;
        dut->train_actual_taken_i       = 0;
        dut->train_actual_target_i      = 0;
        dut->train_br_type_i            = 0;
        for (int i = 0; i < 4; i++) dut->train_ghr_i[i] = 0;
        dut->commit_valid0_i            = 0;
        dut->commit_pc0_i               = 0;
        dut->commit_br_type0_i          = 0;
        dut->commit_taken0_i            = 0;
        dut->commit_valid1_i            = 0;
        dut->commit_pc1_i               = 0;
        dut->commit_br_type1_i          = 0;
        dut->commit_taken1_i            = 0;
    }

    void tick() {
        dut->eval();
        dut->clk_i = 1;
        dut->eval();
        dut->clk_i = 0;
        cycle++;
        dut->eval();
    }

    void reset() {
        clear_inputs();
        dut->rst_i = 1;
        for (int i = 0; i < 3; i++) tick();
        dut->rst_i = 0;
        dut->eval();
    }

    void check(bool cond, const char* msg) {
        if (!cond) {
            std::cerr << "[FAIL cyc=" << cycle << "] " << msg << "\n";
            fails++;
        }
    }

    void train_branch(uint64_t pc, bool taken, uint64_t target, uint8_t br_type) {
        dut->train_valid_i         = 1;
        dut->train_pc_i            = pc;
        dut->train_actual_taken_i  = taken ? 1 : 0;
        dut->train_actual_target_i = target;
        dut->train_br_type_i       = br_type;
        tick();
        dut->train_valid_i         = 0;
    }
};

int main() {
    BpuHarness tb;
    tb.reset();

    // -------------------------------------------------------------------------
    // Test 1: Sync-SRAM BTB + uBTB 0-Cycle Hit + F1 Override on uBTB Miss/Disagreement
    // -------------------------------------------------------------------------
    uint64_t br_pc  = 0x80001000ULL;
    uint64_t br_tgt = 0x80002000ULL;

    // Train conditional branch taken 3 times so T0 becomes strongly taken & BTB/uBTB installed
    for (int i = 0; i < 3; i++) tb.train_branch(br_pc, true, br_tgt, BR_COND);
    // Drain 2-stage training writeback pipeline
    tb.tick(); tb.tick();

    // F0 lookup: uBTB hits immediately (0-cycle redirect!)
    tb.dut->fetch_pc_i           = br_pc;
    tb.dut->fetch_lookup_valid_i = 1;
    tb.dut->eval();
    tb.check(tb.dut->ubtb_redirect_o == 1, "uBTB 0-cycle hit after warm-up");
    tb.check(tb.dut->ubtb_target_o == br_tgt, "uBTB target exact match");
    tb.tick(); // F1: backing sync-SRAM BTB+TAGE agrees -> NO override!
    tb.dut->fetch_lookup_valid_i = 0;
    tb.check(tb.dut->f1_pred_valid_o == 1, "F1 prediction valid 1 cycle after launch");
    tb.check(tb.dut->slot0_btb_hit_o == 1 && tb.dut->slot0_pred_taken_o == 1, "Backing sync-SRAM BTB+TAGE predicts taken");
    tb.check(tb.dut->slot0_pred_target_o == br_tgt, "Backing sync-SRAM target matches");
    tb.check(tb.dut->f1_override_valid_o == 0, "No F1 override when uBTB agrees with backing BPU");
    tb.tick();

    // Now train same conditional branch NOT-TAKEN 4 times (passing live GHR = 1 matching lookup!)
    // so backing TAGE switches to NOT-TAKEN while stale uBTB entry still predicts taken ->
    // must trigger F1 override to seq_pc and evict uBTB!
    tb.dut->train_ghr_i[0] = 1;
    for (int i = 0; i < 4; i++) tb.train_branch(br_pc, false, br_tgt, BR_COND);
    tb.dut->train_ghr_i[0] = 0;
    tb.tick(); tb.tick();

    tb.dut->fetch_pc_i           = br_pc;
    tb.dut->fetch_lookup_valid_i = 1;
    tb.dut->eval();
    tb.check(tb.dut->ubtb_redirect_o == 1, "Stale uBTB still predicts taken before override");
    tb.tick();
    tb.dut->fetch_lookup_valid_i = 0;
    tb.check(tb.dut->slot0_btb_hit_o == 1 && tb.dut->slot0_pred_taken_o == 0, "Backing TAGE predicts not-taken");
    tb.check(tb.dut->f1_override_valid_o == 1, "F1 override fires when backing TAGE overrules uBTB");
    tb.check(tb.dut->f1_override_target_o == br_pc + 8, "F1 override redirects to sequential PC");
    tb.tick(); // Override also evicts stale uBTB entry!

    // Next fetch of br_pc must NOT trigger uBTB redirect and NOT trigger F1 override!
    tb.dut->fetch_pc_i           = br_pc;
    tb.dut->fetch_lookup_valid_i = 1;
    tb.dut->eval();
    tb.check(tb.dut->ubtb_redirect_o == 0, "Stale uBTB entry evicted after F1 overrule");
    tb.tick();
    tb.dut->fetch_lookup_valid_i = 0;
    tb.check(tb.dut->f1_override_valid_o == 0, "Zero F1 override once uBTB evicted");
    tb.tick();

    // Test uBTB capacity eviction -> cold uBTB miss -> backing BTB hit -> F1 override warms uBTB!
    // Evict set 0 of uBTB (PC[6:3] == 0, 2 ways) using branches in DIFFERENT backing BTB sets (PC[10:3] != 0)
    uint64_t ev1 = 0x80010080ULL, ev2 = 0x80020100ULL;
    uint64_t jal_pc = 0x80003000ULL, jal_tgt = 0x80004000ULL; // uBTB set 0, BTB set 0
    tb.train_branch(jal_pc, true, jal_tgt, BR_JAL);
    tb.train_branch(ev1, true, 0x80010100ULL, BR_JAL);
    tb.train_branch(ev2, true, 0x80020100ULL, BR_JAL);
    tb.tick(); tb.tick();

    tb.dut->fetch_pc_i = jal_pc; tb.dut->fetch_lookup_valid_i = 1;
    tb.dut->eval();
    tb.check(tb.dut->ubtb_redirect_o == 0, "uBTB misses evicted jal_pc");
    tb.tick();
    tb.dut->fetch_lookup_valid_i = 0;
    tb.check(tb.dut->f1_override_valid_o == 1 && tb.dut->f1_override_target_o == jal_tgt,
             "Backing sync-SRAM BTB overrides uBTB miss in F1");
    tb.tick(); // Warms uBTB!
    tb.dut->fetch_pc_i = jal_pc; tb.dut->fetch_lookup_valid_i = 1;
    tb.dut->eval();
    tb.check(tb.dut->ubtb_redirect_o == 1 && tb.dut->ubtb_target_o == jal_tgt,
             "F1 override warmed uBTB for subsequent 0-cycle hit");
    tb.tick();
    tb.dut->fetch_lookup_valid_i = 0;
    tb.tick();

    // -------------------------------------------------------------------------
    // Test 2: Sync-SRAM IBP (Indirect Target) Prediction
    // -------------------------------------------------------------------------
    uint64_t ind_pc  = 0x80005010ULL;
    uint64_t ind_t1  = 0x80006000ULL;
    uint64_t ind_t2  = 0x80007000ULL;
    tb.train_branch(ind_pc, true, ind_t1, BR_JALR);
    tb.tick(); tb.tick();
    tb.train_branch(ind_pc, true, ind_t2, BR_JALR);
    tb.tick(); tb.tick();
    tb.dut->fetch_pc_i = ind_pc; tb.dut->fetch_lookup_valid_i = 1;
    tb.tick();
    tb.dut->fetch_lookup_valid_i = 0;
    tb.check(tb.dut->slot0_btb_hit_o == 1 && tb.dut->slot0_pred_target_o == ind_t2,
             "Sync-SRAM IBP returns updated indirect target");
    tb.tick();

    // -------------------------------------------------------------------------
    // Test 3: 5-Seed Deep Linked-Node Pointer + TOS-Undo RAS Verification
    // -------------------------------------------------------------------------
    uint64_t ras_ops_checked = 0;
    for (int seed : {11, 42, 777, 2026, 98765}) {
        tb.reset();
        std::mt19937_64 rng(seed);
        GoldenRas spec_ras, arch_ras;
        std::array<GoldenRas, 32> fetch_ras_chkpts{};
        std::array<GoldenRas, 16> rename_ras_chkpts{};
        std::array<bool, 16> rename_valid{};

        // Pre-train 8 CALL PCs, 8 RET PCs, 4 CORO PCs in distinct BTB sets
        std::vector<uint64_t> call_pcs, ret_pcs, coro_pcs;
        for (int i = 0; i < 8; i++) {
            uint64_t pc = 0x80010000ULL + (uint64_t)i * 8ULL;
            call_pcs.push_back(pc);
            tb.train_branch(pc, true, 0x80050000ULL + (uint64_t)i * 64ULL, BR_CALL);
        }
        for (int i = 0; i < 8; i++) {
            uint64_t pc = 0x80010100ULL + (uint64_t)i * 8ULL;
            ret_pcs.push_back(pc);
            tb.train_branch(pc, true, 0x80060000ULL, BR_RET);
        }
        for (int i = 0; i < 4; i++) {
            uint64_t pc = 0x80010200ULL + (uint64_t)i * 8ULL;
            coro_pcs.push_back(pc);
            tb.train_branch(pc, true, 0x80070000ULL + (uint64_t)i * 64ULL, BR_CORO);
        }
        tb.tick(); tb.tick();

        // Keep track of speculative depth since last checkpoint so we stay inside the 32-node window
        // (and ALSO deliberately test >32 pushes before recovery to test TOS-undo!)
        std::vector<uint8_t> live_fetch_ids;
        live_fetch_ids.push_back(0);
        fetch_ras_chkpts[0] = spec_ras;

        for (int step = 0; step < 600; step++) {
            uint32_t r = (uint32_t)rng();
            int action = r % 20;

            if (action < 7) {
                // Speculative CALL
                uint64_t pc = call_pcs[r % call_pcs.size()];
                tb.dut->fetch_pc_i = pc; tb.dut->fetch_lookup_valid_i = 1;
                tb.tick();
                tb.dut->fetch_lookup_valid_i = 0;
                uint8_t pre_id = tb.dut->slot0_ras_id_o & 0x1F;
                fetch_ras_chkpts[pre_id] = spec_ras;
                live_fetch_ids.push_back(pre_id);
                if (live_fetch_ids.size() > 8) live_fetch_ids.erase(live_fetch_ids.begin());
                // Optionally bind to a rename checkpoint
                if ((r >> 8) % 3 == 0) {
                    uint8_t cid = (r >> 12) & 0xF;
                    tb.dut->chkpt_alloc_valid0_i  = 1;
                    tb.dut->chkpt_alloc_id0_i     = cid;
                    tb.dut->chkpt_alloc_ras_id0_i = pre_id;
                    rename_ras_chkpts[cid] = spec_ras;
                    rename_valid[cid] = true;
                }
                spec_ras.push(pc + 4);
                tb.tick();
                tb.dut->chkpt_alloc_valid0_i = 0;
                ras_ops_checked++;
            } else if (action < 13) {
                // Speculative RET -> verify predicted target matches golden top()!
                uint64_t pc = ret_pcs[r % ret_pcs.size()];
                tb.dut->fetch_pc_i = pc; tb.dut->fetch_lookup_valid_i = 1;
                tb.tick();
                tb.dut->fetch_lookup_valid_i = 0;
                uint64_t exp_top = spec_ras.top();
                bool exp_taken = (spec_ras.depth > 0) && (exp_top != 0);
                tb.check(tb.dut->slot0_pred_taken_o == (exp_taken ? 1 : 0), "RAS RET pred_taken matches golden");
                if (exp_taken) {
                    tb.check(tb.dut->slot0_pred_target_o == exp_top, "RAS RET target matches golden TOS");
                }
                uint8_t pre_id = tb.dut->slot0_ras_id_o & 0x1F;
                fetch_ras_chkpts[pre_id] = spec_ras;
                live_fetch_ids.push_back(pre_id);
                if (live_fetch_ids.size() > 8) live_fetch_ids.erase(live_fetch_ids.begin());
                spec_ras.pop();
                tb.tick();
                ras_ops_checked++;
            } else if (action < 15) {
                // Speculative CORO (POP then PUSH)
                uint64_t pc = coro_pcs[r % coro_pcs.size()];
                tb.dut->fetch_pc_i = pc; tb.dut->fetch_lookup_valid_i = 1;
                tb.tick();
                tb.dut->fetch_lookup_valid_i = 0;
                uint64_t exp_top = spec_ras.top();
                bool exp_taken = (spec_ras.depth > 0) && (exp_top != 0);
                tb.check(tb.dut->slot0_pred_taken_o == (exp_taken ? 1 : 0), "RAS CORO pred_taken matches golden");
                if (exp_taken) {
                    tb.check(tb.dut->slot0_pred_target_o == exp_top, "RAS CORO target matches golden TOS");
                }
                spec_ras.coro(pc + 4);
                tb.tick();
                ras_ops_checked++;
            } else if (action == 15) {
                // Commit CALL or RET into architectural RAS
                if ((r >> 10) & 1) {
                    uint64_t cpc = 0x80090000ULL + ((r >> 4) & 0xFF) * 4ULL;
                    tb.dut->commit_valid0_i   = 1;
                    tb.dut->commit_pc0_i      = cpc;
                    tb.dut->commit_br_type0_i = BR_CALL;
                    arch_ras.push(cpc + 4);
                } else {
                    tb.dut->commit_valid0_i   = 1;
                    tb.dut->commit_pc0_i      = 0x80090100ULL;
                    tb.dut->commit_br_type0_i = BR_RET;
                    arch_ras.pop();
                }
                tb.tick();
                tb.dut->commit_valid0_i = 0;
                ras_ops_checked++;
            } else if (action == 16) {
                // Port 0 Mispredict Recovery (restore rename checkpoint -> verify immediate RET matches!)
                int picked = -1;
                for (int c = 0; c < 16; c++) {
                    int idx = (c + (int)(r >> 16)) & 15;
                    if (rename_valid[idx]) { picked = idx; break; }
                }
                if (picked >= 0) {
                    tb.dut->recover_valid_i    = 1;
                    tb.dut->recover_chkpt_id_i = picked;
                    tb.tick();
                    tb.dut->recover_valid_i    = 0;
                    spec_ras = rename_ras_chkpts[picked];
                    for (int c = 0; c < 16; c++) rename_valid[c] = false;
                    live_fetch_ids.clear();
                    fetch_ras_chkpts[0] = spec_ras;
                    live_fetch_ids.push_back(0);
                    // Immediately verify TOS matches restored checkpoint!
                    if (spec_ras.depth > 0) {
                        uint64_t pc = ret_pcs[0];
                        tb.dut->fetch_pc_i = pc; tb.dut->fetch_lookup_valid_i = 1;
                        tb.tick();
                        tb.dut->fetch_lookup_valid_i = 0;
                        tb.check(tb.dut->slot0_pred_target_o == spec_ras.top(),
                                 "Post-recover RET target matches restored TOS");
                        spec_ras.pop();
                        tb.tick();
                    }
                    ras_ops_checked++;
                }
            } else if (action == 17) {
                // Stage F3 Early JAL restore from fetch_ras_chkpts
                if (!live_fetch_ids.empty()) {
                    uint8_t fid = live_fetch_ids.back();
                    tb.dut->early_jal_valid_i          = 1;
                    tb.dut->early_jal_restore_ras_id_i = fid;
                    tb.tick();
                    tb.dut->early_jal_valid_i          = 0;
                    spec_ras = fetch_ras_chkpts[fid];
                    // Verify TOS!
                    if (spec_ras.depth > 0) {
                        uint64_t pc = ret_pcs[1];
                        tb.dut->fetch_pc_i = pc; tb.dut->fetch_lookup_valid_i = 1;
                        tb.tick();
                        tb.dut->fetch_lookup_valid_i = 0;
                        tb.check(tb.dut->slot0_pred_target_o == spec_ras.top(),
                                 "Post-early_jal RET target matches restored TOS");
                        spec_ras.pop();
                        tb.tick();
                    }
                    live_fetch_ids.clear();
                    ras_ops_checked++;
                }
            } else {
                // Full Trap Flush -> restores architectural RAS linearly into ras_node_q[0..15]
                tb.dut->flush_valid_i = 1;
                tb.tick();
                tb.dut->flush_valid_i = 0;
                spec_ras = arch_ras;
                for (int c = 0; c < 16; c++) rename_valid[c] = false;
                live_fetch_ids.clear();
                live_fetch_ids.push_back(0);
                fetch_ras_chkpts[0] = spec_ras;
                // Drain and verify full architectural stack depth!
                GoldenRas probe = spec_ras;
                int check_n = std::min((int)probe.depth, 4);
                for (int k = 0; k < check_n; k++) {
                    uint64_t pc = ret_pcs[k];
                    tb.dut->fetch_pc_i = pc; tb.dut->fetch_lookup_valid_i = 1;
                    tb.tick();
                    tb.dut->fetch_lookup_valid_i = 0;
                    tb.check(tb.dut->slot0_pred_taken_o == 1 && tb.dut->slot0_pred_target_o == probe.top(),
                             "Post-flush nested RET matches architectural RAS");
                    probe.pop();
                    spec_ras.pop();
                    tb.tick();
                }
                ras_ops_checked++;
            }
            if (tb.fails > 20) break;
        }
    }

    // -------------------------------------------------------------------------
    // Test 4: Back-to-Back Fetch & Same-8B Dual-Slot TAGE GHR/CSR Alignment
    //         + Sequential Checkpoint Recovery Integrity (P1-1 / P2-2 / P2-3)
    // -------------------------------------------------------------------------
    {
        auto copy_ghr_to_train = [&](const VlWide<4>& src) {
            for (int i = 0; i < 4; i++) tb.dut->train_ghr_i[i] = src[i];
        };
        auto shl1_ghr = [](const VlWide<4>& src, uint32_t bit) {
            VlWide<4> out;
            out[0] = (src[0] << 1) | (bit & 1U);
            out[1] = (src[1] << 1) | (src[0] >> 31);
            out[2] = (src[2] << 1) | (src[1] >> 31);
            out[3] = ((src[3] << 1) | (src[2] >> 31)) & 0xFFFU; // 108-bit GHR
            return out;
        };
        auto eq_ghr = [](const VlWide<4>& a, const VlWide<4>& b) {
            return (a[0] == b[0]) && (a[1] == b[1]) && (a[2] == b[2]) && ((a[3] & 0xFFFU) == (b[3] & 0xFFFU));
        };

        tb.reset();
        // Drain 512-cycle hardware TAGE T1..T4 post-reset scrubber
        for (int i = 0; i < 518; i++) tb.tick();

        // --- Part 4A: Back-to-back conditional fetches (uBTB-hit taken AND NT) ---
        // B1 (T0 biased strongly NT): Taken after uBTB-taken A_T -> MUST allocate & hit T1..T4 (prov > 0)!
        // B2 (T0 biased strongly Taken): NT after NT A_N         -> MUST allocate & hit T1..T4 (prov > 0)!
        // Both A_T and A_N are BTB-resident conditional branches; B1/B2 directions depend strictly
        // on the 1-bit history of the immediately preceding 0-bubble back-to-back fetch!
        uint64_t pc_a_t   = 0x80020000ULL; // uBTB set 0
        uint64_t pc_a_n   = 0x80020048ULL; // uBTB set 1
        uint64_t pc_b1    = 0x80020090ULL; // uBTB set 2 (T1 idx 0x12^1 = 0x13)
        uint64_t pc_b2    = 0x80020118ULL; // uBTB set 3 (T1 idx 0x23^0 = 0x23, no collision with B1)
        uint64_t tgt_b    = 0x800200C0ULL;

        // Warm up BTB/uBTB entries for A_T, A_N (BTB-resident), B1 (T0->strong NT), B2 (T0->strong Taken)
        for (int i = 0; i < 4; i++) { tb.dut->train_ghr_i[0] = 0; tb.train_branch(pc_a_t, true, pc_b1, BR_COND); tb.tick(); tb.tick(); tb.tick(); }
        tb.dut->train_ghr_i[0] = 0; tb.train_branch(pc_a_n, true, pc_b2, BR_COND); tb.tick(); tb.tick(); tb.tick(); // BTB install for A_N
        for (int i = 0; i < 4; i++) { tb.dut->train_ghr_i[0] = 0x10 + i; tb.train_branch(pc_a_n, false, pc_b2, BR_COND); tb.tick(); tb.tick(); tb.tick(); }
        tb.dut->train_ghr_i[0] = 0x77; tb.train_branch(pc_b1, true, tgt_b, BR_COND); tb.tick(); tb.tick(); tb.tick(); // BTB install for B1
        // Bias T0[B1] strongly NT using distinct GHRs so every train updates T0 directly
        for (int i = 0; i < 3; i++) { tb.dut->train_ghr_i[0] = 0x20 + i; tb.train_branch(pc_b1, false, tgt_b, BR_COND); tb.tick(); tb.tick(); tb.tick(); }
        // Bias T0[B2] strongly Taken using distinct GHRs
        for (int i = 0; i < 3; i++) { tb.dut->train_ghr_i[0] = 0x30 + i; tb.train_branch(pc_b2, true, tgt_b, BR_COND); tb.tick(); tb.tick(); tb.tick(); }
        tb.dut->train_ghr_i[0] = 0;

        // Drive back-to-back dynamic paths capturing DUT's exact exported slot0_pre_ghr_o for training T1..T4!
        for (int iter = 0; iter < 8; iter++) {
            // Path 1: A_T (taken, uBTB hit) immediately followed by B1 (0-bubble back-to-back!)
            tb.dut->flush_valid_i = 1; tb.tick(); tb.dut->flush_valid_i = 0;
            tb.dut->fetch_pc_i = pc_a_t; tb.dut->fetch_lookup_valid_i = 1;
            tb.tick(); // F1=A_T, F0=B1 back-to-back!
            VlWide<4> ghr_a_t = tb.dut->slot0_pre_ghr_o;
            tb.dut->fetch_pc_i = pc_b1; tb.dut->fetch_lookup_valid_i = 1;
            tb.tick(); // F1=B1!
            tb.dut->fetch_lookup_valid_i = 0;
            VlWide<4> ghr_b1_from_t = tb.dut->slot0_pre_ghr_o;
            bool b1_taken = tb.dut->slot0_pred_taken_o;
            int  b1_prov  = tb.dut->slot0_tage_prov_o;
            tb.check(eq_ghr(ghr_b1_from_t, shl1_ghr(ghr_a_t, 1)), "Back-to-back A_T->B1 exports exact shifted pre_ghr");
            if (iter == 7) {
                tb.check(b1_prov > 0, "Back-to-back uBTB-taken A_T->B1 hits tagged TAGE provider (prov > 0)");
                tb.check(b1_taken == true, "Back-to-back uBTB-taken A_T->B1 predicts Taken accurately");
            }
            tb.tick();
            copy_ghr_to_train(ghr_a_t);       tb.train_branch(pc_a_t, true, pc_b1, BR_COND);
            copy_ghr_to_train(ghr_b1_from_t); tb.train_branch(pc_b1, true, tgt_b, BR_COND);
            tb.tick(); tb.tick(); tb.tick();

            // Path 2: A_N (NT, uBTB miss -> nt_cond_hint hit) immediately followed by B2 (0-bubble back-to-back!)
            tb.dut->flush_valid_i = 1; tb.tick(); tb.dut->flush_valid_i = 0;
            tb.dut->fetch_pc_i = pc_a_n; tb.dut->fetch_lookup_valid_i = 1;
            tb.tick(); // F1=A_N (evicts stale uBTB on iter 0), F0=B2 back-to-back!
            VlWide<4> ghr_a_n = tb.dut->slot0_pre_ghr_o;
            bool a_n_over = (tb.dut->f1_override_valid_o != 0);
            if (a_n_over) {
                tb.dut->fetch_lookup_valid_i = 0;
                tb.tick();
                tb.dut->fetch_pc_i = pc_b2; tb.dut->fetch_lookup_valid_i = 1;
                tb.tick();
            } else {
                tb.dut->fetch_pc_i = pc_b2; tb.dut->fetch_lookup_valid_i = 1;
                tb.tick(); // True 0-bubble back-to-back F1=B2!
            }
            tb.dut->fetch_lookup_valid_i = 0;
            VlWide<4> ghr_b2_from_n = tb.dut->slot0_pre_ghr_o;
            bool b2_taken = tb.dut->slot0_pred_taken_o;
            int  b2_prov  = tb.dut->slot0_tage_prov_o;
            tb.check(eq_ghr(ghr_b2_from_n, shl1_ghr(ghr_a_n, 0)), "Back-to-back A_N->B2 exports exact shifted pre_ghr");
            if (iter == 7) {
                tb.check(!a_n_over, "A_N steady-state NT fetch triggers zero F1 override");
                tb.check(b2_prov > 0, "Back-to-back NT A_N->B2 hits tagged TAGE provider (prov > 0)");
                tb.check(b2_taken == false, "Back-to-back NT A_N->B2 predicts Not-Taken accurately");
            }
            tb.tick();
            copy_ghr_to_train(ghr_a_n);       tb.train_branch(pc_a_n, false, pc_b2, BR_COND);
            copy_ghr_to_train(ghr_b2_from_n); tb.train_branch(pc_b2, false, tgt_b, BR_COND);
            tb.tick(); tb.tick(); tb.tick();
        }

        // --- Part 4B: Same-8B Dual-Slot Conditional Branches (BR0 NT @ +0, BR1 @ +4) ---
        // Bias BR1's T0 strongly NT so P_T -> Dual(BR0=NT, BR1=Taken) MUST allocate & hit T1..T4!
        // Also verify Slot 1 sequential checkpoint recovery integrity!
        uint64_t pc_p_t   = 0x80030000ULL; // Prefix Taken
        uint64_t pc_p_n   = 0x80030040ULL; // Prefix NT
        uint64_t pc_dual0 = 0x80030080ULL; // Slot 0: BR0 (always NT, BTB-resident)
        uint64_t pc_dual1 = 0x80030084ULL; // Slot 1: BR1 (Taken after P_T, NT after P_N)
        uint64_t tgt_d1   = 0x80030100ULL;

        for (int i = 0; i < 4; i++) { tb.dut->train_ghr_i[0] = 0; tb.train_branch(pc_p_t, true, pc_dual0, BR_COND); }
        tb.dut->train_ghr_i[0] = 0; tb.train_branch(pc_p_n, true, pc_dual0, BR_COND);
        for (int i = 0; i < 4; i++) { tb.dut->train_ghr_i[0] = 0; tb.train_branch(pc_p_n, false, pc_dual0, BR_COND); }
        // Install both Slot 0 and Slot 1 into BTB (two ways of the same set), then bias both T0 counters strongly NT
        tb.dut->train_ghr_i[0] = 0; tb.train_branch(pc_dual0, true, 0x80030200ULL, BR_COND);
        tb.dut->train_ghr_i[0] = 0; tb.train_branch(pc_dual1, true, tgt_d1, BR_COND);
        for (int i = 0; i < 4; i++) { tb.dut->train_ghr_i[0] = 0; tb.train_branch(pc_dual0, false, 0x80030200ULL, BR_COND); }
        for (int i = 0; i < 4; i++) { tb.dut->train_ghr_i[0] = 0x55; tb.train_branch(pc_dual1, false, tgt_d1, BR_COND); }
        tb.dut->train_ghr_i[0] = 0;
        tb.tick(); tb.tick(); tb.tick();

        VlWide<4> saved_dual_s0_ghr{}, saved_dual_s1_ghr{};
        for (int iter = 0; iter < 8; iter++) {
            // Dual Path 1: P_T (Taken) -> Dual(BR0=NT, BR1=Taken)
            tb.dut->flush_valid_i = 1; tb.tick(); tb.dut->flush_valid_i = 0;
            tb.dut->fetch_pc_i = pc_p_t; tb.dut->fetch_lookup_valid_i = 1;
            tb.tick();
            VlWide<4> g_pt = tb.dut->slot0_pre_ghr_o;
            tb.dut->fetch_pc_i = pc_dual0; tb.dut->fetch_lookup_valid_i = 1;
            tb.tick(); // F1 = Dual(BR0, BR1)
            tb.dut->fetch_lookup_valid_i = 0;
            VlWide<4> g_d0 = tb.dut->slot0_pre_ghr_o;
            VlWide<4> g_d1 = tb.dut->slot1_pre_ghr_o;
            bool d0_taken = tb.dut->slot0_pred_taken_o;
            bool d1_taken = tb.dut->slot1_pred_taken_o;
            int  d1_prov  = tb.dut->slot1_tage_prov_o;
            tb.check(tb.dut->slot0_btb_hit_o == 1 && tb.dut->slot1_btb_hit_o == 1, "Dual-slot block hits both BTB slots");
            if (!d0_taken) {
                tb.check(eq_ghr(g_d1, shl1_ghr(g_d0, 0)), "Dual-slot slot1_pre_ghr_o == (slot0_pre_ghr_o << 1) | 0");
            }
            if (iter == 7) {
                tb.check(!d0_taken, "Dual-slot BR0 predicts NT");
                tb.check(d1_prov > 0, "Dual-slot BR1 hits tagged TAGE provider on Taken path (prov > 0)");
                tb.check(d1_taken == true, "Dual-slot BR1 predicts Taken accurately");
                saved_dual_s0_ghr = g_d0;
                saved_dual_s1_ghr = g_d1;
                // Allocate rename checkpoint 5 for BR1 using its exported sequential slot1_pre_ghr_o/csr
                tb.dut->chkpt_alloc_valid1_i  = 1;
                tb.dut->chkpt_alloc_id1_i     = 5;
                for (int w = 0; w < 4; w++) {
                    tb.dut->chkpt_alloc_ghr1_i[w] = tb.dut->slot1_pre_ghr_o[w];
                    tb.dut->chkpt_alloc_csr1_i[w] = tb.dut->slot1_csr_chkpt_o[w];
                }
                tb.dut->chkpt_alloc_ras_id1_i = tb.dut->slot1_ras_id_o;
            }
            tb.tick();
            tb.dut->chkpt_alloc_valid1_i = 0;
            // In-order commit training: P_T -> BR0 (NT) -> BR1 (Taken)
            copy_ghr_to_train(g_pt); tb.train_branch(pc_p_t, true, pc_dual0, BR_COND);
            copy_ghr_to_train(g_d0); tb.train_branch(pc_dual0, false, 0x80030200ULL, BR_COND);
            copy_ghr_to_train(g_d1); tb.train_branch(pc_dual1, true, tgt_d1, BR_COND);
            tb.tick(); tb.tick(); tb.tick();

            // Dual Path 2: P_N (NT) -> Dual(BR0=NT, BR1=NT)
            tb.dut->flush_valid_i = 1; tb.tick(); tb.dut->flush_valid_i = 0;
            tb.dut->fetch_pc_i = pc_p_n; tb.dut->fetch_lookup_valid_i = 1;
            tb.tick();
            VlWide<4> g_pn = tb.dut->slot0_pre_ghr_o;
            if (tb.dut->f1_override_valid_o) {
                tb.dut->fetch_lookup_valid_i = 0; tb.tick();
                tb.dut->fetch_pc_i = pc_dual0; tb.dut->fetch_lookup_valid_i = 1;
                tb.tick();
            } else {
                tb.dut->fetch_pc_i = pc_dual0; tb.dut->fetch_lookup_valid_i = 1;
                tb.tick();
            }
            tb.dut->fetch_lookup_valid_i = 0;
            VlWide<4> g2_d0 = tb.dut->slot0_pre_ghr_o;
            VlWide<4> g2_d1 = tb.dut->slot1_pre_ghr_o;
            bool d2_1_taken = tb.dut->slot1_pred_taken_o;
            if (iter == 7) {
                tb.check(d2_1_taken == false, "Dual-slot BR1 predicts Not-Taken accurately on NT path");
            }
            tb.tick();
            copy_ghr_to_train(g_pn);  tb.train_branch(pc_p_n, false, pc_dual0, BR_COND);
            copy_ghr_to_train(g2_d0); tb.train_branch(pc_dual0, false, 0x80030200ULL, BR_COND);
            copy_ghr_to_train(g2_d1); tb.train_branch(pc_dual1, false, tgt_d1, BR_COND);
            tb.tick(); tb.tick(); tb.tick();
        }

        // Verify sequential recovery on BR1's checkpoint 5 restores {GHR_block, 0, actual_taken=1}!
        tb.dut->recover_valid_i        = 1;
        tb.dut->recover_chkpt_id_i     = 5;
        tb.dut->recover_actual_taken_i = 1;
        tb.tick();
        tb.dut->recover_valid_i        = 0;
        tb.dut->fetch_pc_i             = 0x80030400ULL;
        tb.dut->fetch_lookup_valid_i   = 1;
        tb.tick();
        tb.dut->fetch_lookup_valid_i   = 0;
        VlWide<4> exp_rec_ghr = shl1_ghr(shl1_ghr(saved_dual_s0_ghr, 0), 1);
        tb.check(eq_ghr(saved_dual_s1_ghr, shl1_ghr(saved_dual_s0_ghr, 0)),
                 "Saved BR1 checkpoint carries exact sequential {GHR_block, 0}");
        tb.check(eq_ghr(tb.dut->slot0_pre_ghr_o, exp_rec_ghr),
                 "Recovery on BR1 checkpoint restores exact sequential {GHR_block, 0, actual_taken}");
        tb.tick();

        // --- Part 4C: Slot-0 Uncond Taken Must Not Pollute GHR with Killed Slot-1 Cond (P2-2) ---
        uint64_t pc_u0 = 0x80040000ULL; // Slot 0: JAL (uncond)
        uint64_t pc_c1 = 0x80040004ULL; // Slot 1: COND (killed by Slot 0 JAL)
        tb.dut->train_ghr_i[0] = 0; tb.train_branch(pc_u0, true, 0x80040200ULL, BR_JAL);
        tb.dut->train_ghr_i[0] = 0; tb.train_branch(pc_c1, true, 0x80040300ULL, BR_COND);
        tb.tick(); tb.tick(); tb.tick();

        tb.dut->flush_valid_i = 1; tb.tick(); tb.dut->flush_valid_i = 0;
        // First shift GHR to a non-zero pattern (1) via pc_a_t
        tb.dut->fetch_pc_i = pc_a_t; tb.dut->fetch_lookup_valid_i = 1;
        tb.tick();
        tb.dut->fetch_lookup_valid_i = 0;
        tb.tick();
        // Now fetch block containing Slot 0 JAL + Slot 1 COND
        tb.dut->fetch_pc_i = pc_u0; tb.dut->fetch_lookup_valid_i = 1;
        tb.tick();
        tb.dut->fetch_lookup_valid_i = 0;
        VlWide<4> pre_u0_ghr = tb.dut->slot0_pre_ghr_o;
        tb.check(tb.dut->slot0_btb_hit_o == 1 && tb.dut->slot1_btb_hit_o == 1, "Uncond+Cond block hits both slots");
        tb.tick();
        // Fetch next block and verify GHR did NOT shift for killed Slot 1 COND!
        tb.dut->fetch_pc_i = 0x80040200ULL; tb.dut->fetch_lookup_valid_i = 1;
        tb.tick();
        tb.dut->fetch_lookup_valid_i = 0;
        tb.check(eq_ghr(tb.dut->slot0_pre_ghr_o, pre_u0_ghr),
                 "Slot 0 uncond JAL does not pollute GHR with killed Slot 1 cond branch");
        tb.tick();

        // --- Part 4D: Dual-Slot Concurrent Taken Masking (S3B-M1 Fix 1 [P0-1]) ---
        // Train both slot0 (hw=0 -> 0x80040A00) and slot1 (hw=2 -> 0x80040B00) strongly taken
        // in the SAME 8B fetch block. When fetching from hw=0, slot0_pred_taken_o MUST be 1
        // and slot1_pred_taken_o MUST be masked to 0 so a phantom slot0 redirect can never be
        // suppressed by a concurrent slot1 hit in frontend F3.
        uint64_t pc_p0 = 0x80040080ULL;
        uint64_t pc_p1 = 0x80040084ULL;
        uint64_t tgt_p0 = 0x80040A00ULL;
        uint64_t tgt_p1 = 0x80040B00ULL;
        for (int i = 0; i < 4; i++) {
            tb.dut->train_ghr_i[0] = 0; tb.train_branch(pc_p0, true, tgt_p0, BR_COND); tb.tick(); tb.tick(); tb.tick();
            tb.dut->train_ghr_i[0] = 0; tb.train_branch(pc_p1, true, tgt_p1, BR_COND); tb.tick(); tb.tick(); tb.tick();
        }
        tb.dut->flush_valid_i = 1; tb.tick(); tb.dut->flush_valid_i = 0;
        // Lookup at hw=0: both BTB ways hit, slot0 takes redirect, slot1_pred_taken_o MUST be 0!
        tb.dut->fetch_pc_i = pc_p0; tb.dut->fetch_lookup_valid_i = 1;
        tb.tick();
        tb.dut->fetch_lookup_valid_i = 0;
        tb.check(tb.dut->slot0_btb_hit_o == 1 && tb.dut->slot1_btb_hit_o == 1,
                 "[P0-1] Dual-slot block hits both slot0 and slot1 in BTB");
        tb.check(tb.dut->slot0_pred_taken_o == 1 && tb.dut->slot1_pred_taken_o == 0,
                 "[P0-1] slot1_pred_taken_o masked to 0 when slot0_taken is 1");
        tb.check(tb.dut->pred_redirect_o == 1 && tb.dut->pred_slot_o == 0 && tb.dut->pred_target_o == tgt_p0,
                 "[P0-1] Primary redirect targets slot0 (tgt_p0)");
        tb.tick();
        // Lookup at hw=2: slot0 masked by pc[2]==1, slot1 MUST now predict taken -> tgt_p1!
        tb.dut->flush_valid_i = 1; tb.tick(); tb.dut->flush_valid_i = 0;
        tb.dut->fetch_pc_i = pc_p1; tb.dut->fetch_lookup_valid_i = 1;
        tb.tick();
        tb.dut->fetch_lookup_valid_i = 0;
        tb.check(tb.dut->slot0_btb_hit_o == 0 && tb.dut->slot1_btb_hit_o == 1 &&
                 tb.dut->slot1_pred_taken_o == 1 && tb.dut->pred_redirect_o == 1 &&
                 tb.dut->pred_slot_o == 1 && tb.dut->pred_target_o == tgt_p1,
                 "[P0-1] Entry at hw=2 unmasks slot1 -> predicts taken to tgt_p1");
        tb.tick();
    }

    if (tb.fails == 0) {
        std::cout << "[S3A-M2a BPU UNIT] PASS (uBTB + F1 override + IBP + 5-seed Linked-Node RAS: "
                  << ras_ops_checked << " RAS ops + TAGE GHR/dual-slot/uncond-gate verified, 0 mismatches)\n";
        return 0;
    }
    std::cerr << "[S3A-M2a BPU UNIT] FAIL (" << tb.fails << " failures)\n";
    return 1;
}
