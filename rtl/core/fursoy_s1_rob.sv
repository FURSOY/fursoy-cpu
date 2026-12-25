`ifndef FURSOY_S1_ROB_SV
`define FURSOY_S1_ROB_SV

// =============================================================================
// Fursoy Slice-1 Reorder Buffer (ROB) — S4-M1b Guard A Hot/Cold Offload
// =============================================================================
// 128-entry circular Reorder Buffer with:
// - Compact hot FF array entries_q[CAPACITY] (35b/entry: valid/epoch/completed/
//   exception/branch/mem_viol/fflags + rename dest).
// - Cold alloc-only-written / retire-only-read payload ({pc, inst, pold,
//   chkpt_id, is_fp, pold_fp} = 116b) offloaded into 2-bank (even/odd, 64x116b
//   each) 1R1W no-reset distributed RAM (0-cycle async read, 0 bank conflicts).
// - exc_cause[4:0] + exc_val[63:0] moved out of the 128-entry array into a
//   dedicated rob_dist-ordered multi-port oldest_exc_*_q tracker enforcing strict
//   3-step same-cycle recovery + older-exception priority (Guard A).
// - Optional RVV cold payload (8b) generated strictly when RVV_EN=1.
// Reference: docs/architecture/slice4-v1.md §3.2 (Guard A)
// =============================================================================

`include "fursoy_s1_pkg.sv"

module fursoy_s1_rob
    import fursoy_s1_pkg::*;
#(
    parameter int unsigned CAPACITY = ROB_DEPTH, // 128 entries
    parameter bit          RVV_EN   = 1'b0
) (
    input  logic                   clk_i,
    input  logic                   rst_i,

    // -------------------------------------------------------------------------
    // Allocation Interface (Rename Stage at tail_q)
    // -------------------------------------------------------------------------
    input  logic [1:0]             alloc_valid_i,
    input  areg_t                  alloc_rd_i         [1:0],
    input  preg_t                  alloc_pnew_i       [1:0],
    input  preg_t                  alloc_pold_i       [1:0],
    input  logic [1:0]             alloc_is_branch_i,
    input  chkpt_idx_t             alloc_chkpt_id_i   [1:0],
    input  logic [63:0]            alloc_pc_i         [1:0],

    // Milestone 8 Phase A Floating-Point Allocation Fields
    input  logic [1:0]             alloc_is_fp_i,
    input  logic [1:0]             alloc_fp_dest_valid_i,
    input  fpreg_t                 alloc_prd_fp_i     [1:0],
    input  fpreg_t                 alloc_pold_fp_i    [1:0],

    // Milestone 8 Phase D Vector Allocation Fields
    input  logic [1:0]             alloc_is_vec_i,
    input  logic [1:0]             alloc_vec_dest_valid_i,
    input  vreg_t                  alloc_prd_vec_i    [1:0],
    input  logic [31:0]            alloc_inst_i       [1:0],
    input  logic [1:0]             alloc_autocomp_i,

    output rob_idx_t               alloc_rob_idx_o    [1:0],
    output rob_epoch_t             alloc_rob_epoch_o  [1:0],
    output logic [1:0]             alloc_ready_o, // [0]: >=1 slot, [1]: >=2 slots

    // -------------------------------------------------------------------------
    // Execution Writeback Completion Interface (from EX stages)
    // -------------------------------------------------------------------------
    input  logic [4:0]             comp_valid_i,
    input  rob_idx_t               comp_rob_idx_i     [4:0],
    input  rob_epoch_t             comp_epoch_i       [4:0],
    input  logic [4:0]             comp_branch_mispred_i,
    input  logic [4:0]             comp_exception_i,
    input  logic [4:0]             comp_cause_i       [4:0],
    input  logic [63:0]            comp_val_i         [4:0],
    input  logic [4:0]             comp_fflags_i      [4:0],
    output logic [4:0]             comp_ack_o,
    // Dedicated Port 0 & Port 1 Branch Recovery ROB Qualification (avoids F2I / P1-buf mux loops)
    input  rob_idx_t               p0_br_chk_rob_idx_i,
    input  rob_epoch_t             p0_br_chk_epoch_i,
    output logic                   p0_br_chk_ack_o,
    input  rob_idx_t               p1_br_chk_rob_idx_i,
    input  rob_epoch_t             p1_br_chk_epoch_i,
    output logic                   p1_br_chk_ack_o,

    // Vector Execution Completion Interface (non-speculative ROB-head completion)
    input  logic                   vec_comp_valid_i,
    input  rob_idx_t               vec_comp_rob_idx_i,
    input  rob_epoch_t             vec_comp_epoch_i,
    input  logic                   vec_comp_exception_i,
    input  logic [4:0]             vec_comp_cause_i,
    input  logic [63:0]            vec_comp_val_i,

    // -------------------------------------------------------------------------
    // In-Order Retirement Interface (Retirement Stage at head_q)
    // -------------------------------------------------------------------------
    input  logic                   retire_ready_i,
    // Milestone 9 Phase A: Asynchronous Interrupt Retirement Gate
    input  logic                   irq_pending_i,

    // Milestone 5 Phase B1 Memory Disambiguation Violation & Replay
    input  logic                   lsu_violation_valid_i,
    input  rob_idx_t               lsu_violation_rob_idx_i,
    input  rob_epoch_t             lsu_violation_rob_epoch_i,
    input  logic                   lsu_retire0_allow_i,
    input  logic                   lsu_retire1_allow_i,

    output logic                   retire_replay_o,
    output logic [63:0]            retire_replay_pc_o,

    output logic [1:0]             retire_valid_o,
    output areg_t                  retire_rd_o        [1:0],
    output preg_t                  retire_pnew_o      [1:0],
    output preg_t                  retire_pold_o      [1:0],
    output logic [1:0]             retire_is_branch_o,
    output chkpt_idx_t             retire_chkpt_id_o  [1:0],
    output logic [63:0]            retire_pc_o        [1:0],
    output rob_idx_t               retire_rob_idx_o   [1:0],
    output rob_epoch_t             retire_epoch_o     [1:0],

    // Milestone 8 Phase A Floating-Point Retirement Fields
    output logic [1:0]             retire_is_fp_o,
    output logic [1:0]             retire_fp_dest_valid_o,
    output fpreg_t                 retire_prd_fp_o    [1:0],
    output fpreg_t                 retire_pold_fp_o   [1:0],
    output logic [4:0]             retire_fflags_o    [1:0],

    // Milestone 8 Phase D Vector Retirement Fields
    output logic [1:0]             retire_is_vec_o,
    output logic [1:0]             retire_vec_dest_valid_o,
    output vreg_t                  retire_prd_vec_o   [1:0],

    // Precise Exception / Flush Trigger at ROB Head
    output logic                   retire_exception_o,
    output logic [4:0]             retire_exc_cause_o,
    output logic [63:0]            retire_exc_pc_o,
    output logic [63:0]            retire_exc_val_o,

    // -------------------------------------------------------------------------
    // Branch Misprediction Recovery Interface
    // -------------------------------------------------------------------------
    input  logic                   recover_start_i,
    input  rob_idx_t               recover_rob_idx_i,

    output logic [1:0]             recover_pnew_valid_o,
    output preg_t                  recover_pnew_o     [1:0],
    output logic [1:0]             recover_pnew_fp_valid_o,
    output fpreg_t                 recover_pnew_fp_o  [1:0],
    output logic [1:0]             recover_rob_valid_o,
    output rob_idx_t               recover_rob_idx_o  [1:0],
    output logic                   recovering_o,

    // -------------------------------------------------------------------------
    // Full Architectural Flush Interface
    // -------------------------------------------------------------------------
    input  logic                   flush_valid_i,

    // -------------------------------------------------------------------------
    // Status & Pointer Exports
    // -------------------------------------------------------------------------
    output rob_idx_t               head_o,
    output rob_idx_t               head_next_o,
    output rob_idx_t               tail_o,
    output logic [ROB_CNT_W-1:0]   count_o,
    output logic                   empty_o,
    output logic                   full_o,

    // Diagnostics
    output logic                   diag_head_valid_o,
    output logic                   diag_head_completed_o,
    output logic                   diag_head_exception_o,
    output areg_t                  diag_head_rd_o,
    output preg_t                  diag_head_pnew_o,
    output logic                   diag_head_is_branch_o
);

    localparam int unsigned BANK_DEPTH = CAPACITY / 2;
    localparam int unsigned BANK_IDX_W = ROB_IDX_W - 1;

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_br_mispred = &{1'b0, comp_branch_mispred_i};
    /* verilator lint_on UNUSEDSIGNAL */

    assign diag_head_valid_o     = entry0.valid;
    assign diag_head_completed_o = entry0.completed;
    assign diag_head_exception_o = entry0.exception;
    assign diag_head_rd_o        = entry0.rd;
    assign diag_head_pnew_o      = entry0.pnew;
    assign diag_head_is_branch_o = entry0.is_branch;

    // -------------------------------------------------------------------------
    // 1. Hot ROB Storage & Pointers (35b x CAPACITY)
    // -------------------------------------------------------------------------
    rob_entry_t entries_q    [CAPACITY];
    rob_epoch_t slot_epoch_q [CAPACITY];
    rob_idx_t   head_q;
    rob_idx_t   tail_q;
    logic [ROB_CNT_W-1:0] count_q;

    // Recovery FSM State & Registers
    logic       recovering_q;
    rob_idx_t   target_tail_q;

    // Guard A: Dedicated oldest-exception tracker (exc_cause + exc_val offloaded from 128-entry array)
    logic        oldest_exc_valid_q;
    rob_idx_t    oldest_exc_idx_q;
    rob_epoch_t  oldest_exc_epoch_q;
    logic [4:0]  oldest_exc_cause_q;
    logic [63:0] oldest_exc_val_q;

    // Circular ROB pointer helpers
    function automatic rob_idx_t inc_rob(input rob_idx_t ptr, input [2:0] val);
        if (CAPACITY == (1 << ROB_IDX_W)) begin
            return ptr + ROB_IDX_W'(val);
        end else begin
            logic [ROB_IDX_W:0] sum;
            sum = {1'b0, ptr} + (ROB_IDX_W+1)'(val);
            return (sum >= (ROB_IDX_W+1)'(CAPACITY))
                 ? (sum[ROB_IDX_W-1:0] - ROB_IDX_W'(CAPACITY))
                 : sum[ROB_IDX_W-1:0];
        end
    endfunction

    function automatic rob_idx_t dec_rob(input rob_idx_t ptr, input [2:0] val);
        if (CAPACITY == (1 << ROB_IDX_W)) begin
            return ptr - ROB_IDX_W'(val);
        end else begin
            logic signed [ROB_IDX_W+1:0] diff;
            diff = $signed({2'b00, ptr}) - $signed({{(ROB_IDX_W-1){1'b0}}, val});
            return (diff < 0)
                 ? (diff[ROB_IDX_W-1:0] + ROB_IDX_W'(CAPACITY))
                 : diff[ROB_IDX_W-1:0];
        end
    endfunction

    function automatic rob_idx_t rob_dist_cap(input rob_idx_t idx, input rob_idx_t base);
        if (CAPACITY == (1 << ROB_IDX_W)) begin
            return idx - base;
        end else begin
            return (idx >= base) ? (idx - base) : (idx + ROB_IDX_W'(CAPACITY) - base);
        end
    endfunction

    // -------------------------------------------------------------------------
    // 2. Cold Payload 2-Bank (Even/Odd) 1R1W No-Reset Distributed RAM (84b + 32b head-only inst)
    //    Alloc writes tail_q & tail_q+1 (opposite parity -> 1W/bank).
    //    Retire reads head_q & head_q+1 (opposite parity -> 1R/bank).
    //    inst[31:0] is only consumed at head_q (illegal-instruction mtval), avoiding dead slot-1 muxes.
    // -------------------------------------------------------------------------
    (* ram_style = "distributed" *) rob_cold_t   cold_even_q [BANK_DEPTH];
    (* ram_style = "distributed" *) rob_cold_t   cold_odd_q  [BANK_DEPTH];
    (* ram_style = "distributed" *) logic [31:0] inst_even_q [BANK_DEPTH];
    (* ram_style = "distributed" *) logic [31:0] inst_odd_q  [BANK_DEPTH];

    rob_idx_t head_next;
    assign head_next   = inc_rob(head_q, 3'd1);
    assign head_next_o = head_next;

    rob_idx_t tail1_comb;
    assign tail1_comb = inc_rob(tail_q, 3'd1);

    wire alloc_en = !rst_i && !flush_valid_i && !recover_start_i && !recovering_q;

    rob_cold_t cold_alloc0, cold_alloc1;
    always_comb begin
        cold_alloc0.pc       = alloc_pc_i[0];
        cold_alloc0.pold     = alloc_pold_i[0];
        cold_alloc0.chkpt_id = alloc_chkpt_id_i[0];
        cold_alloc0.is_fp    = alloc_is_fp_i[0];
        cold_alloc0.pold_fp  = alloc_pold_fp_i[0];

        cold_alloc1.pc       = alloc_pc_i[1];
        cold_alloc1.pold     = alloc_pold_i[1];
        cold_alloc1.chkpt_id = alloc_chkpt_id_i[1];
        cold_alloc1.is_fp    = alloc_is_fp_i[1];
        cold_alloc1.pold_fp  = alloc_pold_fp_i[1];
    end

    wire                  cold_even_we    = alloc_en && ((!tail_q[0] && alloc_valid_i[0]) || (tail_q[0] && alloc_valid_i[1]));
    wire [BANK_IDX_W-1:0] cold_even_waddr = tail_q[0] ? tail1_comb[ROB_IDX_W-1:1] : tail_q[ROB_IDX_W-1:1];
    rob_cold_t            cold_even_wdata;
    assign cold_even_wdata                = (!tail_q[0]) ? cold_alloc0 : cold_alloc1;
    wire [31:0]           inst_even_wdata = (!tail_q[0]) ? alloc_inst_i[0] : alloc_inst_i[1];

    wire                  cold_odd_we     = alloc_en && ((tail_q[0] && alloc_valid_i[0]) || (!tail_q[0] && alloc_valid_i[1]));
    wire [BANK_IDX_W-1:0] cold_odd_waddr  = tail_q[ROB_IDX_W-1:1]; // When !tail_q[0], tail1_comb[HI:1] == tail_q[HI:1]
    rob_cold_t            cold_odd_wdata;
    assign cold_odd_wdata                 = (tail_q[0]) ? cold_alloc0 : cold_alloc1;
    wire [31:0]           inst_odd_wdata  = (tail_q[0]) ? alloc_inst_i[0] : alloc_inst_i[1];

    always_ff @(posedge clk_i) begin
        if (cold_even_we) begin
            cold_even_q[cold_even_waddr] <= cold_even_wdata;
            inst_even_q[cold_even_waddr] <= inst_even_wdata;
        end
    end
    always_ff @(posedge clk_i) begin
        if (cold_odd_we) begin
            cold_odd_q[cold_odd_waddr] <= cold_odd_wdata;
            inst_odd_q[cold_odd_waddr] <= inst_odd_wdata;
        end
    end

    wire [BANK_IDX_W-1:0] cold_even_raddr = head_q[0] ? head_next[ROB_IDX_W-1:1] : head_q[ROB_IDX_W-1:1];
    wire [BANK_IDX_W-1:0] cold_odd_raddr  = head_q[ROB_IDX_W-1:1];

    rob_cold_t cold_even_rdata, cold_odd_rdata, cold0, cold1;
    assign cold_even_rdata = cold_even_q[cold_even_raddr];
    assign cold_odd_rdata  = cold_odd_q[cold_odd_raddr];
    assign cold0           = head_q[0] ? cold_odd_rdata  : cold_even_rdata;
    assign cold1           = head_q[0] ? cold_even_rdata : cold_odd_rdata;
    wire [31:0] head_inst  = head_q[0] ? inst_odd_q[head_q[ROB_IDX_W-1:1]] : inst_even_q[head_q[ROB_IDX_W-1:1]];

    // Optional RVV cold payload (pruned to 0 cells when RVV_EN == 1'b0)
    rob_vec_cold_t vec_cold0, vec_cold1;
    generate
        if (RVV_EN) begin : gen_rvv_rob
            (* ram_style = "distributed" *) rob_vec_cold_t vec_even_q [BANK_DEPTH];
            (* ram_style = "distributed" *) rob_vec_cold_t vec_odd_q  [BANK_DEPTH];

            rob_vec_cold_t vec_alloc0, vec_alloc1;
            assign vec_alloc0 = '{is_vec: alloc_is_vec_i[0], vec_dest_valid: alloc_vec_dest_valid_i[0], prd_vec: alloc_prd_vec_i[0]};
            assign vec_alloc1 = '{is_vec: alloc_is_vec_i[1], vec_dest_valid: alloc_vec_dest_valid_i[1], prd_vec: alloc_prd_vec_i[1]};

            rob_vec_cold_t vec_even_wdata, vec_odd_wdata;
            assign vec_even_wdata = (!tail_q[0]) ? vec_alloc0 : vec_alloc1;
            assign vec_odd_wdata  = ( tail_q[0]) ? vec_alloc0 : vec_alloc1;

            always_ff @(posedge clk_i) begin
                if (cold_even_we) vec_even_q[cold_even_waddr] <= vec_even_wdata;
            end
            always_ff @(posedge clk_i) begin
                if (cold_odd_we)  vec_odd_q[cold_odd_waddr]   <= vec_odd_wdata;
            end

            rob_vec_cold_t vec_even_rdata, vec_odd_rdata;
            assign vec_even_rdata = vec_even_q[cold_even_raddr];
            assign vec_odd_rdata  = vec_odd_q[cold_odd_raddr];
            assign vec_cold0      = head_q[0] ? vec_odd_rdata  : vec_even_rdata;
            assign vec_cold1      = head_q[0] ? vec_even_rdata : vec_odd_rdata;
        end else begin : gen_no_rvv_rob
            assign vec_cold0 = '0;
            assign vec_cold1 = '0;
            /* verilator lint_off UNUSEDSIGNAL */
            wire _unused_rvv_rob = &{1'b0,
                alloc_is_vec_i, alloc_vec_dest_valid_i, alloc_prd_vec_i[0], alloc_prd_vec_i[1],
                vec_comp_valid_i, vec_comp_rob_idx_i, vec_comp_epoch_i,
                vec_comp_exception_i, vec_comp_cause_i, vec_comp_val_i
            };
            /* verilator lint_on UNUSEDSIGNAL */
        end
    endgenerate

    // -------------------------------------------------------------------------
    // 3. Allocation Peeks & Readiness
    // -------------------------------------------------------------------------
    assign alloc_rob_idx_o[0]   = tail_q;
    assign alloc_rob_idx_o[1]   = tail1_comb;
    assign alloc_rob_epoch_o[0] = slot_epoch_q[tail_q];
    assign alloc_rob_epoch_o[1] = slot_epoch_q[tail1_comb];

    // Live completion qualification against slot validity, completion status, and epoch
    logic [4:0] comp_match;
    for (genvar gw = 0; gw < 5; gw++) begin : gen_comp_match
        assign comp_match[gw] = comp_valid_i[gw] &&
                                entries_q[comp_rob_idx_i[gw]].valid &&
                                !entries_q[comp_rob_idx_i[gw]].completed &&
                                (entries_q[comp_rob_idx_i[gw]].epoch == comp_epoch_i[gw]);
    end
    assign comp_ack_o = comp_match;

    assign p0_br_chk_ack_o = entries_q[p0_br_chk_rob_idx_i].valid &&
                             !entries_q[p0_br_chk_rob_idx_i].completed &&
                             (entries_q[p0_br_chk_rob_idx_i].epoch == p0_br_chk_epoch_i);
    assign p1_br_chk_ack_o = entries_q[p1_br_chk_rob_idx_i].valid &&
                             !entries_q[p1_br_chk_rob_idx_i].completed &&
                             (entries_q[p1_br_chk_rob_idx_i].epoch == p1_br_chk_epoch_i);

    wire vec_comp_match = RVV_EN && vec_comp_valid_i &&
                          entries_q[vec_comp_rob_idx_i].valid &&
                          !entries_q[vec_comp_rob_idx_i].completed &&
                          (entries_q[vec_comp_rob_idx_i].epoch == vec_comp_epoch_i);

    logic [ROB_CNT_W-1:0] free_slots;
    assign free_slots = ROB_CNT_W'(CAPACITY) - count_q;

    assign alloc_ready_o[0] = !recovering_q && (free_slots >= ROB_CNT_W'(1));
    assign alloc_ready_o[1] = !recovering_q && (free_slots >= ROB_CNT_W'(2));

    assign head_o       = head_q;
    assign tail_o       = tail_q;
    assign count_o      = count_q;
    assign empty_o      = (count_q == ROB_CNT_W'(0));
    assign full_o       = (count_q == ROB_CNT_W'(CAPACITY));
    assign recovering_o = recovering_q;

    // -------------------------------------------------------------------------
    // 4. In-Order Retirement Logic at head_q & Oldest-Exception Bypass
    // -------------------------------------------------------------------------
    /* verilator lint_off UNUSEDSIGNAL */
    rob_entry_t entry0;
    rob_entry_t entry1;
    /* verilator lint_on UNUSEDSIGNAL */
    assign entry0 = entries_q[head_q];
    assign entry1 = entries_q[head_next];

    logic        entry0_completed_eff;
    logic        entry0_exception_eff;
    logic [4:0]  entry0_exc_cause_eff;
    logic [4:0]  entry0_fflags_eff;
    logic [63:0] entry0_exc_val_eff;
`ifndef SYNTHESIS
    logic        entry0_comp_exc_hit;
`endif

    logic        entry1_completed_eff;
    logic        entry1_exception_eff;
    logic [4:0]  entry1_fflags_eff;

    wire oldest_exc_at_head = oldest_exc_valid_q &&
                              (oldest_exc_idx_q == head_q) &&
                              (oldest_exc_epoch_q == entry0.epoch);

    always_comb begin
        logic entry0_exc_locked;
        entry0_completed_eff = entry0.completed;
        entry0_exception_eff = entry0.exception;
        entry0_exc_cause_eff = oldest_exc_at_head ? oldest_exc_cause_q : 5'd0;
        entry0_exc_val_eff   = oldest_exc_at_head ? oldest_exc_val_q   : 64'd0;
        entry0_exc_locked    = oldest_exc_at_head;
        entry0_fflags_eff    = entry0.fflags;
`ifndef SYNTHESIS
        entry0_comp_exc_hit  = 1'b0;
`endif

        for (int unsigned w = 0; w < 5; w++) begin
            if (comp_match[w] && (comp_rob_idx_i[w] == head_q)) begin
                entry0_completed_eff = 1'b1;
                entry0_fflags_eff    = comp_fflags_i[w];
                if (comp_exception_i[w]) begin
                    entry0_exception_eff = 1'b1;
                    if (!entry0_exc_locked) begin
                        entry0_exc_cause_eff = comp_cause_i[w];
                        entry0_exc_val_eff   = comp_val_i[w];
                        entry0_exc_locked    = 1'b1;
                    end
`ifndef SYNTHESIS
                    entry0_comp_exc_hit  = 1'b1;
`endif
                end
            end
        end
        if (RVV_EN && vec_comp_match && (vec_comp_rob_idx_i == head_q)) begin
            entry0_completed_eff = 1'b1;
            if (vec_comp_exception_i) begin
                entry0_exception_eff = 1'b1;
                if (!entry0_exc_locked) begin
                    entry0_exc_cause_eff = vec_comp_cause_i;
                    entry0_exc_val_eff   = vec_comp_val_i;
                    entry0_exc_locked    = 1'b1;
                end
`ifndef SYNTHESIS
                entry0_comp_exc_hit  = 1'b1;
`endif
            end
        end

        entry1_completed_eff = entry1.completed;
        entry1_exception_eff = entry1.exception;
        entry1_fflags_eff    = entry1.fflags;
        for (int unsigned w = 0; w < 5; w++) begin
            if (comp_match[w] && (comp_rob_idx_i[w] == head_next)) begin
                entry1_completed_eff = 1'b1;
                entry1_fflags_eff    = comp_fflags_i[w];
                if (comp_exception_i[w]) begin
                    entry1_exception_eff = 1'b1;
                end
            end
        end
        if (RVV_EN && vec_comp_match && (vec_comp_rob_idx_i == head_next)) begin
            entry1_completed_eff = 1'b1;
            if (vec_comp_exception_i) begin
                entry1_exception_eff = 1'b1;
            end
        end
    end

    // Effective memory violation detection at head
    wire entry0_mem_violation_eff = entry0.mem_violation ||
        (lsu_violation_valid_i && (lsu_violation_rob_idx_i == head_q) &&
         (lsu_violation_rob_epoch_i == entry0.epoch));

    wire entry1_mem_violation_eff = entry1.mem_violation ||
        (lsu_violation_valid_i && (lsu_violation_rob_idx_i == head_next) &&
         (lsu_violation_rob_epoch_i == entry1.epoch));

    wire head_in_recovery = recovering_q && (head_q == target_tail_q);

    // Replay detection at head (Violation suppresses speculative exception)
    wire head_has_replay    = (count_q >= ROB_CNT_W'(1)) && entry0.valid && entry0.completed &&
                              entry0_mem_violation_eff && !head_in_recovery;
    wire head_has_exception = (count_q >= ROB_CNT_W'(1)) && entry0.valid && entry0_completed_eff &&
                              entry0_exception_eff && !entry0_mem_violation_eff && !head_in_recovery;

    assign retire_replay_o    = head_has_replay;
    assign retire_replay_pc_o = cold0.pc;

    assign retire_exception_o = head_has_exception;
    assign retire_exc_cause_o = entry0_exc_cause_eff;
    assign retire_exc_pc_o    = cold0.pc;
    assign retire_exc_val_o   = (entry0_exc_cause_eff == 5'd2 && entry0_exc_val_eff == 64'd0)
                              ? {32'd0, head_inst}
                              : entry0_exc_val_eff;

    wire rec_allows_uop0 = (!recover_start_i || (head_q != recover_rob_idx_i)) &&
                           (!recovering_q || (head_q != target_tail_q));
    wire rec_allows_uop1 = (!recover_start_i || (head_next != recover_rob_idx_i)) &&
                           (!recovering_q || (head_next != target_tail_q));

    // Retirement conditions
    wire uop0_can_retire = (count_q >= ROB_CNT_W'(1)) && entry0.valid && entry0_completed_eff &&
                           !entry0_exception_eff && !entry0_mem_violation_eff &&
                           lsu_retire0_allow_i && rec_allows_uop0;
    wire uop1_can_retire = uop0_can_retire && (count_q >= ROB_CNT_W'(2)) && entry1.valid && entry1_completed_eff &&
                           !entry1_exception_eff && !entry1_mem_violation_eff &&
                           lsu_retire1_allow_i && rec_allows_uop1;

    logic [1:0] retire_grant;
    always_comb begin
        retire_grant = 2'b00;
        if (!flush_valid_i && retire_ready_i && !head_has_exception && !head_has_replay && !irq_pending_i) begin
            if (uop1_can_retire) begin
                retire_grant = 2'b11;
            end else if (uop0_can_retire) begin
                retire_grant = 2'b01;
            end
        end
    end

    assign retire_valid_o[0]     = retire_grant[0];
    assign retire_rd_o[0]        = entry0.rd;
    assign retire_pnew_o[0]      = entry0.pnew;
    assign retire_pold_o[0]      = cold0.pold;
    assign retire_is_branch_o[0] = entry0.is_branch;
    assign retire_chkpt_id_o[0]  = cold0.chkpt_id;
    assign retire_pc_o[0]        = cold0.pc;
    assign retire_rob_idx_o[0]   = head_q;
    assign retire_epoch_o[0]     = entry0.epoch;

    assign retire_is_fp_o[0]         = cold0.is_fp;
    assign retire_fp_dest_valid_o[0] = entry0.fp_dest_valid;
    assign retire_prd_fp_o[0]        = entry0.prd_fp;
    assign retire_pold_fp_o[0]       = cold0.pold_fp;
    assign retire_fflags_o[0]        = entry0_fflags_eff;

    assign retire_is_vec_o[0]         = vec_cold0.is_vec;
    assign retire_vec_dest_valid_o[0] = vec_cold0.vec_dest_valid;
    assign retire_prd_vec_o[0]        = vec_cold0.prd_vec;

    assign retire_valid_o[1]     = retire_grant[1];
    assign retire_rd_o[1]        = entry1.rd;
    assign retire_pnew_o[1]      = entry1.pnew;
    assign retire_pold_o[1]      = cold1.pold;
    assign retire_is_branch_o[1] = entry1.is_branch;
    assign retire_chkpt_id_o[1]  = cold1.chkpt_id;
    assign retire_pc_o[1]        = cold1.pc;
    assign retire_rob_idx_o[1]   = head_next;
    assign retire_epoch_o[1]     = entry1.epoch;

    assign retire_is_fp_o[1]         = cold1.is_fp;
    assign retire_fp_dest_valid_o[1] = entry1.fp_dest_valid;
    assign retire_prd_fp_o[1]        = entry1.prd_fp;
    assign retire_pold_fp_o[1]       = cold1.pold_fp;
    assign retire_fflags_o[1]        = entry1_fflags_eff;

    assign retire_is_vec_o[1]         = vec_cold1.is_vec;
    assign retire_vec_dest_valid_o[1] = vec_cold1.vec_dest_valid;
    assign retire_prd_vec_o[1]        = vec_cold1.prd_vec;

    logic [1:0] num_retire;
    assign num_retire = (retire_grant == 2'b11) ? 2'd2 :
                        (retire_grant[0])       ? 2'd1 : 2'd0;

    // Number of allocations
    logic [1:0] num_alloc;
    assign num_alloc = (alloc_valid_i == 2'b11) ? 2'd2 :
                       (alloc_valid_i[0])       ? 2'd1 : 2'd0;

    // -------------------------------------------------------------------------
    // 5. Guard A: Strict 3-Step Oldest-Exception Tracker Next-State Logic
    //    (a) Filter existing oldest_exc_*_q against retirement & recovery squash
    //    (b) Filter all same-cycle incoming completion exception candidates
    //    (c) Select strictly oldest by rob_dist(idx, head_q) via parallel
    //        pairwise age-matrix (eliminates serial 5-stage comparator chain -> >=500 MHz)
    // -------------------------------------------------------------------------
    logic        nxt_oldest_exc_valid;
    rob_idx_t    nxt_oldest_exc_idx;
    rob_epoch_t  nxt_oldest_exc_epoch;
    logic [4:0]  nxt_oldest_exc_cause;
    logic [63:0] nxt_oldest_exc_val;

    wire rob_idx_t rec_start_dist = rob_dist_cap(recover_rob_idx_i, head_q);
    wire rob_idx_t rec_walk_dist  = rob_dist_cap(target_tail_q, head_q);

    function automatic logic idx_survives_rec(input rob_idx_t d_idx);
        if (recover_start_i) begin
            return (d_idx <= rec_start_dist);
        end else if (recovering_q) begin
            return (head_q != target_tail_q) && (d_idx < rec_walk_dist);
        end else begin
            return 1'b1;
        end
    endfunction

    wire        oldest_exc_entry_valid = entries_q[oldest_exc_idx_q].valid;
    rob_epoch_t oldest_exc_entry_epoch;
    assign oldest_exc_entry_epoch      = entries_q[oldest_exc_idx_q].epoch;

    localparam int unsigned EXC_NUM_CANDS = RVV_EN ? 7 : 6;

    logic [EXC_NUM_CANDS-1:0] exc_cand_valid;
    rob_idx_t                 exc_cand_dist  [EXC_NUM_CANDS];
    rob_idx_t                 exc_cand_idx   [EXC_NUM_CANDS];
    rob_epoch_t               exc_cand_epoch [EXC_NUM_CANDS];
    logic [4:0]               exc_cand_cause [EXC_NUM_CANDS];
    logic [63:0]              exc_cand_val   [EXC_NUM_CANDS];
    logic [EXC_NUM_CANDS-1:0] exc_cand_win;

    // Candidate 0: existing oldest_exc_*_q (Step a)
    wire old_not_retiring_w = !(retire_grant[0] && (oldest_exc_idx_q == head_q)) &&
                              !(retire_grant[1] && (oldest_exc_idx_q == head_next));
    wire old_still_valid_w  = oldest_exc_valid_q &&
                              oldest_exc_entry_valid &&
                              (oldest_exc_entry_epoch == oldest_exc_epoch_q);
    assign exc_cand_dist[0]  = rob_dist_cap(oldest_exc_idx_q, head_q);
    assign exc_cand_valid[0] = old_still_valid_w && old_not_retiring_w && idx_survives_rec(exc_cand_dist[0]);
    assign exc_cand_idx[0]   = oldest_exc_idx_q;
    assign exc_cand_epoch[0] = oldest_exc_epoch_q;
    assign exc_cand_cause[0] = oldest_exc_cause_q;
    assign exc_cand_val[0]   = oldest_exc_val_q;

    // Candidates 1..5: same-cycle incoming completion exception ports 0..4 (Step b)
    for (genvar gw = 0; gw < 5; gw++) begin : gen_exc_cand_w
        assign exc_cand_dist[gw + 1]  = rob_dist_cap(comp_rob_idx_i[gw], head_q);
        assign exc_cand_valid[gw + 1] = comp_match[gw] && comp_exception_i[gw] &&
                                        idx_survives_rec(exc_cand_dist[gw + 1]);
        assign exc_cand_idx[gw + 1]   = comp_rob_idx_i[gw];
        assign exc_cand_epoch[gw + 1] = comp_epoch_i[gw];
        assign exc_cand_cause[gw + 1] = comp_cause_i[gw];
        assign exc_cand_val[gw + 1]   = comp_val_i[gw];
    end

    // Optional Candidate 6: vector completion exception when RVV_EN=1
    generate
        if (RVV_EN) begin : gen_exc_cand_vec
            assign exc_cand_dist[6]  = rob_dist_cap(vec_comp_rob_idx_i, head_q);
            assign exc_cand_valid[6] = vec_comp_match && vec_comp_exception_i &&
                                       idx_survives_rec(exc_cand_dist[6]);
            assign exc_cand_idx[6]   = vec_comp_rob_idx_i;
            assign exc_cand_epoch[6] = vec_comp_epoch_i;
            assign exc_cand_cause[6] = vec_comp_cause_i;
            assign exc_cand_val[6]   = vec_comp_val_i;
        end
    endgenerate

    // Step (c): Parallel pairwise age-matrix (tie-breaks to lower candidate index)
    always_comb begin : blk_oldest_exc_next
        for (int unsigned i = 0; i < EXC_NUM_CANDS; i++) begin
            logic beats_all;
            beats_all = exc_cand_valid[i];
            for (int unsigned j = 0; j < EXC_NUM_CANDS; j++) begin
                if (j < i) begin
                    beats_all = beats_all && (!exc_cand_valid[j] || (exc_cand_dist[i] < exc_cand_dist[j]));
                end else if (j > i) begin
                    beats_all = beats_all && (!exc_cand_valid[j] || (exc_cand_dist[i] <= exc_cand_dist[j]));
                end
            end
            exc_cand_win[i] = beats_all;
        end

        nxt_oldest_exc_valid = |exc_cand_valid;
        nxt_oldest_exc_idx   = '0;
        nxt_oldest_exc_epoch = '0;
        nxt_oldest_exc_cause = 5'd0;
        nxt_oldest_exc_val   = 64'd0;

        for (int unsigned i = 0; i < EXC_NUM_CANDS; i++) begin
            if (exc_cand_win[i]) begin
                nxt_oldest_exc_idx   = nxt_oldest_exc_idx   | exc_cand_idx[i];
                nxt_oldest_exc_epoch = nxt_oldest_exc_epoch | exc_cand_epoch[i];
                nxt_oldest_exc_cause = nxt_oldest_exc_cause | exc_cand_cause[i];
                nxt_oldest_exc_val   = nxt_oldest_exc_val   | exc_cand_val[i];
            end
        end
    end

    // -------------------------------------------------------------------------
    // 6. Branch Recovery Walk Logic (Backwards from tail_q)
    // -------------------------------------------------------------------------
    rob_idx_t rec_cand0;
    rob_idx_t rec_cand1;
    assign rec_cand0 = dec_rob(tail_q, 3'd1);
    assign rec_cand1 = dec_rob(tail_q, 3'd2);

    logic [1:0] rec_squash_cnt;
    preg_t      rec_pnew0;
    preg_t      rec_pnew1;
    logic       rec_valid0;
    logic       rec_valid1;

    // Milestone 8 Phase A FP recovery signals
    fpreg_t     rec_pnew_fp0;
    fpreg_t     rec_pnew_fp1;
    logic       rec_valid_fp0;
    logic       rec_valid_fp1;
    logic       rec_rob_v0;
    logic       rec_rob_v1;

    wire    rec_e0_valid   = entries_q[rec_cand0].valid;
    wire    rec_e0_fp_dv   = entries_q[rec_cand0].fp_dest_valid;
    areg_t  rec_e0_rd;
    preg_t  rec_e0_pnew;
    fpreg_t rec_e0_prd_fp;
    assign  rec_e0_rd      = entries_q[rec_cand0].rd;
    assign  rec_e0_pnew    = entries_q[rec_cand0].pnew;
    assign  rec_e0_prd_fp  = entries_q[rec_cand0].prd_fp;

    wire    rec_e1_valid   = entries_q[rec_cand1].valid;
    wire    rec_e1_fp_dv   = entries_q[rec_cand1].fp_dest_valid;
    areg_t  rec_e1_rd;
    preg_t  rec_e1_pnew;
    fpreg_t rec_e1_prd_fp;
    assign  rec_e1_rd      = entries_q[rec_cand1].rd;
    assign  rec_e1_pnew    = entries_q[rec_cand1].pnew;
    assign  rec_e1_prd_fp  = entries_q[rec_cand1].prd_fp;

    always_comb begin
        rec_squash_cnt = 2'd0;
        rec_pnew0      = '0;
        rec_pnew1      = '0;
        rec_valid0     = 1'b0;
        rec_valid1     = 1'b0;

        rec_pnew_fp0   = '0;
        rec_pnew_fp1   = '0;
        rec_valid_fp0  = 1'b0;
        rec_valid_fp1  = 1'b0;
        rec_rob_v0     = 1'b0;
        rec_rob_v1     = 1'b0;

        if (recovering_q && (tail_q != target_tail_q) && (count_q > ROB_CNT_W'(num_retire))) begin
            // First candidate entry
            rec_squash_cnt = 2'd1;
            rec_rob_v0     = rec_e0_valid;
            if (rec_e0_valid && (!rec_e0_fp_dv) && (rec_e0_rd != 5'd0)) begin
                rec_valid0 = 1'b1;
                rec_pnew0  = rec_e0_pnew;
            end
            if (rec_e0_valid && rec_e0_fp_dv) begin
                rec_valid_fp0 = 1'b1;
                rec_pnew_fp0  = rec_e0_prd_fp;
            end

            // Second candidate entry (if rec_cand0 was not already the target and capacity allows)
            if ((rec_cand0 != target_tail_q) && (count_q > (ROB_CNT_W'(num_retire) + ROB_CNT_W'(1)))) begin
                rec_squash_cnt = 2'd2;
                rec_rob_v1     = rec_e1_valid;
                if (rec_e1_valid && (!rec_e1_fp_dv) && (rec_e1_rd != 5'd0)) begin
                    rec_valid1 = 1'b1;
                    rec_pnew1  = rec_e1_pnew;
                end
                if (rec_e1_valid && rec_e1_fp_dv) begin
                    rec_valid_fp1 = 1'b1;
                    rec_pnew_fp1  = rec_e1_prd_fp;
                end
            end
        end
    end

    assign recover_pnew_valid_o[0]    = rec_valid0;
    assign recover_pnew_valid_o[1]    = rec_valid1;
    assign recover_pnew_o[0]          = rec_pnew0;
    assign recover_pnew_o[1]          = rec_pnew1;

    assign recover_pnew_fp_valid_o[0] = rec_valid_fp0;
    assign recover_pnew_fp_valid_o[1] = rec_valid_fp1;
    assign recover_pnew_fp_o[0]       = rec_pnew_fp0;
    assign recover_pnew_fp_o[1]       = rec_pnew_fp1;

    assign recover_rob_valid_o[0]     = rec_rob_v0;
    assign recover_rob_valid_o[1]     = rec_rob_v1;
    assign recover_rob_idx_o[0]       = rec_cand0;
    assign recover_rob_idx_o[1]       = rec_cand1;

    rob_idx_t target_tail_comb;
    rob_idx_t next_tail_comb;

    assign target_tail_comb = inc_rob(recover_rob_idx_i, 3'd1);
    assign next_tail_comb   = dec_rob(tail_q, {1'b0, rec_squash_cnt});

    // -------------------------------------------------------------------------
    // 7. Sequential State Update
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            head_q             <= '0;
            tail_q             <= '0;
            count_q            <= '0;
            recovering_q       <= 1'b0;
            target_tail_q      <= '0;
            oldest_exc_valid_q <= 1'b0;
            oldest_exc_idx_q   <= '0;
            oldest_exc_epoch_q <= '0;
            oldest_exc_cause_q <= 5'd0;
            oldest_exc_val_q   <= 64'd0;
            /* verilator lint_off BLKSEQ */
            for (int unsigned i = 0; i < CAPACITY; i++) begin
                entries_q[i]    = '0;
                slot_epoch_q[i] = '0;
            end
            /* verilator lint_on BLKSEQ */
        end else if (flush_valid_i) begin
            // Full Architectural Flush: clear valid bits & oldest_exc, advance slot epochs
            head_q             <= '0;
            tail_q             <= '0;
            count_q            <= '0;
            recovering_q       <= 1'b0;
            target_tail_q      <= '0;
            oldest_exc_valid_q <= 1'b0;
            oldest_exc_idx_q   <= '0;
            oldest_exc_epoch_q <= '0;
            oldest_exc_cause_q <= 5'd0;
            oldest_exc_val_q   <= 64'd0;
            /* verilator lint_off BLKSEQ */
            for (int unsigned i = 0; i < CAPACITY; i++) begin
                entries_q[i].valid = 1'b0;
                slot_epoch_q[i]    = slot_epoch_q[i] + 4'd1;
            end
            /* verilator lint_on BLKSEQ */
        end else begin
            // Guard A oldest-exception tracker update
            oldest_exc_valid_q <= nxt_oldest_exc_valid;
            oldest_exc_idx_q   <= nxt_oldest_exc_idx;
            oldest_exc_epoch_q <= nxt_oldest_exc_epoch;
            oldest_exc_cause_q <= nxt_oldest_exc_cause;
            oldest_exc_val_q   <= nxt_oldest_exc_val;

            // 1. Writeback Completion Updates (strictly qualified by epoch match)
            for (int unsigned w = 0; w < 5; w++) begin
                if (comp_match[w]) begin
                    entries_q[comp_rob_idx_i[w]].completed <= 1'b1;
                    entries_q[comp_rob_idx_i[w]].fflags    <= comp_fflags_i[w];
                    if (comp_exception_i[w]) begin
                        entries_q[comp_rob_idx_i[w]].exception <= 1'b1;
                    end
                end
            end
            if (RVV_EN && vec_comp_match) begin
                entries_q[vec_comp_rob_idx_i].completed <= 1'b1;
                if (vec_comp_exception_i) begin
                    entries_q[vec_comp_rob_idx_i].exception <= 1'b1;
                end
            end

            // Phase B1 LSU Sticky Memory-Order Violation Acceptance
            if (lsu_violation_valid_i &&
                entries_q[lsu_violation_rob_idx_i].valid &&
                (entries_q[lsu_violation_rob_idx_i].epoch == lsu_violation_rob_epoch_i)) begin
                entries_q[lsu_violation_rob_idx_i].mem_violation <= 1'b1;
            end

            // 2. In-Order Retirement (Advance head_q)
            if (retire_grant[0]) begin
                entries_q[head_q].valid <= 1'b0;
            end
            if (retire_grant[1]) begin
                entries_q[head_next].valid <= 1'b0;
            end
            head_q <= inc_rob(head_q, {1'b0, num_retire});

            // 3. Recovery or Normal Allocation
            if (recover_start_i) begin
                target_tail_q <= target_tail_comb;

                // The mispredicted branch has consumed and released its checkpoint;
                // clear is_branch so in-order retirement does not double-free the checkpoint ID.
                entries_q[recover_rob_idx_i].is_branch <= 1'b0;

                if (recovering_q) begin
                    if (rec_squash_cnt >= 2'd1) begin
                        entries_q[rec_cand0].valid <= 1'b0;
                    end
                    if (rec_squash_cnt >= 2'd2) begin
                        entries_q[rec_cand1].valid <= 1'b0;
                    end

                    tail_q  <= next_tail_comb;
                    count_q <= count_q - ROB_CNT_W'(num_retire) - ROB_CNT_W'(rec_squash_cnt);

                    if ((next_tail_comb == target_tail_comb) || (count_q <= (ROB_CNT_W'(num_retire) + ROB_CNT_W'(rec_squash_cnt)))) begin
                        recovering_q <= 1'b0;
                    end else begin
                        recovering_q <= 1'b1;
                    end
                end else begin
                    if (tail_q == target_tail_comb) begin
                        recovering_q <= 1'b0;
                        count_q      <= count_q - ROB_CNT_W'(num_retire);
                    end else begin
                        recovering_q <= 1'b1;
                        count_q      <= count_q - ROB_CNT_W'(num_retire);
                    end
                end
            end else if (recovering_q) begin
                if (rec_squash_cnt >= 2'd1) begin
                    entries_q[rec_cand0].valid <= 1'b0;
                end
                if (rec_squash_cnt >= 2'd2) begin
                    entries_q[rec_cand1].valid <= 1'b0;
                end

                tail_q  <= next_tail_comb;
                count_q <= count_q - ROB_CNT_W'(num_retire) - ROB_CNT_W'(rec_squash_cnt);

                if ((next_tail_comb == target_tail_q) || (count_q <= (ROB_CNT_W'(num_retire) + ROB_CNT_W'(rec_squash_cnt)))) begin
                    recovering_q <= 1'b0;
                end
            end else begin
                // Normal allocation (cold payload written in parallel into 2-bank LUTRAM above)
                if (alloc_valid_i[0]) begin
                    entries_q[tail_q].valid         <= 1'b1;
                    entries_q[tail_q].rd            <= alloc_rd_i[0];
                    entries_q[tail_q].pnew          <= alloc_pnew_i[0];
                    entries_q[tail_q].epoch         <= slot_epoch_q[tail_q];
                    slot_epoch_q[tail_q]            <= slot_epoch_q[tail_q] + 4'd1;
                    entries_q[tail_q].completed     <= alloc_autocomp_i[0];
                    entries_q[tail_q].exception     <= 1'b0;
                    entries_q[tail_q].is_branch     <= alloc_is_branch_i[0];
                    entries_q[tail_q].mem_violation <= 1'b0;
                    entries_q[tail_q].fp_dest_valid <= alloc_fp_dest_valid_i[0];
                    entries_q[tail_q].prd_fp        <= alloc_prd_fp_i[0];
                    entries_q[tail_q].fflags        <= 5'd0;
                end

                if (alloc_valid_i[1]) begin
                    entries_q[tail1_comb].valid         <= 1'b1;
                    entries_q[tail1_comb].rd            <= alloc_rd_i[1];
                    entries_q[tail1_comb].pnew          <= alloc_pnew_i[1];
                    entries_q[tail1_comb].epoch         <= slot_epoch_q[tail1_comb];
                    slot_epoch_q[tail1_comb]            <= slot_epoch_q[tail1_comb] + 4'd1;
                    entries_q[tail1_comb].completed     <= alloc_autocomp_i[1];
                    entries_q[tail1_comb].exception     <= 1'b0;
                    entries_q[tail1_comb].is_branch     <= alloc_is_branch_i[1];
                    entries_q[tail1_comb].mem_violation <= 1'b0;
                    entries_q[tail1_comb].fp_dest_valid <= alloc_fp_dest_valid_i[1];
                    entries_q[tail1_comb].prd_fp        <= alloc_prd_fp_i[1];
                    entries_q[tail1_comb].fflags        <= 5'd0;
                end

                tail_q  <= inc_rob(tail_q, {1'b0, num_alloc});
                count_q <= count_q + ROB_CNT_W'(num_alloc) - ROB_CNT_W'(num_retire);
            end
        end
    end

    // -------------------------------------------------------------------------
    // Invariant Checkers & Simulation Assertions
    // -------------------------------------------------------------------------
`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
        if (!rst_i && !flush_valid_i) begin
            // 1. ROB count within bounds (0..CAPACITY)
            if (count_q > ROB_CNT_W'(CAPACITY)) begin
                $fatal(1, "[ROB ASSERTION FAILED] ROB count %0d exceeds %0d!", count_q, CAPACITY);
            end

            // 1b. Guard A invariant: if head has an exception, either same-cycle comp matched head_q
            //     or oldest_exc_*_q points to head_q with matching epoch.
            if (head_has_exception && !entry0_comp_exc_hit && !oldest_exc_at_head) begin
                $fatal(1, "[ROB GUARD-A ASSERTION FAILED] Head %0d (epoch=%0d) has exception but oldest_exc_valid=%0d idx=%0d ep=%0d!",
                       head_q, entry0.epoch, oldest_exc_valid_q, oldest_exc_idx_q, oldest_exc_epoch_q);
            end

            // 2. Uniqueness: No two simultaneously valid destination-producing ROB entries own the same Pnew
            for (int unsigned i = 0; i < CAPACITY; i++) begin
                if (entries_q[i].valid && (!entries_q[i].fp_dest_valid) && (entries_q[i].rd != 5'd0)) begin
                    for (int unsigned j = i + 1; j < CAPACITY; j++) begin
                        if (entries_q[j].valid && (!entries_q[j].fp_dest_valid) && (entries_q[j].rd != 5'd0)) begin
                            if (entries_q[i].pnew == entries_q[j].pnew) begin
                                $fatal(1, "[ROB ASSERTION FAILED] Entries %0d and %0d share same Pnew p%0d!",
                                       i, j, entries_q[i].pnew);
                            end
                        end
                    end
                end
            end

            // 2b. FP Uniqueness: No two simultaneously valid FP destination-producing ROB entries own the same Prd_fp
            for (int unsigned i = 0; i < CAPACITY; i++) begin
                if (entries_q[i].valid && entries_q[i].fp_dest_valid) begin
                    for (int unsigned j = i + 1; j < CAPACITY; j++) begin
                        if (entries_q[j].valid && entries_q[j].fp_dest_valid) begin
                            if (entries_q[i].prd_fp == entries_q[j].prd_fp) begin
                                $fatal(1, "[ROB ASSERTION FAILED] FP Entries %0d and %0d share same Prd_fp fp%0d!",
                                       i, j, entries_q[i].prd_fp);
                            end
                        end
                    end
                end
            end

            // 3. Phase B1: Violated load NEVER retires
            if (retire_grant[0] && entry0_mem_violation_eff) begin
                $fatal(1, "[ROB ASSERTION FAILED] Violated load retired at slot 0!");
            end
            if (retire_grant[1] && entry1_mem_violation_eff) begin
                $fatal(1, "[ROB ASSERTION FAILED] Violated load retired at slot 1!");
            end

            // Phase B1 Assertions for Lane 0 and Lane 1 retirement qualification
            if (retire_grant[0] && !lsu_retire0_allow_i) begin
                $fatal(1, "[ROB ASSERTION FAILED] Lane 0 retired while LSU retire0 allow was deasserted!");
            end
            if (retire_grant[1] && !lsu_retire1_allow_i) begin
                $fatal(1, "[ROB ASSERTION FAILED] Lane 1 retired while LSU retire1 allow was deasserted!");
            end
            if (retire_grant[0] && lsu_violation_valid_i && (lsu_violation_rob_idx_i == head_q) && (lsu_violation_rob_epoch_i == entry0.epoch)) begin
                $fatal(1, "[ROB ASSERTION FAILED] Lane 0 retired while receiving same-cycle violation!");
            end
            if (retire_grant[1] && lsu_violation_valid_i && (lsu_violation_rob_idx_i == head_next) && (lsu_violation_rob_epoch_i == entry1.epoch)) begin
                $fatal(1, "[ROB ASSERTION FAILED] Lane 1 retired while receiving same-cycle violation!");
            end

            // 5. Phase B1: Replay occurs strictly at ROB head
            if (retire_replay_o && !head_has_replay) begin
                $fatal(1, "[ROB ASSERTION FAILED] Replay asserted when head does not have replay!");
            end
        end
    end
`endif

endmodule

`endif // FURSOY_S1_ROB_SV
