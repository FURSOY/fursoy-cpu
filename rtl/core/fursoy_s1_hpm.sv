`ifndef FURSOY_S1_HPM_SV
`define FURSOY_S1_HPM_SV

// =============================================================================
// Fursoy Slice-1 Hardware Performance Monitor (HPM) Subsystem — Milestone 5
// =============================================================================
// Canonical Reference: docs/architecture/slice1-m5-performance-v1.md Section 8 & 9
//
// Key Features:
// - 74 Hardware Performance Event Sources (0x01 .. 0x4A).
// - Up to 29 Programmable 64-bit Performance Event Counters (hpmcounter3..31).
// - 29 Event Selector Registers (mhpmevent3..31), storing full 56-bit event masks.
// - Base Architected Counters: mcycle (0xB00/0xC00), time (0xC01 -> CLINT mtime), minstret (0xB02/0xC02),
//   and mcountinhibit (0x320, writable bits 0xFFFF_FFFD).
// - Deterministic Single-Owner CPI Cycle Accounting Engine:
//   8 mutually exclusive master categories evaluated in strict priority order:
//     1. C_serialize
//     2. C_br_recover
//     3. C_productive
//     4. C_mem_stall
//     5. C_be_rename
//     6. C_be_sched
//     7. C_fe_starve
//     8. C_idle_other
//   Zero-leakage invariant: sum(C_k) == delta(mcycle) guaranteed by construction.
// - All-mode monitoring: Hardware events count core activity across M, S, and U modes.
// - Precise branch misprediction retirement tracking (0x0E, 0x0F, 0x12).
// =============================================================================

`include "fursoy_s1_pkg.sv"

module fursoy_s1_hpm
    import fursoy_s1_pkg::*;
(
    input  logic              clk_i,
    input  logic              rst_i,

    // -------------------------------------------------------------------------
    // CSR Read / Write Bus (from fursoy_s1_csr)
    // -------------------------------------------------------------------------
    input  logic [11:0]       csr_raddr_i,
    output logic [63:0]       csr_rdata_o,
    output logic              csr_hit_o,

    input  logic              csr_we_i,
    input  logic [11:0]       csr_waddr_i,
    input  logic [63:0]       csr_wdata_i,

    // -------------------------------------------------------------------------
    // Retirement Interface (from Superscalar ROB)
    // -------------------------------------------------------------------------
    input  logic [1:0]        retire_valid_i,
    input  rob_idx_t          retire_rob_idx_i     [1:0],

    // -------------------------------------------------------------------------
    // Branch Recovery Interface (for Precise Mispredict Retirement Events)
    // -------------------------------------------------------------------------
    input  logic              recover_valid_i,
    input  rob_idx_t          recover_rob_idx_i,
    input  branch_type_t      recover_br_type_i,
    input  logic              flush_valid_i,

    // -------------------------------------------------------------------------
    // 48 Hardware Performance Event Sources (0x01 .. 0x30)
    // -------------------------------------------------------------------------
    input  logic              ev_fetch_cycles_i,     // 0x01: EV_FETCH_CYCLES
    input  logic              ev_fetch_blocks_i,     // 0x02: EV_FETCH_BLOCKS
    input  logic [1:0]        ev_fetch_uops_i,       // 0x03: EV_FETCH_UOPS
    input  logic              ev_fetch_fq_starved_i, // 0x04: EV_FETCH_FQ_STARVED
    input  logic              ev_fetch_fq_full_i,    // 0x05: EV_FETCH_FQ_FULL
    input  logic              ev_fetch_odd_slot_i,   // 0x06: EV_FETCH_ODD_SLOT
    input  logic              ev_l1i_hits_i,         // 0x07: EV_L1I_HITS
    input  logic              ev_l1i_misses_i,       // 0x08: EV_L1I_MISSES
    input  logic [1:0]        ev_l1i_imshr_occ_i,    // 0x09: EV_L1I_IMSHR_OCC
    input  logic              ev_itlb_misses_i,      // 0x0A: EV_ITLB_MISSES
    input  logic              ev_btb_queries_i,      // 0x0B: EV_BTB_QUERIES
    input  logic              ev_btb_hits_i,         // 0x0C: EV_BTB_HITS
    input  logic              ev_bpu_cond_pred_i,    // 0x0D: EV_BPU_COND_PRED
    // 0x0E: EV_BPU_DIR_MISPRED (precise at retire, generated internally)
    // 0x0F: EV_BPU_TGT_MISPRED (precise at retire, generated internally)
    input  logic              ev_ras_call_push_i,    // 0x10: EV_RAS_CALL_PUSH
    input  logic              ev_ras_ret_pop_i,      // 0x11: EV_RAS_RET_POP
    // 0x12: EV_RAS_RET_MISPRED (precise at retire, generated internally)
    input  logic [1:0]        ev_rename_uops_i,      // 0x13: EV_RENAME_UOPS
    input  logic              ev_stall_rob_full_i,   // 0x14: EV_STALL_ROB_FULL
    input  logic              ev_stall_intiq_full_i, // 0x15: EV_STALL_INTIQ_FULL
    input  logic              ev_stall_memiq_full_i, // 0x16: EV_STALL_MEMIQ_FULL
    input  logic              ev_stall_lq_full_i,    // 0x17: EV_STALL_LQ_FULL
    input  logic              ev_stall_sq_full_i,    // 0x18: EV_STALL_SQ_FULL
    input  logic              ev_stall_chkpt_full_i, // 0x19: EV_STALL_CHKPT_FULL
    input  logic              ev_stall_recovery_i,   // 0x1A: EV_STALL_RECOVERY
    input  logic              ev_issue_port0_i,      // 0x1B: EV_ISSUE_PORT0
    input  logic              ev_issue_port1_alu_i,  // 0x1C: EV_ISSUE_PORT1_ALU
    input  logic              ev_issue_port1_mul_i,  // 0x1D: EV_ISSUE_PORT1_MUL
    input  logic              ev_issue_port1_div_i,  // 0x1E: EV_ISSUE_PORT1_DIV
    input  logic              ev_issue_port2_agu_i,  // 0x1F: EV_ISSUE_PORT2_AGU
    input  logic              ev_port1_wb_stall_i,   // 0x20: EV_PORT1_WB_STALL
    input  logic              ev_intiq_empty_i,      // 0x21: EV_INTIQ_EMPTY
    input  logic              ev_memiq_empty_i,      // 0x22: EV_MEMIQ_EMPTY
    input  logic              ev_load_issued_i,      // 0x23: EV_LOAD_ISSUED
    input  logic              ev_load_speculative_i, // 0x24: EV_LOAD_SPECULATIVE (Phase B)
    input  logic              ev_load_fwd_exact_i,   // 0x25: EV_LOAD_FWD_EXACT
    input  logic              ev_load_fwd_partial_i, // 0x26: EV_LOAD_FWD_PARTIAL
    input  logic              ev_load_raw_violat_i,  // 0x27: EV_LOAD_RAW_VIOLAT (Phase B)
    input  logic              ev_l1d_hits_i,         // 0x28: EV_L1D_HITS
    input  logic              ev_l1d_misses_i,       // 0x29: EV_L1D_MISSES
    input  logic [2:0]        ev_l1d_mshr_occ_i,     // 0x2A: EV_L1D_MSHR_OCC
    input  logic              ev_l1d_wbb_full_i,     // 0x2B: EV_L1D_WBB_FULL
    input  logic              ev_dtlb_misses_i,      // 0x2C: EV_DTLB_MISSES
    input  logic              ev_retire_cycles_0_i,  // 0x2D: EV_RETIRE_CYCLES_0
    input  logic              ev_retire_cycles_1_i,  // 0x2E: EV_RETIRE_CYCLES_1
    input  logic              ev_retire_cycles_2_i,  // 0x2F: EV_RETIRE_CYCLES_2
    input  logic              ev_serialize_cycles_i, // 0x30: EV_SERIALIZE_CYCLES
    // Milestone 7 Multi-Banked Memory Telemetry Events (0x31 .. 0x38, §10.2)
    input  logic              ev_mem_dual_issue_i,         // 0x31: EV_MEM_DUAL_ISSUE / EV_LSU_DUAL_ISSUE
    input  logic [1:0]        ev_l1d_bank_access_i,        // 0x32: EV_L1D_BANK_ACCESS
    input  logic              ev_l1d_bank_conflict_i,      // 0x33: EV_L1D_BANK_CONFLICT
    input  logic              ev_l1d_bank_broadcast_i,     // 0x34: EV_L1D_BANK_BROADCAST
    input  logic              ev_store_drain_concurrent_i, // 0x35: EV_STORE_DRAIN_CONCURRENT
    input  logic              ev_snoop_queries_i,          // 0x36: EV_SNOOP_QUERIES
    input  logic              ev_snoop_hits_i,             // 0x37: EV_SNOOP_HITS
    input  logic              ev_snoop_replays_i,          // 0x38: EV_SNOOP_REPLAYS

    // Milestone 8 FP and Vector Telemetry Events (0x39 .. 0x40, §10.2)
    input  logic              ev_fp_issue_i,               // 0x39: EV_FP_ISSUE
    input  logic              ev_fp_fma_busy_i,            // 0x3A: EV_FP_FMA_BUSY
    input  logic              ev_fp_fdiv_stall_i,          // 0x3B: EV_FP_FDIV_STALL
    input  logic              ev_fp_rename_stall_i,        // 0x3C: EV_FP_RENAME_STALL
    input  logic              ev_vec_uop_commit_i,         // 0x3D: EV_VEC_UOP_COMMIT
    input  logic              ev_vec_mem_traffic_i,        // 0x3E: EV_VEC_MEM_TRAFFIC
    input  logic              ev_vec_viq_full_i,           // 0x3F: EV_VEC_VIQ_FULL
    input  logic              ev_vec_fof_trunc_i,          // 0x40: EV_VEC_FOF_TRUNC

    // External CLINT mtime input (for CSR 0xC01 time / mhpmcounter_o[1])
    input  logic [63:0]       mtime_i,

    // Phase 1 Extended Architectural Observability Events (0x41 .. 0x4A)
    input  logic [1:0]        ev_l1d_miss_cold_i,          // 0x41: L1D miss count (invalid way / cold)
    input  logic [1:0]        ev_l1d_miss_conflict_i,      // 0x42: L1D miss count (valid victim / conflict+capacity)
    input  logic [1:0]        ev_l1d_dirty_evict_i,        // 0x43: L1D miss causing dirty victim WBB eviction count
    input  logic              ev_bpu_miss_btb_i,           // 0x44: BPU recovery: BTB miss / wrong target
    input  logic              ev_bpu_miss_tage_i,          // 0x45: BPU recovery: TAGE direction miss
    input  logic              ev_bpu_miss_ras_i,           // 0x46: BPU recovery: RAS return target miss
    input  logic              ev_bpu_miss_jalr_i,          // 0x47: BPU recovery: indirect JALR target miss
    input  logic              ev_stall_freelist_i,         // 0x48: Rename stall due to integer freelist empty
    input  logic              ev_bpu_early_jal_i,          // 0x49: Stage F3 early JAL redirect
    input  logic              ev_stall_serialize_i,        // 0x4A: Rename stall due to system serialization

    // Slice-4 S4-M0 Extended Observability Events (0x4B .. 0x51, read-only)
    input  logic              ev_rvc_f3_hold_i,            // 0x4B: RVC F3 parcel-stepper hold (stalls L1I)
    input  logic              ev_rvc_split_solo_i,         // 0x4C: RVC cross-64B-line split_hold_q solo issue
    input  logic              ev_rvc_f3_phantom_i,         // 0x4D: RVC/F3 phantom-BPU redirect bubble
    input  logic              ev_l1i_miss_cyc_i,           // 0x4E: Cycles with active L1I IMSHR miss
    input  logic              ev_trap_misalign_ld_i,       // 0x4F: Misaligned load trap taken (cause=4)
    input  logic              ev_trap_misalign_st_i,       // 0x50: Misaligned store/AMO trap taken (cause=6)
    input  logic              ev_trap_sync_total_i,        // 0x51: Total synchronous traps taken

    // -------------------------------------------------------------------------
    // Deterministic Single-Owner CPI Classification Predicates (Section 9.1)
    // -------------------------------------------------------------------------
    input  logic              cpi_serialize_i,       // Priority 1: FENCE.I, SFENCE.VMA, CSR serialize
    input  logic              cpi_br_recover_i,      // Priority 2: recovering_o == 1
    input  logic              cpi_productive_i,      // Priority 3: retire_count > 0
    input  logic              cpi_mem_stall_i,       // Priority 4: ROB head waiting on memory
    input  logic              cpi_be_rename_i,       // Priority 5: FQ non-empty, Rename stalled
    input  logic              cpi_be_sched_i,        // Priority 6: ROB non-empty, 0 ready uops
    input  logic              cpi_fe_starve_i,       // Priority 7: FQ empty while core active

    // -------------------------------------------------------------------------
    // Observability & Diagnostics Outputs (for TB & Profiling Engine)
    // -------------------------------------------------------------------------
    output logic [63:0]       mcycle_o,
    output logic [63:0]       minstret_o,
    output logic [63:0]       mhpmcounter_o        [32],
    output logic [63:0]       cpi_category_o       [8],
    output logic [7:0]        cpi_active_owner_o,
    output logic [64:1]       raw_event_pulse_o,
    output logic [74:65]      raw_event_ext_pulse_o
);

    // =========================================================================
    // 1. Precise Branch Mispredict Retirement Tracking (Events 0x0E, 0x0F, 0x12)
    // =========================================================================
    logic         pending_mispred_valid_q;
    rob_idx_t     pending_mispred_rob_idx_q;
    branch_type_t pending_mispred_type_q;

    always_ff @(posedge clk_i) begin
        if (rst_i || flush_valid_i) begin
            pending_mispred_valid_q   <= 1'b0;
            pending_mispred_rob_idx_q <= '0;
            pending_mispred_type_q    <= BR_TYPE_COND;
        end else begin
            if (recover_valid_i) begin
                pending_mispred_valid_q   <= 1'b1;
                pending_mispred_rob_idx_q <= recover_rob_idx_i;
                pending_mispred_type_q    <= recover_br_type_i;
            end else if (pending_mispred_valid_q) begin
                if ((retire_valid_i[0] && (retire_rob_idx_i[0] == pending_mispred_rob_idx_q)) ||
                    (retire_valid_i[1] && (retire_rob_idx_i[1] == pending_mispred_rob_idx_q))) begin
                    pending_mispred_valid_q <= 1'b0;
                end
            end
        end
    end

    wire mispred_retiring = pending_mispred_valid_q && (
        (retire_valid_i[0] && (retire_rob_idx_i[0] == pending_mispred_rob_idx_q)) ||
        (retire_valid_i[1] && (retire_rob_idx_i[1] == pending_mispred_rob_idx_q))
    );

    // Slice-3A S3A-M1a: Register mispredict-retirement pulses by 1 clock cycle
    // to break the retire_rob_idx_i -> comparator -> 64-bit counter critical path.
    logic ev_bpu_dir_mispred_q;
    logic ev_bpu_tgt_mispred_q;
    logic ev_ras_ret_mispred_q;
    // Slice-4 S4-M0: Register synchronous trap pulses by 1 cycle (zero timing load on ROB/CSR)
    logic ev_trap_misalign_ld_q;
    logic ev_trap_misalign_st_q;
    logic ev_trap_sync_total_q;

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            ev_bpu_dir_mispred_q  <= 1'b0;
            ev_bpu_tgt_mispred_q  <= 1'b0;
            ev_ras_ret_mispred_q  <= 1'b0;
            ev_trap_misalign_ld_q <= 1'b0;
            ev_trap_misalign_st_q <= 1'b0;
            ev_trap_sync_total_q  <= 1'b0;
        end else begin
            ev_bpu_dir_mispred_q  <= mispred_retiring && (pending_mispred_type_q == BR_TYPE_COND);
            ev_bpu_tgt_mispred_q  <= mispred_retiring && ((pending_mispred_type_q == BR_TYPE_JALR) ||
                                                          (pending_mispred_type_q == BR_TYPE_IND) ||
                                                          (pending_mispred_type_q == BR_TYPE_CALL));
            ev_ras_ret_mispred_q  <= mispred_retiring && ((pending_mispred_type_q == BR_TYPE_RET) ||
                                                          (pending_mispred_type_q == BR_TYPE_CORO));
            ev_trap_misalign_ld_q <= ev_trap_misalign_ld_i;
            ev_trap_misalign_st_q <= ev_trap_misalign_st_i;
            ev_trap_sync_total_q  <= ev_trap_sync_total_i;
        end
    end

    // =========================================================================
    // 2. Hardware Performance Event Value Multiplexer (0x01 .. 0x51)
    //    All event increments fit within 3 bits (0..7), minimizing adder width.
    // =========================================================================
    logic [2:0] event_val [82]; // 0x00 .. 0x51

    always_comb begin
        event_val[7'h00] = 3'd0;
        event_val[7'h01] = {2'd0, ev_fetch_cycles_i};
        event_val[7'h02] = {2'd0, ev_fetch_blocks_i};
        event_val[7'h03] = {1'd0, ev_fetch_uops_i};
        event_val[7'h04] = {2'd0, ev_fetch_fq_starved_i};
        event_val[7'h05] = {2'd0, ev_fetch_fq_full_i};
        event_val[7'h06] = {2'd0, ev_fetch_odd_slot_i};
        event_val[7'h07] = {2'd0, ev_l1i_hits_i};
        event_val[7'h08] = {2'd0, ev_l1i_misses_i};
        event_val[7'h09] = {1'd0, ev_l1i_imshr_occ_i};
        event_val[7'h0A] = {2'd0, ev_itlb_misses_i};
        event_val[7'h0B] = {2'd0, ev_btb_queries_i};
        event_val[7'h0C] = {2'd0, ev_btb_hits_i};
        event_val[7'h0D] = {2'd0, ev_bpu_cond_pred_i};
        event_val[7'h0E] = {2'd0, ev_bpu_dir_mispred_q};
        event_val[7'h0F] = {2'd0, ev_bpu_tgt_mispred_q};
        event_val[7'h10] = {2'd0, ev_ras_call_push_i};
        event_val[7'h11] = {2'd0, ev_ras_ret_pop_i};
        event_val[7'h12] = {2'd0, ev_ras_ret_mispred_q};
        event_val[7'h13] = {1'd0, ev_rename_uops_i};
        event_val[7'h14] = {2'd0, ev_stall_rob_full_i};
        event_val[7'h15] = {2'd0, ev_stall_intiq_full_i};
        event_val[7'h16] = {2'd0, ev_stall_memiq_full_i};
        event_val[7'h17] = {2'd0, ev_stall_lq_full_i};
        event_val[7'h18] = {2'd0, ev_stall_sq_full_i};
        event_val[7'h19] = {2'd0, ev_stall_chkpt_full_i};
        event_val[7'h1A] = {2'd0, ev_stall_recovery_i};
        event_val[7'h1B] = {2'd0, ev_issue_port0_i};
        event_val[7'h1C] = {2'd0, ev_issue_port1_alu_i};
        event_val[7'h1D] = {2'd0, ev_issue_port1_mul_i};
        event_val[7'h1E] = {2'd0, ev_issue_port1_div_i};
        event_val[7'h1F] = {2'd0, ev_issue_port2_agu_i};
        event_val[7'h20] = {2'd0, ev_port1_wb_stall_i};
        event_val[7'h21] = {2'd0, ev_intiq_empty_i};
        event_val[7'h22] = {2'd0, ev_memiq_empty_i};
        event_val[7'h23] = {2'd0, ev_load_issued_i};
        event_val[7'h24] = {2'd0, ev_load_speculative_i}; // Phase B only (0 in Phase A)
        event_val[7'h25] = {2'd0, ev_load_fwd_exact_i};
        event_val[7'h26] = {2'd0, ev_load_fwd_partial_i};
        event_val[7'h27] = {2'd0, ev_load_raw_violat_i};  // Phase B only (0 in Phase A)
        event_val[7'h28] = {2'd0, ev_l1d_hits_i};
        event_val[7'h29] = {2'd0, ev_l1d_misses_i};
        event_val[7'h2A] = ev_l1d_mshr_occ_i;
        event_val[7'h2B] = {2'd0, ev_l1d_wbb_full_i};
        event_val[7'h2C] = {2'd0, ev_dtlb_misses_i};
        event_val[7'h2D] = {2'd0, ev_retire_cycles_0_i};
        event_val[7'h2E] = {2'd0, ev_retire_cycles_1_i};
        event_val[7'h2F] = {2'd0, ev_retire_cycles_2_i};
        event_val[7'h30] = {2'd0, ev_serialize_cycles_i};
        event_val[7'h31] = {2'd0, ev_mem_dual_issue_i};
        event_val[7'h32] = {1'd0, ev_l1d_bank_access_i};
        event_val[7'h33] = {2'd0, ev_l1d_bank_conflict_i};
        event_val[7'h34] = {2'd0, ev_l1d_bank_broadcast_i};
        event_val[7'h35] = {2'd0, ev_store_drain_concurrent_i};
        event_val[7'h36] = {2'd0, ev_snoop_queries_i};
        event_val[7'h37] = {2'd0, ev_snoop_hits_i};
        event_val[7'h38] = {2'd0, ev_snoop_replays_i};
        event_val[7'h39] = {2'd0, ev_fp_issue_i};
        event_val[7'h3A] = {2'd0, ev_fp_fma_busy_i};
        event_val[7'h3B] = {2'd0, ev_fp_fdiv_stall_i};
        event_val[7'h3C] = {2'd0, ev_fp_rename_stall_i};
        event_val[7'h3D] = {2'd0, ev_vec_uop_commit_i};
        event_val[7'h3E] = {2'd0, ev_vec_mem_traffic_i};
        event_val[7'h3F] = {2'd0, ev_vec_viq_full_i};
        event_val[7'h40] = {2'd0, ev_vec_fof_trunc_i};
        event_val[7'h41] = {1'd0, ev_l1d_miss_cold_i};
        event_val[7'h42] = {1'd0, ev_l1d_miss_conflict_i};
        event_val[7'h43] = {1'd0, ev_l1d_dirty_evict_i};
        event_val[7'h44] = {2'd0, ev_bpu_miss_btb_i};
        event_val[7'h45] = {2'd0, ev_bpu_miss_tage_i};
        event_val[7'h46] = {2'd0, ev_bpu_miss_ras_i};
        event_val[7'h47] = {2'd0, ev_bpu_miss_jalr_i};
        event_val[7'h48] = {2'd0, ev_stall_freelist_i};
        event_val[7'h49] = {2'd0, ev_bpu_early_jal_i};
        event_val[7'h4A] = {2'd0, ev_stall_serialize_i};
        event_val[7'h4B] = {2'd0, ev_rvc_f3_hold_i};
        event_val[7'h4C] = {2'd0, ev_rvc_split_solo_i};
        event_val[7'h4D] = {2'd0, ev_rvc_f3_phantom_i};
        event_val[7'h4E] = {2'd0, ev_l1i_miss_cyc_i};
        event_val[7'h4F] = {2'd0, ev_trap_misalign_ld_q};
        event_val[7'h50] = {2'd0, ev_trap_misalign_st_q};
        event_val[7'h51] = {2'd0, ev_trap_sync_total_q};
    end

    // Raw pulse output for observability
    always_comb begin
        for (int e = 1; e <= 64; e++) begin
            raw_event_pulse_o[e] = (event_val[e] != 3'd0);
        end
        for (int e = 65; e <= 74; e++) begin
            raw_event_ext_pulse_o[e] = (event_val[e] != 3'd0);
        end
    end

    // =========================================================================
    // 3. Base Architected Performance Counters: mcountinhibit, mcycle, minstret
    // =========================================================================
    logic [31:0] mcountinhibit_q;
    logic [63:0] mcycle_q;
    logic [63:0] minstret_q;
    logic        mcycle_overwritten_q;

    wire mcountinhibit_we = csr_we_i && (csr_waddr_i == 12'h320);
    wire mcycle_we        = csr_we_i && (csr_waddr_i == 12'hB00);
    wire minstret_we      = csr_we_i && (csr_waddr_i == 12'hB02);

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            mcountinhibit_q <= 32'd0;
        end else if (mcountinhibit_we) begin
            // Bit 1 (TM/time) is read-only 0 per Sail platform config (writable 0xFFFF_FFFD)
            mcountinhibit_q <= csr_wdata_i[31:0] & 32'hFFFF_FFFD;
        end
    end

    // Helper: 4x16-bit carry-select 64-bit + 3-bit incrementer (closes >= 500 MHz
    // with 0 added latency across mcycle, minstret, mhpmcounter3..31, and CPI buckets).
    function automatic logic [63:0] cs_add64_3b(input logic [63:0] cur, input logic [2:0] inc);
        logic [16:0] s0;
        logic [15:0] s1_p1, s2_p1, s3_p1;
        logic        c1, c2, c3;
        s0    = {1'b0, cur[15:0]} + {14'd0, inc};
        s1_p1 = cur[31:16] + 16'd1;
        s2_p1 = cur[47:32] + 16'd1;
        s3_p1 = cur[63:48] + 16'd1;
        c1    = s0[16];
        c2    = c1 && (&cur[31:16]);
        c3    = c2 && (&cur[47:32]);
        return {
            c3 ? s3_p1 : cur[63:48],
            c2 ? s2_p1 : cur[47:32],
            c1 ? s1_p1 : cur[31:16],
            s0[15:0]
        };
    endfunction

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            mcycle_q             <= 64'd0;
            mcycle_overwritten_q <= 1'b0;
        end else if (mcycle_we) begin
            mcycle_q             <= csr_wdata_i;
            mcycle_overwritten_q <= 1'b1;
        end else if (!mcountinhibit_q[0]) begin
            mcycle_q <= cs_add64_3b(mcycle_q, 3'd1);
        end
    end

    wire [2:0] minstret_inc = {2'd0, retire_valid_i[0]} + {2'd0, retire_valid_i[1]};

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            minstret_q <= 64'd0;
        end else if (minstret_we) begin
            minstret_q <= csr_wdata_i;
        end else if (!mcountinhibit_q[2]) begin
            minstret_q <= cs_add64_3b(minstret_q, minstret_inc);
        end
    end

    assign mcycle_o   = mcycle_q;
    assign minstret_o = minstret_q;

    // -------------------------------------------------------------------------
    // 4. Programmable Performance Counters & Selectors (hpmcounter3..31)
    //    4x16-bit carry-select incrementer closes >= 500 MHz with 0 added cycles.
    // -------------------------------------------------------------------------
    logic [55:0] mhpmevent_q   [3:31];
    logic [63:0] mhpmcounter_q [3:31];

    generate
        for (genvar c = 3; c <= 31; c++) begin : g_hpm_counters
            wire        sel_we = csr_we_i && (csr_waddr_i == (12'h320 + 12'(c)));
            wire        cnt_we = csr_we_i && (csr_waddr_i == (12'hB00 + 12'(c)));
            wire        ev_en  = !mcountinhibit_q[c] && (mhpmevent_q[c][55:7] == 49'd0) && (mhpmevent_q[c][6:0] <= 7'h51);
            wire [2:0]  ev_inc = ev_en ? event_val[mhpmevent_q[c][6:0]] : 3'd0;

            // Parallel 4x16-bit carry-select increment (only low 16b sees ev_inc)
            wire [16:0] seg0_sum = {1'b0, mhpmcounter_q[c][15:0]} + {14'd0, ev_inc};
            wire [15:0] seg1_p1  = mhpmcounter_q[c][31:16] + 16'd1;
            wire [15:0] seg2_p1  = mhpmcounter_q[c][47:32] + 16'd1;
            wire [15:0] seg3_p1  = mhpmcounter_q[c][63:48] + 16'd1;
            wire        seg1_all1 = &mhpmcounter_q[c][31:16];
            wire        seg2_all1 = &mhpmcounter_q[c][47:32];
            wire        c1 = seg0_sum[16];
            wire        c2 = c1 && seg1_all1;
            wire        c3 = c2 && seg2_all1;
            wire [63:0] cnt_next = {
                c3 ? seg3_p1 : mhpmcounter_q[c][63:48],
                c2 ? seg2_p1 : mhpmcounter_q[c][47:32],
                c1 ? seg1_p1 : mhpmcounter_q[c][31:16],
                seg0_sum[15:0]
            };

            always_ff @(posedge clk_i) begin
                if (rst_i) begin
                    mhpmevent_q[c]   <= 56'd0;
                    mhpmcounter_q[c] <= 64'd0;
                end else begin
                    // Selector update (56-bit event mask per Sail platform config)
                    if (sel_we) begin
                        mhpmevent_q[c] <= csr_wdata_i[55:0];
                    end

                    // Counter update: CSR write overrides hardware increment
                    if (cnt_we) begin
                        mhpmcounter_q[c] <= csr_wdata_i;
                    end else if (ev_en) begin
                        mhpmcounter_q[c] <= cnt_next;
                    end
                end
            end
        end
    endgenerate

    // Export array of 32 counters for observability
    always_comb begin
        mhpmcounter_o[0] = mcycle_q;
        mhpmcounter_o[1] = mtime_i; // CLINT mtime (architected time)
        mhpmcounter_o[2] = minstret_q;
        for (int i = 3; i <= 31; i++) begin
            mhpmcounter_o[i] = mhpmcounter_q[i];
        end
    end

    // =========================================================================
    // 5. Authoritative Single-Owner CPI Cycle Accounting Engine (Section 9)
    // =========================================================================
    // Priority Hierarchy (Priority 1 through Priority 8, mutually exclusive):
    // 1. C_serialize
    // 2. C_br_recover
    // 3. C_productive
    // 4. C_mem_stall
    // 5. C_be_rename
    // 6. C_be_sched
    // 7. C_fe_starve
    // 8. C_idle_other
    logic [7:0] cpi_owner; // One-hot active category owner

    always_comb begin
        cpi_owner = 8'b0;
        if (cpi_serialize_i) begin
            cpi_owner[0] = 1'b1; // Category 0: C_serialize (Priority 1)
        end else if (cpi_br_recover_i) begin
            cpi_owner[1] = 1'b1; // Category 1: C_br_recover (Priority 2)
        end else if (cpi_productive_i) begin
            cpi_owner[2] = 1'b1; // Category 2: C_productive (Priority 3)
        end else if (cpi_mem_stall_i) begin
            cpi_owner[3] = 1'b1; // Category 3: C_mem_stall (Priority 4)
        end else if (cpi_be_rename_i) begin
            cpi_owner[4] = 1'b1; // Category 4: C_be_rename (Priority 5)
        end else if (cpi_be_sched_i) begin
            cpi_owner[5] = 1'b1; // Category 5: C_be_sched (Priority 6)
        end else if (cpi_fe_starve_i) begin
            cpi_owner[6] = 1'b1; // Category 6: C_fe_starve (Priority 7)
        end else begin
            cpi_owner[7] = 1'b1; // Category 7: C_idle_other (Priority 8)
        end
    end

    assign cpi_active_owner_o = cpi_owner;

    logic [63:0] cpi_category_q [8];

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            for (int k = 0; k < 8; k++) begin
                cpi_category_q[k] <= 64'd0;
            end
        end else if (!mcountinhibit_q[0]) begin
            for (int k = 0; k < 8; k++) begin
                if (cpi_owner[k]) begin
                    cpi_category_q[k] <= cs_add64_3b(cpi_category_q[k], 3'd1);
                end
            end
        end
    end

    always_comb begin
        for (int k = 0; k < 8; k++) begin
            cpi_category_o[k] = cpi_category_q[k];
        end
    end

    // Dynamic Zero-Leakage Assertion (Section 9.2)
`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
        if (!rst_i && !mcycle_overwritten_q) begin
            // Verify that the sum of the 8 categories equals mcycle
            // (holding when mcycle has not been overwritten by CSR)
            assert (
                cpi_category_q[0] + cpi_category_q[1] + cpi_category_q[2] + cpi_category_q[3] +
                cpi_category_q[4] + cpi_category_q[5] + cpi_category_q[6] + cpi_category_q[7] == mcycle_q
            ) else $error("[HPM CPI LEAKAGE ERROR] Sum of 8 CPI categories != mcycle!");
        end
    end
`endif

    // =========================================================================
    // 6. CSR Read Bus Decoder
    // =========================================================================
    always_comb begin
        csr_hit_o   = 1'b1;
        csr_rdata_o = 64'd0;

        case (csr_raddr_i)
            12'h320:          csr_rdata_o = {32'd0, mcountinhibit_q};
            12'hB00, 12'hC00: csr_rdata_o = mcycle_q;
            12'hC01:          csr_rdata_o = mtime_i;
            12'hB02, 12'hC02: csr_rdata_o = minstret_q;
            default: begin
                if (csr_raddr_i >= 12'hB03 && csr_raddr_i <= 12'hB1F) begin
                    csr_rdata_o = mhpmcounter_q[csr_raddr_i[4:0]];
                end else if (csr_raddr_i >= 12'hC03 && csr_raddr_i <= 12'hC1F) begin
                    csr_rdata_o = mhpmcounter_q[csr_raddr_i[4:0]];
                end else if (csr_raddr_i >= 12'h323 && csr_raddr_i <= 12'h33F) begin
                    csr_rdata_o = {8'd0, mhpmevent_q[csr_raddr_i[4:0]]};
                end else begin
                    csr_hit_o   = 1'b0;
                    csr_rdata_o = 64'd0;
                end
            end
        endcase
    end

endmodule

`endif // FURSOY_S1_HPM_SV
