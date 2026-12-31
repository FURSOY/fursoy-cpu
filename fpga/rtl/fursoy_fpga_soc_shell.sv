`ifndef FURSOY_FPGA_SOC_SHELL_SV
`define FURSOY_FPGA_SOC_SHELL_SV

// =============================================================================
// Fursoy Slice-3.5 AWS F2-Compatible FPGA SoC Shell Top-Level
// =============================================================================
// - Instantiates 100% UNMODIFIED frozen fursoy_s2_soc (NUM_HARTS = 1 or 2,
//   strictly SMP_COHERENCE_EN = 1'b1 per Invariant I35-1 & fursoy_s2_soc.sv:628).
// - Bridges:
//     * s_ocl_*  (32b AXI4-Lite @ clk_main_i) -> OCL control + 16 KiB TX / 4 KiB RX UART
//     * s_pcis_* (512b AXI4 @ clk_main_i, M0) -> Host DDR load/dump (cpu_rst == 1 only)
//     * m_ddr_*  (512b AXI4 @ clk_main_i, S0) -> Single 64 GiB sh_ddr.sv slave port
// - Compiles frozen rtl/** with -DFURSOY_S3_SRAM_MACROS_SV -DFURSOY_SYNTH_SRAM_BB
//   and links fpga/rtl/fursoy_s3_sram_macros_fpga.sv (zero edits to rtl/**).
// =============================================================================

`include "fursoy_s2_soc.sv"
`include "fursoy_fpga_dram_axi_bridge.sv"
`include "fursoy_fpga_blk_axi_bridge.sv"
`include "fursoy_fpga_axi_xbar_3to1.sv"
`include "fursoy_fpga_ocl_uart_ctrl.sv"

module fursoy_fpga_soc_shell #(
    parameter int unsigned NUM_HARTS = 2,
    parameter logic [63:0] DRAM_SIZE = 64'h0000_0000_8000_0000, // 2 GiB FPGA DRAM (S4-M4)
    parameter int unsigned M_ID_W    = 4,
    parameter int unsigned S_ID_W    = M_ID_W + 2
) (
    // Main AWS F2 shell clock domain (250 MHz)
    input  logic              clk_main_i,
    input  logic              rst_main_i,

    // Local MMCM CPU clock domain (16.67 - 50 MHz from clk_hbm_ref = 100 MHz)
    input  logic              clk_cpu_i,
    input  logic              mmcm_locked_i,
    input  logic              ddr_ready_i,

    // Small Shell BAR0 OCL AXI4-Lite Slave (32-bit)
    input  logic              s_ocl_awvalid_i,
    output logic              s_ocl_awready_o,
    input  logic [31:0]       s_ocl_awaddr_i,
    input  logic              s_ocl_wvalid_i,
    output logic              s_ocl_wready_o,
    input  logic [31:0]       s_ocl_wdata_i,
    input  logic [3:0]        s_ocl_wstrb_i,
    output logic              s_ocl_bvalid_o,
    input  logic              s_ocl_bready_i,
    output logic [1:0]        s_ocl_bresp_o,
    input  logic              s_ocl_arvalid_i,
    output logic              s_ocl_arready_o,
    input  logic [31:0]       s_ocl_araddr_i,
    output logic              s_ocl_rvalid_o,
    input  logic              s_ocl_rready_i,
    output logic [31:0]       s_ocl_rdata_o,
    output logic [1:0]        s_ocl_rresp_o,

    // Small Shell BAR4 PCIS 512-bit AXI4 Slave (Host M0 -> 3:1 Xbar; cpu_rst == 1 only)
    input  logic              s_pcis_awvalid_i,
    output logic              s_pcis_awready_o,
    input  logic [M_ID_W-1:0] s_pcis_awid_i,
    input  logic [63:0]       s_pcis_awaddr_i,
    input  logic [7:0]        s_pcis_awlen_i,
    input  logic [2:0]        s_pcis_awsize_i,
    input  logic [1:0]        s_pcis_awburst_i,
    input  logic              s_pcis_wvalid_i,
    output logic              s_pcis_wready_o,
    input  logic [511:0]      s_pcis_wdata_i,
    input  logic [63:0]       s_pcis_wstrb_i,
    input  logic              s_pcis_wlast_i,
    output logic              s_pcis_bvalid_o,
    input  logic              s_pcis_bready_i,
    output logic [M_ID_W-1:0] s_pcis_bid_o,
    output logic [1:0]        s_pcis_bresp_o,
    input  logic              s_pcis_arvalid_i,
    output logic              s_pcis_arready_o,
    input  logic [M_ID_W-1:0] s_pcis_arid_i,
    input  logic [63:0]       s_pcis_araddr_i,
    input  logic [7:0]        s_pcis_arlen_i,
    input  logic [2:0]        s_pcis_arsize_i,
    input  logic [1:0]        s_pcis_arburst_i,
    output logic              s_pcis_rvalid_o,
    input  logic              s_pcis_rready_i,
    output logic [M_ID_W-1:0] s_pcis_rid_o,
    output logic [511:0]      s_pcis_rdata_o,
    output logic [1:0]        s_pcis_rresp_o,
    output logic              s_pcis_rlast_o,

    // Single 512-bit AXI4 Master -> AWS F2 sh_ddr.sv (SLR2)
    output logic              m_ddr_awvalid_o,
    input  logic              m_ddr_awready_i,
    output logic [S_ID_W-1:0] m_ddr_awid_o,
    output logic [63:0]       m_ddr_awaddr_o,
    output logic [7:0]        m_ddr_awlen_o,
    output logic [2:0]        m_ddr_awsize_o,
    output logic [1:0]        m_ddr_awburst_o,
    output logic              m_ddr_wvalid_o,
    input  logic              m_ddr_wready_i,
    output logic [511:0]      m_ddr_wdata_o,
    output logic [63:0]       m_ddr_wstrb_o,
    output logic              m_ddr_wlast_o,
    input  logic              m_ddr_bvalid_i,
    output logic              m_ddr_bready_o,
    input  logic [S_ID_W-1:0] m_ddr_bid_i,
    input  logic [1:0]        m_ddr_bresp_i,
    output logic              m_ddr_arvalid_o,
    input  logic              m_ddr_arready_i,
    output logic [S_ID_W-1:0] m_ddr_arid_o,
    output logic [63:0]       m_ddr_araddr_o,
    output logic [7:0]        m_ddr_arlen_o,
    output logic [2:0]        m_ddr_arsize_o,
    output logic [1:0]        m_ddr_arburst_o,
    input  logic              m_ddr_rvalid_i,
    output logic              m_ddr_rready_o,
    input  logic [S_ID_W-1:0] m_ddr_rid_i,
    input  logic [511:0]      m_ddr_rdata_i,
    input  logic [1:0]        m_ddr_rresp_i,
    input  logic              m_ddr_rlast_i,

    // Diagnostic exports
    output logic              diag_cpu_rst_o,
    output logic              diag_dram_idle_o,
    output logic              diag_blk_idle_o,
    output logic [31:0]       diag_tx_ovf_cnt_o,
    output logic [63:0]       diag_hart0_mcycle_o,
    output logic [63:0]       diag_hart0_minstret_o
);
    localparam int unsigned HART_W = (NUM_HARTS > 1) ? $clog2(NUM_HARTS) : 1;

    // =========================================================================
    // 1. Synchronized Control & Reset Distribution (clk_main -> clk_cpu)
    // =========================================================================
    logic        cpu_rst_main;
    logic        frontend_en_main;
    logic [63:0] blk_cap_main;
    logic        dram_idle_main;
    logic        blk_idle_main;
    logic [31:0] tx_ovf_main;

    // Register combined main-domain reset control into a pure flop before the
    // clk_main_i -> clk_cpu_i 2-FF synchronizer (eliminates S35-M2 Vivado CDC-10).
    logic cpu_rst_n_main_q;
    always_ff @(posedge clk_main_i) begin
        if (rst_main_i) begin
            cpu_rst_n_main_q <= 1'b0;
        end else begin
            cpu_rst_n_main_q <= !cpu_rst_main;
        end
    end

    // Active-low 2-FF reset synchronizer: naturally powers up to 0 (rst_cpu=1) at t=0
    // in both UltraScale+ GSR (INIT=0) and Verilator (--x-initial 0), zero async-net hazards.
    (* ASYNC_REG = "TRUE" *) logic rst_cpu_n_s1_q, rst_cpu_n_s2_q;
    (* ASYNC_REG = "TRUE" *) logic fe_cpu_s1_q,    fe_cpu_s2_q;

    always_ff @(posedge clk_cpu_i) begin
        rst_cpu_n_s1_q <= cpu_rst_n_main_q;
        rst_cpu_n_s2_q <= rst_cpu_n_s1_q;
        fe_cpu_s1_q    <= frontend_en_main;
        fe_cpu_s2_q    <= fe_cpu_s1_q;
    end
    wire rst_cpu       = !rst_cpu_n_s2_q;
    wire fe_en_cpu     = fe_cpu_s2_q;
    // Unlock M0 PCIS strictly AFTER cpu_rst_main == 1 AND both M1/M2 AXI4 bridges have cleanly drained!
    // Errata E5 (v1.4): Register in clk_main_i (1-cycle 4 ns lag vs >=100 ns cpu_rst CDC release) to
    // split the 9-LUT dram_idle_main -> u_axi_xbar -> static PCIS boundary path and sever AWS's
    // cl_sh_status_vled[4] -through false-path constraint (Physopt 32-894) from the downstream
    // u_axi_xbar/PCIS timing cone.
    logic m0_pcis_enable_main_q;
    always_ff @(posedge clk_main_i) begin
        if (rst_main_i) begin
            m0_pcis_enable_main_q <= 1'b0;
        end else begin
            m0_pcis_enable_main_q <= cpu_rst_main && dram_idle_main && blk_idle_main;
        end
    end

    // blk_cap_main is configured strictly while cpu_rst_main == 1 -> static before reset release
    logic [63:0] blk_cap_cpu_q;
    always_ff @(posedge clk_cpu_i) begin
        if (rst_cpu) begin
            blk_cap_cpu_q <= blk_cap_main;
        end
    end

    assign diag_cpu_rst_o    = cpu_rst_main;
    assign diag_dram_idle_o  = dram_idle_main;
    assign diag_blk_idle_o   = blk_idle_main;
    assign diag_tx_ovf_cnt_o = tx_ovf_main;

    // =========================================================================
    // 2. Frozen fursoy_s2_soc Instance (SMP_COHERENCE_EN = 1'b1 Mandatory)
    // =========================================================================
    logic              uart_tx_valid;
    logic [7:0]        uart_tx_data;
    logic              uart_rx_valid;
    logic [7:0]        uart_rx_data;
    logic              uart_rx_ready;

    logic              dram_req_valid, dram_req_ready, dram_req_write;
    logic [49:0]       dram_req_addr;
    logic [511:0]      dram_req_wdata;
    logic [HART_W-1:0] dram_req_hart;
    logic [2:0]        dram_req_mid;
    logic [1:0]        dram_req_tag;
    logic              dram_rd_rsp_valid, dram_rd_rsp_ready, dram_rd_rsp_error;
    logic [2:0]        dram_rd_rsp_mid;
    logic [1:0]        dram_rd_rsp_tag;
    logic [511:0]      dram_rd_rsp_data;
    logic              dram_wr_rsp_valid;

    logic              blk_req_valid, blk_req_write, blk_req_flush, blk_req_ready;
    logic [63:0]       blk_req_sector;
    logic [2:0]        blk_req_beat;
    logic [511:0]      blk_req_wdata;
    logic              blk_rsp_valid, blk_rsp_error;
    logic [511:0]      blk_rsp_rdata;

    logic [1:0]            retire_valid   [NUM_HARTS];
    logic [63:0]           retire_pc      [NUM_HARTS][1:0];
    logic [NUM_HARTS-1:0]  retire_exc;
    logic [1:0]            csr_priv       [NUM_HARTS];
    logic [63:0]           csr_mstatus    [NUM_HARTS];
    logic [63:0]           csr_mie        [NUM_HARTS];
    logic [63:0]           csr_mip        [NUM_HARTS];
    logic [63:0]           csr_mcause     [NUM_HARTS];
    logic [63:0]           csr_mepc       [NUM_HARTS];
    logic [63:0]           csr_scause     [NUM_HARTS];
    logic [63:0]           csr_sepc       [NUM_HARTS];
    logic [NUM_HARTS-1:0]  wfi_sleep;
    logic [63:0]           hart_mcycle    [NUM_HARTS];
    logic [63:0]           hart_minstret  [NUM_HARTS];
    logic [NUM_HARTS-1:0]  diag_irq_t, diag_irq_s, diag_irq_e, diag_irq_se;
    logic                  diag_uart_irq, diag_virtio_irq;
    logic [63:0]           hart0_dbg_pc;
    logic [31:0]           hart0_dbg_core_stat;
    logic [31:0]           hart0_dbg_mem_stat;

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_soc_diag = &{1'b0, dram_req_hart, diag_irq_t, diag_irq_s,
                              diag_irq_e, diag_irq_se, diag_uart_irq, diag_virtio_irq,
                              retire_valid[0], retire_pc[0][0], retire_pc[0][1],
                              csr_priv[0], csr_mstatus[0], csr_mie[0], csr_mip[0],
                              csr_mcause[0], csr_mepc[0], csr_scause[0], csr_sepc[0]};
    /* verilator lint_on UNUSEDSIGNAL */

    assign diag_hart0_mcycle_o   = hart_mcycle[0];
    assign diag_hart0_minstret_o = hart_minstret[0];

    fursoy_s2_soc #(
        .NUM_HARTS        (NUM_HARTS),
        .SMP_COHERENCE_EN (1'b1),
        .DRAM_SIZE        (DRAM_SIZE)
    ) u_soc (
        .clk_i                  (clk_cpu_i),
        .rst_i                  (rst_cpu),
        .frontend_en_i          (fe_en_cpu),

        .irq_sources_i          (32'd0),
        .irq_external_i         ({NUM_HARTS{1'b0}}),
        .uart_tx_valid_o        (uart_tx_valid),
        .uart_tx_data_o         (uart_tx_data),
        .uart_rx_valid_i        (uart_rx_valid),
        .uart_rx_data_i         (uart_rx_data),
        .uart_rx_ready_o        (uart_rx_ready),

        .dram_req_valid_o       (dram_req_valid),
        .dram_req_ready_i       (dram_req_ready),
        .dram_req_write_o       (dram_req_write),
        .dram_req_addr_o        (dram_req_addr),
        .dram_req_wdata_o       (dram_req_wdata),
        .dram_req_hart_o        (dram_req_hart),
        .dram_req_mid_o         (dram_req_mid),
        .dram_req_tag_o         (dram_req_tag),

        .dram_rd_rsp_valid_i    (dram_rd_rsp_valid),
        .dram_rd_rsp_ready_o    (dram_rd_rsp_ready),
        .dram_rd_rsp_hart_i     ({HART_W{1'b0}}),
        .dram_rd_rsp_mid_i      (dram_rd_rsp_mid),
        .dram_rd_rsp_tag_i      (dram_rd_rsp_tag),
        .dram_rd_rsp_data_i     (dram_rd_rsp_data),
        .dram_rd_rsp_error_i    (dram_rd_rsp_error),

        .dram_wr_rsp_valid_i    (dram_wr_rsp_valid),
        .dram_wr_rsp_hart_i     ({HART_W{1'b0}}),

        .blk_capacity_sectors_i (blk_cap_cpu_q),
        .blk_req_valid_o        (blk_req_valid),
        .blk_req_write_o        (blk_req_write),
        .blk_req_flush_o        (blk_req_flush),
        .blk_req_sector_o       (blk_req_sector),
        .blk_req_beat_o         (blk_req_beat),
        .blk_req_wdata_o        (blk_req_wdata),
        .blk_req_ready_i        (blk_req_ready),
        .blk_rsp_valid_i        (blk_rsp_valid),
        .blk_rsp_rdata_i        (blk_rsp_rdata),
        .blk_rsp_error_i        (blk_rsp_error),

        .retire_valid_o         (retire_valid),
        .retire_pc_o            (retire_pc),
        .retire_exception_o     (retire_exc),
        .csr_priv_mode_o        (csr_priv),
        .csr_mstatus_o          (csr_mstatus),
        .csr_mie_o              (csr_mie),
        .csr_mip_o              (csr_mip),
        .csr_mcause_o           (csr_mcause),
        .csr_mepc_o             (csr_mepc),
        .csr_scause_o           (csr_scause),
        .csr_sepc_o             (csr_sepc),
        .wfi_sleep_o            (wfi_sleep),
        .mcycle_o               (hart_mcycle),
        .minstret_o             (hart_minstret),

        .diag_irq_timer_o       (diag_irq_t),
        .diag_irq_software_o    (diag_irq_s),
        .diag_irq_external_o    (diag_irq_e),
        .diag_irq_seip_o        (diag_irq_se),
        .diag_uart_irq_o        (diag_uart_irq),
        .diag_virtio_irq_o      (diag_virtio_irq),
        .dbg_hart0_pc_o         (hart0_dbg_pc),
        .dbg_hart0_core_stat_o  (hart0_dbg_core_stat),
        .dbg_hart0_mem_stat_o   (hart0_dbg_mem_stat)
    );

    // =========================================================================
    // 3. M1 (DRAM) & M2 (VirtIO-blk) AXI4 CDC Bridges -> 3-to-1 Xbar -> sh_ddr
    // =========================================================================
    logic              m1_awvalid, m1_awready, m1_wvalid, m1_wready, m1_wlast;
    logic [M_ID_W-1:0] m1_awid, m1_bid, m1_arid, m1_rid;
    logic [63:0]       m1_awaddr, m1_araddr, m1_wstrb;
    logic [7:0]        m1_awlen, m1_arlen;
    logic [2:0]        m1_awsize, m1_arsize;
    logic [1:0]        m1_awburst, m1_arburst, m1_bresp, m1_rresp;
    logic [511:0]      m1_wdata, m1_rdata;
    logic              m1_bvalid, m1_bready, m1_arvalid, m1_arready, m1_rvalid, m1_rready, m1_rlast;
    logic [31:0]       dram_err_cnt_cpu;

    fursoy_fpga_dram_axi_bridge #(
        .CPU_DRAM_SIZE (DRAM_SIZE),
        .AXI_ID_W      (M_ID_W)
    ) u_dram_bridge (
        .clk_cpu_i           (clk_cpu_i),
        .rst_cpu_i           (rst_cpu),
        .dram_req_valid_i    (dram_req_valid),
        .dram_req_ready_o    (dram_req_ready),
        .dram_req_write_i    (dram_req_write),
        .dram_req_addr_i     (dram_req_addr),
        .dram_req_wdata_i    (dram_req_wdata),
        .dram_req_mid_i      (dram_req_mid),
        .dram_req_tag_i      (dram_req_tag),
        .dram_rd_rsp_valid_o (dram_rd_rsp_valid),
        .dram_rd_rsp_ready_i (dram_rd_rsp_ready),
        .dram_rd_rsp_mid_o   (dram_rd_rsp_mid),
        .dram_rd_rsp_tag_o   (dram_rd_rsp_tag),
        .dram_rd_rsp_data_o  (dram_rd_rsp_data),
        .dram_rd_rsp_error_o (dram_rd_rsp_error),
        .dram_wr_rsp_valid_o (dram_wr_rsp_valid),
        .clk_main_i          (clk_main_i),
        .rst_main_i          (rst_main_i),
        .soft_rst_main_i     (cpu_rst_main),
        .m_axi_awvalid_o     (m1_awvalid),
        .m_axi_awready_i     (m1_awready),
        .m_axi_awid_o        (m1_awid),
        .m_axi_awaddr_o      (m1_awaddr),
        .m_axi_awlen_o       (m1_awlen),
        .m_axi_awsize_o      (m1_awsize),
        .m_axi_awburst_o     (m1_awburst),
        .m_axi_wvalid_o      (m1_wvalid),
        .m_axi_wready_i      (m1_wready),
        .m_axi_wdata_o       (m1_wdata),
        .m_axi_wstrb_o       (m1_wstrb),
        .m_axi_wlast_o       (m1_wlast),
        .m_axi_bvalid_i      (m1_bvalid),
        .m_axi_bready_o      (m1_bready),
        .m_axi_bid_i         (m1_bid),
        .m_axi_bresp_i       (m1_bresp),
        .m_axi_arvalid_o     (m1_arvalid),
        .m_axi_arready_i     (m1_arready),
        .m_axi_arid_o        (m1_arid),
        .m_axi_araddr_o      (m1_araddr),
        .m_axi_arlen_o       (m1_arlen),
        .m_axi_arsize_o      (m1_arsize),
        .m_axi_arburst_o     (m1_arburst),
        .m_axi_rvalid_i      (m1_rvalid),
        .m_axi_rready_o      (m1_rready),
        .m_axi_rid_i         (m1_rid),
        .m_axi_rdata_i       (m1_rdata),
        .m_axi_rresp_i       (m1_rresp),
        .m_axi_rlast_i       (m1_rlast),
        .dram_idle_main_o    (dram_idle_main),
        .err_cnt_cpu_o       (dram_err_cnt_cpu)
    );

    logic              m2_awvalid, m2_awready, m2_wvalid, m2_wready, m2_wlast;
    logic [M_ID_W-1:0] m2_awid, m2_bid, m2_arid, m2_rid;
    logic [63:0]       m2_awaddr, m2_araddr, m2_wstrb;
    logic [7:0]        m2_awlen, m2_arlen;
    logic [2:0]        m2_awsize, m2_arsize;
    logic [1:0]        m2_awburst, m2_arburst, m2_bresp, m2_rresp;
    logic [511:0]      m2_wdata, m2_rdata;
    logic              m2_bvalid, m2_bready, m2_arvalid, m2_arready, m2_rvalid, m2_rready, m2_rlast;
    logic [31:0]       blk_err_cnt_cpu;

    fursoy_fpga_blk_axi_bridge #(.AXI_ID_W(M_ID_W)) u_blk_bridge (
        .clk_cpu_i              (clk_cpu_i),
        .rst_cpu_i              (rst_cpu),
        .blk_capacity_sectors_i (blk_cap_cpu_q),
        .blk_req_valid_i        (blk_req_valid),
        .blk_req_write_i        (blk_req_write),
        .blk_req_flush_i        (blk_req_flush),
        .blk_req_sector_i       (blk_req_sector),
        .blk_req_beat_i         (blk_req_beat),
        .blk_req_wdata_i        (blk_req_wdata),
        .blk_req_ready_o        (blk_req_ready),
        .blk_rsp_valid_o        (blk_rsp_valid),
        .blk_rsp_rdata_o        (blk_rsp_rdata),
        .blk_rsp_error_o        (blk_rsp_error),
        .clk_main_i             (clk_main_i),
        .rst_main_i             (rst_main_i),
        .soft_rst_main_i        (cpu_rst_main),
        .m_axi_awvalid_o        (m2_awvalid),
        .m_axi_awready_i        (m2_awready),
        .m_axi_awid_o           (m2_awid),
        .m_axi_awaddr_o         (m2_awaddr),
        .m_axi_awlen_o          (m2_awlen),
        .m_axi_awsize_o         (m2_awsize),
        .m_axi_awburst_o        (m2_awburst),
        .m_axi_wvalid_o         (m2_wvalid),
        .m_axi_wready_i         (m2_wready),
        .m_axi_wdata_o          (m2_wdata),
        .m_axi_wstrb_o          (m2_wstrb),
        .m_axi_wlast_o          (m2_wlast),
        .m_axi_bvalid_i         (m2_bvalid),
        .m_axi_bready_o         (m2_bready),
        .m_axi_bid_i            (m2_bid),
        .m_axi_bresp_i          (m2_bresp),
        .m_axi_arvalid_o        (m2_arvalid),
        .m_axi_arready_i        (m2_arready),
        .m_axi_arid_o           (m2_arid),
        .m_axi_araddr_o         (m2_araddr),
        .m_axi_arlen_o          (m2_arlen),
        .m_axi_arsize_o         (m2_arsize),
        .m_axi_arburst_o        (m2_arburst),
        .m_axi_rvalid_i         (m2_rvalid),
        .m_axi_rready_o         (m2_rready),
        .m_axi_rid_i            (m2_rid),
        .m_axi_rdata_i          (m2_rdata),
        .m_axi_rresp_i          (m2_rresp),
        .m_axi_rlast_i          (m2_rlast),
        .blk_idle_main_o        (blk_idle_main),
        .err_cnt_cpu_o          (blk_err_cnt_cpu)
    );

    fursoy_fpga_axi_xbar_3to1 #(.M_ID_W(M_ID_W), .S_ID_W(S_ID_W)) u_axi_xbar (
        .clk_i            (clk_main_i),
        .rst_i            (rst_main_i),
        .cpu_rst_active_i (m0_pcis_enable_main_q),

        .m0_awvalid_i     (s_pcis_awvalid_i),
        .m0_awready_o     (s_pcis_awready_o),
        .m0_awid_i        (s_pcis_awid_i),
        .m0_awaddr_i      (s_pcis_awaddr_i),
        .m0_awlen_i       (s_pcis_awlen_i),
        .m0_awsize_i      (s_pcis_awsize_i),
        .m0_awburst_i     (s_pcis_awburst_i),
        .m0_wvalid_i      (s_pcis_wvalid_i),
        .m0_wready_o      (s_pcis_wready_o),
        .m0_wdata_i       (s_pcis_wdata_i),
        .m0_wstrb_i       (s_pcis_wstrb_i),
        .m0_wlast_i       (s_pcis_wlast_i),
        .m0_bvalid_o      (s_pcis_bvalid_o),
        .m0_bready_i      (s_pcis_bready_i),
        .m0_bid_o         (s_pcis_bid_o),
        .m0_bresp_o       (s_pcis_bresp_o),
        .m0_arvalid_i     (s_pcis_arvalid_i),
        .m0_arready_o     (s_pcis_arready_o),
        .m0_arid_i        (s_pcis_arid_i),
        .m0_araddr_i      (s_pcis_araddr_i),
        .m0_arlen_i       (s_pcis_arlen_i),
        .m0_arsize_i      (s_pcis_arsize_i),
        .m0_arburst_i     (s_pcis_arburst_i),
        .m0_rvalid_o      (s_pcis_rvalid_o),
        .m0_rready_i      (s_pcis_rready_i),
        .m0_rid_o         (s_pcis_rid_o),
        .m0_rdata_o       (s_pcis_rdata_o),
        .m0_rresp_o       (s_pcis_rresp_o),
        .m0_rlast_o       (s_pcis_rlast_o),

        .m1_awvalid_i     (m1_awvalid),
        .m1_awready_o     (m1_awready),
        .m1_awid_i        (m1_awid),
        .m1_awaddr_i      (m1_awaddr),
        .m1_awlen_i       (m1_awlen),
        .m1_awsize_i      (m1_awsize),
        .m1_awburst_i     (m1_awburst),
        .m1_wvalid_i      (m1_wvalid),
        .m1_wready_o      (m1_wready),
        .m1_wdata_i       (m1_wdata),
        .m1_wstrb_i       (m1_wstrb),
        .m1_wlast_i       (m1_wlast),
        .m1_bvalid_o      (m1_bvalid),
        .m1_bready_i      (m1_bready),
        .m1_bid_o         (m1_bid),
        .m1_bresp_o       (m1_bresp),
        .m1_arvalid_i     (m1_arvalid),
        .m1_arready_o     (m1_arready),
        .m1_arid_i        (m1_arid),
        .m1_araddr_i      (m1_araddr),
        .m1_arlen_i       (m1_arlen),
        .m1_arsize_i      (m1_arsize),
        .m1_arburst_i     (m1_arburst),
        .m1_rvalid_o      (m1_rvalid),
        .m1_rready_i      (m1_rready),
        .m1_rid_o         (m1_rid),
        .m1_rdata_o       (m1_rdata),
        .m1_rresp_o       (m1_rresp),
        .m1_rlast_o       (m1_rlast),

        .m2_awvalid_i     (m2_awvalid),
        .m2_awready_o     (m2_awready),
        .m2_awid_i        (m2_awid),
        .m2_awaddr_i      (m2_awaddr),
        .m2_awlen_i       (m2_awlen),
        .m2_awsize_i      (m2_awsize),
        .m2_awburst_i     (m2_awburst),
        .m2_wvalid_i      (m2_wvalid),
        .m2_wready_o      (m2_wready),
        .m2_wdata_i       (m2_wdata),
        .m2_wstrb_i       (m2_wstrb),
        .m2_wlast_i       (m2_wlast),
        .m2_bvalid_o      (m2_bvalid),
        .m2_bready_i      (m2_bready),
        .m2_bid_o         (m2_bid),
        .m2_bresp_o       (m2_bresp),
        .m2_arvalid_i     (m2_arvalid),
        .m2_arready_o     (m2_arready),
        .m2_arid_i        (m2_arid),
        .m2_araddr_i      (m2_araddr),
        .m2_arlen_i       (m2_arlen),
        .m2_arsize_i      (m2_arsize),
        .m2_arburst_i     (m2_arburst),
        .m2_rvalid_o      (m2_rvalid),
        .m2_rready_i      (m2_rready),
        .m2_rid_o         (m2_rid),
        .m2_rdata_o       (m2_rdata),
        .m2_rresp_o       (m2_rresp),
        .m2_rlast_o       (m2_rlast),

        .s_awvalid_o      (m_ddr_awvalid_o),
        .s_awready_i      (m_ddr_awready_i),
        .s_awid_o         (m_ddr_awid_o),
        .s_awaddr_o       (m_ddr_awaddr_o),
        .s_awlen_o        (m_ddr_awlen_o),
        .s_awsize_o       (m_ddr_awsize_o),
        .s_awburst_o      (m_ddr_awburst_o),
        .s_wvalid_o       (m_ddr_wvalid_o),
        .s_wready_i       (m_ddr_wready_i),
        .s_wdata_o        (m_ddr_wdata_o),
        .s_wstrb_o        (m_ddr_wstrb_o),
        .s_wlast_o        (m_ddr_wlast_o),
        .s_bvalid_i       (m_ddr_bvalid_i),
        .s_bready_o       (m_ddr_bready_o),
        .s_bid_i          (m_ddr_bid_i),
        .s_bresp_i        (m_ddr_bresp_i),
        .s_arvalid_o      (m_ddr_arvalid_o),
        .s_arready_i      (m_ddr_arready_i),
        .s_arid_o         (m_ddr_arid_o),
        .s_araddr_o       (m_ddr_araddr_o),
        .s_arlen_o        (m_ddr_arlen_o),
        .s_arsize_o       (m_ddr_arsize_o),
        .s_arburst_o      (m_ddr_arburst_o),
        .s_rvalid_i       (m_ddr_rvalid_i),
        .s_rready_o       (m_ddr_rready_o),
        .s_rid_i          (m_ddr_rid_i),
        .s_rdata_i        (m_ddr_rdata_i),
        .s_rresp_i        (m_ddr_rresp_i),
        .s_rlast_i        (m_ddr_rlast_i)
    );

    // =========================================================================
    // 4. OCL AXI4-Lite Control & UART Console Bridge
    // =========================================================================
    fursoy_fpga_ocl_uart_ctrl #(.NUM_HARTS(NUM_HARTS)) u_ocl_ctrl (
        .clk_main_i                  (clk_main_i),
        .rst_main_i                  (rst_main_i),
        .s_ocl_awvalid_i             (s_ocl_awvalid_i),
        .s_ocl_awready_o             (s_ocl_awready_o),
        .s_ocl_awaddr_i              (s_ocl_awaddr_i),
        .s_ocl_wvalid_i              (s_ocl_wvalid_i),
        .s_ocl_wready_o              (s_ocl_wready_o),
        .s_ocl_wdata_i               (s_ocl_wdata_i),
        .s_ocl_wstrb_i               (s_ocl_wstrb_i),
        .s_ocl_bvalid_o              (s_ocl_bvalid_o),
        .s_ocl_bready_i              (s_ocl_bready_i),
        .s_ocl_bresp_o               (s_ocl_bresp_o),
        .s_ocl_arvalid_i             (s_ocl_arvalid_i),
        .s_ocl_arready_o             (s_ocl_arready_o),
        .s_ocl_araddr_i              (s_ocl_araddr_i),
        .s_ocl_rvalid_o              (s_ocl_rvalid_o),
        .s_ocl_rready_i              (s_ocl_rready_i),
        .s_ocl_rdata_o               (s_ocl_rdata_o),
        .s_ocl_rresp_o               (s_ocl_rresp_o),
        .mmcm_locked_i               (mmcm_locked_i),
        .ddr_ready_i                 (ddr_ready_i),
        .dram_idle_main_i            (dram_idle_main),
        .blk_idle_main_i             (blk_idle_main),
        .cpu_rst_main_o              (cpu_rst_main),
        .frontend_en_main_o          (frontend_en_main),
        .blk_capacity_sectors_main_o (blk_cap_main),
        .tx_overflow_cnt_main_o      (tx_ovf_main),
        .clk_cpu_i                   (clk_cpu_i),
        .rst_cpu_i                   (rst_cpu),
        .uart_tx_valid_i             (uart_tx_valid),
        .uart_tx_data_i              (uart_tx_data),
        .uart_rx_valid_o             (uart_rx_valid),
        .uart_rx_data_o              (uart_rx_data),
        .uart_rx_ready_i             (uart_rx_ready),
        .hart0_mcycle_cpu_i          (hart_mcycle[0]),
        .hart0_minstret_cpu_i        (hart_minstret[0]),
        .dram_err_cnt_cpu_i          (dram_err_cnt_cpu),
        .blk_err_cnt_cpu_i           (blk_err_cnt_cpu),
        .wfi_sleep_cpu_i             (wfi_sleep),
        .retire_exc_cpu_i            (retire_exc),
        .hart0_dbg_pc_cpu_i          (hart0_dbg_pc),
        .hart0_dbg_core_stat_cpu_i   (hart0_dbg_core_stat),
        .hart0_dbg_mem_stat_cpu_i    (hart0_dbg_mem_stat)
    );

endmodule

`endif // FURSOY_FPGA_SOC_SHELL_SV
