// =============================================================================
// Fursoy Slice-3.5 Full-Bandwidth AXI4 Register Slice (SLR1 <-> SLR2 SLL Crossing)
// =============================================================================
// - Pure synthesizable SystemVerilog 2-entry skid buffer breaking BOTH valid
//   and ready timing paths on all 5 AXI4 channels (AW, W, B, AR, R) at 250 MHz.
// - Zero combinational feedthrough; zero behavioral *, /, or % operators;
//   Lint-clean under Verilator -Wall --assert and compatible with Vivado SLR pblocks.
// =============================================================================

`ifndef CL_FURSOY_AXI_REG_SLICE_SV
`define CL_FURSOY_AXI_REG_SLICE_SV

`include "cl_fursoy_axi_skid.sv"

module cl_fursoy_axi_reg_slice #(
    parameter int unsigned ID_W   = 16,
    parameter int unsigned ADDR_W = 64,
    parameter int unsigned DATA_W = 512
) (
    input  logic                aclk,
    input  logic                aresetn,

    // Slave side (from SLR1 xbar or upstream slice)
    input  logic                s_axi_awvalid,
    output logic                s_axi_awready,
    input  logic [ID_W-1:0]     s_axi_awid,
    input  logic [ADDR_W-1:0]   s_axi_awaddr,
    input  logic [7:0]          s_axi_awlen,
    input  logic [2:0]          s_axi_awsize,
    input  logic [1:0]          s_axi_awburst,

    input  logic                s_axi_wvalid,
    output logic                s_axi_wready,
    input  logic [DATA_W-1:0]   s_axi_wdata,
    input  logic [DATA_W/8-1:0] s_axi_wstrb,
    input  logic                s_axi_wlast,

    output logic                s_axi_bvalid,
    input  logic                s_axi_bready,
    output logic [ID_W-1:0]     s_axi_bid,
    output logic [1:0]          s_axi_bresp,

    input  logic                s_axi_arvalid,
    output logic                s_axi_arready,
    input  logic [ID_W-1:0]     s_axi_arid,
    input  logic [ADDR_W-1:0]   s_axi_araddr,
    input  logic [7:0]          s_axi_arlen,
    input  logic [2:0]          s_axi_arsize,
    input  logic [1:0]          s_axi_arburst,

    output logic                s_axi_rvalid,
    input  logic                s_axi_rready,
    output logic [ID_W-1:0]     s_axi_rid,
    output logic [DATA_W-1:0]   s_axi_rdata,
    output logic [1:0]          s_axi_rresp,
    output logic                s_axi_rlast,

    // Master side (to downstream slice or SLR2 sh_ddr)
    output logic                m_axi_awvalid,
    input  logic                m_axi_awready,
    output logic [ID_W-1:0]     m_axi_awid,
    output logic [ADDR_W-1:0]   m_axi_awaddr,
    output logic [7:0]          m_axi_awlen,
    output logic [2:0]          m_axi_awsize,
    output logic [1:0]          m_axi_awburst,

    output logic                m_axi_wvalid,
    input  logic                m_axi_wready,
    output logic [DATA_W-1:0]   m_axi_wdata,
    output logic [DATA_W/8-1:0] m_axi_wstrb,
    output logic                m_axi_wlast,

    input  logic                m_axi_bvalid,
    output logic                m_axi_bready,
    input  logic [ID_W-1:0]     m_axi_bid,
    input  logic [1:0]          m_axi_bresp,

    output logic                m_axi_arvalid,
    input  logic                m_axi_arready,
    output logic [ID_W-1:0]     m_axi_arid,
    output logic [ADDR_W-1:0]   m_axi_araddr,
    output logic [7:0]          m_axi_arlen,
    output logic [2:0]          m_axi_arsize,
    output logic [1:0]          m_axi_arburst,

    input  logic                m_axi_rvalid,
    output logic                m_axi_rready,
    input  logic [ID_W-1:0]     m_axi_rid,
    input  logic [DATA_W-1:0]   m_axi_rdata,
    input  logic [1:0]          m_axi_rresp,
    input  logic                m_axi_rlast
);
    localparam int unsigned AW_W = ID_W + ADDR_W + 8 + 3 + 2;
    localparam int unsigned W_W  = DATA_W + (DATA_W / 8) + 1;
    localparam int unsigned B_W  = ID_W + 2;
    localparam int unsigned AR_W = ID_W + ADDR_W + 8 + 3 + 2;
    localparam int unsigned R_W  = ID_W + DATA_W + 2 + 1;

    cl_fursoy_axi_skid #(.W(AW_W)) u_aw_skid (
        .clk_i     (aclk),
        .rst_n_i   (aresetn),
        .s_valid_i (s_axi_awvalid),
        .s_ready_o (s_axi_awready),
        .s_data_i  ({s_axi_awid, s_axi_awaddr, s_axi_awlen, s_axi_awsize, s_axi_awburst}),
        .m_valid_o (m_axi_awvalid),
        .m_ready_i (m_axi_awready),
        .m_data_o  ({m_axi_awid, m_axi_awaddr, m_axi_awlen, m_axi_awsize, m_axi_awburst})
    );

    cl_fursoy_axi_skid #(.W(W_W)) u_w_skid (
        .clk_i     (aclk),
        .rst_n_i   (aresetn),
        .s_valid_i (s_axi_wvalid),
        .s_ready_o (s_axi_wready),
        .s_data_i  ({s_axi_wdata, s_axi_wstrb, s_axi_wlast}),
        .m_valid_o (m_axi_wvalid),
        .m_ready_i (m_axi_wready),
        .m_data_o  ({m_axi_wdata, m_axi_wstrb, m_axi_wlast})
    );

    cl_fursoy_axi_skid #(.W(B_W)) u_b_skid (
        .clk_i     (aclk),
        .rst_n_i   (aresetn),
        .s_valid_i (m_axi_bvalid),
        .s_ready_o (m_axi_bready),
        .s_data_i  ({m_axi_bid, m_axi_bresp}),
        .m_valid_o (s_axi_bvalid),
        .m_ready_i (s_axi_bready),
        .m_data_o  ({s_axi_bid, s_axi_bresp})
    );

    cl_fursoy_axi_skid #(.W(AR_W)) u_ar_skid (
        .clk_i     (aclk),
        .rst_n_i   (aresetn),
        .s_valid_i (s_axi_arvalid),
        .s_ready_o (s_axi_arready),
        .s_data_i  ({s_axi_arid, s_axi_araddr, s_axi_arlen, s_axi_arsize, s_axi_arburst}),
        .m_valid_o (m_axi_arvalid),
        .m_ready_i (m_axi_arready),
        .m_data_o  ({m_axi_arid, m_axi_araddr, m_axi_arlen, m_axi_arsize, m_axi_arburst})
    );

    cl_fursoy_axi_skid #(.W(R_W)) u_r_skid (
        .clk_i     (aclk),
        .rst_n_i   (aresetn),
        .s_valid_i (m_axi_rvalid),
        .s_ready_o (m_axi_rready),
        .s_data_i  ({m_axi_rid, m_axi_rdata, m_axi_rresp, m_axi_rlast}),
        .m_valid_o (s_axi_rvalid),
        .m_ready_i (s_axi_rready),
        .m_data_o  ({s_axi_rid, s_axi_rdata, s_axi_rresp, s_axi_rlast})
    );

endmodule

`endif // CL_FURSOY_AXI_REG_SLICE_SV
