`ifndef FURSOY_S1_INT_IQ_SV
`define FURSOY_S1_INT_IQ_SV

// =============================================================================
// Fursoy Slice-1 16-Entry Integer Issue Queue (IntIQ) — Milestone 2
// =============================================================================
// Out-of-order issue queue with:
// - 2-wide dispatch acceptance gated strictly by M1 rename_ack_o.
// - Wrap-safe ROB-head-relative circular distance age ordering.
// - Port-aware bipartite scheduler matching eliminating flexible ALU + branch serialization.
// - Validated writeback tag wakeup snoop.
// - Single-cycle squash on branch recovery and complete flush.
// Reference: docs/architecture/slice1-m2-backend-v1.md Section 2.2
// =============================================================================

module fursoy_s1_int_iq
    import fursoy_s1_pkg::*;
(
    input  logic              clk_i,
    input  logic              rst_i,

    // Flush and recovery
    input  logic              flush_valid_i,
    input  logic              recover_valid_i,
    input  rob_idx_t          recover_rob_idx_i,
    input  rob_idx_t          rob_head_i,

    // Dispatch Interface (from Rename / M1 Substrate)
    output logic [1:0]        dispatch_ready_o, // Ready for uop0, uop1
    input  logic [1:0]        rename_ack_i,     // M1 dispatch permit

    // Uop 0 Dispatch Payload
    input  logic              uop0_valid_i,
    input  uop_class_t        uop0_class_i,
    input  uop_subop_t        uop0_subop_i,
    input  logic [63:0]       uop0_imm_i,
    input  logic              uop0_use_imm_i,
    input  preg_t             uop0_prs1_i,
    input  logic              uop0_prs1_ready_i,
    input  preg_t             uop0_prs2_i,
    input  logic              uop0_prs2_ready_i,
    input  preg_t             uop0_pnew_i,
    input  rob_idx_t          uop0_rob_idx_i,
    input  rob_epoch_t        uop0_rob_epoch_i,
    input  chkpt_idx_t        uop0_chkpt_id_i,
    input  logic [63:0]       uop0_pc_i,
    input  logic              uop0_pred_taken_i,
    input  logic [63:0]       uop0_pred_target_i,
    input  logic              uop0_is_branch_i,
    input  logic              uop0_is_jal_i,
    input  logic              uop0_is_jalr_i,
    input  branch_type_t      uop0_br_type_i,
    input  ghr_t              uop0_pre_ghr_i,
    input  logic              uop0_exception_i,
    input  logic [4:0]        uop0_exc_cause_i,
    input  fpreg_t            uop0_prd_fp_i,
    input  logic              uop0_fp_dest_valid_i,
    input  logic [2:0]        uop0_frm_i,
    input  logic              uop0_is_rvc_i,

    // Uop 1 Dispatch Payload
    input  logic              uop1_valid_i,
    input  uop_class_t        uop1_class_i,
    input  uop_subop_t        uop1_subop_i,
    input  logic [63:0]       uop1_imm_i,
    input  logic              uop1_use_imm_i,
    input  preg_t             uop1_prs1_i,
    input  logic              uop1_prs1_ready_i,
    input  preg_t             uop1_prs2_i,
    input  logic              uop1_prs2_ready_i,
    input  preg_t             uop1_pnew_i,
    input  rob_idx_t          uop1_rob_idx_i,
    input  rob_epoch_t        uop1_rob_epoch_i,
    input  chkpt_idx_t        uop1_chkpt_id_i,
    input  logic [63:0]       uop1_pc_i,
    input  logic              uop1_pred_taken_i,
    input  logic [63:0]       uop1_pred_target_i,
    input  logic              uop1_is_branch_i,
    input  logic              uop1_is_jal_i,
    input  logic              uop1_is_jalr_i,
    input  branch_type_t      uop1_br_type_i,
    input  ghr_t              uop1_pre_ghr_i,
    input  logic              uop1_exception_i,
    input  logic [4:0]        uop1_exc_cause_i,
    input  fpreg_t            uop1_prd_fp_i,
    input  logic              uop1_fp_dest_valid_i,
    input  logic [2:0]        uop1_frm_i,
    input  logic              uop1_is_rvc_i,

    // Validated Writeback Snoop for Wakeup (from Validated WB stage)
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

    // Port 1 Downstream Credit Availability
    input  logic              can_issue_mul_i,
    input  logic              can_issue_alu1_i,
    input  logic              can_issue_div_i,
    input  logic              fconv_fprf_busy_i,

    // Slice-3A S3A-M3b Deterministic 1-Cycle Back-to-Back ALU Early Wakeup
    input  logic              early_wake_en_i,
    input  logic              p1_fast_alu_ok_i,
    input  logic              rf0_wake_valid_i,
    input  preg_t             rf0_wake_pnew_i,
    input  logic              rf1_wake_valid_i,
    input  preg_t             rf1_wake_pnew_i,

    // S4-M2: Speculative M1 Load-Hit Early Wakeup (3-cycle load-to-Int latency!)
    input  logic              ld_m1_wake0_valid_i,
    input  preg_t             ld_m1_wake0_pnew_i,
    input  logic              ld_m1_wake1_valid_i,
    input  preg_t             ld_m1_wake1_pnew_i,

    // Issue Outputs to Register Fetch (RF Stage)
    output logic              issue0_valid_o,
    output iq_entry_t         issue0_uop_o,
    output logic [1:0]        issue0_spec_mask_o,

    output logic              issue1_valid_o,
    output iq_entry_t         issue1_uop_o,
    output logic [1:0]        issue1_spec_mask_o,

    output logic [1:0]        spec_failed_o,

    // Diagnostics
    output logic [INT_IQ_DEPTH-1:0] diag_valid_mask_o,
    output logic [INT_IQ_DEPTH-1:0] diag_ready_p0_o,
    output logic [INT_IQ_DEPTH-1:0] diag_ready_p1_o,
    output logic [INT_IQ_DEPTH-1:0] diag_prs1_rdy_o,
    output logic [INT_IQ_DEPTH-1:0] diag_prs2_rdy_o,
    output rob_idx_t                diag_rob_idx_o [INT_IQ_DEPTH]
);

    always_comb begin
        for (int i = 0; i < INT_IQ_DEPTH; i++) begin
            diag_valid_mask_o[i] = entries_q[i].valid;
            diag_ready_p0_o[i]   = ready_p0[i];
            diag_ready_p1_o[i]   = ready_p1[i];
            diag_prs1_rdy_o[i]   = entries_q[i].valid && entries_q[i].prs1_ready;
            diag_prs2_rdy_o[i]   = entries_q[i].valid && entries_q[i].prs2_ready;
            diag_rob_idx_o[i]    = entries_q[i].rob_idx;
        end
    end

    // -------------------------------------------------------------------------
    // Issue Queue Entries & Dimensions
    // -------------------------------------------------------------------------
    localparam int unsigned IQ_CNT_W = INT_IQ_IDX_W + 1;
    typedef logic [INT_IQ_IDX_W-1:0] iq_idx_t;

    iq_entry_t entries_q [INT_IQ_DEPTH];

    // S4-M2: Pipelined 2-generation speculative M1 load-hit wakeup metadata
    logic [1:0]              prs1_spec_m2_q [INT_IQ_DEPTH];
    logic [1:0]              prs2_spec_m2_q [INT_IQ_DEPTH];
    logic [1:0]              prs1_spec_rf_q [INT_IQ_DEPTH];
    logic [1:0]              prs2_spec_rf_q [INT_IQ_DEPTH];
    logic [1:0]              spec_issued_q  [INT_IQ_DEPTH];
    // S4-M2 STA: Registered ROB-head match for serialized UOP_SYSTEM (severs rob_head_i -> ready_p0!)
    logic [INT_IQ_DEPTH-1:0] sys_head_ready_q;

    logic [1:0] spec_m2_valid_q;
    preg_t      spec_m2_pnew_q [2];
    logic [1:0] spec_failed_q;

    assign spec_failed_o = spec_failed_q;

    // -------------------------------------------------------------------------
    // Allocation Logic
    // -------------------------------------------------------------------------
    function automatic logic is_int2fp_op(input uop_subop_t op);
        case (op)
            FP_FMV_W_X, FP_FMV_D_X,
            FP_FCVT_S_W, FP_FCVT_D_W,
            FP_FCVT_S_WU, FP_FCVT_D_WU,
            FP_FCVT_S_L, FP_FCVT_D_L,
            FP_FCVT_S_LU, FP_FCVT_D_LU: return 1'b1;
            default: return 1'b0;
        endcase
    endfunction

    wire uop0_is_mem = (uop0_class_i == UOP_LOAD) || (uop0_class_i == UOP_STORE) ||
                       (uop0_class_i == UOP_AMO)  || (uop0_class_i == UOP_FENCE);
    wire uop1_is_mem = (uop1_class_i == UOP_LOAD) || (uop1_class_i == UOP_STORE) ||
                       (uop1_class_i == UOP_AMO)  || (uop1_class_i == UOP_FENCE);

    wire uop0_is_fpiq = !uop0_exception_i && (uop0_class_i == UOP_FP) && !is_int2fp_op(uop0_subop_i);
    wire uop1_is_fpiq = !uop1_exception_i && (uop1_class_i == UOP_FP) && !is_int2fp_op(uop1_subop_i);

    wire uop0_for_intiq = !uop0_is_mem && !uop0_is_fpiq && (uop0_class_i != UOP_VEC);
    wire uop1_for_intiq = !uop1_is_mem && !uop1_is_fpiq && (uop1_class_i != UOP_VEC);

    // Balanced 32-bit free count + parallel LSB/MSB free-slot finder
    logic [INT_IQ_DEPTH-1:0] slot_free;
    logic [IQ_CNT_W-1:0]     free_count;
    iq_idx_t                 alloc_slot0, alloc_slot1;
    logic                    slot0_found, slot1_found;

    always_comb begin : blk_intiq_alloc
        logic [2:0] n_cnt [8];
        logic [3:0] b_cnt [4];
        logic [4:0] h_cnt [2];

        logic [7:0] lo_nv, hi_nv;
        logic [1:0] lo_ni [8], hi_ni [8];
        logic [3:0] lo_bv, hi_bv;
        logic [2:0] lo_bi [4], hi_bi [4];
        logic       lo_hv0, hi_hv1;
        logic [3:0] lo_hi [2], hi_hi [2];
        logic [3:0] nib;

        nib = 4'd0;
        for (int i = 0; i < INT_IQ_DEPTH; i++) begin
            slot_free[i] = !entries_q[i].valid;
        end
        for (int n = 0; n < 8; n++) begin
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
        alloc_slot0 = lo_hv0 ? {1'b0, lo_hi[0]} : {1'b1, lo_hi[1]};
        alloc_slot1 = hi_hv1 ? {1'b1, hi_hi[1]} : {1'b0, hi_hi[0]};
        slot0_found = (free_count >= IQ_CNT_W'(1));
        slot1_found = (free_count >= IQ_CNT_W'(2));
    end

    assign dispatch_ready_o[0] = slot0_found && !flush_valid_i;
    assign dispatch_ready_o[1] = slot1_found && !flush_valid_i;

    wire uop0_v_intiq = uop0_valid_i && uop0_for_intiq;

    iq_idx_t alloc_slot1_eff;
    assign alloc_slot1_eff     = uop0_v_intiq ? alloc_slot1 : alloc_slot0;
    wire   slot1_found_eff     = uop0_v_intiq ? slot1_found : slot0_found;

    wire alloc0_fire = uop0_v_intiq && rename_ack_i[0] && !flush_valid_i && slot0_found;
    wire alloc1_fire = uop1_valid_i && uop1_for_intiq && rename_ack_i[1] && !flush_valid_i && slot1_found_eff;

    // Port Mask Generation for Dispatch Uops
    // S4-M2: Plain BTB-hit UOP_JAL (pred_taken && BR_TYPE_JAL) and conditional UOP_BRANCH
    // execute symmetrically on Port 0 or Port 1 to eliminate Port-0 starvation!
    function automatic logic [1:0] get_port_mask(
        input uop_class_t   uclass,
        input logic         exception,
        input logic         pred_taken,
        input branch_type_t br_type
    );
        if (exception) return 2'b01; // Port 0 only (Port 1 cannot report non-branch exceptions)
        case (uclass)
            UOP_JAL:                          return (pred_taken && (br_type == BR_TYPE_JAL)) ? 2'b11 : 2'b01;
            UOP_BRANCH:                       return 2'b11; // S4-M2: Symmetric P0/P1 conditional branch
            UOP_JALR, UOP_SYSTEM, UOP_FP:     return 2'b01; // Port 0 only (including Int2FP)
            UOP_MUL, UOP_DIV:                 return 2'b10; // Port 1 only
            default:                          return 2'b11; // Symmetric flexible ALU
        endcase
    endfunction

    // -------------------------------------------------------------------------
    // Wakeup Detection
    // -------------------------------------------------------------------------
    wire wb0_wake = wb0_valid_i && wb0_comp_ack_i && (wb0_pnew_i != preg_t'(0));
    wire wb1_wake = wb1_valid_i && wb1_comp_ack_i && (wb1_pnew_i != preg_t'(0));
    wire wb2_wake = wb2_valid_i && wb2_comp_ack_i && !wb2_comp_exception_i && (wb2_pnew_i != preg_t'(0));
    wire wb3_wake = wb3_valid_i && wb3_comp_ack_i && !wb3_comp_exception_i && (wb3_pnew_i != preg_t'(0));

    // -------------------------------------------------------------------------
    // Readiness Evaluation for Each Queue Entry (Frozen loop-free timing:
    // selection strictly observes REGISTERED ready bits; NO same-cycle WB bypass)
    // -------------------------------------------------------------------------
    logic [INT_IQ_DEPTH-1:0] ready_p0;
    logic [INT_IQ_DEPTH-1:0] ready_p1;
    logic [INT_IQ_DEPTH-1:0] is_p0_only;
    logic [INT_IQ_DEPTH-1:0] is_p1_only;
    logic [INT_IQ_DEPTH-1:0] prs1_rf_ok_vec;
    logic [INT_IQ_DEPTH-1:0] prs2_rf_ok_vec;
    logic [1:0]              entry_m2_dep [INT_IQ_DEPTH];

    always_comb begin
        for (int i = 0; i < INT_IQ_DEPTH; i++) begin
            logic prs1_rf_ok, prs2_rf_ok;
            logic prs1_m2_ok, prs2_m2_ok;
            logic prs1_r, prs2_r;
            logic ops_ready;
            logic p1_credit_ok;
            logic is_sys;
            logic sys_ready;
            logic is_int2fp;
            logic int2fp_ready;
            logic need_prs2;

            need_prs2  = !entries_q[i].use_imm || (entries_q[i].uop_class == UOP_BRANCH);
            prs1_rf_ok = (|prs1_spec_rf_q[i]) && ((prs1_spec_rf_q[i] & spec_failed_q) == 2'b00);
            prs2_rf_ok = (|prs2_spec_rf_q[i]) && ((prs2_spec_rf_q[i] & spec_failed_q) == 2'b00);
            prs1_m2_ok = |prs1_spec_m2_q[i];
            prs2_m2_ok = |prs2_spec_m2_q[i];

            prs1_rf_ok_vec[i] = prs1_rf_ok;
            prs2_rf_ok_vec[i] = prs2_rf_ok;

            entry_m2_dep[i] =
                ((!entries_q[i].prs1_ready && !prs1_rf_ok && (entries_q[i].prs1 != preg_t'(0))) ? prs1_spec_m2_q[i] : 2'b00) |
                ((need_prs2 && !entries_q[i].prs2_ready && !prs2_rf_ok && (entries_q[i].prs2 != preg_t'(0))) ? prs2_spec_m2_q[i] : 2'b00);

            prs1_r = entries_q[i].prs1_ready || (entries_q[i].prs1 == preg_t'(0)) || prs1_rf_ok || prs1_m2_ok;

            prs2_r = !need_prs2 ||
                     entries_q[i].prs2_ready || (entries_q[i].prs2 == preg_t'(0)) || prs2_rf_ok || prs2_m2_ok;

            ops_ready = entries_q[i].valid && (spec_issued_q[i] == 2'b00) && prs1_r && prs2_r;

            is_sys       = (entries_q[i].uop_class == UOP_SYSTEM);
            sys_ready    = !is_sys || sys_head_ready_q[i];
            is_int2fp    = !entries_q[i].exception && (entries_q[i].uop_class == UOP_FP) &&
                           is_int2fp_op(entries_q[i].sub_op);
            int2fp_ready = !is_int2fp || !fconv_fprf_busy_i;

            // Ready for Port 0 (ALU0, Branch, Int2FP, or Serialized System at ROB Head)
            ready_p0[i] = ops_ready && entries_q[i].port_mask[0] && sys_ready && int2fp_ready;

            // Ready for Port 1 (ALU1, Symmetric Branch when P1 bypass idle, Multiplier, or Divider)
            p1_credit_ok = 1'b0;
            if (entries_q[i].uop_class == UOP_MUL) begin
                p1_credit_ok = can_issue_mul_i;
            end else if (entries_q[i].uop_class == UOP_DIV) begin
                p1_credit_ok = can_issue_div_i;
            end else if (entries_q[i].uop_class == UOP_BRANCH) begin
                p1_credit_ok = can_issue_alu1_i && p1_fast_alu_ok_i;
            end else begin
                // Symmetric ALU / BTB-hit JAL
                p1_credit_ok = can_issue_alu1_i;
            end

            ready_p1[i] = ops_ready && entries_q[i].port_mask[1] && p1_credit_ok;

            // Classify eligibility purely from registered fields (keeps rob_head_i & p1_fast_alu_ok_i off is_p0_only!)
            is_p0_only[i] = entries_q[i].valid && (entries_q[i].port_mask == 2'b01);
            is_p1_only[i] = entries_q[i].valid && (entries_q[i].port_mask == 2'b10);
        end
    end

`ifndef SYNTHESIS
    // Strict oldest-ready-first priority helper (used by Phase B4 assertions)
    function automatic logic is_older_or_tiebreak(
        input rob_dist_t cand_dist,
        input logic      cand_is_br,
        input iq_idx_t   cand_idx,
        input rob_dist_t curr_dist,
        input logic      curr_is_br,
        input iq_idx_t   curr_idx
    );
        if (cand_dist < curr_dist) begin
            return 1'b1;
        end else if (cand_dist == curr_dist) begin
            if (cand_is_br && !curr_is_br) begin
                return 1'b1;
            end else if (!cand_is_br && curr_is_br) begin
                return 1'b0;
            end else begin
                return (cand_idx < curr_idx);
            end
        end else begin
            return 1'b0;
        end
    endfunction
`endif

    // -------------------------------------------------------------------------
    // Parallel Age-Matrix Dual-Port Arbiter (Slice-3A S3A-M1a, Policy A Exact)
    // age_col_q[j][i] == 1 iff valid entry i was allocated strictly older than j.
    // Preserves Phase B4 exact oldest-2 & bipartite dual-issue (zero assertion
    // relaxations at L690-719) with zero rob_dist arithmetic on the select path.
    // -------------------------------------------------------------------------
    logic [INT_IQ_DEPTH-1:0] age_col_q [INT_IQ_DEPTH];
    logic [INT_IQ_DEPTH-1:0] req_any;
    logic [INT_IQ_DEPTH-1:0] oldest_any_oh;
    logic [INT_IQ_DEPTH-1:0] oldest_p0_oh;
    logic [INT_IQ_DEPTH-1:0] oldest_p1_oh;
    logic [INT_IQ_DEPTH-1:0] rem_any;
    logic [INT_IQ_DEPTH-1:0] rem_p1;
    logic [INT_IQ_DEPTH-1:0] second_any_oh;
    logic [INT_IQ_DEPTH-1:0] second_p1_oh;
    logic [INT_IQ_DEPTH-1:0] sel_p0_oh;
    logic [INT_IQ_DEPTH-1:0] sel_p1_oh;
    logic                    sel_p0_valid, sel_p1_valid;
    iq_idx_t                 sel_p0_idx, sel_p1_idx;

    always_comb begin : blk_intiq_select
        req_any = ready_p0 | ready_p1;

        // Level 1 (parallel): global oldest (u0), oldest P0, oldest P1
        for (int i = 0; i < INT_IQ_DEPTH; i++) begin
            oldest_any_oh[i] = req_any[i]  && ((age_col_q[i] & req_any)  == {INT_IQ_DEPTH{1'b0}});
            oldest_p0_oh[i]  = ready_p0[i] && ((age_col_q[i] & ready_p0) == {INT_IQ_DEPTH{1'b0}});
            oldest_p1_oh[i]  = ready_p1[i] && ((age_col_q[i] & ready_p1) == {INT_IQ_DEPTH{1'b0}});
        end

        // Level 2 (parallel): masked second-oldest (u1) and second-oldest P1
        rem_any = req_any  & ~oldest_any_oh;
        rem_p1  = ready_p1 & ~oldest_any_oh;
        for (int i = 0; i < INT_IQ_DEPTH; i++) begin
            second_any_oh[i] = rem_any[i] && ((age_col_q[i] & rem_any) == {INT_IQ_DEPTH{1'b0}});
            second_p1_oh[i]  = rem_p1[i]  && ((age_col_q[i] & rem_p1)  == {INT_IQ_DEPTH{1'b0}});
        end

        // Exact Port-Aware Bipartite Matching (Policy A)
        sel_p0_oh = '0;
        sel_p1_oh = '0;
        if (|oldest_any_oh) begin
            if (|(oldest_any_oh & is_p0_only)) begin
                // Case 1: u0 is Port0-only (Branch/JAL/JALR/SYS)
                sel_p0_oh = oldest_any_oh;
                sel_p1_oh = oldest_p1_oh;
            end else if (|(oldest_any_oh & is_p1_only)) begin
                // Case 2: u0 is Port1-only (MUL/DIV)
                sel_p0_oh = oldest_p0_oh;
                sel_p1_oh = oldest_any_oh;
            end else begin
                // Case 3: u0 is Flexible ALU (port_mask == 2'b11)
                if ((|(second_any_oh & is_p0_only)) && (|(oldest_any_oh & ready_p1))) begin
                    // Bipartite swap (P2-1): u1 (P0-only branch) -> P0, u0 (older flex ALU) -> P1
                    sel_p0_oh = second_any_oh;
                    sel_p1_oh = oldest_any_oh;
                end else begin
                    // u0 -> P0, oldest remaining P1-ready uop -> P1
                    sel_p0_oh = oldest_any_oh;
                    sel_p1_oh = second_p1_oh;
                end
            end
        end

        sel_p0_valid = |sel_p0_oh;
        sel_p1_valid = |sel_p1_oh;

        // One-hot to binary index (used by simulation assertions only)
        sel_p0_idx = '0;
        sel_p1_idx = '0;
        for (int i = 0; i < INT_IQ_DEPTH; i++) begin
            if (sel_p0_oh[i]) sel_p0_idx = iq_idx_t'(i);
            if (sel_p1_oh[i]) sel_p1_idx = iq_idx_t'(i);
        end
    end

    // Balanced 32:1 one-hot OR-tree payload muxes (3 levels: 32 -> 8 -> 2 -> 1)
    iq_entry_t  issue0_uop_w, issue1_uop_w;
    logic [1:0] issue0_spec_mask_w, issue1_spec_mask_w;
    (* keep = "true" *) logic [1:0] issue0_spec_mask_out;
    (* keep = "true" *) logic [1:0] issue1_spec_mask_out;

    always_comb begin : blk_intiq_mux0
        iq_entry_t  l1 [8];
        iq_entry_t  l2 [2];
        logic [1:0] sm_l1 [8];
        logic [1:0] sm_l2 [2];
        for (int g = 0; g < 8; g++) begin
            l1[g] = (sel_p0_oh[g*4 + 0] ? entries_q[g*4 + 0] : '0) |
                    (sel_p0_oh[g*4 + 1] ? entries_q[g*4 + 1] : '0) |
                    (sel_p0_oh[g*4 + 2] ? entries_q[g*4 + 2] : '0) |
                    (sel_p0_oh[g*4 + 3] ? entries_q[g*4 + 3] : '0);
            sm_l1[g] = (sel_p0_oh[g*4 + 0] ? entry_m2_dep[g*4 + 0] : 2'b00) |
                       (sel_p0_oh[g*4 + 1] ? entry_m2_dep[g*4 + 1] : 2'b00) |
                       (sel_p0_oh[g*4 + 2] ? entry_m2_dep[g*4 + 2] : 2'b00) |
                       (sel_p0_oh[g*4 + 3] ? entry_m2_dep[g*4 + 3] : 2'b00);
        end
        l2[0]                = l1[0] | l1[1] | l1[2] | l1[3];
        l2[1]                = l1[4] | l1[5] | l1[6] | l1[7];
        sm_l2[0]             = sm_l1[0] | sm_l1[1] | sm_l1[2] | sm_l1[3];
        sm_l2[1]             = sm_l1[4] | sm_l1[5] | sm_l1[6] | sm_l1[7];
        issue0_uop_w         = l2[0] | l2[1];
        issue0_spec_mask_w   = sm_l2[0] | sm_l2[1];
        issue0_spec_mask_out = sm_l2[0] | sm_l2[1];
    end

    always_comb begin : blk_intiq_mux1
        iq_entry_t  l1 [8];
        iq_entry_t  l2 [2];
        logic [1:0] sm_l1 [8];
        logic [1:0] sm_l2 [2];
        for (int g = 0; g < 8; g++) begin
            l1[g] = (sel_p1_oh[g*4 + 0] ? entries_q[g*4 + 0] : '0) |
                    (sel_p1_oh[g*4 + 1] ? entries_q[g*4 + 1] : '0) |
                    (sel_p1_oh[g*4 + 2] ? entries_q[g*4 + 2] : '0) |
                    (sel_p1_oh[g*4 + 3] ? entries_q[g*4 + 3] : '0);
            sm_l1[g] = (sel_p1_oh[g*4 + 0] ? entry_m2_dep[g*4 + 0] : 2'b00) |
                       (sel_p1_oh[g*4 + 1] ? entry_m2_dep[g*4 + 1] : 2'b00) |
                       (sel_p1_oh[g*4 + 2] ? entry_m2_dep[g*4 + 2] : 2'b00) |
                       (sel_p1_oh[g*4 + 3] ? entry_m2_dep[g*4 + 3] : 2'b00);
        end
        l2[0]                = l1[0] | l1[1] | l1[2] | l1[3];
        l2[1]                = l1[4] | l1[5] | l1[6] | l1[7];
        sm_l2[0]             = sm_l1[0] | sm_l1[1] | sm_l1[2] | sm_l1[3];
        sm_l2[1]             = sm_l1[4] | sm_l1[5] | sm_l1[6] | sm_l1[7];
        issue1_uop_w         = l2[0] | l2[1];
        issue1_spec_mask_w   = sm_l2[0] | sm_l2[1];
        issue1_spec_mask_out = sm_l2[0] | sm_l2[1];
    end

    assign issue0_valid_o     = sel_p0_valid && !flush_valid_i;
    assign issue0_uop_o       = issue0_uop_w;
    assign issue0_spec_mask_o = issue0_spec_mask_out;

    assign issue1_valid_o     = sel_p1_valid && !flush_valid_i;
    assign issue1_uop_o       = issue1_uop_w;
    assign issue1_spec_mask_o = issue1_spec_mask_out;

    // Track Cycle-T M1 speculative load tags and resolve Cycle-(T-1) hit/miss into spec_failed_q
    always_ff @(posedge clk_i) begin
        if (rst_i || flush_valid_i) begin
            spec_m2_valid_q   <= 2'b00;
            spec_m2_pnew_q[0] <= preg_t'(0);
            spec_m2_pnew_q[1] <= preg_t'(0);
            spec_failed_q     <= 2'b00;
        end else begin
            spec_m2_valid_q[0] <= early_wake_en_i && ld_m1_wake0_valid_i && (ld_m1_wake0_pnew_i != preg_t'(0));
            spec_m2_pnew_q[0]  <= ld_m1_wake0_pnew_i;
            spec_m2_valid_q[1] <= early_wake_en_i && ld_m1_wake1_valid_i && (ld_m1_wake1_pnew_i != preg_t'(0));
            spec_m2_pnew_q[1]  <= ld_m1_wake1_pnew_i;

            spec_failed_q[0] <= spec_m2_valid_q[0] &&
                                !(wb2_wake && (wb2_pnew_i == spec_m2_pnew_q[0])) &&
                                !(wb3_wake && (wb3_pnew_i == spec_m2_pnew_q[0]));
            spec_failed_q[1] <= spec_m2_valid_q[1] &&
                                !(wb2_wake && (wb2_pnew_i == spec_m2_pnew_q[1])) &&
                                !(wb3_wake && (wb3_pnew_i == spec_m2_pnew_q[1]));
        end
    end

    // -------------------------------------------------------------------------
    // Sequential State Update (Allocation, Deallocation, Wakeup, Squash, Flush)
    // -------------------------------------------------------------------------
    wire uop0_squashed = recover_valid_i && (rob_dist(uop0_rob_idx_i, rob_head_i) > rob_dist(recover_rob_idx_i, rob_head_i));
    wire uop1_squashed = recover_valid_i && (rob_dist(uop1_rob_idx_i, rob_head_i) > rob_dist(recover_rob_idx_i, rob_head_i));

    // Precompute surviving valid mask and alloc0 one-hot mask for age matrix
    logic [INT_IQ_DEPTH-1:0] entry_squashed_mask;
    logic [INT_IQ_DEPTH-1:0] spec_confirmed_mask;
    logic [INT_IQ_DEPTH-1:0] surv_valid_mask;
    logic [INT_IQ_DEPTH-1:0] alloc0_oh_mask;

    always_comb begin
        alloc0_oh_mask = '0;
        if (alloc0_fire && slot0_found && !uop0_squashed) begin
            alloc0_oh_mask[alloc_slot0] = 1'b1;
        end
        for (int i = 0; i < INT_IQ_DEPTH; i++) begin
            logic non_spec_dealloc;
            entry_squashed_mask[i] = recover_valid_i && entries_q[i].valid &&
                                     (rob_dist(entries_q[i].rob_idx, rob_head_i) > rob_dist(recover_rob_idx_i, rob_head_i));
            spec_confirmed_mask[i] = (spec_issued_q[i] != 2'b00) && ((spec_issued_q[i] & spec_failed_q) == 2'b00);
            non_spec_dealloc       = ((sel_p0_oh[i] || sel_p1_oh[i]) && (entry_m2_dep[i] == 2'b00)) ||
                                     spec_confirmed_mask[i];
            surv_valid_mask[i]     = entries_q[i].valid && !non_spec_dealloc && !entry_squashed_mask[i];
        end
    end

    // Deterministic 1-cycle back-to-back ALU wakeup + speculative M1 load wakeup propagation
    // Note: younger consumers of a squashed producer are themselves squashed by slot_squash on the
    // same cycle, so keeping entry_squashed_mask off early_is0/1_wake severs rob_head_i STA path!
    wire early_is0_wake  = early_wake_en_i && issue0_valid_o &&
                           !issue0_uop_w.exception &&
                           ((issue0_uop_w.uop_class == UOP_ALU_INT) || (issue0_uop_w.uop_class == UOP_JAL)) &&
                           (issue0_uop_w.pnew != preg_t'(0));
    wire early_is1_wake  = early_wake_en_i && p1_fast_alu_ok_i && issue1_valid_o &&
                           !issue1_uop_w.exception &&
                           ((issue1_uop_w.uop_class == UOP_ALU_INT) || (issue1_uop_w.uop_class == UOP_JAL)) &&
                           (issue1_uop_w.pnew != preg_t'(0));
    wire early_is0_perm  = early_is0_wake && (issue0_spec_mask_w == 2'b00);
    wire early_is1_perm  = early_is1_wake && (issue1_spec_mask_w == 2'b00);
    wire early_is0_spec  = early_is0_wake && (issue0_spec_mask_w != 2'b00);
    wire early_is1_spec  = early_is1_wake && (issue1_spec_mask_w != 2'b00);
    wire rf0_wake        = early_wake_en_i && rf0_wake_valid_i && (rf0_wake_pnew_i != preg_t'(0));
    wire rf1_wake        = early_wake_en_i && rf1_wake_valid_i && (rf1_wake_pnew_i != preg_t'(0));
    wire ld_m1_w0        = early_wake_en_i && ld_m1_wake0_valid_i && (ld_m1_wake0_pnew_i != preg_t'(0));
    wire ld_m1_w1        = early_wake_en_i && ld_m1_wake1_valid_i && (ld_m1_wake1_pnew_i != preg_t'(0));

    wire uop0_init_prs1_ready = uop0_prs1_ready_i || (uop0_prs1_i == preg_t'(0)) ||
                                (wb0_wake && (uop0_prs1_i == wb0_pnew_i)) ||
                                (wb1_wake && (uop0_prs1_i == wb1_pnew_i)) ||
                                (wb2_wake && (uop0_prs1_i == wb2_pnew_i)) ||
                                (wb3_wake && (uop0_prs1_i == wb3_pnew_i)) ||
                                (rf0_wake && (uop0_prs1_i == rf0_wake_pnew_i)) ||
                                (rf1_wake && (uop0_prs1_i == rf1_wake_pnew_i)) ||
                                (early_is0_perm && (uop0_prs1_i == issue0_uop_w.pnew)) ||
                                (early_is1_perm && (uop0_prs1_i == issue1_uop_w.pnew));
    wire uop0_init_prs2_ready = (uop0_use_imm_i && (uop0_class_i != UOP_BRANCH)) || uop0_prs2_ready_i || (uop0_prs2_i == preg_t'(0)) ||
                                (wb0_wake && (uop0_prs2_i == wb0_pnew_i)) ||
                                (wb1_wake && (uop0_prs2_i == wb1_pnew_i)) ||
                                (wb2_wake && (uop0_prs2_i == wb2_pnew_i)) ||
                                (wb3_wake && (uop0_prs2_i == wb3_pnew_i)) ||
                                (rf0_wake && (uop0_prs2_i == rf0_wake_pnew_i)) ||
                                (rf1_wake && (uop0_prs2_i == rf1_wake_pnew_i)) ||
                                (early_is0_perm && (uop0_prs2_i == issue0_uop_w.pnew)) ||
                                (early_is1_perm && (uop0_prs2_i == issue1_uop_w.pnew));
    wire uop1_init_prs1_ready = uop1_prs1_ready_i || (uop1_prs1_i == preg_t'(0)) ||
                                (wb0_wake && (uop1_prs1_i == wb0_pnew_i)) ||
                                (wb1_wake && (uop1_prs1_i == wb1_pnew_i)) ||
                                (wb2_wake && (uop1_prs1_i == wb2_pnew_i)) ||
                                (wb3_wake && (uop1_prs1_i == wb3_pnew_i)) ||
                                (rf0_wake && (uop1_prs1_i == rf0_wake_pnew_i)) ||
                                (rf1_wake && (uop1_prs1_i == rf1_wake_pnew_i)) ||
                                (early_is0_perm && (uop1_prs1_i == issue0_uop_w.pnew)) ||
                                (early_is1_perm && (uop1_prs1_i == issue1_uop_w.pnew));
    wire uop1_init_prs2_ready = (uop1_use_imm_i && (uop1_class_i != UOP_BRANCH)) || uop1_prs2_ready_i || (uop1_prs2_i == preg_t'(0)) ||
                                (wb0_wake && (uop1_prs2_i == wb0_pnew_i)) ||
                                (wb1_wake && (uop1_prs2_i == wb1_pnew_i)) ||
                                (wb2_wake && (uop1_prs2_i == wb2_pnew_i)) ||
                                (wb3_wake && (uop1_prs2_i == wb3_pnew_i)) ||
                                (rf0_wake && (uop1_prs2_i == rf0_wake_pnew_i)) ||
                                (rf1_wake && (uop1_prs2_i == rf1_wake_pnew_i)) ||
                                (early_is0_perm && (uop1_prs2_i == issue0_uop_w.pnew)) ||
                                (early_is1_perm && (uop1_prs2_i == issue1_uop_w.pnew));

    wire [1:0] uop0_init_p1_sm2 = uop0_init_prs1_ready ? 2'b00 :
                                  {(ld_m1_w1 && (uop0_prs1_i == ld_m1_wake1_pnew_i)), (ld_m1_w0 && (uop0_prs1_i == ld_m1_wake0_pnew_i))};
    wire [1:0] uop0_init_p2_sm2 = uop0_init_prs2_ready ? 2'b00 :
                                  {(ld_m1_w1 && (uop0_prs2_i == ld_m1_wake1_pnew_i)), (ld_m1_w0 && (uop0_prs2_i == ld_m1_wake0_pnew_i))};
    wire [1:0] uop1_init_p1_sm2 = uop1_init_prs1_ready ? 2'b00 :
                                  {(ld_m1_w1 && (uop1_prs1_i == ld_m1_wake1_pnew_i)), (ld_m1_w0 && (uop1_prs1_i == ld_m1_wake0_pnew_i))};
    wire [1:0] uop1_init_p2_sm2 = uop1_init_prs2_ready ? 2'b00 :
                                  {(ld_m1_w1 && (uop1_prs2_i == ld_m1_wake1_pnew_i)), (ld_m1_w0 && (uop1_prs2_i == ld_m1_wake0_pnew_i))};

    wire [1:0] uop0_init_p1_srf = uop0_init_prs1_ready ? 2'b00 :
                                  ((early_is0_spec && (uop0_prs1_i == issue0_uop_w.pnew)) ? issue0_spec_mask_w :
                                   (early_is1_spec && (uop0_prs1_i == issue1_uop_w.pnew)) ? issue1_spec_mask_w : 2'b00);
    wire [1:0] uop0_init_p2_srf = uop0_init_prs2_ready ? 2'b00 :
                                  ((early_is0_spec && (uop0_prs2_i == issue0_uop_w.pnew)) ? issue0_spec_mask_w :
                                   (early_is1_spec && (uop0_prs2_i == issue1_uop_w.pnew)) ? issue1_spec_mask_w : 2'b00);
    wire [1:0] uop1_init_p1_srf = uop1_init_prs1_ready ? 2'b00 :
                                  ((early_is0_spec && (uop1_prs1_i == issue0_uop_w.pnew)) ? issue0_spec_mask_w :
                                   (early_is1_spec && (uop1_prs1_i == issue1_uop_w.pnew)) ? issue1_spec_mask_w : 2'b00);
    wire [1:0] uop1_init_p2_srf = uop1_init_prs2_ready ? 2'b00 :
                                  ((early_is0_spec && (uop1_prs2_i == issue0_uop_w.pnew)) ? issue0_spec_mask_w :
                                   (early_is1_spec && (uop1_prs2_i == issue1_uop_w.pnew)) ? issue1_spec_mask_w : 2'b00);

    wire [1:0] uop0_port_mask = get_port_mask(uop0_class_i, uop0_exception_i, uop0_pred_taken_i, uop0_br_type_i);
    wire [1:0] uop1_port_mask = get_port_mask(uop1_class_i, uop1_exception_i, uop1_pred_taken_i, uop1_br_type_i);

    // Per-slot clocked update avoids dynamic multi-port memory inference in synthesis
    generate
        for (genvar gi = 0; gi < INT_IQ_DEPTH; gi++) begin : gen_iq_slot
            localparam iq_idx_t SLOT_IDX = iq_idx_t'(gi);
            wire slot_spec_dealloc    = (sel_p0_oh[gi] || sel_p1_oh[gi]) && (entry_m2_dep[gi] != 2'b00);
            wire slot_dealloc         = ((sel_p0_oh[gi] || sel_p1_oh[gi]) && (entry_m2_dep[gi] == 2'b00)) ||
                                        spec_confirmed_mask[gi];
            wire slot_squash          = entry_squashed_mask[gi];
            wire slot_alloc0          = alloc0_fire && slot0_found && !uop0_squashed && (alloc_slot0 == SLOT_IDX);
            wire slot_alloc1          = alloc1_fire && !uop1_squashed && (alloc_slot1_eff == SLOT_IDX);

            wire slot_wake_prs1 = prs1_rf_ok_vec[gi] ||
                                  (wb0_wake && (entries_q[gi].prs1 == wb0_pnew_i)) ||
                                  (wb1_wake && (entries_q[gi].prs1 == wb1_pnew_i)) ||
                                  (wb2_wake && (entries_q[gi].prs1 == wb2_pnew_i)) ||
                                  (wb3_wake && (entries_q[gi].prs1 == wb3_pnew_i)) ||
                                  (rf0_wake && (entries_q[gi].prs1 == rf0_wake_pnew_i)) ||
                                  (rf1_wake && (entries_q[gi].prs1 == rf1_wake_pnew_i)) ||
                                  (early_is0_perm && (entries_q[gi].prs1 == issue0_uop_w.pnew)) ||
                                  (early_is1_perm && (entries_q[gi].prs1 == issue1_uop_w.pnew));
            wire slot_need_prs2 = !entries_q[gi].use_imm || (entries_q[gi].uop_class == UOP_BRANCH);
            wire slot_wake_prs2 = slot_need_prs2 && (
                                  prs2_rf_ok_vec[gi] ||
                                  (wb0_wake && (entries_q[gi].prs2 == wb0_pnew_i)) ||
                                  (wb1_wake && (entries_q[gi].prs2 == wb1_pnew_i)) ||
                                  (wb2_wake && (entries_q[gi].prs2 == wb2_pnew_i)) ||
                                  (wb3_wake && (entries_q[gi].prs2 == wb3_pnew_i)) ||
                                  (rf0_wake && (entries_q[gi].prs2 == rf0_wake_pnew_i)) ||
                                  (rf1_wake && (entries_q[gi].prs2 == rf1_wake_pnew_i)) ||
                                  (early_is0_perm && (entries_q[gi].prs2 == issue0_uop_w.pnew)) ||
                                  (early_is1_perm && (entries_q[gi].prs2 == issue1_uop_w.pnew)));

            wire [1:0] slot_p1_sm2_n = (entries_q[gi].prs1_ready || slot_wake_prs1) ? 2'b00 :
                                       {(ld_m1_w1 && (entries_q[gi].prs1 == ld_m1_wake1_pnew_i)),
                                        (ld_m1_w0 && (entries_q[gi].prs1 == ld_m1_wake0_pnew_i))};
            wire [1:0] slot_p2_sm2_n = (!slot_need_prs2 || entries_q[gi].prs2_ready || slot_wake_prs2) ? 2'b00 :
                                       {(ld_m1_w1 && (entries_q[gi].prs2 == ld_m1_wake1_pnew_i)),
                                        (ld_m1_w0 && (entries_q[gi].prs2 == ld_m1_wake0_pnew_i))};
            wire [1:0] slot_p1_srf_n = (entries_q[gi].prs1_ready || slot_wake_prs1) ? 2'b00 :
                                       ((early_is0_spec && (entries_q[gi].prs1 == issue0_uop_w.pnew)) ? issue0_spec_mask_w :
                                        (early_is1_spec && (entries_q[gi].prs1 == issue1_uop_w.pnew)) ? issue1_spec_mask_w : 2'b00);
            wire [1:0] slot_p2_srf_n = (!slot_need_prs2 || entries_q[gi].prs2_ready || slot_wake_prs2) ? 2'b00 :
                                       ((early_is0_spec && (entries_q[gi].prs2 == issue0_uop_w.pnew)) ? issue0_spec_mask_w :
                                        (early_is1_spec && (entries_q[gi].prs2 == issue1_uop_w.pnew)) ? issue1_spec_mask_w : 2'b00);

            always_ff @(posedge clk_i) begin
                if (rst_i || flush_valid_i) begin
                    entries_q[gi]        <= '0;
                    age_col_q[gi]        <= '0;
                    prs1_spec_m2_q[gi]   <= 2'b00;
                    prs2_spec_m2_q[gi]   <= 2'b00;
                    prs1_spec_rf_q[gi]   <= 2'b00;
                    prs2_spec_rf_q[gi]   <= 2'b00;
                    spec_issued_q[gi]    <= 2'b00;
                    sys_head_ready_q[gi] <= 1'b0;
                end else if (slot_alloc1) begin
                    age_col_q[gi]               <= surv_valid_mask | alloc0_oh_mask;
                    prs1_spec_m2_q[gi]          <= uop1_init_p1_sm2;
                    prs2_spec_m2_q[gi]          <= uop1_init_p2_sm2;
                    prs1_spec_rf_q[gi]          <= uop1_init_p1_srf;
                    prs2_spec_rf_q[gi]          <= uop1_init_p2_srf;
                    spec_issued_q[gi]           <= 2'b00;
                    sys_head_ready_q[gi]        <= (uop1_rob_idx_i == rob_head_i);
                    entries_q[gi].valid         <= 1'b1;
                    entries_q[gi].uop_class     <= uop1_class_i;
                    entries_q[gi].sub_op        <= uop1_subop_i;
                    entries_q[gi].imm           <= uop1_imm_i;
                    entries_q[gi].use_imm       <= uop1_use_imm_i;
                    entries_q[gi].prs1          <= uop1_prs1_i;
                    entries_q[gi].prs1_ready    <= uop1_init_prs1_ready;
                    entries_q[gi].prs2          <= uop1_prs2_i;
                    entries_q[gi].prs2_ready    <= uop1_init_prs2_ready;
                    entries_q[gi].pnew          <= uop1_pnew_i;
                    entries_q[gi].rob_idx       <= uop1_rob_idx_i;
                    entries_q[gi].rob_epoch     <= uop1_rob_epoch_i;
                    entries_q[gi].chkpt_id      <= uop1_chkpt_id_i;
                    entries_q[gi].pc            <= uop1_pc_i;
                    entries_q[gi].pred_taken    <= uop1_pred_taken_i;
                    entries_q[gi].pred_target   <= uop1_pred_target_i;
                    entries_q[gi].is_branch     <= uop1_is_branch_i;
                    entries_q[gi].is_jal        <= uop1_is_jal_i;
                    entries_q[gi].is_jalr       <= uop1_is_jalr_i;
                    entries_q[gi].br_type       <= uop1_br_type_i;
                    entries_q[gi].pre_ghr       <= uop1_pre_ghr_i;
                    entries_q[gi].port_mask     <= uop1_port_mask;
                    entries_q[gi].exception     <= uop1_exception_i;
                    entries_q[gi].exc_cause     <= uop1_exc_cause_i;
                    entries_q[gi].prd_fp        <= uop1_prd_fp_i;
                    entries_q[gi].fp_dest_valid <= uop1_fp_dest_valid_i;
                    entries_q[gi].frm           <= uop1_frm_i;
                    entries_q[gi].is_rvc        <= uop1_is_rvc_i;
                end else if (slot_alloc0) begin
                    age_col_q[gi]               <= surv_valid_mask;
                    prs1_spec_m2_q[gi]          <= uop0_init_p1_sm2;
                    prs2_spec_m2_q[gi]          <= uop0_init_p2_sm2;
                    prs1_spec_rf_q[gi]          <= uop0_init_p1_srf;
                    prs2_spec_rf_q[gi]          <= uop0_init_p2_srf;
                    spec_issued_q[gi]           <= 2'b00;
                    sys_head_ready_q[gi]        <= (uop0_rob_idx_i == rob_head_i);
                    entries_q[gi].valid         <= 1'b1;
                    entries_q[gi].uop_class     <= uop0_class_i;
                    entries_q[gi].sub_op        <= uop0_subop_i;
                    entries_q[gi].imm           <= uop0_imm_i;
                    entries_q[gi].use_imm       <= uop0_use_imm_i;
                    entries_q[gi].prs1          <= uop0_prs1_i;
                    entries_q[gi].prs1_ready    <= uop0_init_prs1_ready;
                    entries_q[gi].prs2          <= uop0_prs2_i;
                    entries_q[gi].prs2_ready    <= uop0_init_prs2_ready;
                    entries_q[gi].pnew          <= uop0_pnew_i;
                    entries_q[gi].rob_idx       <= uop0_rob_idx_i;
                    entries_q[gi].rob_epoch     <= uop0_rob_epoch_i;
                    entries_q[gi].chkpt_id      <= uop0_chkpt_id_i;
                    entries_q[gi].pc            <= uop0_pc_i;
                    entries_q[gi].pred_taken    <= uop0_pred_taken_i;
                    entries_q[gi].pred_target   <= uop0_pred_target_i;
                    entries_q[gi].is_branch     <= uop0_is_branch_i;
                    entries_q[gi].is_jal        <= uop0_is_jal_i;
                    entries_q[gi].is_jalr       <= uop0_is_jalr_i;
                    entries_q[gi].br_type       <= uop0_br_type_i;
                    entries_q[gi].pre_ghr       <= uop0_pre_ghr_i;
                    entries_q[gi].port_mask     <= uop0_port_mask;
                    entries_q[gi].exception     <= uop0_exception_i;
                    entries_q[gi].exc_cause     <= uop0_exc_cause_i;
                    entries_q[gi].prd_fp        <= uop0_prd_fp_i;
                    entries_q[gi].fp_dest_valid <= uop0_fp_dest_valid_i;
                    entries_q[gi].frm           <= uop0_frm_i;
                    entries_q[gi].is_rvc        <= uop0_is_rvc_i;
                end else begin
                    age_col_q[gi] <= age_col_q[gi] & surv_valid_mask;
                    if (slot_dealloc || slot_squash) begin
                        entries_q[gi].valid  <= 1'b0;
                        prs1_spec_m2_q[gi]   <= 2'b00;
                        prs2_spec_m2_q[gi]   <= 2'b00;
                        prs1_spec_rf_q[gi]   <= 2'b00;
                        prs2_spec_rf_q[gi]   <= 2'b00;
                        spec_issued_q[gi]    <= 2'b00;
                        sys_head_ready_q[gi] <= 1'b0;
                    end else if (entries_q[gi].valid) begin
                        sys_head_ready_q[gi] <= (entries_q[gi].rob_idx == rob_head_i);
                        if (slot_wake_prs1) entries_q[gi].prs1_ready <= 1'b1;
                        if (slot_wake_prs2) entries_q[gi].prs2_ready <= 1'b1;
                        prs1_spec_m2_q[gi] <= slot_p1_sm2_n;
                        prs2_spec_m2_q[gi] <= slot_p2_sm2_n;
                        prs1_spec_rf_q[gi] <= slot_p1_srf_n;
                        prs2_spec_rf_q[gi] <= slot_p2_srf_n;
                        if (slot_spec_dealloc) spec_issued_q[gi] <= entry_m2_dep[gi];
                        else                   spec_issued_q[gi] <= 2'b00;
                    end
                end
            end
        end
    endgenerate

    // -------------------------------------------------------------------------
    // Simulation Assertions
    // -------------------------------------------------------------------------
`ifndef SYNTHESIS
    logic [IQ_CNT_W-1:0] occ_cnt;
    always_comb begin
        occ_cnt = '0;
        for (int i = 0; i < INT_IQ_DEPTH; i++) begin
            if (entries_q[i].valid) occ_cnt = occ_cnt + IQ_CNT_W'(1);
        end
    end

    logic     rec_active_q;
    rob_idx_t rec_idx_q, rec_head_q;

    always_ff @(posedge clk_i) begin
        if (rst_i || flush_valid_i) begin
            rec_active_q <= 1'b0;
        end else begin
            rec_active_q <= recover_valid_i;
            rec_idx_q    <= recover_rob_idx_i;
            rec_head_q   <= rob_head_i;

            // 1. IQ occupancy <= INT_IQ_DEPTH
            if (occ_cnt > IQ_CNT_W'(INT_IQ_DEPTH)) begin
                $fatal(1, "[INT_IQ ASSERTION FAILED] IQ occupancy exceeds %0d!", INT_IQ_DEPTH);
            end

            // 2. Recovery must not leave younger IQ entries
            if (rec_active_q && !recover_valid_i && !flush_valid_i) begin
                for (int i = 0; i < INT_IQ_DEPTH; i++) begin
                    if (entries_q[i].valid && (rob_dist(entries_q[i].rob_idx, rec_head_q) > rob_dist(rec_idx_q, rec_head_q))) begin
                        $fatal(1, "[INT_IQ ASSERTION FAILED] Younger entry (slot %0d, rob %0d) survived branch recovery!", i, entries_q[i].rob_idx);
                    end
                end
            end

            // 3. Never issue an unready uop
            if (sel_p0_valid) begin
                if (!ready_p0[sel_p0_idx]) begin
                    $fatal(1, "[INT_IQ ASSERTION FAILED] Port 0 issued an unready uop (slot %0d)!", sel_p0_idx);
                end
                if (entries_q[sel_p0_idx].prs1 != preg_t'(0) && !entries_q[sel_p0_idx].prs1_ready && !prs1_rf_ok_vec[sel_p0_idx] && (prs1_spec_m2_q[sel_p0_idx] == 2'b00)) begin
                    $fatal(1, "[INT_IQ ASSERTION FAILED] Port 0 issued with unready prs1!");
                end
                if (entries_q[sel_p0_idx].prs2 != preg_t'(0) && (!entries_q[sel_p0_idx].use_imm || (entries_q[sel_p0_idx].uop_class == UOP_BRANCH)) && !entries_q[sel_p0_idx].prs2_ready && !prs2_rf_ok_vec[sel_p0_idx] && (prs2_spec_m2_q[sel_p0_idx] == 2'b00)) begin
                    $fatal(1, "[INT_IQ ASSERTION FAILED] Port 0 issued with unready prs2!");
                end
            end
            if (sel_p1_valid) begin
                if (!ready_p1[sel_p1_idx]) begin
                    $fatal(1, "[INT_IQ ASSERTION FAILED] Port 1 issued an unready uop (slot %0d)!", sel_p1_idx);
                end
                if (entries_q[sel_p1_idx].prs1 != preg_t'(0) && !entries_q[sel_p1_idx].prs1_ready && !prs1_rf_ok_vec[sel_p1_idx] && (prs1_spec_m2_q[sel_p1_idx] == 2'b00)) begin
                    $fatal(1, "[INT_IQ ASSERTION FAILED] Port 1 issued with unready prs1!");
                end
                if (entries_q[sel_p1_idx].prs2 != preg_t'(0) && (!entries_q[sel_p1_idx].use_imm || (entries_q[sel_p1_idx].uop_class == UOP_BRANCH)) && !entries_q[sel_p1_idx].prs2_ready && !prs2_rf_ok_vec[sel_p1_idx] && (prs2_spec_m2_q[sel_p1_idx] == 2'b00)) begin
                    $fatal(1, "[INT_IQ ASSERTION FAILED] Port 1 issued with unready prs2!");
                end
            end

            // 4. Never issue the same queue entry on both ports
            if (sel_p0_valid && sel_p1_valid && (sel_p0_idx == sel_p1_idx)) begin
                $fatal(1, "[INT_IQ ASSERTION FAILED] Same slot %0d issued to both Port 0 and Port 1!", sel_p0_idx);
            end

            // Phase B4: Strict Oldest-Ready Priority & No Age Inversion Assertions (Section 7.4)
            // 4a. Younger branch uop NEVER bypasses older ready ALU uop
            if (sel_p0_valid && (entries_q[sel_p0_idx].uop_class == UOP_BRANCH || entries_q[sel_p0_idx].is_branch)) begin
                for (int i = 0; i < INT_IQ_DEPTH; i++) begin
                    if (entries_q[i].valid && (iq_idx_t'(i) != sel_p0_idx) && ready_p0[i] &&
                        !(entries_q[i].uop_class == UOP_BRANCH || entries_q[i].is_branch) &&
                        (rob_dist(entries_q[i].rob_idx, rob_head_i) < rob_dist(entries_q[sel_p0_idx].rob_idx, rob_head_i))) begin
                        assert (sel_p1_valid && (sel_p1_idx == iq_idx_t'(i)))
                            else $fatal(1, "[INT_IQ ASSERTION FAILED] Younger branch (slot %0d, rob %0d) bypassed older ready ALU (slot %0d, rob %0d)!",
                                        sel_p0_idx, entries_q[sel_p0_idx].rob_idx, i, entries_q[i].rob_idx);
                    end
                end
            end

            // 4b. Port 0 strictly selects oldest/highest-priority ready uop unless issued to Port 1
            if (sel_p0_valid) begin
                for (int i = 0; i < INT_IQ_DEPTH; i++) begin
                    if (entries_q[i].valid && (iq_idx_t'(i) != sel_p0_idx) && ready_p0[i] &&
                        !(sel_p1_valid && (sel_p1_idx == iq_idx_t'(i)))) begin
                        assert (!is_older_or_tiebreak(
                            rob_dist(entries_q[i].rob_idx, rob_head_i),
                            entries_q[i].is_branch || (entries_q[i].uop_class == UOP_BRANCH),
                            iq_idx_t'(i),
                            rob_dist(entries_q[sel_p0_idx].rob_idx, rob_head_i),
                            entries_q[sel_p0_idx].is_branch || (entries_q[sel_p0_idx].uop_class == UOP_BRANCH),
                            sel_p0_idx))
                            else $fatal(1, "[INT_IQ ASSERTION FAILED] Port 0 selected slot %0d (rob %0d) when higher-priority slot %0d (rob %0d) was eligible!",
                                        sel_p0_idx, entries_q[sel_p0_idx].rob_idx, i, entries_q[i].rob_idx);
                    end
                end
            end

            // 5. Stale completion cannot wake operands
            if (wb0_valid_i && !wb0_comp_ack_i && (wb0_pnew_i != preg_t'(0))) begin
                for (int i = 0; i < INT_IQ_DEPTH; i++) begin
                    if (entries_q[i].valid && !entries_q[i].prs1_ready && (entries_q[i].prs1 == wb0_pnew_i)) begin
                        if (!wb1_wake || (wb1_pnew_i != entries_q[i].prs1)) begin
                            assert (!wb0_wake) else $fatal(1, "[INT_IQ ASSERTION FAILED] Stale Port 0 WB set prs1_ready!");
                        end
                    end
                    if (entries_q[i].valid && !entries_q[i].prs2_ready && (entries_q[i].prs2 == wb0_pnew_i)) begin
                        if (!wb1_wake || (wb1_pnew_i != entries_q[i].prs2)) begin
                            assert (!wb0_wake) else $fatal(1, "[INT_IQ ASSERTION FAILED] Stale Port 0 WB set prs2_ready!");
                        end
                    end
                end
            end
            if (wb1_valid_i && !wb1_comp_ack_i && (wb1_pnew_i != preg_t'(0))) begin
                for (int i = 0; i < INT_IQ_DEPTH; i++) begin
                    if (entries_q[i].valid && !entries_q[i].prs1_ready && (entries_q[i].prs1 == wb1_pnew_i)) begin
                        if (!wb0_wake || (wb0_pnew_i != entries_q[i].prs1)) begin
                            assert (!wb1_wake) else $fatal(1, "[INT_IQ ASSERTION FAILED] Stale Port 1 WB set prs1_ready!");
                        end
                    end
                    if (entries_q[i].valid && !entries_q[i].prs2_ready && (entries_q[i].prs2 == wb1_pnew_i)) begin
                        if (!wb0_wake || (wb0_pnew_i != entries_q[i].prs2)) begin
                            assert (!wb1_wake) else $fatal(1, "[INT_IQ ASSERTION FAILED] Stale Port 1 WB set prs2_ready!");
                        end
                    end
                end
            end
        end
    end
`endif

endmodule

`endif // FURSOY_S1_INT_IQ_SV
