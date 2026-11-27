// =============================================================================
// Fursoy S3A-M1b Standalone Unit & Randomized Torture Testbench
// Target DUT: fursoy_s1_lsu_queues (compiled for SMP_COHERENCE_EN=0 and =1)
// =============================================================================
// Independent golden memory & program-order verification covering:
//   A. Multi-store SLF (exact, sub-word, partial-overlap stall + younger bypass,
//      async WB store-data wakeup, SQ wraparound youngest-store selection,
//      unresolved-SC stall, failed-SC non-forwarding)
//   B. Speculative load disambiguation (Stage M2 AGU & TRT CAMs) + retire allow
//   C. External coherence snoop-LQ replay (completed + in-flight S0 snoop)
//   D. LR/SC reservation lifecycle & SMP coherence-point SC acquire FSM
//   E. All 18 RV64A AMO ops (W & D) on both L1D-hit and MSHR-refill paths
//   F. Branch recovery squash & full architectural flush across ROB/SQ wrap
//   G. Multi-seed randomized OoO memory torture vs independent golden DRAM
// =============================================================================

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <iostream>
#include <map>
#include <random>
#include <vector>

#include "Vfursoy_s1_lsu_queues.h"
#include "verilated.h"

#ifndef TEST_SMP_EN
#define TEST_SMP_EN 0
#endif

namespace {

// Package constants matching fursoy_s1_pkg.sv
constexpr uint32_t ROB_DEPTH = 128;
constexpr uint32_t LQ_DEPTH  = 16;
constexpr uint32_t SQ_DEPTH  = 16;

constexpr uint8_t UOP_LOAD  = 9;
constexpr uint8_t UOP_STORE = 10;
constexpr uint8_t UOP_AMO   = 11;
constexpr uint8_t UOP_FENCE = 12;

constexpr uint8_t MEM_SIZE_BYTE   = 0;
constexpr uint8_t MEM_SIZE_HALF   = 1;
constexpr uint8_t MEM_SIZE_WORD   = 2;
constexpr uint8_t MEM_SIZE_DOUBLE = 3;

constexpr uint8_t MEM_LB    = 61;
constexpr uint8_t MEM_LBU   = 62;
constexpr uint8_t MEM_LH    = 63;
constexpr uint8_t MEM_LHU   = 64;
constexpr uint8_t MEM_LW    = 65;
constexpr uint8_t MEM_LWU   = 66;
constexpr uint8_t MEM_LD    = 67;
constexpr uint8_t MEM_SB    = 68;
constexpr uint8_t MEM_SH    = 69;
constexpr uint8_t MEM_SW    = 70;
constexpr uint8_t MEM_SD    = 71;
constexpr uint8_t MEM_LR_W  = 72;
constexpr uint8_t MEM_LR_D  = 73;
constexpr uint8_t MEM_SC_W  = 74;
constexpr uint8_t MEM_SC_D  = 75;
constexpr uint8_t AMO_SWAP_W = 76;
constexpr uint8_t AMO_SWAP_D = 77;
constexpr uint8_t AMO_ADD_W  = 78;
constexpr uint8_t AMO_ADD_D  = 79;
constexpr uint8_t AMO_XOR_W  = 80;
constexpr uint8_t AMO_XOR_D  = 81;
constexpr uint8_t AMO_AND_W  = 82;
constexpr uint8_t AMO_AND_D  = 83;
constexpr uint8_t AMO_OR_W   = 84;
constexpr uint8_t AMO_OR_D   = 85;
constexpr uint8_t AMO_MIN_W  = 86;
constexpr uint8_t AMO_MIN_D  = 87;
constexpr uint8_t AMO_MAX_W  = 88;
constexpr uint8_t AMO_MAX_D  = 89;
constexpr uint8_t AMO_MINU_W = 90;
constexpr uint8_t AMO_MINU_D = 91;
constexpr uint8_t AMO_MAXU_W = 92;
constexpr uint8_t AMO_MAXU_D = 93;
constexpr uint8_t MEM_FENCE  = 94;

constexpr uint64_t DRAM_BASE = 0x80000000ULL;

inline uint8_t byte_mask(uint64_t addr, uint8_t sz) {
    uint8_t base = (sz == MEM_SIZE_BYTE) ? 0x01 :
                   (sz == MEM_SIZE_HALF) ? 0x03 :
                   (sz == MEM_SIZE_WORD) ? 0x0F : 0xFF;
    return static_cast<uint8_t>(base << (addr & 7ULL));
}

inline uint64_t sext(uint64_t val, int bits) {
    uint64_t sign = 1ULL << (bits - 1);
    uint64_t mask = (bits == 64) ? ~0ULL : ((1ULL << bits) - 1ULL);
    val &= mask;
    return (val ^ sign) - sign;
}

inline uint64_t read_mem_fmt(const std::vector<uint8_t>& mem, uint64_t pa, uint8_t sz, bool sign_ext) {
    size_t off = static_cast<size_t>(pa - DRAM_BASE);
    uint64_t raw = 0;
    int nbytes = 1 << sz;
    for (int i = 0; i < nbytes; i++) {
        raw |= (static_cast<uint64_t>(mem[off + i]) << (8 * i));
    }
    if (!sign_ext || sz == MEM_SIZE_DOUBLE) return raw;
    return sext(raw, nbytes * 8);
}

inline void write_mem_masked(std::vector<uint8_t>& mem, uint64_t pa, uint8_t mask, uint64_t data_aligned) {
    size_t base = static_cast<size_t>((pa & ~7ULL) - DRAM_BASE);
    for (int b = 0; b < 8; b++) {
        if ((mask >> b) & 1) {
            mem[base + b] = static_cast<uint8_t>((data_aligned >> (8 * b)) & 0xFF);
        }
    }
}

inline uint64_t read_mem_dw(const std::vector<uint8_t>& mem, uint64_t pa) {
    size_t base = static_cast<size_t>((pa & ~7ULL) - DRAM_BASE);
    uint64_t dw = 0;
    for (int b = 0; b < 8; b++) {
        dw |= (static_cast<uint64_t>(mem[base + b]) << (8 * b));
    }
    return dw;
}

inline uint64_t format_load_from_dw(uint64_t dw, uint64_t pa, uint8_t sz, bool sign_ext) {
    int sh = static_cast<int>(pa & 7ULL) * 8;
    uint64_t v = dw >> sh;
    switch (sz) {
        case MEM_SIZE_BYTE:   return sign_ext ? sext(v, 8)  : (v & 0xFFULL);
        case MEM_SIZE_HALF:   return sign_ext ? sext(v, 16) : (v & 0xFFFFULL);
        case MEM_SIZE_WORD:   return sign_ext ? sext(v, 32) : (v & 0xFFFFFFFFULL);
        default:              return v;
    }
}

inline uint64_t ref_amo_op(uint8_t sub_op, uint64_t old_val, uint64_t rs2) {
    int32_t  o32s = static_cast<int32_t>(old_val & 0xFFFFFFFFULL);
    int32_t  r32s = static_cast<int32_t>(rs2 & 0xFFFFFFFFULL);
    uint32_t o32u = static_cast<uint32_t>(old_val & 0xFFFFFFFFULL);
    uint32_t r32u = static_cast<uint32_t>(rs2 & 0xFFFFFFFFULL);
    int64_t  o64s = static_cast<int64_t>(old_val);
    int64_t  r64s = static_cast<int64_t>(rs2);
    switch (sub_op) {
        case AMO_SWAP_W: return r32u;
        case AMO_SWAP_D: return rs2;
        case AMO_ADD_W:  return static_cast<uint32_t>(o32u + r32u);
        case AMO_ADD_D:  return old_val + rs2;
        case AMO_XOR_W:  return o32u ^ r32u;
        case AMO_XOR_D:  return old_val ^ rs2;
        case AMO_AND_W:  return o32u & r32u;
        case AMO_AND_D:  return old_val & rs2;
        case AMO_OR_W:   return o32u | r32u;
        case AMO_OR_D:   return old_val | rs2;
        case AMO_MIN_W:  return static_cast<uint32_t>(o32s < r32s ? o32s : r32s);
        case AMO_MIN_D:  return static_cast<uint64_t>(o64s < r64s ? o64s : r64s);
        case AMO_MAX_W:  return static_cast<uint32_t>(o32s > r32s ? o32s : r32s);
        case AMO_MAX_D:  return static_cast<uint64_t>(o64s > r64s ? o64s : r64s);
        case AMO_MINU_W: return o32u < r32u ? o32u : r32u;
        case AMO_MINU_D: return old_val < rs2 ? old_val : rs2;
        case AMO_MAXU_W: return o32u > r32u ? o32u : r32u;
        case AMO_MAXU_D: return old_val > rs2 ? old_val : rs2;
        default:         return rs2;
    }
}

struct DutHarness {
    Vfursoy_s1_lsu_queues dut;
    uint64_t cycle = 0;

    void clear_inputs() {
        dut.flush_valid_i = 0;
        dut.recover_valid_i = 0;
        dut.recover_rob_idx_i = 0;
        dut.rob_head_i = 0;
        dut.rob_head_next_i = 1;
        dut.rename_ack_i = 0;

        dut.uop0_valid_i = 0; dut.uop0_class_i = 0; dut.uop0_subop_i = 0;
        dut.uop0_size_i = 0; dut.uop0_sign_ext_i = 0; dut.uop0_pnew_i = 0;
        dut.uop0_prs2_i = 0; dut.uop0_prs2_ready_i = 0; dut.uop0_rob_idx_i = 0;
        dut.uop0_rob_epoch_i = 0; dut.uop0_replay_safe_i = 0; dut.uop0_pc_i = 0;
        dut.uop0_is_fp_i = 0; dut.uop0_prd_fp_i = 0; dut.uop0_prs2_fp_i = 0;
        dut.uop0_prs2_fp_ready_i = 0;

        dut.uop1_valid_i = 0; dut.uop1_class_i = 0; dut.uop1_subop_i = 0;
        dut.uop1_size_i = 0; dut.uop1_sign_ext_i = 0; dut.uop1_pnew_i = 0;
        dut.uop1_prs2_i = 0; dut.uop1_prs2_ready_i = 0; dut.uop1_rob_idx_i = 0;
        dut.uop1_rob_epoch_i = 0; dut.uop1_replay_safe_i = 0; dut.uop1_pc_i = 0;
        dut.uop1_is_fp_i = 0; dut.uop1_prd_fp_i = 0; dut.uop1_prs2_fp_i = 0;
        dut.uop1_prs2_fp_ready_i = 0;

        dut.agu_valid_i = 0; dut.agu_is_store_i = 0; dut.agu_lq_idx_i = 0;
        dut.agu_sq_idx_i = 0; dut.agu_sub_op_i = 0; dut.agu_size_i = 0;
        dut.agu_sign_ext_i = 0; dut.agu_va_i = 0; dut.agu_byte_mask_i = 0;
        dut.agu_align_fault_i = 0; dut.agu_exc_cause_i = 0;
        dut.dtlb_hit_i = 0; dut.dtlb_pa_i = 0; dut.dtlb_page_fault_i = 0;
        dut.dtlb_access_fault_i = 0; dut.trt_assigned_tr_id_i = 0;
        dut.trt_alloc_ready_i = 1;

        dut.agu1_valid_i = 0; dut.agu1_lq_idx_i = 0; dut.agu1_va_i = 0;
        dut.agu1_byte_mask_i = 0; dut.agu1_align_fault_i = 0; dut.agu1_exc_cause_i = 0;
        dut.dtlb1_hit_i = 0; dut.dtlb1_pa_i = 0; dut.dtlb1_page_fault_i = 0;
        dut.dtlb1_access_fault_i = 0;

        dut.trt_delivery_valid_i = 0; dut.trt_delivery_is_store_i = 0;
        dut.trt_delivery_q_idx_i = 0; dut.trt_delivery_pa_i = 0;
        dut.trt_delivery_page_fault_i = 0; dut.trt_delivery_access_fault_i = 0;
        dut.trt_delivery_rob_idx_i = 0; dut.trt_delivery_rob_epoch_i = 0;

        dut.prf_r5_data_i = 0;
        dut.wb0_valid_i = 0; dut.wb0_comp_ack_i = 0; dut.wb0_pnew_i = 0; dut.wb0_data_i = 0;
        dut.wb1_valid_i = 0; dut.wb1_comp_ack_i = 0; dut.wb1_pnew_i = 0; dut.wb1_data_i = 0;
        dut.wb2_valid_i = 0; dut.wb2_comp_ack_i = 0; dut.wb2_comp_exception_i = 0; dut.wb2_pnew_i = 0; dut.wb2_data_i = 0;
        dut.wb3_valid_i = 0; dut.wb3_comp_ack_i = 0; dut.wb3_comp_exception_i = 0; dut.wb3_pnew_i = 0; dut.wb3_data_i = 0;
        dut.fprf_r3_data_i = 0;
        dut.wb0_fp_valid_i = 0; dut.wb0_fp_paddr_i = 0; dut.wb0_fp_data_i = 0;

        dut.l1d_load0_req_ready_i = 1;
        dut.l1d_load0_rsp_valid_i = 0; dut.l1d_load0_rsp_lq_idx_i = 0;
        dut.l1d_load0_rsp_hit_i = 0; dut.l1d_load0_rsp_data_i = 0; dut.l1d_load0_rsp_mshr_id_i = 0;
        dut.l1d_load0_rsp_is_amo_i = 0; dut.l1d_load0_rsp_snoop_killed_i = 0; dut.l1d_load0_rsp_retry_i = 0;
        dut.l1d_load1_req_ready_i = 1;
        dut.l1d_load1_rsp_valid_i = 0; dut.l1d_load1_rsp_lq_idx_i = 0;
        dut.l1d_load1_rsp_hit_i = 0; dut.l1d_load1_rsp_data_i = 0; dut.l1d_load1_rsp_mshr_id_i = 0;
        dut.l1d_load1_rsp_snoop_killed_i = 0; dut.l1d_load1_rsp_retry_i = 0;

        dut.mshr_refill_valid_i = 0; dut.mshr_refill_lq_idx_i = 0;
        dut.mshr_refill_pnew_i = 0; dut.mshr_refill_rob_idx_i = 0;
        dut.mshr_refill_rob_epoch_i = 0; dut.mshr_refill_data_i = 0;

        dut.l1d_store_drain_ready_i = 1;
        dut.l1d_store_drain_done_i = 0;
        dut.l1d_quiescent_i = 1;

        dut.l1d_sc_acquire_accepted_i = 0;
        dut.l1d_sc_acquire_done_i = 0;
        dut.l1d_sc_acquire_ok_i = 0;
        dut.irq_pending_i = 0;

        dut.retire_valid_i = 0;
        for (int i = 0; i < 2; i++) {
            dut.retire_pnew_i[i] = 0;
            dut.retire_pc_i[i] = 0;
            dut.retire_rob_idx_i[i] = 0;
            dut.retire_epoch_i[i] = 0;
        }
        dut.comp_ack_i = 1;
        dut.p3_comp_ack_i = 1;

        dut.snoop_req_valid_i = 0; dut.snoop_req_addr_i = 0; dut.snoop_req_type_i = 0;
        dut.snoop_req_ready_i = 1;
        dut.l1d_snoop_s0_valid_i = 0; dut.l1d_snoop_s0_addr_i = 0; dut.l1d_snoop_s0_do_inv_i = 0;

        dut.mmio_req_ready_i = 1;
        dut.mmio_rsp_valid_i = 0; dut.mmio_rsp_rdata_i = 0; dut.mmio_rsp_error_i = 0;
    }

    void eval() { dut.eval(); }

    void tick() {
        dut.clk_i = 1;
        dut.eval();
        dut.clk_i = 0;
        dut.eval();
        cycle++;
    }

    void reset() {
        clear_inputs();
        dut.rst_i = 1;
        dut.clk_i = 0;
        dut.eval();
        for (int i = 0; i < 3; i++) tick();
        dut.rst_i = 0;
        dut.eval();
    }
};

// =============================================================================
// Directed Suite A: Multi-Store SLF, Partial Overlap Bypass, Async WB, Wraparound
// =============================================================================
void test_directed_slf_and_wraparound() {
    DutHarness h;
    h.reset();
    std::vector<uint8_t> mem(4096, 0);
    // Pre-fill memory at 0x8000_0000 with known pattern
    for (size_t i = 0; i < mem.size(); i++) mem[i] = static_cast<uint8_t>(0xA0 + (i & 0x1F));

    uint8_t rob_head = 0;
    uint8_t rob_tail = 0;

    // 1) Wrap SQ pointers past 15 -> 0 by allocating, resolving, retiring, and draining 14 dummy stores
    for (int k = 0; k < 14; k++) {
        uint64_t pa = DRAM_BASE + 0x100 + (k * 8);
        h.clear_inputs();
        h.dut.rob_head_i = rob_head;
        h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
        h.dut.uop0_valid_i = 1;
        h.dut.uop0_class_i = UOP_STORE;
        h.dut.uop0_subop_i = MEM_SD;
        h.dut.uop0_size_i = MEM_SIZE_DOUBLE;
        h.dut.uop0_prs2_ready_i = 1;
        h.dut.prf_r5_data_i = 0x1111000000000000ULL + k;
        h.dut.uop0_rob_idx_i = rob_tail;
        h.dut.uop0_rob_epoch_i = 1;
        h.dut.rename_ack_i = 1;
        h.eval();
        uint8_t sq_slot = h.dut.alloc_sq_slot0_o;
        h.tick();

        // Resolve PA
        h.clear_inputs();
        h.dut.rob_head_i = rob_head;
        h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
        h.dut.agu_valid_i = 1;
        h.dut.agu_is_store_i = 1;
        h.dut.agu_sq_idx_i = sq_slot;
        h.dut.agu_va_i = pa;
        h.dut.agu_byte_mask_i = 0xFF;
        h.dut.dtlb_hit_i = 1;
        h.dut.dtlb_pa_i = pa;
        h.tick();

        // Wait completion then retire & drain
        for (int cyc = 0; cyc < 10; cyc++) {
            h.clear_inputs();
            h.dut.rob_head_i = rob_head;
            h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
            h.eval();
            if (h.dut.comp_valid_o && h.dut.comp_rob_idx_o == rob_tail) {
                h.tick();
                break;
            }
            h.tick();
        }
        // Retire
        h.clear_inputs();
        h.dut.rob_head_i = rob_head;
        h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
        h.dut.retire_valid_i = 1;
        h.dut.retire_rob_idx_i[0] = rob_tail;
        h.dut.retire_epoch_i[0] = 1;
        h.tick();
        rob_head = (rob_head + 1) & 0x7F;
        rob_tail = (rob_tail + 1) & 0x7F;

        // Drain
        bool drained = false;
        for (int cyc = 0; cyc < 10; cyc++) {
            h.clear_inputs();
            h.dut.rob_head_i = rob_head;
            h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
            h.eval();
            if (h.dut.l1d_store_drain_valid_o) {
                write_mem_masked(mem, h.dut.l1d_store_drain_pa_o, h.dut.l1d_store_drain_mask_o, h.dut.l1d_store_drain_data_o);
                h.dut.l1d_store_drain_done_i = 1;
                h.tick();
                drained = true;
                break;
            }
            h.tick();
        }
        assert(drained && "Wraparound warmup store failed to drain");
    }

    // Now SQ drain_head & tail == 14! Allocate 3 overlapping stores to DRAM_BASE+0x40 at SQ slots 14, 15, 0 (wraparound!)
    // Store 0 (slot 14): SD 0x0123456789ABCDEF (data ready immediately)
    // Store 1 (slot 15): SW 0xCAFEBABE at +0 (data NOT ready -> arrives via WB1 pnew=42)
    // Store 2 (slot  0): SH 0xBEEF     at +2 (data ready immediately)
    // Load  0 (older):   LHU at +2 -> MUST forward 0xBEEF from slot 0 (wrapped youngest!), NOT slot 14 or 15!
    // Load  1 (younger): LW  at +0 -> partial overlap with slot 0 (bytes 2..3 vs 0..3) -> MUST stall via lq_fwd_blocked_q!
    // Load  2 (younger): LD  at +0x80 (independent!) -> MUST bypass stalled Load 1 and issue to L1D!
    uint64_t pa_base = DRAM_BASE + 0x40;
    uint64_t pa_ind  = DRAM_BASE + 0x80;
    uint8_t s0_rob = rob_tail; rob_tail = (rob_tail + 1) & 0x7F;
    uint8_t s1_rob = rob_tail; rob_tail = (rob_tail + 1) & 0x7F;
    uint8_t s2_rob = rob_tail; rob_tail = (rob_tail + 1) & 0x7F;
    uint8_t l0_rob = rob_tail; rob_tail = (rob_tail + 1) & 0x7F;
    uint8_t l1_rob = rob_tail; rob_tail = (rob_tail + 1) & 0x7F;
    uint8_t l2_rob = rob_tail; rob_tail = (rob_tail + 1) & 0x7F;

    // Alloc S0 (slot 14) & S1 (slot 15)
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.uop0_valid_i = 1; h.dut.uop0_class_i = UOP_STORE; h.dut.uop0_subop_i = MEM_SD;
    h.dut.uop0_size_i = MEM_SIZE_DOUBLE; h.dut.uop0_prs2_ready_i = 1; h.dut.prf_r5_data_i = 0x0123456789ABCDEFULL;
    h.dut.uop0_rob_idx_i = s0_rob; h.dut.uop0_rob_epoch_i = 1;
    h.dut.uop1_valid_i = 1; h.dut.uop1_class_i = UOP_STORE; h.dut.uop1_subop_i = MEM_SW;
    h.dut.uop1_size_i = MEM_SIZE_WORD; h.dut.uop1_prs2_i = 42; h.dut.uop1_prs2_ready_i = 0;
    h.dut.uop1_rob_idx_i = s1_rob; h.dut.uop1_rob_epoch_i = 1;
    h.dut.rename_ack_i = 3;
    h.eval();
    uint8_t sq0 = h.dut.alloc_sq_slot0_o;
    uint8_t sq1 = h.dut.alloc_sq_slot1_o;
    assert(sq0 == 14 && sq1 == 15);
    h.tick();

    // Alloc S2 (slot 0 — WRAPPED!) & L0 (LHU +2)
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.uop0_valid_i = 1; h.dut.uop0_class_i = UOP_STORE; h.dut.uop0_subop_i = MEM_SH;
    h.dut.uop0_size_i = MEM_SIZE_HALF; h.dut.uop0_prs2_ready_i = 1; h.dut.prf_r5_data_i = 0xBEEFULL;
    h.dut.uop0_rob_idx_i = s2_rob; h.dut.uop0_rob_epoch_i = 1;
    h.dut.uop1_valid_i = 1; h.dut.uop1_class_i = UOP_LOAD; h.dut.uop1_subop_i = MEM_LHU;
    h.dut.uop1_size_i = MEM_SIZE_HALF; h.dut.uop1_sign_ext_i = 0; h.dut.uop1_pnew_i = 50;
    h.dut.uop1_rob_idx_i = l0_rob; h.dut.uop1_rob_epoch_i = 1;
    h.dut.rename_ack_i = 3;
    h.eval();
    uint8_t sq2 = h.dut.alloc_sq_slot0_o;
    uint8_t lq0 = h.dut.alloc_lq_slot0_o;
    assert(sq2 == 0);
    h.tick();

    // Alloc L1 (LW +0, partial overlap with S2!) & L2 (LD +0x80, independent!)
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.uop0_valid_i = 1; h.dut.uop0_class_i = UOP_LOAD; h.dut.uop0_subop_i = MEM_LWU;
    h.dut.uop0_size_i = MEM_SIZE_WORD; h.dut.uop0_sign_ext_i = 0; h.dut.uop0_pnew_i = 51;
    h.dut.uop0_rob_idx_i = l1_rob; h.dut.uop0_rob_epoch_i = 1;
    h.dut.uop1_valid_i = 1; h.dut.uop1_class_i = UOP_LOAD; h.dut.uop1_subop_i = MEM_LD;
    h.dut.uop1_size_i = MEM_SIZE_DOUBLE; h.dut.uop1_sign_ext_i = 0; h.dut.uop1_pnew_i = 52;
    h.dut.uop1_rob_idx_i = l2_rob; h.dut.uop1_rob_epoch_i = 1;
    h.dut.rename_ack_i = 3;
    h.eval();
    uint8_t lq1 = h.dut.alloc_lq_slot0_o;
    uint8_t lq2 = h.dut.alloc_lq_slot1_o;
    h.tick();

    // Resolve all 3 store PAs FIRST, then all 3 load PAs (testing pure SLF youngest-store selection)
    // Cycle 1: S0 via AGU0
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.agu_valid_i = 1; h.dut.agu_is_store_i = 1; h.dut.agu_sq_idx_i = sq0;
    h.dut.agu_va_i = pa_base; h.dut.agu_byte_mask_i = 0xFF; h.dut.dtlb_hit_i = 1; h.dut.dtlb_pa_i = pa_base;
    h.tick();

    // Cycle 2: S1 via AGU0 (Note: S1 data still missing)
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.agu_valid_i = 1; h.dut.agu_is_store_i = 1; h.dut.agu_sq_idx_i = sq1;
    h.dut.agu_va_i = pa_base; h.dut.agu_byte_mask_i = 0x0F; h.dut.dtlb_hit_i = 1; h.dut.dtlb_pa_i = pa_base;
    h.tick();

    // Cycle 3: S2 via AGU0, L0 via AGU1
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.agu_valid_i = 1; h.dut.agu_is_store_i = 1; h.dut.agu_sq_idx_i = sq2;
    h.dut.agu_va_i = pa_base + 2; h.dut.agu_byte_mask_i = byte_mask(pa_base + 2, MEM_SIZE_HALF); h.dut.dtlb_hit_i = 1; h.dut.dtlb_pa_i = pa_base + 2;
    h.dut.agu1_valid_i = 1; h.dut.agu1_lq_idx_i = lq0; h.dut.agu1_va_i = pa_base + 2;
    h.dut.agu1_byte_mask_i = byte_mask(pa_base + 2, MEM_SIZE_HALF); h.dut.dtlb1_hit_i = 1; h.dut.dtlb1_pa_i = pa_base + 2;
    h.tick();

    // Cycle 4: L1 via AGU0, L2 via AGU1
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.agu_valid_i = 1; h.dut.agu_is_store_i = 0; h.dut.agu_lq_idx_i = lq1;
    h.dut.agu_va_i = pa_base; h.dut.agu_byte_mask_i = 0x0F; h.dut.dtlb_hit_i = 1; h.dut.dtlb_pa_i = pa_base;
    h.dut.agu1_valid_i = 1; h.dut.agu1_lq_idx_i = lq2; h.dut.agu1_va_i = pa_ind;
    h.dut.agu1_byte_mask_i = 0xFF; h.dut.dtlb1_hit_i = 1; h.dut.dtlb1_pa_i = pa_ind;
    h.tick();

    // Now run cycles: verify L0 forwards 0xBEEF from wrapped SQ0; L1 stalls on partial overlap with S2;
    // AND L2 bypasses L1 and issues to L1D while L1 is still blocked!
    bool l0_got_comp = false;
    uint64_t l0_val = 0;
    bool l2_issued_before_l1_unblocked = false;
    bool l2_got_comp = false;
    uint64_t l2_val = 0;
    bool l1_got_comp = false;
    bool s1_wb_sent = false;
    bool s0_comp = false, s1_comp = false, s2_comp = false;

    for (int cyc = 0; cyc < 30; cyc++) {
        h.clear_inputs();
        h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
        // Deliver S1 store data asynchronously via WB1 at cyc == 5
        if (cyc == 5 && !s1_wb_sent) {
            h.dut.wb1_valid_i = 1;
            h.dut.wb1_comp_ack_i = 1;
            h.dut.wb1_pnew_i = 42;
            h.dut.wb1_data_i = 0xCAFEBABEULL;
            s1_wb_sent = true;
        }
        h.eval();
        // Service L1D load requests immediately with 0-cycle hit response
        if (h.dut.l1d_load0_req_valid_o && !h.dut.l1d_load0_req_is_amo_o) {
            if (h.dut.l1d_load0_req_lq_idx_o == lq2 && !l1_got_comp) {
                l2_issued_before_l1_unblocked = true;
            }
            uint64_t dw = read_mem_dw(mem, h.dut.l1d_load0_req_pa_o);
            h.dut.l1d_load0_rsp_valid_i = 1;
            h.dut.l1d_load0_rsp_hit_i = 1;
            h.dut.l1d_load0_rsp_lq_idx_i = h.dut.l1d_load0_req_lq_idx_o;
            h.dut.l1d_load0_rsp_data_i = format_load_from_dw(dw, h.dut.l1d_load0_req_pa_o, h.dut.l1d_load0_req_size_o, h.dut.l1d_load0_req_sign_ext_o);
        }
        if (h.dut.l1d_load1_req_valid_o) {
            if (h.dut.l1d_load1_req_lq_idx_o == lq2 && !l1_got_comp) {
                l2_issued_before_l1_unblocked = true;
            }
            uint64_t dw = read_mem_dw(mem, h.dut.l1d_load1_req_pa_o);
            h.dut.l1d_load1_rsp_valid_i = 1;
            h.dut.l1d_load1_rsp_hit_i = 1;
            h.dut.l1d_load1_rsp_lq_idx_i = h.dut.l1d_load1_req_lq_idx_o;
            h.dut.l1d_load1_rsp_data_i = format_load_from_dw(dw, h.dut.l1d_load1_req_pa_o, h.dut.l1d_load1_req_size_o, h.dut.l1d_load1_req_sign_ext_o);
        }
        h.eval(); // Re-eval so S3A-M2b [P1-1] M2->p2/p3 direct WB bypass is observable before posedge!
        // Check completions
        auto check_comp = [&](bool v, uint8_t ridx, uint64_t data) {
            if (!v) return;
            if (ridx == s0_rob) s0_comp = true;
            if (ridx == s1_rob) s1_comp = true;
            if (ridx == s2_rob) s2_comp = true;
            if (ridx == l0_rob) { l0_got_comp = true; l0_val = data; }
            if (ridx == l1_rob) { l1_got_comp = true; }
            if (ridx == l2_rob) { l2_got_comp = true; l2_val = data; }
        };
        check_comp(h.dut.comp_valid_o, h.dut.comp_rob_idx_o, h.dut.wb_data_o);
        check_comp(h.dut.p3_comp_valid_o, h.dut.p3_comp_rob_idx_o, h.dut.p3_wb_data_o);
        h.tick();
        if (l0_got_comp && l2_got_comp && s0_comp && s1_comp && s2_comp) break;
    }

    assert(l0_got_comp && "L0 did not complete via SLF");
    assert(l0_val == 0xBEEFULL && "L0 did not forward youngest wrapped SQ0 value 0xBEEF!");
    assert(l2_issued_before_l1_unblocked && "Younger independent L2 did not bypass partial-overlap stalled L1!");
    assert(l2_got_comp && l2_val == read_mem_fmt(mem, pa_ind, MEM_SIZE_DOUBLE, false));
    assert(!l1_got_comp && "L1 must remain stalled while partial-overlap S2 is undrained!");

    // Now retire & drain S0, S1, S2 -> L1 must wake up, read merged memory (0xBEEFBABE), and complete!
    uint8_t st_robs[3] = {s0_rob, s1_rob, s2_rob};
    for (int i = 0; i < 3; i++) {
        h.clear_inputs();
        h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
        h.dut.retire_valid_i = 1;
        h.dut.retire_rob_idx_i[0] = st_robs[i];
        h.dut.retire_epoch_i[0] = 1;
        h.tick();
        rob_head = (rob_head + 1) & 0x7F;
    }
    uint64_t l1_val = 0;
    for (int cyc = 0; cyc < 30; cyc++) {
        h.clear_inputs();
        h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
        h.eval();
        if (h.dut.l1d_store_drain_valid_o) {
            write_mem_masked(mem, h.dut.l1d_store_drain_pa_o, h.dut.l1d_store_drain_mask_o, h.dut.l1d_store_drain_data_o);
            h.dut.l1d_store_drain_done_i = 1;
        }
        if (h.dut.l1d_load0_req_valid_o && !h.dut.l1d_load0_req_is_amo_o) {
            uint64_t dw = read_mem_dw(mem, h.dut.l1d_load0_req_pa_o);
            h.dut.l1d_load0_rsp_valid_i = 1;
            h.dut.l1d_load0_rsp_hit_i = 1;
            h.dut.l1d_load0_rsp_lq_idx_i = h.dut.l1d_load0_req_lq_idx_o;
            h.dut.l1d_load0_rsp_data_i = format_load_from_dw(dw, h.dut.l1d_load0_req_pa_o, h.dut.l1d_load0_req_size_o, h.dut.l1d_load0_req_sign_ext_o);
        }
        if (h.dut.l1d_load1_req_valid_o) {
            uint64_t dw = read_mem_dw(mem, h.dut.l1d_load1_req_pa_o);
            h.dut.l1d_load1_rsp_valid_i = 1;
            h.dut.l1d_load1_rsp_hit_i = 1;
            h.dut.l1d_load1_rsp_lq_idx_i = h.dut.l1d_load1_req_lq_idx_o;
            h.dut.l1d_load1_rsp_data_i = format_load_from_dw(dw, h.dut.l1d_load1_req_pa_o, h.dut.l1d_load1_req_size_o, h.dut.l1d_load1_req_sign_ext_o);
        }
        h.eval();
        if (h.dut.comp_valid_o && h.dut.comp_rob_idx_o == l1_rob) { l1_got_comp = true; l1_val = h.dut.wb_data_o; }
        if (h.dut.p3_comp_valid_o && h.dut.p3_comp_rob_idx_o == l1_rob) { l1_got_comp = true; l1_val = h.dut.p3_wb_data_o; }
        h.tick();
        if (l1_got_comp) break;
    }
    assert(l1_got_comp && "L1 did not wake up after overlapping stores drained");
    // S0 wrote 89ABCDEF, S1 overwrote low 4B with CAFEBABE, S2 overwrote bytes 2..3 with BEEF -> 0xBEEFBABE
    assert(l1_val == 0xBEEFBABEULL && "L1 merged post-drain value mismatch!");
    std::printf("  [PASS] Directed Suite A: Multi-store SLF, wraparound youngest, partial-overlap bypass, async WB\n");
}

// =============================================================================
// Directed Suite B & C: Stage M2 AGU/TRT Disambiguation & Snoop-LQ Replay
// =============================================================================
void test_directed_disambig_and_snoop() {
    for (int via_trt = 0; via_trt <= 1; via_trt++) {
        DutHarness h;
        h.reset();
        uint64_t pa = DRAM_BASE + 0x200;

        // Alloc Store (rob 0) and speculative Load (rob 1)
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
        h.dut.uop0_valid_i = 1; h.dut.uop0_class_i = UOP_STORE; h.dut.uop0_subop_i = MEM_SD;
        h.dut.uop0_size_i = MEM_SIZE_DOUBLE; h.dut.uop0_prs2_ready_i = 1; h.dut.prf_r5_data_i = 0xDEADBEEF12345678ULL;
        h.dut.uop0_rob_idx_i = 0; h.dut.uop0_rob_epoch_i = 1;
        h.dut.uop1_valid_i = 1; h.dut.uop1_class_i = UOP_LOAD; h.dut.uop1_subop_i = MEM_LD;
        h.dut.uop1_size_i = MEM_SIZE_DOUBLE; h.dut.uop1_pnew_i = 60;
        h.dut.uop1_rob_idx_i = 1; h.dut.uop1_rob_epoch_i = 1; h.dut.uop1_replay_safe_i = 0;
        h.dut.rename_ack_i = 3;
        h.eval();
        uint8_t sq0 = h.dut.alloc_sq_slot0_o;
        uint8_t lq0 = h.dut.alloc_lq_slot0_o;
        h.tick();

        // Resolve Load PA first while Store PA is still unresolved -> speculative issue!
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
        h.dut.agu1_valid_i = 1; h.dut.agu1_lq_idx_i = lq0;
        h.dut.agu1_va_i = pa; h.dut.agu1_byte_mask_i = 0xFF;
        h.dut.dtlb1_hit_i = 1; h.dut.dtlb1_pa_i = pa;
        if (via_trt) {
            // Also send store AGU miss so it enters wait_trans for TRT delivery
            h.dut.agu_valid_i = 1; h.dut.agu_is_store_i = 1; h.dut.agu_sq_idx_i = sq0;
            h.dut.agu_va_i = pa; h.dut.agu_byte_mask_i = 0xFF; h.dut.dtlb_hit_i = 0;
        }
        h.tick();

        // Issue load speculatively to L1D and respond with stale data
        bool issued_spec = false;
        for (int cyc = 0; cyc < 6; cyc++) {
            h.clear_inputs();
            h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
            h.eval();
            if (h.dut.l1d_load0_req_valid_o) {
                issued_spec = true;
                h.dut.l1d_load0_rsp_valid_i = 1;
                h.dut.l1d_load0_rsp_hit_i = 1;
                h.dut.l1d_load0_rsp_lq_idx_i = h.dut.l1d_load0_req_lq_idx_o;
                h.dut.l1d_load0_rsp_data_i = 0x0000000011111111ULL;
                h.tick();
                break;
            }
            h.tick();
        }
        assert(issued_spec && "Speculative load did not issue ahead of unresolved store");

        // Verify retire1_allow is 0 while store PA is unresolved
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
        h.eval();
        assert(h.dut.lsu_retire1_allow_o == 0 && "Speculative load allowed to retire before older store resolved!");

        // Now resolve store PA (via AGU0 or TRT) to overlapping address -> M2 CAM -> M3 violation!
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
        if (!via_trt) {
            h.dut.agu_valid_i = 1; h.dut.agu_is_store_i = 1; h.dut.agu_sq_idx_i = sq0;
            h.dut.agu_va_i = pa; h.dut.agu_byte_mask_i = 0xFF; h.dut.dtlb_hit_i = 1; h.dut.dtlb_pa_i = pa;
        } else {
            h.dut.trt_delivery_valid_i = 1; h.dut.trt_delivery_is_store_i = 1;
            h.dut.trt_delivery_q_idx_i = sq0; h.dut.trt_delivery_pa_i = pa;
            h.dut.trt_delivery_rob_idx_i = 0; h.dut.trt_delivery_rob_epoch_i = 1;
        }
        h.tick();

        // Next cycle: M2 evaluates CAM; following cycle: M3 violation asserts!
        bool saw_viol = false;
        for (int cyc = 0; cyc < 5; cyc++) {
            h.clear_inputs();
            h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
            h.eval();
            if (h.dut.lsu_violation_valid_o) {
                assert(h.dut.lsu_violation_rob_idx_o == 1);
                assert(h.dut.lsu_violation_rob_epoch_o == 1);
                assert(h.dut.lsu_retire1_allow_o == 0);
                saw_viol = true;
            }
            h.tick();
        }
        assert(saw_viol && "Stage M2 disambiguation violation did not fire!");
    }

    // Suite C: External Coherence Snoop-LQ Replay (both snoop_req and SMP snoop_s0 in-flight)
    {
        DutHarness h;
        h.reset();
        uint64_t pa = DRAM_BASE + 0x340;

        // Alloc 2 loads to same cache line (rob 0 and rob 1)
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
        h.dut.uop0_valid_i = 1; h.dut.uop0_class_i = UOP_LOAD; h.dut.uop0_subop_i = MEM_LD;
        h.dut.uop0_size_i = MEM_SIZE_DOUBLE; h.dut.uop0_pnew_i = 70; h.dut.uop0_rob_idx_i = 0; h.dut.uop0_rob_epoch_i = 2;
        h.dut.uop1_valid_i = 1; h.dut.uop1_class_i = UOP_LOAD; h.dut.uop1_subop_i = MEM_LD;
        h.dut.uop1_size_i = MEM_SIZE_DOUBLE; h.dut.uop1_pnew_i = 71; h.dut.uop1_rob_idx_i = 1; h.dut.uop1_rob_epoch_i = 2;
        h.dut.rename_ack_i = 3;
        h.eval();
        uint8_t lq0 = h.dut.alloc_lq_slot0_o;
        uint8_t lq1 = h.dut.alloc_lq_slot1_o;
        h.tick();

        // Resolve both PAs
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
        h.dut.agu_valid_i = 1; h.dut.agu_is_store_i = 0; h.dut.agu_lq_idx_i = lq0;
        h.dut.agu_va_i = pa; h.dut.agu_byte_mask_i = 0xFF; h.dut.dtlb_hit_i = 1; h.dut.dtlb_pa_i = pa;
        h.dut.agu1_valid_i = 1; h.dut.agu1_lq_idx_i = lq1;
        h.dut.agu1_va_i = pa + 8; h.dut.agu1_byte_mask_i = 0xFF; h.dut.dtlb1_hit_i = 1; h.dut.dtlb1_pa_i = pa + 8;
        h.tick();

        // Issue both to L1D; under SMP_COHERENCE_EN=1 inject same-cycle snoop_s0 hit on lq1 response
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
        h.eval();
        assert(h.dut.l1d_load0_req_valid_o && h.dut.l1d_load1_req_valid_o);
        h.dut.l1d_load0_rsp_valid_i = 1; h.dut.l1d_load0_rsp_hit_i = 1;
        h.dut.l1d_load0_rsp_lq_idx_i = h.dut.l1d_load0_req_lq_idx_o; h.dut.l1d_load0_rsp_data_i = 0x1111;
        h.dut.l1d_load1_rsp_valid_i = 1; h.dut.l1d_load1_rsp_hit_i = 1;
        h.dut.l1d_load1_rsp_lq_idx_i = h.dut.l1d_load1_req_lq_idx_o; h.dut.l1d_load1_rsp_data_i = 0x2222;
#if TEST_SMP_EN
        h.dut.l1d_snoop_s0_valid_i = 1;
        h.dut.l1d_snoop_s0_do_inv_i = 1;
        h.dut.l1d_snoop_s0_addr_i = pa >> 6;
#endif
        h.tick();

        // Next cycle: check snoop_req_valid_i hits completed loads and reports oldest (rob 0)!
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
#if TEST_SMP_EN
        h.eval();
        // Same-cycle in-flight snoop_s0 must have latched m3_viol_valid_q for oldest matching rob 0!
        assert(h.dut.lsu_violation_valid_o == 1 && h.dut.lsu_violation_rob_idx_o == 0);
#endif
        h.dut.snoop_req_valid_i = 1;
        h.dut.snoop_req_addr_i = pa;
        h.dut.snoop_req_type_i = 1; // Invalidate
        h.eval();
        assert(h.dut.event_snoop_replay_o == 1);
        assert(h.dut.lsu_violation_valid_o == 1);
        assert(h.dut.lsu_violation_rob_idx_o == 0 && "Snoop replay must report oldest load (rob 0)!");
        assert(h.dut.lsu_retire0_allow_o == 0);
        assert(h.dut.lsu_retire1_allow_o == 0);
        h.tick();
    }
    std::printf("  [PASS] Directed Suite B & C: Stage M2 AGU/TRT disambiguation + snoop-LQ replay\n");
}

// =============================================================================
// Directed Suite D: LR/SC Reservation, Failed-SC Non-Forwarding & SMP SC Acquire
// =============================================================================
void test_directed_lr_sc() {
    // Part 1: Failed SC (no reservation) must complete with rd=1, NOT drain, and NOT forward to younger load!
    {
        DutHarness h;
        h.reset();
        uint64_t pa = DRAM_BASE + 0x400;
        uint64_t mem_val = 0x55AA55AA12345678ULL;

        // Alloc SC.D (rob 0) + younger LD (rob 1) to same PA
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
        h.dut.uop0_valid_i = 1; h.dut.uop0_class_i = UOP_STORE; h.dut.uop0_subop_i = MEM_SC_D;
        h.dut.uop0_size_i = MEM_SIZE_DOUBLE; h.dut.uop0_pnew_i = 80;
        h.dut.uop0_prs2_ready_i = 1; h.dut.prf_r5_data_i = 0xBAD0BAD0BAD0BAD0ULL;
        h.dut.uop0_rob_idx_i = 0; h.dut.uop0_rob_epoch_i = 1;
        h.dut.uop1_valid_i = 1; h.dut.uop1_class_i = UOP_LOAD; h.dut.uop1_subop_i = MEM_LD;
        h.dut.uop1_size_i = MEM_SIZE_DOUBLE; h.dut.uop1_pnew_i = 81;
        h.dut.uop1_rob_idx_i = 1; h.dut.uop1_rob_epoch_i = 1;
        h.dut.rename_ack_i = 3;
        h.eval();
        uint8_t sq0 = h.dut.alloc_sq_slot0_o;
        uint8_t lq0 = h.dut.alloc_lq_slot0_o;
        h.tick();

        // Resolve both PAs
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
        h.dut.agu_valid_i = 1; h.dut.agu_is_store_i = 1; h.dut.agu_sq_idx_i = sq0;
        h.dut.agu_va_i = pa; h.dut.agu_byte_mask_i = 0xFF; h.dut.dtlb_hit_i = 1; h.dut.dtlb_pa_i = pa;
        h.dut.agu1_valid_i = 1; h.dut.agu1_lq_idx_i = lq0;
        h.dut.agu1_va_i = pa; h.dut.agu1_byte_mask_i = 0xFF; h.dut.dtlb1_hit_i = 1; h.dut.dtlb1_pa_i = pa;
        h.tick();

        bool sc_done = false, ld_done = false;
        uint64_t sc_res = 99, ld_res = 0;
        for (int cyc = 0; cyc < 20; cyc++) {
            h.clear_inputs();
            h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
            h.eval();
            assert(!h.dut.l1d_store_drain_valid_o && "Failed SC must NEVER drain to L1D!");
            if (h.dut.l1d_load0_req_valid_o) {
                h.dut.l1d_load0_rsp_valid_i = 1; h.dut.l1d_load0_rsp_hit_i = 1;
                h.dut.l1d_load0_rsp_lq_idx_i = h.dut.l1d_load0_req_lq_idx_o;
                h.dut.l1d_load0_rsp_data_i = mem_val;
            }
            h.eval();
            if (h.dut.comp_valid_o && h.dut.comp_rob_idx_o == 0) { sc_done = true; sc_res = h.dut.wb_data_o; }
            if (h.dut.comp_valid_o && h.dut.comp_rob_idx_o == 1) { ld_done = true; ld_res = h.dut.wb_data_o; }
            if (h.dut.p3_comp_valid_o && h.dut.p3_comp_rob_idx_o == 1) { ld_done = true; ld_res = h.dut.p3_wb_data_o; }
            h.tick();
            if (sc_done && ld_done) break;
        }
        assert(sc_done && sc_res == 1 && "SC without reservation must fail (rd=1)");
        assert(ld_done && ld_res == mem_val && "Younger load after failed SC must read memory, not failed SC data!");
    }

    // Part 2: Successful LR.D -> SC.D (including SMP coherence-point acquire handshake when TEST_SMP_EN=1)
    {
        DutHarness h;
        h.reset();
        uint64_t pa = DRAM_BASE + 0x440;
        uint64_t new_val = 0xCAFE0000DEADBEEFULL;

        // Alloc LR.D (rob 0) and SC.D (rob 1)
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
        h.dut.uop0_valid_i = 1; h.dut.uop0_class_i = UOP_LOAD; h.dut.uop0_subop_i = MEM_LR_D;
        h.dut.uop0_size_i = MEM_SIZE_DOUBLE; h.dut.uop0_pnew_i = 82;
        h.dut.uop0_rob_idx_i = 0; h.dut.uop0_rob_epoch_i = 1;
        h.dut.uop1_valid_i = 1; h.dut.uop1_class_i = UOP_STORE; h.dut.uop1_subop_i = MEM_SC_D;
        h.dut.uop1_size_i = MEM_SIZE_DOUBLE; h.dut.uop1_pnew_i = 83;
        h.dut.uop1_prs2_ready_i = 1; h.dut.prf_r5_data_i = new_val;
        h.dut.uop1_rob_idx_i = 1; h.dut.uop1_rob_epoch_i = 1;
        h.dut.rename_ack_i = 3;
        h.eval();
        uint8_t lq0 = h.dut.alloc_lq_slot0_o;
        uint8_t sq0 = h.dut.alloc_sq_slot0_o;
        h.tick();

        // Resolve both PAs
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
        h.dut.agu_valid_i = 1; h.dut.agu_is_store_i = 1; h.dut.agu_sq_idx_i = sq0;
        h.dut.agu_va_i = pa; h.dut.agu_byte_mask_i = 0xFF; h.dut.dtlb_hit_i = 1; h.dut.dtlb_pa_i = pa;
        h.dut.agu1_valid_i = 1; h.dut.agu1_lq_idx_i = lq0;
        h.dut.agu1_va_i = pa; h.dut.agu1_byte_mask_i = 0xFF; h.dut.dtlb1_hit_i = 1; h.dut.dtlb1_pa_i = pa;
        h.tick();

        // Complete & retire LR.D (sets res_valid_q!)
        bool lr_done = false;
        for (int cyc = 0; cyc < 15; cyc++) {
            h.clear_inputs();
            h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
            h.eval();
            if (h.dut.l1d_load0_req_valid_o) {
                h.dut.l1d_load0_rsp_valid_i = 1; h.dut.l1d_load0_rsp_hit_i = 1;
                h.dut.l1d_load0_rsp_lq_idx_i = h.dut.l1d_load0_req_lq_idx_o;
                h.dut.l1d_load0_rsp_data_i = 0x123456789ABCDEF0ULL;
            }
            h.eval();
            if (h.dut.comp_valid_o && h.dut.comp_rob_idx_o == 0) {
                assert(h.dut.wb_data_o == 0x123456789ABCDEF0ULL);
                lr_done = true;
                h.tick();
                break;
            }
            h.tick();
        }
        assert(lr_done);
        // Retire LR.D -> rob_head becomes 1 (SC.D)
        h.clear_inputs();
        h.dut.rob_head_i = 0; h.dut.rob_head_next_i = 1;
        h.dut.retire_valid_i = 1; h.dut.retire_rob_idx_i[0] = 0; h.dut.retire_epoch_i[0] = 1;
        h.tick();

        bool sc_comp = false;
        bool sc_acq_seen = false;
        int  sc_acq_delay = 0;
        bool sc_drained = false;
        uint64_t sc_res = 99;
        for (int cyc = 0; cyc < 25; cyc++) {
            h.clear_inputs();
            h.dut.rob_head_i = 1; h.dut.rob_head_next_i = 2;
            h.eval();
#if TEST_SMP_EN
            if (h.dut.l1d_sc_acquire_valid_o && !sc_acq_seen) {
                assert(h.dut.l1d_sc_acquire_pa_o == pa);
                assert(h.dut.l1d_sc_acquire_data_o == new_val);
                assert(h.dut.l1d_sc_res_valid_o == 1);
                h.dut.l1d_sc_acquire_accepted_i = 1;
                sc_acq_seen = true;
                sc_acq_delay = 2;
            } else if (sc_acq_delay > 0) {
                sc_acq_delay--;
                if (sc_acq_delay == 0) {
                    h.dut.l1d_sc_acquire_done_i = 1;
                    h.dut.l1d_sc_acquire_ok_i = 1;
                }
            }
#endif
            if (h.dut.comp_valid_o && h.dut.comp_rob_idx_o == 1) {
                sc_comp = true;
                sc_res = h.dut.wb_data_o;
            }
            h.tick();
            if (sc_comp) break;
        }
        assert(sc_comp && sc_res == 0 && "Matching LR/SC must succeed (rd=0)!");
#if TEST_SMP_EN
        assert(sc_acq_seen && "SMP mode must issue coherence-point l1d_sc_acquire_valid_o!");
#endif
        // Retire SC.D and verify drain/pop
        h.clear_inputs();
        h.dut.rob_head_i = 1; h.dut.rob_head_next_i = 2;
        h.dut.retire_valid_i = 1; h.dut.retire_rob_idx_i[0] = 1; h.dut.retire_epoch_i[0] = 1;
        h.tick();
        for (int cyc = 0; cyc < 10; cyc++) {
            h.clear_inputs();
            h.dut.rob_head_i = 2; h.dut.rob_head_next_i = 3;
            h.eval();
            if (h.dut.l1d_store_drain_valid_o) {
                assert(h.dut.l1d_store_drain_data_o == new_val);
                h.dut.l1d_store_drain_done_i = 1;
                sc_drained = true;
            }
            h.tick();
            if (h.dut.sq_empty_o) break;
        }
        assert(h.dut.sq_empty_o);
#if !TEST_SMP_EN
        assert(sc_drained);
#endif
    }
    std::printf("  [PASS] Directed Suite D: LR/SC reservation, failed-SC non-forwarding & SC acquire (SMP=%d)\n", TEST_SMP_EN);
}

// =============================================================================
// Directed Suite E: All 18 RV64A AMO Operations (L1D-hit + MSHR-refill paths)
// =============================================================================
void test_directed_amo_all18() {
    struct AmoCase { uint8_t sub_op; uint8_t sz; uint64_t old_v; uint64_t rs2_v; };
    const std::vector<AmoCase> cases = {
        {AMO_SWAP_W, MEM_SIZE_WORD,   0xFFFFFFFF80000001ULL, 0x12345678ULL},
        {AMO_SWAP_D, MEM_SIZE_DOUBLE, 0xFEDCBA9876543210ULL, 0x0123456789ABCDEFULL},
        {AMO_ADD_W,  MEM_SIZE_WORD,   0x000000007FFFFFFFULL, 0x00000001ULL},
        {AMO_ADD_D,  MEM_SIZE_DOUBLE, 0xFFFFFFFFFFFFFFFFULL, 0x0000000000000005ULL},
        {AMO_XOR_W,  MEM_SIZE_WORD,   0xFFFFFFFFAA55AA55ULL, 0xFF00FF00ULL},
        {AMO_XOR_D,  MEM_SIZE_DOUBLE, 0xAA55AA55AA55AA55ULL, 0x0F0F0F0F0F0F0F0FULL},
        {AMO_AND_W,  MEM_SIZE_WORD,   0xFFFFFFFFF0F0F0F0ULL, 0x33333333ULL},
        {AMO_AND_D,  MEM_SIZE_DOUBLE, 0xFF00FF00FF00FF00ULL, 0x0FF00FF00FF00FF0ULL},
        {AMO_OR_W,   MEM_SIZE_WORD,   0x000000000F0F0F0FULL, 0x55005500ULL},
        {AMO_OR_D,   MEM_SIZE_DOUBLE, 0x1111222233334444ULL, 0x8888000000008888ULL},
        {AMO_MIN_W,  MEM_SIZE_WORD,   0xFFFFFFFF80000000ULL, 0x7FFFFFFFULL},
        {AMO_MIN_D,  MEM_SIZE_DOUBLE, 0x8000000000000000ULL, 0x7FFFFFFFFFFFFFFFULL},
        {AMO_MAX_W,  MEM_SIZE_WORD,   0xFFFFFFFF80000000ULL, 0x7FFFFFFFULL},
        {AMO_MAX_D,  MEM_SIZE_DOUBLE, 0x8000000000000000ULL, 0x7FFFFFFFFFFFFFFFULL},
        {AMO_MINU_W, MEM_SIZE_WORD,   0xFFFFFFFF80000000ULL, 0x7FFFFFFFULL},
        {AMO_MINU_D, MEM_SIZE_DOUBLE, 0x8000000000000000ULL, 0x7FFFFFFFFFFFFFFFULL},
        {AMO_MAXU_W, MEM_SIZE_WORD,   0xFFFFFFFF80000000ULL, 0x7FFFFFFFULL},
        {AMO_MAXU_D, MEM_SIZE_DOUBLE, 0x8000000000000000ULL, 0x7FFFFFFFFFFFFFFFULL},
    };

    for (int miss_path = 0; miss_path <= 1; miss_path++) {
        DutHarness h;
        h.reset();
        uint8_t rob = 0;
        for (const auto& tc : cases) {
            uint64_t pa = DRAM_BASE + 0x500 + ((tc.sz == MEM_SIZE_WORD) ? 4 : 0);
            uint8_t bmask = byte_mask(pa, tc.sz);
            h.clear_inputs();
            h.dut.rob_head_i = rob; h.dut.rob_head_next_i = (rob + 1) & 0x7F;
            h.dut.uop0_valid_i = 1; h.dut.uop0_class_i = UOP_AMO; h.dut.uop0_subop_i = tc.sub_op;
            h.dut.uop0_size_i = tc.sz; h.dut.uop0_pnew_i = 90;
            h.dut.uop0_prs2_ready_i = 1; h.dut.prf_r5_data_i = tc.rs2_v;
            h.dut.uop0_rob_idx_i = rob; h.dut.uop0_rob_epoch_i = 1;
            h.dut.rename_ack_i = 1;
            h.eval();
            uint8_t sq0 = h.dut.alloc_sq_slot0_o;
            h.tick();

            // Resolve PA
            h.clear_inputs();
            h.dut.rob_head_i = rob; h.dut.rob_head_next_i = (rob + 1) & 0x7F;
            h.dut.agu_valid_i = 1; h.dut.agu_is_store_i = 1; h.dut.agu_sq_idx_i = sq0;
            h.dut.agu_va_i = pa; h.dut.agu_byte_mask_i = bmask; h.dut.dtlb_hit_i = 1; h.dut.dtlb_pa_i = pa;
            h.tick();

            // Service AMO L1D read (S3A-M2b M1->M2 1-cycle sync-SRAM response with is_amo=1)
            bool amo_comp = false;
            bool amo_m2_pend = false;
            bool wait_mshr = false;
            int  mshr_cnt = 0;
            uint64_t got_old = 0;
            for (int cyc = 0; cyc < 25; cyc++) {
                h.clear_inputs();
                h.dut.rob_head_i = rob; h.dut.rob_head_next_i = (rob + 1) & 0x7F;
                if (amo_m2_pend) {
                    h.dut.l1d_load0_rsp_valid_i  = 1;
                    h.dut.l1d_load0_rsp_is_amo_i = 1;
                    h.dut.l1d_load0_rsp_lq_idx_i = 0;
                    if (!miss_path) {
                        h.dut.l1d_load0_rsp_hit_i  = 1;
                        h.dut.l1d_load0_rsp_data_i = tc.old_v;
                    } else {
                        h.dut.l1d_load0_rsp_hit_i = 0;
                        wait_mshr = true;
                        mshr_cnt  = 2;
                    }
                    amo_m2_pend = false;
                } else if (wait_mshr) {
                    mshr_cnt--;
                    if (mshr_cnt == 0) {
                        h.dut.mshr_refill_valid_i = 1;
                        h.dut.mshr_refill_data_i = tc.old_v;
                        wait_mshr = false;
                    }
                }
                h.eval();
                if (h.dut.l1d_load0_req_valid_o && h.dut.l1d_load0_req_is_amo_o) {
                    amo_m2_pend = true;
                }
                if (h.dut.comp_valid_o && h.dut.comp_rob_idx_o == rob) {
                    amo_comp = true;
                    got_old = h.dut.wb_data_o;
                }
                h.tick();
                if (amo_comp) break;
            }
            assert(amo_comp && "AMO failed to complete");
            assert(got_old == tc.old_v && "AMO completion old_val mismatch");

            // Retire AMO and check drained new_val!
            h.clear_inputs();
            h.dut.rob_head_i = rob; h.dut.rob_head_next_i = (rob + 1) & 0x7F;
            h.dut.retire_valid_i = 1; h.dut.retire_rob_idx_i[0] = rob; h.dut.retire_epoch_i[0] = 1;
            h.tick();
            rob = (rob + 1) & 0x7F;

            bool amo_drained = false;
            uint64_t expected_new = ref_amo_op(tc.sub_op, tc.old_v, tc.rs2_v);
            uint64_t expected_aligned = (tc.sz == MEM_SIZE_WORD && (pa & 7ULL) == 4)
                                            ? (expected_new << 32)
                                            : expected_new;
            for (int cyc = 0; cyc < 10; cyc++) {
                h.clear_inputs();
                h.dut.rob_head_i = rob; h.dut.rob_head_next_i = (rob + 1) & 0x7F;
                h.eval();
                if (h.dut.l1d_store_drain_valid_o) {
                    uint64_t got_new = h.dut.l1d_store_drain_data_o;
                    if (tc.sz == MEM_SIZE_WORD && (pa & 7ULL) == 4) {
                        got_new &= 0xFFFFFFFF00000000ULL;
                        expected_aligned &= 0xFFFFFFFF00000000ULL;
                    }
                    if (got_new != expected_aligned) {
                        std::fprintf(stderr, "AMO sub_op=%u miss=%d MISMATCH: got=0x%016llx exp=0x%016llx\n",
                                     tc.sub_op, miss_path,
                                     (unsigned long long)got_new, (unsigned long long)expected_aligned);
                        std::exit(1);
                    }
                    h.dut.l1d_store_drain_done_i = 1;
                    amo_drained = true;
                    h.tick();
                    break;
                }
                h.tick();
            }
            assert(amo_drained && "AMO store did not drain");
        }
    }
    std::printf("  [PASS] Directed Suite E: All 18 RV64A AMO ops (L1D-hit + MSHR-refill)\n");
}

// =============================================================================
// Directed Suite F: Branch Recovery Squash & Full Flush Preserving Committed SQ
// =============================================================================
void test_directed_recovery_and_flush() {
    DutHarness h;
    h.reset();
    // Place rob_head near wraparound (125)
    uint8_t rob_head = 125;
    uint8_t r0 = 125, r1 = 126, r2 = 127, r3 = 0, r4 = 1;

    // Alloc: r0=Store(committed soon), r1=Store(survives recover), r2=Load(survives), r3=Store(squashed!), r4=Load(squashed!)
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.uop0_valid_i = 1; h.dut.uop0_class_i = UOP_STORE; h.dut.uop0_subop_i = MEM_SD; h.dut.uop0_size_i = MEM_SIZE_DOUBLE;
    h.dut.uop0_prs2_ready_i = 1; h.dut.prf_r5_data_i = 0x1111111111111111ULL; h.dut.uop0_rob_idx_i = r0; h.dut.uop0_rob_epoch_i = 1;
    h.dut.uop1_valid_i = 1; h.dut.uop1_class_i = UOP_STORE; h.dut.uop1_subop_i = MEM_SD; h.dut.uop1_size_i = MEM_SIZE_DOUBLE;
    h.dut.uop1_prs2_ready_i = 1; h.dut.uop1_rob_idx_i = r1; h.dut.uop1_rob_epoch_i = 1;
    h.dut.rename_ack_i = 3;
    h.eval();
    uint8_t sq0 = h.dut.alloc_sq_slot0_o, sq1 = h.dut.alloc_sq_slot1_o;
    h.tick();

    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.uop0_valid_i = 1; h.dut.uop0_class_i = UOP_LOAD; h.dut.uop0_subop_i = MEM_LD; h.dut.uop0_size_i = MEM_SIZE_DOUBLE;
    h.dut.uop0_pnew_i = 100; h.dut.uop0_rob_idx_i = r2; h.dut.uop0_rob_epoch_i = 1;
    h.dut.uop1_valid_i = 1; h.dut.uop1_class_i = UOP_STORE; h.dut.uop1_subop_i = MEM_SD; h.dut.uop1_size_i = MEM_SIZE_DOUBLE;
    h.dut.uop1_prs2_ready_i = 1; h.dut.prf_r5_data_i = 0x3333333333333333ULL; h.dut.uop1_rob_idx_i = r3; h.dut.uop1_rob_epoch_i = 1;
    h.dut.rename_ack_i = 3;
    h.eval();
    uint8_t lq0 = h.dut.alloc_lq_slot0_o;
    h.tick();

    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.uop0_valid_i = 1; h.dut.uop0_class_i = UOP_LOAD; h.dut.uop0_subop_i = MEM_LD; h.dut.uop0_size_i = MEM_SIZE_DOUBLE;
    h.dut.uop0_pnew_i = 101; h.dut.uop0_rob_idx_i = r4; h.dut.uop0_rob_epoch_i = 1;
    h.dut.rename_ack_i = 1;
    h.tick();

    // Resolve r0 store PA and retire r0 (WITHOUT draining yet!)
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.agu_valid_i = 1; h.dut.agu_is_store_i = 1; h.dut.agu_sq_idx_i = sq0;
    h.dut.agu_va_i = DRAM_BASE + 0x600; h.dut.agu_byte_mask_i = 0xFF; h.dut.dtlb_hit_i = 1; h.dut.dtlb_pa_i = DRAM_BASE + 0x600;
    h.tick();
    // Wait r0 completion
    for (int i = 0; i < 6; i++) { h.clear_inputs(); h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F; h.tick(); }
    // Retire r0 -> rob_head becomes 126 (r1)
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.retire_valid_i = 1; h.dut.retire_rob_idx_i[0] = r0; h.dut.retire_epoch_i[0] = 1;
    h.tick();
    rob_head = r1;

    // Recover at r2 (127): must squash r3 (0) and r4 (1), KEEP committed r0 + uncommitted r1, r2!
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.recover_valid_i = 1; h.dut.recover_rob_idx_i = r2;
    h.tick();
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.eval();
    assert(h.dut.lq_count_o == 1 && "Branch recovery must keep r2 load and squash r4 load");
    assert(!h.dut.sq_empty_o && "Committed r0 + surviving r1 must remain in SQ");

    // Now assert FULL FLUSH! Must squash uncommitted r1 and r2, while KEEPING committed r0!
    h.clear_inputs();
    h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.flush_valid_i = 1;
    h.tick();

    h.clear_inputs();
    h.dut.rob_head_i = 10; h.dut.rob_head_next_i = 11;
    h.eval();
    assert(h.dut.lq_count_o == 0 && "Flush must clear all LQ entries");
    assert(!h.dut.sq_empty_o && "Flush must preserve committed store r0!");
    assert(h.dut.l1d_store_drain_valid_o && h.dut.l1d_store_drain_pa_o == DRAM_BASE + 0x600 &&
           h.dut.l1d_store_drain_data_o == 0x1111111111111111ULL);
    h.dut.l1d_store_drain_done_i = 1;
    h.tick();
    h.clear_inputs();
    h.dut.rob_head_i = 10; h.dut.rob_head_next_i = 11;
    h.eval();
    assert(h.dut.sq_empty_o && "Committed store r0 did not drain cleanly after flush");
    (void)sq1; (void)lq0;
    std::printf("  [PASS] Directed Suite F: Wraparound branch recovery & full flush preserving committed SQ\n");
}

// =============================================================================
// Suite G: Multi-Seed Randomized OoO Memory Torture vs Independent Golden DRAM
// =============================================================================
struct RobOp {
    bool     valid = false;
    uint8_t  rob_idx = 0;
    uint8_t  epoch = 1;
    uint8_t  uop_class = UOP_LOAD;
    uint8_t  subop = MEM_LD;
    uint8_t  size = MEM_SIZE_DOUBLE;
    bool     sign_ext = false;
    bool     is_load = false;
    bool     is_store = false;
    bool     is_amo = false;
    bool     is_fence = false;
    uint8_t  q_idx = 0;
    uint8_t  pnew = 0;
    uint8_t  prs2 = 0;
    bool     data_ready = false;
    uint64_t pa = 0;
    uint64_t store_val = 0;
    bool     agu_sent = false;
    bool     agu_wait_trt = false;
    bool     completed = false;
    uint64_t got_data = 0;
};

struct PendingMshr {
    int      cycles_left;
    uint8_t  lq_idx;
    uint8_t  rob_idx;
    uint8_t  epoch;
    uint64_t data;
    bool     is_amo;
};

struct PendingTrt {
    int      cycles_left;
    bool     is_store;
    uint8_t  q_idx;
    uint64_t pa;
    uint8_t  rob_idx;
    uint8_t  epoch;
};

void run_random_torture(uint32_t seed, int target_retired) {
    DutHarness h;
    h.reset();
    std::mt19937_64 rng(seed);

    // 256-byte hot DRAM window (32 doublewords -> heavy address aliasing & SLF!)
    constexpr size_t MEM_BYTES = 256;
    std::vector<uint8_t> l1d_mem(MEM_BYTES);
    std::vector<uint8_t> golden_mem(MEM_BYTES);
    for (size_t i = 0; i < MEM_BYTES; i++) {
        uint8_t b = static_cast<uint8_t>(rng() & 0xFF);
        l1d_mem[i] = b;
        golden_mem[i] = b;
    }

    std::vector<RobOp> rob(ROB_DEPTH);
    std::vector<uint8_t> slot_epoch(ROB_DEPTH, 1);
    uint8_t rob_head = 0;
    uint8_t rob_tail = 0;
    uint32_t rob_count = 0;

    struct PendingM2 {
        bool     valid = false;
        uint8_t  lq_idx = 0;
        bool     hit = false;
        uint64_t data = 0;
        bool     is_amo = false;
    };
    PendingM2 m2_l0{}, m2_l1{};
    std::vector<PendingMshr> mshrs;
    std::vector<PendingTrt>  trts;
    std::map<uint8_t, uint64_t> pending_wb; // prs2 -> data

    int retired_total = 0;
    int loads_checked = 0;
    int stores_retired = 0;
    int amos_retired = 0;
    int violations_replayed = 0;
    int snoops_injected = 0;
    int recovers_done = 0;
    int flushes_done = 0;
    uint8_t next_preg = 1;

    auto alloc_preg = [&]() -> uint8_t {
        uint8_t p = next_preg;
        next_preg = (next_preg == 155) ? 1 : (next_preg + 1);
        return p;
    };

    auto gen_op = [&](uint8_t ridx, uint8_t ep) -> RobOp {
        RobOp op;
        op.valid = true;
        op.rob_idx = ridx;
        op.epoch = ep;
        int kind = static_cast<int>(rng() % 100);
        // Restrict addresses to 128-byte super-hot zone (16 doublewords) to maximize SLF/disambig/wrap!
        uint64_t off = (rng() % 16) * 8;
        if (kind < 48) {
            op.uop_class = UOP_LOAD;
            op.is_load = true;
            int sz_pick = static_cast<int>(rng() % 4);
            op.size = static_cast<uint8_t>(sz_pick);
            op.sign_ext = (sz_pick < 3) ? ((rng() & 1) != 0) : false;
            if (sz_pick == 0) { off += (rng() % 8); op.subop = op.sign_ext ? MEM_LB : MEM_LBU; }
            else if (sz_pick == 1) { off += (rng() % 4) * 2; op.subop = op.sign_ext ? MEM_LH : MEM_LHU; }
            else if (sz_pick == 2) { off += (rng() % 2) * 4; op.subop = op.sign_ext ? MEM_LW : MEM_LWU; }
            else { op.subop = MEM_LD; }
            op.pa = DRAM_BASE + off;
            op.pnew = alloc_preg();
        } else if (kind < 90) {
            op.uop_class = UOP_STORE;
            op.is_store = true;
            int sz_pick = static_cast<int>(rng() % 4);
            op.size = static_cast<uint8_t>(sz_pick);
            if (sz_pick == 0) { off += (rng() % 8); op.subop = MEM_SB; }
            else if (sz_pick == 1) { off += (rng() % 4) * 2; op.subop = MEM_SH; }
            else if (sz_pick == 2) { off += (rng() % 2) * 4; op.subop = MEM_SW; }
            else { op.subop = MEM_SD; }
            op.pa = DRAM_BASE + off;
            op.store_val = rng();
            op.data_ready = ((rng() % 3) != 0);
            if (!op.data_ready) {
                op.prs2 = alloc_preg();
                pending_wb[op.prs2] = op.store_val;
            }
        } else if (kind < 96) {
            op.uop_class = UOP_AMO;
            op.is_amo = true;
            int amo_pick = static_cast<int>(rng() % 18);
            op.subop = static_cast<uint8_t>(AMO_SWAP_W + amo_pick);
            op.size = (amo_pick % 2 == 0) ? MEM_SIZE_WORD : MEM_SIZE_DOUBLE;
            if (op.size == MEM_SIZE_WORD) off += (rng() % 2) * 4;
            op.pa = DRAM_BASE + off;
            op.pnew = alloc_preg();
            op.store_val = rng();
            op.data_ready = true;
        } else {
            op.uop_class = UOP_FENCE;
            op.is_fence = true;
            op.subop = MEM_FENCE;
            op.size = MEM_SIZE_DOUBLE;
            op.data_ready = true;
            op.agu_sent = true;
        }
        return op;
    };

    int max_cycles = target_retired * 25;
    int stall_wd = 0;

    for (int cyc = 0; cyc < max_cycles && retired_total < target_retired; cyc++) {
        h.clear_inputs();
        h.dut.rob_head_i = rob_head;
        h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
        h.dut.l1d_quiescent_i = mshrs.empty() ? 1 : 0;

        // Evaluate combinational outputs first (ready, violation, l1d_req, drain, comp)
        h.eval();

        // 1. Check violation -> trigger full replay flush cleanly (just like core ROB!)
        if (h.dut.lsu_violation_valid_o) {
            h.dut.flush_valid_i = 1;
            h.tick();
            // Clear all uncommitted ROB entries
            while (rob_count > 0) {
                rob[rob_head].valid = false;
                rob_head = (rob_head + 1) & 0x7F;
                rob_count--;
            }
            rob_tail = rob_head;
            mshrs.clear();
            trts.clear();
            pending_wb.clear();
            violations_replayed++;
            stall_wd = 0;
            continue;
        }

        // 2. Occasional random branch recovery or full flush (when ROB has >= 4 entries)
        if (rob_count >= 5 && (rng() % 140 == 0)) {
            uint32_t keep = 1 + (rng() % (rob_count - 2));
            uint8_t rec_idx = (rob_head + keep - 1) & 0x7F;
            h.dut.comp_ack_i = 0;
            h.dut.p3_comp_ack_i = 0;
            h.dut.recover_valid_i = 1;
            h.dut.recover_rob_idx_i = rec_idx;
            h.tick();
            while (rob_count > keep) {
                rob_tail = (rob_tail + ROB_DEPTH - 1) & 0x7F;
                rob[rob_tail].valid = false;
                rob_count--;
            }
            // Drop squashed pending TRT/MSHRs
            auto dist_head = [&](uint8_t r) { return (r - rob_head) & 0x7F; };
            for (auto it = trts.begin(); it != trts.end(); ) {
                if (dist_head(it->rob_idx) >= keep) it = trts.erase(it); else ++it;
            }
            for (auto it = mshrs.begin(); it != mshrs.end(); ) {
                if (!it->is_amo && dist_head(it->rob_idx) >= keep) it = mshrs.erase(it); else ++it;
            }
            recovers_done++;
            continue;
        }
        if (rob_count >= 3 && (rng() % 350 == 0)) {
            h.dut.flush_valid_i = 1;
            h.tick();
            while (rob_count > 0) {
                rob[rob_head].valid = false;
                rob_head = (rob_head + 1) & 0x7F;
                rob_count--;
            }
            rob_tail = rob_head;
            mshrs.clear();
            trts.clear();
            pending_wb.clear();
            flushes_done++;
            continue;
        }

        // 3. Service Store Drain to L1D memory (committed stores only)
        if (h.dut.l1d_store_drain_valid_o) {
            if ((rng() % 4) != 0) { // 75% ready
                write_mem_masked(l1d_mem, h.dut.l1d_store_drain_pa_o,
                                 h.dut.l1d_store_drain_mask_o, h.dut.l1d_store_drain_data_o);
                h.dut.l1d_store_drain_done_i = 1;
            }
        }

        // 4. Service L1D Load0/AMO & Load1 requests (mix of hits and MSHR misses!)
        bool mshr_sent = false;
        for (auto it = mshrs.begin(); it != mshrs.end(); ) {
            it->cycles_left--;
            if (it->cycles_left <= 0 && !mshr_sent) {
                h.dut.mshr_refill_valid_i = 1;
                h.dut.mshr_refill_lq_idx_i = it->lq_idx;
                h.dut.mshr_refill_rob_idx_i = it->rob_idx;
                h.dut.mshr_refill_rob_epoch_i = it->epoch;
                h.dut.mshr_refill_data_i = it->data;
                mshr_sent = true;
                it = mshrs.erase(it);
            } else {
                ++it;
            }
        }

        // 4. Service L1D M1->M2 1-cycle responses (including AMO is_amo=1) and MSHR refills
        if (m2_l0.valid) {
            h.dut.l1d_load0_rsp_valid_i  = 1;
            h.dut.l1d_load0_rsp_lq_idx_i = m2_l0.lq_idx;
            h.dut.l1d_load0_rsp_hit_i    = m2_l0.hit ? 1 : 0;
            h.dut.l1d_load0_rsp_data_i   = m2_l0.data;
            h.dut.l1d_load0_rsp_is_amo_i = m2_l0.is_amo ? 1 : 0;
            m2_l0.valid = false;
        }
        if (m2_l1.valid) {
            h.dut.l1d_load1_rsp_valid_i  = 1;
            h.dut.l1d_load1_rsp_lq_idx_i = m2_l1.lq_idx;
            h.dut.l1d_load1_rsp_hit_i    = m2_l1.hit ? 1 : 0;
            h.dut.l1d_load1_rsp_data_i   = m2_l1.data;
            m2_l1.valid = false;
        }
        h.eval();

        if (h.dut.l1d_load0_req_valid_o) {
            uint64_t dw = read_mem_dw(l1d_mem, h.dut.l1d_load0_req_pa_o);
            uint64_t fmt = format_load_from_dw(dw, h.dut.l1d_load0_req_pa_o,
                                               h.dut.l1d_load0_req_size_o, h.dut.l1d_load0_req_sign_ext_o);
            bool do_miss = ((rng() % 5) == 0);
            m2_l0.valid  = true;
            m2_l0.lq_idx = h.dut.l1d_load0_req_lq_idx_o;
            m2_l0.is_amo = (h.dut.l1d_load0_req_is_amo_o != 0);
            if (!do_miss) {
                m2_l0.hit  = true;
                m2_l0.data = fmt;
            } else {
                m2_l0.hit  = false;
                m2_l0.data = 0;
                mshrs.push_back({2 + static_cast<int>(rng() % 4),
                                 h.dut.l1d_load0_req_lq_idx_o,
                                 h.dut.l1d_load0_req_rob_idx_o,
                                 h.dut.l1d_load0_req_rob_epoch_o,
                                 fmt,
                                 h.dut.l1d_load0_req_is_amo_o != 0});
            }
        }
        if (h.dut.l1d_load1_req_valid_o) {
            uint64_t dw = read_mem_dw(l1d_mem, h.dut.l1d_load1_req_pa_o);
            uint64_t fmt = format_load_from_dw(dw, h.dut.l1d_load1_req_pa_o,
                                               h.dut.l1d_load1_req_size_o, h.dut.l1d_load1_req_sign_ext_o);
            bool do_miss = ((rng() % 5) == 0);
            m2_l1.valid  = true;
            m2_l1.lq_idx = h.dut.l1d_load1_req_lq_idx_o;
            m2_l1.is_amo = false;
            if (!do_miss) {
                m2_l1.hit  = true;
                m2_l1.data = fmt;
            } else {
                m2_l1.hit  = false;
                m2_l1.data = 0;
                mshrs.push_back({2 + static_cast<int>(rng() % 4),
                                 h.dut.l1d_load1_req_lq_idx_o,
                                 h.dut.l1d_load1_req_rob_idx_o,
                                 h.dut.l1d_load1_req_rob_epoch_o,
                                 fmt, false});
            }
        }

        // 5. Capture P2 & P3 completions into ROB
        auto record_comp = [&](bool v, uint8_t ridx, uint8_t ep, uint64_t data) {
            if (!v) return;
            if (rob[ridx].valid && rob[ridx].epoch == ep) {
                rob[ridx].completed = true;
                rob[ridx].got_data = data;
            }
        };
        record_comp(h.dut.comp_valid_o, h.dut.comp_rob_idx_o, h.dut.comp_epoch_o, h.dut.wb_data_o);
        record_comp(h.dut.p3_comp_valid_o, h.dut.p3_comp_rob_idx_o, h.dut.p3_comp_epoch_o, h.dut.p3_wb_data_o);

        // 6. Retire up to 2 completed ROB head entries (honoring lsu_retire0/1_allow_o!)
        uint8_t ret_mask = 0;
        int retired_now = 0;
        if (rob_count >= 1 && rob[rob_head].valid && rob[rob_head].completed && h.dut.lsu_retire0_allow_o) {
            ret_mask |= 1;
            h.dut.retire_rob_idx_i[0] = rob_head;
            h.dut.retire_epoch_i[0] = rob[rob_head].epoch;
            retired_now = 1;
            uint8_t h1 = (rob_head + 1) & 0x7F;
            if (rob_count >= 2 && rob[h1].valid && rob[h1].completed &&
                h.dut.lsu_retire1_allow_o && !rob[rob_head].is_amo && !rob[h1].is_amo) {
                ret_mask |= 2;
                h.dut.retire_rob_idx_i[1] = h1;
                h.dut.retire_epoch_i[1] = rob[h1].epoch;
                retired_now = 2;
            }
        }
        h.dut.retire_valid_i = ret_mask;

        // 7. Random out-of-order AGU0 & AGU1 resolution + TRT delivery + WB store-data wakeup
        // Deliver 1 pending TRT if ready
        for (auto it = trts.begin(); it != trts.end(); ) {
            it->cycles_left--;
            if (it->cycles_left <= 0) {
                h.dut.trt_delivery_valid_i = 1;
                h.dut.trt_delivery_is_store_i = it->is_store ? 1 : 0;
                h.dut.trt_delivery_q_idx_i = it->q_idx;
                h.dut.trt_delivery_pa_i = it->pa;
                h.dut.trt_delivery_rob_idx_i = it->rob_idx;
                h.dut.trt_delivery_rob_epoch_i = it->epoch;
                it = trts.erase(it);
                break;
            } else {
                ++it;
            }
        }

        // Pick a random unresolved op for AGU0 and a random unresolved load for AGU1 (if ports not busy)
        if (!h.dut.port2_busy_o) {
            std::vector<uint8_t> cands;
            for (uint32_t k = 0; k < rob_count; k++) {
                uint8_t r = (rob_head + k) & 0x7F;
                if (rob[r].valid && !rob[r].agu_sent && !rob[r].is_fence) cands.push_back(r);
            }
            if (!cands.empty()) {
                uint8_t r0 = cands[rng() % cands.size()];
                auto& op = rob[r0];
                bool dtlb_miss = ((rng() % 6) == 0);
                h.dut.agu_valid_i = 1;
                h.dut.agu_is_store_i = (op.is_store || op.is_amo) ? 1 : 0;
                h.dut.agu_lq_idx_i = op.is_load ? op.q_idx : 0;
                h.dut.agu_sq_idx_i = (op.is_store || op.is_amo) ? op.q_idx : 0;
                h.dut.agu_va_i = op.pa;
                h.dut.agu_byte_mask_i = byte_mask(op.pa, op.size);
                h.dut.dtlb_hit_i = dtlb_miss ? 0 : 1;
                h.dut.dtlb_pa_i = op.pa;
                op.agu_sent = true;
                if (dtlb_miss) {
                    trts.push_back({1 + static_cast<int>(rng() % 3), (op.is_store || op.is_amo),
                                    op.q_idx, op.pa, op.rob_idx, op.epoch});
                }

                // Also try AGU1 for a different unresolved load
                std::vector<uint8_t> lcands;
                for (uint8_t rc : cands) {
                    if (rc != r0 && rob[rc].is_load) lcands.push_back(rc);
                }
                if (!lcands.empty() && !h.dut.port3_busy_o && !dtlb_miss) {
                    uint8_t r1 = lcands[rng() % lcands.size()];
                    auto& op1 = rob[r1];
                    bool miss1 = ((rng() % 6) == 0);
                    h.dut.agu1_valid_i = 1;
                    h.dut.agu1_lq_idx_i = op1.q_idx;
                    h.dut.agu1_va_i = op1.pa;
                    h.dut.agu1_byte_mask_i = byte_mask(op1.pa, op1.size);
                    h.dut.dtlb1_hit_i = miss1 ? 0 : 1;
                    h.dut.dtlb1_pa_i = op1.pa;
                    op1.agu_sent = true;
                    if (miss1) {
                        trts.push_back({1 + static_cast<int>(rng() % 3), false,
                                        op1.q_idx, op1.pa, op1.rob_idx, op1.epoch});
                    }
                }
            }
        }

        // Deliver up to 2 pending WB store-data wakeups
        if (!pending_wb.empty()) {
            auto it = pending_wb.begin();
            h.dut.wb0_valid_i = 1; h.dut.wb0_comp_ack_i = 1;
            h.dut.wb0_pnew_i = it->first; h.dut.wb0_data_i = it->second;
            pending_wb.erase(it);
        }
        if (!pending_wb.empty()) {
            auto it = pending_wb.begin();
            h.dut.wb1_valid_i = 1; h.dut.wb1_comp_ack_i = 1;
            h.dut.wb1_pnew_i = it->first; h.dut.wb1_data_i = it->second;
            pending_wb.erase(it);
        }

        // Occasional external invalidating snoop (never same cycle as retire0 to match core ROB dominance)
        if (ret_mask == 0 && (rng() % 90 == 0)) {
            h.dut.snoop_req_valid_i = 1;
            h.dut.snoop_req_addr_i = DRAM_BASE + ((rng() % 2) * 64);
            h.dut.snoop_req_type_i = 1;
            snoops_injected++;
            h.eval();
            if (h.dut.lsu_violation_valid_o) {
                // Core ROB latches snoop violation and replays cleanly
                h.dut.comp_ack_i = 0;
                h.dut.p3_comp_ack_i = 0;
                h.dut.flush_valid_i = 1;
                h.tick();
                while (rob_count > 0) {
                    rob[rob_head].valid = false;
                    rob_head = (rob_head + 1) & 0x7F;
                    rob_count--;
                }
                rob_tail = rob_head;
                mshrs.clear();
                trts.clear();
                pending_wb.clear();
                violations_replayed++;
                stall_wd = 0;
                continue;
            }
        }

        // 8. Dispatch up to 2 new ops if ROB, LQ, SQ have space
        bool can_d0 = (rob_count + 2 < ROB_DEPTH) && (h.dut.lq_ready_o & 1) && (h.dut.sq_ready_o & 1);
        RobOp new0, new1;
        bool fire0 = false, fire1 = false;
        if (can_d0 && (rng() % 4 != 0)) {
            uint8_t r0 = rob_tail;
            uint8_t ep0 = slot_epoch[r0];
            new0 = gen_op(r0, ep0);
            fire0 = true;
            h.dut.uop0_valid_i = 1; h.dut.uop0_class_i = new0.uop_class; h.dut.uop0_subop_i = new0.subop;
            h.dut.uop0_size_i = new0.size; h.dut.uop0_sign_ext_i = new0.sign_ext ? 1 : 0;
            h.dut.uop0_pnew_i = new0.pnew; h.dut.uop0_prs2_i = new0.prs2;
            h.dut.uop0_prs2_ready_i = new0.data_ready ? 1 : 0;
            if (!new0.is_load && new0.data_ready) h.dut.prf_r5_data_i = new0.store_val;
            h.dut.uop0_rob_idx_i = r0; h.dut.uop0_rob_epoch_i = ep0;
            h.dut.rename_ack_i |= 1;

            // Optional dual-dispatch uop1 (avoid dual PRF r5 store-data conflict: only allow store1 if !store0 or !data_ready)
            bool can_d1 = (h.dut.lq_ready_o == 3) && (h.dut.sq_ready_o == 3);
            if (can_d1 && (rng() % 2 == 0)) {
                uint8_t r1 = (rob_tail + 1) & 0x7F;
                uint8_t ep1 = slot_epoch[r1];
                new1 = gen_op(r1, ep1);
                if (!new0.is_load && new0.data_ready && !new1.is_load && new1.data_ready) {
                    new1.data_ready = false;
                    new1.prs2 = alloc_preg();
                    pending_wb[new1.prs2] = new1.store_val;
                }
                fire1 = true;
                h.dut.uop1_valid_i = 1; h.dut.uop1_class_i = new1.uop_class; h.dut.uop1_subop_i = new1.subop;
                h.dut.uop1_size_i = new1.size; h.dut.uop1_sign_ext_i = new1.sign_ext ? 1 : 0;
                h.dut.uop1_pnew_i = new1.pnew; h.dut.uop1_prs2_i = new1.prs2;
                h.dut.uop1_prs2_ready_i = new1.data_ready ? 1 : 0;
                if (!new1.is_load && new1.data_ready) h.dut.prf_r5_data_i = new1.store_val;
                h.dut.uop1_rob_idx_i = r1; h.dut.uop1_rob_epoch_i = ep1;
                h.dut.rename_ack_i |= 2;
            }
            h.eval();
            if (new0.is_load) new0.q_idx = h.dut.alloc_lq_slot0_o;
            else              new0.q_idx = h.dut.alloc_sq_slot0_o;
            if (fire1) {
                if (new1.is_load) new1.q_idx = new0.is_load ? h.dut.alloc_lq_slot1_o : h.dut.alloc_lq_slot0_o;
                else              new1.q_idx = (!new0.is_load) ? h.dut.alloc_sq_slot1_o : h.dut.alloc_sq_slot0_o;
            }
        }

        // Advance clock!
        h.tick();

        // Commit dispatched ops into ROB
        if (fire0) {
            rob[new0.rob_idx] = new0;
            slot_epoch[new0.rob_idx] = (slot_epoch[new0.rob_idx] + 1) & 0xF;
            rob_tail = (rob_tail + 1) & 0x7F;
            rob_count++;
        }
        if (fire1) {
            rob[new1.rob_idx] = new1;
            slot_epoch[new1.rob_idx] = (slot_epoch[new1.rob_idx] + 1) & 0xF;
            rob_tail = (rob_tail + 1) & 0x7F;
            rob_count++;
        }

        // Check retired ops against INDEPENDENT GOLDEN SEQUENTIAL MEMORY!
        for (int i = 0; i < retired_now; i++) {
            const auto& op = rob[rob_head];
            if (op.is_load) {
                uint64_t exp = read_mem_fmt(golden_mem, op.pa, op.size, op.sign_ext);
                if (op.got_data != exp) {
                    std::fprintf(stderr,
                        "GOLDEN LOAD MISMATCH (seed=%u cyc=%d rob=%u pa=0x%llx sz=%u sext=%d): got=0x%016llx exp=0x%016llx\n",
                        seed, cyc, op.rob_idx, (unsigned long long)op.pa, op.size, op.sign_ext,
                        (unsigned long long)op.got_data, (unsigned long long)exp);
                    std::exit(1);
                }
                loads_checked++;
            } else if (op.is_store) {
                uint64_t aligned = op.store_val << ((op.pa & 7ULL) * 8);
                write_mem_masked(golden_mem, op.pa, byte_mask(op.pa, op.size), aligned);
                stores_retired++;
            } else if (op.is_amo) {
                uint64_t exp_old = read_mem_fmt(golden_mem, op.pa, op.size, true);
                if (op.got_data != exp_old) {
                    std::fprintf(stderr,
                        "GOLDEN AMO MISMATCH (seed=%u cyc=%d rob=%u subop=%u pa=0x%llx): got=0x%016llx exp=0x%016llx\n",
                        seed, cyc, op.rob_idx, op.subop, (unsigned long long)op.pa,
                        (unsigned long long)op.got_data, (unsigned long long)exp_old);
                    std::exit(1);
                }
                uint64_t new_v = ref_amo_op(op.subop, exp_old, op.store_val);
                uint64_t aligned = new_v << ((op.pa & 7ULL) * 8);
                write_mem_masked(golden_mem, op.pa, byte_mask(op.pa, op.size), aligned);
                amos_retired++;
            }
            rob[rob_head].valid = false;
            rob_head = (rob_head + 1) & 0x7F;
            rob_count--;
            retired_total++;
            stall_wd = 0;
        }

        stall_wd++;
        if (stall_wd > 300) {
            const auto& hd = rob[rob_head];
            std::fprintf(stderr, "DEADLOCK WATCHDOG (seed=%u cyc=%d retired=%d rob_head=%u rob_count=%u)\n",
                         seed, cyc, retired_total, rob_head, rob_count);
            std::fprintf(stderr, "  head: class=%u subop=%u q_idx=%u agu_sent=%d comp=%d dr=%d prs2=%u pa=0x%llx\n",
                         hd.uop_class, hd.subop, hd.q_idx, hd.agu_sent, hd.completed, hd.data_ready, hd.prs2, (unsigned long long)hd.pa);
            std::fprintf(stderr, "  dut: ret0_allow=%d viol=%d comp=%d(r=%u,e=%u) p3_comp=%d drain_v=%d sq_empty=%d lq_cnt=%u mshrs=%zu trts=%zu pwb=%zu\n",
                         h.dut.lsu_retire0_allow_o, h.dut.lsu_violation_valid_o, h.dut.comp_valid_o,
                         h.dut.comp_rob_idx_o, h.dut.comp_epoch_o, h.dut.p3_comp_valid_o,
                         h.dut.l1d_store_drain_valid_o, h.dut.sq_empty_o, h.dut.lq_count_o, mshrs.size(), trts.size(), pending_wb.size());
            std::fprintf(stderr, "  head_epoch=%u l1d0_v=%d l1d1_v=%d\n", hd.epoch, h.dut.l1d_load0_req_valid_o, h.dut.l1d_load1_req_valid_o);
            if (!trts.empty()) std::fprintf(stderr, "  trt[0]: cyc=%d st=%d q=%u r=%u e=%u\n", trts[0].cycles_left, trts[0].is_store, trts[0].q_idx, trts[0].rob_idx, trts[0].epoch);
            std::exit(1);
        }
    }

    // Drain any remaining committed stores & verify L1D memory == golden memory byte-for-byte!
    for (int cyc = 0; cyc < 100 && !h.dut.sq_empty_o; cyc++) {
        h.clear_inputs();
        h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
        h.eval();
        if (h.dut.l1d_store_drain_valid_o) {
            write_mem_masked(l1d_mem, h.dut.l1d_store_drain_pa_o,
                             h.dut.l1d_store_drain_mask_o, h.dut.l1d_store_drain_data_o);
            h.dut.l1d_store_drain_done_i = 1;
        }
        h.tick();
    }
    // Flush uncommitted ops so committed-only L1D memory matches golden_mem
    h.clear_inputs();
    h.dut.rob_head_i = rob_head;
    h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
    h.dut.flush_valid_i = 1;
    h.tick();
    for (int cyc = 0; cyc < 100 && !h.dut.sq_empty_o; cyc++) {
        h.clear_inputs();
        h.dut.rob_head_i = rob_head; h.dut.rob_head_next_i = (rob_head + 1) & 0x7F;
        h.eval();
        if (h.dut.l1d_store_drain_valid_o) {
            write_mem_masked(l1d_mem, h.dut.l1d_store_drain_pa_o,
                             h.dut.l1d_store_drain_mask_o, h.dut.l1d_store_drain_data_o);
            h.dut.l1d_store_drain_done_i = 1;
        }
        h.tick();
    }
    assert(h.dut.sq_empty_o && "SQ did not drain empty at end of random torture");
    assert(l1d_mem == golden_mem && "Final drained L1D memory differs from independent golden memory!");
    assert(retired_total >= target_retired && "Did not reach target retired ops!");

    std::printf("  [PASS] Random Torture seed=%u (SMP=%d): retired=%d (loads=%d stores=%d amos=%d) viol_replay=%d snoops=%d rec=%d flush=%d mem=EXACT\n",
                seed, TEST_SMP_EN, retired_total, loads_checked, stores_retired, amos_retired,
                violations_replayed, snoops_injected, recovers_done, flushes_done);
}

} // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    std::printf("=== Fursoy S3A-M1b Standalone fursoy_s1_lsu_queues Verification (SMP_COHERENCE_EN=%d) ===\n",
                TEST_SMP_EN);
    test_directed_slf_and_wraparound();
    test_directed_disambig_and_snoop();
    test_directed_lr_sc();
    test_directed_amo_all18();
    test_directed_recovery_and_flush();
    const uint32_t seeds[5] = {0x53A1B001U, 0x53A1B002U, 0x53A1B003U, 0xCAFEBEEFU, 0x13572468U};
    for (uint32_t s : seeds) {
        run_random_torture(s, 1600);
    }
    std::printf("=== ALL S3A-M1b LSU QUEUES TESTS PASSED (SMP_COHERENCE_EN=%d, 0 MISMATCHES) ===\n", TEST_SMP_EN);
    return 0;
}
