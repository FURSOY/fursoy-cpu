// Independent Golden-Model Unit Testbench for S3B-M2a 16-Entry Pre-Decoded PMP
// (fursoy_s1_pmp + fursoy_s1_pmp_check: span 1..64B, aligned 8B/64B, tri-word RVC).
//
// Golden model is derived strictly from the RISC-V Privileged Architecture Spec
// (G=0, 16 entries, PMP_ClearPermissions WARL, partial-overlap denial even in
// M-mode L=0) using 128-bit exact byte-range arithmetic — zero DUT-derived logic.

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <random>
#include <string>
#include <vector>

#include "Vs3b_m2a_pmp_harness.h"
#include "verilated.h"

static constexpr uint64_t MASK54 = (1ULL << 54) - 1ULL;
static constexpr uint64_t MASK56 = (1ULL << 56) - 1ULL;
static constexpr unsigned __int128 ADDR_LIMIT_56 = ((unsigned __int128)1 << 56);

enum PmpOp : uint8_t {
    OP_FETCH = 0,
    OP_LOAD  = 1,
    OP_STORE = 2,
    OP_AMO   = 3,
};

enum PmpMode : uint8_t {
    A_OFF   = 0,
    A_TOR   = 1,
    A_NA4   = 2,
    A_NAPOT = 3,
};

struct GoldenPmp {
    uint8_t  cfg[16];
    uint64_t addr[16];

    void reset() {
        std::memset(cfg, 0, sizeof(cfg));
        std::memset(addr, 0, sizeof(addr));
    }

    static uint8_t sanitize_cfg(uint8_t raw) {
        // Clear reserved bits [6:5]
        uint8_t b = raw & 0x9Fu;
        // PMP_ClearPermissions WARL: if R==0 and W==1 -> clear {X, W, R}
        if ((b & 0x03u) == 0x02u) {
            b &= static_cast<uint8_t>(~0x07u);
        }
        return b;
    }

    bool csr_write(uint16_t csr_addr, uint64_t wdata) {
        if (csr_addr == 0x3A1 || csr_addr == 0x3A3) {
            return false; // odd pmpcfg illegal in RV64
        }
        if (csr_addr == 0x3A0 || csr_addr == 0x3A2) {
            int base = (csr_addr == 0x3A0) ? 0 : 8;
            for (int k = 0; k < 8; k++) {
                int idx = base + k;
                if ((cfg[idx] & 0x80u) == 0) {
                    uint8_t raw = static_cast<uint8_t>((wdata >> (8 * k)) & 0xFFu);
                    cfg[idx] = sanitize_cfg(raw);
                }
            }
            return true;
        }
        if (csr_addr >= 0x3B0 && csr_addr <= 0x3BF) {
            int idx = csr_addr - 0x3B0;
            bool self_locked = (cfg[idx] & 0x80u) != 0;
            bool next_tor_locked = (idx < 15) &&
                                   ((cfg[idx + 1] & 0x80u) != 0) &&
                                   (((cfg[idx + 1] >> 3) & 0x3u) == A_TOR);
            if (!self_locked && !next_tor_locked) {
                addr[idx] = wdata & MASK54;
            }
            return true;
        }
        return false;
    }

    uint64_t csr_read(uint16_t csr_addr) const {
        if (csr_addr == 0x3A0 || csr_addr == 0x3A2) {
            int base = (csr_addr == 0x3A0) ? 0 : 8;
            uint64_t v = 0;
            for (int k = 0; k < 8; k++) {
                v |= static_cast<uint64_t>(cfg[base + k]) << (8 * k);
            }
            return v;
        }
        if (csr_addr >= 0x3B0 && csr_addr <= 0x3BF) {
            return addr[csr_addr - 0x3B0] & MASK54;
        }
        return 0;
    }

    bool entry_range(int i, unsigned __int128 &lo, unsigned __int128 &hi) const {
        uint8_t a = (cfg[i] >> 3) & 0x3u;
        if (a == A_OFF) return false;
        if (a == A_TOR) {
            lo = (i == 0) ? 0 : ((unsigned __int128)addr[i - 1] << 2);
            hi = ((unsigned __int128)addr[i] << 2);
            if (lo >= hi) return false;
            hi -= 1; // inclusive
            return true;
        }
        if (a == A_NA4) {
            lo = ((unsigned __int128)addr[i] << 2);
            hi = lo + 3;
            return true;
        }
        // NAPOT: count trailing 1s in addr[i][53:0]
        uint64_t v = addr[i] & MASK54;
        int tz = 0;
        while (tz < 54 && ((v >> tz) & 1ULL)) {
            tz++;
        }
        if (tz >= 54) {
            lo = 0;
            hi = ADDR_LIMIT_56 - 1;
            return true;
        }
        unsigned __int128 size = ((unsigned __int128)1 << (tz + 3));
        unsigned __int128 base_word = (v & ~((1ULL << (tz + 1)) - 1ULL));
        lo = base_word << 2;
        hi = lo + size - 1;
        return true;
    }

    bool check(uint64_t req_addr, uint8_t len_bytes, uint8_t priv, uint8_t op) const {
        uint8_t len = (len_bytes == 0) ? 1 : len_bytes;
        unsigned __int128 r_lo = req_addr & MASK56;
        unsigned __int128 r_hi = r_lo + static_cast<unsigned __int128>(len - 1);
        bool overflow = (r_hi >= ADDR_LIMIT_56);

        for (int i = 0; i < 16; i++) {
            unsigned __int128 e_lo = 0, e_hi = 0;
            if (!entry_range(i, e_lo, e_hi)) continue;
            bool overlaps = (r_lo <= e_hi) && (r_hi >= e_lo);
            if (overlaps) {
                bool contains = (!overflow) && (r_lo >= e_lo) && (r_hi <= e_hi);
                if (!contains) {
                    return false; // partial overlap -> immediate fault even in M-mode L=0
                }
                bool l = (cfg[i] & 0x80u) != 0;
                bool r = (cfg[i] & 0x01u) != 0;
                bool w = (cfg[i] & 0x02u) != 0;
                bool x = (cfg[i] & 0x04u) != 0;
                bool perm = false;
                switch (op) {
                    case OP_LOAD:  perm = r; break;
                    case OP_STORE: perm = w; break;
                    case OP_FETCH: perm = x; break;
                    case OP_AMO:   perm = r && w; break;
                }
                if (priv == 3) {
                    return l ? perm : true;
                }
                return perm;
            }
        }
        return (priv == 3);
    }

    uint8_t check_tri_word(uint64_t f2_pa, uint8_t priv) const {
        // TRI_WORD_MODE checks 3 consecutive 4B words starting at 8B-aligned fetch block {f2_pa[55:3], 3'b000}
        uint64_t w0 = (f2_pa & MASK56) & ~7ULL;
        uint8_t mask = 0;
        for (int k = 0; k < 3; k++) {
            unsigned __int128 wk = static_cast<unsigned __int128>(w0) + 4ULL * k;
            if (wk < ADDR_LIMIT_56 && check(static_cast<uint64_t>(wk), 4, priv, OP_FETCH)) {
                mask |= (1u << k);
            }
        }
        return mask;
    }

    // Independent golden [P1-1] sub-4KiB PMP guard predicate
    bool expected_any_sub4k() const {
        for (int i = 0; i < 16; i++) {
            uint8_t a = (cfg[i] >> 3) & 0x3u;
            if (a == A_OFF) continue;
            if (a == A_NA4) return true;
            if (a == A_NAPOT) {
                uint64_t v = addr[i] & MASK54;
                int tz = 0;
                while (tz < 54 && ((v >> tz) & 1ULL)) tz++;
                // tz <= 8 -> size = 2^(tz+3) <= 2048 B < 4096 B; tz >= 9 -> size >= 4096 B
                if (tz < 9) return true;
            } else if (a == A_TOR) {
                uint64_t hi_lo10 = addr[i] & 0x3FFULL;
                uint64_t lo_lo10 = (i == 0) ? 0ULL : (addr[i - 1] & 0x3FFULL);
                if (hi_lo10 != 0ULL || lo_lo10 != 0ULL) return true;
            }
        }
        return false;
    }
};

struct PmpTb {
    Vs3b_m2a_pmp_harness *dut;
    GoldenPmp gold;
    uint64_t checks_span = 0;
    uint64_t checks_align = 0;
    uint64_t checks_tri = 0;
    uint64_t checks_csr = 0;
    uint64_t mismatches = 0;

    PmpTb() : dut(new Vs3b_m2a_pmp_harness()) {}
    ~PmpTb() { delete dut; }

    void tick() {
        dut->clk_i = 0;
        dut->eval();
        dut->clk_i = 1;
        dut->eval();
    }

    void reset() {
        dut->rst_i = 1;
        dut->csr_we_i = 0;
        dut->csr_addr_i = 0;
        dut->csr_wdata_i = 0;
        dut->span_addr_i = 0;
        dut->span_len_i = 4;
        dut->span_priv_i = 3;
        dut->span_op_i = OP_LOAD;
        dut->align_addr_i = 0;
        dut->align_len_i = 8;
        dut->align_priv_i = 1;
        dut->align_op_i = OP_LOAD;
        dut->tri_addr_i = 0;
        dut->tri_priv_i = 3;
        tick();
        tick();
        dut->rst_i = 0;
        dut->eval();
        gold.reset();
        verify_all_csrs("post-reset");
    }

    void write_csr(uint16_t addr, uint64_t val, const char *ctx = "") {
        dut->csr_addr_i = addr;
        dut->csr_wdata_i = val;
        dut->csr_we_i = 1;
        dut->eval();
        bool gold_ok = gold.csr_write(addr, val);
        bool dut_hit = (dut->csr_hit_o != 0);
        if (dut_hit != gold_ok) {
            std::fprintf(stderr, "CSR HIT MISMATCH (%s): addr=0x%03x dut_hit=%d exp_hit=%d\n",
                         ctx, addr, dut_hit, gold_ok);
            mismatches++;
        }
        tick();
        dut->csr_we_i = 0;
        dut->eval();
        checks_csr++;
    }

    void verify_all_csrs(const char *ctx) {
        const uint16_t addrs[18] = {
            0x3A0, 0x3A2,
            0x3B0, 0x3B1, 0x3B2, 0x3B3, 0x3B4, 0x3B5, 0x3B6, 0x3B7,
            0x3B8, 0x3B9, 0x3BA, 0x3BB, 0x3BC, 0x3BD, 0x3BE, 0x3BF
        };
        for (uint16_t a : addrs) {
            dut->csr_we_i = 0;
            dut->csr_addr_i = a;
            dut->eval();
            uint64_t got = dut->csr_rdata_o;
            uint64_t exp = gold.csr_read(a);
            if (!dut->csr_hit_o || got != exp) {
                std::fprintf(stderr, "CSR READ MISMATCH (%s): addr=0x%03x hit=%d got=0x%016llx exp=0x%016llx\n",
                             ctx, a, dut->csr_hit_o,
                             (unsigned long long)got, (unsigned long long)exp);
                mismatches++;
            }
            checks_csr++;
        }
        // Verify [P1-1] registered any_sub4k_o matches independent golden truth table
        {
            dut->eval();
            bool got_s4k = (dut->any_sub4k_o != 0);
            bool exp_s4k = gold.expected_any_sub4k();
            if (got_s4k != exp_s4k) {
                std::fprintf(stderr, "ANY_SUB4K MISMATCH (%s): dut=%d exp=%d\n", ctx, got_s4k, exp_s4k);
                mismatches++;
            }
            checks_csr++;
        }
        // Verify odd pmpcfg1/pmpcfg3 miss (csr_hit_o == 0 -> illegal instruction in fursoy_s1_csr)
        for (uint16_t a : {uint16_t(0x3A1), uint16_t(0x3A3)}) {
            dut->csr_we_i = 0;
            dut->csr_addr_i = a;
            dut->eval();
            if (dut->csr_hit_o) {
                std::fprintf(stderr, "ODD PMPCFG MISMATCH (%s): addr=0x%03x hit=%d (expected 0)\n",
                             ctx, a, dut->csr_hit_o);
                mismatches++;
            }
            checks_csr++;
        }
    }

    static bool bank_has_more(uint8_t cur_b, uint8_t b_act) {
        if (cur_b == 0) return (b_act & 0xEu) != 0;
        if (cur_b == 1) return (b_act & 0xCu) != 0;
        if (cur_b == 2) return (b_act & 0x8u) != 0;
        return false;
    }

    void check_span(uint64_t addr, uint8_t len, uint8_t priv, uint8_t op, const char *ctx) {
        addr &= MASK56;
        dut->span_addr_i = addr;
        dut->span_len_i = len;
        dut->span_priv_i = priv;
        dut->span_op_i = op;
        uint8_t prev_s = 0, prev_e = 0;
        bool got = (priv == 3);
        for (uint8_t b = 0; b < 4; b++) {
            dut->bank_sel_i = b;
            dut->span_prev_lt_s_i = prev_s;
            dut->span_prev_lt_e_i = prev_e;
            dut->eval();
            if (dut->span_any_ov_o || !bank_has_more(b, dut->bank_active_o)) {
                got = (dut->span_allow_o != 0);
                break;
            }
            prev_s = dut->span_last_lt_s_o;
            prev_e = dut->span_last_lt_e_o;
        }
        bool exp = gold.check(addr, len, priv, op);
        if (got != exp) {
            std::fprintf(stderr, "SPAN MISMATCH (%s): addr=0x%014llx len=%u priv=%u op=%u got=%d exp=%d\n",
                         ctx, (unsigned long long)addr, len, priv, op, got, exp);
            mismatches++;
        }
        checks_span++;
    }

    void check_align(uint64_t addr, uint8_t len, uint8_t priv, uint8_t op, const char *ctx) {
        addr &= MASK56;
        dut->align_addr_i = addr;
        dut->align_len_i = len;
        dut->align_priv_i = priv;
        dut->align_op_i = op;
        uint8_t prev_s = 0, prev_e = 0;
        bool got = (priv == 3);
        for (uint8_t b = 0; b < 4; b++) {
            dut->bank_sel_i = b;
            dut->align_prev_lt_s_i = prev_s;
            dut->align_prev_lt_e_i = prev_e;
            dut->eval();
            if (dut->align_any_ov_o || !bank_has_more(b, dut->bank_active_o)) {
                got = (dut->align_allow_o != 0);
                break;
            }
            prev_s = dut->align_last_lt_s_o;
            prev_e = dut->align_last_lt_e_o;
        }
        bool exp = gold.check(addr, len, priv, op);
        if (got != exp) {
            std::fprintf(stderr, "ALIGN MISMATCH (%s): addr=0x%014llx len=%u priv=%u op=%u got=%d exp=%d\n",
                         ctx, (unsigned long long)addr, len, priv, op, got, exp);
            mismatches++;
        }
        checks_align++;
    }

    void check_tri(uint64_t addr, uint8_t priv, const char *ctx) {
        addr &= MASK56;
        // W2 is only consumed when PA[5:3] != 3'b111 (cache-line boundary uses split_hold_q)
        bool check_w2 = (((addr >> 3) & 7ULL) != 7ULL);
        dut->tri_addr_i = addr;
        dut->tri_len_i = 4;
        dut->tri_priv_i = priv;
        dut->tri_op_i = OP_FETCH;
        uint8_t prev_w0 = 0, prev_w1 = 0, prev_w2 = 0;
        uint8_t hit_mask = 0;
        uint8_t ok_mask = (priv == 3) ? 0x7u : 0x0u;
        for (uint8_t b = 0; b < 4; b++) {
            dut->bank_sel_i = b;
            dut->tri_prev_lt_w0_i = prev_w0;
            dut->tri_prev_lt_w1_i = prev_w1;
            dut->tri_prev_lt_w2_i = prev_w2;
            dut->eval();
            uint8_t ov = dut->tri_ov_o & 0x7u;
            uint8_t ok = dut->tri_word_ok_o & 0x7u;
            for (int k = 0; k < 3; k++) {
                if (!(hit_mask & (1u << k)) && (ov & (1u << k))) {
                    hit_mask |= (1u << k);
                    if (ok & (1u << k)) ok_mask |= (1u << k);
                    else                ok_mask &= static_cast<uint8_t>(~(1u << k));
                }
            }
            if ((hit_mask == 0x7u) || !bank_has_more(b, dut->bank_active_o)) {
                break;
            }
            prev_w0 = dut->tri_last_lt_w0_o;
            prev_w1 = dut->tri_last_lt_w1_o;
            prev_w2 = dut->tri_last_lt_w2_o;
        }
        uint8_t exp = gold.check_tri_word(addr, priv);
        uint8_t cmp_mask = check_w2 ? 0x7u : 0x3u;
        if ((ok_mask & cmp_mask) != (exp & cmp_mask)) {
            std::fprintf(stderr, "TRI MISMATCH (%s): addr=0x%014llx priv=%u got=0x%x exp=0x%x (mask=0x%x)\n",
                         ctx, (unsigned long long)addr, priv, ok_mask, exp, cmp_mask);
            mismatches++;
        }
        checks_tri++;
    }
};

static void run_directed_tests(PmpTb &tb) {
    // 1. PMP_ClearPermissions WARL across all 256 byte patterns + odd pmpcfg illegal
    for (int raw = 0; raw < 256; raw++) {
        tb.reset();
        uint64_t w = static_cast<uint64_t>(raw);
        tb.write_csr(0x3A0, w, "warl-cfg0");
        tb.verify_all_csrs("warl-cfg0");
        tb.write_csr(0x3A1, 0xFFFFFFFFFFFFFFFFULL, "odd-cfg1");
        tb.write_csr(0x3A3, 0xFFFFFFFFFFFFFFFFULL, "odd-cfg3");
        tb.verify_all_csrs("warl-odd");
    }

    // 2. NAPOT for every trailing-1 count k = 0..54 (8B up to full 56-bit space)
    for (int k = 0; k <= 54; k++) {
        tb.reset();
        uint64_t pmpaddr_val;
        uint64_t lo_byte = 0;
        unsigned __int128 size_bytes = 0;
        if (k == 54) {
            pmpaddr_val = MASK54;
            lo_byte = 0;
            size_bytes = ADDR_LIMIT_56;
        } else {
            uint64_t base_hi = (k < 52) ? (0x0000002000000000ULL >> (k + 1)) : 0ULL;
            uint64_t p_word = ((base_hi << (k + 1)) | ((1ULL << k) - 1ULL)) & MASK54;
            // Ensure bit k is 0
            p_word &= ~(1ULL << k);
            pmpaddr_val = p_word;
            lo_byte = (p_word & ~((1ULL << (k + 1)) - 1ULL)) << 2;
            size_bytes = ((unsigned __int128)1 << (k + 3));
        }
        tb.write_csr(0x3B0, pmpaddr_val, "napot-k");
        // Entry 0: NAPOT RW (no X), L=0; Entry 1: NAPOT all-space RWX
        tb.write_csr(0x3B1, MASK54, "napot-bg");
        tb.write_csr(0x3A0, (0x1FULL << 8) | 0x1BULL, "napot-cfg");
        tb.verify_all_csrs("napot-k");

        std::vector<uint64_t> probes = {lo_byte, lo_byte + 1, lo_byte + 4};
        if (lo_byte >= 8) probes.push_back(lo_byte - 8);
        if (lo_byte >= 4) probes.push_back(lo_byte - 4);
        if (lo_byte >= 1) probes.push_back(lo_byte - 1);
        if (size_bytes < ADDR_LIMIT_56) {
            uint64_t end_excl = static_cast<uint64_t>(lo_byte + size_bytes);
            if (end_excl >= 64) probes.push_back(end_excl - 64);
            if (end_excl >= 8)  probes.push_back(end_excl - 8);
            if (end_excl >= 4)  probes.push_back(end_excl - 4);
            if (end_excl >= 2)  probes.push_back(end_excl - 2);
            if (end_excl >= 1)  probes.push_back(end_excl - 1);
            probes.push_back(end_excl & MASK56);
        }
        const uint8_t lens[5] = {1, 2, 4, 8, 64};
        const uint8_t privs[3] = {0, 1, 3};
        for (uint64_t a : probes) {
            for (uint8_t l : lens) {
                // Skip wrap-around past 56-bit top unless testing safe ranges
                if ((unsigned __int128)a + l > ADDR_LIMIT_56) continue;
                for (uint8_t p : privs) {
                    for (uint8_t op = 0; op < 4; op++) {
                        tb.check_span(a, l, p, op, "napot-k");
                    }
                }
            }
            if ((unsigned __int128)(a & ~7ULL) + 8 <= ADDR_LIMIT_56) {
                tb.check_align(a & ~7ULL, 8, 1, OP_LOAD, "napot-ptw");
            }
            if ((unsigned __int128)(a & ~63ULL) + 64 <= ADDR_LIMIT_56) {
                tb.check_align(a & ~63ULL, 64, 1, OP_FETCH, "napot-nlp");
            }
            if ((unsigned __int128)(a & ~3ULL) + 12 <= ADDR_LIMIT_56) {
                tb.check_tri(a, 1, "napot-tri");
            }
        }
    }

    // 3. NA4 partial overlap in M-mode L=0, M-mode L=1, S-mode, U-mode (incl. 64B cbo.zero)
    tb.reset();
    uint64_t na4_pa = 0x80004000ULL;
    tb.write_csr(0x3B0, na4_pa >> 2, "na4-addr");
    for (uint8_t cfg0 : {uint8_t(0x10), uint8_t(0x11), uint8_t(0x17), uint8_t(0x90), uint8_t(0x91), uint8_t(0x97)}) {
        tb.reset();
        tb.write_csr(0x3B0, na4_pa >> 2, "na4-a");
        tb.write_csr(0x3B1, MASK54, "na4-bg");
        tb.write_csr(0x3A0, (0x1FULL << 8) | cfg0, "na4-c");
        for (int off = -8; off <= 8; off++) {
            uint64_t a = na4_pa + off;
            for (uint8_t l : {uint8_t(1), uint8_t(2), uint8_t(4), uint8_t(8), uint8_t(64)}) {
                for (uint8_t p : {uint8_t(0), uint8_t(1), uint8_t(3)}) {
                    for (uint8_t op = 0; op < 4; op++) {
                        tb.check_span(a, l, p, op, "na4-straddle");
                    }
                }
            }
            tb.check_tri(a, 1, "na4-tri");
            tb.check_tri(a, 3, "na4-tri-m");
        }
    }

    // 4. TOR lock + predecessor lock + empty TOR (addr[i-1] >= addr[i]) + priority override
    tb.reset();
    tb.write_csr(0x3B0, 0x80001000ULL >> 2, "tor-a0");
    tb.write_csr(0x3B1, 0x80002000ULL >> 2, "tor-a1");
    tb.write_csr(0x3B2, 0x80001800ULL >> 2, "tor-a2-empty"); // addr1 > addr2 -> empty TOR!
    tb.write_csr(0x3B3, 0x80003000ULL >> 2, "tor-a3");
    // Entry 0: OFF, Entry 1: TOR L=1 R=1 (locks pmpaddr0 AND pmpaddr1!), Entry 2: TOR L=0 RWX (empty), Entry 3: TOR L=0 RWX
    uint64_t cfg0_val = (0x00ULL << 0) | (0x89ULL << 8) | (0x0FULL << 16) | (0x0FULL << 24);
    tb.write_csr(0x3A0, cfg0_val, "tor-lock");
    // Attempt illegal mutations on locked pmpaddr0, pmpaddr1, pmpcfg0[1]
    tb.write_csr(0x3B0, 0x12345678ULL, "tor-pred-locked");
    tb.write_csr(0x3B1, 0x87654321ULL, "tor-self-locked");
    tb.write_csr(0x3A0, 0ULL, "tor-cfg-locked");
    tb.verify_all_csrs("tor-lock-verify");

    for (uint64_t pa = 0x80000FF8ULL; pa <= 0x80003008ULL; pa += 2) {
        if ((pa & 0xFFULL) > 0x10ULL && (pa & 0xFFULL) < 0xF0ULL) continue;
        for (uint8_t l : {uint8_t(1), uint8_t(2), uint8_t(4), uint8_t(8), uint8_t(64)}) {
            for (uint8_t p : {uint8_t(0), uint8_t(1), uint8_t(3)}) {
                for (uint8_t op = 0; op < 4; op++) {
                    tb.check_span(pa, l, p, op, "tor-edge");
                }
            }
        }
        tb.check_tri(pa, 1, "tor-tri");
    }

    // 5. All 16 entries active (including entry 8..15 in pmpcfg2) priority test
    tb.reset();
    for (int i = 0; i < 16; i++) {
        tb.write_csr(0x3B0 + i, (0x80000000ULL + (static_cast<uint64_t>(i + 1) << 12)) >> 2, "all16-a");
    }
    uint64_t c0 = 0, c2 = 0;
    for (int i = 0; i < 8; i++) {
        uint8_t perm = static_cast<uint8_t>(i & 7);
        c0 |= static_cast<uint64_t>(0x08u | perm) << (8 * i);
        c2 |= static_cast<uint64_t>(0x08u | ((i + 3) & 7)) << (8 * i);
    }
    tb.write_csr(0x3A0, c0, "all16-c0");
    tb.write_csr(0x3A2, c2, "all16-c2");
    tb.verify_all_csrs("all16-csrs");
    for (int i = 0; i <= 16; i++) {
        uint64_t boundary = 0x80000000ULL + (static_cast<uint64_t>(i) << 12);
        for (int off : {-8, -4, -2, -1, 0, 1, 2, 4, 8}) {
            uint64_t a = boundary + off;
            for (uint8_t l : {uint8_t(1), uint8_t(2), uint8_t(4), uint8_t(8), uint8_t(64)}) {
                for (uint8_t p : {uint8_t(0), uint8_t(1), uint8_t(3)}) {
                    for (uint8_t op = 0; op < 4; op++) {
                        tb.check_span(a, l, p, op, "all16");
                    }
                }
            }
            tb.check_tri(a, 1, "all16-tri");
        }
    }
}

static void run_random_tests(PmpTb &tb, int num_tables, int queries_per_table) {
    std::mt19937_64 rng(0x53424D3241504D50ULL);
    const uint8_t privs[3] = {0, 1, 3};
    const uint8_t std_lens[5] = {1, 2, 4, 8, 64};

    for (int t = 0; t < num_tables; t++) {
        tb.reset();
        std::vector<uint64_t> interesting_addrs;
        interesting_addrs.push_back(0x80000000ULL);
        interesting_addrs.push_back(0x00000000ULL);

        // Program 16 random entries (mix of OFF, TOR, NA4, NAPOT, L=0/1, all perms incl. R=0,W=1)
        uint64_t base_region = (rng() % 2 == 0) ? 0x80000000ULL : ((rng() & 0x0000FFFFFFFF0000ULL));
        uint64_t cur_tor = base_region;

        for (int i = 0; i < 16; i++) {
            uint64_t a_val = 0;
            int kind = rng() % 5;
            if (kind == 0) {
                // Close cluster around base_region (for rich TOR/NA4/NAPOT overlaps)
                cur_tor += ((rng() % 64) << 2);
                a_val = (cur_tor >> 2) & MASK54;
            } else if (kind == 1) {
                // NAPOT with random k in 0..20 around base_region
                int k = rng() % 20;
                uint64_t p_word = ((base_region + ((rng() % 1024) << 2)) >> 2) & MASK54;
                p_word &= ~(1ULL << k);
                p_word |= ((1ULL << k) - 1ULL);
                a_val = p_word;
            } else if (kind == 2) {
                // Full-range NAPOT or high-k NAPOT
                int k = 20 + (rng() % 35);
                if (k == 54) {
                    a_val = MASK54;
                } else {
                    uint64_t p_word = (rng() & MASK54);
                    p_word &= ~(1ULL << k);
                    p_word |= ((1ULL << k) - 1ULL);
                    a_val = p_word;
                }
            } else if (kind == 3) {
                // Deliberately equal or smaller than previous for TOR empty edge
                a_val = (i > 0) ? tb.gold.addr[i - 1] : 0;
            } else {
                a_val = rng() & MASK54;
            }
            tb.write_csr(0x3B0 + i, a_val, "rand-addr");
        }

        uint64_t cfg0 = 0, cfg2 = 0;
        for (int i = 0; i < 16; i++) {
            uint8_t mode = static_cast<uint8_t>(rng() % 4);
            uint8_t rwx  = static_cast<uint8_t>(rng() % 8);
            uint8_t lock = (rng() % 5 == 0) ? 0x80u : 0x00u;
            uint8_t resv = (rng() % 4 == 0) ? 0x60u : 0x00u;
            uint8_t byte = lock | resv | (mode << 3) | rwx;
            if (i < 8) cfg0 |= static_cast<uint64_t>(byte) << (8 * i);
            else       cfg2 |= static_cast<uint64_t>(byte) << (8 * (i - 8));
        }
        tb.write_csr(0x3A0, cfg0, "rand-cfg0");
        tb.write_csr(0x3A2, cfg2, "rand-cfg2");
        tb.verify_all_csrs("rand-init");

        // Attempt 4 random post-lock CSR writes to verify lock enforcement
        for (int w = 0; w < 4; w++) {
            int pick = rng() % 18;
            uint16_t csr = (pick == 16) ? 0x3A0 : (pick == 17) ? 0x3A2 : (0x3B0 + pick);
            tb.write_csr(csr, rng(), "rand-postlock");
        }
        tb.verify_all_csrs("rand-postlock");

        // Collect exact boundary addresses from active regions
        for (int i = 0; i < 16; i++) {
            unsigned __int128 lo = 0, hi = 0;
            if (tb.gold.entry_range(i, lo, hi)) {
                interesting_addrs.push_back(static_cast<uint64_t>(lo));
                if (hi < ADDR_LIMIT_56) {
                    interesting_addrs.push_back(static_cast<uint64_t>(hi));
                }
            }
        }

        for (int q = 0; q < queries_per_table; q++) {
            uint64_t a;
            if ((rng() % 4) != 0 && !interesting_addrs.empty()) {
                uint64_t base = interesting_addrs[rng() % interesting_addrs.size()];
                int64_t delta = static_cast<int64_t>(rng() % 145) - 72;
                a = static_cast<uint64_t>(static_cast<int64_t>(base) + delta) & MASK56;
            } else {
                a = rng() & MASK56;
            }
            uint8_t len = (rng() % 5 == 0)
                              ? static_cast<uint8_t>((rng() % 64) + 1)
                              : std_lens[rng() % 5];
            uint8_t priv = privs[rng() % 3];
            uint8_t op   = static_cast<uint8_t>(rng() % 4);

            if ((unsigned __int128)a + len <= ADDR_LIMIT_56) {
                tb.check_span(a, len, priv, op, "rand-span");
            }
            uint64_t a8 = a & ~7ULL;
            if ((unsigned __int128)a8 + 8 <= ADDR_LIMIT_56) {
                tb.check_align(a8, 8, 1, OP_LOAD, "rand-ptw");
            }
            uint64_t a64 = a & ~63ULL;
            if ((unsigned __int128)a64 + 64 <= ADDR_LIMIT_56) {
                tb.check_align(a64, 64, priv, OP_FETCH, "rand-nlp");
            }
            uint64_t a4 = a & ~3ULL;
            if ((unsigned __int128)a4 + 12 <= ADDR_LIMIT_56) {
                tb.check_tri(a, priv, "rand-tri");
            }

            if (tb.mismatches > 16) return;
        }
    }
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    std::string json_out;
    for (int i = 1; i < argc; i++) {
        if (std::strcmp(argv[i], "--json") == 0 && i + 1 < argc) {
            json_out = argv[++i];
        }
    }

    PmpTb tb;
    run_directed_tests(tb);

    // Directed [P1-1] any_sub4k_q truth table: NA4, NAPOT 2KiB vs 4KiB, TOR lower/upper & lock
    {
        tb.reset();
        tb.verify_all_csrs("sub4k-reset"); // all OFF -> 0

        // NA4 -> 1
        tb.write_csr(0x3B0, 0x80000000ULL >> 2, "sub4k-na4-addr");
        tb.write_csr(0x3A0, (A_NA4 << 3) | 0x7u, "sub4k-na4-cfg");
        tb.verify_all_csrs("sub4k-na4");

        // NAPOT 8B (addr LSB 0 -> tz=0) -> 1
        tb.write_csr(0x3B0, (0x80000000ULL >> 2), "sub4k-napot8-addr");
        tb.write_csr(0x3A0, (A_NAPOT << 3) | 0x7u, "sub4k-napot8-cfg");
        tb.verify_all_csrs("sub4k-napot8");

        // NAPOT 2 KiB (tz=8: bits [7:0]=1, bit 8=0) -> 1
        tb.write_csr(0x3B0, (0x80000000ULL >> 2) | 0xFFULL, "sub4k-napot2k-addr");
        tb.verify_all_csrs("sub4k-napot2k");

        // NAPOT 4 KiB (tz=9: bits [8:0]=1, bit 9=0) -> 0 (exact threshold!)
        tb.write_csr(0x3B0, (0x80000000ULL >> 2) | 0x1FFULL, "sub4k-napot4k-addr");
        tb.verify_all_csrs("sub4k-napot4k");

        // NAPOT 8 KiB (tz=10) -> 0; catch-all (-1) -> 0
        tb.write_csr(0x3B0, (0x80000000ULL >> 2) | 0x3FFULL, "sub4k-napot8k-addr");
        tb.verify_all_csrs("sub4k-napot8k");
        tb.write_csr(0x3B0, MASK54, "sub4k-napot-all-addr");
        tb.verify_all_csrs("sub4k-napot-all");

        // TOR entry 1 with entry 0 OFF: unaligned LOWER bound pmpaddr0 -> 1 even though entry 0 is OFF!
        tb.write_csr(0x3A0, 0ULL, "sub4k-tor-clear");
        tb.write_csr(0x3B0, (0x80001004ULL >> 2), "sub4k-tor-lo-unal"); // PA[11:2] = 1 != 0
        tb.write_csr(0x3B1, (0x80002000ULL >> 2), "sub4k-tor-hi-al");   // PA[11:2] = 0
        tb.write_csr(0x3A0, static_cast<uint64_t>((A_TOR << 3) | 0x7u) << 8, "sub4k-tor-e1-cfg");
        tb.verify_all_csrs("sub4k-tor-lo-unal");

        // Align lower bound pmpaddr0 -> transitions 1 -> 0!
        tb.write_csr(0x3B0, (0x80001000ULL >> 2), "sub4k-tor-lo-al");
        tb.verify_all_csrs("sub4k-tor-both-al");

        // Unalign upper bound pmpaddr1 -> transitions 0 -> 1!
        tb.write_csr(0x3B1, (0x80002004ULL >> 2), "sub4k-tor-hi-unal");
        tb.verify_all_csrs("sub4k-tor-hi-unal");

        // Re-align upper bound and lock TOR entry 1 -> attempting unaligned pmpaddr0 write is ignored (stays 0)!
        tb.write_csr(0x3B1, (0x80002000ULL >> 2), "sub4k-tor-hi-real");
        tb.write_csr(0x3A0, static_cast<uint64_t>(0x80u | (A_TOR << 3) | 0x7u) << 8, "sub4k-tor-e1-lock");
        tb.verify_all_csrs("sub4k-tor-locked-al");
        tb.write_csr(0x3B0, (0x80001004ULL >> 2), "sub4k-tor-locked-lo-mut");
        tb.verify_all_csrs("sub4k-tor-locked-still-al");
    }

    uint64_t dir_total = tb.checks_span + tb.checks_align + tb.checks_tri + tb.checks_csr;
    run_random_tests(tb, 400, 300); // 400 random 16-entry tables x 300 queries = 120,000+ queries per checker!
    uint64_t grand_total = tb.checks_span + tb.checks_align + tb.checks_tri + tb.checks_csr;

    bool pass = (tb.mismatches == 0) && (tb.checks_span >= 100000);
    std::printf("[S3B-M2a PMP Unit TB] directed=%llu total_checks=%llu (span=%llu align=%llu tri=%llu csr=%llu) mismatches=%llu -> %s\n",
                (unsigned long long)dir_total,
                (unsigned long long)grand_total,
                (unsigned long long)tb.checks_span,
                (unsigned long long)tb.checks_align,
                (unsigned long long)tb.checks_tri,
                (unsigned long long)tb.checks_csr,
                (unsigned long long)tb.mismatches,
                pass ? "PASS" : "FAIL");

    if (!json_out.empty()) {
        std::ofstream f(json_out);
        f << "{\n"
          << "  \"status\": \"" << (pass ? "PASS" : "FAIL") << "\",\n"
          << "  \"directed_checks\": " << dir_total << ",\n"
          << "  \"span_checks\": " << tb.checks_span << ",\n"
          << "  \"align_checks\": " << tb.checks_align << ",\n"
          << "  \"tri_word_checks\": " << tb.checks_tri << ",\n"
          << "  \"csr_checks\": " << tb.checks_csr << ",\n"
          << "  \"total_checks\": " << grand_total << ",\n"
          << "  \"mismatches\": " << tb.mismatches << "\n"
          << "}\n";
    }
    return pass ? 0 : 1;
}
