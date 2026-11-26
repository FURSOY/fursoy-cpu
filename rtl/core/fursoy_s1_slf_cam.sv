`ifndef FURSOY_S1_SLF_CAM_SV
`define FURSOY_S1_SLF_CAM_SV

// =============================================================================
// Fursoy Slice-3A Decoupled Oldest-2 Load Select & 2 x SQ_DEPTH SLF CAM (S3A-M1b)
// =============================================================================
// Reference: docs/architecture/slice3-v1.md Section 3.1.3
//
// Cohesive single-cone unit combining:
// 1. Pre-SLF load readiness + parallel 4-level (any, two) oldest-2 candidate
//    selection via the registered 16x16 LQ allocation-order age matrix.
// 2. Decoupled 2 x SQ_DEPTH (32-comparator) SLF CAM evaluating ONLY the 2
//    selected load candidates (cand0, cand1) against SQ_DEPTH=16 stores.
// 3. Single-level AND-NOR youngest overlapping store isolation via the
//    registered 16x16 SQ allocation-order age matrix.
//
// Keeping candidate select + 2x16 SLF CAM inside one synthesis boundary lets
// ABC optimize the full flop-to-flop / flop-to-L1D cone in a single pass.
// =============================================================================

`include "fursoy_s1_pkg.sv"
`include "fursoy_s1_slf_lane.sv"

module fursoy_s1_slf_cam
    import fursoy_s1_pkg::*;
(
    input  logic                         clk_i,
    input  logic                         rst_i,

    // Pure Registered LQ Base-Readiness & Tag Vectors (LQ_DEPTH = 16)
    input  logic [LQ_DEPTH-1:0]          lq_base_ready_n_i,
    input  logic                         sq_any_wakeup_i,
    input  logic                         load_issue_en_i,
    input  logic                         l1d0_req_ready_i,
    input  logic                         l1d1_req_ready_i,
    input  logic [LQ_DEPTH*56-1:0]       lq_pa_flat_i,
    input  logic [LQ_DEPTH*2-1:0]        lq_size_flat_i,
    input  logic [LQ_DEPTH*8-1:0]        lq_bmask_flat_i,
    input  logic [LQ_DEPTH*SQ_DEPTH-1:0] lq_sq_older_mask_flat_i,
    input  logic [LQ_DEPTH*LQ_DEPTH-1:0] lq_age_col_flat_i,

    // Pure Registered SQ Tag/Control Vectors (SQ_DEPTH = 16)
    input  logic [SQ_DEPTH-1:0]          sq_live_pa_i,
    input  logic [SQ_DEPTH*53-1:0]       sq_pa_word_flat_i,
    input  logic [SQ_DEPTH*8-1:0]        sq_mask_flat_i,
    input  logic [SQ_DEPTH-1:0]          sq_data_valid_i,
    input  logic [SQ_DEPTH-1:0]          sq_is_sc_i,
    input  logic [SQ_DEPTH-1:0]          sq_completed_i,
    input  logic [SQ_DEPTH-1:0]          sq_sc_success_i,
    input  logic [SQ_DEPTH*SQ_DEPTH-1:0] sq_age_col_flat_i,

    // Candidate 0 Outputs
    output logic [LQ_DEPTH-1:0] cand0_oh_o,
    output lq_idx_t             cand_slot0_o,
    output logic [55:0]         c0_pa_o,
    output mem_size_t           c0_size_o,
    output logic                c0_can_l1d_o,
    output logic                c0_fwd_success_o,
    output logic                c0_fwd_stall_o,
    output logic                c0_issue_fire_o,
    output logic [SQ_DEPTH-1:0] c0_youngest_oh_o,
    output sq_idx_t             c0_youngest_idx_o,

    // Candidate 1 Outputs
    output logic [LQ_DEPTH-1:0] cand1_oh_o,
    output lq_idx_t             cand_slot1_o,
    output logic [55:0]         c1_pa_o,
    output mem_size_t           c1_size_o,
    output logic                c1_can_l1d_o,
    output logic                c1_fwd_success_o,
    output logic                c1_fwd_stall_o,
    output logic                c1_issue_fire_o,
    output logic [SQ_DEPTH-1:0] c1_youngest_oh_o,
    output sq_idx_t             c1_youngest_idx_o
);

    function automatic logic [3:0] oh16_to_idx(input logic [15:0] oh);
        return {
            |(oh & 16'hFF00),
            |(oh & 16'hF0F0),
            |(oh & 16'hCCCC),
            |(oh & 16'hAAAA)
        };
    endfunction

    // 4-level parallel (any, two) detector on 16-bit vector -> {is_zero, is_exactly_one}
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

    // Constant-slice unpack via genvar (zero sv2v $shiftx / $mul)
    logic [55:0]         lq_pa_i            [LQ_DEPTH];
    mem_size_t           lq_size_i          [LQ_DEPTH];
    logic [7:0]          lq_bmask_i         [LQ_DEPTH];
    logic [SQ_DEPTH-1:0] lq_sq_older_mask_i [LQ_DEPTH];
    logic [LQ_DEPTH-1:0] lq_age_col_i       [LQ_DEPTH];
    logic [SQ_DEPTH-1:0] sq_age_col_i       [SQ_DEPTH];

    genvar g;
    generate
        for (g = 0; g < LQ_DEPTH; g++) begin : gen_unpack_lq
            assign lq_pa_i[g]            = lq_pa_flat_i[g*56 +: 56];
            assign lq_size_i[g]          = mem_size_t'(lq_size_flat_i[g*2 +: 2]);
            assign lq_bmask_i[g]         = lq_bmask_flat_i[g*8 +: 8];
            assign lq_sq_older_mask_i[g] = lq_sq_older_mask_flat_i[g*SQ_DEPTH +: SQ_DEPTH];
            assign lq_age_col_i[g]       = lq_age_col_flat_i[g*LQ_DEPTH +: LQ_DEPTH];
        end
        for (g = 0; g < SQ_DEPTH; g++) begin : gen_unpack_sq
            assign sq_age_col_i[g]       = sq_age_col_flat_i[g*SQ_DEPTH +: SQ_DEPTH];
        end
    endgenerate

    // -------------------------------------------------------------------------
    // 1. Pre-Qualified SQ Vectors & Transpose (computed in parallel with cand0/1!)
    // -------------------------------------------------------------------------
    logic [SQ_DEPTH-1:0]          sq_can_overlap;
    logic [SQ_DEPTH-1:0]          sq_live_uncomp_sc;
    logic [SQ_DEPTH*SQ_DEPTH-1:0] sq_younger_col_flat;

    always_comb begin
        for (int s = 0; s < SQ_DEPTH; s++) begin
            logic is_failed_sc, is_uncomp_sc;
            is_failed_sc         = sq_is_sc_i[s] &&  sq_completed_i[s] && !sq_sc_success_i[s];
            is_uncomp_sc         = sq_is_sc_i[s] && !sq_completed_i[s];
            sq_can_overlap[s]    = sq_live_pa_i[s] && !is_uncomp_sc && !is_failed_sc;
            sq_live_uncomp_sc[s] = sq_live_pa_i[s] &&  is_uncomp_sc;
        end
    end

    genvar gs, gk;
    generate
        for (gs = 0; gs < SQ_DEPTH; gs++) begin : gen_younger_row
            for (gk = 0; gk < SQ_DEPTH; gk++) begin : gen_younger_col
                assign sq_younger_col_flat[gs*SQ_DEPTH + gk] = sq_age_col_i[gk][gs];
            end
        end
    endgenerate

    // -------------------------------------------------------------------------
    // 2. Registered lq_pre_ready_q[16] & Parallel Exact Oldest-2 Selection
    // -------------------------------------------------------------------------
    logic [LQ_DEPTH-1:0] lq_pre_ready_q;
    logic [LQ_DEPTH-1:0] cand0_oh, cand1_oh;
    logic                has_cand0, has_cand1;

    always_comb begin
        for (int l = 0; l < LQ_DEPTH; l++) begin
            logic [1:0] z1;
            z1          = zero_or_one16(lq_age_col_i[l] & lq_pre_ready_q);
            cand0_oh[l] = lq_pre_ready_q[l] & z1[1];
            cand1_oh[l] = lq_pre_ready_q[l] & z1[0];
        end
        has_cand0 = |cand0_oh;
        has_cand1 = |cand1_oh;
    end

    assign cand0_oh_o   = cand0_oh;
    assign cand1_oh_o   = cand1_oh;
    assign cand_slot0_o = oh16_to_idx(cand0_oh);
    assign cand_slot1_o = oh16_to_idx(cand1_oh);

    // -------------------------------------------------------------------------
    // 3. Balanced 16:1 One-Hot OR-Tree Mux for Candidate 0 & Candidate 1
    // -------------------------------------------------------------------------
    logic [55:0]         c0_pa, c1_pa;
    mem_size_t           c0_size, c1_size;
    logic [SQ_DEPTH-1:0] c0_older_mask, c1_older_mask;
    logic [7:0]          c0_bmask, c1_bmask;

    always_comb begin
        c0_pa = '0; c0_size = MEM_SIZE_BYTE; c0_older_mask = '0; c0_bmask = 8'd0;
        c1_pa = '0; c1_size = MEM_SIZE_BYTE; c1_older_mask = '0; c1_bmask = 8'd0;
        for (int l = 0; l < LQ_DEPTH; l++) begin
            c0_pa         = c0_pa         | ({56{cand0_oh[l]}}       & lq_pa_i[l]);
            c0_size       = mem_size_t'(c0_size | ({2{cand0_oh[l]}}  & lq_size_i[l]));
            c0_older_mask = c0_older_mask | ({SQ_DEPTH{cand0_oh[l]}} & lq_sq_older_mask_i[l]);
            c0_bmask      = c0_bmask      | ({8{cand0_oh[l]}}        & lq_bmask_i[l]);

            c1_pa         = c1_pa         | ({56{cand1_oh[l]}}       & lq_pa_i[l]);
            c1_size       = mem_size_t'(c1_size | ({2{cand1_oh[l]}}  & lq_size_i[l]));
            c1_older_mask = c1_older_mask | ({SQ_DEPTH{cand1_oh[l]}} & lq_sq_older_mask_i[l]);
            c1_bmask      = c1_bmask      | ({8{cand1_oh[l]}}        & lq_bmask_i[l]);
        end
    end

    assign c0_pa_o   = c0_pa;
    assign c0_size_o = c0_size;
    assign c1_pa_o   = c1_pa;
    assign c1_size_o = c1_size;

    // -------------------------------------------------------------------------
    // 4. Decoupled 2 x SQ_DEPTH (32-Comparator) SLF CAM via 2x fursoy_s1_slf_lane
    // -------------------------------------------------------------------------
    logic c0_fire_int, c1_fire_int;
    logic c0_fwd_stall_int, c1_fwd_stall_int;

    fursoy_s1_slf_lane u_slf_lane0 (
        .has_cand_i            (has_cand0),
        .load_issue_en_i       (load_issue_en_i),
        .l1d_req_ready_i       (l1d0_req_ready_i),
        .cand_pa_word_i        (c0_pa[55:3]),
        .cand_bmask_i          (c0_bmask),
        .cand_older_mask_i     (c0_older_mask),
        .sq_can_overlap_i      (sq_can_overlap),
        .sq_live_uncomp_sc_i   (sq_live_uncomp_sc),
        .sq_pa_word_flat_i     (sq_pa_word_flat_i),
        .sq_mask_flat_i        (sq_mask_flat_i),
        .sq_data_valid_i       (sq_data_valid_i),
        .sq_younger_col_flat_i (sq_younger_col_flat),
        .can_l1d_o             (c0_can_l1d_o),
        .fwd_success_o         (c0_fwd_success_o),
        .fwd_stall_o           (c0_fwd_stall_int),
        .issue_fire_o          (c0_fire_int),
        .youngest_oh_o         (c0_youngest_oh_o),
        .youngest_idx_o        (c0_youngest_idx_o)
    );

    fursoy_s1_slf_lane u_slf_lane1 (
        .has_cand_i            (has_cand1),
        .load_issue_en_i       (load_issue_en_i),
        .l1d_req_ready_i       (l1d1_req_ready_i),
        .cand_pa_word_i        (c1_pa[55:3]),
        .cand_bmask_i          (c1_bmask),
        .cand_older_mask_i     (c1_older_mask),
        .sq_can_overlap_i      (sq_can_overlap),
        .sq_live_uncomp_sc_i   (sq_live_uncomp_sc),
        .sq_pa_word_flat_i     (sq_pa_word_flat_i),
        .sq_mask_flat_i        (sq_mask_flat_i),
        .sq_data_valid_i       (sq_data_valid_i),
        .sq_younger_col_flat_i (sq_younger_col_flat),
        .can_l1d_o             (c1_can_l1d_o),
        .fwd_success_o         (c1_fwd_success_o),
        .fwd_stall_o           (c1_fwd_stall_int),
        .issue_fire_o          (c1_fire_int),
        .youngest_oh_o         (c1_youngest_oh_o),
        .youngest_idx_o        (c1_youngest_idx_o)
    );

    assign c0_fwd_stall_o  = c0_fwd_stall_int;
    assign c1_fwd_stall_o  = c1_fwd_stall_int;
    assign c0_issue_fire_o = c0_fire_int;
    assign c1_issue_fire_o = c1_fire_int;

    // Self-contained 1-gate update of lq_pre_ready_q[16] (keeps SLF loop inside one ABC boundary!)
    wire c0_suppress = c0_fire_int || (!sq_any_wakeup_i && load_issue_en_i && c0_fwd_stall_int);
    wire c1_suppress = c1_fire_int || (!sq_any_wakeup_i && load_issue_en_i && c1_fwd_stall_int);
    wire [LQ_DEPTH-1:0] lq_slf_suppress = (c0_suppress ? cand0_oh : 16'd0) |
                                          (c1_suppress ? cand1_oh : 16'd0);

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            lq_pre_ready_q <= 16'd0;
        end else begin
            lq_pre_ready_q <= lq_base_ready_n_i & ~lq_slf_suppress;
        end
    end

endmodule

`endif // FURSOY_S1_SLF_CAM_SV
