// Verification-only wrapper instantiating fursoy_s1_pmp + 3 configurations of
// 4-bank fursoy_s1_pmp_check (span 1..64B, aligned 8B/64B, tri-word RVC + 8B/64B).
module s3b_m2a_pmp_harness (
    input  logic        clk_i,
    input  logic        rst_i,

    // CSR port to fursoy_s1_pmp
    input  logic        csr_we_i,
    input  logic [11:0] csr_addr_i,
    input  logic [63:0] csr_wdata_i,
    output logic [63:0] csr_rdata_o,
    output logic        csr_hit_o,
    output logic [3:0]  bank_active_o,
    output logic        any_sub4k_o,

    // Shared bank control inputs for stepping banks 0..3
    input  logic [1:0]  bank_sel_i,

    // Span checker (full 7-bit len_bytes: 1..64B, arbitrary unaligned)
    input  logic        span_prev_lt_s_i,
    input  logic        span_prev_lt_e_i,
    input  logic [55:0] span_addr_i,
    input  logic [6:0]  span_len_i,
    input  logic [1:0]  span_priv_i,
    input  logic [1:0]  span_op_i,
    output logic        span_any_ov_o,
    output logic        span_allow_o,
    output logic        span_last_lt_s_o,
    output logic        span_last_lt_e_o,

    // Aligned same-hi checker (1/2/4/8/64B aligned)
    input  logic        align_prev_lt_s_i,
    input  logic        align_prev_lt_e_i,
    input  logic [55:0] align_addr_i,
    input  logic [6:0]  align_len_i,
    input  logic [1:0]  align_priv_i,
    input  logic [1:0]  align_op_i,
    output logic        align_any_ov_o,
    output logic        align_allow_o,
    output logic        align_last_lt_s_o,
    output logic        align_last_lt_e_o,

    // Tri-word IFetch checker ({W2, W1, W0})
    input  logic        tri_prev_lt_w0_i,
    input  logic        tri_prev_lt_w1_i,
    input  logic        tri_prev_lt_w2_i,
    input  logic [55:0] tri_addr_i,
    input  logic [6:0]  tri_len_i,
    input  logic [1:0]  tri_priv_i,
    input  logic [1:0]  tri_op_i,
    output logic        tri_any_ov_o,
    output logic        tri_allow_o,
    output logic [2:0]  tri_ov_o,
    output logic [2:0]  tri_word_ok_o,
    output logic        tri_last_lt_w0_o,
    output logic        tri_last_lt_w1_o,
    output logic        tri_last_lt_w2_o
);
    import fursoy_s1_pkg::*;

    pmp_bus_t pmp_bus;
    assign bank_active_o = pmp_bus.bank_active;

    /* verilator lint_off UNUSEDSIGNAL */
    logic       unused_span_w2, unused_align_w2;
    logic [2:0] unused_span_tov, unused_span_tok;
    logic [2:0] unused_align_tov, unused_align_tok;
    /* verilator lint_on UNUSEDSIGNAL */

    fursoy_s1_pmp u_pmp (
        .clk_i       (clk_i),
        .rst_i       (rst_i),
        .csr_raddr_i (csr_addr_i),
        .csr_hit_o   (csr_hit_o),
        .csr_rdata_o (csr_rdata_o),
        .csr_we_i    (csr_we_i),
        .csr_waddr_i (csr_addr_i),
        .csr_wdata_i (csr_wdata_i),
        .pmp_bus_o   (pmp_bus),
        .any_sub4k_o (any_sub4k_o)
    );

    fursoy_s1_pmp_check #(
        .ALIGNED_SAME_HI (1'b0),
        .TRI_WORD_MODE   (1'b0)
    ) u_chk_span (
        .pmp_bus_i       (pmp_bus),
        .bank_sel_i      (bank_sel_i),
        .prev_lt_start_i (span_prev_lt_s_i),
        .prev_lt_end_i   (span_prev_lt_e_i),
        .prev_lt_w2_i    (1'b0),
        .req_addr_i      (span_addr_i),
        .req_len_bytes_i (span_len_i),
        .req_op_i        (span_op_i),
        .req_priv_i      (span_priv_i),
        .any_ov_o        (span_any_ov_o),
        .allow_o         (span_allow_o),
        .last_lt_start_o (span_last_lt_s_o),
        .last_lt_end_o   (span_last_lt_e_o),
        .last_lt_w2_o    (unused_span_w2),
        .tri_ov_o        (unused_span_tov),
        .tri_allow_o     (unused_span_tok)
    );

    fursoy_s1_pmp_check #(
        .ALIGNED_SAME_HI (1'b1),
        .TRI_WORD_MODE   (1'b0)
    ) u_chk_align (
        .pmp_bus_i       (pmp_bus),
        .bank_sel_i      (bank_sel_i),
        .prev_lt_start_i (align_prev_lt_s_i),
        .prev_lt_end_i   (align_prev_lt_e_i),
        .prev_lt_w2_i    (1'b0),
        .req_addr_i      (align_addr_i),
        .req_len_bytes_i (align_len_i),
        .req_op_i        (align_op_i),
        .req_priv_i      (align_priv_i),
        .any_ov_o        (align_any_ov_o),
        .allow_o         (align_allow_o),
        .last_lt_start_o (align_last_lt_s_o),
        .last_lt_end_o   (align_last_lt_e_o),
        .last_lt_w2_o    (unused_align_w2),
        .tri_ov_o        (unused_align_tov),
        .tri_allow_o     (unused_align_tok)
    );

    fursoy_s1_pmp_check #(
        .ALIGNED_SAME_HI (1'b0),
        .TRI_WORD_MODE   (1'b1)
    ) u_chk_tri (
        .pmp_bus_i       (pmp_bus),
        .bank_sel_i      (bank_sel_i),
        .prev_lt_start_i (tri_prev_lt_w0_i),
        .prev_lt_end_i   (tri_prev_lt_w1_i),
        .prev_lt_w2_i    (tri_prev_lt_w2_i),
        .req_addr_i      (tri_addr_i),
        .req_len_bytes_i (tri_len_i),
        .req_op_i        (tri_op_i),
        .req_priv_i      (tri_priv_i),
        .any_ov_o        (tri_any_ov_o),
        .allow_o         (tri_allow_o),
        .last_lt_start_o (tri_last_lt_w0_o),
        .last_lt_end_o   (tri_last_lt_w1_o),
        .last_lt_w2_o    (tri_last_lt_w2_o),
        .tri_ov_o        (tri_ov_o),
        .tri_allow_o     (tri_word_ok_o)
    );
endmodule
