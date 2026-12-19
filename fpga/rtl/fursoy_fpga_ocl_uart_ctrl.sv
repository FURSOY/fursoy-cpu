`ifndef FURSOY_FPGA_OCL_UART_CTRL_SV
`define FURSOY_FPGA_OCL_UART_CTRL_SV

// =============================================================================
// Fursoy Slice-3.5 BAR0 OCL AXI4-Lite Control, Status & UART Console Bridge
// =============================================================================
// - 32-bit AXI4-Lite slave @ clk_main_a0 (250 MHz) bridging host software to
//   frozen fursoy_s2_soc @ clk_cpu (16.67-50 MHz).
// - 16 KiB BRAM async TX FIFO (clk_cpu -> clk_main_a0) captures non-backpressured
//   1-cycle fursoy_s0_uart tx_valid_o pulses with sticky tx_overflow_cnt audit.
// - 4 KiB BRAM async RX FIFO (clk_main_a0 -> clk_cpu) feeds fursoy_s0_uart
//   rx_valid_i/rx_data_i/rx_ready_o cleanly with backpressure.
// - Gates effective CPU reset on (ocl_cpu_rst_q || !mmcm_locked_i || !ddr_ready_i).
// - Glitch-free toggle-handshake CDC snapshots for hart-0 mcycle/minstret and
//   error counters. Zero behavioral *, /, or % operators.
// =============================================================================

`include "fursoy_fpga_async_fifo.sv"

module fursoy_fpga_ocl_uart_ctrl #(
    parameter int unsigned NUM_HARTS = 2
) (
    // Main AXI4-Lite OCL clock domain (250 MHz)
    input  logic        clk_main_i,
    input  logic        rst_main_i,

    input  logic        s_ocl_awvalid_i,
    output logic        s_ocl_awready_o,
    input  logic [31:0] s_ocl_awaddr_i,
    input  logic        s_ocl_wvalid_i,
    output logic        s_ocl_wready_o,
    input  logic [31:0] s_ocl_wdata_i,
    input  logic [3:0]  s_ocl_wstrb_i,
    output logic        s_ocl_bvalid_o,
    input  logic        s_ocl_bready_i,
    output logic [1:0]  s_ocl_bresp_o,

    input  logic        s_ocl_arvalid_i,
    output logic        s_ocl_arready_o,
    input  logic [31:0] s_ocl_araddr_i,
    output logic        s_ocl_rvalid_o,
    input  logic        s_ocl_rready_i,
    output logic [31:0] s_ocl_rdata_o,
    output logic [1:0]  s_ocl_rresp_o,

    // Platform status inputs (clk_main domain)
    input  logic        mmcm_locked_i,
    input  logic        ddr_ready_i,
    input  logic        dram_idle_main_i,
    input  logic        blk_idle_main_i,

    // Synchronized control outputs (clk_main domain)
    output logic        cpu_rst_main_o,
    output logic        frontend_en_main_o,
    output logic [63:0] blk_capacity_sectors_main_o,
    output logic [31:0] tx_overflow_cnt_main_o,

    // CPU clock domain (fursoy_s2_soc side)
    input  logic        clk_cpu_i,
    input  logic        rst_cpu_i,

    input  logic        uart_tx_valid_i,
    input  logic [7:0]  uart_tx_data_i,
    output logic        uart_rx_valid_o,
    output logic [7:0]  uart_rx_data_o,
    input  logic        uart_rx_ready_i,

    input  logic [63:0] hart0_mcycle_cpu_i,
    input  logic [63:0] hart0_minstret_cpu_i,
    input  logic [31:0] dram_err_cnt_cpu_i,
    input  logic [31:0] blk_err_cnt_cpu_i,
    input  logic [NUM_HARTS-1:0] wfi_sleep_cpu_i,
    input  logic [NUM_HARTS-1:0] retire_exc_cpu_i,
    // Errata E3: Read-only Hart 0 debug-tap inputs (BAR0 0x40..0x4C)
    input  logic [63:0] hart0_dbg_pc_cpu_i,
    input  logic [31:0] hart0_dbg_core_stat_cpu_i,
    input  logic [31:0] hart0_dbg_mem_stat_cpu_i
);
    localparam logic [31:0] SHELL_MAGIC = 32'h4655_5235; // "FUR5"

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_ocl_hi = &{1'b0, s_ocl_awaddr_i[31:8], s_ocl_awaddr_i[1:0],
                            s_ocl_araddr_i[31:8], s_ocl_araddr_i[1:0], s_ocl_wstrb_i};
    /* verilator lint_on UNUSEDSIGNAL */

    // =========================================================================
    // 1. 16 KiB BRAM Async TX FIFO (clk_cpu -> clk_main) & 4 KiB RX FIFO
    // =========================================================================
    logic        tx_fifo_wr_ready;
    logic        tx_fifo_rd_valid, tx_fifo_rd_ready;
    logic [7:0]  tx_fifo_rd_data;
    logic        tx_fifo_rd_empty;
    logic [14:0] tx_fifo_rd_count;

    logic        rx_fifo_wr_valid, rx_fifo_wr_ready;
    logic [7:0]  rx_fifo_wr_data;
    logic        rx_fifo_rd_empty;
    logic [12:0] rx_fifo_rd_count;

    /* verilator lint_off UNUSEDSIGNAL */
    logic _u_tx_we, _u_rx_we;
    wire  _u_rx_cnt = &{1'b0, rx_fifo_rd_count, rx_fifo_rd_empty};
    /* verilator lint_on UNUSEDSIGNAL */

    // TX FIFO resets only on rst_main_i so final shutdown UART bytes survive cpu_rst assertion!
    // Active-low 2-FF synchronizer naturally powers up in reset (0 -> tx_wr_rst_cpu=1) at t=0.
    (* ASYNC_REG = "TRUE" *) logic rst_main_n_in_cpu_s1_q, rst_main_n_in_cpu_s2_q;
    always_ff @(posedge clk_cpu_i) begin
        rst_main_n_in_cpu_s1_q <= !rst_main_i;
        rst_main_n_in_cpu_s2_q <= rst_main_n_in_cpu_s1_q;
    end
    wire tx_wr_rst_cpu = !rst_main_n_in_cpu_s2_q;

    fursoy_fpga_async_fifo #(.DATA_W(8), .ADDR_W(14), .USE_BRAM(1'b1)) u_tx_fifo (
        .wr_clk_i   (clk_cpu_i),
        .wr_rst_i   (tx_wr_rst_cpu),
        .wr_valid_i (uart_tx_valid_i && !rst_cpu_i),
        .wr_ready_o (tx_fifo_wr_ready),
        .wr_data_i  (uart_tx_data_i),
        .wr_empty_o (_u_tx_we),
        .rd_clk_i   (clk_main_i),
        .rd_rst_i   (rst_main_i),
        .rd_valid_o (tx_fifo_rd_valid),
        .rd_ready_i (tx_fifo_rd_ready),
        .rd_data_o  (tx_fifo_rd_data),
        .rd_empty_o (tx_fifo_rd_empty),
        .rd_count_o (tx_fifo_rd_count)
    );

    fursoy_fpga_async_fifo #(.DATA_W(8), .ADDR_W(12), .USE_BRAM(1'b1)) u_rx_fifo (
        .wr_clk_i   (clk_main_i),
        .wr_rst_i   (rst_main_i || cpu_rst_main_o),
        .wr_valid_i (rx_fifo_wr_valid),
        .wr_ready_o (rx_fifo_wr_ready),
        .wr_data_i  (rx_fifo_wr_data),
        .wr_empty_o (_u_rx_we),
        .rd_clk_i   (clk_cpu_i),
        .rd_rst_i   (rst_cpu_i),
        .rd_valid_o (uart_rx_valid_o),
        .rd_ready_i (uart_rx_ready_i),
        .rd_data_o  (uart_rx_data_o),
        .rd_empty_o (rx_fifo_rd_empty),
        .rd_count_o (rx_fifo_rd_count)
    );

    // Sticky TX overflow counter in clk_cpu domain
    logic [31:0] tx_ovf_cpu_q;
    always_ff @(posedge clk_cpu_i) begin
        if (tx_wr_rst_cpu) begin
            tx_ovf_cpu_q <= 32'd0;
        end else if (uart_tx_valid_i && !rst_cpu_i && !tx_fifo_wr_ready) begin
            tx_ovf_cpu_q <= tx_ovf_cpu_q + 32'd1;
        end
    end

    // =========================================================================
    // 2. Glitch-Free Toggle-Handshake Telemetry Snapshot (clk_cpu -> clk_main)
    // =========================================================================
    logic        snap_req_main_q;
    (* ASYNC_REG = "TRUE" *) logic snap_req_cpu_s1_q, snap_req_cpu_s2_q;
    logic        snap_ack_cpu_q;
    (* ASYNC_REG = "TRUE" *) logic snap_ack_main_s1_q, snap_ack_main_s2_q;

    logic [63:0] snap_mcycle_cpu_q, snap_minstret_cpu_q;
    logic [31:0] snap_tx_ovf_cpu_q, snap_dram_err_cpu_q, snap_blk_err_cpu_q;
    logic [7:0]  snap_diag_cpu_q;
    logic [63:0] snap_dbg_pc_cpu_q;
    logic [31:0] snap_dbg_core_stat_cpu_q, snap_dbg_mem_stat_cpu_q;

    logic [63:0] mcycle_main_q, minstret_main_q;
    logic [31:0] tx_ovf_main_q, dram_err_main_q, blk_err_main_q;
    logic [7:0]  diag_main_q;
    logic [63:0] dbg_pc_main_q;
    logic [31:0] dbg_core_stat_main_q, dbg_mem_stat_main_q;

    logic [31:0] mcycle_hi_latched_q, minstret_hi_latched_q, dbg_pc_hi_latched_q;

    always_ff @(posedge clk_cpu_i) begin
        if (tx_wr_rst_cpu) begin
            snap_req_cpu_s1_q        <= 1'b0;
            snap_req_cpu_s2_q        <= 1'b0;
            snap_ack_cpu_q           <= 1'b0;
            snap_mcycle_cpu_q        <= 64'd0;
            snap_minstret_cpu_q      <= 64'd0;
            snap_tx_ovf_cpu_q        <= 32'd0;
            snap_dram_err_cpu_q      <= 32'd0;
            snap_blk_err_cpu_q       <= 32'd0;
            snap_diag_cpu_q          <= 8'd0;
            snap_dbg_pc_cpu_q        <= 64'd0;
            snap_dbg_core_stat_cpu_q <= 32'd0;
            snap_dbg_mem_stat_cpu_q  <= 32'd0;
        end else begin
            snap_req_cpu_s1_q <= snap_req_main_q;
            snap_req_cpu_s2_q <= snap_req_cpu_s1_q;
            if (snap_req_cpu_s2_q != snap_ack_cpu_q) begin
                snap_mcycle_cpu_q        <= hart0_mcycle_cpu_i;
                snap_minstret_cpu_q      <= hart0_minstret_cpu_i;
                snap_tx_ovf_cpu_q        <= tx_ovf_cpu_q;
                snap_dram_err_cpu_q      <= dram_err_cnt_cpu_i;
                snap_blk_err_cpu_q       <= blk_err_cnt_cpu_i;
                snap_diag_cpu_q          <= {{(4-NUM_HARTS){1'b0}}, retire_exc_cpu_i,
                                             {(4-NUM_HARTS){1'b0}}, wfi_sleep_cpu_i};
                snap_dbg_pc_cpu_q        <= hart0_dbg_pc_cpu_i;
                snap_dbg_core_stat_cpu_q <= hart0_dbg_core_stat_cpu_i;
                snap_dbg_mem_stat_cpu_q  <= hart0_dbg_mem_stat_cpu_i;
                snap_ack_cpu_q           <= snap_req_cpu_s2_q;
            end
        end
    end

    // =========================================================================
    // 3. AXI4-Lite OCL Register File (clk_main_a0)
    // =========================================================================
    logic        ocl_cpu_rst_q;
    logic        frontend_en_q;
    logic [63:0] blk_cap_q;

    logic        aw_hold_q, w_hold_q;
    logic [5:0]  aw_word_q;
    logic [31:0] w_data_q;
    logic        b_valid_q;

    logic        r_valid_q;
    logic [31:0] r_data_q;

    assign cpu_rst_main_o              = ocl_cpu_rst_q || !mmcm_locked_i || !ddr_ready_i;
    assign frontend_en_main_o          = frontend_en_q;
    assign blk_capacity_sectors_main_o = blk_cap_q;
    assign tx_overflow_cnt_main_o      = tx_ovf_main_q;

    assign s_ocl_awready_o = !aw_hold_q && !b_valid_q;
    assign s_ocl_wready_o  = !w_hold_q  && !b_valid_q;
    assign s_ocl_bvalid_o  = b_valid_q;
    assign s_ocl_bresp_o   = 2'b00;

    wire aw_take = s_ocl_awvalid_i && s_ocl_awready_o;
    wire w_take  = s_ocl_wvalid_i  && s_ocl_wready_o;
    wire wr_exec = (aw_hold_q || aw_take) && (w_hold_q || w_take) && !b_valid_q;
    wire [5:0]  wr_word = aw_hold_q ? aw_word_q : s_ocl_awaddr_i[7:2];
    wire [31:0] wr_data = w_hold_q  ? w_data_q  : s_ocl_wdata_i;

    assign rx_fifo_wr_valid = wr_exec && (wr_word == 6'h03) && !cpu_rst_main_o && rx_fifo_wr_ready;
    assign rx_fifo_wr_data  = wr_data[7:0];

    assign s_ocl_arready_o  = !r_valid_q;
    assign s_ocl_rvalid_o   = r_valid_q;
    assign s_ocl_rdata_o    = r_data_q;
    assign s_ocl_rresp_o    = 2'b00;

    wire rd_exec = s_ocl_arvalid_i && s_ocl_arready_o;
    assign tx_fifo_rd_ready = rd_exec && (s_ocl_araddr_i[7:2] == 6'h02) && tx_fifo_rd_valid;

    always_ff @(posedge clk_main_i) begin
        if (rst_main_i) begin
            ocl_cpu_rst_q         <= 1'b1; // Held in reset until host loads DDR & releases
            frontend_en_q         <= 1'b1;
            blk_cap_q             <= 64'd0;
            aw_hold_q             <= 1'b0;
            w_hold_q              <= 1'b0;
            aw_word_q             <= 6'd0;
            w_data_q              <= 32'd0;
            b_valid_q             <= 1'b0;
            r_valid_q             <= 1'b0;
            r_data_q              <= 32'd0;
            snap_req_main_q       <= 1'b0;
            snap_ack_main_s1_q    <= 1'b0;
            snap_ack_main_s2_q    <= 1'b0;
            mcycle_main_q         <= 64'd0;
            minstret_main_q       <= 64'd0;
            tx_ovf_main_q         <= 32'd0;
            dram_err_main_q       <= 32'd0;
            blk_err_main_q        <= 32'd0;
            diag_main_q           <= 8'd0;
            dbg_pc_main_q         <= 64'd0;
            dbg_core_stat_main_q  <= 32'd0;
            dbg_mem_stat_main_q   <= 32'd0;
            mcycle_hi_latched_q   <= 32'd0;
            minstret_hi_latched_q <= 32'd0;
            dbg_pc_hi_latched_q   <= 32'd0;
        end else begin
            // Continuous glitch-free telemetry refresh from clk_cpu
            snap_ack_main_s1_q <= snap_ack_cpu_q;
            snap_ack_main_s2_q <= snap_ack_main_s1_q;
            if (snap_ack_main_s2_q == snap_req_main_q) begin
                mcycle_main_q        <= snap_mcycle_cpu_q;
                minstret_main_q      <= snap_minstret_cpu_q;
                tx_ovf_main_q        <= snap_tx_ovf_cpu_q;
                dram_err_main_q      <= snap_dram_err_cpu_q;
                blk_err_main_q       <= snap_blk_err_cpu_q;
                diag_main_q          <= snap_diag_cpu_q;
                dbg_pc_main_q        <= snap_dbg_pc_cpu_q;
                dbg_core_stat_main_q <= snap_dbg_core_stat_cpu_q;
                dbg_mem_stat_main_q  <= snap_dbg_mem_stat_cpu_q;
                snap_req_main_q      <= !snap_req_main_q;
            end

            // Write channel
            if (b_valid_q && s_ocl_bready_i) begin
                b_valid_q <= 1'b0;
            end
            if (wr_exec) begin
                aw_hold_q <= 1'b0;
                w_hold_q  <= 1'b0;
                b_valid_q <= 1'b1;
                case (wr_word)
                    6'h00: begin
                        ocl_cpu_rst_q <= wr_data[0];
                        frontend_en_q <= wr_data[1];
                    end
                    6'h05: blk_cap_q[31:0]  <= wr_data;
                    6'h06: blk_cap_q[63:32] <= wr_data;
                    default: ;
                endcase
            end else begin
                if (aw_take) begin aw_hold_q <= 1'b1; aw_word_q <= s_ocl_awaddr_i[7:2]; end
                if (w_take)  begin w_hold_q  <= 1'b1; w_data_q  <= s_ocl_wdata_i;       end
            end

            // Read channel
            if (r_valid_q && s_ocl_rready_i) begin
                r_valid_q <= 1'b0;
            end
            if (rd_exec) begin
                r_valid_q <= 1'b1;
                case (s_ocl_araddr_i[7:2])
                    6'h00: r_data_q <= {30'd0, frontend_en_q, ocl_cpu_rst_q};
                    // REG_STAT (0x04): pure clk_main_i domain status (zero unsynced CDC!)
                    // [0]=cpu_rst, [1]=mmcm_locked, [2]=ddr_ready, [3]=blk_idle,
                    // [4]=tx_empty, [5]=tx_full_main, [6]=dram_idle, [7]=rx_full_main,
                    // [15:8]=NUM_HARTS, [30:16]=tx_fifo_rd_count
                    6'h01: r_data_q <= {1'b0, tx_fifo_rd_count,
                                        8'(NUM_HARTS),
                                        !rx_fifo_wr_ready, dram_idle_main_i,
                                        (tx_fifo_rd_count >= 15'd16384), tx_fifo_rd_empty,
                                        blk_idle_main_i, ddr_ready_i,
                                        mmcm_locked_i, cpu_rst_main_o};
                    6'h02: r_data_q <= tx_fifo_rd_valid ? {1'b1, 23'd0, tx_fifo_rd_data} : 32'd0;
                    6'h04: r_data_q <= tx_ovf_main_q;
                    6'h05: r_data_q <= blk_cap_q[31:0];
                    6'h06: r_data_q <= blk_cap_q[63:32];
                    6'h07: r_data_q <= dram_err_main_q;
                    6'h08: r_data_q <= blk_err_main_q;
                    6'h09: begin
                        r_data_q            <= mcycle_main_q[31:0];
                        mcycle_hi_latched_q <= mcycle_main_q[63:32];
                    end
                    6'h0A: r_data_q <= mcycle_hi_latched_q;
                    6'h0B: begin
                        r_data_q              <= minstret_main_q[31:0];
                        minstret_hi_latched_q <= minstret_main_q[63:32];
                    end
                    6'h0C: r_data_q <= minstret_hi_latched_q;
                    6'h0D: r_data_q <= SHELL_MAGIC;
                    6'h0E: r_data_q <= {24'd0, diag_main_q};
                    // Errata E3: Read-only Hart 0 Debug-Tap (0x40..0x4C)
                    6'h10: begin
                        r_data_q            <= dbg_pc_main_q[31:0];
                        dbg_pc_hi_latched_q <= dbg_pc_main_q[63:32];
                    end
                    6'h11: r_data_q <= dbg_pc_hi_latched_q;
                    6'h12: r_data_q <= dbg_core_stat_main_q;
                    6'h13: r_data_q <= dbg_mem_stat_main_q;
                    default: r_data_q <= 32'd0;
                endcase
            end
        end
    end

endmodule

`endif // FURSOY_FPGA_OCL_UART_CTRL_SV
