`ifndef FURSOY_S1_VRAT_SV
`define FURSOY_S1_VRAT_SV

// =============================================================================
// Fursoy Slice-3A Vector Register Alias Table (VRAT) & Compact Metadata — S3A-M1a
// =============================================================================
// 32 architectural vector registers (v0..v31) -> 64 physical vector registers
// (pv0..pv63), supporting LMUL group renaming (1, 2, 4, or 8 contiguous
// architectural register numbers) with 16-entry branch checkpoints, single-cycle
// ARAT flush recovery, and exact out-of-order pold/pnew reclamation.
//
// S3A-M1a Physical & Timing Hardening (docs/architecture/slice3-v1.md §3.1.2):
// 1. Pre-ranked next-8 free-slot cache register (fl_cache_q[0..7], fl_cache_cnt_q)
//    derived from fl_free_q via a 4-level binary-tree selector, removing the
//    32-bit combinational popcount rank scan from the rename/checkpoint/metadata
//    critical path while preserving exact bitmap-based ARAT flush reconstruction.
// 2. Compact 32-entry fursoy_s1_vrat_meta submodule (mathematically bounded by
//    the 32-register dynamic free pool), reducing ROB metadata from 13,568 DFFs
//    to 4,160 DFFs and eliminating the 9.4 GiB Yosys ABC memory spike.
// =============================================================================

`include "fursoy_s1_pkg.sv"
`include "fursoy_s1_vrat_meta.sv"

/* verilator lint_off UNUSEDSIGNAL */
module fursoy_s1_vrat
    import fursoy_s1_pkg::*;
#(
    parameter int VEC_AREG_COUNT  = 32,
    parameter int VEC_PREG_COUNT  = 64,
    parameter int VEC_CHKPT_COUNT = 16,
    parameter int VEC_ROB_DEPTH   = 128
) (
    input  logic              clk_i,
    input  logic              rst_i,
    input  logic              flush_valid_i,

    // Single-slot Vector Rename / Allocation Interface
    input  logic              alloc_valid_i,
    input  logic              alloc_dest_valid_i,
    input  logic [4:0]        alloc_vd_i,
    input  logic [4:0]        alloc_vs1_i,
    input  logic [4:0]        alloc_vs2_i,
    input  logic [3:0]        alloc_vd_cnt_i,   // 1, 2, 4, or 8
    input  logic [3:0]        alloc_vs1_cnt_i,  // 1, 2, 4, or 8
    input  logic [3:0]        alloc_vs2_cnt_i,  // 1, 2, 4, or 8
    input  rob_idx_t          alloc_rob_idx_i,

    output logic              alloc_ready_o,
    output vreg_t             alloc_vd_map_o      [8],
    output vreg_t             alloc_old_vd_map_o  [8],
    output vreg_t             alloc_vs1_map_o     [8],
    output vreg_t             alloc_vs2_map_o     [8],
    output vreg_t             alloc_vm_preg_o,
    output logic [7:0]        alloc_old_vd_ready_o,
    output logic [7:0]        alloc_vs1_ready_o,
    output logic [7:0]        alloc_vs2_ready_o,
    output logic              alloc_vm_ready_o,

    // Branch Checkpoint Allocation (Synchronized with scalar rename)
    input  logic              alloc_slot_is_1_i,
    input  logic [1:0]        chkpt_alloc_valid_i,
    input  chkpt_idx_t        chkpt_alloc_id_i [1:0],

    // Vector Writeback Readiness Broadcast (64-bit mask of completed pv regs)
    input  logic [VEC_PREG_COUNT-1:0] wb_v_mask_i,

    // Retirement Commit (2-wide)
    input  logic [1:0]        retire_valid_i,
    input  rob_idx_t          retire_rob_idx_i [1:0],

    // Branch Misprediction Recovery
    input  logic              recover_valid_i,
    input  chkpt_idx_t        recover_chkpt_id_i,
    input  logic [1:0]        recover_rob_valid_i,
    input  rob_idx_t          recover_rob_idx_i [1:0],

    // Diagnostic & Architectural State Exports
    output vreg_t             arat_vec_o [VEC_AREG_COUNT],
    output logic [5:0]        fl_free_count_o
);

    localparam int POOL_SIZE = VEC_PREG_COUNT - VEC_AREG_COUNT; // 32 dynamic pregs (32..63)

    // -------------------------------------------------------------------------
    // 1. Architectural & Speculative Mapping State
    // -------------------------------------------------------------------------
    vreg_t srat_q       [VEC_AREG_COUNT];
    vreg_t arat_q       [VEC_AREG_COUNT];
    vreg_t chkpt_srat_q [VEC_CHKPT_COUNT][VEC_AREG_COUNT];

    logic [POOL_SIZE-1:0]      fl_free_q;    // Bit k -> physical vector reg (32 + k) is free
    logic [VEC_PREG_COUNT-1:0] vrf_ready_q;  // Bit p -> physical vector reg p has valid data

    // Pre-ranked next-8 free-slot cache register derived from fl_free_q
    logic [4:0] fl_cache_q     [8];
    logic [3:0] fl_cache_cnt_q;

    // -------------------------------------------------------------------------
    // 2. Compact 32-Entry ROB Vector-Rename Metadata Submodule
    // -------------------------------------------------------------------------
    logic                      meta_has_free;
    logic [47:0]               alloc_pnew_flat;
    logic [47:0]               alloc_pold_flat;

    logic [VEC_AREG_COUNT-1:0] ret_arat_we;
    vreg_t                     ret_arat_pnew  [VEC_AREG_COUNT];
    logic [POOL_SIZE-1:0]      ret0_pold_mask, ret0_pnew_mask;
    logic [POOL_SIZE-1:0]      ret1_pold_mask, ret1_pnew_mask;
    logic [POOL_SIZE-1:0]      rec_free_mask;
    logic [VEC_PREG_COUNT-1:0] rec_ready_mask;

    always_comb begin
        for (int g = 0; g < 8; g++) begin
            alloc_pnew_flat[g*6 +: 6] = alloc_vd_map_o[g];
            alloc_pold_flat[g*6 +: 6] = alloc_old_vd_map_o[g];
        end
    end

    fursoy_s1_vrat_meta #(
        .META_ROB_DEPTH  (VEC_ROB_DEPTH),
        .META_DEPTH      (POOL_SIZE),
        .META_AREG_COUNT (VEC_AREG_COUNT),
        .META_PREG_COUNT (VEC_PREG_COUNT)
    ) u_vrat_meta (
        .clk_i               (clk_i),
        .rst_i               (rst_i),
        .flush_valid_i       (flush_valid_i),
        .recover_valid_i     (recover_valid_i),

        .alloc_fire_i        (alloc_valid_i && alloc_dest_valid_i && (alloc_vd_cnt_i != 4'd0)),
        .alloc_rob_idx_i     (alloc_rob_idx_i),
        .alloc_vd_i          (alloc_vd_i),
        .alloc_ngroups_i     (alloc_vd_cnt_i),
        .alloc_pnew_flat_i   (alloc_pnew_flat),
        .alloc_pold_flat_i   (alloc_pold_flat),
        .meta_has_free_o     (meta_has_free),

        .retire_valid_i      (retire_valid_i),
        .retire_rob_idx_i    (retire_rob_idx_i),
        .ret_arat_we_o       (ret_arat_we),
        .ret_arat_pnew_o     (ret_arat_pnew),
        .ret0_pold_mask_o    (ret0_pold_mask),
        .ret0_pnew_mask_o    (ret0_pnew_mask),
        .ret1_pold_mask_o    (ret1_pold_mask),
        .ret1_pnew_mask_o    (ret1_pnew_mask),

        .recover_rob_valid_i (recover_rob_valid_i),
        .recover_rob_idx_i   (recover_rob_idx_i),
        .rec_free_mask_o     (rec_free_mask),
        .rec_ready_mask_o    (rec_ready_mask)
    );

    // -------------------------------------------------------------------------
    // 3. Direct Flop-Driven Free-Slot Allocation & Balanced Popcount
    // -------------------------------------------------------------------------
    logic [5:0] free_cnt_comb;
    always_comb begin : blk_fl_popcount
        logic [2:0] n_cnt [8];
        logic [3:0] b_cnt [4];
        logic [4:0] h_cnt [2];
        for (int n = 0; n < 8; n++) begin
            n_cnt[n] = {2'd0, fl_free_q[n*4 + 0]} + {2'd0, fl_free_q[n*4 + 1]} +
                       {2'd0, fl_free_q[n*4 + 2]} + {2'd0, fl_free_q[n*4 + 3]};
        end
        for (int b = 0; b < 4; b++) begin
            b_cnt[b] = {1'b0, n_cnt[2*b]} + {1'b0, n_cnt[2*b + 1]};
        end
        for (int h = 0; h < 2; h++) begin
            h_cnt[h] = {1'b0, b_cnt[2*h]} + {1'b0, b_cnt[2*h + 1]};
        end
        free_cnt_comb = {1'b0, h_cnt[0]} + {1'b0, h_cnt[1]};
    end

    assign fl_free_count_o = free_cnt_comb;
    assign alloc_ready_o   = !alloc_dest_valid_i ||
                             ((fl_cache_cnt_q >= alloc_vd_cnt_i) && meta_has_free);

    // Decode consumed mask directly from registered fl_cache_q[0..7]
    logic [POOL_SIZE-1:0] alloc_free_mask;
    always_comb begin
        alloc_free_mask = '0;
        if (alloc_valid_i && alloc_dest_valid_i) begin
            for (int g = 0; g < 8; g++) begin
                if (4'(g) < alloc_vd_cnt_i) begin
                    alloc_free_mask[fl_cache_q[g]] = 1'b1;
                end
            end
        end
    end

    // Parallel 4-Level Binary-Tree Next-8 Free-Slot Selector on (fl_free_q & ~alloc_free_mask)
    wire [POOL_SIZE-1:0] fl_avail_for_cache = fl_free_q & ~alloc_free_mask;

    logic [4:0] next_cache_idx [8];
    logic [3:0] next_cache_cnt;

    always_comb begin : blk_pick8_tree
        logic [2:0] c0 [8];
        logic [4:0] i0 [8][4];
        logic [3:0] c1 [4];
        logic [4:0] i1 [4][8];
        logic [3:0] c2 [2];
        logic [4:0] i2 [2][8];
        logic [3:0] nib;
        logic [2:0] cnt;
        logic [3:0] sum_c1, off1, off2, off3;
        logic [4:0] sum_c2, sum_c3;

        nib    = 4'd0;
        cnt    = 3'd0;
        sum_c1 = 4'd0;
        off1   = 4'd0;
        off2   = 4'd0;
        off3   = 4'd0;
        sum_c2 = 5'd0;
        sum_c3 = 5'd0;
        next_cache_cnt = 4'd0;
        for (int k = 0; k < 8; k++) next_cache_idx[k] = 5'd0;

        // Level 0: 8 x 4-bit LUTs
        for (int n = 0; n < 8; n++) begin
            nib = fl_avail_for_cache[n*4 +: 4];
            cnt = 3'd0;
            for (int k = 0; k < 4; k++) i0[n][k] = 5'd0;
            if (nib[0]) begin i0[n][cnt[1:0]] = {3'(n), 2'd0}; cnt = cnt + 3'd1; end
            if (nib[1]) begin i0[n][cnt[1:0]] = {3'(n), 2'd1}; cnt = cnt + 3'd1; end
            if (nib[2]) begin i0[n][cnt[1:0]] = {3'(n), 2'd2}; cnt = cnt + 3'd1; end
            if (nib[3]) begin i0[n][cnt[1:0]] = {3'(n), 2'd3}; cnt = cnt + 3'd1; end
            c0[n] = cnt;
        end

        // Level 1: 4 x 8-bit merges
        for (int b = 0; b < 4; b++) begin
            sum_c1 = {1'b0, c0[2*b]} + {1'b0, c0[2*b + 1]};
            c1[b]  = sum_c1;
            for (int k = 0; k < 8; k++) begin
                off1 = 4'(k) - {1'b0, c0[2*b]};
                if (4'(k) < {1'b0, c0[2*b]}) begin
                    i1[b][k] = i0[2*b][k[1:0]];
                end else begin
                    i1[b][k] = i0[2*b + 1][off1[1:0]];
                end
            end
        end

        // Level 2: 2 x 16-bit merges (capped at 8)
        for (int h = 0; h < 2; h++) begin
            sum_c2 = {1'b0, c1[2*h]} + {1'b0, c1[2*h + 1]};
            c2[h]  = (sum_c2 > 5'd8) ? 4'd8 : sum_c2[3:0];
            for (int k = 0; k < 8; k++) begin
                off2 = 4'(k) - c1[2*h];
                if (4'(k) < c1[2*h]) begin
                    i2[h][k] = i1[2*h][k[2:0]];
                end else begin
                    i2[h][k] = i1[2*h + 1][off2[2:0]];
                end
            end
        end

        // Level 3: 32-bit merge into final 8-entry cache (capped at 8)
        sum_c3         = {1'b0, c2[0]} + {1'b0, c2[1]};
        next_cache_cnt = (sum_c3 > 5'd8) ? 4'd8 : sum_c3[3:0];
        for (int k = 0; k < 8; k++) begin
            off3 = 4'(k) - c2[0];
            if (4'(k) < c2[0]) begin
                next_cache_idx[k] = i2[0][k[2:0]];
            end else begin
                next_cache_idx[k] = i2[1][off3[2:0]];
            end
        end
    end

    // -------------------------------------------------------------------------
    // 4. Combinational Source/Destination Mapping & Readiness Evaluation
    // -------------------------------------------------------------------------
    wire [VEC_PREG_COUNT-1:0] eff_vrf_ready = vrf_ready_q | wb_v_mask_i;

    always_comb begin
        logic [4:0] vd_a, vs1_a, vs2_a;
        vd_a  = 5'd0;
        vs1_a = 5'd0;
        vs2_a = 5'd0;

        alloc_vm_preg_o  = srat_q[0];
        alloc_vm_ready_o = eff_vrf_ready[srat_q[0]];

        for (int g = 0; g < 8; g++) begin
            vd_a  = alloc_vd_i  + 5'(g);
            vs1_a = alloc_vs1_i + 5'(g);
            vs2_a = alloc_vs2_i + 5'(g);

            alloc_old_vd_map_o[g] = srat_q[vd_a];
            alloc_vs1_map_o[g]    = srat_q[vs1_a];
            alloc_vs2_map_o[g]    = srat_q[vs2_a];

            if (alloc_dest_valid_i && (4'(g) < alloc_vd_cnt_i)) begin
                alloc_vd_map_o[g] = vreg_t'({1'b1, fl_cache_q[g]});
            end else begin
                alloc_vd_map_o[g] = srat_q[vd_a];
            end

            alloc_old_vd_ready_o[g] = (4'(g) < alloc_vd_cnt_i)  ? eff_vrf_ready[srat_q[vd_a]]  : 1'b1;
            alloc_vs1_ready_o[g]    = (4'(g) < alloc_vs1_cnt_i) ? eff_vrf_ready[srat_q[vs1_a]] : 1'b1;
            alloc_vs2_ready_o[g]    = (4'(g) < alloc_vs2_cnt_i) ? eff_vrf_ready[srat_q[vs2_a]] : 1'b1;
        end
    end

    // -------------------------------------------------------------------------
    // 5. Post-Rename SRAT Computation for Checkpoint & Next-Cycle SRAT
    // -------------------------------------------------------------------------
    vreg_t post_uop0_srat [VEC_AREG_COUNT];
    vreg_t post_both_srat [VEC_AREG_COUNT];

    always_comb begin
        logic [4:0] dst_a;
        dst_a = 5'd0;
        for (int r = 0; r < VEC_AREG_COUNT; r++) begin
            post_uop0_srat[r] = srat_q[r];
            post_both_srat[r] = srat_q[r];
        end

        if (alloc_valid_i && alloc_dest_valid_i) begin
            for (int g = 0; g < 8; g++) begin
                dst_a = alloc_vd_i + 5'(g);
                if (4'(g) < alloc_vd_cnt_i) begin
                    post_both_srat[dst_a] = alloc_vd_map_o[g];
                    if (!alloc_slot_is_1_i) begin
                        post_uop0_srat[dst_a] = alloc_vd_map_o[g];
                    end
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // 6. Retirement / Recovery / Flush Free-Bitmap Calculation
    //    Single 2:1 mux for arat_next + 2-level ordered flush_free_mask.
    // -------------------------------------------------------------------------
    vreg_t                arat_next [VEC_AREG_COUNT];
    logic [POOL_SIZE-1:0] retire_free_mask;
    logic [POOL_SIZE-1:0] base_flush_free_mask;
    logic [POOL_SIZE-1:0] flush_free_mask;

    always_comb begin : blk_arat_next
        for (int r = 0; r < VEC_AREG_COUNT; r++) begin
            arat_next[r] = ret_arat_we[r] ? ret_arat_pnew[r] : arat_q[r];
        end
    end

    always_comb begin : blk_base_flush_mask
        logic [POOL_SIZE-1:0] m0;
        base_flush_free_mask = {POOL_SIZE{1'b1}};
        for (int r = 0; r < VEC_AREG_COUNT; r++) begin
            if (arat_q[r][5]) begin
                base_flush_free_mask[arat_q[r][4:0]] = 1'b0;
            end
        end
        retire_free_mask = ret0_pold_mask | ret1_pold_mask;
        m0               = (base_flush_free_mask | ret0_pold_mask) & ~ret0_pnew_mask;
        flush_free_mask  = (m0 | ret1_pold_mask) & ~ret1_pnew_mask;
    end

    assign arat_vec_o = arat_q;

    // -------------------------------------------------------------------------
    // 7. Sequential Architectural & Speculative State Updates
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            for (int r = 0; r < VEC_AREG_COUNT; r++) begin
                srat_q[r] <= vreg_t'(r);
                arat_q[r] <= vreg_t'(r);
                for (int c = 0; c < VEC_CHKPT_COUNT; c++) begin
                    chkpt_srat_q[c][r] <= vreg_t'(r);
                end
            end
            fl_free_q      <= {POOL_SIZE{1'b1}};
            vrf_ready_q    <= {VEC_PREG_COUNT{1'b1}};
            fl_cache_cnt_q <= 4'd8;
            for (int g = 0; g < 8; g++) begin
                fl_cache_q[g] <= 5'(g);
            end
        end else begin
            for (int r = 0; r < VEC_AREG_COUNT; r++) begin
                arat_q[r] <= arat_next[r];
            end

            if (flush_valid_i) begin
                for (int r = 0; r < VEC_AREG_COUNT; r++) begin
                    srat_q[r] <= arat_next[r];
                end
                fl_free_q      <= flush_free_mask;
                vrf_ready_q    <= {VEC_PREG_COUNT{1'b1}};
                fl_cache_cnt_q <= 4'd0;
                for (int g = 0; g < 8; g++) begin
                    fl_cache_q[g] <= 5'd0;
                end
            end else begin
                fl_free_q      <= (fl_free_q & ~alloc_free_mask) | retire_free_mask | rec_free_mask;
                fl_cache_cnt_q <= next_cache_cnt;
                for (int g = 0; g < 8; g++) begin
                    fl_cache_q[g] <= next_cache_idx[g];
                end

                begin : blk_vrf_ready
                    logic [VEC_PREG_COUNT-1:0] nxt_rdy;
                    nxt_rdy = vrf_ready_q | wb_v_mask_i | rec_ready_mask;
                    if (alloc_valid_i && alloc_dest_valid_i) begin
                        for (int g = 0; g < 8; g++) begin
                            if (4'(g) < alloc_vd_cnt_i) begin
                                nxt_rdy[alloc_vd_map_o[g]] = 1'b0;
                            end
                        end
                    end
                    vrf_ready_q <= nxt_rdy;
                end

                if (recover_valid_i) begin
                    for (int r = 0; r < VEC_AREG_COUNT; r++) begin
                        srat_q[r] <= chkpt_srat_q[recover_chkpt_id_i][r];
                    end
                end else begin
                    for (int r = 0; r < VEC_AREG_COUNT; r++) begin
                        srat_q[r] <= post_both_srat[r];
                    end

                    if (chkpt_alloc_valid_i[0]) begin
                        for (int r = 0; r < VEC_AREG_COUNT; r++) begin
                            chkpt_srat_q[chkpt_alloc_id_i[0]][r] <= post_uop0_srat[r];
                        end
                    end
                    if (chkpt_alloc_valid_i[1]) begin
                        for (int r = 0; r < VEC_AREG_COUNT; r++) begin
                            chkpt_srat_q[chkpt_alloc_id_i[1]][r] <= post_uop0_srat[r];
                        end
                    end
                end
            end
        end
    end

endmodule
/* verilator lint_on UNUSEDSIGNAL */

`endif // FURSOY_S1_VRAT_SV
