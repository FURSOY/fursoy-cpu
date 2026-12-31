`ifndef FURSOY_S1_PMP_SV
`define FURSOY_S1_PMP_SV

// =============================================================================
// Fursoy Slice-3B 16-Entry Pre-Decoded PMP CSR Register File (S3B-M2a, I5)
// =============================================================================
// Reference: docs/architecture/slice3-v1.md §2 (Invariant I5), §4.2
//            docs/architecture/pmp-v1.md
//
// Features:
// - RV64 16-entry PMP (G=0, 4-byte granularity, 56-bit PA):
//     * pmpcfg0 (0x3a0): entries 0..7; pmpcfg2 (0x3a2): entries 8..15
//     * pmpcfg1 (0x3a1) / pmpcfg3 (0x3a3): unimplemented -> illegal instruction
//     * pmpaddr0..15 (0x3b0..0x3bf): 54-bit word address [53:0], [63:54] WARL 0
// - Empirical Sail v0.16 WARL match ("PMP_ClearPermissions"):
//     * Reserved bits [6:5] hardwired 0; R=0, W=1 clears {X, W, R} -> 3'b000.
// - Lock semantics:
//     * L=1 locks pmpcfg[i] and pmpaddr[i] until hardware reset.
//     * If entry i+1 has L=1 and A=TOR (2'b01), pmpaddr[i] is also locked.
// - Write-side pre-decoding (Invariant I5):
//     * Pre-computes & registers 6-bit napot_k_q[i] = min(54, ctz(~addr)+1)
//       on pmpaddr writes via ONE shared encoder (zero per-fetch mask calc).
//     * Pre-computes & registers tor_valid_q[i] = ((i==0 ? 0 : addr[i-1]) < addr[i]).
//     * Exports bank_active[3:0] so 4-bank checkers complete in 1 cycle whenever
//       entries 4..15 are OFF or a lower bank matches.
// =============================================================================

`include "fursoy_s1_pkg.sv"

module fursoy_s1_pmp
    import fursoy_s1_pkg::*;
(
    input  logic        clk_i,
    input  logic        rst_i,

    // CSR Read Port (Port 0 EX0)
    input  logic [11:0] csr_raddr_i,
    output logic        csr_hit_o,
    output logic [63:0] csr_rdata_o,

    // CSR Write Port (Committed at ROB Head)
    input  logic        csr_we_i,
    input  logic [11:0] csr_waddr_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0] csr_wdata_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // Pre-Decoded Registered PMP Broadcast Bus + [P1-1] Registered Sub-4KiB Guard
    output pmp_bus_t    pmp_bus_o,
    output logic        any_sub4k_o
);

    // Compact packed configuration per entry: {L(5), A[1:0](4:3), X(2), W(1), R(0)}
    logic [5:0]  pmp_cfg_q             [0:15];
    logic [53:0] pmp_addr_q            [0:15];
    logic [5:0]  pmp_napot_k_q         [0:15]; // 1..54 (number of masked LSBs in 4B word space)
    logic [15:0] pmp_tor_valid_q;
    logic [15:0] pmp_addr_unaligned4k_q;       // pmp_addr_q[i][9:0] != 10'd0 (PA[11:2] != 0)
    logic [15:0] pmp_napot_sub4k_q;            // pmp_napot_k_q[i] < 6'd10 (NAPOT size < 4 KiB)
    logic        any_sub4k_q;

    assign any_sub4k_o = any_sub4k_q;

    genvar g, b;
    generate
        for (g = 0; g < 16; g++) begin : gen_bus_pack
            assign pmp_bus_o.cfg[g]     = pmp_cfg_q[g];
            assign pmp_bus_o.addr[g]    = pmp_addr_q[g];
            assign pmp_bus_o.napot_k[g] = (pmp_cfg_q[g][4:3] == 2'b11) ? pmp_napot_k_q[g] : 6'd0;
        end
        for (b = 0; b < 4; b++) begin : gen_bank_active
            assign pmp_bus_o.bank_active[b] =
                (pmp_cfg_q[b*4 + 0][4:3] != 2'b00) ||
                (pmp_cfg_q[b*4 + 1][4:3] != 2'b00) ||
                (pmp_cfg_q[b*4 + 2][4:3] != 2'b00) ||
                (pmp_cfg_q[b*4 + 3][4:3] != 2'b00);
        end
    endgenerate
    assign pmp_bus_o.tor_valid = pmp_tor_valid_q;

    // Shared Write-Side Pre-Decoder: min(54, ctz(~addr) + 1) -> exact for all k=0..54
    function automatic logic [5:0] encode_napot_k(input logic [53:0] a);
        logic [5:0] k;
        logic       found;
        k     = 6'd54;
        found = 1'b0;
        for (int i = 0; i < 54; i++) begin
            if (!found && !a[i]) begin
                k     = (i == 53) ? 6'd54 : (i[5:0] + 6'd1);
                found = 1'b1;
            end
        end
        return k;
    endfunction

    // Helper: expand 6-bit stored cfg to architectural 8-bit pmpcfg byte
    function automatic logic [7:0] expand_cfg8(input logic [5:0] c6);
        return {c6[5], 2'b00, c6[4:0]};
    endfunction

    // Helper: sanitize incoming 8-bit pmpcfg byte per RISC-V & Sail PMP_ClearPermissions
    function automatic logic [5:0] sanitize_cfg6(input logic raw_l, input logic [4:0] raw_arwx);
        logic [2:0] eff_rwx;
        eff_rwx = (raw_arwx[1] && !raw_arwx[0]) ? 3'b000 : raw_arwx[2:0];
        return {raw_l, raw_arwx[4:3], eff_rwx};
    endfunction

    // -------------------------------------------------------------------------
    // Combinational CSR Read Decode (constant-indexed 16:1 mux)
    // -------------------------------------------------------------------------
    wire rd_is_cfg0        = (csr_raddr_i == 12'h3a0);
    wire rd_is_cfg2        = (csr_raddr_i == 12'h3a2);
    wire rd_is_addr        = (csr_raddr_i[11:4] == 8'h3b);
    wire rd_is_cfg_hi_even = (csr_raddr_i[11:4] == 8'h3a) && !csr_raddr_i[0] && (csr_raddr_i[3:1] >= 3'd2);
    wire rd_is_addr_hi     = (csr_raddr_i[11:4] == 8'h3c) || (csr_raddr_i[11:4] == 8'h3d) || (csr_raddr_i[11:4] == 8'h3e);

    assign csr_hit_o = rd_is_cfg0 || rd_is_cfg2 || rd_is_addr || rd_is_cfg_hi_even || rd_is_addr_hi;

    logic [53:0] rd_addr_val;
    always_comb begin
        rd_addr_val = 54'd0;
        for (int i = 0; i < 16; i++) begin
            if (csr_raddr_i[3:0] == i[3:0]) begin
                rd_addr_val = pmp_addr_q[i];
            end
        end

        if (rd_is_cfg0) begin
            csr_rdata_o = {
                expand_cfg8(pmp_cfg_q[7]), expand_cfg8(pmp_cfg_q[6]),
                expand_cfg8(pmp_cfg_q[5]), expand_cfg8(pmp_cfg_q[4]),
                expand_cfg8(pmp_cfg_q[3]), expand_cfg8(pmp_cfg_q[2]),
                expand_cfg8(pmp_cfg_q[1]), expand_cfg8(pmp_cfg_q[0])
            };
        end else if (rd_is_cfg2) begin
            csr_rdata_o = {
                expand_cfg8(pmp_cfg_q[15]), expand_cfg8(pmp_cfg_q[14]),
                expand_cfg8(pmp_cfg_q[13]), expand_cfg8(pmp_cfg_q[12]),
                expand_cfg8(pmp_cfg_q[11]), expand_cfg8(pmp_cfg_q[10]),
                expand_cfg8(pmp_cfg_q[9]),  expand_cfg8(pmp_cfg_q[8])
            };
        end else if (rd_is_addr) begin
            csr_rdata_o = {10'd0, rd_addr_val};
        end else begin
            csr_rdata_o = 64'd0;
        end
    end

    // -------------------------------------------------------------------------
    // Shared Write-Side Pre-Decoder (1x 54b priority encoder + 2x 54b < comps)
    // -------------------------------------------------------------------------
    wire       wr_is_cfg0 = csr_we_i && (csr_waddr_i == 12'h3a0);
    wire       wr_is_cfg2 = csr_we_i && (csr_waddr_i == 12'h3a2);
    wire       wr_is_addr = csr_we_i && (csr_waddr_i[11:4] == 8'h3b);
    wire [3:0] wr_idx     = csr_waddr_i[3:0];

    logic [15:0] entry_locked;
    logic [15:0] addr_locked;
    logic [15:0] wr_addr_en;
    always_comb begin
        for (int i = 0; i < 16; i++) begin
            entry_locked[i] = pmp_cfg_q[i][5];
            if (i < 15) begin
                addr_locked[i] = pmp_cfg_q[i][5] ||
                                 (pmp_cfg_q[i+1][5] && (pmp_cfg_q[i+1][4:3] == 2'b01));
            end else begin
                addr_locked[i] = pmp_cfg_q[i][5];
            end
            wr_addr_en[i] = wr_is_addr && (wr_idx == i[3:0]) && !addr_locked[i];
        end
    end

    wire [53:0] wr_addr_new = csr_wdata_i[53:0];
    wire [5:0]  wr_napot_k  = encode_napot_k(wr_addr_new);

    logic [53:0] prev_addr_val;
    logic [53:0] next_addr_val;
    always_comb begin
        prev_addr_val = 54'd0;
        next_addr_val = 54'd0;
        for (int i = 0; i < 16; i++) begin
            if (i > 0 && (wr_idx == i[3:0])) begin
                prev_addr_val = pmp_addr_q[i - 1];
            end
            if (i < 15 && (wr_idx == i[3:0])) begin
                next_addr_val = pmp_addr_q[i + 1];
            end
        end
    end

    wire wr_tor_valid_self = (wr_idx == 4'd0) ? (wr_addr_new != 54'd0) : (prev_addr_val < wr_addr_new);
    wire wr_tor_valid_next = (wr_idx < 4'd15) && (wr_addr_new < next_addr_val);
    wire wr_addr_unal4k    = (wr_addr_new[9:0] != 10'd0);
    wire wr_napot_sub4k    = (wr_napot_k < 6'd10); // k=10 -> 2^10*4B = 4 KiB; k<=9 -> <= 2 KiB

    // [P1-1] Next-state sub-4KiB PMP detection (evaluated strictly on PMP CSR write):
    //   - A == NA4 (2'b10): 4B < 4 KiB
    //   - A == NAPOT (2'b11): napot_k < 10 (size <= 2 KiB < 4 KiB)
    //   - A == TOR (2'b01): upper addr[i][9:0] != 0 OR (i>0 && lower addr[i-1][9:0] != 0)
    logic [15:0] next_unal4k;
    logic [15:0] next_napot_sub4k;
    logic [1:0]  next_a [0:15];
    logic [15:0] next_entry_sub4k;
    always_comb begin
        for (int i = 0; i < 16; i++) begin
            next_unal4k[i]      = wr_addr_en[i] ? wr_addr_unal4k : pmp_addr_unaligned4k_q[i];
            next_napot_sub4k[i] = wr_addr_en[i] ? wr_napot_sub4k : pmp_napot_sub4k_q[i];
            if (i < 8) begin
                next_a[i] = (wr_is_cfg0 && !entry_locked[i]) ? csr_wdata_i[i*8 + 3 +: 2] : pmp_cfg_q[i][4:3];
            end else begin
                next_a[i] = (wr_is_cfg2 && !entry_locked[i]) ? csr_wdata_i[(i-8)*8 + 3 +: 2] : pmp_cfg_q[i][4:3];
            end
        end
        for (int i = 0; i < 16; i++) begin
            case (next_a[i])
                2'b01:   next_entry_sub4k[i] = next_unal4k[i] || ((i > 0) && next_unal4k[i - 1]);
                2'b10:   next_entry_sub4k[i] = 1'b1;
                2'b11:   next_entry_sub4k[i] = next_napot_sub4k[i];
                default: next_entry_sub4k[i] = 1'b0;
            endcase
        end
    end
    wire any_sub4k_next = |next_entry_sub4k;

    // -------------------------------------------------------------------------
    // Sequential State Update (constant-indexed per-entry clock enables)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            for (int i = 0; i < 16; i++) begin
                pmp_cfg_q[i]              <= 6'd0;
                pmp_addr_q[i]             <= 54'd0;
                pmp_napot_k_q[i]          <= 6'd1; // Pre-decoded for addr==0: 1 masked LSB (8B NAPOT)
                pmp_tor_valid_q[i]        <= 1'b0;
                pmp_addr_unaligned4k_q[i] <= 1'b0;
                pmp_napot_sub4k_q[i]      <= 1'b1;
            end
            any_sub4k_q <= 1'b0;
        end else begin
            for (int i = 0; i < 16; i++) begin
                if (i < 8) begin
                    if (wr_is_cfg0 && !entry_locked[i]) begin
                        pmp_cfg_q[i] <= sanitize_cfg6(csr_wdata_i[i*8 + 7], csr_wdata_i[i*8 +: 5]);
                    end
                end else begin
                    if (wr_is_cfg2 && !entry_locked[i]) begin
                        pmp_cfg_q[i] <= sanitize_cfg6(csr_wdata_i[(i-8)*8 + 7], csr_wdata_i[(i-8)*8 +: 5]);
                    end
                end

                if (wr_addr_en[i]) begin
                    pmp_addr_q[i]             <= wr_addr_new;
                    pmp_napot_k_q[i]          <= wr_napot_k;
                    pmp_tor_valid_q[i]        <= wr_tor_valid_self;
                    pmp_addr_unaligned4k_q[i] <= wr_addr_unal4k;
                    pmp_napot_sub4k_q[i]      <= wr_napot_sub4k;
                end else if (i > 0 && wr_addr_en[i - 1]) begin
                    pmp_tor_valid_q[i] <= wr_tor_valid_next;
                end
            end
            if (wr_is_cfg0 || wr_is_cfg2 || wr_is_addr) begin
                any_sub4k_q <= any_sub4k_next;
            end
        end
    end

`ifndef SYNTHESIS
    // Lock & Pre-Decode Consistency Invariants
    logic [5:0]  prev_cfg_q  [0:15];
    logic [53:0] prev_addr_q [0:15];
    logic        prev_rst_q;

    always_ff @(posedge clk_i) begin
        prev_rst_q <= rst_i;
        for (int i = 0; i < 16; i++) begin
            prev_cfg_q[i]  <= pmp_cfg_q[i];
            prev_addr_q[i] <= pmp_addr_q[i];
        end

        if (!rst_i && !prev_rst_q) begin
            for (int i = 0; i < 16; i++) begin
                if (prev_cfg_q[i][5] && (pmp_cfg_q[i] != prev_cfg_q[i])) begin
                    $fatal(1, "[PMP ASSERTION FAILED] Locked pmpcfg[%0d] mutated: %h -> %h", i, prev_cfg_q[i], pmp_cfg_q[i]);
                end
                if (prev_cfg_q[i][5] && (pmp_addr_q[i] != prev_addr_q[i])) begin
                    $fatal(1, "[PMP ASSERTION FAILED] Locked pmpaddr[%0d] mutated: %h -> %h", i, prev_addr_q[i], pmp_addr_q[i]);
                end
                if ((i < 15) && prev_cfg_q[i+1][5] && (prev_cfg_q[i+1][4:3] == 2'b01) && (pmp_addr_q[i] != prev_addr_q[i])) begin
                    $fatal(1, "[PMP ASSERTION FAILED] TOR-predecessor-locked pmpaddr[%0d] mutated!", i);
                end
                if (!pmp_cfg_q[i][0] && pmp_cfg_q[i][1]) begin
                    $fatal(1, "[PMP ASSERTION FAILED] Reserved R=0,W=1 stored in pmpcfg[%0d]!", i);
                end
                if (pmp_napot_k_q[i] !== encode_napot_k(pmp_addr_q[i])) begin
                    $fatal(1, "[PMP ASSERTION FAILED] Pre-decoded napot_k[%0d] mismatch!", i);
                end
                if (pmp_tor_valid_q[i] !== ((i == 0) ? (pmp_addr_q[0] != 54'd0) : (pmp_addr_q[i-1] < pmp_addr_q[i]))) begin
                    $fatal(1, "[PMP ASSERTION FAILED] Pre-decoded tor_valid[%0d] mismatch!", i);
                end
            end
            begin
                logic ref_sub4k;
                ref_sub4k = 1'b0;
                for (int i = 0; i < 16; i++) begin
                    case (pmp_cfg_q[i][4:3])
                        2'b01:   ref_sub4k |= (pmp_addr_q[i][9:0] != 10'd0) || ((i > 0) && (pmp_addr_q[i-1][9:0] != 10'd0));
                        2'b10:   ref_sub4k |= 1'b1;
                        2'b11:   ref_sub4k |= (encode_napot_k(pmp_addr_q[i]) < 6'd10);
                        default: ;
                    endcase
                end
                if (any_sub4k_q !== ref_sub4k) begin
                    $fatal(1, "[PMP ASSERTION FAILED] Registered any_sub4k_q=%0b != ref=%0b!", any_sub4k_q, ref_sub4k);
                end
            end
        end
    end
`endif

endmodule

`endif // FURSOY_S1_PMP_SV
