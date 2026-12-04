// Fursoy Slice-3B (S3B-M1) Exhaustive 65,536/65,536 RV64C (Zca + Zcd) Expander TB
// Independent golden model derived directly from the RISC-V Unprivileged Spec (RV64DC).

#include <cstdint>
#include <cstdlib>
#include <iomanip>
#include <iostream>
#include <memory>

#include "Vfursoy_s1_rvc_expand.h"
#include "verilated.h"

struct GoldenResult {
    bool     is_rvc;
    bool     illegal;
    uint32_t inst32;
};

static inline uint32_t bit(uint16_t v, int b) { return (v >> b) & 1u; }
static inline uint32_t bits(uint16_t v, int hi, int lo) {
    return (v >> lo) & ((1u << (hi - lo + 1)) - 1u);
}
static inline uint32_t sext(uint32_t v, int width) {
    uint32_t sign = 1u << (width - 1);
    return (v ^ sign) - sign;
}

static inline uint32_t enc_i(uint32_t imm12, uint32_t rs1, uint32_t funct3, uint32_t rd, uint32_t op) {
    return ((imm12 & 0xFFFu) << 20) | ((rs1 & 0x1Fu) << 15) | ((funct3 & 7u) << 12) | ((rd & 0x1Fu) << 7) | (op & 0x7Fu);
}
static inline uint32_t enc_s(uint32_t imm12, uint32_t rs2, uint32_t rs1, uint32_t funct3, uint32_t op) {
    uint32_t hi = (imm12 >> 5) & 0x7Fu;
    uint32_t lo = imm12 & 0x1Fu;
    return (hi << 25) | ((rs2 & 0x1Fu) << 20) | ((rs1 & 0x1Fu) << 15) | ((funct3 & 7u) << 12) | (lo << 7) | (op & 0x7Fu);
}
static inline uint32_t enc_r(uint32_t funct7, uint32_t rs2, uint32_t rs1, uint32_t funct3, uint32_t rd, uint32_t op) {
    return ((funct7 & 0x7Fu) << 25) | ((rs2 & 0x1Fu) << 20) | ((rs1 & 0x1Fu) << 15) | ((funct3 & 7u) << 12) | ((rd & 0x1Fu) << 7) | (op & 0x7Fu);
}
static inline uint32_t enc_u(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFu) << 12) | ((rd & 0x1Fu) << 7) | (op & 0x7Fu);
}
static inline uint32_t enc_j(int32_t off, uint32_t rd, uint32_t op) {
    uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) | (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | ((rd & 0x1Fu) << 7) | (op & 0x7Fu);
}
static inline uint32_t enc_b(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t funct3, uint32_t op) {
    uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | ((rs2 & 0x1Fu) << 20) | ((rs1 & 0x1Fu) << 15) |
           ((funct3 & 7u) << 12) | (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | (op & 0x7Fu);
}

static GoldenResult golden_expand_rv64dc(uint16_t inst) {
    uint32_t op     = bits(inst, 1, 0);
    uint32_t funct3 = bits(inst, 15, 13);
    uint32_t rd     = bits(inst, 11, 7);
    uint32_t rs1    = bits(inst, 11, 7);
    uint32_t rs2    = bits(inst, 6, 2);
    uint32_t rdp    = 8u + bits(inst, 4, 2);
    uint32_t rs1p   = 8u + bits(inst, 9, 7);
    uint32_t rs2p   = 8u + bits(inst, 4, 2);

    if (op == 3u) return {false, true, 0u};

    if (op == 0u) {
        switch (funct3) {
            case 0u: { // C.ADDI4SPN
                uint32_t nzuimm = (bit(inst, 6) << 2) | (bit(inst, 5) << 3) | (bits(inst, 12, 11) << 4) | (bits(inst, 10, 7) << 6);
                if (nzuimm == 0u) return {true, true, 0u};
                return {true, false, enc_i(nzuimm, 2u, 0u, rdp, 0x13u)};
            }
            case 1u: { // C.FLD
                uint32_t uimm = (bits(inst, 12, 10) << 3) | (bits(inst, 6, 5) << 6);
                return {true, false, enc_i(uimm, rs1p, 3u, rdp, 0x07u)};
            }
            case 2u: { // C.LW
                uint32_t uimm = (bit(inst, 6) << 2) | (bits(inst, 12, 10) << 3) | (bit(inst, 5) << 6);
                return {true, false, enc_i(uimm, rs1p, 2u, rdp, 0x03u)};
            }
            case 3u: { // C.LD
                uint32_t uimm = (bits(inst, 12, 10) << 3) | (bits(inst, 6, 5) << 6);
                return {true, false, enc_i(uimm, rs1p, 3u, rdp, 0x03u)};
            }
            case 4u: return {true, true, 0u};
            case 5u: { // C.FSD
                uint32_t uimm = (bits(inst, 12, 10) << 3) | (bits(inst, 6, 5) << 6);
                return {true, false, enc_s(uimm, rs2p, rs1p, 3u, 0x27u)};
            }
            case 6u: { // C.SW
                uint32_t uimm = (bit(inst, 6) << 2) | (bits(inst, 12, 10) << 3) | (bit(inst, 5) << 6);
                return {true, false, enc_s(uimm, rs2p, rs1p, 2u, 0x23u)};
            }
            case 7u: { // C.SD
                uint32_t uimm = (bits(inst, 12, 10) << 3) | (bits(inst, 6, 5) << 6);
                return {true, false, enc_s(uimm, rs2p, rs1p, 3u, 0x23u)};
            }
        }
    } else if (op == 1u) {
        uint32_t ci_imm = sext((bit(inst, 12) << 5) | bits(inst, 6, 2), 6);
        switch (funct3) {
            case 0u: return {true, false, enc_i(ci_imm, rd, 0u, rd, 0x13u)}; // C.NOP / C.ADDI
            case 1u: { // C.ADDIW
                if (rd == 0u) return {true, true, 0u};
                return {true, false, enc_i(ci_imm, rd, 0u, rd, 0x1Bu)};
            }
            case 2u: return {true, false, enc_i(ci_imm, 0u, 0u, rd, 0x13u)}; // C.LI
            case 3u: { // C.ADDI16SP / C.LUI
                uint32_t nz = (bit(inst, 12) << 5) | bits(inst, 6, 2);
                if (nz == 0u) return {true, true, 0u};
                if (rd == 2u) {
                    uint32_t imm = sext((bit(inst, 6) << 4) | (bit(inst, 2) << 5) | (bit(inst, 5) << 6) |
                                        (bits(inst, 4, 3) << 7) | (bit(inst, 12) << 9), 10);
                    return {true, false, enc_i(imm, 2u, 0u, 2u, 0x13u)};
                } else {
                    uint32_t imm20 = sext(nz, 6);
                    return {true, false, enc_u(imm20, rd, 0x37u)};
                }
            }
            case 4u: {
                uint32_t f2 = bits(inst, 11, 10);
                uint32_t shamt = (bit(inst, 12) << 5) | bits(inst, 6, 2);
                if (f2 == 0u) return {true, false, enc_i(shamt, rs1p, 5u, rs1p, 0x13u)}; // C.SRLI
                if (f2 == 1u) return {true, false, enc_i(0x400u | shamt, rs1p, 5u, rs1p, 0x13u)}; // C.SRAI
                if (f2 == 2u) return {true, false, enc_i(ci_imm, rs1p, 7u, rs1p, 0x13u)}; // C.ANDI
                uint32_t sub = (bit(inst, 12) << 2) | bits(inst, 6, 5);
                switch (sub) {
                    case 0u: return {true, false, enc_r(0x20u, rs2p, rs1p, 0u, rs1p, 0x33u)}; // C.SUB
                    case 1u: return {true, false, enc_r(0x00u, rs2p, rs1p, 4u, rs1p, 0x33u)}; // C.XOR
                    case 2u: return {true, false, enc_r(0x00u, rs2p, rs1p, 6u, rs1p, 0x33u)}; // C.OR
                    case 3u: return {true, false, enc_r(0x00u, rs2p, rs1p, 7u, rs1p, 0x33u)}; // C.AND
                    case 4u: return {true, false, enc_r(0x20u, rs2p, rs1p, 0u, rs1p, 0x3Bu)}; // C.SUBW
                    case 5u: return {true, false, enc_r(0x00u, rs2p, rs1p, 0u, rs1p, 0x3Bu)}; // C.ADDW
                    default: return {true, true, 0u};
                }
            }
            case 5u: { // C.J
                int32_t off = static_cast<int32_t>(sext(
                    (bits(inst, 5, 3) << 1) | (bit(inst, 11) << 4) | (bit(inst, 2) << 5) |
                    (bit(inst, 7) << 6) | (bit(inst, 6) << 7) | (bits(inst, 10, 9) << 8) |
                    (bit(inst, 8) << 10) | (bit(inst, 12) << 11), 12));
                return {true, false, enc_j(off, 0u, 0x6Fu)};
            }
            case 6u:
            case 7u: { // C.BEQZ / C.BNEZ
                int32_t off = static_cast<int32_t>(sext(
                    (bits(inst, 4, 3) << 1) | (bits(inst, 11, 10) << 3) | (bit(inst, 2) << 5) |
                    (bits(inst, 6, 5) << 6) | (bit(inst, 12) << 8), 9));
                return {true, false, enc_b(off, 0u, rs1p, (funct3 == 6u) ? 0u : 1u, 0x63u)};
            }
        }
    } else if (op == 2u) {
        switch (funct3) {
            case 0u: { // C.SLLI
                uint32_t shamt = (bit(inst, 12) << 5) | bits(inst, 6, 2);
                return {true, false, enc_i(shamt, rd, 1u, rd, 0x13u)};
            }
            case 1u: { // C.FLDSP
                uint32_t uimm = (bits(inst, 6, 5) << 3) | (bit(inst, 12) << 5) | (bits(inst, 4, 2) << 6);
                return {true, false, enc_i(uimm, 2u, 3u, rd, 0x07u)};
            }
            case 2u: { // C.LWSP
                if (rd == 0u) return {true, true, 0u};
                uint32_t uimm = (bits(inst, 6, 4) << 2) | (bit(inst, 12) << 5) | (bits(inst, 3, 2) << 6);
                return {true, false, enc_i(uimm, 2u, 2u, rd, 0x03u)};
            }
            case 3u: { // C.LDSP
                if (rd == 0u) return {true, true, 0u};
                uint32_t uimm = (bits(inst, 6, 5) << 3) | (bit(inst, 12) << 5) | (bits(inst, 4, 2) << 6);
                return {true, false, enc_i(uimm, 2u, 3u, rd, 0x03u)};
            }
            case 4u: {
                if (bit(inst, 12) == 0u) {
                    if (rs2 == 0u) {
                        if (rs1 == 0u) return {true, true, 0u};
                        return {true, false, enc_i(0u, rs1, 0u, 0u, 0x67u)}; // C.JR
                    }
                    return {true, false, enc_r(0x00u, rs2, 0u, 0u, rd, 0x33u)}; // C.MV
                } else {
                    if (rs2 == 0u) {
                        if (rs1 == 0u) return {true, false, 0x00100073u}; // C.EBREAK
                        return {true, false, enc_i(0u, rs1, 0u, 1u, 0x67u)}; // C.JALR
                    }
                    return {true, false, enc_r(0x00u, rs2, rd, 0u, rd, 0x33u)}; // C.ADD
                }
            }
            case 5u: { // C.FSDSP
                uint32_t uimm = (bits(inst, 12, 10) << 3) | (bits(inst, 9, 7) << 6);
                return {true, false, enc_s(uimm, rs2, 2u, 3u, 0x27u)};
            }
            case 6u: { // C.SWSP
                uint32_t uimm = (bits(inst, 12, 9) << 2) | (bits(inst, 8, 7) << 6);
                return {true, false, enc_s(uimm, rs2, 2u, 2u, 0x23u)};
            }
            case 7u: { // C.SDSP
                uint32_t uimm = (bits(inst, 12, 10) << 3) | (bits(inst, 9, 7) << 6);
                return {true, false, enc_s(uimm, rs2, 2u, 3u, 0x23u)};
            }
        }
    }
    return {true, true, 0u};
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    auto dut = std::make_unique<Vfursoy_s1_rvc_expand>();

    uint32_t legal_cnt   = 0;
    uint32_t illegal_cnt = 0;
    uint32_t q3_cnt      = 0;
    uint32_t mismatches  = 0;

    for (uint32_t i = 0; i < 65536u; ++i) {
        uint16_t inst16 = static_cast<uint16_t>(i);
        dut->inst16_i = inst16;
        dut->eval();

        GoldenResult g = golden_expand_rv64dc(inst16);
        bool dut_is_rvc  = (dut->is_rvc_o != 0);
        bool dut_illegal = (dut->illegal_o != 0);
        uint32_t dut_i32 = dut->inst32_o;

        if (!g.is_rvc) ++q3_cnt;
        else if (g.illegal) ++illegal_cnt;
        else ++legal_cnt;

        if (dut_is_rvc != g.is_rvc || dut_illegal != g.illegal || (!g.illegal && dut_i32 != g.inst32)) {
            if (mismatches < 20) {
                std::cerr << "MISMATCH inst16=0x" << std::hex << std::setw(4) << std::setfill('0') << inst16
                          << " expected(rvc=" << g.is_rvc << ",ill=" << g.illegal << ",i32=0x" << std::setw(8) << g.inst32
                          << ") got(rvc=" << dut_is_rvc << ",ill=" << dut_illegal << ",i32=0x" << std::setw(8) << dut_i32 << ")\n";
            }
            ++mismatches;
        }
    }

    if (mismatches != 0) {
        std::cerr << "FAIL: " << std::dec << mismatches << " mismatches out of 65536\n";
        return 1;
    }

    std::cout << "PASS: 65536/65536 RV64C (Zca+Zcd) encodings verified exact "
              << "(legal_rvc=" << legal_cnt
              << ", illegal_rvc=" << illegal_cnt
              << ", uncompressed_q3=" << q3_cnt << ")\n";
    return 0;
}
