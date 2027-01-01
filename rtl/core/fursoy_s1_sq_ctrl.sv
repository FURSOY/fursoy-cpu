`ifndef FURSOY_S1_SQ_CTRL_SV
`define FURSOY_S1_SQ_CTRL_SV

// =============================================================================
// Fursoy Slice-3A Store Queue Control, Tag, Age-Matrix & Drain Unit (S3A-M1b)
// =============================================================================
// Reference: docs/architecture/slice3-v1.md Section 3.1.3 & Invariant I6
//
// Cohesive synthesizable submodule encapsulating the 16-entry Store Queue
// narrow control/tag/PA state, registered 16x16 SQ allocation-order age matrix,
// circular allocator, one-hot drain-head mux, in-order retirement matcher,
// SQ completion arbiter, and WB/dispatch store-data capture control.
// =============================================================================

`include "fursoy_s1_pkg.sv"

module fursoy_s1_sq_ctrl
    import fursoy_s1_pkg::*;
#(
    /* verilator lint_off UNUSEDPARAM */
    parameter bit SMP_COHERENCE_EN = 1'b0
    /* verilator lint_on UNUSEDPARAM */
) (
    input  logic              clk_i,
    input  logic              rst_i,
    input  logic              flush_valid_i,
    input  logic              recover_valid_i,
    input  rob_dist_t         recover_dist_head_i,
    input  rob_idx_t          rob_head_i,

    // Dispatch Allocation Interface
    input  logic [1:0]        rename_ack_i,
    input  logic              uop0_valid_i,
    input  uop_class_t        uop0_class_i,
    input  uop_subop_t        uop0_subop_i,
    input  mem_size_t         uop0_size_i,
    input  preg_t             uop0_pnew_i,
    input  preg_t             uop0_prs2_i,
    input  logic              uop0_prs2_ready_i,
    input  rob_idx_t          uop0_rob_idx_i,
    input  rob_epoch_t        uop0_rob_epoch_i,
    input  logic              uop0_is_fp_i,
    input  fpreg_t            uop0_prs2_fp_i,
    input  logic              uop0_prs2_fp_ready_i,

    input  logic              uop1_valid_i,
    input  uop_class_t        uop1_class_i,
    input  uop_subop_t        uop1_subop_i,
    input  mem_size_t         uop1_size_i,
    input  preg_t             uop1_pnew_i,
    input  preg_t             uop1_prs2_i,
    input  logic              uop1_prs2_ready_i,
    input  rob_idx_t          uop1_rob_idx_i,
    input  rob_epoch_t        uop1_rob_epoch_i,
    input  logic              uop1_is_fp_i,
    input  fpreg_t            uop1_prs2_fp_i,
    input  logic              uop1_prs2_fp_ready_i,

    output logic [1:0]        sq_ready_o,
    output sq_idx_t           alloc_sq_slot0_o,
    output sq_idx_t           alloc_sq_slot1_o,
    output logic              sq_empty_o,
    output logic              sq_alloc0_fire_o,
    output logic              sq_alloc1_fire_o,
    output sq_idx_t           sq_target_slot1_o,

    // AGU0 & TRT Store Resolution Inputs
    input  logic              agu_valid_i,
    input  logic              agu_is_store_i,
    input  sq_idx_t           agu_sq_idx_i,
    input  logic [7:0]        agu_byte_mask_i,
    input  logic              agu_align_fault_i,
    input  logic [4:0]        agu_exc_cause_i,
    input  logic              dtlb_hit_i,
    input  logic [55:0]       dtlb_pa_i,
    input  logic              dtlb_page_fault_i,
    input  logic              dtlb_access_fault_i,
    input  logic [1:0]        dtlb_pbmt_i,
    input  logic              agu0_is_dram_i,
    input  logic              agu0_is_cbo_valid_pa_i,

    input  logic              trt_delivery_valid_i,
    input  logic              trt_delivery_is_store_i,
    input  logic              trt_is_squashed_i,
    input  sq_idx_t           trt_delivery_q_idx_i,
    input  logic [55:0]       trt_sq_full_pa_i,
    input  logic              trt_delivery_page_fault_i,
    input  logic              trt_delivery_access_fault_i,
    input  logic [1:0]        trt_delivery_pbmt_i,
    input  rob_idx_t          trt_delivery_rob_idx_i,
    input  rob_epoch_t        trt_delivery_rob_epoch_i,
    input  logic              trt_sq_is_dram_i,
    input  logic              trt_sq_is_cbo_valid_pa_i,

    // S3B-M2a Registered 1-Cycle Store/AMO/SC/MMIO PMP Check Results
    input  logic [SQ_DEPTH-1:0] sq_pmp_done_set_i,
    input  logic [SQ_DEPTH-1:0] sq_pmp_deny_set_i,

    // Store Data Snoop & Dispatch Data Inputs
    input  logic [63:0]       prf_r5_data_i,
    input  logic [63:0]       fprf_r3_data_i,
    input  logic              wb0_valid_i,
    input  logic              wb0_comp_ack_i,
    input  preg_t             wb0_pnew_i,
    input  logic [63:0]       wb0_data_i,
    input  logic              wb1_valid_i,
    input  logic              wb1_comp_ack_i,
    input  preg_t             wb1_pnew_i,
    input  logic [63:0]       wb1_data_i,
    input  logic              wb2_valid_i,
    input  logic              wb2_comp_ack_i,
    input  logic              wb2_comp_exception_i,
    input  preg_t             wb2_pnew_i,
    input  logic [63:0]       wb2_data_i,
    input  logic              wb3_valid_i,
    input  logic              wb3_comp_ack_i,
    input  logic              wb3_comp_exception_i,
    input  preg_t             wb3_pnew_i,
    input  logic [63:0]       wb3_data_i,
    input  logic              wb0_fp_valid_i,
    input  fpreg_t            wb0_fp_paddr_i,
    input  logic [63:0]       wb0_fp_data_i,
    input  logic              p2_fp_wb_fire_i,
    input  fpreg_t            p2_comp_prd_fp_i,
    input  logic [63:0]       p2_comp_data_i,
    input  logic              p3_fp_wb_fire_i,
    input  fpreg_t            p3_comp_prd_fp_i,
    input  logic [63:0]       p3_comp_data_i,

    // Retirement, Drain, SC, AMO, MMIO & Completion Handshakes
    input  logic [1:0]        retire_valid_i,
    input  rob_idx_t          retire_rob_idx_i [1:0],
    input  rob_epoch_t        retire_epoch_i   [1:0],

    input  logic              l1d_quiescent_i,
    input  logic              l1d_store_drain_done_i,
    input  logic [1:0]        sc_state_i,          // 0=IDLE, 1=WAIT_L1D, 2=READY_COMP
    input  logic              sc_acq_ok_i,
    input  logic              sc_local_res_ok_i,
    input  logic              sc_drain_mark_head_i,
    input  logic [2:0]        amo_state_i,         // 0=IDLE, 1=WAIT_HIT, 2=WAIT_REFILL, 3=READY_COMP, 4=COMPUTE
    input  logic [63:0]       amo_old_val_i,
    input  logic              res_valid_i,
    input  logic [55:0]       res_pa_i,
    input  mem_size_t         res_size_i,
    input  logic              p2_comp_fire_sq_i,
    input  sq_idx_t           p2_cleared_sq_idx_i,
    input  logic              sc_ok_i,
    input  logic              mmio_comp_store_i,
    input  sq_idx_t           mmio_sq_idx_i,
    input  rob_idx_t          mmio_rob_idx_i,
    input  rob_epoch_t        mmio_rob_epoch_i,
    input  logic              cbo_comp_store_i,
    input  sq_idx_t           cbo_sq_idx_i,
    input  logic              nc_post_flush_done_i,

    // Payload Submodule Control Outputs
    output logic [SQ_DEPTH-1:0]   sq_snoop_we_o,
    output logic [SQ_DEPTH*3-1:0] sq_snoop_sel_flat_o,
    output logic                  sq_alloc0_dv_o,
    output logic [63:0]           sq_alloc0_data_o,
    output logic                  sq_alloc1_dv_o,
    output logic [63:0]           sq_alloc1_data_o,

    // Pure Registered SQ State Outputs (to SLF CAM & LQ Tracking)
    output logic [SQ_DEPTH-1:0]          sq_valid_o,
    output logic [SQ_DEPTH-1:0]          sq_drained_o,
    output logic [SQ_DEPTH-1:0]          sq_pa_valid_o,
    output logic [SQ_DEPTH*53-1:0]       sq_pa_word_flat_o,
    output logic [SQ_DEPTH*8-1:0]        sq_mask_flat_o,
    output logic [SQ_DEPTH-1:0]          sq_data_valid_o,
    output logic [SQ_DEPTH-1:0]          sq_is_sc_o,
    output logic [SQ_DEPTH-1:0]          sq_is_amo_o,
    output logic [SQ_DEPTH-1:0]          sq_is_fence_o,
    output logic [SQ_DEPTH-1:0]          sq_is_cbo_zero_o,
    output logic [SQ_DEPTH-1:0]          sq_is_cbo_mgmt_o,
    output logic [SQ_DEPTH-1:0]          sq_is_nc_o,
    output logic [SQ_DEPTH*2-1:0]        sq_size_flat_o,
    output logic [SQ_DEPTH-1:0]          sq_completed_o,
    output logic [SQ_DEPTH-1:0]          sq_sc_success_o,
    output logic [SQ_DEPTH-1:0]          sq_blocks_spec_o,
    output logic [SQ_DEPTH-1:0]          sq_unres_pa_o,
    output logic [SQ_DEPTH-1:0]          sq_live_pa_o,
    output logic [SQ_DEPTH*SQ_DEPTH-1:0] sq_age_col_flat_o,

    // Drain Head & Store Drain Outputs
    output sq_idx_t             sq_drain_head_o,
    output logic [SQ_DEPTH-1:0] sq_drain_head_oh_o,
    output logic                sq_hd_valid_o,
    output logic                sq_hd_committed_o,
    output logic                sq_hd_completed_o,
    output logic                sq_hd_drained_o,
    output logic                sq_hd_exc_pend_o,
    output logic                sq_hd_is_sc_o,
    output logic                sq_hd_is_amo_o,
    output logic                sq_hd_is_mmio_o,
    output logic                sq_hd_is_cbo_zero_o,
    output logic                sq_hd_is_cbo_mgmt_o,
    output logic                sq_hd_is_nc_o,
    output logic                sq_hd_pa_valid_o,
    output logic                sq_hd_pmp_done_o,
    output logic                sq_hd_data_valid_o,
    output logic                sq_hd_head_match_o,
    output logic [55:0]         sq_hd_pa_o,
    output logic [7:0]          sq_hd_mask_o,
    output mem_size_t           sq_hd_size_o,
    output uop_subop_t          sq_hd_sub_op_o,
    output preg_t               sq_hd_pnew_o,
    output rob_idx_t            sq_hd_rob_idx_o,
    output rob_epoch_t          sq_hd_rob_epoch_o,
    output logic                l1d_store_drain_valid_o,

    // LQ Mask / Disambiguation / MMIO / Retire Cross-Signals
    output logic [SQ_DEPTH-1:0] sq_dealloc_comb_o,
    output logic [SQ_DEPTH-1:0] lq0_initial_sq_mask_o,
    output logic [SQ_DEPTH-1:0] lq1_initial_sq_mask_o,
    output logic                agu_store_resolve_o,
    output rob_idx_t            agu_sq_rob_idx_o,
    output rob_epoch_t          agu_sq_rob_epoch_o,
    output logic                trt_sq_match_o,
    output logic                trt_store_resolve_o,
    output logic [7:0]          trt_sq_mask_o,
    output rob_idx_t            trt_sq_rob_idx_o,
    output rob_epoch_t          trt_sq_rob_epoch_o,
    output logic                mmio_sq_live_o,
    output logic                sq_head_uncomp_any_o,
    output logic                store0_retiring_o,
    output logic                store1_retiring_o,
    output logic [49:0]         retire0_sq_line_o,
    output logic [49:0]         retire1_sq_line_o,

    // Store Completion Candidate Outputs (to Dual-Completion Arbiter)
    output logic [SQ_DEPTH-1:0] cand_store_oh_o,
    output logic                has_store_o,
    output sq_idx_t             cand_store_o,
    output rob_idx_t            st_rob_idx_o,
    output rob_epoch_t          st_rob_epoch_o,
    output logic                store_is_exc_o,
    output logic [4:0]          store_exc_cause_o,
    output logic                st_is_sc_o,
    output logic                st_is_amo_o,
    output preg_t               store_preg_o,
    output logic [63:0]         store_data_o,
    output logic                store_sc_ok_o,
    output logic                agu_store_recover_squash_o,
    // Errata E3: Read-only debug-tap
    output logic                dbg_sq_wait_trans_any_o
);

    localparam logic [1:0] SC_ST_IDLE        = 2'd0;
    localparam logic [1:0] SC_ST_READY_COMP  = 2'd2;
    localparam logic [2:0] AMO_ST_READY_COMP = 3'd3;

    // -------------------------------------------------------------------------
    // Parallel Bit-Manipulation Helpers
    // -------------------------------------------------------------------------
    function automatic logic [15:0] rot_right16(input logic [15:0] v, input logic [3:0] sh);
        logic [15:0] s1, s2, s4;
        s1 = sh[0] ? {v[0],    v[15:1]}  : v;
        s2 = sh[1] ? {s1[1:0], s1[15:2]} : s1;
        s4 = sh[2] ? {s2[3:0], s2[15:4]} : s2;
        return sh[3] ? {s4[7:0], s4[15:8]} : s4;
    endfunction

    function automatic logic [15:0] rot_left16(input logic [15:0] v, input logic [3:0] sh);
        logic [15:0] s1, s2, s4;
        s1 = sh[0] ? {v[14:0],  v[15]}    : v;
        s2 = sh[1] ? {s1[13:0], s1[15:14]}: s1;
        s4 = sh[2] ? {s2[11:0], s2[15:12]}: s2;
        return sh[3] ? {s4[7:0], s4[15:8]} : s4;
    endfunction

    function automatic logic [15:0] lsb_onehot16(input logic [15:0] v);
        logic [15:0] p1, p2, p4, p8;
        p1 = v  | {v[14:0], 1'b0};
        p2 = p1 | {p1[13:0], 2'b0};
        p4 = p2 | {p2[11:0], 4'b0};
        p8 = p4 | {p4[7:0],  8'b0};
        return p8 & ~{p8[14:0], 1'b0};
    endfunction

    function automatic logic [3:0] oh16_to_idx(input logic [15:0] oh);
        return {
            |(oh & 16'hFF00),
            |(oh & 16'hF0F0),
            |(oh & 16'hCCCC),
            |(oh & 16'hAAAA)
        };
    endfunction

    function automatic logic [15:0] dec16(input logic [3:0] idx);
        logic [15:0] r;
        for (int i = 0; i < 16; i++) begin
            r[i] = (idx == 4'(i));
        end
        return r;
    endfunction

    function automatic logic [4:0] popcount16(input logic [15:0] v);
        logic [2:0] c0, c1, c2, c3;
        logic [3:0] s0, s1;
        c0 = {2'b0, v[0]}  + {2'b0, v[1]}  + {2'b0, v[2]}  + {2'b0, v[3]};
        c1 = {2'b0, v[4]}  + {2'b0, v[5]}  + {2'b0, v[6]}  + {2'b0, v[7]};
        c2 = {2'b0, v[8]}  + {2'b0, v[9]}  + {2'b0, v[10]} + {2'b0, v[11]};
        c3 = {2'b0, v[12]} + {2'b0, v[13]} + {2'b0, v[14]} + {2'b0, v[15]};
        s0 = {1'b0, c0} + {1'b0, c1};
        s1 = {1'b0, c2} + {1'b0, c3};
        return {1'b0, s0} + {1'b0, s1};
    endfunction

    // -------------------------------------------------------------------------
    // Store Queue Narrow Control/Tag/PA State (SQ_DEPTH = 16)
    // -------------------------------------------------------------------------
    logic [SQ_DEPTH-1:0] sq_valid_q;
    uop_subop_t          sq_sub_op_q     [SQ_DEPTH];
    mem_size_t           sq_size_q       [SQ_DEPTH];
    rob_idx_t            sq_rob_idx_q    [SQ_DEPTH];
    rob_epoch_t          sq_rob_epoch_q  [SQ_DEPTH];
    logic [55:0]         sq_pa_q         [SQ_DEPTH];
    logic [SQ_DEPTH-1:0] sq_pa_valid_q;
    logic [SQ_DEPTH-1:0] sq_wait_trans_q;
    assign dbg_sq_wait_trans_any_o = |(sq_valid_q & sq_wait_trans_q);
    logic [SQ_DEPTH-1:0] sq_data_valid_q;
    preg_t               sq_prs2_q       [SQ_DEPTH];
    logic [7:0]          sq_mask_q       [SQ_DEPTH];
    logic [SQ_DEPTH-1:0] sq_is_mmio_q;
    logic [SQ_DEPTH-1:0] sq_is_sc_q;
    logic [SQ_DEPTH-1:0] sq_is_amo_q;
    logic [SQ_DEPTH-1:0] sq_is_fence_q;
    logic [SQ_DEPTH-1:0] sq_is_cbo_zero_q;
    logic [SQ_DEPTH-1:0] sq_is_cbo_mgmt_q;
    logic [SQ_DEPTH-1:0] sq_is_nc_q;
    preg_t               sq_pnew_q       [SQ_DEPTH];
    logic [SQ_DEPTH-1:0] sq_sc_success_q;
    logic [SQ_DEPTH-1:0] sq_exc_pend_q;
    logic [4:0]          sq_exc_cause_q  [SQ_DEPTH];
    logic [SQ_DEPTH-1:0] sq_pmp_done_q;
    logic [SQ_DEPTH-1:0] sq_completed_q;
    logic [SQ_DEPTH-1:0] sq_committed_q;
    logic [SQ_DEPTH-1:0] sq_drained_q;
    logic [SQ_DEPTH-1:0] sq_is_fp_q;
    fpreg_t              sq_prs2_fp_q    [SQ_DEPTH];
    logic [SQ_DEPTH-1:0] sq_head_match_q;
    logic [SQ_DEPTH-1:0] sq_blocks_spec_q;
    logic [SQ_DEPTH-1:0] sq_unres_pa_q;
    logic [SQ_DEPTH-1:0] sq_live_pa_q;
    logic [SQ_DEPTH-1:0] sq_age_col_q    [SQ_DEPTH];

    sq_idx_t             sq_drain_head_q;
    logic [SQ_DEPTH-1:0] sq_drain_head_oh_q;
    sq_idx_t             sq_tail_q;

    // Pack pure registered outputs via genvar (zero sv2v $shiftx)
    genvar gp;
    generate
        for (gp = 0; gp < SQ_DEPTH; gp++) begin : gen_pack_sq
            assign sq_pa_word_flat_o[gp*53 +: 53]             = sq_pa_q[gp][55:3];
            assign sq_mask_flat_o[gp*8 +: 8]                  = sq_mask_q[gp];
            assign sq_size_flat_o[gp*2 +: 2]                  = sq_size_q[gp];
            assign sq_age_col_flat_o[gp*SQ_DEPTH +: SQ_DEPTH] = sq_age_col_q[gp];
        end
    endgenerate

    assign sq_valid_o         = sq_valid_q;
    assign sq_drained_o       = sq_drained_q;
    assign sq_pa_valid_o      = sq_pa_valid_q;
    assign sq_data_valid_o    = sq_data_valid_q;
    assign sq_is_sc_o         = sq_is_sc_q;
    assign sq_is_amo_o        = sq_is_amo_q;
    assign sq_is_fence_o      = sq_is_fence_q;
    assign sq_is_cbo_zero_o   = sq_is_cbo_zero_q;
    assign sq_is_cbo_mgmt_o   = sq_is_cbo_mgmt_q;
    assign sq_is_nc_o         = sq_is_nc_q;
    assign sq_completed_o     = sq_completed_q;
    assign sq_sc_success_o    = sq_sc_success_q;
    assign sq_blocks_spec_o   = sq_blocks_spec_q;
    assign sq_unres_pa_o      = sq_unres_pa_q;
    assign sq_live_pa_o       = sq_live_pa_q;
    assign sq_drain_head_o    = sq_drain_head_q;
    assign sq_drain_head_oh_o = sq_drain_head_oh_q;

    // Branch recovery squash mask
    logic [SQ_DEPTH-1:0] sq_recover_squash;
    always_comb begin
        for (int s = 0; s < SQ_DEPTH; s++) begin
            sq_recover_squash[s] = recover_valid_i && (rob_dist(sq_rob_idx_q[s], rob_head_i) > recover_dist_head_i);
        end
    end

    // -------------------------------------------------------------------------
    // Circular SQ Allocator & Empty Status
    // -------------------------------------------------------------------------
    logic [4:0]  sq_free_count;
    logic [3:0]  sq_slot0, sq_slot1;
    logic        sq_s0_found, sq_s1_found;
    logic [15:0] sq_free_rot, sq_s0_rot_oh, sq_s1_rot_oh, sq_s0_oh, sq_s1_oh;

    always_comb begin
        sq_free_count = popcount16(~sq_valid_q);
        sq_free_rot   = rot_right16(~sq_valid_q, sq_tail_q);
        sq_s0_rot_oh  = lsb_onehot16(sq_free_rot);
        sq_s1_rot_oh  = lsb_onehot16(sq_free_rot & ~sq_s0_rot_oh);
        sq_s0_oh      = rot_left16(sq_s0_rot_oh, sq_tail_q);
        sq_s1_oh      = rot_left16(sq_s1_rot_oh, sq_tail_q);
        sq_s0_found   = |sq_free_rot;
        sq_s1_found   = |(sq_free_rot & ~sq_s0_rot_oh);
        sq_slot0      = oh16_to_idx(sq_s0_oh);
        sq_slot1      = oh16_to_idx(sq_s1_oh);
    end

    assign sq_ready_o[0]    = (sq_free_count >= 5'd1) && !flush_valid_i;
    assign sq_ready_o[1]    = (sq_free_count >= 5'd2) && !flush_valid_i;
    assign alloc_sq_slot0_o = sq_slot0;
    assign alloc_sq_slot1_o = sq_slot1;
    assign sq_empty_o       = ((sq_valid_q & sq_committed_q) == 16'd0);

    wire uop0_is_store   = (uop0_class_i == UOP_STORE) || (uop0_class_i == UOP_AMO) || (uop0_class_i == UOP_FENCE);
    wire uop1_is_store   = (uop1_class_i == UOP_STORE) || (uop1_class_i == UOP_AMO) || (uop1_class_i == UOP_FENCE);
    wire uop0_v_store    = uop0_valid_i && uop0_is_store;
    wire sq_alloc0_fire  = uop0_v_store && rename_ack_i[0] && !flush_valid_i && !recover_valid_i && sq_s0_found;
    wire sq_alloc1_fire  = uop1_valid_i && uop1_is_store && rename_ack_i[1] && !flush_valid_i && !recover_valid_i &&
                           (uop0_v_store ? sq_s1_found : sq_s0_found);
    wire [3:0] sq_target_slot1 = uop0_v_store ? sq_slot1 : sq_slot0;

    assign sq_alloc0_fire_o  = sq_alloc0_fire;
    assign sq_alloc1_fire_o  = sq_alloc1_fire;
    assign sq_target_slot1_o = sq_target_slot1;

    // -------------------------------------------------------------------------
    // Drain-Head One-Hot AND-OR Mux & Store Drain Valid
    // -------------------------------------------------------------------------
    logic        sq_hd_valid, sq_hd_committed, sq_hd_completed, sq_hd_drained;
    logic        sq_hd_exc_pend, sq_hd_is_sc, sq_hd_sc_succ, sq_hd_is_amo;
    logic        sq_hd_is_fence, sq_hd_is_mmio, sq_hd_is_cbo_zero, sq_hd_is_cbo_mgmt, sq_hd_is_nc;
    logic        sq_hd_pa_valid, sq_hd_pmp_done, sq_hd_data_valid;
    logic        sq_hd_head_match;
    logic [55:0] sq_hd_pa;
    logic [7:0]  sq_hd_mask;
    mem_size_t   sq_hd_size;
    uop_subop_t  sq_hd_sub_op;
    preg_t       sq_hd_pnew;
    rob_idx_t    sq_hd_rob_idx;
    rob_epoch_t  sq_hd_rob_epoch;

    always_comb begin
        sq_hd_valid      = |(sq_drain_head_oh_q & sq_valid_q);
        sq_hd_committed  = |(sq_drain_head_oh_q & sq_committed_q);
        sq_hd_completed  = |(sq_drain_head_oh_q & sq_completed_q);
        sq_hd_drained    = |(sq_drain_head_oh_q & sq_drained_q);
        sq_hd_exc_pend   = |(sq_drain_head_oh_q & sq_exc_pend_q);
        sq_hd_is_sc      = |(sq_drain_head_oh_q & sq_is_sc_q);
        sq_hd_sc_succ    = |(sq_drain_head_oh_q & sq_sc_success_q);
        sq_hd_is_amo     = |(sq_drain_head_oh_q & sq_is_amo_q);
        sq_hd_is_fence    = |(sq_drain_head_oh_q & sq_is_fence_q);
        sq_hd_is_mmio     = |(sq_drain_head_oh_q & sq_is_mmio_q);
        sq_hd_is_cbo_zero = |(sq_drain_head_oh_q & sq_is_cbo_zero_q);
        sq_hd_is_cbo_mgmt = |(sq_drain_head_oh_q & sq_is_cbo_mgmt_q);
        sq_hd_is_nc       = |(sq_drain_head_oh_q & sq_is_nc_q);
        sq_hd_pa_valid    = |(sq_drain_head_oh_q & sq_pa_valid_q);
        sq_hd_pmp_done   = |(sq_drain_head_oh_q & sq_pmp_done_q);
        sq_hd_data_valid = |(sq_drain_head_oh_q & sq_data_valid_q);
        sq_hd_head_match = |(sq_drain_head_oh_q & sq_head_match_q);

        sq_hd_pa        = 56'd0;
        sq_hd_mask      = 8'd0;
        sq_hd_size      = MEM_SIZE_BYTE;
        sq_hd_sub_op    = uop_subop_t'(8'd0);
        sq_hd_pnew      = '0;
        sq_hd_rob_idx   = '0;
        sq_hd_rob_epoch = '0;
        for (int s = 0; s < SQ_DEPTH; s++) begin
            sq_hd_pa        = sq_hd_pa        | ({56{sq_drain_head_oh_q[s]}}          & sq_pa_q[s]);
            sq_hd_mask      = sq_hd_mask      | ({8{sq_drain_head_oh_q[s]}}           & sq_mask_q[s]);
            sq_hd_size      = mem_size_t'(sq_hd_size     | ({2{sq_drain_head_oh_q[s]}} & sq_size_q[s]));
            sq_hd_sub_op    = uop_subop_t'(sq_hd_sub_op  | ({8{sq_drain_head_oh_q[s]}} & sq_sub_op_q[s]));
            sq_hd_pnew      = sq_hd_pnew      | ({PRF_IDX_W{sq_drain_head_oh_q[s]}}   & sq_pnew_q[s]);
            sq_hd_rob_idx   = sq_hd_rob_idx   | ({ROB_IDX_W{sq_drain_head_oh_q[s]}}   & sq_rob_idx_q[s]);
            sq_hd_rob_epoch = sq_hd_rob_epoch | ({ROB_EPOCH_W{sq_drain_head_oh_q[s]}} & sq_rob_epoch_q[s]);
        end
    end

    wire sq_head_committed = sq_hd_valid && sq_hd_committed;
    wire l1d_store_drain_valid = sq_head_committed && !sq_hd_drained &&
                                 !sq_hd_is_fence && !sq_hd_is_mmio && !sq_hd_is_cbo_mgmt &&
                                 (!sq_hd_is_sc || sq_hd_sc_succ);

    assign sq_hd_valid_o           = sq_hd_valid;
    assign sq_hd_committed_o       = sq_hd_committed;
    assign sq_hd_completed_o       = sq_hd_completed;
    assign sq_hd_drained_o         = sq_hd_drained;
    assign sq_hd_exc_pend_o        = sq_hd_exc_pend;
    assign sq_hd_is_sc_o           = sq_hd_is_sc;
    assign sq_hd_is_amo_o          = sq_hd_is_amo;
    assign sq_hd_is_mmio_o         = sq_hd_is_mmio;
    assign sq_hd_is_cbo_zero_o     = sq_hd_is_cbo_zero;
    assign sq_hd_is_cbo_mgmt_o     = sq_hd_is_cbo_mgmt;
    assign sq_hd_is_nc_o           = sq_hd_is_nc;
    assign sq_hd_pa_valid_o        = sq_hd_pa_valid;
    assign sq_hd_pmp_done_o        = sq_hd_pmp_done;
    assign sq_hd_data_valid_o      = sq_hd_data_valid;
    assign sq_hd_head_match_o      = sq_hd_head_match;
    assign sq_hd_pa_o              = sq_hd_pa;
    assign sq_hd_mask_o            = sq_hd_mask;
    assign sq_hd_size_o            = sq_hd_size;
    assign sq_hd_sub_op_o          = sq_hd_sub_op;
    assign sq_hd_pnew_o            = sq_hd_pnew;
    assign sq_hd_rob_idx_o         = sq_hd_rob_idx;
    assign sq_hd_rob_epoch_o       = sq_hd_rob_epoch;
    assign l1d_store_drain_valid_o = l1d_store_drain_valid;

    // -------------------------------------------------------------------------
    // Deallocation, Surviving Mask & 1-Level Age-Matrix Recovered Tail
    // -------------------------------------------------------------------------
    wire sq_drain_dealloc_head =
        (sq_head_committed &&
         ((sq_hd_is_sc && !sq_hd_sc_succ) ||
          (sq_hd_is_fence && l1d_quiescent_i) ||
          (sq_hd_is_mmio && sq_hd_drained) ||
          (sq_hd_is_cbo_mgmt && sq_hd_drained) ||
          (sq_hd_is_nc && sq_hd_drained && nc_post_flush_done_i) ||
          (SMP_COHERENCE_EN && sq_hd_is_sc && !sq_hd_is_nc && sq_hd_drained))) ||
        (l1d_store_drain_valid && l1d_store_drain_done_i && !sq_hd_is_nc);

    logic [15:0] sq_dealloc_comb;
    always_comb begin
        sq_dealloc_comb = sq_drain_dealloc_head ? sq_drain_head_oh_q : 16'd0;
        for (int s = 0; s < SQ_DEPTH; s++) begin
            if (sq_valid_q[s] && !sq_committed_q[s] && sq_recover_squash[s]) begin
                sq_dealloc_comb[s] = 1'b1;
            end
            if (flush_valid_i && !sq_committed_q[s]) begin
                sq_dealloc_comb[s] = 1'b1;
            end
        end
    end

    assign sq_dealloc_comb_o     = sq_dealloc_comb;
    assign lq0_initial_sq_mask_o = sq_valid_q & ~(sq_drain_dealloc_head ? sq_drain_head_oh_q : 16'd0);
    assign lq1_initial_sq_mask_o = lq0_initial_sq_mask_o | (sq_alloc0_fire ? sq_s0_oh : 16'd0);

    wire sq_hd_dealloc = |(sq_drain_head_oh_q & sq_dealloc_comb);
    wire [3:0] next_drain_head =
        (flush_valid_i && (!sq_hd_valid || !sq_hd_committed)) ? 4'd0 :
        ((!sq_hd_valid && (sq_drain_head_q != sq_tail_q)) || sq_hd_dealloc) ? (sq_drain_head_q + 4'd1) : sq_drain_head_q;

    wire [15:0] sq_surviving_mask = sq_valid_q & ~sq_dealloc_comb;

    logic [3:0] recovered_sq_tail;
    always_comb begin
        logic [SQ_DEPTH-1:0] youngest_surv_oh;
        for (int s = 0; s < SQ_DEPTH; s++) begin
            logic [SQ_DEPTH-1:0] younger_than_s;
            for (int k = 0; k < SQ_DEPTH; k++) begin
                younger_than_s[k] = sq_age_col_q[k][s];
            end
            youngest_surv_oh[s] = sq_surviving_mask[s] && !(|(younger_than_s & sq_surviving_mask));
        end
        recovered_sq_tail = (|sq_surviving_mask) ? (oh16_to_idx(youngest_surv_oh) + 4'd1) : next_drain_head;
    end

    // -------------------------------------------------------------------------
    // In-Order Retirement Matching & ROB-Head Uncomp Telemetry
    // -------------------------------------------------------------------------
    logic [SQ_DEPTH-1:0] retire0_sq_oh, retire1_sq_oh;
    logic [3:0]          retire0_sq_slot, retire1_sq_slot;
    logic                retire0_sq_found, retire1_sq_found;
    logic [49:0]         retire0_sq_line, retire1_sq_line;
    logic                retire0_sq_normal, retire1_sq_normal;

    always_comb begin
        logic [SQ_DEPTH-1:0] r0_m, r1_m;
        for (int s = 0; s < SQ_DEPTH; s++) begin
            r0_m[s] = sq_valid_q[s] && !sq_committed_q[s] &&
                      (sq_rob_idx_q[s] == retire_rob_idx_i[0]) &&
                      (sq_rob_epoch_q[s] == retire_epoch_i[0]);
            r1_m[s] = sq_valid_q[s] && !sq_committed_q[s] &&
                      (sq_rob_idx_q[s] == retire_rob_idx_i[1]) &&
                      (sq_rob_epoch_q[s] == retire_epoch_i[1]);
        end
        retire0_sq_oh     = lsb_onehot16(r0_m);
        retire1_sq_oh     = lsb_onehot16(r1_m & ~retire0_sq_oh);
        retire0_sq_found  = |retire0_sq_oh;
        retire1_sq_found  = |retire1_sq_oh;
        retire0_sq_slot   = oh16_to_idx(retire0_sq_oh);
        retire1_sq_slot   = oh16_to_idx(retire1_sq_oh);

        retire0_sq_line   = '0;
        retire1_sq_line   = '0;
        retire0_sq_normal = |(retire0_sq_oh & ~sq_is_sc_q & ~sq_is_fence_q);
        retire1_sq_normal = |(retire1_sq_oh & ~sq_is_sc_q & ~sq_is_fence_q);
        for (int s = 0; s < SQ_DEPTH; s++) begin
            retire0_sq_line = retire0_sq_line | ({50{retire0_sq_oh[s]}} & sq_pa_q[s][55:6]);
            retire1_sq_line = retire1_sq_line | ({50{retire1_sq_oh[s]}} & sq_pa_q[s][55:6]);
        end
    end

    assign store0_retiring_o = retire_valid_i[0] && retire0_sq_found && retire0_sq_normal;
    assign store1_retiring_o = retire_valid_i[1] && retire1_sq_found && retire1_sq_normal;
    assign retire0_sq_line_o = retire0_sq_line;
    assign retire1_sq_line_o = retire1_sq_line;

    logic [SQ_DEPTH-1:0] sq_head_uncomp_vec;
    always_comb begin
        for (int s = 0; s < SQ_DEPTH; s++) begin
            sq_head_uncomp_vec[s] = sq_valid_q[s] && !sq_committed_q[s] && !sq_completed_q[s] &&
                                    (sq_rob_idx_q[s] == rob_head_i);
        end
    end
    assign sq_head_uncomp_any_o = |sq_head_uncomp_vec;

    // Cross-signals for AGU0 / TRT / MMIO
    wire trt_sq_match = trt_delivery_valid_i && trt_delivery_is_store_i && !trt_is_squashed_i &&
                        sq_valid_q[trt_delivery_q_idx_i] && !sq_committed_q[trt_delivery_q_idx_i] &&
                        sq_wait_trans_q[trt_delivery_q_idx_i] &&
                        (sq_rob_idx_q[trt_delivery_q_idx_i] == trt_delivery_rob_idx_i) &&
                        (sq_rob_epoch_q[trt_delivery_q_idx_i] == trt_delivery_rob_epoch_i);
    wire agu_store_squashed = flush_valid_i || sq_recover_squash[agu_sq_idx_i];
    assign agu_store_recover_squash_o = sq_recover_squash[agu_sq_idx_i];

    assign agu_store_resolve_o = agu_valid_i && !agu_store_squashed && agu_is_store_i &&
                                 !sq_is_fence_q[agu_sq_idx_i] && !sq_is_cbo_mgmt_q[agu_sq_idx_i] &&
                                 !agu_align_fault_i && dtlb_hit_i && !dtlb_page_fault_i && !dtlb_access_fault_i &&
                                 !((sq_is_amo_q[agu_sq_idx_i] || sq_is_cbo_zero_q[agu_sq_idx_i] || sq_is_sc_q[agu_sq_idx_i]) && !agu0_is_dram_i);
    assign agu_sq_rob_idx_o    = sq_rob_idx_q[agu_sq_idx_i];
    assign agu_sq_rob_epoch_o  = sq_rob_epoch_q[agu_sq_idx_i];

    assign trt_sq_match_o      = trt_sq_match;
    assign trt_store_resolve_o = trt_sq_match && !sq_is_fence_q[trt_delivery_q_idx_i] && !sq_is_cbo_mgmt_q[trt_delivery_q_idx_i] &&
                                 !trt_delivery_page_fault_i && !trt_delivery_access_fault_i &&
                                 !((sq_is_amo_q[trt_delivery_q_idx_i] || sq_is_cbo_zero_q[trt_delivery_q_idx_i] || sq_is_sc_q[trt_delivery_q_idx_i]) && !trt_sq_is_dram_i);
    assign trt_sq_mask_o       = sq_mask_q[trt_delivery_q_idx_i];
    assign trt_sq_rob_idx_o    = sq_rob_idx_q[trt_delivery_q_idx_i];
    assign trt_sq_rob_epoch_o  = sq_rob_epoch_q[trt_delivery_q_idx_i];

    assign mmio_sq_live_o = sq_valid_q[mmio_sq_idx_i] && !sq_committed_q[mmio_sq_idx_i] &&
                            sq_is_mmio_q[mmio_sq_idx_i] &&
                            (sq_rob_idx_q[mmio_sq_idx_i] == mmio_rob_idx_i) &&
                            (sq_rob_epoch_q[mmio_sq_idx_i] == mmio_rob_epoch_i);

    // -------------------------------------------------------------------------
    // Oldest Ready Uncommitted Store Completion Arbiter (1-Level Age Matrix)
    // -------------------------------------------------------------------------
    logic [SQ_DEPTH-1:0] sq_ready_comp_vec;
    logic [SQ_DEPTH-1:0] sq_comp_exc_vec;
    logic [SQ_DEPTH-1:0] cand_store_oh;
    logic                has_store;
    sq_idx_t             cand_store;
    rob_idx_t            st_rob_idx;
    rob_epoch_t          st_rob_epoch;
    logic                store_is_exc;
    logic [4:0]          store_exc_cause;
    logic                st_is_sc, st_is_amo;
    preg_t               st_pnew_raw;
    logic [55:0]         st_pa_raw;
    mem_size_t           st_size_raw;
    preg_t               store_preg;
    logic [63:0]         store_data;
    logic                store_sc_ok;

    always_comb begin
        for (int s = 0; s < SQ_DEPTH; s++) begin
            logic s_at_drain, s_at_rob_hd;
            logic s_exc_ok, s_norm_base, s_fence_ok, s_sc_ok_gate, s_amo_ok, s_nc_ok;
            s_at_drain   = sq_drain_head_oh_q[s];
            s_at_rob_hd  = sq_head_match_q[s];
            s_exc_ok     = sq_valid_q[s] && !sq_committed_q[s] && sq_exc_pend_q[s] && !sq_completed_q[s];
            s_norm_base  = sq_valid_q[s] && !sq_committed_q[s] && sq_pa_valid_q[s] && sq_pmp_done_q[s] &&
                           sq_data_valid_q[s] && !sq_exc_pend_q[s] && !sq_completed_q[s] &&
                           !sq_is_mmio_q[s] && !sq_is_cbo_mgmt_q[s];
            s_fence_ok   = !sq_is_fence_q[s] || (s_at_drain && l1d_quiescent_i);
            s_sc_ok_gate = !sq_is_sc_q[s] || (!SMP_COHERENCE_EN ? s_at_rob_hd :
                           (s_at_drain && s_at_rob_hd &&
                            ((sc_state_i == SC_ST_READY_COMP) || ((sc_state_i == SC_ST_IDLE) && !sc_local_res_ok_i))));
            s_amo_ok     = !sq_is_amo_q[s] || (s_at_drain && s_at_rob_hd && (amo_state_i == AMO_ST_READY_COMP));
            s_nc_ok      = !sq_is_nc_q[s]  || (s_at_drain && s_at_rob_hd);

            sq_comp_exc_vec[s]   = s_exc_ok;
            sq_ready_comp_vec[s] = s_exc_ok || (s_norm_base && s_fence_ok && s_sc_ok_gate && s_amo_ok && s_nc_ok);
        end

        for (int s = 0; s < SQ_DEPTH; s++) begin
            cand_store_oh[s] = sq_ready_comp_vec[s] && !(|(sq_age_col_q[s] & sq_ready_comp_vec));
        end
        has_store  = |sq_ready_comp_vec;
        cand_store = oh16_to_idx(cand_store_oh);

        store_is_exc = |(cand_store_oh & sq_comp_exc_vec);
        st_is_sc     = |(cand_store_oh & sq_is_sc_q);
        st_is_amo    = |(cand_store_oh & sq_is_amo_q);
        st_rob_idx = '0; st_rob_epoch = '0; store_exc_cause = 5'd0;
        st_pnew_raw = '0; st_pa_raw = '0; st_size_raw = MEM_SIZE_BYTE;

        for (int s = 0; s < SQ_DEPTH; s++) begin
            st_rob_idx      = st_rob_idx      | ({ROB_IDX_W{cand_store_oh[s]}}   & sq_rob_idx_q[s]);
            st_rob_epoch    = st_rob_epoch    | ({ROB_EPOCH_W{cand_store_oh[s]}} & sq_rob_epoch_q[s]);
            store_exc_cause = store_exc_cause | ({5{cand_store_oh[s] & sq_comp_exc_vec[s]}} & sq_exc_cause_q[s]);
            st_pnew_raw     = st_pnew_raw     | ({PRF_IDX_W{cand_store_oh[s]}}   & sq_pnew_q[s]);
            st_pa_raw       = st_pa_raw       | ({56{cand_store_oh[s]}}          & sq_pa_q[s]);
            st_size_raw     = mem_size_t'(st_size_raw | ({2{cand_store_oh[s]}}   & sq_size_q[s]));
        end

        store_sc_ok = 1'b0;
        if (!store_is_exc && st_is_sc) begin
            store_sc_ok = SMP_COHERENCE_EN ? ((sc_state_i == SC_ST_READY_COMP) && sc_acq_ok_i) :
                          (res_valid_i && (res_pa_i == st_pa_raw) && (res_size_i == st_size_raw));
        end

        if (store_is_exc) begin
            store_preg = preg_t'(0);
            store_data = 64'd0;
        end else if (st_is_sc) begin
            store_preg = st_pnew_raw;
            store_data = store_sc_ok ? 64'd0 : 64'd1;
        end else if (st_is_amo) begin
            store_preg = st_pnew_raw;
            store_data = amo_old_val_i;
        end else begin
            store_preg = preg_t'(0);
            store_data = 64'd0;
        end
    end

    assign cand_store_oh_o   = cand_store_oh;
    assign has_store_o       = has_store;
    assign cand_store_o      = cand_store;
    assign st_rob_idx_o      = st_rob_idx;
    assign st_rob_epoch_o    = st_rob_epoch;
    assign store_is_exc_o    = store_is_exc;
    assign store_exc_cause_o = store_exc_cause;
    assign st_is_sc_o        = st_is_sc;
    assign st_is_amo_o       = st_is_amo;
    assign store_preg_o      = store_preg;
    assign store_data_o      = store_data;
    assign store_sc_ok_o     = store_sc_ok;

    // -------------------------------------------------------------------------
    // WB Snoop Capture Decoder & Dispatch Store Data Pre-Mux
    // (Isolated always_comb block prevents false Verilator UNOPTFLAT with cand_store)
    // -------------------------------------------------------------------------
    logic [SQ_DEPTH-1:0]   sq_snoop_we;
    logic [SQ_DEPTH*3-1:0] sq_snoop_sel_flat;
    logic                  sq_alloc0_dv, sq_alloc1_dv;
    logic [63:0]           sq_alloc0_data, sq_alloc1_data;

    always_comb begin
        sq_snoop_we       = '0;
        sq_snoop_sel_flat = '0;
        for (int s = 0; s < SQ_DEPTH; s++) begin
            logic [2:0] sel_s;
            sel_s = 3'd0;
            if (sq_valid_q[s] && !sq_data_valid_q[s]) begin
                if (sq_is_fp_q[s]) begin
                    if (wb0_fp_valid_i && (wb0_fp_paddr_i == sq_prs2_fp_q[s])) begin
                        sq_snoop_we[s] = 1'b1; sel_s = 3'd4;
                    end else if (p2_fp_wb_fire_i && (p2_comp_prd_fp_i == sq_prs2_fp_q[s])) begin
                        sq_snoop_we[s] = 1'b1; sel_s = 3'd5;
                    end else if (p3_fp_wb_fire_i && (p3_comp_prd_fp_i == sq_prs2_fp_q[s])) begin
                        sq_snoop_we[s] = 1'b1; sel_s = 3'd6;
                    end
                end else begin
                    if (wb0_valid_i && wb0_comp_ack_i && (wb0_pnew_i == sq_prs2_q[s]) && (wb0_pnew_i != preg_t'(0))) begin
                        sq_snoop_we[s] = 1'b1; sel_s = 3'd0;
                    end else if (wb1_valid_i && wb1_comp_ack_i && (wb1_pnew_i == sq_prs2_q[s]) && (wb1_pnew_i != preg_t'(0))) begin
                        sq_snoop_we[s] = 1'b1; sel_s = 3'd1;
                    end else if (wb2_valid_i && wb2_comp_ack_i && !wb2_comp_exception_i && (wb2_pnew_i == sq_prs2_q[s]) && (wb2_pnew_i != preg_t'(0))) begin
                        sq_snoop_we[s] = 1'b1; sel_s = 3'd2;
                    end else if (wb3_valid_i && wb3_comp_ack_i && !wb3_comp_exception_i && (wb3_pnew_i == sq_prs2_q[s]) && (wb3_pnew_i != preg_t'(0))) begin
                        sq_snoop_we[s] = 1'b1; sel_s = 3'd3;
                    end
                end
            end
            sq_snoop_sel_flat[s*3 +: 3] = sel_s;
        end

        sq_alloc0_dv   = 1'b0;
        sq_alloc0_data = 64'd0;
        if ((uop0_class_i == UOP_FENCE) || (uop0_subop_i == MEM_CBO_ZERO) ||
            (uop0_subop_i == MEM_CBO_CLEAN) || (uop0_subop_i == MEM_CBO_FLUSH) || (uop0_subop_i == MEM_CBO_INVAL)) begin
            sq_alloc0_dv   = 1'b1;
            sq_alloc0_data = 64'd0;
        end else if (uop0_is_fp_i) begin
            if (uop0_prs2_fp_ready_i) begin
                sq_alloc0_dv = 1'b1; sq_alloc0_data = fprf_r3_data_i;
            end else if (wb0_fp_valid_i && (wb0_fp_paddr_i == uop0_prs2_fp_i)) begin
                sq_alloc0_dv = 1'b1; sq_alloc0_data = wb0_fp_data_i;
            end else if (p2_fp_wb_fire_i && (p2_comp_prd_fp_i == uop0_prs2_fp_i)) begin
                sq_alloc0_dv = 1'b1; sq_alloc0_data = p2_comp_data_i;
            end else if (p3_fp_wb_fire_i && (p3_comp_prd_fp_i == uop0_prs2_fp_i)) begin
                sq_alloc0_dv = 1'b1; sq_alloc0_data = p3_comp_data_i;
            end
        end else begin
            if (uop0_prs2_ready_i) begin
                sq_alloc0_dv = 1'b1; sq_alloc0_data = prf_r5_data_i;
            end else if (wb0_valid_i && wb0_comp_ack_i && (wb0_pnew_i == uop0_prs2_i) && (wb0_pnew_i != preg_t'(0))) begin
                sq_alloc0_dv = 1'b1; sq_alloc0_data = wb0_data_i;
            end else if (wb1_valid_i && wb1_comp_ack_i && (wb1_pnew_i == uop0_prs2_i) && (wb1_pnew_i != preg_t'(0))) begin
                sq_alloc0_dv = 1'b1; sq_alloc0_data = wb1_data_i;
            end else if (wb2_valid_i && wb2_comp_ack_i && !wb2_comp_exception_i && (wb2_pnew_i == uop0_prs2_i) && (wb2_pnew_i != preg_t'(0))) begin
                sq_alloc0_dv = 1'b1; sq_alloc0_data = wb2_data_i;
            end else if (wb3_valid_i && wb3_comp_ack_i && !wb3_comp_exception_i && (wb3_pnew_i == uop0_prs2_i) && (wb3_pnew_i != preg_t'(0))) begin
                sq_alloc0_dv = 1'b1; sq_alloc0_data = wb3_data_i;
            end
        end

        sq_alloc1_dv   = 1'b0;
        sq_alloc1_data = 64'd0;
        if ((uop1_class_i == UOP_FENCE) || (uop1_subop_i == MEM_CBO_ZERO) ||
            (uop1_subop_i == MEM_CBO_CLEAN) || (uop1_subop_i == MEM_CBO_FLUSH) || (uop1_subop_i == MEM_CBO_INVAL)) begin
            sq_alloc1_dv   = 1'b1;
            sq_alloc1_data = 64'd0;
        end else if (uop1_is_fp_i) begin
            if (uop1_prs2_fp_ready_i) begin
                sq_alloc1_dv = 1'b1; sq_alloc1_data = fprf_r3_data_i;
            end else if (wb0_fp_valid_i && (wb0_fp_paddr_i == uop1_prs2_fp_i)) begin
                sq_alloc1_dv = 1'b1; sq_alloc1_data = wb0_fp_data_i;
            end else if (p2_fp_wb_fire_i && (p2_comp_prd_fp_i == uop1_prs2_fp_i)) begin
                sq_alloc1_dv = 1'b1; sq_alloc1_data = p2_comp_data_i;
            end else if (p3_fp_wb_fire_i && (p3_comp_prd_fp_i == uop1_prs2_fp_i)) begin
                sq_alloc1_dv = 1'b1; sq_alloc1_data = p3_comp_data_i;
            end
        end else begin
            if (uop1_prs2_ready_i) begin
                sq_alloc1_dv = 1'b1; sq_alloc1_data = prf_r5_data_i;
            end else if (wb0_valid_i && wb0_comp_ack_i && (wb0_pnew_i == uop1_prs2_i) && (wb0_pnew_i != preg_t'(0))) begin
                sq_alloc1_dv = 1'b1; sq_alloc1_data = wb0_data_i;
            end else if (wb1_valid_i && wb1_comp_ack_i && (wb1_pnew_i == uop1_prs2_i) && (wb1_pnew_i != preg_t'(0))) begin
                sq_alloc1_dv = 1'b1; sq_alloc1_data = wb1_data_i;
            end else if (wb2_valid_i && wb2_comp_ack_i && !wb2_comp_exception_i && (wb2_pnew_i == uop1_prs2_i) && (wb2_pnew_i != preg_t'(0))) begin
                sq_alloc1_dv = 1'b1; sq_alloc1_data = wb2_data_i;
            end else if (wb3_valid_i && wb3_comp_ack_i && !wb3_comp_exception_i && (wb3_pnew_i == uop1_prs2_i) && (wb3_pnew_i != preg_t'(0))) begin
                sq_alloc1_dv = 1'b1; sq_alloc1_data = wb3_data_i;
            end
        end
    end

    assign sq_snoop_we_o       = sq_snoop_we;
    assign sq_snoop_sel_flat_o = sq_snoop_sel_flat;
    assign sq_alloc0_dv_o      = sq_alloc0_dv;
    assign sq_alloc0_data_o    = sq_alloc0_data;
    assign sq_alloc1_dv_o      = sq_alloc1_dv;
    assign sq_alloc1_data_o    = sq_alloc1_data;

    // -------------------------------------------------------------------------
    // Per-Slot Generate Sequential Updates + Drain Head & Tail Pointers
    // -------------------------------------------------------------------------
    wire sq_drain_skip_empty = !(flush_valid_i && (!sq_hd_valid || !sq_hd_committed)) &&
                               !sq_hd_valid && (sq_drain_head_q != sq_tail_q);
    wire sq_drain_pop_sc_fail = !(flush_valid_i && (!sq_hd_valid || !sq_hd_committed)) && !sq_drain_skip_empty &&
                                sq_head_committed && sq_hd_is_sc && !sq_hd_sc_succ;
    wire sq_drain_pop_sc_coh  = !(flush_valid_i && (!sq_hd_valid || !sq_hd_committed)) && !sq_drain_skip_empty &&
                                !sq_drain_pop_sc_fail &&
                                SMP_COHERENCE_EN && sq_head_committed && sq_hd_is_sc && !sq_hd_is_nc && sq_hd_drained;
    wire sq_drain_pop_fence   = !(flush_valid_i && (!sq_hd_valid || !sq_hd_committed)) && !sq_drain_skip_empty &&
                                !sq_drain_pop_sc_fail && !sq_drain_pop_sc_coh &&
                                sq_head_committed && sq_hd_is_fence && l1d_quiescent_i;
    wire sq_drain_pop_mmio    = !(flush_valid_i && (!sq_hd_valid || !sq_hd_committed)) && !sq_drain_skip_empty &&
                                !sq_drain_pop_sc_fail && !sq_drain_pop_sc_coh && !(sq_head_committed && sq_hd_is_fence) &&
                                sq_head_committed && (sq_hd_is_mmio || sq_hd_is_cbo_mgmt) && sq_hd_drained;
    wire sq_drain_pop_nc      = !(flush_valid_i && (!sq_hd_valid || !sq_hd_committed)) && !sq_drain_skip_empty &&
                                !sq_drain_pop_sc_fail && !sq_drain_pop_sc_coh && !(sq_head_committed && sq_hd_is_fence) &&
                                !sq_drain_pop_mmio &&
                                sq_head_committed && sq_hd_is_nc && sq_hd_drained && nc_post_flush_done_i;
    wire sq_drain_mark_nc_l1d = !(flush_valid_i && (!sq_hd_valid || !sq_hd_committed)) && !sq_drain_skip_empty &&
                                !sq_drain_pop_sc_fail && !sq_drain_pop_sc_coh && !(sq_head_committed && sq_hd_is_fence) &&
                                !sq_drain_pop_mmio && !sq_drain_pop_nc &&
                                l1d_store_drain_valid && l1d_store_drain_done_i && sq_hd_is_nc;
    wire sq_drain_pop_l1d     = !(flush_valid_i && (!sq_hd_valid || !sq_hd_committed)) && !sq_drain_skip_empty &&
                                !sq_drain_pop_sc_fail && !sq_drain_pop_sc_coh && !(sq_head_committed && sq_hd_is_fence) &&
                                !sq_drain_pop_mmio && !sq_drain_pop_nc &&
                                l1d_store_drain_valid && l1d_store_drain_done_i && !sq_hd_is_nc;

    // Pre-decoded 16-bit one-hot SQ event vectors (decoded ONCE instead of 16x -> cuts Yosys runtime!)
    wire [SQ_DEPTH-1:0] sq_alloc0_oh    = sq_alloc0_fire ? sq_s0_oh : 16'd0;
    wire [SQ_DEPTH-1:0] sq_alloc1_oh    = sq_alloc1_fire ? (uop0_v_store ? sq_s1_oh : sq_s0_oh) : 16'd0;
    wire [SQ_DEPTH-1:0] sq_alloc_any_oh = sq_alloc0_oh | sq_alloc1_oh;
    wire [SQ_DEPTH-1:0] sq_agu_oh       = (agu_valid_i && !flush_valid_i && agu_is_store_i) ? dec16(agu_sq_idx_i) : 16'd0;
    wire [SQ_DEPTH-1:0] sq_trt_oh       = trt_sq_match      ? dec16(trt_delivery_q_idx_i) : 16'd0;
    wire [SQ_DEPTH-1:0] sq_p2_comp_oh   = p2_comp_fire_sq_i ? dec16(p2_cleared_sq_idx_i)  : 16'd0;
    wire [SQ_DEPTH-1:0] sq_mmio_comp_oh = mmio_comp_store_i ? dec16(mmio_sq_idx_i)        : 16'd0;
    wire [SQ_DEPTH-1:0] sq_cbo_comp_oh  = cbo_comp_store_i  ? dec16(cbo_sq_idx_i)         : 16'd0;
    wire [SQ_DEPTH-1:0] sq_retire_oh    = (retire_valid_i[0] ? retire0_sq_oh : 16'd0) |
                                          (retire_valid_i[1] ? retire1_sq_oh : 16'd0);
    wire sq_drain_pop_v_and_dr = sq_drain_pop_sc_fail || sq_drain_pop_fence || sq_drain_pop_l1d;
    wire sq_drain_pop_v_only   = sq_drain_pop_sc_coh  || sq_drain_pop_mmio  || sq_drain_pop_nc;
    wire sq_drain_pop_any      = sq_drain_pop_v_and_dr || sq_drain_pop_v_only;

    wire uop0_is_cbo_mgmt = (uop0_subop_i == MEM_CBO_CLEAN) || (uop0_subop_i == MEM_CBO_FLUSH) || (uop0_subop_i == MEM_CBO_INVAL);
    wire uop1_is_cbo_mgmt = (uop1_subop_i == MEM_CBO_CLEAN) || (uop1_subop_i == MEM_CBO_FLUSH) || (uop1_subop_i == MEM_CBO_INVAL);

    genvar s;
    generate
        for (s = 0; s < SQ_DEPTH; s++) begin : gen_sq_ctrl
            // Un-reset 56-bit SQ PA array (strictly qualified by synchronously-reset sq_pa_valid_q[s])
            always_ff @(posedge clk_i) begin
                if ((sq_alloc1_oh[s] && (uop1_class_i == UOP_FENCE)) ||
                    (sq_alloc0_oh[s] && (uop0_class_i == UOP_FENCE))) begin
                    sq_pa_q[s] <= 56'd0;
                end else if (sq_trt_oh[s]) begin
                    sq_pa_q[s] <= trt_sq_full_pa_i;
                end else if (sq_agu_oh[s] && !agu_align_fault_i && dtlb_hit_i) begin
                    sq_pa_q[s] <= dtlb_pa_i;
                end
            end

            // Un-reset allocation-only static SQ metadata (strictly qualified by synchronously-reset sq_valid_q[s])
            always_ff @(posedge clk_i) begin
                if (sq_alloc1_oh[s]) begin
                    sq_sub_op_q[s]    <= uop1_subop_i;
                    sq_size_q[s]      <= uop1_size_i;
                    sq_rob_idx_q[s]   <= uop1_rob_idx_i;
                    sq_rob_epoch_q[s] <= uop1_rob_epoch_i;
                    sq_prs2_q[s]      <= uop1_prs2_i;
                    sq_pnew_q[s]      <= uop1_pnew_i;
                    sq_is_sc_q[s]       <= (uop1_subop_i == MEM_SC_W) || (uop1_subop_i == MEM_SC_D);
                    sq_is_amo_q[s]      <= (uop1_class_i == UOP_AMO);
                    sq_is_fence_q[s]    <= (uop1_class_i == UOP_FENCE);
                    sq_is_cbo_zero_q[s] <= (uop1_subop_i == MEM_CBO_ZERO);
                    sq_is_cbo_mgmt_q[s] <= uop1_is_cbo_mgmt;
                    sq_is_fp_q[s]       <= (uop1_class_i != UOP_FENCE) && uop1_is_fp_i;
                    sq_prs2_fp_q[s]     <= ((uop1_class_i != UOP_FENCE) && uop1_is_fp_i) ? uop1_prs2_fp_i : 6'd0;
                end else if (sq_alloc0_oh[s]) begin
                    sq_sub_op_q[s]      <= uop0_subop_i;
                    sq_size_q[s]        <= uop0_size_i;
                    sq_rob_idx_q[s]     <= uop0_rob_idx_i;
                    sq_rob_epoch_q[s]   <= uop0_rob_epoch_i;
                    sq_prs2_q[s]        <= uop0_prs2_i;
                    sq_pnew_q[s]        <= uop0_pnew_i;
                    sq_is_sc_q[s]       <= (uop0_subop_i == MEM_SC_W) || (uop0_subop_i == MEM_SC_D);
                    sq_is_amo_q[s]      <= (uop0_class_i == UOP_AMO);
                    sq_is_fence_q[s]    <= (uop0_class_i == UOP_FENCE);
                    sq_is_cbo_zero_q[s] <= (uop0_subop_i == MEM_CBO_ZERO);
                    sq_is_cbo_mgmt_q[s] <= uop0_is_cbo_mgmt;
                    sq_is_fp_q[s]       <= (uop0_class_i != UOP_FENCE) && uop0_is_fp_i;
                    sq_prs2_fp_q[s]     <= ((uop0_class_i != UOP_FENCE) && uop0_is_fp_i) ? uop0_prs2_fp_i : 6'd0;
                end
            end

            // Dedicated minimal-mux sequential block for 16-bit SQ age matrix
            always_ff @(posedge clk_i) begin
                if (rst_i) begin
                    sq_age_col_q[s] <= 16'd0;
                end else if (sq_alloc1_oh[s]) begin
                    sq_age_col_q[s] <= sq_surviving_mask | (sq_alloc0_fire ? sq_s0_oh : 16'd0);
                end else if (sq_alloc0_oh[s]) begin
                    sq_age_col_q[s] <= sq_surviving_mask;
                end else begin
                    sq_age_col_q[s] <= sq_age_col_q[s] & sq_surviving_mask;
                end
            end

            // Unified single-definition flat bitwise next-state wires (zero duplicate PROC_MUX!)
            wire s_kill_uncomm = !sq_committed_q[s] && ((sq_valid_q[s] && sq_recover_squash[s]) || flush_valid_i);
            wire s_drain_pop   = sq_drain_head_oh_q[s] && sq_drain_pop_any;
            wire s_v_n  = sq_alloc_any_oh[s] || (sq_valid_q[s] && !s_drain_pop && !s_kill_uncomm);
            wire s_pv_n = sq_alloc1_oh[s] ? (uop1_class_i == UOP_FENCE) :
                          (sq_alloc0_oh[s] ? (uop0_class_i == UOP_FENCE) :
                           (sq_pa_valid_q[s] || sq_trt_oh[s] || (sq_agu_oh[s] && (agu_align_fault_i || dtlb_hit_i))));
            wire s_dr_n = sq_mmio_comp_oh[s] || sq_cbo_comp_oh[s] ||
                          (!sq_alloc_any_oh[s] && (sq_drained_q[s] ||
                           (sq_drain_head_oh_q[s] && (sc_drain_mark_head_i || sq_drain_mark_nc_l1d || sq_drain_pop_v_and_dr))));
            wire s_cp_n = sq_mmio_comp_oh[s] || sq_cbo_comp_oh[s] ||
                          (!sq_alloc_any_oh[s] && (sq_completed_q[s] || sq_p2_comp_oh[s]));
            wire s_fn_n = sq_alloc1_oh[s] ? (uop1_class_i == UOP_FENCE) :
                          (sq_alloc0_oh[s] ? (uop0_class_i == UOP_FENCE) : sq_is_fence_q[s]);
            wire s_am_n = sq_alloc1_oh[s] ? (uop1_class_i == UOP_AMO) :
                          (sq_alloc0_oh[s] ? (uop0_class_i == UOP_AMO) : sq_is_amo_q[s]);
            wire s_cz_n = sq_alloc1_oh[s] ? (uop1_subop_i == MEM_CBO_ZERO) :
                          (sq_alloc0_oh[s] ? (uop0_subop_i == MEM_CBO_ZERO) : sq_is_cbo_zero_q[s]);
            wire s_cm_n = sq_alloc1_oh[s] ? uop1_is_cbo_mgmt :
                          (sq_alloc0_oh[s] ? uop0_is_cbo_mgmt : sq_is_cbo_mgmt_q[s]);

            wire s_agu_hit     = sq_agu_oh[s] && !agu_align_fault_i && dtlb_hit_i;
            wire s_nc_n        = sq_alloc_any_oh[s] ? 1'b0 :
                                 (sq_trt_oh[s] ? (!sq_is_fence_q[s] && !sq_is_cbo_zero_q[s] && !sq_is_cbo_mgmt_q[s] &&
                                                  trt_sq_is_dram_i && (trt_delivery_pbmt_i != 2'b00)) :
                                  (s_agu_hit   ? (!sq_is_fence_q[s] && !sq_is_cbo_zero_q[s] && !sq_is_cbo_mgmt_q[s] &&
                                                  agu0_is_dram_i && (dtlb_pbmt_i != 2'b00)) : sq_is_nc_q[s]));
            wire s_agu_dtlb_ex = s_agu_hit && !sq_is_fence_q[s] &&
                                 (dtlb_page_fault_i || dtlb_access_fault_i ||
                                  ((sq_is_amo_q[s] || sq_is_cbo_zero_q[s] || sq_is_sc_q[s]) && !agu0_is_dram_i) ||
                                  (sq_is_cbo_mgmt_q[s] && !agu0_is_cbo_valid_pa_i));
            wire s_trt_ex      = sq_trt_oh[s] && !sq_is_fence_q[s] &&
                                 (trt_delivery_page_fault_i || trt_delivery_access_fault_i ||
                                  ((sq_is_amo_q[s] || sq_is_cbo_zero_q[s] || sq_is_sc_q[s]) && !trt_sq_is_dram_i) ||
                                  (sq_is_cbo_mgmt_q[s] && !trt_sq_is_cbo_valid_pa_i));

            always_ff @(posedge clk_i) begin
                if (rst_i) begin
                    sq_valid_q[s]      <= 1'b0;
                    sq_pa_valid_q[s]   <= 1'b0;
                    sq_wait_trans_q[s] <= 1'b0;
                    sq_data_valid_q[s] <= 1'b0;
                    sq_mask_q[s]       <= 8'd0;
                    sq_is_mmio_q[s]    <= 1'b0;
                    sq_is_nc_q[s]      <= 1'b0;
                    sq_sc_success_q[s] <= 1'b0;
                    sq_exc_pend_q[s]   <= 1'b0;
                    sq_exc_cause_q[s]  <= 5'd0;
                    sq_pmp_done_q[s]   <= 1'b0;
                    sq_completed_q[s]  <= 1'b0;
                    sq_committed_q[s]  <= 1'b0;
                    sq_drained_q[s]    <= 1'b0;
                    sq_head_match_q[s] <= 1'b0;
                    sq_blocks_spec_q[s]<= 1'b0;
                    sq_unres_pa_q[s]   <= 1'b0;
                    sq_live_pa_q[s]    <= 1'b0;
                end else begin
                    sq_valid_q[s]      <= s_v_n;
                    sq_pa_valid_q[s]   <= s_pv_n;
                    sq_drained_q[s]    <= s_dr_n;
                    sq_completed_q[s]  <= s_cp_n;
                    sq_is_nc_q[s]      <= s_nc_n;
                    sq_blocks_spec_q[s]<= s_v_n && !s_dr_n && (s_fn_n || s_cz_n || s_cm_n || (s_am_n && !s_cp_n));
                    sq_unres_pa_q[s]   <= s_v_n && !s_dr_n && !s_fn_n && !s_am_n && !s_cz_n && !s_cm_n && !s_pv_n;
                    sq_live_pa_q[s]    <= s_v_n && !s_dr_n && s_pv_n;
                    sq_head_match_q[s] <= !sq_alloc_any_oh[s] && sq_surviving_mask[s] && !sq_committed_q[s] && !sq_completed_q[s] &&
                                          (sq_is_sc_q[s] || sq_is_amo_q[s] || sq_is_cbo_mgmt_q[s] || sq_is_nc_q[s]) &&
                                          (sq_rob_idx_q[s] == rob_head_i);
                    sq_committed_q[s]  <= !sq_alloc_any_oh[s] && (sq_committed_q[s] || sq_retire_oh[s]);
                    sq_wait_trans_q[s] <= !sq_alloc_any_oh[s] && !sq_trt_oh[s] &&
                                          (sq_wait_trans_q[s] || (sq_agu_oh[s] && !agu_align_fault_i && !dtlb_hit_i));
                    sq_data_valid_q[s] <= sq_alloc1_oh[s] ? sq_alloc1_dv :
                                          (sq_alloc0_oh[s] ? sq_alloc0_dv : (sq_data_valid_q[s] || sq_snoop_we[s]));
                    sq_mask_q[s]       <= sq_alloc_any_oh[s] ? 8'd0 : (sq_agu_oh[s] ? agu_byte_mask_i : sq_mask_q[s]);
                    sq_is_mmio_q[s]    <= sq_alloc_any_oh[s] ? 1'b0 :
                                          (sq_trt_oh[s] ? (!sq_is_fence_q[s] && !sq_is_cbo_zero_q[s] && !sq_is_cbo_mgmt_q[s] && !trt_sq_is_dram_i) :
                                           (s_agu_hit   ? (!sq_is_fence_q[s] && !sq_is_cbo_zero_q[s] && !sq_is_cbo_mgmt_q[s] && !agu0_is_dram_i)   : sq_is_mmio_q[s]));
                    sq_sc_success_q[s] <= sq_alloc_any_oh[s] ? 1'b0 :
                                          ((sq_p2_comp_oh[s] && sq_is_sc_q[s]) ? sc_ok_i : sq_sc_success_q[s]);
                    sq_pmp_done_q[s]   <= sq_alloc1_oh[s] ? (uop1_class_i == UOP_FENCE) :
                                          (sq_alloc0_oh[s] ? (uop0_class_i == UOP_FENCE) :
                                           (sq_pmp_done_q[s] || sq_pmp_done_set_i[s]));
                    sq_exc_pend_q[s]   <= !sq_alloc_any_oh[s] &&
                                          (sq_exc_pend_q[s] || (sq_agu_oh[s] && agu_align_fault_i) ||
                                           s_agu_dtlb_ex || s_trt_ex || sq_pmp_deny_set_i[s]);
                    if (s_trt_ex) begin
                        sq_exc_cause_q[s] <= trt_delivery_page_fault_i ? 5'd15 : 5'd7;
                    end else if (sq_agu_oh[s] && agu_align_fault_i) begin
                        sq_exc_cause_q[s] <= agu_exc_cause_i;
                    end else if (s_agu_dtlb_ex) begin
                        sq_exc_cause_q[s] <= dtlb_page_fault_i ? 5'd15 : 5'd7;
                    end else if (sq_pmp_deny_set_i[s] && !sq_exc_pend_q[s]) begin
                        sq_exc_cause_q[s] <= 5'd7;
                    end
                end
            end
        end
    endgenerate

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            sq_drain_head_q    <= '0;
            sq_drain_head_oh_q <= 16'h0001;
            sq_tail_q          <= '0;
        end else begin
            if (flush_valid_i && (!sq_hd_valid || !sq_hd_committed)) begin
                sq_drain_head_q    <= '0;
                sq_drain_head_oh_q <= 16'h0001;
            end else if (sq_drain_skip_empty || sq_drain_pop_sc_fail || sq_drain_pop_sc_coh ||
                         sq_drain_pop_fence || sq_drain_pop_mmio || sq_drain_pop_nc || sq_drain_pop_l1d) begin
                sq_drain_head_q    <= sq_drain_head_q + 4'd1;
                sq_drain_head_oh_q <= {sq_drain_head_oh_q[14:0], sq_drain_head_oh_q[15]};
            end

            if (flush_valid_i && (!sq_hd_valid || !sq_hd_committed)) begin
                sq_tail_q <= '0;
            end else if (flush_valid_i || recover_valid_i) begin
                sq_tail_q <= recovered_sq_tail;
            end else begin
                sq_tail_q <= sq_tail_q + {3'd0, sq_alloc0_fire} + {3'd0, sq_alloc1_fire};
            end
        end
    end

`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
        if (!rst_i) begin
            // Issue #24: Catch any illegal AGU store delivery to an invalid/fence/committed/already-resolved SQ slot
            if (agu_valid_i && !agu_store_squashed && agu_is_store_i) begin
                if (!sq_valid_q[agu_sq_idx_i] || sq_is_fence_q[agu_sq_idx_i] ||
                    sq_committed_q[agu_sq_idx_i] || sq_pa_valid_q[agu_sq_idx_i]) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] Illegal AGU store delivery to SQ[%0d]: valid=%0b fence=%0b comm=%0b pv=%0b",
                           agu_sq_idx_i, sq_valid_q[agu_sq_idx_i], sq_is_fence_q[agu_sq_idx_i],
                           sq_committed_q[agu_sq_idx_i], sq_pa_valid_q[agu_sq_idx_i]);
                end
            end
            for (int si = 0; si < SQ_DEPTH; si++) begin
                if (sq_valid_q[si] && !sq_drained_q[si] && sq_is_sc_q[si] && sq_completed_q[si] && !sq_sc_success_q[si] &&
                    (!sq_pa_valid_q[si] || sq_is_fence_q[si] || sq_is_amo_q[si])) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] Failed SC had unresolved PA or fence/AMO flag at SQ slot %0d!", si);
                end
                if (sq_blocks_spec_q[si] !== (sq_valid_q[si] && !sq_drained_q[si] && (sq_is_fence_q[si] || sq_is_cbo_zero_q[si] || sq_is_cbo_mgmt_q[si] || (sq_is_amo_q[si] && !sq_completed_q[si])))) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] sq_blocks_spec_q[%0d] mismatch!", si);
                end
                if (sq_unres_pa_q[si] !== (sq_valid_q[si] && !sq_drained_q[si] && !sq_is_fence_q[si] && !sq_is_amo_q[si] && !sq_is_cbo_zero_q[si] && !sq_is_cbo_mgmt_q[si] && !sq_pa_valid_q[si])) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] sq_unres_pa_q[%0d] mismatch!", si);
                end
                if (sq_live_pa_q[si] !== (sq_valid_q[si] && !sq_drained_q[si] && sq_pa_valid_q[si])) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] sq_live_pa_q[%0d] mismatch!", si);
                end
                if (sq_valid_q[si] && sq_exc_pend_q[si] && sq_committed_q[si]) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] Faulting store committed!");
                end
            end
            if (sq_drain_head_oh_q !== (16'h0001 << sq_drain_head_q)) begin
                $fatal(1, "[LSU QUEUES ASSERTION FAILED] sq_drain_head_oh_q=%h != (1 << %0d)",
                       sq_drain_head_oh_q, sq_drain_head_q);
            end
            if ((flush_valid_i || recover_valid_i) && !(flush_valid_i && (!sq_hd_valid || !sq_hd_committed))) begin
                logic [15:0] ref_holes_rot, ref_hole_rot_oh, ref_hole_oh;
                logic [3:0]  ref_tail;
                ref_holes_rot   = rot_right16(~sq_surviving_mask, next_drain_head);
                ref_hole_rot_oh = lsb_onehot16(ref_holes_rot);
                ref_hole_oh     = rot_left16(ref_hole_rot_oh, next_drain_head);
                ref_tail        = (|ref_holes_rot) ? oh16_to_idx(ref_hole_oh) : next_drain_head;
                if (recovered_sq_tail !== ref_tail) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] recovered_sq_tail=%0d != ref_tail=%0d (surv=%h ndh=%0d)",
                           recovered_sq_tail, ref_tail, sq_surviving_mask, next_drain_head);
                end
            end
            for (int i = 0; i < SQ_DEPTH; i++) begin
                for (int j = 0; j < SQ_DEPTH; j++) begin
                    if (sq_valid_q[i] && sq_valid_q[j] && (i != j)) begin
                        if (sq_age_col_q[j][i] !== (((4'(i) - sq_drain_head_q) & 4'hF) < ((4'(j) - sq_drain_head_q) & 4'hF))) begin
                            $fatal(1, "[LSU QUEUES ASSERTION FAILED] SQ age matrix mismatch for pair (%0d, %0d): age=%0d drain_head=%0d",
                                   i, j, sq_age_col_q[j][i], sq_drain_head_q);
                        end
                    end
                end
            end
            if (l1d_store_drain_valid && !sq_committed_q[sq_drain_head_q]) begin
                $fatal(1, "[LSU QUEUES ASSERTION FAILED] Uncommitted store attempted L1D drain!");
            end
            if (l1d_store_drain_valid && sq_is_sc_q[sq_drain_head_q] && !sq_sc_success_q[sq_drain_head_q]) begin
                $fatal(1, "[LSU QUEUES ASSERTION FAILED] Failed SC asserted store drain to L1D!");
            end
            if (retire_valid_i[0] && retire0_sq_found) begin
                if (sq_rob_idx_q[retire0_sq_slot] != retire_rob_idx_i[0] || sq_rob_epoch_q[retire0_sq_slot] != retire_epoch_i[0]) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] Store retirement matched wrong ROB slot/epoch!");
                end
            end
            if (retire_valid_i[1] && retire1_sq_found) begin
                if (sq_rob_idx_q[retire1_sq_slot] != retire_rob_idx_i[1] || sq_rob_epoch_q[retire1_sq_slot] != retire_epoch_i[1]) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] Store retirement matched wrong ROB slot/epoch!");
                end
            end
        end
    end
`endif

endmodule

`endif // FURSOY_S1_SQ_CTRL_SV
