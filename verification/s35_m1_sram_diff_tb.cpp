// =============================================================================
// Fursoy S35-M1 Differential Equivalence TB for All 13/13 FPGA SRAM Macros
// =============================================================================
// Drives identical inputs into Vref_sram (rtl/core/fursoy_s3_sram_macros.sv) and
// Vfpga_sram (fpga/rtl/fursoy_s3_sram_macros_fpga.sv) across:
//   Phase 1: Full 1024-address initial-zero verification sweep
//   Phase 2: Directed single-bit/single-way wmask isolation + RDW collision sweep
//   Phase 3: 55,000-cycle randomized R/W/wmask/RDW stress (>= 56,000 checks/macro)
// =============================================================================

#include <cstdint>
#include <cstring>
#include <iostream>
#include <random>
#include <string>

#include "Vref_sram.h"
#include "Vfpga_sram.h"
#include "verilated.h"

template <size_t N>
static bool eq_wide(const VlWide<N> &a, const VlWide<N> &b) {
    for (size_t i = 0; i < N; i++) {
        if (a[i] != b[i]) return false;
    }
    return true;
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    Vref_sram  ref;
    Vfpga_sram fpga;

    std::mt19937_64 rng(0x53354D315352414DULL);

    uint64_t checks_per_macro = 0;
    uint64_t rdw_collisions = 0;
    uint64_t mismatches = 0;

    auto step_and_check = [&](bool ren, bool wen, uint16_t raddr, uint16_t waddr,
                              uint32_t wmask, const uint32_t wdata[8], uint64_t cyc) {
        ref.ren_i   = fpga.ren_i   = ren ? 1 : 0;
        ref.wen_i   = fpga.wen_i   = wen ? 1 : 0;
        ref.raddr_i = fpga.raddr_i = raddr & 0x3FF;
        ref.waddr_i = fpga.waddr_i = waddr & 0x3FF;
        ref.wmask_i = fpga.wmask_i = wmask;
        for (int i = 0; i < 8; i++) {
            ref.wdata_i[i]  = wdata[i];
            fpga.wdata_i[i] = wdata[i];
        }

        ref.clk_i = 0; fpga.clk_i = 0;
        ref.eval(); fpga.eval();
        ref.clk_i = 1; fpga.clk_i = 1;
        ref.eval(); fpga.eval();
        ref.clk_i = 0; fpga.clk_i = 0;
        ref.eval(); fpga.eval();

        if (ren && wen && ((raddr & 0x3F) == (waddr & 0x3F))) rdw_collisions++;
        checks_per_macro++;

        auto chk = [&](const char *name, bool ok) {
            if (!ok) {
                if (mismatches < 16) {
                    std::cerr << "[MISMATCH cyc=" << cyc << "] macro=" << name
                              << " ren=" << ren << " wen=" << wen
                              << " raddr=" << raddr << " waddr=" << waddr
                              << " wmask=0x" << std::hex << wmask << std::dec << "\n";
                }
                mismatches++;
            }
        };

        chk("64x176",      eq_wide(ref.rdata_64x176_o,      fpga.rdata_64x176_o));
        chk("64x256",      eq_wide(ref.rdata_64x256_o,      fpga.rdata_64x256_o));
        chk("256x256",     eq_wide(ref.rdata_256x256_o,     fpga.rdata_256x256_o));
        chk("1024x4",      ref.rdata_1024x4_o     == fpga.rdata_1024x4_o);
        chk("256x32",      ref.rdata_256x32_o     == fpga.rdata_256x32_o);
        chk("64x80",       eq_wide(ref.rdata_64x80_o,       fpga.rdata_64x80_o));
        chk("64x64_bm8",   ref.rdata_64x64_bm8_o  == fpga.rdata_64x64_bm8_o);
        chk("64x256_bm32", eq_wide(ref.rdata_64x256_bm32_o, fpga.rdata_64x256_bm32_o));
        chk("512x256",     eq_wide(ref.rdata_512x256_o,     fpga.rdata_512x256_o));
        chk("512x164",     eq_wide(ref.rdata_512x164_o,     fpga.rdata_512x164_o));
        chk("512x80_bm8",  eq_wide(ref.rdata_512x80_bm8_o,  fpga.rdata_512x80_bm8_o));
        chk("512x32",      ref.rdata_512x32_o     == fpga.rdata_512x32_o);
        chk("128x80",      eq_wide(ref.rdata_128x80_o,      fpga.rdata_128x80_o));
    };

    uint64_t cyc = 0;
    uint32_t zero_w[8] = {0};

    // Phase 1: Full initial-zero sweep (1024 addresses)
    for (uint16_t a = 0; a < 1024; a++) {
        step_and_check(true, false, a, 0, 0, zero_w, cyc++);
    }

    // Phase 2: Directed single-bit wmask isolation + forced RDW collisions (2048 cycles)
    for (uint32_t i = 0; i < 2048; i++) {
        uint32_t wd[8];
        for (int k = 0; k < 8; k++) wd[k] = static_cast<uint32_t>(rng());
        uint16_t addr = static_cast<uint16_t>(i & 0x3FF);
        uint32_t wm = (i & 1) ? (1u << (i % 32)) : 0xFFFFFFFFu;
        // Forced same-address read-during-write (READ_FIRST verification!)
        step_and_check(true, true, addr, addr, wm, wd, cyc++);
        // Follow-up read of newly written value
        step_and_check(true, false, addr, addr, 0, zero_w, cyc++);
    }

    // Phase 3: 55,000-cycle randomized stress (incl. ren=0 hold checks & frequent RDW)
    for (uint32_t i = 0; i < 55000; i++) {
        uint32_t wd[8];
        for (int k = 0; k < 8; k++) wd[k] = static_cast<uint32_t>(rng());
        bool ren = (rng() % 10) != 0; // 10% hold (ren=0)
        bool wen = (rng() % 2) == 0;
        uint16_t waddr = static_cast<uint16_t>(rng() & 0x3FF);
        uint16_t raddr = ((rng() % 5) == 0) ? waddr : static_cast<uint16_t>(rng() & 0x3FF);
        uint32_t wmask = static_cast<uint32_t>(rng());
        step_and_check(ren, wen, raddr, waddr, wmask, wd, cyc++);
    }

    std::cout << "[S35-M1 SRAM DIFF] macros=13 checks_per_macro=" << checks_per_macro
              << " total_macro_checks=" << (checks_per_macro * 13)
              << " rdw_collisions=" << rdw_collisions
              << " mismatches=" << mismatches << "\n";
    return (mismatches == 0) ? 0 : 1;
}
