`ifndef FURSOY_S3_SRAM_MACROS_SV
`define FURSOY_S3_SRAM_MACROS_SV

// =============================================================================
// Fursoy Slice-3A Canonical 1-Cycle Synchronous 1R1W SRAM Macro Library
// =============================================================================
// Enforces Invariant I1 (docs/architecture/slice3-v1.md §2):
// - Every macro under `ifndef FURSOY_SYNTH_SRAM_BB implements a strict posedge
//   clk_i 1-cycle registered synchronous read (ZERO combinational read paths).
// - Every macro under `ifdef FURSOY_SYNTH_SRAM_BB declares the exact matching
//   port list as a Yosys (* blackbox *) backed by tools/synth/lib/fursoy_s3_sram_sync.lib
//   (clock: true, tCQ = 1.000 ns, tSetup = 0.200 ns, tHold = 0.050 ns,
//    0 combinational read arcs, 0 unconstrained pins).
// - Caller wrappers handle same-cycle write-to-read forwarding explicitly so
//   behavior never depends on foundry SRAM read-during-write collision mode.
// =============================================================================

// -----------------------------------------------------------------------------
// 1. fursoy_sram_1r1w_64x176 — L1I Tag SRAM (64 sets x 4 ways x 44b tag)
//    wmask_i[3:0]: 1 write-enable bit per 44-bit way
// -----------------------------------------------------------------------------
/* verilator lint_off DECLFILENAME */
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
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
endmodule
`else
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
    logic [175:0] mem [0:63];
    logic [175:0] rdata_q;

    initial begin
        for (int i = 0; i < 64; i++) begin
            mem[i] = 176'd0;
        end
        rdata_q = 176'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            for (int w = 0; w < 4; w++) begin
                if (wmask_i[w]) begin
                    mem[waddr_i][w*44 +: 44] <= wdata_i[w*44 +: 44];
                end
            end
        end
    end

    assign rdata_o = rdata_q;
endmodule
`endif

// -----------------------------------------------------------------------------
// 2. fursoy_sram_1r1w_64x256 — L1I Data Bank SRAM (64 sets x 4 ways x 64b)
//    wmask_i[3:0]: 1 write-enable bit per 64-bit way
// -----------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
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
endmodule
`else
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
    logic [255:0] mem [0:63];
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
            for (int w = 0; w < 4; w++) begin
                if (wmask_i[w]) begin
                    mem[waddr_i][w*64 +: 64] <= wdata_i[w*64 +: 64];
                end
            end
        end
    end

    assign rdata_o = rdata_q;
endmodule
`endif

// -----------------------------------------------------------------------------
// 3. fursoy_sram_1r1w_256x256 — BPU BTB SRAM (256 sets x 2 ways x 128b)
//    wmask_i[1:0]: 1 write-enable bit per 128-bit way (RVC-ready entry layout)
// -----------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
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
endmodule
`else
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
    logic [255:0] mem [0:255];
    logic [255:0] rdata_q;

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
            if (wmask_i[0]) mem[waddr_i][127:0]   <= wdata_i[127:0];
            if (wmask_i[1]) mem[waddr_i][255:128] <= wdata_i[255:128];
        end
    end

    assign rdata_o = rdata_q;
endmodule
`endif

// -----------------------------------------------------------------------------
// 4. fursoy_sram_1r1w_1024x4 — BPU TAGE T0 Base Bimodal SRAM (1024 x 2 slots x 2b)
//    wmask_i[1:0]: 1 write-enable bit per 2-bit slot
// -----------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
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
endmodule
`else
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
    logic [3:0] mem [0:1023];
    logic [3:0] rdata_q;

    initial begin
        for (int i = 0; i < 1024; i++) begin
            mem[i] = 4'd0;
        end
        rdata_q = 4'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            if (wmask_i[0]) mem[waddr_i][1:0] <= wdata_i[1:0];
            if (wmask_i[1]) mem[waddr_i][3:2] <= wdata_i[3:2];
        end
    end

    assign rdata_o = rdata_q;
endmodule
`endif

// -----------------------------------------------------------------------------
// 5. fursoy_sram_1r1w_256x32 — BPU TAGE Tagged Table SRAM (256 sets x 2 slots x 16b)
//    wmask_i[1:0]: 1 write-enable bit per 16-bit slot
// -----------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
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
endmodule
`else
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
    logic [31:0] mem [0:255];
    logic [31:0] rdata_q;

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
            if (wmask_i[0]) mem[waddr_i][15:0]  <= wdata_i[15:0];
            if (wmask_i[1]) mem[waddr_i][31:16] <= wdata_i[31:16];
        end
    end

    assign rdata_o = rdata_q;
endmodule
`endif

// -----------------------------------------------------------------------------
// 6. fursoy_sram_1r1w_64x80 — BPU Indirect Branch Predictor SRAM (64 x {16b tag, 64b target})
// -----------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
module fursoy_sram_1r1w_64x80 (
    input  logic        clk_i,
    input  logic        ren_i,
    input  logic [5:0]  raddr_i,
    output logic [79:0] rdata_o,
    input  logic        wen_i,
    input  logic [5:0]  waddr_i,
    input  logic [79:0] wdata_i
);
endmodule
`else
module fursoy_sram_1r1w_64x80 (
    input  logic        clk_i,
    input  logic        ren_i,
    input  logic [5:0]  raddr_i,
    output logic [79:0] rdata_o,
    input  logic        wen_i,
    input  logic [5:0]  waddr_i,
    input  logic [79:0] wdata_i
);
    logic [79:0] mem [0:63];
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
`endif

// -----------------------------------------------------------------------------
// 7. fursoy_sram_1r1w_64x64_bm8 — VRF Bank SRAM (64 pregs x 64b, per-byte wmask)
//    wmask_i[7:0]: 1 write-enable bit per byte
// -----------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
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
endmodule
`else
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
    logic [63:0] mem [0:63];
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
`endif

// -----------------------------------------------------------------------------
// 8. fursoy_sram_1r1w_64x256_bm32 — L1D Data Bank SRAM (64 sets x 4 ways x 64b)
//    wmask_i[31:0]: 1 write-enable bit per byte across 4 ways (8 bytes/way)
// -----------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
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
endmodule
`else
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
    logic [255:0] mem [0:63];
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
`endif

// -----------------------------------------------------------------------------
// 9. fursoy_sram_1r1w_512x256 — L2 Data Half-Line SRAM (512 sets x 256b)
//    16 instances (8 ways x 2 halves) implement the 256 KiB shared L2 data array.
// -----------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
module fursoy_sram_1r1w_512x256 (
    input  logic         clk_i,
    input  logic         ren_i,
    input  logic [8:0]   raddr_i,
    output logic [255:0] rdata_o,
    input  logic         wen_i,
    input  logic [8:0]   waddr_i,
    input  logic [255:0] wdata_i
);
endmodule
`else
module fursoy_sram_1r1w_512x256 (
    input  logic         clk_i,
    input  logic         ren_i,
    input  logic [8:0]   raddr_i,
    output logic [255:0] rdata_o,
    input  logic         wen_i,
    input  logic [8:0]   waddr_i,
    input  logic [255:0] wdata_i
);
    logic [255:0] mem [0:511];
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
`endif

// -----------------------------------------------------------------------------
// 10. fursoy_sram_1r1w_512x164 — L2 Tag SRAM (512 sets x 4 ways x 41b tag)
//     2 instances implement 8-way L2 tags; wmask_i[3:0] selects 41b ways.
// -----------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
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
endmodule
`else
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
    logic [163:0] mem [0:511];
    logic [163:0] rdata_q;

    initial begin
        for (int i = 0; i < 512; i++) begin
            mem[i] = 164'd0;
        end
        rdata_q = 164'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            for (int w = 0; w < 4; w++) begin
                if (wmask_i[w]) begin
                    mem[waddr_i][w*41 +: 41] <= wdata_i[w*41 +: 41];
                end
            end
        end
    end

    assign rdata_o = rdata_q;
endmodule
`endif

// -----------------------------------------------------------------------------
// 11. fursoy_sram_1r1w_512x80_bm8 — L2 Directory/Meta SRAM (512 sets x 8 ways x 10b)
//     wmask_i[7:0]: 1 write-enable bit per 10-bit way slot
//     ({1'b0, dirty[0], dir_state[1:0], sharers[3:0], owner[1:0]}).
// -----------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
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
endmodule
`else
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
    logic [79:0] mem [0:511];
    logic [79:0] rdata_q;

    initial begin
        for (int i = 0; i < 512; i++) begin
            mem[i] = 80'd0;
        end
        rdata_q = 80'd0;
    end

    always_ff @(posedge clk_i) begin
        if (ren_i) begin
            rdata_q <= mem[raddr_i];
        end
        if (wen_i) begin
            for (int w = 0; w < 8; w++) begin
                if (wmask_i[w]) begin
                    mem[waddr_i][w*10 +: 10] <= wdata_i[w*10 +: 10];
                end
            end
        end
    end

    assign rdata_o = rdata_q;
endmodule
`endif

// -----------------------------------------------------------------------------
// 12. fursoy_sram_1r1w_512x32 — BPU TAGE 6-Table Tagged SRAM (512 sets x 2 slots x 16b)
//     wmask_i[1:0]: 1 write-enable bit per 16-bit slot (S3A-M3b)
// -----------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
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
endmodule
`else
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
    logic [31:0] mem [0:511];
    logic [31:0] rdata_q;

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
            if (wmask_i[0]) mem[waddr_i][15:0]  <= wdata_i[15:0];
            if (wmask_i[1]) mem[waddr_i][31:16] <= wdata_i[31:16];
        end
    end

    assign rdata_o = rdata_q;
endmodule
`endif

// -----------------------------------------------------------------------------
// 13. fursoy_sram_1r1w_128x80 — BPU IBP SRAM (128 entries x {tag[15:0], target[63:0]})
//     S3A-M3b 2x IBP capacity expansion
// -----------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
(* blackbox *)
module fursoy_sram_1r1w_128x80 (
    input  logic        clk_i,
    input  logic        ren_i,
    input  logic [6:0]  raddr_i,
    output logic [79:0] rdata_o,
    input  logic        wen_i,
    input  logic [6:0]  waddr_i,
    input  logic [79:0] wdata_i
);
endmodule
`else
module fursoy_sram_1r1w_128x80 (
    input  logic        clk_i,
    input  logic        ren_i,
    input  logic [6:0]  raddr_i,
    output logic [79:0] rdata_o,
    input  logic        wen_i,
    input  logic [6:0]  waddr_i,
    input  logic [79:0] wdata_i
);
    logic [79:0] mem [0:127];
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
`endif

/* verilator lint_on DECLFILENAME */
`endif // FURSOY_S3_SRAM_MACROS_SV
