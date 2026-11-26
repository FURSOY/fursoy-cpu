// =============================================================================
// Fursoy Slice-3A (S3A-M1a): Standalone fursoy_s1_vec_mul Unit Verification TB
// =============================================================================
// Independent golden model verification of the 3-stage pipelined Radix-4 Booth
// + Wallace CSA + 64-bit Kogge-Stone vector lane multiplier across SEW=8/16/32/64,
// corner cases, back-to-back streaming, mid-pipeline flush/squash, and 3-seed
// randomized torture (60,000 ops).
// =============================================================================

#include <cassert>
#include <cstdint>
#include <deque>
#include <iostream>
#include <memory>
#include <random>
#include <vector>

#include "Vfursoy_s1_vec_mul.h"
#include "verilated.h"

static uint64_t sew_mask(uint8_t sew) {
    switch (sew & 3) {
        case 0: return 0x00000000000000FFULL;
        case 1: return 0x000000000000FFFFULL;
        case 2: return 0x00000000FFFFFFFFULL;
        default: return 0xFFFFFFFFFFFFFFFFULL;
    }
}

static uint64_t golden_vmul(uint8_t sew, uint64_t a, uint64_t b) {
    uint64_t m = sew_mask(sew);
    return ((a & m) * (b & m)) & m;
}

class VecMulTB {
public:
    std::unique_ptr<Vfursoy_s1_vec_mul> dut;

    VecMulTB() : dut(std::make_unique<Vfursoy_s1_vec_mul>()) {
        dut->clk_i   = 0;
        dut->rst_i   = 0;
        dut->flush_i = 0;
        dut->start_i = 0;
        dut->sew_i   = 0;
        dut->op_a_i  = 0;
        dut->op_b_i  = 0;
        dut->eval();
    }

    void step() {
        dut->clk_i = 1; dut->eval();
        dut->clk_i = 0; dut->eval();
    }

    void reset() {
        dut->rst_i   = 1;
        dut->flush_i = 0;
        dut->start_i = 0;
        for (int i = 0; i < 3; i++) step();
        dut->rst_i = 0;
        dut->eval();
    }

    uint64_t run_single(uint8_t sew, uint64_t a, uint64_t b) {
        dut->start_i = 1;
        dut->sew_i   = sew;
        dut->op_a_i  = a;
        dut->op_b_i  = b;
        step();
        dut->start_i = 0;
        assert(dut->busy_o == 1 && dut->done_o == 0);
        step();
        assert(dut->busy_o == 1 && dut->done_o == 0);
        step();
        assert(dut->busy_o == 0 && dut->done_o == 1);
        uint64_t res = dut->result_o;
        step();
        assert(dut->done_o == 0);
        return res;
    }
};

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    VecMulTB tb;
    tb.reset();

    // 1. Directed corner cases across all SEWs (including upper-bit garbage above SEW)
    const std::vector<uint64_t> corners = {
        0x0000000000000000ULL,
        0x0000000000000001ULL,
        0x000000000000007FULL,
        0x0000000000000080ULL,
        0x00000000000000FFULL,
        0x0000000000007FFFULL,
        0x0000000000008000ULL,
        0x000000000000FFFFULL,
        0x000000007FFFFFFFULL,
        0x0000000080000000ULL,
        0x00000000FFFFFFFFULL,
        0x7FFFFFFFFFFFFFFFULL,
        0x8000000000000000ULL,
        0xFFFFFFFFFFFFFFFFULL,
        0x5555555555555555ULL,
        0xAAAAAAAAAAAAAAAAULL,
        0xDEADBEEFCAFEBABEULL,
        0x0123456789ABCDEFULL,
    };

    uint64_t directed_ops = 0;
    for (uint8_t sew = 0; sew < 4; sew++) {
        for (uint64_t a : corners) {
            for (uint64_t b : corners) {
                uint64_t got = tb.run_single(sew, a, b);
                uint64_t exp = golden_vmul(sew, a, b);
                if (got != exp) {
                    std::cerr << "FAIL corner sew=" << int(sew) << " a=0x" << std::hex << a
                              << " b=0x" << b << " got=0x" << got << " exp=0x" << exp << "\n";
                    return 1;
                }
                directed_ops++;
            }
        }
    }
    std::cout << "  [PASS] Directed corner matrix (" << directed_ops << " ops across SEW=8/16/32/64)\n";

    // 2. Mid-pipeline flush / branch-mispredict squash test at every stage (1, 2, 3)
    for (int flush_cyc = 1; flush_cyc <= 3; flush_cyc++) {
        tb.reset();
        tb.dut->start_i = 1;
        tb.dut->sew_i   = 3;
        tb.dut->op_a_i  = 0x123456789ABCDEF1ULL;
        tb.dut->op_b_i  = 0xFEDCBA987654321FULL;
        tb.step();
        tb.dut->start_i = 0;
        for (int c = 1; c < flush_cyc; c++) {
            tb.step();
        }
        tb.dut->flush_i = 1;
        tb.step();
        tb.dut->flush_i = 0;
        assert(tb.dut->busy_o == 0);
        assert(tb.dut->done_o == 0);
        // Drain 3 cycles and confirm no ghost completion
        for (int c = 0; c < 3; c++) {
            tb.step();
            assert(tb.dut->done_o == 0);
        }
        // Confirm clean operation immediately after flush
        uint64_t got = tb.run_single(3, 0x1122334455667788ULL, 0x99AABBCCDDEEFF01ULL);
        assert(got == golden_vmul(3, 0x1122334455667788ULL, 0x99AABBCCDDEEFF01ULL));
    }
    std::cout << "  [PASS] Mid-pipeline flush abort verified at stages 1, 2, and 3\n";

    // 3. Back-to-back streaming + random flush torture across 3 canonical seeds
    const std::vector<uint64_t> seeds = {42, 20260920, 20261009};
    uint64_t total_rand = 0;
    for (uint64_t seed : seeds) {
        tb.reset();
        std::mt19937_64 rng(seed);
        struct PipeEntry { bool valid; uint64_t exp; };
        PipeEntry pipe[3] = {{false, 0}, {false, 0}, {false, 0}};
        uint64_t checked = 0;

        for (int cyc = 0; cyc < 25000; cyc++) {
            // Check output matching stage 2 before clock edge
            assert(tb.dut->done_o == (pipe[2].valid ? 1 : 0));
            if (pipe[2].valid) {
                if (tb.dut->result_o != pipe[2].exp) {
                    std::cerr << "FAIL rand seed=" << seed << " cyc=" << cyc
                              << " got=0x" << std::hex << tb.dut->result_o
                              << " exp=0x" << pipe[2].exp << "\n";
                    return 1;
                }
                checked++;
            }

            bool do_flush = (rng() % 500 == 0);
            bool do_start = !do_flush && (rng() % 10 < 8);
            uint8_t sew = rng() & 3;
            uint64_t a = rng();
            uint64_t b = rng();

            tb.dut->flush_i = do_flush ? 1 : 0;
            tb.dut->start_i = do_start ? 1 : 0;
            tb.dut->sew_i   = sew;
            tb.dut->op_a_i  = a;
            tb.dut->op_b_i  = b;
            tb.step();

            if (do_flush) {
                pipe[0] = pipe[1] = pipe[2] = {false, 0};
            } else {
                pipe[2] = pipe[1];
                pipe[1] = pipe[0];
                pipe[0] = {do_start, do_start ? golden_vmul(sew, a, b) : 0};
            }
        }
        total_rand += checked;
        std::cout << "  [PASS] Seed " << seed << ": " << checked << " streamed ops verified (0 mismatches)\n";
    }

    std::cout << "ALL fursoy_s1_vec_mul UNIT TESTS PASS (" << (directed_ops + total_rand) << " total ops)\n";
    return 0;
}
