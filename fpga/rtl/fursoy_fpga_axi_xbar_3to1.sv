`ifndef FURSOY_FPGA_AXI_XBAR_3TO1_SV
`define FURSOY_FPGA_AXI_XBAR_3TO1_SV

// =============================================================================
// Fursoy Slice-3.5 3-to-1 512-Bit AXI4 Interconnect (clk_main_a0 = 250 MHz)
// =============================================================================
// - Converges three 512-bit AXI4 masters onto AWS EC2 F2's single 64 GiB DDR4
//   DIMM slave port (sh_ddr.sv):
//     * M0 (id prefix 2'b00): Host PCIS BAR4 mmap (STRICTLY gated on cpu_rst == 1)
//     * M1 (id prefix 2'b01): SoC DRAM CDC bridge [0x00_0000_0000..0x00_0FFF_FFFF]
//     * M2 (id prefix 2'b10): VirtIO-blk CDC bridge [0x01_0000_0000..0x01_7FFF_FFFF]
// - Prepends 2-bit master index onto AWID/ARID -> routes B/R responses by
//   s_axi_bid[S_ID_W-1:M_ID_W] and s_axi_rid[S_ID_W-1:M_ID_W].
// - Locks write-data (W) channel in exact AW acceptance order via a small
//   8-entry write-owner FIFO supporting both 1-beat M1/M2 and multi-beat M0 bursts.
// - Zero behavioral *, /, or % operators; Verilator -Wall --assert clean.
// =============================================================================

module fursoy_fpga_axi_xbar_3to1 #(
    parameter int unsigned M_ID_W = 4,
    parameter int unsigned S_ID_W = M_ID_W + 2
) (
    input  logic              clk_i,
    input  logic              rst_i,
    input  logic              cpu_rst_active_i, // M0 PCIS permitted ONLY when 1

    // Master 0: Host PCIS (BAR4 mmap)
    input  logic              m0_awvalid_i,
    output logic              m0_awready_o,
    input  logic [M_ID_W-1:0] m0_awid_i,
    input  logic [63:0]       m0_awaddr_i,
    input  logic [7:0]        m0_awlen_i,
    input  logic [2:0]        m0_awsize_i,
    input  logic [1:0]        m0_awburst_i,
    input  logic              m0_wvalid_i,
    output logic              m0_wready_o,
    input  logic [511:0]      m0_wdata_i,
    input  logic [63:0]       m0_wstrb_i,
    input  logic              m0_wlast_i,
    output logic              m0_bvalid_o,
    input  logic              m0_bready_i,
    output logic [M_ID_W-1:0] m0_bid_o,
    output logic [1:0]        m0_bresp_o,
    input  logic              m0_arvalid_i,
    output logic              m0_arready_o,
    input  logic [M_ID_W-1:0] m0_arid_i,
    input  logic [63:0]       m0_araddr_i,
    input  logic [7:0]        m0_arlen_i,
    input  logic [2:0]        m0_arsize_i,
    input  logic [1:0]        m0_arburst_i,
    output logic              m0_rvalid_o,
    input  logic              m0_rready_i,
    output logic [M_ID_W-1:0] m0_rid_o,
    output logic [511:0]      m0_rdata_o,
    output logic [1:0]        m0_rresp_o,
    output logic              m0_rlast_o,

    // Master 1: SoC DRAM CDC Bridge
    input  logic              m1_awvalid_i,
    output logic              m1_awready_o,
    input  logic [M_ID_W-1:0] m1_awid_i,
    input  logic [63:0]       m1_awaddr_i,
    input  logic [7:0]        m1_awlen_i,
    input  logic [2:0]        m1_awsize_i,
    input  logic [1:0]        m1_awburst_i,
    input  logic              m1_wvalid_i,
    output logic              m1_wready_o,
    input  logic [511:0]      m1_wdata_i,
    input  logic [63:0]       m1_wstrb_i,
    input  logic              m1_wlast_i,
    output logic              m1_bvalid_o,
    input  logic              m1_bready_i,
    output logic [M_ID_W-1:0] m1_bid_o,
    output logic [1:0]        m1_bresp_o,
    input  logic              m1_arvalid_i,
    output logic              m1_arready_o,
    input  logic [M_ID_W-1:0] m1_arid_i,
    input  logic [63:0]       m1_araddr_i,
    input  logic [7:0]        m1_arlen_i,
    input  logic [2:0]        m1_arsize_i,
    input  logic [1:0]        m1_arburst_i,
    output logic              m1_rvalid_o,
    input  logic              m1_rready_i,
    output logic [M_ID_W-1:0] m1_rid_o,
    output logic [511:0]      m1_rdata_o,
    output logic [1:0]        m1_rresp_o,
    output logic              m1_rlast_o,

    // Master 2: VirtIO-blk CDC Bridge
    input  logic              m2_awvalid_i,
    output logic              m2_awready_o,
    input  logic [M_ID_W-1:0] m2_awid_i,
    input  logic [63:0]       m2_awaddr_i,
    input  logic [7:0]        m2_awlen_i,
    input  logic [2:0]        m2_awsize_i,
    input  logic [1:0]        m2_awburst_i,
    input  logic              m2_wvalid_i,
    output logic              m2_wready_o,
    input  logic [511:0]      m2_wdata_i,
    input  logic [63:0]       m2_wstrb_i,
    input  logic              m2_wlast_i,
    output logic              m2_bvalid_o,
    input  logic              m2_bready_i,
    output logic [M_ID_W-1:0] m2_bid_o,
    output logic [1:0]        m2_bresp_o,
    input  logic              m2_arvalid_i,
    output logic              m2_arready_o,
    input  logic [M_ID_W-1:0] m2_arid_i,
    input  logic [63:0]       m2_araddr_i,
    input  logic [7:0]        m2_arlen_i,
    input  logic [2:0]        m2_arsize_i,
    input  logic [1:0]        m2_arburst_i,
    output logic              m2_rvalid_o,
    input  logic              m2_rready_i,
    output logic [M_ID_W-1:0] m2_rid_o,
    output logic [511:0]      m2_rdata_o,
    output logic [1:0]        m2_rresp_o,
    output logic              m2_rlast_o,

    // Slave 0: Single 512-bit sh_ddr AXI4 port
    output logic              s_awvalid_o,
    input  logic              s_awready_i,
    output logic [S_ID_W-1:0] s_awid_o,
    output logic [63:0]       s_awaddr_o,
    output logic [7:0]        s_awlen_o,
    output logic [2:0]        s_awsize_o,
    output logic [1:0]        s_awburst_o,
    output logic              s_wvalid_o,
    input  logic              s_wready_i,
    output logic [511:0]      s_wdata_o,
    output logic [63:0]       s_wstrb_o,
    output logic              s_wlast_o,
    input  logic              s_bvalid_i,
    output logic              s_bready_o,
    input  logic [S_ID_W-1:0] s_bid_i,
    input  logic [1:0]        s_bresp_i,
    output logic              s_arvalid_o,
    input  logic              s_arready_i,
    output logic [S_ID_W-1:0] s_arid_o,
    output logic [63:0]       s_araddr_o,
    output logic [7:0]        s_arlen_o,
    output logic [2:0]        s_arsize_o,
    output logic [1:0]        s_arburst_o,
    input  logic              s_rvalid_i,
    output logic              s_rready_o,
    input  logic [S_ID_W-1:0] s_rid_i,
    input  logic [511:0]      s_rdata_i,
    input  logic [1:0]        s_rresp_i,
    input  logic              s_rlast_i
);
    // =========================================================================
    // 1. AR Channel Arbitration (Round-Robin between M1 & M2; M0 strictly when cpu_rst)
    // =========================================================================
    logic       ar_rr_q;      // 0: prefer M1, 1: prefer M2
    logic       ar_lock_q;    // Hold selected master stable while ARVALID && !ARREADY
    logic [1:0] ar_sel_q;

    wire m0_ar_elig = cpu_rst_active_i && m0_arvalid_i;
    wire m1_ar_elig = !cpu_rst_active_i && m1_arvalid_i;
    wire m2_ar_elig = !cpu_rst_active_i && m2_arvalid_i;

    logic       ar_grant_valid;
    logic [1:0] ar_grant_sel;

    always_comb begin
        ar_grant_valid = 1'b0;
        ar_grant_sel   = 2'd0;
        if (ar_lock_q) begin
            ar_grant_valid = 1'b1;
            ar_grant_sel   = ar_sel_q;
        end else if (m0_ar_elig) begin
            ar_grant_valid = 1'b1;
            ar_grant_sel   = 2'd0;
        end else if (!ar_rr_q) begin
            if (m1_ar_elig)      begin ar_grant_valid = 1'b1; ar_grant_sel = 2'd1; end
            else if (m2_ar_elig) begin ar_grant_valid = 1'b1; ar_grant_sel = 2'd2; end
        end else begin
            if (m2_ar_elig)      begin ar_grant_valid = 1'b1; ar_grant_sel = 2'd2; end
            else if (m1_ar_elig) begin ar_grant_valid = 1'b1; ar_grant_sel = 2'd1; end
        end
    end

    assign s_arvalid_o = ar_grant_valid;
    assign s_arid_o    = (ar_grant_sel == 2'd0) ? {2'd0, m0_arid_i} :
                         (ar_grant_sel == 2'd1) ? {2'd1, m1_arid_i} : {2'd2, m2_arid_i};
    assign s_araddr_o  = (ar_grant_sel == 2'd0) ? m0_araddr_i  :
                         (ar_grant_sel == 2'd1) ? m1_araddr_i  : m2_araddr_i;
    assign s_arlen_o   = (ar_grant_sel == 2'd0) ? m0_arlen_i   :
                         (ar_grant_sel == 2'd1) ? m1_arlen_i   : m2_arlen_i;
    assign s_arsize_o  = (ar_grant_sel == 2'd0) ? m0_arsize_i  :
                         (ar_grant_sel == 2'd1) ? m1_arsize_i  : m2_arsize_i;
    assign s_arburst_o = (ar_grant_sel == 2'd0) ? m0_arburst_i :
                         (ar_grant_sel == 2'd1) ? m1_arburst_i : m2_arburst_i;

    assign m0_arready_o = ar_grant_valid && (ar_grant_sel == 2'd0) && s_arready_i;
    assign m1_arready_o = ar_grant_valid && (ar_grant_sel == 2'd1) && s_arready_i;
    assign m2_arready_o = ar_grant_valid && (ar_grant_sel == 2'd2) && s_arready_i;

    // =========================================================================
    // 2. AW Channel Arbitration + 8-Entry Write-Owner FIFO for W Channel
    // =========================================================================
    logic       aw_rr_q;
    logic       aw_lock_q;
    logic [1:0] aw_sel_q;

    logic [1:0] wq_owner_q [0:7];
    logic [2:0] wq_wr_ptr_q, wq_rd_ptr_q;
    logic [3:0] wq_count_q;

    wire wq_full  = (wq_count_q == 4'd8);
    wire wq_empty = (wq_count_q == 4'd0);

    wire m0_aw_elig = cpu_rst_active_i && m0_awvalid_i;
    wire m1_aw_elig = !cpu_rst_active_i && m1_awvalid_i;
    wire m2_aw_elig = !cpu_rst_active_i && m2_awvalid_i;

    logic       aw_grant_valid;
    logic [1:0] aw_grant_sel;

    always_comb begin
        aw_grant_valid = 1'b0;
        aw_grant_sel   = 2'd0;
        if (aw_lock_q) begin
            aw_grant_valid = 1'b1;
            aw_grant_sel   = aw_sel_q;
        end else if (!wq_full) begin
            if (m0_aw_elig) begin
                aw_grant_valid = 1'b1;
                aw_grant_sel   = 2'd0;
            end else if (!aw_rr_q) begin
                if (m1_aw_elig)      begin aw_grant_valid = 1'b1; aw_grant_sel = 2'd1; end
                else if (m2_aw_elig) begin aw_grant_valid = 1'b1; aw_grant_sel = 2'd2; end
            end else begin
                if (m2_aw_elig)      begin aw_grant_valid = 1'b1; aw_grant_sel = 2'd2; end
                else if (m1_aw_elig) begin aw_grant_valid = 1'b1; aw_grant_sel = 2'd1; end
            end
        end
    end

    assign s_awvalid_o = aw_grant_valid;
    assign s_awid_o    = (aw_grant_sel == 2'd0) ? {2'd0, m0_awid_i} :
                         (aw_grant_sel == 2'd1) ? {2'd1, m1_awid_i} : {2'd2, m2_awid_i};
    assign s_awaddr_o  = (aw_grant_sel == 2'd0) ? m0_awaddr_i  :
                         (aw_grant_sel == 2'd1) ? m1_awaddr_i  : m2_awaddr_i;
    assign s_awlen_o   = (aw_grant_sel == 2'd0) ? m0_awlen_i   :
                         (aw_grant_sel == 2'd1) ? m1_awlen_i   : m2_awlen_i;
    assign s_awsize_o  = (aw_grant_sel == 2'd0) ? m0_awsize_i  :
                         (aw_grant_sel == 2'd1) ? m1_awsize_i  : m2_awsize_i;
    assign s_awburst_o = (aw_grant_sel == 2'd0) ? m0_awburst_i :
                         (aw_grant_sel == 2'd1) ? m1_awburst_i : m2_awburst_i;

    wire aw_fire = aw_grant_valid && s_awready_i;
    assign m0_awready_o = aw_fire && (aw_grant_sel == 2'd0);
    assign m1_awready_o = aw_fire && (aw_grant_sel == 2'd1);
    assign m2_awready_o = aw_fire && (aw_grant_sel == 2'd2);

    // W Channel steered strictly by head of wq_owner_q
    wire [1:0] w_owner = wq_owner_q[wq_rd_ptr_q];
    assign s_wvalid_o  = !wq_empty && ((w_owner == 2'd0) ? m0_wvalid_i :
                                       (w_owner == 2'd1) ? m1_wvalid_i : m2_wvalid_i);
    assign s_wdata_o   = (w_owner == 2'd0) ? m0_wdata_i :
                         (w_owner == 2'd1) ? m1_wdata_i : m2_wdata_i;
    assign s_wstrb_o   = (w_owner == 2'd0) ? m0_wstrb_i :
                         (w_owner == 2'd1) ? m1_wstrb_i : m2_wstrb_i;
    assign s_wlast_o   = (w_owner == 2'd0) ? m0_wlast_i :
                         (w_owner == 2'd1) ? m1_wlast_i : m2_wlast_i;

    wire w_fire_last   = s_wvalid_o && s_wready_i && s_wlast_o;
    assign m0_wready_o = !wq_empty && (w_owner == 2'd0) && s_wready_i;
    assign m1_wready_o = !wq_empty && (w_owner == 2'd1) && s_wready_i;
    assign m2_wready_o = !wq_empty && (w_owner == 2'd2) && s_wready_i;

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            ar_rr_q     <= 1'b0;
            ar_lock_q   <= 1'b0;
            ar_sel_q    <= 2'd0;
            aw_rr_q     <= 1'b0;
            aw_lock_q   <= 1'b0;
            aw_sel_q    <= 2'd0;
            wq_wr_ptr_q <= 3'd0;
            wq_rd_ptr_q <= 3'd0;
            wq_count_q  <= 4'd0;
            for (int i = 0; i < 8; i++) wq_owner_q[i] <= 2'd0;
        end else begin
            // AR lock/RR update
            if (ar_grant_valid && !s_arready_i) begin
                ar_lock_q <= 1'b1;
                ar_sel_q  <= ar_grant_sel;
            end else if (ar_grant_valid && s_arready_i) begin
                ar_lock_q <= 1'b0;
                if (ar_grant_sel == 2'd1) ar_rr_q <= 1'b1;
                else if (ar_grant_sel == 2'd2) ar_rr_q <= 1'b0;
            end

            // AW lock/RR update
            if (aw_grant_valid && !s_awready_i) begin
                aw_lock_q <= 1'b1;
                aw_sel_q  <= aw_grant_sel;
            end else if (aw_fire) begin
                aw_lock_q <= 1'b0;
                if (aw_grant_sel == 2'd1) aw_rr_q <= 1'b1;
                else if (aw_grant_sel == 2'd2) aw_rr_q <= 1'b0;
            end

            // Write-owner FIFO update
            if (aw_fire) begin
                wq_owner_q[wq_wr_ptr_q] <= aw_grant_sel;
                wq_wr_ptr_q             <= wq_wr_ptr_q + 3'd1;
            end
            if (w_fire_last) begin
                wq_rd_ptr_q <= wq_rd_ptr_q + 3'd1;
            end
            wq_count_q <= wq_count_q + (aw_fire ? 4'd1 : 4'd0) - (w_fire_last ? 4'd1 : 4'd0);
        end
    end

    // =========================================================================
    // 3. B & R Response Demultiplexing by Top 2 ID Bits
    // =========================================================================
    wire [1:0] b_dst = s_bid_i[S_ID_W-1:M_ID_W];
    assign m0_bvalid_o = s_bvalid_i && (b_dst == 2'd0);
    assign m1_bvalid_o = s_bvalid_i && (b_dst == 2'd1);
    assign m2_bvalid_o = s_bvalid_i && (b_dst == 2'd2);
    assign m0_bid_o    = s_bid_i[M_ID_W-1:0];
    assign m1_bid_o    = s_bid_i[M_ID_W-1:0];
    assign m2_bid_o    = s_bid_i[M_ID_W-1:0];
    assign m0_bresp_o  = s_bresp_i;
    assign m1_bresp_o  = s_bresp_i;
    assign m2_bresp_o  = s_bresp_i;
    assign s_bready_o  = (b_dst == 2'd0) ? m0_bready_i :
                         (b_dst == 2'd1) ? m1_bready_i :
                         (b_dst == 2'd2) ? m2_bready_i : 1'b1;

    wire [1:0] r_dst = s_rid_i[S_ID_W-1:M_ID_W];
    assign m0_rvalid_o = s_rvalid_i && (r_dst == 2'd0);
    assign m1_rvalid_o = s_rvalid_i && (r_dst == 2'd1);
    assign m2_rvalid_o = s_rvalid_i && (r_dst == 2'd2);
    assign m0_rid_o    = s_rid_i[M_ID_W-1:0];
    assign m1_rid_o    = s_rid_i[M_ID_W-1:0];
    assign m2_rid_o    = s_rid_i[M_ID_W-1:0];
    assign m0_rdata_o  = s_rdata_i;
    assign m1_rdata_o  = s_rdata_i;
    assign m2_rdata_o  = s_rdata_i;
    assign m0_rresp_o  = s_rresp_i;
    assign m1_rresp_o  = s_rresp_i;
    assign m2_rresp_o  = s_rresp_i;
    assign m0_rlast_o  = s_rlast_i;
    assign m1_rlast_o  = s_rlast_i;
    assign m2_rlast_o  = s_rlast_i;
    assign s_rready_o  = (r_dst == 2'd0) ? m0_rready_i :
                         (r_dst == 2'd1) ? m1_rready_i :
                         (r_dst == 2'd2) ? m2_rready_i : 1'b1;

endmodule

`endif // FURSOY_FPGA_AXI_XBAR_3TO1_SV
