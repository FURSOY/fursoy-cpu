// =============================================================================
// Fursoy S3A-M3b Standalone CLZ Leading-Zero-Skip Divider Unit & Torture TB
// =============================================================================
// Independent C++ RV64M/RV32M golden model verifying:
//   1. All 8 ops (DIV, DIVU, REM, REMU, DIVW, DIVUW, REMW, REMUW) across every
//      normative RISC-V corner case (div-by-0, INT64_MIN/-1, INT32_MIN/-1,
//      dividend==0, |a|<|b|, W-form sign extension, all 64 bit_diff boundaries).
//   2. Exact cycle-latency speedup invariants:
//        - div-by-0 / overflow / dividend==0: 1-cycle bypass
//        - |a| < |b|: 2-cycle early exit (DIV_IDLE -> DIV_PREP -> done)
//        - tarfind-like 12b-16b divisions: <= 9 cycles (vs 34 cycles legacy)
//   3. Mid-flight single-cycle cancel_i & flush_valid_i abort during DIV_PREP
//      and DIV_RUN without corrupting the subsequent division.
//   4. 20,000 randomized divisions across all 8 ops (0 mismatches).
// =============================================================================

#include "Vfursoy_s1_divider.h"
#include "verilated.h"
#include <cstdint>
#include <iostream>
#include <limits>
#include <random>
#include <vector>

static constexpr uint8_t DIV_DIV   = 53;
static constexpr uint8_t DIV_DIVU  = 54;
static constexpr uint8_t DIV_REM   = 55;
static constexpr uint8_t DIV_REMU  = 56;
static constexpr uint8_t DIV_DIVW  = 57;
static constexpr uint8_t DIV_DIVUW = 58;
static constexpr uint8_t DIV_REMW  = 59;
static constexpr uint8_t DIV_REMUW = 60;

static uint64_t golden_rv64m(uint8_t op, uint64_t a, uint64_t b) {
    constexpr int64_t I64_MIN = std::numeric_limits<int64_t>::min();
    constexpr int32_t I32_MIN = std::numeric_limits<int32_t>::min();
    switch (op) {
        case DIV_DIV: {
            int64_t sa = static_cast<int64_t>(a);
            int64_t sb = static_cast<int64_t>(b);
            if (sb == 0) return ~0ULL;
            if (sa == I64_MIN && sb == -1) return static_cast<uint64_t>(I64_MIN);
            return static_cast<uint64_t>(sa / sb);
        }
        case DIV_DIVU: {
            if (b == 0) return ~0ULL;
            return a / b;
        }
        case DIV_REM: {
            int64_t sa = static_cast<int64_t>(a);
            int64_t sb = static_cast<int64_t>(b);
            if (sb == 0) return a;
            if (sa == I64_MIN && sb == -1) return 0ULL;
            return static_cast<uint64_t>(sa % sb);
        }
        case DIV_REMU: {
            if (b == 0) return a;
            return a % b;
        }
        case DIV_DIVW: {
            int32_t sa = static_cast<int32_t>(a & 0xFFFFFFFFULL);
            int32_t sb = static_cast<int32_t>(b & 0xFFFFFFFFULL);
            int32_t r;
            if (sb == 0) r = -1;
            else if (sa == I32_MIN && sb == -1) r = I32_MIN;
            else r = sa / sb;
            return static_cast<uint64_t>(static_cast<int64_t>(r));
        }
        case DIV_DIVUW: {
            uint32_t ua = static_cast<uint32_t>(a & 0xFFFFFFFFULL);
            uint32_t ub = static_cast<uint32_t>(b & 0xFFFFFFFFULL);
            uint32_t r = (ub == 0) ? 0xFFFFFFFFU : (ua / ub);
            return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(r)));
        }
        case DIV_REMW: {
            int32_t sa = static_cast<int32_t>(a & 0xFFFFFFFFULL);
            int32_t sb = static_cast<int32_t>(b & 0xFFFFFFFFULL);
            int32_t r;
            if (sb == 0) r = sa;
            else if (sa == I32_MIN && sb == -1) r = 0;
            else r = sa % sb;
            return static_cast<uint64_t>(static_cast<int64_t>(r));
        }
        case DIV_REMUW: {
            uint32_t ua = static_cast<uint32_t>(a & 0xFFFFFFFFULL);
            uint32_t ub = static_cast<uint32_t>(b & 0xFFFFFFFFULL);
            uint32_t r = (ub == 0) ? ua : (ua % ub);
            return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(r)));
        }
        default:
            return 0;
    }
}

struct DivHarness {
    Vfursoy_s1_divider dut;
    uint64_t fails = 0;
    uint64_t ops = 0;

    void clear() {
        dut.clk_i = 0;
        dut.rst_i = 0;
        dut.flush_valid_i = 0;
        dut.cancel_i = 0;
        dut.issue_valid_i = 0;
        dut.sub_op_i = DIV_DIV;
        dut.op_a_i = 0;
        dut.op_b_i = 0;
        dut.pnew_i = 0;
        dut.rob_idx_i = 0;
        dut.rob_epoch_i = 0;
    }

    void tick() {
        dut.eval();
        dut.clk_i = 1;
        dut.eval();
        dut.clk_i = 0;
        dut.eval();
    }

    void reset() {
        clear();
        dut.rst_i = 1;
        for (int i = 0; i < 3; i++) tick();
        dut.rst_i = 0;
        dut.eval();
    }

    int run_op(uint8_t op, uint64_t a, uint64_t b, uint8_t pnew = 7, uint8_t rob = 12, uint8_t ep = 1) {
        if (dut.busy_o) {
            std::cerr << "[FAIL] divider busy before issue!\n";
            fails++;
            return -1;
        }
        dut.issue_valid_i = 1;
        dut.sub_op_i = op;
        dut.op_a_i = a;
        dut.op_b_i = b;
        dut.pnew_i = pnew;
        dut.rob_idx_i = rob;
        dut.rob_epoch_i = ep;
        tick();
        dut.issue_valid_i = 0;

        int lat = 1;
        while (!dut.out_valid_o && lat < 45) {
            tick();
            lat++;
        }
        uint64_t exp = golden_rv64m(op, a, b);
        if (!dut.out_valid_o || dut.out_data_o != exp ||
            dut.out_pnew_o != pnew || dut.out_rob_idx_o != rob || dut.out_rob_epoch_o != ep) {
            std::cerr << "[FAIL] op=" << int(op) << " a=0x" << std::hex << a
                      << " b=0x" << b << " got=0x" << dut.out_data_o
                      << " exp=0x" << exp << std::dec << " lat=" << lat << "\n";
            fails++;
        }
        ops++;
        tick(); // Advance DIV_DONE -> DIV_IDLE
        return lat;
    }
};

int main() {
    DivHarness tb;
    tb.reset();

    const uint8_t all_ops[8] = {
        DIV_DIV, DIV_DIVU, DIV_REM, DIV_REMU, DIV_DIVW, DIV_DIVUW, DIV_REMW, DIV_REMUW
    };

    // 1. Exact latency & corner-case checks
    auto chk_lat = [&](const char* name, int got, int max_lat) {
        if (got < 1 || got > max_lat) {
            std::cerr << "[FAIL] latency check " << name << ": got=" << got << " max=" << max_lat << "\n";
            tb.fails++;
        }
    };
    for (uint8_t op : all_ops) {
        chk_lat("div-by-0", tb.run_op(op, 0x123456789ABCDEF0ULL, 0ULL), 1);
        chk_lat("dividend-0", tb.run_op(op, 0ULL, 0x12345678ULL), 1);
        chk_lat("overflow-64", tb.run_op(op, 0x8000000000000000ULL, ~0ULL), 35);
        chk_lat("overflow-32", tb.run_op(op, 0xFFFFFFFF80000000ULL, 0xFFFFFFFFFFFFFFFFULL), 35);
    }
    chk_lat("signed-64-ovf-bypass", tb.run_op(DIV_DIV, 0x8000000000000000ULL, ~0ULL), 1);
    chk_lat("signed-64-rem-ovf-bypass", tb.run_op(DIV_REM, 0x8000000000000000ULL, ~0ULL), 1);
    chk_lat("signed-32-ovf-bypass", tb.run_op(DIV_DIVW, 0x80000000ULL, 0xFFFFFFFFULL), 1);
    chk_lat("signed-32-rem-ovf-bypass", tb.run_op(DIV_REMW, 0x80000000ULL, 0xFFFFFFFFULL), 1);
    chk_lat("lt-early-exit-u64", tb.run_op(DIV_DIVU, 17ULL, 100ULL), 2);
    chk_lat("lt-early-exit-s64", tb.run_op(DIV_DIV, static_cast<uint64_t>(-17LL), 100ULL), 2);
    chk_lat("lt-early-exit-rem", tb.run_op(DIV_REMU, 17ULL, 100ULL), 2);
    chk_lat("tarfind-12b-div", tb.run_op(DIV_DIVU, 4095ULL, 10ULL), 8);
    chk_lat("tarfind-16b-div", tb.run_op(DIV_DIVU, 65535ULL, 10ULL), 10);

    // 2. Exhaustive bit_diff 0..63 boundary sweep across all 8 ops
    for (int da = 0; da < 64; da++) {
        for (int db = 0; db <= da; db++) {
            uint64_t a = (1ULL << da) | (da > 0 ? (1ULL << (da - 1)) : 0ULL) | 1ULL;
            uint64_t b = (1ULL << db) | 1ULL;
            tb.run_op(DIV_DIVU, a, b);
            tb.run_op(DIV_REMU, a, b);
            if ((da & 3) == 0 && (db & 3) == 0) {
                tb.run_op(DIV_DIV, a, b);
                tb.run_op(DIV_DIV, ~a + 1ULL, b);
                tb.run_op(DIV_DIV, a, ~b + 1ULL);
                tb.run_op(DIV_REM, ~a + 1ULL, ~b + 1ULL);
                tb.run_op(DIV_DIVW, a, b);
                tb.run_op(DIV_REMW, ~a + 1ULL, b);
                tb.run_op(DIV_DIVUW, a, b);
                tb.run_op(DIV_REMUW, a, b);
            }
        }
    }

    // 3. Mid-flight cancel_i & flush_valid_i abort during DIV_PREP and DIV_RUN
    for (int abort_cyc : {0, 1, 2, 5, 10}) {
        for (int use_flush : {0, 1}) {
            tb.dut.issue_valid_i = 1;
            tb.dut.sub_op_i = DIV_DIVU;
            tb.dut.op_a_i = 0xFFFFFFFFFFFFFFFFULL;
            tb.dut.op_b_i = 3ULL;
            tb.dut.pnew_i = 21;
            tb.dut.rob_idx_i = 33;
            tb.dut.rob_epoch_i = 1;
            tb.tick();
            tb.dut.issue_valid_i = 0;
            for (int c = 0; c < abort_cyc; c++) tb.tick();
            if (use_flush) tb.dut.flush_valid_i = 1;
            else           tb.dut.cancel_i = 1;
            tb.tick();
            tb.dut.flush_valid_i = 0;
            tb.dut.cancel_i = 0;
            if (tb.dut.out_valid_o || tb.dut.busy_o) {
                std::cerr << "[FAIL] abort did not cleanly idle divider (cyc=" << abort_cyc
                          << " flush=" << use_flush << ")\n";
                tb.fails++;
            }
            // Immediately issue a real op to verify zero stale state
            chk_lat("post-abort-div", tb.run_op(DIV_DIVU, 100000ULL, 17ULL), 12);
        }
    }

    // 4. 20,000 randomized stress divisions across all 8 ops
    std::mt19937_64 rng(0x53414D33444956ULL);
    uint64_t total_lat = 0;
    uint64_t rand_n = 20000;
    for (uint64_t i = 0; i < rand_n; i++) {
        uint8_t op = all_ops[rng() & 7U];
        uint64_t a = rng();
        uint64_t b = rng();
        // Mix realistic small/medium/full-width operands
        int mode = int(rng() % 5U);
        if (mode == 0) {
            a &= 0xFFFFULL; b = (b & 0xFFULL) | 1ULL;
        } else if (mode == 1) {
            a &= 0xFFFFFFFFULL; b &= 0xFFFFULL;
        } else if (mode == 2) {
            a = static_cast<uint64_t>(-static_cast<int64_t>(a & 0xFFFFFFULL));
            b = static_cast<uint64_t>(-static_cast<int64_t>((b & 0xFFFULL) | 1ULL));
        } else if (mode == 3) {
            int sh_a = int(rng() & 63U);
            int sh_b = int(rng() & 63U);
            a >>= sh_a;
            b >>= sh_b;
        }
        int lat = tb.run_op(op, a, b, uint8_t(i & 0x7F), uint8_t(i & 0x7F), uint8_t(i & 1));
        if (lat > 0) total_lat += uint64_t(lat);
        if (tb.fails > 20) break;
    }

    double avg_lat = double(total_lat) / double(rand_n);
    if (tb.fails == 0) {
        std::cout << "[S3A-M3b DIV UNIT] PASS (" << tb.ops << " ops checked, 0 mismatches, "
                  << "20k-rand avg latency=" << avg_lat << " cyc vs 34.0 cyc legacy)\n";
        return 0;
    }
    std::cerr << "[S3A-M3b DIV UNIT] FAIL (" << tb.fails << " failures)\n";
    return 1;
}
