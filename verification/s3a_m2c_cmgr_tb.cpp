#include <array>
#include <cstdint>
#include <cstdlib>
#include <deque>
#include <iostream>
#include <random>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vfursoy_s2_coherence_mgr.h"
#include "verilated.h"

namespace {

static constexpr int NH = 4;
static constexpr uint8_t MESI_I = 0, MESI_S = 1, MESI_E = 2, MESI_M = 3;
static constexpr uint8_t COH_GETS = 0, COH_GETM = 1, COH_UPGRADE = 2, COH_GETS_NC = 3;
static constexpr uint8_t SNOOP_GETS = 0, SNOOP_GETM = 1, SNOOP_INV = 2;

using Line512 = std::array<uint32_t, 16>;

static void write_wide512(VlWide<16> &dst, const Line512 &src) {
    for (int i = 0; i < 16; i++) dst[i] = src[i];
}
static Line512 read_wide512(const VlWide<16> &src) {
    Line512 out{};
    for (int i = 0; i < 16; i++) out[i] = src[i];
    return out;
}
static Line512 init_line(uint64_t addr) {
    Line512 d{};
    for (int i = 0; i < 16; i++) {
        d[i] = uint32_t(((addr * 0x9E3779B1ULL) ^ (uint64_t(i) * 0x10203041ULL)) & 0xFFFFFFFFULL);
    }
    return d;
}

struct L1Entry {
    uint8_t state = MESI_I;
    bool dirty = false;
    Line512 data{};
};

struct PendingDramRd {
    int ready_cyc;
    uint8_t mid;
    uint8_t tag;
    uint64_t addr;
};

struct PendingSnoop {
    int ready_cyc;
    uint64_t addr;
    uint8_t type;
};

struct PendingReq {
    bool active = false;
    int kind = 0; // 0=L1D_RD, 1=L1D_WR, 2=L1I_RD, 3=PTW_RD
    uint8_t op = 0;
    uint8_t tag = 0;
    uint64_t addr = 0;
    Line512 wdata{};
    bool accepted = false;
};

class CmgrHarness {
public:
    Vfursoy_s2_coherence_mgr dut;
    std::unordered_map<uint64_t, Line512> dram;
    std::unordered_map<uint64_t, Line512> arch_mem; // ground-truth latest committed line
    std::array<std::unordered_map<uint64_t, L1Entry>, NH> l1d;
    std::array<PendingReq, NH> req_l1d_rd{}, req_l1d_wr{}, req_l1i{}, req_ptw{};
    std::array<std::deque<PendingSnoop>, NH> snoop_q;
    std::deque<PendingDramRd> dram_rd_q;
    int dram_wr_busy_until = -1;
    uint64_t cycle = 0;
    uint64_t total_grants = 0;
    uint64_t total_putm = 0;
    uint64_t total_snoops = 0;
    uint64_t errors = 0;

    Line512 &get_dram(uint64_t addr) {
        auto it = dram.find(addr);
        if (it == dram.end()) {
            Line512 d = init_line(addr);
            dram[addr] = d;
            if (arch_mem.find(addr) == arch_mem.end()) arch_mem[addr] = d;
            return dram[addr];
        }
        return it->second;
    }

    Line512 &get_arch(uint64_t addr) {
        auto it = arch_mem.find(addr);
        if (it == arch_mem.end()) {
            Line512 d = init_line(addr);
            arch_mem[addr] = d;
            if (dram.find(addr) == dram.end()) dram[addr] = d;
            return arch_mem[addr];
        }
        return it->second;
    }

    void reset() {
        dram.clear();
        arch_mem.clear();
        for (int h = 0; h < NH; h++) {
            l1d[h].clear();
            req_l1d_rd[h] = {};
            req_l1d_wr[h] = {};
            req_l1i[h] = {};
            req_ptw[h] = {};
            snoop_q[h].clear();
        }
        dram_rd_q.clear();
        dram_wr_busy_until = -1;
        cycle = 0;

        dut.rst_i = 1;
        drive_inputs();
        for (int i = 0; i < 4; i++) {
            dut.clk_i = 0; dut.eval();
            dut.clk_i = 1; dut.eval();
        }
        dut.clk_i = 0;
        dut.rst_i = 0;
        dut.eval();
    }

    void drive_inputs() {
        uint8_t rd_v = 0, wr_v = 0, wr_d = 0, l1i_v = 0, ptw_v = 0;
        uint8_t snp_rdy = 0xF, snp_v = 0, snp_hd = 0, snp_wd = 0, snp_ack = 0;
        for (int h = 0; h < NH; h++) {
            uint8_t bit = uint8_t(1u << h);
            if (req_l1d_rd[h].active && !req_l1d_rd[h].accepted) rd_v |= bit;
            dut.l1d_rd_req_addr_i[h]  = req_l1d_rd[h].addr;
            dut.l1d_rd_req_tag_i[h]   = req_l1d_rd[h].tag;
            dut.l1d_rd_req_op_i[h]    = req_l1d_rd[h].op;

            if (req_l1d_wr[h].active && !req_l1d_wr[h].accepted) { wr_v |= bit; wr_d |= bit; }
            dut.l1d_wr_req_addr_i[h]  = req_l1d_wr[h].addr;
            write_wide512(dut.l1d_wr_req_data_i[h], req_l1d_wr[h].wdata);

            if (req_l1i[h].active && !req_l1i[h].accepted) l1i_v |= bit;
            dut.l1i_rd_req_addr_i[h]  = req_l1i[h].addr;
            dut.l1i_rd_req_tag_i[h]   = req_l1i[h].tag;

            if (req_ptw[h].active && !req_ptw[h].accepted) ptw_v |= bit;
            dut.ptw_rd_req_addr_i[h]  = req_ptw[h].addr;

            for (int i = 0; i < 16; i++) dut.snoop_rsp_data_i[h][i] = 0;

            if (!snoop_q[h].empty() && snoop_q[h].front().ready_cyc <= int(cycle)) {
                auto sp = snoop_q[h].front();
                snp_v |= bit;
                auto it = l1d[h].find(sp.addr);
                if (it != l1d[h].end() && it->second.state != MESI_I && it->second.dirty) {
                    snp_hd |= bit;
                    snp_wd |= bit;
                    write_wide512(dut.snoop_rsp_data_i[h], it->second.data);
                } else if (req_l1d_wr[h].active && req_l1d_wr[h].addr == sp.addr) {
                    // Dirty line sits in hart's WBB waiting for PutM completion: forward dirty WBB data on snoop!
                    snp_hd |= bit;
                    snp_wd |= bit;
                    write_wide512(dut.snoop_rsp_data_i[h], req_l1d_wr[h].wdata);
                } else {
                    snp_ack |= bit;
                }
            }
        }
        dut.l1d_rd_req_valid_i   = rd_v;
        dut.l1d_wr_req_valid_i   = wr_v;
        dut.l1d_wr_req_dirty_i   = wr_d;
        dut.l1i_rd_req_valid_i   = l1i_v;
        dut.ptw_rd_req_valid_i   = ptw_v;
        dut.snoop_req_ready_i    = snp_rdy;
        dut.snoop_rsp_valid_i    = snp_v;
        dut.snoop_rsp_has_data_i = snp_hd;
        dut.snoop_rsp_was_dirty_i = snp_wd;
        dut.snoop_rsp_ack_only_i = snp_ack;

        dut.dram_req_ready_i = 1;
        dut.dram_rd_rsp_valid_i = 0;
        dut.dram_rd_rsp_mid_i = 0;
        dut.dram_rd_rsp_tag_i = 0;
        dut.dram_rd_rsp_error_i = 0;
        for (int i = 0; i < 16; i++) dut.dram_rd_rsp_data_i[i] = 0;

        if (!dram_rd_q.empty() && dram_rd_q.front().ready_cyc <= int(cycle)) {
            auto dr = dram_rd_q.front();
            dut.dram_rd_rsp_valid_i = 1;
            dut.dram_rd_rsp_mid_i = dr.mid;
            dut.dram_rd_rsp_tag_i = dr.tag;
            write_wide512(dut.dram_rd_rsp_data_i, get_dram(dr.addr));
        }

        dut.dram_wr_rsp_valid_i = (dram_wr_busy_until >= 0 && int(cycle) >= dram_wr_busy_until) ? 1 : 0;
        dut.eval();
    }

    void check_swmr_all() {
        std::unordered_map<uint64_t, std::vector<std::pair<int, L1Entry>>> by_line;
        for (int h = 0; h < NH; h++) {
            for (const auto &kv : l1d[h]) {
                if (kv.second.state != MESI_I) by_line[kv.first].push_back({h, kv.second});
            }
        }
        for (const auto &kv : by_line) {
            int m = 0, e = 0, s = 0;
            for (const auto &p : kv.second) {
                if (p.second.state == MESI_M) m++;
                else if (p.second.state == MESI_E) e++;
                else if (p.second.state == MESI_S) s++;
            }
            if ((m + e) > 1 || ((m + e) == 1 && s > 0)) {
                errors++;
                if (errors <= 10) {
                    std::cerr << "[SWMR FAIL cyc=" << cycle << "] addr=0x" << std::hex << kv.first
                              << std::dec << " M=" << m << " E=" << e << " S=" << s << "\n";
                }
            }
        }
    }

    void step(std::mt19937_64 &rng) {
        drive_inputs();

        // Sample outputs BEFORE posedge clk_i
        bool dram_fire = dut.dram_req_valid_o && dut.dram_req_ready_i;
        bool dram_is_wr = dut.dram_req_write_o;
        uint64_t dram_addr = dut.dram_req_addr_o;
        uint8_t dram_mid = dut.dram_req_mid_o;
        uint8_t dram_tag = dut.dram_req_tag_o;
        Line512 dram_wdata = read_wide512(dut.dram_req_wdata_o);

        bool dram_rd_consumed = dut.dram_rd_rsp_valid_i && dut.dram_rd_rsp_ready_o;
        bool dram_wr_done = (dut.dram_wr_rsp_valid_i != 0);

        std::array<bool, NH> acc_rd{}, acc_wr{}, acc_i{}, acc_p{};
        std::array<bool, NH> rsp_rd{}, rsp_wr{}, rsp_i{}, rsp_p{};
        std::array<uint8_t, NH> rsp_rd_st{}, rsp_rd_hd{};
        std::array<Line512, NH> rsp_rd_d{}, rsp_i_d{}, rsp_p_d{};
        std::array<bool, NH> snp_req_fire{}, snp_rsp_fire{};
        std::array<uint64_t, NH> snp_addr{};
        std::array<uint8_t, NH> snp_type{};

        for (int h = 0; h < NH; h++) {
            auto b = [h](uint8_t m) -> bool { return ((m >> h) & 1u) != 0; };
            acc_rd[h] = b(dut.l1d_rd_req_valid_i) && b(dut.l1d_rd_req_ready_o);
            acc_wr[h] = b(dut.l1d_wr_req_valid_i) && b(dut.l1d_wr_req_ready_o);
            acc_i[h]  = b(dut.l1i_rd_req_valid_i) && b(dut.l1i_rd_req_ready_o);
            acc_p[h]  = b(dut.ptw_rd_req_valid_i) && b(dut.ptw_rd_req_ready_o);

            rsp_rd[h]    = b(dut.l1d_rd_rsp_valid_o);
            rsp_rd_st[h] = dut.l1d_rd_rsp_state_o[h];
            rsp_rd_hd[h] = b(dut.l1d_rd_rsp_has_data_o) ? 1 : 0;
            rsp_rd_d[h]  = read_wide512(dut.l1d_rd_rsp_data_o[h]);

            rsp_wr[h] = b(dut.l1d_wr_rsp_valid_o);
            rsp_i[h]  = b(dut.l1i_rd_rsp_valid_o);
            rsp_i_d[h] = read_wide512(dut.l1i_rd_rsp_data_o[h]);
            rsp_p[h]  = b(dut.ptw_rd_rsp_valid_o);
            rsp_p_d[h] = read_wide512(dut.ptw_rd_rsp_data_o[h]);

            snp_req_fire[h] = b(dut.snoop_req_valid_o) && b(dut.snoop_req_ready_i);
            snp_addr[h]     = dut.snoop_req_addr_o[h];
            snp_type[h]     = dut.snoop_req_type_o[h];
            snp_rsp_fire[h] = b(dut.snoop_rsp_valid_i) && b(dut.snoop_rsp_ready_o);
        }

        // Rising edge
        dut.clk_i = 1; dut.eval();
        dut.clk_i = 0; dut.eval();
        cycle++;

        // Process DRAM transactions
        if (dram_rd_consumed && !dram_rd_q.empty()) dram_rd_q.pop_front();
        if (dram_wr_done) dram_wr_busy_until = -1;
        if (dram_fire) {
            if (dram_is_wr) {
                dram[dram_addr] = dram_wdata;
                dram_wr_busy_until = int(cycle) + 1 + int(rng() % 3);
            } else {
                dram_rd_q.push_back({int(cycle) + 2 + int(rng() % 3), dram_mid, dram_tag, dram_addr});
            }
        }

        // Process snoops
        for (int h = 0; h < NH; h++) {
            if (snp_rsp_fire[h] && !snoop_q[h].empty()) {
                auto sp = snoop_q[h].front();
                snoop_q[h].pop_front();
                total_snoops++;
                auto it = l1d[h].find(sp.addr);
                if (it != l1d[h].end() && it->second.state != MESI_I) {
                    if (sp.type == SNOOP_GETS) {
                        it->second.state = MESI_S;
                        it->second.dirty = false;
                    } else {
                        l1d[h].erase(it);
                    }
                }
            }
            if (snp_req_fire[h]) {
                snoop_q[h].push_back({int(cycle) + 1 + int(rng() % 3), snp_addr[h], snp_type[h]});
            }
        }

        // Process request acceptances & responses
        for (int h = 0; h < NH; h++) {
            if (acc_rd[h]) req_l1d_rd[h].accepted = true;
            if (acc_wr[h]) req_l1d_wr[h].accepted = true;
            if (acc_i[h])  req_l1i[h].accepted = true;
            if (acc_p[h])  req_ptw[h].accepted = true;

            if (rsp_rd[h]) {
                if (!req_l1d_rd[h].active || !req_l1d_rd[h].accepted) {
                    errors++;
                    std::cerr << "[ERR] Unexpected L1D RD rsp hart=" << h << "\n";
                } else {
                    uint64_t a = req_l1d_rd[h].addr;
                    Line512 exp = get_arch(a);
                    Line512 got = rsp_rd_hd[h] ? rsp_rd_d[h] : l1d[h][a].data;
                    if (got != exp) {
                        errors++;
                        if (errors <= 10) {
                            std::cerr << "[DATA MISMATCH L1D_RD cyc=" << cycle << "] hart=" << h
                                      << " addr=0x" << std::hex << a
                                      << " got[0]=0x" << got[0] << " exp[0]=0x" << exp[0] << std::dec << "\n";
                        }
                    }
                    L1Entry e{};
                    e.state = rsp_rd_st[h];
                    e.dirty = false;
                    e.data  = got;
                    if (rsp_rd_st[h] == MESI_M) {
                        // Mutate word h to verify dirty propagation & coherence
                        e.dirty = true;
                        e.data[h] ^= uint32_t(cycle * 0x101 + h + 1);
                        arch_mem[a] = e.data;
                    }
                    l1d[h][a] = e;
                    req_l1d_rd[h].active = false;
                    total_grants++;
                }
            }
            if (rsp_wr[h]) {
                if (!req_l1d_wr[h].active || !req_l1d_wr[h].accepted) {
                    errors++;
                    std::cerr << "[ERR] Unexpected L1D WR rsp hart=" << h << "\n";
                } else {
                    req_l1d_wr[h].active = false;
                    total_putm++;
                }
            }
            if (rsp_i[h]) {
                if (!req_l1i[h].active || !req_l1i[h].accepted) {
                    errors++;
                } else {
                    uint64_t a = req_l1i[h].addr;
                    if (rsp_i_d[h] != get_arch(a)) {
                        errors++;
                        if (errors <= 10) std::cerr << "[DATA MISMATCH L1I cyc=" << cycle << "] hart=" << h << "\n";
                    }
                    req_l1i[h].active = false;
                    total_grants++;
                }
            }
            if (rsp_p[h]) {
                if (!req_ptw[h].active || !req_ptw[h].accepted) {
                    errors++;
                } else {
                    uint64_t a = req_ptw[h].addr;
                    if (rsp_p_d[h] != get_arch(a)) {
                        errors++;
                        if (errors <= 10) std::cerr << "[DATA MISMATCH PTW cyc=" << cycle << "] hart=" << h << "\n";
                    }
                    req_ptw[h].active = false;
                    total_grants++;
                }
            }
        }
        check_swmr_all();
    }

    bool all_idle() const {
        for (int h = 0; h < NH; h++) {
            if (req_l1d_rd[h].active || req_l1d_wr[h].active || req_l1i[h].active || req_ptw[h].active) return false;
            if (!snoop_q[h].empty()) return false;
        }
        return dram_rd_q.empty() && dram_wr_busy_until < 0;
    }
};

} // namespace

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    CmgrHarness h;

    // 5 random multi-hart torture seeds hitting dense same-set evictions, PutM, upgrades, L1I, PTW
    for (int seed = 1; seed <= 5; seed++) {
        h.reset();
        std::mt19937_64 rng(0xC04E0000ULL + seed * 7919ULL);

        // 14 distinct tags all mapping to ONLY 2 hot sets (set 5 and set 6) -> constant 8-way eviction + C2/DMSHR_GRANT contention!
        std::vector<uint64_t> addr_pool;
        for (uint64_t t = 1; t <= 14; t++) {
            addr_pool.push_back((t << 9) | 5ULL);
            addr_pool.push_back((t << 9) | 6ULL);
        }

        int issued = 0;
        const int target_ops = 1800;
        int guard = 0;
        while ((issued < target_ops || !h.all_idle()) && guard < 120000) {
            guard++;
            if (issued < target_ops) {
                for (int hart = 0; hart < NH; hart++) {
                    // Evict dirty line via PutM if L1D has > 4 lines
                    if (!h.req_l1d_wr[hart].active && !h.req_l1d_rd[hart].active && h.l1d[hart].size() > 4) {
                        auto it = h.l1d[hart].begin();
                        uint64_t ev_addr = it->first;
                        L1Entry ev = it->second;
                        h.l1d[hart].erase(it);
                        if (ev.dirty) {
                            h.req_l1d_wr[hart] = {true, 1, COH_GETM, 0, ev_addr, ev.data, false};
                            issued++;
                            continue;
                        }
                    }

                    if (!h.req_l1d_rd[hart].active && !h.req_l1d_wr[hart].active && (rng() % 100) < 45) {
                        uint64_t a = addr_pool[rng() % addr_pool.size()];
                        auto it = h.l1d[hart].find(a);
                        bool has_line = (it != h.l1d[hart].end() && it->second.state != MESI_I);
                        if (!has_line) {
                            uint8_t op = ((rng() % 100) < 55) ? COH_GETM : COH_GETS;
                            h.req_l1d_rd[hart] = {true, 0, op, uint8_t(rng() & 3), a, {}, false};
                            issued++;
                        } else if (it->second.state == MESI_S && (rng() % 100) < 60) {
                            h.req_l1d_rd[hart] = {true, 0, COH_UPGRADE, uint8_t(rng() & 3), a, {}, false};
                            issued++;
                        }
                    }
                    if (!h.req_l1i[hart].active && (rng() % 100) < 15) {
                        uint64_t a = addr_pool[rng() % addr_pool.size()];
                        h.req_l1i[hart] = {true, 2, COH_GETS_NC, uint8_t(rng() & 3), a, {}, false};
                        issued++;
                    }
                    if (!h.req_ptw[hart].active && (rng() % 100) < 15) {
                        uint64_t a = addr_pool[rng() % addr_pool.size()];
                        h.req_ptw[hart] = {true, 3, COH_GETS_NC, 0, a, {}, false};
                        issued++;
                    }
                }
            }
            h.step(rng);
            if (h.errors > 0) break;
        }
        if (!h.all_idle()) {
            h.errors++;
            std::cerr << "[TIMEOUT] seed=" << seed << " failed to drain!\n";
        }
        std::cout << "[SEED " << seed << "] cyc=" << h.cycle << " grants=" << h.total_grants
                  << " putm=" << h.total_putm << " snoops=" << h.total_snoops
                  << " errors=" << h.errors << "\n";
        if (h.errors > 0) break;
    }

    std::cout << "[SUMMARY] fursoy_s2_coherence_mgr grants=" << h.total_grants
              << " putm=" << h.total_putm << " snoops=" << h.total_snoops
              << " errors=" << h.errors << "\n";
    return (h.errors == 0) ? 0 : 1;
}
