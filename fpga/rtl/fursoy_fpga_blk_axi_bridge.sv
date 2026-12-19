`ifndef FURSOY_FPGA_BLK_AXI_BRIDGE_SV
`define FURSOY_FPGA_BLK_AXI_BRIDGE_SV

// =============================================================================
// Fursoy Slice-3.5 VirtIO-blk Sector <-> 512-Bit AXI4 CDC Bridge (M2)
// =============================================================================
// - Translates fursoy_s3_virtio_blk's 64B-beat backing-store interface (clk_cpu)
//   to master port M2 of the 3-to-1 512-bit AXI4 Interconnect (clk_main_a0).
// - Enforces EXPLICIT high-bit sector wrap guard BEFORE shifting << 9:
//       (blk_req_sector_i < blk_capacity_sectors_i) &&
//       (blk_req_sector_i < 64'h0000_0000_0040_0000)   // 2 GiB / 512 B
//   guaranteeing all M2 DDR4 addresses lie strictly inside
//   [0x01_0000_0000 .. 0x01_7FFF_FFFF] and returning blk_rsp_error_o = 1 on OOB.
// - Handles VIRTIO_BLK_T_FLUSH by draining pending M2 AXI4 writes before
//   acknowledging; exports blk_idle_main_o for cache-quiescent disk dumps (I35-4).
// - Zero behavioral *, /, or % operators.
// =============================================================================

`include "fursoy_fpga_async_fifo.sv"

module fursoy_fpga_blk_axi_bridge #(
    parameter logic [63:0] BLK_DDR_BASE   = 64'h0000_0001_0000_0000, // +4 GiB offset in sh_ddr
    parameter logic [63:0] MAX_SECTORS_2G = 64'h0000_0000_0040_0000, // 2 GiB / 512 B
    parameter int unsigned AXI_ID_W       = 4
) (
    // CPU clock domain
    input  logic                clk_cpu_i,
    input  logic                rst_cpu_i,

    input  logic [63:0]         blk_capacity_sectors_i,
    input  logic                blk_req_valid_i,
    input  logic                blk_req_write_i,
    input  logic                blk_req_flush_i,
    input  logic [63:0]         blk_req_sector_i,
    input  logic [2:0]          blk_req_beat_i,
    input  logic [511:0]        blk_req_wdata_i,
    output logic                blk_req_ready_o,

    output logic                blk_rsp_valid_o,
    output logic [511:0]        blk_rsp_rdata_o,
    output logic                blk_rsp_error_o,

    // Main AXI4 clock domain (250 MHz interconnect M2 side)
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
    output logic                blk_idle_main_o,
    output logic [31:0]         err_cnt_cpu_o
);
    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_axi_ids = &{1'b0, m_axi_bid_i, m_axi_rid_i, m_axi_rlast_i};
    /* verilator lint_on UNUSEDSIGNAL */

    // =========================================================================
    // 1. CPU Domain Bounds Check (Explicit High-Bit Wrap Guard BEFORE << 9)
    // =========================================================================
    wire sector_in_bounds = (blk_req_sector_i < blk_capacity_sectors_i) &&
                            (blk_req_sector_i < MAX_SECTORS_2G);
    wire req_legal        = blk_req_flush_i || sector_in_bounds;

    // 25-bit 64B-beat index inside the 2 GiB window (sector[21:0] * 8 + beat[2:0])
    wire [24:0] beat_idx  = {blk_req_sector_i[21:0], blk_req_beat_i};

    // Track single in-flight request in CPU domain (matches fursoy_s3_virtio_blk)
    logic        cpu_busy_q;
    logic        oob_rsp_valid_q;
    logic [31:0] err_cnt_q;

    // Async command FIFO: {flush, write, beat_idx[24:0], wdata[511:0]} = 539 bits
    logic         cmd_wr_ready, cmd_rd_valid, cmd_rd_ready;
    logic [538:0] cmd_rd_data;
    logic         cmd_wr_empty, cmd_rd_empty;

    // Async response FIFO: {error, rdata[511:0]} = 513 bits
    logic         rsp_wr_valid, rsp_wr_ready, rsp_rd_valid;
    logic [512:0] rsp_wr_data, rsp_rd_data;
    logic         rsp_wr_empty, rsp_rd_empty;

    /* verilator lint_off UNUSEDSIGNAL */
    logic [3:0] _u_cmd_cnt, _u_rsp_cnt;
    /* verilator lint_on UNUSEDSIGNAL */

    logic fifo_rst_main;

    assign blk_req_ready_o = !cpu_busy_q && (req_legal ? cmd_wr_ready : 1'b1);
    wire   req_fire        = blk_req_valid_i && blk_req_ready_o;
    wire   push_cmd        = req_fire && req_legal;
    wire   fire_oob        = req_fire && !req_legal;

    fursoy_fpga_async_fifo #(.DATA_W(539), .ADDR_W(3), .USE_BRAM(1'b0)) u_cmd_fifo (
        .wr_clk_i   (clk_cpu_i),
        .wr_rst_i   (rst_cpu_i),
        .wr_valid_i (push_cmd),
        .wr_ready_o (cmd_wr_ready),
        .wr_data_i  ({blk_req_flush_i, blk_req_write_i, beat_idx, blk_req_wdata_i}),
        .wr_empty_o (cmd_wr_empty),
        .rd_clk_i   (clk_main_i),
        .rd_rst_i   (fifo_rst_main),
        .rd_valid_o (cmd_rd_valid),
        .rd_ready_i (cmd_rd_ready),
        .rd_data_o  (cmd_rd_data),
        .rd_empty_o (cmd_rd_empty),
        .rd_count_o (_u_cmd_cnt)
    );

    fursoy_fpga_async_fifo #(.DATA_W(513), .ADDR_W(3), .USE_BRAM(1'b0)) u_rsp_fifo (
        .wr_clk_i   (clk_main_i),
        .wr_rst_i   (fifo_rst_main),
        .wr_valid_i (rsp_wr_valid),
        .wr_ready_o (rsp_wr_ready),
        .wr_data_i  (rsp_wr_data),
        .wr_empty_o (rsp_wr_empty),
        .rd_clk_i   (clk_cpu_i),
        .rd_rst_i   (rst_cpu_i),
        .rd_valid_o (rsp_rd_valid),
        .rd_ready_i (1'b1),
        .rd_data_o  (rsp_rd_data),
        .rd_empty_o (rsp_rd_empty),
        .rd_count_o (_u_rsp_cnt)
    );

    assign blk_rsp_valid_o = rsp_rd_valid || oob_rsp_valid_q;
    assign blk_rsp_error_o = rsp_rd_valid ? rsp_rd_data[512]   : 1'b1;
    assign blk_rsp_rdata_o = rsp_rd_valid ? rsp_rd_data[511:0] : 512'd0;

    // Registered CPU-domain busy & running flops feeding 2-FF CDC synchronizers (zero comb CDC)
    logic cpu_busy_raw_q;
    logic cpu_in_rst_n_q;

    always_ff @(posedge clk_cpu_i) begin
        if (rst_cpu_i) begin
            cpu_busy_q      <= 1'b0;
            oob_rsp_valid_q <= 1'b0;
            err_cnt_q       <= 32'd0;
            cpu_busy_raw_q  <= 1'b0;
            cpu_in_rst_n_q  <= 1'b0;
        end else begin
            cpu_in_rst_n_q  <= 1'b1;
            cpu_busy_raw_q  <= cpu_busy_q || !cmd_wr_empty || !rsp_rd_empty;
            oob_rsp_valid_q <= 1'b0;
            if (fire_oob) begin
                oob_rsp_valid_q <= 1'b1;
                err_cnt_q       <= err_cnt_q + 32'd1;
            end else if (push_cmd) begin
                cpu_busy_q <= 1'b1;
            end else if (rsp_rd_valid) begin
                cpu_busy_q <= 1'b0;
                if (rsp_rd_data[512]) begin
                    err_cnt_q <= err_cnt_q + 32'd1;
                end
            end
        end
    end
    assign err_cnt_cpu_o = err_cnt_q;

    // =========================================================================
    // 2. Main AXI4 Domain FSM (clk_main_a0): Strict [0x01_0000_0000..0x01_7FFF_FFFF]
    // =========================================================================
    typedef enum logic [2:0] {
        ST_IDLE     = 3'd0,
        ST_RD_REQ   = 3'd1,
        ST_RD_WAIT  = 3'd2,
        ST_WR_REQ   = 3'd3,
        ST_WR_WAIT  = 3'd4,
        ST_RSP_PUSH = 3'd5
    } blk_fsm_t;

    blk_fsm_t      state_q;
    logic [63:0]   axi_addr_q;
    logic [511:0]  axi_wdata_q;
    logic          aw_done_q, w_done_q;
    logic [511:0]  rsp_rdata_q;
    logic          rsp_err_q;

    wire           cmd_is_flush = cmd_rd_data[538];
    wire           cmd_is_write = cmd_rd_data[537];
    wire [24:0]    cmd_beat_idx = cmd_rd_data[536:512];
    wire [511:0]   cmd_wdata    = cmd_rd_data[511:0];
    // Guaranteed in [0x01_0000_0000 .. 0x01_7FFF_FFC0]
    wire [63:0]    cmd_ddr_addr = BLK_DDR_BASE | {33'd0, cmd_beat_idx, 6'd0};

    assign cmd_rd_ready = (state_q == ST_IDLE) && !soft_rst_main_i;

    always_ff @(posedge clk_main_i) begin
        if (rst_main_i) begin
            state_q     <= ST_IDLE;
            axi_addr_q  <= 64'd0;
            axi_wdata_q <= 512'd0;
            aw_done_q   <= 1'b0;
            w_done_q    <= 1'b0;
            rsp_rdata_q <= 512'd0;
            rsp_err_q   <= 1'b0;
        end else begin
            case (state_q)
                ST_IDLE: begin
                    if (cmd_rd_valid && !soft_rst_main_i) begin
                        axi_addr_q  <= cmd_ddr_addr;
                        axi_wdata_q <= cmd_wdata;
                        aw_done_q   <= 1'b0;
                        w_done_q    <= 1'b0;
                        rsp_rdata_q <= 512'd0;
                        rsp_err_q   <= 1'b0;
                        if (cmd_is_flush) begin
                            // All prior serialized AXI writes already received BVALID
                            state_q <= ST_RSP_PUSH;
                        end else if (cmd_is_write) begin
                            state_q <= ST_WR_REQ;
                        end else begin
                            state_q <= ST_RD_REQ;
                        end
                    end
                end

                ST_RD_REQ: begin
                    if (m_axi_arready_i) begin
                        state_q <= ST_RD_WAIT;
                    end
                end

                ST_RD_WAIT: begin
                    if (m_axi_rvalid_i) begin
                        rsp_rdata_q <= m_axi_rdata_i;
                        rsp_err_q   <= (m_axi_rresp_i != 2'b00);
                        state_q     <= soft_rst_main_i ? ST_IDLE : ST_RSP_PUSH;
                    end
                end

                ST_WR_REQ: begin
                    if (m_axi_awready_i) aw_done_q <= 1'b1;
                    if (m_axi_wready_i)  w_done_q  <= 1'b1;
                    if ((aw_done_q || m_axi_awready_i) && (w_done_q || m_axi_wready_i)) begin
                        state_q <= ST_WR_WAIT;
                    end
                end

                ST_WR_WAIT: begin
                    if (m_axi_bvalid_i) begin
                        rsp_rdata_q <= 512'd0;
                        rsp_err_q   <= (m_axi_bresp_i != 2'b00);
                        state_q     <= soft_rst_main_i ? ST_IDLE : ST_RSP_PUSH;
                    end
                end

                ST_RSP_PUSH: begin
                    if (soft_rst_main_i || rsp_wr_ready) begin
                        state_q <= ST_IDLE;
                    end
                end

                default: state_q <= ST_IDLE;
            endcase
        end
    end

    assign m_axi_arvalid_o = (state_q == ST_RD_REQ);
    assign m_axi_arid_o    = '0;
    assign m_axi_araddr_o  = axi_addr_q;
    assign m_axi_arlen_o   = 8'd0;
    assign m_axi_arsize_o  = 3'd6;
    assign m_axi_arburst_o = 2'b01;
    assign m_axi_rready_o  = (state_q == ST_RD_WAIT);

    assign m_axi_awvalid_o = (state_q == ST_WR_REQ) && !aw_done_q;
    assign m_axi_awid_o    = '0;
    assign m_axi_awaddr_o  = axi_addr_q;
    assign m_axi_awlen_o   = 8'd0;
    assign m_axi_awsize_o  = 3'd6;
    assign m_axi_awburst_o = 2'b01;

    assign m_axi_wvalid_o  = (state_q == ST_WR_REQ) && !w_done_q;
    assign m_axi_wdata_o   = axi_wdata_q;
    assign m_axi_wstrb_o   = 64'hFFFF_FFFF_FFFF_FFFF;
    assign m_axi_wlast_o   = 1'b1;
    assign m_axi_bready_o  = (state_q == ST_WR_WAIT);

    assign rsp_wr_valid    = (state_q == ST_RSP_PUSH) && !soft_rst_main_i;
    assign rsp_wr_data     = {rsp_err_q, rsp_rdata_q};

    // Synchronize registered CPU busy & running flops into clk_main_i (zero comb CDC)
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

    wire axi_main_idle    = (state_q == ST_IDLE);
    wire cpu_rst_ack_main = !cpu_running_sync2_q;

    assign fifo_rst_main   = rst_main_i || (soft_rst_main_i && axi_main_idle && cpu_rst_ack_main);
    assign blk_idle_main_o = soft_rst_main_i
        ? (axi_main_idle && cpu_rst_ack_main)
        : (axi_main_idle && cmd_rd_empty && rsp_wr_empty && !cpu_busy_sync2_q);

endmodule

`endif // FURSOY_FPGA_BLK_AXI_BRIDGE_SV
