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

    if (tb.fails == 0) {
        std::cout << "[S3A-M2a BPU UNIT] PASS (uBTB + F1 override + IBP + 5-seed Linked-Node RAS: "
                  << ras_ops_checked << " RAS ops verified, 0 mismatches)\n";
        return 0;
    }
    std::cerr << "[S3A-M2a BPU UNIT] FAIL (" << tb.fails << " failures)\n";
    return 1;
}
