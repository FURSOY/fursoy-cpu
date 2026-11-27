`ifndef FURSOY_S1_VRF_SV
`define FURSOY_S1_VRF_SV

// =============================================================================
// Fursoy Slice-3A 256-bit Vector Register File (VRF) — 1-Cycle Sync SRAM
// =============================================================================
// Sizing: 64 physical vector registers x 256 bits (VLEN = 256, ELEN = 64, 2.0 KiB).
// Reference: docs/architecture/slice3-v1.md §2 (I1, I6), §3.2.5
//
// Invariants:
// - 4 Independent 64-bit Banks per physical register backed by canonical 1-cycle
//   synchronous 1R1W SRAM macros (fursoy_sram_1r1w_64x64_bm8, 4 banks x 4 read
//   ports mirrored for single-cycle 4R1W bandwidth without multi-port SRAMs).
// - Strict 1-cycle registered read latency on all 4 functional read ports
//   (rdata0..3 reflect raddr0..3 latched on the previous posedge clk_i).
// - 1-cycle registered write-to-read forwarding guarantees exact RAW semantics
//   when a read and write target the same physical vector register on the same
//   clock edge, independent of SRAM read-during-write collision mode.
// - 64-bit vrf_valid_q bitmap provides deterministic 1-cycle reset-to-zero
//   semantics across mid-simulation resets even on partial byte-masked writes.
// - Non-destructive probe_pdata_o is simulation-only (`ifndef FURSOY_SYNTH_SRAM_BB).
// =============================================================================

`include "fursoy_s1_pkg.sv"
`include "fursoy_s3_sram_macros.sv"

/* verilator lint_off UNUSEDSIGNAL */
module fursoy_s1_vrf
    import fursoy_s1_pkg::*;
(
    input  logic              clk_i,
    input  logic              rst_i,

    // -------------------------------------------------------------------------
    // 4 Synchronous 1-Cycle Read Ports (Address at T -> Data at T+1)
    // -------------------------------------------------------------------------
    // Read Port 0: vs2 / vs1
    input  vreg_t             raddr0_v_i,
    input  logic [3:0]        ren0_bank_i,
    output logic [255:0]      rdata0_v_o,

    // Read Port 1: vs1 / vs2
    input  vreg_t             raddr1_v_i,
    input  logic [3:0]        ren1_bank_i,
    output logic [255:0]      rdata1_v_o,

    // Read Port 2: v0 (Mask)
    input  vreg_t             raddr2_v_i,
    input  logic [3:0]        ren2_bank_i,
    output logic [255:0]      rdata2_v_o,

    // Read Port 3: old_vd (Mask/Tail/vstart Undisturbed Merge Source)
    input  vreg_t             raddr3_v_i,
    input  logic [3:0]        ren3_bank_i,
    output logic [255:0]      rdata3_v_o,

    // -------------------------------------------------------------------------
    // 1 Execution Writeback Port (Validated Writeback Stage: WB)
    // -------------------------------------------------------------------------
    input  logic              w0_valid_i,
    input  vreg_t             w0_paddr_i,
    input  logic [3:0]        w0_bank_mask_i,
    input  logic [31:0]       w0_byte_mask_i,
    input  logic [255:0]      w0_data_i,

    // -------------------------------------------------------------------------
    // Diagnostic Multi-Bank Collision Detection Outputs
    // -------------------------------------------------------------------------
    output logic [3:0]        bank_collision_o,

    // -------------------------------------------------------------------------
    // Testbench / Debug Direct Initialization Write Port
    // -------------------------------------------------------------------------
    input  logic              test_w_valid_i,
    input  vreg_t             test_w_paddr_i,
    input  logic [31:0]       test_w_byte_mask_i,
    input  logic [255:0]      test_w_data_i,

    // -------------------------------------------------------------------------
    // Testbench / Diagnostics Read Probe Port (Simulation-only non-destructive)
    // -------------------------------------------------------------------------
    input  vreg_t             probe_paddr_i,
    output logic [255:0]      probe_pdata_o
);

    // -------------------------------------------------------------------------
    // 64-bit Reset-Hygiene Valid Bitmap (deterministic zero after rst_i)
    // -------------------------------------------------------------------------
    logic [VRF_NUM_PREGS-1:0] vrf_valid_q;

    // Effective write mux (test_w has highest precedence during setup)
    wire        eff_w_valid = test_w_valid_i || w0_valid_i;
    wire vreg_t eff_w_paddr = test_w_valid_i ? test_w_paddr_i : w0_paddr_i;
    wire        eff_w_first = !vrf_valid_q[eff_w_paddr];

    logic [31:0]  raw_w_bmask;
    logic [31:0]  eff_w_bmask;
    logic [255:0] eff_w_data;
    logic [3:0]   bank_wen;

    always_comb begin
        for (int b = 0; b < 4; b++) begin
            raw_w_bmask[b*8 +: 8] = test_w_valid_i
                ? test_w_byte_mask_i[b*8 +: 8]
                : (w0_bank_mask_i[b] ? w0_byte_mask_i[b*8 +: 8] : 8'h00);
        end
        // On first write after reset, initialize all 32 bytes (0 for unmasked bytes)
        eff_w_bmask = eff_w_first ? 32'hFFFF_FFFF : raw_w_bmask;
        for (int k = 0; k < 32; k++) begin
            if (raw_w_bmask[k]) begin
                eff_w_data[k*8 +: 8] = test_w_valid_i ? test_w_data_i[k*8 +: 8] : w0_data_i[k*8 +: 8];
            end else begin
                eff_w_data[k*8 +: 8] = 8'd0;
            end
        end
        for (int b = 0; b < 4; b++) begin
            bank_wen[b] = eff_w_valid && (|eff_w_bmask[b*8 +: 8]);
        end
    end

    // -------------------------------------------------------------------------
    // 4-Bank x 4-Port Mirrored 1R1W Synchronous SRAM Macros (64 x 64b each)
    // -------------------------------------------------------------------------
    vreg_t raddr_vec [4];
    assign raddr_vec[0] = raddr0_v_i;
    assign raddr_vec[1] = raddr1_v_i;
    assign raddr_vec[2] = raddr2_v_i;
    assign raddr_vec[3] = raddr3_v_i;

    logic [63:0] sram_rdata [4][4]; // [port][bank]

    generate
        for (genvar b = 0; b < 4; b++) begin : gen_bank
            for (genvar p = 0; p < 4; p++) begin : gen_port
                fursoy_sram_1r1w_64x64_bm8 u_vrf_sram (
                    .clk_i   (clk_i),
                    .ren_i   (1'b1),
                    .raddr_i (raddr_vec[p]),
                    .rdata_o (sram_rdata[p][b]),
                    .wen_i   (bank_wen[b]),
                    .waddr_i (eff_w_paddr),
                    .wmask_i (eff_w_bmask[b*8 +: 8]),
                    .wdata_i (eff_w_data[b*64 +: 64])
                );
            end
        end
    endgenerate

    // -------------------------------------------------------------------------
    // 1-Cycle Registered Write-to-Read Bypass & Valid Tracking
    // -------------------------------------------------------------------------
    logic [3:0]   r_was_valid_q;
    logic [3:0]   r_byp_hit_q;
    logic [31:0]  w_byp_bmask_q;
    logic [255:0] w_byp_data_q;

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            vrf_valid_q   <= '0;
            r_was_valid_q <= 4'b0;
            r_byp_hit_q   <= 4'b0;
            w_byp_bmask_q <= 32'd0;
            w_byp_data_q  <= 256'd0;
        end else begin
            if (eff_w_valid) begin
                vrf_valid_q[eff_w_paddr] <= 1'b1;
            end
            for (int p = 0; p < 4; p++) begin
                r_was_valid_q[p] <= vrf_valid_q[raddr_vec[p]];
                r_byp_hit_q[p]   <= eff_w_valid && (eff_w_paddr == raddr_vec[p]);
            end
            w_byp_bmask_q <= eff_w_bmask;
            w_byp_data_q  <= eff_w_data;
        end
    end

    // Combine registered SRAM output with 1-cycle registered write bypass
    logic [255:0] rdata_out [4];
    always_comb begin
        for (int p = 0; p < 4; p++) begin
            logic [255:0] raw_sram;
            raw_sram = {sram_rdata[p][3], sram_rdata[p][2], sram_rdata[p][1], sram_rdata[p][0]};
            for (int k = 0; k < 32; k++) begin
                if (r_byp_hit_q[p] && w_byp_bmask_q[k]) begin
                    rdata_out[p][k*8 +: 8] = w_byp_data_q[k*8 +: 8];
                end else if (r_was_valid_q[p]) begin
                    rdata_out[p][k*8 +: 8] = raw_sram[k*8 +: 8];
                end else begin
                    rdata_out[p][k*8 +: 8] = 8'd0;
                end
            end
        end
    end

    assign rdata0_v_o = rdata_out[0];
    assign rdata1_v_o = rdata_out[1];
    assign rdata2_v_o = rdata_out[2];
    assign rdata3_v_o = rdata_out[3];

    // -------------------------------------------------------------------------
    // Non-Destructive Simulation Debug Probe (Zero Hardware in Synthesis)
    // -------------------------------------------------------------------------
`ifdef FURSOY_SYNTH_SRAM_BB
    assign probe_pdata_o = 256'd0;
`else
    assign probe_pdata_o[63:0]    = vrf_valid_q[probe_paddr_i] ? gen_bank[0].gen_port[0].u_vrf_sram.mem[probe_paddr_i] : 64'd0;
    assign probe_pdata_o[127:64]  = vrf_valid_q[probe_paddr_i] ? gen_bank[1].gen_port[0].u_vrf_sram.mem[probe_paddr_i] : 64'd0;
    assign probe_pdata_o[191:128] = vrf_valid_q[probe_paddr_i] ? gen_bank[2].gen_port[0].u_vrf_sram.mem[probe_paddr_i] : 64'd0;
    assign probe_pdata_o[255:192] = vrf_valid_q[probe_paddr_i] ? gen_bank[3].gen_port[0].u_vrf_sram.mem[probe_paddr_i] : 64'd0;
`endif

    // Bank Collision Monitoring: Asserted if concurrent read & write target the same bank
    always_comb begin
        for (int b = 0; b < 4; b++) begin
            bank_collision_o[b] = w0_valid_i && w0_bank_mask_i[b] && (
                (ren0_bank_i[b] && (raddr0_v_i == w0_paddr_i)) ||
                (ren1_bank_i[b] && (raddr1_v_i == w0_paddr_i)) ||
                (ren2_bank_i[b] && (raddr2_v_i == w0_paddr_i)) ||
                (ren3_bank_i[b] && (raddr3_v_i == w0_paddr_i))
            );
        end
    end

endmodule

`endif // FURSOY_S1_VRF_SV
