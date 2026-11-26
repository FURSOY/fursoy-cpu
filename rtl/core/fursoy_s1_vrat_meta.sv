`ifndef FURSOY_S1_VRAT_META_SV
`define FURSOY_S1_VRAT_META_SV

// =============================================================================
// Fursoy Slice-3A Compact 32-Entry Vector ROB Rename Metadata — S3A-M1a
// =============================================================================
// Mathematically bounded by the 32-register dynamic vector free pool (at most
// 32 in-flight vector instructions with dest_valid == 1 can ever coexist in the
// ROB). Replaces 128 x 96-bit ROB metadata arrays (13,568 DFFs) with a 128-entry
// 5-bit indirection map + 32-entry payload table (~4.1k DFFs) and outputs
// pre-decoded per-register ARAT update vectors & free-pool masks so ABC optimizes
// the entire retire/recover lookup cone in a single timing pass (>= 500 MHz,
// < 1.5 GiB Yosys RSS).
// =============================================================================

`include "fursoy_s1_pkg.sv"

/* verilator lint_off UNUSEDSIGNAL */
module fursoy_s1_vrat_meta
    import fursoy_s1_pkg::*;
#(
    parameter int META_ROB_DEPTH  = 128,
    parameter int META_DEPTH      = 32,
    parameter int META_AREG_COUNT = 32,
    parameter int META_PREG_COUNT = 64
) (
    input  logic                        clk_i,
    input  logic                        rst_i,
    input  logic                        flush_valid_i,
    input  logic                        recover_valid_i,

    // Allocation (single vector op/cycle)
    input  logic                        alloc_fire_i,
    input  rob_idx_t                    alloc_rob_idx_i,
    input  logic [4:0]                  alloc_vd_i,
    input  logic [3:0]                  alloc_ngroups_i,
    input  logic [47:0]                 alloc_pnew_flat_i,
    input  logic [47:0]                 alloc_pold_flat_i,
    output logic                        meta_has_free_o,

    // Retirement lookup & pre-decoded ARAT / free-pool updates (2-wide)
    input  logic [1:0]                  retire_valid_i,
    input  rob_idx_t                    retire_rob_idx_i [1:0],
    output logic [META_AREG_COUNT-1:0]  ret_arat_we_o,
    output vreg_t                       ret_arat_pnew_o  [META_AREG_COUNT],
    output logic [META_DEPTH-1:0]       ret0_pold_mask_o,
    output logic [META_DEPTH-1:0]       ret0_pnew_mask_o,
    output logic [META_DEPTH-1:0]       ret1_pold_mask_o,
    output logic [META_DEPTH-1:0]       ret1_pnew_mask_o,

    // Branch recovery lookup & pre-decoded reclamation masks (2-wide)
    input  logic [1:0]                  recover_rob_valid_i,
    input  rob_idx_t                    recover_rob_idx_i [1:0],
    output logic [META_DEPTH-1:0]       rec_free_mask_o,
    output logic [META_PREG_COUNT-1:0]  rec_ready_mask_o
);

    logic [META_ROB_DEPTH-1:0] rob_valid_q;
    logic [4:0]                rob_slot_q      [META_ROB_DEPTH];

    logic [META_DEPTH-1:0]     meta_used_q;
    logic [4:0]                meta_vd_q       [META_DEPTH];
    logic [3:0]                meta_ngroups_q  [META_DEPTH];
    logic [47:0]               meta_pnew_q     [META_DEPTH];
    logic [47:0]               meta_pold_q     [META_DEPTH];

    // Binary-tree first-free slot finder over 32-bit (~meta_used_q)
    logic [4:0] alloc_slot;
    logic       alloc_found;
    always_comb begin : blk_meta_free
        logic [31:0] free_m;
        logic [7:0]  n_v;
        logic [1:0]  n_i [8];
        logic [3:0]  b_v;
        logic [2:0]  b_i [4];
        logic [1:0]  h_v;
        logic [3:0]  h_i [2];
        logic [3:0]  nib;

        free_m = ~meta_used_q;
        nib    = 4'd0;
        for (int n = 0; n < 8; n++) begin
            nib    = free_m[n*4 +: 4];
            n_v[n] = |nib;
            if      (nib[0]) n_i[n] = 2'd0;
            else if (nib[1]) n_i[n] = 2'd1;
            else if (nib[2]) n_i[n] = 2'd2;
            else             n_i[n] = 2'd3;
        end
        for (int b = 0; b < 4; b++) begin
            b_v[b] = n_v[2*b] | n_v[2*b + 1];
            b_i[b] = n_v[2*b] ? {1'b0, n_i[2*b]} : {1'b1, n_i[2*b + 1]};
        end
        for (int h = 0; h < 2; h++) begin
            h_v[h] = b_v[2*h] | b_v[2*h + 1];
            h_i[h] = b_v[2*h] ? {1'b0, b_i[2*h]} : {1'b1, b_i[2*h + 1]};
        end
        alloc_found = h_v[0] | h_v[1];
        alloc_slot  = h_v[0] ? {1'b0, h_i[0]} : {1'b1, h_i[1]};
    end

    assign meta_has_free_o = alloc_found;

    // Retire & recover lookups + pre-decoded ARAT/mask outputs
    logic [4:0]  ret_slot [1:0];
    logic [4:0]  rec_slot [1:0];
    logic [1:0]  ret_hit_en;
    logic [4:0]  ret_vd        [1:0];
    logic [3:0]  ret_ngroups   [1:0];
    logic [47:0] ret_pnew_flat [1:0];
    logic [47:0] ret_pold_flat [1:0];
    logic [1:0]  rec_hit_en;
    logic [3:0]  rec_ngroups   [1:0];
    logic [47:0] rec_pnew_flat [1:0];

    function automatic vreg_t sel_vreg6(input logic [47:0] flat, input logic [2:0] idx);
        case (idx)
            3'd0: return flat[5:0];
            3'd1: return flat[11:6];
            3'd2: return flat[17:12];
            3'd3: return flat[23:18];
            3'd4: return flat[29:24];
            3'd5: return flat[35:30];
            3'd6: return flat[41:36];
            default: return flat[47:42];
        endcase
    endfunction

    always_comb begin : blk_meta_read
        logic [4:0] off0, off1;
        logic       hit0, hit1;
        vreg_t      pnew0_v, pold0_v, pnew1_v, pold1_v, rec_v;

        off0 = 5'd0; off1 = 5'd0;
        hit0 = 1'b0; hit1 = 1'b0;
        pnew0_v = '0; pold0_v = '0; pnew1_v = '0; pold1_v = '0; rec_v = '0;

        for (int s = 0; s < 2; s++) begin
            ret_hit_en[s]    = retire_valid_i[s] && rob_valid_q[retire_rob_idx_i[s]];
            ret_slot[s]      = rob_slot_q[retire_rob_idx_i[s]];
            ret_vd[s]        = meta_vd_q[ret_slot[s]];
            ret_ngroups[s]   = meta_ngroups_q[ret_slot[s]];
            ret_pnew_flat[s] = meta_pnew_q[ret_slot[s]];
            ret_pold_flat[s] = meta_pold_q[ret_slot[s]];

            rec_hit_en[s]    = recover_rob_valid_i[s] && rob_valid_q[recover_rob_idx_i[s]];
            rec_slot[s]      = rob_slot_q[recover_rob_idx_i[s]];
            rec_ngroups[s]   = meta_ngroups_q[rec_slot[s]];
            rec_pnew_flat[s] = meta_pnew_q[rec_slot[s]];
        end

        // Pre-decoded per-register ARAT write enables and new pnew values
        for (int r = 0; r < META_AREG_COUNT; r++) begin
            off0 = 5'(r) - ret_vd[0];
            off1 = 5'(r) - ret_vd[1];
            hit0 = ret_hit_en[0] && (off0 < {1'b0, ret_ngroups[0]});
            hit1 = ret_hit_en[1] && (off1 < {1'b0, ret_ngroups[1]});

            ret_arat_we_o[r] = hit0 || hit1;
            if (hit1) begin
                ret_arat_pnew_o[r] = sel_vreg6(ret_pnew_flat[1], off1[2:0]);
            end else begin
                ret_arat_pnew_o[r] = sel_vreg6(ret_pnew_flat[0], off0[2:0]);
            end
        end

        // Pre-decoded retire & recover dynamic-pool bitmasks
        ret0_pold_mask_o = '0;
        ret0_pnew_mask_o = '0;
        ret1_pold_mask_o = '0;
        ret1_pnew_mask_o = '0;
        rec_free_mask_o  = '0;
        rec_ready_mask_o = '0;

        for (int g = 0; g < 8; g++) begin
            pnew0_v = ret_pnew_flat[0][g*6 +: 6];
            pold0_v = ret_pold_flat[0][g*6 +: 6];
            if (ret_hit_en[0] && (4'(g) < ret_ngroups[0])) begin
                if (pold0_v[5]) ret0_pold_mask_o[pold0_v[4:0]] = 1'b1;
                if (pnew0_v[5]) ret0_pnew_mask_o[pnew0_v[4:0]] = 1'b1;
            end

            pnew1_v = ret_pnew_flat[1][g*6 +: 6];
            pold1_v = ret_pold_flat[1][g*6 +: 6];
            if (ret_hit_en[1] && (4'(g) < ret_ngroups[1])) begin
                if (pold1_v[5]) ret1_pold_mask_o[pold1_v[4:0]] = 1'b1;
                if (pnew1_v[5]) ret1_pnew_mask_o[pnew1_v[4:0]] = 1'b1;
            end
        end

        for (int s = 0; s < 2; s++) begin
            if (rec_hit_en[s]) begin
                for (int g = 0; g < 8; g++) begin
                    rec_v = rec_pnew_flat[s][g*6 +: 6];
                    if (4'(g) < rec_ngroups[s]) begin
                        if (rec_v[5]) rec_free_mask_o[rec_v[4:0]] = 1'b1;
                        rec_ready_mask_o[rec_v] = 1'b1;
                    end
                end
            end
        end
    end

    // Sequential update
    always_ff @(posedge clk_i) begin
        if (rst_i || flush_valid_i) begin
            rob_valid_q <= '0;
            meta_used_q <= '0;
        end else begin
            for (int s = 0; s < 2; s++) begin
                if (retire_valid_i[s] && rob_valid_q[retire_rob_idx_i[s]]) begin
                    rob_valid_q[retire_rob_idx_i[s]] <= 1'b0;
                    meta_used_q[ret_slot[s]]         <= 1'b0;
                end
                if (recover_rob_valid_i[s] && rob_valid_q[recover_rob_idx_i[s]]) begin
                    rob_valid_q[recover_rob_idx_i[s]] <= 1'b0;
                    meta_used_q[rec_slot[s]]          <= 1'b0;
                end
            end

            if (!recover_valid_i && alloc_fire_i && alloc_found) begin
                rob_valid_q[alloc_rob_idx_i] <= 1'b1;
                rob_slot_q[alloc_rob_idx_i]  <= alloc_slot;
                meta_used_q[alloc_slot]      <= 1'b1;
                meta_vd_q[alloc_slot]        <= alloc_vd_i;
                meta_ngroups_q[alloc_slot]   <= alloc_ngroups_i;
                meta_pnew_q[alloc_slot]      <= alloc_pnew_flat_i;
                meta_pold_q[alloc_slot]      <= alloc_pold_flat_i;
            end
        end
    end

endmodule
/* verilator lint_on UNUSEDSIGNAL */

`endif // FURSOY_S1_VRAT_META_SV
