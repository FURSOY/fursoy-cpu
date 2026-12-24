// Fursoy S4-M1b Standalone PRF Randomized & Directed Verification Testbench
// Independently models a 160 x 64b 4W / 10R (7 scalar + 2 vec + 1 probe) PRF
// and checks every output on both default (ASIC) and -DFPGA_SYNTH (LVT+LUTRAM)
// builds across 50,000+ randomized cycles, WAW/RAW collisions, exception/ack
// gating, p0 hardwiring, and mid-run warm resets.

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <verilated.h>
#include "Vfursoy_s1_prf.h"

static constexpr int PRF_SIZE = 160;

struct XorShift64 {
    uint64_t s;
    explicit XorShift64(uint64_t seed) : s(seed ? seed : 0x544D3142505246ULL) {}
    uint64_t next() {
        uint64_t x = s;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        return s = x;
    }
    uint32_t u32(uint32_t mod) { return static_cast<uint32_t>(next() % mod); }
};

struct PrfRef {
    std::array<uint64_t, PRF_SIZE> mem{};

    void reset() { mem.fill(0ULL); }

    static bool we_common(bool v, bool ack, bool exc, uint8_t addr) {
        return v && ack && !exc && addr != 0 && addr < PRF_SIZE;
    }

    uint64_t read_comb(
        uint8_t raddr,
        bool we0, uint8_t wa0, uint64_t wd0,
        bool we1, uint8_t wa1, uint64_t wd1,
        bool we2, uint8_t wa2, uint64_t wd2,
        bool we3, uint8_t wa3, uint64_t wd3
    ) const {
        if (raddr == 0) return 0ULL;
        if (we3 && wa3 == raddr) return wd3;
        if (we2 && wa2 == raddr) return wd2;
        if (we1 && wa1 == raddr) return wd1;
        if (we0 && wa0 == raddr) return wd0;
        return (raddr < PRF_SIZE) ? mem[raddr] : 0ULL;
    }

    void step(
        bool rst,
        bool we0, uint8_t wa0, uint64_t wd0,
        bool we1, uint8_t wa1, uint64_t wd1,
        bool we2, uint8_t wa2, uint64_t wd2,
        bool we3, uint8_t wa3, uint64_t wd3
    ) {
        if (rst) {
            reset();
            return;
        }
        if (we0) mem[wa0] = wd0;
        if (we1) mem[wa1] = wd1;
        if (we2) mem[wa2] = wd2;
        if (we3) mem[wa3] = wd3;
        mem[0] = 0ULL;
    }
};

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);

    uint64_t num_cycles = 55000;
    uint64_t seed = 0x544D314200000001ULL;
    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--cycles") == 0 && i + 1 < argc) {
            num_cycles = std::strtoull(argv[++i], nullptr, 10);
        } else if (std::strcmp(argv[i], "--seed") == 0 && i + 1 < argc) {
            seed = std::strtoull(argv[++i], nullptr, 16);
        }
    }

    auto* dut = new Vfursoy_s1_prf;
    PrfRef ref;
    XorShift64 rng(seed);

    uint64_t total_checks = 0;
    uint64_t mismatches = 0;
    uint64_t warm_resets = 0;
    uint64_t waw_collisions = 0;
    uint64_t raw_bypasses = 0;
    uint64_t exc_suppressed = 0;
    uint64_t ack_suppressed = 0;

    auto tick = [&](bool rst) {
        dut->clk_i = 0;
        dut->rst_i = rst ? 1 : 0;
        dut->eval();

        if (!rst) {
            const bool we0 = PrfRef::we_common(dut->w0_valid_i, dut->w0_comp_ack_i, false, dut->w0_paddr_i);
            const bool we1 = PrfRef::we_common(dut->w1_valid_i, dut->w1_comp_ack_i, false, dut->w1_paddr_i);
            const bool we2 = PrfRef::we_common(dut->w2_valid_i, dut->w2_comp_ack_i, dut->w2_comp_exception_i, dut->w2_paddr_i);
            const bool we3 = PrfRef::we_common(dut->w3_valid_i, dut->w3_comp_ack_i, dut->w3_comp_exception_i, dut->w3_paddr_i);

            if ((we0 && we1 && dut->w0_paddr_i == dut->w1_paddr_i) ||
                (we0 && we2 && dut->w0_paddr_i == dut->w2_paddr_i) ||
                (we0 && we3 && dut->w0_paddr_i == dut->w3_paddr_i) ||
                (we1 && we2 && dut->w1_paddr_i == dut->w2_paddr_i) ||
                (we1 && we3 && dut->w1_paddr_i == dut->w3_paddr_i) ||
                (we2 && we3 && dut->w2_paddr_i == dut->w3_paddr_i)) {
                waw_collisions++;
            }
            if ((dut->w2_valid_i && dut->w2_comp_ack_i && dut->w2_comp_exception_i) ||
                (dut->w3_valid_i && dut->w3_comp_ack_i && dut->w3_comp_exception_i)) {
                exc_suppressed++;
            }
            if ((dut->w0_valid_i && !dut->w0_comp_ack_i) ||
                (dut->w1_valid_i && !dut->w1_comp_ack_i) ||
                (dut->w2_valid_i && !dut->w2_comp_ack_i) ||
                (dut->w3_valid_i && !dut->w3_comp_ack_i)) {
                ack_suppressed++;
            }

            const std::array<uint8_t, 10> raddrs = {
                dut->r0_paddr_i, dut->r1_paddr_i, dut->r2_paddr_i, dut->r3_paddr_i,
                dut->r4_paddr_i, dut->r5_paddr_i, dut->r6_paddr_i, dut->r7_paddr_i,
                dut->r8_paddr_i, dut->probe_paddr_i
            };
            const std::array<uint64_t, 10> rdatas = {
                dut->r0_data_o, dut->r1_data_o, dut->r2_data_o, dut->r3_data_o,
                dut->r4_data_o, dut->r5_data_o, dut->r6_data_o, dut->r7_data_o,
                dut->r8_data_o, dut->probe_pdata_o
            };

            for (int p = 0; p < 10; ++p) {
                uint8_t ra = raddrs[p];
                if (ra >= PRF_SIZE) continue; // Architectural PRF addresses are 0..159
                uint64_t exp = ref.read_comb(
                    ra,
                    we0, dut->w0_paddr_i, dut->w0_data_i,
                    we1, dut->w1_paddr_i, dut->w1_data_i,
                    we2, dut->w2_paddr_i, dut->w2_data_i,
                    we3, dut->w3_paddr_i, dut->w3_data_i
                );
                if (ra != 0 && ((we0 && dut->w0_paddr_i == ra) || (we1 && dut->w1_paddr_i == ra) ||
                                (we2 && dut->w2_paddr_i == ra) || (we3 && dut->w3_paddr_i == ra))) {
                    raw_bypasses++;
                }
                total_checks++;
                if (rdatas[p] != exp) {
                    if (mismatches < 16) {
                        std::fprintf(stderr,
                            "[PRF MISMATCH] port=%d raddr=%u got=0x%016llx exp=0x%016llx\n",
                            p, static_cast<unsigned>(ra),
                            static_cast<unsigned long long>(rdatas[p]),
                            static_cast<unsigned long long>(exp));
                    }
                    mismatches++;
                }
            }
        }

        // Rising edge
        dut->clk_i = 1;
        dut->eval();

        const bool we0 = PrfRef::we_common(dut->w0_valid_i, dut->w0_comp_ack_i, false, dut->w0_paddr_i);
        const bool we1 = PrfRef::we_common(dut->w1_valid_i, dut->w1_comp_ack_i, false, dut->w1_paddr_i);
        const bool we2 = PrfRef::we_common(dut->w2_valid_i, dut->w2_comp_ack_i, dut->w2_comp_exception_i, dut->w2_paddr_i);
        const bool we3 = PrfRef::we_common(dut->w3_valid_i, dut->w3_comp_ack_i, dut->w3_comp_exception_i, dut->w3_paddr_i);
        ref.step(
            rst,
            we0, dut->w0_paddr_i, dut->w0_data_i,
            we1, dut->w1_paddr_i, dut->w1_data_i,
            we2, dut->w2_paddr_i, dut->w2_data_i,
            we3, dut->w3_paddr_i, dut->w3_data_i
        );
    };

    auto zero_inputs = [&]() {
        dut->w0_valid_i = 0; dut->w0_comp_ack_i = 0; dut->w0_paddr_i = 0; dut->w0_data_i = 0;
        dut->w1_valid_i = 0; dut->w1_comp_ack_i = 0; dut->w1_paddr_i = 0; dut->w1_data_i = 0;
        dut->w2_valid_i = 0; dut->w2_comp_ack_i = 0; dut->w2_comp_exception_i = 0; dut->w2_paddr_i = 0; dut->w2_data_i = 0;
        dut->w3_valid_i = 0; dut->w3_comp_ack_i = 0; dut->w3_comp_exception_i = 0; dut->w3_paddr_i = 0; dut->w3_data_i = 0;
        dut->r0_paddr_i = 0; dut->r1_paddr_i = 0; dut->r2_paddr_i = 0; dut->r3_paddr_i = 0;
        dut->r4_paddr_i = 0; dut->r5_paddr_i = 0; dut->r6_paddr_i = 0; dut->r7_paddr_i = 0;
        dut->r8_paddr_i = 0; dut->probe_paddr_i = 0;
    };

    // Initial cold reset
    zero_inputs();
    for (int i = 0; i < 4; ++i) tick(true);

    // Directed Phase 1: WAW priority ladder (w3 > w2 > w1 > w0) + p0 write attempts
    for (uint8_t idx = 0; idx < 16; ++idx) {
        zero_inputs();
        dut->w0_valid_i = 1; dut->w0_comp_ack_i = 1; dut->w0_paddr_i = idx; dut->w0_data_i = 0x1111000000000000ULL | idx;
        dut->w1_valid_i = 1; dut->w1_comp_ack_i = 1; dut->w1_paddr_i = idx; dut->w1_data_i = 0x2222000000000000ULL | idx;
        dut->w2_valid_i = 1; dut->w2_comp_ack_i = 1; dut->w2_comp_exception_i = (idx & 1); dut->w2_paddr_i = idx; dut->w2_data_i = 0x3333000000000000ULL | idx;
        dut->w3_valid_i = 1; dut->w3_comp_ack_i = ((idx & 2) == 0); dut->w3_comp_exception_i = (idx & 4) ? 1 : 0; dut->w3_paddr_i = idx; dut->w3_data_i = 0x4444000000000000ULL | idx;
        dut->r0_paddr_i = idx; dut->r1_paddr_i = idx; dut->r2_paddr_i = idx; dut->r3_paddr_i = idx;
        dut->r4_paddr_i = idx; dut->r5_paddr_i = idx; dut->r6_paddr_i = idx; dut->r7_paddr_i = idx;
        dut->r8_paddr_i = idx; dut->probe_paddr_i = idx;
        tick(false);
        // Next cycle readback with no writes
        zero_inputs();
        dut->r0_paddr_i = idx; dut->r3_paddr_i = idx; dut->r6_paddr_i = idx; dut->probe_paddr_i = idx;
        tick(false);
    }

    // Randomized Phase: 55,000 cycles with hot-index clustering (forcing heavy WAW/RAW) + periodic warm resets
    for (uint64_t cyc = 0; cyc < num_cycles; ++cyc) {
        if (cyc > 0 && (cyc % 10000ULL) == 0) {
            // Warm reset (verifies FPGA written_q prevents stale LUTRAM leakage!)
            zero_inputs();
            tick(true);
            tick(true);
            warm_resets++;
            // Immediately sweep all 160 registers across read ports with zero writes
            for (int base = 0; base < PRF_SIZE; base += 10) {
                zero_inputs();
                dut->r0_paddr_i    = static_cast<uint8_t>(base + 0);
                dut->r1_paddr_i    = static_cast<uint8_t>(base + 1);
                dut->r2_paddr_i    = static_cast<uint8_t>(base + 2);
                dut->r3_paddr_i    = static_cast<uint8_t>(base + 3);
                dut->r4_paddr_i    = static_cast<uint8_t>(base + 4);
                dut->r5_paddr_i    = static_cast<uint8_t>(base + 5);
                dut->r6_paddr_i    = static_cast<uint8_t>(base + 6);
                dut->r7_paddr_i    = static_cast<uint8_t>(base + 7);
                dut->r8_paddr_i    = static_cast<uint8_t>(base + 8);
                dut->probe_paddr_i = static_cast<uint8_t>(base + 9);
                tick(false);
            }
            continue;
        }

        // 30% of cycles use a narrow 8-reg hot window to stress WAW & RAW bypass heavily
        const bool hot = (rng.u32(10) < 3);
        auto pick_reg = [&]() -> uint8_t {
            if (hot) {
                uint32_t x = rng.u32(9);
                return (x == 0) ? 0 : static_cast<uint8_t>(1 + (x - 1));
            }
            return static_cast<uint8_t>(rng.u32(PRF_SIZE));
        };

        dut->w0_valid_i = rng.u32(10) < 7;
        dut->w0_comp_ack_i = rng.u32(10) < 8;
        dut->w0_paddr_i = pick_reg();
        dut->w0_data_i = rng.next();

        dut->w1_valid_i = rng.u32(10) < 7;
        dut->w1_comp_ack_i = rng.u32(10) < 8;
        dut->w1_paddr_i = pick_reg();
        dut->w1_data_i = rng.next();

        dut->w2_valid_i = rng.u32(10) < 7;
        dut->w2_comp_ack_i = rng.u32(10) < 8;
        dut->w2_comp_exception_i = rng.u32(10) < 2;
        dut->w2_paddr_i = pick_reg();
        dut->w2_data_i = rng.next();

        dut->w3_valid_i = rng.u32(10) < 7;
        dut->w3_comp_ack_i = rng.u32(10) < 8;
        dut->w3_comp_exception_i = rng.u32(10) < 2;
        dut->w3_paddr_i = pick_reg();
        dut->w3_data_i = rng.next();

        dut->r0_paddr_i    = pick_reg();
        dut->r1_paddr_i    = pick_reg();
        dut->r2_paddr_i    = pick_reg();
        dut->r3_paddr_i    = pick_reg();
        dut->r4_paddr_i    = pick_reg();
        dut->r5_paddr_i    = pick_reg();
        dut->r6_paddr_i    = pick_reg();
        dut->r7_paddr_i    = pick_reg();
        dut->r8_paddr_i    = pick_reg();
        dut->probe_paddr_i = pick_reg();

        tick(false);
    }

    std::printf(
        "{\"status\":\"%s\",\"cycles\":%llu,\"checks\":%llu,\"mismatches\":%llu,"
        "\"warm_resets\":%llu,\"waw_collisions\":%llu,\"raw_bypasses\":%llu,"
        "\"exc_suppressed\":%llu,\"ack_suppressed\":%llu}\n",
        (mismatches == 0) ? "pass" : "fail",
        static_cast<unsigned long long>(num_cycles),
        static_cast<unsigned long long>(total_checks),
        static_cast<unsigned long long>(mismatches),
        static_cast<unsigned long long>(warm_resets),
        static_cast<unsigned long long>(waw_collisions),
        static_cast<unsigned long long>(raw_bypasses),
        static_cast<unsigned long long>(exc_suppressed),
        static_cast<unsigned long long>(ack_suppressed)
    );

    delete dut;
    return (mismatches == 0) ? 0 : 1;
}
