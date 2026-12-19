`ifndef S35_M1_SRAM_BANK_TOP_SV
`define S35_M1_SRAM_BANK_TOP_SV

// Unified 13-macro harness compiled twice (once against frozen
// rtl/core/fursoy_s3_sram_macros.sv, once against fpga/rtl/fursoy_s3_sram_macros_fpga.sv)
// for bit-exact, cycle-exact differential equivalence verification (Invariant I35-2).

module s35_m1_sram_bank_top (
    input  logic         clk_i,
    input  logic         ren_i,
    input  logic         wen_i,
    input  logic [9:0]   raddr_i,
    input  logic [9:0]   waddr_i,
    input  logic [31:0]  wmask_i,
    input  logic [255:0] wdata_i,

    output logic [175:0] rdata_64x176_o,
    output logic [255:0] rdata_64x256_o,
    output logic [255:0] rdata_256x256_o,
    output logic [3:0]   rdata_1024x4_o,
    output logic [31:0]  rdata_256x32_o,
    output logic [79:0]  rdata_64x80_o,
    output logic [63:0]  rdata_64x64_bm8_o,
    output logic [255:0] rdata_64x256_bm32_o,
    output logic [255:0] rdata_512x256_o,
    output logic [163:0] rdata_512x164_o,
    output logic [79:0]  rdata_512x80_bm8_o,
    output logic [31:0]  rdata_512x32_o,
    output logic [79:0]  rdata_128x80_o
);
    fursoy_sram_1r1w_64x176 u_01 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[5:0]), .rdata_o(rdata_64x176_o),
        .wen_i(wen_i), .waddr_i(waddr_i[5:0]), .wmask_i(wmask_i[3:0]), .wdata_i(wdata_i[175:0])
    );
    fursoy_sram_1r1w_64x256 u_02 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[5:0]), .rdata_o(rdata_64x256_o),
        .wen_i(wen_i), .waddr_i(waddr_i[5:0]), .wmask_i(wmask_i[3:0]), .wdata_i(wdata_i[255:0])
    );
    fursoy_sram_1r1w_256x256 u_03 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[7:0]), .rdata_o(rdata_256x256_o),
        .wen_i(wen_i), .waddr_i(waddr_i[7:0]), .wmask_i(wmask_i[1:0]), .wdata_i(wdata_i[255:0])
    );
    fursoy_sram_1r1w_1024x4 u_04 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[9:0]), .rdata_o(rdata_1024x4_o),
        .wen_i(wen_i), .waddr_i(waddr_i[9:0]), .wmask_i(wmask_i[1:0]), .wdata_i(wdata_i[3:0])
    );
    fursoy_sram_1r1w_256x32 u_05 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[7:0]), .rdata_o(rdata_256x32_o),
        .wen_i(wen_i), .waddr_i(waddr_i[7:0]), .wmask_i(wmask_i[1:0]), .wdata_i(wdata_i[31:0])
    );
    fursoy_sram_1r1w_64x80 u_06 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[5:0]), .rdata_o(rdata_64x80_o),
        .wen_i(wen_i), .waddr_i(waddr_i[5:0]), .wdata_i(wdata_i[79:0])
    );
    fursoy_sram_1r1w_64x64_bm8 u_07 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[5:0]), .rdata_o(rdata_64x64_bm8_o),
        .wen_i(wen_i), .waddr_i(waddr_i[5:0]), .wmask_i(wmask_i[7:0]), .wdata_i(wdata_i[63:0])
    );
    fursoy_sram_1r1w_64x256_bm32 u_08 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[5:0]), .rdata_o(rdata_64x256_bm32_o),
        .wen_i(wen_i), .waddr_i(waddr_i[5:0]), .wmask_i(wmask_i[31:0]), .wdata_i(wdata_i[255:0])
    );
    fursoy_sram_1r1w_512x256 u_09 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[8:0]), .rdata_o(rdata_512x256_o),
        .wen_i(wen_i), .waddr_i(waddr_i[8:0]), .wdata_i(wdata_i[255:0])
    );
    fursoy_sram_1r1w_512x164 u_10 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[8:0]), .rdata_o(rdata_512x164_o),
        .wen_i(wen_i), .waddr_i(waddr_i[8:0]), .wmask_i(wmask_i[3:0]), .wdata_i(wdata_i[163:0])
    );
    fursoy_sram_1r1w_512x80_bm8 u_11 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[8:0]), .rdata_o(rdata_512x80_bm8_o),
        .wen_i(wen_i), .waddr_i(waddr_i[8:0]), .wmask_i(wmask_i[7:0]), .wdata_i(wdata_i[79:0])
    );
    fursoy_sram_1r1w_512x32 u_12 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[8:0]), .rdata_o(rdata_512x32_o),
        .wen_i(wen_i), .waddr_i(waddr_i[8:0]), .wmask_i(wmask_i[1:0]), .wdata_i(wdata_i[31:0])
    );
    fursoy_sram_1r1w_128x80 u_13 (
        .clk_i(clk_i), .ren_i(ren_i), .raddr_i(raddr_i[6:0]), .rdata_o(rdata_128x80_o),
        .wen_i(wen_i), .waddr_i(waddr_i[6:0]), .wdata_i(wdata_i[79:0])
    );
endmodule

`endif
