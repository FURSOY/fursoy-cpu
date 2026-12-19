// =============================================================================
// Fursoy Slice-3.5 Port-1 Buffer Recovery Directed Tests & 50k-Cycle Diff Fuzz
// =============================================================================
// Independently tests `rtl/core/fursoy_s1_port1_buffers.sv` against a clean C++
// golden reference model (`std::deque` / `std::optional`) for all 5 recovery corner cases:
//   - repro4a (bubble-compact): recover_valid_i=1, pop=0, q[0] squashed, q[1] survives
//                     (mul_q & alu1_q) — bubble freeze strands q[1] forever.
//   - repro4b (pop-recover-race): recover_valid_i=1, pop=1, q[0] survives, q[1] squashed
//                     (mul_q & alu1_q) — non-blocking pop resurrects squashed q[1].
//   - repro4c (idle-occupancy): p1_buf_idle_o false-1 when valid surviving entry sits in
//                     q[1] or q[2] (mul_q & alu1_q).
//   - repro4d (squashed-head-wb): recover_valid_i=1 with squashed head entry (div_buf_q,
//                     mul_q[0], alu1_q[0]) — wb_valid_o erroneously fires.
//   - repro4e (push-compact): recover_valid_i=1, pop=0, q[0..1] squashed, q[2] survives
//                     + surviving arrival pushes same cycle (mul_q & alu1_q) —
//                     surviving q[2] overwritten and lost.
//   - fuzz_50k:       50,000-cycle golden-reference differential fuzz across
//                     div_buf_q, mul_q[0..2], alu1_q[0..2], wraparound rob_head_i,
//                     back-to-back recoveries, flushes, 3/3 full, and simultaneous
//                     div+mul+alu1 arrivals.
// =============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <iostream>
#include <optional>
#include <random>
#include <string>
#include <vector>

#include "Vfursoy_s1_port1_buffers.h"
#include "verilated.h"

namespace {

struct Entry {
    uint64_t data      = 0;
    uint8_t  pnew      = 0;
    uint8_t  rob_idx   = 0;
    uint8_t  rob_epoch = 0;
};

static inline uint8_t rob_dist(uint8_t idx, uint8_t head) {
    return static_cast<uint8_t>((idx - head) & 0x7FU);
}

static inline bool is_squashed(bool recover_valid, uint8_t rob_idx,
                               uint8_t recover_rob_idx, uint8_t rob_head) {
    return recover_valid && (rob_dist(rob_idx, rob_head) > rob_dist(recover_rob_idx, rob_head));
}

struct CycleInputs {
    bool     flush_valid     = false;
    bool     recover_valid   = false;
    uint8_t  recover_rob_idx = 0;
    uint8_t  rob_head        = 0;
    uint8_t  mul_in_flight   = 0;
    uint8_t  alu1_in_flight  = 0;
    bool     divider_busy    = false;

    bool     div_valid       = false;
    Entry    div_e           = {};
    bool     mul_valid       = false;
    Entry    mul_e           = {};
    bool     alu1_valid      = false;
    Entry    alu1_e          = {};
};

struct CombExpected {
    bool     wb_valid      = false;
    Entry    wb_e          = {};
    bool     alu1_wb_stall = false;
    bool     p1_buf_idle   = true;
    bool     div_pop       = false;
    bool     mul_pop       = false;
    bool     alu1_pop      = false;
    bool     div_byp       = false;
    bool     mul_byp       = false;
    bool     alu1_byp      = false;
};

struct GoldenPort1Buffers {
    std::optional<Entry> div_q;
    std::deque<Entry>    mul_q;
    std::deque<Entry>    alu1_q;

    void reset() {
        div_q.reset();
        mul_q.clear();
        alu1_q.clear();
    }

    CombExpected eval(const CycleInputs &in) const {
        CombExpected out;
        // Raw all-slot occupancy before current-cycle squash (idle-occupancy contract)
        out.p1_buf_idle = !div_q.has_value() && mul_q.empty() && alu1_q.empty();

        // Post-squash surviving views
        std::optional<Entry> div_surv;
        if (div_q.has_value() && !is_squashed(in.recover_valid, div_q->rob_idx, in.recover_rob_idx, in.rob_head)) {
            div_surv = div_q;
        }
        std::deque<Entry> mul_surv;
        for (const auto &e : mul_q) {
            if (!is_squashed(in.recover_valid, e.rob_idx, in.recover_rob_idx, in.rob_head)) {
                mul_surv.push_back(e);
            }
        }
        std::deque<Entry> alu1_surv;
        for (const auto &e : alu1_q) {
            if (!is_squashed(in.recover_valid, e.rob_idx, in.recover_rob_idx, in.rob_head)) {
                alu1_surv.push_back(e);
            }
        }

        const bool div_in_sq  = is_squashed(in.recover_valid, in.div_e.rob_idx,  in.recover_rob_idx, in.rob_head);
        const bool mul_in_sq  = is_squashed(in.recover_valid, in.mul_e.rob_idx,  in.recover_rob_idx, in.rob_head);
        const bool alu1_in_sq = is_squashed(in.recover_valid, in.alu1_e.rob_idx, in.recover_rob_idx, in.rob_head);

        const bool div_ready   = div_surv.has_value();
        const bool div_bypass  = !div_ready && in.div_valid && !div_in_sq;
        const bool mul_ready   = !mul_surv.empty();
        const bool mul_bypass  = !div_ready && !div_bypass && !mul_ready && in.mul_valid && !mul_in_sq;
        const bool alu1_ready  = !alu1_surv.empty();
        const bool alu1_bypass = !div_ready && !div_bypass && !mul_ready && !mul_bypass &&
                                 !alu1_ready && in.alu1_valid && !alu1_in_sq;

        out.alu1_wb_stall = (alu1_ready || (in.alu1_valid && !alu1_in_sq)) &&
                            (div_ready || div_bypass || mul_ready || mul_bypass);

        if (in.flush_valid) {
            out.wb_valid = false;
        } else if (div_ready) {
            out.wb_valid = true;
            out.wb_e     = *div_surv;
            out.div_pop  = true;
        } else if (div_bypass) {
            out.wb_valid = true;
            out.wb_e     = in.div_e;
            out.div_byp  = true;
        } else if (mul_ready) {
            out.wb_valid = true;
            out.wb_e     = mul_surv.front();
            out.mul_pop  = true;
        } else if (mul_bypass) {
            out.wb_valid = true;
            out.wb_e     = in.mul_e;
            out.mul_byp  = true;
        } else if (alu1_ready) {
            out.wb_valid = true;
            out.wb_e     = alu1_surv.front();
            out.alu1_pop = true;
        } else if (alu1_bypass) {
            out.wb_valid = true;
            out.wb_e     = in.alu1_e;
            out.alu1_byp = true;
        }
        return out;
    }

    void step(const CycleInputs &in, const CombExpected &ev) {
        if (in.flush_valid) {
            reset();
            return;
        }
        // 1. div_q: squash -> pop -> push
        if (div_q.has_value() && is_squashed(in.recover_valid, div_q->rob_idx, in.recover_rob_idx, in.rob_head)) {
            div_q.reset();
        }
        if (ev.div_pop) {
            div_q.reset();
        }
        if (in.div_valid && !ev.div_byp &&
            !is_squashed(in.recover_valid, in.div_e.rob_idx, in.recover_rob_idx, in.rob_head)) {
            div_q = in.div_e;
        }

        // 2. mul_q: squash -> compact -> pop -> push
        {
            std::deque<Entry> next_m;
            for (const auto &e : mul_q) {
                if (!is_squashed(in.recover_valid, e.rob_idx, in.recover_rob_idx, in.rob_head)) {
                    next_m.push_back(e);
                }
            }
            if (ev.mul_pop && !next_m.empty()) next_m.pop_front();
            if (in.mul_valid && !ev.mul_byp &&
                !is_squashed(in.recover_valid, in.mul_e.rob_idx, in.recover_rob_idx, in.rob_head)) {
                next_m.push_back(in.mul_e);
            }
            mul_q = std::move(next_m);
        }

        // 3. alu1_q: squash -> compact -> pop -> push
        {
            std::deque<Entry> next_a;
            for (const auto &e : alu1_q) {
                if (!is_squashed(in.recover_valid, e.rob_idx, in.recover_rob_idx, in.rob_head)) {
                    next_a.push_back(e);
                }
            }
            if (ev.alu1_pop && !next_a.empty()) next_a.pop_front();
            if (in.alu1_valid && !ev.alu1_byp &&
                !is_squashed(in.recover_valid, in.alu1_e.rob_idx, in.recover_rob_idx, in.rob_head)) {
                next_a.push_back(in.alu1_e);
            }
            alu1_q = std::move(next_a);
        }
    }
};

struct Harness {
    Vfursoy_s1_port1_buffers dut;
    GoldenPort1Buffers       gold;

    void apply(const CycleInputs &in) {
        dut.flush_valid_i     = in.flush_valid ? 1 : 0;
        dut.recover_valid_i   = in.recover_valid ? 1 : 0;
        dut.recover_rob_idx_i = in.recover_rob_idx & 0x7FU;
        dut.rob_head_i        = in.rob_head & 0x7FU;
        dut.mul_in_flight_i   = in.mul_in_flight & 0x7U;
        dut.alu1_in_flight_i  = in.alu1_in_flight & 0x3U;
        dut.divider_busy_i    = in.divider_busy ? 1 : 0;

        dut.div_valid_i       = in.div_valid ? 1 : 0;
        dut.div_data_i        = in.div_e.data;
        dut.div_pnew_i        = in.div_e.pnew;
        dut.div_rob_idx_i     = in.div_e.rob_idx & 0x7FU;
        dut.div_rob_epoch_i   = in.div_e.rob_epoch & 0xFU;

        dut.mul_valid_i       = in.mul_valid ? 1 : 0;
        dut.mul_data_i        = in.mul_e.data;
        dut.mul_pnew_i        = in.mul_e.pnew;
        dut.mul_rob_idx_i     = in.mul_e.rob_idx & 0x7FU;
        dut.mul_rob_epoch_i   = in.mul_e.rob_epoch & 0xFU;

        dut.alu1_valid_i      = in.alu1_valid ? 1 : 0;
        dut.alu1_data_i       = in.alu1_e.data;
        dut.alu1_pnew_i       = in.alu1_e.pnew;
        dut.alu1_rob_idx_i    = in.alu1_e.rob_idx & 0x7FU;
        dut.alu1_rob_epoch_i  = in.alu1_e.rob_epoch & 0xFU;

        dut.eval();
    }

    void reset() {
        CycleInputs z;
        dut.clk_i = 0;
        dut.rst_i = 1;
        apply(z);
        for (int i = 0; i < 3; ++i) {
            dut.clk_i = 1; dut.eval();
            dut.clk_i = 0; dut.eval();
        }
        dut.rst_i = 0;
        apply(z);
        gold.reset();
    }

    void tick(const CycleInputs &in) {
        apply(in);
        const CombExpected ev = gold.eval(in);
        dut.clk_i = 1;
        dut.eval();
        dut.clk_i = 0;
        dut.eval();
        gold.step(in, ev);
    }

    bool check_and_tick(const CycleInputs &in, const char *ctx, int cyc, std::string &err) {
        apply(in);
        const CombExpected exp = gold.eval(in);
        bool ok = true;
        if (static_cast<bool>(dut.wb_valid_o) != exp.wb_valid) {
            err = std::string(ctx) + " cyc=" + std::to_string(cyc) +
                  " wb_valid mismatch: dut=" + std::to_string(dut.wb_valid_o) +
                  " exp=" + std::to_string(exp.wb_valid);
            ok = false;
        } else if (exp.wb_valid) {
            if (dut.wb_data_o != exp.wb_e.data ||
                dut.wb_pnew_o != exp.wb_e.pnew ||
                dut.wb_rob_idx_o != exp.wb_e.rob_idx ||
                dut.wb_rob_epoch_o != exp.wb_e.rob_epoch) {
                char buf[256];
                std::snprintf(
                    buf, sizeof(buf),
                    "%s cyc=%d wb payload mismatch: dut=(data=0x%llx pnew=%u rob=%u ep=%u) "
                    "exp=(data=0x%llx pnew=%u rob=%u ep=%u)",
                    ctx, cyc,
                    static_cast<unsigned long long>(dut.wb_data_o),
                    static_cast<unsigned>(dut.wb_pnew_o),
                    static_cast<unsigned>(dut.wb_rob_idx_o),
                    static_cast<unsigned>(dut.wb_rob_epoch_o),
                    static_cast<unsigned long long>(exp.wb_e.data),
                    static_cast<unsigned>(exp.wb_e.pnew),
                    static_cast<unsigned>(exp.wb_e.rob_idx),
                    static_cast<unsigned>(exp.wb_e.rob_epoch));
                err = buf;
                ok = false;
            }
        }
        if (ok && static_cast<bool>(dut.p1_buf_idle_o) != exp.p1_buf_idle) {
            err = std::string(ctx) + " cyc=" + std::to_string(cyc) +
                  " p1_buf_idle_o mismatch: dut=" + std::to_string(dut.p1_buf_idle_o) +
                  " exp=" + std::to_string(exp.p1_buf_idle);
            ok = false;
        }
        if (ok && static_cast<bool>(dut.alu1_wb_stall_o) != exp.alu1_wb_stall) {
            err = std::string(ctx) + " cyc=" + std::to_string(cyc) +
                  " alu1_wb_stall_o mismatch: dut=" + std::to_string(dut.alu1_wb_stall_o) +
                  " exp=" + std::to_string(exp.alu1_wb_stall);
            ok = false;
        }

        dut.clk_i = 1;
        dut.eval();
        dut.clk_i = 0;
        dut.eval();
        gold.step(in, exp);
        return ok;
    }
};

static void set_target(CycleInputs &in, bool is_mul, const Entry &e) {
    if (is_mul) {
        in.mul_valid = true;
        in.mul_e     = e;
    } else {
        in.alu1_valid = true;
        in.alu1_e     = e;
    }
}

// Repro 4A (bubble-compact): recover_valid_i=1, pop=0, q[0] younger (squashed), q[1] older (survives)
// Verifies surviving q[1] is emitted rather than stranded permanently while later ops bypass.
static bool run_repro4a_unit(Harness &h, bool is_mul, std::string &detail) {
    const char *qname = is_mul ? "mul_q" : "alu1_q";
    h.reset();
    const uint8_t head = 10;
    const uint8_t rec_rob = 20;
    const Entry blocker{0xD0000001ULL, 10, 12, 1};
    const Entry young_q0{0xBAD00001ULL, 21, 25, 1};  // younger than rec_rob -> squashed
    const Entry old_q1{0x600D0001ULL, 22, 15, 1};    // older than rec_rob -> survives!
    const Entry later_op{0x77770001ULL, 23, 18, 1};  // arrives after recovery

    // Cyc 0: Push young_q0 into q[0] while div_valid blocks WB
    {
        CycleInputs in; in.rob_head = head;
        in.div_valid = true; in.div_e = blocker;
        set_target(in, is_mul, young_q0);
        h.tick(in);
    }
    // Cyc 1: Push old_q1 into q[1] while div_valid blocks WB
    {
        CycleInputs in; in.rob_head = head;
        in.div_valid = true; in.div_e = blocker;
        set_target(in, is_mul, old_q1);
        h.tick(in);
    }
    // Cyc 2: recover_valid=1 squashes young_q0 (q[0]) while old_q1 (q[1]) survives, pop=0 (div_valid=1)
    {
        CycleInputs in; in.rob_head = head;
        in.recover_valid = true; in.recover_rob_idx = rec_rob;
        in.div_valid = true; in.div_e = blocker;
        h.tick(in);
    }
    // Cyc 3: No div, fresh later_op arrives; surviving old_q1 MUST emit first (NOT bypassed by later_op!)
    {
        CycleInputs in; in.rob_head = head;
        set_target(in, is_mul, later_op);
        h.apply(in);
        if (!h.dut.wb_valid_o || h.dut.wb_data_o != old_q1.data || h.dut.wb_rob_idx_o != old_q1.rob_idx) {
            char buf[256];
            std::snprintf(
                buf, sizeof(buf),
                "%s bubble-compact freeze: expected surviving q[1] data=0x%llx rob=%u, got wb_valid=%u data=0x%llx rob=%u",
                qname,
                static_cast<unsigned long long>(old_q1.data), static_cast<unsigned>(old_q1.rob_idx),
                static_cast<unsigned>(h.dut.wb_valid_o),
                static_cast<unsigned long long>(h.dut.wb_data_o), static_cast<unsigned>(h.dut.wb_rob_idx_o));
            detail = buf;
            return false;
        }
        h.tick(in);
    }
    // Cyc 4: later_op MUST emit next
    {
        CycleInputs in; in.rob_head = head;
        h.apply(in);
        if (!h.dut.wb_valid_o || h.dut.wb_data_o != later_op.data || h.dut.wb_rob_idx_o != later_op.rob_idx) {
            detail = std::string(qname) + " bubble-compact follow-up op lost after recovery";
            return false;
        }
        h.tick(in);
    }
    return true;
}

// Repro 4B (pop-recover-race): recover_valid_i=1, pop=1, q[0] survives, q[1] squashed
// Verifies squashed q[1] is NOT resurrected into q[0] and emitted on WB next cycle.
static bool run_repro4b_unit(Harness &h, bool is_mul, std::string &detail) {
    const char *qname = is_mul ? "mul_q" : "alu1_q";
    h.reset();
    const uint8_t head = 10;
    const uint8_t rec_rob = 20;
    const Entry blocker{0xD0000002ULL, 10, 11, 1};
    const Entry old_q0{0x600D0002ULL, 21, 14, 1};    // survives and pops
    const Entry young_q1{0xBAD00002ULL, 22, 28, 1};  // squashed

    // Cyc 0: push old_q0 -> q[0]
    {
        CycleInputs in; in.rob_head = head;
        in.div_valid = true; in.div_e = blocker;
        set_target(in, is_mul, old_q0);
        h.tick(in);
    }
    // Cyc 1: push young_q1 -> q[1]
    {
        CycleInputs in; in.rob_head = head;
        in.div_valid = true; in.div_e = blocker;
        set_target(in, is_mul, young_q1);
        h.tick(in);
    }
    // Cyc 2: recover_valid=1 AND pop=1 (no div) -> old_q0 emits, young_q1 MUST be dropped
    {
        CycleInputs in; in.rob_head = head;
        in.recover_valid = true; in.recover_rob_idx = rec_rob;
        h.apply(in);
        if (!h.dut.wb_valid_o || h.dut.wb_data_o != old_q0.data) {
            detail = std::string(qname) + " pop-recover-race setup failed: surviving q[0] did not emit on pop cycle";
            return false;
        }
        h.tick(in);
    }
    // Cyc 3: Queue MUST be empty! If young_q1 was resurrected by non-blocking pop overwrite, wb_valid_o==1!
    {
        CycleInputs in; in.rob_head = head;
        h.apply(in);
        if (h.dut.wb_valid_o) {
            char buf[256];
            std::snprintf(
                buf, sizeof(buf),
                "%s pop-recover-race squashed q[1] resurrected on pop+recover! emitted data=0x%llx rob=%u",
                qname, static_cast<unsigned long long>(h.dut.wb_data_o),
                static_cast<unsigned>(h.dut.wb_rob_idx_o));
            detail = buf;
            return false;
        }
    }
    return true;
}

// Repro 4C (idle-occupancy): p1_buf_idle_o must stay 0 when surviving entry exists in q[1]/q[2]
static bool run_repro4c_unit(Harness &h, bool is_mul, std::string &detail) {
    const char *qname = is_mul ? "mul_q" : "alu1_q";
    h.reset();
    const uint8_t head = 10;
    const uint8_t rec_rob = 20;
    const Entry blocker{0xD0000003ULL, 10, 11, 1};
    const Entry young_q0{0xBAD00003ULL, 21, 25, 1};
    const Entry old_q1{0x600D0003ULL, 22, 15, 1};

    // Enqueue young_q0, old_q1, then squash young_q0 with pop=0
    {
        CycleInputs in; in.rob_head = head;
        in.div_valid = true; in.div_e = blocker;
        set_target(in, is_mul, young_q0);
        h.tick(in);
    }
    {
        CycleInputs in; in.rob_head = head;
        in.div_valid = true; in.div_e = blocker;
        set_target(in, is_mul, old_q1);
        h.tick(in);
    }
    {
        CycleInputs in; in.rob_head = head;
        in.recover_valid = true; in.recover_rob_idx = rec_rob;
        in.div_valid = true; in.div_e = blocker;
        h.tick(in);
    }
    // Next cycle: old_q1 is STILL buffered in the queue! p1_buf_idle_o MUST be 0!
    {
        CycleInputs in; in.rob_head = head;
        h.apply(in);
        if (h.dut.p1_buf_idle_o) {
            detail = std::string(qname) + " idle-occupancy false p1_buf_idle_o=1 while surviving entry buffered!";
            return false;
        }
    }
    return true;
}

// Repro 4D (squashed-head-wb): recover_valid_i=1 with squashed head entry -> wb_valid_o MUST NOT fire!
static bool run_repro4d_unit(Harness &h, int which, std::string &detail) {
    // which: 0=div_buf_q, 1=mul_q[0], 2=alu1_q[0]
    const char *qname = (which == 0) ? "div_buf_q" : (which == 1 ? "mul_q[0]" : "alu1_q[0]");
    h.reset();
    const uint8_t head = 10;
    const uint8_t rec_rob = 20;
    const Entry blocker{0xD0000004ULL, 10, 12, 1};
    const Entry young_head{0xBAD00004ULL, 30, 29, 1};  // younger than rec_rob -> squashed!

    if (which == 0) {
        // Fill div_buf_q by having a div already in div_buf? No, div_valid when div_buf empty bypasses!
        // To occupy div_buf_q, we must have div_buf_q populated: wait, if div_buf_q is empty, div_bypass fires!
        // Wait: if flush_valid=0 and div_buf_q is empty, div_valid takes div_bypass. Can div_buf_q EVER be occupied?
        // Only if div_buf_q was already valid? Wait: when div_buf_q is empty, div_ready=0 so div_bypass=1 unless...
        // Actually in RTL: `div_bypass = !div_ready && div_valid_i && !div_in_squashed`, and `div_buf_q` only loads when
        // `div_valid_i && !div_byp_fire` — which is ONLY possible when `div_ready == 1` (never from empty) UNLESS
        // `flush_valid_i == 1` (which clears `div_buf_q`). Let's check mul_q[0] and alu1_q[0] (which ARE directly reachable
        // whenever higher-priority unit owns WB) AND verify `div_bypass` never emits when `div_in_squashed == 1`!
        CycleInputs in; in.rob_head = head;
        in.recover_valid = true; in.recover_rob_idx = rec_rob;
        in.div_valid = true; in.div_e = young_head;
        h.apply(in);
        if (h.dut.wb_valid_o) {
            detail = "div_bypass squashed-head-wb emitted squashed div_valid_i on recovery cycle!";
            return false;
        }
        return true;
    }

    // Push young_head into mul_q[0] or alu1_q[0] while div_valid blocks WB
    {
        CycleInputs in; in.rob_head = head;
        in.div_valid = true; in.div_e = blocker;
        set_target(in, which == 1, young_head);
        h.tick(in);
    }
    // Recovery cycle: no div_valid, recover_valid=1 squashes young_head in q[0]! wb_valid_o MUST be 0!
    {
        CycleInputs in; in.rob_head = head;
        in.recover_valid = true; in.recover_rob_idx = rec_rob;
        h.apply(in);
        if (h.dut.wb_valid_o) {
            char buf[256];
            std::snprintf(
                buf, sizeof(buf),
                "%s squashed-head-wb wb_valid_o fired for squashed head entry during recover_valid_i! data=0x%llx rob=%u",
                qname, static_cast<unsigned long long>(h.dut.wb_data_o),
                static_cast<unsigned>(h.dut.wb_rob_idx_o));
            detail = buf;
            return false;
        }
    }
    return true;
}

// Repro 4E (push-compact): recover_valid_i=1, pop=0, q[0..1] squashed, q[2] survives + surviving push same cycle
// Verifies surviving q[2] is NOT overwritten and BOTH q[2] and new_surv emit in FIFO order!
static bool run_repro4e_unit(Harness &h, bool is_mul, std::string &detail) {
    const char *qname = is_mul ? "mul_q" : "alu1_q";
    h.reset();
    const uint8_t head = 10;
    const uint8_t rec_rob = 20;
    const Entry blocker{0xD0000005ULL, 10, 11, 1};
    const Entry y0{0xBAD00050ULL, 21, 25, 1};     // q[0]: squashed
    const Entry y1{0xBAD00051ULL, 22, 26, 1};     // q[1]: squashed
    const Entry s2{0x600D0052ULL, 23, 15, 1};     // q[2]: survives!
    const Entry s_new{0x600D0053ULL, 24, 18, 1};  // arriving on recovery cycle: survives!

    // Fill q[0]=y0, q[1]=y1, q[2]=s2 while div_valid blocks WB
    for (const Entry &e : {y0, y1, s2}) {
        CycleInputs in; in.rob_head = head;
        in.div_valid = true; in.div_e = blocker;
        set_target(in, is_mul, e);
        h.tick(in);
    }
    // Recovery cycle: pop=0 (div_valid=1), q[0..1] squashed, q[2]=s2 survives, s_new arrives!
    {
        CycleInputs in; in.rob_head = head;
        in.recover_valid = true; in.recover_rob_idx = rec_rob;
        in.div_valid = true; in.div_e = blocker;
        set_target(in, is_mul, s_new);
        h.tick(in);
    }
    // Drain 1: MUST emit s2 (q[2])!
    {
        CycleInputs in; in.rob_head = head;
        h.apply(in);
        if (!h.dut.wb_valid_o || h.dut.wb_data_o != s2.data || h.dut.wb_rob_idx_o != s2.rob_idx) {
            char buf[256];
            std::snprintf(
                buf, sizeof(buf),
                "%s push-compact surviving q[2] overwritten/lost! expected data=0x%llx rob=%u, got wb_valid=%u data=0x%llx rob=%u",
                qname,
                static_cast<unsigned long long>(s2.data), static_cast<unsigned>(s2.rob_idx),
                static_cast<unsigned>(h.dut.wb_valid_o),
                static_cast<unsigned long long>(h.dut.wb_data_o), static_cast<unsigned>(h.dut.wb_rob_idx_o));
            detail = buf;
            return false;
        }
        h.tick(in);
    }
    // Drain 2: MUST emit s_new!
    {
        CycleInputs in; in.rob_head = head;
        h.apply(in);
        if (!h.dut.wb_valid_o || h.dut.wb_data_o != s_new.data || h.dut.wb_rob_idx_o != s_new.rob_idx) {
            char buf[256];
            std::snprintf(
                buf, sizeof(buf),
                "%s push-compact newly pushed surviving op lost! expected data=0x%llx rob=%u, got wb_valid=%u data=0x%llx rob=%u",
                qname,
                static_cast<unsigned long long>(s_new.data), static_cast<unsigned>(s_new.rob_idx),
                static_cast<unsigned>(h.dut.wb_valid_o),
                static_cast<unsigned long long>(h.dut.wb_data_o), static_cast<unsigned>(h.dut.wb_rob_idx_o));
            detail = buf;
            return false;
        }
        h.tick(in);
    }
    // Drain 3: MUST be empty and idle!
    {
        CycleInputs in; in.rob_head = head;
        h.apply(in);
        if (h.dut.wb_valid_o || !h.dut.p1_buf_idle_o) {
            detail = std::string(qname) + " push-compact queue not cleanly empty after draining both survivors";
            return false;
        }
    }
    return true;
}

// 50,000-Cycle Golden-Reference Differential Fuzz
static bool run_fuzz_50k(Harness &h, std::string &detail) {
    h.reset();
    std::mt19937_64 rng(0xF035E450000ULL);
    uint64_t seq = 1;
    uint8_t rob_head = 0;

    uint64_t wb_matches = 0;
    uint64_t recover_cycles = 0;
    uint64_t full3_mul_hits = 0;
    uint64_t full3_alu1_hits = 0;

    for (int cyc = 0; cyc < 50000; ++cyc) {
        // Advance rob_head occasionally (including wraparound 127 -> 0) without overtaking buffered entries
        if ((rng() % 7) == 0) {
            uint8_t cand_head = static_cast<uint8_t>((rob_head + 1) & 0x7FU);
            // Only advance if no buffered entry sits exactly at rob_head (keeps circular age valid)
            bool clash = (h.gold.div_q.has_value() && h.gold.div_q->rob_idx == rob_head);
            for (const auto &e : h.gold.mul_q)  if (e.rob_idx == rob_head) clash = true;
            for (const auto &e : h.gold.alu1_q) if (e.rob_idx == rob_head) clash = true;
            if (!clash) rob_head = cand_head;
        }

        CycleInputs in;
        in.rob_head = rob_head;
        in.flush_valid = ((rng() % 250) == 0);
        in.recover_valid = !in.flush_valid && ((rng() % 5) == 0);  // frequent back-to-back recoveries!
        in.recover_rob_idx = static_cast<uint8_t>((rob_head + (rng() % 48)) & 0x7FU);
        if (in.recover_valid) ++recover_cycles;

        auto make_entry = [&]() -> Entry {
            Entry e;
            e.data      = (seq++ << 16) ^ (rng() & 0xFFFFULL);
            e.pnew      = static_cast<uint8_t>(1 + (rng() % 159));
            e.rob_idx   = static_cast<uint8_t>((rob_head + (rng() % 64)) & 0x7FU);
            e.rob_epoch = static_cast<uint8_t>(rng() & 0xFU);
            return e;
        };

        // Drive div/mul/alu1 arrivals respecting 1-entry div_buf and 3-entry mul/alu1 capacity
        // (matching pre-issue credit invariants so illegal overflow is never injected)
        if (!in.flush_valid) {
            if (!h.gold.div_q.has_value() && ((rng() % 3) == 0)) {
                in.div_valid = true;
                in.div_e     = make_entry();
            }
            // Compute post-squash occupancy to know if a surviving arrival fits legally in 3 entries
            size_t mul_surv_cnt = 0;
            for (const auto &e : h.gold.mul_q) {
                if (!is_squashed(in.recover_valid, e.rob_idx, in.recover_rob_idx, in.rob_head)) ++mul_surv_cnt;
            }
            if (mul_surv_cnt == 3) ++full3_mul_hits;
            if (mul_surv_cnt < 3 && ((rng() % 2) == 0)) {
                in.mul_valid = true;
                in.mul_e     = make_entry();
            }
            size_t alu1_surv_cnt = 0;
            for (const auto &e : h.gold.alu1_q) {
                if (!is_squashed(in.recover_valid, e.rob_idx, in.recover_rob_idx, in.rob_head)) ++alu1_surv_cnt;
            }
            if (alu1_surv_cnt == 3) ++full3_alu1_hits;
            if (alu1_surv_cnt < 3 && ((rng() % 2) == 0)) {
                in.alu1_valid = true;
                in.alu1_e     = make_entry();
            }
        }

        std::string err;
        if (!h.check_and_tick(in, "fuzz_50k", cyc, err)) {
            detail = err;
            return false;
        }
        if (h.dut.wb_valid_o) ++wb_matches;
    }

    char buf[256];
    std::snprintf(
        buf, sizeof(buf),
        "50000 cycles matched 1-to-1 (0 mismatches, wb_events=%llu, recoveries=%llu, mul_full3=%llu, alu1_full3=%llu)",
        static_cast<unsigned long long>(wb_matches),
        static_cast<unsigned long long>(recover_cycles),
        static_cast<unsigned long long>(full3_mul_hits),
        static_cast<unsigned long long>(full3_alu1_hits));
    detail = buf;
    return true;
}

} // namespace

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    Harness h;

    struct TestCase {
        std::string name;
        bool (*fn)(Harness &, std::string &);
    };

    auto r4a_mul  = [](Harness &hh, std::string &d) { return run_repro4a_unit(hh, true,  d); };
    auto r4a_alu1 = [](Harness &hh, std::string &d) { return run_repro4a_unit(hh, false, d); };
    auto r4b_mul  = [](Harness &hh, std::string &d) { return run_repro4b_unit(hh, true,  d); };
    auto r4b_alu1 = [](Harness &hh, std::string &d) { return run_repro4b_unit(hh, false, d); };
    auto r4c_mul  = [](Harness &hh, std::string &d) { return run_repro4c_unit(hh, true,  d); };
    auto r4c_alu1 = [](Harness &hh, std::string &d) { return run_repro4c_unit(hh, false, d); };
    auto r4d_div  = [](Harness &hh, std::string &d) { return run_repro4d_unit(hh, 0,     d); };
    auto r4d_mul  = [](Harness &hh, std::string &d) { return run_repro4d_unit(hh, 1,     d); };
    auto r4d_alu1 = [](Harness &hh, std::string &d) { return run_repro4d_unit(hh, 2,     d); };
    auto r4e_mul  = [](Harness &hh, std::string &d) { return run_repro4e_unit(hh, true,  d); };
    auto r4e_alu1 = [](Harness &hh, std::string &d) { return run_repro4e_unit(hh, false, d); };

    const std::vector<TestCase> tests = {
        {"repro4a_mul_bubble_freeze",       r4a_mul},
        {"repro4a_alu1_bubble_freeze",      r4a_alu1},
        {"repro4b_mul_pop_resurrect",       r4b_mul},
        {"repro4b_alu1_pop_resurrect",      r4b_alu1},
        {"repro4c_mul_idle_false_high",     r4c_mul},
        {"repro4c_alu1_idle_false_high",    r4c_alu1},
        {"repro4d_div_squashed_wb",         r4d_div},
        {"repro4d_mul_squashed_head_wb",    r4d_mul},
        {"repro4d_alu1_squashed_head_wb",   r4d_alu1},
        {"repro4e_mul_q2_overwrite",        r4e_mul},
        {"repro4e_alu1_q2_overwrite",       r4e_alu1},
        {"fuzz_50k_golden_diff",            run_fuzz_50k},
    };

    std::string filter;
    for (int i = 1; i < argc; ++i) {
        if (std::string(argv[i]) == "--case" && (i + 1) < argc) {
            filter = argv[++i];
        }
    }

    int passed = 0;
    int failed = 0;
    int ran = 0;
    for (const auto &tc : tests) {
        if (!filter.empty() && tc.name != filter) continue;
        ++ran;
        std::string detail;
        bool ok = tc.fn(h, detail);
        if (ok) {
            ++passed;
            std::cout << "[E4_CASE] name=" << tc.name << " status=PASS"
                      << (detail.empty() ? "" : (" detail=" + detail)) << "\n";
        } else {
            ++failed;
            std::cout << "[E4_CASE] name=" << tc.name << " status=FAIL detail=" << detail << "\n";
        }
    }
    if (ran == 0) {
        std::cerr << "ERROR: unknown --case " << filter << "\n";
        return 2;
    }
    std::cout << "[S35_E4_SUMMARY] passed=" << passed << " failed=" << failed
              << " total=" << ran << "\n";
    return (failed == 0) ? 0 : 1;
}
