`ifndef FURSOY_S2_L2_SV
`define FURSOY_S2_L2_SV

`include "fursoy_s3_sram_macros.sv"

// =============================================================================
// Fursoy Slice-3A Inclusive Shared L2 Cache & Directory Arrays (1-Cycle Sync SRAM)
// =============================================================================
// Reference: docs/architecture/slice3-v1.md §2 (Invariant I1), §3.2.3
//            docs/architecture/slice2-smp-v1.md §2, §5
// - Geometry: 256 KiB, 8-way set-associative, 512 sets, 64 B lines.
// - PA[55:6] (50 bits) = {tag[40:0], set[8:0]}.
// - Strict Invariant I1 1-cycle registered synchronous 1R1W SRAMs:
//     * 16x fursoy_sram_1r1w_512x256    (Data: 8 ways x 2 256b halves = 256 KiB)
//     *  2x fursoy_sram_1r1w_512x164    (Tags: 2 halves x 4 ways x 41b = 20.5 KiB)
//     *  1x fursoy_sram_1r1w_512x80_bm8 (Directory/Meta: 8 ways x 10b = 5 KiB)
//   Total: 19 realistic 1R1W 1-cycle synchronous SRAM macros; ZERO combinational
//   read shortcuts in simulation or synthesis.
// - Compact resettable flop arrays: valid_q (512x8 = 4,096 DFFs) and Tree-PLRU
//   plru_q (512x7 = 3,584 DFFs) for instant 1-cycle reset and arbitrary-set
//   DMSHR_GRANT PLRU updates without an extra read-modify-write SRAM port.
// - 1-cycle read pipeline: Stage C0 asserts lu_ren_i / lu_raddr_i; Stage C1
//   presents lu_addr_i / lu_pinned_ways_i and consumes registered SRAM rdata_o.
// - Explicit 1-entry same-cycle same-set write-to-read bypass register guarantees
//   deterministic behavior independent of foundry SRAM RDW collision policy.
// - Single arbitrated 1R1W write port (Stage C2 upd0 or DIR_MSHR upd1).
// =============================================================================

module fursoy_s2_l2 #(
    parameter int unsigned NUM_HARTS      = 2,
    parameter int unsigned L2_SETS        = 512,
    parameter int unsigned L2_WAYS        = 8,
    parameter bit          ENABLE_RDW_FWD = 1'b1,
    localparam int unsigned SET_W         = $clog2(L2_SETS),
    localparam int unsigned TAG_W         = 50 - SET_W,
    localparam int unsigned WAY_W         = $clog2(L2_WAYS),
    localparam int unsigned HART_W        = (NUM_HARTS > 1) ? $clog2(NUM_HARTS) : 1
) (
    input  logic                   clk_i,
    input  logic                   rst_i,

    // Lookup Read-Launch Port (Stage C0 -> 1-Cycle Registered Sync SRAM)
    input  logic                   lu_ren_i,
    input  logic [SET_W-1:0]       lu_raddr_i,

    // Lookup Compare Port (Stage C1, 1 cycle after lu_ren_i)
    input  logic [49:0]            lu_addr_i,
    input  logic [L2_WAYS-1:0]     lu_pinned_ways_i,
    output logic                   lu_hit_o,
    output logic [L2_WAYS-1:0]     lu_hit_oh_o,
    output logic [L2_WAYS-1:0][9:0] lu_way_meta_o,
    output logic [WAY_W-1:0]       lu_hit_way_o,
    output logic                   lu_hit_dirty_o,
    output logic [1:0]             lu_hit_dir_state_o,
    output logic [NUM_HARTS-1:0]   lu_hit_sharers_o,
    output logic [HART_W-1:0]      lu_hit_owner_o,
    output logic [511:0]           lu_hit_data_o,

    output logic [WAY_W-1:0]       lu_vic_way_o,
    output logic                   lu_vic_valid_o,
    output logic                   lu_vic_dirty_o,
    output logic [49:0]            lu_vic_addr_o,
    output logic [1:0]             lu_vic_dir_state_o,
    output logic [NUM_HARTS-1:0]   lu_vic_sharers_o,
    output logic [HART_W-1:0]      lu_vic_owner_o,
    output logic [511:0]           lu_vic_data_o,

    // Single Arbitrated 1R1W Write Port (Stage C2 upd0 or DIR_MSHR upd1)
    input  logic                   upd_en_i,
    input  logic [SET_W-1:0]       upd_set_i,
    input  logic [WAY_W-1:0]       upd_way_i,
    input  logic                   upd_valid_i,
    input  logic                   upd_tag_en_i,
    input  logic [TAG_W-1:0]       upd_tag_i,
    input  logic                   upd_data_en_i,
    input  logic [511:0]           upd_data_i,
    input  logic                   upd_dirty_i,
    input  logic [1:0]             upd_dir_state_i,
    input  logic [NUM_HARTS-1:0]   upd_sharers_i,
    input  logic [HART_W-1:0]      upd_owner_i,
    input  logic                   upd_plru_en_i
);

    // =========================================================================
    // Purely Observational Debug Mirrors for S2SwmrScoreboard (ZERO RTL Reads!)
    // =========================================================================
`ifndef SYNTHESIS
    /* verilator lint_off UNUSEDSIGNAL */
    logic [TAG_W-1:0]     tag_arr       [L2_SETS][L2_WAYS] /* verilator public_flat_rd */;
    logic                 valid_arr     [L2_SETS][L2_WAYS] /* verilator public_flat_rd */;
    logic                 l2_dirty_arr  [L2_SETS][L2_WAYS] /* verilator public_flat_rd */;
    logic [1:0]           dir_state_arr [L2_SETS][L2_WAYS] /* verilator public_flat_rd */;
    logic [NUM_HARTS-1:0] sharer_arr    [L2_SETS][L2_WAYS] /* verilator public_flat_rd */;
    logic [HART_W-1:0]    owner_arr     [L2_SETS][L2_WAYS] /* verilator public_flat_rd */;
    logic [6:0]           plru_arr      [L2_SETS]          /* verilator public_flat_rd */;
    logic [511:0]         data_arr      [L2_SETS][L2_WAYS] /* verilator public_flat_rd */;
    /* verilator lint_on UNUSEDSIGNAL */
`endif

    // =========================================================================
    // Pre-Decoded Write Controls & Packed Payloads
    // =========================================================================
    wire [8:0] sram_raddr = 9'(lu_raddr_i);
    wire [8:0] sram_waddr = 9'(upd_set_i);
    wire       sram_ren   = !rst_i && lu_ren_i;
    wire       sram_wen   = !rst_i && upd_en_i;

    logic [L2_WAYS-1:0] upd_way_oh;
    always_comb begin
        for (int w = 0; w < L2_WAYS; w++) begin
            upd_way_oh[w] = (upd_way_i == WAY_W'(w));
        end
    end

    wire [40:0] upd_tag41 = 41'(upd_tag_i);
    wire [9:0]  upd_meta10 = {1'b0, upd_dirty_i, upd_dir_state_i, 4'(upd_sharers_i), 2'(upd_owner_i)};

    // =========================================================================
    // 1. Tag SRAMs: 2x fursoy_sram_1r1w_512x164 (Ways 0..3 and Ways 4..7)
    // =========================================================================
    wire         tag_lo_wen   = sram_wen && upd_tag_en_i && (|upd_way_oh[3:0]);
    wire         tag_hi_wen   = sram_wen && upd_tag_en_i && (|upd_way_oh[7:4]);
    wire [163:0] tag_wdata164 = {4{upd_tag41}};
    logic [163:0] sram_tag_lo_rdata;
    logic [163:0] sram_tag_hi_rdata;

    fursoy_sram_1r1w_512x164 u_tag_sram_lo (
        .clk_i   (clk_i),
        .ren_i   (sram_ren),
        .raddr_i (sram_raddr),
        .rdata_o (sram_tag_lo_rdata),
        .wen_i   (tag_lo_wen),
        .waddr_i (sram_waddr),
        .wmask_i (upd_way_oh[3:0]),
        .wdata_i (tag_wdata164)
    );

    fursoy_sram_1r1w_512x164 u_tag_sram_hi (
        .clk_i   (clk_i),
        .ren_i   (sram_ren),
        .raddr_i (sram_raddr),
        .rdata_o (sram_tag_hi_rdata),
        .wen_i   (tag_hi_wen),
        .waddr_i (sram_waddr),
        .wmask_i (upd_way_oh[7:4]),
        .wdata_i (tag_wdata164)
    );

    // =========================================================================
    // 2. Directory/Meta SRAM: 1x fursoy_sram_1r1w_512x80_bm8 (8 ways x 10b)
    // =========================================================================
    wire [79:0]  meta_wdata80 = {8{upd_meta10}};
    logic [79:0] sram_meta_rdata;

    fursoy_sram_1r1w_512x80_bm8 u_meta_sram (
        .clk_i   (clk_i),
        .ren_i   (sram_ren),
        .raddr_i (sram_raddr),
        .rdata_o (sram_meta_rdata),
        .wen_i   (sram_wen),
        .waddr_i (sram_waddr),
        .wmask_i (upd_way_oh),
        .wdata_i (meta_wdata80)
    );

    // =========================================================================
    // 3. Data SRAMs: 16x fursoy_sram_1r1w_512x256 (8 ways x 2 256b halves)
    // =========================================================================
    logic [L2_WAYS-1:0][255:0] sram_data_lo_rdata;
    logic [L2_WAYS-1:0][255:0] sram_data_hi_rdata;

    genvar gw;
    generate
        for (gw = 0; gw < L2_WAYS; gw = gw + 1) begin : gen_data_way
            wire way_data_wen = sram_wen && upd_data_en_i && upd_way_oh[gw];

            fursoy_sram_1r1w_512x256 u_data_sram_lo (
                .clk_i   (clk_i),
                .ren_i   (sram_ren),
                .raddr_i (sram_raddr),
                .rdata_o (sram_data_lo_rdata[gw]),
                .wen_i   (way_data_wen),
                .waddr_i (sram_waddr),
                .wdata_i (upd_data_i[255:0])
            );

            fursoy_sram_1r1w_512x256 u_data_sram_hi (
                .clk_i   (clk_i),
                .ren_i   (sram_ren),
                .raddr_i (sram_raddr),
                .rdata_o (sram_data_hi_rdata[gw]),
                .wen_i   (way_data_wen),
                .waddr_i (sram_waddr),
                .wdata_i (upd_data_i[511:256])
            );
        end
    endgenerate

    // =========================================================================
    // 4. Optional Same-Cycle Same-Set Read-During-Write Forwarding Register
    //    (Enabled by default for standalone L2; disabled in coherence_mgr where
    //     C0 hazard filter & !any_dmshr_grant statically forbid same-set RDW)
    // =========================================================================
    logic               fwd_valid_q;
    logic [L2_WAYS-1:0] fwd_way_oh_q;
    logic               fwd_tag_en_q;
    logic [TAG_W-1:0]   fwd_tag_q;
    logic               fwd_data_en_q;
    logic [511:0]       fwd_data_q;
    logic [9:0]         fwd_meta_q;

    generate
        if (ENABLE_RDW_FWD) begin : gen_rdw_fwd
            always_ff @(posedge clk_i) begin
                if (rst_i) begin
                    fwd_valid_q   <= 1'b0;
                    fwd_way_oh_q  <= '0;
                    fwd_tag_en_q  <= 1'b0;
                    fwd_tag_q     <= '0;
                    fwd_data_en_q <= 1'b0;
                    fwd_data_q    <= 512'd0;
                    fwd_meta_q    <= 10'd0;
                end else if (lu_ren_i) begin
                    if (upd_en_i && (lu_raddr_i == upd_set_i)) begin
                        fwd_valid_q   <= 1'b1;
                        fwd_way_oh_q  <= upd_way_oh;
                        fwd_tag_en_q  <= upd_tag_en_i;
                        fwd_tag_q     <= upd_tag_i;
                        fwd_data_en_q <= upd_data_en_i;
                        fwd_data_q    <= upd_data_i;
                        fwd_meta_q    <= upd_meta10;
                    end else begin
                        fwd_valid_q   <= 1'b0;
                    end
                end
            end
        end else begin : gen_no_rdw_fwd
            assign fwd_valid_q   = 1'b0;
            assign fwd_way_oh_q  = '0;
            assign fwd_tag_en_q  = 1'b0;
            assign fwd_tag_q     = '0;
            assign fwd_data_en_q = 1'b0;
            assign fwd_data_q    = 512'd0;
            assign fwd_meta_q    = 10'd0;
`ifndef SYNTHESIS
            always_ff @(posedge clk_i) begin
                if (!rst_i && lu_ren_i && upd_en_i && (lu_raddr_i == upd_set_i)) begin
                    $fatal(1, "fursoy_s2_l2 (ENABLE_RDW_FWD=0): illegal same-set RDW hazard on set=%0d", upd_set_i);
                end
            end
`endif
        end
    endgenerate

    // =========================================================================
    // 5. Compact Resettable Valid & Tree-PLRU Flop Arrays (7,680 DFFs Total)
    // =========================================================================
    typedef struct packed {
        logic [L2_WAYS-1:0] valid;
        logic [6:0]         plru;
    } l2_vp_snap_t;

    l2_vp_snap_t [L2_SETS-1:0] vp_snap;

    function automatic l2_vp_snap_t read_l2_vp(input logic [SET_W-1:0] s);
        if (L2_SETS == 512) begin
            logic [255:0][$bits(l2_vp_snap_t)-1:0] t8;
            logic [127:0][$bits(l2_vp_snap_t)-1:0] t7;
            logic [63:0][$bits(l2_vp_snap_t)-1:0]  t6;
            logic [31:0][$bits(l2_vp_snap_t)-1:0]  t5;
            logic [15:0][$bits(l2_vp_snap_t)-1:0]  t4;
            logic [7:0][$bits(l2_vp_snap_t)-1:0]   t3;
            logic [3:0][$bits(l2_vp_snap_t)-1:0]   t2;
            logic [1:0][$bits(l2_vp_snap_t)-1:0]   t1;
            for (int k = 0; k < 256; k++) t8[k] = s[0] ? vp_snap[2*k+1] : vp_snap[2*k];
            for (int k = 0; k < 128; k++) t7[k] = s[1] ? t8[2*k+1]      : t8[2*k];
            for (int k = 0; k < 64;  k++) t6[k] = s[2] ? t7[2*k+1]      : t7[2*k];
            for (int k = 0; k < 32;  k++) t5[k] = s[3] ? t6[2*k+1]      : t6[2*k];
            for (int k = 0; k < 16;  k++) t4[k] = s[4] ? t5[2*k+1]      : t5[2*k];
            for (int k = 0; k < 8;   k++) t3[k] = s[5] ? t4[2*k+1]      : t4[2*k];
            for (int k = 0; k < 4;   k++) t2[k] = s[6] ? t3[2*k+1]      : t3[2*k];
            for (int k = 0; k < 2;   k++) t1[k] = s[7] ? t2[2*k+1]      : t2[2*k];
            return l2_vp_snap_t'(s[8] ? t1[1] : t1[0]);
        end else begin
            return vp_snap[s];
        end
    endfunction

    // =========================================================================
    // 8-Way 7-Bit Tree-PLRU Helpers
    // =========================================================================
    function automatic logic [WAY_W-1:0] plru8_victim(input logic [6:0] bits);
        if (bits[6] == 1'b0) begin
            return bits[5] ? (bits[2] ? 3'd3 : 3'd2) : (bits[3] ? 3'd1 : 3'd0);
        end else begin
            return bits[4] ? (bits[0] ? 3'd7 : 3'd6) : (bits[1] ? 3'd5 : 3'd4);
        end
    endfunction

    function automatic logic [6:0] plru8_update(
        input logic [6:0]       cur,
        input logic [WAY_W-1:0] way
    );
        logic [6:0] nxt;
        nxt = cur;
        case (way)
            3'd0: begin nxt[6] = 1'b1; nxt[5] = 1'b1; nxt[3] = 1'b1; end
            3'd1: begin nxt[6] = 1'b1; nxt[5] = 1'b1; nxt[3] = 1'b0; end
            3'd2: begin nxt[6] = 1'b1; nxt[5] = 1'b0; nxt[2] = 1'b1; end
            3'd3: begin nxt[6] = 1'b1; nxt[5] = 1'b0; nxt[2] = 1'b0; end
            3'd4: begin nxt[6] = 1'b0; nxt[4] = 1'b1; nxt[1] = 1'b1; end
            3'd5: begin nxt[6] = 1'b0; nxt[4] = 1'b1; nxt[1] = 1'b0; end
            3'd6: begin nxt[6] = 1'b0; nxt[4] = 1'b0; nxt[0] = 1'b1; end
            3'd7: begin nxt[6] = 1'b0; nxt[4] = 1'b0; nxt[0] = 1'b0; end
        endcase
        return nxt;
    endfunction

    genvar gs;
    generate
        for (gs = 0; gs < L2_SETS; gs = gs + 1) begin : gen_l2_vp
            logic [L2_WAYS-1:0] gs_valid_q;
            logic [6:0]         gs_plru_q;

            assign vp_snap[gs].valid = gs_valid_q;
            assign vp_snap[gs].plru  = gs_plru_q;
`ifndef SYNTHESIS
            always_comb begin
                for (int w = 0; w < L2_WAYS; w++) begin
                    valid_arr[gs][w] = gs_valid_q[w];
                end
                plru_arr[gs] = gs_plru_q;
            end
`endif

            wire set_hit = upd_en_i && (upd_set_i == SET_W'(gs));
            wire [L2_WAYS-1:0] way_hit = {L2_WAYS{set_hit}} & upd_way_oh;

            always_ff @(posedge clk_i) begin
                if (rst_i) begin
                    gs_valid_q <= '0;
                    gs_plru_q  <= 7'd0;
                end else begin
                    for (int w = 0; w < L2_WAYS; w++) begin
                        if (way_hit[w]) begin
                            gs_valid_q[w] <= upd_valid_i;
                        end
                    end
                    if (set_hit && upd_plru_en_i) begin
                        gs_plru_q <= plru8_update(gs_plru_q, upd_way_i);
                    end
                end
            end
        end
    endgenerate

    // =========================================================================
    // 6. Stage C1 Lookup Comparison & Victim Selection (from Sync SRAM rdata_o)
    // =========================================================================
    wire [SET_W-1:0] lu_set = lu_addr_i[SET_W-1:0];
    wire [TAG_W-1:0] lu_tag = lu_addr_i[49:SET_W];
    l2_vp_snap_t     lu_vp;
    assign lu_vp = read_l2_vp(lu_set);

    localparam int L2_HIT_PACK_W = WAY_W + 1 + 2 + NUM_HARTS + HART_W;
    localparam int L2_VIC_PACK_W = WAY_W + 1 + 1 + TAG_W + 2 + NUM_HARTS + HART_W;

    function automatic logic [L2_HIT_PACK_W-1:0] or_tree8_hit(
        input logic [L2_WAYS-1:0][L2_HIT_PACK_W-1:0] v
    );
        logic [3:0][L2_HIT_PACK_W-1:0] s1;
        logic [1:0][L2_HIT_PACK_W-1:0] s2;
        for (int i = 0; i < 4; i++) s1[i] = v[2*i] | v[2*i+1];
        for (int i = 0; i < 2; i++) s2[i] = s1[2*i] | s1[2*i+1];
        return s2[0] | s2[1];
    endfunction

    function automatic logic [L2_VIC_PACK_W-1:0] or_tree8_vic(
        input logic [L2_WAYS-1:0][L2_VIC_PACK_W-1:0] v
    );
        logic [3:0][L2_VIC_PACK_W-1:0] s1;
        logic [1:0][L2_VIC_PACK_W-1:0] s2;
        for (int i = 0; i < 4; i++) s1[i] = v[2*i] | v[2*i+1];
        for (int i = 0; i < 2; i++) s2[i] = s1[2*i] | s1[2*i+1];
        return s2[0] | s2[1];
    endfunction

    function automatic logic [511:0] or_tree8_data(
        input logic [L2_WAYS-1:0][511:0] v
    );
        logic [3:0][511:0] s1;
        logic [1:0][511:0] s2;
        for (int i = 0; i < 4; i++) s1[i] = v[2*i] | v[2*i+1];
        for (int i = 0; i < 2; i++) s2[i] = s1[2*i] | s1[2*i+1];
        return s2[0] | s2[1];
    endfunction

    function automatic logic [L2_WAYS-1:0] first_bit8_oh(input logic [L2_WAYS-1:0] m);
        logic [L2_WAYS-1:0] oh;
        oh = '0;
        if      (m[0]) oh[0] = 1'b1;
        else if (m[1]) oh[1] = 1'b1;
        else if (m[2]) oh[2] = 1'b1;
        else if (m[3]) oh[3] = 1'b1;
        else if (m[4]) oh[4] = 1'b1;
        else if (m[5]) oh[5] = 1'b1;
        else if (m[6]) oh[6] = 1'b1;
        else if (m[7]) oh[7] = 1'b1;
        return oh;
    endfunction

    /* verilator lint_off UNUSEDSIGNAL */
    logic [L2_WAYS-1:0][9:0] way_meta_raw;
    /* verilator lint_on UNUSEDSIGNAL */

    always_comb begin
        logic [L2_WAYS-1:0][TAG_W-1:0]          way_tag;
        logic [L2_WAYS-1:0]                     way_dirty;
        logic [L2_WAYS-1:0][1:0]                way_dir;
        logic [L2_WAYS-1:0][NUM_HARTS-1:0]      way_sharers;
        logic [L2_WAYS-1:0][HART_W-1:0]         way_owner;
        logic [L2_WAYS-1:0][511:0]              set_data;

        logic [L2_WAYS-1:0]                     hit_oh;
        logic [L2_WAYS-1:0]                     inv_unpinned_oh;
        logic [L2_WAYS-1:0]                     unpinned_oh;
        logic [L2_WAYS-1:0]                     first_inv_oh;
        logic [L2_WAYS-1:0]                     first_unpin_oh;
        logic [L2_WAYS-1:0]                     base_vic_oh;
        logic [L2_WAYS-1:0]                     vic_oh;
        logic [WAY_W-1:0]                       base_vic;
        logic [L2_WAYS-1:0][L2_HIT_PACK_W-1:0]  hit_masked;
        logic [L2_WAYS-1:0][L2_VIC_PACK_W-1:0]  vic_masked;
        logic [L2_WAYS-1:0][511:0]              hit_data_masked;
        logic [L2_WAYS-1:0][511:0]              vic_data_masked;
        logic [TAG_W-1:0]                       vic_tag_mux;

        for (int w = 0; w < L2_WAYS; w++) begin
            logic [TAG_W-1:0] raw_tag;
            logic [511:0]     raw_data;
            if (w < 4) begin
                raw_tag = TAG_W'(sram_tag_lo_rdata[w*41 +: 41]);
            end else begin
                raw_tag = TAG_W'(sram_tag_hi_rdata[(w-4)*41 +: 41]);
            end
            raw_data        = {sram_data_hi_rdata[w], sram_data_lo_rdata[w]};
            way_tag[w]      = (fwd_valid_q && fwd_tag_en_q  && fwd_way_oh_q[w]) ? fwd_tag_q  : raw_tag;
            way_meta_raw[w] = (fwd_valid_q && fwd_way_oh_q[w])                  ? fwd_meta_q : sram_meta_rdata[w*10 +: 10];
            set_data[w]     = (fwd_valid_q && fwd_data_en_q && fwd_way_oh_q[w]) ? fwd_data_q : raw_data;

            way_dirty[w]    = way_meta_raw[w][8];
            way_dir[w]      = way_meta_raw[w][7:6];
            way_sharers[w]  = way_meta_raw[w][2 +: NUM_HARTS];
            way_owner[w]    = way_meta_raw[w][0 +: HART_W];

            hit_oh[w]          = lu_vp.valid[w] && (way_tag[w] == lu_tag);
            inv_unpinned_oh[w] = !lu_pinned_ways_i[w] && !lu_vp.valid[w];
            unpinned_oh[w]     = !lu_pinned_ways_i[w];
        end

        lu_hit_o      = |hit_oh;
        lu_hit_oh_o   = hit_oh;
        lu_way_meta_o = way_meta_raw;
        for (int w = 0; w < L2_WAYS; w++) begin
            hit_masked[w]      = hit_oh[w] ? {WAY_W'(w), way_dirty[w], way_dir[w], way_sharers[w], way_owner[w]} : '0;
            hit_data_masked[w] = hit_oh[w] ? set_data[w] : 512'd0;
        end
        {lu_hit_way_o, lu_hit_dirty_o, lu_hit_dir_state_o, lu_hit_sharers_o, lu_hit_owner_o} = or_tree8_hit(hit_masked);
        lu_hit_data_o = or_tree8_data(hit_data_masked);

        base_vic       = plru8_victim(lu_vp.plru);
        first_inv_oh   = first_bit8_oh(inv_unpinned_oh);
        first_unpin_oh = first_bit8_oh(unpinned_oh);
        for (int w = 0; w < L2_WAYS; w++) begin
            base_vic_oh[w] = (base_vic == WAY_W'(w));
        end
        vic_oh = (|inv_unpinned_oh) ? first_inv_oh :
                 (!lu_pinned_ways_i[base_vic] ? base_vic_oh : first_unpin_oh);

        for (int w = 0; w < L2_WAYS; w++) begin
            vic_masked[w]      = vic_oh[w] ? {WAY_W'(w), lu_vp.valid[w], way_dirty[w], way_tag[w], way_dir[w], way_sharers[w], way_owner[w]} : '0;
            vic_data_masked[w] = vic_oh[w] ? set_data[w] : 512'd0;
        end
        {lu_vic_way_o, lu_vic_valid_o, lu_vic_dirty_o, vic_tag_mux, lu_vic_dir_state_o, lu_vic_sharers_o, lu_vic_owner_o} = or_tree8_vic(vic_masked);
        lu_vic_addr_o = {vic_tag_mux, lu_set};
        lu_vic_data_o = or_tree8_data(vic_data_masked);
    end

    // =========================================================================
    // 7. Observational Scoreboard Mirror + SRAM .mem Parity Assertions (Non-Synth)
    // =========================================================================
`ifndef SYNTHESIS
    initial begin
        for (int s = 0; s < L2_SETS; s++) begin
            for (int w = 0; w < L2_WAYS; w++) begin
                tag_arr[s][w]       = '0;
                l2_dirty_arr[s][w]  = 1'b0;
                dir_state_arr[s][w] = 2'd0;
                sharer_arr[s][w]    = '0;
                owner_arr[s][w]     = '0;
                data_arr[s][w]      = 512'd0;
            end
        end
    end

    logic             dbg_chk_valid_q;
    logic [SET_W-1:0] dbg_chk_set_q;
    logic [WAY_W-1:0] dbg_chk_way_q;
    logic             dbg_chk_tag_en_q;
    logic             dbg_chk_data_en_q;

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            dbg_chk_valid_q   <= 1'b0;
            dbg_chk_set_q     <= '0;
            dbg_chk_way_q     <= '0;
            dbg_chk_tag_en_q  <= 1'b0;
            dbg_chk_data_en_q <= 1'b0;
        end else begin
            // Verify previous cycle's observational mirror matches backing SRAM .mem bit-for-bit
            if (dbg_chk_valid_q) begin
                /* verilator lint_off UNUSEDSIGNAL */
                logic [9:0] mem_m;
                /* verilator lint_on UNUSEDSIGNAL */
                logic [40:0] mem_t;
                logic [511:0] mem_d;
                mem_m = u_meta_sram.mem[9'(dbg_chk_set_q)][int'(dbg_chk_way_q)*10 +: 10];
                if (mem_m[8] !== l2_dirty_arr[dbg_chk_set_q][dbg_chk_way_q] ||
                    mem_m[7:6] !== dir_state_arr[dbg_chk_set_q][dbg_chk_way_q] ||
                    mem_m[2 +: NUM_HARTS] !== sharer_arr[dbg_chk_set_q][dbg_chk_way_q] ||
                    mem_m[0 +: HART_W] !== owner_arr[dbg_chk_set_q][dbg_chk_way_q]) begin
                    $fatal(1, "fursoy_s2_l2: meta mirror mismatch vs u_meta_sram.mem set=%0d way=%0d", dbg_chk_set_q, dbg_chk_way_q);
                end
                if (dbg_chk_tag_en_q) begin
                    if (dbg_chk_way_q < 3'd4)
                        mem_t = u_tag_sram_lo.mem[9'(dbg_chk_set_q)][int'(dbg_chk_way_q)*41 +: 41];
                    else
                        mem_t = u_tag_sram_hi.mem[9'(dbg_chk_set_q)][(int'(dbg_chk_way_q)-4)*41 +: 41];
                    if (TAG_W'(mem_t) !== tag_arr[dbg_chk_set_q][dbg_chk_way_q]) begin
                        $fatal(1, "fursoy_s2_l2: tag mirror mismatch vs u_tag_sram.mem set=%0d way=%0d", dbg_chk_set_q, dbg_chk_way_q);
                    end
                end
                if (dbg_chk_data_en_q) begin
                    case (dbg_chk_way_q)
                        3'd0: mem_d = {gen_data_way[0].u_data_sram_hi.mem[9'(dbg_chk_set_q)], gen_data_way[0].u_data_sram_lo.mem[9'(dbg_chk_set_q)]};
                        3'd1: mem_d = {gen_data_way[1].u_data_sram_hi.mem[9'(dbg_chk_set_q)], gen_data_way[1].u_data_sram_lo.mem[9'(dbg_chk_set_q)]};
                        3'd2: mem_d = {gen_data_way[2].u_data_sram_hi.mem[9'(dbg_chk_set_q)], gen_data_way[2].u_data_sram_lo.mem[9'(dbg_chk_set_q)]};
                        3'd3: mem_d = {gen_data_way[3].u_data_sram_hi.mem[9'(dbg_chk_set_q)], gen_data_way[3].u_data_sram_lo.mem[9'(dbg_chk_set_q)]};
                        3'd4: mem_d = {gen_data_way[4].u_data_sram_hi.mem[9'(dbg_chk_set_q)], gen_data_way[4].u_data_sram_lo.mem[9'(dbg_chk_set_q)]};
                        3'd5: mem_d = {gen_data_way[5].u_data_sram_hi.mem[9'(dbg_chk_set_q)], gen_data_way[5].u_data_sram_lo.mem[9'(dbg_chk_set_q)]};
                        3'd6: mem_d = {gen_data_way[6].u_data_sram_hi.mem[9'(dbg_chk_set_q)], gen_data_way[6].u_data_sram_lo.mem[9'(dbg_chk_set_q)]};
                        3'd7: mem_d = {gen_data_way[7].u_data_sram_hi.mem[9'(dbg_chk_set_q)], gen_data_way[7].u_data_sram_lo.mem[9'(dbg_chk_set_q)]};
                    endcase
                    if (mem_d !== data_arr[dbg_chk_set_q][dbg_chk_way_q]) begin
                        $fatal(1, "fursoy_s2_l2: data mirror mismatch vs u_data_sram.mem set=%0d way=%0d", dbg_chk_set_q, dbg_chk_way_q);
                    end
                end
            end

            dbg_chk_valid_q   <= upd_en_i;
            dbg_chk_set_q     <= upd_set_i;
            dbg_chk_way_q     <= upd_way_i;
            dbg_chk_tag_en_q  <= upd_tag_en_i;
            dbg_chk_data_en_q <= upd_data_en_i;

            if (upd_en_i) begin
                l2_dirty_arr[upd_set_i][upd_way_i]  <= upd_dirty_i;
                dir_state_arr[upd_set_i][upd_way_i] <= upd_dir_state_i;
                sharer_arr[upd_set_i][upd_way_i]    <= upd_sharers_i;
                owner_arr[upd_set_i][upd_way_i]     <= upd_owner_i;
                if (upd_tag_en_i) begin
                    tag_arr[upd_set_i][upd_way_i] <= upd_tag_i;
                end
                if (upd_data_en_i) begin
                    data_arr[upd_set_i][upd_way_i] <= upd_data_i;
                end
            end
        end
    end
`endif

endmodule

`endif // FURSOY_S2_L2_SV
