`ifndef FURSOY_S1_L1I_SV
`define FURSOY_S1_L1I_SV

// =============================================================================
// Fursoy Slice-3A Non-Blocking Level-1 Instruction Cache (L1I) — Sync SRAM
// =============================================================================
// Features:
// - 16 KiB 4-Way Set-Associative (64 Sets, 4 Ways, 64-Byte Lines, VIPT-Safe).
// - F1-launch 1-cycle synchronous 1R1W SRAMs (Invariant I1):
//   * u_tag_sram_dem : fursoy_sram_1r1w_64x176 (demand VIPT lookup, 64x4x44b)
//   * u_tag_sram_aux : fursoy_sram_1r1w_64x176 (snoop inval + NLP probe)
//   * u_data_bank[8] : 8 x fursoy_sram_1r1w_64x256 (64 sets x 4 ways x 64b/bank)
// - RVC-ready 128-bit fetch block delivery (Invariant I4): f3_data_128_o
//   delivers 2 consecutive 64-bit doublewords ({word_{w+1}, word_w}) per cycle
//   via interleaved even/odd bank muxes; f3_data_o = f3_data_128_o[63:0].
// - F2 stall hold-registers (f2_hold_tags_q / f2_hold_data_q) preserve sync
//   SRAM outputs across arbitrary multi-cycle F2 backpressure stalls.
// - 1-cycle registered refill-to-read bypass eliminates SRAM R/W collision deps.
// - Pipelined 1-cycle tag compare for coherent single-line l1i_inval_line.
// - Dual I-MSHRs (MSHR0 demand, MSHR1 conservative same-page NLP prefetch).
// Reference: docs/architecture/slice3-v1.md §2 (I1, I4, I6), §3.2.2
// =============================================================================

`include "fursoy_s1_pkg.sv"
`include "fursoy_s3_sram_macros.sv"
`include "fursoy_s1_pmp_check.sv"

/* verilator lint_off UNUSEDSIGNAL */
module fursoy_s1_l1i
    import fursoy_s1_pkg::*;
#(
    /* verilator lint_off UNUSEDPARAM */
    parameter bit SMP_COHERENCE_EN = 1'b0
    /* verilator lint_on UNUSEDPARAM */
) (
    input  logic              clk_i,
    input  logic              rst_i,

    // -------------------------------------------------------------------------
    // Stage F1 Request Interface (from GenPC & ITLB; VIPT index = f1_req_pc_i[11:6])
    // -------------------------------------------------------------------------
    input  logic              f1_req_valid_i,
    input  logic [63:0]       f1_req_pc_i,          // 64-bit fetch PC
    input  logic [55:0]       f1_req_pa_i,          // Translated physical address
    input  logic              f1_req_page_fault_i,  // Translation exception
    input  logic              f1_req_access_fault_i,// PMP access fault
    input  logic              pmp_check_en_i,       // 1 in core/SoC; 0 in legacy standalone L1I TB -> reset M-mode
    input  logic [1:0]        priv_mode_i,          // Architectural privilege (00=U, 01=S, 11=M)
    input  pmp_bus_t          pmp_bus_i,            // Pre-decoded 16-entry PMP bus (Invariant I5)
    // Shared Frontend PMP Check Port for fursoy_s1_ptw (8B aligned S-mode PTE reads)
    input  logic              ptw_pmp_req_valid_i,
    input  logic [55:0]       ptw_pmp_req_addr_i,
    output logic              ptw_pmp_rsp_valid_o,
    output logic              ptw_pmp_rsp_allow_o,
    output logic              l1i_ready_o,          // Ready to accept F1 request

    // Downstream Backpressure & Flush Controls
    input  logic              stall_f3_i,           // Downstream Fetch Queue backpressure
    input  logic              redirect_flush_i,     // Pipeline flush / redirect pulse
    input  logic              l1i_inval_all_i,      // FENCE.I flash tag invalidation
    input  logic              l1i_inval_line_valid_i, // Slice-2 coherent single-line invalidation
    input  logic [49:0]       l1i_inval_line_addr_i,  // PA[55:6]
    input  logic              sfence_vma_i,         // SFENCE.VMA or satp write address translation purge
    input  logic [4:0]        fq_free_count_i,      // Downstream Fetch Queue free slot count
    input  logic              ptw_req_active_i,     // Shared PTW memory activity priority

    // -------------------------------------------------------------------------
    // Stage F3 Delivery Interface (to Instruction Alignment Stage)
    // -------------------------------------------------------------------------
    output logic              f3_valid_o,
    output logic [63:0]       f3_pc_o,
    output logic [63:0]       f3_data_o,            // Active 64-bit fetch block (f3_data_128_o[63:0])
    output logic [127:0]      f3_data_128_o,        // RVC-ready 128-bit aligned fetch block (I4)
    output logic [2:0]        f3_pmp_word_ok_o,     // Per-4B-word {W2, W1, W0} IFetch PMP allow mask
    output logic              f3_exception_valid_o,
    output logic [4:0]        f3_exception_cause_o,
    output logic [63:0]       f3_fault_addr_o,

    // Pipeline Freeze Output to F0/F1
    output logic              f2_stall_f0_o,
    output logic              f2_stall_f1_o,

    // -------------------------------------------------------------------------
    // External Memory Refill Bus (Coherent Interconnect Interface)
    // -------------------------------------------------------------------------
    output logic              bus_rd_req_valid_o,
    output logic [49:0]       bus_rd_req_addr_o,    // PA[55:6]
    output logic [1:0]        bus_rd_req_tag_o,     // I-MSHR ID (0 or 1)
    input  logic              bus_rd_req_ready_i,

    input  logic              bus_rd_rsp_valid_i,
    input  logic [1:0]        bus_rd_rsp_tag_i,
    input  logic [511:0]      bus_rd_rsp_data_i,
    input  logic              bus_rd_rsp_error_i,

    // -------------------------------------------------------------------------
    // Observability & Diagnostics
    // -------------------------------------------------------------------------
    output logic              event_l1i_hit_o,
    output logic              event_l1i_miss_o,
    output logic [1:0]        imshr_occ_o,
    output logic              diag_f2_skid_valid_o,
    output logic              diag_nlp_alloc_o,
    output logic              diag_nlp_hit_o,
    output logic              diag_nlp_promote_o,
    output logic              diag_nlp_abort_page_o,
    output logic              diag_nlp_drop_resident_o
);

    // =========================================================================
    // 1. Metadata Flop Arrays (Valid + PLRU) & Helpers
    // =========================================================================
    logic [L1I_WAYS-1:0] valid_array_q [L1I_SETS];
    logic [2:0] plru_array [L1I_SETS];

    function automatic logic [1:0] plru_victim(input logic [2:0] plru, input logic [3:0] valids);
        for (int w = 0; w < 4; w++) begin
            if (!valids[w]) return 2'(w);
        end
        if (!plru[0]) return plru[1] ? 2'd1 : 2'd0;
        else          return plru[2] ? 2'd3 : 2'd2;
    endfunction

    function automatic logic [2:0] plru_update(input logic [2:0] plru, input logic [1:0] way);
        logic [2:0] next_plru;
        next_plru = plru;
        case (way)
            2'd0: begin next_plru[0] = 1'b1; next_plru[1] = 1'b1; end
            2'd1: begin next_plru[0] = 1'b1; next_plru[1] = 1'b0; end
            2'd2: begin next_plru[0] = 1'b0; next_plru[2] = 1'b1; end
            2'd3: begin next_plru[0] = 1'b0; next_plru[2] = 1'b0; end
        endcase
        return next_plru;
    endfunction

    // Balanced 4-level tree 44-bit equality comparator (avoids 18-level Yosys ripple chain)
    function automatic logic eq44_tree(input logic [43:0] a, input logic [43:0] b);
        logic [43:0] x;
        logic [10:0] g1;
        logic [2:0]  g2;
        x = ~(a ^ b);
        for (int i = 0; i < 11; i++) g1[i] = &x[i*4 +: 4];
        g2[0] = &g1[3:0];
        g2[1] = &g1[7:4];
        g2[2] = &g1[10:8];
        return &g2;
    endfunction

    // Extract 128-bit fetch block ({word_{idx+1}, word_idx}) from a 512-bit line (zero-padded at word 7)
    function automatic logic [127:0] extract_fetch_block_128(
        input logic [511:0] line_data,
        input logic [2:0]   word_idx
    );
        logic [63:0] lo_dw;
        logic [63:0] hi_dw;
        case (word_idx)
            3'd0: begin lo_dw = line_data[63:0];    hi_dw = line_data[127:64];  end
            3'd1: begin lo_dw = line_data[127:64];  hi_dw = line_data[191:128]; end
            3'd2: begin lo_dw = line_data[191:128]; hi_dw = line_data[255:192]; end
            3'd3: begin lo_dw = line_data[255:192]; hi_dw = line_data[319:256]; end
            3'd4: begin lo_dw = line_data[319:256]; hi_dw = line_data[383:320]; end
            3'd5: begin lo_dw = line_data[383:320]; hi_dw = line_data[447:384]; end
            3'd6: begin lo_dw = line_data[447:384]; hi_dw = line_data[511:448]; end
            3'd7: begin lo_dw = line_data[511:448]; hi_dw = 64'd0;              end
        endcase
        return {hi_dw, lo_dw};
    endfunction

    // =========================================================================
    // 2. Dual Instruction MSHRs & Refill Write Control
    // =========================================================================
    typedef struct packed {
        logic        valid;
        logic [49:0] line_addr;     // PA[55:6]
        logic        waiter_valid;  // Cleared on redirect/flush
        logic [63:0] orig_pc;
        logic [2:0]  word_idx;
        logic [5:0]  set_idx;
        logic [43:0] tag;
        logic        req_sent;      // Bus request was granted/sent
        logic        is_prefetch;   // Speculative NLP prefetch
        logic        suppress_push; // Suppress pipeline delivery to Stage F3
        logic [2:0]  pmp_word_ok;   // Per-4B-word {W2, W1, W0} IFetch PMP allow mask
    } imshr_entry_t;

    imshr_entry_t imshr_q [IMSHR_DEPTH];
    logic [1:0]   imshr_discard_cnt_q  [IMSHR_DEPTH];
    logic         imshr_line_inval_q   [IMSHR_DEPTH];

    assign imshr_occ_o = (imshr_q[0].valid ? 2'd1 : 2'd0) + (imshr_q[1].valid ? 2'd1 : 2'd0);

    // Refill install evaluation (shared across SRAMs, valid_array_q, bypasses)
    wire       rsp_slot = bus_rd_rsp_tag_i[0];
    wire       rsp_mshr_accept = bus_rd_rsp_valid_i && imshr_q[rsp_slot].valid &&
                                 (imshr_discard_cnt_q[rsp_slot] == 2'd0) &&
                                 !l1i_inval_all_i &&
                                 !(sfence_vma_i && (rsp_slot == 1'b1) && imshr_q[1].is_prefetch);
    wire       rsp_line_inv_hit = imshr_line_inval_q[rsp_slot] ||
                                  (l1i_inval_line_valid_i && (l1i_inval_line_addr_i == imshr_q[rsp_slot].line_addr));
    wire       refill_install_en = rsp_mshr_accept && !bus_rd_rsp_error_i && !rsp_line_inv_hit;
    wire [5:0] refill_set        = imshr_q[rsp_slot].set_idx;
    wire [43:0] refill_tag       = imshr_q[rsp_slot].tag;
    wire [1:0] refill_victim_way = plru_victim(plru_array[refill_set], valid_array_q[refill_set]);

    logic [3:0] refill_wmask;
    always_comb begin
        refill_wmask = 4'b0000;
        case (refill_victim_way)
            2'd0: refill_wmask = 4'b0001;
            2'd1: refill_wmask = 4'b0010;
            2'd2: refill_wmask = 4'b0100;
            2'd3: refill_wmask = 4'b1000;
        endcase
    end

    // =========================================================================
    // 3. Stage F1 -> F2 Pipeline & Synchronous 1R1W SRAM Macros (I1, I4)
    // =========================================================================
    logic        f2_valid_q;
    logic [63:0] f2_pc_q;
    logic [55:0] f2_pa_q;
    logic        f2_page_fault_q;
    logic        f2_access_fault_q;

    wire [5:0]  f1_set       = f1_req_pc_i[11:6];
    wire [2:0]  f1_word_idx  = f1_req_pc_i[5:3];

    wire [5:0]  f2_set       = f2_pa_q[11:6];
    wire [43:0] f2_tag       = f2_pa_q[55:12];
    wire [2:0]  f2_word_idx  = f2_pa_q[5:3];
    wire [49:0] f2_line_addr = f2_pa_q[55:6];

    // Demand Tag SRAM (64 sets x 4 ways x 44b)
    logic [175:0] dem_tag_sram_q;
    fursoy_sram_1r1w_64x176 u_tag_sram_dem (
        .clk_i   (clk_i),
        .ren_i   (1'b1),
        .raddr_i (f1_set),
        .rdata_o (dem_tag_sram_q),
        .wen_i   (refill_install_en),
        .waddr_i (refill_set),
        .wmask_i (refill_wmask),
        .wdata_i ({4{refill_tag}})
    );

    // 8 Banked Data SRAMs (word 0..7, each 64 sets x 4 ways x 64b) -> 16 KiB exact
    logic [255:0] data_bank_sram_q [8];
    generate
        for (genvar b = 0; b < 8; b++) begin : gen_data_bank
            fursoy_sram_1r1w_64x256 u_data_sram (
                .clk_i   (clk_i),
                .ren_i   (1'b1),
                .raddr_i (f1_set),
                .rdata_o (data_bank_sram_q[b]),
                .wen_i   (refill_install_en),
                .waddr_i (refill_set),
                .wmask_i (refill_wmask),
                .wdata_i ({4{bus_rd_rsp_data_i[b*64 +: 64]}})
            );
        end
    endgenerate

    // Auxiliary Tag SRAM (shared: priority 1 = coherent l1i_inval_line, priority 2 = NLP tag probe)
    logic        inval_s1_valid_q;
    logic [49:0] inval_s1_addr_q;
    logic        inval_s1_refill_byp_q;
    logic [1:0]  inval_s1_refill_way_q;
    logic [43:0] inval_s1_refill_tag_q;

    logic        nlp_probe_valid_q;
    logic [5:0]  nlp_probe_set_q;

    // Forward declarations for F2 hold & NLP candidate set (aux_raddr decoupled from dem tag SRAM!)
    logic        f2_hold;
    logic [5:0]  cand_set;
    logic        any_waiter_pending;
    logic        f2_skid_valid_w;

    wire [5:0] aux_raddr = l1i_inval_line_valid_i ? l1i_inval_line_addr_i[5:0] :
                           (imshr_q[0].valid && imshr_q[0].req_sent) ? (imshr_q[0].set_idx + 6'd1) :
                           (!f2_skid_valid_w && !any_waiter_pending && f1_req_valid_i) ? (f1_set + 6'd1) :
                           (f2_set + 6'd1);

    logic [175:0] aux_tag_sram_q;
    fursoy_sram_1r1w_64x176 u_tag_sram_aux (
        .clk_i   (clk_i),
        .ren_i   (1'b1),
        .raddr_i (aux_raddr),
        .rdata_o (aux_tag_sram_q),
        .wen_i   (refill_install_en),
        .waddr_i (refill_set),
        .wmask_i (refill_wmask),
        .wdata_i ({4{refill_tag}})
    );

    // -------------------------------------------------------------------------
    // F2 SRAM Output Hold-Registers & Same-Cycle Refill Bypass
    // -------------------------------------------------------------------------
    logic         f2_sram_hold_valid_q;
    logic [43:0]  f2_hold_tags_q [L1I_WAYS];
    logic [127:0] f2_hold_data_q [L1I_WAYS];

    logic         f2_refill_byp_valid_q;
    logic [1:0]   f2_refill_byp_way_q;
    logic [43:0]  f2_refill_byp_tag_q;
    logic [127:0] f2_refill_byp_data_q;

    // Even/Odd Bank 4:1 Mux -> RVC-ready 128-bit per-way extraction from sync SRAMs
    wire [1:0] f2_even_sel = f2_word_idx[0] ? (f2_word_idx[2:1] + 2'd1) : f2_word_idx[2:1];
    wire [1:0] f2_odd_sel  = f2_word_idx[2:1];

    logic [255:0] sram_even_ways;
    logic [255:0] sram_odd_ways;
    always_comb begin
        case (f2_even_sel)
            2'd0: sram_even_ways = data_bank_sram_q[0];
            2'd1: sram_even_ways = data_bank_sram_q[2];
            2'd2: sram_even_ways = data_bank_sram_q[4];
            2'd3: sram_even_ways = data_bank_sram_q[6];
        endcase
        case (f2_odd_sel)
            2'd0: sram_odd_ways = data_bank_sram_q[1];
            2'd1: sram_odd_ways = data_bank_sram_q[3];
            2'd2: sram_odd_ways = data_bank_sram_q[5];
            2'd3: sram_odd_ways = data_bank_sram_q[7];
        endcase
    end

    logic [43:0]  eff_f2_tags [L1I_WAYS];
    logic [127:0] eff_f2_data [L1I_WAYS];
    always_comb begin
        for (int w = 0; w < L1I_WAYS; w++) begin
            logic [63:0]  ev_dw, od_dw, lo_dw, hi_dw;
            logic [43:0]  live_tag;
            logic [127:0] live_data;

            ev_dw = sram_even_ways[w*64 +: 64];
            od_dw = sram_odd_ways[w*64 +: 64];
            lo_dw = f2_word_idx[0] ? od_dw : ev_dw;
            hi_dw = (f2_word_idx == 3'd7) ? 64'd0 : (f2_word_idx[0] ? ev_dw : od_dw);

            live_tag  = (f2_refill_byp_valid_q && (f2_refill_byp_way_q == 2'(w)))
                      ? f2_refill_byp_tag_q
                      : dem_tag_sram_q[w*44 +: 44];
            live_data = (f2_refill_byp_valid_q && (f2_refill_byp_way_q == 2'(w)))
                      ? f2_refill_byp_data_q
                      : {hi_dw, lo_dw};

            eff_f2_tags[w] = f2_sram_hold_valid_q ? f2_hold_tags_q[w] : live_tag;
            eff_f2_data[w] = f2_sram_hold_valid_q ? f2_hold_data_q[w] : live_data;
        end
    end

    // Suppress hit if F2 line is concurrently being invalidated by coherent snoop
    wire f2_inval_kill = (l1i_inval_line_valid_i && (f2_line_addr == l1i_inval_line_addr_i)) ||
                         (inval_s1_valid_q && (f2_line_addr == inval_s1_addr_q));

    // Direct SRAM 44-bit tag compare with balanced 3-level (* keep *) tree (bypass & hold muxed AFTER eq44!)
    (* keep *) logic [3:0][10:0] dem_eq_g1;
    (* keep *) logic [3:0][2:0]  dem_eq_g2;
    logic [L1I_WAYS-1:0]         dem_sram_tag_eq;
    always_comb begin
        for (int w = 0; w < L1I_WAYS; w++) begin
            logic [43:0] x;
            x = ~(dem_tag_sram_q[w*44 +: 44] ^ f2_tag);
            for (int i = 0; i < 11; i++) begin
                dem_eq_g1[w][i] = &x[i*4 +: 4];
            end
            dem_eq_g2[w][0]    = &dem_eq_g1[w][3:0];
            dem_eq_g2[w][1]    = &dem_eq_g1[w][7:4];
            dem_eq_g2[w][2]    = &dem_eq_g1[w][10:8];
            dem_sram_tag_eq[w] = &dem_eq_g2[w];
        end
    end

    wire f2_refill_byp_tag_eq = eq44_tree(f2_refill_byp_tag_q, f2_tag);

    (* keep *) logic [L1I_WAYS-1:0] way_hit;
    always_comb begin
        for (int w = 0; w < L1I_WAYS; w++) begin
            logic tag_eq_live, tag_eq_eff;
            tag_eq_live = (f2_refill_byp_valid_q && (f2_refill_byp_way_q == 2'(w)))
                        ? f2_refill_byp_tag_eq
                        : dem_sram_tag_eq[w];
            tag_eq_eff  = f2_sram_hold_valid_q
                        ? eq44_tree(f2_hold_tags_q[w], f2_tag)
                        : tag_eq_live;
            way_hit[w]  = !f2_inval_kill && valid_array_q[f2_set][w] && tag_eq_eff;
        end
    end

    (* keep *) wire cache_hit = |way_hit;
    logic [1:0] hit_way;
    always_comb begin
        hit_way = 2'd0;
        for (int w = 0; w < L1I_WAYS; w++) begin
            if (way_hit[w]) hit_way = 2'(w);
        end
    end

    // 1-hot 4-way AND-OR (tags are unique per set -> 2-gate AOI22+NAND2 vs 4-level priority mux!)
    wire [127:0] hit_data_128 = ({128{way_hit[0]}} & eff_f2_data[0]) |
                                ({128{way_hit[1]}} & eff_f2_data[1]) |
                                ({128{way_hit[2]}} & eff_f2_data[2]) |
                                ({128{way_hit[3]}} & eff_f2_data[3]);

    // =========================================================================
    // 4. Shared Frontend 4-Bank Pre-Decoded PMP Checker (PTW + F2 + NLP),
    //    MSHR Matching, Skid & NLP Candidate
    // =========================================================================
    // Single 4-entry x 4-bank checker serving ALL THREE Frontend clients:
    //   Priority 1: PTW 8B aligned S-mode PTE read (registered response)
    //   Priority 2: L1I F2 {W2, W1, W0} fetch block (1-cycle fast-path when
    //               bank_active[3:1]==0 OR all 3 words match in bank 0!)
    //   Priority 3: L1I NLP 64B line prefetch check (registered, zero F2 stall!)
    wire [1:0] pmp_eff_priv = pmp_check_en_i ? priv_mode_i : 2'b11;

    function automatic logic bank_has_more_active(input logic [1:0] cur_b, input logic [2:0] b_act_hi);
        case (cur_b)
            2'd0:    return |b_act_hi[2:0];
            2'd1:    return |b_act_hi[2:1];
            2'd2:    return b_act_hi[2];
            default: return 1'b0;
        endcase
    endfunction

    // Client state registers (registered PTW input breaks ptw_pmp_req_valid_i -> u_pmp_chk path!)
    logic        ptw_pmp_req_valid_q;
    logic [55:0] ptw_pmp_req_addr_q;
    logic        ptw_pmp_rsp_valid_q, ptw_pmp_rsp_allow_q;
    logic [1:0]  ptw_pmp_bank_q;
    logic        ptw_prev_lt_s_q, ptw_prev_lt_e_q;

    logic        f2_pmp_done_q;
    logic [1:0]  f2_pmp_bank_q;
    logic [2:0]  f2_pmp_hit_q;
    logic [2:0]  f2_pmp_ok_q;
    logic        f2_prev_lt_w0_q, f2_prev_lt_w1_q, f2_prev_lt_w2_q;

    logic        nlp_pmp_checked_q, nlp_pmp_allow_q;
    logic [49:0] nlp_pmp_line_q;
    logic [1:0]  nlp_pmp_priv_q;
    logic [1:0]  nlp_pmp_bank_q;
    logic [49:0] nlp_scan_line_q;
    logic [1:0]  nlp_scan_priv_q;
    logic        nlp_prev_lt_s_q, nlp_prev_lt_e_q;

    assign ptw_pmp_rsp_valid_o = ptw_pmp_rsp_valid_q;
    assign ptw_pmp_rsp_allow_o = ptw_pmp_rsp_allow_q;

    // Forward declarations for NLP candidate address (computed below, needed by shared checker mux)
    logic [49:0] cand_line_addr_w;
    logic        nlp_need_pmp_w;

    // [P0-1] Detect mid-scan NLP candidate line or privilege change on banks 1..3
    wire nlp_scan_mismatch = (nlp_pmp_bank_q != 2'd0) &&
                             ((cand_line_addr_w != nlp_scan_line_q) || (pmp_eff_priv != nlp_scan_priv_q));

    wire ptw_pmp_active = ptw_pmp_req_valid_q && !ptw_pmp_rsp_valid_q;
    wire f2_need_pmp    = f2_valid_q && !f2_page_fault_q && !f2_access_fault_q && !f2_pmp_done_q;
    wire f2_pmp_turn    = !ptw_pmp_active && f2_need_pmp;
    wire nlp_pmp_turn   = !ptw_pmp_active && !f2_need_pmp && nlp_need_pmp_w && !nlp_scan_mismatch;

    // Shared Checker Input Mux (100% registered selects & addresses -> zero input-port fanout!)
    wire [1:0]  chk_bank_sel = ptw_pmp_active ? ptw_pmp_bank_q :
                               f2_pmp_turn    ? f2_pmp_bank_q  : nlp_pmp_bank_q;
    wire        chk_prev_s   = ptw_pmp_active ? ptw_prev_lt_s_q :
                               f2_pmp_turn    ? f2_prev_lt_w0_q : nlp_prev_lt_s_q;
    wire        chk_prev_e   = ptw_pmp_active ? ptw_prev_lt_e_q :
                               f2_pmp_turn    ? f2_prev_lt_w1_q : nlp_prev_lt_e_q;
    wire        chk_prev_w2  = f2_prev_lt_w2_q;
    wire [49:0] nlp_chk_line = (nlp_pmp_bank_q == 2'd0) ? cand_line_addr_w : nlp_scan_line_q;
    wire [1:0]  nlp_chk_priv = (nlp_pmp_bank_q == 2'd0) ? pmp_eff_priv     : nlp_scan_priv_q;
    wire [55:0] chk_addr     = ptw_pmp_active ? ptw_pmp_req_addr_q :
                               f2_pmp_turn    ? {f2_pa_q[55:3], 3'b000} : {nlp_chk_line, 6'b000000};
    wire [6:0]  chk_len      = ptw_pmp_active ? 7'd8 :
                               f2_pmp_turn    ? 7'd4 : 7'd64;
    wire [1:0]  chk_op       = ptw_pmp_active ? PMP_OP_LOAD : PMP_OP_FETCH;
    wire [1:0]  chk_priv     = ptw_pmp_active ? 2'b01 :
                               f2_pmp_turn    ? pmp_eff_priv : nlp_chk_priv;

    logic       chk_any_ov, chk_allow;
    logic       chk_last_lt_s, chk_last_lt_e, chk_last_lt_w2;
    logic [2:0] chk_tri_ov, chk_tri_allow;

    fursoy_s1_pmp_check #(
        .ALIGNED_SAME_HI (1'b0),
        .TRI_WORD_MODE   (1'b1)
    ) u_pmp_chk (
        .pmp_bus_i       (pmp_bus_i),
        .bank_sel_i      (chk_bank_sel),
        .prev_lt_start_i (chk_prev_s),
        .prev_lt_end_i   (chk_prev_e),
        .prev_lt_w2_i    (chk_prev_w2),
        .req_addr_i      (chk_addr),
        .req_len_bytes_i (chk_len),
        .req_op_i        (chk_op),
        .req_priv_i      (chk_priv),
        .any_ov_o        (chk_any_ov),
        .allow_o         (chk_allow),
        .last_lt_start_o (chk_last_lt_s),
        .last_lt_end_o   (chk_last_lt_e),
        .last_lt_w2_o    (chk_last_lt_w2),
        .tri_ov_o        (chk_tri_ov),
        .tri_allow_o     (chk_tri_allow)
    );

    wire ptw_has_more = bank_has_more_active(ptw_pmp_bank_q, pmp_bus_i.bank_active[3:1]);
    wire f2_has_more  = bank_has_more_active(f2_pmp_bank_q,  pmp_bus_i.bank_active[3:1]);
    wire nlp_has_more = bank_has_more_active(nlp_pmp_bank_q, pmp_bus_i.bank_active[3:1]);

    // Combine per-word first-hit results for L1I F2 {W2, W1, W0}
    logic [2:0] f2_eff_hit;
    logic [2:0] f2_eff_ok;
    always_comb begin
        for (int k = 0; k < 3; k++) begin
            f2_eff_hit[k] = f2_pmp_hit_q[k] | chk_tri_ov[k];
            f2_eff_ok[k]  = f2_pmp_hit_q[k] ? f2_pmp_ok_q[k]
                          : chk_tri_ov[k]   ? chk_tri_allow[k]
                          :                   (pmp_eff_priv == 2'b11);
        end
    end

    wire       f2_pmp_completing = f2_pmp_turn && ((&f2_eff_hit) || !f2_has_more);
    wire       f2_pmp_ready      = !pmp_check_en_i || f2_page_fault_q || f2_access_fault_q ||
                                   f2_pmp_done_q || f2_pmp_completing;
    wire [2:0] f2_pmp_word_ok    = !pmp_check_en_i ? 3'b111 :
                                   f2_pmp_done_q   ? f2_pmp_ok_q : f2_eff_ok;

    wire f2_pmp_head_ok      = f2_pc_q[2] ? f2_pmp_word_ok[1] : f2_pmp_word_ok[0];
    wire f2_access_fault_eff = f2_access_fault_q || (f2_pmp_ready && !f2_pmp_head_ok);

    wire mshr0_match = imshr_q[0].valid && (imshr_q[0].line_addr == f2_line_addr);
    wire mshr1_match = imshr_q[1].valid && (imshr_q[1].line_addr == f2_line_addr);

    wire f2_miss = f2_valid_q && f2_pmp_ready && !cache_hit && !f2_page_fault_q && !f2_access_fault_eff;
    wire mshr1_collision = f2_miss && mshr1_match;

    typedef struct packed {
        logic         valid;
        logic [63:0]  pc;
        logic [127:0] data_128;
        logic [2:0]   pmp_word_ok;
        logic         exception_valid;
        logic [4:0]   exception_cause;
        logic [63:0]  fault_addr;
    } skid_entry_t;

    skid_entry_t f2_skid_q;
    assign f2_skid_valid_w      = f2_skid_q.valid;
    assign diag_f2_skid_valid_o = f2_skid_q.valid;

    wire mshr0_has_waiter   = imshr_q[0].valid && imshr_q[0].waiter_valid;
    wire mshr1_has_waiter   = imshr_q[1].valid && imshr_q[1].waiter_valid && !imshr_q[1].suppress_push;
    assign any_waiter_pending = mshr0_has_waiter || mshr1_has_waiter;

    wire mshr1_rsp_arriving = bus_rd_rsp_valid_i && (bus_rd_rsp_tag_i[0] == 1'b1);

    // Next-Line Prefetch Candidate Evaluation (§7.1, §7.2, §7.3)
    wire [49:0] nlp_base_line_addr = (imshr_q[0].valid && imshr_q[0].req_sent) ? imshr_q[0].line_addr : f2_line_addr;
    wire        nlp_trigger_valid  = (imshr_q[0].valid && imshr_q[0].req_sent) || (f2_valid_q && f2_pmp_ready && !f2_page_fault_q && !f2_access_fault_eff);

    wire nlp_page_boundary_abort = (nlp_base_line_addr[5:0] == 6'b111111);

    // Same-page NLP candidate: page_boundary_abort gates all uses when [5:0]==6'h3F,
    // so cand_tag == nlp_base_line_addr[49:6] identically (eliminates 50-bit ripple adder!).
    wire [5:0]  cand_set_next  = nlp_base_line_addr[5:0] + 6'd1;
    wire [49:0] cand_line_addr = {nlp_base_line_addr[49:6], cand_set_next};
    assign      cand_line_addr_w = cand_line_addr;
    assign      cand_set       = cand_set_next;
    wire [43:0] cand_tag       = nlp_base_line_addr[49:6];

    // Check candidate residency via sync aux tag SRAM (when probe aligns with cand_set)
    wire nlp_probe_ready = nlp_probe_valid_q && (nlp_probe_set_q == cand_set) &&
                           !inval_s1_valid_q && !l1i_inval_line_valid_i;

    logic [L1I_WAYS-1:0] cand_way_hit;
    always_comb begin
        for (int w = 0; w < L1I_WAYS; w++) begin
            cand_way_hit[w] = nlp_probe_ready && valid_array_q[nlp_probe_set_q][w] &&
                              eq44_tree(aux_tag_sram_q[w*44 +: 44], cand_tag);
        end
    end
    wire cand_tag_hit = |cand_way_hit;

    wire cand_mshr0_match = imshr_q[0].valid && (imshr_q[0].line_addr == cand_line_addr);
    wire cand_mshr1_match = imshr_q[1].valid && (imshr_q[1].line_addr == cand_line_addr);
    wire cand_already_resident = cand_tag_hit || cand_mshr0_match || cand_mshr1_match;

    wire mshr0_idle_or_sent = !imshr_q[0].valid || imshr_q[0].req_sent;

    wire mshr0_fresh_req   = !redirect_flush_i && !l1i_inval_all_i && !f2_skid_q.valid && !mshr1_has_waiter &&
                             f2_miss && !mshr0_match && !mshr1_match && !imshr_q[0].valid &&
                             (imshr_discard_cnt_q[0] == 2'd0);
    wire mshr0_retry_req   = !redirect_flush_i && !l1i_inval_all_i && imshr_q[0].valid && !imshr_q[0].req_sent;

    wire mshr1_can_promote = !redirect_flush_i && !l1i_inval_all_i && !f2_skid_q.valid &&
                             mshr1_collision && imshr_q[1].is_prefetch && !imshr_q[1].waiter_valid &&
                             !mshr1_rsp_arriving && !mshr0_has_waiter;

    // Shared-checker registered 64B line PMP gate for speculative NLP prefetch
    wire nlp_pmp_hit_cache = nlp_pmp_checked_q && (nlp_pmp_line_q == cand_line_addr) &&
                             (nlp_pmp_priv_q == pmp_eff_priv);
    assign nlp_need_pmp_w  = pmp_check_en_i && nlp_trigger_valid && !nlp_page_boundary_abort &&
                             !imshr_q[1].valid && !nlp_pmp_hit_cache;
    wire nlp_pmp_allow     = !pmp_check_en_i || (nlp_pmp_hit_cache && nlp_pmp_allow_q);

    wire nlp_alloc_eligible = nlp_trigger_valid && nlp_probe_ready && nlp_pmp_allow &&
                              !nlp_page_boundary_abort && !cand_already_resident &&
                              !imshr_q[1].valid && (imshr_discard_cnt_q[1] == 2'd0) && mshr0_idle_or_sent &&
                              (fq_free_count_i >= 5'd2) &&
                              !redirect_flush_i && !l1i_inval_all_i && !sfence_vma_i &&
                              !ptw_req_active_i &&
                              !mshr0_fresh_req;

    wire mshr1_retry_req = !redirect_flush_i && !l1i_inval_all_i && !sfence_vma_i && imshr_q[1].valid && !imshr_q[1].req_sent && !ptw_req_active_i && !mshr0_fresh_req && !mshr0_retry_req;
    wire mshr1_fresh_req = !redirect_flush_i && !l1i_inval_all_i && !sfence_vma_i && nlp_alloc_eligible;

    // -------------------------------------------------------------------------
    // External Bus Read Request Arbitration (Strict Demand Prioritization)
    // Pre-select DFF-only retry path so SRAM cache_hit drives only a single 2:1 mux!
    // -------------------------------------------------------------------------
    wire        mshr1_retry_cand  = !redirect_flush_i && !l1i_inval_all_i && !sfence_vma_i &&
                                    imshr_q[1].valid && !imshr_q[1].req_sent && !ptw_req_active_i && !mshr0_retry_req;
    wire        retry_req_valid   = mshr0_retry_req || mshr1_retry_cand;
    wire [49:0] retry_req_addr    = mshr0_retry_req ? imshr_q[0].line_addr
                                  : mshr1_retry_cand ? imshr_q[1].line_addr : 50'd0;
    wire [1:0]  retry_req_tag     = mshr0_retry_req ? 2'd0 : (mshr1_retry_cand ? 2'd1 : 2'd0);

    (* keep *) wire mshr0_fresh_sel = mshr0_fresh_req;
    wire        bus_req_valid = mshr0_fresh_sel || retry_req_valid;
    wire [49:0] bus_req_addr  = mshr0_fresh_sel ? f2_line_addr : retry_req_addr;
    wire [1:0]  bus_req_tag   = mshr0_fresh_sel ? 2'd0         : retry_req_tag;

    assign bus_rd_req_valid_o = bus_req_valid;
    assign bus_rd_req_addr_o  = bus_req_addr;
    assign bus_rd_req_tag_o   = bus_req_tag;

    // -------------------------------------------------------------------------
    // Pipeline Stall, Hold & In-Order Delivery Gating
    // -------------------------------------------------------------------------
    wire f2_direct_deliver  = f2_valid_q && f2_pmp_ready && !f2_skid_q.valid && !any_waiter_pending &&
                              (f2_page_fault_q || f2_access_fault_eff || cache_hit);
    wire f2_consumed        = f2_direct_deliver || mshr0_fresh_req || mshr1_can_promote;
    wire f2_stall_condition = f2_valid_q && !f2_consumed;

    // S3B-M1 Fix 1 [P1-1]/[P0-2]: When f2_skid_q is empty, stall_f3_i captures the
    // current F2 block into f2_skid_q while allowing F1 to advance the next block into
    // F2 (eliminating the dead 1-cycle bubble on held RVC blocks and breaking the
    // F3 -> stall_f3_i -> F0/F1 combinational loop).
    assign f2_hold         = f2_skid_q.valid || f2_stall_condition;
    wire f2_stall_upstream = f2_skid_q.valid || f2_stall_condition || any_waiter_pending;
    assign f2_stall_f0_o   = f2_stall_upstream;
    assign f2_stall_f1_o   = f2_stall_upstream;

    assign l1i_ready_o     = !f2_stall_upstream;

    // Delivery Candidate: mutually exclusive between F2 direct delivery and MSHR demand waiter return
    logic         emerging_valid;
    logic [63:0]  emerging_pc;
    logic [127:0] emerging_data_128;
    logic [2:0]   emerging_pmp_word_ok;
    logic         emerging_exc_valid;
    logic [4:0]   emerging_exc_cause;
    logic [63:0]  emerging_fault_addr;

    always_comb begin
        emerging_valid       = 1'b0;
        emerging_pc          = '0;
        emerging_data_128    = '0;
        emerging_pmp_word_ok = 3'b111;
        emerging_exc_valid   = 1'b0;
        emerging_exc_cause   = 5'd0;
        emerging_fault_addr  = '0;

        if (f2_direct_deliver) begin
            if (f2_page_fault_q) begin
                emerging_valid       = 1'b1;
                emerging_pc          = f2_pc_q;
                emerging_data_128    = 128'd0;
                emerging_pmp_word_ok = 3'b000;
                emerging_exc_valid   = 1'b1;
                emerging_exc_cause   = 5'd12;
                emerging_fault_addr  = f2_pc_q;
            end else if (f2_access_fault_eff) begin
                emerging_valid       = 1'b1;
                emerging_pc          = f2_pc_q;
                emerging_data_128    = 128'd0;
                emerging_pmp_word_ok = 3'b000;
                emerging_exc_valid   = 1'b1;
                emerging_exc_cause   = 5'd1;
                emerging_fault_addr  = f2_pc_q;
            end else if (cache_hit) begin
                emerging_valid       = 1'b1;
                emerging_pc          = f2_pc_q;
                emerging_data_128    = hit_data_128;
                emerging_pmp_word_ok = f2_pmp_word_ok;
                emerging_exc_valid   = 1'b0;
                emerging_exc_cause   = 5'd0;
                emerging_fault_addr  = 64'd0;
            end
        end else if (bus_rd_rsp_valid_i && (bus_rd_rsp_tag_i[0] == 1'b0) && mshr0_has_waiter) begin
            emerging_valid       = 1'b1;
            emerging_pc          = imshr_q[0].orig_pc;
            emerging_data_128    = extract_fetch_block_128(bus_rd_rsp_data_i, imshr_q[0].word_idx);
            emerging_pmp_word_ok = imshr_q[0].pmp_word_ok;
            emerging_exc_valid   = bus_rd_rsp_error_i;
            emerging_exc_cause   = bus_rd_rsp_error_i ? 5'd1 : 5'd0;
            emerging_fault_addr  = imshr_q[0].orig_pc;
        end else if (bus_rd_rsp_valid_i && (bus_rd_rsp_tag_i[0] == 1'b1) && mshr1_has_waiter) begin
            emerging_valid       = 1'b1;
            emerging_pc          = imshr_q[1].orig_pc;
            emerging_data_128    = extract_fetch_block_128(bus_rd_rsp_data_i, imshr_q[1].word_idx);
            emerging_pmp_word_ok = imshr_q[1].pmp_word_ok;
            emerging_exc_valid   = bus_rd_rsp_error_i;
            emerging_exc_cause   = bus_rd_rsp_error_i ? 5'd1 : 5'd0;
            emerging_fault_addr  = imshr_q[1].orig_pc;
        end
    end

    // Multiplex F3 Outputs (Skid buffer has priority!)
    // Decouple f3_pmp_word_ok_o from cache_hit (u_tag_sram_dem) so tag SRAM launch never feeds PMP output!
    wire [2:0] emerging_pmp_fast =
        (bus_rd_rsp_valid_i && (bus_rd_rsp_tag_i[0] == 1'b0) && mshr0_has_waiter) ? imshr_q[0].pmp_word_ok :
        (bus_rd_rsp_valid_i && (bus_rd_rsp_tag_i[0] == 1'b1) && mshr1_has_waiter) ? imshr_q[1].pmp_word_ok :
        f2_pmp_word_ok;

    always_comb begin
        if (f2_skid_q.valid) begin
            f3_valid_o           = 1'b1;
            f3_pc_o              = f2_skid_q.pc;
            f3_data_128_o        = f2_skid_q.data_128;
            f3_pmp_word_ok_o     = f2_skid_q.pmp_word_ok;
            f3_exception_valid_o = f2_skid_q.exception_valid;
            f3_exception_cause_o = f2_skid_q.exception_cause;
            f3_fault_addr_o      = f2_skid_q.fault_addr;
        end else begin
            f3_valid_o           = emerging_valid;
            f3_pc_o              = emerging_pc;
            f3_data_128_o        = emerging_data_128;
            f3_pmp_word_ok_o     = emerging_pmp_fast;
            f3_exception_valid_o = emerging_exc_valid;
            f3_exception_cause_o = emerging_exc_cause;
            f3_fault_addr_o      = emerging_fault_addr;
        end
    end

    assign f3_data_o = f3_data_128_o[63:0];

    // Observability & Diagnostics
    assign event_l1i_hit_o          = f2_direct_deliver && cache_hit && !f2_page_fault_q && !f2_access_fault_eff;
    assign event_l1i_miss_o         = f2_valid_q && !f2_page_fault_q && !f2_access_fault_eff && !cache_hit && (mshr0_fresh_req || mshr1_can_promote);
    assign diag_nlp_alloc_o         = mshr1_fresh_req;
    assign diag_nlp_hit_o           = event_l1i_hit_o;
    assign diag_nlp_promote_o       = mshr1_can_promote;
    assign diag_nlp_abort_page_o    = nlp_trigger_valid && nlp_page_boundary_abort && !imshr_q[1].valid;
    assign diag_nlp_drop_resident_o = nlp_trigger_valid && nlp_probe_ready && !nlp_page_boundary_abort && cand_already_resident && !imshr_q[1].valid;

    // =========================================================================
    // 5. Sequential State Management (Valid, PLRU, MSHRs, Skid, Hold, Snoop)
    // =========================================================================
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            f2_valid_q            <= 1'b0;
            f2_pc_q               <= '0;
            f2_pa_q               <= '0;
            f2_page_fault_q       <= 1'b0;
            f2_access_fault_q     <= 1'b0;
            ptw_pmp_req_valid_q   <= 1'b0;
            ptw_pmp_req_addr_q    <= '0;
            ptw_pmp_rsp_valid_q   <= 1'b0;
            ptw_pmp_rsp_allow_q   <= 1'b1;
            ptw_pmp_bank_q        <= 2'd0;
            ptw_prev_lt_s_q       <= 1'b0;
            ptw_prev_lt_e_q       <= 1'b0;
            f2_pmp_done_q         <= 1'b0;
            f2_pmp_bank_q         <= 2'd0;
            f2_pmp_hit_q          <= 3'd0;
            f2_pmp_ok_q           <= 3'b111;
            f2_prev_lt_w0_q       <= 1'b0;
            f2_prev_lt_w1_q       <= 1'b0;
            f2_prev_lt_w2_q       <= 1'b0;
            nlp_pmp_checked_q     <= 1'b0;
            nlp_pmp_allow_q       <= 1'b0;
            nlp_pmp_line_q        <= '0;
            nlp_pmp_priv_q        <= 2'b11;
            nlp_pmp_bank_q        <= 2'd0;
            nlp_scan_line_q       <= '0;
            nlp_scan_priv_q       <= 2'b11;
            nlp_prev_lt_s_q       <= 1'b0;
            nlp_prev_lt_e_q       <= 1'b0;
            f2_skid_q             <= '0;
            for (int s = 0; s < L1I_SETS; s++) begin
                plru_array[s] <= 3'd0;
            end
            f2_sram_hold_valid_q  <= 1'b0;
            f2_refill_byp_valid_q <= 1'b0;
            f2_refill_byp_way_q   <= 2'd0;
            f2_refill_byp_tag_q   <= '0;
            f2_refill_byp_data_q  <= '0;
            inval_s1_valid_q      <= 1'b0;
            inval_s1_addr_q       <= '0;
            inval_s1_refill_byp_q <= 1'b0;
            inval_s1_refill_way_q <= 2'd0;
            inval_s1_refill_tag_q <= '0;
            nlp_probe_valid_q     <= 1'b0;
            nlp_probe_set_q       <= 6'd0;

            for (int w = 0; w < L1I_WAYS; w++) begin
                f2_hold_tags_q[w] <= '0;
                f2_hold_data_q[w] <= '0;
            end

            for (int s = 0; s < L1I_SETS; s++) begin
                valid_array_q[s] <= '0;
            end

            for (int i = 0; i < IMSHR_DEPTH; i++) begin
                imshr_q[i]             <= '0;
                imshr_discard_cnt_q[i] <= 2'd0;
                imshr_line_inval_q[i]  <= 1'b0;
            end
        end else begin
            // Track stale in-flight responses invalidated by FENCE.I / SFENCE.VMA
            for (int i = 0; i < IMSHR_DEPTH; i++) begin
                logic inval_this;
                logic rsp_this;
                logic req_inflight_this;
                inval_this = (l1i_inval_all_i && imshr_q[i].valid) ||
                             (!l1i_inval_all_i && sfence_vma_i && (i == 1) && imshr_q[1].valid && imshr_q[1].is_prefetch);
                req_inflight_this = imshr_q[i].req_sent ||
                                    (bus_rd_req_valid_o && bus_rd_req_ready_i && (bus_rd_req_tag_o[0] == 1'(i)));
                rsp_this = bus_rd_rsp_valid_i && (bus_rd_rsp_tag_i[0] == 1'(i));

                if (inval_this && req_inflight_this && !rsp_this) begin
                    imshr_discard_cnt_q[i] <= imshr_discard_cnt_q[i] + 2'd1;
                end else if (!inval_this && rsp_this && (imshr_discard_cnt_q[i] != 2'd0)) begin
                    imshr_discard_cnt_q[i] <= imshr_discard_cnt_q[i] - 2'd1;
                end
            end

            // -----------------------------------------------------------------
            // A. FENCE.I Flash Invalidation, Coherent Pipelined Snoop & SFENCE
            // -----------------------------------------------------------------
            if (l1i_inval_all_i) begin
                for (int s = 0; s < L1I_SETS; s++) begin
                    valid_array_q[s] <= '0;
                end
                imshr_q[0].valid      <= 1'b0;
                imshr_q[1].valid      <= 1'b0;
                imshr_line_inval_q[0] <= 1'b0;
                imshr_line_inval_q[1] <= 1'b0;
                inval_s1_valid_q      <= 1'b0;
                nlp_probe_valid_q     <= 1'b0;
            end else begin
                // Resolve Stage-1 pipelined single-line coherent invalidation
                if (inval_s1_valid_q) begin
                    for (int w = 0; w < L1I_WAYS; w++) begin
                        logic [43:0] snoop_cmp_tag;
                        snoop_cmp_tag = (inval_s1_refill_byp_q && (inval_s1_refill_way_q == 2'(w)))
                                      ? inval_s1_refill_tag_q
                                      : aux_tag_sram_q[w*44 +: 44];
                        if (valid_array_q[inval_s1_addr_q[5:0]][w] && (snoop_cmp_tag == inval_s1_addr_q[49:6])) begin
                            valid_array_q[inval_s1_addr_q[5:0]][w] <= 1'b0;
                        end
                    end
                end

                // Launch next single-line coherent invalidation or NLP probe on aux SRAM
                if (l1i_inval_line_valid_i) begin
                    inval_s1_valid_q      <= 1'b1;
                    inval_s1_addr_q       <= l1i_inval_line_addr_i;
                    inval_s1_refill_byp_q <= refill_install_en && (refill_set == l1i_inval_line_addr_i[5:0]);
                    inval_s1_refill_way_q <= refill_victim_way;
                    inval_s1_refill_tag_q <= refill_tag;
                    nlp_probe_valid_q     <= 1'b0;
                    for (int i = 0; i < IMSHR_DEPTH; i++) begin
                        if (imshr_q[i].valid && (imshr_q[i].line_addr == l1i_inval_line_addr_i)) begin
                            imshr_line_inval_q[i] <= 1'b1;
                        end
                    end
                end else begin
                    inval_s1_valid_q      <= 1'b0;
                    inval_s1_refill_byp_q <= 1'b0;
                    // Track aux tag SRAM NLP probe residency
                    if (refill_install_en && (refill_set == aux_raddr)) begin
                        nlp_probe_valid_q <= 1'b0;
                    end else begin
                        nlp_probe_valid_q <= 1'b1;
                        nlp_probe_set_q   <= aux_raddr;
                    end
                end

                if (sfence_vma_i) begin
                    if (imshr_q[1].valid && imshr_q[1].is_prefetch) begin
                        imshr_q[1].valid <= 1'b0;
                    end
                end
                if (redirect_flush_i) begin
                    imshr_q[0].waiter_valid  <= 1'b0;
                    imshr_q[1].waiter_valid  <= 1'b0;
                    imshr_q[1].suppress_push <= 1'b1;
                end
            end

            // -----------------------------------------------------------------
            // B. Skid Buffer Operation & Backpressure Management
            // -----------------------------------------------------------------
            if (redirect_flush_i) begin
                f2_skid_q  <= '0;
            end else if (stall_f3_i) begin
                if (emerging_valid && !f2_skid_q.valid) begin
                    f2_skid_q.valid           <= 1'b1;
                    f2_skid_q.pc              <= emerging_pc;
                    f2_skid_q.data_128        <= emerging_data_128;
                    f2_skid_q.pmp_word_ok     <= emerging_pmp_word_ok;
                    f2_skid_q.exception_valid <= emerging_exc_valid;
                    f2_skid_q.exception_cause <= emerging_exc_cause;
                    f2_skid_q.fault_addr      <= emerging_fault_addr;
                end
            end else if (f2_skid_q.valid) begin
                f2_skid_q <= '0;
            end

            // -----------------------------------------------------------------
            // C0. Shared 4-Bank Frontend PMP State Machine (PTW + F2 + NLP)
            // -----------------------------------------------------------------
            ptw_pmp_rsp_valid_q <= 1'b0;
            if (!ptw_pmp_req_valid_i) begin
                ptw_pmp_req_valid_q <= 1'b0;
                ptw_pmp_bank_q      <= 2'd0;
                ptw_prev_lt_s_q     <= 1'b0;
                ptw_prev_lt_e_q     <= 1'b0;
            end else if (!ptw_pmp_req_valid_q && !ptw_pmp_rsp_valid_q) begin
                // Register incoming PTW PMP request (breaks cross-module combinational path)
                ptw_pmp_req_valid_q <= 1'b1;
                ptw_pmp_req_addr_q  <= ptw_pmp_req_addr_i;
                ptw_pmp_bank_q      <= 2'd0;
                ptw_prev_lt_s_q     <= 1'b0;
                ptw_prev_lt_e_q     <= 1'b0;
            end else if (ptw_pmp_active) begin
                if (chk_any_ov || !ptw_has_more) begin
                    ptw_pmp_req_valid_q <= 1'b0;
                    ptw_pmp_rsp_valid_q <= 1'b1;
                    ptw_pmp_rsp_allow_q <= chk_allow;
                    ptw_pmp_bank_q      <= 2'd0;
                end else begin
                    ptw_pmp_bank_q  <= ptw_pmp_bank_q + 2'd1;
                    ptw_prev_lt_s_q <= chk_last_lt_s;
                    ptw_prev_lt_e_q <= chk_last_lt_e;
                end
            end

            if (redirect_flush_i || l1i_inval_all_i || sfence_vma_i) begin
                nlp_pmp_checked_q <= 1'b0;
                nlp_pmp_bank_q    <= 2'd0;
                nlp_prev_lt_s_q   <= 1'b0;
                nlp_prev_lt_e_q   <= 1'b0;
            end else if (nlp_scan_mismatch) begin
                // [P0-1] Candidate line or privilege changed mid-scan: discard partial scan
                nlp_pmp_bank_q    <= 2'd0;
                nlp_prev_lt_s_q   <= 1'b0;
                nlp_prev_lt_e_q   <= 1'b0;
            end else if (nlp_pmp_turn) begin
                if (chk_any_ov || !nlp_has_more) begin
                    nlp_pmp_checked_q <= 1'b1;
                    nlp_pmp_allow_q   <= chk_allow;
                    nlp_pmp_line_q    <= (nlp_pmp_bank_q == 2'd0) ? cand_line_addr : nlp_scan_line_q;
                    nlp_pmp_priv_q    <= (nlp_pmp_bank_q == 2'd0) ? pmp_eff_priv   : nlp_scan_priv_q;
                    nlp_pmp_bank_q    <= 2'd0;
                    nlp_prev_lt_s_q   <= 1'b0;
                    nlp_prev_lt_e_q   <= 1'b0;
                end else begin
                    if (nlp_pmp_bank_q == 2'd0) begin
                        nlp_scan_line_q <= cand_line_addr;
                        nlp_scan_priv_q <= pmp_eff_priv;
                    end
                    nlp_pmp_bank_q  <= nlp_pmp_bank_q + 2'd1;
                    nlp_prev_lt_s_q <= chk_last_lt_s;
                    nlp_prev_lt_e_q <= chk_last_lt_e;
                end
            end else if (!nlp_need_pmp_w) begin
                nlp_pmp_bank_q  <= 2'd0;
                nlp_prev_lt_s_q <= 1'b0;
                nlp_prev_lt_e_q <= 1'b0;
            end

            // -----------------------------------------------------------------
            // C. F1 -> F2 Pipeline Register Advance & F2 SRAM Hold Latch
            // -----------------------------------------------------------------
            if (redirect_flush_i) begin
                f2_valid_q            <= 1'b0;
                f2_pc_q               <= '0;
                f2_pa_q               <= '0;
                f2_page_fault_q       <= 1'b0;
                f2_access_fault_q     <= 1'b0;
                f2_pmp_done_q         <= 1'b0;
                f2_pmp_bank_q         <= 2'd0;
                f2_pmp_hit_q          <= 3'd0;
                f2_pmp_ok_q           <= 3'b111;
                f2_sram_hold_valid_q  <= 1'b0;
                f2_refill_byp_valid_q <= 1'b0;
            end else if (!f2_hold) begin
                f2_valid_q            <= f1_req_valid_i;
                f2_pc_q               <= f1_req_pc_i;
                f2_pa_q               <= f1_req_pa_i;
                f2_page_fault_q       <= f1_req_page_fault_i;
                f2_access_fault_q     <= f1_req_access_fault_i;
                f2_pmp_done_q         <= 1'b0;
                f2_pmp_bank_q         <= 2'd0;
                f2_pmp_hit_q          <= 3'd0;
                f2_pmp_ok_q           <= 3'b111;
                f2_sram_hold_valid_q  <= 1'b0;
                f2_refill_byp_valid_q <= refill_install_en && (refill_set == f1_set);
                f2_refill_byp_way_q   <= refill_victim_way;
                f2_refill_byp_tag_q   <= refill_tag;
                f2_refill_byp_data_q  <= extract_fetch_block_128(bus_rd_rsp_data_i, f1_word_idx);
            end else begin
                // Holding F2 across backpressure or multi-bank PMP scan
                f2_refill_byp_valid_q <= 1'b0;
                f2_sram_hold_valid_q  <= 1'b1;
                if (f2_pmp_turn) begin
                    f2_pmp_hit_q    <= f2_eff_hit;
                    f2_pmp_ok_q     <= f2_eff_ok;
                    if ((&f2_eff_hit) || !f2_has_more) begin
                        f2_pmp_done_q <= 1'b1;
                        f2_pmp_bank_q <= 2'd0;
                    end else begin
                        f2_pmp_bank_q   <= f2_pmp_bank_q + 2'd1;
                        f2_prev_lt_w0_q <= chk_last_lt_s;
                        f2_prev_lt_w1_q <= chk_last_lt_e;
                        f2_prev_lt_w2_q <= chk_last_lt_w2;
                    end
                end
            end

            // Decoupled F2 SRAM hold payload capture (independent of f2_hold / cache_hit!)
            if (!f2_sram_hold_valid_q) begin
                for (int w = 0; w < L1I_WAYS; w++) begin
                    if (refill_install_en && (refill_set == f2_set) && (refill_victim_way == 2'(w))) begin
                        f2_hold_tags_q[w] <= refill_tag;
                        f2_hold_data_q[w] <= extract_fetch_block_128(bus_rd_rsp_data_i, f2_word_idx);
                    end else begin
                        f2_hold_tags_q[w] <= eff_f2_tags[w];
                        f2_hold_data_q[w] <= eff_f2_data[w];
                    end
                end
            end else if (refill_install_en && (refill_set == f2_set)) begin
                // Coherent update of held F2 set on refill arrival
                f2_hold_tags_q[refill_victim_way] <= refill_tag;
                f2_hold_data_q[refill_victim_way] <= extract_fetch_block_128(bus_rd_rsp_data_i, f2_word_idx);
            end

            // -----------------------------------------------------------------
            // D. MSHR0 Allocation & Request Handshake (Demand Miss)
            // -----------------------------------------------------------------
            if (mshr0_fresh_req) begin
                imshr_q[0].valid         <= 1'b1;
                imshr_q[0].line_addr     <= f2_line_addr;
                imshr_q[0].waiter_valid  <= 1'b1;
                imshr_q[0].orig_pc       <= f2_pc_q;
                imshr_q[0].word_idx      <= f2_word_idx;
                imshr_q[0].set_idx       <= f2_set;
                imshr_q[0].tag           <= f2_tag;
                imshr_q[0].req_sent      <= bus_rd_req_ready_i;
                imshr_q[0].is_prefetch   <= 1'b0;
                imshr_q[0].suppress_push <= 1'b0;
                imshr_q[0].pmp_word_ok   <= f2_pmp_word_ok;
                imshr_line_inval_q[0]    <= 1'b0;
            end else if (mshr0_retry_req && bus_rd_req_ready_i) begin
                imshr_q[0].req_sent      <= 1'b1;
            end

            // -----------------------------------------------------------------
            // E. MSHR1 Allocation, Handshake, & Demand Promotion (NLP Prefetch)
            // -----------------------------------------------------------------
            if (mshr1_can_promote) begin
                imshr_q[1].is_prefetch   <= 1'b0;
                imshr_q[1].suppress_push <= 1'b0;
                imshr_q[1].waiter_valid  <= 1'b1;
                imshr_q[1].orig_pc       <= f2_pc_q;
                imshr_q[1].word_idx      <= f2_word_idx;
                imshr_q[1].pmp_word_ok   <= f2_pmp_word_ok;
                if (mshr1_retry_req && bus_rd_req_ready_i) begin
                    imshr_q[1].req_sent  <= 1'b1;
                end
            end else if (mshr1_fresh_req) begin
                imshr_q[1].valid         <= 1'b1;
                imshr_q[1].line_addr     <= cand_line_addr;
                imshr_q[1].waiter_valid  <= 1'b0;
                imshr_q[1].orig_pc       <= 64'd0;
                imshr_q[1].word_idx      <= 3'd0;
                imshr_q[1].set_idx       <= cand_set;
                imshr_q[1].tag           <= cand_tag;
                imshr_q[1].req_sent      <= 1'b0; // Registered 1-cycle NLP bus launch via mshr1_retry_req
                imshr_q[1].is_prefetch   <= 1'b1;
                imshr_q[1].suppress_push <= 1'b1;
                imshr_q[1].pmp_word_ok   <= 3'b111;
                imshr_line_inval_q[1]    <= 1'b0;
            end else if (mshr1_retry_req && bus_rd_req_ready_i) begin
                imshr_q[1].req_sent      <= 1'b1;
            end

            // -----------------------------------------------------------------
            // F. Handle Memory Refill Arrival (Valid & PLRU Update; SRAM writes above)
            // -----------------------------------------------------------------
            if (rsp_mshr_accept) begin
                imshr_q[rsp_slot].valid      <= 1'b0;
                imshr_line_inval_q[rsp_slot] <= 1'b0;

                if (!bus_rd_rsp_error_i && !rsp_line_inv_hit) begin
                    valid_array_q[refill_set][refill_victim_way] <= 1'b1;
                    plru_array[refill_set] <= plru_update(plru_array[refill_set], refill_victim_way);
                end
            end

            // Update Tree-PLRU on cache hit (decoupled from PMP combinational path)
            if (f2_valid_q && cache_hit && !f2_page_fault_q && !f2_access_fault_q) begin
                plru_array[f2_set] <= plru_update(plru_array[f2_set], hit_way);
            end
        end
    end

`ifndef SYNTHESIS
    // Verify VIPT index equivalence on every valid non-faulting F1 launch
    // and [P0-1] multi-bank NLP PMP scan identity invariant
    always_ff @(posedge clk_i) begin
        if (!rst_i && f1_req_valid_i && !f1_req_page_fault_i && !f1_req_access_fault_i && !redirect_flush_i) begin
            if (f1_req_pc_i[11:6] != f1_req_pa_i[11:6]) begin
                $fatal(1, "[L1I VIPT ASSERTION FAILED] f1_req_pc[11:6]=0x%02x != f1_req_pa[11:6]=0x%02x",
                       f1_req_pc_i[11:6], f1_req_pa_i[11:6]);
            end
        end
        if (!rst_i && (nlp_pmp_bank_q != 2'd0)) begin
            if (!ptw_pmp_active && !f2_need_pmp &&
                ((chk_addr != {nlp_scan_line_q, 6'b000000}) || (chk_priv != nlp_scan_priv_q))) begin
                $fatal(1, "[L1I PMP ASSERTION FAILED] nlp_pmp_bank_q=%0d drove mismatched chk_addr/chk_priv!",
                       nlp_pmp_bank_q);
            end
            if (nlp_pmp_turn &&
                ((cand_line_addr != nlp_scan_line_q) || (pmp_eff_priv != nlp_scan_priv_q))) begin
                $fatal(1, "[L1I PMP ASSERTION FAILED] nlp_pmp_bank_q=%0d evaluated u_pmp_chk for mismatched cand_line/priv!",
                       nlp_pmp_bank_q);
            end
        end
    end
`endif

endmodule

`endif // FURSOY_S1_L1I_SV
