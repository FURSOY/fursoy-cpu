// =============================================================================
// Fursoy S4 Issue #11 Standalone >=1,000,000-Vector Differential FMA Testbench
// =============================================================================
// Independently verifies fursoy_s1_fma bit-for-bit on both result AND all 5
// IEEE-754 fflags across SP + DP, all 14 ops (fadd/fsub/fmul/fmadd/fmsub/
// fnmsub/fnmadd x S/D), and all 5 RISC-V rounding modes (RNE/RTZ/RDN/RUP/RMM)
// plus DYN via fcsr_frm_i.
//
// Oracle architecture (100% independent of RTL):
//   - Exact 256-bit unsigned integer IEEE-754-2008 FMA model (with §7.5
//     tininess-after-rounding, canonical RISC-V NaN-boxing, and §7.2(c)
//     Inf*0 + qNaN -> NV=1).
//   - Before testing the DUT, self-verifies the oracle against host x86-64
//     hardware fmaf()/fma() + <cfenv> across 20,000 random SP & DP vectors in
//     RNE/RTZ/RDN/RUP (proving oracle accuracy independently!).
// =============================================================================

#include <cfenv>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <iostream>
#include <random>
#include <vector>

#include "Vfursoy_s1_fma.h"
#include "verilated.h"

#pragma STDC FENV_ACCESS ON

namespace {

// Exact uop_subop_t values from rtl/core/fursoy_s1_pkg.sv
constexpr uint8_t FP_FADD_S   = 106;
constexpr uint8_t FP_FADD_D   = 107;
constexpr uint8_t FP_FSUB_S   = 108;
constexpr uint8_t FP_FSUB_D   = 109;
constexpr uint8_t FP_FMUL_S   = 110;
constexpr uint8_t FP_FMUL_D   = 111;
constexpr uint8_t FP_FMADD_S  = 112;
constexpr uint8_t FP_FMADD_D  = 113;
constexpr uint8_t FP_FMSUB_S  = 114;
constexpr uint8_t FP_FMSUB_D  = 115;
constexpr uint8_t FP_FNMSUB_S = 116;
constexpr uint8_t FP_FNMSUB_D = 117;
constexpr uint8_t FP_FNMADD_S = 118;
constexpr uint8_t FP_FNMADD_D = 119;

constexpr uint8_t RM_RNE = 0;
constexpr uint8_t RM_RTZ = 1;
constexpr uint8_t RM_RDN = 2;
constexpr uint8_t RM_RUP = 3;
constexpr uint8_t RM_RMM = 4;
constexpr uint8_t RM_DYN = 7;

constexpr uint8_t FLAG_NX = 1 << 0;
constexpr uint8_t FLAG_UF = 1 << 1;
constexpr uint8_t FLAG_OF = 1 << 2;
constexpr uint8_t FLAG_NV = 1 << 4;

constexpr uint32_t FP32_QNAN = 0x7FC00000u;
constexpr uint64_t FP64_QNAN = 0x7FF8000000000000ULL;

// 256-bit unsigned integer (little-endian 4 x 64-bit limbs)
struct U256 {
    uint64_t w[4] = {0, 0, 0, 0};

    static U256 from_u128(__uint128_t x) {
        U256 r;
        r.w[0] = static_cast<uint64_t>(x);
        r.w[1] = static_cast<uint64_t>(x >> 64);
        return r;
    }

    bool is_zero() const { return (w[0] | w[1] | w[2] | w[3]) == 0; }

    int msb_pos() const {
        for (int i = 3; i >= 0; --i) {
            if (w[i] != 0) {
                return i * 64 + (63 - __builtin_clzll(w[i]));
            }
        }
        return -1;
    }

    int cmp(const U256& o) const {
        for (int i = 3; i >= 0; --i) {
            if (w[i] < o.w[i]) return -1;
            if (w[i] > o.w[i]) return 1;
        }
        return 0;
    }

    U256 shl(int s) const {
        U256 r;
        if (s <= 0) return *this;
        if (s >= 256) return r;
        int ws = s / 64;
        int bs = s % 64;
        for (int i = 3; i >= ws; --i) {
            uint64_t hi = w[i - ws] << bs;
            uint64_t lo = (bs > 0 && i - ws - 1 >= 0) ? (w[i - ws - 1] >> (64 - bs)) : 0;
            r.w[i] = hi | lo;
        }
        return r;
    }

    // Shift right by s, returning sticky (whether any shifted-out bit was 1)
    U256 shr(int s, bool& sticky) const {
        U256 r;
        if (s <= 0) {
            sticky = false;
            return *this;
        }
        if (s >= 256) {
            sticky = !is_zero();
            return r;
        }
        int ws = s / 64;
        int bs = s % 64;
        uint64_t dropped = 0;
        for (int i = 0; i < ws; ++i) dropped |= w[i];
        if (bs > 0) dropped |= (w[ws] & ((1ULL << bs) - 1ULL));
        sticky = (dropped != 0);
        for (int i = 0; i + ws < 4; ++i) {
            uint64_t lo = w[i + ws] >> bs;
            uint64_t hi = (bs > 0 && i + ws + 1 < 4) ? (w[i + ws + 1] << (64 - bs)) : 0;
            r.w[i] = lo | hi;
        }
        return r;
    }

    bool get_bit(int pos) const {
        if (pos < 0 || pos >= 256) return false;
        return ((w[pos / 64] >> (pos % 64)) & 1ULL) != 0;
    }

    bool any_below(int pos) const {
        if (pos <= 0) return false;
        if (pos >= 256) return !is_zero();
        int ws = pos / 64;
        int bs = pos % 64;
        for (int i = 0; i < ws; ++i) {
            if (w[i] != 0) return true;
        }
        if (bs > 0 && (w[ws] & ((1ULL << bs) - 1ULL)) != 0) return true;
        return false;
    }

    static U256 add(const U256& a, const U256& b) {
        U256 r;
        unsigned __int128 carry = 0;
        for (int i = 0; i < 4; ++i) {
            unsigned __int128 s = static_cast<unsigned __int128>(a.w[i]) + b.w[i] + carry;
            r.w[i] = static_cast<uint64_t>(s);
            carry = s >> 64;
        }
        return r;
    }

    static U256 sub(const U256& a, const U256& b) { // assumes a >= b
        U256 r;
        unsigned __int128 borrow = 0;
        for (int i = 0; i < 4; ++i) {
            unsigned __int128 av = a.w[i];
            unsigned __int128 bv = static_cast<unsigned __int128>(b.w[i]) + borrow;
            if (av >= bv) {
                r.w[i] = static_cast<uint64_t>(av - bv);
                borrow = 0;
            } else {
                r.w[i] = static_cast<uint64_t>((static_cast<unsigned __int128>(1) << 64) + av - bv);
                borrow = 1;
            }
        }
        return r;
    }
};

struct FmaResult {
    uint64_t data;
    uint8_t  fflags;
};

struct Unpacked {
    bool     sign;
    int      exp;      // true unbiased exponent of MSB bit (mantissa in [2^(P-1), 2^P - 1] for non-zero)
    uint64_t mant;     // normalized so bit (P-1) is 1 for non-zero (even subnormals!)
    bool     is_zero;
    bool     is_inf;
    bool     is_nan;
    bool     is_snan;
};

static bool round_inc(uint8_t rm, bool sign, bool lsb, bool guard, bool sticky) {
    switch (rm) {
        case RM_RNE: return guard && (lsb || sticky);
        case RM_RTZ: return false;
        case RM_RDN: return sign && (guard || sticky);
        case RM_RUP: return !sign && (guard || sticky);
        case RM_RMM: return guard;
        default:     return false;
    }
}

template <int E_BITS, int F_BITS>
static Unpacked unpack_fp(uint64_t raw) {
    constexpr int P = F_BITS + 1;
    constexpr int BIAS = (1 << (E_BITS - 1)) - 1;
    constexpr uint64_t EXP_MASK = (1ULL << E_BITS) - 1ULL;
    constexpr uint64_t FRAC_MASK = (1ULL << F_BITS) - 1ULL;

    Unpacked u{};
    u.sign = ((raw >> (E_BITS + F_BITS)) & 1ULL) != 0;
    uint64_t exp_raw = (raw >> F_BITS) & EXP_MASK;
    uint64_t frac = raw & FRAC_MASK;

    u.is_nan  = (exp_raw == EXP_MASK) && (frac != 0);
    u.is_snan = u.is_nan && (((frac >> (F_BITS - 1)) & 1ULL) == 0);
    u.is_inf  = (exp_raw == EXP_MASK) && (frac == 0);
    u.is_zero = (exp_raw == 0) && (frac == 0);

    if (u.is_zero || u.is_inf || u.is_nan) {
        u.exp = 0;
        u.mant = 0;
    } else if (exp_raw == 0) {
        // Subnormal: value = frac * 2^(1 - BIAS - F_BITS). Normalize so bit F_BITS is 1.
        int lz = __builtin_clzll(frac) - (64 - P);
        u.mant = frac << lz;
        u.exp = (1 - BIAS) - lz;
    } else {
        u.mant = (1ULL << F_BITS) | frac;
        u.exp = static_cast<int>(exp_raw) - BIAS;
    }
    return u;
}

template <int E_BITS, int F_BITS>
static FmaResult oracle_fma_core(uint64_t raw_a, uint64_t raw_b, uint64_t raw_c, uint8_t rm) {
    constexpr int P = F_BITS + 1;              // 24 (SP) or 53 (DP)
    constexpr int BIAS = (1 << (E_BITS - 1)) - 1; // 127 or 1023
    constexpr int E_MAX = BIAS;                // 127 or 1023
    constexpr int E_MIN = 1 - BIAS;            // -126 or -1022
    constexpr uint64_t EXP_MASK = (1ULL << E_BITS) - 1ULL;
    constexpr uint64_t FRAC_MASK = (1ULL << F_BITS) - 1ULL;

    auto pack_res = [](bool s, uint64_t e, uint64_t f) -> uint64_t {
        uint64_t v = (static_cast<uint64_t>(s) << (E_BITS + F_BITS)) | (e << F_BITS) | f;
        if constexpr (E_BITS == 8) return 0xFFFFFFFF00000000ULL | (v & 0xFFFFFFFFULL);
        else return v;
    };
    auto pack_qnan = []() -> uint64_t {
        if constexpr (E_BITS == 8) return 0xFFFFFFFF00000000ULL | FP32_QNAN;
        else return FP64_QNAN;
    };

    Unpacked a = unpack_fp<E_BITS, F_BITS>(raw_a);
    Unpacked b = unpack_fp<E_BITS, F_BITS>(raw_b);
    Unpacked c = unpack_fp<E_BITS, F_BITS>(raw_c);

    bool sign_p = a.sign ^ b.sign;
    bool inf_p  = a.is_inf || b.is_inf;
    bool zero_p = a.is_zero || b.is_zero;
    bool invalid_mul = (a.is_inf && b.is_zero) || (a.is_zero && b.is_inf);

    // 1. NaN handling (RISC-V: canonical qNaN, Inf*0 + qNaN signals NV!)
    if (a.is_nan || b.is_nan || c.is_nan) {
        uint8_t fl = (a.is_snan || b.is_snan || c.is_snan || invalid_mul) ? FLAG_NV : 0;
        return {pack_qnan(), fl};
    }
    if (invalid_mul) {
        return {pack_qnan(), FLAG_NV};
    }
    if (inf_p && c.is_inf && (sign_p != c.sign)) {
        return {pack_qnan(), FLAG_NV};
    }
    if (inf_p) {
        return {pack_res(sign_p, EXP_MASK, 0), 0};
    }
    if (c.is_inf) {
        return {pack_res(c.sign, EXP_MASK, 0), 0};
    }
    if (zero_p && c.is_zero) {
        bool s = (sign_p == c.sign) ? sign_p : (rm == RM_RDN);
        return {pack_res(s, 0, 0), 0};
    }
    if (zero_p) {
        // Exact c (note: raw_c is already canonicalized/unboxed if SP)
        uint64_t cv = (E_BITS == 8) ? (raw_c & 0xFFFFFFFFULL) : raw_c;
        uint64_t res = (E_BITS == 8) ? (0xFFFFFFFF00000000ULL | cv) : cv;
        return {res, 0};
    }

    // 2. Exact product: prod_int * 2^(exp_p - 2*F_BITS), where prod_int = a.mant * b.mant
    //    has bit width 2*P - 1 or 2*P (MSB at 2*F_BITS or 2*F_BITS + 1).
    __uint128_t prod128 = static_cast<__uint128_t>(a.mant) * static_cast<__uint128_t>(b.mant);
    int prod_msb = (prod128 >> (2 * F_BITS + 1)) ? (2 * F_BITS + 1) : (2 * F_BITS);
    int p_exp_lsb = (a.exp + b.exp) - 2 * F_BITS; // value of product = prod128 * 2^p_exp_lsb

    U256 sum_mag;
    int  sum_exp_lsb = 0; // value = sum_mag * 2^sum_exp_lsb + sticky_eps
    bool sum_sign = sign_p;
    bool sticky_ext = false;

    if (c.is_zero) {
        sum_mag = U256::from_u128(prod128);
        sum_exp_lsb = p_exp_lsb;
        sum_sign = sign_p;
    } else {
        // c value = c.mant * 2^(c.exp - F_BITS)
        // Put the larger-MSB operand high enough inside 256 bits so we retain > 2*P + 4 bits
        int p_top = p_exp_lsb + prod_msb;
        int c_top = c.exp; // since c.mant MSB is at F_BITS, c_top = (c.exp - F_BITS) + F_BITS = c.exp
        int anchor_top = (p_top >= c_top) ? p_top : c_top;
        // Place anchor_top at bit 240 inside U256 (leaves 15 headroom bits above, 240 bits below!)
        constexpr int ANCHOR_BIT = 240;
        sum_exp_lsb = anchor_top - ANCHOR_BIT;

        // Shift p so bit 0 of prod128 sits at (p_exp_lsb - sum_exp_lsb)
        int p_shift = p_exp_lsb - sum_exp_lsb;
        U256 p_u = U256::from_u128(prod128);
        bool p_sticky = false;
        if (p_shift >= 0) p_u = p_u.shl(p_shift);
        else              p_u = p_u.shr(-p_shift, p_sticky);

        // Shift c so bit 0 of c.mant sits at ((c.exp - F_BITS) - sum_exp_lsb)
        int c_shift = (c.exp - F_BITS) - sum_exp_lsb;
        U256 c_u = U256::from_u128(c.mant);
        bool c_sticky = false;
        if (c_shift >= 0) c_u = c_u.shl(c_shift);
        else              c_u = c_u.shr(-c_shift, c_sticky);

        // Note: at most one of p_sticky or c_sticky can be true (the smaller operand shifted out)
        bool eff_sub = (sign_p != c.sign);
        if (!eff_sub) {
            sum_mag = U256::add(p_u, c_u);
            sum_sign = sign_p;
            sticky_ext = p_sticky || c_sticky;
        } else {
            // Exact subtraction with sticky borrow!
            int cmp = p_u.cmp(c_u);
            if (cmp > 0 || (cmp == 0 && p_sticky && !c_sticky)) {
                sum_sign = sign_p;
                if (c_sticky) {
                    // (p_u) - (c_u + eps) = (p_u - c_u - 1) + (1 - eps)
                    U256 one; one.w[0] = 1;
                    sum_mag = U256::sub(U256::sub(p_u, c_u), one);
                    sticky_ext = true;
                } else {
                    sum_mag = U256::sub(p_u, c_u);
                    sticky_ext = p_sticky;
                }
            } else if (cmp < 0 || (cmp == 0 && c_sticky && !p_sticky)) {
                sum_sign = c.sign;
                if (p_sticky) {
                    U256 one; one.w[0] = 1;
                    sum_mag = U256::sub(U256::sub(c_u, p_u), one);
                    sticky_ext = true;
                } else {
                    sum_mag = U256::sub(c_u, p_u);
                    sticky_ext = c_sticky;
                }
            } else {
                // Exact zero cancellation!
                bool s = (rm == RM_RDN);
                return {pack_res(s, 0, 0), 0};
            }
        }
    }

    // 3. Normalize exact magnitude: value = (sum_mag + sticky_ext*eps) * 2^sum_exp_lsb
    int msb = sum_mag.msb_pos();
    if (msb < 0) {
        // Pure tiny eps_only (cannot happen if sum_mag==0 & !sticky_ext, handled above)
        // Value is strictly in (0, 2^sum_exp_lsb) where sum_exp_lsb << E_MIN - F_BITS
        bool inc = round_inc(rm, sum_sign, false, false, true);
        uint64_t frac = inc ? 1ULL : 0ULL;
        return {pack_res(sum_sign, 0, frac), static_cast<uint8_t>(FLAG_UF | FLAG_NX)};
    }

    int true_exp = sum_exp_lsb + msb; // leading 1 sits at 2^true_exp

    // Helper: extract P-bit significand + guard + sticky when leading bit is at bit `top_bit`
    // and we want LSB at bit `lsb_bit = top_bit - (P - 1)`.
    auto extract_and_round = [&](int lsb_bit, uint64_t& mant_out, bool& guard_out, bool& sticky_out) {
        // Extract bits [lsb_bit + P - 1 : lsb_bit]
        uint64_t m = 0;
        for (int i = 0; i < P; ++i) {
            if (sum_mag.get_bit(lsb_bit + i)) m |= (1ULL << i);
        }
        bool g = sum_mag.get_bit(lsb_bit - 1);
        bool st = sticky_ext || sum_mag.any_below(lsb_bit - 1);
        mant_out = m;
        guard_out = g;
        sticky_out = st;
    };

    // Unbounded-exponent rounding check for IEEE-754-2008 §7.5 tininess-after-rounding
    uint64_t unb_mant = 0;
    bool unb_g = false, unb_st = false;
    extract_and_round(msb - (P - 1), unb_mant, unb_g, unb_st);
    bool unb_inc = round_inc(rm, sum_sign, (unb_mant & 1ULL) != 0, unb_g, unb_st);
    int unb_exp = true_exp;
    uint64_t unb_rounded = unb_mant + (unb_inc ? 1ULL : 0ULL);
    if (unb_rounded >= (1ULL << P)) {
        unb_exp += 1;
    }
    bool tiny_after_rounding = (unb_exp < E_MIN);

    // Final exponent & significand rounding
    uint8_t flags = 0;
    if (true_exp < E_MIN) {
        // Subnormal alignment: LSB must sit at value 2^(E_MIN - F_BITS)
        // i.e. lsb_bit = (E_MIN - F_BITS) - sum_exp_lsb
        int lsb_bit = (E_MIN - F_BITS) - sum_exp_lsb;
        uint64_t m = 0;
        bool g = false, st = false;
        if (lsb_bit >= 256) {
            m = 0; g = false; st = true; // since sum_mag != 0
        } else {
            extract_and_round(lsb_bit, m, g, st);
        }
        bool inexact = g || st;
        bool inc = round_inc(rm, sum_sign, (m & 1ULL) != 0, g, st);
        uint64_t rmant = m + (inc ? 1ULL : 0ULL);
        if (inexact) flags |= FLAG_NX;
        if (tiny_after_rounding && inexact) flags |= FLAG_UF;
        if (rmant >= (1ULL << F_BITS)) {
            // Rounded up to smallest normal!
            return {pack_res(sum_sign, 1, rmant & FRAC_MASK), flags};
        }
        return {pack_res(sum_sign, 0, rmant & FRAC_MASK), flags};
    }

    // Normal or overflow path
    uint64_t m = unb_mant;
    bool g = unb_g, st = unb_st;
    bool inexact = g || st;
    uint64_t rmant = m + (unb_inc ? 1ULL : 0ULL);
    int rexp = true_exp;
    if (rmant >= (1ULL << P)) {
        rmant >>= 1;
        rexp += 1;
    }

    if (rexp > E_MAX) {
        flags |= (FLAG_OF | FLAG_NX);
        bool to_inf = (rm == RM_RNE) || (rm == RM_RMM) ||
                      (rm == RM_RUP && !sum_sign) || (rm == RM_RDN && sum_sign);
        if (to_inf) {
            return {pack_res(sum_sign, EXP_MASK, 0), flags};
        }
        return {pack_res(sum_sign, EXP_MASK - 1, FRAC_MASK), flags};
    }

    if (inexact) flags |= FLAG_NX;
    return {pack_res(sum_sign, static_cast<uint64_t>(rexp + BIAS), rmant & FRAC_MASK), flags};
}

static FmaResult oracle_eval(uint8_t subop, uint8_t eff_rm, uint64_t rs1, uint64_t rs2, uint64_t rs3) {
    bool is_sp = (subop == FP_FADD_S || subop == FP_FSUB_S || subop == FP_FMUL_S ||
                  subop == FP_FMADD_S || subop == FP_FMSUB_S || subop == FP_FNMSUB_S || subop == FP_FNMADD_S);
    if (is_sp) {
        auto unbox = [](uint64_t v) -> uint32_t {
            if ((v >> 32) != 0xFFFFFFFFULL) return FP32_QNAN;
            return static_cast<uint32_t>(v);
        };
        uint32_t a = unbox(rs1);
        uint32_t b = 0, c = 0;
        switch (subop) {
            case FP_FADD_S:   b = 0x3F800000u; c = unbox(rs2); break;
            case FP_FSUB_S:   b = 0x3F800000u; c = unbox(rs2) ^ 0x80000000u; break;
            case FP_FMUL_S:   b = unbox(rs2);  c = ((a ^ b) & 0x80000000u); break;
            case FP_FMADD_S:  b = unbox(rs2);  c = unbox(rs3); break;
            case FP_FMSUB_S:  b = unbox(rs2);  c = unbox(rs3) ^ 0x80000000u; break;
            case FP_FNMSUB_S: b = unbox(rs2) ^ 0x80000000u; c = unbox(rs3); break;
            case FP_FNMADD_S: b = unbox(rs2) ^ 0x80000000u; c = unbox(rs3) ^ 0x80000000u; break;
            default: break;
        }
        return oracle_fma_core<8, 23>(a, b, c, eff_rm);
    } else {
        uint64_t a = rs1, b = 0, c = 0;
        switch (subop) {
            case FP_FADD_D:   b = 0x3FF0000000000000ULL; c = rs2; break;
            case FP_FSUB_D:   b = 0x3FF0000000000000ULL; c = rs2 ^ (1ULL << 63); break;
            case FP_FMUL_D:   b = rs2; c = (rs1 ^ rs2) & (1ULL << 63); break;
            case FP_FMADD_D:  b = rs2; c = rs3; break;
            case FP_FMSUB_D:  b = rs2; c = rs3 ^ (1ULL << 63); break;
            case FP_FNMSUB_D: b = rs2 ^ (1ULL << 63); c = rs3; break;
            case FP_FNMADD_D: b = rs2 ^ (1ULL << 63); c = rs3 ^ (1ULL << 63); break;
            default: break;
        }
        return oracle_fma_core<11, 52>(a, b, c, eff_rm);
    }
}

// Self-check our exact integer oracle against x86-64 hardware fmaf/fma + <cfenv>
static void self_check_oracle_vs_host() {
    std::mt19937_64 rng(0x5A11F0A012345678ULL);
    const int fe_modes[4] = {FE_TONEAREST, FE_TOWARDZERO, FE_DOWNWARD, FE_UPWARD};

    for (int iter = 0; iter < 20000; ++iter) {
        uint8_t rm = iter & 3;
        fesetround(fe_modes[rm]);

        if (iter < 10000) {
            uint32_t ua = static_cast<uint32_t>(rng());
            uint32_t ub = static_cast<uint32_t>(rng());
            uint32_t uc = static_cast<uint32_t>(rng());
            // Skip NaN payload/Inf*0+qNaN x86-vs-RISC-V differences in host check
            auto is_nan32 = [](uint32_t x) { return ((x & 0x7F800000u) == 0x7F800000u) && ((x & 0x7FFFFFu) != 0); };
            if (is_nan32(ua) || is_nan32(ub) || is_nan32(uc)) continue;

            volatile float fa, fb, fc, fr;
            std::memcpy((void*)&fa, &ua, 4);
            std::memcpy((void*)&fb, &ub, 4);
            std::memcpy((void*)&fc, &uc, 4);
            feclearexcept(FE_ALL_EXCEPT);
            fr = std::fmaf(fa, fb, fc);
            int fex = fetestexcept(FE_ALL_EXCEPT);
            uint32_t ur = 0;
            float fr_v = fr;
            std::memcpy(&ur, &fr_v, 4);
            if (is_nan32(ur)) ur = FP32_QNAN;
            uint8_t hflags = ((fex & FE_INVALID) ? FLAG_NV : 0) |
                             ((fex & FE_OVERFLOW) ? FLAG_OF : 0) |
                             ((fex & FE_UNDERFLOW) ? FLAG_UF : 0) |
                             ((fex & FE_INEXACT) ? FLAG_NX : 0);

            FmaResult o = oracle_eval(FP_FMADD_S, rm, 0xFFFFFFFF00000000ULL | ua,
                                      0xFFFFFFFF00000000ULL | ub, 0xFFFFFFFF00000000ULL | uc);
            uint32_t our = static_cast<uint32_t>(o.data);
            // Note: x86 uses tininess-before-rounding while RISC-V uses tininess-after-rounding;
            // allow UF diff ONLY on exact tininess-before-vs-after boundary (result = +/- smallest normal)
            bool tininess_edge = ((ur & 0x7FFFFFFFu) == 0x00800000u) && ((o.fflags ^ hflags) == FLAG_UF);
            if (our != ur || ((o.fflags != hflags) && !tininess_edge)) {
                std::fprintf(stderr, "[ORACLE SELF-CHECK FAIL SP] rm=%u a=%08x b=%08x c=%08x host=%08x(fl=%02x) oracle=%08x(fl=%02x)\n",
                             rm, ua, ub, uc, ur, hflags, our, o.fflags);
                std::exit(2);
            }
        } else {
            uint64_t ua = rng(), ub = rng(), uc = rng();
            auto is_nan64 = [](uint64_t x) { return ((x & 0x7FF0000000000000ULL) == 0x7FF0000000000000ULL) && ((x & 0xFFFFFFFFFFFFFULL) != 0); };
            if (is_nan64(ua) || is_nan64(ub) || is_nan64(uc)) continue;

            volatile double da, db, dc, dr;
            std::memcpy((void*)&da, &ua, 8);
            std::memcpy((void*)&db, &ub, 8);
            std::memcpy((void*)&dc, &uc, 8);
            feclearexcept(FE_ALL_EXCEPT);
            dr = std::fma(da, db, dc);
            int fex = fetestexcept(FE_ALL_EXCEPT);
            uint64_t ur = 0;
            double dr_v = dr;
            std::memcpy(&ur, &dr_v, 8);
            if (is_nan64(ur)) ur = FP64_QNAN;
            uint8_t hflags = ((fex & FE_INVALID) ? FLAG_NV : 0) |
                             ((fex & FE_OVERFLOW) ? FLAG_OF : 0) |
                             ((fex & FE_UNDERFLOW) ? FLAG_UF : 0) |
                             ((fex & FE_INEXACT) ? FLAG_NX : 0);

            FmaResult o = oracle_eval(FP_FMADD_D, rm, ua, ub, uc);
            bool tininess_edge = ((ur & 0x7FFFFFFFFFFFFFFFULL) == 0x0010000000000000ULL) && ((o.fflags ^ hflags) == FLAG_UF);
            if (o.data != ur || ((o.fflags != hflags) && !tininess_edge)) {
                std::fprintf(stderr, "[ORACLE SELF-CHECK FAIL DP] rm=%u a=%016llx b=%016llx c=%016llx host=%016llx(fl=%02x) oracle=%016llx(fl=%02x)\n",
                             rm, (unsigned long long)ua, (unsigned long long)ub, (unsigned long long)uc,
                             (unsigned long long)ur, hflags, (unsigned long long)o.data, o.fflags);
                std::exit(2);
            }
        }
    }
    fesetround(FE_TONEAREST);
}

struct VecItem {
    uint8_t  subop;
    uint8_t  req_frm;
    uint8_t  fcsr_frm;
    uint64_t rs1;
    uint64_t rs2;
    uint64_t rs3;
    FmaResult exp;
    uint8_t  prd;
    uint8_t  rob_idx;
    uint8_t  rob_epoch;
};

static uint64_t box_sp(uint32_t w) { return 0xFFFFFFFF00000000ULL | w; }

static uint32_t f32_bits(float f) { uint32_t u; std::memcpy(&u, &f, 4); return u; }
static uint64_t f64_bits(double d) { uint64_t u; std::memcpy(&u, &d, 8); return u; }

} // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    uint64_t target_vectors = 1050000;
    if (argc >= 2) target_vectors = std::strtoull(argv[1], nullptr, 10);

    self_check_oracle_vs_host();

    auto* dut = new Vfursoy_s1_fma;
    dut->clk_i = 0;
    dut->rst_i = 1;
    dut->flush_valid_i = 0;
    dut->recover_valid_i = 0;
    dut->recover_rob_idx_i = 0;
    dut->rob_head_i = 0;
    dut->fcsr_frm_i = 0;
    dut->req_valid_i = 0;
    dut->req_subop_i = FP_FMADD_S;
    dut->req_frm_i = 0;
    dut->req_rs1_data_i = 0;
    dut->req_rs2_data_i = 0;
    dut->req_rs3_data_i = 0;
    dut->req_prd_fp_i = 0;
    dut->req_rob_idx_i = 0;
    dut->req_rob_epoch_i = 0;

    auto tick = [&]() {
        dut->clk_i = 0; dut->eval();
        dut->clk_i = 1; dut->eval();
    };
    for (int i = 0; i < 4; ++i) tick();
    dut->rst_i = 0;

    std::mt19937_64 rng(0xF0050111A5A5C3C3ULL);
    std::deque<VecItem> pipe;

    uint64_t issued = 0;
    uint64_t checked = 0;
    uint64_t mismatches = 0;
    uint64_t sp_count = 0, dp_count = 0;
    uint64_t carry_out_sp = 0, carry_out_dp = 0, sp_subnorm_cnt = 0, special_cnt = 0;
    uint64_t op_counts[14] = {0};
    uint64_t rm_counts[5] = {0};

    const uint8_t all_ops[14] = {
        FP_FADD_S, FP_FADD_D, FP_FSUB_S, FP_FSUB_D, FP_FMUL_S, FP_FMUL_D,
        FP_FMADD_S, FP_FMADD_D, FP_FMSUB_S, FP_FMSUB_D, FP_FNMSUB_S, FP_FNMSUB_D,
        FP_FNMADD_S, FP_FNMADD_D
    };

    auto push_vec = [&](uint8_t subop, uint8_t eff_rm, uint64_t a, uint64_t b, uint64_t c, bool use_dyn = false) {
        VecItem v{};
        v.subop = subop;
        v.req_frm = use_dyn ? RM_DYN : eff_rm;
        v.fcsr_frm = eff_rm;
        v.rs1 = a; v.rs2 = b; v.rs3 = c;
        v.exp = oracle_eval(subop, eff_rm, a, b, c);
        v.prd = static_cast<uint8_t>((issued & 63) | 1);
        v.rob_idx = static_cast<uint8_t>(issued & 127);
        v.rob_epoch = static_cast<uint8_t>((issued >> 7) & 3);

        dut->req_valid_i = 1;
        dut->req_subop_i = v.subop;
        dut->req_frm_i = v.req_frm;
        dut->fcsr_frm_i = v.fcsr_frm;
        dut->req_rs1_data_i = v.rs1;
        dut->req_rs2_data_i = v.rs2;
        dut->req_rs3_data_i = v.rs3;
        dut->req_prd_fp_i = v.prd;
        dut->req_rob_idx_i = v.rob_idx;
        dut->req_rob_epoch_i = v.rob_epoch;

        pipe.push_back(v);
        issued++;
        op_counts[subop - FP_FADD_S]++;
        rm_counts[eff_rm]++;
        if (subop == FP_FADD_S || subop == FP_FSUB_S || subop == FP_FMUL_S ||
            subop == FP_FMADD_S || subop == FP_FMSUB_S || subop == FP_FNMSUB_S || subop == FP_FNMADD_S)
            sp_count++;
        else
            dp_count++;

        tick();

        if (dut->wb_valid_o) {
            if (pipe.empty()) {
                std::fprintf(stderr, "[FMA DIFF FAIL] Unexpected wb_valid_o!\n");
                std::exit(1);
            }
            VecItem e = pipe.front();
            pipe.pop_front();
            checked++;
            if (dut->wb_data_o != e.exp.data || dut->wb_fflags_o != e.exp.fflags ||
                dut->wb_prd_fp_o != e.prd || dut->wb_rob_idx_o != e.rob_idx || dut->wb_rob_epoch_o != e.rob_epoch) {
                mismatches++;
                if (mismatches <= 20) {
                    std::fprintf(stderr,
                        "[FMA MISMATCH #%llu] subop=%u rm=%u a=%016llx b=%016llx c=%016llx | "
                        "DUT=%016llx fl=%02x | EXP=%016llx fl=%02x\n",
                        (unsigned long long)mismatches, e.subop, e.fcsr_frm,
                        (unsigned long long)e.rs1, (unsigned long long)e.rs2, (unsigned long long)e.rs3,
                        (unsigned long long)dut->wb_data_o, (unsigned)dut->wb_fflags_o,
                        (unsigned long long)e.exp.data, (unsigned)e.exp.fflags);
                }
            }
        }
    };

    // -------------------------------------------------------------------------
    // Bucket 1: Directed Issue #11A, #11B, #11C vectors across all 5 rounding modes
    // -------------------------------------------------------------------------
    for (uint8_t rm = 0; rm < 5; ++rm) {
        // 11A: 7*7+15, 7*7+16, 1.5*1.5+4.0 (SP & DP)
        push_vec(FP_FMADD_S, rm, box_sp(f32_bits(7.0f)), box_sp(f32_bits(7.0f)), box_sp(f32_bits(15.0f)));
        push_vec(FP_FMADD_S, rm, box_sp(f32_bits(7.0f)), box_sp(f32_bits(7.0f)), box_sp(f32_bits(16.0f)));
        push_vec(FP_FMADD_S, rm, box_sp(f32_bits(1.5f)), box_sp(f32_bits(1.5f)), box_sp(f32_bits(4.0f)));
        push_vec(FP_FMADD_D, rm, f64_bits(7.0), f64_bits(7.0), f64_bits(15.0));
        push_vec(FP_FMADD_D, rm, f64_bits(7.0), f64_bits(7.0), f64_bits(16.0));
        push_vec(FP_FMADD_D, rm, f64_bits(1.5), f64_bits(1.5), f64_bits(4.0));
        // 11B: Inf*0 + qNaN (SP & DP), Inf*0 + non-boxed SP (NV=1), Inf * non-boxed SP + c (NV=0)
        uint64_t sp_inf = box_sp(0x7F800000u), sp_ninf = box_sp(0xFF800000u);
        uint64_t sp_zero = box_sp(0x00000000u), sp_nzero = box_sp(0x80000000u);
        uint64_t sp_qnan = box_sp(0x7FC00000u), sp_unboxed = 0x000000003F800000ULL;
        uint64_t dp_inf = 0x7FF0000000000000ULL, dp_zero = 0ULL, dp_qnan = FP64_QNAN;
        push_vec(FP_FMADD_S, rm, sp_inf, sp_zero, sp_qnan);
        push_vec(FP_FMADD_S, rm, sp_zero, sp_ninf, sp_qnan);
        push_vec(FP_FMADD_S, rm, sp_inf, sp_nzero, sp_unboxed);
        push_vec(FP_FMADD_S, rm, sp_inf, sp_unboxed, box_sp(f32_bits(1.5f)));
        push_vec(FP_FMADD_S, rm, sp_unboxed, sp_zero, box_sp(f32_bits(1.5f)));
        push_vec(FP_FMADD_D, rm, dp_inf, dp_zero, dp_qnan);
        push_vec(FP_FMADD_D, rm, dp_zero, dp_inf, dp_qnan);
        // 11C: exact 0x14c2c200 * 0x1f284000
        push_vec(FP_FMUL_S, rm, box_sp(0x14c2c200u), box_sp(0x1f284000u), 0, (rm & 1));
        push_vec(FP_FMADD_S, rm, box_sp(0x14c2c200u), box_sp(0x1f284000u), box_sp(0x00000000u));
        special_cnt += 15;
    }

    // -------------------------------------------------------------------------
    // Bucket 2: Dense carry-out sums crossing 4*2^exp_prod (150k SP + 150k DP)
    // -------------------------------------------------------------------------
    for (int i = 0; i < 150000; ++i) {
        uint8_t rm = i % 5;
        uint8_t exp_a = 10 + (rng() % 220);
        uint8_t exp_b = 10 + (rng() % 220);
        // Mantissa in [1.5, 2.0) -> product in [2.25, 4.0)
        uint32_t ma = 0x00400000u | (rng() & 0x003FFFFFu);
        uint32_t mb = 0x00400000u | (rng() & 0x003FFFFFu);
        int exp_p = static_cast<int>(exp_a) + static_cast<int>(exp_b) - 127;
        int exp_c = exp_p + static_cast<int>((rng() % 5) - 2); // exp_diff in [-2, +2]
        if (exp_c < 1) exp_c = 1;
        if (exp_c > 254) exp_c = 254;
        uint32_t mc = rng() & 0x007FFFFFu;
        uint32_t sa = (rng() & 1) ? 0x80000000u : 0;
        uint32_t sb = (rng() & 1) ? 0x80000000u : 0;
        uint32_t sc = (sa ^ sb) ^ ((rng() & 7) == 0 ? 0x80000000u : 0); // mostly same sign for carry-out
        uint32_t a = sa | (static_cast<uint32_t>(exp_a) << 23) | ma;
        uint32_t b = sb | (static_cast<uint32_t>(exp_b) << 23) | mb;
        uint32_t c = sc | (static_cast<uint32_t>(exp_c) << 23) | mc;
        uint8_t op = (i & 3) == 0 ? FP_FMADD_S : ((i & 3) == 1 ? FP_FMSUB_S : ((i & 3) == 2 ? FP_FNMADD_S : FP_FNMSUB_S));
        push_vec(op, rm, box_sp(a), box_sp(b), box_sp(c), (i & 15) == 0);
        carry_out_sp++;
    }
    for (int i = 0; i < 150000; ++i) {
        uint8_t rm = i % 5;
        uint64_t exp_a = 100 + (rng() % 1800);
        uint64_t exp_b = 100 + (rng() % 1800);
        uint64_t ma = (1ULL << 51) | (rng() & ((1ULL << 51) - 1));
        uint64_t mb = (1ULL << 51) | (rng() & ((1ULL << 51) - 1));
        int exp_p = static_cast<int>(exp_a) + static_cast<int>(exp_b) - 1023;
        int exp_c = exp_p + static_cast<int>((rng() % 5) - 2);
        if (exp_c < 1) exp_c = 1;
        if (exp_c > 2046) exp_c = 2046;
        uint64_t mc = rng() & ((1ULL << 52) - 1);
        uint64_t sa = (rng() & 1) ? (1ULL << 63) : 0;
        uint64_t sb = (rng() & 1) ? (1ULL << 63) : 0;
        uint64_t sc = (sa ^ sb) ^ ((rng() & 7) == 0 ? (1ULL << 63) : 0);
        uint64_t a = sa | (exp_a << 52) | ma;
        uint64_t b = sb | (exp_b << 52) | mb;
        uint64_t c = sc | (static_cast<uint64_t>(exp_c) << 52) | mc;
        uint8_t op = (i & 3) == 0 ? FP_FMADD_D : ((i & 3) == 1 ? FP_FMSUB_D : ((i & 3) == 2 ? FP_FNMADD_D : FP_FNMSUB_D));
        push_vec(op, rm, a, b, c, (i & 15) == 0);
        carry_out_dp++;
    }

    // -------------------------------------------------------------------------
    // Bucket 3: Dense SP subnormals with rshift_sp in [1..28] (esp. [20..27]) (200k)
    // -------------------------------------------------------------------------
    for (int i = 0; i < 200000; ++i) {
        uint8_t rm = i % 5;
        // Target prod exponent in [-154 .. -126] so rshift_sp = 1 - (exp + 127) in [0..28]
        int target_e = -153 + (i % 28); // biased exp_prod in [-26 .. +1]
        int ea_unb = -60 - (rng() % 30);
        int eb_unb = target_e - ea_unb;
        int ea = ea_unb + 127;
        int eb = eb_unb + 127;
        if (ea < 0) ea = 0; if (ea > 254) ea = 254;
        if (eb < 0) eb = 0; if (eb > 254) eb = 254;
        uint32_t a = ((rng() & 1) ? 0x80000000u : 0) | (static_cast<uint32_t>(ea) << 23) | (rng() & 0x7FFFFFu);
        uint32_t b = ((rng() & 1) ? 0x80000000u : 0) | (static_cast<uint32_t>(eb) << 23) | (rng() & 0x7FFFFFu);
        if ((i & 1) == 0) {
            push_vec(FP_FMUL_S, rm, box_sp(a), box_sp(b), 0);
        } else {
            uint32_t c = ((rng() & 1) ? 0x80000000u : 0) | (rng() & 0x00FFFFFFu); // subnormal or tiny normal
            push_vec(FP_FMADD_S, rm, box_sp(a), box_sp(b), box_sp(c));
        }
        sp_subnorm_cnt++;
    }

    // -------------------------------------------------------------------------
    // Bucket 4: Exact & near cancellation + DP subnormals + special cases (150k)
    // -------------------------------------------------------------------------
    for (int i = 0; i < 100000; ++i) {
        uint8_t rm = i % 5;
        if (i < 50000) {
            uint8_t ea = 30 + (rng() % 180);
            uint8_t eb = 30 + (rng() % 180);
            uint32_t a = ((rng() & 1) ? 0x80000000u : 0) | (static_cast<uint32_t>(ea) << 23) | (rng() & 0x7FFFFFu);
            uint32_t b = ((rng() & 1) ? 0x80000000u : 0) | (static_cast<uint32_t>(eb) << 23) | (rng() & 0x7FFFFFu);
            float fa, fb;
            std::memcpy(&fa, &a, 4); std::memcpy(&fb, &b, 4);
            float prod = fa * fb;
            uint32_t pbits = f32_bits(prod);
            // Perturb c near -prod by +/- small ULP offset for deep cancellation!
            uint32_t c = (pbits ^ 0x80000000u) ^ (static_cast<uint32_t>(rng() & 0xFFu));
            push_vec(FP_FMADD_S, rm, box_sp(a), box_sp(b), box_sp(c));
        } else {
            uint64_t ea = 200 + (rng() % 1600);
            uint64_t eb = 200 + (rng() % 1600);
            uint64_t a = ((rng() & 1) ? (1ULL << 63) : 0) | (ea << 52) | (rng() & ((1ULL << 52) - 1));
            uint64_t b = ((rng() & 1) ? (1ULL << 63) : 0) | (eb << 52) | (rng() & ((1ULL << 52) - 1));
            double da, db;
            std::memcpy(&da, &a, 8); std::memcpy(&db, &b, 8);
            double prod = da * db;
            uint64_t pbits = f64_bits(prod);
            uint64_t c = (pbits ^ (1ULL << 63)) ^ (rng() & 0xFFFFULL);
            push_vec(FP_FMADD_D, rm, a, b, c);
        }
    }
    for (int i = 0; i < 50000; ++i) {
        // DP subnormals + special-value combinations (Inf, 0, qNaN, sNaN, unboxed SP)
        uint8_t rm = i % 5;
        if (i < 35000) {
            int target_e = -1076 + (i % 56);
            int ea_unb = -520 - (rng() % 40);
            int eb_unb = target_e - ea_unb;
            int ea = ea_unb + 1023; if (ea < 0) ea = 0; if (ea > 2046) ea = 2046;
            int eb = eb_unb + 1023; if (eb < 0) eb = 0; if (eb > 2046) eb = 2046;
            uint64_t a = ((rng() & 1) ? (1ULL << 63) : 0) | (static_cast<uint64_t>(ea) << 52) | (rng() & ((1ULL << 52) - 1));
            uint64_t b = ((rng() & 1) ? (1ULL << 63) : 0) | (static_cast<uint64_t>(eb) << 52) | (rng() & ((1ULL << 52) - 1));
            uint64_t c = ((rng() & 1) ? (1ULL << 63) : 0) | (rng() & ((1ULL << 53) - 1));
            push_vec((i & 1) ? FP_FMUL_D : FP_FMADD_D, rm, a, b, c);
        } else {
            const uint64_t sp_specials[10] = {
                box_sp(0x00000000u), box_sp(0x80000000u), box_sp(0x7F800000u), box_sp(0xFF800000u),
                box_sp(0x7FC00000u), box_sp(0x7F800001u), box_sp(0x00000001u), box_sp(0x7F7FFFFFu),
                0x000000003F800000ULL, 0x1234567800000000ULL
            };
            const uint64_t dp_specials[8] = {
                0x0000000000000000ULL, 0x8000000000000000ULL, 0x7FF0000000000000ULL, 0xFFF0000000000000ULL,
                0x7FF8000000000000ULL, 0x7FF0000000000001ULL, 0x0000000000000001ULL, 0x7FEFFFFFFFFFFFFFULL
            };
            uint8_t op = all_ops[i % 14];
            if (op == FP_FADD_S || op == FP_FSUB_S || op == FP_FMUL_S ||
                op == FP_FMADD_S || op == FP_FMSUB_S || op == FP_FNMSUB_S || op == FP_FNMADD_S) {
                push_vec(op, rm, sp_specials[rng() % 10], sp_specials[rng() % 10], sp_specials[rng() % 10]);
            } else {
                push_vec(op, rm, dp_specials[rng() % 8], dp_specials[rng() % 8], dp_specials[rng() % 8]);
            }
            special_cnt++;
        }
    }

    // -------------------------------------------------------------------------
    // Bucket 5: Uniform random sweep across all 14 ops & 5 rounding modes up to target_vectors
    // -------------------------------------------------------------------------
    while (issued < target_vectors) {
        uint8_t op = all_ops[rng() % 14];
        uint8_t rm = rng() % 5;
        bool is_s = (op == FP_FADD_S || op == FP_FSUB_S || op == FP_FMUL_S ||
                     op == FP_FMADD_S || op == FP_FMSUB_S || op == FP_FNMSUB_S || op == FP_FNMADD_S);
        if (is_s) {
            uint64_t a = ((rng() & 63) == 0) ? rng() : box_sp(static_cast<uint32_t>(rng()));
            uint64_t b = ((rng() & 63) == 0) ? rng() : box_sp(static_cast<uint32_t>(rng()));
            uint64_t c = ((rng() & 63) == 0) ? rng() : box_sp(static_cast<uint32_t>(rng()));
            push_vec(op, rm, a, b, c, (rng() & 7) == 0);
        } else {
            push_vec(op, rm, rng(), rng(), rng(), (rng() & 7) == 0);
        }
    }

    // Drain pipeline
    dut->req_valid_i = 0;
    for (int d = 0; d < 16; ++d) {
        tick();
        if (dut->wb_valid_o) {
            VecItem e = pipe.front();
            pipe.pop_front();
            checked++;
            if (dut->wb_data_o != e.exp.data || dut->wb_fflags_o != e.exp.fflags ||
                dut->wb_prd_fp_o != e.prd || dut->wb_rob_idx_o != e.rob_idx || dut->wb_rob_epoch_o != e.rob_epoch) {
                mismatches++;
                if (mismatches <= 20) {
                    std::fprintf(stderr,
                        "[FMA MISMATCH #%llu] subop=%u rm=%u a=%016llx b=%016llx c=%016llx | "
                        "DUT=%016llx fl=%02x | EXP=%016llx fl=%02x\n",
                        (unsigned long long)mismatches, e.subop, e.fcsr_frm,
                        (unsigned long long)e.rs1, (unsigned long long)e.rs2, (unsigned long long)e.rs3,
                        (unsigned long long)dut->wb_data_o, (unsigned)dut->wb_fflags_o,
                        (unsigned long long)e.exp.data, (unsigned)e.exp.fflags);
                }
            }
        }
    }

    if (!pipe.empty()) {
        std::fprintf(stderr, "[FMA DIFF FAIL] %zu vectors remained unretired in pipeline!\n", pipe.size());
        mismatches++;
    }

    std::printf(
        "{\"status\":\"%s\",\"vectors_checked\":%llu,\"mismatches\":%llu,"
        "\"sp_vectors\":%llu,\"dp_vectors\":%llu,"
        "\"carry_out_sp\":%llu,\"carry_out_dp\":%llu,\"sp_subnorm_vectors\":%llu,\"special_vectors\":%llu,"
        "\"rm_counts\":[%llu,%llu,%llu,%llu,%llu]}\n",
        (mismatches == 0 && checked == issued) ? "PASS" : "FAIL",
        (unsigned long long)checked, (unsigned long long)mismatches,
        (unsigned long long)sp_count, (unsigned long long)dp_count,
        (unsigned long long)carry_out_sp, (unsigned long long)carry_out_dp,
        (unsigned long long)sp_subnorm_cnt, (unsigned long long)special_cnt,
        (unsigned long long)rm_counts[0], (unsigned long long)rm_counts[1],
        (unsigned long long)rm_counts[2], (unsigned long long)rm_counts[3],
        (unsigned long long)rm_counts[4]);

    delete dut;
    return (mismatches == 0 && checked == issued) ? 0 : 1;
}
