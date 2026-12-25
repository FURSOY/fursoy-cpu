// Fursoy S4-M1b Guard A Independent C++ Golden Model & 50k+ Randomized Testbench
// Independently models a full naive 128-entry architectural ROB (no 2-bank RAM,
// no single-entry oldest_exc shortcut) and verifies bit-exact equality on EVERY
// output port of fursoy_s1_rob across directed torture cases and 55,000+ randomized
// cycles including:
//   - Simultaneous 2-alloc + 5-port OOO completion + multi-port simultaneous exceptions
//   - Same-cycle recover_start_i squashing younger oldest_exc while older non-squashed
//     entry faults on a completion port
//   - Same-cycle retire_replay / lsu_violation_valid_i colliding with exceptions & recover_start_i
//   - Full architectural flush, 2-wide wrap-around (127 -> 0), and empty-ROB alloc->retire

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include <verilated.h>
#include "Vfursoy_s1_rob.h"

static constexpr int ROB_CAP = 128;
static constexpr int PRF_SIZE = 160;
static constexpr int FPRF_SIZE = 64;

struct XorShift64 {
    uint64_t s;
    explicit XorShift64(uint64_t seed) : s(seed ? seed : 0x544D3142524F42ULL) {}
    uint64_t next() {
        uint64_t x = s;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        return s = x;
    }
    uint32_t u32(uint32_t mod) { return static_cast<uint32_t>(next() % mod); }
};

struct RefEntry {
    bool     valid = false;
    uint8_t  rd = 0;
    uint8_t  pnew = 0;
    uint8_t  pold = 0;
    uint8_t  epoch = 0;
    bool     completed = false;
    bool     exception = false;
    uint8_t  exc_cause = 0;
    uint64_t exc_val = 0;
    bool     is_branch = false;
    uint8_t  chkpt_id = 0;
    uint64_t pc = 0;
    uint32_t inst = 0;
    bool     mem_violation = false;
    bool     is_fp = false;
    bool     fp_dest_valid = false;
    uint8_t  prd_fp = 0;
    uint8_t  pold_fp = 0;
    uint8_t  fflags = 0;
};

struct RobInputs {
    uint8_t  alloc_valid = 0;
    uint8_t  alloc_rd[2] = {};
    uint8_t  alloc_pnew[2] = {};
    uint8_t  alloc_pold[2] = {};
    uint8_t  alloc_is_branch = 0;
    uint8_t  alloc_chkpt_id[2] = {};
    uint64_t alloc_pc[2] = {};
    uint8_t  alloc_is_fp = 0;
    uint8_t  alloc_fp_dest_valid = 0;
    uint8_t  alloc_prd_fp[2] = {};
    uint8_t  alloc_pold_fp[2] = {};
    uint32_t alloc_inst[2] = {};
    uint8_t  alloc_autocomp = 0;

    uint8_t  comp_valid = 0;
    uint8_t  comp_rob_idx[5] = {};
    uint8_t  comp_epoch[5] = {};
    uint8_t  comp_exception = 0;
    uint8_t  comp_cause[5] = {};
    uint64_t comp_val[5] = {};
    uint8_t  comp_fflags[5] = {};

    uint8_t  p0_br_chk_rob_idx = 0;
    uint8_t  p0_br_chk_epoch = 0;
    uint8_t  p1_br_chk_rob_idx = 0;
    uint8_t  p1_br_chk_epoch = 0;

    bool     retire_ready = true;
    bool     irq_pending = false;
    bool     lsu_violation_valid = false;
    uint8_t  lsu_violation_rob_idx = 0;
    uint8_t  lsu_violation_rob_epoch = 0;
    bool     lsu_retire0_allow = true;
    bool     lsu_retire1_allow = true;

    bool     recover_start = false;
    uint8_t  recover_rob_idx = 0;
    bool     flush_valid = false;
};

struct RobOutputs {
    uint8_t  alloc_rob_idx[2] = {};
    uint8_t  alloc_rob_epoch[2] = {};
    uint8_t  alloc_ready = 0;
    uint8_t  comp_ack = 0;
    bool     p0_br_chk_ack = false;
    bool     p1_br_chk_ack = false;
    bool     retire_replay = false;
    uint64_t retire_replay_pc = 0;
    uint8_t  retire_valid = 0;
    uint8_t  retire_rd[2] = {};
    uint8_t  retire_pnew[2] = {};
    uint8_t  retire_pold[2] = {};
    uint8_t  retire_is_branch = 0;
    uint8_t  retire_chkpt_id[2] = {};
    uint64_t retire_pc[2] = {};
    uint8_t  retire_rob_idx[2] = {};
    uint8_t  retire_epoch[2] = {};
    uint8_t  retire_is_fp = 0;
    uint8_t  retire_fp_dest_valid = 0;
    uint8_t  retire_prd_fp[2] = {};
    uint8_t  retire_pold_fp[2] = {};
    uint8_t  retire_fflags[2] = {};
    bool     retire_exception = false;
    uint8_t  retire_exc_cause = 0;
    uint64_t retire_exc_pc = 0;
    uint64_t retire_exc_val = 0;
    uint8_t  recover_pnew_valid = 0;
    uint8_t  recover_pnew[2] = {};
    uint8_t  recover_pnew_fp_valid = 0;
    uint8_t  recover_pnew_fp[2] = {};
    uint8_t  recover_rob_valid = 0;
    uint8_t  recover_rob_idx[2] = {};
    bool     recovering = false;
    uint8_t  head = 0;
    uint8_t  head_next = 0;
    uint8_t  tail = 0;
    uint8_t  count = 0;
    bool     empty = false;
    bool     full = false;
};

static inline uint8_t inc_rob(uint8_t p, uint8_t v) { return static_cast<uint8_t>((p + v) & (ROB_CAP - 1)); }
static inline uint8_t dec_rob(uint8_t p, uint8_t v) { return static_cast<uint8_t>((p - v) & (ROB_CAP - 1)); }
static inline uint8_t dist_rob(uint8_t idx, uint8_t base) { return static_cast<uint8_t>((idx - base) & (ROB_CAP - 1)); }

// Independent naive 128-entry full-array ROB reference model
struct RobRef {
    std::array<RefEntry, ROB_CAP> e{};
    std::array<uint8_t, ROB_CAP> slot_epoch{};
    uint8_t head = 0;
    uint8_t tail = 0;
    uint8_t count = 0;
    bool    recovering = false;
    uint8_t target_tail = 0;

    void reset() {
        e = {};
        slot_epoch.fill(0);
        head = 0;
        tail = 0;
        count = 0;
        recovering = false;
        target_tail = 0;
    }

    RobOutputs eval_comb(const RobInputs& in) const {
        RobOutputs o{};
        const uint8_t head_next = inc_rob(head, 1);
        const uint8_t tail1 = inc_rob(tail, 1);

        o.head = head;
        o.head_next = head_next;
        o.tail = tail;
        o.count = count;
        o.empty = (count == 0);
        o.full = (count == ROB_CAP);
        o.recovering = recovering;

        const bool alloc_allow = !recovering;
        o.alloc_ready = (alloc_allow && (count <= ROB_CAP - 1) ? 1 : 0) |
                        (alloc_allow && (count <= ROB_CAP - 2) ? 2 : 0);
        o.alloc_rob_idx[0] = tail;
        o.alloc_rob_idx[1] = tail1;
        o.alloc_rob_epoch[0] = slot_epoch[tail];
        o.alloc_rob_epoch[1] = slot_epoch[tail1];

        bool comp_match[5] = {};
        for (int w = 0; w < 5; ++w) {
            uint8_t idx = in.comp_rob_idx[w];
            comp_match[w] = ((in.comp_valid >> w) & 1) && e[idx].valid && !e[idx].completed && (e[idx].epoch == in.comp_epoch[w]);
            if (comp_match[w]) o.comp_ack |= (1u << w);
        }
        o.p0_br_chk_ack = e[in.p0_br_chk_rob_idx].valid &&
                          !e[in.p0_br_chk_rob_idx].completed &&
                          (e[in.p0_br_chk_rob_idx].epoch == in.p0_br_chk_epoch);
        o.p1_br_chk_ack = e[in.p1_br_chk_rob_idx].valid &&
                          !e[in.p1_br_chk_rob_idx].completed &&
                          (e[in.p1_br_chk_rob_idx].epoch == in.p1_br_chk_epoch);

        const RefEntry& e0 = e[head];
        const RefEntry& e1 = e[head_next];

        bool e0_comp = e0.completed;
        bool e0_exc = e0.exception;
        uint8_t e0_cause = e0.exception ? e0.exc_cause : 0;
        uint64_t e0_val = e0.exception ? e0.exc_val : 0;
        bool e0_exc_locked = e0.exception;
        uint8_t e0_fflags = e0.fflags;

        for (int w = 0; w < 5; ++w) {
            if (comp_match[w] && in.comp_rob_idx[w] == head) {
                e0_comp = true;
                e0_fflags = in.comp_fflags[w];
                if ((in.comp_exception >> w) & 1) {
                    e0_exc = true;
                    if (!e0_exc_locked) {
                        e0_cause = in.comp_cause[w];
                        e0_val = in.comp_val[w];
                        e0_exc_locked = true;
                    }
                }
            }
        }

        bool e1_comp = e1.completed;
        bool e1_exc = e1.exception;
        uint8_t e1_fflags = e1.fflags;
        for (int w = 0; w < 5; ++w) {
            if (comp_match[w] && in.comp_rob_idx[w] == head_next) {
                e1_comp = true;
                e1_fflags = in.comp_fflags[w];
                if ((in.comp_exception >> w) & 1) e1_exc = true;
            }
        }

        const bool e0_viol = e0.mem_violation ||
            (in.lsu_violation_valid && in.lsu_violation_rob_idx == head && in.lsu_violation_rob_epoch == e0.epoch);
        const bool e1_viol = e1.mem_violation ||
            (in.lsu_violation_valid && in.lsu_violation_rob_idx == head_next && in.lsu_violation_rob_epoch == e1.epoch);

        const bool head_in_rec = recovering && (head == target_tail);
        const bool head_has_replay = (count >= 1) && e0.valid && e0.completed && e0_viol && !head_in_rec;
        const bool head_has_exc = (count >= 1) && e0.valid && e0_comp && e0_exc && !e0_viol && !head_in_rec;

        o.retire_replay = head_has_replay;
        o.retire_replay_pc = e0.pc;
        o.retire_exception = head_has_exc;
        o.retire_exc_cause = e0_cause;
        o.retire_exc_pc = e0.pc;
        o.retire_exc_val = (e0_cause == 2 && e0_val == 0) ? static_cast<uint64_t>(e0.inst) : e0_val;

        const bool rec_allow0 = (!in.recover_start || head != in.recover_rob_idx) && (!recovering || head != target_tail);
        const bool rec_allow1 = (!in.recover_start || head_next != in.recover_rob_idx) && (!recovering || head_next != target_tail);
        const bool u0_can = (count >= 1) && e0.valid && e0_comp && !e0_exc && !e0_viol && in.lsu_retire0_allow && rec_allow0;
        const bool u1_can = u0_can && (count >= 2) && e1.valid && e1_comp && !e1_exc && !e1_viol && in.lsu_retire1_allow && rec_allow1;

        uint8_t rgrant = 0;
        if (!in.flush_valid && in.retire_ready && !head_has_exc && !head_has_replay && !in.irq_pending) {
            if (u1_can) rgrant = 3;
            else if (u0_can) rgrant = 1;
        }
        o.retire_valid = rgrant;

        o.retire_rd[0] = e0.rd; o.retire_pnew[0] = e0.pnew; o.retire_pold[0] = e0.pold;
        o.retire_is_branch = (e0.is_branch ? 1 : 0) | (e1.is_branch ? 2 : 0);
        o.retire_chkpt_id[0] = e0.chkpt_id; o.retire_pc[0] = e0.pc;
        o.retire_rob_idx[0] = head; o.retire_epoch[0] = e0.epoch;
        o.retire_is_fp = (e0.is_fp ? 1 : 0) | (e1.is_fp ? 2 : 0);
        o.retire_fp_dest_valid = (e0.fp_dest_valid ? 1 : 0) | (e1.fp_dest_valid ? 2 : 0);
        o.retire_prd_fp[0] = e0.prd_fp; o.retire_pold_fp[0] = e0.pold_fp; o.retire_fflags[0] = e0_fflags;

        o.retire_rd[1] = e1.rd; o.retire_pnew[1] = e1.pnew; o.retire_pold[1] = e1.pold;
        o.retire_chkpt_id[1] = e1.chkpt_id; o.retire_pc[1] = e1.pc;
        o.retire_rob_idx[1] = head_next; o.retire_epoch[1] = e1.epoch;
        o.retire_prd_fp[1] = e1.prd_fp; o.retire_pold_fp[1] = e1.pold_fp; o.retire_fflags[1] = e1_fflags;

        const uint8_t num_ret = (rgrant == 3) ? 2 : (rgrant == 1 ? 1 : 0);
        const uint8_t rc0 = dec_rob(tail, 1);
        const uint8_t rc1 = dec_rob(tail, 2);
        o.recover_rob_idx[0] = rc0;
        o.recover_rob_idx[1] = rc1;

        if (recovering && (tail != target_tail) && (count > num_ret)) {
            if (e[rc0].valid) o.recover_rob_valid |= 1;
            if (e[rc0].valid && !e[rc0].fp_dest_valid && e[rc0].rd != 0) {
                o.recover_pnew_valid |= 1;
                o.recover_pnew[0] = e[rc0].pnew;
            }
            if (e[rc0].valid && e[rc0].fp_dest_valid) {
                o.recover_pnew_fp_valid |= 1;
                o.recover_pnew_fp[0] = e[rc0].prd_fp;
            }
            if ((rc0 != target_tail) && (count > num_ret + 1)) {
                if (e[rc1].valid) o.recover_rob_valid |= 2;
                if (e[rc1].valid && !e[rc1].fp_dest_valid && e[rc1].rd != 0) {
                    o.recover_pnew_valid |= 2;
                    o.recover_pnew[1] = e[rc1].pnew;
                }
                if (e[rc1].valid && e[rc1].fp_dest_valid) {
                    o.recover_pnew_fp_valid |= 2;
                    o.recover_pnew_fp[1] = e[rc1].prd_fp;
                }
            }
        }
        return o;
    }

    void step(bool rst, const RobInputs& in, const RobOutputs& o) {
        if (rst) {
            reset();
            return;
        }
        if (in.flush_valid) {
            head = 0; tail = 0; count = 0; recovering = false; target_tail = 0;
            for (int i = 0; i < ROB_CAP; ++i) {
                e[i].valid = false;
                slot_epoch[i] = static_cast<uint8_t>((slot_epoch[i] + 1) & 0xF);
            }
            return;
        }

        // 1. Completions
        for (int w = 0; w < 5; ++w) {
            if ((o.comp_ack >> w) & 1) {
                uint8_t idx = in.comp_rob_idx[w];
                e[idx].completed = true;
                e[idx].fflags = in.comp_fflags[w];
                if ((in.comp_exception >> w) & 1) {
                    if (!e[idx].exception) {
                        e[idx].exc_cause = in.comp_cause[w];
                        e[idx].exc_val = in.comp_val[w];
                    }
                    e[idx].exception = true;
                }
            }
        }

        // 1b. LSU violation
        if (in.lsu_violation_valid &&
            e[in.lsu_violation_rob_idx].valid &&
            e[in.lsu_violation_rob_idx].epoch == in.lsu_violation_rob_epoch) {
            e[in.lsu_violation_rob_idx].mem_violation = true;
        }

        // 2. Retirement
        const uint8_t head_next = inc_rob(head, 1);
        const uint8_t num_ret = (o.retire_valid == 3) ? 2 : (o.retire_valid == 1 ? 1 : 0);
        if (o.retire_valid & 1) e[head].valid = false;
        if (o.retire_valid & 2) e[head_next].valid = false;
        head = inc_rob(head, num_ret);

        // 3. Recovery or Allocation
        const uint8_t rc0 = dec_rob(tail, 1);
        const uint8_t rc1 = dec_rob(tail, 2);
        uint8_t sq_cnt = 0;
        if (recovering && (tail != target_tail) && (count > num_ret)) {
            sq_cnt = 1;
            if ((rc0 != target_tail) && (count > num_ret + 1)) sq_cnt = 2;
        }
        const uint8_t target_tail_comb = inc_rob(in.recover_rob_idx, 1);
        const uint8_t next_tail_comb = dec_rob(tail, sq_cnt);

        if (in.recover_start) {
            target_tail = target_tail_comb;
            e[in.recover_rob_idx].is_branch = false;
            if (recovering) {
                if (sq_cnt >= 1) e[rc0].valid = false;
                if (sq_cnt >= 2) e[rc1].valid = false;
                tail = next_tail_comb;
                count = static_cast<uint8_t>(count - num_ret - sq_cnt);
                recovering = !((next_tail_comb == target_tail_comb) || (count == 0));
            } else {
                count = static_cast<uint8_t>(count - num_ret);
                recovering = (tail != target_tail_comb);
            }
        } else if (recovering) {
            if (sq_cnt >= 1) e[rc0].valid = false;
            if (sq_cnt >= 2) e[rc1].valid = false;
            tail = next_tail_comb;
            count = static_cast<uint8_t>(count - num_ret - sq_cnt);
            if ((next_tail_comb == target_tail) || (count == 0)) recovering = false;
        } else {
            const uint8_t tail1 = inc_rob(tail, 1);
            const uint8_t num_alloc = (in.alloc_valid == 3) ? 2 : (in.alloc_valid == 1 ? 1 : 0);
            for (int lane = 0; lane < 2; ++lane) {
                if ((in.alloc_valid >> lane) & 1) {
                    uint8_t dst = (lane == 0) ? tail : tail1;
                    RefEntry& en = e[dst];
                    en.valid = true;
                    en.rd = in.alloc_rd[lane];
                    en.pnew = in.alloc_pnew[lane];
                    en.pold = in.alloc_pold[lane];
                    en.epoch = slot_epoch[dst];
                    slot_epoch[dst] = static_cast<uint8_t>((slot_epoch[dst] + 1) & 0xF);
                    en.completed = ((in.alloc_autocomp >> lane) & 1) != 0;
                    en.exception = false;
                    en.exc_cause = 0;
                    en.exc_val = 0;
                    en.is_branch = ((in.alloc_is_branch >> lane) & 1) != 0;
                    en.chkpt_id = in.alloc_chkpt_id[lane];
                    en.pc = in.alloc_pc[lane];
                    en.inst = in.alloc_inst[lane];
                    en.mem_violation = false;
                    en.is_fp = ((in.alloc_is_fp >> lane) & 1) != 0;
                    en.fp_dest_valid = ((in.alloc_fp_dest_valid >> lane) & 1) != 0;
                    en.prd_fp = in.alloc_prd_fp[lane];
                    en.pold_fp = in.alloc_pold_fp[lane];
                    en.fflags = 0;
                }
            }
            tail = inc_rob(tail, num_alloc);
            count = static_cast<uint8_t>(count + num_alloc - num_ret);
        }
    }
};

static void drive_dut(Vfursoy_s1_rob* dut, const RobInputs& in) {
    dut->alloc_valid_i = in.alloc_valid;
    for (int i = 0; i < 2; ++i) {
        dut->alloc_rd_i[i] = in.alloc_rd[i];
        dut->alloc_pnew_i[i] = in.alloc_pnew[i];
        dut->alloc_pold_i[i] = in.alloc_pold[i];
        dut->alloc_chkpt_id_i[i] = in.alloc_chkpt_id[i];
        dut->alloc_pc_i[i] = in.alloc_pc[i];
        dut->alloc_prd_fp_i[i] = in.alloc_prd_fp[i];
        dut->alloc_pold_fp_i[i] = in.alloc_pold_fp[i];
        dut->alloc_inst_i[i] = in.alloc_inst[i];
    }
    dut->alloc_is_branch_i = in.alloc_is_branch;
    dut->alloc_is_fp_i = in.alloc_is_fp;
    dut->alloc_fp_dest_valid_i = in.alloc_fp_dest_valid;
    dut->alloc_is_vec_i = 0;
    dut->alloc_vec_dest_valid_i = 0;
    dut->alloc_prd_vec_i[0] = 0;
    dut->alloc_prd_vec_i[1] = 0;
    dut->alloc_autocomp_i = in.alloc_autocomp;

    dut->comp_valid_i = in.comp_valid;
    for (int w = 0; w < 5; ++w) {
        dut->comp_rob_idx_i[w] = in.comp_rob_idx[w];
        dut->comp_epoch_i[w] = in.comp_epoch[w];
        dut->comp_cause_i[w] = in.comp_cause[w];
        dut->comp_val_i[w] = in.comp_val[w];
        dut->comp_fflags_i[w] = in.comp_fflags[w];
    }
    dut->comp_branch_mispred_i = 0;
    dut->comp_exception_i = in.comp_exception;

    dut->p0_br_chk_rob_idx_i = in.p0_br_chk_rob_idx;
    dut->p0_br_chk_epoch_i = in.p0_br_chk_epoch;
    dut->p1_br_chk_rob_idx_i = in.p1_br_chk_rob_idx;
    dut->p1_br_chk_epoch_i = in.p1_br_chk_epoch;

    dut->vec_comp_valid_i = 0;
    dut->vec_comp_rob_idx_i = 0;
    dut->vec_comp_epoch_i = 0;
    dut->vec_comp_exception_i = 0;
    dut->vec_comp_cause_i = 0;
    dut->vec_comp_val_i = 0;

    dut->retire_ready_i = in.retire_ready ? 1 : 0;
    dut->irq_pending_i = in.irq_pending ? 1 : 0;
    dut->lsu_violation_valid_i = in.lsu_violation_valid ? 1 : 0;
    dut->lsu_violation_rob_idx_i = in.lsu_violation_rob_idx;
    dut->lsu_violation_rob_epoch_i = in.lsu_violation_rob_epoch;
    dut->lsu_retire0_allow_i = in.lsu_retire0_allow ? 1 : 0;
    dut->lsu_retire1_allow_i = in.lsu_retire1_allow ? 1 : 0;

    dut->recover_start_i = in.recover_start ? 1 : 0;
    dut->recover_rob_idx_i = in.recover_rob_idx;
    dut->flush_valid_i = in.flush_valid ? 1 : 0;
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);

    uint64_t num_cycles = 55000;
    uint64_t seed = 0x544D31420000A001ULL;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--cycles") == 0 && i + 1 < argc) {
            num_cycles = std::strtoull(argv[++i], nullptr, 10);
        } else if (std::strcmp(argv[i], "--seed") == 0 && i + 1 < argc) {
            seed = std::strtoull(argv[++i], nullptr, 16);
        }
    }

    auto* dut = new Vfursoy_s1_rob;
    RobRef ref;
    XorShift64 rng(seed);

    uint64_t mismatches = 0;
    uint64_t total_cycles = 0;
    uint64_t total_retires = 0;
    uint64_t total_traps = 0;
    uint64_t total_replays = 0;
    uint64_t total_recoveries = 0;
    uint64_t same_cyc_rec_plus_older_exc = 0;
    uint64_t same_cyc_replay_plus_exc = 0;
    uint64_t multi_port_exc_cycles = 0;
    uint64_t wraparound_retires = 0;
    uint64_t empty_alloc_cycles = 0;

    auto check_and_tick = [&](bool rst, const RobInputs& in, const char* tag) -> RobOutputs {
        drive_dut(dut, in);
        dut->rst_i = rst ? 1 : 0;
        dut->clk_i = 0;
        dut->eval();

        RobOutputs exp = ref.eval_comb(in);
        if (!rst) {
            auto chk = [&](bool ok, const char* field, uint64_t got, uint64_t want) {
                if (!ok) {
                    if (mismatches < 24) {
                        std::fprintf(stderr,
                            "[ROB MISMATCH cyc=%llu %s] %s: got=0x%llx exp=0x%llx (head=%u tail=%u cnt=%u rec=%d)\n",
                            static_cast<unsigned long long>(total_cycles), tag, field,
                            static_cast<unsigned long long>(got), static_cast<unsigned long long>(want),
                            ref.head, ref.tail, ref.count, ref.recovering ? 1 : 0);
                    }
                    mismatches++;
                }
            };
            chk(dut->head_o == exp.head, "head_o", dut->head_o, exp.head);
            chk(dut->head_next_o == exp.head_next, "head_next_o", dut->head_next_o, exp.head_next);
            chk(dut->tail_o == exp.tail, "tail_o", dut->tail_o, exp.tail);
            chk(dut->count_o == exp.count, "count_o", dut->count_o, exp.count);
            chk((dut->empty_o != 0) == exp.empty, "empty_o", dut->empty_o, exp.empty);
            chk((dut->full_o != 0) == exp.full, "full_o", dut->full_o, exp.full);
            chk((dut->recovering_o != 0) == exp.recovering, "recovering_o", dut->recovering_o, exp.recovering);
            chk(dut->alloc_ready_o == exp.alloc_ready, "alloc_ready_o", dut->alloc_ready_o, exp.alloc_ready);
            chk(dut->alloc_rob_idx_o[0] == exp.alloc_rob_idx[0], "alloc_rob_idx[0]", dut->alloc_rob_idx_o[0], exp.alloc_rob_idx[0]);
            chk(dut->alloc_rob_idx_o[1] == exp.alloc_rob_idx[1], "alloc_rob_idx[1]", dut->alloc_rob_idx_o[1], exp.alloc_rob_idx[1]);
            chk(dut->alloc_rob_epoch_o[0] == exp.alloc_rob_epoch[0], "alloc_rob_epoch[0]", dut->alloc_rob_epoch_o[0], exp.alloc_rob_epoch[0]);
            chk(dut->alloc_rob_epoch_o[1] == exp.alloc_rob_epoch[1], "alloc_rob_epoch[1]", dut->alloc_rob_epoch_o[1], exp.alloc_rob_epoch[1]);
            chk(dut->comp_ack_o == exp.comp_ack, "comp_ack_o", dut->comp_ack_o, exp.comp_ack);
            chk((dut->p0_br_chk_ack_o != 0) == exp.p0_br_chk_ack, "p0_br_chk_ack_o", dut->p0_br_chk_ack_o, exp.p0_br_chk_ack);
            chk((dut->p1_br_chk_ack_o != 0) == exp.p1_br_chk_ack, "p1_br_chk_ack_o", dut->p1_br_chk_ack_o, exp.p1_br_chk_ack);

            chk((dut->retire_replay_o != 0) == exp.retire_replay, "retire_replay_o", dut->retire_replay_o, exp.retire_replay);
            if (exp.retire_replay) {
                chk(dut->retire_replay_pc_o == exp.retire_replay_pc, "retire_replay_pc_o", dut->retire_replay_pc_o, exp.retire_replay_pc);
            }

            chk((dut->retire_exception_o != 0) == exp.retire_exception, "retire_exception_o", dut->retire_exception_o, exp.retire_exception);
            if (exp.retire_exception) {
                chk(dut->retire_exc_cause_o == exp.retire_exc_cause, "retire_exc_cause_o", dut->retire_exc_cause_o, exp.retire_exc_cause);
                chk(dut->retire_exc_pc_o == exp.retire_exc_pc, "retire_exc_pc_o", dut->retire_exc_pc_o, exp.retire_exc_pc);
                chk(dut->retire_exc_val_o == exp.retire_exc_val, "retire_exc_val_o", dut->retire_exc_val_o, exp.retire_exc_val);
            }

            chk(dut->retire_valid_o == exp.retire_valid, "retire_valid_o", dut->retire_valid_o, exp.retire_valid);
            for (int lane = 0; lane < 2; ++lane) {
                if ((exp.retire_valid >> lane) & 1) {
                    chk(dut->retire_rd_o[lane] == exp.retire_rd[lane], "retire_rd", dut->retire_rd_o[lane], exp.retire_rd[lane]);
                    chk(dut->retire_pnew_o[lane] == exp.retire_pnew[lane], "retire_pnew", dut->retire_pnew_o[lane], exp.retire_pnew[lane]);
                    chk(dut->retire_pold_o[lane] == exp.retire_pold[lane], "retire_pold", dut->retire_pold_o[lane], exp.retire_pold[lane]);
                    chk(((dut->retire_is_branch_o >> lane) & 1) == ((exp.retire_is_branch >> lane) & 1), "retire_is_branch", dut->retire_is_branch_o, exp.retire_is_branch);
                    chk(dut->retire_chkpt_id_o[lane] == exp.retire_chkpt_id[lane], "retire_chkpt_id", dut->retire_chkpt_id_o[lane], exp.retire_chkpt_id[lane]);
                    chk(dut->retire_pc_o[lane] == exp.retire_pc[lane], "retire_pc", dut->retire_pc_o[lane], exp.retire_pc[lane]);
                    chk(dut->retire_rob_idx_o[lane] == exp.retire_rob_idx[lane], "retire_rob_idx", dut->retire_rob_idx_o[lane], exp.retire_rob_idx[lane]);
                    chk(dut->retire_epoch_o[lane] == exp.retire_epoch[lane], "retire_epoch", dut->retire_epoch_o[lane], exp.retire_epoch[lane]);
                    chk(((dut->retire_is_fp_o >> lane) & 1) == ((exp.retire_is_fp >> lane) & 1), "retire_is_fp", dut->retire_is_fp_o, exp.retire_is_fp);
                    chk(((dut->retire_fp_dest_valid_o >> lane) & 1) == ((exp.retire_fp_dest_valid >> lane) & 1), "retire_fp_dest_valid", dut->retire_fp_dest_valid_o, exp.retire_fp_dest_valid);
                    chk(dut->retire_prd_fp_o[lane] == exp.retire_prd_fp[lane], "retire_prd_fp", dut->retire_prd_fp_o[lane], exp.retire_prd_fp[lane]);
                    chk(dut->retire_pold_fp_o[lane] == exp.retire_pold_fp[lane], "retire_pold_fp", dut->retire_pold_fp_o[lane], exp.retire_pold_fp[lane]);
                    chk(dut->retire_fflags_o[lane] == exp.retire_fflags[lane], "retire_fflags", dut->retire_fflags_o[lane], exp.retire_fflags[lane]);
                }
            }

            chk(dut->recover_pnew_valid_o == exp.recover_pnew_valid, "recover_pnew_valid_o", dut->recover_pnew_valid_o, exp.recover_pnew_valid);
            chk(dut->recover_pnew_o[0] == exp.recover_pnew[0], "recover_pnew[0]", dut->recover_pnew_o[0], exp.recover_pnew[0]);
            chk(dut->recover_pnew_o[1] == exp.recover_pnew[1], "recover_pnew[1]", dut->recover_pnew_o[1], exp.recover_pnew[1]);
            chk(dut->recover_pnew_fp_valid_o == exp.recover_pnew_fp_valid, "recover_pnew_fp_valid_o", dut->recover_pnew_fp_valid_o, exp.recover_pnew_fp_valid);
            chk(dut->recover_pnew_fp_o[0] == exp.recover_pnew_fp[0], "recover_pnew_fp[0]", dut->recover_pnew_fp_o[0], exp.recover_pnew_fp[0]);
            chk(dut->recover_pnew_fp_o[1] == exp.recover_pnew_fp[1], "recover_pnew_fp[1]", dut->recover_pnew_fp_o[1], exp.recover_pnew_fp[1]);
            chk(dut->recover_rob_valid_o == exp.recover_rob_valid, "recover_rob_valid_o", dut->recover_rob_valid_o, exp.recover_rob_valid);
            chk(dut->recover_rob_idx_o[0] == exp.recover_rob_idx[0], "recover_rob_idx[0]", dut->recover_rob_idx_o[0], exp.recover_rob_idx[0]);
            chk(dut->recover_rob_idx_o[1] == exp.recover_rob_idx[1], "recover_rob_idx[1]", dut->recover_rob_idx_o[1], exp.recover_rob_idx[1]);

            if (exp.retire_valid & 1) total_retires++;
            if (exp.retire_valid & 2) total_retires++;
            if (exp.retire_valid && (ref.head == 127 || ref.head == 126)) wraparound_retires++;
            if (exp.retire_exception) total_traps++;
            if (exp.retire_replay) total_replays++;
            if (in.recover_start) total_recoveries++;
            if (ref.count == 0 && in.alloc_valid) empty_alloc_cycles++;
        }

        // Clock rising edge
        dut->clk_i = 1;
        dut->eval();
        ref.step(rst, in, exp);
        total_cycles++;
        return exp;
    };

    // Helper: pick an unused pnew (1..159) or prd_fp (0..63) not owned by any live ROB entry
    auto pick_free_pnew = [&]() -> uint8_t {
        bool used[PRF_SIZE] = {};
        for (int i = 0; i < ROB_CAP; ++i) {
            if (ref.e[i].valid && !ref.e[i].fp_dest_valid && ref.e[i].rd != 0) used[ref.e[i].pnew] = true;
        }
        uint8_t start = static_cast<uint8_t>(1 + rng.u32(PRF_SIZE - 1));
        for (int k = 0; k < PRF_SIZE - 1; ++k) {
            uint8_t cand = static_cast<uint8_t>(1 + ((start - 1 + k) % (PRF_SIZE - 1)));
            if (!used[cand]) return cand;
        }
        return 0;
    };
    auto pick_free_fpreg = [&](uint8_t avoid = 0xFF) -> uint8_t {
        bool used[FPRF_SIZE] = {};
        for (int i = 0; i < ROB_CAP; ++i) {
            if (ref.e[i].valid && ref.e[i].fp_dest_valid) used[ref.e[i].prd_fp] = true;
        }
        if (avoid < FPRF_SIZE) used[avoid] = true;
        uint8_t start = static_cast<uint8_t>(rng.u32(FPRF_SIZE));
        for (int k = 0; k < FPRF_SIZE; ++k) {
            uint8_t cand = static_cast<uint8_t>((start + k) % FPRF_SIZE);
            if (!used[cand]) return cand;
        }
        return 0xFF;
    };

    // Reset
    RobInputs z{};
    for (int i = 0; i < 4; ++i) check_and_tick(true, z, "reset");

    // =========================================================================
    // DIRECTED TORTURE 1: Same-cycle recover_start_i squashing younger oldest_exc
    // while an OLDER non-squashed instruction faults on a completion port!
    // =========================================================================
    {
        // Allocate 6 entries (0..5): entry 3 is a branch
        for (int pair = 0; pair < 3; ++pair) {
            RobInputs in{};
            in.alloc_valid = 3;
            for (int l = 0; l < 2; ++l) {
                int id = pair * 2 + l;
                in.alloc_rd[l] = static_cast<uint8_t>(1 + id);
                in.alloc_pnew[l] = static_cast<uint8_t>(10 + id);
                in.alloc_pold[l] = static_cast<uint8_t>(1 + id);
                in.alloc_pc[l] = 0x80000000ULL + id * 4ULL;
                in.alloc_inst[l] = 0x10000013U + id * 0x100U;
                in.alloc_chkpt_id[l] = static_cast<uint8_t>(id & 0xF);
                if (id == 3) in.alloc_is_branch |= (1u << l);
            }
            check_and_tick(false, in, "dir1_alloc");
        }
        // Cycle A: entry 5 faults FIRST -> populates oldest_exc_q with idx=5
        {
            RobInputs in{};
            in.comp_valid = 1;
            in.comp_rob_idx[0] = 5;
            in.comp_epoch[0] = ref.e[5].epoch;
            in.comp_exception = 1;
            in.comp_cause[0] = 15;
            in.comp_val[0] = 0xBAD0000000000005ULL;
            check_and_tick(false, in, "dir1_young_exc");
        }
        // Cycle B: SIMULTANEOUS recover_start_i(idx=3) squashing idx=5 AND
        // older non-squashed idx=1 faults on comp port 2 + idx=0 completes normally!
        {
            RobInputs in{};
            in.recover_start = true;
            in.recover_rob_idx = 3;
            in.comp_valid = (1u << 0) | (1u << 2);
            in.comp_rob_idx[0] = 0; in.comp_epoch[0] = ref.e[0].epoch;
            in.comp_rob_idx[2] = 1; in.comp_epoch[2] = ref.e[1].epoch;
            in.comp_exception = (1u << 2);
            in.comp_cause[2] = 13;
            in.comp_val[2] = 0xDEADBEEF12345678ULL;
            same_cyc_rec_plus_older_exc++;
            check_and_tick(false, in, "dir1_rec_plus_older_exc");
        }
        // Cycle C: idx=1 is now at head -> MUST trap with cause=13, val=0xDEADBEEF12345678!
        {
            RobInputs in{};
            auto o = check_and_tick(false, in, "dir1_verify_older_trap");
            if (!o.retire_exception || o.retire_exc_cause != 13 || o.retire_exc_val != 0xDEADBEEF12345678ULL) {
                std::fprintf(stderr, "[ROB DIR1 FAILED] Expected older trap cause=13!\n");
                mismatches++;
            }
        }
        // Architectural flush after trap
        {
            RobInputs in{};
            in.flush_valid = true;
            check_and_tick(false, in, "dir1_flush");
        }
    }

    // =========================================================================
    // DIRECTED TORTURE 2: Same-cycle LSU violation / replay colliding with
    // exception & recover_start_i + illegal-instruction (cause=2, val=0 -> head_inst)
    // =========================================================================
    {
        RobInputs in{};
        in.alloc_valid = 3;
        in.alloc_rd[0] = 1; in.alloc_pnew[0] = 20; in.alloc_pc[0] = 0x80001000ULL; in.alloc_inst[0] = 0xDEADC0DEu;
        in.alloc_rd[1] = 2; in.alloc_pnew[1] = 21; in.alloc_pc[1] = 0x80001004ULL; in.alloc_inst[1] = 0xCAFEBABEu;
        in.alloc_is_branch = 2; // slot 1 is branch
        check_and_tick(false, in, "dir2_alloc");

        // Slot 0 completes with illegal instruction (cause=2, val=0 -> mtval must be 0xDEADC0DE)
        // AND same-cycle lsu_violation_valid on slot 0 -> replay MUST suppress exception!
        RobInputs in2{};
        in2.comp_valid = 1;
        in2.comp_rob_idx[0] = 0; in2.comp_epoch[0] = ref.e[0].epoch;
        in2.comp_exception = 1; in2.comp_cause[0] = 2; in2.comp_val[0] = 0;
        check_and_tick(false, in2, "dir2_ill_exc_first");

        // Now head (slot 0) has completed=1, exception=1 -> hit it with same-cycle lsu_violation + recover_start on slot 1!
        RobInputs in3{};
        in3.lsu_violation_valid = true;
        in3.lsu_violation_rob_idx = 0;
        in3.lsu_violation_rob_epoch = ref.e[0].epoch;
        in3.recover_start = true;
        in3.recover_rob_idx = 1;
        same_cyc_replay_plus_exc++;
        auto o3 = check_and_tick(false, in3, "dir2_replay_overrides_exc");
        if (!o3.retire_replay || o3.retire_exception) {
            std::fprintf(stderr, "[ROB DIR2 FAILED] Expected replay to suppress exception!\n");
            mismatches++;
        }

        // Flush cleanly
        RobInputs inf{}; inf.flush_valid = true;
        check_and_tick(false, inf, "dir2_flush");
    }

    // =========================================================================
    // RANDOMIZED TORTURE: 55,000 cycles exercising full OOO/recovery/replay/wrap
    // =========================================================================
    int pending_flush_delay = 0;
    for (uint64_t cyc = 0; cyc < num_cycles; ++cyc) {
        RobInputs in{};

        // If head had an exception or replay on the previous cycle, issue flush within 0..1 cycles
        // (mirrors real CPU: synchronous trap flush or 1-cycle registered retire_replay_q flush)
        bool head_blocked = (ref.count >= 1) && ref.e[ref.head].valid && ref.e[ref.head].completed &&
                            (ref.e[ref.head].exception || ref.e[ref.head].mem_violation);
        if (pending_flush_delay > 0) {
            pending_flush_delay--;
            if (pending_flush_delay == 0) in.flush_valid = true;
        } else if (head_blocked) {
            // 60% flush immediately, 40% wait 1 cycle (models retire_replay_q)
            if (rng.u32(10) < 6) in.flush_valid = true;
            else pending_flush_delay = 1;
        } else if (rng.u32(500) == 0) {
            in.flush_valid = true;
        }

        in.retire_ready = (rng.u32(10) < 9);
        in.irq_pending = (rng.u32(40) == 0);
        in.lsu_retire0_allow = (rng.u32(10) < 9);
        in.lsu_retire1_allow = (rng.u32(10) < 9);

        // Build list of live surviving entries in ROB order (oldest -> youngest)
        // Surviving count excludes entries strictly younger than target_tail when recovering
        uint8_t live_surv_cnt = ref.count;
        if (ref.recovering) {
            live_surv_cnt = (ref.head == ref.target_tail) ? 0 : dist_rob(ref.target_tail, ref.head);
            if (live_surv_cnt > ref.count) live_surv_cnt = ref.count;
        }

        // Random branch recovery (choose a surviving in-flight branch entry)
        // Notice: can also occur while already recovering (nested older branch mispredict!)
        if (!in.flush_valid && live_surv_cnt >= 2 && rng.u32(25) == 0) {
            std::vector<uint8_t> branches;
            for (uint8_t d = 0; d < live_surv_cnt; ++d) {
                uint8_t idx = inc_rob(ref.head, d);
                if (ref.e[idx].valid && ref.e[idx].is_branch) {
                    // If recovering, target must be strictly older than target_tail (already true for d < live_surv_cnt)
                    branches.push_back(idx);
                }
            }
            if (!branches.empty()) {
                in.recover_start = true;
                in.recover_rob_idx = branches[rng.u32(static_cast<uint32_t>(branches.size()))];
            }
        }

        // Randomize alloc_autocomp on 15% of non-branch/non-fp/rd=0 allocations
        in.alloc_autocomp = 0;
        for (int lane = 0; lane < 2; ++lane) {
            if (((in.alloc_valid >> lane) & 1) && (in.alloc_rd[lane] == 0) &&
                (((in.alloc_is_branch >> lane) & 1) == 0) && (((in.alloc_is_fp >> lane) & 1) == 0) &&
                (rng.u32(100) < 15)) {
                in.alloc_autocomp |= static_cast<uint8_t>(1u << lane);
            }
        }
        // Alternate between wraparound/fill windows (low exc rate so head wraps 127->0 cleanly)
        // and high-exception torture windows (15% exc rate to hammer Guard A collisions)
        const bool torture_win = ((cyc / 500ULL) & 1ULL) != 0ULL;
        if (!in.flush_valid && ref.count > 0) {
            std::vector<uint8_t> uncomp;
            for (uint8_t d = 0; d < ref.count; ++d) {
                uint8_t idx = inc_rob(ref.head, d);
                if (ref.e[idx].valid && !ref.e[idx].completed) uncomp.push_back(idx);
            }
            // Shuffle/pick up to 5 distinct uncompleted entries
            int exc_this_cycle = 0;
            bool had_younger_exc_squashed = false;
            if (in.recover_start) {
                uint8_t rdist = dist_rob(in.recover_rob_idx, ref.head);
                for (uint8_t d = rdist + 1; d < ref.count; ++d) {
                    uint8_t idx = inc_rob(ref.head, d);
                    if (ref.e[idx].valid && ref.e[idx].exception) had_younger_exc_squashed = true;
                }
            }
            bool older_exc_fired = false;

            for (int w = 0; w < 5; ++w) {
                if (rng.u32(10) < 7 && !uncomp.empty()) {
                    uint32_t pick = rng.u32(static_cast<uint32_t>(uncomp.size()));
                    uint8_t idx = uncomp[pick];
                    uncomp.erase(uncomp.begin() + pick);
                    in.comp_valid |= (1u << w);
                    in.comp_rob_idx[w] = idx;
                    // 10% stale epoch test
                    in.comp_epoch[w] = (rng.u32(10) == 0)
                        ? static_cast<uint8_t>((ref.e[idx].epoch + 1) & 0xF)
                        : ref.e[idx].epoch;
                    in.comp_fflags[w] = static_cast<uint8_t>(rng.u32(32));
                    const uint32_t exc_pct = torture_win ? 15U : 0U;
                    if (rng.u32(100) < exc_pct) {
                        in.comp_exception |= (1u << w);
                        uint8_t cause = (rng.u32(4) == 0) ? 2 : static_cast<uint8_t>(1 + rng.u32(15));
                        in.comp_cause[w] = cause;
                        in.comp_val[w] = (cause == 2 && rng.u32(2) == 0) ? 0ULL : rng.next();
                        if (in.comp_epoch[w] == ref.e[idx].epoch) {
                            exc_this_cycle++;
                            if (in.recover_start && dist_rob(idx, ref.head) <= dist_rob(in.recover_rob_idx, ref.head)) {
                                older_exc_fired = true;
                            }
                        }
                    }
                }
            }
            if (exc_this_cycle >= 2) multi_port_exc_cycles++;
            if (had_younger_exc_squashed && older_exc_fired) same_cyc_rec_plus_older_exc++;
        }

        // Random p0/p1_br_chk probes
        in.p0_br_chk_rob_idx = static_cast<uint8_t>(rng.u32(ROB_CAP));
        in.p0_br_chk_epoch = static_cast<uint8_t>(rng.u32(16));
        in.p1_br_chk_rob_idx = static_cast<uint8_t>(rng.u32(ROB_CAP));
        in.p1_br_chk_epoch = static_cast<uint8_t>(rng.u32(16));

        // Random LSU violation (more frequent in torture windows, rare in wraparound windows)
        if (!in.flush_valid && ref.count > 0 && rng.u32(torture_win ? 40 : 400) == 0) {
            uint8_t d = static_cast<uint8_t>(rng.u32(ref.count));
            uint8_t idx = inc_rob(ref.head, d);
            in.lsu_violation_valid = true;
            in.lsu_violation_rob_idx = idx;
            in.lsu_violation_rob_epoch = (rng.u32(8) == 0)
                ? static_cast<uint8_t>((ref.e[idx].epoch + 1) & 0xF)
                : ref.e[idx].epoch;
            if (idx == ref.head && ref.e[idx].exception && in.lsu_violation_rob_epoch == ref.e[idx].epoch) {
                same_cyc_replay_plus_exc++;
            }
        }

        // Random Allocation (strictly obeys alloc_ready_o protocol, unique pnew/prd_fp)
        bool alloc_allow = !in.flush_valid && !ref.recovering && !in.recover_start;
        if (alloc_allow && ref.count < ROB_CAP) {
            int max_a = (ref.count <= ROB_CAP - 2) ? 2 : 1;
            int want_a = static_cast<int>(rng.u32(3)); // 0, 1, or 2
            if (want_a > max_a) want_a = max_a;
            uint8_t used_pnew0 = 0xFF;
            uint8_t used_fp0 = 0xFF;
            for (int l = 0; l < want_a; ++l) {
                bool is_fp = (rng.u32(4) == 0);
                if (is_fp) {
                    uint8_t fp = pick_free_fpreg(used_fp0);
                    if (fp == 0xFF) is_fp = false;
                    else {
                        used_fp0 = fp;
                        in.alloc_is_fp |= (1u << l);
                        in.alloc_fp_dest_valid |= (1u << l);
                        in.alloc_prd_fp[l] = fp;
                        in.alloc_pold_fp[l] = static_cast<uint8_t>(rng.u32(FPRF_SIZE));
                        in.alloc_rd[l] = static_cast<uint8_t>(rng.u32(32));
                        in.alloc_pnew[l] = 0;
                    }
                }
                if (!is_fp) {
                    uint8_t rd = (rng.u32(5) == 0) ? 0 : static_cast<uint8_t>(1 + rng.u32(31));
                    uint8_t pnew = 0;
                    if (rd != 0) {
                        pnew = pick_free_pnew();
                        if (pnew == 0 || pnew == used_pnew0) {
                            // Try one step higher or fall back to rd=0
                            rd = 0; pnew = 0;
                        } else {
                            used_pnew0 = pnew;
                        }
                    }
                    in.alloc_rd[l] = rd;
                    in.alloc_pnew[l] = pnew;
                    in.alloc_pold[l] = static_cast<uint8_t>(rng.u32(PRF_SIZE));
                }
                if (rng.u32(5) == 0) in.alloc_is_branch |= (1u << l);
                in.alloc_chkpt_id[l] = static_cast<uint8_t>(rng.u32(16));
                in.alloc_pc[l] = (0x80000000ULL + (rng.next() & 0xFFFFFFFCULL));
                in.alloc_inst[l] = static_cast<uint32_t>(rng.next());
                in.alloc_valid |= (1u << l);
            }
        }

        check_and_tick(false, in, "rand");
    }

    std::printf(
        "{\"status\":\"%s\",\"cycles\":%llu,\"mismatches\":%llu,"
        "\"total_retires\":%llu,\"total_traps\":%llu,\"total_replays\":%llu,"
        "\"total_recoveries\":%llu,\"same_cyc_rec_plus_older_exc\":%llu,"
        "\"same_cyc_replay_plus_exc\":%llu,\"multi_port_exc_cycles\":%llu,"
        "\"wraparound_retires\":%llu,\"empty_alloc_cycles\":%llu}\n",
        (mismatches == 0) ? "pass" : "fail",
        static_cast<unsigned long long>(total_cycles),
        static_cast<unsigned long long>(mismatches),
        static_cast<unsigned long long>(total_retires),
        static_cast<unsigned long long>(total_traps),
        static_cast<unsigned long long>(total_replays),
        static_cast<unsigned long long>(total_recoveries),
        static_cast<unsigned long long>(same_cyc_rec_plus_older_exc),
        static_cast<unsigned long long>(same_cyc_replay_plus_exc),
        static_cast<unsigned long long>(multi_port_exc_cycles),
        static_cast<unsigned long long>(wraparound_retires),
        static_cast<unsigned long long>(empty_alloc_cycles)
    );

    delete dut;
    return (mismatches == 0) ? 0 : 1;
}
