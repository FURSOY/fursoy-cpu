`ifndef FURSOY_S1_MEM_IQ_SV
`define FURSOY_S1_MEM_IQ_SV

// =============================================================================
// Fursoy Slice-1 Memory Issue Queue (MemIQ) — Milestone 3
// =============================================================================
// 12-entry out-of-order issue queue for memory micro-operations (Loads, Stores,
// AMOs, FENCEs).
// Reference: docs/architecture/slice1-m3-memory-v1.md Section 4
//
// Key Features:
// - 2-wide dispatch allocation atomic with M1 rename permits.
// - Decoupled store data: Store AGU issues with prs1 (base) ready only.
// - Wrap-safe circular ROB age selection via rob_dist.
// - Tag wakeup snoop from Port 0, Port 1, and Port 2 validated writebacks.
// - Instantaneous branch squash and full flush recovery.
// =============================================================================

`include "fursoy_s1_pkg.sv"

module fursoy_s1_mem_iq
    import fursoy_s1_pkg::*;
(
    input  logic              clk_i,
    input  logic              rst_i,
    input  logic              flush_valid_i,
    input  logic              recover_valid_i,
    input  rob_idx_t          recover_rob_idx_i,
    input  rob_idx_t          rob_head_i,

    // Dispatch Handshake & Readiness
    output logic [1:0]        mem_ready_o,
    input  logic [1:0]        rename_ack_i,

    // Uop 0 Dispatch
    input  logic              uop0_valid_i,
    input  uop_class_t        uop0_class_i,
    input  uop_subop_t        uop0_subop_i,
    input  mem_size_t         uop0_size_i,
    input  logic              uop0_sign_ext_i,
    input  logic [63:0]       uop0_imm_i,
    input  preg_t             uop0_prs1_i,
    input  logic              uop0_prs1_ready_i,
    input  preg_t             uop0_prs2_i,
    input  logic              uop0_prs2_ready_i,
    input  preg_t             uop0_pnew_i,
    input  rob_idx_t          uop0_rob_idx_i,
    input  rob_epoch_t        uop0_rob_epoch_i,
    input  lq_idx_t           uop0_lq_idx_i,
    input  sq_idx_t           uop0_sq_idx_i,
    input  logic [63:0]       uop0_pc_i,
    input  logic              uop0_replay_safe_i,

    // Uop 1 Dispatch
    input  logic              uop1_valid_i,
    input  uop_class_t        uop1_class_i,
    input  uop_subop_t        uop1_subop_i,
    input  mem_size_t         uop1_size_i,
    input  logic              uop1_sign_ext_i,
    input  logic [63:0]       uop1_imm_i,
    input  preg_t             uop1_prs1_i,
    input  logic              uop1_prs1_ready_i,
    input  preg_t             uop1_prs2_i,
    input  logic              uop1_prs2_ready_i,
    input  preg_t             uop1_pnew_i,
    input  rob_idx_t          uop1_rob_idx_i,
    input  rob_epoch_t        uop1_rob_epoch_i,
    input  lq_idx_t           uop1_lq_idx_i,
    input  sq_idx_t           uop1_sq_idx_i,
    input  logic [63:0]       uop1_pc_i,
    input  logic              uop1_replay_safe_i,

    // Validated Writeback Tag Snoop for Wakeup (WB0, WB1, WB2, WB3)
    input  logic              wb0_valid_i,
    input  logic              wb0_comp_ack_i,
    input  preg_t             wb0_pnew_i,

    input  logic              wb1_valid_i,
    input  logic              wb1_comp_ack_i,
    input  preg_t             wb1_pnew_i,

    input  logic              wb2_valid_i,
    input  logic              wb2_comp_ack_i,
    input  logic              wb2_comp_exception_i,
    input  preg_t             wb2_pnew_i,

    input  logic              wb3_valid_i,
    input  logic              wb3_comp_ack_i,
    input  logic              wb3_comp_exception_i,
    input  preg_t             wb3_pnew_i,

    // Slice-3A S3A-M3b Deterministic 1-Cycle Back-to-Back ALU->AGU Wakeup
    input  logic              rf0_wake_valid_i,
    input  preg_t             rf0_wake_pnew_i,
    input  logic              rf1_wake_valid_i,
    input  preg_t             rf1_wake_pnew_i,

    // S4-M2: 2-Cycle Speculative M1 Load->AGU Pointer-Chase Wakeup (hit-verified at M2)
    input  logic              ld_m1_wake0_valid_i,
    input  preg_t             ld_m1_wake0_pnew_i,
    input  logic              ld_m1_wake1_valid_i,
    input  preg_t             ld_m1_wake1_pnew_i,

    // Port 2 & Port 3 AGU Stall / Hold
    input  logic              port2_busy_i,
    input  logic              port3_busy_i,

    // Port 2 Issue Output (AGU0: Loads, Stores, AMOs, Fences)
    output logic              issue0_valid_o,
    output memiq_entry_t      issue0_uop_o,

    // Port 3 Issue Output (AGU1: Loads strictly)
    output logic              issue1_valid_o,
    output memiq_entry_t      issue1_uop_o,

    // Diagnostics
    output logic [MEM_IQ_DEPTH-1:0] diag_valid_mask_o,
    output logic [MEM_IQ_DEPTH-1:0] diag_ready_mask_o,
    output logic [MEM_IQ_IDX_W:0]   free_count_o,
    output logic [MEM_IQ_IDX_W:0]   count_o
);

    localparam int unsigned MEM_IQ_CNT_W = MEM_IQ_IDX_W + 1;
    typedef logic [MEM_IQ_IDX_W-1:0] memiq_slot_t;

    // -------------------------------------------------------------------------
    // Storage Array (MEM_IQ_DEPTH entries)
    // -------------------------------------------------------------------------
    memiq_entry_t entries_q [MEM_IQ_DEPTH];

    // S4-M2: 1-cycle M1->M2 speculative load wakeup metadata (hit-verified by wb2/wb3 before issue_fire!)
    logic [1:0] prs1_spec_m2_q [MEM_IQ_DEPTH];
    logic [1:0] spec_m2_valid_q;
    preg_t      spec_m2_pnew_q [2];

    // -------------------------------------------------------------------------
    // Issue Readiness Evaluation (Section 4.3 & 7.3)
    // -------------------------------------------------------------------------
    // Loads require prs1 (base) ready.
    // Stores require prs1 (base) ready (prs2 data decoupled).
    // FENCE / AMO require prs1 ready.
    logic [MEM_IQ_DEPTH-1:0] can_issue;

    always_comb begin
        for (int i = 0; i < MEM_IQ_DEPTH; i++) begin
            if (entries_q[i].valid && !entries_q[i].addr_issued) begin
                can_issue[i] = entries_q[i].prs1_ready || (|prs1_spec_m2_q[i]);
            end else begin
                can_issue[i] = 1'b0;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Oldest-Ready Arbiter via wrap-safe rob_dist & Dual-Issue Selection Matrix
    // Reference: docs/architecture/slice1-m7-multibank-l1d-v1.md Section 5.2
    // -------------------------------------------------------------------------
    // Dual-Issue Age-Matrix Arbiter (Slice-3A S3A-M1a: Registered 32x32 Age Matrix)
    // age_col_q[j][i] == 1 iff valid entry i was allocated strictly older than j.
    // Preserves Table 5.2 port-assignment rules bit-for-bit with zero rob_dist
    // arithmetic on the select path.
    // -------------------------------------------------------------------------
    logic [MEM_IQ_DEPTH-1:0] age_col_q [MEM_IQ_DEPTH];
    logic [MEM_IQ_DEPTH-1:0] is_load_vec, is_store_vec, is_ser_vec;
    logic [MEM_IQ_DEPTH-1:0] entry_squashed;

    always_comb begin
        for (int i = 0; i < MEM_IQ_DEPTH; i++) begin
            is_load_vec[i]    = (entries_q[i].uop_class == UOP_LOAD);
            is_store_vec[i]   = (entries_q[i].uop_class == UOP_STORE);
            is_ser_vec[i]     = (entries_q[i].uop_class == UOP_AMO) || (entries_q[i].uop_class == UOP_FENCE);
            entry_squashed[i] = recover_valid_i && entries_q[i].valid &&
                                (rob_dist(entries_q[i].rob_idx, rob_head_i) > rob_dist(recover_rob_idx_i, rob_head_i));
        end
    end

    // Step 1 & 2: Exact oldest (cand0_oh) and second-oldest (cand1_oh) ready entries
    logic [MEM_IQ_DEPTH-1:0] cand0_oh;
    logic [MEM_IQ_DEPTH-1:0] can_issue_rem;
    logic [MEM_IQ_DEPTH-1:0] cand1_oh;

    always_comb begin
        for (int i = 0; i < MEM_IQ_DEPTH; i++) begin
            cand0_oh[i] = can_issue[i] && ((age_col_q[i] & can_issue) == {MEM_IQ_DEPTH{1'b0}});
        end
        can_issue_rem = can_issue & ~cand0_oh;
        for (int i = 0; i < MEM_IQ_DEPTH; i++) begin
            cand1_oh[i] = can_issue_rem[i] && ((age_col_q[i] & can_issue_rem) == {MEM_IQ_DEPTH{1'b0}});
        end
    end

    wire cand0_valid    = |cand0_oh;
    wire cand1_valid    = |cand1_oh;
    wire cand0_is_load  = |(cand0_oh & is_load_vec);
    wire cand0_is_store = |(cand0_oh & is_store_vec);
    wire cand0_is_ser   = |(cand0_oh & is_ser_vec);
    wire cand1_is_load  = |(cand1_oh & is_load_vec);
    wire cand1_is_store = |(cand1_oh & is_store_vec);
    wire cand1_is_ser   = |(cand1_oh & is_ser_vec);

    // Step 3: Port Assignment following Section 5.2 & Table 5.2 (one-hot)
    logic [MEM_IQ_DEPTH-1:0] sel_p2_oh, sel_p3_oh;

    always_comb begin
        sel_p2_oh = '0;
        sel_p3_oh = '0;

        if (cand0_valid && cand1_valid) begin
            if (cand0_is_ser) begin
                // Row 5: AMO / FENCE (A0) issues strictly as singleton on Port 2
                sel_p2_oh = cand0_oh;
            end else if (cand0_is_store && cand1_is_load) begin
                // Row 3: Store (cand0) + Load (cand1) -> Store to Port 2, Load to Port 3
                sel_p2_oh = cand0_oh;
                sel_p3_oh = cand1_oh;
            end else if (cand0_is_load && cand1_is_store) begin
                // Row 2: Load (cand0) + Store (cand1) -> Store to Port 2, Load to Port 3
                sel_p2_oh = cand1_oh;
                sel_p3_oh = cand0_oh;
            end else if (cand0_is_load && cand1_is_load) begin
                // Row 1: Dual Loads -> Older load to Port 2, younger load to Port 3
                sel_p2_oh = cand0_oh;
                sel_p3_oh = cand1_oh;
            end else if (cand0_is_store && (cand1_is_store || cand1_is_ser)) begin
                // Row 4: Two stores -> Only older store to Port 2
                sel_p2_oh = cand0_oh;
            end else if (cand0_is_load && cand1_is_ser) begin
                // Load older than serialized AMO/FENCE -> Load to Port 2, AMO remains queued
                sel_p2_oh = cand0_oh;
            end else begin
                sel_p2_oh = cand0_oh;
            end
        end else if (cand0_valid) begin
            // Case 4: Single ready candidate
            if (cand0_is_load && port2_busy_i && !port3_busy_i) begin
                sel_p3_oh = cand0_oh;
            end else begin
                sel_p2_oh = cand0_oh;
            end
        end
    end

    wire sel_p2_valid = |sel_p2_oh;
    wire sel_p3_valid = |sel_p3_oh;

    // Squash & M2 speculative load-hit verification checks
    wire wb0_match = wb0_valid_i && wb0_comp_ack_i && (wb0_pnew_i != preg_t'(0));
    wire wb1_match = wb1_valid_i && wb1_comp_ack_i && (wb1_pnew_i != preg_t'(0));
    // Faulting loads do NOT wake dependent uops (Section 3.2, 17.3)
    wire wb2_match = wb2_valid_i && wb2_comp_ack_i && !wb2_comp_exception_i && (wb2_pnew_i != preg_t'(0));
    wire wb3_match = wb3_valid_i && wb3_comp_ack_i && !wb3_comp_exception_i && (wb3_pnew_i != preg_t'(0));
    wire rf0_match = rf0_wake_valid_i && (rf0_wake_pnew_i != preg_t'(0));
    wire rf1_match = rf1_wake_valid_i && (rf1_wake_pnew_i != preg_t'(0));
    wire ld_m1_w0  = ld_m1_wake0_valid_i && (ld_m1_wake0_pnew_i != preg_t'(0));
    wire ld_m1_w1  = ld_m1_wake1_valid_i && (ld_m1_wake1_pnew_i != preg_t'(0));

    wire [1:0] spec_m2_hit = {
        spec_m2_valid_q[1] && ((wb2_match && (wb2_pnew_i == spec_m2_pnew_q[1])) ||
                               (wb3_match && (wb3_pnew_i == spec_m2_pnew_q[1]))),
        spec_m2_valid_q[0] && ((wb2_match && (wb2_pnew_i == spec_m2_pnew_q[0])) ||
                               (wb3_match && (wb3_pnew_i == spec_m2_pnew_q[0])))
    };

    logic [MEM_IQ_DEPTH-1:0] entry_spec_ok;
    always_comb begin
        for (int i = 0; i < MEM_IQ_DEPTH; i++) begin
            entry_spec_ok[i] = entries_q[i].prs1_ready || ((prs1_spec_m2_q[i] & ~spec_m2_hit) == 2'b00);
        end
    end

    wire p2_squashed = |(sel_p2_oh & entry_squashed);
    wire p3_squashed = |(sel_p3_oh & entry_squashed);
    wire p2_spec_ok  = |(sel_p2_oh & entry_spec_ok);
    wire p3_spec_ok  = |(sel_p3_oh & entry_spec_ok);

    // Issue fires (speculative M1-woken ops only fire if their M2 load hit & bypassed wb2/wb3_data!)
    wire issue0_fire = sel_p2_valid && !port2_busy_i && !flush_valid_i && !p2_squashed && p2_spec_ok;
    wire issue1_fire = sel_p3_valid && !port3_busy_i && !flush_valid_i && !p3_squashed && p3_spec_ok;

    // Balanced 32:1 one-hot OR-tree payload muxes (3 levels: 32 -> 8 -> 2 -> 1)
    memiq_entry_t issue0_uop_w, issue1_uop_w;

    always_comb begin : blk_memiq_mux0
        memiq_entry_t l1 [8];
        memiq_entry_t l2 [2];
        for (int g = 0; g < 8; g++) begin
            l1[g] = (sel_p2_oh[g*4 + 0] ? entries_q[g*4 + 0] : '0) |
                    (sel_p2_oh[g*4 + 1] ? entries_q[g*4 + 1] : '0) |
                    (sel_p2_oh[g*4 + 2] ? entries_q[g*4 + 2] : '0) |
                    (sel_p2_oh[g*4 + 3] ? entries_q[g*4 + 3] : '0);
        end
        l2[0]        = l1[0] | l1[1] | l1[2] | l1[3];
        l2[1]        = l1[4] | l1[5] | l1[6] | l1[7];
        issue0_uop_w = l2[0] | l2[1];
    end

    always_comb begin : blk_memiq_mux1
        memiq_entry_t l1 [8];
        memiq_entry_t l2 [2];
        for (int g = 0; g < 8; g++) begin
            l1[g] = (sel_p3_oh[g*4 + 0] ? entries_q[g*4 + 0] : '0) |
                    (sel_p3_oh[g*4 + 1] ? entries_q[g*4 + 1] : '0) |
                    (sel_p3_oh[g*4 + 2] ? entries_q[g*4 + 2] : '0) |
                    (sel_p3_oh[g*4 + 3] ? entries_q[g*4 + 3] : '0);
        end
        l2[0]        = l1[0] | l1[1] | l1[2] | l1[3];
        l2[1]        = l1[4] | l1[5] | l1[6] | l1[7];
        issue1_uop_w = l2[0] | l2[1];
    end

    assign issue0_valid_o = issue0_fire;
    assign issue0_uop_o   = issue0_uop_w;

    assign issue1_valid_o = issue1_fire;
    assign issue1_uop_o   = issue1_uop_w;

    // -------------------------------------------------------------------------
    // Occupancy, Capacity & Allocation Slots Finder
    // Slice-3A S3A-M1a (§3.1.1): Decouple slot_free / free_count_o / mem_ready_o
    // from combinational issue0_fire / issue1_fire (slot_free[i] = !entries_q[i].valid).
    // Parallel LSB-first (alloc_slot0) and MSB-first (alloc_slot1) binary trees.
    // -------------------------------------------------------------------------
    logic [MEM_IQ_DEPTH-1:0] slot_free;
    logic [MEM_IQ_CNT_W-1:0] free_count;
    logic [MEM_IQ_CNT_W-1:0] count;
    memiq_slot_t             alloc_slot0, alloc_slot1;
    logic                    slot0_found, slot1_found;

    always_comb begin : blk_memiq_alloc
        logic [2:0] n_cnt [8];
        logic [3:0] b_cnt [4];
        logic [4:0] h_cnt [2];

        logic [7:0] lo_nv, hi_nv;
        logic [1:0] lo_ni [8], hi_ni [8];
        logic [3:0] lo_bv, hi_bv;
        logic [2:0] lo_bi [4], hi_bi [4];
        logic       lo_hv0, hi_hv1;
        logic [3:0] lo_hi [2], hi_hi [2];

        for (int i = 0; i < MEM_IQ_DEPTH; i++) begin
            slot_free[i] = !entries_q[i].valid;
        end

        // Balanced 32-bit popcount tree
        for (int n = 0; n < 8; n++) begin
            logic [3:0] nib;
            nib = slot_free[n*4 +: 4];
            n_cnt[n] = {2'd0, nib[0]} + {2'd0, nib[1]} + {2'd0, nib[2]} + {2'd0, nib[3]};

            lo_nv[n] = |nib;
            if      (nib[0]) lo_ni[n] = 2'd0;
            else if (nib[1]) lo_ni[n] = 2'd1;
            else if (nib[2]) lo_ni[n] = 2'd2;
            else             lo_ni[n] = 2'd3;

            hi_nv[n] = |nib;
            if      (nib[3]) hi_ni[n] = 2'd3;
            else if (nib[2]) hi_ni[n] = 2'd2;
            else if (nib[1]) hi_ni[n] = 2'd1;
            else             hi_ni[n] = 2'd0;
        end
        for (int b = 0; b < 4; b++) begin
            b_cnt[b] = {1'b0, n_cnt[2*b]} + {1'b0, n_cnt[2*b + 1]};
            lo_bv[b] = lo_nv[2*b] | lo_nv[2*b + 1];
            lo_bi[b] = lo_nv[2*b] ? {1'b0, lo_ni[2*b]} : {1'b1, lo_ni[2*b + 1]};
            hi_bv[b] = hi_nv[2*b] | hi_nv[2*b + 1];
            hi_bi[b] = hi_nv[2*b + 1] ? {1'b1, hi_ni[2*b + 1]} : {1'b0, hi_ni[2*b]};
        end
        for (int h = 0; h < 2; h++) begin
            h_cnt[h] = {1'b0, b_cnt[2*h]} + {1'b0, b_cnt[2*h + 1]};
            lo_hi[h] = lo_bv[2*h] ? {1'b0, lo_bi[2*h]} : {1'b1, lo_bi[2*h + 1]};
            hi_hi[h] = hi_bv[2*h + 1] ? {1'b1, hi_bi[2*h + 1]} : {1'b0, hi_bi[2*h]};
        end
        lo_hv0 = lo_bv[0] | lo_bv[1];
        hi_hv1 = hi_bv[2] | hi_bv[3];

        free_count  = {1'b0, h_cnt[0]} + {1'b0, h_cnt[1]};
        count       = MEM_IQ_CNT_W'(MEM_IQ_DEPTH) - free_count;
        alloc_slot0 = lo_hv0 ? {1'b0, lo_hi[0]} : {1'b1, lo_hi[1]};
        alloc_slot1 = hi_hv1 ? {1'b1, hi_hi[1]} : {1'b0, hi_hi[0]};
        slot0_found = (free_count >= MEM_IQ_CNT_W'(1));
        slot1_found = (free_count >= MEM_IQ_CNT_W'(2));
    end

    assign count_o        = count;
    assign free_count_o   = free_count;
    assign mem_ready_o[0] = slot0_found && !flush_valid_i;
    assign mem_ready_o[1] = slot1_found && !flush_valid_i;

    // Allocation Fires
    wire uop0_is_mem = (uop0_class_i == UOP_LOAD) || (uop0_class_i == UOP_STORE) ||
                       (uop0_class_i == UOP_AMO)  || (uop0_class_i == UOP_FENCE);
    wire uop1_is_mem = (uop1_class_i == UOP_LOAD) || (uop1_class_i == UOP_STORE) ||
                       (uop1_class_i == UOP_AMO)  || (uop1_class_i == UOP_FENCE);

    wire uop0_v_mem  = uop0_valid_i && uop0_is_mem;

    memiq_slot_t alloc_slot1_eff;
    assign alloc_slot1_eff = uop0_v_mem ? alloc_slot1 : alloc_slot0;
    wire   slot1_found_eff = uop0_v_mem ? slot1_found : slot0_found;

    wire alloc0_fire = uop0_v_mem && rename_ack_i[0] && !flush_valid_i && slot0_found;
    wire alloc1_fire = uop1_valid_i && uop1_is_mem && rename_ack_i[1] && !flush_valid_i && slot1_found_eff;

    // Diagnostics
    always_comb begin
        for (int i = 0; i < MEM_IQ_DEPTH; i++) begin
            diag_valid_mask_o[i] = entries_q[i].valid;
            diag_ready_mask_o[i] = can_issue[i];
        end
    end

    // -------------------------------------------------------------------------
    // Sequential State Update & Tag Wakeup Snooping (Per-Slot Generate)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin
        if (rst_i || flush_valid_i) begin
            spec_m2_valid_q   <= 2'b00;
            spec_m2_pnew_q[0] <= preg_t'(0);
            spec_m2_pnew_q[1] <= preg_t'(0);
        end else begin
            spec_m2_valid_q   <= {ld_m1_w1, ld_m1_w0};
            spec_m2_pnew_q[0] <= ld_m1_wake0_pnew_i;
            spec_m2_pnew_q[1] <= ld_m1_wake1_pnew_i;
        end
    end

    wire uop0_init_prs1_ready = uop0_prs1_ready_i || (uop0_prs1_i == preg_t'(0)) ||
        (wb0_match && (wb0_pnew_i == uop0_prs1_i)) ||
        (wb1_match && (wb1_pnew_i == uop0_prs1_i)) ||
        (wb2_match && (wb2_pnew_i == uop0_prs1_i)) ||
        (wb3_match && (wb3_pnew_i == uop0_prs1_i)) ||
        (rf0_match && (rf0_wake_pnew_i == uop0_prs1_i)) ||
        (rf1_match && (rf1_wake_pnew_i == uop0_prs1_i));
    wire uop0_init_prs2_ready = uop0_prs2_ready_i || (uop0_prs2_i == preg_t'(0)) ||
        (wb0_match && (wb0_pnew_i == uop0_prs2_i)) ||
        (wb1_match && (wb1_pnew_i == uop0_prs2_i)) ||
        (wb2_match && (wb2_pnew_i == uop0_prs2_i)) ||
        (wb3_match && (wb3_pnew_i == uop0_prs2_i)) ||
        (rf0_match && (rf0_wake_pnew_i == uop0_prs2_i)) ||
        (rf1_match && (rf1_wake_pnew_i == uop0_prs2_i));
    wire uop1_init_prs1_ready = uop1_prs1_ready_i || (uop1_prs1_i == preg_t'(0)) ||
        (wb0_match && (wb0_pnew_i == uop1_prs1_i)) ||
        (wb1_match && (wb1_pnew_i == uop1_prs1_i)) ||
        (wb2_match && (wb2_pnew_i == uop1_prs1_i)) ||
        (wb3_match && (wb3_pnew_i == uop1_prs1_i)) ||
        (rf0_match && (rf0_wake_pnew_i == uop1_prs1_i)) ||
        (rf1_match && (rf1_wake_pnew_i == uop1_prs1_i));
    wire uop1_init_prs2_ready = uop1_prs2_ready_i || (uop1_prs2_i == preg_t'(0)) ||
        (wb0_match && (wb0_pnew_i == uop1_prs2_i)) ||
        (wb1_match && (wb1_pnew_i == uop1_prs2_i)) ||
        (wb2_match && (wb2_pnew_i == uop1_prs2_i)) ||
        (wb3_match && (wb3_pnew_i == uop1_prs2_i)) ||
        (rf0_match && (rf0_wake_pnew_i == uop1_prs2_i)) ||
        (rf1_match && (rf1_wake_pnew_i == uop1_prs2_i));

    wire [1:0] uop0_init_p1_sm2 = uop0_init_prs1_ready ? 2'b00 :
        {(ld_m1_w1 && (uop0_prs1_i == ld_m1_wake1_pnew_i)), (ld_m1_w0 && (uop0_prs1_i == ld_m1_wake0_pnew_i))};
    wire [1:0] uop1_init_p1_sm2 = uop1_init_prs1_ready ? 2'b00 :
        {(ld_m1_w1 && (uop1_prs1_i == ld_m1_wake1_pnew_i)), (ld_m1_w0 && (uop1_prs1_i == ld_m1_wake0_pnew_i))};

    // Surviving valid mask for age matrix updates
    logic [MEM_IQ_DEPTH-1:0] surv_valid_mask;
    logic [MEM_IQ_DEPTH-1:0] alloc0_oh_mask;
    always_comb begin
        alloc0_oh_mask = '0;
        if (alloc0_fire) alloc0_oh_mask[alloc_slot0] = 1'b1;
        for (int i = 0; i < MEM_IQ_DEPTH; i++) begin
            surv_valid_mask[i] = entries_q[i].valid &&
                                 !(issue0_fire && sel_p2_oh[i]) &&
                                 !(issue1_fire && sel_p3_oh[i]) &&
                                 !entry_squashed[i];
        end
    end

    generate
        for (genvar gi = 0; gi < MEM_IQ_DEPTH; gi++) begin : gen_memiq_slot
            localparam memiq_slot_t SLOT_IDX = memiq_slot_t'(gi);
            wire slot_dealloc = (issue0_fire && sel_p2_oh[gi]) || (issue1_fire && sel_p3_oh[gi]);
            wire slot_alloc0  = alloc0_fire && (alloc_slot0 == SLOT_IDX);
            wire slot_alloc1  = alloc1_fire && (alloc_slot1_eff == SLOT_IDX);
            wire slot_wake_p1 = (wb0_match && (wb0_pnew_i == entries_q[gi].prs1)) ||
                                (wb1_match && (wb1_pnew_i == entries_q[gi].prs1)) ||
                                (wb2_match && (wb2_pnew_i == entries_q[gi].prs1)) ||
                                (wb3_match && (wb3_pnew_i == entries_q[gi].prs1)) ||
                                (rf0_match && (rf0_wake_pnew_i == entries_q[gi].prs1)) ||
                                (rf1_match && (rf1_wake_pnew_i == entries_q[gi].prs1));
            wire slot_wake_p2 = (wb0_match && (wb0_pnew_i == entries_q[gi].prs2)) ||
                                (wb1_match && (wb1_pnew_i == entries_q[gi].prs2)) ||
                                (wb2_match && (wb2_pnew_i == entries_q[gi].prs2)) ||
                                (wb3_match && (wb3_pnew_i == entries_q[gi].prs2)) ||
                                (rf0_match && (rf0_wake_pnew_i == entries_q[gi].prs2)) ||
                                (rf1_match && (rf1_wake_pnew_i == entries_q[gi].prs2));

            wire [1:0] slot_p1_sm2_n = (entries_q[gi].prs1_ready || slot_wake_p1) ? 2'b00 :
                                       {(ld_m1_w1 && (entries_q[gi].prs1 == ld_m1_wake1_pnew_i)),
                                        (ld_m1_w0 && (entries_q[gi].prs1 == ld_m1_wake0_pnew_i))};

            always_ff @(posedge clk_i) begin
                if (rst_i || flush_valid_i) begin
                    entries_q[gi]      <= '0;
                    age_col_q[gi]      <= '0;
                    prs1_spec_m2_q[gi] <= 2'b00;
                end else if (slot_alloc1) begin
                    age_col_q[gi]               <= surv_valid_mask | alloc0_oh_mask;
                    prs1_spec_m2_q[gi]          <= uop1_init_p1_sm2;
                    entries_q[gi].valid         <= 1'b1;
                    entries_q[gi].uop_class     <= uop1_class_i;
                    entries_q[gi].sub_op        <= uop1_subop_i;
                    entries_q[gi].size          <= uop1_size_i;
                    entries_q[gi].sign_ext      <= uop1_sign_ext_i;
                    entries_q[gi].imm           <= uop1_imm_i;
                    entries_q[gi].prs1          <= uop1_prs1_i;
                    entries_q[gi].prs1_ready    <= uop1_init_prs1_ready;
                    entries_q[gi].prs2          <= uop1_prs2_i;
                    entries_q[gi].prs2_ready    <= uop1_init_prs2_ready;
                    entries_q[gi].pnew          <= uop1_pnew_i;
                    entries_q[gi].rob_idx       <= uop1_rob_idx_i;
                    entries_q[gi].rob_epoch     <= uop1_rob_epoch_i;
                    entries_q[gi].lq_idx        <= uop1_lq_idx_i;
                    entries_q[gi].sq_idx        <= uop1_sq_idx_i;
                    entries_q[gi].pc            <= uop1_pc_i;
                    entries_q[gi].addr_issued   <= 1'b0;
                    entries_q[gi].replay_safe   <= uop1_replay_safe_i;
                end else if (slot_alloc0) begin
                    age_col_q[gi]               <= surv_valid_mask;
                    prs1_spec_m2_q[gi]          <= uop0_init_p1_sm2;
                    entries_q[gi].valid         <= 1'b1;
                    entries_q[gi].uop_class     <= uop0_class_i;
                    entries_q[gi].sub_op        <= uop0_subop_i;
                    entries_q[gi].size          <= uop0_size_i;
                    entries_q[gi].sign_ext      <= uop0_sign_ext_i;
                    entries_q[gi].imm           <= uop0_imm_i;
                    entries_q[gi].prs1          <= uop0_prs1_i;
                    entries_q[gi].prs1_ready    <= uop0_init_prs1_ready;
                    entries_q[gi].prs2          <= uop0_prs2_i;
                    entries_q[gi].prs2_ready    <= uop0_init_prs2_ready;
                    entries_q[gi].pnew          <= uop0_pnew_i;
                    entries_q[gi].rob_idx       <= uop0_rob_idx_i;
                    entries_q[gi].rob_epoch     <= uop0_rob_epoch_i;
                    entries_q[gi].lq_idx        <= uop0_lq_idx_i;
                    entries_q[gi].sq_idx        <= uop0_sq_idx_i;
                    entries_q[gi].pc            <= uop0_pc_i;
                    entries_q[gi].addr_issued   <= 1'b0;
                    entries_q[gi].replay_safe   <= uop0_replay_safe_i;
                end else begin
                    age_col_q[gi] <= age_col_q[gi] & surv_valid_mask;
                    if (slot_dealloc || entry_squashed[gi]) begin
                        entries_q[gi].valid <= 1'b0;
                        prs1_spec_m2_q[gi]  <= 2'b00;
                    end else if (entries_q[gi].valid) begin
                        if (!entries_q[gi].prs1_ready && slot_wake_p1) entries_q[gi].prs1_ready <= 1'b1;
                        if (!entries_q[gi].prs2_ready && slot_wake_p2) entries_q[gi].prs2_ready <= 1'b1;
                        prs1_spec_m2_q[gi] <= slot_p1_sm2_n;
                    end
                end
            end
        end
    endgenerate

`ifndef SYNTHESIS
    // Verification Invariant Assertions
    always_ff @(posedge clk_i) begin
        if (!rst_i && !flush_valid_i) begin
            assert (count <= MEM_IQ_CNT_W'(MEM_IQ_DEPTH))
                else $fatal(1, "[MEMIQ_ASSERTION_FAILED] MemIQ occupancy count exceeded %0d: %0d", MEM_IQ_DEPTH, count);
            if (count == MEM_IQ_CNT_W'(MEM_IQ_DEPTH)) begin
                assert (!alloc0_fire && !alloc1_fire)
                    else $fatal(1, "[MEMIQ_ASSERTION_FAILED] Allocation accepted into full MemIQ!");
            end
            // PROP_M7_03: Store uop is never selected for issue on Port 3 (load-only restriction)
            if (issue1_fire) begin
                assert (issue1_uop_w.uop_class == UOP_LOAD)
                    else $fatal(1, "[MEMIQ_ASSERTION_FAILED] PROP_M7_03 Violated: Non-load uop issued to Port 3!");
            end
        end
    end
`endif

endmodule

`endif // FURSOY_S1_MEM_IQ_SV
