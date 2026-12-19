`ifndef FURSOY_FPGA_ASYNC_FIFO_SV
`define FURSOY_FPGA_ASYNC_FIFO_SV

// =============================================================================
// Fursoy Slice-3.5 Dual-Clock Gray-Coded Asynchronous FIFO (FWFT)
// =============================================================================
// - Pure synthesizable SystemVerilog CDC FIFO with 2-FF Gray-code pointer
//   synchronizers, supporting both BRAM ("block") and LUTRAM ("distributed").
// - First-Word Fall-Through (FWFT) read interface via an explicit 1-entry
//   registered output prefetch stage so BRAM inference works cleanly with
//   1-cycle synchronous read latency and zero combinational RAM read paths.
// - Zero behavioral *, /, or % operators; Verilator -Wall --assert clean.
// =============================================================================

module fursoy_fpga_async_fifo #(
    parameter int unsigned DATA_W    = 64,
    parameter int unsigned ADDR_W    = 4,   // Depth = 2**ADDR_W (min 2)
    parameter bit          USE_BRAM  = 1'b0 // 1 = block RAM, 0 = distributed RAM
) (
    // Write clock domain
    input  logic              wr_clk_i,
    input  logic              wr_rst_i,
    input  logic              wr_valid_i,
    output logic              wr_ready_o,
    input  logic [DATA_W-1:0] wr_data_i,
    output logic              wr_empty_o,

    // Read clock domain
    input  logic              rd_clk_i,
    input  logic              rd_rst_i,
    output logic              rd_valid_o,
    input  logic              rd_ready_i,
    output logic [DATA_W-1:0] rd_data_o,
    output logic              rd_empty_o,
    output logic [ADDR_W:0]   rd_count_o
);
    localparam int unsigned DEPTH = (1 << ADDR_W);

    function automatic logic [ADDR_W:0] bin2gray(input logic [ADDR_W:0] b);
        return b ^ (b >> 1);
    endfunction

    function automatic logic [ADDR_W:0] gray2bin(input logic [ADDR_W:0] g);
        logic [ADDR_W:0] b;
        b[ADDR_W] = g[ADDR_W];
        for (int i = ADDR_W - 1; i >= 0; i--) begin
            b[i] = b[i + 1] ^ g[i];
        end
        return b;
    endfunction

    // Dual-clock SDP memory
    logic [DATA_W-1:0] mem_rd_data;
    logic              mem_wr_en;
    logic [ADDR_W-1:0] mem_wr_addr;
    logic              mem_rd_en;
    logic [ADDR_W-1:0] mem_rd_addr;

    generate
        if (USE_BRAM) begin : gen_bram
            (* ram_style = "block" *) logic [DATA_W-1:0] mem [0:DEPTH-1];
            logic [DATA_W-1:0] rdata_q;
            always_ff @(posedge wr_clk_i) begin
                if (mem_wr_en) mem[mem_wr_addr] <= wr_data_i;
            end
            always_ff @(posedge rd_clk_i) begin
                if (mem_rd_en) rdata_q <= mem[mem_rd_addr];
            end
            assign mem_rd_data = rdata_q;
        end else begin : gen_dist
            (* ram_style = "distributed" *) logic [DATA_W-1:0] mem [0:DEPTH-1];
            logic [DATA_W-1:0] rdata_q;
            always_ff @(posedge wr_clk_i) begin
                if (mem_wr_en) mem[mem_wr_addr] <= wr_data_i;
            end
            always_ff @(posedge rd_clk_i) begin
                if (mem_rd_en) rdata_q <= mem[mem_rd_addr];
            end
            assign mem_rd_data = rdata_q;
        end
    endgenerate

    // =========================================================================
    // Write Domain
    // =========================================================================
    logic [ADDR_W:0] wr_bin_q, wr_gray_q;
    (* ASYNC_REG = "TRUE" *) logic [ADDR_W:0] rd_gray_sync1_q, rd_gray_sync2_q;

    wire [ADDR_W:0] wr_bin_next  = wr_bin_q + {{ADDR_W{1'b0}}, 1'b1};
    wire [ADDR_W:0] wr_gray_next = bin2gray(wr_bin_next);

    // Full when Gray pointer wraps with top 2 bits inverted
    wire wr_full = (wr_gray_q == {~rd_gray_sync2_q[ADDR_W:ADDR_W-1], rd_gray_sync2_q[ADDR_W-2:0]});
    assign wr_ready_o  = !wr_full;
    assign mem_wr_en   = wr_valid_i && !wr_full;
    assign mem_wr_addr = wr_bin_q[ADDR_W-1:0];
    assign wr_empty_o  = (wr_gray_q == rd_gray_sync2_q);

    always_ff @(posedge wr_clk_i) begin
        if (wr_rst_i) begin
            wr_bin_q        <= '0;
            wr_gray_q       <= '0;
            rd_gray_sync1_q <= '0;
            rd_gray_sync2_q <= '0;
        end else begin
            rd_gray_sync1_q <= rd_gray_q;
            rd_gray_sync2_q <= rd_gray_sync1_q;
            if (mem_wr_en) begin
                wr_bin_q  <= wr_bin_next;
                wr_gray_q <= wr_gray_next;
            end
        end
    end

    // =========================================================================
    // Read Domain (1-cycle BRAM read -> 1-entry FWFT output register)
    // =========================================================================
    logic [ADDR_W:0] rd_bin_q, rd_gray_q;
    (* ASYNC_REG = "TRUE" *) logic [ADDR_W:0] wr_gray_sync1_q, wr_gray_sync2_q;
    logic            out_valid_q;

    wire [ADDR_W:0] wr_bin_in_rd = gray2bin(wr_gray_sync2_q);
    wire            ram_empty    = (rd_gray_q == wr_gray_sync2_q);
    wire            can_prefetch = !ram_empty && (!out_valid_q || rd_ready_i);

    assign mem_rd_en   = can_prefetch;
    assign mem_rd_addr = rd_bin_q[ADDR_W-1:0];

    wire [ADDR_W:0] rd_bin_next  = rd_bin_q + {{ADDR_W{1'b0}}, 1'b1};
    wire [ADDR_W:0] rd_gray_next = bin2gray(rd_bin_next);

    always_ff @(posedge rd_clk_i) begin
        if (rd_rst_i) begin
            rd_bin_q        <= '0;
            rd_gray_q       <= '0;
            wr_gray_sync1_q <= '0;
            wr_gray_sync2_q <= '0;
            out_valid_q     <= 1'b0;
        end else begin
            wr_gray_sync1_q <= wr_gray_q;
            wr_gray_sync2_q <= wr_gray_sync1_q;

            if (can_prefetch) begin
                rd_bin_q    <= rd_bin_next;
                rd_gray_q   <= rd_gray_next;
                out_valid_q <= 1'b1;
            end else if (out_valid_q && rd_ready_i) begin
                out_valid_q <= 1'b0;
            end
        end
    end

    assign rd_valid_o = out_valid_q;
    assign rd_data_o  = mem_rd_data;
    assign rd_empty_o = !out_valid_q && ram_empty;
    assign rd_count_o = (wr_bin_in_rd - rd_bin_q) + {{ADDR_W{1'b0}}, out_valid_q};

endmodule

`endif // FURSOY_FPGA_ASYNC_FIFO_SV
