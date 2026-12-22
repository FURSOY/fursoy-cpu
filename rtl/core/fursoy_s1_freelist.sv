`ifndef FURSOY_S1_FREELIST_SV
`define FURSOY_S1_FREELIST_SV

// =============================================================================
// Fursoy Slice-1 Free List Module — Milestone 1
// =============================================================================
// Circular FIFO storage for 48 uncommitted physical registers (p32..p79 at reset).
// Supports:
// - Up to 2 allocations/cycle (pops from head)
// - Up to 2 retirement Pold returns/cycle (pushes to tail)
// - Up to 2 squash Pnew returns/cycle (pushes to tail)
// - Full architectural flush reconstruction from committed ARAT ownership
// - Explicit count, empty, and full tracking with circular modulo-48 wrap
// =============================================================================

`include "fursoy_s1_pkg.sv"

module fursoy_s1_freelist
    import fursoy_s1_pkg::*;
#(
    parameter int unsigned FL_CAPACITY = FL_DEPTH // 48 entries
) (
    input  logic                   clk_i,
    input  logic                   rst_i,

    // -------------------------------------------------------------------------
    // Allocation Interface (Rename Pops)
    // -------------------------------------------------------------------------
    // Number of allocations requested by Rename (0, 1, or 2)
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [1:0]             alloc_req_i,
    /* verilator lint_on UNUSEDSIGNAL */
    // Grant from Rename: which allocations actually occurred
    input  logic [1:0]             alloc_grant_i,
    // Speculatively peeked / allocated physical registers
    output preg_t                  alloc_preg_o [1:0],
    output logic [1:0]             alloc_ready_o, // [0]: >=1 available, [1]: >=2 available

    // -------------------------------------------------------------------------
    // Retirement Reclamation Interface (Commit Pold Pushes)
    // -------------------------------------------------------------------------
    input  logic [1:0]             retire_push_valid_i,
    input  preg_t                  retire_push_preg_i [1:0],

    // -------------------------------------------------------------------------
    // Squash Recovery Reclamation Interface (Squash Pnew Pushes)
    // -------------------------------------------------------------------------
    input  logic [1:0]             recover_push_valid_i,
    input  preg_t                  recover_push_preg_i [1:0],

    // -------------------------------------------------------------------------
    // Full Architectural Flush Reconstruction Interface
    // -------------------------------------------------------------------------
    input  logic                   reconstruct_req_i,
    input  logic [PRF_SIZE-1:0]    committed_mask_i, // bit p is 1 if p is in ARAT or p=0
    output logic                   reconstructing_o,

    // -------------------------------------------------------------------------
    // Status & Diagnostics
    // -------------------------------------------------------------------------
    output logic [FL_CNT_W-1:0]    count_o,
    output logic                   empty_o,
    output logic                   full_o
);

    // -------------------------------------------------------------------------
    // Internal 4-Banked Circular FIFO Storage (4 banks x 32 x 8b = 128 entries)
    // Slice-4 S4-M1a: Banking by ptr[1:0] makes every bank strictly 1R1W
    // (2 consecutive pops + up to 4 consecutive pushes always hit distinct banks),
    // eliminating the 128-entry 8-way write crossbar (~90% LUT reduction).
    // -------------------------------------------------------------------------
    localparam int unsigned BANK_DEPTH = FL_CAPACITY / 4; // 32
    preg_t bank0_q [BANK_DEPTH];
    preg_t bank1_q [BANK_DEPTH];
    preg_t bank2_q [BANK_DEPTH];
    preg_t bank3_q [BANK_DEPTH];

    logic [6:0] head_q;
    logic [6:0] tail_q;
    logic [FL_CNT_W-1:0] count_q;

    // Flush reconstruction scan index (0..159, 4 regs/cycle -> 40 cycles)
    logic [7:0] scan_idx_q;
    logic       reconstructing_q;

    // Modulo-128 pointer arithmetic (power-of-2 natural wrap on 7 bits)
    function automatic [6:0] inc128(input [6:0] ptr, input [3:0] val);
        return ptr + {3'b0, val};
    endfunction

    // -------------------------------------------------------------------------
    // Combinational Allocation Read / Readiness (2 consecutive entries -> 2 distinct banks)
    // -------------------------------------------------------------------------
    // Per-bank read address: banks 1..3 always read head_q[6:2]; bank 0 reads head_q[6:2]+1 when head_q[1:0]==3
    wire [4:0] b0_raddr = (head_q[1:0] == 2'd3) ? (head_q[6:2] + 5'd1) : head_q[6:2];
    wire [4:0] b1_raddr = head_q[6:2];
    wire [4:0] b2_raddr = head_q[6:2];
    wire [4:0] b3_raddr = head_q[6:2];

    wire preg_t b0_rdata = bank0_q[b0_raddr];
    wire preg_t b1_rdata = bank1_q[b1_raddr];
    wire preg_t b2_rdata = bank2_q[b2_raddr];
    wire preg_t b3_rdata = bank3_q[b3_raddr];

    always_comb begin
        case (head_q[1:0])
            2'd0: begin alloc_preg_o[0] = b0_rdata; alloc_preg_o[1] = b1_rdata; end
            2'd1: begin alloc_preg_o[0] = b1_rdata; alloc_preg_o[1] = b2_rdata; end
            2'd2: begin alloc_preg_o[0] = b2_rdata; alloc_preg_o[1] = b3_rdata; end
            default: begin alloc_preg_o[0] = b3_rdata; alloc_preg_o[1] = b0_rdata; end
        endcase
    end

    assign alloc_ready_o[0] = !reconstructing_q && (count_q >= 8'd1);
    assign alloc_ready_o[1] = !reconstructing_q && (count_q >= 8'd2);

    assign count_o          = count_q;
    assign empty_o          = (count_q == 8'd0);
    assign full_o           = (count_q == FL_CNT_W'(FL_CAPACITY));
    assign reconstructing_o = reconstructing_q;

    // -------------------------------------------------------------------------
    // Unified 4-Wide Push Preparation (Normal Reclamation OR Flush Reconstruction)
    // -------------------------------------------------------------------------
    logic [2:0] norm_num_pushes;
    preg_t      norm_push_pregs [4];

    always_comb begin
        norm_num_pushes = 3'd0;
        for (int unsigned k = 0; k < 4; k++) begin
            norm_push_pregs[k] = '0;
        end

        if (retire_push_valid_i[0] && (retire_push_preg_i[0] != preg_t'(0))) begin
            norm_push_pregs[norm_num_pushes[1:0]] = retire_push_preg_i[0];
            norm_num_pushes = norm_num_pushes + 3'd1;
        end
        if (retire_push_valid_i[1] && (retire_push_preg_i[1] != preg_t'(0))) begin
            norm_push_pregs[norm_num_pushes[1:0]] = retire_push_preg_i[1];
            norm_num_pushes = norm_num_pushes + 3'd1;
        end
        if (recover_push_valid_i[0] && (recover_push_preg_i[0] != preg_t'(0))) begin
            norm_push_pregs[norm_num_pushes[1:0]] = recover_push_preg_i[0];
            norm_num_pushes = norm_num_pushes + 3'd1;
        end
        if (recover_push_valid_i[1] && (recover_push_preg_i[1] != preg_t'(0))) begin
            norm_push_pregs[norm_num_pushes[1:0]] = recover_push_preg_i[1];
            norm_num_pushes = norm_num_pushes + 3'd1;
        end
    end

    // Flush Reconstruction Candidate Calculation (4 registers/cycle -> 40 cycles for 160 regs)
    // Shares the exact same 4-bank 1R1W write ports as normal reclamation!
    logic [2:0] recon_num_pushes;
    preg_t      recon_push_pregs [4];
    always_comb begin
        recon_num_pushes = 3'd0;
        for (int unsigned k = 0; k < 4; k++) begin
            recon_push_pregs[k] = '0;
        end
        for (int unsigned c = 0; c < 4; c++) begin
            logic [7:0] cand_p;
            cand_p = scan_idx_q + c[7:0];
            if ((cand_p > 8'd0) && (cand_p < PRF_SIZE[7:0]) && !committed_mask_i[cand_p]) begin
                recon_push_pregs[recon_num_pushes[1:0]] = cand_p;
                recon_num_pushes = recon_num_pushes + 3'd1;
            end
        end
    end

    wire [2:0] eff_num_pushes = reconstructing_q ? recon_num_pushes : norm_num_pushes;
    preg_t     eff_push_pregs [4];
    always_comb begin
        for (int unsigned k = 0; k < 4; k++) begin
            eff_push_pregs[k] = reconstructing_q ? recon_push_pregs[k] : norm_push_pregs[k];
        end
    end

    // Rotate 4 consecutive tail writes (tail_q + 0..3) directly into the 4 banks (1 write/bank!)
    logic       bw_en   [4];
    logic [4:0] bw_addr [4];
    preg_t      bw_data [4];

    always_comb begin
        for (int unsigned b = 0; b < 4; b++) begin
            bw_en[b]   = 1'b0;
            bw_addr[b] = 5'd0;
            bw_data[b] = '0;
        end
        for (int unsigned p = 0; p < 4; p++) begin
            logic [6:0] t_p;
            t_p = tail_q + 7'(p);
            if (p[2:0] < eff_num_pushes) begin
                bw_en[t_p[1:0]]   = 1'b1;
                bw_addr[t_p[1:0]] = t_p[6:2];
                bw_data[t_p[1:0]] = eff_push_pregs[p];
            end
        end
    end

    // Number of pops granted
    logic [1:0] num_pops;
    assign num_pops = (alloc_grant_i == 2'b11) ? 2'd2 :
                      (alloc_grant_i[0])       ? 2'd1 : 2'd0;

    // -------------------------------------------------------------------------
    // Sequential State Update & Flush Reconstruction FSM
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            head_q           <= 7'd0;
            tail_q           <= 7'd0;
            count_q          <= FL_CNT_W'(FL_CAPACITY);
            reconstructing_q <= 1'b0;
            scan_idx_q       <= 8'd0;

            // Reset state: p32..p159 (128 free registers) striped across 4 banks
            /* verilator lint_off BLKSEQ */
            for (int unsigned i = 0; i < BANK_DEPTH; i++) begin
                bank0_q[i] = preg_t'(8'd32 + {1'b0, i[4:0], 2'd0});
                bank1_q[i] = preg_t'(8'd32 + {1'b0, i[4:0], 2'd1});
                bank2_q[i] = preg_t'(8'd32 + {1'b0, i[4:0], 2'd2});
                bank3_q[i] = preg_t'(8'd32 + {1'b0, i[4:0], 2'd3});
            end
            /* verilator lint_on BLKSEQ */
        end else if (reconstruct_req_i) begin
            // Initiate full flush reconstruction
            head_q           <= 7'd0;
            tail_q           <= 7'd0;
            count_q          <= 8'd0;
            scan_idx_q       <= 8'd0;
            reconstructing_q <= 1'b1;
        end else begin
            // Unified 1-write-per-bank update (normal OR reconstruction)
            if (bw_en[0]) bank0_q[bw_addr[0]] <= bw_data[0];
            if (bw_en[1]) bank1_q[bw_addr[1]] <= bw_data[1];
            if (bw_en[2]) bank2_q[bw_addr[2]] <= bw_data[2];
            if (bw_en[3]) bank3_q[bw_addr[3]] <= bw_data[3];

            if (reconstructing_q) begin
                tail_q  <= inc128(tail_q, {1'b0, recon_num_pushes});
                count_q <= count_q + {5'b0, recon_num_pushes};

                if (scan_idx_q + 8'd4 >= PRF_SIZE[7:0]) begin
                    reconstructing_q <= 1'b0;
                end else begin
                    scan_idx_q <= scan_idx_q + 8'd4;
                end
            end else begin
                tail_q  <= inc128(tail_q, {1'b0, norm_num_pushes});
                head_q  <= inc128(head_q, {2'b0, num_pops});
                count_q <= count_q - {6'b0, num_pops} + {5'b0, norm_num_pushes};
            end
        end
    end

    // -------------------------------------------------------------------------
    // Invariant Checkers & Simulation Assertions
    // -------------------------------------------------------------------------
`ifndef SYNTHESIS
    function automatic preg_t fl_peek(input logic [6:0] idx);
        case (idx[1:0])
            2'd0:    return bank0_q[idx[6:2]];
            2'd1:    return bank1_q[idx[6:2]];
            2'd2:    return bank2_q[idx[6:2]];
            default: return bank3_q[idx[6:2]];
        endcase
    endfunction

    always @(posedge clk_i) begin
        if (!rst_i && !reconstructing_q && !reconstruct_req_i) begin
            // 1. Count must never exceed capacity or underflow
            if (count_q > FL_CNT_W'(FL_CAPACITY)) begin
                $fatal(1, "[FL ASSERTION FAILED] Free List count %0d exceeds capacity %0d", count_q, FL_CAPACITY);
            end

            // 2. p0 is never allocated
            if (alloc_grant_i[0] && (alloc_preg_o[0] == preg_t'(0))) begin
                $fatal(1, "[FL ASSERTION FAILED] p0 allocated on port 0!");
            end
            if ((alloc_grant_i == 2'b11) && (alloc_preg_o[1] == preg_t'(0))) begin
                $fatal(1, "[FL ASSERTION FAILED] p0 allocated on port 1!");
            end

            // 3. p0 is never freed
            if (retire_push_valid_i[0] && (retire_push_preg_i[0] == preg_t'(0))) begin
                $fatal(1, "[FL ASSERTION FAILED] p0 returned via retirement port 0!");
            end
            if (retire_push_valid_i[1] && (retire_push_preg_i[1] == preg_t'(0))) begin
                $fatal(1, "[FL ASSERTION FAILED] p0 returned via retirement port 1!");
            end
            if (recover_push_valid_i[0] && (recover_push_preg_i[0] == preg_t'(0))) begin
                $fatal(1, "[FL ASSERTION FAILED] p0 returned via recovery port 0!");
            end
            if (recover_push_valid_i[1] && (recover_push_preg_i[1] == preg_t'(0))) begin
                $fatal(1, "[FL ASSERTION FAILED] p0 returned via recovery port 1!");
            end

            // 4. No duplicates among currently valid entries in Free List
            begin
                logic [PRF_SIZE-1:0] fl_seen_mask;
                fl_seen_mask = '0;
                for (int unsigned e = 0; e < FL_CAPACITY; e++) begin
                    if (e < count_q) begin
                        logic [6:0] p_idx;
                        preg_t      p_val;
                        p_idx = head_q + e[6:0];
                        case (p_idx[1:0])
                            2'd0: p_val = bank0_q[p_idx[6:2]];
                            2'd1: p_val = bank1_q[p_idx[6:2]];
                            2'd2: p_val = bank2_q[p_idx[6:2]];
                            default: p_val = bank3_q[p_idx[6:2]];
                        endcase
                        if (fl_seen_mask[p_val]) begin
                            $fatal(1, "[FL ASSERTION FAILED] Duplicate physical register p%0d found in Free List!",
                                   p_val);
                        end
                        fl_seen_mask[p_val] = 1'b1;
                    end
                end
            end
        end
    end
`endif

endmodule

`endif // FURSOY_S1_FREELIST_SV
