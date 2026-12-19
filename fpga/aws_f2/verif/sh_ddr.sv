// Lightweight lint-only mock for AWS F2 sh_ddr (exact port signature of
// build/aws-fpga/hdk/common/shell_stable/design/sh_ddr/sh_ddr.stub.sv @ e023d3b3).
// NEVER used in Vivado synthesis.
module sh_ddr #(
    parameter int unsigned DDR_PRESENT  = 1,
    parameter int unsigned DDR_IO       = 1,
    parameter int unsigned DATA_WIDTH   = 512,
    parameter int unsigned ADDR_WIDTH   = 64,
    parameter int unsigned ID_WIDTH     = 16,
    parameter int unsigned LEN_WIDTH    = 8,
    parameter int unsigned AXUSER_WIDTH = 1
) (
    input  logic                       clk,
    input  logic                       rst_n,
    input  logic                       stat_clk,
    input  logic                       stat_rst_n,

    input  logic                       CLK_DIMM_DP,
    input  logic                       CLK_DIMM_DN,
    output logic                       M_ACT_N,
    output logic [17:0]                M_MA,
    output logic [1:0]                 M_BA,
    output logic [1:0]                 M_BG,
    output logic [1:0]                 M_CKE,
    output logic [1:0]                 M_ODT,
    output logic [1:0]                 M_CS_N,
    output logic [1:0]                 M_CLK_DN,
    output logic [1:0]                 M_CLK_DP,
    output logic                       M_PAR,
    inout  wire  [63:0]                M_DQ,
    inout  wire  [7:0]                 M_ECC,
    inout  wire  [17:0]                M_DQS_DP,
    inout  wire  [17:0]                M_DQS_DN,
    output logic                       cl_RST_DIMM_N,

    input  logic [ID_WIDTH-1:0]        cl_sh_ddr_axi_awid,
    input  logic [ADDR_WIDTH-1:0]      cl_sh_ddr_axi_awaddr,
    input  logic [LEN_WIDTH-1:0]       cl_sh_ddr_axi_awlen,
    input  logic [2:0]                 cl_sh_ddr_axi_awsize,
    input  logic                       cl_sh_ddr_axi_awvalid,
    input  logic [1:0]                 cl_sh_ddr_axi_awburst,
    input  logic [AXUSER_WIDTH-1:0]    cl_sh_ddr_axi_awuser,
    output logic                       cl_sh_ddr_axi_awready,

    input  logic [DATA_WIDTH-1:0]      cl_sh_ddr_axi_wdata,
    input  logic [(DATA_WIDTH>>3)-1:0] cl_sh_ddr_axi_wstrb,
    input  logic                       cl_sh_ddr_axi_wlast,
    input  logic                       cl_sh_ddr_axi_wvalid,
    output logic                       cl_sh_ddr_axi_wready,

    output logic [ID_WIDTH-1:0]        cl_sh_ddr_axi_bid,
    output logic [1:0]                 cl_sh_ddr_axi_bresp,
    output logic                       cl_sh_ddr_axi_bvalid,
    input  logic                       cl_sh_ddr_axi_bready,

    input  logic [ID_WIDTH-1:0]        cl_sh_ddr_axi_arid,
    input  logic [ADDR_WIDTH-1:0]      cl_sh_ddr_axi_araddr,
    input  logic [LEN_WIDTH-1:0]       cl_sh_ddr_axi_arlen,
    input  logic [2:0]                 cl_sh_ddr_axi_arsize,
    input  logic                       cl_sh_ddr_axi_arvalid,
    input  logic [1:0]                 cl_sh_ddr_axi_arburst,
    input  logic [AXUSER_WIDTH-1:0]    cl_sh_ddr_axi_aruser,
    output logic                       cl_sh_ddr_axi_arready,

    output logic [ID_WIDTH-1:0]        cl_sh_ddr_axi_rid,
    output logic [DATA_WIDTH-1:0]      cl_sh_ddr_axi_rdata,
    output logic [1:0]                 cl_sh_ddr_axi_rresp,
    output logic                       cl_sh_ddr_axi_rlast,
    output logic                       cl_sh_ddr_axi_rvalid,
    input  logic                       cl_sh_ddr_axi_rready,

    input  logic [7:0]                 sh_ddr_stat_bus_addr,
    input  logic [31:0]                sh_ddr_stat_bus_wdata,
    input  logic                       sh_ddr_stat_bus_wr,
    input  logic                       sh_ddr_stat_bus_rd,
    output logic                       sh_ddr_stat_bus_ack,
    output logic [31:0]                sh_ddr_stat_bus_rdata,

    output logic [7:0]                 ddr_sh_stat_int,
    output logic                       sh_cl_ddr_is_ready
);
    assign M_ACT_N               = 1'b1;
    assign M_MA                  = 18'd0;
    assign M_BA                  = 2'd0;
    assign M_BG                  = 2'd0;
    assign M_CKE                 = 2'd0;
    assign M_ODT                 = 2'd0;
    assign M_CS_N                = 2'b11;
    assign M_CLK_DN              = 2'd0;
    assign M_CLK_DP              = 2'd0;
    assign M_PAR                 = 1'b0;
    assign cl_RST_DIMM_N         = rst_n;

    assign cl_sh_ddr_axi_awready = 1'b1;
    assign cl_sh_ddr_axi_wready  = 1'b1;
    assign cl_sh_ddr_axi_bid     = '0;
    assign cl_sh_ddr_axi_bresp   = 2'b00;
    assign cl_sh_ddr_axi_bvalid  = 1'b0;
    assign cl_sh_ddr_axi_arready = 1'b1;
    assign cl_sh_ddr_axi_rid     = '0;
    assign cl_sh_ddr_axi_rdata   = '0;
    assign cl_sh_ddr_axi_rresp   = 2'b00;
    assign cl_sh_ddr_axi_rlast   = 1'b0;
    assign cl_sh_ddr_axi_rvalid  = 1'b0;

    assign sh_ddr_stat_bus_ack   = 1'b1;
    assign sh_ddr_stat_bus_rdata = 32'd0;
    assign ddr_sh_stat_int       = 8'd0;
    assign sh_cl_ddr_is_ready    = (DDR_PRESENT != 0) ? rst_n : 1'b1;

    wire _unused = &{
        1'b0, DDR_IO[0], clk, stat_clk, stat_rst_n, CLK_DIMM_DP, CLK_DIMM_DN,
        M_DQ, M_ECC, M_DQS_DP, M_DQS_DN,
        cl_sh_ddr_axi_awid, cl_sh_ddr_axi_awaddr, cl_sh_ddr_axi_awlen, cl_sh_ddr_axi_awsize,
        cl_sh_ddr_axi_awvalid, cl_sh_ddr_axi_awburst, cl_sh_ddr_axi_awuser,
        cl_sh_ddr_axi_wdata, cl_sh_ddr_axi_wstrb, cl_sh_ddr_axi_wlast, cl_sh_ddr_axi_wvalid,
        cl_sh_ddr_axi_bready,
        cl_sh_ddr_axi_arid, cl_sh_ddr_axi_araddr, cl_sh_ddr_axi_arlen, cl_sh_ddr_axi_arsize,
        cl_sh_ddr_axi_arvalid, cl_sh_ddr_axi_arburst, cl_sh_ddr_axi_aruser,
        cl_sh_ddr_axi_rready,
        sh_ddr_stat_bus_addr, sh_ddr_stat_bus_wdata, sh_ddr_stat_bus_wr, sh_ddr_stat_bus_rd
    };
endmodule
