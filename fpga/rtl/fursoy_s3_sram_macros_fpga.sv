`ifndef FURSOY_S3_SRAM_MACROS_FPGA_SV
`define FURSOY_S3_SRAM_MACROS_FPGA_SV

// =============================================================================
// Fursoy Slice-3.5 Pure-SV FPGA SDP BRAM Macro Library (Invariant I35-2 / I1)
// =============================================================================
// - Replaces all 13/13 macros from rtl/core/fursoy_s3_sram_macros.sv with ZERO
//   edits to rtl/** by compiling frozen rtl/** with:
//       -DFURSOY_S3_SRAM_MACROS_SV -DFURSOY_SYNTH_SRAM_BB
//   This file uses its own include guard (FURSOY_S3_SRAM_MACROS_FPGA_SV) and
//   deliberately ignores FURSOY_SYNTH_SRAM_BB.
// - All 13 macros use pure synthesizable SystemVerilog Simple Dual-Port (SDP)
//   BRAM inference templates (Vivado UG901 canonical READ_FIRST non-blocking
//   always_ff, 1-cycle registered synchronous read latency, zero-initialized).
// - Non-byte-aligned write masks (64x176 [44b], 1024x4 [2b], 512x164 [41b],
//   512x80_bm8 [10b]) are split into independent per-way/per-slot sub-arrays
//   so Vivado infers BRAM/LUTRAM cleanly without flip-flop fallback.
// - Wide byte-aligned write masks (64x256, 256x256, 512x32, 256x32) expand
//   their way/slot masks into explicit 8-bit byte-enable loops.
// - Simulation-only (`ifndef SYNTHESIS) .mem[] shadows are maintained in the 3
//   split-way macros hierarchically observed by fursoy_s1_l1d.sv:807 and
//   fursoy_s2_l2.sv:527-538; 64x256_bm32 and 512x256 expose .mem[] directly as
//   their canonical BRAM array. Under -DSYNTHESIS, all shadows vanish.
// =============================================================================

/* verilator lint_off DECLFILENAME */

// -----------------------------------------------------------------------------
// 1. fursoy_sram_1r1w_64x176 — L1I/L1D Tag SRAM (64 sets x 4 ways x 44b tag)
//    Non-byte 44b wmask_i[3:0] -> split into 4 independent 64x44 SDP sub-arrays
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_64x176 (
    input  logic         clk_i,
    input  logic         ren_i,
    input  logic [5:0]   raddr_i,
    output logic [175:0] rdata_o,
    input  logic         wen_i,
    input  logic [5:0]   waddr_i,
    input  logic [3:0]   wmask_i,
    input  logic [175:0] wdata_i
);
    (* ram_style = "block" *) logic [43:0] mem_w0 [0:63];
    (* ram_style = "block" *) logic [43:0] mem_w1 [0:63];
    (* ram_style = "block" *) logic [43:0] mem_w2 [0:63];
    (* ram_style = "block" *) logic [43:0] mem_w3 [0:63];

    logic [43:0] rdata_w0_q, rdata_w1_q, rdata_w2_q, rdata_w3_q;

`ifndef SYNTHESIS
    // Observational shadow matching rtl/core/fursoy_s1_l1d.sv:807
    logic [175:0] mem [0:63];
`endif

    initial begin
        for (int i = 0; i < 64; i++) begin
            mem_w0[i] = 44'd0;
            mem_w1[i] = 44'd0;
            mem_w2[i] = 44'd0;
            mem_w3[i] = 44'd0;
`ifndef SYNTHESIS
            mem[i]    = 176'd0;
`endif
        end
        rdata_w0_q = 44'd0;
        rdata_w1_q = 44'd0;
        rdata_w2_q = 44'd0;
        rdata_w3_q = 44'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_w0_q <= mem_w0[raddr_i];
            rdata_w1_q <= mem_w1[raddr_i];
            rdata_w2_q <= mem_w2[raddr_i];
            rdata_w3_q <= mem_w3[raddr_i];
        end
        if (wen_i && wmask_i[0]) mem_w0[waddr_i] <= wdata_i[43:0];
        if (wen_i && wmask_i[1]) mem_w1[waddr_i] <= wdata_i[87:44];
        if (wen_i && wmask_i[2]) mem_w2[waddr_i] <= wdata_i[131:88];
        if (wen_i && wmask_i[3]) mem_w3[waddr_i] <= wdata_i[175:132];
`ifndef SYNTHESIS
        if (wen_i) begin
            if (wmask_i[0]) mem[waddr_i][43:0]    <= wdata_i[43:0];
            if (wmask_i[1]) mem[waddr_i][87:44]   <= wdata_i[87:44];
            if (wmask_i[2]) mem[waddr_i][131:88]  <= wdata_i[131:88];
            if (wmask_i[3]) mem[waddr_i][175:132] <= wdata_i[175:132];
        end
`endif
    end

    assign rdata_o = {rdata_w3_q, rdata_w2_q, rdata_w1_q, rdata_w0_q};
endmodule

// -----------------------------------------------------------------------------
// 2. fursoy_sram_1r1w_64x256 — L1I Data Bank SRAM (64 sets x 4 ways x 64b)
//    Wide byte-aligned wmask_i[3:0] -> explicit 32-lane 8-bit byte enables
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_64x256 (
    input  logic         clk_i,
    input  logic         ren_i,
    input  logic [5:0]   raddr_i,
    output logic [255:0] rdata_o,
    input  logic         wen_i,
    input  logic [5:0]   waddr_i,
    input  logic [3:0]   wmask_i,
    input  logic [255:0] wdata_i
);
    (* ram_style = "block" *) logic [255:0] mem [0:63];
    logic [255:0] rdata_q;
    logic [31:0]  byte_we;

    assign byte_we = {{8{wmask_i[3]}}, {8{wmask_i[2]}}, {8{wmask_i[1]}}, {8{wmask_i[0]}}};

    initial begin
        for (int i = 0; i < 64; i++) begin
            mem[i] = 256'd0;
        end
        rdata_q = 256'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            for (int b = 0; b < 32; b++) begin
                if (byte_we[b]) begin
                    mem[waddr_i][b*8 +: 8] <= wdata_i[b*8 +: 8];
                end
            end
        end
    end

    assign rdata_o = rdata_q;
endmodule

// -----------------------------------------------------------------------------
// 3. fursoy_sram_1r1w_256x256 — BPU BTB SRAM (256 sets x 2 ways x 128b)
//    Wide byte-aligned wmask_i[1:0] -> explicit 32-lane 8-bit byte enables
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_256x256 (
    input  logic         clk_i,
    input  logic         ren_i,
    input  logic [7:0]   raddr_i,
    output logic [255:0] rdata_o,
    input  logic         wen_i,
    input  logic [7:0]   waddr_i,
    input  logic [1:0]   wmask_i,
    input  logic [255:0] wdata_i
);
    (* ram_style = "block" *) logic [255:0] mem [0:255];
    logic [255:0] rdata_q;
    logic [31:0]  byte_we;

    assign byte_we = {{16{wmask_i[1]}}, {16{wmask_i[0]}}};

    initial begin
        for (int i = 0; i < 256; i++) begin
            mem[i] = 256'd0;
        end
        rdata_q = 256'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            for (int b = 0; b < 32; b++) begin
                if (byte_we[b]) begin
                    mem[waddr_i][b*8 +: 8] <= wdata_i[b*8 +: 8];
                end
            end
        end
    end

    assign rdata_o = rdata_q;
endmodule

// -----------------------------------------------------------------------------
// 4. fursoy_sram_1r1w_1024x4 — BPU TAGE T0 Base Bimodal SRAM (1024 x 2 x 2b)
//    Non-byte 2b wmask_i[1:0] -> split into 2 independent 1024x2 SDP sub-arrays
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_1024x4 (
    input  logic       clk_i,
    input  logic       ren_i,
    input  logic [9:0] raddr_i,
    output logic [3:0] rdata_o,
    input  logic       wen_i,
    input  logic [9:0] waddr_i,
    input  logic [1:0] wmask_i,
    input  logic [3:0] wdata_i
);
    (* ram_style = "block" *) logic [1:0] mem_s0 [0:1023];
    (* ram_style = "block" *) logic [1:0] mem_s1 [0:1023];
    logic [1:0] rdata_s0_q, rdata_s1_q;

    initial begin
        for (int i = 0; i < 1024; i++) begin
            mem_s0[i] = 2'd0;
            mem_s1[i] = 2'd0;
        end
        rdata_s0_q = 2'd0;
        rdata_s1_q = 2'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_s0_q <= mem_s0[raddr_i];
            rdata_s1_q <= mem_s1[raddr_i];
        end
        if (wen_i && wmask_i[0]) mem_s0[waddr_i] <= wdata_i[1:0];
        if (wen_i && wmask_i[1]) mem_s1[waddr_i] <= wdata_i[3:2];
    end

    assign rdata_o = {rdata_s1_q, rdata_s0_q};
endmodule

// -----------------------------------------------------------------------------
// 5. fursoy_sram_1r1w_256x32 — BPU TAGE Tagged Table SRAM (256 x 2 x 16b)
//    Wide byte-aligned wmask_i[1:0] -> explicit 4-lane 8-bit byte enables
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_256x32 (
    input  logic        clk_i,
    input  logic        ren_i,
    input  logic [7:0]  raddr_i,
    output logic [31:0] rdata_o,
    input  logic        wen_i,
    input  logic [7:0]  waddr_i,
    input  logic [1:0]  wmask_i,
    input  logic [31:0] wdata_i
);
    (* ram_style = "block" *) logic [31:0] mem [0:255];
    logic [31:0] rdata_q;
    logic [3:0]  byte_we;

    assign byte_we = {{2{wmask_i[1]}}, {2{wmask_i[0]}}};

    initial begin
        for (int i = 0; i < 256; i++) begin
            mem[i] = 32'd0;
        end
        rdata_q = 32'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            for (int b = 0; b < 4; b++) begin
                if (byte_we[b]) begin
                    mem[waddr_i][b*8 +: 8] <= wdata_i[b*8 +: 8];
                end
            end
        end
    end

    assign rdata_o = rdata_q;
endmodule

// -----------------------------------------------------------------------------
// 6. fursoy_sram_1r1w_64x80 — BPU IBP SRAM (64 x 80b, unmasked)
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_64x80 (
    input  logic        clk_i,
    input  logic        ren_i,
    input  logic [5:0]  raddr_i,
    output logic [79:0] rdata_o,
    input  logic        wen_i,
    input  logic [5:0]  waddr_i,
    input  logic [79:0] wdata_i
);
    (* ram_style = "block" *) logic [79:0] mem [0:63];
    logic [79:0] rdata_q;

    initial begin
        for (int i = 0; i < 64; i++) begin
            mem[i] = 80'd0;
        end
        rdata_q = 80'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            mem[waddr_i] <= wdata_i;
        end
    end

    assign rdata_o = rdata_q;
endmodule

// -----------------------------------------------------------------------------
// 7. fursoy_sram_1r1w_64x64_bm8 — VRF Bank SRAM (64 x 64b, per-byte wmask)
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_64x64_bm8 (
    input  logic        clk_i,
    input  logic        ren_i,
    input  logic [5:0]  raddr_i,
    output logic [63:0] rdata_o,
    input  logic        wen_i,
    input  logic [5:0]  waddr_i,
    input  logic [7:0]  wmask_i,
    input  logic [63:0] wdata_i
);
    (* ram_style = "block" *) logic [63:0] mem [0:63];
    logic [63:0] rdata_q;

    initial begin
        for (int i = 0; i < 64; i++) begin
            mem[i] = 64'd0;
        end
        rdata_q = 64'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            for (int b = 0; b < 8; b++) begin
                if (wmask_i[b]) begin
                    mem[waddr_i][b*8 +: 8] <= wdata_i[b*8 +: 8];
                end
            end
        end
    end

    assign rdata_o = rdata_q;
endmodule

// -----------------------------------------------------------------------------
// 8. fursoy_sram_1r1w_64x256_bm32 — L1D Data Bank SRAM (64 x 256b, 32B wmask)
//    Canonical BRAM array is named .mem (directly observed by fursoy_s1_l1d.sv:795)
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_64x256_bm32 (
    input  logic         clk_i,
    input  logic         ren_i,
    input  logic [5:0]   raddr_i,
    output logic [255:0] rdata_o,
    input  logic         wen_i,
    input  logic [5:0]   waddr_i,
    input  logic [31:0]  wmask_i,
    input  logic [255:0] wdata_i
);
    (* ram_style = "block" *) logic [255:0] mem [0:63];
    logic [255:0] rdata_q;

    initial begin
        for (int i = 0; i < 64; i++) begin
            mem[i] = 256'd0;
        end
        rdata_q = 256'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            for (int b = 0; b < 32; b++) begin
                if (wmask_i[b]) begin
                    mem[waddr_i][b*8 +: 8] <= wdata_i[b*8 +: 8];
                end
            end
        end
    end

    assign rdata_o = rdata_q;
endmodule

// -----------------------------------------------------------------------------
// 9. fursoy_sram_1r1w_512x256 — L2 Data Half-Line SRAM (512 x 256b, unmasked)
//    Canonical BRAM array is named .mem (directly observed by fursoy_s2_l2.sv:544-551)
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_512x256 (
    input  logic         clk_i,
    input  logic         ren_i,
    input  logic [8:0]   raddr_i,
    output logic [255:0] rdata_o,
    input  logic         wen_i,
    input  logic [8:0]   waddr_i,
    input  logic [255:0] wdata_i
);
    (* ram_style = "block" *) logic [255:0] mem [0:511];
    logic [255:0] rdata_q;

    initial begin
        for (int i = 0; i < 512; i++) begin
            mem[i] = 256'd0;
        end
        rdata_q = 256'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            mem[waddr_i] <= wdata_i;
        end
    end

    assign rdata_o = rdata_q;
endmodule

// -----------------------------------------------------------------------------
// 10. fursoy_sram_1r1w_512x164 — L2 Tag SRAM (512 sets x 4 ways x 41b tag)
//     Non-byte 41b wmask_i[3:0] -> split into 4 independent 512x41 SDP sub-arrays
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_512x164 (
    input  logic         clk_i,
    input  logic         ren_i,
    input  logic [8:0]   raddr_i,
    output logic [163:0] rdata_o,
    input  logic         wen_i,
    input  logic [8:0]   waddr_i,
    input  logic [3:0]   wmask_i,
    input  logic [163:0] wdata_i
);
    (* ram_style = "block" *) logic [40:0] mem_w0 [0:511];
    (* ram_style = "block" *) logic [40:0] mem_w1 [0:511];
    (* ram_style = "block" *) logic [40:0] mem_w2 [0:511];
    (* ram_style = "block" *) logic [40:0] mem_w3 [0:511];
    logic [40:0] rdata_w0_q, rdata_w1_q, rdata_w2_q, rdata_w3_q;

`ifndef SYNTHESIS
    // Observational shadow matching rtl/platform/fursoy_s2_l2.sv:536-538
    logic [163:0] mem [0:511];
`endif

    initial begin
        for (int i = 0; i < 512; i++) begin
            mem_w0[i] = 41'd0;
            mem_w1[i] = 41'd0;
            mem_w2[i] = 41'd0;
            mem_w3[i] = 41'd0;
`ifndef SYNTHESIS
            mem[i]    = 164'd0;
`endif
        end
        rdata_w0_q = 41'd0;
        rdata_w1_q = 41'd0;
        rdata_w2_q = 41'd0;
        rdata_w3_q = 41'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_w0_q <= mem_w0[raddr_i];
            rdata_w1_q <= mem_w1[raddr_i];
            rdata_w2_q <= mem_w2[raddr_i];
            rdata_w3_q <= mem_w3[raddr_i];
        end
        if (wen_i && wmask_i[0]) mem_w0[waddr_i] <= wdata_i[40:0];
        if (wen_i && wmask_i[1]) mem_w1[waddr_i] <= wdata_i[81:41];
        if (wen_i && wmask_i[2]) mem_w2[waddr_i] <= wdata_i[122:82];
        if (wen_i && wmask_i[3]) mem_w3[waddr_i] <= wdata_i[163:123];
`ifndef SYNTHESIS
        if (wen_i) begin
            if (wmask_i[0]) mem[waddr_i][40:0]    <= wdata_i[40:0];
            if (wmask_i[1]) mem[waddr_i][81:41]   <= wdata_i[81:41];
            if (wmask_i[2]) mem[waddr_i][122:82]  <= wdata_i[122:82];
            if (wmask_i[3]) mem[waddr_i][163:123] <= wdata_i[163:123];
        end
`endif
    end

    assign rdata_o = {rdata_w3_q, rdata_w2_q, rdata_w1_q, rdata_w0_q};
endmodule

// -----------------------------------------------------------------------------
// 11. fursoy_sram_1r1w_512x80_bm8 — L2 Directory/Meta SRAM (512 x 8 ways x 10b)
//     Non-byte 10b wmask_i[7:0] -> split into 8 independent 512x10 SDP sub-arrays
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_512x80_bm8 (
    input  logic        clk_i,
    input  logic        ren_i,
    input  logic [8:0]  raddr_i,
    output logic [79:0] rdata_o,
    input  logic        wen_i,
    input  logic [8:0]  waddr_i,
    input  logic [7:0]  wmask_i,
    input  logic [79:0] wdata_i
);
    (* ram_style = "block" *) logic [9:0] mem_w0 [0:511];
    (* ram_style = "block" *) logic [9:0] mem_w1 [0:511];
    (* ram_style = "block" *) logic [9:0] mem_w2 [0:511];
    (* ram_style = "block" *) logic [9:0] mem_w3 [0:511];
    (* ram_style = "block" *) logic [9:0] mem_w4 [0:511];
    (* ram_style = "block" *) logic [9:0] mem_w5 [0:511];
    (* ram_style = "block" *) logic [9:0] mem_w6 [0:511];
    (* ram_style = "block" *) logic [9:0] mem_w7 [0:511];
    logic [9:0] rdata_w0_q, rdata_w1_q, rdata_w2_q, rdata_w3_q;
    logic [9:0] rdata_w4_q, rdata_w5_q, rdata_w6_q, rdata_w7_q;

`ifndef SYNTHESIS
    // Observational shadow matching rtl/platform/fursoy_s2_l2.sv:527
    logic [79:0] mem [0:511];
`endif

    initial begin
        for (int i = 0; i < 512; i++) begin
            mem_w0[i] = 10'd0;
            mem_w1[i] = 10'd0;
            mem_w2[i] = 10'd0;
            mem_w3[i] = 10'd0;
            mem_w4[i] = 10'd0;
            mem_w5[i] = 10'd0;
            mem_w6[i] = 10'd0;
            mem_w7[i] = 10'd0;
`ifndef SYNTHESIS
            mem[i]    = 80'd0;
`endif
        end
        rdata_w0_q = 10'd0; rdata_w1_q = 10'd0; rdata_w2_q = 10'd0; rdata_w3_q = 10'd0;
        rdata_w4_q = 10'd0; rdata_w5_q = 10'd0; rdata_w6_q = 10'd0; rdata_w7_q = 10'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_w0_q <= mem_w0[raddr_i];
            rdata_w1_q <= mem_w1[raddr_i];
            rdata_w2_q <= mem_w2[raddr_i];
            rdata_w3_q <= mem_w3[raddr_i];
            rdata_w4_q <= mem_w4[raddr_i];
            rdata_w5_q <= mem_w5[raddr_i];
            rdata_w6_q <= mem_w6[raddr_i];
            rdata_w7_q <= mem_w7[raddr_i];
        end
        if (wen_i && wmask_i[0]) mem_w0[waddr_i] <= wdata_i[9:0];
        if (wen_i && wmask_i[1]) mem_w1[waddr_i] <= wdata_i[19:10];
        if (wen_i && wmask_i[2]) mem_w2[waddr_i] <= wdata_i[29:20];
        if (wen_i && wmask_i[3]) mem_w3[waddr_i] <= wdata_i[39:30];
        if (wen_i && wmask_i[4]) mem_w4[waddr_i] <= wdata_i[49:40];
        if (wen_i && wmask_i[5]) mem_w5[waddr_i] <= wdata_i[59:50];
        if (wen_i && wmask_i[6]) mem_w6[waddr_i] <= wdata_i[69:60];
        if (wen_i && wmask_i[7]) mem_w7[waddr_i] <= wdata_i[79:70];
`ifndef SYNTHESIS
        if (wen_i) begin
            if (wmask_i[0]) mem[waddr_i][9:0]   <= wdata_i[9:0];
            if (wmask_i[1]) mem[waddr_i][19:10] <= wdata_i[19:10];
            if (wmask_i[2]) mem[waddr_i][29:20] <= wdata_i[29:20];
            if (wmask_i[3]) mem[waddr_i][39:30] <= wdata_i[39:30];
            if (wmask_i[4]) mem[waddr_i][49:40] <= wdata_i[49:40];
            if (wmask_i[5]) mem[waddr_i][59:50] <= wdata_i[59:50];
            if (wmask_i[6]) mem[waddr_i][69:60] <= wdata_i[69:60];
            if (wmask_i[7]) mem[waddr_i][79:70] <= wdata_i[79:70];
        end
`endif
    end

    assign rdata_o = {rdata_w7_q, rdata_w6_q, rdata_w5_q, rdata_w4_q,
                      rdata_w3_q, rdata_w2_q, rdata_w1_q, rdata_w0_q};
endmodule

// -----------------------------------------------------------------------------
// 12. fursoy_sram_1r1w_512x32 — BPU TAGE Tagged SRAM (512 x 2 slots x 16b)
//     Wide byte-aligned wmask_i[1:0] -> explicit 4-lane 8-bit byte enables
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_512x32 (
    input  logic        clk_i,
    input  logic        ren_i,
    input  logic [8:0]  raddr_i,
    output logic [31:0] rdata_o,
    input  logic        wen_i,
    input  logic [8:0]  waddr_i,
    input  logic [1:0]  wmask_i,
    input  logic [31:0] wdata_i
);
    (* ram_style = "block" *) logic [31:0] mem [0:511];
    logic [31:0] rdata_q;
    logic [3:0]  byte_we;

    assign byte_we = {{2{wmask_i[1]}}, {2{wmask_i[0]}}};

    initial begin
        for (int i = 0; i < 512; i++) begin
            mem[i] = 32'd0;
        end
        rdata_q = 32'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            for (int b = 0; b < 4; b++) begin
                if (byte_we[b]) begin
                    mem[waddr_i][b*8 +: 8] <= wdata_i[b*8 +: 8];
                end
            end
        end
    end

    assign rdata_o = rdata_q;
endmodule

// -----------------------------------------------------------------------------
// 13. fursoy_sram_1r1w_128x80 — BPU IBP SRAM (128 x 80b, unmasked)
// -----------------------------------------------------------------------------
module fursoy_sram_1r1w_128x80 (
    input  logic        clk_i,
    input  logic        ren_i,
    input  logic [6:0]  raddr_i,
    output logic [79:0] rdata_o,
    input  logic        wen_i,
    input  logic [6:0]  waddr_i,
    input  logic [79:0] wdata_i
);
    (* ram_style = "block" *) logic [79:0] mem [0:127];
    logic [79:0] rdata_q;

    initial begin
        for (int i = 0; i < 128; i++) begin
            mem[i] = 80'd0;
        end
        rdata_q = 80'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            mem[waddr_i] <= wdata_i;
        end
    end

    assign rdata_o = rdata_q;
endmodule

/* verilator lint_on DECLFILENAME */
`endif // FURSOY_S3_SRAM_MACROS_FPGA_SV
