`ifndef FURSOY_S1_VEC_MUL_SV
`define FURSOY_S1_VEC_MUL_SV

// =============================================================================
// Fursoy Slice-3A 3-Stage Pipelined Vector Lane Multiplier — S3A-M1a
// =============================================================================
// Synthesizable 3-stage pipelined Radix-4 Booth + Wallace CSA + 64-bit
// Kogge-Stone vector lane multiplier for RVV 1.0 VEC_VMUL across SEW = 8 / 16
// / 32 / 64 bits (zero behavioral '*', '/', or '%' operators).
//
// Pipeline Stages:
// - Stage 1 (start_i -> S1): SEW input masking, 32 Radix-4 Booth partial
//   products + consolidated negation hot-bit vector (33 x 64-bit vectors),
//   and 4 levels of 3:2 Carry-Save Adders (33 -> 22 -> 15 -> 10 -> 7 rows).
// - Stage 2 (S1 -> S2): Remaining 4 levels of 3:2 Carry-Save Adders
//   (7 -> 5 -> 4 -> 3 -> 2 carry-save vectors: sum_q[63:0], carry_q[63:0]).
// - Stage 3 (S2 -> S3): 64-bit Kogge-Stone Carry-Propagate Adder
//   (fursoy_s1_ks_adder) + SEW output masking -> registered done_o/result_o.
// - Single-cycle synchronous abort on rst_i or flush_i.
// - Reference: docs/architecture/slice3-v1.md Section 3.1.4 & Invariant I6
// =============================================================================

`include "fursoy_s1_ks_adder.sv"

module fursoy_s1_vec_mul (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        flush_i,

    input  logic        start_i,
    input  logic [1:0]  sew_i,     // 0=8b, 1=16b, 2=32b, 3=64b
    input  logic [63:0] op_a_i,    // vs2 element
    input  logic [63:0] op_b_i,    // vs1/rs1 element

    output logic        busy_o,
    output logic        done_o,
    output logic [63:0] result_o
);

    // -------------------------------------------------------------------------
    // Helpers: SEW mask & 64-bit 3:2 Carry-Save Adder
    // -------------------------------------------------------------------------
    function automatic logic [63:0] sew_mask(input logic [1:0] s);
        case (s)
            2'd0:    return 64'h0000_0000_0000_00FF;
            2'd1:    return 64'h0000_0000_0000_FFFF;
            2'd2:    return 64'h0000_0000_FFFF_FFFF;
            default: return 64'hFFFF_FFFF_FFFF_FFFF;
        endcase
    endfunction

    function automatic void csa64(
        input  logic [63:0] a,
        input  logic [63:0] b,
        input  logic [63:0] c,
        output logic [63:0] sum_o,
        output logic [63:0] carry_o
    );
        sum_o   = a ^ b ^ c;
        carry_o = {((a[62:0] & b[62:0]) | (b[62:0] & c[62:0]) | (a[62:0] & c[62:0])), 1'b0};
    endfunction

    // -------------------------------------------------------------------------
    // Stage 1: SEW Mask, 32 Radix-4 Booth PPs + Hot-Bit Vector, CSA L1-L4
    // -------------------------------------------------------------------------
    wire [63:0] in_mask = sew_mask(sew_i);
    wire [63:0] a_64    = op_a_i & in_mask;
    wire [63:0] b_64    = op_b_i & in_mask;
    wire [63:0] a2_64   = {a_64[62:0], 1'b0};

    // Padded 65-bit multiplier for 32 low-product Radix-4 Booth groups (b[-1]=0)
    // Group 32 has weight 2^64 == 0 mod 2^64 and does not affect low 64 bits.
    wire [64:0] b_booth = {b_64, 1'b0};

    logic [63:0] pp [33];

    always_comb begin : blk_vmul_booth
        logic [63:0] hot_vec;
        hot_vec = 64'd0;

        for (int i = 0; i < 32; i++) begin
            logic [2:0]  grp;
            logic        neg;
            logic [63:0] mag;
            logic [63:0] raw_pp;

            grp = b_booth[2*i +: 3];
            neg = grp[2] && !(grp == 3'b111);

            case (grp)
                3'b001, 3'b010,
                3'b101, 3'b110: mag = a_64;
                3'b011, 3'b100: mag = a2_64;
                default:        mag = 64'd0;
            endcase

            raw_pp = neg ? (~mag) : mag;
            pp[i]  = raw_pp << (2 * i);
            if (neg) begin
                hot_vec[2*i] = 1'b1;
            end
        end

        pp[32] = hot_vec;
    end

    // Stage 1 Wallace CSA Reduction: 33 -> 22 -> 15 -> 10 -> 7 rows (4 CSA levels)
    logic [63:0] s1_out [7];

    always_comb begin : blk_vmul_csa_s1
        logic [63:0] l1 [22];
        logic [63:0] l2 [15];
        logic [63:0] l3 [10];
        logic [63:0] s, c;

        // Level 1: 33 -> 22 (11 CSAs)
        for (int i = 0; i < 11; i++) begin
            csa64(pp[3*i], pp[3*i + 1], pp[3*i + 2], s, c);
            l1[2*i]     = s;
            l1[2*i + 1] = c;
        end

        // Level 2: 22 -> 15 (7 CSAs + 1 pass-through)
        for (int i = 0; i < 7; i++) begin
            csa64(l1[3*i], l1[3*i + 1], l1[3*i + 2], s, c);
            l2[2*i]     = s;
            l2[2*i + 1] = c;
        end
        l2[14] = l1[21];

        // Level 3: 15 -> 10 (5 CSAs)
        for (int i = 0; i < 5; i++) begin
            csa64(l2[3*i], l2[3*i + 1], l2[3*i + 2], s, c);
            l3[2*i]     = s;
            l3[2*i + 1] = c;
        end

        // Level 4: 10 -> 7 (3 CSAs + 1 pass-through)
        for (int i = 0; i < 3; i++) begin
            csa64(l3[3*i], l3[3*i + 1], l3[3*i + 2], s, c);
            s1_out[2*i]     = s;
            s1_out[2*i + 1] = c;
        end
        s1_out[6] = l3[9];
    end

    // Stage 1 -> Stage 2 Registers
    logic        s1_valid_q;
    logic [1:0]  s1_sew_q;
    logic [63:0] s1_rows_q [7];

    always_ff @(posedge clk_i) begin
        if (rst_i || flush_i) begin
            s1_valid_q <= 1'b0;
            s1_sew_q   <= 2'd0;
            for (int i = 0; i < 7; i++) begin
                s1_rows_q[i] <= 64'd0;
            end
        end else if (start_i) begin
            s1_valid_q <= 1'b1;
            s1_sew_q   <= sew_i;
            for (int i = 0; i < 7; i++) begin
                s1_rows_q[i] <= s1_out[i];
            end
        end else begin
            s1_valid_q <= 1'b0;
        end
    end

    // -------------------------------------------------------------------------
    // Stage 2: Wallace CSA Reduction (7 -> 5 -> 4 -> 3 -> 2 Carry-Save Pair)
    // -------------------------------------------------------------------------
    logic [63:0] s2_sum_comb, s2_carry_comb;

    always_comb begin : blk_vmul_csa_s2
        logic [63:0] l5 [5];
        logic [63:0] l6 [4];
        logic [63:0] l7 [3];
        logic [63:0] s, c;

        // Level 5: 7 -> 5 (2 CSAs + 1 pass-through)
        csa64(s1_rows_q[0], s1_rows_q[1], s1_rows_q[2], l5[0], l5[1]);
        csa64(s1_rows_q[3], s1_rows_q[4], s1_rows_q[5], l5[2], l5[3]);
        l5[4] = s1_rows_q[6];

        // Level 6: 5 -> 4 (1 CSA + 2 pass-through)
        csa64(l5[0], l5[1], l5[2], l6[0], l6[1]);
        l6[2] = l5[3];
        l6[3] = l5[4];

        // Level 7: 4 -> 3 (1 CSA + 1 pass-through)
        csa64(l6[0], l6[1], l6[2], l7[0], l7[1]);
        l7[2] = l6[3];

        // Level 8: 3 -> 2 (1 CSA)
        csa64(l7[0], l7[1], l7[2], s, c);
        s2_sum_comb   = s;
        s2_carry_comb = c;
    end

    // Stage 2 -> Stage 3 Registers
    logic        s2_valid_q;
    logic [1:0]  s2_sew_q;
    logic [63:0] s2_sum_q, s2_carry_q;

    always_ff @(posedge clk_i) begin
        if (rst_i || flush_i) begin
            s2_valid_q <= 1'b0;
            s2_sew_q   <= 2'd0;
            s2_sum_q   <= 64'd0;
            s2_carry_q <= 64'd0;
        end else if (s1_valid_q) begin
            s2_valid_q <= 1'b1;
            s2_sew_q   <= s1_sew_q;
            s2_sum_q   <= s2_sum_comb;
            s2_carry_q <= s2_carry_comb;
        end else begin
            s2_valid_q <= 1'b0;
        end
    end

    // -------------------------------------------------------------------------
    // Stage 3: 64-bit Kogge-Stone CPA & SEW Output Masking (Registered Output)
    // -------------------------------------------------------------------------
    logic [63:0] s3_sum_w;

    fursoy_s1_ks_adder #(.WIDTH(64)) u_ks64 (
        .a_i   (s2_sum_q),
        .b_i   (s2_carry_q),
        .cin_i (1'b0),
        .sum_o (s3_sum_w)
    );

    logic        s3_done_q;
    logic [63:0] s3_result_q;

    always_ff @(posedge clk_i) begin
        if (rst_i || flush_i) begin
            s3_done_q   <= 1'b0;
            s3_result_q <= 64'd0;
        end else if (s2_valid_q) begin
            s3_done_q   <= 1'b1;
            s3_result_q <= s3_sum_w & sew_mask(s2_sew_q);
        end else begin
            s3_done_q   <= 1'b0;
        end
    end

    assign busy_o   = s1_valid_q || s2_valid_q;
    assign done_o   = s3_done_q;
    assign result_o = s3_result_q;

endmodule

`endif // FURSOY_S1_VEC_MUL_SV
