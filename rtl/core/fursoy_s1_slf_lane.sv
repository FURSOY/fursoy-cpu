`ifndef FURSOY_S1_SLF_LANE_SV
`define FURSOY_S1_SLF_LANE_SV

// =============================================================================
// Fursoy Slice-3A Single-Lane 1 x SQ_DEPTH Store-to-Load Forwarding CAM (S3A-M1b)
// =============================================================================
// Reference: docs/architecture/slice3-v1.md Section 3.1.3 & Invariant I6
//
// Instantiated twice inside fursoy_s1_slf_cam (u_slf_lane0, u_slf_lane1) for
// exact oldest-2 load issue candidates. Sharing one parameterized/reusable lane
// definition lets Yosys+ABC map the 1x16 PA CAM and 16x16 youngest isolator
// once instead of twice while OpenSTA verifies both instances flat.
// =============================================================================

`include "fursoy_s1_pkg.sv"

module fursoy_s1_slf_lane
    import fursoy_s1_pkg::*;
(
    input  logic                         has_cand_i,
    input  logic                         load_issue_en_i,
    input  logic                         l1d_req_ready_i,
    input  logic [52:0]                  cand_pa_word_i,
    input  logic [7:0]                   cand_bmask_i,
    input  logic [SQ_DEPTH-1:0]          cand_older_mask_i,

    input  logic [SQ_DEPTH-1:0]          sq_can_overlap_i,
    input  logic [SQ_DEPTH-1:0]          sq_live_uncomp_sc_i,
    input  logic [SQ_DEPTH*53-1:0]       sq_pa_word_flat_i,
    input  logic [SQ_DEPTH*8-1:0]        sq_mask_flat_i,
    input  logic [SQ_DEPTH-1:0]          sq_data_valid_i,
    input  logic [SQ_DEPTH*SQ_DEPTH-1:0] sq_younger_col_flat_i,

    output logic                         can_l1d_o,
    output logic                         fwd_success_o,
    output logic                         fwd_stall_o,
    output logic                         issue_fire_o,
    output logic [SQ_DEPTH-1:0]          youngest_oh_o,
    output sq_idx_t                      youngest_idx_o
);

    function automatic logic [3:0] oh16_to_idx(input logic [15:0] oh);
        return {
            |(oh & 16'hFF00),
            |(oh & 16'hF0F0),
            |(oh & 16'hCCCC),
            |(oh & 16'hAAAA)
        };
    endfunction

    logic [52:0]         sq_pa_word     [SQ_DEPTH];
    logic [7:0]          sq_mask        [SQ_DEPTH];
    logic [SQ_DEPTH-1:0] sq_younger_col [SQ_DEPTH];

    genvar g;
    generate
        for (g = 0; g < SQ_DEPTH; g++) begin : gen_unpack_sq
            assign sq_pa_word[g]     = sq_pa_word_flat_i[g*53 +: 53];
            assign sq_mask[g]        = sq_mask_flat_i[g*8 +: 8];
            assign sq_younger_col[g] = sq_younger_col_flat_i[g*SQ_DEPTH +: SQ_DEPTH];
        end
    endgenerate

    logic [SQ_DEPTH-1:0] overlap_vec, sc_stall_vec, sq_can_fwd, youngest_oh;
    logic                has_sc_stall, has_overlap, fwd_ok;

    always_comb begin
        for (int s = 0; s < SQ_DEPTH; s++) begin
            logic addr_mask_hit;
            sq_can_fwd[s]   = sq_data_valid_i[s] && (((~sq_mask[s]) & cand_bmask_i) == 8'd0);
            addr_mask_hit   = cand_older_mask_i[s] &&
                              (sq_pa_word[s] == cand_pa_word_i) &&
                              ((sq_mask[s] & cand_bmask_i) != 8'd0);
            overlap_vec[s]  = sq_can_overlap_i[s]    && addr_mask_hit;
            sc_stall_vec[s] = sq_live_uncomp_sc_i[s] && addr_mask_hit;
        end

        has_sc_stall = |sc_stall_vec;
        has_overlap  = |overlap_vec;

        for (int s = 0; s < SQ_DEPTH; s++) begin
            youngest_oh[s] = overlap_vec[s] && !(|(sq_younger_col[s] & overlap_vec));
        end

        fwd_ok         = |(youngest_oh & sq_can_fwd);
        can_l1d_o      = has_cand_i && !has_sc_stall && !has_overlap;
        fwd_success_o  = has_cand_i && !has_sc_stall &&  has_overlap &&  fwd_ok;
        fwd_stall_o    = has_cand_i && (has_sc_stall || (has_overlap && !fwd_ok));
        youngest_oh_o  = youngest_oh;
        youngest_idx_o = oh16_to_idx(youngest_oh);
    end

    // Separate continuous assign keeps l1d_req_ready_i decoupled from can_l1d_o (no Verilator UNOPTFLAT)
    assign issue_fire_o = load_issue_en_i && has_cand_i && !has_sc_stall &&
                          (has_overlap ? fwd_ok : l1d_req_ready_i);

endmodule

`endif // FURSOY_S1_SLF_LANE_SV
