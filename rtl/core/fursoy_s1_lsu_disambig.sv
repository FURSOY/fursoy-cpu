`ifndef FURSOY_S1_LSU_DISAMBIG_SV
`define FURSOY_S1_LSU_DISAMBIG_SV

// =============================================================================
// Fursoy Slice-3A Load Disambiguation, Snoop Hazard & Completion Unit (S3A-M1b)
// =============================================================================
// Reference: docs/architecture/slice3-v1.md Section 3.1.3 & Invariant I6
//
// Pure combinational submodule encapsulating:
// 1. External coherence snoop hazard CAM (completed/wb/fwd + in-flight L1D/MSHR)
// 2. Stage M2 dual-channel speculative load disambiguation CAM (AGU + TRT)
// 3. ROB head / head+1 LQ lookup for retirement interlocks & MMIO launch
// 4. Exact oldest-2 ready load completion arbiter via 16x16 LQ age matrix
// =============================================================================

`include "fursoy_s1_pkg.sv"

module fursoy_s1_lsu_disambig
    import fursoy_s1_pkg::*;
#(
    /* verilator lint_off UNUSEDPARAM */
    parameter bit SMP_COHERENCE_EN = 1'b0
    /* verilator lint_on UNUSEDPARAM */
) (
    input  rob_idx_t                     rob_head_i,
    input  rob_idx_t                     rob_head_next_i,

    // Pure Registered LQ State (packed flat vectors, zero sv2v $shiftx)
    input  logic [LQ_DEPTH-1:0]          lq_valid_i,
    input  logic [LQ_DEPTH-1:0]          lq_pa_valid_i,
    input  logic [LQ_DEPTH-1:0]          lq_completed_i,
    input  logic [LQ_DEPTH-1:0]          lq_wb_done_i,
    input  logic [LQ_DEPTH-1:0]          lq_forwarded_i,
    input  logic [LQ_DEPTH-1:0]          lq_issued_i,
    input  logic [LQ_DEPTH-1:0]          lq_in_l1d_m2_i,
    input  logic [LQ_DEPTH-1:0]          lq_is_spec_i,
    input  logic [LQ_DEPTH-1:0]          lq_violated_i,
    input  logic [LQ_DEPTH-1:0]          lq_is_mmio_i,
    input  logic [LQ_DEPTH-1:0]          lq_is_lr_i,
    input  logic [LQ_DEPTH-1:0]          lq_is_fp_i,
    input  logic [LQ_DEPTH-1:0]          lq_align_fault_i,
    input  logic [LQ_DEPTH-1:0]          lq_page_fault_i,
    input  logic [LQ_DEPTH-1:0]          lq_access_fault_i,
    input  logic [LQ_DEPTH*56-1:0]       lq_pa_flat_i,
    input  logic [LQ_DEPTH*2-1:0]        lq_size_flat_i,
    input  logic [LQ_DEPTH*8-1:0]        lq_bmask_flat_i,
    input  logic [LQ_DEPTH*8-1:0]        lq_sub_op_flat_i,
    input  logic [LQ_DEPTH*PRF_IDX_W-1:0]   lq_pnew_flat_i,
    input  logic [LQ_DEPTH*FPRF_IDX_W-1:0]  lq_prd_fp_flat_i,
    input  logic [LQ_DEPTH*ROB_IDX_W-1:0]   lq_rob_idx_flat_i,
    input  logic [LQ_DEPTH*ROB_EPOCH_W-1:0] lq_rob_epoch_flat_i,
    input  logic [LQ_DEPTH*SQ_DEPTH-1:0] lq_sq_older_mask_flat_i,
    input  logic [LQ_DEPTH*SQ_DEPTH-1:0] lq_sq_unres_mask_flat_i,
    input  logic [LQ_DEPTH*LQ_DEPTH-1:0] lq_age_col_flat_i,

    // Snoop & In-Flight L1D/MSHR Response Inputs
    input  logic                         snoop_req_inv_valid_i,
    input  logic [49:0]                  snoop_req_line_addr_i,
    input  logic                         snoop_s0_inv_valid_i,
    input  logic [49:0]                  snoop_s0_line_addr_i,
    input  logic                         l1d_load0_rsp_valid_i,
    input  logic                         l1d_load0_rsp_hit_i,
    input  lq_idx_t                      l1d_load0_rsp_lq_idx_i,
    input  logic                         l1d_load0_rsp_is_amo_i,
    input  logic                         l1d_load0_rsp_snoop_killed_i,
    input  logic                         l1d_load1_rsp_valid_i,
    input  logic                         l1d_load1_rsp_hit_i,
    input  lq_idx_t                      l1d_load1_rsp_lq_idx_i,
    input  logic                         l1d_load1_rsp_snoop_killed_i,
    input  logic                         mshr_refill_valid_i,
    input  lq_idx_t                      mshr_refill_lq_idx_i,

    // Stage M2 Dual-CAM Inputs (pure registered flops — zero rob_head/recover dependency!)
    input  logic                         m2_valid_i,
    input  sq_idx_t                      m2_sq_idx_i,
    input  logic [52:0]                  m2_pa_word_i,
    input  logic [7:0]                   m2_mask_i,
    input  logic                         m2_trt_valid_i,
    input  sq_idx_t                      m2_trt_sq_idx_i,
    input  logic [52:0]                  m2_trt_pa_word_i,
    input  logic [7:0]                   m2_trt_mask_i,

    // Snoop Hazard Outputs
    output logic [LQ_DEPTH-1:0]          snoop_lq_match_o,
    output logic                         snoop_match_found_o,
    output rob_idx_t                     snoop_viol_rob_idx_o,
    output rob_epoch_t                   snoop_viol_rob_epoch_o,
    output logic [LQ_DEPTH-1:0]          snoop_inflight_match_o,
    output logic                         snoop_inflight_viol_found_o,
    output rob_idx_t                     snoop_inflight_rob_idx_o,
    output rob_epoch_t                   snoop_inflight_rob_epoch_o,

    // Stage M2 Violation Outputs
    output logic [LQ_DEPTH-1:0]          cam_match_o,
    output logic                         viol_found_o,
    output rob_idx_t                     viol_rob_idx_o,
    output rob_epoch_t                   viol_rob_epoch_o,

    // ROB Head / Head+1 Lookup Outputs
    output logic [LQ_DEPTH-1:0]          head0_lq_oh_o,
    output logic                         head0_lq_found_o,
    output logic                         head1_lq_found_o,
    output lq_idx_t                      head0_lq_idx_o,
    output logic                         hd0_wb_done_o,
    output logic                         hd0_completed_o,
    output logic                         hd0_violated_o,
    output logic                         hd0_snoop_hit_o,
    output logic                         hd0_is_mmio_o,
    output logic                         hd0_pa_valid_o,
    output logic                         hd0_any_fault_o,
    output logic                         hd0_is_fp_o,
    output logic [SQ_DEPTH-1:0]          hd0_unres_mask_o,
    output logic [SQ_DEPTH-1:0]          hd0_older_mask_o,
    output logic [55:0]                  hd0_pa_o,
    output mem_size_t                    hd0_size_o,
    output uop_subop_t                   hd0_sub_op_o,
    output preg_t                        hd0_pnew_o,
    output fpreg_t                       hd0_prd_fp_o,
    output rob_epoch_t                   hd0_rob_epoch_o,
    output logic                         hd1_wb_done_o,
    output logic                         hd1_completed_o,
    output logic                         hd1_violated_o,
    output logic                         hd1_snoop_hit_o,
    output logic [SQ_DEPTH-1:0]          hd1_unres_mask_o,

    // Oldest-2 Load Completion Arbiter Outputs
    output logic [LQ_DEPTH-1:0]          comp_l0_oh_o,
    output logic [LQ_DEPTH-1:0]          comp_l1_oh_o,
    output logic                         has_l0_o,
    output logic                         has_l1_o,
    output lq_idx_t                      cand_l0_o,
    output lq_idx_t                      cand_l1_o,
    output rob_idx_t                     l0_rob_idx_o,
    output rob_epoch_t                   l0_epoch_o,
    output preg_t                        l0_preg_o,
    output logic                         l0_exc_o,
    output logic [4:0]                   l0_cause_o,
    output logic                         l0_is_fp_o,
    output fpreg_t                       l0_prd_fp_o,
    output logic                         l0_is_lr_o,
    output logic [55:0]                  l0_pa_o,
    output mem_size_t                    l0_size_o,
    output rob_idx_t                     l1_rob_idx_o,
    output rob_epoch_t                   l1_epoch_o,
    output preg_t                        l1_preg_o,
    output logic                         l1_exc_o,
    output logic [4:0]                   l1_cause_o,
    output logic                         l1_is_fp_o,
    output fpreg_t                       l1_prd_fp_o,
    output logic                         l1_is_lr_o,
    output logic [55:0]                  l1_pa_o,
    output mem_size_t                    l1_size_o
);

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

    function automatic logic [1:0] zero_or_one16(input logic [15:0] v);
        logic [7:0] a1, t1;
        logic [3:0] a2, t2;
        logic [1:0] a3, t3;
        logic       a4, t4;
        for (int i = 0; i < 8; i++) begin
            a1[i] = v[2*i] | v[2*i+1];
            t1[i] = v[2*i] & v[2*i+1];
        end
        for (int i = 0; i < 4; i++) begin
            a2[i] = a1[2*i] | a1[2*i+1];
            t2[i] = t1[2*i] | t1[2*i+1] | (a1[2*i] & a1[2*i+1]);
        end
        for (int i = 0; i < 2; i++) begin
            a3[i] = a2[2*i] | a2[2*i+1];
            t3[i] = t2[2*i] | t2[2*i+1] | (a2[2*i] & a2[2*i+1]);
        end
        a4 = a3[0] | a3[1];
        t4 = t3[0] | t3[1] | (a3[0] & a3[1]);
        return {~a4, (a4 & ~t4)};
    endfunction

    // Constant-slice unpack via genvar
    logic [55:0]         lq_pa          [LQ_DEPTH];
    mem_size_t           lq_size        [LQ_DEPTH];
    logic [7:0]          lq_bmask       [LQ_DEPTH];
    uop_subop_t          lq_sub_op      [LQ_DEPTH];
    preg_t               lq_pnew        [LQ_DEPTH];
    fpreg_t              lq_prd_fp      [LQ_DEPTH];
    rob_idx_t            lq_rob_idx     [LQ_DEPTH];
    rob_epoch_t          lq_rob_epoch   [LQ_DEPTH];
    logic [SQ_DEPTH-1:0] lq_older_mask  [LQ_DEPTH];
    logic [SQ_DEPTH-1:0] lq_unres_mask  [LQ_DEPTH];
    logic [LQ_DEPTH-1:0] lq_age_col     [LQ_DEPTH];

    genvar g;
    generate
        for (g = 0; g < LQ_DEPTH; g++) begin : gen_unpack
            assign lq_pa[g]         = lq_pa_flat_i[g*56 +: 56];
            assign lq_size[g]       = mem_size_t'(lq_size_flat_i[g*2 +: 2]);
            assign lq_bmask[g]      = lq_bmask_flat_i[g*8 +: 8];
            assign lq_sub_op[g]     = uop_subop_t'(lq_sub_op_flat_i[g*8 +: 8]);
            assign lq_pnew[g]       = lq_pnew_flat_i[g*PRF_IDX_W +: PRF_IDX_W];
            assign lq_prd_fp[g]     = lq_prd_fp_flat_i[g*FPRF_IDX_W +: FPRF_IDX_W];
            assign lq_rob_idx[g]    = lq_rob_idx_flat_i[g*ROB_IDX_W +: ROB_IDX_W];
            assign lq_rob_epoch[g]  = lq_rob_epoch_flat_i[g*ROB_EPOCH_W +: ROB_EPOCH_W];
            assign lq_older_mask[g] = lq_sq_older_mask_flat_i[g*SQ_DEPTH +: SQ_DEPTH];
            assign lq_unres_mask[g] = lq_sq_unres_mask_flat_i[g*SQ_DEPTH +: SQ_DEPTH];
            assign lq_age_col[g]    = lq_age_col_flat_i[g*LQ_DEPTH +: LQ_DEPTH];
        end
    endgenerate

    // -------------------------------------------------------------------------
    // 1. Snoop Hazard Evaluation (Shared 16x50b PA Comparator + Age-Matrix Oldest)
    //    Split into 2 separate always_comb blocks so mshr_refill_valid_i (inflight)
    //    never shares a sensitivity block with snoop_match_found_o (combinational viol).
    // -------------------------------------------------------------------------
    logic [LQ_DEPTH-1:0] lq_snoop_pa_hit;
    logic [LQ_DEPTH-1:0] snoop_lq_match, snoop_oldest_oh;
    logic [LQ_DEPTH-1:0] snoop_inflight_match, snoop_inflight_oldest_oh;

    always_comb begin
        for (int l = 0; l < LQ_DEPTH; l++) begin
            logic hit_line;
            hit_line = (snoop_req_inv_valid_i && (lq_pa[l][55:6] == snoop_req_line_addr_i)) ||
                       (snoop_s0_inv_valid_i  && (lq_pa[l][55:6] == snoop_s0_line_addr_i));
            lq_snoop_pa_hit[l] = lq_valid_i[l] && lq_pa_valid_i[l] && hit_line;
            snoop_lq_match[l]  = lq_snoop_pa_hit[l] &&
                                 (lq_completed_i[l] || lq_wb_done_i[l] || lq_forwarded_i[l] || lq_in_l1d_m2_i[l]);
        end

        snoop_match_found_o    = |snoop_lq_match;
        snoop_viol_rob_idx_o   = '0;
        snoop_viol_rob_epoch_o = '0;
        for (int l = 0; l < LQ_DEPTH; l++) begin
            snoop_oldest_oh[l]     = snoop_lq_match[l] && !(|(lq_age_col[l] & snoop_lq_match));
            snoop_viol_rob_idx_o   = snoop_viol_rob_idx_o   | ({ROB_IDX_W{snoop_oldest_oh[l]}}   & lq_rob_idx[l]);
            snoop_viol_rob_epoch_o = snoop_viol_rob_epoch_o | ({ROB_EPOCH_W{snoop_oldest_oh[l]}} & lq_rob_epoch[l]);
        end
    end

    always_comb begin
        for (int l = 0; l < LQ_DEPTH; l++) begin
            logic l_in_flight_rsp;
            logic l_m2_snoop_killed;
            l_m2_snoop_killed = lq_valid_i[l] && lq_pa_valid_i[l] && (
                (l1d_load0_rsp_valid_i && !l1d_load0_rsp_is_amo_i && l1d_load0_rsp_snoop_killed_i && (l1d_load0_rsp_lq_idx_i == lq_idx_t'(l))) ||
                (l1d_load1_rsp_valid_i && l1d_load1_rsp_snoop_killed_i && (l1d_load1_rsp_lq_idx_i == lq_idx_t'(l)))
            );
            l_in_flight_rsp = SMP_COHERENCE_EN && (
                (l1d_load0_rsp_valid_i && !l1d_load0_rsp_is_amo_i && l1d_load0_rsp_hit_i && (l1d_load0_rsp_lq_idx_i == lq_idx_t'(l))) ||
                (l1d_load1_rsp_valid_i && l1d_load1_rsp_hit_i && (l1d_load1_rsp_lq_idx_i == lq_idx_t'(l))) ||
                (mshr_refill_valid_i   && (mshr_refill_lq_idx_i == lq_idx_t'(l)))
            );
            snoop_inflight_match[l] = (lq_snoop_pa_hit[l] && l_in_flight_rsp) || l_m2_snoop_killed;
        end

        snoop_inflight_viol_found_o = |snoop_inflight_match;
        snoop_inflight_rob_idx_o    = '0;
        snoop_inflight_rob_epoch_o  = '0;
        for (int l = 0; l < LQ_DEPTH; l++) begin
            snoop_inflight_oldest_oh[l] = snoop_inflight_match[l] && !(|(lq_age_col[l] & snoop_inflight_match));
            snoop_inflight_rob_idx_o    = snoop_inflight_rob_idx_o   | ({ROB_IDX_W{snoop_inflight_oldest_oh[l]}}   & lq_rob_idx[l]);
            snoop_inflight_rob_epoch_o  = snoop_inflight_rob_epoch_o | ({ROB_EPOCH_W{snoop_inflight_oldest_oh[l]}} & lq_rob_epoch[l]);
        end
    end
    assign snoop_lq_match_o       = snoop_lq_match;
    assign snoop_inflight_match_o = snoop_inflight_match;

    // -------------------------------------------------------------------------
    // 2. Stage M2 Dual-CAM Speculative Disambiguation
    // -------------------------------------------------------------------------
    logic [LQ_DEPTH-1:0] cam_match, viol_oldest_oh;
    always_comb begin
        for (int l = 0; l < LQ_DEPTH; l++) begin
            cam_match[l] = 1'b0;
            if (lq_valid_i[l] && lq_is_spec_i[l] &&
                (lq_issued_i[l] || lq_forwarded_i[l] || lq_completed_i[l])) begin
                if (m2_valid_i &&
                    lq_unres_mask[l][m2_sq_idx_i] &&
                    lq_older_mask[l][m2_sq_idx_i] &&
                    (lq_pa[l][55:3] == m2_pa_word_i) &&
                    ((lq_bmask[l] & m2_mask_i) != 8'b0)) begin
                    cam_match[l] = 1'b1;
                end
                if (m2_trt_valid_i &&
                    lq_unres_mask[l][m2_trt_sq_idx_i] &&
                    lq_older_mask[l][m2_trt_sq_idx_i] &&
                    (lq_pa[l][55:3] == m2_trt_pa_word_i) &&
                    ((lq_bmask[l] & m2_trt_mask_i) != 8'b0)) begin
                    cam_match[l] = 1'b1;
                end
            end
        end

        viol_found_o     = |cam_match;
        viol_rob_idx_o   = '0;
        viol_rob_epoch_o = '0;
        for (int l = 0; l < LQ_DEPTH; l++) begin
            viol_oldest_oh[l] = cam_match[l] && !(|(lq_age_col[l] & cam_match));
            viol_rob_idx_o    = viol_rob_idx_o   | ({ROB_IDX_W{viol_oldest_oh[l]}}   & lq_rob_idx[l]);
            viol_rob_epoch_o  = viol_rob_epoch_o | ({ROB_EPOCH_W{viol_oldest_oh[l]}} & lq_rob_epoch[l]);
        end
    end
    assign cam_match_o = cam_match;

    // -------------------------------------------------------------------------
    // 3. ROB Head & Head+1 Load Lookup (One-Hot AND-OR Tree)
    // -------------------------------------------------------------------------
    logic [LQ_DEPTH-1:0] head0_lq_oh, head1_lq_oh;
    always_comb begin
        logic [LQ_DEPTH-1:0] h0_m, h1_m;
        for (int l = 0; l < LQ_DEPTH; l++) begin
            h0_m[l] = lq_valid_i[l] && (lq_rob_idx[l] == rob_head_i);
            h1_m[l] = lq_valid_i[l] && (lq_rob_idx[l] == rob_head_next_i);
        end
        // h0_m / h1_m are already strictly one-hot (or zero) since each valid LQ slot owns a unique ROB entry.
        // Removing redundant lsb_onehot16 eliminates a 16-stage AOI21/OAI21 ripple chain off rob_head_i.
        head0_lq_oh      = h0_m;
        head1_lq_oh      = h1_m;
        head0_lq_found_o = |head0_lq_oh;
        head1_lq_found_o = |head1_lq_oh;
        head0_lq_idx_o   = oh16_to_idx(head0_lq_oh);

        hd0_wb_done_o   = |(head0_lq_oh & lq_wb_done_i);
        hd0_completed_o = |(head0_lq_oh & lq_completed_i);
        hd0_violated_o  = |(head0_lq_oh & lq_violated_i);
        hd0_snoop_hit_o = |(head0_lq_oh & snoop_lq_match);
        hd0_is_mmio_o   = |(head0_lq_oh & lq_is_mmio_i);
        hd0_pa_valid_o  = |(head0_lq_oh & lq_pa_valid_i);
        hd0_any_fault_o = |(head0_lq_oh & (lq_align_fault_i | lq_page_fault_i | lq_access_fault_i));
        hd0_is_fp_o     = |(head0_lq_oh & lq_is_fp_i);
        hd0_unres_mask_o = '0; hd0_older_mask_o = '0; hd0_pa_o = '0;
        hd0_size_o = MEM_SIZE_BYTE; hd0_sub_op_o = uop_subop_t'(8'd0);
        hd0_pnew_o = '0; hd0_prd_fp_o = '0; hd0_rob_epoch_o = '0;

        hd1_wb_done_o    = |(head1_lq_oh & lq_wb_done_i);
        hd1_completed_o  = |(head1_lq_oh & lq_completed_i);
        hd1_violated_o   = |(head1_lq_oh & lq_violated_i);
        hd1_snoop_hit_o  = |(head1_lq_oh & snoop_lq_match);
        hd1_unres_mask_o = '0;

        for (int l = 0; l < LQ_DEPTH; l++) begin
            hd0_unres_mask_o = hd0_unres_mask_o | ({SQ_DEPTH{head0_lq_oh[l]}}    & lq_unres_mask[l]);
            hd0_older_mask_o = hd0_older_mask_o | ({SQ_DEPTH{head0_lq_oh[l]}}    & lq_older_mask[l]);
            hd0_pa_o         = hd0_pa_o         | ({56{head0_lq_oh[l]}}          & lq_pa[l]);
            hd0_size_o       = mem_size_t'(hd0_size_o    | ({2{head0_lq_oh[l]}}  & lq_size[l]));
            hd0_sub_op_o     = uop_subop_t'(hd0_sub_op_o | ({8{head0_lq_oh[l]}}  & lq_sub_op[l]));
            hd0_pnew_o       = hd0_pnew_o       | ({PRF_IDX_W{head0_lq_oh[l]}}   & lq_pnew[l]);
            hd0_prd_fp_o     = hd0_prd_fp_o     | ({FPRF_IDX_W{head0_lq_oh[l]}}  & lq_prd_fp[l]);
            hd0_rob_epoch_o  = hd0_rob_epoch_o  | ({ROB_EPOCH_W{head0_lq_oh[l]}} & lq_rob_epoch[l]);
            hd1_unres_mask_o = hd1_unres_mask_o | ({SQ_DEPTH{head1_lq_oh[l]}}    & lq_unres_mask[l]);
        end
    end
    assign head0_lq_oh_o = head0_lq_oh;

    // -------------------------------------------------------------------------
    // 4. Exact Oldest-2 Ready Load Completion Arbiter (16x16 LQ Age Matrix)
    // -------------------------------------------------------------------------
    logic [LQ_DEPTH-1:0] lq_ready_comp_vec, lq_comp_exc_vec;
    logic [LQ_DEPTH-1:0] comp_l0_oh, comp_l1_oh;

    always_comb begin
        for (int l = 0; l < LQ_DEPTH; l++) begin
            logic l_fault_ready, l_norm_ready;
            l_fault_ready        = lq_valid_i[l] && (lq_align_fault_i[l] || lq_page_fault_i[l] || lq_access_fault_i[l]) && !lq_completed_i[l] && !lq_wb_done_i[l];
            l_norm_ready         = lq_valid_i[l] && lq_completed_i[l] && !lq_wb_done_i[l] && !lq_align_fault_i[l];
            lq_comp_exc_vec[l]   = l_fault_ready;
            lq_ready_comp_vec[l] = l_fault_ready || l_norm_ready;
        end

        for (int l = 0; l < LQ_DEPTH; l++) begin
            logic [1:0] z1;
            z1            = zero_or_one16(lq_age_col[l] & lq_ready_comp_vec);
            comp_l0_oh[l] = lq_ready_comp_vec[l] & z1[1];
            comp_l1_oh[l] = lq_ready_comp_vec[l] & z1[0];
        end
        has_l0_o  = |comp_l0_oh;
        has_l1_o  = |comp_l1_oh;
        cand_l0_o = oh16_to_idx(comp_l0_oh);
        cand_l1_o = oh16_to_idx(comp_l1_oh);

        l0_exc_o   = |(comp_l0_oh & lq_comp_exc_vec);
        l0_is_fp_o = |(comp_l0_oh & lq_is_fp_i);
        l0_is_lr_o = |(comp_l0_oh & lq_is_lr_i & ~lq_comp_exc_vec);
        l1_exc_o   = |(comp_l1_oh & lq_comp_exc_vec);
        l1_is_fp_o = |(comp_l1_oh & lq_is_fp_i);
        l1_is_lr_o = |(comp_l1_oh & lq_is_lr_i & ~lq_comp_exc_vec);
        l0_rob_idx_o = '0; l0_epoch_o = '0; l0_preg_o = '0; l0_cause_o = 5'd0; l0_prd_fp_o = '0; l0_pa_o = 56'd0; l0_size_o = MEM_SIZE_BYTE;
        l1_rob_idx_o = '0; l1_epoch_o = '0; l1_preg_o = '0; l1_cause_o = 5'd0; l1_prd_fp_o = '0; l1_pa_o = 56'd0; l1_size_o = MEM_SIZE_BYTE;

        for (int l = 0; l < LQ_DEPTH; l++) begin
            logic [4:0] l_c;
            l_c = lq_comp_exc_vec[l] ? (lq_align_fault_i[l] ? 5'd4 : (lq_page_fault_i[l] ? 5'd13 : 5'd5)) : 5'd0;
            l0_rob_idx_o = l0_rob_idx_o | ({ROB_IDX_W{comp_l0_oh[l]}}   & lq_rob_idx[l]);
            l0_epoch_o   = l0_epoch_o   | ({ROB_EPOCH_W{comp_l0_oh[l]}} & lq_rob_epoch[l]);
            l0_preg_o    = l0_preg_o    | ({PRF_IDX_W{comp_l0_oh[l]}}   & lq_pnew[l]);
            l0_cause_o   = l0_cause_o   | ({5{comp_l0_oh[l]}}           & l_c);
            l0_prd_fp_o  = l0_prd_fp_o  | ({FPRF_IDX_W{comp_l0_oh[l]}}  & lq_prd_fp[l]);
            l0_pa_o      = l0_pa_o      | ({56{comp_l0_oh[l]}}          & lq_pa[l]);
            l0_size_o    = mem_size_t'(l0_size_o | ({2{comp_l0_oh[l]}}  & lq_size[l]));

            l1_rob_idx_o = l1_rob_idx_o | ({ROB_IDX_W{comp_l1_oh[l]}}   & lq_rob_idx[l]);
            l1_epoch_o   = l1_epoch_o   | ({ROB_EPOCH_W{comp_l1_oh[l]}} & lq_rob_epoch[l]);
            l1_preg_o    = l1_preg_o    | ({PRF_IDX_W{comp_l1_oh[l]}}   & lq_pnew[l]);
            l1_cause_o   = l1_cause_o   | ({5{comp_l1_oh[l]}}           & l_c);
            l1_prd_fp_o  = l1_prd_fp_o  | ({FPRF_IDX_W{comp_l1_oh[l]}}  & lq_prd_fp[l]);
            l1_pa_o      = l1_pa_o      | ({56{comp_l1_oh[l]}}          & lq_pa[l]);
            l1_size_o    = mem_size_t'(l1_size_o | ({2{comp_l1_oh[l]}}  & lq_size[l]));
        end
    end
    assign comp_l0_oh_o = comp_l0_oh;
    assign comp_l1_oh_o = comp_l1_oh;

endmodule

`endif // FURSOY_S1_LSU_DISAMBIG_SV
