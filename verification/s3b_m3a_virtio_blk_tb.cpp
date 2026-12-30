// Fursoy S3B-M3a Standalone Independent-Golden Unit & Stress Testbench for fursoy_s3_virtio_blk
// Tests: MMIO v2 register map/config/errors, GET_ID, FLUSH, aligned/unaligned/chained IN & OUT,
//        64B-crossing headers, used.ring[7] line-straddle & >64-entry wraparound,
//        out-of-DRAM & out-of-capacity IOERR, UNSUPP, InterruptStatus/ACK, mid-DMA Status=0 reset.

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <iostream>
#include <random>
#include <vector>

#include "Vfursoy_s3_virtio_blk.h"
#include "verilated.h"

static constexpr uint64_t VIRTIO_BASE = 0x10001000ULL;
static constexpr uint64_t DRAM_BASE   = 0x80000000ULL;
static constexpr uint64_t DRAM_SIZE   = 0x00100000ULL; // 1 MiB test backing in 256 MiB aperture
static constexpr uint64_t DISK_SECTORS = 64;

static constexpr uint16_t DESC_F_NEXT  = 1;
static constexpr uint16_t DESC_F_WRITE = 2;

static constexpr uint32_t BLK_T_IN     = 0;
static constexpr uint32_t BLK_T_OUT    = 1;
static constexpr uint32_t BLK_T_FLUSH  = 4;
static constexpr uint32_t BLK_T_GET_ID = 8;

static constexpr uint8_t  BLK_S_OK     = 0;
static constexpr uint8_t  BLK_S_IOERR  = 1;
static constexpr uint8_t  BLK_S_UNSUPP = 2;

struct PendingDma {
    int delay;
    bool write;
    bool error;
    uint32_t rdata[16];
};

struct PendingBlk {
    int delay;
    bool error;
    uint32_t rdata[16];
};

class VirtioBlkHarness {
public:
    Vfursoy_s3_virtio_blk dut;
    std::vector<uint8_t> dram;
    std::vector<uint8_t> disk;
    uint64_t cycle = 0;
    uint64_t flush_count = 0;
    uint64_t dma_rd_count = 0;
    uint64_t dma_wr_count = 0;
    uint64_t dma_oob_count = 0;
    std::mt19937_64 rng{0x533b3a01ULL};
    bool stress_backpressure = false;
    bool monitor_no_new_reqs = false;
    uint64_t spurious_dma_reqs = 0;
    uint64_t spurious_blk_reqs = 0;
    int fixed_dma_delay = 1;
    int fixed_blk_delay = 1;
    uint64_t last_dma_wr_addr = 0;
    bool last_cycle_dma_acc = false;
    bool last_cycle_blk_acc = false;
    bool last_cycle_dma_rsp = false;
    bool last_cycle_blk_rsp = false;

    std::deque<PendingDma> dma_q;
    std::deque<PendingBlk> blk_q;

    VirtioBlkHarness() : dram(DRAM_SIZE, 0), disk(DISK_SECTORS * 512, 0) {
        for (size_t i = 0; i < disk.size(); i++) {
            disk[i] = static_cast<uint8_t>((i * 37 + (i >> 9) * 13 + 0xA5) & 0xFF);
        }
        reset();
    }

    void reset() {
        dut.clk_i = 0;
        dut.rst_i = 1;
        dut.req_valid_i = 0;
        dut.req_store_i = 0;
        dut.req_addr_i = 0;
        dut.req_size_i = 2;
        dut.req_store_data_i = 0;
        dut.rsp_ready_i = 1;
        dut.dma_req_ready_i = 1;
        dut.dma_rsp_valid_i = 0;
        dut.dma_rsp_error_i = 0;
        std::memset(dut.dma_rsp_rdata_i, 0, sizeof(dut.dma_rsp_rdata_i));
        dut.blk_capacity_sectors_i = DISK_SECTORS;
        dut.blk_req_ready_i = 1;
        dut.blk_rsp_valid_i = 0;
        dut.blk_rsp_error_i = 0;
        std::memset(dut.blk_rsp_rdata_i, 0, sizeof(dut.blk_rsp_rdata_i));
        dma_q.clear();
        blk_q.clear();
        for (int i = 0; i < 4; i++) step_raw();
        dut.rst_i = 0;
        step_raw();
    }

    void step_raw() {
        dut.clk_i = 0;
        dut.eval();
        dut.clk_i = 1;
        dut.eval();
        cycle++;
    }

    void step() {
        // Decide ready signals before posedge
        bool dma_rdy = !stress_backpressure || ((rng() & 3) != 0);
        bool blk_rdy = !stress_backpressure || ((rng() & 3) != 0);
        dut.dma_req_ready_i = dma_rdy ? 1 : 0;
        dut.blk_req_ready_i = blk_rdy ? 1 : 0;

        // Drive responses scheduled for this cycle
        dut.dma_rsp_valid_i = 0;
        dut.dma_rsp_error_i = 0;
        std::memset(dut.dma_rsp_rdata_i, 0, sizeof(dut.dma_rsp_rdata_i));
        if (!dma_q.empty() && dma_q.front().delay == 0) {
            dut.dma_rsp_valid_i = 1;
            dut.dma_rsp_error_i = dma_q.front().error ? 1 : 0;
            std::memcpy(dut.dma_rsp_rdata_i, dma_q.front().rdata, 64);
        }

        dut.blk_rsp_valid_i = 0;
        dut.blk_rsp_error_i = 0;
        std::memset(dut.blk_rsp_rdata_i, 0, sizeof(dut.blk_rsp_rdata_i));
        if (!blk_q.empty() && blk_q.front().delay == 0) {
            dut.blk_rsp_valid_i = 1;
            dut.blk_rsp_error_i = blk_q.front().error ? 1 : 0;
            std::memcpy(dut.blk_rsp_rdata_i, blk_q.front().rdata, 64);
        }

        dut.clk_i = 0;
        dut.eval();

        // Sample accepted requests right before posedge
        bool acc_dma = dut.dma_req_valid_o && dut.dma_req_ready_i;
        bool acc_blk = dut.blk_req_valid_o && dut.blk_req_ready_i;
        last_cycle_dma_acc = acc_dma;
        last_cycle_blk_acc = acc_blk;
        last_cycle_dma_rsp = dut.dma_rsp_valid_i != 0;
        last_cycle_blk_rsp = dut.blk_rsp_valid_i != 0;
        if (monitor_no_new_reqs) {
            if (dut.dma_req_valid_o) spurious_dma_reqs++;
            if (dut.blk_req_valid_o) spurious_blk_reqs++;
        }

        PendingDma new_dma{};
        bool push_dma = false;
        if (acc_dma) {
            uint64_t byte_addr = uint64_t(dut.dma_req_addr_o) << 6;
            bool in_dram = (byte_addr >= DRAM_BASE) && (byte_addr + 64 <= DRAM_BASE + DRAM_SIZE);
            new_dma.delay = stress_backpressure ? int(1 + (rng() % 4)) : fixed_dma_delay;
            new_dma.write = dut.dma_req_write_o != 0;
            new_dma.error = !in_dram;
            std::memset(new_dma.rdata, 0, 64);
            if (!in_dram) {
                dma_oob_count++;
            } else if (new_dma.write) {
                dma_wr_count++;
                last_dma_wr_addr = byte_addr;
                uint64_t off = byte_addr - DRAM_BASE;
                uint64_t strb = dut.dma_req_wstrb_o;
                uint8_t wbytes[64];
                std::memcpy(wbytes, dut.dma_req_wdata_o, 64);
                for (int b = 0; b < 64; b++) {
                    if ((strb >> b) & 1ULL) dram[off + b] = wbytes[b];
                }
            } else {
                dma_rd_count++;
                uint64_t off = byte_addr - DRAM_BASE;
                std::memcpy(new_dma.rdata, &dram[off], 64);
            }
            push_dma = true;
        }

        PendingBlk new_blk{};
        bool push_blk = false;
        if (acc_blk) {
            new_blk.delay = stress_backpressure ? int(1 + (rng() % 4)) : fixed_blk_delay;
            new_blk.error = false;
            std::memset(new_blk.rdata, 0, 64);
            if (dut.blk_req_flush_o) {
                flush_count++;
            } else {
                uint64_t sec = dut.blk_req_sector_o;
                uint32_t beat = dut.blk_req_beat_o;
                if (sec >= DISK_SECTORS || beat >= 8) {
                    new_blk.error = true;
                } else {
                    uint64_t off = sec * 512 + beat * 64;
                    if (dut.blk_req_write_o) {
                        std::memcpy(&disk[off], dut.blk_req_wdata_o, 64);
                    } else {
                        std::memcpy(new_blk.rdata, &disk[off], 64);
                    }
                }
            }
            push_blk = true;
        }

        dut.clk_i = 1;
        dut.eval();
        cycle++;

        if (!dma_q.empty() && dma_q.front().delay == 0) dma_q.pop_front();
        if (!blk_q.empty() && blk_q.front().delay == 0) blk_q.pop_front();
        for (auto &e : dma_q) if (e.delay > 0) e.delay--;
        for (auto &e : blk_q) if (e.delay > 0) e.delay--;
        if (push_dma) {
            if (new_dma.delay > 0) new_dma.delay--;
            dma_q.push_back(new_dma);
        }
        if (push_blk) {
            if (new_blk.delay > 0) new_blk.delay--;
            blk_q.push_back(new_blk);
        }
    }

    uint64_t mmio_access(uint32_t off, bool store, uint8_t size, uint64_t wdata, bool expect_err = false) {
        uint64_t addr = VIRTIO_BASE + off;
        uint64_t lane_wdata = ((addr & 4) && size <= 2) ? (wdata << 32) : wdata;
        dut.req_valid_i = 1;
        dut.req_store_i = store ? 1 : 0;
        dut.req_addr_i = addr;
        dut.req_size_i = size;
        dut.req_store_data_i = lane_wdata;
        dut.rsp_ready_i = 1;

        for (int t = 0; t < 50; t++) {
            dut.eval();
            bool acc = dut.req_ready_o != 0;
            step();
            if (acc) break;
        }
        dut.req_valid_i = 0;

        for (int t = 0; t < 50; t++) {
            dut.eval();
            if (dut.rsp_valid_o) {
                bool err = dut.rsp_error_o != 0;
                uint64_t rdata = dut.rsp_data_o;
                step();
                if (err != expect_err) {
                    std::cerr << "[FAIL] MMIO off=0x" << std::hex << off
                              << " store=" << store << " size=" << int(size)
                              << " err=" << err << " expected=" << expect_err << "\n";
                    std::exit(1);
                }
                if (size == 2) return rdata & 0xFFFFFFFFULL;
                if (size == 1) return (rdata >> ((addr & 3) * 8)) & 0xFFFFULL;
                if (size == 0) return (rdata >> ((addr & 3) * 8)) & 0xFFULL;
                return rdata;
            }
            step();
        }
        std::cerr << "[FAIL] MMIO timeout off=0x" << std::hex << off << "\n";
        std::exit(1);
    }

    uint32_t mmio_rd32(uint32_t off) { return static_cast<uint32_t>(mmio_access(off, false, 2, 0)); }
    void mmio_wr32(uint32_t off, uint32_t val) { mmio_access(off, true, 2, val); }

    void dram_wr8(uint64_t pa, uint8_t v)  { dram[pa - DRAM_BASE] = v; }
    void dram_wr16(uint64_t pa, uint16_t v){ std::memcpy(&dram[pa - DRAM_BASE], &v, 2); }
    void dram_wr32(uint64_t pa, uint32_t v){ std::memcpy(&dram[pa - DRAM_BASE], &v, 4); }
    void dram_wr64(uint64_t pa, uint64_t v){ std::memcpy(&dram[pa - DRAM_BASE], &v, 8); }
    uint8_t  dram_rd8(uint64_t pa)  { return dram[pa - DRAM_BASE]; }
    uint16_t dram_rd16(uint64_t pa) { uint16_t v; std::memcpy(&v, &dram[pa - DRAM_BASE], 2); return v; }
    uint32_t dram_rd32(uint64_t pa) { uint32_t v; std::memcpy(&v, &dram[pa - DRAM_BASE], 4); return v; }

    struct Vq {
        uint64_t desc_pa;
        uint64_t avail_pa;
        uint64_t used_pa;
        uint32_t qsize;
        uint16_t avail_idx = 0;
        uint16_t seen_used = 0;
    };

    void init_device(Vq &vq, uint32_t qsize = 64) {
        vq.desc_pa  = DRAM_BASE + 0x001000;
        vq.avail_pa = DRAM_BASE + 0x002000;
        vq.used_pa  = DRAM_BASE + 0x003000;
        vq.qsize    = qsize;
        vq.avail_idx = 0;
        vq.seen_used = 0;
        std::memset(&dram[0x001000], 0, 0x3000);

        mmio_wr32(0x070, 0); // Reset
        for (int i = 0; i < 100 && mmio_rd32(0x070) != 0; i++) step();
        if (mmio_rd32(0x070) != 0) { std::cerr << "[FAIL] Reset status != 0\n"; std::exit(1); }

        mmio_wr32(0x070, 1); // ACKNOWLEDGE
        mmio_wr32(0x070, 3); // ACKNOWLEDGE | DRIVER
        mmio_wr32(0x014, 0);
        uint32_t f0 = mmio_rd32(0x010);
        mmio_wr32(0x014, 1);
        uint32_t f1 = mmio_rd32(0x010);
        if (f0 != 0x00000240u || f1 != 0x00000001u) {
            std::cerr << "[FAIL] Features mismatch f0=0x" << std::hex << f0 << " f1=0x" << f1 << "\n";
            std::exit(1);
        }
        mmio_wr32(0x024, 0); mmio_wr32(0x020, f0);
        mmio_wr32(0x024, 1); mmio_wr32(0x020, f1);
        mmio_wr32(0x070, 0x0B); // + FEATURES_OK
        mmio_wr32(0x030, 0);    // QueueSel = 0
        mmio_wr32(0x038, qsize);
        mmio_wr32(0x080, uint32_t(vq.desc_pa));
        mmio_wr32(0x084, uint32_t(vq.desc_pa >> 32));
        mmio_wr32(0x090, uint32_t(vq.avail_pa));
        mmio_wr32(0x094, uint32_t(vq.avail_pa >> 32));
        mmio_wr32(0x0A0, uint32_t(vq.used_pa));
        mmio_wr32(0x0A4, uint32_t(vq.used_pa >> 32));
        mmio_wr32(0x044, 1);    // QueueReady = 1
        mmio_wr32(0x070, 0x0F); // + DRIVER_OK
    }

    void write_desc(const Vq &vq, uint16_t idx, uint64_t addr, uint32_t len, uint16_t flags, uint16_t next) {
        uint64_t p = vq.desc_pa + uint64_t(idx) * 16;
        dram_wr64(p + 0, addr);
        dram_wr32(p + 8, len);
        dram_wr16(p + 12, flags);
        dram_wr16(p + 14, next);
    }

    struct DescSpec { uint64_t addr; uint32_t len; uint16_t flags; };

    void submit_and_wait(Vq &vq, const std::vector<DescSpec> &chain, uint32_t *out_used_len = nullptr) {
        uint16_t base = (vq.avail_idx * 4) % vq.qsize;
        for (size_t i = 0; i < chain.size(); i++) {
            uint16_t idx = (base + i) % vq.qsize;
            uint16_t nxt = (base + i + 1) % vq.qsize;
            uint16_t fl  = chain[i].flags;
            if (i + 1 < chain.size()) fl |= DESC_F_NEXT;
            write_desc(vq, idx, chain[i].addr, chain[i].len, fl, nxt);
        }
        uint16_t slot = vq.avail_idx % vq.qsize;
        dram_wr16(vq.avail_pa + 4 + slot * 2, base);
        vq.avail_idx++;
        dram_wr16(vq.avail_pa + 2, vq.avail_idx);
        mmio_wr32(0x050, 0); // QueueNotify

        int timeout = 100000;
        while (dram_rd16(vq.used_pa + 2) == vq.seen_used && timeout-- > 0) {
            step();
        }
        if (timeout <= 0) {
            std::cerr << "[FAIL] VirtIO request timed out! avail_idx=" << vq.avail_idx
                      << " used_idx=" << dram_rd16(vq.used_pa + 2) << "\n";
            std::exit(1);
        }
        uint16_t uslot = vq.seen_used % vq.qsize;
        uint32_t uid  = dram_rd32(vq.used_pa + 4 + uslot * 8);
        uint32_t ulen = dram_rd32(vq.used_pa + 4 + uslot * 8 + 4);
        if (uid != base) {
            std::cerr << "[FAIL] used.ring[" << uslot << "].id=" << uid << " expected=" << base << "\n";
            std::exit(1);
        }
        if (out_used_len) *out_used_len = ulen;
        vq.seen_used++;

        // Wait for DMA response to reach device and assert IRQ (1-4 cycles after DRAM write)
        for (int w = 0; w < 20 && !dut.irq_o; w++) step();
        if (!dut.irq_o || (mmio_rd32(0x060) & 1u) == 0) {
            std::cerr << "[FAIL] IRQ not asserted after used ring update\n";
            std::exit(1);
        }
        mmio_wr32(0x064, 1); // InterruptACK
        if (dut.irq_o || mmio_rd32(0x060) != 0) {
            std::cerr << "[FAIL] IRQ not cleared after InterruptACK\n";
            std::exit(1);
        }
    }
};

#define CHECK(cond, msg) do { if (!(cond)) { std::cerr << "[FAIL] " << (msg) << "\n"; return 1; } } while (0)

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    VirtioBlkHarness tb;

    // 1. MMIO v2 Identity, Config Space (8/16/32/64-bit), and Illegal Access Errors
    CHECK(tb.mmio_rd32(0x000) == 0x74726976u, "MagicValue != 0x74726976");
    CHECK(tb.mmio_rd32(0x004) == 2u,          "Version != 2");
    CHECK(tb.mmio_rd32(0x008) == 2u,          "DeviceID != 2");
    CHECK(tb.mmio_rd32(0x00C) == 0x46555253u, "VendorID != FURS");
    CHECK(tb.mmio_rd32(0x034) == 64u,         "QueueNumMax != 64");
    CHECK(tb.mmio_rd32(0x0FC) == 0u,          "ConfigGeneration != 0");
    CHECK(tb.mmio_access(0x100, false, 3, 0) == DISK_SECTORS, "64-bit capacity mismatch");
    CHECK(tb.mmio_access(0x100, false, 0, 0) == (DISK_SECTORS & 0xFF), "8-bit capacity mismatch");
    CHECK(tb.mmio_rd32(0x114) == 512u,        "blk_size != 512");
    CHECK(tb.mmio_rd32(0x10C) == 16u,         "seg_max != 16");
    tb.mmio_access(0x000, false, 0, 0, true); // 8-bit read of ctrl reg -> error
    tb.mmio_access(0x100, true,  2, 0, true); // write to RO config space -> error

    VirtioBlkHarness::Vq vq;
    tb.init_device(vq, 64);

    // 2. GET_ID (unaligned buffer + 64B-crossing header at +0x38!)
    uint64_t hdr_pa = DRAM_BASE + 0x010038; // crosses 64B line boundary!
    uint64_t id_pa  = DRAM_BASE + 0x010103; // unaligned +3!
    uint64_t st_pa  = DRAM_BASE + 0x01021F; // odd byte!
    tb.dram_wr32(hdr_pa + 0, BLK_T_GET_ID);
    tb.dram_wr32(hdr_pa + 4, 0);
    tb.dram_wr64(hdr_pa + 8, 0);
    std::memset(&tb.dram[0x010100], 0xEE, 32);
    tb.dram_wr8(st_pa, 0xFF);
    uint32_t ulen = 0;
    tb.submit_and_wait(vq, {{hdr_pa, 16, 0}, {id_pa, 20, DESC_F_WRITE}, {st_pa, 1, DESC_F_WRITE}}, &ulen);
    CHECK(tb.dram_rd8(st_pa) == BLK_S_OK, "GET_ID status != OK");
    CHECK(ulen == 21u, "GET_ID used_len != 21");
    CHECK(tb.dram_rd8(id_pa - 1) == 0xEE && tb.dram_rd8(id_pa + 20) == 0xEE, "GET_ID clobbered neighbor bytes");
    CHECK(std::memcmp(&tb.dram[id_pa - DRAM_BASE], "fursoy-vblk0\0\0\0\0\0\0\0\0", 20) == 0, "GET_ID payload mismatch");

    // 3. Aligned Multi-Sector IN (2 sectors = 1024B)
    uint64_t buf_in = DRAM_BASE + 0x020000;
    tb.dram_wr32(hdr_pa + 0, BLK_T_IN);
    tb.dram_wr64(hdr_pa + 8, 5); // sector 5 & 6
    tb.dram_wr8(st_pa, 0xFF);
    tb.submit_and_wait(vq, {{hdr_pa, 16, 0}, {buf_in, 1024, DESC_F_WRITE}, {st_pa, 1, DESC_F_WRITE}}, &ulen);
    CHECK(tb.dram_rd8(st_pa) == BLK_S_OK, "Aligned IN status != OK");
    CHECK(ulen == 1025u, "Aligned IN used_len != 1025");
    CHECK(std::memcmp(&tb.dram[buf_in - DRAM_BASE], &tb.disk[5 * 512], 1024) == 0, "Aligned IN data mismatch");

    // 4. Unaligned Multi-Descriptor Chained OUT (13B + 500B + 511B = 1024B across 3 descriptors!) -> sector 10 & 11
    std::vector<uint8_t> expected_out(1024);
    for (int i = 0; i < 1024; i++) expected_out[i] = uint8_t((i * 73 + 0x5A) & 0xFF);
    uint64_t o1 = DRAM_BASE + 0x021005;
    uint64_t o2 = DRAM_BASE + 0x02203B;
    uint64_t o3 = DRAM_BASE + 0x023001;
    std::memcpy(&tb.dram[o1 - DRAM_BASE], &expected_out[0],   13);
    std::memcpy(&tb.dram[o2 - DRAM_BASE], &expected_out[13],  500);
    std::memcpy(&tb.dram[o3 - DRAM_BASE], &expected_out[513], 511);
    tb.dram_wr32(hdr_pa + 0, BLK_T_OUT);
    tb.dram_wr64(hdr_pa + 8, 10);
    tb.dram_wr8(st_pa, 0xFF);
    tb.submit_and_wait(vq, {
        {hdr_pa, 16, 0},
        {o1, 13, 0},
        {o2, 500, 0},
        {o3, 511, 0},
        {st_pa, 1, DESC_F_WRITE}
    }, &ulen);
    CHECK(tb.dram_rd8(st_pa) == BLK_S_OK, "Chained unaligned OUT status != OK");
    CHECK(ulen == 1u, "OUT used_len != 1");
    CHECK(std::memcmp(&tb.disk[10 * 512], expected_out.data(), 1024) == 0, "Chained unaligned OUT disk mismatch");

    // 5. Unaligned Multi-Descriptor Chained IN (17B + 495B + 512B = 1024B) reading back sectors 10 & 11 with canary guards
    uint64_t i1 = DRAM_BASE + 0x025007;
    uint64_t i2 = DRAM_BASE + 0x02603D;
    uint64_t i3 = DRAM_BASE + 0x027003;
    std::memset(&tb.dram[0x025000], 0xCC, 0x3000);
    tb.dram_wr32(hdr_pa + 0, BLK_T_IN);
    tb.dram_wr64(hdr_pa + 8, 10);
    tb.dram_wr8(st_pa, 0xFF);
    tb.submit_and_wait(vq, {
        {hdr_pa, 16, 0},
        {i1, 17, DESC_F_WRITE},
        {i2, 495, DESC_F_WRITE},
        {i3, 512, DESC_F_WRITE},
        {st_pa, 1, DESC_F_WRITE}
    }, &ulen);
    CHECK(tb.dram_rd8(st_pa) == BLK_S_OK, "Chained unaligned IN status != OK");
    CHECK(ulen == 1025u, "Chained unaligned IN used_len != 1025");
    CHECK(std::memcmp(&tb.dram[i1 - DRAM_BASE], &expected_out[0],   17) == 0, "i1 mismatch");
    CHECK(std::memcmp(&tb.dram[i2 - DRAM_BASE], &expected_out[17],  495) == 0, "i2 mismatch");
    CHECK(std::memcmp(&tb.dram[i3 - DRAM_BASE], &expected_out[512], 512) == 0, "i3 mismatch");
    CHECK(tb.dram_rd8(i1 - 1) == 0xCC && tb.dram_rd8(i1 + 17) == 0xCC, "i1 canary clobbered");
    CHECK(tb.dram_rd8(i2 - 1) == 0xCC && tb.dram_rd8(i2 + 495) == 0xCC, "i2 canary clobbered");
    CHECK(tb.dram_rd8(i3 - 1) == 0xCC && tb.dram_rd8(i3 + 512) == 0xCC, "i3 canary clobbered");

    // 6. FLUSH
    uint64_t fl_before = tb.flush_count;
    tb.dram_wr32(hdr_pa + 0, BLK_T_FLUSH);
    tb.dram_wr64(hdr_pa + 8, 0);
    tb.dram_wr8(st_pa, 0xFF);
    tb.submit_and_wait(vq, {{hdr_pa, 16, 0}, {st_pa, 1, DESC_F_WRITE}}, &ulen);
    CHECK(tb.dram_rd8(st_pa) == BLK_S_OK, "FLUSH status != OK");
    CHECK(tb.flush_count == fl_before + 1, "FLUSH did not pulse blk_req_flush_o");

    // 7. Error Cases: Out-of-DRAM (MMIO 0x10000000), Out-of-Capacity Sector, Non-512B Length, Unsupported Type
    uint64_t oob_before = tb.dma_oob_count;
    tb.dram_wr32(hdr_pa + 0, BLK_T_IN);
    tb.dram_wr64(hdr_pa + 8, 0);
    tb.dram_wr8(st_pa, 0xFF);
    tb.submit_and_wait(vq, {{hdr_pa, 16, 0}, {0x10000000ULL, 512, DESC_F_WRITE}, {st_pa, 1, DESC_F_WRITE}});
    CHECK(tb.dram_rd8(st_pa) == BLK_S_IOERR, "Out-of-DRAM buffer did not return IOERR");
    CHECK(tb.dma_oob_count == oob_before, "Controller issued OOB DMA despite DRAM bounds guard");

    tb.dram_wr32(hdr_pa + 0, BLK_T_IN);
    tb.dram_wr64(hdr_pa + 8, DISK_SECTORS + 3);
    tb.dram_wr8(st_pa, 0xFF);
    tb.submit_and_wait(vq, {{hdr_pa, 16, 0}, {buf_in, 512, DESC_F_WRITE}, {st_pa, 1, DESC_F_WRITE}});
    CHECK(tb.dram_rd8(st_pa) == BLK_S_IOERR, "Out-of-capacity sector did not return IOERR");

    tb.dram_wr32(hdr_pa + 0, BLK_T_IN);
    tb.dram_wr64(hdr_pa + 8, 0);
    tb.dram_wr8(st_pa, 0xFF);
    tb.submit_and_wait(vq, {{hdr_pa, 16, 0}, {buf_in, 100, DESC_F_WRITE}, {st_pa, 1, DESC_F_WRITE}});
    CHECK(tb.dram_rd8(st_pa) == BLK_S_IOERR, "Partial-sector IN did not return IOERR");

    tb.dram_wr32(hdr_pa + 0, 99u);
    tb.dram_wr64(hdr_pa + 8, 0);
    tb.dram_wr8(st_pa, 0xFF);
    tb.submit_and_wait(vq, {{hdr_pa, 16, 0}, {st_pa, 1, DESC_F_WRITE}});
    CHECK(tb.dram_rd8(st_pa) == BLK_S_UNSUPP, "Unknown opcode did not return UNSUPP");

    // 8. Queue Wraparound Past 64 Requests (80 reqs under random DMA/blk backpressure, hitting used.ring[7,15,23,...] straddles!)
    tb.stress_backpressure = true;
    for (int iter = 0; iter < 80; iter++) {
        uint64_t sec = (iter * 7) % DISK_SECTORS;
        bool is_out = (iter & 1) != 0;
        uint64_t bpa = DRAM_BASE + 0x040000 + ((iter * 19) & 0x3F); // varying alignments 0..63
        if (is_out) {
            for (int k = 0; k < 512; k++) tb.dram[bpa - DRAM_BASE + k] = uint8_t((iter * 31 + k) & 0xFF);
        }
        tb.dram_wr32(hdr_pa + 0, is_out ? BLK_T_OUT : BLK_T_IN);
        tb.dram_wr64(hdr_pa + 8, sec);
        tb.dram_wr8(st_pa, 0xFF);
        tb.submit_and_wait(vq, {
            {hdr_pa, 16, 0},
            {bpa, 512, uint16_t(is_out ? 0 : DESC_F_WRITE)},
            {st_pa, 1, DESC_F_WRITE}
        });
        CHECK(tb.dram_rd8(st_pa) == BLK_S_OK, "Wraparound request status != OK");
        CHECK(std::memcmp(&tb.dram[bpa - DRAM_BASE], &tb.disk[sec * 512], 512) == 0, "Wraparound data mismatch");
    }

    // 9. Mid-DMA Status=0 Reset Drain & Re-Initialization Recovery
    tb.dram_wr32(hdr_pa + 0, BLK_T_IN);
    tb.dram_wr64(hdr_pa + 8, 0);
    tb.dram_wr8(st_pa, 0xFF);
    uint16_t base = (vq.avail_idx * 4) % vq.qsize;
    tb.write_desc(vq, base, hdr_pa, 16, DESC_F_NEXT, (base + 1) % vq.qsize);
    tb.write_desc(vq, (base + 1) % vq.qsize, buf_in, 512, DESC_F_NEXT | DESC_F_WRITE, (base + 2) % vq.qsize);
    tb.write_desc(vq, (base + 2) % vq.qsize, st_pa, 1, DESC_F_WRITE, 0);
    tb.dram_wr16(vq.avail_pa + 4 + (vq.avail_idx % vq.qsize) * 2, base);
    vq.avail_idx++;
    tb.dram_wr16(vq.avail_pa + 2, vq.avail_idx);
    tb.mmio_wr32(0x050, 0);
    for (int k = 0; k < 15; k++) tb.step(); // let it enter mid-DMA
    tb.mmio_wr32(0x070, 0);                 // Status = 0 reset mid-flight!
    int drain_wait = 0;
    while (tb.mmio_rd32(0x070) != 0 && drain_wait++ < 200) tb.step();
    CHECK(tb.mmio_rd32(0x070) == 0, "Mid-DMA Status=0 reset did not drain to Status=0");
    // Re-init and verify clean recovery
    tb.stress_backpressure = false;
    tb.init_device(vq, 64);
    tb.dram_wr32(hdr_pa + 0, BLK_T_IN);
    tb.dram_wr64(hdr_pa + 8, 10);
    tb.dram_wr8(st_pa, 0xFF);
    tb.submit_and_wait(vq, {{hdr_pa, 16, 0}, {buf_in, 512, DESC_F_WRITE}, {st_pa, 1, DESC_F_WRITE}});
    CHECK(tb.dram_rd8(st_pa) == BLK_S_OK, "Post-reset IN failed");
    CHECK(std::memcmp(&tb.dram[buf_in - DRAM_BASE], &tb.disk[10 * 512], 512) == 0, "Post-reset IN data mismatch");

    // Helper for optional --repro mode (prints all adversarial failures without early exit)
    bool repro_mode = false;
    for (int a = 1; a < argc; a++) {
        if (std::strcmp(argv[a], "--repro") == 0) repro_mode = true;
    }
    int adv_failures = 0;
    auto adv_check = [&](bool cond, const char *msg) {
        if (!cond) {
            std::cerr << "[ADV-FAIL] " << msg << "\n";
            adv_failures++;
            if (!repro_mode) std::exit(1);
        }
    };

    // =========================================================================
    // 10. [P3-1] Saturating Selector Tests (DeviceFeaturesSel >= 4, QueueSel >= 16)
    // =========================================================================
    tb.mmio_wr32(0x014, 4); // would wrap to 0 without saturation!
    adv_check(tb.mmio_rd32(0x010) == 0u, "[P3-1] DeviceFeaturesSel=4 wrapped to non-zero DeviceFeatures");
    tb.mmio_wr32(0x014, 0x10000001u);
    adv_check(tb.mmio_rd32(0x010) == 0u, "[P3-1] DeviceFeaturesSel=0x10000001 wrapped to non-zero DeviceFeatures");
    tb.mmio_wr32(0x030, 16); // would wrap to 0 without saturation!
    adv_check(tb.mmio_rd32(0x034) == 0u, "[P3-1] QueueSel=16 wrapped to QueueNumMax!=0");
    adv_check(tb.mmio_rd32(0x044) == 0u, "[P3-1] QueueSel=16 wrapped to QueueReady!=0");
    tb.mmio_wr32(0x030, 0);
    tb.mmio_wr32(0x014, 0);

    // =========================================================================
    // 11. [P1-2] ST_RD_DESC Guard: OOB cur_desc_idx, Cyclic Chain, and OOB Desc Table
    // =========================================================================
    // 11a. OOB next index (cur_desc_idx = 99 >= 64)
    {
        tb.init_device(vq, 64);
        tb.dram_wr32(hdr_pa + 0, BLK_T_FLUSH);
        tb.dram_wr64(hdr_pa + 8, 0);
        // desc[0] is valid header with NEXT=1 -> next=99 (OOB!)
        tb.write_desc(vq, 0, hdr_pa, 16, DESC_F_NEXT, 99);
        tb.dram_wr16(vq.avail_pa + 4, 0);
        vq.avail_idx = 1;
        tb.dram_wr16(vq.avail_pa + 2, 1);
        uint64_t rd_before = tb.dma_rd_count;
        uint64_t oob_b = tb.dma_oob_count;
        tb.mmio_wr32(0x050, 0);
        int tmo = 2000;
        while (tb.dram_rd16(vq.used_pa + 2) == 0 && tmo-- > 0) tb.step();
        for (int w = 0; w < 20 && !tb.dut.irq_o; w++) tb.step();
        // Exact expected DMA reads: avail.idx(1) + avail.ring(1) + desc[0](1) + hdr(2 lines, since hdr_pa=+0x38) = 5 reads.
        // An unguarded ST_RD_DESC for idx=99 would issue a 6th unauthorized DMA read AND leave an orphaned response in dma_q!
        uint64_t rd_delta = tb.dma_rd_count - rd_before;
        adv_check(tmo > 0, "[P1-2a] OOB next descriptor timed out");
        adv_check(rd_delta == 5, "[P1-2a] ST_RD_DESC issued unauthorized DMA read on OOB cur_desc_idx=99");
        adv_check(tb.dma_q.empty(), "[P1-2a] Orphaned DMA response left in dma_q after OOB cur_desc_idx");
        adv_check(tb.dma_oob_count == oob_b, "[P1-2a] OOB DMA issued on OOB cur_desc_idx");
        if (tb.dut.irq_o) tb.mmio_wr32(0x064, 1);
    }

    // 11b. Cyclic descriptor chain (desc[0] -> desc[1] -> desc[2] -> desc[1] ... hits chain_cnt == 64!)
    {
        tb.init_device(vq, 16); // queue_num = 16 -> hits cycle after 16 descriptors
        tb.dram_wr32(hdr_pa + 0, BLK_T_FLUSH);
        tb.dram_wr64(hdr_pa + 8, 0);
        tb.write_desc(vq, 0, hdr_pa, 16, DESC_F_NEXT, 1);
        tb.write_desc(vq, 1, buf_in, 0,  DESC_F_NEXT, 2);
        tb.write_desc(vq, 2, buf_in, 0,  DESC_F_NEXT, 1); // cycle 1 <-> 2!
        tb.dram_wr16(vq.avail_pa + 4, 0);
        vq.avail_idx = 1;
        tb.dram_wr16(vq.avail_pa + 2, 1);
        uint64_t rd_before = tb.dma_rd_count;
        tb.mmio_wr32(0x050, 0);
        int tmo = 5000;
        while (tb.dram_rd16(vq.used_pa + 2) == 0 && tmo-- > 0) tb.step();
        for (int w = 0; w < 20 && !tb.dut.irq_o; w++) tb.step();
        // Expected DMA reads: avail.idx(1) + avail.ring(1) + 16 descs(16) + hdr(2 lines) = 20 reads (NOT 21!).
        uint64_t rd_delta = tb.dma_rd_count - rd_before;
        adv_check(tmo > 0, "[P1-2b] Cyclic descriptor chain timed out");
        adv_check(rd_delta == 20, "[P1-2b] ST_RD_DESC issued unauthorized 17th DMA read when chain_cnt==queue_num");
        adv_check(tb.dma_q.empty(), "[P1-2b] Orphaned DMA response left in dma_q after cyclic chain");
        if (tb.dut.irq_o) tb.mmio_wr32(0x064, 1);
    }

    // 11c. Out-of-DRAM descriptor table base (q_desc = 0x10000000)
    {
        tb.init_device(vq, 64);
        // Reprogram q_desc to MMIO address 0x10000000 while keeping avail/used in DRAM
        tb.mmio_wr32(0x044, 0);
        tb.mmio_wr32(0x080, 0x10000000u);
        tb.mmio_wr32(0x084, 0u);
        tb.mmio_wr32(0x044, 1);
        tb.dram_wr16(vq.avail_pa + 4, 0);
        tb.dram_wr16(vq.avail_pa + 2, 1);
        uint64_t oob_b = tb.dma_oob_count;
        tb.mmio_wr32(0x050, 0);
        int tmo = 2000;
        while (tb.dram_rd16(vq.used_pa + 2) == 0 && tmo-- > 0) tb.step();
        for (int w = 0; w < 20 && !tb.dut.irq_o; w++) tb.step();
        adv_check(tmo > 0, "[P1-2c] Out-of-DRAM desc table timed out");
        adv_check(tb.dma_oob_count == oob_b, "[P1-2c] ST_RD_DESC issued OOB DMA read to 0x10000000");
        adv_check(tb.dma_q.empty(), "[P1-2c] Orphaned DMA response left in dma_q after OOB desc table");
        if (tb.dut.irq_o) tb.mmio_wr32(0x064, 1);
    }

    // =========================================================================
    // 12. [P1-1] Same-Cycle InterruptACK vs Request #2 Completion Race
    // =========================================================================
    {
        tb.init_device(vq, 64);
        tb.fixed_dma_delay = 2;
        tb.fixed_blk_delay = 2;
        // Enqueue 2 back-to-back FLUSH requests simultaneously (avail_idx = 2)
        uint64_t hdr1 = DRAM_BASE + 0x011000;
        uint64_t hdr2 = DRAM_BASE + 0x011040;
        uint64_t st1  = DRAM_BASE + 0x011100;
        uint64_t st2  = DRAM_BASE + 0x011140;
        tb.dram_wr32(hdr1 + 0, BLK_T_FLUSH); tb.dram_wr64(hdr1 + 8, 0); tb.dram_wr8(st1, 0xFF);
        tb.dram_wr32(hdr2 + 0, BLK_T_FLUSH); tb.dram_wr64(hdr2 + 8, 0); tb.dram_wr8(st2, 0xFF);
        tb.write_desc(vq, 0, hdr1, 16, DESC_F_NEXT, 1);
        tb.write_desc(vq, 1, st1,  1,  DESC_F_WRITE, 0);
        tb.write_desc(vq, 2, hdr2, 16, DESC_F_NEXT, 3);
        tb.write_desc(vq, 3, st2,  1,  DESC_F_WRITE, 0);
        tb.dram_wr16(vq.avail_pa + 4, 0);
        tb.dram_wr16(vq.avail_pa + 6, 2);
        tb.dram_wr16(vq.avail_pa + 2, 2);
        tb.mmio_wr32(0x050, 0);

        // Wait for Req 1 completion (used.idx == 1 && irq_o == 1), WITHOUT acking yet!
        int tmo = 2000;
        while ((tb.dram_rd16(vq.used_pa + 2) < 1 || !tb.dut.irq_o) && tmo-- > 0) tb.step();
        adv_check(tmo > 0, "[P1-1] Req 1 did not complete");

        // Now wait until Req 2 writes used.idx (dram_rd16(used_pa+2) transitions 1 -> 2),
        // which happens on the cycle its DMA write is accepted; its dma_rsp_valid_i will
        // arrive on the cycle when dma_q.front().delay == 0!
        tmo = 2000;
        while (tb.dram_rd16(vq.used_pa + 2) < 2 && tmo-- > 0) tb.step();
        adv_check(tmo > 0, "[P1-1] Req 2 used.idx write not observed");

        // Advance until the EXACT cycle where Req 2's used.idx dma_rsp_valid_i is about to fire
        while (!tb.dma_q.empty() && tb.dma_q.front().delay > 0) tb.step();
        adv_check(!tb.dma_q.empty() && tb.dma_q.front().delay == 0, "[P1-1] Missed Req 2 used.idx dma_rsp cycle");

        // Issue MMIO InterruptACK = 1 on THIS EXACT CYCLE!
        tb.dut.req_valid_i = 1;
        tb.dut.req_store_i = 1;
        tb.dut.req_addr_i  = VIRTIO_BASE + 0x064;
        tb.dut.req_size_i  = 2;
        tb.dut.req_store_data_i = (1ULL << 32); // offset 0x064 has addr[2]==1!
        tb.dut.rsp_ready_i = 1;
        tb.step(); // posedge with BOTH dma_rsp_valid_i==1 (Req 2 complete) AND InterruptACK==1!
        tb.dut.req_valid_i = 0;
        tb.step(); // drain MMIO response

        adv_check(tb.dut.irq_o == 1, "[P1-1] LOST COMPLETION IRQ: same-cycle InterruptACK clobbered Req 2 irq_used_q!");
        adv_check((tb.mmio_rd32(0x060) & 1u) == 1u, "[P1-1] InterruptStatus[0] cleared despite same-cycle Req 2 completion!");
        tb.mmio_wr32(0x064, 1);
        adv_check(tb.dut.irq_o == 0, "[P1-1] IRQ did not clear on follow-up InterruptACK");
        tb.fixed_dma_delay = 1;
        tb.fixed_blk_delay = 1;
    }

    // =========================================================================
    // 13. [P0-1] Exhaustive Cycle-Sweep Status=0 Reset Race on IN and OUT
    // =========================================================================
    {
        int hit_dma_acc = 0, hit_blk_acc = 0, hit_dma_rsp = 0, hit_blk_rsp = 0;
        int total_sweeps = 0;
        for (int is_out = 0; is_out <= 1; is_out++) {
            for (int delay_cyc = 0; delay_cyc <= 140; delay_cyc++) {
                tb.reset();
                tb.stress_backpressure = false;
                tb.fixed_dma_delay = 2;
                tb.fixed_blk_delay = 2;
                tb.init_device(vq, 64);

                uint64_t bpa = DRAM_BASE + 0x030000;
                for (int k = 0; k < 512; k++) tb.dram[bpa - DRAM_BASE + k] = uint8_t((0x33 + k) & 0xFF);
                tb.dram_wr32(hdr_pa + 0, is_out ? BLK_T_OUT : BLK_T_IN);
                tb.dram_wr64(hdr_pa + 8, 7);
                tb.dram_wr8(st_pa, 0xFF);
                tb.write_desc(vq, 0, hdr_pa, 16, DESC_F_NEXT, 1);
                tb.write_desc(vq, 1, bpa, 512, uint16_t(DESC_F_NEXT | (is_out ? 0 : DESC_F_WRITE)), 2);
                tb.write_desc(vq, 2, st_pa, 1, DESC_F_WRITE, 0);
                tb.dram_wr16(vq.avail_pa + 4, 0);
                tb.dram_wr16(vq.avail_pa + 2, 1);
                tb.mmio_wr32(0x050, 0);

                for (int c = 0; c < delay_cyc; c++) tb.step();

                // Issue Status = 0 write on this exact cycle!
                tb.dut.req_valid_i = 1;
                tb.dut.req_store_i = 1;
                tb.dut.req_addr_i  = VIRTIO_BASE + 0x070;
                tb.dut.req_size_i  = 2;
                tb.dut.req_store_data_i = 0;
                tb.dut.rsp_ready_i = 1;
                tb.step();
                tb.dut.req_valid_i = 0;

                if (tb.last_cycle_dma_acc) hit_dma_acc++;
                if (tb.last_cycle_blk_acc) hit_blk_acc++;
                if (tb.last_cycle_dma_rsp) hit_dma_rsp++;
                if (tb.last_cycle_blk_rsp) hit_blk_rsp++;

                // Immediately snapshot DRAM & disk after Status=0 cycle AND enable strict zero-new-req monitor!
                std::vector<uint8_t> dram_snap = tb.dram;
                std::vector<uint8_t> disk_snap = tb.disk;
                tb.spurious_dma_reqs = 0;
                tb.spurious_blk_reqs = 0;
                tb.monitor_no_new_reqs = true;

                // Drain MMIO write response and wait for Status == 0
                tb.step();
                int dw = 0;
                while (tb.mmio_rd32(0x070) != 0 && dw++ < 40) tb.step();
                // Extra 10 idle cycles to ensure no delayed phantom requests
                for (int e = 0; e < 10; e++) tb.step();
                tb.monitor_no_new_reqs = false;

                bool ok_sweep = (tb.mmio_rd32(0x070) == 0) &&
                                (tb.spurious_dma_reqs == 0) &&
                                (tb.spurious_blk_reqs == 0) &&
                                tb.dma_q.empty() && tb.blk_q.empty() &&
                                (tb.dram == dram_snap) && (tb.disk == disk_snap);
                if (!ok_sweep) {
                    std::cerr << "[ADV-FAIL] [P0-1] Status=0 sweep failed is_out=" << is_out
                              << " delay_cyc=" << delay_cyc
                              << " status=" << tb.mmio_rd32(0x070)
                              << " spur_dma=" << tb.spurious_dma_reqs
                              << " spur_blk=" << tb.spurious_blk_reqs
                              << " dma_q=" << tb.dma_q.size()
                              << " blk_q=" << tb.blk_q.size()
                              << " dram_eq=" << (tb.dram == dram_snap)
                              << " disk_eq=" << (tb.disk == disk_snap)
                              << " (at_reset: dma_acc=" << tb.last_cycle_dma_acc
                              << " blk_acc=" << tb.last_cycle_blk_acc
                              << " dma_rsp=" << tb.last_cycle_dma_rsp
                              << " blk_rsp=" << tb.last_cycle_blk_rsp << ")\n";
                    adv_failures++;
                    if (!repro_mode) std::exit(1);
                    break; // stop sweep for this direction in repro mode
                }

                // Every 20th offset (and offset 0), also prove clean post-reset follow-up IN request!
                if ((delay_cyc % 20) == 0) {
                    tb.init_device(vq, 64);
                    tb.dram_wr32(hdr_pa + 0, BLK_T_IN);
                    tb.dram_wr64(hdr_pa + 8, 5);
                    tb.dram_wr8(st_pa, 0xFF);
                    tb.submit_and_wait(vq, {{hdr_pa, 16, 0}, {buf_in, 512, DESC_F_WRITE}, {st_pa, 1, DESC_F_WRITE}});
                    adv_check(tb.dram_rd8(st_pa) == BLK_S_OK &&
                              std::memcmp(&tb.dram[buf_in - DRAM_BASE], &tb.disk[5 * 512], 512) == 0,
                              "[P0-1] Post-reset follow-up IN failed");
                }
                total_sweeps++;
            }
        }
        adv_check(hit_dma_acc > 0 && hit_blk_acc > 0 && hit_dma_rsp > 0 && hit_blk_rsp > 0,
                  "[P0-1] Sweep did not hit all 4 coincidence events (dma_acc/blk_acc/dma_rsp/blk_rsp)");
        std::cout << "[INFO] [P0-1] Status=0 cycle sweep covered " << total_sweeps
                  << " offsets (coincidences hit: dma_acc=" << hit_dma_acc
                  << " blk_acc=" << hit_blk_acc
                  << " dma_rsp=" << hit_dma_rsp
                  << " blk_rsp=" << hit_blk_rsp << ")\n";
    }

    // =========================================================================
    // 14. Issue #34: Exhaustive 0..200-Cycle Mid-Write QueueReady=0 Stop/Restart
    //     Sweep + QueueReady=0 During dev_reset_pend_q==1 Guard
    // =========================================================================
    {
        int total_qready_sweeps = 0;
        for (int delay_cyc = 0; delay_cyc <= 200; delay_cyc++) {
            tb.reset();
            tb.stress_backpressure = false;
            tb.fixed_dma_delay = 2;
            tb.fixed_blk_delay = 2;
            tb.init_device(vq, 64);

            // Prepare 2-sector BLK_T_OUT write (1024B) to sectors 12..13
            uint64_t bpa = DRAM_BASE + 0x032000;
            for (int k = 0; k < 1024; k++) tb.dram[bpa - DRAM_BASE + k] = uint8_t((0xA1 + k * 7 + delay_cyc) & 0xFF);
            tb.dram_wr32(hdr_pa + 0, BLK_T_OUT);
            tb.dram_wr32(hdr_pa + 4, 0);
            tb.dram_wr64(hdr_pa + 8, 12);
            tb.dram_wr8(st_pa, 0xFF);
            tb.write_desc(vq, 0, hdr_pa, 16, DESC_F_NEXT, 1);
            tb.write_desc(vq, 1, bpa, 1024, DESC_F_NEXT, 2);
            tb.write_desc(vq, 2, st_pa, 1, DESC_F_WRITE, 0);
            tb.dram_wr16(vq.avail_pa + 4, 0);
            tb.dram_wr16(vq.avail_pa + 2, 1);
            tb.mmio_wr32(0x050, 0);

            for (int c = 0; c < delay_cyc; c++) tb.step();

            // Write QueueReady = 0 (0x044) mid-flight, then read back QueueReady!
            tb.mmio_wr32(0x044, 0);
            uint32_t qr_rb = tb.mmio_rd32(0x044);

            // Immediately after QueueReady=0 completes (and readback returns 0), zero new
            // DMA/blk requests and zero disk/DRAM mutations may occur!
            std::vector<uint8_t> dram_snap = tb.dram;
            std::vector<uint8_t> disk_snap = tb.disk;
            tb.spurious_dma_reqs = 0;
            tb.spurious_blk_reqs = 0;
            tb.monitor_no_new_reqs = true;
            for (int e = 0; e < 24; e++) tb.step();
            tb.monitor_no_new_reqs = false;

            bool stop_ok = (qr_rb == 0u) &&
                           (tb.spurious_dma_reqs == 0) &&
                           (tb.spurious_blk_reqs == 0) &&
                           tb.dma_q.empty() && tb.blk_q.empty() &&
                           (tb.dram == dram_snap) && (tb.disk == disk_snap);
            if (!stop_ok) {
                std::cerr << "[ADV-FAIL] [Issue #34] QueueReady=0 stop failed at delay_cyc=" << delay_cyc
                          << " qr_rb=" << qr_rb
                          << " spur_dma=" << tb.spurious_dma_reqs
                          << " spur_blk=" << tb.spurious_blk_reqs
                          << " dma_q=" << tb.dma_q.size()
                          << " blk_q=" << tb.blk_q.size()
                          << " dram_eq=" << (tb.dram == dram_snap)
                          << " disk_eq=" << (tb.disk == disk_snap) << "\n";
                adv_failures++;
                if (!repro_mode) std::exit(1);
                break;
            }

            // Re-enable QueueReady = 1 without full device reset, reset ring indices to 0,
            // and submit a clean follow-up request!
            tb.mmio_wr32(0x064, 3); // clear any prior IRQ
            tb.dram_wr16(vq.avail_pa + 2, 0);
            tb.dram_wr16(vq.used_pa + 2, 0);
            vq.avail_idx = 0;
            vq.seen_used = 0;
            tb.mmio_wr32(0x044, 1);
            CHECK(tb.mmio_rd32(0x044) == 1u, "[Issue #34] QueueReady readback != 1 after restart");

            if ((delay_cyc % 10) == 0) {
                // Follow-up IN read of sector 5
                tb.dram_wr32(hdr_pa + 0, BLK_T_IN);
                tb.dram_wr64(hdr_pa + 8, 5);
                tb.dram_wr8(st_pa, 0xFF);
                tb.submit_and_wait(vq, {{hdr_pa, 16, 0}, {buf_in, 512, DESC_F_WRITE}, {st_pa, 1, DESC_F_WRITE}});
                adv_check(tb.dram_rd8(st_pa) == BLK_S_OK &&
                          std::memcmp(&tb.dram[buf_in - DRAM_BASE], &tb.disk[5 * 512], 512) == 0,
                          "[Issue #34] Post-restart IN request failed");
            } else if ((delay_cyc % 10) == 5) {
                // Follow-up OUT write to sector 15 (check exact single write, no corruption!)
                std::vector<uint8_t> sec15(512);
                for (int k = 0; k < 512; k++) sec15[k] = uint8_t((0x5D + k * 3 + delay_cyc) & 0xFF);
                std::memcpy(&tb.dram[bpa - DRAM_BASE], sec15.data(), 512);
                tb.dram_wr32(hdr_pa + 0, BLK_T_OUT);
                tb.dram_wr64(hdr_pa + 8, 15);
                tb.dram_wr8(st_pa, 0xFF);
                tb.submit_and_wait(vq, {{hdr_pa, 16, 0}, {bpa, 512, 0}, {st_pa, 1, DESC_F_WRITE}});
                adv_check(tb.dram_rd8(st_pa) == BLK_S_OK &&
                          std::memcmp(&tb.disk[15 * 512], sec15.data(), 512) == 0,
                          "[Issue #34] Post-restart OUT request failed");
            }
            total_qready_sweeps++;
        }

        // 14b. QueueReady=0 while dev_reset_pend_q == 1 MUST NOT corrupt pending reset drain!
        tb.reset();
        tb.stress_backpressure = false;
        tb.fixed_dma_delay = 6;
        tb.fixed_blk_delay = 6;
        tb.init_device(vq, 64);
        tb.dram_wr32(hdr_pa + 0, BLK_T_IN);
        tb.dram_wr64(hdr_pa + 8, 5);
        tb.dram_wr8(st_pa, 0xFF);
        tb.write_desc(vq, 0, hdr_pa, 16, DESC_F_NEXT, 1);
        tb.write_desc(vq, 1, buf_in, 512, uint16_t(DESC_F_NEXT | DESC_F_WRITE), 2);
        tb.write_desc(vq, 2, st_pa, 1, DESC_F_WRITE, 0);
        tb.dram_wr16(vq.avail_pa + 4, 0);
        tb.dram_wr16(vq.avail_pa + 2, 1);
        tb.mmio_wr32(0x050, 0);
        // Step until DMA is in flight (3 cycles)
        for (int c = 0; c < 3; c++) tb.step();
        // Trigger Status=0 reset -> sets dev_reset_pend_q=1 (status reads 0x80 while draining)
        tb.mmio_wr32(0x070, 0);
        // Immediately write QueueReady=0 while dev_reset_pend_q==1!
        tb.mmio_wr32(0x044, 0);
        int dw = 0;
        while (tb.mmio_rd32(0x070) != 0 && dw++ < 40) tb.step();
        adv_check(tb.mmio_rd32(0x070) == 0u && tb.dma_q.empty() && tb.blk_q.empty(),
                  "[Issue #34b] QueueReady=0 during dev_reset_pend_q==1 broke reset drain");
        tb.fixed_dma_delay = 1;
        tb.fixed_blk_delay = 1;
        tb.init_device(vq, 64);
        tb.dram_wr32(hdr_pa + 0, BLK_T_IN);
        tb.dram_wr64(hdr_pa + 8, 5);
        tb.dram_wr8(st_pa, 0xFF);
        tb.submit_and_wait(vq, {{hdr_pa, 16, 0}, {buf_in, 512, DESC_F_WRITE}, {st_pa, 1, DESC_F_WRITE}});
        adv_check(tb.dram_rd8(st_pa) == BLK_S_OK &&
                  std::memcmp(&tb.dram[buf_in - DRAM_BASE], &tb.disk[5 * 512], 512) == 0,
                  "[Issue #34b] Post-reset follow-up IN failed after QueueReady=0 during reset");

        std::cout << "[INFO] [Issue #34] QueueReady=0 sweep covered " << total_qready_sweeps
                  << "/201 offsets + QueueReady=0-during-dev_reset_pend_q PASS\n";
    }

    if (adv_failures > 0) {
        std::cerr << "[FAIL] Adversarial suite recorded " << adv_failures << " failure(s)\n";
        return 1;
    }

    std::cout << "[PASS] fursoy_s3_virtio_blk standalone TB: 0 mismatches | cycles=" << tb.cycle
              << " | dma_rd=" << tb.dma_rd_count << " | dma_wr=" << tb.dma_wr_count
              << " | flushes=" << tb.flush_count << " | dma_oob=" << tb.dma_oob_count << "\n";
    return 0;
}
