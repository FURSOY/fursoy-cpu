`ifndef FURSOY_S1_FRONTEND_SV
`define FURSOY_S1_FRONTEND_SV

// =============================================================================
// Fursoy Slice-1 Frontend Subsystem — Milestone 4
// =============================================================================
// Integrates:
// - F0 GenPC: Deterministic redirect priority arbiter, odd-slot next-PC +4 calculation.
// - F1 ReqMem: Virtual instruction address generation, ITLB lookup, parallel BPU query.
// - F2 RspMem: Non-blocking L1I cache lookup, 2 I-MSHRs, F2 synchronous skid buffer.
// - F3 Align: 64-bit fetch block extraction, odd-slot masking, gated early JAL redirect.
// - F4 Queue: 16-entry decoupled Fetch Queue FIFO with compact 73-bit RAS undo checkpoints.
// - D0 Decode: 2-wide parallel decoder with decode exception bypass.
// - M4 System Serialization Controller for FENCE.I.
// - Hardware Performance Event Counters (18 architectural telemetry counters).
// Reference: docs/architecture/slice1-m4-frontend-v1.md
// =============================================================================

`include "fursoy_s1_pkg.sv"
`include "fursoy_s1_ks_adder.sv"
`include "fursoy_s1_bpu.sv"
`include "fursoy_s1_itlb.sv"
`include "fursoy_s1_ptw.sv"
`include "fursoy_s1_l1i.sv"
`include "fursoy_s1_fetch_queue.sv"
`include "fursoy_s1_decode.sv"
`include "fursoy_s1_serialization.sv"

/* verilator lint_off UNUSEDSIGNAL */
module fursoy_s1_frontend
    import fursoy_s1_pkg::*;
#(
    parameter logic [63:0] RESET_PC = 64'h0000_0000_8000_0000,
    parameter bit SMP_COHERENCE_EN = 1'b0,
    parameter bit RVV_EN           = 1'b0,
    parameter logic [63:0] DRAM_SIZE = DRAM_DEFAULT_SIZE
) (
    input  logic              clk_i,
    input  logic              rst_i,
    input  logic              frontend_en_i,        // High = active, Low = held in reset
    input  logic              wfi_sleep_i,
    input  logic              sfence_active_i,

    // Architectural System State (from CSRs / Privilege Mode)
    input  logic [1:0]        priv_mode_i,          // 00=U, 01=S, 11=M
    input  logic [63:0]       mstatus_i,
    input  logic [63:0]       satp_i,
    input  logic [2:0]        fcsr_frm_i,
    input  logic              menvcfg_cbze_i,
    input  logic              senvcfg_cbze_i,
    input  logic              menvcfg_pbmte_i,
    input  logic              menvcfg_cbcfe_i,
    input  logic [1:0]        menvcfg_cbie_i,
    input  logic              senvcfg_cbcfe_i,
    input  logic [1:0]        senvcfg_cbie_i,
    input  logic [63:0]       vtype_i,
    input  logic              pmp_allow_i,          // Legacy external PMP override (tied 1 in SoC)
    input  pmp_bus_t          pmp_bus_i,            // Pre-decoded 16-entry PMP bus (Invariant I5)

    // -------------------------------------------------------------------------
    // Redirect Interfaces (Deterministic Priority Hierarchy per Section 11)
    // -------------------------------------------------------------------------
    // Priority 2: Trap (ROB Head)
    input  logic              trap_valid_i,
    input  logic [63:0]       trap_target_i,

    // Priority 3: Return (MRET / SRET)
    input  logic              mret_valid_i,
    input  logic [63:0]       mret_target_i,

    // Priority 4: Port 0 Mispredict Recovery
    input  logic              recover_valid_i,
    input  rob_idx_t          recover_rob_idx_i,
    input  chkpt_idx_t        recover_chkpt_id_i,
    input  logic              recover_actual_taken_i,
    input  logic [63:0]       recover_target_i,

    // Milestone 5 Phase B1: ROB-Head Memory Replay Interface
    input  logic              mem_replay_valid_i,
    input  logic [63:0]       mem_replay_pc_i,

    // Flush Input (Traps, Interrupts)
    input  logic              flush_valid_i,

    // -------------------------------------------------------------------------
    // SFENCE.VMA Interface
    // -------------------------------------------------------------------------
    input  logic              sfence_vma_valid_i,
    input  logic [63:0]       sfence_vma_va_i,
    input  logic [15:0]       sfence_vma_asid_i,
    input  logic              sfence_vma_rs1_zero_i,
    input  logic              sfence_vma_rs2_zero_i,

    // -------------------------------------------------------------------------
    // Branch Checkpoint Capture at Rename (from M1 Substrate)
    // -------------------------------------------------------------------------
    input  logic              chkpt_alloc_valid0_i,
    input  chkpt_idx_t        chkpt_alloc_id0_i,
    input  ghr_t              chkpt_alloc_ghr0_i,
    input  ras_chkpt_id_t     chkpt_alloc_ras0_i,
    input  tage_csr_bundle_t  chkpt_alloc_csr0_i,

    input  logic              chkpt_alloc_valid1_i,
    input  chkpt_idx_t        chkpt_alloc_id1_i,
    input  ghr_t              chkpt_alloc_ghr1_i,
    input  ras_chkpt_id_t     chkpt_alloc_ras1_i,
    input  tage_csr_bundle_t  chkpt_alloc_csr1_i,

    // Predictor Training from Committed Control-Flow
    input  logic              train_valid_i,
    input  logic [63:0]       train_pc_i,
    input  logic              train_actual_taken_i,
    input  logic [63:0]       train_actual_target_i,
    input  branch_type_t      train_br_type_i,
    input  ghr_t              train_ghr_i,
    input  logic              train_is_rvc_i,

    // Architectural Commit History Interface (survives non-branch traps)
    input  logic              commit_valid0_i,
    input  logic [63:0]       commit_pc0_i,
    input  branch_type_t      commit_br_type0_i,
    input  logic              commit_taken0_i,
    input  logic              commit_is_rvc0_i,
    input  logic              commit_valid1_i,
    input  logic [63:0]       commit_pc1_i,
    input  branch_type_t      commit_br_type1_i,
    input  logic              commit_taken1_i,
    input  logic              commit_is_rvc1_i,

    // -------------------------------------------------------------------------
    // Decoded Micro-ops Handoff to M1 Rename / Dispatch
    // -------------------------------------------------------------------------
    output logic              uop0_valid_o,
    output uop_decoded_t      uop0_o,
    output ghr_t              uop0_pre_ghr_o,
    output ras_chkpt_id_t     uop0_ras_chkpt_o,
    output tage_csr_bundle_t  uop0_csr_chkpt_o,

    output logic              uop1_valid_o,
    output uop_decoded_t      uop1_o,
    output ghr_t              uop1_pre_ghr_o,
    output ras_chkpt_id_t     uop1_ras_chkpt_o,
    output tage_csr_bundle_t  uop1_csr_chkpt_o,

    input  logic [1:0]        rename_ack_i,         // M1 dispatch acceptance

    // -------------------------------------------------------------------------
    // System Serialization Controller Interface (FENCE.I)
    // -------------------------------------------------------------------------
    input  rob_idx_t          rob_head_i,
    input  rob_epoch_t        retire_epoch_i,
    input  logic              rob_retire_valid_i,
    output logic              retire_ready_o,

    input  logic              sq_empty_i,
    output logic              dcache_clean_all_req_o,
    input  logic              dcache_clean_all_done_i,

    input  logic              alloc0_fence_i_i,
    input  rob_idx_t          alloc0_rob_idx_i,
    input  rob_epoch_t        alloc0_rob_epoch_i,
    input  logic [63:0]       alloc0_pc_i,

    input  logic              alloc1_fence_i_i,
    input  rob_idx_t          alloc1_rob_idx_i,
    input  rob_epoch_t        alloc1_rob_epoch_i,
    input  logic [63:0]       alloc1_pc_i,

    // -------------------------------------------------------------------------
    // External Memory Refill / PTW Bus Interface
    // -------------------------------------------------------------------------
    // L1I Refill Bus (64-byte line)
    output logic              l1i_bus_rd_req_valid_o,
    output logic [49:0]       l1i_bus_rd_req_addr_o,
    output logic [1:0]        l1i_bus_rd_req_tag_o,
    input  logic              l1i_bus_rd_req_ready_i,

    input  logic              l1i_bus_rd_rsp_valid_i,
    input  logic [1:0]        l1i_bus_rd_rsp_tag_i,
    input  logic [511:0]      l1i_bus_rd_rsp_data_i,
    input  logic              l1i_bus_rd_rsp_error_i,
    input  logic              l1i_inval_line_valid_i,
    input  logic [49:0]       l1i_inval_line_addr_i,

    // PTW Memory Bus (64-bit PTE read)
    output logic              ptw_mem_req_valid_o,
    output logic [55:0]       ptw_mem_req_addr_o,
    input  logic              ptw_mem_req_ready_i,

    input  logic              ptw_mem_rsp_valid_i,
    input  logic [63:0]       ptw_mem_rsp_data_i,
    input  logic              ptw_mem_rsp_error_i,

    // M3 DTLB Request / Response to Shared PTW
    input  logic              dtlb_req_valid_i,
    input  tr_id_t            dtlb_req_tr_id_i,
    input  logic [26:0]       dtlb_req_vpn_i,
    input  logic              dtlb_req_is_store_i,
    input  logic              dtlb_req_is_amo_i,
    output logic              dtlb_req_ready_o,

    output logic              dtlb_rsp_valid_o,
    output tr_id_t            dtlb_rsp_tr_id_o,
    output logic [55:0]       dtlb_rsp_pa_o,
    output logic              dtlb_rsp_page_fault_o,
    output logic              dtlb_rsp_access_fault_o,
    output logic [1:0]        dtlb_rsp_level_o,
    output logic [63:0]       dtlb_rsp_pte_o,

    // -------------------------------------------------------------------------
    // Diagnostics & Performance Counters
    // -------------------------------------------------------------------------
    output logic [4:0]        fetch_queue_count_o,
    output logic              fetch_queue_full_o,
    output logic              fetch_queue_empty_o,

    output logic [63:0]       hpm_fetch_words_o,
    output logic [63:0]       hpm_fetch_uops_o,
    output logic [63:0]       hpm_fetch_empty_cyc_o,
    output logic [63:0]       hpm_fetch_full_cyc_o,
    output logic [63:0]       hpm_l1i_hits_o,
    output logic [63:0]       hpm_l1i_misses_o,
    output logic [63:0]       hpm_itlb_hits_o,
    output logic [63:0]       hpm_itlb_misses_o,
    output logic [63:0]       hpm_btb_hits_o,
    output logic [63:0]       hpm_btb_misses_o,
    output logic [63:0]       hpm_bpu_cond_pred_o,
    output logic [63:0]       hpm_ras_calls_o,
    output logic [63:0]       hpm_ras_returns_o,
    output logic [63:0]       hpm_fence_i_flushes_o,
    output logic [63:0]       hpm_redirect_cyc_o,

    // Diagnostics
    output logic [2:0]        diag_grants_since_itlb_o,

    // Observability & Telemetry (Milestone 5)
    output logic              event_fetch_cycles_o,
    output logic              event_fetch_blocks_o,
    output logic [1:0]        event_fetch_uops_o,
    output logic              event_fetch_fq_starved_o,
    output logic              event_fetch_fq_full_o,
    output logic              event_fetch_odd_slot_o,
    output logic              event_l1i_hits_o,
    output logic              event_l1i_misses_o,
    output logic [1:0]        event_l1i_imshr_occ_o,
    output logic              event_itlb_misses_o,
    output logic              event_btb_queries_o,
    output logic              event_btb_hits_o,
    output logic              event_bpu_cond_pred_o,
    output logic              event_ras_call_push_o,
    output logic              event_ras_ret_pop_o,
    output logic              event_early_jal_o,
    // Slice-4 S4-M0 RVC Frontend Observability Events (read-only, zero functional effect)
    output logic              event_rvc_f3_hold_o,
    output logic              event_rvc_split_solo_o,
    output logic              event_rvc_f3_phantom_o,

    // Milestone 9 Phase A: Architectural Fetch PC Export
    output logic [63:0]       fe_pc_o,
    output logic              fence_i_at_head_o,
    output logic              fence_i_flush_o,

    // Errata E3: Read-only debug-tap exports
    output logic [2:0]        dbg_ptw_state_o,
    output logic              dbg_itlb_busy_o
);

    assign fe_pc_o         = f0_pc_q;
    assign fence_i_flush_o = fence_i_redirect_valid;
    assign dbg_itlb_busy_o = itlb_busy;

    // =========================================================================
    // Subsystem Interconnect Signals
    // =========================================================================
    // Pipeline control
    wire flush_all = rst_i || !frontend_en_i || flush_valid_i;

    // FENCE.I serialization signals
    wire        fence_i_l1i_inval;
    wire        fence_i_frontend_purge;
    wire        fence_i_redirect_valid;
    wire [63:0] fence_i_redirect_target;
    wire        fence_i_event_done;

    // BPU Prediction signals (F0 uBTB + F1 Sync-SRAM Override)
    wire        bpu_ubtb_redirect;
    wire [63:0] bpu_ubtb_target;
    wire        bpu_ubtb_slot;
    wire        bpu_f1_override;
    wire [63:0] bpu_f1_override_target;
    wire        bpu_f1_pred_valid;

    wire        bpu_pred_redirect;
    wire [63:0] bpu_pred_target;
    wire        bpu_pred_slot;

    wire        slot0_btb_hit;
    wire        slot0_pred_taken;
    wire [63:0] slot0_pred_target;
    branch_type_t slot0_br_type;
    wire [1:0]  slot0_slot_hw;
    ghr_t             slot0_pre_ghr;
    ras_chkpt_id_t    slot0_ras_chkpt;
    tage_csr_bundle_t slot0_csr_chkpt;

    wire        slot1_btb_hit;
    wire        slot1_pred_taken;
    wire [63:0] slot1_pred_target;
    branch_type_t slot1_br_type;
    wire [1:0]  slot1_slot_hw;
    ghr_t             slot1_pre_ghr;
    ras_chkpt_id_t    slot1_ras_chkpt;
    tage_csr_bundle_t slot1_csr_chkpt;

    // Stage F3 Early JAL & Phantom/Split-Line Redirect recovery signals
    logic             early_jal_redirect;
    logic [63:0]      early_jal_target;
    ghr_t             early_jal_restore_ghr;
    ras_chkpt_id_t    early_jal_restore_ras;
    tage_csr_bundle_t early_jal_restore_csr;

    logic             f3_phantom_redirect;
    logic [63:0]      f3_phantom_target;
    ghr_t             f3_phantom_restore_ghr;
    ras_chkpt_id_t    f3_phantom_restore_ras;
    tage_csr_bundle_t f3_phantom_restore_csr;
    logic             f3_hold_block;

    // PTW to ITLB superpage and PTE channels
    wire [1:0]   ptw_to_itlb_rsp_level;
    wire [63:0]  ptw_to_itlb_rsp_pte;

    // ITLB signals
    wire        itlb_rsp_valid;
    wire [55:0] itlb_rsp_pa;
    wire        itlb_rsp_page_fault;
    wire        itlb_rsp_access_fault;
    wire        itlb_busy;
    wire        itlb_event_hit;
    wire        itlb_event_miss;
    wire        l1i_event_hit;
    wire        l1i_event_miss;
    wire [1:0]  l1i_imshr_occ;
    wire        btb_event_hit;
    wire        btb_event_miss;
    wire        bpu_event_cond_pred;
    wire        bpu_event_ras_call;
    wire        bpu_event_ras_ret;

    wire        ptw_to_itlb_req_valid;
    wire        ptw_to_itlb_req_itrt_id;
    wire [26:0] ptw_to_itlb_req_vpn;
    wire        ptw_to_itlb_req_ready;

    wire        ptw_to_itlb_rsp_valid;
    wire        ptw_to_itlb_rsp_itrt_id;
    wire [55:0] ptw_to_itlb_rsp_pa;
    wire        ptw_to_itlb_rsp_page_fault;
    wire        ptw_to_itlb_rsp_access_fault;

    // L1I signals
    wire         l1i_ready;
    wire         f3_valid;
    wire [63:0]  f3_pc;
    wire [63:0]  f3_data;
    wire [127:0] f3_data_128;
    wire [2:0]   f3_pmp_word_ok;
    wire         f3_exception_valid;
    wire [4:0]  f3_exception_cause;
    wire [63:0] f3_fault_addr;

    wire        f2_stall_f0;
    wire        f2_stall_f1;

    // Fetch Queue signals
    wire [1:0]  push_ack;
    wire        fq_empty;
    wire        fq_full;
    wire [4:0]  fq_count;
    wire [4:0]  fq_free_count;
    wire [3:0]  fq_head;
    wire [3:0]  fq_tail;

    wire        fq_pop0_valid;
    fetch_queue_entry_t fq_pop0_entry;
    wire        fq_pop1_valid;
    fetch_queue_entry_t fq_pop1_entry;

    assign fetch_queue_count_o = fq_count;
    assign fetch_queue_full_o  = fq_full;
    assign fetch_queue_empty_o = fq_empty;

    // Global redirect notification to kill in-flight waiters and flush stages
    wire any_redirect = trap_valid_i || mem_replay_valid_i || mret_valid_i || recover_valid_i ||
                        fence_i_redirect_valid || early_jal_redirect || f3_phantom_redirect ||
                        flush_valid_i || sfence_vma_valid_i;

    wire backend_flush = trap_valid_i || mem_replay_valid_i || mret_valid_i || recover_valid_i ||
                         fence_i_redirect_valid || fence_i_frontend_purge || flush_valid_i || sfence_vma_valid_i;

    // =========================================================================
    // 1. Stage F0: Next-PC Generation (`GenPC`) — Section 3.1 & 11
    // =========================================================================
    logic [63:0] f0_pc_q;
    logic        f0_valid_q;

    // S3B-M1: Always advance to next 8-byte aligned fetch block (supports PC[2:1] = 0..3)
    wire [63:0] seq_next_pc = {f0_pc_q[63:3] + 61'd1, 3'b000};

    // Exact Priority Hierarchy per Section 11:
    // 1. Reset > 2. Trap > 3. MRET/SRET > 4. Port 0 Mispredict >
    // 5. FENCE.I Redirect > 6. Early JAL > 7. BPU Predict > 8. Sequential Next-PC
    logic [63:0] next_fetch_pc;
    logic        next_fetch_valid;

    always_comb begin
        if (rst_i || !frontend_en_i) begin
            next_fetch_pc    = RESET_PC;
            next_fetch_valid = frontend_en_i;
        end else if (trap_valid_i) begin
            next_fetch_pc    = trap_target_i;
            next_fetch_valid = 1'b1;
        end else if (mem_replay_valid_i) begin
            next_fetch_pc    = mem_replay_pc_i;
            next_fetch_valid = 1'b1;
        end else if (mret_valid_i) begin
            next_fetch_pc    = mret_target_i;
            next_fetch_valid = 1'b1;
        end else if (recover_valid_i) begin
            next_fetch_pc    = recover_target_i;
            next_fetch_valid = 1'b1;
        end else if (fence_i_redirect_valid) begin
            next_fetch_pc    = fence_i_redirect_target;
            next_fetch_valid = 1'b1;
        end else if (early_jal_redirect) begin
            next_fetch_pc    = early_jal_target;
            next_fetch_valid = 1'b1;
        end else if (f3_phantom_redirect) begin
            next_fetch_pc    = f3_phantom_target;
            next_fetch_valid = 1'b1;
        end else if (wfi_sleep_i) begin
            next_fetch_pc    = f0_pc_q;
            next_fetch_valid = 1'b0;
        end else if (bpu_f1_override && (bpu_f1_override_target != 64'd0)) begin
            // Priority 6b: 1-cycle F1 Sync-SRAM BPU override (disagreement with F0 uBTB)
            next_fetch_pc    = bpu_f1_override_target;
            next_fetch_valid = 1'b1;
        end else if (bpu_ubtb_redirect && bpu_lookup_valid && !f2_stall_f0 && (bpu_ubtb_target != 64'd0)) begin
            // Priority 7: 0-cycle F0 Flop uBTB redirect
            next_fetch_pc    = bpu_ubtb_target;
            next_fetch_valid = 1'b1;
        end else if (!f2_stall_f0 && !sfence_active_i && itlb_rsp_valid && l1i_ready && !f3_exception_valid) begin
            next_fetch_pc    = seq_next_pc;
            next_fetch_valid = 1'b1;
        end else begin
            next_fetch_pc    = f0_pc_q;
            next_fetch_valid = f0_valid_q;
        end
    end

    always_ff @(posedge clk_i) begin
        if (!frontend_en_i) begin
            f0_pc_q    <= RESET_PC;
            f0_valid_q <= 1'b0;
        end else if (rst_i) begin
            f0_pc_q    <= RESET_PC;
            f0_valid_q <= 1'b1;
        end else begin
            f0_pc_q    <= next_fetch_pc;
            f0_valid_q <= next_fetch_valid;
        end
    end

    // =========================================================================
    // 2. Stage F1: Memory Request & ITLB Lookup
    // =========================================================================
    wire f1_fire = f0_valid_q && !wfi_sleep_i && !sfence_active_i && !f2_stall_f1 && !itlb_busy && l1i_ready && !f3_exception_valid && !any_redirect && !bpu_f1_override;

    /* verilator lint_off PINCONNECTEMPTY */
    // ITLB & Persistent ITRT
    fursoy_s1_itlb u_itlb (
        .clk_i                    (clk_i),
        .rst_i                    (rst_i || !frontend_en_i),
        .priv_mode_i              (priv_mode_i),
        .satp_i                   (satp_i),
        .menvcfg_pbmte_i          (menvcfg_pbmte_i),
        .pmp_allow_i              (pmp_allow_i),

        .trans_req_valid_i        (f1_fire),
        .trans_req_va_i           (f0_pc_q),
        .trans_rsp_valid_o        (itlb_rsp_valid),
        .trans_rsp_pa_o           (itlb_rsp_pa),
        .trans_rsp_page_fault_o   (itlb_rsp_page_fault),
        .trans_rsp_access_fault_o (itlb_rsp_access_fault),
        .trans_busy_o             (itlb_busy),

        .redirect_flush_i         (any_redirect || fence_i_frontend_purge || bpu_f1_override),

        .sfence_vma_valid_i       (sfence_vma_valid_i),
        .sfence_vma_va_i          (sfence_vma_va_i),
        .sfence_vma_asid_i        (sfence_vma_asid_i),
        .sfence_vma_rs1_zero_i    (sfence_vma_rs1_zero_i),
        .sfence_vma_rs2_zero_i    (sfence_vma_rs2_zero_i),

        .ptw_req_valid_o          (ptw_to_itlb_req_valid),
        .ptw_req_itrt_id_o        (ptw_to_itlb_req_itrt_id),
        .ptw_req_vpn_o            (ptw_to_itlb_req_vpn),
        .ptw_req_ready_i          (ptw_to_itlb_req_ready),

        .ptw_rsp_valid_i          (ptw_to_itlb_rsp_valid),
        .ptw_rsp_itrt_id_i        (ptw_to_itlb_rsp_itrt_id),
        .ptw_rsp_pa_i             (ptw_to_itlb_rsp_pa),
        .ptw_rsp_page_fault_i     (ptw_to_itlb_rsp_page_fault),
        .ptw_rsp_access_fault_i   (ptw_to_itlb_rsp_access_fault),
        .ptw_rsp_level_i          (ptw_to_itlb_rsp_level),
        .ptw_rsp_pte_i            (ptw_to_itlb_rsp_pte),

        .event_itlb_hit_o         (itlb_event_hit),
        .event_itlb_miss_o        (itlb_event_miss)
    );

    // Shared Frontend PMP Check wires between u_ptw and u_l1i
    logic        ptw_pmp_req_valid;
    logic [55:0] ptw_pmp_req_addr;
    logic        ptw_pmp_rsp_valid;
    logic        ptw_pmp_rsp_allow;

    // Shared PTW Instance
    fursoy_s1_ptw #(
        .DRAM_SIZE                (DRAM_SIZE)
    ) u_ptw (
        .clk_i                    (clk_i),
        .rst_i                    (rst_i || !frontend_en_i),
        .priv_mode_i              (priv_mode_i),
        .mstatus_i                (mstatus_i),
        .satp_i                   (satp_i),
        .menvcfg_pbmte_i          (menvcfg_pbmte_i),
        .pmp_req_valid_o          (ptw_pmp_req_valid),
        .pmp_req_addr_o           (ptw_pmp_req_addr),
        .pmp_rsp_valid_i          (ptw_pmp_rsp_valid),
        .pmp_rsp_allow_i          (ptw_pmp_rsp_allow),
        .sfence_vma_valid_i       (sfence_vma_valid_i),
        .sfence_active_i          (sfence_active_i),

        // M3 DTLB Channel
        .dtlb_req_valid_i         (dtlb_req_valid_i),
        .dtlb_req_tr_id_i         (dtlb_req_tr_id_i),
        .dtlb_req_vpn_i           (dtlb_req_vpn_i),
        .dtlb_req_is_store_i      (dtlb_req_is_store_i),
        .dtlb_req_is_amo_i        (dtlb_req_is_amo_i),
        .dtlb_req_ready_o         (dtlb_req_ready_o),

        .dtlb_rsp_valid_o         (dtlb_rsp_valid_o),
        .dtlb_rsp_tr_id_o         (dtlb_rsp_tr_id_o),
        .dtlb_rsp_pa_o            (dtlb_rsp_pa_o),
        .dtlb_rsp_page_fault_o    (dtlb_rsp_page_fault_o),
        .dtlb_rsp_access_fault_o  (dtlb_rsp_access_fault_o),
        .dtlb_rsp_level_o         (dtlb_rsp_level_o),
        .dtlb_rsp_pte_o           (dtlb_rsp_pte_o),

        // M4 ITLB Channel
        .itlb_req_valid_i         (ptw_to_itlb_req_valid),
        .itlb_req_itrt_id_i       (ptw_to_itlb_req_itrt_id),
        .itlb_req_vpn_i           (ptw_to_itlb_req_vpn),
        .itlb_req_ready_o         (ptw_to_itlb_req_ready),

        .itlb_rsp_valid_o         (ptw_to_itlb_rsp_valid),
        .itlb_rsp_itrt_id_o       (ptw_to_itlb_rsp_itrt_id),
        .itlb_rsp_pa_o            (ptw_to_itlb_rsp_pa),
        .itlb_rsp_page_fault_o    (ptw_to_itlb_rsp_page_fault),
        .itlb_rsp_access_fault_o  (ptw_to_itlb_rsp_access_fault),
        .itlb_rsp_level_o         (ptw_to_itlb_rsp_level),
        .itlb_rsp_pte_o           (ptw_to_itlb_rsp_pte),

        // Coherent Memory Read Port (64-bit PTE reads outside L1D)
        .mem_req_valid_o          (ptw_mem_req_valid_o),
        .mem_req_addr_o           (ptw_mem_req_addr_o),
        .mem_req_ready_i          (ptw_mem_req_ready_i),

        .mem_rsp_valid_i          (ptw_mem_rsp_valid_i),
        .mem_rsp_data_i           (ptw_mem_rsp_data_i),
        .mem_rsp_error_i          (ptw_mem_rsp_error_i),

        .diag_grants_since_itlb_o (diag_grants_since_itlb_o),
        .dbg_ptw_state_o          (dbg_ptw_state_o)
    );

    wire f1_to_l1i_valid = f0_valid_q && !wfi_sleep_i && !sfence_active_i && itlb_rsp_valid && !f2_stall_f1 && l1i_ready && !f3_exception_valid && !any_redirect && !bpu_f1_override;
    wire bpu_lookup_valid = f1_to_l1i_valid && !itlb_rsp_page_fault && !itlb_rsp_access_fault;

    // Dynamic Branch Prediction Subsystem (BPU — F0 uBTB + F1 Sync-SRAM BTB/TAGE)
    fursoy_s1_bpu #(
        .INDEXED_RAS_CHKPT        (1'b1)
    ) u_bpu (
        .clk_i                    (clk_i),
        .rst_i                    (rst_i || !frontend_en_i),

        .fetch_pc_i               (f0_pc_q),
        .fetch_lookup_valid_i     (bpu_lookup_valid),
        .bpu_pipe_flush_i         (any_redirect || fence_i_frontend_purge),

        .ubtb_redirect_o          (bpu_ubtb_redirect),
        .ubtb_target_o            (bpu_ubtb_target),
        .ubtb_slot_o              (bpu_ubtb_slot),
        .f1_override_valid_o      (bpu_f1_override),
        .f1_override_target_o     (bpu_f1_override_target),
        .f1_pred_valid_o          (bpu_f1_pred_valid),

        .pred_redirect_o          (bpu_pred_redirect),
        .pred_target_o            (bpu_pred_target),
        .pred_slot_o              (bpu_pred_slot),

        .slot0_btb_hit_o          (slot0_btb_hit),
        .slot0_pred_taken_o       (slot0_pred_taken),
        .slot0_pred_target_o      (slot0_pred_target),
        .slot0_br_type_o          (slot0_br_type),
        .slot0_slot_hw_o          (slot0_slot_hw),
        .slot0_pre_ghr_o          (slot0_pre_ghr),
        .slot0_ras_chkpt_o        (),
        .slot0_ras_id_o           (slot0_ras_chkpt),
        .slot0_csr_chkpt_o        (slot0_csr_chkpt),

        .slot1_btb_hit_o          (slot1_btb_hit),
        .slot1_pred_taken_o       (slot1_pred_taken),
        .slot1_pred_target_o      (slot1_pred_target),
        .slot1_br_type_o          (slot1_br_type),
        .slot1_slot_hw_o          (slot1_slot_hw),
        .slot1_pre_ghr_o          (slot1_pre_ghr),
        .slot1_ras_chkpt_o        (),
        .slot1_ras_id_o           (slot1_ras_chkpt),
        .slot1_csr_chkpt_o        (slot1_csr_chkpt),

        .early_jal_valid_i        (early_jal_redirect || f3_phantom_redirect),
        .early_jal_restore_ghr_i  (early_jal_redirect ? early_jal_restore_ghr : f3_phantom_restore_ghr),
        .early_jal_restore_ras_i    ('0),
        .early_jal_restore_ras_id_i (early_jal_redirect ? early_jal_restore_ras : f3_phantom_restore_ras),
        .early_jal_restore_csr_i  (early_jal_redirect ? early_jal_restore_csr : f3_phantom_restore_csr),

        // Branch Checkpoint Allocation at Rename (from M1 Substrate)
        .chkpt_alloc_valid0_i     (chkpt_alloc_valid0_i),
        .chkpt_alloc_id0_i        (chkpt_alloc_id0_i),
        .chkpt_alloc_ghr0_i       (chkpt_alloc_ghr0_i),
        .chkpt_alloc_ras0_i       ('0),
        .chkpt_alloc_ras_id0_i    (chkpt_alloc_ras0_i),
        .chkpt_alloc_csr0_i       (chkpt_alloc_csr0_i),

        .chkpt_alloc_valid1_i     (chkpt_alloc_valid1_i),
        .chkpt_alloc_id1_i        (chkpt_alloc_id1_i),
        .chkpt_alloc_ghr1_i       (chkpt_alloc_ghr1_i),
        .chkpt_alloc_ras1_i       ('0),
        .chkpt_alloc_ras_id1_i    (chkpt_alloc_ras1_i),
        .chkpt_alloc_csr1_i       (chkpt_alloc_csr1_i),

        .slot0_tage_pred_o        (),
        .slot1_tage_pred_o        (),
        .slot0_tage_prov_o        (),
        .slot0_tage_alt_o         (),
        .slot0_tage_alt_used_o    (),
        .slot1_tage_prov_o        (),
        .slot1_tage_alt_o         (),
        .slot1_tage_alt_used_o    (),

        .recover_valid_i          (recover_valid_i),
        .recover_chkpt_id_i       (recover_chkpt_id_i),
        .recover_actual_taken_i   (recover_actual_taken_i),
        .recover_actual_target_i  (recover_target_i),

        .flush_valid_i            (flush_valid_i || fence_i_frontend_purge),

        .train_valid_i            (train_valid_i),
        .train_pc_i               (train_pc_i),
        .train_actual_taken_i     (train_actual_taken_i),
        .train_actual_target_i    (train_actual_target_i),
        .train_br_type_i          (train_br_type_i),
        .train_ghr_i              (train_ghr_i),
        .train_is_rvc_i           (train_is_rvc_i),

        .commit_valid0_i          (commit_valid0_i),
        .commit_pc0_i             (commit_pc0_i),
        .commit_br_type0_i        (commit_br_type0_i),
        .commit_taken0_i          (commit_taken0_i),
        .commit_is_rvc0_i         (commit_is_rvc0_i),
        .commit_valid1_i          (commit_valid1_i),
        .commit_pc1_i             (commit_pc1_i),
        .commit_br_type1_i        (commit_br_type1_i),
        .commit_taken1_i          (commit_taken1_i),
        .commit_is_rvc1_i         (commit_is_rvc1_i),

        .event_btb_hit_o          (btb_event_hit),
        .event_btb_miss_o         (btb_event_miss),
        .event_cond_pred_o        (bpu_event_cond_pred),
        .event_ras_call_o         (bpu_event_ras_call),
        .event_ras_ret_o          (bpu_event_ras_ret)
    );

    // =========================================================================
    // 2.1 BPU Prediction Metadata FIFO (F0 -> F3 Pipeline Synchronization)
    // =========================================================================
    typedef struct packed {
        logic [63:0]       pc;
        logic              pred_redirect;
        logic [1:0]        pred_slot_hw;
        logic [63:0]       pred_target;
        logic              slot0_btb_hit;
        logic              slot0_pred_taken;
        branch_type_t      slot0_br_type;
        logic [1:0]        slot0_slot_hw;
        ghr_t              slot0_pre_ghr;
        ras_chkpt_id_t     slot0_ras_chkpt;
        tage_csr_bundle_t  slot0_csr_chkpt;
        logic              slot1_btb_hit;
        logic              slot1_pred_taken;
        branch_type_t      slot1_br_type;
        logic [1:0]        slot1_slot_hw;
        ghr_t              slot1_pre_ghr;
        ras_chkpt_id_t     slot1_ras_chkpt;
        tage_csr_bundle_t  slot1_csr_chkpt;
    } bpu_meta_entry_t;

    localparam int BPU_FIFO_DEPTH = 4;
    bpu_meta_entry_t bpu_fifo_q [BPU_FIFO_DEPTH];
    logic [1:0]      bpu_fifo_head_q;
    logic [1:0]      bpu_fifo_tail_q;
    logic [2:0]      bpu_fifo_count_q;

    // 1-cycle alignment pipeline matching sync-SRAM BPU F1 output to L1I F2 stage
    logic        bpu_pipe_valid_q;
    logic        bpu_pipe_en_q;
    logic [63:0] bpu_pipe_pc_q;

    always_ff @(posedge clk_i) begin
        if (rst_i || !frontend_en_i || any_redirect || fence_i_frontend_purge) begin
            bpu_pipe_valid_q <= 1'b0;
            bpu_pipe_en_q    <= 1'b0;
            bpu_pipe_pc_q    <= 64'd0;
        end else begin
            bpu_pipe_valid_q <= f1_to_l1i_valid;
            bpu_pipe_en_q    <= bpu_lookup_valid;
            bpu_pipe_pc_q    <= f0_pc_q;
        end
    end

    // Forward declaration of registered 1-cycle F3 redirect stage (breaks F3 -> F0 critical loop!)
    typedef struct packed {
        logic             valid;
        logic             is_ej;
        logic             ph_plus10;
        logic             keep_buf;
        logic [63:0]      base_pc;
        logic [20:1]      imm20;
        ghr_t             ghr;
        ras_chkpt_id_t    ras;
        tage_csr_bundle_t csr;
    } f3_redir_t;
    f3_redir_t f3_redir_q;

    logic f3_consume_blk1;
    logic f3_buf_valid_q;
    logic f3_straddle_wait;

    wire f3_buf_active = f3_buf_valid_q && !f3_redir_q.valid;
    wire f3_valid_eff  = f3_valid && !f3_redir_q.valid;
    // S4-M2 Streaming RVC Aligner:
    // - When f3_buf_q is empty: accept live L1I whenever !stall_downstream (buffer leftovers in f3_buf_q).
    // - When f3_buf_q is valid: stall live L1I only if L1I has a valid block and we don't consume blk1 this cycle.
    assign f3_hold_block = f3_buf_active && f3_valid_eff && !f3_consume_blk1;
    wire f3_stall        = !f3_redir_q.valid && (stall_downstream || f3_hold_block);
    wire bpu_fifo_push   = bpu_pipe_valid_q && (bpu_fifo_count_q < 3'd4);
    wire bpu_fifo_pop    = f3_valid_eff && !f3_stall && ((bpu_fifo_count_q != 3'd0) || bpu_fifo_push);
    wire bpu_cutthrough  = (bpu_fifo_count_q == 3'd0) && bpu_fifo_push && bpu_fifo_pop;

    bpu_meta_entry_t bpu_push_entry;
    always_comb begin
        bpu_push_entry    = '0;
        bpu_push_entry.pc = bpu_pipe_pc_q;
        if (bpu_pipe_en_q) begin
            bpu_push_entry.pred_redirect     = bpu_pred_redirect;
            bpu_push_entry.pred_slot_hw      = slot0_pred_taken ? slot0_slot_hw : slot1_slot_hw;
            bpu_push_entry.pred_target       = bpu_pred_target;
            bpu_push_entry.slot0_btb_hit     = slot0_btb_hit;
            bpu_push_entry.slot0_pred_taken  = slot0_pred_taken;
            bpu_push_entry.slot0_br_type     = slot0_br_type;
            bpu_push_entry.slot0_slot_hw     = slot0_slot_hw;
            bpu_push_entry.slot0_pre_ghr     = slot0_pre_ghr;
            bpu_push_entry.slot0_ras_chkpt   = slot0_ras_chkpt;
            bpu_push_entry.slot0_csr_chkpt   = slot0_csr_chkpt;
            bpu_push_entry.slot1_btb_hit     = slot1_btb_hit;
            bpu_push_entry.slot1_pred_taken  = slot1_pred_taken;
            bpu_push_entry.slot1_br_type     = slot1_br_type;
            bpu_push_entry.slot1_slot_hw     = slot1_slot_hw;
            bpu_push_entry.slot1_pre_ghr     = slot1_pre_ghr;
            bpu_push_entry.slot1_ras_chkpt   = slot1_ras_chkpt;
            bpu_push_entry.slot1_csr_chkpt   = slot1_csr_chkpt;
        end
    end

    always_ff @(posedge clk_i) begin
        if (rst_i || !frontend_en_i || any_redirect || fence_i_frontend_purge) begin
            bpu_fifo_head_q  <= 2'd0;
            bpu_fifo_tail_q  <= 2'd0;
            bpu_fifo_count_q <= 3'd0;
        end else if (!bpu_cutthrough) begin
            case ({bpu_fifo_push, bpu_fifo_pop})
                2'b10: begin
                    bpu_fifo_q[bpu_fifo_tail_q] <= bpu_push_entry;
                    bpu_fifo_tail_q             <= bpu_fifo_tail_q + 2'd1;
                    bpu_fifo_count_q            <= bpu_fifo_count_q + 3'd1;
                end
                2'b01: begin
                    bpu_fifo_head_q  <= bpu_fifo_head_q + 2'd1;
                    bpu_fifo_count_q <= bpu_fifo_count_q - 3'd1;
                end
                2'b11: begin
                    bpu_fifo_q[bpu_fifo_tail_q] <= bpu_push_entry;
                    bpu_fifo_tail_q             <= bpu_fifo_tail_q + 2'd1;
                    bpu_fifo_head_q             <= bpu_fifo_head_q + 2'd1;
                end
                default: ;
            endcase
        end
    end

    bpu_meta_entry_t f3_bpu_meta;
    assign f3_bpu_meta = (bpu_fifo_count_q != 3'd0) ? bpu_fifo_q[bpu_fifo_head_q] :
                         (bpu_fifo_push ? bpu_push_entry : '0);

`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
        if (!rst_i && frontend_en_i && !any_redirect && !fence_i_frontend_purge) begin
            if (bpu_pipe_valid_q && (bpu_fifo_count_q == 3'd4) && !bpu_fifo_pop) begin
                $fatal(1, "[FRONTEND ASSERTION FAILED] BPU FIFO overflow (depth=4)");
            end
        end
        if (!rst_i && frontend_en_i && f3_valid_eff && !f3_stall && !backend_flush) begin
            if (((bpu_fifo_count_q == 3'd0) && !bpu_fifo_push) || (f3_bpu_meta.pc != f3_pc)) begin
                $fatal(1, "[FRONTEND ASSERTION FAILED] BPU FIFO PC mismatch: count=%0d push=%0d meta_pc=0x%h f3_pc=0x%h",
                       bpu_fifo_count_q, bpu_fifo_push, f3_bpu_meta.pc, f3_pc);
            end
        end
    end
`endif

    // =========================================================================
    // 3. Stage F2: Level-1 Instruction Cache (L1I) & Response Skid Buffer
    // =========================================================================
    wire pop0_req = rename_ack_i[0] && fq_pop0_valid;
    wire pop1_req = rename_ack_i[1] && fq_pop1_valid;
    // S4-M1a clk_cpu Path #2 cut: registered-only free_count (no combinational + fq_actual_pops bypass!)
    wire [4:0] fq_avail_slots = fq_free_count;

    wire [1:0] num_pushes = {1'b0, fq_entry0.valid} + {1'b0, fq_entry1.valid};
    wire stall_downstream = (num_pushes == 2'd2) ? (fq_avail_slots < 5'd2) :
                            (num_pushes == 2'd1) ? (fq_avail_slots < 5'd1) : 1'b0;

    // L1I translation response valid


    fursoy_s1_l1i #(
        .SMP_COHERENCE_EN         (SMP_COHERENCE_EN)
    ) u_l1i (
        .clk_i                    (clk_i),
        .rst_i                    (rst_i || !frontend_en_i),

        .f1_req_valid_i           (f1_to_l1i_valid),
        .f1_req_pc_i              (f0_pc_q),
        .f1_req_pa_i              (itlb_rsp_pa),
        .f1_req_page_fault_i      (itlb_rsp_page_fault),
        .f1_req_access_fault_i    (itlb_rsp_access_fault),
        .pmp_check_en_i           (1'b1),
        .priv_mode_i              (priv_mode_i),
        .pmp_bus_i                (pmp_bus_i),
        .ptw_pmp_req_valid_i      (ptw_pmp_req_valid),
        .ptw_pmp_req_addr_i       (ptw_pmp_req_addr),
        .ptw_pmp_rsp_valid_o      (ptw_pmp_rsp_valid),
        .ptw_pmp_rsp_allow_o      (ptw_pmp_rsp_allow),
        .l1i_ready_o              (l1i_ready),

        .stall_f3_i               (f3_stall),
        .redirect_flush_i         (any_redirect || fence_i_frontend_purge),
        .l1i_inval_all_i          (fence_i_l1i_inval),
        .l1i_inval_line_valid_i   (l1i_inval_line_valid_i),
        .l1i_inval_line_addr_i    (l1i_inval_line_addr_i),
        .sfence_vma_i             (sfence_vma_valid_i),
        .fq_free_count_i          (fq_free_count),
        .ptw_req_active_i         (ptw_mem_req_valid_o),

        .f3_valid_o               (f3_valid),
        .f3_pc_o                  (f3_pc),
        .f3_data_o                (f3_data),
        .f3_data_128_o            (f3_data_128),
        .f3_pmp_word_ok_o         (f3_pmp_word_ok),
        .f3_exception_valid_o     (f3_exception_valid),
        .f3_exception_cause_o     (f3_exception_cause),
        .f3_fault_addr_o          (f3_fault_addr),

        .f2_stall_f0_o            (f2_stall_f0),
        .f2_stall_f1_o            (f2_stall_f1),

        .bus_rd_req_valid_o       (l1i_bus_rd_req_valid_o),
        .bus_rd_req_addr_o        (l1i_bus_rd_req_addr_o),
        .bus_rd_req_tag_o         (l1i_bus_rd_req_tag_o),
        .bus_rd_req_ready_i       (l1i_bus_rd_req_ready_i),

        .bus_rd_rsp_valid_i       (l1i_bus_rd_rsp_valid_i),
        .bus_rd_rsp_tag_i         (l1i_bus_rd_rsp_tag_i),
        .bus_rd_rsp_data_i        (l1i_bus_rd_rsp_data_i),
        .bus_rd_rsp_error_i       (l1i_bus_rd_rsp_error_i),

        .event_l1i_hit_o          (l1i_event_hit),
        .event_l1i_miss_o         (l1i_event_miss),
        .imshr_occ_o              (l1i_imshr_occ),
        .diag_f2_skid_valid_o     (),
        .diag_nlp_alloc_o         (),
        .diag_nlp_hit_o           (),
        .diag_nlp_promote_o       (),
        .diag_nlp_abort_page_o    (),
        .diag_nlp_drop_resident_o ()
    );

    // =========================================================================
    // 4. Stage F3: S4-M2 Streaming 8-Halfword RV64C Parcel Aligner & Early JAL
    //    - 1-block holding buffer (f3_buf_q) paired with live L1I f3 (blk1)
    //      forms a continuous 8-halfword streaming window across 8B, 64B,
    //      and 4 KiB boundaries with 0-cycle cut-through when f3_buf_q is empty.
    //    - Eliminates stalling f3_hold_block 3-inst solo-issue & split_hold_q.
    //    - Strictly guards cross-block streaming with blk1_is_seq = !bpu0.pred_redirect.
    // =========================================================================
    typedef struct packed {
        logic [1:0]  cur_hw;      // Always in {1, 2, 3}
        logic [63:0] pc;
        logic [15:0] hw1;
        logic [15:0] hw2;
        logic [15:0] hw3;
        logic [15:0] hw4;
        logic [2:0]  pmp_word_ok;
    } f3_buf_payload_t;

    f3_buf_payload_t f3_buf_q;
    bpu_meta_entry_t f3_buf_bpu_q;
    logic            f3_skip_hw0_q;
`ifndef SYNTHESIS
    logic [60:0]     f3_skip_expected_blk_q;
`endif

    // 5 halfwords of live L1I 8B block + next 16b parcel within same 64B line
    wire [15:0] f3_hw [5];
    assign f3_hw[0] = f3_data_128[15:0];
    assign f3_hw[1] = f3_data_128[31:16];
    assign f3_hw[2] = f3_data_128[47:32];
    assign f3_hw[3] = f3_data_128[63:48];
    assign f3_hw[4] = f3_data_128[79:64];

    // Active blk0 (f3_buf_q if valid, else live L1I f3) and blk1 (live L1I f3 if f3_buf_q valid)
    wire             blk0_valid       = f3_buf_active || f3_valid_eff;
    wire             blk0_exc_valid   = !f3_buf_active && f3_exception_valid;
    wire [63:0]      blk0_pc          = f3_buf_active ? f3_buf_q.pc          : f3_pc;
    wire             f3_use_skip_hw0  = !f3_buf_active && f3_skip_hw0_q;
    wire [1:0]       blk0_cur_hw      = f3_buf_active   ? f3_buf_q.cur_hw :
                                        f3_use_skip_hw0 ? 2'd1            : f3_pc[2:1];
    wire [2:0]       blk0_pmp_ok      = f3_buf_active ? f3_buf_q.pmp_word_ok : f3_pmp_word_ok;
    wire             blk0_at_line_end = (blk0_pc[5:3] == 3'd7);
    bpu_meta_entry_t blk0_bpu;
    assign blk0_bpu                   = f3_buf_active ? f3_buf_bpu_q         : f3_bpu_meta;

    wire [15:0] blk0_hw [5];
    assign blk0_hw[0] = f3_hw[0]; // Only read when !f3_buf_active (f3_buf_q.cur_hw >= 1)
    assign blk0_hw[1] = f3_buf_active ? f3_buf_q.hw1 : f3_hw[1];
    assign blk0_hw[2] = f3_buf_active ? f3_buf_q.hw2 : f3_hw[2];
    assign blk0_hw[3] = f3_buf_active ? f3_buf_q.hw3 : f3_hw[3];
    assign blk0_hw[4] = f3_buf_active ? f3_buf_q.hw4 : f3_hw[4];

    // blk1 is guaranteed sequential (blk0 + 8) iff f3_buf_q is active, L1I is valid, and blk0 had no BPU redirect
    wire blk1_valid   = f3_buf_active && f3_valid_eff;
    wire blk1_is_seq  = blk1_valid && !blk0_bpu.pred_redirect;
    wire blk1_can_dec = blk1_is_seq && !f3_exception_valid;
    wire blk1_seq_exc = blk1_is_seq &&  f3_exception_valid;

    function automatic logic rvc_is_branch(input logic [15:0] i16);
        return (i16[1:0] == 2'b01) && (i16[15:14] == 2'b11); // C.BEQZ, C.BNEZ
    endfunction

    function automatic logic rvc_is_jal(input logic [15:0] i16);
        return (i16[1:0] == 2'b01) && (i16[15:13] == 3'b101); // C.J (RV64 has no C.JAL)
    endfunction

    function automatic logic rvc_is_jalr(input logic [15:0] i16);
        return (i16[1:0] == 2'b10) && (i16[15:13] == 3'b100) &&
               (i16[6:2] == 5'd0) && (i16[11:7] != 5'd0); // C.JR, C.JALR
    endfunction

    function automatic logic [20:1] calc_jal_imm20(input logic [31:0] inst, input logic is_rvc);
        if (is_rvc) begin
            return {{9{inst[12]}}, inst[12], inst[8], inst[10:9], inst[6], inst[7],
                    inst[2], inst[11], inst[5:3]};
        end else begin
            return {inst[31], inst[19:12], inst[20], inst[30:21]};
        end
    endfunction

    // Carry-free exact 64-bit (a + b == s) check: zero ripple carry chain!
    function automatic logic sum_equals_64(
        input logic [63:0] a,
        input logic [63:0] b,
        input logic [63:0] s
    );
        logic [63:0] d;
        logic [63:0] cout;
        d    = a ^ b ^ s;
        cout = {(a[62:0] & b[62:0]) | ((a[62:0] | b[62:0]) & ~s[62:0]), 1'b0};
        return ((d ^ cout) == 64'd0);
    endfunction

    function automatic branch_type_t classify_br(
        input logic [31:0] inst,
        input logic        is_rvc,
        input logic        is_branch,
        input logic        is_jal,
        input logic        is_jalr
    );
        if (!is_rvc) begin
            return classify_branch(inst, is_branch, is_jal, is_jalr);
        end else if (is_jal) begin
            return BR_TYPE_JAL; // C.J has rd=x0
        end else if (is_jalr) begin
            if (inst[12] == 1'b0) begin
                // C.JR: rd=x0, rs1=inst[11:7]
                return ((inst[11:7] == 5'd1) || (inst[11:7] == 5'd5)) ? BR_TYPE_RET : BR_TYPE_IND;
            end else begin
                // C.JALR: rd=x1, rs1=inst[11:7]
                return (inst[11:7] == 5'd5) ? BR_TYPE_CORO : BR_TYPE_CALL;
            end
        end else begin
            return BR_TYPE_COND;
        end
    endfunction

    // Parallel pre-decode for blk0 hw[0..3] AND blk1 hw[0..1] (6 halfwords total, 100% parallel!)
    logic         b0_is_32       [4];
    logic [31:0]  b0_inst        [4];
    logic         b0_is_br       [4];
    logic         b0_is_jal      [4];
    logic         b0_is_jalr     [4];
    logic         b0_is_ctrl     [4];
    logic [20:1]  b0_jal_imm20   [4];
    logic         b0_bpu_hit     [4];
    logic         b0_pred_taken  [4];
    logic [63:0]  b0_pred_target [4];
    branch_type_t b0_br_type     [4];
    logic         b0_jal_redir   [4];
    logic         b0_taken_xfer  [4];

    logic         b1_is_32       [2];
    logic [31:0]  b1_inst        [2];
    logic         b1_is_br       [2];
    logic         b1_is_jal      [2];
    logic         b1_is_jalr     [2];
    logic         b1_is_ctrl     [2];
    logic [20:1]  b1_jal_imm20   [2];
    logic         b1_bpu_hit     [2];
    logic         b1_pred_taken  [2];
    logic [63:0]  b1_pred_target [2];
    branch_type_t b1_br_type     [2];
    logic         b1_jal_redir   [2];
    logic         b1_taken_xfer  [2];

    always_comb begin : blk_f3_hw_predec
        for (int h = 0; h < 4; h++) begin
            logic        m_s0, m_s1, is_pred_slot, p_taken, j_ok;
            logic [15:0] hi16;
            logic [63:0] p_tgt, h_pc, h_imm64;
            hi16            = (h == 3) ? (blk1_can_dec ? f3_hw[0] : blk0_hw[4]) : blk0_hw[h+1];
            b0_is_32[h]     = (blk0_hw[h][1:0] == 2'b11);
            b0_inst[h]      = b0_is_32[h] ? {hi16, blk0_hw[h]} : {16'd0, blk0_hw[h]};
            b0_is_br[h]     = b0_is_32[h] ? (b0_inst[h][6:0] == 7'b1100011) : rvc_is_branch(blk0_hw[h]);
            b0_is_jal[h]    = b0_is_32[h] ? (b0_inst[h][6:0] == 7'b1101111) : rvc_is_jal(blk0_hw[h]);
            b0_is_jalr[h]   = b0_is_32[h] ? (b0_inst[h][6:0] == 7'b1100111) : rvc_is_jalr(blk0_hw[h]);
            b0_is_ctrl[h]   = b0_is_br[h] || b0_is_jal[h] || b0_is_jalr[h];
            b0_jal_imm20[h] = calc_jal_imm20(b0_inst[h], !b0_is_32[h]);

            m_s0 = (h < 2)  && blk0_bpu.slot0_btb_hit && (blk0_bpu.slot0_slot_hw == 2'(h));
            m_s1 = (h >= 2) && blk0_bpu.slot1_btb_hit && (blk0_bpu.slot1_slot_hw == 2'(h));
            b0_bpu_hit[h] = m_s0 || m_s1;

            is_pred_slot = blk0_bpu.pred_redirect && (blk0_bpu.pred_slot_hw == 2'(h));
            p_taken      = b0_is_ctrl[h] && is_pred_slot &&
                           (m_s0 ? blk0_bpu.slot0_pred_taken :
                            m_s1 ? blk0_bpu.slot1_pred_taken : 1'b0);
            p_tgt        = p_taken ? blk0_bpu.pred_target : 64'd0;
            h_pc    = {blk0_pc[63:3], 2'(h), 1'b0};
            h_imm64 = {{43{b0_jal_imm20[h][20]}}, b0_jal_imm20[h], 1'b0};
            j_ok    = b0_bpu_hit[h] && p_taken && sum_equals_64(h_pc, h_imm64, p_tgt);

            b0_pred_taken[h]  = b0_is_jal[h] ? j_ok : p_taken;
            b0_pred_target[h] = b0_pred_taken[h] ? p_tgt : 64'd0;
            b0_br_type[h]     = b0_bpu_hit[h]
                              ? (m_s0 ? blk0_bpu.slot0_br_type : blk0_bpu.slot1_br_type)
                              : classify_br(b0_inst[h], !b0_is_32[h], b0_is_br[h], b0_is_jal[h], b0_is_jalr[h]);

            b0_jal_redir[h]  = b0_is_jal[h] && !j_ok;
            b0_taken_xfer[h] = (b0_is_br[h] && p_taken) || b0_is_jal[h] || b0_is_jalr[h];
        end

        for (int h = 0; h < 2; h++) begin
            logic        m_s0, is_pred_slot, p_taken, j_ok;
            logic [63:0] p_tgt, h_pc, h_imm64;
            b1_is_32[h]     = (f3_hw[h][1:0] == 2'b11);
            b1_inst[h]      = b1_is_32[h] ? {f3_hw[h+1], f3_hw[h]} : {16'd0, f3_hw[h]};
            b1_is_br[h]     = b1_is_32[h] ? (b1_inst[h][6:0] == 7'b1100011) : rvc_is_branch(f3_hw[h]);
            b1_is_jal[h]    = b1_is_32[h] ? (b1_inst[h][6:0] == 7'b1101111) : rvc_is_jal(f3_hw[h]);
            b1_is_jalr[h]   = b1_is_32[h] ? (b1_inst[h][6:0] == 7'b1100111) : rvc_is_jalr(f3_hw[h]);
            b1_is_ctrl[h]   = b1_is_br[h] || b1_is_jal[h] || b1_is_jalr[h];
            b1_jal_imm20[h] = calc_jal_imm20(b1_inst[h], !b1_is_32[h]);

            m_s0            = f3_bpu_meta.slot0_btb_hit && (f3_bpu_meta.slot0_slot_hw == 2'(h));
            b1_bpu_hit[h]   = m_s0;
            is_pred_slot    = f3_bpu_meta.pred_redirect && (f3_bpu_meta.pred_slot_hw == 2'(h));
            p_taken         = b1_is_ctrl[h] && is_pred_slot && m_s0 && f3_bpu_meta.slot0_pred_taken;
            p_tgt           = p_taken ? f3_bpu_meta.pred_target : 64'd0;

            h_pc    = {f3_pc[63:3], 2'(h), 1'b0};
            h_imm64 = {{43{b1_jal_imm20[h][20]}}, b1_jal_imm20[h], 1'b0};
            j_ok    = m_s0 && p_taken && sum_equals_64(h_pc, h_imm64, p_tgt);

            b1_pred_taken[h]  = b1_is_jal[h] ? j_ok : p_taken;
            b1_pred_target[h] = b1_pred_taken[h] ? p_tgt : 64'd0;
            b1_br_type[h]     = m_s0 ? f3_bpu_meta.slot0_br_type
                                     : classify_br(b1_inst[h], !b1_is_32[h], b1_is_br[h], b1_is_jal[h], b1_is_jalr[h]);

            b1_jal_redir[h]  = b1_is_jal[h] && !j_ok;
            b1_taken_xfer[h] = (b1_is_br[h] && p_taken) || b1_is_jal[h] || b1_is_jalr[h];
        end
    end

    // Extracted instruction 0 & 1 combinational results
    fetch_queue_entry_t fq_entry0;
    fetch_queue_entry_t fq_entry1;
    // S4-M1a: 214b {pre_branch_ghr, csr_chkpt} stored in 2-bank distributed-RAM side-table
    // indexed by fq_entry*.bpu_chkpt_id[3:0] (1-to-1 with FQ circular slot).
    typedef struct packed {
        ghr_t             pre_ghr;
        tage_csr_bundle_t csr_chkpt;
    } fq_hist_entry_t;
    fq_hist_entry_t fq_push0_hist;
    fq_hist_entry_t fq_push1_hist;
    wire [3:0] fq_tail_p1 = fq_tail + 4'd1;
    wire [3:0] fq_head_p1 = fq_head + 4'd1;

    // Next-state commands for f3_buf_q & intra-line hw0 skip
    logic        f3_next_buf_valid;
    logic        f3_next_buf_from_blk1; // 1 = latch live L1I f3 (blk1); 0 = keep/latch blk0
    logic [1:0]  f3_next_buf_cur_hw;
    logic        f3_next_buf_clr_redir; // Clear pred_redirect on cross-line phantom redirect
    logic        f3_set_skip_hw0;

    // When f3_buf_q is empty (branch/return target) and !blk0_at_line_end, f3_data_128[79:64]
    // already holds blk0+8's hw0 -> emit intra-64B-line straddle immediately without 1-cycle wait!
    wire b0_can_use_hw4 = !blk0_at_line_end && (blk0_bpu.pred_redirect || !f3_buf_active);

    // Pre-register redirect candidates (latched into 1-cycle f3_redir_q at posedge!)
    logic             f3_ej_cand_valid;
    logic [63:0]      f3_ej_cand_base_pc;
    logic [20:1]      f3_ej_cand_imm20;
    ghr_t             f3_ej_cand_ghr;
    ras_chkpt_id_t    f3_ej_cand_ras;
    tage_csr_bundle_t f3_ej_cand_csr;
    logic             f3_ph_cand_valid;
    logic             f3_ph_cand_plus10;
    logic             f3_ph_cand_keep_buf;

    always_comb begin : blk_f3_align
        logic        i0_valid, i1_valid;
        logic [63:0] i0_pc, i1_pc;
        logic [31:0] i0_inst, i1_inst;
        logic        i0_is_rvc, i1_is_rvc;
        logic [1:0]  i0_hw, i1_hw;
        logic        i0_is_br, i0_is_jal, i0_is_jalr;
        logic        i1_is_br, i1_is_jal, i1_is_jalr;
        logic        i0_pred_taken, i1_pred_taken;
        logic [63:0] i0_pred_target, i1_pred_target;
        branch_type_t i0_br_type, i1_br_type;
        ghr_t             i0_pre_ghr, i1_pre_ghr;
        ras_chkpt_id_t    i0_ras_chkpt, i1_ras_chkpt;
        tage_csr_bundle_t i0_csr_chkpt, i1_csr_chkpt;
        logic [20:1] i0_jal_imm20, i1_jal_imm20;
        logic        i0_jal_redir, i1_jal_redir;
        logic        i0_taken_xfer, i1_taken_xfer;
        logic        p0_is_32, p1_is_32;
        logic        p0_straddle, p1_straddle;
        logic [2:0]  hw_after_0, hw_after_1;
        logic [1:0]  hw1;
        logic [4:0]  b0_hw_pmp_ok;
        logic        i0_pmp_fault, i1_pmp_fault;
        logic [63:0] i0_fault_addr, i1_fault_addr;
        logic [63:0] blk0_pc_next8_same_line;
        logic        blk0_consumed_hw4;
        logic        blk0_continues;
        logic        b1_idx;

        fq_entry0             = '0;
        fq_entry1             = '0;
        fq_push0_hist         = '0;
        fq_push1_hist         = '0;
        f3_consume_blk1       = 1'b0;
        f3_next_buf_valid     = 1'b0;
        f3_next_buf_from_blk1 = 1'b0;
        f3_next_buf_cur_hw    = 2'd1;
        f3_next_buf_clr_redir = 1'b0;
        f3_set_skip_hw0       = 1'b0;
        f3_straddle_wait      = 1'b0;

        f3_ej_cand_valid      = 1'b0;
        f3_ej_cand_base_pc    = 64'd0;
        f3_ej_cand_imm20      = 20'd0;
        f3_ej_cand_ghr        = blk0_bpu.slot0_pre_ghr;
        f3_ej_cand_ras        = blk0_bpu.slot0_ras_chkpt;
        f3_ej_cand_csr        = blk0_bpu.slot0_csr_chkpt;
        f3_ph_cand_valid      = 1'b0;
        f3_ph_cand_plus10     = 1'b0;
        f3_ph_cand_keep_buf   = 1'b0;

        i0_valid      = 1'b0; i1_valid      = 1'b0;
        i0_pc         = 64'd0; i1_pc        = 64'd0;
        i0_inst       = 32'd0; i1_inst      = 32'd0;
        i0_is_rvc     = 1'b0; i1_is_rvc     = 1'b0;
        i0_hw         = 2'd0; i1_hw         = 2'd0;
        i0_is_br = 1'b0; i0_is_jal = 1'b0; i0_is_jalr = 1'b0;
        i1_is_br = 1'b0; i1_is_jal = 1'b0; i1_is_jalr = 1'b0;
        i0_pred_taken = 1'b0; i1_pred_taken = 1'b0;
        i0_pred_target = 64'd0; i1_pred_target = 64'd0;
        i0_br_type = BR_TYPE_COND; i1_br_type = BR_TYPE_COND;
        i0_pre_ghr = blk0_bpu.slot0_pre_ghr; i1_pre_ghr = blk0_bpu.slot1_pre_ghr;
        i0_ras_chkpt = blk0_bpu.slot0_ras_chkpt; i1_ras_chkpt = blk0_bpu.slot1_ras_chkpt;
        i0_csr_chkpt = blk0_bpu.slot0_csr_chkpt; i1_csr_chkpt = blk0_bpu.slot1_csr_chkpt;
        i0_jal_imm20 = 20'd0; i1_jal_imm20 = 20'd0;
        i0_jal_redir = 1'b0; i1_jal_redir = 1'b0;
        i0_taken_xfer = 1'b0; i1_taken_xfer = 1'b0;
        p0_is_32 = 1'b0; p1_is_32 = 1'b0;
        p0_straddle = 1'b0; p1_straddle = 1'b0;
        hw_after_0 = 3'd0; hw_after_1 = 3'd0; hw1 = 2'd0;

        b0_hw_pmp_ok            = {blk0_pmp_ok[2], blk0_pmp_ok[1], blk0_pmp_ok[1], blk0_pmp_ok[0], blk0_pmp_ok[0]};
        i0_pmp_fault            = 1'b0; i1_pmp_fault  = 1'b0;
        i0_fault_addr           = 64'd0; i1_fault_addr = 64'd0;
        blk0_pc_next8_same_line = {blk0_pc[63:6], blk0_pc[5:3] + 3'd1, 3'b000};
        blk0_consumed_hw4       = 1'b0;
        blk0_continues          = 1'b0;
        b1_idx                  = 1'b0;

        if (blk0_valid) begin
            if (blk0_exc_valid) begin
                // Case 1: Live L1I fetch exception (f3_buf_q empty)
                fq_entry0.valid                = 1'b1;
                fq_entry0.pc                   = f3_pc;
                fq_entry0.inst                 = 32'd0;
                fq_entry0.is_rvc               = 1'b0;
                fq_entry0.exception_valid      = 1'b1;
                fq_entry0.exception_cause      = f3_exception_cause;
                fq_entry0.target_or_fault_addr = f3_fault_addr;
                fq_entry0.bpu_chkpt_id         = {1'b0, fq_tail};
            end else begin
                // Case 2: Streaming 2-wide extraction across blk0 (hw[0..3]) and sequential blk1 (hw[0..1])
                i0_hw       = blk0_cur_hw;
                i0_pc       = {blk0_pc[63:3], i0_hw, 1'b0};
                p0_is_32    = b0_is_32[i0_hw];
                p0_straddle = p0_is_32 && (i0_hw == 2'd3);

                // Check lower-halfword PMP of i0 first (faults with tval=i0_pc before checking upper half)
                if (!b0_hw_pmp_ok[{1'b0, i0_hw}]) begin
                    i0_pmp_fault  = 1'b1;
                    i0_fault_addr = i0_pc;
                end else if (p0_is_32 && !p0_straddle && !b0_hw_pmp_ok[{1'b0, i0_hw} + 3'd1]) begin
                    i0_pmp_fault  = 1'b1;
                    i0_fault_addr = {blk0_pc[63:3], 3'b100};
                end

                if (i0_pmp_fault) begin
                    fq_entry0.valid                = 1'b1;
                    fq_entry0.pc                   = i0_pc;
                    fq_entry0.inst                 = 32'd0;
                    fq_entry0.is_rvc               = 1'b0;
                    fq_entry0.exception_valid      = 1'b1;
                    fq_entry0.exception_cause      = 5'd1;
                    fq_entry0.target_or_fault_addr = i0_fault_addr;
                    fq_entry0.bpu_chkpt_id         = {1'b0, fq_tail};
                end else if (p0_straddle && blk1_seq_exc) begin
                    // Straddling 32b instruction whose upper 16b faulted in ITLB/L1I (epc=PC, tval=PC+2)
                    fq_entry0.valid                = 1'b1;
                    fq_entry0.pc                   = i0_pc;
                    fq_entry0.inst                 = {16'd0, blk0_hw[3]};
                    fq_entry0.is_rvc               = 1'b0;
                    fq_entry0.exception_valid      = 1'b1;
                    fq_entry0.exception_cause      = f3_exception_cause;
                    fq_entry0.target_or_fault_addr = f3_fault_addr;
                    fq_entry0.bpu_chkpt_id         = {1'b0, fq_tail};
                    f3_consume_blk1                = 1'b1;
                end else if (p0_straddle && !blk0_bpu.pred_redirect && !blk1_can_dec && !b0_can_use_hw4) begin
                    // Wait for sequential blk1 to arrive from L1I (cross-64B-line or L1I miss on blk1)
                    f3_next_buf_valid     = 1'b1;
                    f3_next_buf_from_blk1 = 1'b0;
                    f3_next_buf_cur_hw    = 2'd3;
                    f3_straddle_wait      = 1'b1;
                end else if (p0_straddle && blk0_bpu.pred_redirect && blk0_at_line_end) begin
                    // Cross-64B-line 32b inst under BPU redirect: cancel redirect, fetch blk0+8, hold blk0 at hw3!
                    f3_ph_cand_valid      = 1'b1;
                    f3_ph_cand_plus10     = 1'b0;
                    f3_ph_cand_keep_buf   = 1'b1;
                    f3_next_buf_valid     = 1'b1;
                    f3_next_buf_from_blk1 = 1'b0;
                    f3_next_buf_cur_hw    = 2'd3;
                    f3_next_buf_clr_redir = 1'b1;
                end else if (p0_straddle && (blk1_can_dec ? !f3_pmp_word_ok[0] : !blk0_pmp_ok[2])) begin
                    // Straddling 32b instruction upper-halfword PMP access fault (epc=PC, tval=PC+2)
                    i0_pmp_fault                   = 1'b1;
                    fq_entry0.valid                = 1'b1;
                    fq_entry0.pc                   = i0_pc;
                    fq_entry0.inst                 = 32'd0;
                    fq_entry0.is_rvc               = 1'b0;
                    fq_entry0.exception_valid      = 1'b1;
                    fq_entry0.exception_cause      = 5'd1;
                    fq_entry0.target_or_fault_addr = blk1_can_dec ? {f3_pc[63:3], 3'b000} : blk0_pc_next8_same_line;
                    fq_entry0.bpu_chkpt_id         = {1'b0, fq_tail};
                    f3_consume_blk1                = blk1_can_dec;
                end else begin
                    // i0 is complete and PMP-valid!
                    i0_valid       = 1'b1;
                    i0_is_rvc      = !p0_is_32;
                    i0_inst        = b0_inst[i0_hw];
                    i0_is_br       = b0_is_br[i0_hw];
                    i0_is_jal      = b0_is_jal[i0_hw];
                    i0_is_jalr     = b0_is_jalr[i0_hw];
                    i0_pred_taken  = b0_pred_taken[i0_hw];
                    i0_pred_target = b0_pred_target[i0_hw];
                    i0_br_type     = b0_br_type[i0_hw];
                    i0_pre_ghr     = i0_hw[1] ? blk0_bpu.slot1_pre_ghr   : blk0_bpu.slot0_pre_ghr;
                    i0_ras_chkpt   = i0_hw[1] ? blk0_bpu.slot1_ras_chkpt : blk0_bpu.slot0_ras_chkpt;
                    i0_csr_chkpt   = i0_hw[1] ? blk0_bpu.slot1_csr_chkpt : blk0_bpu.slot0_csr_chkpt;
                    i0_jal_imm20   = b0_jal_imm20[i0_hw];
                    i0_jal_redir   = b0_jal_redir[i0_hw];
                    i0_taken_xfer  = b0_taken_xfer[i0_hw];

                    hw_after_0 = {1'b0, i0_hw} + (p0_is_32 ? 3'd2 : 3'd1);
                    if (p0_straddle) begin
                        if (blk1_can_dec) f3_consume_blk1   = 1'b1;
                        else              blk0_consumed_hw4 = 1'b1;
                    end

                    if (!i0_taken_xfer) begin
                        if (hw_after_0 < 3'd4) begin
                            // i1 starts inside blk0 (hw1 in {1, 2, 3})
                            hw1         = hw_after_0[1:0];
                            i1_hw       = hw1;
                            i1_pc       = {blk0_pc[63:3], hw1, 1'b0};
                            p1_is_32    = b0_is_32[hw1];
                            p1_straddle = p1_is_32 && (hw1 == 2'd3);

                            if (!b0_hw_pmp_ok[{1'b0, hw1}]) begin
                                i1_pmp_fault  = 1'b1;
                                i1_fault_addr = i1_pc;
                            end else if (p1_is_32 && !p1_straddle && !b0_hw_pmp_ok[{1'b0, hw1} + 3'd1]) begin
                                i1_pmp_fault  = 1'b1;
                                i1_fault_addr = {blk0_pc[63:3], 3'b100};
                            end

                            if (i1_pmp_fault) begin
                                fq_entry1.valid                = 1'b1;
                                fq_entry1.pc                   = i1_pc;
                                fq_entry1.inst                 = 32'd0;
                                fq_entry1.is_rvc               = 1'b0;
                                fq_entry1.exception_valid      = 1'b1;
                                fq_entry1.exception_cause      = 5'd1;
                                fq_entry1.target_or_fault_addr = i1_fault_addr;
                                fq_entry1.bpu_chkpt_id         = {1'b0, fq_tail_p1};
                            end else if (p1_straddle && !blk1_can_dec && !b0_can_use_hw4) begin
                                // Defer i1 (at hw3) to next cycle in f3_buf_q (handles !blk1_valid, blk1_seq_exc, and cross-line redir!)
                                f3_next_buf_valid     = 1'b1;
                                f3_next_buf_from_blk1 = 1'b0;
                                f3_next_buf_cur_hw    = 2'd3;
                                blk0_continues        = 1'b1;
                            end else if (p1_straddle && (blk1_can_dec ? !f3_pmp_word_ok[0] : !blk0_pmp_ok[2])) begin
                                i1_pmp_fault                   = 1'b1;
                                fq_entry1.valid                = 1'b1;
                                fq_entry1.pc                   = i1_pc;
                                fq_entry1.inst                 = 32'd0;
                                fq_entry1.is_rvc               = 1'b0;
                                fq_entry1.exception_valid      = 1'b1;
                                fq_entry1.exception_cause      = 5'd1;
                                fq_entry1.target_or_fault_addr = blk1_can_dec ? {f3_pc[63:3], 3'b000} : blk0_pc_next8_same_line;
                                fq_entry1.bpu_chkpt_id         = {1'b0, fq_tail_p1};
                                f3_consume_blk1                = blk1_can_dec;
                            end else begin
                                i1_valid       = 1'b1;
                                i1_is_rvc      = !p1_is_32;
                                i1_inst        = b0_inst[hw1];
                                i1_is_br       = b0_is_br[hw1];
                                i1_is_jal      = b0_is_jal[hw1];
                                i1_is_jalr     = b0_is_jalr[hw1];
                                i1_pred_taken  = b0_pred_taken[hw1];
                                i1_pred_target = b0_pred_target[hw1];
                                i1_br_type     = b0_br_type[hw1];
                                i1_pre_ghr     = hw1[1] ? blk0_bpu.slot1_pre_ghr   : blk0_bpu.slot0_pre_ghr;
                                i1_ras_chkpt   = hw1[1] ? blk0_bpu.slot1_ras_chkpt : blk0_bpu.slot0_ras_chkpt;
                                i1_csr_chkpt   = hw1[1] ? blk0_bpu.slot1_csr_chkpt : blk0_bpu.slot0_csr_chkpt;
                                i1_jal_imm20   = b0_jal_imm20[hw1];
                                i1_jal_redir   = b0_jal_redir[hw1];
                                i1_taken_xfer  = b0_taken_xfer[hw1];

                                hw_after_1 = {1'b0, hw1} + (p1_is_32 ? 3'd2 : 3'd1);
                                if (p1_straddle) begin
                                    if (blk1_can_dec) f3_consume_blk1   = 1'b1;
                                    else              blk0_consumed_hw4 = 1'b1;
                                end

                                if (!i1_taken_xfer) begin
                                    if (hw_after_1 < 3'd4) begin
                                        // Leftover halfwords in blk0 -> store/update f3_buf_q!
                                        f3_next_buf_valid     = 1'b1;
                                        f3_next_buf_from_blk1 = 1'b0;
                                        f3_next_buf_cur_hw    = hw_after_1[1:0];
                                        blk0_continues        = 1'b1;
                                    end else if (hw_after_1 == 3'd5 && blk1_can_dec) begin
                                        // Consumed blk1.hw[0] as upper-16b of i1 -> advance blk1 into f3_buf_q at cur_hw=1!
                                        f3_next_buf_valid     = 1'b1;
                                        f3_next_buf_from_blk1 = 1'b1;
                                        f3_next_buf_cur_hw    = 2'd1;
                                    end else if (hw_after_1 == 3'd5 && blk0_consumed_hw4 && !blk0_bpu.pred_redirect) begin
                                        // Consumed intra-line blk0.hw[4] while f3_buf_q was empty -> skip hw0 of next block!
                                        f3_set_skip_hw0       = 1'b1;
                                    end
                                end
                            end
                        end else if (blk1_can_dec) begin
                            // Streaming across blk0 -> blk1: hw_after_0 is 4 (blk1.hw[0]) or 5 (blk1.hw[1])!
                            b1_idx   = hw_after_0[0]; // 0 for hw_after_0==4, 1 for hw_after_0==5
                            i1_pc    = {f3_pc[63:3], 1'b0, b1_idx, 1'b0};
                            p1_is_32 = b1_is_32[b1_idx];

                            // Check blk1 PMP: hw[0] & hw[1] are in word 0 (f3_pmp_word_ok[0]); hw[2] is in word 1 (f3_pmp_word_ok[1])
                            if (!f3_pmp_word_ok[0]) begin
                                i1_pmp_fault  = 1'b1;
                                i1_fault_addr = i1_pc;
                            end else if (b1_idx && p1_is_32 && !f3_pmp_word_ok[1]) begin
                                i1_pmp_fault  = 1'b1;
                                i1_fault_addr = {f3_pc[63:3], 3'b100};
                            end

                            f3_consume_blk1 = 1'b1;
                            if (i1_pmp_fault) begin
                                fq_entry1.valid                = 1'b1;
                                fq_entry1.pc                   = i1_pc;
                                fq_entry1.inst                 = 32'd0;
                                fq_entry1.is_rvc               = 1'b0;
                                fq_entry1.exception_valid      = 1'b1;
                                fq_entry1.exception_cause      = 5'd1;
                                fq_entry1.target_or_fault_addr = i1_fault_addr;
                                fq_entry1.bpu_chkpt_id         = {1'b0, fq_tail_p1};
                            end else begin
                                i1_valid       = 1'b1;
                                i1_is_rvc      = !p1_is_32;
                                i1_inst        = b1_inst[b1_idx];
                                i1_is_br       = b1_is_br[b1_idx];
                                i1_is_jal      = b1_is_jal[b1_idx];
                                i1_is_jalr     = b1_is_jalr[b1_idx];
                                i1_pred_taken  = b1_pred_taken[b1_idx];
                                i1_pred_target = b1_pred_target[b1_idx];
                                i1_br_type     = b1_br_type[b1_idx];
                                i1_pre_ghr     = f3_bpu_meta.slot0_pre_ghr;
                                i1_ras_chkpt   = f3_bpu_meta.slot0_ras_chkpt;
                                i1_csr_chkpt   = f3_bpu_meta.slot0_csr_chkpt;
                                i1_jal_imm20   = b1_jal_imm20[b1_idx];
                                i1_jal_redir   = b1_jal_redir[b1_idx];
                                i1_taken_xfer  = b1_taken_xfer[b1_idx];

                                hw_after_1 = hw_after_0 + (p1_is_32 ? 3'd2 : 3'd1); // In {5, 6, 7} -> cur_hw in {1, 2, 3}
                                if (!i1_taken_xfer) begin
                                    f3_next_buf_valid     = 1'b1;
                                    f3_next_buf_from_blk1 = 1'b1;
                                    f3_next_buf_cur_hw    = hw_after_1[1:0];
                                end
                            end
                        end else if (hw_after_0 == 3'd5 && blk0_consumed_hw4 && !blk0_bpu.pred_redirect) begin
                            // i0 consumed intra-line blk0.hw[4] while f3_buf_q was empty -> skip hw0 of next block!
                            f3_set_skip_hw0 = 1'b1;
                        end
                    end

                    // Early JAL / C.J redirect candidate (never fired on PMP-faulted inst)
                    if (i0_jal_redir) begin
                        f3_ej_cand_valid   = 1'b1;
                        f3_ej_cand_base_pc = i0_pc;
                        f3_ej_cand_imm20   = i0_jal_imm20;
                        f3_ej_cand_ghr     = i0_pre_ghr;
                        f3_ej_cand_ras     = i0_ras_chkpt;
                        f3_ej_cand_csr     = i0_csr_chkpt;
                    end else if (i1_jal_redir && !i0_taken_xfer) begin
                        f3_ej_cand_valid   = 1'b1;
                        f3_ej_cand_base_pc = i1_pc;
                        f3_ej_cand_imm20   = i1_jal_imm20;
                        f3_ej_cand_ghr     = i1_pre_ghr;
                        f3_ej_cand_ras     = i1_ras_chkpt;
                        f3_ej_cand_csr     = i1_csr_chkpt;
                    end

                    // Phantom BPU redirect on blk0 (fires only when blk0 is finished with no taken xfer)
                    if (!i0_pmp_fault && !i1_pmp_fault && !blk0_continues && !f3_ej_cand_valid &&
                        blk0_bpu.pred_redirect && !i0_taken_xfer && !i1_taken_xfer) begin
                        f3_ph_cand_valid  = 1'b1;
                        f3_ph_cand_plus10 = blk0_consumed_hw4;
                    end

                    if (!i0_pmp_fault) begin
                        fq_entry0.valid                = i0_valid;
                        fq_entry0.pc                   = i0_pc;
                        fq_entry0.inst                 = i0_inst;
                        fq_entry0.is_rvc               = i0_is_rvc;
                        fq_entry0.pred_taken           = i0_pred_taken;
                        fq_entry0.target_or_fault_addr = i0_pred_target;
                        fq_entry0.is_branch            = i0_is_br;
                        fq_entry0.is_jal               = i0_is_jal;
                        fq_entry0.is_jalr              = i0_is_jalr;
                        fq_entry0.br_type              = i0_br_type;
                        fq_entry0.ras_chkpt            = i0_ras_chkpt;
                        fq_entry0.bpu_chkpt_id         = {1'b0, fq_tail};
                        fq_push0_hist.pre_ghr          = i0_pre_ghr;
                        fq_push0_hist.csr_chkpt        = i0_csr_chkpt;
                    end

                    if (!i1_pmp_fault) begin
                        fq_entry1.valid                = i1_valid;
                        fq_entry1.pc                   = i1_pc;
                        fq_entry1.inst                 = i1_inst;
                        fq_entry1.is_rvc               = i1_is_rvc;
                        fq_entry1.pred_taken           = i1_pred_taken;
                        fq_entry1.target_or_fault_addr = i1_pred_target;
                        fq_entry1.is_branch            = i1_is_br;
                        fq_entry1.is_jal               = i1_is_jal;
                        fq_entry1.is_jalr              = i1_is_jalr;
                        fq_entry1.br_type              = i1_br_type;
                        fq_entry1.ras_chkpt            = i1_ras_chkpt;
                        fq_entry1.bpu_chkpt_id         = {1'b0, fq_entry0.valid ? fq_tail_p1 : fq_tail};
                        fq_push1_hist.pre_ghr          = i1_pre_ghr;
                        fq_push1_hist.csr_chkpt        = i1_csr_chkpt;
                    end
                end
            end
        end
    end

    // Registered 1-cycle Early JAL / Phantom Redirect target via shared Kogge-Stone adder
    wire [63:0] f3_redir_b = f3_redir_q.is_ej
                           ? {{43{f3_redir_q.imm20[20]}}, f3_redir_q.imm20, 1'b0}
                           : (f3_redir_q.ph_plus10 ? 64'd10 : 64'd8);
    wire [63:0] f3_redir_target;
    fursoy_s1_ks_adder #(.WIDTH(64)) u_f3_redir_adder (
        .a_i   (f3_redir_q.base_pc),
        .b_i   (f3_redir_b),
        .cin_i (1'b0),
        .sum_o (f3_redir_target)
    );

    assign early_jal_redirect     = f3_redir_q.valid &&  f3_redir_q.is_ej;
    assign early_jal_target       = f3_redir_target;
    assign early_jal_restore_ghr  = f3_redir_q.ghr;
    assign early_jal_restore_ras  = f3_redir_q.ras;
    assign early_jal_restore_csr  = f3_redir_q.csr;

    assign f3_phantom_redirect    = f3_redir_q.valid && !f3_redir_q.is_ej;
    assign f3_phantom_target      = f3_redir_target;
    assign f3_phantom_restore_ghr = f3_redir_q.ghr;
    assign f3_phantom_restore_ras = f3_redir_q.ras;
    assign f3_phantom_restore_csr = f3_redir_q.csr;

    // Stage F3 streaming buffer control & registered redirect
    always_ff @(posedge clk_i) begin
        if (rst_i || !frontend_en_i || backend_flush) begin
            f3_redir_q <= '0;
        end else if (f3_redir_q.valid) begin
            f3_redir_q.valid <= 1'b0;
        end else if (blk0_valid && !stall_downstream) begin
            if (f3_ej_cand_valid) begin
                f3_redir_q.valid     <= 1'b1;
                f3_redir_q.is_ej     <= 1'b1;
                f3_redir_q.ph_plus10 <= 1'b0;
                f3_redir_q.keep_buf  <= 1'b0;
                f3_redir_q.base_pc   <= f3_ej_cand_base_pc;
                f3_redir_q.imm20     <= f3_ej_cand_imm20;
                f3_redir_q.ghr       <= f3_ej_cand_ghr;
                f3_redir_q.ras       <= f3_ej_cand_ras;
                f3_redir_q.csr       <= f3_ej_cand_csr;
            end else if (f3_ph_cand_valid) begin
                f3_redir_q.valid     <= 1'b1;
                f3_redir_q.is_ej     <= 1'b0;
                f3_redir_q.ph_plus10 <= f3_ph_cand_plus10;
                f3_redir_q.keep_buf  <= f3_ph_cand_keep_buf;
                f3_redir_q.base_pc   <= {blk0_pc[63:3], 3'b000};
                f3_redir_q.imm20     <= 20'd0;
                f3_redir_q.ghr       <= blk0_bpu.pred_slot_hw[1] ? blk0_bpu.slot1_pre_ghr   : blk0_bpu.slot0_pre_ghr;
                f3_redir_q.ras       <= blk0_bpu.pred_slot_hw[1] ? blk0_bpu.slot1_ras_chkpt : blk0_bpu.slot0_ras_chkpt;
                f3_redir_q.csr       <= blk0_bpu.pred_slot_hw[1] ? blk0_bpu.slot1_csr_chkpt : blk0_bpu.slot0_csr_chkpt;
            end
        end

        if (rst_i || !frontend_en_i || backend_flush || early_jal_redirect ||
            (f3_phantom_redirect && !f3_redir_q.keep_buf)) begin
            f3_buf_valid_q <= 1'b0;
            f3_skip_hw0_q  <= 1'b0;
`ifndef SYNTHESIS
            f3_skip_expected_blk_q <= 61'd0;
`endif
        end else if (blk0_valid && !stall_downstream) begin
            if (f3_ej_cand_valid || (f3_ph_cand_valid && !f3_ph_cand_keep_buf)) begin
                f3_buf_valid_q <= 1'b0;
                f3_skip_hw0_q  <= 1'b0;
            end else begin
                f3_buf_valid_q <= f3_next_buf_valid;
                if (!f3_next_buf_valid) begin
                    f3_skip_hw0_q <= f3_set_skip_hw0;
`ifndef SYNTHESIS
                    f3_skip_expected_blk_q <= blk0_pc[63:3] + 61'd1;
`endif
                end else if (!f3_buf_active) begin
                    f3_skip_hw0_q <= 1'b0;
                end
            end
        end
    end

    // Cold no-reset payload for f3_buf_q & f3_buf_bpu_q
    always_ff @(posedge clk_i) begin
        if (blk0_valid && !stall_downstream && f3_next_buf_valid &&
            !f3_ej_cand_valid && !(f3_ph_cand_valid && !f3_ph_cand_keep_buf)) begin
            f3_buf_q.cur_hw <= f3_next_buf_cur_hw;
            if (f3_next_buf_from_blk1 || !f3_buf_active) begin
                f3_buf_q.pc          <= f3_pc;
                f3_buf_q.hw1         <= f3_hw[1];
                f3_buf_q.hw2         <= f3_hw[2];
                f3_buf_q.hw3         <= f3_hw[3];
                f3_buf_q.hw4         <= f3_hw[4];
                f3_buf_q.pmp_word_ok <= f3_pmp_word_ok;
                f3_buf_bpu_q         <= f3_bpu_meta;
            end
            if (f3_next_buf_clr_redir) begin
                f3_buf_bpu_q.pred_redirect    <= 1'b0;
                f3_buf_bpu_q.slot1_pred_taken <= 1'b0;
            end
        end
    end

`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
        if (!rst_i && frontend_en_i && blk1_is_seq && !backend_flush) begin
            if (f3_pc != {f3_buf_q.pc[63:3] + 61'd1, 3'b000}) begin
                $fatal(1, "[FRONTEND ASSERTION FAILED] Streaming blk1 PC mismatch: blk0_pc=0x%h expected_blk1=0x%h got=0x%h",
                       f3_buf_q.pc, {f3_buf_q.pc[63:3] + 61'd1, 3'b000}, f3_pc);
            end
        end
        if (!rst_i && frontend_en_i && f3_use_skip_hw0 && f3_valid_eff && !f3_exception_valid && !backend_flush) begin
            if (f3_pc != {f3_skip_expected_blk_q, 3'b000}) begin
                $fatal(1, "[FRONTEND ASSERTION FAILED] f3_skip_hw0_q next-block PC mismatch: expected=0x%h got=0x%h",
                       {f3_skip_expected_blk_q, 3'b000}, f3_pc);
            end
        end
    end
`endif

    // =========================================================================
    // 5. Stage F4: Decoupled Fetch Queue FIFO (16 Entries)
    // =========================================================================

    wire fq_push0_fire = fq_entry0.valid && !stall_downstream && !backend_flush;
    wire fq_push1_fire = fq_entry1.valid && !stall_downstream && !backend_flush;

    fursoy_s1_fetch_queue u_fetch_queue (
        .clk_i                    (clk_i),
        .rst_i                    (rst_i || !frontend_en_i),
        .flush_i                  (backend_flush),

        .push0_valid_i            (fq_push0_fire),
        .push0_entry_i            (fq_entry0),
        .push1_valid_i            (fq_push1_fire),
        .push1_entry_i            (fq_entry1),
        .push_ack_o               (push_ack),

        .pop0_i                   (pop0_req),
        .pop1_i                   (pop1_req),
        .pop0_valid_o             (fq_pop0_valid),
        .pop0_entry_o             (fq_pop0_entry),
        .pop1_valid_o             (fq_pop1_valid),
        .pop1_entry_o             (fq_pop1_entry),

        .empty_o                  (fq_empty),
        .full_o                   (fq_full),
        .count_o                  (fq_count),
        .free_count_o             (fq_free_count),
        .head_o                   (fq_head),
        .tail_o                   (fq_tail)
    );

    // S4-M1a: 2-bank (even/odd) 8x214b 1R1W no-reset distributed RAM for BPU history checkpoints
    // (1-to-1 with FQ slots, addressed directly by fq_tail/fq_head -> zero extra mux/CAM latency)
    (* ram_style = "distributed" *) fq_hist_entry_t fq_hist_even_q [8];
    (* ram_style = "distributed" *) fq_hist_entry_t fq_hist_odd_q  [8];

    wire       hist_even_we    = !rst_i && frontend_en_i && !backend_flush &&
                                 ((!fq_tail[0] && (fq_push0_fire || fq_push1_fire)) ||
                                  ( fq_tail[0] && fq_push0_fire && fq_push1_fire));
    wire [2:0] hist_even_waddr = fq_tail[0] ? fq_tail_p1[3:1] : fq_tail[3:1];
    fq_hist_entry_t hist_even_wdata;
    assign hist_even_wdata     = (!fq_tail[0] && fq_push0_fire) ? fq_push0_hist : fq_push1_hist;

    wire       hist_odd_we     = !rst_i && frontend_en_i && !backend_flush &&
                                 (( fq_tail[0] && (fq_push0_fire || fq_push1_fire)) ||
                                  (!fq_tail[0] && fq_push0_fire && fq_push1_fire));
    wire [2:0] hist_odd_waddr  = fq_tail[3:1];
    fq_hist_entry_t hist_odd_wdata;
    assign hist_odd_wdata      = ( fq_tail[0] && fq_push0_fire) ? fq_push0_hist : fq_push1_hist;

    always_ff @(posedge clk_i) begin
        if (hist_even_we) fq_hist_even_q[hist_even_waddr] <= hist_even_wdata;
    end
    always_ff @(posedge clk_i) begin
        if (hist_odd_we)  fq_hist_odd_q[hist_odd_waddr]   <= hist_odd_wdata;
    end

    wire [2:0] hist_even_raddr = fq_head[0] ? fq_head_p1[3:1] : fq_head[3:1];
    wire [2:0] hist_odd_raddr  = fq_head[3:1];
    fq_hist_entry_t hist_even_rdata, hist_odd_rdata, fq_pop0_hist, fq_pop1_hist;
    assign hist_even_rdata = fq_hist_even_q[hist_even_raddr];
    assign hist_odd_rdata  = fq_hist_odd_q[hist_odd_raddr];
    assign fq_pop0_hist    = fq_head[0] ? hist_odd_rdata  : hist_even_rdata;
    assign fq_pop1_hist    = fq_head[0] ? hist_even_rdata : hist_odd_rdata;

`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
        if (!rst_i && frontend_en_i && !backend_flush) begin
            if (fq_pop0_valid) begin
                assert (fq_pop0_entry.bpu_chkpt_id[3:0] == fq_head)
                    else $fatal(1, "[FQ HIST ASSERT] pop0 bpu_chkpt_id=%0d != fq_head=%0d",
                                fq_pop0_entry.bpu_chkpt_id[3:0], fq_head);
            end
            if (fq_pop1_valid) begin
                assert (fq_pop1_entry.bpu_chkpt_id[3:0] == fq_head_p1)
                    else $fatal(1, "[FQ HIST ASSERT] pop1 bpu_chkpt_id=%0d != fq_head+1=%0d",
                                fq_pop1_entry.bpu_chkpt_id[3:0], fq_head_p1);
            end
        end
    end
`endif

    // =========================================================================
    // 6. Stage D0: Decode & Exception Bypass
    // =========================================================================
    uop_decoded_t dec_uop0, dec_uop1;

    fursoy_s1_decode #(
        .RVV_EN                   (RVV_EN)
    ) u_decode (
        .priv_mode_i              (priv_mode_i),
        .mstatus_fs_i             (mstatus_i[14:13]),
        .mstatus_vs_i             (mstatus_i[10:9]),
        .fcsr_frm_i               (fcsr_frm_i),
        .mstatus_tw_i             (mstatus_i[21]),
        .menvcfg_cbze_i           (menvcfg_cbze_i),
        .senvcfg_cbze_i           (senvcfg_cbze_i),
        .menvcfg_cbcfe_i          (menvcfg_cbcfe_i),
        .menvcfg_cbie_i           (menvcfg_cbie_i),
        .senvcfg_cbcfe_i          (senvcfg_cbcfe_i),
        .senvcfg_cbie_i           (senvcfg_cbie_i),
        .vtype_i                  (vtype_i),
        .in0_valid_i              (fq_pop0_valid),
        .in0_entry_i              (fq_pop0_entry),

        .in1_valid_i              (fq_pop1_valid),
        .in1_entry_i              (fq_pop1_entry),

        .uop0_valid_o             (uop0_valid_o),
        .uop0_o                   (dec_uop0),

        .uop1_valid_o             (uop1_valid_o),
        .uop1_o                   (dec_uop1)
    );

    // Replay-Safe Token Forward-Progress Controller (Section 6.10)
    logic        replay_safe_active_q;
    logic [63:0] replay_safe_pc_q;

    wire uop0_is_target_load = dec_uop0.valid && (dec_uop0.pc == replay_safe_pc_q) && (dec_uop0.uop_class == UOP_LOAD);
    wire uop1_is_target_load = dec_uop1.valid && (dec_uop1.pc == replay_safe_pc_q) && (dec_uop1.uop_class == UOP_LOAD);

    always_comb begin
        uop0_o = dec_uop0;
        uop1_o = dec_uop1;
        uop0_o.pre_ghr = fq_pop0_entry.exception_valid ? '0 : fq_pop0_hist.pre_ghr;
        uop1_o.pre_ghr = fq_pop1_entry.exception_valid ? '0 : fq_pop1_hist.pre_ghr;
        if (replay_safe_active_q) begin
            if (uop0_is_target_load) begin
                uop0_o.replay_safe = 1'b1;
            end else if (uop1_is_target_load) begin
                uop1_o.replay_safe = 1'b1;
            end
        end
    end

    wire token_consumed = replay_safe_active_q &&
        ((uop0_is_target_load && pop0_req) ||
         (!uop0_is_target_load && uop1_is_target_load && pop1_req));

    always_ff @(posedge clk_i) begin
        if (rst_i || !frontend_en_i || trap_valid_i || mret_valid_i || fence_i_redirect_valid || sfence_vma_valid_i || (flush_valid_i && !mem_replay_valid_i)) begin
            replay_safe_active_q <= 1'b0;
            replay_safe_pc_q     <= 64'd0;
        end else if (mem_replay_valid_i) begin
            replay_safe_active_q <= 1'b1;
            replay_safe_pc_q     <= mem_replay_pc_i;
        end else if (recover_valid_i) begin
            // Branch recovery flushes pre-dispatch uops; cancel token
            replay_safe_active_q <= 1'b0;
        end else if (token_consumed) begin
            replay_safe_active_q <= 1'b0;
        end
    end

    assign uop0_pre_ghr_o   = fq_pop0_hist.pre_ghr;
    assign uop0_ras_chkpt_o = fq_pop0_entry.ras_chkpt;
    assign uop0_csr_chkpt_o = fq_pop0_hist.csr_chkpt;

    assign uop1_pre_ghr_o   = fq_pop1_hist.pre_ghr;
    assign uop1_ras_chkpt_o = fq_pop1_entry.ras_chkpt;
    assign uop1_csr_chkpt_o = fq_pop1_hist.csr_chkpt;

    // =========================================================================
    // 7. M4 System Serialization Controller (FENCE.I)
    // =========================================================================
    fursoy_s1_serialization u_serialization (
        .clk_i                    (clk_i),
        .rst_i                    (rst_i || !frontend_en_i),
        .flush_valid_i            (flush_valid_i),
        .recover_valid_i          (recover_valid_i),
        .recover_rob_idx_i        (recover_rob_idx_i),

        .alloc0_fence_i_i         (alloc0_fence_i_i),
        .alloc0_rob_idx_i         (alloc0_rob_idx_i),
        .alloc0_rob_epoch_i       (alloc0_rob_epoch_i),
        .alloc0_pc_i              (alloc0_pc_i),

        .alloc1_fence_i_i         (alloc1_fence_i_i),
        .alloc1_rob_idx_i         (alloc1_rob_idx_i),
        .alloc1_rob_epoch_i       (alloc1_rob_epoch_i),
        .alloc1_pc_i              (alloc1_pc_i),

        .rob_head_i               (rob_head_i),
        .retire_epoch_i           (retire_epoch_i),
        .rob_retire_valid_i       (rob_retire_valid_i),
        .retire_ready_o           (retire_ready_o),

        .sq_empty_i               (sq_empty_i),
        .dcache_clean_all_req_o   (dcache_clean_all_req_o),
        .dcache_clean_all_done_i  (dcache_clean_all_done_i),

        .l1i_inval_all_o          (fence_i_l1i_inval),
        .frontend_purge_o         (fence_i_frontend_purge),
        .redirect_valid_o         (fence_i_redirect_valid),
        .redirect_target_o        (fence_i_redirect_target),

        .fence_i_at_head_o        (fence_i_at_head_o),
        .fence_i_active_o         (),
        .event_fence_i_completed_o(fence_i_event_done)
    );

    // =========================================================================
    // 8. Architectural Performance Event Counters (18 Counters) — Section 14
    // =========================================================================
    always_ff @(posedge clk_i) begin
        if (rst_i || !frontend_en_i) begin
            hpm_fetch_words_o     <= 64'd0;
            hpm_fetch_uops_o      <= 64'd0;
            hpm_fetch_empty_cyc_o <= 64'd0;
            hpm_fetch_full_cyc_o  <= 64'd0;
            hpm_l1i_hits_o        <= 64'd0;
            hpm_l1i_misses_o      <= 64'd0;
            hpm_itlb_hits_o       <= 64'd0;
            hpm_itlb_misses_o     <= 64'd0;
            hpm_btb_hits_o        <= 64'd0;
            hpm_btb_misses_o      <= 64'd0;
            hpm_bpu_cond_pred_o   <= 64'd0;
            hpm_ras_calls_o       <= 64'd0;
            hpm_ras_returns_o     <= 64'd0;
            hpm_fence_i_flushes_o <= 64'd0;
            hpm_redirect_cyc_o    <= 64'd0;
        end else begin
            if (f1_fire)                                    hpm_fetch_words_o     <= hpm_fetch_words_o + 1'b1;
            if (rename_ack_i[0] && uop0_valid_o)            hpm_fetch_uops_o      <= hpm_fetch_uops_o + 1'b1;
            if (rename_ack_i[1] && uop1_valid_o)            hpm_fetch_uops_o      <= hpm_fetch_uops_o + 1'b1;
            if (fq_empty)                                   hpm_fetch_empty_cyc_o <= hpm_fetch_empty_cyc_o + 1'b1;
            if (fq_full)                                    hpm_fetch_full_cyc_o  <= hpm_fetch_full_cyc_o + 1'b1;
            if (l1i_event_hit)                              hpm_l1i_hits_o        <= hpm_l1i_hits_o + 1'b1;
            if (l1i_event_miss)                             hpm_l1i_misses_o      <= hpm_l1i_misses_o + 1'b1;
            if (itlb_event_hit)                             hpm_itlb_hits_o       <= hpm_itlb_hits_o + 1'b1;
            if (itlb_event_miss)                            hpm_itlb_misses_o     <= hpm_itlb_misses_o + 1'b1;
            if (btb_event_hit)                              hpm_btb_hits_o        <= hpm_btb_hits_o + 1'b1;
            if (btb_event_miss)                             hpm_btb_misses_o      <= hpm_btb_misses_o + 1'b1;
            if (bpu_event_cond_pred)                        hpm_bpu_cond_pred_o   <= hpm_bpu_cond_pred_o + 1'b1;
            if (bpu_event_ras_call)                         hpm_ras_calls_o       <= hpm_ras_calls_o + 1'b1;
            if (bpu_event_ras_ret)                          hpm_ras_returns_o     <= hpm_ras_returns_o + 1'b1;
            if (fence_i_event_done)                         hpm_fence_i_flushes_o <= hpm_fence_i_flushes_o + 1'b1;
            if (any_redirect)                               hpm_redirect_cyc_o    <= hpm_redirect_cyc_o + 1'b1;
        end
    end

    // Milestone 5 Telemetry Event Assignments
    assign event_fetch_cycles_o     = f0_valid_q && frontend_en_i && !rst_i;
    assign event_fetch_blocks_o     = f3_valid_eff && !f3_exception_valid;
    assign event_fetch_uops_o       = (fq_entry0.valid && !stall_downstream ? 2'd1 : 2'd0) +
                                      (fq_entry1.valid && !stall_downstream ? 2'd1 : 2'd0);
    assign event_fetch_fq_starved_o = fq_empty && frontend_en_i && !rst_i;
    assign event_fetch_fq_full_o    = fq_full;
    assign event_fetch_odd_slot_o   = f3_valid_eff && (f3_pc[2] == 1'b1);
    assign event_l1i_hits_o         = l1i_event_hit;
    assign event_l1i_misses_o       = l1i_event_miss;
    assign event_l1i_imshr_occ_o    = l1i_imshr_occ;
    assign event_itlb_misses_o      = itlb_event_miss;
    assign event_btb_queries_o      = f0_valid_q && !f2_stall_f1;
    assign event_btb_hits_o         = btb_event_hit;
    assign event_bpu_cond_pred_o    = bpu_event_cond_pred;
    assign event_ras_call_push_o    = bpu_event_ras_call;
    assign event_ras_ret_pop_o      = bpu_event_ras_ret;
    // Slice-4 S4-M0/M2 Registered RVC F3 Hold / Straddle-Wait Telemetry (zero timing load on F3)
    logic event_rvc_f3_hold_q;
    logic event_rvc_split_solo_q;
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            event_rvc_f3_hold_q    <= 1'b0;
            event_rvc_split_solo_q <= 1'b0;
        end else begin
            event_rvc_f3_hold_q    <= f3_valid_eff && !f3_exception_valid && f3_hold_block && !stall_downstream;
            event_rvc_split_solo_q <= blk0_valid && !blk0_exc_valid && f3_straddle_wait && !stall_downstream;
        end
    end

    assign event_early_jal_o        = early_jal_redirect;
    assign event_rvc_f3_hold_o      = event_rvc_f3_hold_q;
    assign event_rvc_split_solo_o   = event_rvc_split_solo_q;
    assign event_rvc_f3_phantom_o   = f3_phantom_redirect;

    /* verilator lint_on PINCONNECTEMPTY */

endmodule

`endif // FURSOY_S1_FRONTEND_SV
