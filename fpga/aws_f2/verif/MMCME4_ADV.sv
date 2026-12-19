// Lightweight lint-only mock for Xilinx UltraScale+ MMCME4_ADV primitive.
// NEVER used in Vivado synthesis.
module MMCME4_ADV #(
    parameter string BANDWIDTH        = "OPTIMIZED",
    parameter real   CLKFBOUT_MULT_F  = 10.0,
    parameter real   CLKIN1_PERIOD    = 10.0,
    parameter real   CLKOUT0_DIVIDE_F = 40.0,
    parameter int    DIVCLK_DIVIDE    = 1,
    parameter string STARTUP_WAIT     = "FALSE"
) (
    input  logic        CLKIN1,
    input  logic        CLKIN2,
    input  logic        CLKINSEL,
    input  logic        CLKFBIN,
    output logic        CLKFBOUT,
    output logic        CLKFBOUTB,
    output logic        CLKOUT0,
    output logic        CLKOUT0B,
    output logic        CLKOUT1,
    output logic        CLKOUT1B,
    output logic        CLKOUT2,
    output logic        CLKOUT2B,
    output logic        CLKOUT3,
    output logic        CLKOUT3B,
    output logic        CLKOUT4,
    output logic        CLKOUT5,
    output logic        CLKOUT6,
    output logic        CDDCDONE,
    input  logic        CDDCREQ,
    output logic        CLKINSTOPPED,
    output logic        CLKFBSTOPPED,
    input  logic [6:0]  DADDR,
    input  logic        DCLK,
    input  logic        DEN,
    input  logic [15:0] DI,
    output logic [15:0] DO,
    output logic        DRDY,
    input  logic        DWE,
    output logic        LOCKED,
    input  logic        PSCLK,
    output logic        PSDONE,
    input  logic        PSEN,
    input  logic        PSINCDEC,
    input  logic        PWRDWN,
    input  logic        RST
);
    assign CLKFBOUT     = CLKIN1;
    assign CLKFBOUTB    = ~CLKIN1;
    assign CLKOUT0      = CLKIN1;
    assign CLKOUT0B     = ~CLKIN1;
    assign CLKOUT1      = 1'b0;
    assign CLKOUT1B     = 1'b1;
    assign CLKOUT2      = 1'b0;
    assign CLKOUT2B     = 1'b1;
    assign CLKOUT3      = 1'b0;
    assign CLKOUT3B     = 1'b1;
    assign CLKOUT4      = 1'b0;
    assign CLKOUT5      = 1'b0;
    assign CLKOUT6      = 1'b0;
    assign CDDCDONE     = 1'b0;
    assign CLKINSTOPPED = 1'b0;
    assign CLKFBSTOPPED = 1'b0;
    assign DO           = 16'd0;
    assign DRDY         = 1'b0;
    assign LOCKED       = ~RST;
    assign PSDONE       = 1'b0;

    wire _unused = &{
        1'b0, (DIVCLK_DIVIDE != 0), (CLKFBOUT_MULT_F > 0.0), (CLKIN1_PERIOD > 0.0),
        (CLKOUT0_DIVIDE_F > 0.0), (BANDWIDTH != ""), (STARTUP_WAIT != ""),
        CLKIN2, CLKINSEL, CLKFBIN, CDDCREQ, DADDR, DCLK, DEN, DI, DWE,
        PSCLK, PSEN, PSINCDEC, PWRDWN
    };
endmodule
