`ifndef FURSOY_FPGA_DRAM_AXI_BRIDGE_SV
`define FURSOY_FPGA_DRAM_AXI_BRIDGE_SV

// =============================================================================
// Fursoy Slice-3.5 SoC DRAM <-> 512-Bit AXI4 CDC Bridge (M1, Invariant I35-1/I35-4)
// =============================================================================
// - Connects frozen fursoy_s2_soc's 512-bit cache-line DRAM port (clk_cpu) to
//   master port M1 of the 3-to-1 512-bit AXI4 Interconnect (clk_main_a0 = 250 MHz).
// - Enforces strict [CPU_DRAM_BASE .. CPU_DRAM_BASE + CPU_DRAM_SIZE) (default 2 GiB:
//   0x0000_0000_8000_0000 .. 0x0000_0000_FFFF_FFFF) bounds checking, subtracts
//   CPU_DRAM_BASE, and maps DDR4 M1 addresses strictly to [0x00_0000_0000 .. CPU_DRAM_SIZE - 64].
// - Enforces dual AW+W slot availability before popping/launching AXI4 writes
//   so partial-channel deadlocks are structurally impossible.
// - Supports up to 8 concurrent DIR_MSHR read tags via ARID[2:0] = {mid[0], tag[1:0]}.
// - Zero behavioral *, /, or % operators.
// =============================================================================

`include "fursoy_fpga_async_fifo.sv"

module fursoy_fpga_dram_axi_bridge #(
    parameter logic [63:0] CPU_DRAM_BASE = 64'h0000_0000_8000_0000,
    parameter logic [63:0] CPU_DRAM_SIZE = 64'h0000_0000_8000_0000, // 2 GiB (S4-M4)
    parameter int unsigned AXI_ID_W      = 4
) (
    // CPU clock domain (fursoy_s2_soc side)
    input  logic                clk_cpu_i,
    input  logic                rst_cpu_i,

    input  logic                dram_req_valid_i,
    output logic                dram_req_ready_o,
    input  logic                dram_req_write_i,
    input  logic [49:0]         dram_req_addr_i,
    input  logic [511:0]        dram_req_wdata_i,
    input  logic [2:0]          dram_req_mid_i,
    input  logic [1:0]          dram_req_tag_i,

    output logic                dram_rd_rsp_valid_o,
    input  logic                dram_rd_rsp_ready_i,
    output logic [2:0]          dram_rd_rsp_mid_o,
    output logic [1:0]          dram_rd_rsp_tag_o,
    output logic [511:0]        dram_rd_rsp_data_o,
    output logic                dram_rd_rsp_error_o,

    output logic                dram_wr_rsp_valid_o,

    // Main AXI4 clock domain (250 MHz interconnect M1 side)
    input  logic                clk_main_i,
    input  logic                rst_main_i,
    input  logic                soft_rst_main_i, // CPU soft-reset drain request (keeps AXI4 valid/payload stable)

    output logic                m_axi_awvalid_o,
    input  logic                m_axi_awready_i,
    output logic [AXI_ID_W-1:0] m_axi_awid_o,
    output logic [63:0]         m_axi_awaddr_o,
    output logic [7:0]          m_axi_awlen_o,
    output logic [2:0]          m_axi_awsize_o,
    output logic [1:0]          m_axi_awburst_o,

    output logic                m_axi_wvalid_o,
    input  logic                m_axi_wready_i,
    output logic [511:0]        m_axi_wdata_o,
    output logic [63:0]         m_axi_wstrb_o,
    output logic                m_axi_wlast_o,

    input  logic                m_axi_bvalid_i,
    output logic                m_axi_bready_o,
    input  logic [AXI_ID_W-1:0] m_axi_bid_i,
    input  logic [1:0]          m_axi_bresp_i,

    output logic                m_axi_arvalid_o,
    input  logic                m_axi_arready_i,
    output logic [AXI_ID_W-1:0] m_axi_arid_o,
    output logic [63:0]         m_axi_araddr_o,
    output logic [7:0]          m_axi_arlen_o,
    output logic [2:0]          m_axi_arsize_o,
    output logic [1:0]          m_axi_arburst_o,

    input  logic                m_axi_rvalid_i,
    output logic                m_axi_rready_o,
    input  logic [AXI_ID_W-1:0] m_axi_rid_i,
    input  logic [511:0]        m_axi_rdata_i,
    input  logic [1:0]          m_axi_rresp_i,
    input  logic                m_axi_rlast_i,

    // Status & diagnostics
    output logic                dram_idle_main_o,
    output logic [31:0]         err_cnt_cpu_o
);
    localparam logic [63:0] CPU_DRAM_END = CPU_DRAM_BASE + CPU_DRAM_SIZE;
    localparam int unsigned LINE_IDX_W   = $clog2(CPU_DRAM_SIZE) - 6; // 25b for 2 GiB, 22b for 256 MiB
    localparam int unsigned RD_CMD_W     = 3 + LINE_IDX_W;
    localparam int unsigned WR_CMD_W     = LINE_IDX_W + 512;
    localparam int unsigned ADDR_PAD_W   = 64 - LINE_IDX_W - 6;

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_dram_mid  = &{1'b0, dram_req_mid_i[2:1]};
    wire _unused_axi_bid   = &{1'b0, m_axi_bid_i, m_axi_rlast_i};
    wire _unused_axi_rid_h = (AXI_ID_W > 3) ? (&{1'b0, m_axi_rid_i[AXI_ID_W-1:3]}) : 1'b0;
    /* verilator lint_on UNUSEDSIGNAL */

    // =========================================================================
    // 1. CPU Domain Bounds Check & Clamping
    // =========================================================================
    wire [63:0]           cpu_byte_addr  = {8'd0, dram_req_addr_i, 6'd0};
    wire                  addr_in_bounds = (cpu_byte_addr >= CPU_DRAM_BASE) && (cpu_byte_addr < CPU_DRAM_END);
    wire [LINE_IDX_W-1:0] rel_line_delta = dram_req_addr_i[LINE_IDX_W-1:0] - CPU_DRAM_BASE[LINE_IDX_W+5:6];
    // Strict CPU_DRAM_SIZE clamp: LINE_IDX_W-bit cache-line index inside [0 .. CPU_DRAM_SIZE - 64]
    wire [LINE_IDX_W-1:0] clamped_line   = rel_line_delta;
    wire [2:0]            req_tag3       = {dram_req_mid_i[0], dram_req_tag_i};

    // OOB immediate response queues (so out-of-range requests never touch AXI4 or stall)
    logic       oob_rd_valid_q;
    logic [2:0] oob_rd_tag3_q;
    logic       oob_wr_rsp_q;
    logic [31:0] err_cnt_q;

    // Async FIFO wires
    logic                rd_cmd_wr_ready, rd_cmd_rd_valid, rd_cmd_rd_ready;
    logic [RD_CMD_W-1:0] rd_cmd_rd_data; // {tag3[2:0], clamped_line[LINE_IDX_W-1:0]}
    logic                rd_cmd_wr_empty, rd_cmd_rd_empty;

    logic                wr_cmd_wr_ready, wr_cmd_rd_valid, wr_cmd_rd_ready;
    logic [WR_CMD_W-1:0] wr_cmd_rd_data; // {clamped_line[LINE_IDX_W-1:0], wdata[511:0]}
    logic                wr_cmd_wr_empty, wr_cmd_rd_empty;

    logic         rd_rsp_wr_ready, rd_rsp_rd_valid, rd_rsp_rd_ready;
    logic [515:0] rd_rsp_rd_data; // {err, tag3[2:0], rdata[511:0]}
    logic         rd_rsp_wr_empty, rd_rsp_rd_empty;

    logic         wr_rsp_wr_ready, wr_rsp_rd_valid, wr_rsp_rd_ready;
    logic [0:0]   wr_rsp_rd_data; // {err}
    logic         wr_rsp_wr_empty, wr_rsp_rd_empty;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [4:0] _u_rd_cnt, _u_wr_cnt, _u_rr_cnt, _u_br_cnt;
    /* verilator lint_on UNUSEDSIGNAL */

    // Main-domain FIFO reset only fires on hard reset OR once soft-reset has fully drained AXI4 & CPU reset acked
    logic fifo_rst_main;

    wire accept_oob_rd = dram_req_valid_i && !dram_req_write_i && !addr_in_bounds && !oob_rd_valid_q;
    wire accept_oob_wr = dram_req_valid_i &&  dram_req_write_i && !addr_in_bounds && !oob_wr_rsp_q;

    assign dram_req_ready_o = dram_req_write_i ? (addr_in_bounds ? wr_cmd_wr_ready : !oob_wr_rsp_q)
                                               : (addr_in_bounds ? rd_cmd_wr_ready : !oob_rd_valid_q);

    wire push_rd_cmd = dram_req_valid_i && !dram_req_write_i && addr_in_bounds && rd_cmd_wr_ready;
    wire push_wr_cmd = dram_req_valid_i &&  dram_req_write_i && addr_in_bounds && wr_cmd_wr_ready;

    fursoy_fpga_async_fifo #(.DATA_W(RD_CMD_W), .ADDR_W(4), .USE_BRAM(1'b0)) u_rd_cmd_fifo (
        .wr_clk_i   (clk_cpu_i),
        .wr_rst_i   (rst_cpu_i),
        .wr_valid_i (push_rd_cmd),
        .wr_ready_o (rd_cmd_wr_ready),
        .wr_data_i  ({req_tag3, clamped_line}),
        .wr_empty_o (rd_cmd_wr_empty),
        .rd_clk_i   (clk_main_i),
        .rd_rst_i   (fifo_rst_main),
        .rd_valid_o (rd_cmd_rd_valid),
        .rd_ready_i (rd_cmd_rd_ready),
        .rd_data_o  (rd_cmd_rd_data),
        .rd_empty_o (rd_cmd_rd_empty),
        .rd_count_o (_u_rd_cnt)
    );

    fursoy_fpga_async_fifo #(.DATA_W(WR_CMD_W), .ADDR_W(4), .USE_BRAM(1'b0)) u_wr_cmd_fifo (
        .wr_clk_i   (clk_cpu_i),
        .wr_rst_i   (rst_cpu_i),
        .wr_valid_i (push_wr_cmd),
        .wr_ready_o (wr_cmd_wr_ready),
        .wr_data_i  ({clamped_line, dram_req_wdata_i}),
        .wr_empty_o (wr_cmd_wr_empty),
        .rd_clk_i   (clk_main_i),
        .rd_rst_i   (fifo_rst_main),
        .rd_valid_o (wr_cmd_rd_valid),
        .rd_ready_i (wr_cmd_rd_ready),
        .rd_data_o  (wr_cmd_rd_data),
        .rd_empty_o (wr_cmd_rd_empty),
        .rd_count_o (_u_wr_cnt)
    );

    fursoy_fpga_async_fifo #(.DATA_W(516), .ADDR_W(4), .USE_BRAM(1'b0)) u_rd_rsp_fifo (
        .wr_clk_i   (clk_main_i),
        .wr_rst_i   (fifo_rst_main),
        .wr_valid_i (m_axi_rvalid_i && !soft_rst_main_i),
        .wr_ready_o (rd_rsp_wr_ready),
        .wr_data_i  ({(m_axi_rresp_i != 2'b00), m_axi_rid_i[2:0], m_axi_rdata_i}),
        .wr_empty_o (rd_rsp_wr_empty),
        .rd_clk_i   (clk_cpu_i),
        .rd_rst_i   (rst_cpu_i),
        .rd_valid_o (rd_rsp_rd_valid),
        .rd_ready_i (rd_rsp_rd_ready),
        .rd_data_o  (rd_rsp_rd_data),
        .rd_empty_o (rd_rsp_rd_empty),
        .rd_count_o (_u_rr_cnt)
    );

    fursoy_fpga_async_fifo #(.DATA_W(1), .ADDR_W(4), .USE_BRAM(1'b0)) u_wr_rsp_fifo (
        .wr_clk_i   (clk_main_i),
        .wr_rst_i   (fifo_rst_main),
        .wr_valid_i (m_axi_bvalid_i && !soft_rst_main_i),
        .wr_ready_o (wr_rsp_wr_ready),
        .wr_data_i  (m_axi_bresp_i != 2'b00),
        .wr_empty_o (wr_rsp_wr_empty),
        .rd_clk_i   (clk_cpu_i),
        .rd_rst_i   (rst_cpu_i),
        .rd_valid_o (wr_rsp_rd_valid),
        .rd_ready_i (wr_rsp_rd_ready),
        .rd_data_o  (wr_rsp_rd_data),
        .rd_empty_o (wr_rsp_rd_empty),
        .rd_count_o (_u_br_cnt)
    );

    // CPU-domain response mux (AXI responses have priority over OOB error responses)
    assign rd_rsp_rd_ready     = dram_rd_rsp_ready_i;
    assign dram_rd_rsp_valid_o = rd_rsp_rd_valid || oob_rd_valid_q;
    assign dram_rd_rsp_error_o = rd_rsp_rd_valid ? rd_rsp_rd_data[515]          : 1'b1;
    assign dram_rd_rsp_mid_o   = rd_rsp_rd_valid ? {2'b00, rd_rsp_rd_data[514]} : {2'b00, oob_rd_tag3_q[2]};
    assign dram_rd_rsp_tag_o   = rd_rsp_rd_valid ? rd_rsp_rd_data[513:512]      : oob_rd_tag3_q[1:0];
    assign dram_rd_rsp_data_o  = rd_rsp_rd_valid ? rd_rsp_rd_data[511:0]        : 512'd0;

    assign wr_rsp_rd_ready     = 1'b1;
    assign dram_wr_rsp_valid_o = wr_rsp_rd_valid || oob_wr_rsp_q;

    // Registered CPU-domain busy & running flags feeding 2-FF CDC synchronizers (zero comb CDC)
    logic cpu_busy_raw_q;
    logic cpu_in_rst_n_q;

    always_ff @(posedge clk_cpu_i) begin
        if (rst_cpu_i) begin
            oob_rd_valid_q <= 1'b0;
            oob_rd_tag3_q  <= 3'd0;
            oob_wr_rsp_q   <= 1'b0;
            err_cnt_q      <= 32'd0;
            cpu_busy_raw_q <= 1'b0;
            cpu_in_rst_n_q <= 1'b0;
        end else begin
            cpu_in_rst_n_q <= 1'b1;
            cpu_busy_raw_q <= !rd_cmd_wr_empty || !wr_cmd_wr_empty ||
                              !rd_rsp_rd_empty || !wr_rsp_rd_empty ||
                              oob_rd_valid_q   || oob_wr_rsp_q;

            if (accept_oob_rd) begin
                oob_rd_valid_q <= 1'b1;
                oob_rd_tag3_q  <= req_tag3;
            end else if (oob_rd_valid_q && !rd_rsp_rd_valid && dram_rd_rsp_ready_i) begin
                oob_rd_valid_q <= 1'b0;
            end

            if (accept_oob_wr) begin
                oob_wr_rsp_q <= 1'b1;
            end else if (oob_wr_rsp_q && !wr_rsp_rd_valid) begin
                oob_wr_rsp_q <= 1'b0;
            end

            if (accept_oob_rd || accept_oob_wr ||
                (rd_rsp_rd_valid && rd_rsp_rd_ready && rd_rsp_rd_data[515]) ||
                (wr_rsp_rd_valid && wr_rsp_rd_data[0])) begin
                err_cnt_q <= err_cnt_q + 32'd1;
            end
        end
    end
    assign err_cnt_cpu_o = err_cnt_q;

    // =========================================================================
    // 2. Main AXI4 Domain (clk_main_a0): Registered AR + Dual-Slot AW/W + Clean Drain
    // =========================================================================
    logic                ar_valid_q;
    logic [AXI_ID_W-1:0] ar_id_q;
    logic [63:0]         ar_addr_q;

    logic                aw_valid_q;
    logic [63:0]         aw_addr_q;
    logic                w_valid_q;
    logic [511:0]        w_data_q;

    logic [4:0]          rd_inflight_q;
    logic [4:0]          wr_inflight_q;

    wire ar_can_load = !ar_valid_q || m_axi_arready_i;
    assign rd_cmd_rd_ready = ar_can_load && !soft_rst_main_i;

    // Dual AW+W slot availability guard: pop next write ONLY when BOTH AW and W can accept
    wire aw_w_both_free = (!aw_valid_q || m_axi_awready_i) && (!w_valid_q || m_axi_wready_i);
    assign wr_cmd_rd_ready = aw_w_both_free && !soft_rst_main_i;

    wire ar_fire = m_axi_arvalid_o && m_axi_arready_i;
    wire r_fire  = m_axi_rvalid_i  && m_axi_rready_o;
    wire aw_fire = m_axi_awvalid_o && m_axi_awready_i;
    wire b_fire  = m_axi_bvalid_i  && m_axi_bready_o;

    always_ff @(posedge clk_main_i) begin
        if (rst_main_i) begin
            ar_valid_q    <= 1'b0;
            ar_id_q       <= '0;
            ar_addr_q     <= 64'd0;
            aw_valid_q    <= 1'b0;
            aw_addr_q     <= 64'd0;
            w_valid_q     <= 1'b0;
            w_data_q      <= 512'd0;
            rd_inflight_q <= 5'd0;
            wr_inflight_q <= 5'd0;
        end else begin
            rd_inflight_q <= rd_inflight_q + (ar_fire ? 5'd1 : 5'd0) - (r_fire ? 5'd1 : 5'd0);
            wr_inflight_q <= wr_inflight_q + (aw_fire ? 5'd1 : 5'd0) - (b_fire ? 5'd1 : 5'd0);

            // AR channel: never drop valid/payload while stalled; block new launches on soft reset
            if (ar_can_load) begin
                if (rd_cmd_rd_valid && !soft_rst_main_i) begin
                    ar_valid_q <= 1'b1;
                    ar_id_q    <= {{(AXI_ID_W-3){1'b0}}, rd_cmd_rd_data[RD_CMD_W-1:LINE_IDX_W]};
                    ar_addr_q  <= {{ADDR_PAD_W{1'b0}}, rd_cmd_rd_data[LINE_IDX_W-1:0], 6'd0};
                end else begin
                    ar_valid_q <= 1'b0;
                end
            end

            // AW + W paired launch: finish any started AW/W burst cleanly even during soft reset
            if (aw_w_both_free) begin
                if (wr_cmd_rd_valid && !soft_rst_main_i) begin
                    aw_valid_q <= 1'b1;
                    aw_addr_q  <= {{ADDR_PAD_W{1'b0}}, wr_cmd_rd_data[WR_CMD_W-1:512], 6'd0};
                    w_valid_q  <= 1'b1;
                    w_data_q   <= wr_cmd_rd_data[511:0];
                end else begin
                    aw_valid_q <= 1'b0;
                    w_valid_q  <= 1'b0;
                end
            end else begin
                if (aw_valid_q && m_axi_awready_i) aw_valid_q <= 1'b0;
                if (w_valid_q  && m_axi_wready_i)  w_valid_q  <= 1'b0;
            end
        end
    end

    assign m_axi_arvalid_o = ar_valid_q;
    assign m_axi_arid_o    = ar_id_q;
    assign m_axi_araddr_o  = ar_addr_q;
    assign m_axi_arlen_o   = 8'd0;
    assign m_axi_arsize_o  = 3'd6;   // 64 bytes
    assign m_axi_arburst_o = 2'b01;  // INCR

    assign m_axi_awvalid_o = aw_valid_q;
    assign m_axi_awid_o    = '0;
    assign m_axi_awaddr_o  = aw_addr_q;
    assign m_axi_awlen_o   = 8'd0;
    assign m_axi_awsize_o  = 3'd6;   // 64 bytes
    assign m_axi_awburst_o = 2'b01;  // INCR

    assign m_axi_wvalid_o  = w_valid_q;
    assign m_axi_wdata_o   = w_data_q;
    assign m_axi_wstrb_o   = 64'hFFFF_FFFF_FFFF_FFFF;
    assign m_axi_wlast_o   = 1'b1;

    // During soft reset, accept and discard returning R/B beats so sh_ddr never stalls
    assign m_axi_rready_o  = soft_rst_main_i ? 1'b1 : rd_rsp_wr_ready;
    assign m_axi_bready_o  = soft_rst_main_i ? 1'b1 : wr_rsp_wr_ready;

    // 2-FF CDC synchronizers for CPU busy & CPU reset ack (strictly flop-to-flop)
    (* ASYNC_REG = "TRUE" *) logic cpu_busy_sync1_q,    cpu_busy_sync2_q;
    (* ASYNC_REG = "TRUE" *) logic cpu_running_sync1_q, cpu_running_sync2_q;
    always_ff @(posedge clk_main_i) begin
        if (rst_main_i) begin
            cpu_busy_sync1_q    <= 1'b0;
            cpu_busy_sync2_q    <= 1'b0;
            cpu_running_sync1_q <= 1'b0;
            cpu_running_sync2_q <= 1'b0;
        end else begin
            cpu_busy_sync1_q    <= cpu_busy_raw_q;
            cpu_busy_sync2_q    <= cpu_busy_sync1_q;
            cpu_running_sync1_q <= cpu_in_rst_n_q;
            cpu_running_sync2_q <= cpu_running_sync1_q;
        end
    end

    wire axi_main_idle    = !ar_valid_q && !aw_valid_q && !w_valid_q &&
                            (rd_inflight_q == 5'd0) && (wr_inflight_q == 5'd0);
    wire cpu_rst_ack_main = !cpu_running_sync2_q;

    assign fifo_rst_main    = rst_main_i || (soft_rst_main_i && axi_main_idle && cpu_rst_ack_main);
    assign dram_idle_main_o = soft_rst_main_i
        ? (axi_main_idle && cpu_rst_ack_main)
        : (axi_main_idle && rd_cmd_rd_empty && wr_cmd_rd_empty &&
           rd_rsp_wr_empty && wr_rsp_wr_empty && !cpu_busy_sync2_q);

endmodule

`endif // FURSOY_FPGA_DRAM_AXI_BRIDGE_SV
