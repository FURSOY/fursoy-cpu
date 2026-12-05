// Fursoy S3B-M3a Standalone Independent-Golden Testbench for fursoy_s2_coherence_mgr Coherent DMA Port
// Explicitly verifies all 4 Mandatory Rules of frozen docs/architecture/slice3-v1.md §4.3:
//   Rule 1: L2 Miss + Partial wstrb DMA Write -> DRAM fetch + byte merge + L2 dirty install (DIR_I).
//   Rule 2: L2 Hit + DIR_M/DIR_E Owner + Partial wstrb -> MUST issue SNOOP_GETM (NEVER SNOOP_INV),
//           retrieving dirty non-overwritten CPU bytes before merging wstrb into L2;
//           SNOOP_INV allowed for DIR_S sharers or full-line (all-1 wstrb) overwrites.
//   Rule 3: ALL valid SRC_DMA_WR completions assert l1i_inval_valid_o / l1i_inval_addr_o.
//   Rule 4: Out-of-DRAM DMA addresses return dma_rsp_error_o=1 with 0 L2/DRAM/snoop/L1I-inval mutation.
//   Plus:   Coherent DMA Read hitting DIR_M (SNOOP_GETS) & 5-seed 4-hart + DMA random torture.

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <iostream>
#include <map>
#include <random>
#include <vector>

#include "Vfursoy_s2_coherence_mgr.h"
#include "verilated.h"

static constexpr int NUM_HARTS = 4;
static constexpr uint64_t DRAM_BASE_LINE = 0x80000000ULL >> 6;
static constexpr uint64_t DRAM_LINES     = 0x00010000ULL >> 6; // 64 KiB test window inside 256 MiB DRAM

static constexpr uint8_t COH_GETS    = 0;
static constexpr uint8_t COH_GETM    = 1;
static constexpr uint8_t COH_UPGRADE = 2;
static constexpr uint8_t COH_GETS_NC = 3;

static constexpr uint8_t SNOOP_INV   = 1;
static constexpr uint8_t SNOOP_GETS  = 2;
static constexpr uint8_t SNOOP_GETM  = 3;

static constexpr uint8_t MESI_I = 0;
static constexpr uint8_t MESI_S = 1;
static constexpr uint8_t MESI_E = 2;
static constexpr uint8_t MESI_M = 3;

using Line = std::array<uint8_t, 64>;

static void pack_line(uint32_t *dst16, const Line &src) { std::memcpy(dst16, src.data(), 64); }
static Line unpack_line(const uint32_t *src16) {
    Line l{};
    std::memcpy(l.data(), src16, 64);
    return l;
}

static Line make_pattern(uint64_t seed) {
    Line l{};
    for (int i = 0; i < 64; i++) l[i] = uint8_t(((seed * 131) + i * 17 + (seed >> 8)) & 0xFF);
    return l;
}

struct HartLine {
    uint8_t state = MESI_I;
    bool dirty = false;
    Line data{};
};

struct SnoopRec {
    int hart;
    uint64_t line_addr;
    uint8_t op;
};

struct DramRdPending {
    int delay;
    uint8_t mid;
    uint8_t tag;
    Line data;
};

class CohMgrDmaHarness {
public:
    Vfursoy_s2_coherence_mgr dut;
    uint64_t cycle = 0;
    std::map<uint64_t, Line> dram;
    std::map<uint64_t, Line> golden;
    std::array<std::map<uint64_t, HartLine>, NUM_HARTS> l1d;

    std::vector<SnoopRec> snoop_log;
    std::vector<uint64_t> l1i_inval_log;
    uint64_t dram_req_count = 0;

    std::deque<DramRdPending> dram_rd_q;
    int dram_wr_delay = -1;

    // Single-cycle snoop response pipe per hart
    struct SnoopRsp {
        bool valid = false;
        bool has_data = false;
        bool was_dirty = false;
        Line data{};
    };
    std::array<SnoopRsp, NUM_HARTS> snoop_rsp{};

    CohMgrDmaHarness() { reset(); }

    Line get_dram(uint64_t la) {
        auto it = dram.find(la);
        if (it != dram.end()) return it->second;
        Line l = make_pattern(la ^ 0x12345678ULL);
        dram[la] = l;
        if (golden.find(la) == golden.end()) golden[la] = l;
        return l;
    }

    void init_line(uint64_t la, const Line &l) {
        dram[la] = l;
        golden[la] = l;
    }

    void clear_inputs() {
        dut.l1d_rd_req_valid_i = 0;
        dut.l1d_wr_req_valid_i = 0;
        dut.l1i_rd_req_valid_i = 0;
        dut.ptw_rd_req_valid_i = 0;
        dut.snoop_req_ready_i  = 0xF;
        dut.snoop_rsp_valid_i  = 0;
        dut.snoop_rsp_has_data_i = 0;
        dut.snoop_rsp_was_dirty_i = 0;
        dut.snoop_rsp_ack_only_i = 0;
        for (int h = 0; h < NUM_HARTS; h++) {
            dut.l1d_rd_req_addr_i[h] = 0;
            dut.l1d_rd_req_tag_i[h] = 0;
            dut.l1d_rd_req_op_i[h] = 0;
            dut.l1d_wr_req_addr_i[h] = 0;
            std::memset(dut.l1d_wr_req_data_i[h], 0, 64);
            dut.l1i_rd_req_addr_i[h] = 0;
            dut.l1i_rd_req_tag_i[h] = 0;
            dut.ptw_rd_req_addr_i[h] = 0;
            std::memset(dut.snoop_rsp_data_i[h], 0, 64);
        }
        dut.l1d_wr_req_dirty_i = 0;
        dut.dma_req_valid_i = 0;
        dut.dma_req_write_i = 0;
        dut.dma_req_addr_i = 0;
        dut.dma_req_wstrb_i = 0;
        std::memset(dut.dma_req_wdata_i, 0, 64);
        dut.dram_req_ready_i = 1;
        dut.dram_rd_rsp_valid_i = 0;
        dut.dram_rd_rsp_mid_i = 0;
        dut.dram_rd_rsp_tag_i = 0;
        dut.dram_rd_rsp_error_i = 0;
        std::memset(dut.dram_rd_rsp_data_i, 0, 64);
        dut.dram_wr_rsp_valid_i = 0;
    }

    void reset() {
        clear_inputs();
        dut.clk_i = 0;
        dut.rst_i = 1;
        dram.clear();
        golden.clear();
        for (int h = 0; h < NUM_HARTS; h++) {
            l1d[h].clear();
            snoop_rsp[h] = SnoopRsp{};
        }
        dram_rd_q.clear();
        dram_wr_delay = -1;
        snoop_log.clear();
        l1i_inval_log.clear();
        dram_req_count = 0;
        for (int i = 0; i < 4; i++) {
            dut.clk_i = 0; dut.eval();
            dut.clk_i = 1; dut.eval();
            cycle++;
        }
        dut.rst_i = 0;
    }

    void tick() {
        // Drive pending snoop responses
        uint8_t sr_v = 0, sr_hd = 0, sr_wd = 0, sr_ao = 0;
        for (int h = 0; h < NUM_HARTS; h++) {
            if (snoop_rsp[h].valid) {
                sr_v |= (1u << h);
                if (snoop_rsp[h].has_data) {
                    sr_hd |= (1u << h);
                    pack_line(dut.snoop_rsp_data_i[h], snoop_rsp[h].data);
                } else {
                    sr_ao |= (1u << h);
                }
                if (snoop_rsp[h].was_dirty) sr_wd |= (1u << h);
            }
        }
        dut.snoop_rsp_valid_i = sr_v;
        dut.snoop_rsp_has_data_i = sr_hd;
        dut.snoop_rsp_was_dirty_i = sr_wd;
        dut.snoop_rsp_ack_only_i = sr_ao;

        // Drive DRAM read/write responses
        dut.dram_rd_rsp_valid_i = 0;
        dut.dram_rd_rsp_error_i = 0;
        if (!dram_rd_q.empty() && dram_rd_q.front().delay == 0) {
            dut.dram_rd_rsp_valid_i = 1;
            dut.dram_rd_rsp_mid_i = dram_rd_q.front().mid;
            dut.dram_rd_rsp_tag_i = dram_rd_q.front().tag;
            pack_line(dut.dram_rd_rsp_data_i, dram_rd_q.front().data);
        }
        dut.dram_wr_rsp_valid_i = (dram_wr_delay == 0) ? 1 : 0;

        dut.clk_i = 0;
        dut.eval();

        // Capture outputs before posedge
        if (dut.l1i_inval_valid_o) {
            l1i_inval_log.push_back(dut.l1i_inval_addr_o);
        }

        // Capture accepted snoops
        std::array<SnoopRsp, NUM_HARTS> next_sr{};
        for (int h = 0; h < NUM_HARTS; h++) {
            if (((dut.snoop_req_valid_o >> h) & 1u) && ((dut.snoop_req_ready_i >> h) & 1u)) {
                uint64_t la = dut.snoop_req_addr_o[h];
                uint8_t op = dut.snoop_req_type_o[h];
                snoop_log.push_back({h, la, op});
                next_sr[h].valid = true;
                auto it = l1d[h].find(la);
                bool hit = (it != l1d[h].end()) && (it->second.state != MESI_I);
                bool do_read = (op == SNOOP_GETS) || (op == SNOOP_GETM);
                bool do_inv  = (op == SNOOP_INV)  || (op == SNOOP_GETM);
                if (hit) {
                    bool dirty = it->second.dirty;
                    next_sr[h].was_dirty = dirty;
                    if (dirty && do_read) {
                        next_sr[h].has_data = true;
                        next_sr[h].data = it->second.data;
                    }
                    if (do_inv) {
                        l1d[h].erase(it);
                    } else if (op == SNOOP_GETS) {
                        it->second.state = MESI_S;
                        it->second.dirty = false;
                    }
                }
            }
        }

        // Capture DRAM request
        bool acc_dram = dut.dram_req_valid_o && dut.dram_req_ready_i;
        bool acc_dram_wr = acc_dram && dut.dram_req_write_o;
        bool acc_dram_rd = acc_dram && !dut.dram_req_write_o;
        DramRdPending new_rd{};
        if (acc_dram) {
            dram_req_count++;
            if (acc_dram_wr) {
                dram[dut.dram_req_addr_o] = unpack_line(dut.dram_req_wdata_o);
            } else {
                new_rd.delay = 2;
                new_rd.mid = dut.dram_req_mid_o;
                new_rd.tag = dut.dram_req_tag_o;
                new_rd.data = get_dram(dut.dram_req_addr_o);
            }
        }

        dut.clk_i = 1;
        dut.eval();
        cycle++;

        // Advance pipelines
        if (!dram_rd_q.empty() && dram_rd_q.front().delay == 0) dram_rd_q.pop_front();
        for (auto &e : dram_rd_q) if (e.delay > 0) e.delay--;
        if (acc_dram_rd) {
            if (new_rd.delay > 0) new_rd.delay--;
            dram_rd_q.push_back(new_rd);
        }
        if (dram_wr_delay == 0) dram_wr_delay = -1;
        else if (dram_wr_delay > 0) dram_wr_delay--;
        if (acc_dram_wr) dram_wr_delay = 1;

        snoop_rsp = next_sr;
    }

    Line hart_read_req(int h, uint64_t la, uint8_t op, uint8_t *out_state = nullptr) {
        dut.l1d_rd_req_valid_i = (1u << h);
        dut.l1d_rd_req_addr_i[h] = la;
        dut.l1d_rd_req_tag_i[h] = 1;
        dut.l1d_rd_req_op_i[h] = op;
        for (int t = 0; t < 200; t++) {
            dut.eval();
            bool acc = ((dut.l1d_rd_req_ready_o >> h) & 1u) != 0;
            tick();
            if (acc) break;
        }
        dut.l1d_rd_req_valid_i = 0;

        for (int t = 0; t < 500; t++) {
            dut.eval();
            if ((dut.l1d_rd_rsp_valid_o >> h) & 1u) {
                uint8_t st = dut.l1d_rd_rsp_state_o[h];
                bool hd = ((dut.l1d_rd_rsp_has_data_o >> h) & 1u) != 0;
                Line d = hd ? unpack_line(dut.l1d_rd_rsp_data_o[h]) : l1d[h][la].data;
                l1d[h][la] = {st, (st == MESI_M), d};
                if (out_state) *out_state = st;
                tick();
                return d;
            }
            tick();
        }
        std::cerr << "[FAIL] hart_read_req timeout h=" << h << " la=0x" << std::hex << la << "\n";
        std::exit(1);
    }

    bool dma_req(bool write, uint64_t la, const Line &wdata, uint64_t wstrb, Line *out_rdata = nullptr) {
        dut.dma_req_valid_i = 1;
        dut.dma_req_write_i = write ? 1 : 0;
        dut.dma_req_addr_i = la;
        dut.dma_req_wstrb_i = wstrb;
        pack_line(dut.dma_req_wdata_i, wdata);
        for (int t = 0; t < 200; t++) {
            dut.eval();
            bool acc = dut.dma_req_ready_o != 0;
            tick();
            if (acc) break;
        }
        dut.dma_req_valid_i = 0;

        for (int t = 0; t < 500; t++) {
            dut.eval();
            if (dut.dma_rsp_valid_o) {
                bool err = dut.dma_rsp_error_o != 0;
                if (out_rdata) *out_rdata = unpack_line(dut.dma_rsp_rdata_o);
                tick();
                return err;
            }
            tick();
        }
        std::cerr << "[FAIL] dma_req timeout write=" << write << " la=0x" << std::hex << la << "\n";
        std::exit(1);
    }
};

#define CHECK(cond, msg) do { if (!(cond)) { std::cerr << "[FAIL] " << (msg) << "\n"; return 1; } } while (0)

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    CohMgrDmaHarness tb;

    // -------------------------------------------------------------------------
    // Test 1 (Rule 1 + Rule 3): L2 Miss + Partial wstrb DMA Write
    // -------------------------------------------------------------------------
    uint64_t la1 = DRAM_BASE_LINE + 0x10;
    Line orig1 = make_pattern(0x1111);
    Line w1    = make_pattern(0x2222);
    uint64_t strb1 = 0x0000FFFF00FF000FULL;
    tb.init_line(la1, orig1);
    tb.l1i_inval_log.clear();
    bool err = tb.dma_req(true, la1, w1, strb1);
    CHECK(!err, "Rule 1: partial DMA write on L2 miss returned error");
    Line exp1 = orig1;
    for (int b = 0; b < 64; b++) if ((strb1 >> b) & 1ULL) exp1[b] = w1[b];
    CHECK(!tb.l1i_inval_log.empty() && tb.l1i_inval_log.back() == la1, "Rule 3: missing l1i_inval on Rule 1 miss DMA WR");
    Line got1 = tb.hart_read_req(0, la1, COH_GETS);
    CHECK(got1 == exp1, "Rule 1: merged line mismatch after L2 miss partial DMA write");

    // -------------------------------------------------------------------------
    // Test 2 (Rule 2 + Rule 3): L2 Hit + DIR_M Dirty Owner + Partial wstrb -> MUST be SNOOP_GETM!
    // -------------------------------------------------------------------------
    uint64_t la2 = DRAM_BASE_LINE + 0x20;
    Line orig2 = make_pattern(0x3333);
    tb.init_line(la2, orig2);
    tb.hart_read_req(1, la2, COH_GETM);
    // Hart 1 modifies bytes 0..15 in L1D MESI_M (L2 still has stale orig2!)
    Line dirty2 = orig2;
    for (int b = 0; b < 16; b++) dirty2[b] = uint8_t(0xD0 + b);
    tb.l1d[1][la2].data  = dirty2;
    tb.l1d[1][la2].dirty = true;
    tb.l1d[1][la2].state = MESI_M;

    Line dma_w2{};
    dma_w2.fill(0x77);
    uint64_t strb2 = 0x00000000FFFF0000ULL; // overwrite bytes 16..31 ONLY; bytes 0..15 MUST stay dirty2!
    tb.snoop_log.clear();
    tb.l1i_inval_log.clear();
    err = tb.dma_req(true, la2, dma_w2, strb2);
    CHECK(!err, "Rule 2a: partial DMA write on DIR_M returned error");
    CHECK(tb.snoop_log.size() == 1 && tb.snoop_log[0].hart == 1 && tb.snoop_log[0].op == SNOOP_GETM,
          "Rule 2a VIOLATION: partial DMA write hitting DIR_M did not issue SNOOP_GETM to owner!");
    CHECK(tb.l1d[1].find(la2) == tb.l1d[1].end(), "Rule 2a: owner hart 1 not invalidated");
    CHECK(!tb.l1i_inval_log.empty() && tb.l1i_inval_log.back() == la2, "Rule 3: missing l1i_inval on Rule 2a DMA WR");
    Line exp2 = dirty2;
    for (int b = 16; b < 32; b++) exp2[b] = 0x77;
    Line got2 = tb.hart_read_req(2, la2, COH_GETS);
    CHECK(got2 == exp2, "Rule 2a: dirty CPU bytes 0..15 corrupted or DMA bytes 16..31 missing!");

    // -------------------------------------------------------------------------
    // Test 3 (Rule 2b + Rule 3): L2 Hit + DIR_M Owner + Full-Line wstrb -> SNOOP_INV allowed
    // -------------------------------------------------------------------------
    uint64_t la3 = DRAM_BASE_LINE + 0x30;
    tb.init_line(la3, make_pattern(0x4444));
    tb.hart_read_req(3, la3, COH_GETM);
    tb.l1d[3][la3].data.fill(0xAA);
    tb.l1d[3][la3].dirty = true;
    Line dma_w3 = make_pattern(0x5555);
    tb.snoop_log.clear();
    tb.l1i_inval_log.clear();
    err = tb.dma_req(true, la3, dma_w3, ~0ULL);
    CHECK(!err, "Rule 2b: full-line DMA write returned error");
    CHECK(tb.snoop_log.size() == 1 && tb.snoop_log[0].hart == 3 && tb.snoop_log[0].op == SNOOP_INV,
          "Rule 2b: full-line DMA write on DIR_M expected SNOOP_INV");
    CHECK(!tb.l1i_inval_log.empty() && tb.l1i_inval_log.back() == la3, "Rule 3: missing l1i_inval on Rule 2b DMA WR");
    Line got3 = tb.hart_read_req(0, la3, COH_GETS);
    CHECK(got3 == dma_w3, "Rule 2b: full-line DMA write data mismatch");

    // -------------------------------------------------------------------------
    // Test 4 (Rule 2c + Rule 3): L2 Hit + DIR_S (3 sharers) + Partial wstrb -> SNOOP_INV all 3
    // -------------------------------------------------------------------------
    uint64_t la4 = DRAM_BASE_LINE + 0x40;
    Line orig4 = make_pattern(0x6666);
    tb.init_line(la4, orig4);
    tb.hart_read_req(0, la4, COH_GETS);
    tb.hart_read_req(2, la4, COH_GETS);
    tb.hart_read_req(3, la4, COH_GETS);
    Line dma_w4{};
    dma_w4.fill(0x99);
    uint64_t strb4 = 0xFF000000000000FFULL;
    tb.snoop_log.clear();
    tb.l1i_inval_log.clear();
    err = tb.dma_req(true, la4, dma_w4, strb4);
    CHECK(!err, "Rule 2c: DIR_S DMA write returned error");
    CHECK(tb.snoop_log.size() == 3, "Rule 2c: did not snoop all 3 DIR_S sharers");
    for (const auto &sr : tb.snoop_log) CHECK(sr.op == SNOOP_INV, "Rule 2c: DIR_S snoop != SNOOP_INV");
    CHECK(!tb.l1i_inval_log.empty() && tb.l1i_inval_log.back() == la4, "Rule 3: missing l1i_inval on Rule 2c DMA WR");
    Line exp4 = orig4;
    for (int b = 0; b < 64; b++) if ((strb4 >> b) & 1ULL) exp4[b] = 0x99;
    Line got4 = tb.hart_read_req(1, la4, COH_GETS);
    CHECK(got4 == exp4, "Rule 2c: DIR_S merged data mismatch");

    // -------------------------------------------------------------------------
    // Test 5 (Rule 3 Fast Path): L2 Hit + DIR_I + Partial DMA WR -> asserts l1i_inval!
    // -------------------------------------------------------------------------
    uint64_t la5 = DRAM_BASE_LINE + 0x50;
    Line orig5 = make_pattern(0x7777);
    tb.init_line(la5, orig5);
    Line r5{};
    CHECK(!tb.dma_req(false, la5, Line{}, 0, &r5) && r5 == orig5, "DMA RD miss mismatch");
    // Now la5 is in L2 with DIR_I!
    tb.l1i_inval_log.clear();
    Line dma_w5{}; dma_w5.fill(0x5B);
    CHECK(!tb.dma_req(true, la5, dma_w5, 0x00FFULL), "Fast DIR_I DMA WR failed");
    CHECK(!tb.l1i_inval_log.empty() && tb.l1i_inval_log.back() == la5, "Rule 3: missing l1i_inval on fast DIR_I DMA WR");
    Line exp5 = orig5; for (int b = 0; b < 8; b++) exp5[b] = 0x5B;
    CHECK(!tb.dma_req(false, la5, Line{}, 0, &r5) && r5 == exp5, "Fast DIR_I DMA WR data mismatch");

    // -------------------------------------------------------------------------
    // Test 6 (DMA Read hitting DIR_M Dirty Owner -> SNOOP_GETS)
    // -------------------------------------------------------------------------
    uint64_t la6 = DRAM_BASE_LINE + 0x60;
    tb.init_line(la6, make_pattern(0x8888));
    tb.hart_read_req(2, la6, COH_GETM);
    Line dirty6 = make_pattern(0x9999);
    tb.l1d[2][la6].data = dirty6;
    tb.l1d[2][la6].dirty = true;
    tb.snoop_log.clear();
    Line got6{};
    CHECK(!tb.dma_req(false, la6, Line{}, 0, &got6), "DMA RD hitting DIR_M returned error");
    CHECK(tb.snoop_log.size() == 1 && tb.snoop_log[0].hart == 2 && tb.snoop_log[0].op == SNOOP_GETS,
          "DMA RD hitting DIR_M did not issue SNOOP_GETS");
    CHECK(got6 == dirty6, "DMA RD hitting DIR_M did not return dirty CPU line");
    CHECK(tb.l1d[2][la6].state == MESI_S && !tb.l1d[2][la6].dirty, "Owner not downgraded M->S after DMA RD");

    // -------------------------------------------------------------------------
    // Test 7 (Rule 4): Out-of-DRAM DMA Read & Write -> error=1, ZERO DRAM/snoop/L1I-inval
    // -------------------------------------------------------------------------
    uint64_t dram_before = tb.dram_req_count;
    tb.snoop_log.clear();
    tb.l1i_inval_log.clear();
    CHECK(tb.dma_req(false, 0x10000000ULL >> 6, Line{}, 0), "Rule 4: MMIO DMA RD did not return error");
    CHECK(tb.dma_req(true,  0x10001000ULL >> 6, dma_w5, ~0ULL), "Rule 4: MMIO DMA WR did not return error");
    CHECK(tb.dma_req(true,  0x90000000ULL >> 6, dma_w5, 0xFFULL), "Rule 4: Above-DRAM DMA WR did not return error");
    CHECK(tb.dram_req_count == dram_before, "Rule 4: OOB DMA triggered DRAM traffic");
    CHECK(tb.snoop_log.empty(), "Rule 4: OOB DMA triggered snoop traffic");
    CHECK(tb.l1i_inval_log.empty(), "Rule 4: OOB DMA triggered L1I invalidation");

    // -------------------------------------------------------------------------
    // Test 8: 5-Seed Randomized 4-Hart + DMA Coherent Contention Torture
    //         (12 hot lines sharing 1 set -> forces L2 dirty victim evictions + M/E/S/I + DMA R/W!)
    // -------------------------------------------------------------------------
    uint64_t total_ops = 0;
    for (int seed = 1; seed <= 5; seed++) {
        tb.reset();
        std::mt19937_64 rng(0xC0000000ULL + seed * 997);
        std::vector<uint64_t> addrs;
        for (int i = 0; i < 12; i++) {
            uint64_t la = DRAM_BASE_LINE + (uint64_t(i) << 9) + 3; // ALL map to L2 set 3!
            addrs.push_back(la);
            tb.init_line(la, make_pattern(seed * 100 + i));
        }

        for (int op_i = 0; op_i < 250; op_i++) {
            uint64_t la = addrs[rng() % addrs.size()];
            int kind = int(rng() % 5);
            if (kind == 0) {
                // Hart Load (GetS only on L1D miss; otherwise verify local L1D hit!)
                int h = int(rng() % NUM_HARTS);
                auto it = tb.l1d[h].find(la);
                if (it != tb.l1d[h].end() && it->second.state != MESI_I) {
                    CHECK(it->second.data == tb.golden[la], "Torture Hart L1D hit mismatch");
                } else {
                    Line got = tb.hart_read_req(h, la, COH_GETS);
                    CHECK(got == tb.golden[la], "Torture Hart GetS mismatch");
                }
            } else if (kind == 1) {
                // Hart Store (GetM on I, Upgrade on S, direct modify on E/M)
                int h = int(rng() % NUM_HARTS);
                auto it = tb.l1d[h].find(la);
                if (it == tb.l1d[h].end() || it->second.state == MESI_I) {
                    Line got = tb.hart_read_req(h, la, COH_GETM);
                    CHECK(got == tb.golden[la], "Torture Hart GetM mismatch");
                } else if (it->second.state == MESI_S) {
                    CHECK(it->second.data == tb.golden[la], "Torture Hart S-hit before Upgrade mismatch");
                    Line got = tb.hart_read_req(h, la, COH_UPGRADE);
                    CHECK(got == tb.golden[la], "Torture Hart Upgrade mismatch");
                } else {
                    CHECK(it->second.data == tb.golden[la], "Torture Hart E/M-hit mismatch");
                    it->second.state = MESI_M;
                }
                int b0 = int(rng() % 56);
                for (int k = 0; k < 8; k++) {
                    uint8_t v = uint8_t(rng() & 0xFF);
                    tb.l1d[h][la].data[b0 + k] = v;
                    tb.golden[la][b0 + k] = v;
                }
                tb.l1d[h][la].dirty = true;
            } else if (kind == 2) {
                // Coherent DMA Read
                Line got{};
                CHECK(!tb.dma_req(false, la, Line{}, 0, &got), "Torture DMA RD error");
                CHECK(got == tb.golden[la], "Torture DMA RD mismatch");
            } else if (kind == 3) {
                // Coherent DMA Partial Write
                Line wd = make_pattern(rng());
                uint64_t strb = (rng() & 1) ? ~0ULL : (rng() | 1ULL);
                tb.l1i_inval_log.clear();
                CHECK(!tb.dma_req(true, la, wd, strb), "Torture DMA WR error");
                CHECK(!tb.l1i_inval_log.empty() && tb.l1i_inval_log.back() == la, "Torture DMA WR missing L1I inval");
                for (int b = 0; b < 64; b++) if ((strb >> b) & 1ULL) tb.golden[la][b] = wd[b];
            } else {
                // Coherent DMA OOB rejection check
                CHECK(tb.dma_req(true, (0x10001000ULL >> 6) + (rng() & 7), Line{}, 0xFFULL), "Torture OOB error missing");
            }
            total_ops++;
        }
        // Final full readback verification of all 12 lines via DMA RD
        for (uint64_t la : addrs) {
            Line got{};
            CHECK(!tb.dma_req(false, la, Line{}, 0, &got), "Final verify DMA RD error");
            CHECK(got == tb.golden[la], "Final verify line mismatch");
        }
    }

    std::cout << "[PASS] fursoy_s2_coherence_mgr coherent DMA TB: Rules 1-4 + 5-seed torture ("
              << total_ops << " ops, 0 mismatches, cycles=" << tb.cycle << ")\n";
    return 0;
}
