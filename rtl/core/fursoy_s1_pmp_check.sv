`ifndef FURSOY_S1_PMP_CHECK_SV
`define FURSOY_S1_PMP_CHECK_SV

// =============================================================================
// Fursoy Slice-3B 4-Entry x 4-Bank Pre-Decoded PMP Checker (S3B-M2a, I5)
// =============================================================================
// Reference: docs/architecture/slice3-v1.md §2 (Invariant I5), §4.2
//            docs/architecture/pmp-v1.md
//
// Features:
// - Full 7-bit req_len_bytes_i (1..64 bytes: 1/2/4/8/64B incl. S3B-M2b cbo.zero).
// - Evaluates one 4-entry bank (bank_sel_i = 0..3 -> entries 4*b..4*b+3) per
//   cycle using pre-decoded registered napot_k[5:0] & tor_valid from fursoy_s1_pmp.
// - Fast-path: whenever pmp_bus_i.bank_active[3:1] == 3'b000 OR an entry in
//   bank 0 matches, completes in 1 single cycle (0 IPC penalty!).
// - Zero 5th comparator: caller passes prev_lt_*_i captured from the prior
//   bank's last_lt_*_o (entries 3, 7, 11) for TOR lower bounds of entries 4, 8, 12.
// - Modes:
//     * TRI_WORD_MODE=0, ALIGNED_SAME_HI=0: arbitrary 1..64B unaligned span
//     * TRI_WORD_MODE=0, ALIGNED_SAME_HI=1: naturally aligned 1/2/4/8/64B span (LSU)
//     * TRI_WORD_MODE=1: shared Frontend mode supporting:
//         - req_len_bytes_i == 4: parallel {W2, W1, W0} fetch block check
//         - req_len_bytes_i == 8: aligned 8B PTW PTE read check
//         - req_len_bytes_i == 64: aligned 64B L1I NLP line check
// =============================================================================

`include "fursoy_s1_pkg.sv"

module fursoy_s1_pmp_check
    import fursoy_s1_pkg::*;
#(
    parameter bit ALIGNED_SAME_HI = 1'b0,
    parameter bit TRI_WORD_MODE   = 1'b0
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input  pmp_bus_t    pmp_bus_i,
    input  logic [1:0]  bank_sel_i,       // 0: 0..3, 1: 4..7, 2: 8..11, 3: 12..15
    input  logic        prev_lt_start_i,  // w_start < addr[4*bank-1] (ignored when bank==0)
    input  logic        prev_lt_end_i,    // w_end   < addr[4*bank-1] (ignored when bank==0)
    input  logic        prev_lt_w2_i,     // w2      < addr[4*bank-1] (TRI_WORD_MODE only)
    input  logic [55:0] req_addr_i,
    input  logic [6:0]  req_len_bytes_i,  // 1..64 bytes (7-bit per Invariant I5)
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [1:0]  req_op_i,         // PMP_OP_FETCH / LOAD / STORE / AMO
    input  logic [1:0]  req_priv_i,       // 00=U, 01=S, 11=M

    output logic        any_ov_o,         // At least one entry in this bank overlapped
    output logic        allow_o,          // Permission result (valid if any_ov_o or final bank)
    output logic        last_lt_start_o,  // lt_start[3] to latch for next bank's entry 0 TOR
    output logic        last_lt_end_o,    // lt_end[3]   to latch for next bank's entry 0 TOR
    output logic        last_lt_w2_o,     // lt_w2[3]    to latch for next bank's entry 0 TOR
    output logic [2:0]  tri_ov_o,         // Per-word overlap mask {W2, W1, W0} (TRI_WORD_MODE)
    output logic [2:0]  tri_allow_o       // Per-word allow mask   {W2, W1, W0} (TRI_WORD_MODE)
);

    // 2-level hierarchical 6->54 thermometer decoder from pre-decoded napot_k (0..54)
    function automatic logic [53:0] decode_k54(input logic [5:0] k);
        logic [6:0]  hi_gt, hi_eq;
        logic [7:0]  lo_gt;
        logic [53:0] m;
        for (int u = 0; u < 7; u++) begin
            hi_gt[u] = (u[2:0] <  k[5:3]);
            hi_eq[u] = (u[2:0] == k[5:3]);
        end
        for (int l = 0; l < 8; l++) begin
            lo_gt[l] = (l[2:0] < k[2:0]);
        end
        for (int b = 0; b < 54; b++) begin
            m[b] = hi_gt[b >> 3] | (hi_eq[b >> 3] & lo_gt[b & 7]);
        end
        return m;
    endfunction

    // Fast 2-chunk (25 + 24 bit) magnitude + equality comparator sharing eq_b
    function automatic logic [1:0] cmp49_fast(
        input logic [48:0] w_hi,
        input logic [48:0] a_hi,
        input logic [48:0] eq_b
    );
        logic [1:0] eq_c, lt_c;
        eq_c[0] = &eq_b[23:0];
        eq_c[1] = &eq_b[48:24];
        lt_c[0] = (w_hi[23:0]  < a_hi[23:0]);
        lt_c[1] = (w_hi[48:24] < a_hi[48:24]);
        return {lt_c[1] | (eq_c[1] & lt_c[0]), &eq_c};
    endfunction

    // 4-bit LSB One-Hot Priority Encoder
    function automatic logic [3:0] lsb_onehot4(input logic [3:0] v);
        return v & ~({v[2:0], 1'b0} | {v[1:0], 2'b0} | {v[0], 3'b0});
    endfunction

    // Permission Evaluator (RISC-V Priv Spec + Sail v0.16 partial-overlap denial)
    function automatic logic eval_allow(
        input logic       any_ov,
        input logic       sel_cont,
        input logic       sel_l,
        input logic [2:0] sel_rwx,
        input logic [1:0] op,
        input logic [1:0] priv
    );
        logic perm;
        case (op)
            PMP_OP_FETCH: perm = sel_rwx[2];
            PMP_OP_LOAD:  perm = sel_rwx[0];
            PMP_OP_STORE: perm = sel_rwx[1];
            PMP_OP_AMO:   perm = sel_rwx[0] && sel_rwx[1];
            default:      perm = 1'b0;
        endcase

        if (any_ov) begin
            if (!sel_cont) begin
                return 1'b0;
            end else if (priv == 2'b11) begin
                return sel_l ? perm : 1'b1;
            end else begin
                return perm;
            end
        end else begin
            return (priv == 2'b11);
        end
    endfunction

    // 4-entry Bank Mux (selects entries 4*bank_sel_i .. 4*bank_sel_i + 3)
    logic [5:0]  b_cfg  [0:3];
    logic [53:0] b_addr [0:3];
    logic [5:0]  b_k    [0:3];
    logic [3:0]  b_torv;

    always_comb begin
        for (int i = 0; i < 4; i++) begin
            case (bank_sel_i)
                2'd0: begin
                    b_cfg[i]  = pmp_bus_i.cfg[i];
                    b_addr[i] = pmp_bus_i.addr[i];
                    b_k[i]    = pmp_bus_i.napot_k[i];
                    b_torv[i] = pmp_bus_i.tor_valid[i];
                end
                2'd1: begin
                    b_cfg[i]  = pmp_bus_i.cfg[4 + i];
                    b_addr[i] = pmp_bus_i.addr[4 + i];
                    b_k[i]    = pmp_bus_i.napot_k[4 + i];
                    b_torv[i] = pmp_bus_i.tor_valid[4 + i];
                end
                2'd2: begin
                    b_cfg[i]  = pmp_bus_i.cfg[8 + i];
                    b_addr[i] = pmp_bus_i.addr[8 + i];
                    b_k[i]    = pmp_bus_i.napot_k[8 + i];
                    b_torv[i] = pmp_bus_i.tor_valid[8 + i];
                end
                default: begin
                    b_cfg[i]  = pmp_bus_i.cfg[12 + i];
                    b_addr[i] = pmp_bus_i.addr[12 + i];
                    b_k[i]    = pmp_bus_i.napot_k[12 + i];
                    b_torv[i] = pmp_bus_i.tor_valid[12 + i];
                end
            endcase
        end
    end

    wire bank_is_zero = (bank_sel_i == 2'd0);

    generate
        if (!TRI_WORD_MODE) begin : gen_span_check
            wire [6:0]  len_m1     = (req_len_bytes_i == 7'd0) ? 7'd0 : (req_len_bytes_i - 7'd1);
            wire        low_carry  = (({1'b0, req_addr_i[1:0]} + {1'b0, len_m1[1:0]}) >= 3'd4);
            wire [5:0]  word_delta = {1'b0, len_m1[6:2]} + {5'd0, low_carry};
            wire [53:0] w_start    = req_addr_i[55:2];
            // Carry-select 54-bit end-word addition: 6-bit low sum in parallel with 48-bit +1 increment
            wire [6:0]  lo6_sum    = {1'b0, w_start[5:0]} + {1'b0, word_delta};
            wire [48:0] hi48_p1    = {1'b0, w_start[53:6]} + 49'd1;
            wire [54:0] w_end_ext  = lo6_sum[6] ? {hi48_p1, lo6_sum[5:0]}
                                                : {1'b0, w_start[53:6], lo6_sum[5:0]};
            wire        end_ovf    = ALIGNED_SAME_HI ? 1'b0 : w_end_ext[54];
            wire [53:0] w_end      = w_end_ext[53:0];
            wire        same_hi    = ALIGNED_SAME_HI ? 1'b1 : (!end_ovf && (w_start[53:5] == w_end[53:5]));

            logic [3:0] lt_start, lt_end;
            logic [3:0] overlaps, contains;

            always_comb begin
                for (int i = 0; i < 4; i++) begin
                    logic [48:0] eq_hi_bits;
                    logic [1:0]  cmp_res;
                    logic        hi_lt, hi_eq, hi_eq_end, hi_lt_end;
                    eq_hi_bits = ~(w_start[53:5] ^ b_addr[i][53:5]);
                    cmp_res    = cmp49_fast(w_start[53:5], b_addr[i][53:5], eq_hi_bits);
                    hi_lt      = cmp_res[1];
                    hi_eq      = cmp_res[0];

                    if (ALIGNED_SAME_HI) begin
                        hi_eq_end = hi_eq;
                        hi_lt_end = hi_lt;
                    end else begin
                        hi_eq_end = same_hi ? hi_eq : (!end_ovf && (&(~(w_end[53:5] ^ b_addr[i][53:5]))));
                        hi_lt_end = end_ovf ? 1'b0 : (same_hi ? hi_lt : (hi_lt && !hi_eq_end));
                    end

                    lt_start[i] = hi_lt || (hi_eq && (w_start[4:0] < b_addr[i][4:0]));
                    lt_end[i]   = end_ovf ? 1'b0 : (hi_lt_end || (hi_eq_end && (w_end[4:0] < b_addr[i][4:0])));
                end

                for (int i = 0; i < 4; i++) begin
                    logic [53:0] eff_mask;
                    logic [48:0] eq_hi_bits;
                    logic        napot_hi_ok;
                    logic        start_ge_lo, end_ge_lo;
                    logic        m_start, m_end, span_wraps;
                    eff_mask    = decode_k54(b_k[i]);
                    eq_hi_bits  = ~(w_start[53:5] ^ b_addr[i][53:5]);
                    napot_hi_ok = &(eq_hi_bits | eff_mask[53:5]);

                    start_ge_lo = (i == 0) ? (bank_is_zero ? 1'b1 : !prev_lt_start_i) : !lt_start[i-1];
                    end_ge_lo   = (i == 0) ? (bank_is_zero ? 1'b1 : (end_ovf || !prev_lt_end_i)) : (end_ovf || !lt_end[i-1]);

                    case (b_cfg[i][4:3])
                        2'b00: begin
                            overlaps[i] = 1'b0;
                            contains[i] = 1'b0;
                        end
                        2'b01: begin
                            overlaps[i] = b_torv[i] && lt_start[i] && end_ge_lo;
                            contains[i] = b_torv[i] && start_ge_lo && !end_ovf && lt_end[i];
                        end
                        default: begin
                            m_start = napot_hi_ok && (&((~(w_start[4:0] ^ b_addr[i][4:0])) | eff_mask[4:0]));
                            if (ALIGNED_SAME_HI) begin
                                m_end = napot_hi_ok && (&((~(w_end[4:0] ^ b_addr[i][4:0])) | eff_mask[4:0]));
                            end else begin
                                m_end = !end_ovf &&
                                        (same_hi ? napot_hi_ok : (&((~(w_end[53:5] ^ b_addr[i][53:5])) | eff_mask[53:5]))) &&
                                        (&((~(w_end[4:0] ^ b_addr[i][4:0])) | eff_mask[4:0]));
                            end
                            span_wraps  = (b_k[i] <= 6'd5) && lt_start[i] && (end_ovf || !lt_end[i]);
                            overlaps[i] = m_start || m_end || span_wraps;
                            contains[i] = m_start && m_end;
                        end
                    endcase
                end
            end

            wire [3:0] sel_oh       = lsb_onehot4(overlaps);
            wire       any_overlap  = |overlaps;
            wire       sel_contains = |(sel_oh & contains);

            logic       sel_l;
            logic [2:0] sel_rwx;
            always_comb begin
                sel_l   = 1'b0;
                sel_rwx = 3'd0;
                for (int i = 0; i < 4; i++) begin
                    sel_l   = sel_l   | (sel_oh[i] & b_cfg[i][5]);
                    sel_rwx = sel_rwx | ({3{sel_oh[i]}} & b_cfg[i][2:0]);
                end
            end

            assign any_ov_o        = any_overlap;
            assign allow_o         = eval_allow(any_overlap, sel_contains, sel_l, sel_rwx, req_op_i, req_priv_i);
            assign last_lt_start_o = lt_start[3];
            assign last_lt_end_o   = lt_end[3];
            assign last_lt_w2_o    = 1'b0;
            assign tri_ov_o        = {2'b00, any_overlap};
            assign tri_allow_o     = {2'b00, allow_o};

        end else begin : gen_tri_word_check
            // -----------------------------------------------------------------
            // Shared Frontend 4-Entry x 4-Bank Checker:
            //   - req_len_bytes_i == 4 : {W0, W1, W2} = {PA[55:3],0}, +1, +2
            //     (W2 is only consumed when PA[5:3] != 3'b111, so w2[53:5]==w0[53:5]!)
            //   - req_len_bytes_i == 8 : aligned 8B span [w0, w0+1] (PTW PTE read)
            //   - req_len_bytes_i == 64: aligned 64B span [w0, w0+15] (L1I NLP)
            // -----------------------------------------------------------------
            wire        is_line64 = (req_len_bytes_i == 7'd64);
            wire        is_span   = is_line64 || (req_len_bytes_i == 7'd8);
            wire [53:0] w0        = is_line64 ? {req_addr_i[55:6], 4'b0000} : {req_addr_i[55:3], 1'b0};
            wire [4:0]  w1_lo     = is_line64 ? {req_addr_i[6], 4'b1111}    : {req_addr_i[6:3], 1'b1};
            wire [4:0]  w2_lo     = w0[4:0] + 5'd2; // Valid whenever PA[5:3] != 3'b111 (never carries out of [4:0])

            logic [3:0] lt_w0, lt_w1, lt_w2;
            logic [3:0] m_w0, m_w1, m_w2;
            logic [3:0] ov_span, cont_span;

            always_comb begin
                for (int i = 0; i < 4; i++) begin
                    logic [48:0] eq_hi_bits;
                    logic [1:0]  cmp_res;
                    logic        hi_lt, hi_eq;
                    eq_hi_bits = ~(w0[53:5] ^ b_addr[i][53:5]);
                    cmp_res    = cmp49_fast(w0[53:5], b_addr[i][53:5], eq_hi_bits);
                    hi_lt      = cmp_res[1];
                    hi_eq      = cmp_res[0];

                    lt_w0[i] = hi_lt || (hi_eq && (w0[4:0] < b_addr[i][4:0]));
                    lt_w1[i] = hi_lt || (hi_eq && (w1_lo   < b_addr[i][4:0]));
                    lt_w2[i] = hi_lt || (hi_eq && (w2_lo   < b_addr[i][4:0]));
                end

                for (int i = 0; i < 4; i++) begin
                    logic [53:0] eff_mask;
                    logic [48:0] eq_hi_bits;
                    logic        napot_hi_ok;
                    logic        w0_ge_lo, w1_ge_lo, w2_ge_lo;
                    logic        mw0, mw1, mw2, wrap_s;
                    eff_mask    = decode_k54(b_k[i]);
                    eq_hi_bits  = ~(w0[53:5] ^ b_addr[i][53:5]);
                    napot_hi_ok = &(eq_hi_bits | eff_mask[53:5]);

                    w0_ge_lo = (i == 0) ? (bank_is_zero ? 1'b1 : !prev_lt_start_i) : !lt_w0[i-1];
                    w1_ge_lo = (i == 0) ? (bank_is_zero ? 1'b1 : !prev_lt_end_i)   : !lt_w1[i-1];
                    w2_ge_lo = (i == 0) ? (bank_is_zero ? 1'b1 : !prev_lt_w2_i)    : !lt_w2[i-1];

                    mw0 = napot_hi_ok && (&((~(w0[4:0] ^ b_addr[i][4:0])) | eff_mask[4:0]));
                    mw1 = napot_hi_ok && (&((~(w1_lo   ^ b_addr[i][4:0])) | eff_mask[4:0]));
                    mw2 = napot_hi_ok && (&((~(w2_lo   ^ b_addr[i][4:0])) | eff_mask[4:0]));

                    case (b_cfg[i][4:3])
                        2'b00: begin
                            m_w0[i]      = 1'b0;
                            m_w1[i]      = 1'b0;
                            m_w2[i]      = 1'b0;
                            ov_span[i]   = 1'b0;
                            cont_span[i] = 1'b0;
                        end
                        2'b01: begin
                            m_w0[i]      = b_torv[i] && w0_ge_lo && lt_w0[i];
                            m_w1[i]      = b_torv[i] && w1_ge_lo && lt_w1[i];
                            m_w2[i]      = b_torv[i] && w2_ge_lo && lt_w2[i];
                            ov_span[i]   = b_torv[i] && lt_w0[i] && w1_ge_lo;
                            cont_span[i] = b_torv[i] && w0_ge_lo && lt_w1[i];
                        end
                        default: begin
                            m_w0[i]      = mw0;
                            m_w1[i]      = mw1;
                            m_w2[i]      = mw2;
                            wrap_s       = (b_k[i] <= 6'd5) && lt_w0[i] && !lt_w1[i];
                            ov_span[i]   = mw0 || mw1 || wrap_s;
                            cont_span[i] = mw0 && mw1;
                        end
                    endcase
                end
            end

            wire [3:0] w0_vec  = is_span ? ov_span : m_w0;
            wire [3:0] oh_w0   = lsb_onehot4(w0_vec);
            wire [3:0] oh_w1   = lsb_onehot4(m_w1);
            wire [3:0] oh_w2   = lsb_onehot4(m_w2);
            wire       w0_cont = is_span ? |(oh_w0 & cont_span) : 1'b1;

            logic       l_w0, l_w1, l_w2;
            logic [2:0] rwx_w0, rwx_w1, rwx_w2;
            always_comb begin
                l_w0 = 1'b0; l_w1 = 1'b0; l_w2 = 1'b0;
                rwx_w0 = 3'd0; rwx_w1 = 3'd0; rwx_w2 = 3'd0;
                for (int i = 0; i < 4; i++) begin
                    l_w0   = l_w0   | (oh_w0[i] & b_cfg[i][5]);
                    l_w1   = l_w1   | (oh_w1[i] & b_cfg[i][5]);
                    l_w2   = l_w2   | (oh_w2[i] & b_cfg[i][5]);
                    rwx_w0 = rwx_w0 | ({3{oh_w0[i]}} & b_cfg[i][2:0]);
                    rwx_w1 = rwx_w1 | ({3{oh_w1[i]}} & b_cfg[i][2:0]);
                    rwx_w2 = rwx_w2 | ({3{oh_w2[i]}} & b_cfg[i][2:0]);
                end
            end

            wire allow_w0 = eval_allow(|w0_vec, w0_cont, l_w0, rwx_w0, req_op_i, req_priv_i);
            wire allow_w1 = eval_allow(|m_w1,   1'b1,    l_w1, rwx_w1, req_op_i, req_priv_i);
            wire allow_w2 = eval_allow(|m_w2,   1'b1,    l_w2, rwx_w2, req_op_i, req_priv_i);

            assign any_ov_o        = |w0_vec;
            assign allow_o         = allow_w0;
            assign last_lt_start_o = lt_w0[3];
            assign last_lt_end_o   = lt_w1[3];
            assign last_lt_w2_o    = lt_w2[3];
            assign tri_ov_o        = {|m_w2, |m_w1, |m_w0};
            assign tri_allow_o     = {allow_w2, allow_w1, allow_w0};
        end
    endgenerate

endmodule

`endif // FURSOY_S1_PMP_CHECK_SV
