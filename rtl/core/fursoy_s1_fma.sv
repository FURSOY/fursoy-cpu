`ifndef FURSOY_S1_FMA_SV
`define FURSOY_S1_FMA_SV

// =============================================================================
// Fursoy Slice-3A 6-Stage Pipelined IEEE-754-2008 FMA Unit — S3A-M1a
// =============================================================================
// Unified FP32/FP64 6-stage pipelined Floating-Point Multiply-Accumulate (FMA)
// closing >= 500 MHz Nangate45 OpenSTA with zero behavioral '*' operators:
//
// - Stage 1 (EX1a): Unpack, NaN-boxing, special-case detection, unified 53x53
//   unsigned Radix-4 Booth (27 PPs + 1 hot-bit vector = 28 x 106b) + 4 levels
//   of 3:2 Wallace CSA (28 -> 6 rows).
// - Stage 2 (EX1b): Remaining 3 levels of 3:2 Wallace CSA (6 -> 2 rows) +
//   carry-select 106-bit Kogge-Stone CPA (fursoy_s1_ks_adder) -> exact product.
// - Stage 3 (EX2a): Exponent alignment & barrel right-shift with exact sticky.
// - Stage 4 (EX2b): Carry-select 164-bit Kogge-Stone add/sub (SP 80b / DP 164b).
// - Stage 5 (EX3):  Parallel-prefix binary-tree LZCs (lzc80 / lzc164) +
//   normalization left-shift (both SP and DP).
// - Stage 6 (EX4):  Unified SP & DP subnormal shift, IEEE-754-2008 §7.5
//   tininess-after-rounding, rounding, overflow/underflow, NaN-boxing ->
//   registered writeback output (wb_valid_q / wb_data_q / wb_fflags_q).
//
// Invariants:
// - Unified 6-cycle pipelined latency for both FP32 and FP64, 1.0 result/cycle
//   sustained throughput, strict in-order completion (zero SP/DP collision).
// - Strict NaN boxing, all 5 rounding modes + DYN, full subnormal precision,
//   wrap-safe ROB branch-recovery squash at every stage & flush abort.
// - Reference: docs/architecture/slice3-v1.md Section 3.1.2 & Invariant I6
// =============================================================================

`include "fursoy_s1_pkg.sv"
`include "fursoy_s1_ks_adder.sv"

module fursoy_s1_fma
    import fursoy_s1_pkg::*;
(
    input  logic              clk_i,
    input  logic              rst_i,

    // Flush & Branch Recovery
    input  logic              flush_valid_i,
    input  logic              recover_valid_i,
    input  rob_idx_t          recover_rob_idx_i,
    input  rob_idx_t          rob_head_i,

    // CSR dynamic rounding mode
    input  logic [2:0]        fcsr_frm_i,

    // Issue Request from Port 4
    input  logic              req_valid_i,
    input  uop_subop_t        req_subop_i,
    input  logic [2:0]        req_frm_i,
    input  logic [63:0]       req_rs1_data_i,
    input  logic [63:0]       req_rs2_data_i,
    input  logic [63:0]       req_rs3_data_i,
    input  fpreg_t            req_prd_fp_i,
    input  rob_idx_t          req_rob_idx_i,
    input  rob_epoch_t        req_rob_epoch_i,

    // Pipeline Writeback Output (Registered Stage WB)
    output logic              wb_valid_o,
    output logic [63:0]       wb_data_o,
    output fpreg_t            wb_prd_fp_o,
    output rob_idx_t          wb_rob_idx_o,
    output rob_epoch_t        wb_rob_epoch_o,
    output logic [4:0]        wb_fflags_o
);

    // -------------------------------------------------------------------------
    // Helper Functions: Classification, Unpacking, CSA, Parallel-Prefix LZC
    // -------------------------------------------------------------------------
    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic is_nanbox_valid(input logic [63:0] val);
        return (val[63:32] == 32'hFFFF_FFFF);
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */

    localparam logic [31:0] FP32_QNAN = 32'h7FC0_0000;
    localparam logic [63:0] FP64_QNAN = 64'h7FF8_0000_0000_0000;

    function automatic logic is_sp(input uop_subop_t op);
        case (op)
            FP_FMADD_S, FP_FMSUB_S, FP_FNMSUB_S, FP_FNMADD_S,
            FP_FADD_S, FP_FSUB_S, FP_FMUL_S: return 1'b1;
            default: return 1'b0;
        endcase
    endfunction

    function automatic void csa106(
        input  logic [105:0] a,
        input  logic [105:0] b,
        input  logic [105:0] c,
        output logic [105:0] sum_o,
        output logic [105:0] carry_o
    );
        sum_o   = a ^ b ^ c;
        carry_o = {((a[104:0] & b[104:0]) | (b[104:0] & c[104:0]) | (a[104:0] & c[104:0])), 1'b0};
    endfunction

    // Balanced binary-tree 256-bit leading-zero counter (MSB = bit 255)
    // Used for both 79-bit SP (padded at LSB) and 163-bit DP (padded at LSB).
    function automatic logic [7:0] lzc256(input logic [255:0] v);
        logic [63:0] v4;
        logic [1:0]  z4  [64];
        logic [31:0] v8;
        logic [2:0]  z8  [32];
        logic [15:0] v16;
        logic [3:0]  z16 [16];
        logic [7:0]  v32;
        logic [4:0]  z32 [8];
        logic [3:0]  v64;
        logic [5:0]  z64 [4];
        logic        v128_0;
        logic [6:0]  z128 [2];
        logic [7:0]  res;

        // Level 0: 64 x 4-bit nibbles (index 0 = MSB nibble [255:252])
        for (int i = 0; i < 64; i++) begin
            logic [3:0] nib;
            nib   = v[255 - i*4 -: 4];
            v4[i] = |nib;
            if      (nib[3]) z4[i] = 2'd0;
            else if (nib[2]) z4[i] = 2'd1;
            else if (nib[1]) z4[i] = 2'd2;
            else             z4[i] = 2'd3;
        end
        // Level 1: 32 x 8-bit
        for (int i = 0; i < 32; i++) begin
            v8[i] = v4[2*i] | v4[2*i + 1];
            z8[i] = v4[2*i] ? {1'b0, z4[2*i]} : {1'b1, z4[2*i + 1]};
        end
        // Level 2: 16 x 16-bit
        for (int i = 0; i < 16; i++) begin
            v16[i] = v8[2*i] | v8[2*i + 1];
            z16[i] = v8[2*i] ? {1'b0, z8[2*i]} : {1'b1, z8[2*i + 1]};
        end
        // Level 3: 8 x 32-bit
        for (int i = 0; i < 8; i++) begin
            v32[i] = v16[2*i] | v16[2*i + 1];
            z32[i] = v16[2*i] ? {1'b0, z16[2*i]} : {1'b1, z16[2*i + 1]};
        end
        // Level 4: 4 x 64-bit
        for (int i = 0; i < 4; i++) begin
            v64[i] = v32[2*i] | v32[2*i + 1];
            z64[i] = v32[2*i] ? {1'b0, z32[2*i]} : {1'b1, z32[2*i + 1]};
        end
        // Level 5: 2 x 128-bit
        for (int i = 0; i < 2; i++) begin
            z128[i] = v64[2*i] ? {1'b0, z64[2*i]} : {1'b1, z64[2*i + 1]};
        end
        v128_0 = v64[0] | v64[1];
        // Level 6: 256-bit final
        res = v128_0 ? {1'b0, z128[0]} : {1'b1, z128[1]};
        return res;
    endfunction

    function automatic logic [6:0] lzc80(input logic [79:0] x);
        logic [127:0] v;
        logic [31:0]  v4;
        logic [1:0]   z4  [32];
        logic [15:0]  v8;
        logic [2:0]   z8  [16];
        logic [7:0]   v16;
        logic [3:0]   z16 [8];
        logic [3:0]   v32;
        logic [4:0]   z32 [4];
        logic         v64_0;
        logic [5:0]   z64 [2];
        v = {x, 1'b1, 47'd0};
        for (int i = 0; i < 32; i++) begin
            logic [3:0] nib;
            nib   = v[127 - i*4 -: 4];
            v4[i] = |nib;
            if      (nib[3]) z4[i] = 2'd0;
            else if (nib[2]) z4[i] = 2'd1;
            else if (nib[1]) z4[i] = 2'd2;
            else             z4[i] = 2'd3;
        end
        for (int i = 0; i < 16; i++) begin
            v8[i] = v4[2*i] | v4[2*i + 1];
            z8[i] = v4[2*i] ? {1'b0, z4[2*i]} : {1'b1, z4[2*i + 1]};
        end
        for (int i = 0; i < 8; i++) begin
            v16[i] = v8[2*i] | v8[2*i + 1];
            z16[i] = v8[2*i] ? {1'b0, z8[2*i]} : {1'b1, z8[2*i + 1]};
        end
        for (int i = 0; i < 4; i++) begin
            v32[i] = v16[2*i] | v16[2*i + 1];
            z32[i] = v16[2*i] ? {1'b0, z16[2*i]} : {1'b1, z16[2*i + 1]};
        end
        for (int i = 0; i < 2; i++) begin
            z64[i] = v32[2*i] ? {1'b0, z32[2*i]} : {1'b1, z32[2*i + 1]};
        end
        v64_0 = v32[0] | v32[1];
        return v64_0 ? {1'b0, z64[0]} : {1'b1, z64[1]};
    endfunction

    function automatic logic [7:0] lzc164(input logic [163:0] x);
        return lzc256({x, 1'b1, 91'd0});
    endfunction

    function automatic void unpack_dp(
        input  logic [63:0] val,
        output logic        sign,
        output logic [10:0] exp,
        output logic [52:0] mant,
        output logic        is_nan,
        output logic        is_snan,
        output logic        is_inf,
        output logic        is_zero,
        output logic        is_subnorm
    );
        sign       = val[63];
        exp        = val[62:52];
        is_nan     = (exp == 11'h7FF) && (val[51:0] != 52'd0);
        is_snan    = is_nan && !val[51];
        is_inf     = (exp == 11'h7FF) && (val[51:0] == 52'd0);
        is_zero    = (exp == 11'd0) && (val[51:0] == 52'd0);
        is_subnorm = (exp == 11'd0) && (val[51:0] != 52'd0);
        mant       = (exp == 11'd0) ? {1'b0, val[51:0]} : {1'b1, val[51:0]};
    endfunction

    function automatic void unpack_sp(
        input  logic [63:0] val,
        output logic        sign,
        output logic [7:0]  exp,
        output logic [23:0] mant,
        output logic        is_nan,
        output logic        is_snan,
        output logic        is_inf,
        output logic        is_zero,
        output logic        is_subnorm
    );
        logic [31:0] w;
        if (!is_nanbox_valid(val)) begin
            w = FP32_QNAN;
        end else begin
            w = val[31:0];
        end
        sign       = w[31];
        exp        = w[30:23];
        is_nan     = (exp == 8'hFF) && (w[22:0] != 23'd0);
        is_snan    = is_nan && !w[22];
        is_inf     = (exp == 8'hFF) && (w[22:0] == 23'd0);
        is_zero    = (exp == 8'd0) && (w[22:0] == 23'd0);
        is_subnorm = (exp == 8'd0) && (w[22:0] != 23'd0);
        mant       = (exp == 8'd0) ? {1'b0, w[22:0]} : {1'b1, w[22:0]};
    endfunction

    function automatic logic calc_round_up(
        input logic [2:0] rm,
        input logic       sign,
        input logic       lsb,
        input logic       guard,
        input logic       round_bit,
        input logic       sticky_bit
    );
        case (rm)
            3'b000: return guard && (lsb || round_bit || sticky_bit); // RNE
            3'b001: return 1'b0;                                       // RTZ
            3'b010: return sign && (guard || round_bit || sticky_bit); // RDN
            3'b011: return !sign && (guard || round_bit || sticky_bit);// RUP
            3'b100: return guard;                                      // RMM
            default: return guard && (lsb || round_bit || sticky_bit);
        endcase
    endfunction

    wire [2:0] eff_rm = (req_frm_i == 3'b111) ? fcsr_frm_i : req_frm_i;

    // -------------------------------------------------------------------------
    // Stage 1 (EX1a): Unpack, Special Cases & Unified 53x53 Booth + CSA L1-L4
    // -------------------------------------------------------------------------
    typedef struct packed {
        logic               valid;
        logic [2:0]         eff_rm;
        fpreg_t             prd_fp;
        rob_idx_t           rob_idx;
        rob_epoch_t         rob_epoch;
        logic               is_single;

        logic               sign_c;
        logic               sign_prod_dp;
        logic               eff_sub_dp;
        logic signed [13:0] exp_prod;
        logic signed [13:0] exp_c;
        logic [52:0]        mant_c_dp;
        logic               zero_c_dp;

        logic               sign_prod_sp;
        logic               eff_sub_sp;
        logic signed [11:0] exp_prod_sp;
        logic signed [11:0] exp_c_sp;
        logic [23:0]        mant_c_sp;
        logic               zero_c_sp;

        logic               special_valid;
        logic [63:0]        special_res;
        logic [4:0]         special_flags;
    } s1_meta_t;

    s1_meta_t     s1_meta_q, s1_meta_next;
    logic [105:0] s1_rows_q [6];
    logic [52:0]  mul_op_a, mul_op_b;

    always_comb begin : blk_s1_unpack
        s1_meta_next = '0;
        mul_op_a     = 53'd0;
        mul_op_b     = 53'd0;

        if (req_valid_i) begin
            s1_meta_next.valid     = 1'b1;
            s1_meta_next.eff_rm    = eff_rm;
            s1_meta_next.prd_fp    = req_prd_fp_i;
            s1_meta_next.rob_idx   = req_rob_idx_i;
            s1_meta_next.rob_epoch = req_rob_epoch_i;
            s1_meta_next.is_single = is_sp(req_subop_i);

            if (s1_meta_next.is_single) begin
                logic s_a, s_b, s_c;
                logic [7:0] e_a, e_b, e_c;
                logic [23:0] m_a, m_b, m_c;
                logic nan_a, nan_b, nan_c, snan_a, snan_b, snan_c;
                logic inf_a, inf_b, inf_c, zero_a, zero_b, zero_c;
                /* verilator lint_off UNUSEDSIGNAL */
                logic sub_a, sub_b, sub_c;
                /* verilator lint_on UNUSEDSIGNAL */
                logic [63:0] op1, op2, op3;
                op1 = req_rs1_data_i;

                case (req_subop_i)
                    FP_FADD_S: begin
                        op2 = {32'hFFFF_FFFF, 32'h3F80_0000};
                        op3 = req_rs2_data_i;
                    end
                    FP_FSUB_S: begin
                        op2 = {32'hFFFF_FFFF, 32'h3F80_0000};
                        op3 = {req_rs2_data_i[63:32], ~req_rs2_data_i[31], req_rs2_data_i[30:0]};
                    end
                    FP_FMUL_S: begin
                        op2 = req_rs2_data_i;
                        op3 = {32'hFFFF_FFFF, (req_rs1_data_i[31] ^ req_rs2_data_i[31]), 31'd0};
                    end
                    FP_FMSUB_S: begin
                        op2 = req_rs2_data_i;
                        op3 = {req_rs3_data_i[63:32], ~req_rs3_data_i[31], req_rs3_data_i[30:0]};
                    end
                    FP_FNMSUB_S: begin
                        op2 = {req_rs2_data_i[63:32], ~req_rs2_data_i[31], req_rs2_data_i[30:0]};
                        op3 = req_rs3_data_i;
                    end
                    FP_FNMADD_S: begin
                        op2 = {req_rs2_data_i[63:32], ~req_rs2_data_i[31], req_rs2_data_i[30:0]};
                        op3 = {req_rs3_data_i[63:32], ~req_rs3_data_i[31], req_rs3_data_i[30:0]};
                    end
                    default: begin
                        op2 = req_rs2_data_i;
                        op3 = req_rs3_data_i;
                    end
                endcase

                unpack_sp(op1, s_a, e_a, m_a, nan_a, snan_a, inf_a, zero_a, sub_a);
                unpack_sp(op2, s_b, e_b, m_b, nan_b, snan_b, inf_b, zero_b, sub_b);
                unpack_sp(op3, s_c, e_c, m_c, nan_c, snan_c, inf_c, zero_c, sub_c);

                s1_meta_next.sign_c       = s_c;
                s1_meta_next.sign_prod_sp = s_a ^ s_b;
                s1_meta_next.eff_sub_sp   = (s_a ^ s_b) ^ s_c;
                s1_meta_next.exp_prod_sp  = signed'(12'(e_a == 8'd0 ? 12'sd1 : 12'(e_a))) +
                                            signed'(12'(e_b == 8'd0 ? 12'sd1 : 12'(e_b))) - 12'sd127;
                s1_meta_next.exp_c_sp     = signed'(12'(e_c == 8'd0 ? 12'sd1 : 12'(e_c)));
                s1_meta_next.mant_c_sp    = m_c;
                s1_meta_next.zero_c_sp    = zero_c;
                mul_op_a                  = {29'd0, m_a};
                mul_op_b                  = {29'd0, m_b};

                if (nan_a || nan_b || nan_c) begin
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = {32'hFFFF_FFFF, FP32_QNAN};
                    // Issue #11B: IEEE-754-2008 §7.2(c) / RISC-V F: Inf*0 + qNaN signals NV
                    s1_meta_next.special_flags = (snan_a || snan_b || snan_c || (inf_a && zero_b) || (zero_a && inf_b)) ? 5'b10000 : 5'b00000;
                end else if ((inf_a && zero_b) || (zero_a && inf_b)) begin
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = {32'hFFFF_FFFF, FP32_QNAN};
                    s1_meta_next.special_flags = 5'b10000;
                end else if ((inf_a || inf_b) && inf_c && s1_meta_next.eff_sub_sp) begin
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = {32'hFFFF_FFFF, FP32_QNAN};
                    s1_meta_next.special_flags = 5'b10000;
                end else if (inf_a || inf_b) begin
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = {32'hFFFF_FFFF, s1_meta_next.sign_prod_sp, 8'hFF, 23'd0};
                    s1_meta_next.special_flags = 5'b00000;
                end else if (inf_c) begin
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = {32'hFFFF_FFFF, s_c, 8'hFF, 23'd0};
                    s1_meta_next.special_flags = 5'b00000;
                end else if ((zero_a || zero_b) && zero_c) begin
                    logic res_sign;
                    res_sign = s1_meta_next.eff_sub_sp ? ((eff_rm == 3'b010) ? 1'b1 : 1'b0) : s1_meta_next.sign_prod_sp;
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = {32'hFFFF_FFFF, res_sign, 31'd0};
                    s1_meta_next.special_flags = 5'b00000;
                end else if (zero_a || zero_b) begin
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = {32'hFFFF_FFFF, s_c, e_c, m_c[22:0]};
                    s1_meta_next.special_flags = 5'b00000;
                end
            end else begin
                logic s_a, s_b, s_c;
                logic [10:0] e_a, e_b, e_c;
                logic [52:0] m_a, m_b, m_c;
                logic nan_a, nan_b, nan_c, snan_a, snan_b, snan_c;
                logic inf_a, inf_b, inf_c, zero_a, zero_b, zero_c;
                /* verilator lint_off UNUSEDSIGNAL */
                logic sub_a, sub_b, sub_c;
                /* verilator lint_on UNUSEDSIGNAL */
                logic [63:0] op1, op2, op3;
                op1 = req_rs1_data_i;

                case (req_subop_i)
                    FP_FADD_D: begin
                        op2 = 64'h3FF0_0000_0000_0000;
                        op3 = req_rs2_data_i;
                    end
                    FP_FSUB_D: begin
                        op2 = 64'h3FF0_0000_0000_0000;
                        op3 = {~req_rs2_data_i[63], req_rs2_data_i[62:0]};
                    end
                    FP_FMUL_D: begin
                        op2 = req_rs2_data_i;
                        op3 = {(req_rs1_data_i[63] ^ req_rs2_data_i[63]), 63'd0};
                    end
                    FP_FMSUB_D: begin
                        op2 = req_rs2_data_i;
                        op3 = {~req_rs3_data_i[63], req_rs3_data_i[62:0]};
                    end
                    FP_FNMSUB_D: begin
                        op2 = {~req_rs2_data_i[63], req_rs2_data_i[62:0]};
                        op3 = req_rs3_data_i;
                    end
                    FP_FNMADD_D: begin
                        op2 = {~req_rs2_data_i[63], req_rs2_data_i[62:0]};
                        op3 = {~req_rs3_data_i[63], req_rs3_data_i[62:0]};
                    end
                    default: begin
                        op2 = req_rs2_data_i;
                        op3 = req_rs3_data_i;
                    end
                endcase

                unpack_dp(op1, s_a, e_a, m_a, nan_a, snan_a, inf_a, zero_a, sub_a);
                unpack_dp(op2, s_b, e_b, m_b, nan_b, snan_b, inf_b, zero_b, sub_b);
                unpack_dp(op3, s_c, e_c, m_c, nan_c, snan_c, inf_c, zero_c, sub_c);

                s1_meta_next.sign_c       = s_c;
                s1_meta_next.sign_prod_dp = s_a ^ s_b;
                s1_meta_next.eff_sub_dp   = (s_a ^ s_b) ^ s_c;
                s1_meta_next.exp_prod     = signed'(14'(e_a == 11'd0 ? 14'sd1 : 14'(e_a))) +
                                            signed'(14'(e_b == 11'd0 ? 14'sd1 : 14'(e_b))) - 14'sd1023;
                s1_meta_next.exp_c        = signed'(14'(e_c == 11'd0 ? 14'sd1 : 14'(e_c)));
                s1_meta_next.mant_c_dp    = m_c;
                s1_meta_next.zero_c_dp    = zero_c;
                mul_op_a                  = m_a;
                mul_op_b                  = m_b;

                if (nan_a || nan_b || nan_c) begin
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = FP64_QNAN;
                    // Issue #11B: IEEE-754-2008 §7.2(c) / RISC-V D: Inf*0 + qNaN signals NV
                    s1_meta_next.special_flags = (snan_a || snan_b || snan_c || (inf_a && zero_b) || (zero_a && inf_b)) ? 5'b10000 : 5'b00000;
                end else if ((inf_a && zero_b) || (zero_a && inf_b)) begin
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = FP64_QNAN;
                    s1_meta_next.special_flags = 5'b10000;
                end else if ((inf_a || inf_b) && inf_c && s1_meta_next.eff_sub_dp) begin
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = FP64_QNAN;
                    s1_meta_next.special_flags = 5'b10000;
                end else if (inf_a || inf_b) begin
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = {s1_meta_next.sign_prod_dp, 11'h7FF, 52'd0};
                    s1_meta_next.special_flags = 5'b00000;
                end else if (inf_c) begin
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = {s_c, 11'h7FF, 52'd0};
                    s1_meta_next.special_flags = 5'b00000;
                end else if ((zero_a || zero_b) && zero_c) begin
                    logic res_sign;
                    res_sign = s1_meta_next.eff_sub_dp ? ((eff_rm == 3'b010) ? 1'b1 : 1'b0) : s1_meta_next.sign_prod_dp;
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = {res_sign, 63'd0};
                    s1_meta_next.special_flags = 5'b00000;
                end else if (zero_a || zero_b) begin
                    s1_meta_next.special_valid = 1'b1;
                    s1_meta_next.special_res   = {s_c, e_c, m_c[51:0]};
                    s1_meta_next.special_flags = 5'b00000;
                end
            end
        end
    end

    // Unified 53x53 Unsigned Radix-4 Booth Partial Products (27 groups + 1 hot_vec = 28 rows)
    wire [54:0]  b_booth = {1'b0, mul_op_b, 1'b0}; // 55 bits -> groups 0..26, group 26 always >= 0
    wire [105:0] a_106   = {53'd0, mul_op_a};
    wire [105:0] a2_106  = {52'd0, mul_op_a, 1'b0};
    logic [105:0] s1_csa_out [6];

    always_comb begin : blk_fma_booth_s1
        logic [105:0] pp [28];
        logic [105:0] hot_vec;
        logic [105:0] l1 [19];
        logic [105:0] l2 [13];
        logic [105:0] l3 [9];
        logic [105:0] s, c;

        hot_vec = 106'd0;
        for (int i = 0; i < 27; i++) begin
            logic [2:0]   grp;
            logic         neg;
            logic [105:0] mag, raw_pp;
            grp = b_booth[2*i +: 3];
            neg = grp[2] && !(grp == 3'b111);
            case (grp)
                3'b001, 3'b010,
                3'b101, 3'b110: mag = a_106;
                3'b011, 3'b100: mag = a2_106;
                default:        mag = 106'd0;
            endcase
            raw_pp = neg ? (~mag) : mag;
            pp[i]  = raw_pp << (2 * i);
            if (neg) hot_vec[2*i] = 1'b1;
        end
        pp[27] = hot_vec;

        // CSA L1: 28 -> 19 (9 CSAs + 1 pass)
        for (int i = 0; i < 9; i++) begin
            csa106(pp[3*i], pp[3*i + 1], pp[3*i + 2], s, c);
            l1[2*i]     = s;
            l1[2*i + 1] = c;
        end
        l1[18] = pp[27];

        // CSA L2: 19 -> 13 (6 CSAs + 1 pass)
        for (int i = 0; i < 6; i++) begin
            csa106(l1[3*i], l1[3*i + 1], l1[3*i + 2], s, c);
            l2[2*i]     = s;
            l2[2*i + 1] = c;
        end
        l2[12] = l1[18];

        // CSA L3: 13 -> 9 (4 CSAs + 1 pass)
        for (int i = 0; i < 4; i++) begin
            csa106(l2[3*i], l2[3*i + 1], l2[3*i + 2], s, c);
            l3[2*i]     = s;
            l3[2*i + 1] = c;
        end
        l3[8] = l2[12];

        // CSA L4: 9 -> 6 (3 CSAs)
        for (int i = 0; i < 3; i++) begin
            csa106(l3[3*i], l3[3*i + 1], l3[3*i + 2], s, c);
            s1_csa_out[2*i]     = s;
            s1_csa_out[2*i + 1] = c;
        end
    end

    // -------------------------------------------------------------------------
    // Stage 2 (EX1b): Wallace CSA L5-L7 (6 -> 2) + 106-bit Carry-Select KS CPA
    // -------------------------------------------------------------------------
    logic [105:0] s2_cs_sum, s2_cs_carry;

    always_comb begin : blk_fma_csa_s2
        logic [105:0] l5 [4];
        logic [105:0] l6 [3];
        logic [105:0] s, c;
        csa106(s1_rows_q[0], s1_rows_q[1], s1_rows_q[2], l5[0], l5[1]);
        csa106(s1_rows_q[3], s1_rows_q[4], s1_rows_q[5], l5[2], l5[3]);
        csa106(l5[0], l5[1], l5[2], l6[0], l6[1]);
        l6[2] = l5[3];
        csa106(l6[0], l6[1], l6[2], s, c);
        s2_cs_sum   = s;
        s2_cs_carry = c;
    end

    logic [53:0] prod_lo_ext;
    logic [52:0] prod_hi0, prod_hi1;

    fursoy_s1_ks_adder #(.WIDTH(54)) u_fma_prod_lo (
        .a_i   ({1'b0, s2_cs_sum[52:0]}),
        .b_i   ({1'b0, s2_cs_carry[52:0]}),
        .cin_i (1'b0),
        .sum_o (prod_lo_ext)
    );
    fursoy_s1_ks_adder #(.WIDTH(53)) u_fma_prod_hi0 (
        .a_i   (s2_cs_sum[105:53]),
        .b_i   (s2_cs_carry[105:53]),
        .cin_i (1'b0),
        .sum_o (prod_hi0)
    );
    fursoy_s1_ks_adder #(.WIDTH(53)) u_fma_prod_hi1 (
        .a_i   (s2_cs_sum[105:53]),
        .b_i   (s2_cs_carry[105:53]),
        .cin_i (1'b1),
        .sum_o (prod_hi1)
    );

    wire [105:0] s2_prod_comb = {prod_lo_ext[53] ? prod_hi1 : prod_hi0, prod_lo_ext[52:0]};

    s1_meta_t     s2_meta_q;
    logic [105:0] s2_prod_q;

    // -------------------------------------------------------------------------
    // Stage 3 (EX2a): Exponent Difference & Alignment Barrel Shift
    // -------------------------------------------------------------------------
    typedef struct packed {
        logic               valid;
        logic [2:0]         eff_rm;
        fpreg_t             prd_fp;
        rob_idx_t           rob_idx;
        rob_epoch_t         rob_epoch;
        logic               is_single;

        logic               zero_c;
        logic               eff_sub;
        logic               sign_prod;
        logic               sign_c;
        logic               c_was_shifted;
        logic               sticky;
        logic signed [13:0] exp_res;
        logic [163:0]       p_wide;
        logic [163:0]       c_wide;

        logic               special_valid;
        logic [63:0]        special_res;
        logic [4:0]         special_flags;
    } s3_align_t;

    s3_align_t s3_align_q, s3_align_next;

    always_comb begin : blk_s3_align
        logic signed [11:0] exp_diff_sp, shift_p_sp;
        logic [111:0]       temp_c_sp, temp_p_sp;
        logic [79:0]        p_sp, c_sp;
        logic signed [13:0] exp_diff_dp, shift_p_dp;
        logic [227:0]       temp_c_dp, temp_p_dp;
        logic [163:0]       p_dp, c_dp;

        exp_diff_sp = '0; shift_p_sp = '0; temp_c_sp = '0; temp_p_sp = '0; p_sp = '0; c_sp = '0;
        exp_diff_dp = '0; shift_p_dp = '0; temp_c_dp = '0; temp_p_dp = '0; p_dp = '0; c_dp = '0;

        s3_align_next               = '0;
        s3_align_next.valid         = s2_meta_q.valid;
        s3_align_next.eff_rm        = s2_meta_q.eff_rm;
        s3_align_next.prd_fp        = s2_meta_q.prd_fp;
        s3_align_next.rob_idx       = s2_meta_q.rob_idx;
        s3_align_next.rob_epoch     = s2_meta_q.rob_epoch;
        s3_align_next.is_single     = s2_meta_q.is_single;
        s3_align_next.special_valid = s2_meta_q.special_valid;
        s3_align_next.special_res   = s2_meta_q.special_res;
        s3_align_next.special_flags = s2_meta_q.special_flags;

        if (s2_meta_q.valid && !s2_meta_q.special_valid) begin
            if (s2_meta_q.is_single) begin
                p_sp = {1'b0, s2_prod_q[47:0], 31'd0};
                c_sp = 80'd0;
                s3_align_next.sign_prod = s2_meta_q.sign_prod_sp;
                s3_align_next.sign_c    = s2_meta_q.sign_c;
                s3_align_next.eff_sub   = s2_meta_q.eff_sub_sp;
                s3_align_next.zero_c    = s2_meta_q.zero_c_sp;

                if (s2_meta_q.zero_c_sp) begin
                    s3_align_next.exp_res = {{2{s2_meta_q.exp_prod_sp[11]}}, s2_meta_q.exp_prod_sp};
                    s3_align_next.p_wide  = {84'd0, p_sp};
                    s3_align_next.c_wide  = 164'd0;
                    s3_align_next.sticky  = 1'b0;
                end else begin
                    exp_diff_sp = s2_meta_q.exp_prod_sp - s2_meta_q.exp_c_sp;
                    if (exp_diff_sp >= 0) begin
                        s3_align_next.c_was_shifted = 1'b1;
                        s3_align_next.exp_res       = {{2{s2_meta_q.exp_prod_sp[11]}}, s2_meta_q.exp_prod_sp};
                        if (exp_diff_sp > 12'sd60) begin
                            c_sp                 = 80'd0;
                            s3_align_next.sticky = (s2_meta_q.mant_c_sp != 24'd0);
                        end else begin
                            temp_c_sp            = {2'b0, s2_meta_q.mant_c_sp, 54'd0, 32'd0} >> exp_diff_sp[5:0];
                            c_sp                 = temp_c_sp[111:32];
                            s3_align_next.sticky = (temp_c_sp[31:0] != 32'd0);
                        end
                    end else begin
                        s3_align_next.c_was_shifted = 1'b0;
                        shift_p_sp                  = -exp_diff_sp;
                        s3_align_next.exp_res       = {{2{s2_meta_q.exp_c_sp[11]}}, s2_meta_q.exp_c_sp};
                        c_sp                        = {2'b0, s2_meta_q.mant_c_sp, 54'd0};
                        if (shift_p_sp > 12'sd70) begin
                            p_sp                 = 80'd0;
                            s3_align_next.sticky = (s2_prod_q[47:0] != 48'd0);
                        end else begin
                            temp_p_sp            = {1'b0, s2_prod_q[47:0], 31'd0, 32'd0} >> shift_p_sp[6:0];
                            p_sp                 = temp_p_sp[111:32];
                            s3_align_next.sticky = (temp_p_sp[31:0] != 32'd0);
                        end
                    end
                    s3_align_next.p_wide = {84'd0, p_sp};
                    s3_align_next.c_wide = {84'd0, c_sp};
                end
            end else begin
                p_dp = {1'b0, s2_prod_q, 57'd0};
                c_dp = 164'd0;
                s3_align_next.sign_prod = s2_meta_q.sign_prod_dp;
                s3_align_next.sign_c    = s2_meta_q.sign_c;
                s3_align_next.eff_sub   = s2_meta_q.eff_sub_dp;
                s3_align_next.zero_c    = s2_meta_q.zero_c_dp;

                if (s2_meta_q.zero_c_dp) begin
                    s3_align_next.exp_res = s2_meta_q.exp_prod;
                    s3_align_next.p_wide  = p_dp;
                    s3_align_next.c_wide  = 164'd0;
                    s3_align_next.sticky  = 1'b0;
                end else begin
                    exp_diff_dp = s2_meta_q.exp_prod - s2_meta_q.exp_c;
                    if (exp_diff_dp >= 0) begin
                        s3_align_next.c_was_shifted = 1'b1;
                        s3_align_next.exp_res       = s2_meta_q.exp_prod;
                        if (exp_diff_dp > 14'sd120) begin
                            c_dp                 = 164'd0;
                            s3_align_next.sticky = (s2_meta_q.mant_c_dp != 53'd0);
                        end else begin
                            temp_c_dp            = {2'b0, s2_meta_q.mant_c_dp, 109'd0, 64'd0} >> exp_diff_dp[6:0];
                            c_dp                 = temp_c_dp[227:64];
                            s3_align_next.sticky = (temp_c_dp[63:0] != 64'd0);
                        end
                    end else begin
                        s3_align_next.c_was_shifted = 1'b0;
                        shift_p_dp                  = -exp_diff_dp;
                        s3_align_next.exp_res       = s2_meta_q.exp_c;
                        c_dp                        = {2'b0, s2_meta_q.mant_c_dp, 109'd0};
                        if (shift_p_dp > 14'sd130) begin
                            p_dp                 = 164'd0;
                            s3_align_next.sticky = (s2_prod_q != 106'd0);
                        end else begin
                            temp_p_dp            = {1'b0, s2_prod_q, 57'd0, 64'd0} >> shift_p_dp[7:0];
                            p_dp                 = temp_p_dp[227:64];
                            s3_align_next.sticky = (temp_p_dp[63:0] != 64'd0);
                        end
                    end
                    s3_align_next.p_wide = p_dp;
                    s3_align_next.c_wide = c_dp;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stage 4 (EX2b): Carry-Select 164-bit Kogge-Stone Add / Magnitude-Sub
    // Splits 164b into 3 chunks (55 + 55 + 54) for < 1.1 ns closure.
    // -------------------------------------------------------------------------
    // 1) Addition: p_wide + c_wide
    logic [55:0] add_c0;
    logic [55:0] add_c1_0, add_c1_1;
    logic [53:0] add_c2_0, add_c2_1;

    fursoy_s1_ks_adder #(.WIDTH(56)) u_add_c0 (
        .a_i({1'b0, s3_align_q.p_wide[54:0]}), .b_i({1'b0, s3_align_q.c_wide[54:0]}), .cin_i(1'b0), .sum_o(add_c0)
    );
    fursoy_s1_ks_adder #(.WIDTH(56)) u_add_c1_0 (
        .a_i({1'b0, s3_align_q.p_wide[109:55]}), .b_i({1'b0, s3_align_q.c_wide[109:55]}), .cin_i(1'b0), .sum_o(add_c1_0)
    );
    fursoy_s1_ks_adder #(.WIDTH(56)) u_add_c1_1 (
        .a_i({1'b0, s3_align_q.p_wide[109:55]}), .b_i({1'b0, s3_align_q.c_wide[109:55]}), .cin_i(1'b1), .sum_o(add_c1_1)
    );
    fursoy_s1_ks_adder #(.WIDTH(54)) u_add_c2_0 (
        .a_i(s3_align_q.p_wide[163:110]), .b_i(s3_align_q.c_wide[163:110]), .cin_i(1'b0), .sum_o(add_c2_0)
    );
    fursoy_s1_ks_adder #(.WIDTH(54)) u_add_c2_1 (
        .a_i(s3_align_q.p_wide[163:110]), .b_i(s3_align_q.c_wide[163:110]), .cin_i(1'b1), .sum_o(add_c2_1)
    );

    wire        add_k1      = add_c0[55];
    wire        add_k2      = add_k1 ? add_c1_1[55] : add_c1_0[55];
    wire [163:0] sum_pc_164 = {add_k2 ? add_c2_1 : add_c2_0, add_k1 ? add_c1_1[54:0] : add_c1_0[54:0], add_c0[54:0]};

    // 2) Subtraction p - c - borrow_p (borrow_p = c_was_shifted && sticky -> cin = ~borrow_p)
    wire         cin_pc = !(s3_align_q.c_was_shifted && s3_align_q.sticky);
    logic [55:0] spc_c0;
    logic [55:0] spc_c1_0, spc_c1_1;
    logic [54:0] spc_c2_0, spc_c2_1;

    fursoy_s1_ks_adder #(.WIDTH(56)) u_spc_c0 (
        .a_i({1'b0, s3_align_q.p_wide[54:0]}), .b_i({1'b0, ~s3_align_q.c_wide[54:0]}), .cin_i(cin_pc), .sum_o(spc_c0)
    );
    fursoy_s1_ks_adder #(.WIDTH(56)) u_spc_c1_0 (
        .a_i({1'b0, s3_align_q.p_wide[109:55]}), .b_i({1'b0, ~s3_align_q.c_wide[109:55]}), .cin_i(1'b0), .sum_o(spc_c1_0)
    );
    fursoy_s1_ks_adder #(.WIDTH(56)) u_spc_c1_1 (
        .a_i({1'b0, s3_align_q.p_wide[109:55]}), .b_i({1'b0, ~s3_align_q.c_wide[109:55]}), .cin_i(1'b1), .sum_o(spc_c1_1)
    );
    fursoy_s1_ks_adder #(.WIDTH(55)) u_spc_c2_0 (
        .a_i({1'b0, s3_align_q.p_wide[163:110]}), .b_i({1'b0, ~s3_align_q.c_wide[163:110]}), .cin_i(1'b0), .sum_o(spc_c2_0)
    );
    fursoy_s1_ks_adder #(.WIDTH(55)) u_spc_c2_1 (
        .a_i({1'b0, s3_align_q.p_wide[163:110]}), .b_i({1'b0, ~s3_align_q.c_wide[163:110]}), .cin_i(1'b1), .sum_o(spc_c2_1)
    );

    wire        spc_k1      = spc_c0[55];
    wire        spc_k2      = spc_k1 ? spc_c1_1[55] : spc_c1_0[55];
    wire [54:0] spc_hi      = spc_k2 ? spc_c2_1 : spc_c2_0;
    wire [163:0] diff_pc_164 = {spc_hi[53:0], spc_k1 ? spc_c1_1[54:0] : spc_c1_0[54:0], spc_c0[54:0]};
    // Also check exact p >= c (ignoring borrow_p): note if p > c, p - c >= 1 so p - c - borrow_p >= 0 (cout=1)!
    // If p == c, p_eq_c handles it explicitly; if p < c, p - c - borrow_p < 0 (cout=0)!
    wire        p_eq_c      = (s3_align_q.p_wide == s3_align_q.c_wide);
    wire        p_gt_c      = spc_hi[54] && !p_eq_c;

    // 3) Subtraction c - p - borrow_c (borrow_c = !c_was_shifted && sticky -> cin = ~borrow_c)
    wire         cin_cp = !(!s3_align_q.c_was_shifted && s3_align_q.sticky);
    logic [55:0] scp_c0;
    logic [55:0] scp_c1_0, scp_c1_1;
    logic [53:0] scp_c2_0, scp_c2_1;

    fursoy_s1_ks_adder #(.WIDTH(56)) u_scp_c0 (
        .a_i({1'b0, s3_align_q.c_wide[54:0]}), .b_i({1'b0, ~s3_align_q.p_wide[54:0]}), .cin_i(cin_cp), .sum_o(scp_c0)
    );
    fursoy_s1_ks_adder #(.WIDTH(56)) u_scp_c1_0 (
        .a_i({1'b0, s3_align_q.c_wide[109:55]}), .b_i({1'b0, ~s3_align_q.p_wide[109:55]}), .cin_i(1'b0), .sum_o(scp_c1_0)
    );
    fursoy_s1_ks_adder #(.WIDTH(56)) u_scp_c1_1 (
        .a_i({1'b0, s3_align_q.c_wide[109:55]}), .b_i({1'b0, ~s3_align_q.p_wide[109:55]}), .cin_i(1'b1), .sum_o(scp_c1_1)
    );
    fursoy_s1_ks_adder #(.WIDTH(54)) u_scp_c2_0 (
        .a_i(s3_align_q.c_wide[163:110]), .b_i(~s3_align_q.p_wide[163:110]), .cin_i(1'b0), .sum_o(scp_c2_0)
    );
    fursoy_s1_ks_adder #(.WIDTH(54)) u_scp_c2_1 (
        .a_i(s3_align_q.c_wide[163:110]), .b_i(~s3_align_q.p_wide[163:110]), .cin_i(1'b1), .sum_o(scp_c2_1)
    );

    wire        scp_k1       = scp_c0[55];
    wire        scp_k2       = scp_k1 ? scp_c1_1[55] : scp_c1_0[55];
    wire [163:0] diff_cp_164 = {scp_k2 ? scp_c2_1 : scp_c2_0, scp_k1 ? scp_c1_1[54:0] : scp_c1_0[54:0], scp_c0[54:0]};

    typedef struct packed {
        logic               valid;
        logic [2:0]         eff_rm;
        fpreg_t             prd_fp;
        rob_idx_t           rob_idx;
        rob_epoch_t         rob_epoch;
        logic               is_single;

        logic               sign_res;
        logic signed [13:0] exp_res;
        logic [163:0]       sum_mant;
        logic               sticky;

        logic               special_valid;
        logic [63:0]        special_res;
        logic [4:0]         special_flags;
    } s4_sum_t;

    s4_sum_t s4_sum_q, s4_sum_next;

    always_comb begin : blk_s4_sum_sel
        s4_sum_next               = '0;
        s4_sum_next.valid         = s3_align_q.valid;
        s4_sum_next.eff_rm        = s3_align_q.eff_rm;
        s4_sum_next.prd_fp        = s3_align_q.prd_fp;
        s4_sum_next.rob_idx       = s3_align_q.rob_idx;
        s4_sum_next.rob_epoch     = s3_align_q.rob_epoch;
        s4_sum_next.is_single     = s3_align_q.is_single;
        s4_sum_next.special_valid = s3_align_q.special_valid;
        s4_sum_next.special_res   = s3_align_q.special_res;
        s4_sum_next.special_flags = s3_align_q.special_flags;
        s4_sum_next.exp_res       = s3_align_q.exp_res;

        if (s3_align_q.valid && !s3_align_q.special_valid) begin
            if (s3_align_q.zero_c) begin
                s4_sum_next.sum_mant = s3_align_q.p_wide;
                s4_sum_next.sign_res = s3_align_q.sign_prod;
                s4_sum_next.sticky   = 1'b0;
            end else if (!s3_align_q.eff_sub) begin
                s4_sum_next.sum_mant = sum_pc_164;
                s4_sum_next.sign_res = s3_align_q.sign_prod;
                s4_sum_next.sticky   = s3_align_q.sticky;
            end else if (p_gt_c) begin
                s4_sum_next.sum_mant = diff_pc_164;
                s4_sum_next.sign_res = s3_align_q.sign_prod;
                s4_sum_next.sticky   = s3_align_q.sticky;
            end else if (!p_eq_c) begin
                s4_sum_next.sum_mant = diff_cp_164;
                s4_sum_next.sign_res = s3_align_q.sign_c;
                s4_sum_next.sticky   = s3_align_q.sticky;
            end else begin
                s4_sum_next.sum_mant = 164'd0;
                s4_sum_next.sign_res = s3_align_q.c_was_shifted ? s3_align_q.sign_c : s3_align_q.sign_prod;
                s4_sum_next.sticky   = s3_align_q.sticky;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stage 5 (EX3): Parallel-Prefix Binary-Tree LZC & Normalization Shift
    // -------------------------------------------------------------------------
    typedef struct packed {
        logic               valid;
        logic [2:0]         eff_rm;
        fpreg_t             prd_fp;
        rob_idx_t           rob_idx;
        rob_epoch_t         rob_epoch;
        logic               is_single;

        logic               sign_res;
        logic signed [13:0] exp_norm;
        logic [54:0]        mant_norm; // DP: [54:2]=53b mant, [1]=G, [0]=R; SP: [25:2]=24b mant, [1]=G, [0]=R
        logic               sticky;
        logic               exact_zero;
        logic               eps_only;

        logic               special_valid;
        logic [63:0]        special_res;
        logic [4:0]         special_flags;
    } s5_norm_t;

    s5_norm_t s5_norm_q, s5_norm_next;

    always_comb begin : blk_s5_norm
        logic [6:0]   lzc_sp;
        logic [7:0]   lzc_dp;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [79:0]  nm_sp;
        logic [163:0] nm_dp;
        /* verilator lint_on UNUSEDSIGNAL */

        // Issue #11A: Scan full 80-bit SP / 164-bit DP sum including carry-out MSB
        lzc_sp = lzc80(s4_sum_q.sum_mant[79:0]);
        lzc_dp = lzc164(s4_sum_q.sum_mant[163:0]);
        nm_sp  = 80'd0;
        nm_dp  = 164'd0;

        s5_norm_next               = '0;
        s5_norm_next.valid         = s4_sum_q.valid;
        s5_norm_next.eff_rm        = s4_sum_q.eff_rm;
        s5_norm_next.prd_fp        = s4_sum_q.prd_fp;
        s5_norm_next.rob_idx       = s4_sum_q.rob_idx;
        s5_norm_next.rob_epoch     = s4_sum_q.rob_epoch;
        s5_norm_next.is_single     = s4_sum_q.is_single;
        s5_norm_next.sign_res      = s4_sum_q.sign_res;
        s5_norm_next.special_valid = s4_sum_q.special_valid;
        s5_norm_next.special_res   = s4_sum_q.special_res;
        s5_norm_next.special_flags = s4_sum_q.special_flags;

        if (s4_sum_q.valid && !s4_sum_q.special_valid) begin
            if (s4_sum_q.is_single) begin
                if (s4_sum_q.sum_mant[79:0] == 80'd0 && !s4_sum_q.sticky) begin
                    s5_norm_next.exact_zero = 1'b1;
                end else if (s4_sum_q.sum_mant[79:0] == 80'd0) begin
                    s5_norm_next.eps_only = 1'b1;
                    s5_norm_next.exp_norm = 14'sd0;
                    s5_norm_next.sticky   = 1'b1;
                end else begin
                    nm_sp = s4_sum_q.sum_mant[79:0] << lzc_sp;
                    s5_norm_next.exp_norm  = s4_sum_q.exp_res + 14'sd2 - signed'({7'd0, lzc_sp});
                    s5_norm_next.mant_norm = {29'd0, nm_sp[79:54]}; // [25:2]=24b, [1]=G, [0]=R
                    s5_norm_next.sticky    = (nm_sp[53:0] != 54'd0) || s4_sum_q.sticky;
                end
            end else begin
                if (s4_sum_q.sum_mant == 164'd0 && !s4_sum_q.sticky) begin
                    s5_norm_next.exact_zero = 1'b1;
                end else if (s4_sum_q.sum_mant == 164'd0) begin
                    s5_norm_next.eps_only = 1'b1;
                    s5_norm_next.exp_norm = 14'sd0;
                    s5_norm_next.sticky   = 1'b1;
                end else begin
                    nm_dp = s4_sum_q.sum_mant << lzc_dp;
                    s5_norm_next.exp_norm  = s4_sum_q.exp_res + 14'sd2 - signed'({6'd0, lzc_dp});
                    s5_norm_next.mant_norm = nm_dp[163:109]; // [54:2]=53b, [1]=G, [0]=R
                    s5_norm_next.sticky    = (nm_dp[108:0] != 109'd0) || s4_sum_q.sticky;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stage 6 (EX4): Unified IEEE-754-2008 §7.5 Subnormal, Rounding & Pack
    // -------------------------------------------------------------------------
    logic        s6_done_valid;
    logic [63:0] s6_done_data;
    logic [4:0]  s6_done_fflags;

    always_comb begin : blk_s6_round
        logic s_zero;
        logic guard, round_bit, sticky_bit;
        logic round_up, inexact, overflow, underflow;

        logic [24:0]        final_mant_sp;
        logic [7:0]         final_exp_sp;
        logic signed [13:0] norm_exp_sp, rshift_sp;
        logic [51:0]        temp_sp;
        logic               tiny_after_rnd_sp, unb_all1_sp, unb_inexact_sp, unb_inc_sp;

        logic [53:0]        final_mant_dp;
        logic [10:0]        final_exp_dp;
        logic signed [13:0] norm_exp_dp, rshift_dp;
        logic [111:0]       temp_dp;
        logic               tiny_after_rnd_dp, unb_all1_dp, unb_inexact_dp, unb_inc_dp;

        s_zero            = 1'b0;
        guard             = 1'b0;
        round_bit         = 1'b0;
        sticky_bit        = 1'b0;
        round_up          = 1'b0;
        inexact           = 1'b0;
        overflow          = 1'b0;
        underflow         = 1'b0;

        final_mant_sp     = 25'd0;
        final_exp_sp      = 8'd0;
        norm_exp_sp       = 14'sd0;
        rshift_sp         = 14'sd0;
        temp_sp           = 52'd0;
        tiny_after_rnd_sp = 1'b0;
        unb_all1_sp       = 1'b0;
        unb_inexact_sp    = 1'b0;
        unb_inc_sp        = 1'b0;

        final_mant_dp     = 54'd0;
        final_exp_dp      = 11'd0;
        norm_exp_dp       = 14'sd0;
        rshift_dp         = 14'sd0;
        temp_dp           = 112'd0;
        tiny_after_rnd_dp = 1'b0;
        unb_all1_dp       = 1'b0;
        unb_inexact_dp    = 1'b0;
        unb_inc_dp        = 1'b0;

        s6_done_valid  = s5_norm_q.valid;
        s6_done_data   = 64'd0;
        s6_done_fflags = 5'd0;

        if (s5_norm_q.valid) begin
            if (s5_norm_q.special_valid) begin
                s6_done_data   = s5_norm_q.special_res;
                s6_done_fflags = s5_norm_q.special_flags;
            end else if (s5_norm_q.exact_zero) begin
                s_zero = (s5_norm_q.eff_rm == 3'b010) ? 1'b1 : 1'b0;
                s6_done_data   = s5_norm_q.is_single ? {32'hFFFF_FFFF, s_zero, 31'd0} : {s_zero, 63'd0};
                s6_done_fflags = 5'b00000;
            end else if (s5_norm_q.is_single) begin
                // --- Single-Precision Subnormal & Rounding ---
                norm_exp_sp = s5_norm_q.exp_norm;

                if (s5_norm_q.eps_only) begin
                    norm_exp_sp       = 14'sd0;
                    final_mant_sp     = 25'd0;
                    guard             = 1'b0;
                    round_bit         = 1'b0;
                    sticky_bit        = 1'b1;
                    tiny_after_rnd_sp = 1'b1;
                end else begin
                    final_mant_sp = {1'b0, s5_norm_q.mant_norm[25:2]};
                    guard         = s5_norm_q.mant_norm[1];
                    round_bit     = s5_norm_q.mant_norm[0];
                    sticky_bit    = s5_norm_q.sticky;

                    unb_all1_sp    = (final_mant_sp[23:0] == 24'hFF_FFFF);
                    unb_inexact_sp = guard || round_bit || sticky_bit;
                    unb_inc_sp     = calc_round_up(s5_norm_q.eff_rm, s5_norm_q.sign_res,
                                                   final_mant_sp[0], guard, round_bit, sticky_bit);
                    tiny_after_rnd_sp = (norm_exp_sp < 14'sd0) ||
                                        ((norm_exp_sp == 14'sd0) && !(unb_all1_sp && unb_inc_sp && unb_inexact_sp));

                    if (norm_exp_sp <= 14'sd0) begin
                        rshift_sp = 14'sd1 - norm_exp_sp;
                        if (rshift_sp > 14'sd26) begin
                            sticky_bit    = (final_mant_sp != 25'd0) || guard || round_bit || sticky_bit;
                            final_mant_sp = 25'd0;
                            guard         = 1'b0;
                            round_bit     = 1'b0;
                        end else begin
                            // Issue #11C: 52-bit shift window retains all 26 sticky bits for rshift_sp <= 26
                            temp_sp       = {final_mant_sp[23:0], guard, round_bit, 26'd0} >> rshift_sp[4:0];
                            final_mant_sp = {1'b0, temp_sp[51:28]};
                            guard         = temp_sp[27];
                            round_bit     = temp_sp[26];
                            sticky_bit    = sticky_bit || (temp_sp[25:0] != 26'd0);
                        end
                        norm_exp_sp = 14'sd0;
                    end
                end

                inexact  = guard || round_bit || sticky_bit;
                round_up = calc_round_up(s5_norm_q.eff_rm, s5_norm_q.sign_res,
                                         final_mant_sp[0], guard, round_bit, sticky_bit);
                if (round_up) begin
                    final_mant_sp = final_mant_sp + 25'd1;
                    if (norm_exp_sp == 14'sd0) begin
                        if (final_mant_sp[23]) norm_exp_sp = 14'sd1;
                    end else if (final_mant_sp[24]) begin
                        final_mant_sp = final_mant_sp >> 1;
                        norm_exp_sp   = norm_exp_sp + 14'sd1;
                    end
                end

                if (norm_exp_sp >= 14'sd255) begin
                    overflow = 1'b1;
                    inexact  = 1'b1;
                    if ((s5_norm_q.eff_rm == 3'b001) ||
                        (s5_norm_q.eff_rm == 3'b010 && !s5_norm_q.sign_res) ||
                        (s5_norm_q.eff_rm == 3'b011 && s5_norm_q.sign_res)) begin
                        s6_done_data = {32'hFFFF_FFFF, s5_norm_q.sign_res, 8'hFE, 23'h7F_FFFF};
                    end else begin
                        s6_done_data = {32'hFFFF_FFFF, s5_norm_q.sign_res, 8'hFF, 23'd0};
                    end
                end else begin
                    if (tiny_after_rnd_sp && inexact) underflow = 1'b1;
                    final_exp_sp = norm_exp_sp[7:0];
                    s6_done_data = {32'hFFFF_FFFF, s5_norm_q.sign_res, final_exp_sp, final_mant_sp[22:0]};
                end
                s6_done_fflags = {1'b0, 1'b0, overflow, underflow, inexact};
            end else begin
                // --- Double-Precision Subnormal & Rounding ---
                norm_exp_dp = s5_norm_q.exp_norm;

                if (s5_norm_q.eps_only) begin
                    norm_exp_dp       = 14'sd0;
                    final_mant_dp     = 54'd0;
                    guard             = 1'b0;
                    round_bit         = 1'b0;
                    sticky_bit        = 1'b1;
                    tiny_after_rnd_dp = 1'b1;
                end else begin
                    final_mant_dp = {1'b0, s5_norm_q.mant_norm[54:2]};
                    guard         = s5_norm_q.mant_norm[1];
                    round_bit     = s5_norm_q.mant_norm[0];
                    sticky_bit    = s5_norm_q.sticky;

                    unb_all1_dp    = (final_mant_dp[52:0] == 53'h1F_FFFF_FFFF_FFFF);
                    unb_inexact_dp = guard || round_bit || sticky_bit;
                    unb_inc_dp     = calc_round_up(s5_norm_q.eff_rm, s5_norm_q.sign_res,
                                                   final_mant_dp[0], guard, round_bit, sticky_bit);
                    tiny_after_rnd_dp = (norm_exp_dp < 14'sd0) ||
                                        ((norm_exp_dp == 14'sd0) && !(unb_all1_dp && unb_inc_dp && unb_inexact_dp));

                    if (norm_exp_dp <= 14'sd0) begin
                        rshift_dp = 14'sd1 - norm_exp_dp;
                        if (rshift_dp > 14'sd55) begin
                            sticky_bit    = (final_mant_dp != 54'd0) || guard || round_bit || sticky_bit;
                            final_mant_dp = 54'd0;
                            guard         = 1'b0;
                            round_bit     = 1'b0;
                        end else begin
                            temp_dp       = {final_mant_dp[52:0], guard, round_bit, 57'd0} >> rshift_dp[5:0];
                            final_mant_dp = {1'b0, temp_dp[111:59]};
                            guard         = temp_dp[58];
                            round_bit     = temp_dp[57];
                            sticky_bit    = sticky_bit || (temp_dp[56:0] != 57'd0);
                        end
                        norm_exp_dp = 14'sd0;
                    end
                end

                inexact  = guard || round_bit || sticky_bit;
                round_up = calc_round_up(s5_norm_q.eff_rm, s5_norm_q.sign_res,
                                         final_mant_dp[0], guard, round_bit, sticky_bit);
                if (round_up) begin
                    final_mant_dp = final_mant_dp + 54'd1;
                    if (norm_exp_dp == 14'sd0) begin
                        if (final_mant_dp[52]) norm_exp_dp = 14'sd1;
                    end else if (final_mant_dp[53]) begin
                        final_mant_dp = final_mant_dp >> 1;
                        norm_exp_dp   = norm_exp_dp + 14'sd1;
                    end
                end

                if (norm_exp_dp >= 14'sd2047) begin
                    overflow = 1'b1;
                    inexact  = 1'b1;
                    if ((s5_norm_q.eff_rm == 3'b001) ||
                        (s5_norm_q.eff_rm == 3'b010 && !s5_norm_q.sign_res) ||
                        (s5_norm_q.eff_rm == 3'b011 && s5_norm_q.sign_res)) begin
                        s6_done_data = {s5_norm_q.sign_res, 11'h7FE, 52'hF_FFFF_FFFF_FFFF};
                    end else begin
                        s6_done_data = {s5_norm_q.sign_res, 11'h7FF, 52'd0};
                    end
                end else begin
                    if (tiny_after_rnd_dp && inexact) underflow = 1'b1;
                    final_exp_dp = norm_exp_dp[10:0];
                    s6_done_data = {s5_norm_q.sign_res, final_exp_dp, final_mant_dp[51:0]};
                end
                s6_done_fflags = {1'b0, 1'b0, overflow, underflow, inexact};
            end
        end
    end

    // -------------------------------------------------------------------------
    // Registered Writeback Output Stage & Wrap-Safe Branch Recovery Squash
    // -------------------------------------------------------------------------
    logic       wb_valid_q;
    logic [63:0] wb_data_q;
    logic [4:0] wb_fflags_q;
    fpreg_t     wb_prd_fp_q;
    rob_idx_t   wb_rob_idx_q;
    rob_epoch_t wb_rob_epoch_q;

    wire req_squash = recover_valid_i && req_valid_i     && (rob_dist(req_rob_idx_i,      rob_head_i) > rob_dist(recover_rob_idx_i, rob_head_i));
    wire s1_squash  = recover_valid_i && s1_meta_q.valid && (rob_dist(s1_meta_q.rob_idx,  rob_head_i) > rob_dist(recover_rob_idx_i, rob_head_i));
    wire s2_squash  = recover_valid_i && s2_meta_q.valid && (rob_dist(s2_meta_q.rob_idx,  rob_head_i) > rob_dist(recover_rob_idx_i, rob_head_i));
    wire s3_squash  = recover_valid_i && s3_align_q.valid && (rob_dist(s3_align_q.rob_idx, rob_head_i) > rob_dist(recover_rob_idx_i, rob_head_i));
    wire s4_squash  = recover_valid_i && s4_sum_q.valid  && (rob_dist(s4_sum_q.rob_idx,   rob_head_i) > rob_dist(recover_rob_idx_i, rob_head_i));
    wire s5_squash  = recover_valid_i && s5_norm_q.valid && (rob_dist(s5_norm_q.rob_idx,  rob_head_i) > rob_dist(recover_rob_idx_i, rob_head_i));
    wire wb_squash  = recover_valid_i && wb_valid_q      && (rob_dist(wb_rob_idx_q,       rob_head_i) > rob_dist(recover_rob_idx_i, rob_head_i));

    assign wb_valid_o     = wb_valid_q && !wb_squash && !flush_valid_i;
    assign wb_data_o      = wb_data_q;
    assign wb_fflags_o    = wb_fflags_q;
    assign wb_prd_fp_o    = wb_prd_fp_q;
    assign wb_rob_idx_o   = wb_rob_idx_q;
    assign wb_rob_epoch_o = wb_rob_epoch_q;

    always_ff @(posedge clk_i) begin
        if (rst_i || flush_valid_i) begin
            s1_meta_q      <= '0;
            for (int i = 0; i < 6; i++) s1_rows_q[i] <= 106'd0;
            s2_meta_q      <= '0;
            s2_prod_q      <= 106'd0;
            s3_align_q     <= '0;
            s4_sum_q       <= '0;
            s5_norm_q      <= '0;
            wb_valid_q     <= 1'b0;
            wb_data_q      <= 64'd0;
            wb_fflags_q    <= 5'd0;
            wb_prd_fp_q    <= '0;
            wb_rob_idx_q   <= '0;
            wb_rob_epoch_q <= '0;
        end else begin
            // Stage 1
            if (req_squash) begin
                s1_meta_q.valid <= 1'b0;
            end else begin
                s1_meta_q <= s1_meta_next;
                for (int i = 0; i < 6; i++) s1_rows_q[i] <= s1_csa_out[i];
            end

            // Stage 2
            if (s1_squash) begin
                s2_meta_q.valid <= 1'b0;
            end else begin
                s2_meta_q <= s1_meta_q;
                s2_prod_q <= s2_prod_comb;
            end

            // Stage 3
            if (s2_squash) begin
                s3_align_q.valid <= 1'b0;
            end else begin
                s3_align_q <= s3_align_next;
            end

            // Stage 4
            if (s3_squash) begin
                s4_sum_q.valid <= 1'b0;
            end else begin
                s4_sum_q <= s4_sum_next;
            end

            // Stage 5
            if (s4_squash) begin
                s5_norm_q.valid <= 1'b0;
            end else begin
                s5_norm_q <= s5_norm_next;
            end

            // Stage 6 -> Registered WB Output
            if (s5_squash) begin
                wb_valid_q <= 1'b0;
            end else begin
                wb_valid_q     <= s6_done_valid;
                wb_data_q      <= s6_done_data;
                wb_fflags_q    <= s6_done_fflags;
                wb_prd_fp_q    <= s5_norm_q.prd_fp;
                wb_rob_idx_q   <= s5_norm_q.rob_idx;
                wb_rob_epoch_q <= s5_norm_q.rob_epoch;
            end
        end
    end

endmodule

`endif // FURSOY_S1_FMA_SV
