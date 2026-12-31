// =============================================================================
// Fursoy Slice-3.5 AWS EC2 F2 Small Shell Custom Logic Top-Level (cl_fursoy)
// =============================================================================
// - Targets AWS EC2 F2 (AMD Virtex UltraScale+ HBM xcvu47p-fsvh2892-2-e)
//   SMALL_SHELL (~88% CL available; PCIS/OCL in SLR1, sh_ddr in SLR2).
// - Pinned upstream AWS F2 HDK commit: e023d3b325a1c2215f30a16d7865322daa820929.
// - Instantiates:
//     1. Local MMCME4_ADV driven from clk_hbm_ref (100 MHz -> 1000 MHz VCO ->
//        clk_cpu = 25 MHz default, parameterized for 40/25/20/16.67 MHz) with
//        2-FF (* ASYNC_REG = "TRUE" *) mmcm_locked sync into clk_main_a0.
//     2. Frozen Slice-3 SoC inside fursoy_fpga_soc_shell (NUM_HARTS = 1 or 2,
//        SMP_COHERENCE_EN = 1'b1, M_ID_W = 14, S_ID_W = 16; zero rtl/** edits).
//     3. Dual SLR1 + SLR2 512-bit AXI4 skid register slices crossing SLR1<->SLR2.
//     4. AWS F2 SH_DDR (single 64 GiB DDR4 DIMM in SLR2) + 8-stage stat pipes
//        matching cl_dram_hbm_dma.sv and cl_ddr_timing_aws.xdc instance naming.
// - Cleanly ties off unused PCIM, SDA, HBM APB, AppPF IRQ, JTAG, and PCIe EP/RP
//   ports per AWS F2 CL_TEMPLATE.sv / cl_dram_hbm_dma.sv conventions.
// =============================================================================

`include "cl_id_defines.vh"
`include "cl_fursoy_defines.vh"
`include "fursoy_fpga_soc_shell.sv"
`include "cl_fursoy_axi_reg_slice.sv"

module cl_fursoy #(
    parameter int unsigned NUM_HARTS   = `FURSOY_NUM_HARTS,
    parameter real         CPU_CLK_DIV = `FURSOY_CPU_CLK_DIV, // 40.0->25MHz, 50.0->20MHz, 60.0->16.67MHz
    parameter int unsigned EN_DDR      = `FURSOY_EN_DDR
) (
`include "cl_ports.vh"
);
    // =========================================================================
    // 1. Unused Shell Port Tie-Offs & Auto FLR Response (per cl_dram_hbm_dma)
    // =========================================================================
    assign cl_sh_id0          = `CL_SH_ID0;
    assign cl_sh_id1          = `CL_SH_ID1;
    assign cl_sh_dma_wr_full  = 1'b0;
    assign cl_sh_dma_rd_full  = 1'b0;
    assign cl_sh_apppf_irq_req = 16'd0;
    assign tdo                = 1'b0;

    // Unused PCIM Master (CL -> SH)
    assign cl_sh_pcim_awid    = 16'd0;
    assign cl_sh_pcim_awaddr  = 64'd0;
    assign cl_sh_pcim_awlen   = 8'd0;
    assign cl_sh_pcim_awsize  = 3'd0;
    assign cl_sh_pcim_awburst = 2'd0;
    assign cl_sh_pcim_awcache = 4'd0;
    assign cl_sh_pcim_awlock  = 1'b0;
    assign cl_sh_pcim_awprot  = 3'd0;
    assign cl_sh_pcim_awqos   = 4'd0;
    assign cl_sh_pcim_awuser  = 55'd0;
    assign cl_sh_pcim_awvalid = 1'b0;
    assign cl_sh_pcim_wid     = 16'd0;
    assign cl_sh_pcim_wdata   = 512'd0;
    assign cl_sh_pcim_wstrb   = 64'd0;
    assign cl_sh_pcim_wlast   = 1'b0;
    assign cl_sh_pcim_wuser   = 64'd0;
    assign cl_sh_pcim_wvalid  = 1'b0;
    assign cl_sh_pcim_bready  = 1'b0;
    assign cl_sh_pcim_arid    = 16'd0;
    assign cl_sh_pcim_araddr  = 64'd0;
    assign cl_sh_pcim_arlen   = 8'd0;
    assign cl_sh_pcim_arsize  = 3'd0;
    assign cl_sh_pcim_arburst = 2'd0;
    assign cl_sh_pcim_arcache = 4'd0;
    assign cl_sh_pcim_arlock  = 1'b0;
    assign cl_sh_pcim_arprot  = 3'd0;
    assign cl_sh_pcim_arqos   = 4'd0;
    assign cl_sh_pcim_aruser  = 55'd0;
    assign cl_sh_pcim_arvalid = 1'b0;
    assign cl_sh_pcim_rready  = 1'b0;

    // Unused SDA AXI-Lite Slave (ManagementPF BAR4)
    assign cl_sda_awready     = 1'b0;
    assign cl_sda_wready      = 1'b0;
    assign cl_sda_bvalid      = 1'b0;
    assign cl_sda_bresp       = 2'b00;
    assign cl_sda_arready     = 1'b0;
    assign cl_sda_rvalid      = 1'b0;
    assign cl_sda_rdata       = 32'd0;
    assign cl_sda_rresp       = 2'b00;

    // Unused HBM APB Monitor IO (HBM not used in Slice-3.5)
    assign hbm_apb_paddr_1    = 22'd0;
    assign hbm_apb_pprot_1    = 3'd0;
    assign hbm_apb_psel_1     = 1'b0;
    assign hbm_apb_penable_1  = 1'b0;
    assign hbm_apb_pwrite_1   = 1'b0;
    assign hbm_apb_pwdata_1   = 32'd0;
    assign hbm_apb_pstrb_1    = 4'd0;
    assign hbm_apb_pready_1   = 1'b0;
    assign hbm_apb_prdata_1   = 32'd0;
    assign hbm_apb_pslverr_1  = 1'b0;

    assign hbm_apb_paddr_0    = 22'd0;
    assign hbm_apb_pprot_0    = 3'd0;
    assign hbm_apb_psel_0     = 1'b0;
    assign hbm_apb_penable_0  = 1'b0;
    assign hbm_apb_pwrite_0   = 1'b0;
    assign hbm_apb_pwdata_0   = 32'd0;
    assign hbm_apb_pstrb_0    = 4'd0;
    assign hbm_apb_pready_0   = 1'b0;
    assign hbm_apb_prdata_0   = 32'd0;
    assign hbm_apb_pslverr_0  = 1'b0;

    // Unused C2C / Secondary PCIe EP & RP
    assign PCIE_EP_TXP        = 8'd0;
    assign PCIE_EP_TXN        = 8'd0;
    assign PCIE_RP_PERSTN     = 1'b0;
    assign PCIE_RP_TXP        = 8'd0;
    assign PCIE_RP_TXN        = 8'd0;

    // Unused PCIS RUSER tie-off
    assign cl_sh_dma_pcis_ruser = 64'd0;

    // Auto FLR handshake in clk_main_a0
    logic sh_cl_flr_assert_q;
    always_ff @(posedge clk_main_a0) begin
        if (!rst_main_n) begin
            sh_cl_flr_assert_q <= 1'b0;
            cl_sh_flr_done     <= 1'b0;
        end else begin
            sh_cl_flr_assert_q <= sh_cl_flr_assert;
            cl_sh_flr_done     <= sh_cl_flr_assert_q && !cl_sh_flr_done;
        end
    end

    // Local synchronized active-low reset pipelines for SLR1 shell & SLR2 SH_DDR
    logic rst_main_slr1_n_q, rst_main_slr2_n_q;
    always_ff @(posedge clk_main_a0) begin
        rst_main_slr1_n_q <= rst_main_n;
        rst_main_slr2_n_q <= rst_main_n;
    end

    // =========================================================================
    // 2. Local MMCME4_ADV: clk_hbm_ref (100 MHz) -> clk_cpu (25 MHz default)
    // =========================================================================
    logic mmcm_clkfb_unbuf, mmcm_clkfb_buf;
    logic mmcm_clkout0_unbuf, clk_cpu;
    logic mmcm_locked_raw;
    logic mmcm_rst_hbm_s1_q, mmcm_rst_hbm_s2_q;
    logic [16:0] mmcm_unused_1b;
    logic [15:0] mmcm_unused_do;

    // Synchronize !rst_main_n into clk_hbm_ref to cleanly reset MMCM on shell reset
    (* ASYNC_REG = "TRUE" *) logic rst_hbm_s1_q, rst_hbm_s2_q;
    always_ff @(posedge clk_hbm_ref) begin
        rst_hbm_s1_q <= !rst_main_n;
        rst_hbm_s2_q <= rst_hbm_s1_q;
    end
    assign mmcm_rst_hbm_s1_q = rst_hbm_s1_q;
    assign mmcm_rst_hbm_s2_q = rst_hbm_s2_q;

    MMCME4_ADV #(
        .BANDWIDTH          ("OPTIMIZED"),
        .CLKFBOUT_MULT_F    (10.0),          // 100 MHz * 10 = 1000 MHz VCO
        .CLKIN1_PERIOD      (10.0),          // clk_hbm_ref = 100 MHz (10 ns)
        .CLKOUT0_DIVIDE_F   (CPU_CLK_DIV),   // 40.0 -> 25.00 MHz default
        .DIVCLK_DIVIDE      (1),
        .STARTUP_WAIT       ("FALSE")
    ) u_fursoy_cpu_mmcm (
        .CLKIN1             (clk_hbm_ref),
        .CLKIN2             (1'b0),
        .CLKINSEL           (1'b1),
        .CLKFBIN            (mmcm_clkfb_buf),
        .CLKFBOUT           (mmcm_clkfb_unbuf),
        .CLKFBOUTB          (mmcm_unused_1b[0]),
        .CLKOUT0            (mmcm_clkout0_unbuf),
        .CLKOUT0B           (mmcm_unused_1b[1]),
        .CLKOUT1            (mmcm_unused_1b[2]),
        .CLKOUT1B           (mmcm_unused_1b[3]),
        .CLKOUT2            (mmcm_unused_1b[4]),
        .CLKOUT2B           (mmcm_unused_1b[5]),
        .CLKOUT3            (mmcm_unused_1b[6]),
        .CLKOUT3B           (mmcm_unused_1b[7]),
        .CLKOUT4            (mmcm_unused_1b[8]),
        .CLKOUT5            (mmcm_unused_1b[9]),
        .CLKOUT6            (mmcm_unused_1b[10]),
        .CDDCDONE           (mmcm_unused_1b[11]),
        .CDDCREQ            (1'b0),
        .CLKINSTOPPED       (mmcm_unused_1b[12]),
        .CLKFBSTOPPED       (mmcm_unused_1b[13]),
        .DADDR              (7'd0),
        .DCLK               (1'b0),
        .DEN                (1'b0),
        .DI                 (16'd0),
        .DO                 (mmcm_unused_do),
        .DRDY               (mmcm_unused_1b[14]),
        .DWE                (1'b0),
        .LOCKED             (mmcm_locked_raw),
        .PSCLK              (1'b0),
        .PSDONE             (mmcm_unused_1b[15]),
        .PSEN               (1'b0),
        .PSINCDEC           (1'b0),
        .PWRDWN             (1'b0),
        .RST                (mmcm_rst_hbm_s2_q)
    );
    assign mmcm_unused_1b[16] = 1'b0;

    BUFG u_bufg_clk_fb  (.I(mmcm_clkfb_unbuf),   .O(mmcm_clkfb_buf));
    BUFG u_bufg_clk_cpu (.I(mmcm_clkout0_unbuf), .O(clk_cpu));

    // 2-FF (* ASYNC_REG = "TRUE" *) synchronization of mmcm_locked into clk_main_a0
    (* ASYNC_REG = "TRUE" *) logic mmcm_locked_s1_q, mmcm_locked_s2_q;
    always_ff @(posedge clk_main_a0) begin
        if (!rst_main_slr1_n_q) begin
            mmcm_locked_s1_q <= 1'b0;
            mmcm_locked_s2_q <= 1'b0;
        end else begin
            mmcm_locked_s1_q <= mmcm_locked_raw;
            mmcm_locked_s2_q <= mmcm_locked_s1_q;
        end
    end

    // =========================================================================
    // 3. Frozen Fursoy SoC + 3:1 AXI4 Xbar + OCL UART Shell (SLR1 + Core SLRs)
    // =========================================================================
    localparam int unsigned SHELL_M_ID_W = 14;
    localparam int unsigned SHELL_S_ID_W = 16;

    logic [SHELL_M_ID_W-1:0] pcis_bid_14, pcis_rid_14;
    assign cl_sh_dma_pcis_bid = {2'b00, pcis_bid_14};
    assign cl_sh_dma_pcis_rid = {2'b00, pcis_rid_14};

    // SLR1 shell -> SLR1 reg slice -> SLR2 reg slice -> SH_DDR
    logic         slr1_awvalid, slr1_awready, slr1_wvalid, slr1_wready, slr1_wlast;
    logic [15:0]  slr1_awid, slr1_bid, slr1_arid, slr1_rid;
    logic [63:0]  slr1_awaddr, slr1_araddr, slr1_wstrb;
    logic [7:0]   slr1_awlen, slr1_arlen;
    logic [2:0]   slr1_awsize, slr1_arsize;
    logic [1:0]   slr1_awburst, slr1_arburst, slr1_bresp, slr1_rresp;
    logic [511:0] slr1_wdata, slr1_rdata;
    logic         slr1_bvalid, slr1_bready, slr1_arvalid, slr1_arready, slr1_rvalid, slr1_rready, slr1_rlast;

    logic         mid_awvalid, mid_awready, mid_wvalid, mid_wready, mid_wlast;
    logic [15:0]  mid_awid, mid_bid, mid_arid, mid_rid;
    logic [63:0]  mid_awaddr, mid_araddr, mid_wstrb;
    logic [7:0]   mid_awlen, mid_arlen;
    logic [2:0]   mid_awsize, mid_arsize;
    logic [1:0]   mid_awburst, mid_arburst, mid_bresp, mid_rresp;
    logic [511:0] mid_wdata, mid_rdata;
    logic         mid_bvalid, mid_bready, mid_arvalid, mid_arready, mid_rvalid, mid_rready, mid_rlast;

    logic         ddr_awvalid, ddr_awready, ddr_wvalid, ddr_wready, ddr_wlast;
    logic [15:0]  ddr_awid, ddr_bid, ddr_arid, ddr_rid;
    logic [63:0]  ddr_awaddr, ddr_araddr, ddr_wstrb;
    logic [7:0]   ddr_awlen, ddr_arlen;
    logic [2:0]   ddr_awsize, ddr_arsize;
    logic [1:0]   ddr_awburst, ddr_arburst, ddr_bresp, ddr_rresp;
    logic [511:0] ddr_wdata, ddr_rdata;
    logic         ddr_bvalid, ddr_bready, ddr_arvalid, ddr_arready, ddr_rvalid, ddr_rready, ddr_rlast;

    logic         ddr_ready_raw;
    (* ASYNC_REG = "TRUE" *) logic ddr_ready_s1_q, ddr_ready_s2_q;
    always_ff @(posedge clk_main_a0) begin
        if (!rst_main_slr1_n_q) begin
            ddr_ready_s1_q <= 1'b0;
            ddr_ready_s2_q <= 1'b0;
        end else begin
            ddr_ready_s1_q <= ddr_ready_raw;
            ddr_ready_s2_q <= ddr_ready_s1_q;
        end
    end

    logic        diag_cpu_rst, diag_dram_idle, diag_blk_idle;
    logic [31:0] diag_tx_ovf_cnt;
    logic [63:0] diag_hart0_mcycle, diag_hart0_minstret;

    fursoy_fpga_soc_shell #(
        .NUM_HARTS (NUM_HARTS),
        .DRAM_SIZE (64'h0000_0000_8000_0000), // 2 GiB FPGA DRAM (S4-M4)
        .M_ID_W    (SHELL_M_ID_W),
        .S_ID_W    (SHELL_S_ID_W)
    ) u_fursoy_shell (
        .clk_main_i            (clk_main_a0),
        .rst_main_i            (!rst_main_slr1_n_q),
        .clk_cpu_i             (clk_cpu),
        .mmcm_locked_i         (mmcm_locked_s2_q),
        .ddr_ready_i           (ddr_ready_s2_q),

        // Small Shell BAR0 OCL (32-bit AXI4-Lite @ 250 MHz)
        .s_ocl_awvalid_i       (ocl_cl_awvalid),
        .s_ocl_awready_o       (cl_ocl_awready),
        .s_ocl_awaddr_i        (ocl_cl_awaddr),
        .s_ocl_wvalid_i        (ocl_cl_wvalid),
        .s_ocl_wready_o        (cl_ocl_wready),
        .s_ocl_wdata_i         (ocl_cl_wdata),
        .s_ocl_wstrb_i         (ocl_cl_wstrb),
        .s_ocl_bvalid_o        (cl_ocl_bvalid),
        .s_ocl_bready_i        (ocl_cl_bready),
        .s_ocl_bresp_o         (cl_ocl_bresp),
        .s_ocl_arvalid_i       (ocl_cl_arvalid),
        .s_ocl_arready_o       (cl_ocl_arready),
        .s_ocl_araddr_i        (ocl_cl_araddr),
        .s_ocl_rvalid_o        (cl_ocl_rvalid),
        .s_ocl_rready_i        (ocl_cl_rready),
        .s_ocl_rdata_o         (cl_ocl_rdata),
        .s_ocl_rresp_o         (cl_ocl_rresp),

        // Small Shell BAR4 PCIS (512-bit AXI4 @ 250 MHz, M0 host DDR load/dump)
        .s_pcis_awvalid_i      (sh_cl_dma_pcis_awvalid),
        .s_pcis_awready_o      (cl_sh_dma_pcis_awready),
        .s_pcis_awid_i         (sh_cl_dma_pcis_awid[SHELL_M_ID_W-1:0]),
        .s_pcis_awaddr_i       (sh_cl_dma_pcis_awaddr),
        .s_pcis_awlen_i        (sh_cl_dma_pcis_awlen),
        .s_pcis_awsize_i       (sh_cl_dma_pcis_awsize),
        .s_pcis_awburst_i      (sh_cl_dma_pcis_awburst),
        .s_pcis_wvalid_i       (sh_cl_dma_pcis_wvalid),
        .s_pcis_wready_o       (cl_sh_dma_pcis_wready),
        .s_pcis_wdata_i        (sh_cl_dma_pcis_wdata),
        .s_pcis_wstrb_i        (sh_cl_dma_pcis_wstrb),
        .s_pcis_wlast_i        (sh_cl_dma_pcis_wlast),
        .s_pcis_bvalid_o       (cl_sh_dma_pcis_bvalid),
        .s_pcis_bready_i       (sh_cl_dma_pcis_bready),
        .s_pcis_bid_o          (pcis_bid_14),
        .s_pcis_bresp_o        (cl_sh_dma_pcis_bresp),
        .s_pcis_arvalid_i      (sh_cl_dma_pcis_arvalid),
        .s_pcis_arready_o      (cl_sh_dma_pcis_arready),
        .s_pcis_arid_i         (sh_cl_dma_pcis_arid[SHELL_M_ID_W-1:0]),
        .s_pcis_araddr_i       (sh_cl_dma_pcis_araddr),
        .s_pcis_arlen_i        (sh_cl_dma_pcis_arlen),
        .s_pcis_arsize_i       (sh_cl_dma_pcis_arsize),
        .s_pcis_arburst_i      (sh_cl_dma_pcis_arburst),
        .s_pcis_rvalid_o       (cl_sh_dma_pcis_rvalid),
        .s_pcis_rready_i       (sh_cl_dma_pcis_rready),
        .s_pcis_rid_o          (pcis_rid_14),
        .s_pcis_rdata_o        (cl_sh_dma_pcis_rdata),
        .s_pcis_rresp_o        (cl_sh_dma_pcis_rresp),
        .s_pcis_rlast_o        (cl_sh_dma_pcis_rlast),

        // 512-bit AXI4 Master -> SLR1<->SLR2 Register Slices -> SH_DDR
        .m_ddr_awvalid_o       (slr1_awvalid),
        .m_ddr_awready_i       (slr1_awready),
        .m_ddr_awid_o          (slr1_awid),
        .m_ddr_awaddr_o        (slr1_awaddr),
        .m_ddr_awlen_o         (slr1_awlen),
        .m_ddr_awsize_o        (slr1_awsize),
        .m_ddr_awburst_o       (slr1_awburst),
        .m_ddr_wvalid_o        (slr1_wvalid),
        .m_ddr_wready_i        (slr1_wready),
        .m_ddr_wdata_o         (slr1_wdata),
        .m_ddr_wstrb_o         (slr1_wstrb),
        .m_ddr_wlast_o         (slr1_wlast),
        .m_ddr_bvalid_i        (slr1_bvalid),
        .m_ddr_bready_o        (slr1_bready),
        .m_ddr_bid_i           (slr1_bid),
        .m_ddr_bresp_i         (slr1_bresp),
        .m_ddr_arvalid_o       (slr1_arvalid),
        .m_ddr_arready_i       (slr1_arready),
        .m_ddr_arid_o          (slr1_arid),
        .m_ddr_araddr_o        (slr1_araddr),
        .m_ddr_arlen_o         (slr1_arlen),
        .m_ddr_arsize_o        (slr1_arsize),
        .m_ddr_arburst_o       (slr1_arburst),
        .m_ddr_rvalid_i        (slr1_rvalid),
        .m_ddr_rready_o        (slr1_rready),
        .m_ddr_rid_i           (slr1_rid),
        .m_ddr_rdata_i         (slr1_rdata),
        .m_ddr_rresp_i         (slr1_rresp),
        .m_ddr_rlast_i         (slr1_rlast),

        .diag_cpu_rst_o        (diag_cpu_rst),
        .diag_dram_idle_o      (diag_dram_idle),
        .diag_blk_idle_o       (diag_blk_idle),
        .diag_tx_ovf_cnt_o     (diag_tx_ovf_cnt),
        .diag_hart0_mcycle_o   (diag_hart0_mcycle),
        .diag_hart0_minstret_o (diag_hart0_minstret)
    );

    // Export quick-check status to Virtual LEDs & CL status registers
    assign cl_sh_status_vled = {8'(NUM_HARTS), 3'd0, diag_dram_idle, diag_blk_idle,
                                diag_cpu_rst, mmcm_locked_s2_q, ddr_ready_s2_q};
    assign cl_sh_status0     = diag_tx_ovf_cnt;
    assign cl_sh_status1     = 32'd0;
    assign cl_sh_status2     = 32'd0;

    // =========================================================================
    // 4. Dual SLR1 <-> SLR2 512-Bit AXI4 Register Slices (250 MHz SLL Crossing)
    // =========================================================================
    cl_fursoy_axi_reg_slice #(.ID_W(16), .ADDR_W(64), .DATA_W(512)) u_ddr_reg_slice_slr1 (
        .aclk          (clk_main_a0),
        .aresetn       (rst_main_slr1_n_q),
        .s_axi_awvalid (slr1_awvalid), .s_axi_awready (slr1_awready),
        .s_axi_awid    (slr1_awid),    .s_axi_awaddr  (slr1_awaddr),
        .s_axi_awlen   (slr1_awlen),   .s_axi_awsize  (slr1_awsize),  .s_axi_awburst (slr1_awburst),
        .s_axi_wvalid  (slr1_wvalid),  .s_axi_wready  (slr1_wready),
        .s_axi_wdata   (slr1_wdata),   .s_axi_wstrb   (slr1_wstrb),   .s_axi_wlast   (slr1_wlast),
        .s_axi_bvalid  (slr1_bvalid),  .s_axi_bready  (slr1_bready),
        .s_axi_bid     (slr1_bid),     .s_axi_bresp   (slr1_bresp),
        .s_axi_arvalid (slr1_arvalid), .s_axi_arready (slr1_arready),
        .s_axi_arid    (slr1_arid),    .s_axi_araddr  (slr1_araddr),
        .s_axi_arlen   (slr1_arlen),   .s_axi_arsize  (slr1_arsize),  .s_axi_arburst (slr1_arburst),
        .s_axi_rvalid  (slr1_rvalid),  .s_axi_rready  (slr1_rready),
        .s_axi_rid     (slr1_rid),     .s_axi_rdata   (slr1_rdata),
        .s_axi_rresp   (slr1_rresp),   .s_axi_rlast   (slr1_rlast),

        .m_axi_awvalid (mid_awvalid),  .m_axi_awready (mid_awready),
        .m_axi_awid    (mid_awid),     .m_axi_awaddr  (mid_awaddr),
        .m_axi_awlen   (mid_awlen),    .m_axi_awsize  (mid_awsize),   .m_axi_awburst (mid_awburst),
        .m_axi_wvalid  (mid_wvalid),   .m_axi_wready  (mid_wready),
        .m_axi_wdata   (mid_wdata),    .m_axi_wstrb   (mid_wstrb),    .m_axi_wlast   (mid_wlast),
        .m_axi_bvalid  (mid_bvalid),   .m_axi_bready  (mid_bready),
        .m_axi_bid     (mid_bid),      .m_axi_bresp   (mid_bresp),
        .m_axi_arvalid (mid_arvalid),  .m_axi_arready (mid_arready),
        .m_axi_arid    (mid_arid),     .m_axi_araddr  (mid_araddr),
        .m_axi_arlen   (mid_arlen),    .m_axi_arsize  (mid_arsize),   .m_axi_arburst (mid_arburst),
        .m_axi_rvalid  (mid_rvalid),   .m_axi_rready  (mid_rready),
        .m_axi_rid     (mid_rid),      .m_axi_rdata   (mid_rdata),
        .m_axi_rresp   (mid_rresp),    .m_axi_rlast   (mid_rlast)
    );

    cl_fursoy_axi_reg_slice #(.ID_W(16), .ADDR_W(64), .DATA_W(512)) u_ddr_reg_slice_slr2 (
        .aclk          (clk_main_a0),
        .aresetn       (rst_main_slr2_n_q),
        .s_axi_awvalid (mid_awvalid),  .s_axi_awready (mid_awready),
        .s_axi_awid    (mid_awid),     .s_axi_awaddr  (mid_awaddr),
        .s_axi_awlen   (mid_awlen),    .s_axi_awsize  (mid_awsize),   .s_axi_awburst (mid_awburst),
        .s_axi_wvalid  (mid_wvalid),   .s_axi_wready  (mid_wready),
        .s_axi_wdata   (mid_wdata),    .s_axi_wstrb   (mid_wstrb),    .s_axi_wlast   (mid_wlast),
        .s_axi_bvalid  (mid_bvalid),   .s_axi_bready  (mid_bready),
        .s_axi_bid     (mid_bid),      .s_axi_bresp   (mid_bresp),
        .s_axi_arvalid (mid_arvalid),  .s_axi_arready (mid_arready),
        .s_axi_arid    (mid_arid),     .s_axi_araddr  (mid_araddr),
        .s_axi_arlen   (mid_arlen),    .s_axi_arsize  (mid_arsize),   .s_axi_arburst (mid_arburst),
        .s_axi_rvalid  (mid_rvalid),   .s_axi_rready  (mid_rready),
        .s_axi_rid     (mid_rid),      .s_axi_rdata   (mid_rdata),
        .s_axi_rresp   (mid_rresp),    .s_axi_rlast   (mid_rlast),

        .m_axi_awvalid (ddr_awvalid),  .m_axi_awready (ddr_awready),
        .m_axi_awid    (ddr_awid),     .m_axi_awaddr  (ddr_awaddr),
        .m_axi_awlen   (ddr_awlen),    .m_axi_awsize  (ddr_awsize),   .m_axi_awburst (ddr_awburst),
        .m_axi_wvalid  (ddr_wvalid),   .m_axi_wready  (ddr_wready),
        .m_axi_wdata   (ddr_wdata),    .m_axi_wstrb   (ddr_wstrb),    .m_axi_wlast   (ddr_wlast),
        .m_axi_bvalid  (ddr_bvalid),   .m_axi_bready  (ddr_bready),
        .m_axi_bid     (ddr_bid),      .m_axi_bresp   (ddr_bresp),
        .m_axi_arvalid (ddr_arvalid),  .m_axi_arready (ddr_arready),
        .m_axi_arid    (ddr_arid),     .m_axi_araddr  (ddr_araddr),
        .m_axi_arlen   (ddr_arlen),    .m_axi_arsize  (ddr_arsize),   .m_axi_arburst (ddr_arburst),
        .m_axi_rvalid  (ddr_rvalid),   .m_axi_rready  (ddr_rready),
        .m_axi_rid     (ddr_rid),      .m_axi_rdata   (ddr_rdata),
        .m_axi_rresp   (ddr_rresp),    .m_axi_rlast   (ddr_rlast)
    );

    // =========================================================================
    // 5. AWS F2 Single 64 GiB DDR4 Controller (SH_DDR, SLR2) + 8-Stage Stat Pipe
    // =========================================================================
    localparam int unsigned DDR_STAT_PIPE_STAGES = 8;

    logic [41:0] ddr_stat_in_pipe  [0:DDR_STAT_PIPE_STAGES-1];
    logic [40:0] ddr_stat_out_pipe [0:DDR_STAT_PIPE_STAGES-1];

    logic [7:0]  sh_ddr_stat_addr_q;
    logic [31:0] sh_ddr_stat_wdata_q;
    logic        sh_ddr_stat_wr_q;
    logic        sh_ddr_stat_rd_q;
    logic        ddr_sh_stat_ack_q;
    logic [31:0] ddr_sh_stat_rdata_q;
    logic [7:0]  ddr_sh_stat_int_q;

    always_ff @(posedge clk_main_a0) begin
        if (!rst_main_slr2_n_q) begin
            for (int s = 0; s < DDR_STAT_PIPE_STAGES; s++) begin
                ddr_stat_in_pipe[s]  <= 42'd0;
                ddr_stat_out_pipe[s] <= 41'd0;
            end
        end else begin
            ddr_stat_in_pipe[0]  <= {sh_cl_ddr_stat_wr, sh_cl_ddr_stat_rd,
                                     sh_cl_ddr_stat_addr, sh_cl_ddr_stat_wdata};
            ddr_stat_out_pipe[0] <= {ddr_sh_stat_ack_q, ddr_sh_stat_int_q, ddr_sh_stat_rdata_q};
            for (int s = 1; s < DDR_STAT_PIPE_STAGES; s++) begin
                ddr_stat_in_pipe[s]  <= ddr_stat_in_pipe[s - 1];
                ddr_stat_out_pipe[s] <= ddr_stat_out_pipe[s - 1];
            end
        end
    end

    assign {sh_ddr_stat_wr_q, sh_ddr_stat_rd_q, sh_ddr_stat_addr_q, sh_ddr_stat_wdata_q} =
        ddr_stat_in_pipe[DDR_STAT_PIPE_STAGES - 1];
    assign {cl_sh_ddr_stat_ack, cl_sh_ddr_stat_int, cl_sh_ddr_stat_rdata} =
        ddr_stat_out_pipe[DDR_STAT_PIPE_STAGES - 1];

    // Instance name SH_DDR matches AWS cl_ddr_timing_aws.xdc & check_ddr_bram.tcl!
    sh_ddr #(
        .DDR_PRESENT (EN_DDR)
    ) SH_DDR (
        .clk                    (clk_main_a0),
        .rst_n                  (rst_main_slr2_n_q),
        .stat_clk               (clk_main_a0),
        .stat_rst_n             (rst_main_slr2_n_q),
        .CLK_DIMM_DP            (CLK_DIMM_DP),
        .CLK_DIMM_DN            (CLK_DIMM_DN),
        .M_ACT_N                (M_ACT_N),
        .M_MA                   (M_MA),
        .M_BA                   (M_BA),
        .M_BG                   (M_BG),
        .M_CKE                  (M_CKE),
        .M_ODT                  (M_ODT),
        .M_CS_N                 (M_CS_N),
        .M_CLK_DN               (M_CLK_DN),
        .M_CLK_DP               (M_CLK_DP),
        .M_PAR                  (M_PAR),
        .M_DQ                   (M_DQ),
        .M_ECC                  (M_ECC),
        .M_DQS_DP               (M_DQS_DP),
        .M_DQS_DN               (M_DQS_DN),
        .cl_RST_DIMM_N          (RST_DIMM_N),

        .cl_sh_ddr_axi_awid     (ddr_awid),
        .cl_sh_ddr_axi_awaddr   (ddr_awaddr),
        .cl_sh_ddr_axi_awlen    (ddr_awlen),
        .cl_sh_ddr_axi_awsize   (ddr_awsize),
        .cl_sh_ddr_axi_awvalid  (ddr_awvalid),
        .cl_sh_ddr_axi_awburst  (ddr_awburst),
        .cl_sh_ddr_axi_awuser   (1'b0),
        .cl_sh_ddr_axi_awready  (ddr_awready),
        .cl_sh_ddr_axi_wdata    (ddr_wdata),
        .cl_sh_ddr_axi_wstrb    (ddr_wstrb),
        .cl_sh_ddr_axi_wlast    (ddr_wlast),
        .cl_sh_ddr_axi_wvalid   (ddr_wvalid),
        .cl_sh_ddr_axi_wready   (ddr_wready),
        .cl_sh_ddr_axi_bid      (ddr_bid),
        .cl_sh_ddr_axi_bresp    (ddr_bresp),
        .cl_sh_ddr_axi_bvalid   (ddr_bvalid),
        .cl_sh_ddr_axi_bready   (ddr_bready),
        .cl_sh_ddr_axi_arid     (ddr_arid),
        .cl_sh_ddr_axi_araddr   (ddr_araddr),
        .cl_sh_ddr_axi_arlen    (ddr_arlen),
        .cl_sh_ddr_axi_arsize   (ddr_arsize),
        .cl_sh_ddr_axi_arvalid  (ddr_arvalid),
        .cl_sh_ddr_axi_arburst  (ddr_arburst),
        .cl_sh_ddr_axi_aruser   (1'b0),
        .cl_sh_ddr_axi_arready  (ddr_arready),
        .cl_sh_ddr_axi_rid      (ddr_rid),
        .cl_sh_ddr_axi_rdata    (ddr_rdata),
        .cl_sh_ddr_axi_rresp    (ddr_rresp),
        .cl_sh_ddr_axi_rlast    (ddr_rlast),
        .cl_sh_ddr_axi_rvalid   (ddr_rvalid),
        .cl_sh_ddr_axi_rready   (ddr_rready),

        .sh_ddr_stat_bus_addr   (sh_ddr_stat_addr_q),
        .sh_ddr_stat_bus_wdata  (sh_ddr_stat_wdata_q),
        .sh_ddr_stat_bus_wr     (sh_ddr_stat_wr_q),
        .sh_ddr_stat_bus_rd     (sh_ddr_stat_rd_q),
        .sh_ddr_stat_bus_ack    (ddr_sh_stat_ack_q),
        .sh_ddr_stat_bus_rdata  (ddr_sh_stat_rdata_q),

        .ddr_sh_stat_int        (ddr_sh_stat_int_q),
        .sh_cl_ddr_is_ready     (ddr_ready_raw)
    );

    // Clean unused shell inputs acknowledgment for Verilator -Wall
    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_cl_inputs = &{
        1'b0, sh_cl_ctl0, sh_cl_ctl1, sh_cl_ctl2, sh_cl_status_vdip, sh_cl_pwr_state,
        sh_cl_pcim_awready, sh_cl_pcim_wready, sh_cl_pcim_bid, sh_cl_pcim_bresp, sh_cl_pcim_bvalid,
        sh_cl_pcim_arready, sh_cl_pcim_rid, sh_cl_pcim_rdata, sh_cl_pcim_rresp, sh_cl_pcim_rlast,
        sh_cl_pcim_ruser, sh_cl_pcim_rvalid, cfg_max_payload, cfg_max_read_req,
        sh_cl_ddr_stat_user, sh_cl_apppf_irq_ack,
        sh_cl_dma_pcis_awid[15:SHELL_M_ID_W], sh_cl_dma_pcis_awcache, sh_cl_dma_pcis_awlock,
        sh_cl_dma_pcis_awprot, sh_cl_dma_pcis_awqos, sh_cl_dma_pcis_awuser,
        sh_cl_dma_pcis_wid, sh_cl_dma_pcis_wuser,
        sh_cl_dma_pcis_arid[15:SHELL_M_ID_W], sh_cl_dma_pcis_arcache, sh_cl_dma_pcis_arlock,
        sh_cl_dma_pcis_arprot, sh_cl_dma_pcis_arqos, sh_cl_dma_pcis_aruser,
        ocl_cl_awuser, ocl_cl_aruser,
        sda_cl_awaddr, sda_cl_awvalid, sda_cl_wdata, sda_cl_wstrb, sda_cl_wvalid,
        sda_cl_bready, sda_cl_araddr, sda_cl_arvalid, sda_cl_rready,
        drck, shift, tdi, update, sel, tms, tck, runtest, reset, capture, bscanid_en,
        sh_cl_glcount0, sh_cl_glcount1, hbm_apb_preset_n_1, hbm_apb_preset_n_0,
        PCIE_EP_PERSTN, PCIE_EP_REF_CLK_P, PCIE_EP_REF_CLK_N, PCIE_EP_RXP, PCIE_EP_RXN,
        PCIE_RP_REF_CLK_P, PCIE_RP_REF_CLK_N, PCIE_RP_RXP, PCIE_RP_RXN,
        mmcm_rst_hbm_s1_q, mmcm_unused_1b, mmcm_unused_do, diag_hart0_mcycle, diag_hart0_minstret
    };
    /* verilator lint_on UNUSEDSIGNAL */

endmodule
