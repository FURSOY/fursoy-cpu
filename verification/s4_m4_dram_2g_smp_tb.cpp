// =============================================================================
// Fursoy S4-M4 2 GiB SMP + Sv39 + Zicbom + Svpbmt + VirtIO-blk DMA Testbench
// =============================================================================
// Drives fursoy_s2_soc instantiated with -GDRAM_SIZE=64'h80000000 (2 GiB) using:
//   - Lazy-allocated OS mmap(MAP_PRIVATE | MAP_ANONYMOUS) 2 GiB backing RAM
//     (zero physical RSS for untouched pages!).
//   - 100%-cycle S2SwmrScoreboard<2> (0 SWMR/meta/inclusion/data violations).
//   - Direct backing-DRAM oracle hooks above 1.5 GiB (0xF000_0000..0xF000_00C0)
//     and at top-of-DRAM (0xFFFF_FFC0).
//   - Strict #27 lockstep bus-assertion: ZERO dram_req_valid_o allowed outside
//     [0x8000_0000 .. 0xFFFF_FFFF].
//   - Live VirtIO-blk disk model (64 sectors) proving DMA > 1.5 GiB & top page.
// =============================================================================

#include <array>
#include <cstdint>
#include <cstring>
#include <deque>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <sys/mman.h>
#include <vector>

#include "Vfursoy_s2_soc.h"
#include "verilated.h"
#include "s2_swmr_scoreboard.h"

#ifndef NUM_HARTS
#define NUM_HARTS 2
#endif

static constexpr uint64_t RAM_BASE = 0x80000000ULL;
static constexpr uint64_t RAM_SIZE = 0x80000000ULL; // 2 GiB
static constexpr uint64_t DISK_SECTORS = 64ULL;
static constexpr uint64_t DISK_BYTES = DISK_SECTORS * 512ULL;

// Backing-DRAM oracle physical addresses (> 1.5 GiB and top 64B line of 2 GiB)
static constexpr uint64_t ORACLE_CLEAN_PA = 0xF0000000ULL;
static constexpr uint64_t ORACLE_FLUSH_PA = 0xF0000040ULL;
static constexpr uint64_t ORACLE_INVAL_PA = 0xF0000080ULL;
static constexpr uint64_t ORACLE_NC_PA    = 0xF00000C0ULL;
static constexpr uint64_t ORACLE_TOP_PA   = 0xFFFFFFC0ULL;

struct DRAMRdInFlight {
    uint64_t line_addr;
    uint8_t hart;
    uint8_t mid;
    uint8_t tag;
    uint64_t ready_cycle;
};

struct DRAMWrInFlight {
    uint8_t hart;
    uint64_t ready_cycle;
};

struct BlkRspInFlight {
    uint64_t ready_cycle;
    bool error;
    std::array<uint8_t, 64> data;
};

static uint64_t get64(const std::vector<uint8_t> &b, size_t o) {
    uint64_t v = 0;
    for (int i = 0; i < 8; i++) v |= uint64_t(b[o + i]) << (8 * i);
    return v;
}
static uint32_t get32(const std::vector<uint8_t> &b, size_t o) { return uint32_t(get64(b, o) & 0xffffffff); }
static uint16_t get16(const std::vector<uint8_t> &b, size_t o) { return uint16_t(b[o] | (uint16_t(b[o + 1]) << 8)); }

static void load_elf(const char *path, uint8_t *ram) {
    std::ifstream f(path, std::ios::binary);
    if (!f) throw std::runtime_error(std::string("Cannot open ELF: ") + path);
    std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), {});
    if (b.size() < 64 || get32(b, 0) != 0x464c457f || b[4] != 2 || b[5] != 1 || get16(b, 18) != 243) {
        throw std::runtime_error(std::string("Invalid RISC-V ELF64: ") + path);
    }
    uint64_t phoff = get64(b, 32);
    uint16_t entsz = get16(b, 54), count = get16(b, 56);
    for (unsigned i = 0; i < count; i++) {
        size_t o = phoff + i * entsz;
        if (get32(b, o) != 1) continue;
        uint64_t fileoff = get64(b, o + 8);
        uint64_t paddr   = get64(b, o + 24);
        uint64_t filesz  = get64(b, o + 32);
        uint64_t memsz   = get64(b, o + 40);
        if (paddr < RAM_BASE || memsz > RAM_SIZE || paddr - RAM_BASE > RAM_SIZE - memsz || fileoff + filesz > b.size()) {
            throw std::runtime_error("ELF segment outside 2 GiB RAM bounds");
        }
        std::memcpy(ram + (paddr - RAM_BASE), &b[fileoff], filesz);
    }
}

static uint64_t read_ram64(const uint8_t *ram, uint64_t pa) {
    uint64_t v = 0;
    std::memcpy(&v, ram + (pa - RAM_BASE), 8);
    return v;
}

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    if (argc < 2) {
        std::cerr << "Usage: " << argv[0] << " <elf_path> [max_cycles]\n";
        return 1;
    }
    const char *elf_path = argv[1];
    uint64_t max_cycles = (argc >= 3) ? std::stoull(argv[2], nullptr, 0) : 600000ULL;

    void *ram_map = mmap(nullptr, RAM_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (ram_map == MAP_FAILED) {
        std::cerr << "FATAL: mmap 2 GiB anonymous RAM failed\n";
        return 2;
    }
    uint8_t *ram = static_cast<uint8_t *>(ram_map);

    std::vector<uint8_t> disk(DISK_BYTES, 0);
    for (uint64_t i = 0; i < DISK_BYTES; i++) {
        disk[i] = uint8_t((i * 131ULL + 0x5AULL) & 0xFFULL);
    }
    load_elf(elf_path, ram);

    Vfursoy_s2_soc dut;
    S2SwmrScoreboard<NUM_HARTS> sb;
    sb.bind(dut.rootp);

    dut.clk_i = 0;
    dut.rst_i = 1;
    dut.frontend_en_i = 1;
    dut.irq_sources_i = 0;
    dut.irq_external_i = 0;
    dut.uart_rx_valid_i = 0;
    dut.uart_rx_data_i = 0;
    dut.dram_req_ready_i = 1;
    dut.dram_rd_rsp_valid_i = 0;
    dut.dram_rd_rsp_hart_i = 0;
    dut.dram_rd_rsp_mid_i = 0;
    dut.dram_rd_rsp_tag_i = 0;
    dut.dram_rd_rsp_error_i = 0;
    std::memset((void *)&dut.dram_rd_rsp_data_i, 0, 64);
    dut.dram_wr_rsp_valid_i = 0;
    dut.dram_wr_rsp_hart_i = 0;
    dut.blk_capacity_sectors_i = DISK_SECTORS;
    dut.blk_req_ready_i = 1;
    dut.blk_rsp_valid_i = 0;
    dut.blk_rsp_error_i = 0;
    std::memset((void *)&dut.blk_rsp_rdata_i, 0, 64);

    for (int i = 0; i < 16; i++) {
        dut.clk_i = 0; dut.eval();
        dut.clk_i = 1; dut.eval();
    }
    dut.rst_i = 0;

    std::deque<DRAMRdInFlight> rd_q;
    std::deque<DRAMWrInFlight> wr_q;
    std::deque<BlkRspInFlight> blk_q;

    uint64_t cycles = 0;
    uint64_t blk_rd_beats = 0, blk_wr_beats = 0;
    uint64_t oob_dram_bus_leaks = 0;
    uint64_t high_dram_txns = 0; // DRAM transactions >= 0x9000_0000
    uint64_t top_line_txns = 0;  // DRAM transactions at 0xFFFF_FFC0
    bool sb_ok = true;
    bool seen_all_pass = false;
    bool seen_fail = false;
    bool oracle_clean_ok = false;
    bool oracle_flush_ok = false;
    bool oracle_inval_ok = false;
    bool oracle_nc_ok = false;
    bool oracle_top_ok = false;

    std::string uart_line;
    std::string uart_all;

    while (cycles < max_cycles && !Verilated::gotFinish()) {
        // Drive responses BEFORE posedge
        bool drive_rd = !rd_q.empty() && rd_q.front().ready_cycle <= cycles;
        dut.dram_rd_rsp_valid_i = drive_rd ? 1 : 0;
        if (drive_rd) {
            const auto &r = rd_q.front();
            dut.dram_rd_rsp_hart_i = r.hart;
            dut.dram_rd_rsp_mid_i  = r.mid;
            dut.dram_rd_rsp_tag_i  = r.tag;
            uint64_t pa = r.line_addr << 6;
            if (pa >= RAM_BASE && pa + 64 <= RAM_BASE + RAM_SIZE) {
                dut.dram_rd_rsp_error_i = 0;
                std::memcpy((void *)&dut.dram_rd_rsp_data_i, ram + (pa - RAM_BASE), 64);
            } else {
                dut.dram_rd_rsp_error_i = 1;
                std::memset((void *)&dut.dram_rd_rsp_data_i, 0, 64);
            }
        } else {
            dut.dram_rd_rsp_error_i = 0;
        }

        bool drive_wr = !wr_q.empty() && wr_q.front().ready_cycle <= cycles;
        dut.dram_wr_rsp_valid_i = drive_wr ? 1 : 0;
        dut.dram_wr_rsp_hart_i  = drive_wr ? wr_q.front().hart : 0;

        bool drive_blk = !blk_q.empty() && blk_q.front().ready_cycle <= cycles;
        dut.blk_rsp_valid_i = drive_blk ? 1 : 0;
        dut.blk_rsp_error_i = drive_blk ? (blk_q.front().error ? 1 : 0) : 0;
        if (drive_blk) {
            std::memcpy((void *)&dut.blk_rsp_rdata_i, blk_q.front().data.data(), 64);
        }

        dut.clk_i = 0;
        dut.eval();

        // Sample outgoing requests right before posedge
        bool acc_dram_req = dut.dram_req_valid_o && dut.dram_req_ready_i;
        bool dram_is_wr   = dut.dram_req_write_o;
        uint64_t dram_la  = dut.dram_req_addr_o;
        uint8_t dram_hart = dut.dram_req_hart_o;
        uint8_t dram_mid  = dut.dram_req_mid_o;
        uint8_t dram_tag  = dut.dram_req_tag_o;
        std::array<uint8_t, 64> dram_wdata{};
        if (acc_dram_req && dram_is_wr) {
            std::memcpy(dram_wdata.data(), (const void *)&dut.dram_req_wdata_o, 64);
        }
        bool acc_rd_rsp = drive_rd && dut.dram_rd_rsp_ready_o;

        bool acc_blk = dut.blk_req_valid_o && dut.blk_req_ready_i;
        bool blk_wr  = dut.blk_req_write_o;
        bool blk_fl  = dut.blk_req_flush_o;
        uint64_t blk_sec  = dut.blk_req_sector_o;
        uint8_t  blk_beat = dut.blk_req_beat_o;
        std::array<uint8_t, 64> blk_wdata{};
        if (acc_blk && blk_wr) {
            std::memcpy(blk_wdata.data(), (const void *)&dut.blk_req_wdata_o, 64);
        }

        // Posedge
        dut.clk_i = 1;
        dut.eval();
        cycles++;

        if (!sb.check_cycle(cycles)) {
            sb_ok = false;
            break;
        }

        if (acc_rd_rsp) rd_q.pop_front();
        if (drive_wr)   wr_q.pop_front();
        if (drive_blk)  blk_q.pop_front();

        if (acc_dram_req) {
            uint64_t pa = dram_la << 6;
            if (pa < RAM_BASE || pa + 64 > RAM_BASE + RAM_SIZE) {
                oob_dram_bus_leaks++;
                std::cerr << "[FAIL] OOB DRAM bus request leaked at PA=0x" << std::hex << pa << std::dec << "\n";
            } else {
                if (pa >= 0x90000000ULL) high_dram_txns++;
                if (pa == ORACLE_TOP_PA) top_line_txns++;
            }
            if (dram_is_wr) {
                if (pa >= RAM_BASE && pa + 64 <= RAM_BASE + RAM_SIZE) {
                    std::memcpy(ram + (pa - RAM_BASE), dram_wdata.data(), 64);
                }
                wr_q.push_back({dram_hart, cycles + 2});
            } else {
                rd_q.push_back({dram_la, dram_hart, dram_mid, dram_tag, cycles + 4});
            }
        }

        if (acc_blk) {
            BlkRspInFlight br{};
            br.ready_cycle = cycles + 2;
            br.error = false;
            br.data.fill(0);
            if (blk_fl) {
                // flush OK
            } else if (blk_sec >= DISK_SECTORS || blk_beat >= 8) {
                br.error = true;
            } else {
                uint64_t off = blk_sec * 512ULL + uint64_t(blk_beat) * 64ULL;
                if (blk_wr) {
                    std::memcpy(&disk[off], blk_wdata.data(), 64);
                    blk_wr_beats++;
                } else {
                    std::memcpy(br.data.data(), &disk[off], 64);
                    blk_rd_beats++;
                }
            }
            blk_q.push_back(br);
        }

        if (dut.uart_tx_valid_o) {
            char c = static_cast<char>(dut.uart_tx_data_o);
            uart_all.push_back(c);
            if (c == '\n') {
                std::cout << "[UART] " << uart_line << "\n";
                if (uart_line == "[ORACLE_CLEAN_2G]") {
                    uint64_t v = read_ram64(ram, ORACLE_CLEAN_PA);
                    oracle_clean_ok = (v == 0xC1EA4200CAFE0001ULL);
                    if (!oracle_clean_ok) std::cerr << "[ORACLE_FAIL] CLEAN got 0x" << std::hex << v << std::dec << "\n";
                } else if (uart_line == "[ORACLE_FLUSH_2G]") {
                    uint64_t v = read_ram64(ram, ORACLE_FLUSH_PA);
                    oracle_flush_ok = (v == 0xF1054200CAFE0002ULL);
                    if (!oracle_flush_ok) std::cerr << "[ORACLE_FAIL] FLUSH got 0x" << std::hex << v << std::dec << "\n";
                } else if (uart_line == "[ORACLE_INVAL_2G]") {
                    uint64_t v = read_ram64(ram, ORACLE_INVAL_PA);
                    oracle_inval_ok = (v == 0x14FA1200CAFE0003ULL);
                    if (!oracle_inval_ok) std::cerr << "[ORACLE_FAIL] INVAL got 0x" << std::hex << v << std::dec << "\n";
                } else if (uart_line == "[ORACLE_NC_2G]") {
                    uint64_t v = read_ram64(ram, ORACLE_NC_PA);
                    oracle_nc_ok = (v == 0x4C574200CAFE0004ULL);
                    if (!oracle_nc_ok) std::cerr << "[ORACLE_FAIL] NC got 0x" << std::hex << v << std::dec << "\n";
                } else if (uart_line == "[ORACLE_TOP_2G]") {
                    uint64_t v = read_ram64(ram, ORACLE_TOP_PA);
                    oracle_top_ok = (v == 0x709F2000CAFE0005ULL);
                    if (!oracle_top_ok) std::cerr << "[ORACLE_FAIL] TOP got 0x" << std::hex << v << std::dec << "\n";
                } else if (uart_line == "[S4_M4_2G_SMP_PASS]") {
                    seen_all_pass = true;
                    break;
                } else if (uart_line.find("FAIL") != std::string::npos) {
                    seen_fail = true;
                    break;
                }
                uart_line.clear();
            } else if (c != '\r') {
                uart_line.push_back(c);
            }
        }
    }

    bool oracle_ok = oracle_clean_ok && oracle_flush_ok && oracle_inval_ok && oracle_nc_ok && oracle_top_ok;
    bool ok = seen_all_pass && !seen_fail && sb_ok && oracle_ok &&
              (oob_dram_bus_leaks == 0) && (high_dram_txns > 0) && (top_line_txns > 0) &&
              (blk_rd_beats >= 16) && (blk_wr_beats >= 16) &&
              (sb.stats.swmr_violations == 0) && (sb.stats.metadata_violations == 0) &&
              (sb.stats.inclusion_violations == 0) && (sb.stats.data_coherence_violations == 0);

    std::cout << "[S4_M4_2G_SMP_SUMMARY] N=" << NUM_HARTS
              << " pass=" << (ok ? 1 : 0)
              << " cycles=" << cycles
              << " oracle_ok=" << (oracle_ok ? 1 : 0)
              << " high_txns=" << high_dram_txns
              << " top_txns=" << top_line_txns
              << " oob_leaks=" << oob_dram_bus_leaks
              << " blk_rd_beats=" << blk_rd_beats
              << " blk_wr_beats=" << blk_wr_beats
              << " swmr_viol=" << sb.stats.swmr_violations
              << " meta_viol=" << sb.stats.metadata_violations
              << " incl_viol=" << sb.stats.inclusion_violations
              << " data_viol=" << sb.stats.data_coherence_violations
              << "\n";

    munmap(ram_map, RAM_SIZE);
    return ok ? 0 : 1;
}
