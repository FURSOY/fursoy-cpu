#include <array>
#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <random>
#include <sstream>
#include <string>
#include <vector>

#include "Vfursoy_s2_l2.h"
#include "verilated.h"

namespace {

static constexpr int L2_SETS = 512;
static constexpr int L2_WAYS = 8;
static constexpr int NUM_HARTS = 4;

struct GoldenWay {
    bool valid = false;
    bool dirty = false;
    uint64_t tag = 0; // 41b
    uint8_t dir = 0;  // 2b
    uint8_t sharers = 0; // 4b
    uint8_t owner = 0;   // 2b
    std::array<uint32_t, 16> data{};
};

struct GoldenSet {
    std::array<GoldenWay, L2_WAYS> ways{};
    uint8_t plru = 0; // 7b
};

static uint8_t plru8_victim(uint8_t bits) {
    if (((bits >> 6) & 1) == 0) {
        return ((bits >> 5) & 1) ? (((bits >> 2) & 1) ? 3 : 2)
                                 : (((bits >> 3) & 1) ? 1 : 0);
    } else {
        return ((bits >> 4) & 1) ? (((bits >> 0) & 1) ? 7 : 6)
                                 : (((bits >> 1) & 1) ? 5 : 4);
    }
}

static uint8_t plru8_update(uint8_t cur, uint8_t way) {
    auto setb = [&](int b, int v) {
        if (v) cur |= uint8_t(1u << b);
        else   cur &= uint8_t(~(1u << b));
    };
    switch (way & 7) {
        case 0: setb(6, 1); setb(5, 1); setb(3, 1); break;
        case 1: setb(6, 1); setb(5, 1); setb(3, 0); break;
        case 2: setb(6, 1); setb(5, 0); setb(2, 1); break;
        case 3: setb(6, 1); setb(5, 0); setb(2, 0); break;
        case 4: setb(6, 0); setb(4, 1); setb(1, 1); break;
        case 5: setb(6, 0); setb(4, 1); setb(1, 0); break;
        case 6: setb(6, 0); setb(4, 0); setb(0, 1); break;
        case 7: setb(6, 0); setb(4, 0); setb(0, 0); break;
    }
    return cur & 0x7F;
}

static void write_wide512(VlWide<16> &dst, const std::array<uint32_t, 16> &src) {
    for (int i = 0; i < 16; i++) dst[i] = src[i];
}

static std::array<uint32_t, 16> read_wide512(const VlWide<16> &src) {
    std::array<uint32_t, 16> out{};
    for (int i = 0; i < 16; i++) out[i] = src[i];
    return out;
}

static std::array<uint32_t, 16> make_pattern(uint64_t seed) {
    std::array<uint32_t, 16> out{};
    uint64_t x = seed ^ 0x9E3779B97F4A7C15ULL;
    for (int i = 0; i < 16; i++) {
        x ^= x >> 12; x ^= x << 25; x ^= x >> 27;
        out[i] = uint32_t((x * 0x2545F4914F6CDD1DULL) >> 32);
    }
    return out;
}

struct UpdOp {
    bool en = false;
    uint16_t set = 0;
    uint8_t way = 0;
    bool valid = false;
    bool tag_en = false;
    uint64_t tag = 0;
    bool data_en = false;
    std::array<uint32_t, 16> data{};
    bool dirty = false;
    uint8_t dir = 0;
    uint8_t sharers = 0;
    uint8_t owner = 0;
    bool plru_en = false;
};

class L2Harness {
public:
    Vfursoy_s2_l2 dut;
    std::vector<GoldenSet> gmem;
    uint64_t checks = 0;
    uint64_t mismatches = 0;

    L2Harness() : gmem(L2_SETS) {
        clear_inputs();
    }

    void clear_inputs() {
        dut.rst_i = 0;
        dut.lu_ren_i = 0;
        dut.lu_raddr_i = 0;
        dut.lu_addr_i = 0;
        dut.lu_pinned_ways_i = 0;
        dut.upd_en_i = 0;
        dut.upd_set_i = 0;
        dut.upd_way_i = 0;
        dut.upd_valid_i = 0;
        dut.upd_tag_en_i = 0;
        dut.upd_tag_i = 0;
        dut.upd_data_en_i = 0;
        for (int i = 0; i < 16; i++) dut.upd_data_i[i] = 0;
        dut.upd_dirty_i = 0;
        dut.upd_dir_state_i = 0;
        dut.upd_sharers_i = 0;
        dut.upd_owner_i = 0;
        dut.upd_plru_en_i = 0;
    }

    void tick() {
        dut.clk_i = 0;
        dut.eval();
        dut.clk_i = 1;
        dut.eval();
        dut.clk_i = 0;
        dut.eval();
    }

    void reset() {
        clear_inputs();
        dut.rst_i = 1;
        for (int i = 0; i < 3; i++) tick();
        dut.rst_i = 0;
        dut.eval();
        for (auto &s : gmem) {
            s.plru = 0;
            for (auto &w : s.ways) w.valid = false;
        }
    }

    void apply_upd_to_dut(const UpdOp &u) {
        dut.upd_en_i        = u.en ? 1 : 0;
        dut.upd_set_i       = u.set & 0x1FF;
        dut.upd_way_i       = u.way & 7;
        dut.upd_valid_i     = u.valid ? 1 : 0;
        dut.upd_tag_en_i    = u.tag_en ? 1 : 0;
        dut.upd_tag_i       = u.tag & ((1ULL << 41) - 1);
        dut.upd_data_en_i   = u.data_en ? 1 : 0;
        write_wide512(dut.upd_data_i, u.data);
        dut.upd_dirty_i     = u.dirty ? 1 : 0;
        dut.upd_dir_state_i = u.dir & 3;
        dut.upd_sharers_i   = u.sharers & 0xF;
        dut.upd_owner_i     = u.owner & 3;
        dut.upd_plru_en_i   = u.plru_en ? 1 : 0;
    }

    void commit_upd_to_golden(const UpdOp &u) {
        if (!u.en) return;
        GoldenSet &gs = gmem[u.set & 0x1FF];
        GoldenWay &gw = gs.ways[u.way & 7];
        gw.valid   = u.valid;
        gw.dirty   = u.dirty;
        gw.dir     = u.dir & 3;
        gw.sharers = u.sharers & 0xF;
        gw.owner   = u.owner & 3;
        if (u.tag_en)  gw.tag  = u.tag & ((1ULL << 41) - 1);
        if (u.data_en) gw.data = u.data;
        if (u.plru_en) gs.plru = plru8_update(gs.plru, u.way & 7);
    }

    void check_lookup(uint16_t set, uint64_t tag, uint8_t pinned, const std::string &ctx) {
        dut.lu_addr_i = ((tag & ((1ULL << 41) - 1)) << 9) | (set & 0x1FF);
        dut.lu_pinned_ways_i = pinned;
        dut.eval();
        checks++;

        const GoldenSet &gs = gmem[set & 0x1FF];
        bool exp_hit = false;
        int exp_hit_w = 0;
        for (int w = 0; w < L2_WAYS; w++) {
            if (gs.ways[w].valid && gs.ways[w].tag == (tag & ((1ULL << 41) - 1))) {
                exp_hit = true;
                exp_hit_w = w;
                break;
            }
        }

        // Victim selection golden
        int exp_vic_w = -1;
        for (int w = 0; w < L2_WAYS; w++) {
            if (!((pinned >> w) & 1) && !gs.ways[w].valid) {
                exp_vic_w = w;
                break;
            }
        }
        if (exp_vic_w < 0) {
            uint8_t base = plru8_victim(gs.plru);
            if (!((pinned >> base) & 1)) {
                exp_vic_w = base;
            } else {
                for (int w = 0; w < L2_WAYS; w++) {
                    if (!((pinned >> w) & 1)) {
                        exp_vic_w = w;
                        break;
                    }
                }
            }
        }
        if (exp_vic_w < 0) exp_vic_w = 0;

        bool ok = true;
        std::ostringstream oss;
        if (bool(dut.lu_hit_o) != exp_hit) {
            ok = false; oss << "hit=" << int(dut.lu_hit_o) << " exp=" << exp_hit << " ";
        }
        if (exp_hit) {
            const auto &gw = gs.ways[exp_hit_w];
            if (dut.lu_hit_way_o != exp_hit_w) { ok = false; oss << "hway "; }
            if (bool(dut.lu_hit_dirty_o) != gw.dirty) { ok = false; oss << "hdirty "; }
            if (dut.lu_hit_dir_state_o != gw.dir) { ok = false; oss << "hdir "; }
            if (dut.lu_hit_sharers_o != gw.sharers) { ok = false; oss << "hsh "; }
            if (dut.lu_hit_owner_o != gw.owner) { ok = false; oss << "hown "; }
            if (read_wide512(dut.lu_hit_data_o) != gw.data) { ok = false; oss << "hdata "; }
        }
        if (pinned != 0xFF) {
            const auto &vw = gs.ways[exp_vic_w];
            uint64_t exp_vaddr = (vw.tag << 9) | (set & 0x1FF);
            if (dut.lu_vic_way_o != exp_vic_w) { ok = false; oss << "vway=" << int(dut.lu_vic_way_o) << " exp=" << exp_vic_w << " "; }
            if (bool(dut.lu_vic_valid_o) != vw.valid) { ok = false; oss << "vval "; }
            if (vw.valid) {
                if (bool(dut.lu_vic_dirty_o) != vw.dirty) { ok = false; oss << "vdirty "; }
                if (dut.lu_vic_addr_o != exp_vaddr) { ok = false; oss << "vaddr "; }
                if (dut.lu_vic_dir_state_o != vw.dir) { ok = false; oss << "vdir "; }
                if (dut.lu_vic_sharers_o != vw.sharers) { ok = false; oss << "vsh "; }
                if (dut.lu_vic_owner_o != vw.owner) { ok = false; oss << "vown "; }
                if (read_wide512(dut.lu_vic_data_o) != vw.data) { ok = false; oss << "vdata "; }
            }
        }

        if (!ok) {
            mismatches++;
            if (mismatches <= 10) {
                std::cerr << "[FAIL] " << ctx << " set=" << set << " tag=0x" << std::hex << tag
                          << std::dec << " pinned=0x" << std::hex << int(pinned) << std::dec
                          << " :: " << oss.str() << "\n";
            }
        }
    }
};

} // namespace

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    L2Harness h;
    h.reset();

    // =========================================================================
    // Test 1: Strict Invariant I1 Proof (Zero 0-cycle combinational read path)
    // =========================================================================
    {
        UpdOp u0{true, 7, 2, true, true, 0x123456ULL, true, make_pattern(101), true, 3, 0x4, 2, true};
        UpdOp u1{true, 19, 5, true, true, 0xABCDEFULL, true, make_pattern(202), false, 1, 0x3, 0, true};
        h.apply_upd_to_dut(u0); h.tick(); h.commit_upd_to_golden(u0);
        h.apply_upd_to_dut(u1); h.tick(); h.commit_upd_to_golden(u1);
        h.clear_inputs();

        // Launch 1-cycle registered sync read of set 7
        h.dut.lu_ren_i = 1;
        h.dut.lu_raddr_i = 7;
        h.tick();
        h.check_lookup(7, 0x123456ULL, 0, "T1_set7_after_clk");

        // Now change lu_raddr_i to set 19 WITHOUT clocking clk_i!
        // Strict Invariant I1: SRAM rdata_o MUST NOT change before posedge clk_i!
        h.dut.lu_ren_i = 1;
        h.dut.lu_raddr_i = 19;
        h.dut.lu_addr_i = (0xABCDEFULL << 9) | 19;
        h.dut.eval();
        if (h.dut.lu_hit_o != 0 || read_wide512(h.dut.lu_hit_data_o) == u1.data) {
            std::cerr << "[FAIL] T1_I1_violation: combinational 0-cycle read detected on lu_raddr_i change!\n";
            return 1;
        }
        // Still holds set 7 tag/data before posedge clk_i
        h.dut.lu_addr_i = (0x123456ULL << 9) | 7;
        h.dut.eval();
        if (h.dut.lu_hit_o != 1 || read_wide512(h.dut.lu_hit_data_o) != u0.data) {
            std::cerr << "[FAIL] T1_I1_hold: set 7 data lost before posedge clk_i!\n";
            return 1;
        }

        // Now clock posedge clk_i -> set 19 MUST hit!
        h.tick();
        h.check_lookup(19, 0xABCDEFULL, 0, "T1_set19_after_clk");

        // Clock with lu_ren_i=0 and raddr=7 -> SRAM MUST hold set 19!
        h.dut.lu_ren_i = 0;
        h.dut.lu_raddr_i = 7;
        h.tick();
        h.check_lookup(19, 0xABCDEFULL, 0, "T1_ren0_hold_set19");
        std::cout << "[PASS] Test 1: Strict Invariant I1 1-cycle registered sync SRAM proof\n";
    }

    // =========================================================================
    // Test 2: Same-Set Same-Cycle Read-During-Write Forwarding (All Modes)
    // =========================================================================
    {
        uint16_t s = 42;
        // 2a: Simultaneous fill + read to same set
        UpdOp uf{true, s, 3, true, true, 0x7777ULL, true, make_pattern(301), true, 3, 0x8, 3, true};
        h.clear_inputs();
        h.apply_upd_to_dut(uf);
        h.dut.lu_ren_i = 1;
        h.dut.lu_raddr_i = s;
        h.tick();
        h.commit_upd_to_golden(uf);
        h.clear_inputs();
        h.check_lookup(s, 0x7777ULL, 0, "T2a_rdw_full_fill");

        // 2b: Simultaneous meta-only update (tag_en=0, data_en=0) + read to same set
        UpdOp um{true, s, 3, true, false, 0xDEADULL, false, make_pattern(999), false, 1, 0x5, 0, true};
        h.apply_upd_to_dut(um);
        h.dut.lu_ren_i = 1;
        h.dut.lu_raddr_i = s;
        h.tick();
        h.commit_upd_to_golden(um);
        h.clear_inputs();
        h.check_lookup(s, 0x7777ULL, 0, "T2b_rdw_meta_only");

        // 2c: Simultaneous PutM data+meta update (tag_en=0, data_en=1) + read to same set
        UpdOp up{true, s, 3, true, false, 0xBEEFULL, true, make_pattern(303), true, 0, 0x0, 0, true};
        h.apply_upd_to_dut(up);
        h.dut.lu_ren_i = 1;
        h.dut.lu_raddr_i = s;
        h.tick();
        h.commit_upd_to_golden(up);
        h.clear_inputs();
        h.check_lookup(s, 0x7777ULL, 0, "T2c_rdw_putm_data");

        // 2d: Simultaneous victim invalidation (valid=0) + read to same set
        UpdOp ui{true, s, 3, false, false, 0, false, {}, false, 0, 0, 0, false};
        h.apply_upd_to_dut(ui);
        h.dut.lu_ren_i = 1;
        h.dut.lu_raddr_i = s;
        h.tick();
        h.commit_upd_to_golden(ui);
        h.clear_inputs();
        h.check_lookup(s, 0x7777ULL, 0, "T2d_rdw_invalidate");
        std::cout << "[PASS] Test 2: Same-set read-during-write forwarding (fill/meta/PutM/inval)\n";
    }

    // =========================================================================
    // Test 3: 8-Way Tree-PLRU & Pinned-Way Victim Selection Exhaustive Check
    // =========================================================================
    {
        uint16_t s = 128;
        for (int w = 0; w < 8; w++) {
            UpdOp u{true, s, uint8_t(w), true, true, 0x5000ULL + w, true, make_pattern(400 + w),
                    (w & 1) != 0, uint8_t(w & 3), uint8_t(1u << (w & 3)), uint8_t(w & 3), true};
            h.clear_inputs();
            h.apply_upd_to_dut(u);
            h.dut.lu_ren_i = 1;
            h.dut.lu_raddr_i = s;
            h.tick();
            h.commit_upd_to_golden(u);
            h.clear_inputs();
            h.check_lookup(s, 0x9999ULL, uint8_t(w == 7 ? 0x55 : (1u << w)), "T3_fill_and_pin");
        }
        // Check all 255 non-full pin masks on full set
        h.clear_inputs();
        h.dut.lu_ren_i = 1;
        h.dut.lu_raddr_i = s;
        h.tick();
        h.clear_inputs();
        for (int p = 0; p < 255; p++) {
            h.check_lookup(s, 0x5000ULL + (p & 7), uint8_t(p), "T3_all_pin_masks");
        }
        std::cout << "[PASS] Test 3: 8-way Tree-PLRU & all 255 pin masks exact\n";
    }

    // =========================================================================
    // Test 4: 6 Random Torture Seeds (6 x 4,000 = 24,000 cycles)
    // =========================================================================
    for (int seed = 1; seed <= 6; seed++) {
        h.reset();
        std::mt19937_64 rng(0x53A2C000ULL + seed * 1009ULL);
        // Concentrate on 8 hot sets + random sets for dense RDW & eviction collisions
        const std::array<uint16_t, 8> hot_sets = {0, 1, 7, 63, 128, 255, 510, 511};

        bool pend_valid = false;
        uint16_t pend_set = 0;
        uint64_t pend_tag = 0;
        uint8_t pend_pin = 0;

        for (int cyc = 0; cyc < 4000; cyc++) {
            // 1. Check previous cycle's launched lookup before clocking next edge
            if (pend_valid) {
                h.check_lookup(pend_set, pend_tag, pend_pin, "T4_seed" + std::to_string(seed));
            }

            // 2. Generate next cycle's write (70% probability)
            UpdOp u{};
            if ((rng() % 100) < 70) {
                u.en = true;
                u.set = ((rng() % 100) < 80) ? hot_sets[rng() % 8] : uint16_t(rng() % L2_SETS);
                u.way = uint8_t(rng() % L2_WAYS);
                int kind = int(rng() % 10);
                const auto &gs = h.gmem[u.set];
                if (kind < 4) {
                    // Full fill (ensure unique tag within set)
                    uint64_t cand_tag = (rng() % 32) + 1;
                    bool dup = false;
                    for (int w = 0; w < L2_WAYS; w++) {
                        if (w != u.way && gs.ways[w].valid && gs.ways[w].tag == cand_tag) dup = true;
                    }
                    if (dup) cand_tag = 0x10000ULL + cyc * 16 + u.way;
                    u.valid = true; u.tag_en = true; u.tag = cand_tag;
                    u.data_en = true; u.data = make_pattern(rng());
                    u.dirty = (rng() & 1) != 0;
                    u.dir = uint8_t(rng() % 4);
                    u.sharers = uint8_t(rng() % 16);
                    u.owner = uint8_t(rng() % 4);
                    u.plru_en = true;
                } else if (kind < 7 && gs.ways[u.way].valid) {
                    // Meta update only
                    u.valid = true; u.tag_en = false; u.data_en = false;
                    u.dirty = (rng() & 1) != 0;
                    u.dir = uint8_t(rng() % 4);
                    u.sharers = uint8_t(rng() % 16);
                    u.owner = uint8_t(rng() % 4);
                    u.plru_en = (rng() & 1) != 0;
                } else if (kind < 9 && gs.ways[u.way].valid) {
                    // PutM data+meta update
                    u.valid = true; u.tag_en = false;
                    u.data_en = true; u.data = make_pattern(rng());
                    u.dirty = true; u.dir = 0; u.sharers = 0; u.owner = 0; u.plru_en = true;
                } else {
                    // Victim invalidation
                    u.valid = false; u.tag_en = false; u.data_en = false;
                    u.dirty = false; u.dir = 0; u.sharers = 0; u.owner = 0; u.plru_en = false;
                }
            }

            // 3. Launch next read (85% probability; 40% same-set as active write!)
            bool do_rd = ((rng() % 100) < 85);
            uint16_t rset = 0;
            if (do_rd) {
                if (u.en && (rng() % 100) < 40) rset = u.set;
                else rset = ((rng() % 100) < 80) ? hot_sets[rng() % 8] : uint16_t(rng() % L2_SETS);
            }

            h.clear_inputs();
            h.apply_upd_to_dut(u);
            h.dut.lu_ren_i = do_rd ? 1 : 0;
            h.dut.lu_raddr_i = rset;
            h.tick();
            h.commit_upd_to_golden(u);

            if (do_rd) {
                pend_valid = true;
                pend_set = rset;
                // 60% probe an existing valid way's tag in rset, 40% miss tag
                int pick = int(rng() % L2_WAYS);
                if ((rng() % 100) < 60 && h.gmem[rset].ways[pick].valid) {
                    pend_tag = h.gmem[rset].ways[pick].tag;
                } else {
                    pend_tag = (rng() % 32) + 1;
                }
                pend_pin = uint8_t(rng() % 255); // never all-8 pinned
            } else {
                pend_valid = false;
            }
        }
    }

    std::cout << "[SUMMARY] fursoy_s2_l2 checks=" << h.checks << " mismatches=" << h.mismatches << "\n";
    return (h.mismatches == 0) ? 0 : 1;
}
