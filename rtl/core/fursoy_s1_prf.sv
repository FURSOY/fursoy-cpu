`ifndef FURSOY_S1_PRF_SV
`define FURSOY_S1_PRF_SV

// =============================================================================
// Fursoy Slice-1 64-bit Physical Register File (PRF) Data Storage — S4-M1b
// =============================================================================
// Logical 160 x 64-bit Physical Register File (4W, 7R scalar + 2R vec + 1R probe).
// - Default / 45nm ASIC: unified register array mem_q[PRF_SIZE] (preserves
//   canonical 45nm 500 MHz OpenSTA & fast Verilator simulation).
// - `ifdef FPGA_SYNTH (S4-M1b): 4-write-bank LVT (160 x 2b = 320 FFs) +
//   160b written_q warm-reset mask + 4 replicated 1R1W no-reset distributed RAM
//   banks per read port (`(* ram_style = "distributed" *)`), inferring native
//   UltraScale+ LUTRAM (RAM128X1D/RAM64M) with 0-cycle async read, hardwired
//   p0 == 0, and exact w3 > w2 > w1 > w0 same-cycle bypass.
// Reference: docs/architecture/slice4-v1.md §3.1
// =============================================================================

module fursoy_s1_prf
    import fursoy_s1_pkg::*;
(
    input  logic              clk_i,
    input  logic              rst_i,

    // -------------------------------------------------------------------------
    // 7 Main Scalar Read Ports (Register Fetch Stage: RF)
    // -------------------------------------------------------------------------
    // Port 0 Operand A & B
    input  preg_t             r0_paddr_i,
    output logic [63:0]       r0_data_o,

    input  preg_t             r1_paddr_i,
    output logic [63:0]       r1_data_o,

    // Port 1 Operand A & B
    input  preg_t             r2_paddr_i,
    output logic [63:0]       r2_data_o,

    input  preg_t             r3_paddr_i,
    output logic [63:0]       r3_data_o,

    // Port 2 Base Address (R4) & Store Data (R5)
    input  preg_t             r4_paddr_i,
    output logic [63:0]       r4_data_o,

    input  preg_t             r5_paddr_i,
    output logic [63:0]       r5_data_o,

    // Port 3 Base Address (R6 — Milestone 7 Phase A)
    input  preg_t             r6_paddr_i,
    output logic [63:0]       r6_data_o,

    // -------------------------------------------------------------------------
    // 4 Writeback Ports (Validated Writeback Stage: WB)
    // -------------------------------------------------------------------------
    // Port 0 Result Writeback
    input  logic              w0_valid_i,
    input  logic              w0_comp_ack_i,
    input  preg_t             w0_paddr_i,
    input  logic [63:0]       w0_data_i,

    // Port 1 Result Writeback
    input  logic              w1_valid_i,
    input  logic              w1_comp_ack_i,
    input  preg_t             w1_paddr_i,
    input  logic [63:0]       w1_data_i,

    // Port 2 Load Result Writeback (Section 1.2, Section 3.2)
    input  logic              w2_valid_i,
    input  logic              w2_comp_ack_i,
    input  logic              w2_comp_exception_i,
    input  preg_t             w2_paddr_i,
    input  logic [63:0]       w2_data_i,

    // Port 3 Load Result Writeback (Milestone 7 Phase A)
    input  logic              w3_valid_i,
    input  logic              w3_comp_ack_i,
    input  logic              w3_comp_exception_i,
    input  preg_t             w3_paddr_i,
    input  logic [63:0]       w3_data_i,

    // Testbench / Diagnostics Read Probe Port & Vector Scalar Read Ports
    input  preg_t             probe_paddr_i,
    output logic [63:0]       probe_pdata_o,
    input  preg_t             r7_paddr_i,
    output logic [63:0]       r7_data_o,
    input  preg_t             r8_paddr_i,
    output logic [63:0]       r8_data_o
);

    // Gated Write Enables: Strictly lifetime-gated by M1 comp_ack.
    // Faulting loads (w2_comp_exception_i / w3_comp_exception_i == 1) MUST NOT write PRF data.
    wire w0_we = w0_valid_i && w0_comp_ack_i && (w0_paddr_i != preg_t'(0)) && (w0_paddr_i < PRF_SIZE[PRF_IDX_W-1:0]);
    wire w1_we = w1_valid_i && w1_comp_ack_i && (w1_paddr_i != preg_t'(0)) && (w1_paddr_i < PRF_SIZE[PRF_IDX_W-1:0]);
    wire w2_we = w2_valid_i && w2_comp_ack_i && !w2_comp_exception_i && (w2_paddr_i != preg_t'(0)) && (w2_paddr_i < PRF_SIZE[PRF_IDX_W-1:0]);
    wire w3_we = w3_valid_i && w3_comp_ack_i && !w3_comp_exception_i && (w3_paddr_i != preg_t'(0)) && (w3_paddr_i < PRF_SIZE[PRF_IDX_W-1:0]);

`ifdef FPGA_SYNTH
    // =========================================================================
    // FPGA UltraScale+ Path: 4-Write-Bank LVT (320 FFs) + Warm-Reset Valid Mask
    // (160 FFs) + Replicated 1R1W No-Reset Distributed RAM (RAM128X1D/RAM64M)
    // =========================================================================
    // Unused read ports (r7, r8 when RVV_EN=0; probe when tied 0) constant-fold
    // to 0 LUTs during Vivado synthesis.
    logic [1:0]          lvt_q [PRF_SIZE];
    logic [PRF_SIZE-1:0] written_q;

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            written_q <= '0;
            /* verilator lint_off BLKSEQ */
            for (int unsigned i = 0; i < PRF_SIZE; i++) begin
                lvt_q[i] = 2'd0;
            end
            /* verilator lint_on BLKSEQ */
        end else begin
            // Exact WAW priority order: w3 > w2 > w1 > w0 (matching ASIC array)
            if (w0_we) begin
                lvt_q[w0_paddr_i]     <= 2'd0;
                written_q[w0_paddr_i] <= 1'b1;
            end
            if (w1_we) begin
                lvt_q[w1_paddr_i]     <= 2'd1;
                written_q[w1_paddr_i] <= 1'b1;
            end
            if (w2_we) begin
                lvt_q[w2_paddr_i]     <= 2'd2;
                written_q[w2_paddr_i] <= 1'b1;
            end
            if (w3_we) begin
                lvt_q[w3_paddr_i]     <= 2'd3;
                written_q[w3_paddr_i] <= 1'b1;
            end
            written_q[0] <= 1'b0;
        end
    end

    localparam int unsigned NUM_RPORTS = 10;
    preg_t       rp_addr [NUM_RPORTS];
    logic [63:0] rp_data [NUM_RPORTS];

    assign rp_addr[0] = r0_paddr_i;
    assign rp_addr[1] = r1_paddr_i;
    assign rp_addr[2] = r2_paddr_i;
    assign rp_addr[3] = r3_paddr_i;
    assign rp_addr[4] = r4_paddr_i;
    assign rp_addr[5] = r5_paddr_i;
    assign rp_addr[6] = r6_paddr_i;
    assign rp_addr[7] = r7_paddr_i;
    assign rp_addr[8] = r8_paddr_i;
    assign rp_addr[9] = probe_paddr_i;

    assign r0_data_o     = rp_data[0];
    assign r1_data_o     = rp_data[1];
    assign r2_data_o     = rp_data[2];
    assign r3_data_o     = rp_data[3];
    assign r4_data_o     = rp_data[4];
    assign r5_data_o     = rp_data[5];
    assign r6_data_o     = rp_data[6];
    assign r7_data_o     = rp_data[7];
    assign r8_data_o     = rp_data[8];
    assign probe_pdata_o = rp_data[9];

    for (genvar rp = 0; rp < NUM_RPORTS; rp++) begin : gen_lvt_rp
        // 4 independent 1R1W no-reset distributed RAM banks (one per write port)
        (* ram_style = "distributed" *) logic [63:0] bank0_q [PRF_SIZE];
        (* ram_style = "distributed" *) logic [63:0] bank1_q [PRF_SIZE];
        (* ram_style = "distributed" *) logic [63:0] bank2_q [PRF_SIZE];
        (* ram_style = "distributed" *) logic [63:0] bank3_q [PRF_SIZE];

        always_ff @(posedge clk_i) begin
            if (w0_we) bank0_q[w0_paddr_i] <= w0_data_i;
        end
        always_ff @(posedge clk_i) begin
            if (w1_we) bank1_q[w1_paddr_i] <= w1_data_i;
        end
        always_ff @(posedge clk_i) begin
            if (w2_we) bank2_q[w2_paddr_i] <= w2_data_i;
        end
        always_ff @(posedge clk_i) begin
            if (w3_we) bank3_q[w3_paddr_i] <= w3_data_i;
        end

        wire [63:0] b0_rd = bank0_q[rp_addr[rp]];
        wire [63:0] b1_rd = bank1_q[rp_addr[rp]];
        wire [63:0] b2_rd = bank2_q[rp_addr[rp]];
        wire [63:0] b3_rd = bank3_q[rp_addr[rp]];
        wire [1:0]  sel   = lvt_q[rp_addr[rp]];
        wire        is_wr = written_q[rp_addr[rp]];

        logic [63:0] bank_mux;
        always_comb begin
            case (sel)
                2'd0:    bank_mux = b0_rd;
                2'd1:    bank_mux = b1_rd;
                2'd2:    bank_mux = b2_rd;
                default: bank_mux = b3_rd;
            endcase

            if (rp_addr[rp] == preg_t'(0)) begin
                rp_data[rp] = 64'd0;
            end else if (w3_we && (w3_paddr_i == rp_addr[rp])) begin
                rp_data[rp] = w3_data_i;
            end else if (w2_we && (w2_paddr_i == rp_addr[rp])) begin
                rp_data[rp] = w2_data_i;
            end else if (w1_we && (w1_paddr_i == rp_addr[rp])) begin
                rp_data[rp] = w1_data_i;
            end else if (w0_we && (w0_paddr_i == rp_addr[rp])) begin
                rp_data[rp] = w0_data_i;
            end else if (!is_wr) begin
                rp_data[rp] = 64'd0;
            end else begin
                rp_data[rp] = bank_mux;
            end
        end
    end
`else
    // =========================================================================
    // Default / 45nm ASIC Storage Array (160 x 64-bit)
    // =========================================================================
    logic [63:0] mem_q [PRF_SIZE];

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            /* verilator lint_off BLKSEQ */
            for (int unsigned i = 0; i < PRF_SIZE; i++) begin
                mem_q[i] = 64'd0;
            end
            /* verilator lint_on BLKSEQ */
        end else begin
            if (w0_we) mem_q[w0_paddr_i] <= w0_data_i;
            if (w1_we) mem_q[w1_paddr_i] <= w1_data_i;
            if (w2_we) mem_q[w2_paddr_i] <= w2_data_i;
            if (w3_we) mem_q[w3_paddr_i] <= w3_data_i;
            mem_q[0] <= 64'd0;
        end
    end

    function automatic logic [63:0] read_prf(
        input preg_t       raddr,
        input logic        we0,
        input preg_t       waddr0,
        input logic [63:0] wdata0,
        input logic        we1,
        input preg_t       waddr1,
        input logic [63:0] wdata1,
        input logic        we2,
        input preg_t       waddr2,
        input logic [63:0] wdata2,
        input logic        we3,
        input preg_t       waddr3,
        input logic [63:0] wdata3
    );
        if (raddr == preg_t'(0)) begin
            return 64'd0;
        end else if (we3 && (waddr3 == raddr)) begin
            return wdata3;
        end else if (we2 && (waddr2 == raddr)) begin
            return wdata2;
        end else if (we1 && (waddr1 == raddr)) begin
            return wdata1;
        end else if (we0 && (waddr0 == raddr)) begin
            return wdata0;
        end else begin
            return mem_q[raddr];
        end
    endfunction

    assign r0_data_o     = read_prf(r0_paddr_i,    w0_we, w0_paddr_i, w0_data_i, w1_we, w1_paddr_i, w1_data_i, w2_we, w2_paddr_i, w2_data_i, w3_we, w3_paddr_i, w3_data_i);
    assign r1_data_o     = read_prf(r1_paddr_i,    w0_we, w0_paddr_i, w0_data_i, w1_we, w1_paddr_i, w1_data_i, w2_we, w2_paddr_i, w2_data_i, w3_we, w3_paddr_i, w3_data_i);
    assign r2_data_o     = read_prf(r2_paddr_i,    w0_we, w0_paddr_i, w0_data_i, w1_we, w1_paddr_i, w1_data_i, w2_we, w2_paddr_i, w2_data_i, w3_we, w3_paddr_i, w3_data_i);
    assign r3_data_o     = read_prf(r3_paddr_i,    w0_we, w0_paddr_i, w0_data_i, w1_we, w1_paddr_i, w1_data_i, w2_we, w2_paddr_i, w2_data_i, w3_we, w3_paddr_i, w3_data_i);
    assign r4_data_o     = read_prf(r4_paddr_i,    w0_we, w0_paddr_i, w0_data_i, w1_we, w1_paddr_i, w1_data_i, w2_we, w2_paddr_i, w2_data_i, w3_we, w3_paddr_i, w3_data_i);
    assign r5_data_o     = read_prf(r5_paddr_i,    w0_we, w0_paddr_i, w0_data_i, w1_we, w1_paddr_i, w1_data_i, w2_we, w2_paddr_i, w2_data_i, w3_we, w3_paddr_i, w3_data_i);
    assign r6_data_o     = read_prf(r6_paddr_i,    w0_we, w0_paddr_i, w0_data_i, w1_we, w1_paddr_i, w1_data_i, w2_we, w2_paddr_i, w2_data_i, w3_we, w3_paddr_i, w3_data_i);
    assign r7_data_o     = read_prf(r7_paddr_i,    w0_we, w0_paddr_i, w0_data_i, w1_we, w1_paddr_i, w1_data_i, w2_we, w2_paddr_i, w2_data_i, w3_we, w3_paddr_i, w3_data_i);
    assign r8_data_o     = read_prf(r8_paddr_i,    w0_we, w0_paddr_i, w0_data_i, w1_we, w1_paddr_i, w1_data_i, w2_we, w2_paddr_i, w2_data_i, w3_we, w3_paddr_i, w3_data_i);
    assign probe_pdata_o = read_prf(probe_paddr_i, w0_we, w0_paddr_i, w0_data_i, w1_we, w1_paddr_i, w1_data_i, w2_we, w2_paddr_i, w2_data_i, w3_we, w3_paddr_i, w3_data_i);
`endif

    // -------------------------------------------------------------------------
    // Simulation Assertions
    // -------------------------------------------------------------------------
`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
        if (!rst_i) begin
`ifndef FPGA_SYNTH
            if (mem_q[0] != 64'd0) begin
                $fatal(1, "[PRF ASSERTION FAILED] mem_q[0] != 0! (%016h)", mem_q[0]);
            end
`endif
            if (r0_paddr_i == preg_t'(0) && r0_data_o != 64'd0) $fatal(1, "[PRF ASSERTION FAILED] r0 p0 != 0");
            if (r1_paddr_i == preg_t'(0) && r1_data_o != 64'd0) $fatal(1, "[PRF ASSERTION FAILED] r1 p0 != 0");
            if (r2_paddr_i == preg_t'(0) && r2_data_o != 64'd0) $fatal(1, "[PRF ASSERTION FAILED] r2 p0 != 0");
            if (r3_paddr_i == preg_t'(0) && r3_data_o != 64'd0) $fatal(1, "[PRF ASSERTION FAILED] r3 p0 != 0");
            if (r4_paddr_i == preg_t'(0) && r4_data_o != 64'd0) $fatal(1, "[PRF ASSERTION FAILED] r4 p0 != 0");
            if (r5_paddr_i == preg_t'(0) && r5_data_o != 64'd0) $fatal(1, "[PRF ASSERTION FAILED] r5 p0 != 0");
            if (r6_paddr_i == preg_t'(0) && r6_data_o != 64'd0) $fatal(1, "[PRF ASSERTION FAILED] r6 p0 != 0");

            if (w0_valid_i && !w0_comp_ack_i && w0_we) $fatal(1, "[PRF ASSERTION FAILED] Stale w0_we!");
            if (w1_valid_i && !w1_comp_ack_i && w1_we) $fatal(1, "[PRF ASSERTION FAILED] Stale w1_we!");
            if (w2_valid_i && !w2_comp_ack_i && w2_we) $fatal(1, "[PRF ASSERTION FAILED] Stale w2_we!");
            if (w3_valid_i && !w3_comp_ack_i && w3_we) $fatal(1, "[PRF ASSERTION FAILED] Stale w3_we!");

            if (w2_valid_i && w2_comp_exception_i && w2_we) $fatal(1, "[PRF ASSERTION FAILED] Faulting w2_we!");
            if (w3_valid_i && w3_comp_exception_i && w3_we) $fatal(1, "[PRF ASSERTION FAILED] Faulting w3_we!");
        end
    end
`endif

endmodule

`endif // FURSOY_S1_PRF_SV
