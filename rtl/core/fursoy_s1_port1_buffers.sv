`ifndef FURSOY_S1_PORT1_BUFFERS_SV
`define FURSOY_S1_PORT1_BUFFERS_SV

// =============================================================================
// Fursoy Slice-1 Port 1 Completion Network & Arbiter — Milestone 2
// =============================================================================
// Provably lossless completion buffering for heterogeneous Port 1 execution units:
// - div_buf: 1 entry (single-occupancy divider)
// - mul_fifo: K=3 entries (K-stage multiplier)
// - alu1_fifo: A=2 entries (1-cycle ALU1)
//
// Features:
// - Pre-issue credit accounting preventing buffer overflow under any collision pattern.
// - Deterministic priority arbitration: Divider > Multiplier > ALU1.
// - Wrap-safe squash invalidation and instantaneous credit reclamation.
// Reference: docs/architecture/slice1-m2-backend-v1.md Section 2.6
// =============================================================================

module fursoy_s1_port1_buffers
    import fursoy_s1_pkg::*;
(
    input  logic              clk_i,
    input  logic              rst_i,

    // Flush and recovery
    input  logic              flush_valid_i,
    input  logic              recover_valid_i,
    input  rob_idx_t          recover_rob_idx_i,
    input  rob_idx_t          rob_head_i,    // In-flight counts from execution pipelines (for credit calculation)
    input  logic [2:0]        mul_in_flight_i,  // Multiplier pipeline occupancy (0..4)
    input  logic [1:0]        alu1_in_flight_i, // ALU1 pipeline occupancy (0..2)
    input  logic              divider_busy_i,

    // Pre-issue credit availability (to IntIQ scheduler)
    output logic              can_issue_mul_o,
    output logic              can_issue_alu1_o,
    output logic              can_issue_div_o,

    // Execution Unit Completion Inputs
    // Divider
    input  logic              div_valid_i,
    input  logic [63:0]       div_data_i,
    input  preg_t             div_pnew_i,
    input  rob_idx_t          div_rob_idx_i,
    input  rob_epoch_t        div_rob_epoch_i,

    // Multiplier
    input  logic              mul_valid_i,
    input  logic [63:0]       mul_data_i,
    input  preg_t             mul_pnew_i,
    input  rob_idx_t          mul_rob_idx_i,
    input  rob_epoch_t        mul_rob_epoch_i,

    // ALU1
    input  logic              alu1_valid_i,
    input  logic [63:0]       alu1_data_i,
    input  preg_t             alu1_pnew_i,
    input  rob_idx_t          alu1_rob_idx_i,
    input  rob_epoch_t        alu1_rob_epoch_i,

    // Writeback Output (to M1 / WB Stage)
    output logic              wb_valid_o,
    output logic [63:0]       wb_data_o,
    output preg_t             wb_pnew_o,
    output rob_idx_t          wb_rob_idx_o,
    output rob_epoch_t        wb_rob_epoch_o,
    output logic              alu1_wb_stall_o,
    output logic              p1_buf_idle_o,
    output logic              mul_fast_ok_o
);

    typedef struct packed {
        logic       valid;
        logic [63:0] data;
        preg_t      pnew;
        rob_idx_t   rob_idx;
        rob_epoch_t rob_epoch;
    } buf_entry_t;

    // -------------------------------------------------------------------------
    // 1. Storage Arrays: Divider (1), Multiplier (3), ALU1 (3)
    // -------------------------------------------------------------------------
    buf_entry_t div_buf_q;
    buf_entry_t mul_q  [3];
    buf_entry_t alu1_q [3];

    // -------------------------------------------------------------------------
    // 2. Errata E4 (v1.3): Pure Combinational Squash -> Compact -> Pop -> Push
    // -------------------------------------------------------------------------
    // Shared recovery distance for all per-entry and arriving-input squash checks.
    rob_dist_t rec_dist;
    assign rec_dist = rob_dist(recover_rob_idx_i, rob_head_i);

    wire div_squashed = div_buf_q.valid && recover_valid_i &&
                        (rob_dist(div_buf_q.rob_idx, rob_head_i) > rec_dist);

    logic [2:0] mul_keep;
    logic [2:0] alu1_keep;
    always_comb begin
        for (int i = 0; i < 3; i++) begin
            mul_keep[i]  = mul_q[i].valid  && !(recover_valid_i && (rob_dist(mul_q[i].rob_idx,  rob_head_i) > rec_dist));
            alu1_keep[i] = alu1_q[i].valid && !(recover_valid_i && (rob_dist(alu1_q[i].rob_idx, rob_head_i) > rec_dist));
        end
    end

    // Compact surviving entries tightly into FIFO order (eliminates E4-1 bubble freeze)
    buf_entry_t mul_surv  [3];
    buf_entry_t alu1_surv [3];
    always_comb begin
        mul_surv[0] = '0;
        mul_surv[1] = '0;
        mul_surv[2] = '0;
        case (mul_keep)
            3'b000: ;
            3'b001: begin mul_surv[0] = mul_q[0]; end
            3'b010: begin mul_surv[0] = mul_q[1]; end
            3'b100: begin mul_surv[0] = mul_q[2]; end
            3'b011: begin mul_surv[0] = mul_q[0]; mul_surv[1] = mul_q[1]; end
            3'b101: begin mul_surv[0] = mul_q[0]; mul_surv[1] = mul_q[2]; end
            3'b110: begin mul_surv[0] = mul_q[1]; mul_surv[1] = mul_q[2]; end
            3'b111: begin mul_surv[0] = mul_q[0]; mul_surv[1] = mul_q[1]; mul_surv[2] = mul_q[2]; end
            default: ;
        endcase

        alu1_surv[0] = '0;
        alu1_surv[1] = '0;
        alu1_surv[2] = '0;
        case (alu1_keep)
            3'b000: ;
            3'b001: begin alu1_surv[0] = alu1_q[0]; end
            3'b010: begin alu1_surv[0] = alu1_q[1]; end
            3'b100: begin alu1_surv[0] = alu1_q[2]; end
            3'b011: begin alu1_surv[0] = alu1_q[0]; alu1_surv[1] = alu1_q[1]; end
            3'b101: begin alu1_surv[0] = alu1_q[0]; alu1_surv[1] = alu1_q[2]; end
            3'b110: begin alu1_surv[0] = alu1_q[1]; alu1_surv[1] = alu1_q[2]; end
            3'b111: begin alu1_surv[0] = alu1_q[0]; alu1_surv[1] = alu1_q[1]; alu1_surv[2] = alu1_q[2]; end
            default: ;
        endcase
    end

    // -------------------------------------------------------------------------
    // Arbitration & Priority Selection: Divider > Multiplier > ALU1
    // Slice-3A S3A-M3b: Zero-cycle empty-FIFO bypass when higher-priority queues
    // and own FIFO head are empty (cuts Port-1 ALU1/MUL/DIV latency by 1 cycle).
    // Errata E4-4: Gate ready signals & WB mux on post-squash surviving heads.
    // -------------------------------------------------------------------------
    wire div_in_squashed  = recover_valid_i && (rob_dist(div_rob_idx_i,  rob_head_i) > rec_dist);
    wire mul_in_squashed  = recover_valid_i && (rob_dist(mul_rob_idx_i,  rob_head_i) > rec_dist);
    wire alu1_in_squashed = recover_valid_i && (rob_dist(alu1_rob_idx_i, rob_head_i) > rec_dist);

    wire div_ready   = div_buf_q.valid && !div_squashed;
    wire div_bypass  = !div_ready && div_valid_i && !div_in_squashed;
    wire mul_ready   = mul_surv[0].valid;
    wire mul_bypass  = !div_ready && !div_bypass && !mul_ready && mul_valid_i && !mul_in_squashed;
    wire alu1_ready  = alu1_surv[0].valid;
    wire alu1_bypass = !div_ready && !div_bypass && !mul_ready && !mul_bypass && !alu1_ready && alu1_valid_i && !alu1_in_squashed;

    // Errata E4-3: Raw all-slot occupancy keeps p1_fast_alu_ok -> IntIQ off recover_valid_i path.
    assign p1_buf_idle_o   = !div_buf_q.valid &&
                             !mul_q[0].valid && !mul_q[1].valid && !mul_q[2].valid &&
                             !alu1_q[0].valid && !alu1_q[1].valid && !alu1_q[2].valid;
    // S4-M2: Raw div_buf + mul_q empty check guarantees stage1/2 mul bypasses directly to WB
    assign mul_fast_ok_o   = !div_buf_q.valid &&
                             !mul_q[0].valid && !mul_q[1].valid && !mul_q[2].valid;
    assign alu1_wb_stall_o = (alu1_ready || (alu1_valid_i && !alu1_in_squashed)) &&
                             (div_ready || div_bypass || mul_ready || mul_bypass);

    logic div_pop, mul_pop, alu1_pop;
    logic div_byp_fire, mul_byp_fire, alu1_byp_fire;

    always_comb begin
        wb_valid_o     = 1'b0;
        wb_data_o      = 64'd0;
        wb_pnew_o      = preg_t'(0);
        wb_rob_idx_o   = '0;
        wb_rob_epoch_o = '0;
        div_pop        = 1'b0;
        mul_pop        = 1'b0;
        alu1_pop       = 1'b0;
        div_byp_fire   = 1'b0;
        mul_byp_fire   = 1'b0;
        alu1_byp_fire  = 1'b0;

        if (flush_valid_i) begin
            // Output suppressed during flush
        end else if (div_ready) begin
            wb_valid_o     = 1'b1;
            wb_data_o      = div_buf_q.data;
            wb_pnew_o      = div_buf_q.pnew;
            wb_rob_idx_o   = div_buf_q.rob_idx;
            wb_rob_epoch_o = div_buf_q.rob_epoch;
            div_pop        = 1'b1;
        end else if (div_bypass) begin
            wb_valid_o     = 1'b1;
            wb_data_o      = div_data_i;
            wb_pnew_o      = div_pnew_i;
            wb_rob_idx_o   = div_rob_idx_i;
            wb_rob_epoch_o = div_rob_epoch_i;
            div_byp_fire   = 1'b1;
        end else if (mul_ready) begin
            wb_valid_o     = 1'b1;
            wb_data_o      = mul_surv[0].data;
            wb_pnew_o      = mul_surv[0].pnew;
            wb_rob_idx_o   = mul_surv[0].rob_idx;
            wb_rob_epoch_o = mul_surv[0].rob_epoch;
            mul_pop        = 1'b1;
        end else if (mul_bypass) begin
            wb_valid_o     = 1'b1;
            wb_data_o      = mul_data_i;
            wb_pnew_o      = mul_pnew_i;
            wb_rob_idx_o   = mul_rob_idx_i;
            wb_rob_epoch_o = mul_rob_epoch_i;
            mul_byp_fire   = 1'b1;
        end else if (alu1_ready) begin
            wb_valid_o     = 1'b1;
            wb_data_o      = alu1_surv[0].data;
            wb_pnew_o      = alu1_surv[0].pnew;
            wb_rob_idx_o   = alu1_surv[0].rob_idx;
            wb_rob_epoch_o = alu1_surv[0].rob_epoch;
            alu1_pop       = 1'b1;
        end else if (alu1_bypass) begin
            wb_valid_o     = 1'b1;
            wb_data_o      = alu1_data_i;
            wb_pnew_o      = alu1_pnew_i;
            wb_rob_idx_o   = alu1_rob_idx_i;
            wb_rob_epoch_o = alu1_rob_epoch_i;
            alu1_byp_fire  = 1'b1;
        end
    end

    // -------------------------------------------------------------------------
    // Pre-Issue Credit Accounting
    // -------------------------------------------------------------------------
    // Free entries in mul_fifo (conservative raw occupancy + pop)
    logic [2:0] mul_free_cnt;
    always_comb begin
        mul_free_cnt = 3'd0;
        for (int i = 0; i < 3; i++) begin
            if (!mul_q[i].valid) mul_free_cnt = mul_free_cnt + 3'd1;
        end
        if (mul_pop && (mul_free_cnt < 3'd3)) mul_free_cnt = mul_free_cnt + 3'd1;
    end

    // Free entries in alu1_fifo (conservative raw occupancy + pop)
    logic [2:0] alu1_free_cnt;
    always_comb begin
        alu1_free_cnt = 3'd0;
        for (int i = 0; i < 3; i++) begin
            if (!alu1_q[i].valid) alu1_free_cnt = alu1_free_cnt + 3'd1;
        end
        if (alu1_pop && (alu1_free_cnt < 3'd3)) alu1_free_cnt = alu1_free_cnt + 3'd1;
    end

    // Pre-issue credit rules:
    // S4-M2: Hold DIV issue while any MUL is in flight so deterministic Stage-1/2 MUL early wakeup
    // is never delayed by a corner-case 1-cycle DIV colliding at Port-1 WB (zero deadlock: MUL drains in <=3 cyc).
    assign can_issue_mul_o  = (mul_free_cnt > mul_in_flight_i) && !flush_valid_i;
    assign can_issue_alu1_o = (alu1_free_cnt > {1'b0, alu1_in_flight_i}) && !flush_valid_i;
    assign can_issue_div_o  = !divider_busy_i && !div_buf_q.valid && !div_valid_i &&
                              (mul_in_flight_i == 3'd0) && !flush_valid_i;

    // -------------------------------------------------------------------------
    // Combinational Pop -> Push Next-State Logic (E4-2, E4-5)
    // -------------------------------------------------------------------------
    buf_entry_t div_new_e, mul_new_e, alu1_new_e;
    always_comb begin
        div_new_e.valid      = 1'b1;
        div_new_e.data       = div_data_i;
        div_new_e.pnew       = div_pnew_i;
        div_new_e.rob_idx    = div_rob_idx_i;
        div_new_e.rob_epoch  = div_rob_epoch_i;

        mul_new_e.valid      = 1'b1;
        mul_new_e.data       = mul_data_i;
        mul_new_e.pnew       = mul_pnew_i;
        mul_new_e.rob_idx    = mul_rob_idx_i;
        mul_new_e.rob_epoch  = mul_rob_epoch_i;

        alu1_new_e.valid     = 1'b1;
        alu1_new_e.data      = alu1_data_i;
        alu1_new_e.pnew      = alu1_pnew_i;
        alu1_new_e.rob_idx   = alu1_rob_idx_i;
        alu1_new_e.rob_epoch = alu1_rob_epoch_i;
    end

    wire div_push  = div_valid_i  && !div_in_squashed  && !div_byp_fire;
    wire mul_push  = mul_valid_i  && !mul_in_squashed  && !mul_byp_fire;
    wire alu1_push = alu1_valid_i && !alu1_in_squashed && !alu1_byp_fire;

    buf_entry_t mul_after_pop  [3];
    buf_entry_t alu1_after_pop [3];
    buf_entry_t mul_next       [3];
    buf_entry_t alu1_next      [3];

    always_comb begin
        // Pop stage operates strictly on post-squash compacted surviving arrays
        if (mul_pop) begin
            mul_after_pop[0] = mul_surv[1];
            mul_after_pop[1] = mul_surv[2];
            mul_after_pop[2] = '0;
        end else begin
            mul_after_pop[0] = mul_surv[0];
            mul_after_pop[1] = mul_surv[1];
            mul_after_pop[2] = mul_surv[2];
        end

        mul_next[0] = mul_after_pop[0];
        mul_next[1] = mul_after_pop[1];
        mul_next[2] = mul_after_pop[2];
        if (mul_push) begin
            if (!mul_after_pop[0].valid)      mul_next[0] = mul_new_e;
            else if (!mul_after_pop[1].valid) mul_next[1] = mul_new_e;
            else                              mul_next[2] = mul_new_e;
        end

        if (alu1_pop) begin
            alu1_after_pop[0] = alu1_surv[1];
            alu1_after_pop[1] = alu1_surv[2];
            alu1_after_pop[2] = '0;
        end else begin
            alu1_after_pop[0] = alu1_surv[0];
            alu1_after_pop[1] = alu1_surv[1];
            alu1_after_pop[2] = alu1_surv[2];
        end

        alu1_next[0] = alu1_after_pop[0];
        alu1_next[1] = alu1_after_pop[1];
        alu1_next[2] = alu1_after_pop[2];
        if (alu1_push) begin
            if (!alu1_after_pop[0].valid)      alu1_next[0] = alu1_new_e;
            else if (!alu1_after_pop[1].valid) alu1_next[1] = alu1_new_e;
            else                               alu1_next[2] = alu1_new_e;
        end
    end

    // -------------------------------------------------------------------------
    // Sequential Storage Updates
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin
        if (rst_i || flush_valid_i) begin
            div_buf_q <= '0;
            for (int i = 0; i < 3; i++) begin
                mul_q[i]  <= '0;
                alu1_q[i] <= '0;
            end
        end else begin
            if (div_push) begin
                div_buf_q <= div_new_e;
            end else if (div_pop || div_squashed) begin
                div_buf_q <= '0;
            end

            for (int i = 0; i < 3; i++) begin
                mul_q[i]  <= mul_next[i];
                alu1_q[i] <= alu1_next[i];
            end
        end
    end

    // -------------------------------------------------------------------------
    // Simulation Assertions (Errata E4 fail-loud invariants)
    // -------------------------------------------------------------------------
`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
        if (!rst_i && !flush_valid_i) begin
            // (a) Strictly compacted FIFOs: zero bubbles permitted in mul_q or alu1_q
            if ((!mul_q[0].valid && (mul_q[1].valid || mul_q[2].valid)) ||
                (!mul_q[1].valid && mul_q[2].valid)) begin
                $fatal(1, "[PORT1 BUFFER ASSERTION FAILED] Bubble detected in mul_q (valid=%b%b%b)!",
                       mul_q[2].valid, mul_q[1].valid, mul_q[0].valid);
            end
            if ((!alu1_q[0].valid && (alu1_q[1].valid || alu1_q[2].valid)) ||
                (!alu1_q[1].valid && alu1_q[2].valid)) begin
                $fatal(1, "[PORT1 BUFFER ASSERTION FAILED] Bubble detected in alu1_q (valid=%b%b%b)!",
                       alu1_q[2].valid, alu1_q[1].valid, alu1_q[0].valid);
            end
            // (b) Zero post-squash push overflow
            if (mul_after_pop[2].valid && mul_push) begin
                $fatal(1, "[PORT1 BUFFER ASSERTION FAILED] mul_fifo overflowed after squash+pop!");
            end
            if (alu1_after_pop[2].valid && alu1_push) begin
                $fatal(1, "[PORT1 BUFFER ASSERTION FAILED] alu1_fifo overflowed after squash+pop!");
            end
            if (div_ready && !div_pop && div_push) begin
                $fatal(1, "[PORT1 BUFFER ASSERTION FAILED] div_buf overflowed after squash+pop!");
            end
            // (c) Never emit a squashed entry on wb_valid_o during recover_valid_i
            if (wb_valid_o && recover_valid_i && (rob_dist(wb_rob_idx_o, rob_head_i) > rec_dist)) begin
                $fatal(1, "[PORT1 BUFFER ASSERTION FAILED] Squashed entry (rob=%0d) emitted on wb_valid_o during recover (rec=%0d, head=%0d)!",
                       wb_rob_idx_o, recover_rob_idx_i, rob_head_i);
            end
        end
    end
`endif

endmodule

`endif // FURSOY_S1_PORT1_BUFFERS_SV
