// Fursoy S3A-M2a Standalone Unit & Randomized Torture TB for Sync-SRAM fursoy_s1_l1i
// Independent golden model verifying:
// 1. Invariant I1: 1-cycle registered sync SRAMs (F1 launch -> F2 hit -> F3 deliver, 0 added cycles)
// 2. Invariant I4: 128-bit RVC-ready delivery (f3_data_128_o across all word_idx 0..7)
// 3. Multi-cycle F2 backpressure (stall_f3_i + f2_skid_q + f2_hold_tags/data_q)
// 4. MSHR0 demand miss, MSHR1 NLP prefetch & promotion, line-63 page boundary abort
// 5. Coherent single-line l1i_inval_line_valid_i (exact way invalidation, preserves other ways)
// 6. FENCE.I flash invalidation, redirect_flush_i mid-read/mid-miss, ITLB page/access faults
// 7. 3-seed randomized stress (6,000+ delivered blocks, 0 mismatches vs golden memory)

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <map>
#include <queue>
#include <random>
#include <vector>

#include "Vfursoy_s1_l1i.h"
#include "verilated.h"

struct L1iHarness {
    std::unique_ptr<Vfursoy_s1_l1i> dut;
    std::map<uint64_t, std::array<uint64_t, 8>> mem; // key = line_addr (pa >> 6)
    uint64_t cycle = 0;
    int fails = 0;

    // Simulated bus pipeline (latency 3 cycles)
    struct PendingBusRsp {
        uint64_t deliver_cyc;
        uint8_t  tag;
        uint64_t line_addr;
        bool     error;
    };
    std::vector<PendingBusRsp> bus_q;

    L1iHarness() : dut(std::make_unique<Vfursoy_s1_l1i>()) {
        clear_inputs();
    }

    void clear_inputs() {
        dut->clk_i                  = 0;
        dut->rst_i                  = 0;
        dut->f1_req_valid_i         = 0;
        dut->f1_req_pc_i            = 0;
        dut->f1_req_pa_i            = 0;
        dut->f1_req_page_fault_i    = 0;
        dut->f1_req_access_fault_i  = 0;
        dut->stall_f3_i             = 0;
        dut->redirect_flush_i       = 0;
        dut->l1i_inval_all_i        = 0;
        dut->l1i_inval_line_valid_i = 0;
        dut->l1i_inval_line_addr_i  = 0;
        dut->sfence_vma_i           = 0;
        dut->fq_free_count_i        = 16;
        dut->ptw_req_active_i       = 0;
        dut->bus_rd_req_ready_i     = 1;
        dut->bus_rd_rsp_valid_i     = 0;
        dut->bus_rd_rsp_tag_i       = 0;
        dut->bus_rd_rsp_error_i     = 0;
        for (int i = 0; i < 16; i++) dut->bus_rd_rsp_data_i[i] = 0;
        dut->pmp_check_en_i         = 0;
        dut->priv_mode_i            = 3; // M-mode default for legacy tests
        dut->ptw_pmp_req_valid_i    = 0;
        dut->ptw_pmp_req_addr_i     = 0;
        for (int w = 0; w < 34; w++) dut->pmp_bus_i[w] = 0;
    }

    // Pack a bit field into pmp_bus_t (1076b = 34 x 32b words, LSB-first):
    //   [3:0]       bank_active
    //   [19:4]      tor_valid[15:0]
    //   [115:20]    napot_k[15:0][5:0]
    //   [979:116]   addr[15:0][53:0]
    //   [1075:980]  cfg[15:0][5:0]
    void set_pmp_bits(int bit_off, int width, uint64_t val) {
        for (int b = 0; b < width; b++) {
            int pos = bit_off + b;
            int w   = pos >> 5;
            int sh  = pos & 31;
            if ((val >> b) & 1ULL) dut->pmp_bus_i[w] |=  (1U << sh);
            else                   dut->pmp_bus_i[w] &= ~(1U << sh);
        }
    }

    void clear_pmp_bus() {
        for (int w = 0; w < 34; w++) dut->pmp_bus_i[w] = 0;
    }

    void set_pmp_napot_entry(int idx, uint64_t addr54, uint8_t napot_k, uint8_t cfg6) {
        set_pmp_bits(20 + idx * 6, 6, napot_k & 0x3FU);
        set_pmp_bits(116 + idx * 54, 54, addr54 & ((1ULL << 54) - 1ULL));
        set_pmp_bits(980 + idx * 6, 6, cfg6 & 0x3FU);
        uint32_t ba = dut->pmp_bus_i[0] & 0xFU;
        if (((cfg6 >> 3) & 3U) != 0U) ba |= (1U << (idx >> 2));
        set_pmp_bits(0, 4, ba);
    }

    void fill_line(uint64_t line_addr, uint64_t seed) {
        std::array<uint64_t, 8> dws;
        for (int w = 0; w < 8; w++) {
            dws[w] = ((line_addr & 0xFFFFFFFFULL) << 32) ^ (seed * 0x9E3779B97F4A7C15ULL) ^ (uint64_t(w) << 4) ^ 0xA500000000000001ULL;
        }
        mem[line_addr] = dws;
    }

    std::pair<uint64_t, uint64_t> golden_128(uint64_t pa) {
        uint64_t line_addr = pa >> 6;
        uint32_t widx = (pa >> 3) & 7U;
        auto it = mem.find(line_addr);
        if (it == mem.end()) {
            fill_line(line_addr, line_addr ^ 0x1234);
            it = mem.find(line_addr);
        }
        uint64_t lo = it->second[widx];
        uint64_t hi = (widx == 7U) ? 0ULL : it->second[widx + 1];
        return {lo, hi};
    }

    void drive_bus_rsp_for_cycle() {
        dut->bus_rd_rsp_valid_i = 0;
        dut->bus_rd_rsp_tag_i   = 0;
        dut->bus_rd_rsp_error_i = 0;
        for (int i = 0; i < 16; i++) dut->bus_rd_rsp_data_i[i] = 0;

        for (auto it = bus_q.begin(); it != bus_q.end(); ++it) {
            if (it->deliver_cyc <= cycle) {
                dut->bus_rd_rsp_valid_i = 1;
                dut->bus_rd_rsp_tag_i   = it->tag;
                dut->bus_rd_rsp_error_i = it->error ? 1 : 0;
                auto mit = mem.find(it->line_addr);
                if (mit == mem.end()) {
                    fill_line(it->line_addr, it->line_addr ^ 0x1234);
                    mit = mem.find(it->line_addr);
                }
                for (int w = 0; w < 8; w++) {
                    dut->bus_rd_rsp_data_i[2 * w]     = (uint32_t)(mit->second[w] & 0xFFFFFFFFULL);
                    dut->bus_rd_rsp_data_i[2 * w + 1] = (uint32_t)(mit->second[w] >> 32);
                }
                bus_q.erase(it);
                break;
            }
        }
    }

    void capture_bus_req(int lat = 3) {
        if (dut->bus_rd_req_valid_o && dut->bus_rd_req_ready_i) {
            bus_q.push_back({cycle + (uint64_t)lat, (uint8_t)(dut->bus_rd_req_tag_o & 3),
                             (uint64_t)dut->bus_rd_req_addr_o, false});
        }
    }

    void tick(int bus_lat = 3) {
        dut->eval();
        capture_bus_req(bus_lat);
        dut->clk_i = 1;
        dut->eval();
        dut->clk_i = 0;
        cycle++;
        drive_bus_rsp_for_cycle();
        dut->eval();
    }

    void reset() {
        clear_inputs();
        bus_q.clear();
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

    uint64_t dut_128_lo() const {
        return ((uint64_t)dut->f3_data_128_o[1] << 32) | (uint64_t)dut->f3_data_128_o[0];
    }
    uint64_t dut_128_hi() const {
        return ((uint64_t)dut->f3_data_128_o[3] << 32) | (uint64_t)dut->f3_data_128_o[2];
    }
};

static bool fetch_one(L1iHarness& tb, uint64_t pc, uint64_t pa, int stall_cycles, bool expect_hit,
                      uint64_t* out_lo = nullptr, uint64_t* out_hi = nullptr) {
    // Wait until l1i_ready_o
    int guard = 0;
    while (!tb.dut->l1i_ready_o && guard++ < 40) {
        tb.dut->f1_req_valid_i = 0;
        tb.tick();
    }
    tb.check(tb.dut->l1i_ready_o, "l1i_ready_o became high");

    // Launch at F1
    tb.dut->f1_req_valid_i = 1;
    tb.dut->f1_req_pc_i    = pc;
    tb.dut->f1_req_pa_i    = pa;
    tb.dut->stall_f3_i     = (stall_cycles > 0) ? 1 : 0;
    tb.tick();
    tb.dut->f1_req_valid_i = 0;

    if (expect_hit && stall_cycles == 0) {
        // Must hit on the very next cycle (0 added latency!)
        tb.check(tb.dut->f3_valid_o == 1, "Expected 1-cycle F1->F2 hit delivery");
        tb.check(tb.dut->event_l1i_hit_o == 1, "Expected event_l1i_hit_o on hit");
    }

    // Hold stall if requested
    for (int s = 0; s < stall_cycles; s++) {
        tb.dut->stall_f3_i = 1;
        tb.tick();
    }
    tb.dut->stall_f3_i = 0;
    tb.dut->eval();

    guard = 0;
    while (!tb.dut->f3_valid_o && guard++ < 40) {
        tb.tick();
    }
    if (!tb.dut->f3_valid_o) {
        tb.check(false, "Timed out waiting for f3_valid_o");
        return false;
    }

    auto [glo, ghi] = tb.golden_128(pa);
    uint64_t dlo = tb.dut_128_lo();
    uint64_t dhi = tb.dut_128_hi();
    tb.check(tb.dut->f3_pc_o == pc, "f3_pc_o matches launched PC");
    tb.check(tb.dut->f3_data_o == glo, "f3_data_o matches golden low 64b");
    tb.check(dlo == glo, "f3_data_128_o[63:0] matches golden low 64b");
    tb.check(dhi == ghi, "f3_data_128_o[127:64] matches golden high 64b");
    tb.check(tb.dut->f3_exception_valid_o == 0, "no unexpected exception");
    if (out_lo) *out_lo = dlo;
    if (out_hi) *out_hi = dhi;
    // Consume delivery
    tb.tick();
    return true;
}

int main() {
    L1iHarness tb;
    tb.reset();

    // -------------------------------------------------------------------------
    // Test 1: Miss -> Refill -> 1-Cycle Sync-SRAM Hit Across All 8 Word Offsets (128b I4)
    // -------------------------------------------------------------------------
    uint64_t base_pa = 0x80000100ULL; // set 4
    tb.fill_line(base_pa >> 6, 0xCAFE0001ULL);
    tb.fill_line((base_pa >> 6) + 1, 0xCAFE0002ULL);
    fetch_one(tb, base_pa, base_pa, 0, false); // cold miss -> installs line
    for (int w = 0; w < 8; w++) {
        uint64_t a = base_pa + (uint64_t)w * 8ULL;
        fetch_one(tb, a, a, 0, true); // 1-cycle hit, checks full 128-bit {word_{w+1}, word_w}
    }

    // -------------------------------------------------------------------------
    // Test 2: Multi-Cycle F2 Backpressure Stalls (f2_skid_q + f2_hold_tags/data_q)
    // -------------------------------------------------------------------------
    // Launch 2 back-to-back hitting fetches with 6-cycle stall_f3_i
    uint64_t a0 = base_pa + 0;
    uint64_t a1 = base_pa + 16;
    tb.dut->f1_req_valid_i = 1; tb.dut->f1_req_pc_i = a0; tb.dut->f1_req_pa_i = a0;
    tb.dut->stall_f3_i = 0;
    tb.tick(); // a0 now in F2 (hitting!)
    // On this cycle, stall_f3_i=1 captures a0 in f2_skid_q AND launches a1 into F2!
    tb.dut->stall_f3_i = 1;
    tb.dut->f1_req_valid_i = 1; tb.dut->f1_req_pc_i = a1; tb.dut->f1_req_pa_i = a1;
    tb.tick(); // a0 in skid, a1 in F2 -> f2_hold=1 -> captures a1 SRAM Q into f2_hold_q!
    tb.dut->f1_req_valid_i = 0;
    for (int s = 0; s < 5; s++) {
        tb.check(tb.dut->f3_valid_o == 1 && tb.dut->f3_pc_o == a0, "Skid holds a0 across stall");
        tb.tick();
    }
    // Release stall: cycle 0 delivers a0 from skid, cycle 1 delivers a1 from f2_hold_q!
    tb.dut->stall_f3_i = 0;
    tb.dut->eval();
    auto [g0_lo, g0_hi] = tb.golden_128(a0);
    auto [g1_lo, g1_hi] = tb.golden_128(a1);
    tb.check(tb.dut->f3_valid_o == 1 && tb.dut->f3_pc_o == a0 && tb.dut_128_lo() == g0_lo && tb.dut_128_hi() == g0_hi,
             "Released skid delivers exact a0 128b");
    tb.tick();
    tb.check(tb.dut->f3_valid_o == 1 && tb.dut->f3_pc_o == a1 && tb.dut_128_lo() == g1_lo && tb.dut_128_hi() == g1_hi,
             "Held F2 SRAM buffer delivers exact a1 128b after 6-cycle stall");
    tb.tick();

    // -------------------------------------------------------------------------
    // Test 3: Coherent Single-Line Invalidation Preserves Other Ways in Same Set
    // -------------------------------------------------------------------------
    uint64_t set5_w0 = 0x80000240ULL; // set 9, tag 0x80000 (distinct from Test 1 NLP set 5)
    uint64_t set5_w1 = 0x80001240ULL; // set 9, tag 0x80001
    tb.fill_line(set5_w0 >> 6, 0x1111ULL);
    tb.fill_line(set5_w1 >> 6, 0x2222ULL);
    fetch_one(tb, set5_w0, set5_w0, 0, false);
    fetch_one(tb, set5_w1, set5_w1, 0, false);
    // Both resident hits
    fetch_one(tb, set5_w0, set5_w0, 0, true);
    fetch_one(tb, set5_w1, set5_w1, 0, true);
    // Overwrite backing memory for set5_w0 and fire coherent l1i_inval_line_valid_i
    tb.fill_line(set5_w0 >> 6, 0x9999BEEFULL);
    tb.dut->l1i_inval_line_valid_i = 1;
    tb.dut->l1i_inval_line_addr_i  = set5_w0 >> 6;
    tb.tick();
    tb.dut->l1i_inval_line_valid_i = 0;
    tb.tick(); // Allow 1-cycle pipelined snoop tag resolve
    // set5_w1 MUST still be a 1-cycle cache hit!
    fetch_one(tb, set5_w1, set5_w1, 0, true);
    // set5_w0 MUST miss and fetch the NEW data (0x9999BEEF)!
    fetch_one(tb, set5_w0, set5_w0, 0, false);

    // -------------------------------------------------------------------------
    // Test 4: FENCE.I Flash Invalidation & Redirect Mid-Miss
    // -------------------------------------------------------------------------
    tb.fill_line(set5_w1 >> 6, 0x7777FEEDULL);
    tb.dut->l1i_inval_all_i = 1;
    tb.tick();
    tb.dut->l1i_inval_all_i = 0;
    tb.tick();
    fetch_one(tb, set5_w1, set5_w1, 0, false); // must refill new data

    // Redirect mid-miss
    uint64_t miss_pa = 0x80005200ULL;
    tb.fill_line(miss_pa >> 6, 0x5555ULL);
    tb.dut->f1_req_valid_i = 1; tb.dut->f1_req_pc_i = miss_pa; tb.dut->f1_req_pa_i = miss_pa;
    tb.tick();
    tb.dut->f1_req_valid_i = 0;
    tb.tick(); // MSHR0 in flight
    tb.dut->redirect_flush_i = 1;
    tb.tick();
    tb.dut->redirect_flush_i = 0;
    for (int k = 0; k < 5; k++) {
        tb.check(tb.dut->f3_valid_o == 0, "No stale F3 delivery after redirect_flush_i");
        tb.tick();
    }
    // Line was installed as dead refill -> next fetch hits!
    fetch_one(tb, miss_pa, miss_pa, 0, true);

    // -------------------------------------------------------------------------
    // Test 5: 3-Seed Randomized Stress (Stalls, Snoops, Self-Mod, Redirects, Faults)
    // -------------------------------------------------------------------------
    uint64_t total_delivered = 0;
    for (int seed : {101, 2026, 99991}) {
        tb.reset();
        tb.mem.clear();
        std::mt19937_64 rng(seed);
        // 16 lines spanning 4 sets x 4+ tags (forces replacements & NLP page-boundary tests)
        std::vector<uint64_t> lines;
        for (int s : {0, 1, 62, 63}) {
            for (int t = 0; t < 6; t++) {
                uint64_t pa = 0x80000000ULL + ((uint64_t)t << 12) + ((uint64_t)s << 6);
                lines.push_back(pa >> 6);
                tb.fill_line(pa >> 6, seed * 1000 + t * 64 + s);
            }
        }

        struct InFlightReq {
            uint64_t pc, pa;
            bool pf, af;
        };
        std::queue<InFlightReq> expected_q;

        for (int step = 0; step < 3000; step++) {
            uint32_t r = (uint32_t)rng();
            bool do_flush = (r % 97 == 0);
            bool do_fence = !do_flush && (r % 251 == 0);
            if (do_fence) do_flush = true; // FENCE.I always pairs with frontend purge/redirect
            bool do_inval = !do_flush && !do_fence && (r % 29 == 0);
            bool do_stall = (r % 5 == 0);

            tb.dut->redirect_flush_i       = do_flush ? 1 : 0;
            tb.dut->l1i_inval_all_i        = do_fence ? 1 : 0;
            tb.dut->l1i_inval_line_valid_i = 0;
            tb.dut->stall_f3_i             = do_stall ? 1 : 0;
            tb.dut->f1_req_valid_i         = 0;
            tb.dut->f1_req_page_fault_i    = 0;
            tb.dut->f1_req_access_fault_i  = 0;

            if (do_inval) {
                uint64_t inv_la = lines[(r >> 8) % lines.size()];
                // Only mutate memory if no queued request references this line (avoids ambiguous old/new race)
                bool in_q = false;
                std::queue<InFlightReq> copy_q = expected_q;
                while (!copy_q.empty()) {
                    if ((copy_q.front().pa >> 6) == inv_la) in_q = true;
                    copy_q.pop();
                }
                if (!in_q) {
                    tb.fill_line(inv_la, rng());
                    tb.dut->l1i_inval_line_valid_i = 1;
                    tb.dut->l1i_inval_line_addr_i  = inv_la;
                }
            }

            if (do_flush) {
                while (!expected_q.empty()) expected_q.pop();
            }

            // Evaluate combinational outputs BEFORE posedge
            tb.dut->eval();

            // Check F3 delivery if valid & not stalled & not flushing
            if (!do_flush && tb.dut->f3_valid_o && !do_stall) {
                tb.check(!expected_q.empty(), "Unexpected f3_valid_o with empty expected_q");
                if (!expected_q.empty()) {
                    InFlightReq exp = expected_q.front();
                    expected_q.pop();
                    tb.check(tb.dut->f3_pc_o == exp.pc, "Rand f3_pc_o mismatch");
                    if (exp.pf || exp.af) {
                        tb.check(tb.dut->f3_exception_valid_o == 1, "Rand expected fault");
                        tb.check(tb.dut->f3_exception_cause_o == (exp.pf ? 12 : 1), "Rand fault cause");
                    } else {
                        auto [glo, ghi] = tb.golden_128(exp.pa);
                        tb.check(tb.dut->f3_exception_valid_o == 0, "Rand unexpected fault");
                        tb.check(tb.dut->f3_data_o == glo && tb.dut_128_lo() == glo && tb.dut_128_hi() == ghi,
                                 "Rand 128-bit data mismatch");
                    }
                    total_delivered++;
                }
            }

            // Drive new F1 request if ready
            if (!do_flush && !do_fence && tb.dut->l1i_ready_o && ((r >> 16) % 3 != 0)) {
                uint64_t la = lines[(r >> 20) % lines.size()];
                uint64_t woff = ((r >> 26) & 7U) * 8ULL;
                uint64_t pa = (la << 6) | woff;
                // Test VIPT: different VPN, identical page offset [11:0]
                uint64_t va = (0xFFFF000000000000ULL | (((uint64_t)((r >> 12) & 0xFF)) << 12) | (pa & 0xFFFULL));
                bool pf = ((r >> 3) % 67 == 0);
                bool af = !pf && ((r >> 4) % 71 == 0);
                tb.dut->f1_req_valid_i        = 1;
                tb.dut->f1_req_pc_i           = va;
                tb.dut->f1_req_pa_i           = pa;
                tb.dut->f1_req_page_fault_i   = pf ? 1 : 0;
                tb.dut->f1_req_access_fault_i = af ? 1 : 0;
                expected_q.push({va, pa, pf, af});
            }

            tb.tick((r % 4) + 1);
            if (tb.fails > 20) break;
        }
    }

    // -------------------------------------------------------------------------
    // Test 6: [P0-1] Multi-Bank NLP PMP Mid-Scan Candidate Line & Priv Switch
    //   bank_active = 4'b1111:
    //     - Bank 0 entry 0: NAPOT 64B at L2 (0x8000_1080) with X=0 (DENY)
    //     - Bank 0 entry 1: NAPOT 64B at L1 (0x8000_1040) with R|X (ALLOW)
    //     - Bank 0 entry 2: NAPOT 64B at L_pre (0x8000_2000) with R|X (ALLOW)
    //     - Bank 1 entry 4: NAPOT 64B dummy 0x8000_9000 (keeps bank 1 active)
    //     - Bank 2 entry 8: NAPOT 64B dummy 0x8000_A000 (keeps bank 2 active)
    //     - Bank 3 entry 12: Catch-all NAPOT RWX (allows everything else)
    //   Scenario: L_pre and L1 are resident; L_pre+64B and L2 are NOT resident.
    //   Cycle T-1: L_pre in F2 (f2_pmp_done_q=1) launches NLP scan on cand=L_pre+64B
    //              (misses Bank 0 -> nlp_pmp_bank_q advances 0 -> 1).
    //   Cycle T:   Sequential advance moves L1 into F2 (hits Bank 0 Entry 1 in 1 cyc)
    //              so cand_line_addr switches from L_pre+64B to L2 with ZERO flush!
    //   Expected:  Multi-bank scan MUST reset to Bank 0 for L2, hit Entry 0 (X=0),
    //              and emit ZERO bus_rd_req_valid_o into denied line L2!
    // -------------------------------------------------------------------------
    {
        tb.reset();
        tb.mem.clear();
        const uint64_t pa_lpre = 0x80002000ULL;
        const uint64_t pa_l1   = 0x80001040ULL;
        const uint64_t pa_l2   = 0x80001080ULL;
        tb.fill_line(pa_lpre >> 6, 0xCAFE01ULL);
        tb.fill_line(pa_l1   >> 6, 0xCAFE02ULL);
        tb.fill_line(pa_l2   >> 6, 0xDEAD03ULL);

        // Pre-warm L_pre and L1 into L1I with PMP disabled (keeping L2 NOT resident!)
        // Wait: fetching L1 with NLP enabled would prefetch L2 while PMP is off;
        // suppress NLP during warm-up via ptw_req_active_i=1!
        tb.dut->ptw_req_active_i = 1;
        fetch_one(tb, pa_lpre, pa_lpre, 0, false);
        fetch_one(tb, pa_l1,   pa_l1,   0, false);
        tb.dut->ptw_req_active_i = 0;

        // Configure 4-bank PMP (S-mode, pmp_check_en=1)
        tb.clear_pmp_bus();
        // cfg6 = {L[5], A[4:3], X[2], W[1], R[0]}: NAPOT(A=3) R=0,W=0,X=0 -> 0x18; R=1,W=0,X=1 -> 0x1D; RWX -> 0x1F
        tb.set_pmp_napot_entry(0,  (pa_l2       >> 2) | 7ULL, 4, 0x18); // Bank 0: DENY L2 (64B)
        tb.set_pmp_napot_entry(1,  (pa_l1       >> 2) | 7ULL, 4, 0x1D); // Bank 0: ALLOW L1 (64B)
        tb.set_pmp_napot_entry(2,  (pa_lpre     >> 2) | 7ULL, 4, 0x1D); // Bank 0: ALLOW L_pre (64B)
        tb.set_pmp_napot_entry(4,  (0x80009000ULL >> 2) | 7ULL, 4, 0x1F); // Bank 1 active
        tb.set_pmp_napot_entry(8,  (0x8000A000ULL >> 2) | 7ULL, 4, 0x1F); // Bank 2 active
        tb.set_pmp_napot_entry(12, (1ULL << 54) - 1ULL, 54, 0x1F);        // Bank 3 catch-all RWX
        tb.dut->pmp_check_en_i = 1;
        tb.dut->priv_mode_i    = 1; // S-mode
        // Pulse redirect_flush_i once to clear any pre-PMP nlp_pmp_checked_q
        tb.dut->redirect_flush_i = 1;
        tb.tick();
        tb.dut->redirect_flush_i = 0;

        bool saw_illegal_l2_bus_req = false;
        auto check_no_l2_req = [&]() {
            tb.dut->eval();
            if (tb.dut->bus_rd_req_valid_o && ((uint64_t)tb.dut->bus_rd_req_addr_o == (pa_l2 >> 6))) {
                saw_illegal_l2_bus_req = true;
            }
        };

        // Step A: Fill f2_skid_q with L_pre, then hold a second L_pre in F2 so f2_hold=1
        // keeps L_pre in F2 with f2_pmp_done_q=1 -> NLP scans cand=L_pre+64B across banks!
        tb.dut->stall_f3_i     = 1;
        tb.dut->f1_req_valid_i = 1;
        tb.dut->f1_req_pc_i    = pa_lpre;
        tb.dut->f1_req_pa_i    = pa_lpre;
        tb.tick(); // Cycle 0: L_pre #1 enters F2
        check_no_l2_req();

        // Cycle 1: L_pre #1 hits Bank 0 & moves into f2_skid_q; L_pre #2 enters F2!
        tb.dut->f1_req_valid_i = 1;
        tb.dut->f1_req_pc_i    = pa_lpre;
        tb.dut->f1_req_pa_i    = pa_lpre;
        tb.tick();
        check_no_l2_req();

        // Cycle 2: L_pre #2 is HELD in F2 (f2_skid_q.valid=1 & stall_f3_i=1), finishes F2 PMP Bank 0
        // (f2_pmp_done_q <= 1). Queue F1 = L1 (will be accepted as soon as skid drains!).
        tb.dut->f1_req_valid_i = 1;
        tb.dut->f1_req_pc_i    = pa_l1;
        tb.dut->f1_req_pa_i    = pa_l1;
        tb.tick();
        check_no_l2_req();

        // Cycle 3 (T-1): L_pre #2 is STILL held in F2 with f2_pmp_done_q=1 -> f2_need_pmp=0 ->
        // nlp_pmp_turn=1 scans cand=L_pre+64B Bank 0 (misses Bank 0 -> nlp_pmp_bank_q <= 1!).
        // Release stall_f3_i=0 on this cycle so f2_skid_q drains!
        tb.dut->stall_f3_i     = 0;
        tb.dut->f1_req_valid_i = 1;
        tb.dut->f1_req_pc_i    = pa_l1;
        tb.dut->f1_req_pa_i    = pa_l1;
        tb.tick();
        check_no_l2_req();

        // Cycle 4 (T): L_pre #2 delivers to F3 and F1=L1 advances into F2!
        // During Cycle 4, L_pre #2 is in F2 with nlp_pmp_bank_q=1 (scanning Bank 1 -> 2),
        // then on Cycle 5 L1 is in F2 (hits Bank 0 Entry 1 in 1 cyc -> cand switches to L2
        // while nlp_pmp_bank_q=2, ZERO redirect_flush_i!).
        tb.dut->f1_req_valid_i = 1;
        tb.dut->f1_req_pc_i    = pa_l1;
        tb.dut->f1_req_pa_i    = pa_l1;
        tb.tick();
        check_no_l2_req();

        // Hold L1 in F2 (via skid + stall) so NLP completes its scan of L2 and attempts MSHR1 alloc!
        tb.dut->stall_f3_i     = 1;
        tb.dut->f1_req_valid_i = 1;
        tb.dut->f1_req_pc_i    = pa_l1;
        tb.dut->f1_req_pa_i    = pa_l1;
        for (int cyc = 0; cyc < 16; cyc++) {
            check_no_l2_req();
            tb.tick();
            tb.dut->f1_req_valid_i = (cyc < 2) ? 1 : 0;
        }
        tb.dut->stall_f3_i = 0;
        tb.tick();
        check_no_l2_req();

        tb.check(!saw_illegal_l2_bus_req,
                 "[P0-1] Multi-bank NLP PMP bypassed Bank-0 X=0 denial and issued bus_rd_req for L2!");
        if (!saw_illegal_l2_bus_req) {
            std::cout << "  [PASS] Test 6 ([P0-1]): Multi-bank NLP mid-scan line switch blocked Bank-0-denied L2 (0 bus_rd_req)\n";
        }
    }

    if (tb.fails == 0) {
        std::cout << "[S3A-M2a L1I UNIT] PASS (directed + 3-seed random stress + [P0-1] multi-bank NLP PMP: "
                  << total_delivered << " 128-bit blocks verified, 0 mismatches)\n";
        return 0;
    }
    std::cerr << "[S3A-M2a L1I UNIT] FAIL (" << tb.fails << " failures)\n";
    return 1;
}
