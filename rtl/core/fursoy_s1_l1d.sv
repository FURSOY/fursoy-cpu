`ifndef FURSOY_S1_L1D_SV
`define FURSOY_S1_L1D_SV

// =============================================================================
// Fursoy Slice-3A 8-Banked 1-Cycle Synchronous SRAM L1 Data Cache (S3A-M2b)
// =============================================================================
// Reference: docs/architecture/slice3-v1.md §2 (Invariants I1, I6), §3.2.1, §5
//            docs/architecture/slice1-m7-multibank-l1d-v1.md Sections 6, 8, 9, 10
//
// Key Architectural Features (S3A-M2b):
// - 16 KiB 4-Way Set-Associative (64 sets x 64 B line = 4096 B/way, VIPT synonym safe).
// - Strict Invariant I1 1-Cycle Synchronous 1R1W SRAM Macros (ZERO comb read paths):
//     * 2 mirrored fursoy_sram_1r1w_64x176 Tag SRAMs (u_tag_sram_p0, u_tag_sram_p1)
//     * 8 independent fursoy_sram_1r1w_64x256_bm32 Data Bank SRAMs (DW0..DW7, 1R1W,
//       32-bit byte write mask for 1-cycle atomic masked store/SC writes).
//     * Compact flop metadata: valid[64][4], dirty[64][4], coh[64][4], lru[64] (1,216 DFFs).
// - Pipelined M1 -> M2 Demand Load Path (back-to-back 2 loads/cycle throughput):
//     * M1: Launch parallel set-indexed Tag + 4-way banked Data SRAM reads.
//     * M2: Balanced 44-bit tag equality trees in parallel with 4-way load formatting,
//           1-hot way select, WBB merge, MSHR miss allocation/retry, [P0-1] load0_rsp_is_amo_o,
//           and [P0-2] M2 snoop-collision guard (load0/1_rsp_snoop_killed_o).
// - Arbitrated 1R1W SRAM Sharing across Snoop (S0->S1), WBB Victim Readout,
//   Clean-All Dirty Eviction, Store Drain (M1->M2), SC Acquire (M1->M2), PTW Dirty
//   Snoop (req->rsp handshake), 2-Beat Refill Install, and Dual Demand Loads.
// =============================================================================

`include "fursoy_s1_pkg.sv"
`include "fursoy_s3_sram_macros.sv"

module fursoy_s1_l1d
    import fursoy_s1_pkg::*;
#(
    /* verilator lint_off UNUSEDPARAM */
    parameter bit SMP_COHERENCE_EN = 1'b0,
    parameter int L1D_SETS_PARAM   = L1D_SETS,
    parameter bit ENABLE_PREFETCH  = 1'b1,
    parameter logic [63:0] DRAM_SIZE = DRAM_DEFAULT_SIZE
    /* verilator lint_on UNUSEDPARAM */
) (
    input  logic              clk_i,
    input  logic              rst_i,
    input  logic              flush_valid_i,
    input  logic              recover_valid_i,
    input  rob_idx_t          recover_rob_idx_i,
    input  rob_idx_t          rob_head_i,

    // -------------------------------------------------------------------------
    // Core Speculative Load Request Interface — Port 2 / AGU0
    // -------------------------------------------------------------------------
    input  logic              load0_req_valid_i,
    input  lq_idx_t           load0_req_lq_idx_i,
    input  logic [55:0]       load0_req_pa_i,
    input  mem_size_t         load0_req_size_i,
    input  logic              load0_req_sign_ext_i,
    input  preg_t             load0_req_pnew_i,
    input  rob_idx_t          load0_req_rob_idx_i,
    input  rob_epoch_t        load0_req_rob_epoch_i,
    input  logic              load0_req_is_amo_i,
    input  logic              load0_m2_kill_i,      // S3B-M2a: 1-cycle registered M2 PMP kill (off SRAM path)
    output logic              load0_req_ready_o,

    // Stage M2 Response for Port 2 / AGU0 (1 cycle after M1 accept)
    output logic              load0_rsp_valid_o,
    output lq_idx_t           load0_rsp_lq_idx_o,
    output logic              load0_rsp_hit_o,
    output logic [63:0]       load0_rsp_data_o,
    output mshr_idx_t         load0_rsp_mshr_id_o,
    output logic              load0_rsp_is_amo_o,
    output logic              load0_rsp_snoop_killed_o,
    output logic              load0_rsp_retry_o,

    // -------------------------------------------------------------------------
    // Core Speculative Load Request Interface — Port 3 / AGU1
    // -------------------------------------------------------------------------
    input  logic              load1_req_valid_i,
    input  lq_idx_t           load1_req_lq_idx_i,
    input  logic [55:0]       load1_req_pa_i,
    input  mem_size_t         load1_req_size_i,
    input  logic              load1_req_sign_ext_i,
    input  preg_t             load1_req_pnew_i,
    input  rob_idx_t          load1_req_rob_idx_i,
    input  rob_epoch_t        load1_req_rob_epoch_i,
    input  logic              load1_m2_kill_i,      // S3B-M2a: 1-cycle registered M2 PMP kill (off SRAM path)
    output logic              load1_req_ready_o,

    // Stage M2 Response for Port 3 / AGU1 (1 cycle after M1 accept)
    output logic              load1_rsp_valid_o,
    output lq_idx_t           load1_rsp_lq_idx_o,
    output logic              load1_rsp_hit_o,
    output logic [63:0]       load1_rsp_data_o,
    output mshr_idx_t         load1_rsp_mshr_id_o,
    output logic              load1_rsp_snoop_killed_o,
    output logic              load1_rsp_retry_o,

    // -------------------------------------------------------------------------
    // Core Committed Store Drain Request Interface
    // -------------------------------------------------------------------------
    input  logic              store_drain_valid_i,
    input  logic              store_drain_urgent_i,
    input  sq_idx_t           store_drain_sq_idx_i,
    input  logic [55:0]       store_drain_pa_i,
    input  logic [7:0]        store_drain_mask_i,
    input  logic [63:0]       store_drain_data_i,
    input  logic              store_drain_is_cbo_zero_i,
    output logic              store_drain_ready_o,
    output logic              store_drain_done_o,

    // Slice-2 Coherence-Point SC Acquire Channel
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic              sc_acquire_valid_i,
    input  logic [55:0]       sc_acquire_pa_i,
    input  logic [7:0]        sc_acquire_mask_i,
    input  logic [63:0]       sc_acquire_data_i,
    input  logic              sc_res_valid_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic              sc_acquire_accepted_o,
    output logic              sc_acquire_done_o,
    output logic              sc_acquire_ok_o,

    // -------------------------------------------------------------------------
    // Port 2 MSHR Refill Completion Delivery (to Load Queue / PRF W2)
    // -------------------------------------------------------------------------
    output logic              refill_comp_valid_o,
    output lq_idx_t           refill_comp_lq_idx_o,
    output preg_t             refill_comp_pnew_o,
    output rob_idx_t          refill_comp_rob_idx_o,
    output rob_epoch_t        refill_comp_rob_epoch_o,
    output logic [63:0]       refill_comp_data_o,

    // -------------------------------------------------------------------------
    // External Memory Interconnect / Bus Interface
    // -------------------------------------------------------------------------
    output logic              bus_rd_req_valid_o,
    output logic [49:0]       bus_rd_req_addr_o,  // PA[55:6]
    output mshr_idx_t         bus_rd_req_tag_o,
    output coh_req_op_t       bus_rd_req_op_o,
    input  logic              bus_rd_req_ready_i,

    input  logic              bus_rd_rsp_valid_i,
    input  mshr_idx_t         bus_rd_rsp_tag_i,
    input  logic [511:0]      bus_rd_rsp_data_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  mesi_state_t       bus_rd_rsp_state_i,
    input  logic              bus_rd_rsp_has_data_i,
    /* verilator lint_on UNUSEDSIGNAL */

    output logic              bus_wr_req_valid_o,
    output logic [49:0]       bus_wr_req_addr_o,
    output logic [511:0]      bus_wr_req_data_o,
    output logic              bus_wr_req_dirty_o,
    input  logic              bus_wr_req_ready_i,

    input  logic              bus_wr_rsp_valid_i,

    // Maintenance Interface (FENCE.I L1D clean-all) & [P1-1] Sub-4KiB PMP Prefetch Guard
    input  logic              dcache_clean_all_req_i,
    output logic              dcache_clean_all_done_o,
    input  logic              pmp_any_sub4k_i,

    // Quiescence Diagnostics (for FENCE serialization)
    output logic              l1d_quiescent_o,

    // Observability & Telemetry
    output logic              event_l1d_hit_o,
    output logic              event_l1d_miss_o,
    output logic [1:0]        event_l1d_miss_cold_o,
    output logic [1:0]        event_l1d_miss_conflict_o,
    output logic [1:0]        event_l1d_dirty_evict_o,
    output logic [2:0]        mshr_occ_o,
    output logic              wbb_full_o,
    output logic [1:0]        event_bank_access_count_o,
    output logic              event_bank_conflict_o,
    output logic              event_bank_broadcast_o,
    output logic              event_store_drain_concurrent_o,
    output logic              event_snoop_query_o,
    output logic              event_snoop_hit_o,

    // -------------------------------------------------------------------------
    // External Coherence Snoop Channels
    // -------------------------------------------------------------------------
    input  logic              snoop_req_valid_i,
    input  logic [49:0]       snoop_req_addr_i,     // PA[55:6] 64-byte line address
    input  logic [1:0]        snoop_req_type_i,     // 2'b01: SNOOP_INV, 2'b10: SNOOP_GETS, 2'b11: SNOOP_GETM
    output logic              snoop_req_ready_o,

    output logic              snoop_rsp_valid_o,
    output logic              snoop_rsp_has_data_o, // 1 = Dirty line returned
    output logic [511:0]      snoop_rsp_data_o,     // 64-byte payload
    output logic              snoop_rsp_was_dirty_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic              snoop_rsp_ready_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic              snoop_rsp_ack_only_o,

    // S0 Snoop Activity Exports (to LSU Queues for S0/S1 LQ Replay Window)
    output logic              snoop_s0_valid_o,
    output logic [49:0]       snoop_s0_addr_o,
    output logic              snoop_s0_do_inv_o,

    // Hardware PTW Coherent Dirty-Line Snoop (1-Cycle Sync-SRAM Handshake)
    input  logic              ptw_snoop_req_valid_i,
    input  logic [55:0]       ptw_snoop_pa_i,
    output logic              ptw_snoop_rsp_valid_o,
    output logic              ptw_snoop_dirty_hit_o,
    output logic [63:0]       ptw_snoop_data_o,

    // S4-M3 Zicbom & Svpbmt NC/IO Maintenance Interface (from/to LSU Queues)
    input  logic              cbo_req_valid_i,
    input  logic [1:0]        cbo_req_op_i, // 0=CLEAN, 1=FLUSH/INVAL, 2=NC_LOAD
    input  logic [55:3]       cbo_req_pa_i,
    output logic              cbo_rsp_valid_o,
    output logic [63:0]       cbo_rsp_rdata_o,

    // S4-M3 Zicbom Coherent Maintenance Channel (to/from fursoy_s2_coherence_mgr when SMP=1)
    output logic              coh_cbo_req_valid_o,
    output logic              coh_cbo_req_flush_o,
    output logic [49:0]       coh_cbo_req_addr_o,
    input  logic              coh_cbo_req_ready_i,
    input  logic              coh_cbo_rsp_valid_i,

    // Errata E3: Read-only debug-tap
    output logic              dbg_amo_line_lock_o,
    output logic              dbg_wbb_valid_any_o
);

    localparam int L1D_SET_W = (L1D_SETS_PARAM > 1) ? $clog2(L1D_SETS_PARAM) : 1;

    // =========================================================================
    // Purely Observational Debug Views for Verilator SWMR Scoreboard
    // (ZERO RTL logic reads tag_array or bank_data — strictly Invariant I1!)
    // =========================================================================
`ifndef SYNTHESIS
    /* verilator lint_off UNUSEDSIGNAL */
    logic [43:0]  tag_array       [L1D_SETS_PARAM][L1D_WAYS] /* verilator public_flat_rd */;
    logic         valid_array     [L1D_SETS_PARAM][L1D_WAYS] /* verilator public_flat_rd */;
    logic         dirty_array     [L1D_SETS_PARAM][L1D_WAYS] /* verilator public_flat_rd */;
    mesi_state_t  coh_state_array [L1D_SETS_PARAM][L1D_WAYS] /* verilator public_flat_rd */;
    logic [2:0]   lru_array       [L1D_SETS_PARAM]           /* verilator public_flat_rd */;
    logic [63:0]  bank_data       [8][L1D_SETS_PARAM][L1D_WAYS] /* verilator public_flat_rd */;
    /* verilator lint_on UNUSEDSIGNAL */
`endif

    // =========================================================================
    // Compact Per-Set Flop Metadata (Valid, Dirty, MESI, PLRU = 1,216 DFFs)
    // =========================================================================
    typedef struct packed {
        logic [3:0]       valid;
        logic [3:0]       dirty;
        logic [3:0][1:0]  coh;
        logic [2:0]       lru;
    } l1d_meta_snap_t;

    l1d_meta_snap_t meta_snap [L1D_SETS_PARAM];

    function automatic logic [3:0] way_oh4(input logic [1:0] way);
        return {(way == 2'd3), (way == 2'd2), (way == 2'd1), (way == 2'd0)};
    endfunction

    function automatic logic [1:0] oh4_to_idx(input logic [3:0] oh);
        /* verilator lint_off UNUSEDSIGNAL */
        logic unused_b0 = oh[0];
        /* verilator lint_on UNUSEDSIGNAL */
        return {oh[2] | oh[3], oh[1] | oh[3]};
    endfunction

    // Flat 44b/50b equality & 19b metadata lookup (avoids Yosys AST $func process blowup;
    // ABC -nf -D 500 synthesizes balanced 4-level equality trees directly!)
    function automatic logic eq44_tree(input logic [43:0] a, input logic [43:0] b);
        return (a == b);
    endfunction

    function automatic logic eq50_tree(input logic [49:0] a, input logic [49:0] b);
        return (a == b);
    endfunction

    function automatic l1d_meta_snap_t read_l1d_meta(input logic [5:0] set_idx);
        /* verilator lint_off UNUSEDSIGNAL */
        logic [5:0] unused_hi = set_idx;
        /* verilator lint_on UNUSEDSIGNAL */
        return meta_snap[set_idx[L1D_SET_W-1:0]];
    endfunction

    function automatic logic [1:0] tree_plru_victim(input logic [2:0] plru_bits);
        return plru_bits[2] ? (plru_bits[0] ? 2'd3 : 2'd2)
                            : (plru_bits[1] ? 2'd1 : 2'd0);
    endfunction

    // Returns {found_invalid, victim_way} purely from flop metadata
    function automatic logic [2:0] select_victim_way_meta(
        input logic [3:0] set_valid,
        input logic [2:0] set_lru,
        input logic [3:0] reserved_ways
    );
        logic [1:0] base;
        logic [3:0] inv_ok, unres_ok, rot_inv, rot_unres;
        logic [1:0] inv_off, unres_off;
        logic       found_invalid;
        logic [1:0] victim_way;

        base     = tree_plru_victim(set_lru);
        inv_ok   = (~reserved_ways) & (~set_valid);
        unres_ok = ~reserved_ways;

        case (base)
            2'd0:    begin rot_inv = inv_ok;                      rot_unres = unres_ok;                      end
            2'd1:    begin rot_inv = {inv_ok[0],   inv_ok[3:1]};  rot_unres = {unres_ok[0],   unres_ok[3:1]}; end
            2'd2:    begin rot_inv = {inv_ok[1:0], inv_ok[3:2]};  rot_unres = {unres_ok[1:0], unres_ok[3:2]}; end
            default: begin rot_inv = {inv_ok[2:0], inv_ok[3]};    rot_unres = {unres_ok[2:0], unres_ok[3]};   end
        endcase

        found_invalid = |rot_inv;
        inv_off   = rot_inv[0]   ? 2'd0 : (rot_inv[1]   ? 2'd1 : (rot_inv[2]   ? 2'd2 : 2'd3));
        unres_off = rot_unres[0] ? 2'd0 : (rot_unres[1] ? 2'd1 : (rot_unres[2] ? 2'd2 : (rot_unres[3] ? 2'd3 : 2'd0)));
        victim_way = base + (found_invalid ? inv_off : unres_off);
        return {found_invalid, victim_way};
    endfunction

    function automatic logic [63:0] extract_word_from_line(
        input logic [511:0] line_data,
        /* verilator lint_off UNUSEDSIGNAL */
        input logic [5:0]   byte_offset
        /* verilator lint_on UNUSEDSIGNAL */
    );
        case (byte_offset[5:3])
            3'd0: return line_data[63:0];
            3'd1: return line_data[127:64];
            3'd2: return line_data[191:128];
            3'd3: return line_data[255:192];
            3'd4: return line_data[319:256];
            3'd5: return line_data[383:320];
            3'd6: return line_data[447:384];
            3'd7: return line_data[511:448];
        endcase
    endfunction

    function automatic logic [63:0] merge_word(
        input logic [63:0] old_w,
        input logic [7:0]  byte_mask,
        input logic [63:0] new_w
    );
        logic [63:0] res;
        res = old_w;
        for (int b = 0; b < 8; b++) begin
            if (byte_mask[b]) res[b*8 +: 8] = new_w[b*8 +: 8];
        end
        return res;
    endfunction

    function automatic logic [511:0] merge_store_to_line(
        input logic [511:0] old_line,
        input logic [5:0]   byte_offset,
        input logic [7:0]   byte_mask,
        input logic [63:0]  store_data
    );
        logic [511:0] new_line;
        logic [63:0]  old_word, updated_word;
        old_word     = extract_word_from_line(old_line, byte_offset);
        updated_word = merge_word(old_word, byte_mask, store_data);
        new_line     = old_line;
        case (byte_offset[5:3])
            3'd0: new_line[63:0]    = updated_word;
            3'd1: new_line[127:64]  = updated_word;
            3'd2: new_line[191:128] = updated_word;
            3'd3: new_line[255:192] = updated_word;
            3'd4: new_line[319:256] = updated_word;
            3'd5: new_line[383:320] = updated_word;
            3'd6: new_line[447:384] = updated_word;
            3'd7: new_line[511:448] = updated_word;
        endcase
        return new_line;
    endfunction

    function automatic logic [63:0] format_load_result_func(
        input logic [63:0] raw_word,
        input logic [2:0]  byte_offset,
        input mem_size_t   size,
        input logic        sign_ext
    );
        logic [7:0]  sign_msbs;
        logic [3:0]  sign_byte_idx;
        logic [3:0]  sb_l1;
        logic [1:0]  sb_l2;
        logic        sb_raw, sign_bit;
        logic [63:0] shifted;

        for (int b = 0; b < 8; b++) sign_msbs[b] = raw_word[b*8 + 7];

        case (size)
            MEM_SIZE_BYTE: sign_byte_idx = {1'b0, byte_offset};
            MEM_SIZE_HALF: sign_byte_idx = {1'b0, byte_offset} + 4'd1;
            MEM_SIZE_WORD: sign_byte_idx = {1'b0, byte_offset} + 4'd3;
            default:       sign_byte_idx = 4'd8;
        endcase
        for (int k = 0; k < 4; k++) sb_l1[k] = sign_byte_idx[0] ? sign_msbs[2*k+1] : sign_msbs[2*k];
        for (int k = 0; k < 2; k++) sb_l2[k] = sign_byte_idx[1] ? sb_l1[2*k+1]     : sb_l1[2*k];
        sb_raw   = sign_byte_idx[2] ? sb_l2[1] : sb_l2[0];
        sign_bit = sign_ext && !sign_byte_idx[3] && sb_raw;

        case (byte_offset)
            3'd0: shifted = raw_word;
            3'd1: shifted = {8'd0,  raw_word[63:8]};
            3'd2: shifted = {16'd0, raw_word[63:16]};
            3'd3: shifted = {24'd0, raw_word[63:24]};
            3'd4: shifted = {32'd0, raw_word[63:32]};
            3'd5: shifted = {40'd0, raw_word[63:40]};
            3'd6: shifted = {48'd0, raw_word[63:48]};
            3'd7: shifted = {56'd0, raw_word[63:56]};
        endcase

        case (size)
            MEM_SIZE_BYTE:   return {{56{sign_bit}}, shifted[7:0]};
            MEM_SIZE_HALF:   return {{48{sign_bit}}, shifted[15:0]};
            MEM_SIZE_WORD:   return {{32{sign_bit}}, shifted[31:0]};
            MEM_SIZE_DOUBLE: return shifted;
            default:         return shifted;
        endcase
    endfunction

    function automatic logic is_naturally_misaligned(
        /* verilator lint_off UNUSEDSIGNAL */
        input logic [55:0] pa,
        /* verilator lint_on UNUSEDSIGNAL */
        input mem_size_t   size
    );
        case (size)
            MEM_SIZE_HALF:   return pa[0];
            MEM_SIZE_WORD:   return (pa[1:0] != 2'b00);
            MEM_SIZE_DOUBLE: return (pa[2:0] != 3'b000);
            default:         return 1'b0;
        endcase
    endfunction

    function automatic logic [63:0] select_way64_oh(
        input logic [255:0] bank_q,
        input logic [3:0]   oh
    );
        return ({64{oh[0]}} & bank_q[63:0])    |
               ({64{oh[1]}} & bank_q[127:64])  |
               ({64{oh[2]}} & bank_q[191:128]) |
               ({64{oh[3]}} & bank_q[255:192]);
    endfunction

    function automatic logic [43:0] select_tag44_way(
        input logic [175:0] tag_q,
        input logic [1:0]   way
    );
        case (way)
            2'd0: return tag_q[43:0];
            2'd1: return tag_q[87:44];
            2'd2: return tag_q[131:88];
            2'd3: return tag_q[175:132];
        endcase
    endfunction

    // =========================================================================
    // Writeback Buffer (WBB, 2 Entries), MSHR (4 Entries) & Refill Queue
    // =========================================================================
    wbb_entry_t        wbb_q [WBB_DEPTH];
    logic [WBB_DEPTH-1:0]      wbb_data_pend_q;
    logic [WBB_DEPTH-1:0][5:0] wbb_rd_set_q;
    logic [WBB_DEPTH-1:0][1:0] wbb_rd_way_q;

    logic       wbb_vic_capt_q;
    wbb_idx_t   wbb_vic_slot_q;
    logic [1:0] wbb_vic_way_q;

    wire wbb_slot0_avail = !wbb_q[0].valid;
    wire wbb_slot1_avail = !wbb_q[1].valid;
    wire [1:0] wbb_avail_count = (wbb_slot0_avail ? 2'd1 : 2'd0) + (wbb_slot1_avail ? 2'd1 : 2'd0);
    wire [1:0] wbb_free_count  = wbb_avail_count;
    wire       wbb_alloc_target = wbb_slot0_avail ? 1'b0 : 1'b1;
    wire       wbb_any_data_pend = wbb_data_pend_q[0] || wbb_data_pend_q[1];
    wire       wbb_vic_next_slot = wbb_data_pend_q[0] ? 1'b0 : 1'b1;

    function automatic logic check_wbb_hit(
        input  logic [49:0] line_addr,
        output wbb_idx_t    hit_idx
    );
        logic h0, h1;
        h0 = wbb_q[0].valid && eq50_tree(wbb_q[0].line_addr, line_addr);
        h1 = wbb_q[1].valid && eq50_tree(wbb_q[1].line_addr, line_addr);
        hit_idx = h0 ? 1'b0 : 1'b1;
        return h0 | h1;
    endfunction

    mshr_entry_t           mshr_q [MSHR_DEPTH];
    logic [MSHR_DEPTH-1:0] mshr_snoop_invalid_q;
    logic [MSHR_DEPTH-1:0] mshr_is_pf_q;
    mshr_waiter_t          mshr_waiters_q [MSHR_DEPTH][LQ_DEPTH];

    // =========================================================================
    // Coherence-Safe 16-Entry L1D Stride/Stream Prefetcher (S3A-M3b)
    // =========================================================================
    localparam int PF_TBL_ENTRIES = 16;
    localparam int PF_Q_DEPTH     = 4;

    typedef struct packed {
        logic        valid;
        logic [15:0] page_tag; // line_addr[21:6] (PA[27:12])
        logic [5:0]  last_off; // line_addr[5:0]  (0..63 within 4 KiB page)
        logic [4:0]  stride;   // signed [-16..+15] cache lines
        logic [1:0]  conf;     // 0..3 saturating confidence
    } pf_stride_ent_t; // 30 bits x 16 = 480 DFFs

    pf_stride_ent_t                 pf_tbl_q [PF_TBL_ENTRIES];
    logic [PF_Q_DEPTH-1:0]          pf_q_valid_q;
    logic [49:0]                    pf_q_line_q [PF_Q_DEPTH];
    logic [1:0]                     pf_q_head_q;
    logic [1:0]                     pf_q_tail_q;
    logic [L1D_SETS_PARAM-1:0][3:0] line_pf_bit_q;

    // 1-cycle registered training triggers (zero Tag-SRAM fanout on address buses)
    logic        pf_tr_l0_valid_q;
    logic        pf_tr_l0_is_hit_q;
    logic [1:0]  pf_tr_l0_way_q;
    logic [49:0] pf_tr_l0_line_q;
    logic        pf_tr_l1_valid_q;
    logic        pf_tr_l1_is_hit_q;
    logic [1:0]  pf_tr_l1_way_q;
    logic [49:0] pf_tr_l1_line_q;

    // Stage M1 -> M2 prefetch probe register (lowest-priority shared Tag P0 user)
    logic        pf_m2_valid_q;
    logic [49:0] pf_m2_line_q;

    assign mshr_occ_o = (mshr_q[0].valid ? 3'd1 : 3'd0) +
                        (mshr_q[1].valid ? 3'd1 : 3'd0) +
                        (mshr_q[2].valid ? 3'd1 : 3'd0) +
                        (mshr_q[3].valid ? 3'd1 : 3'd0);
    assign wbb_full_o = wbb_q[0].valid && wbb_q[1].valid;

    logic [2:0] mshr_free_count;
    logic [1:0] mshr_free_slot;
    logic       mshr_free_found;

    always_comb begin
        mshr_free_count = 3'd0;
        mshr_free_slot  = 2'd0;
        mshr_free_found = 1'b0;
        for (int i = 0; i < MSHR_DEPTH; i++) begin
            if (!mshr_q[i].valid) begin
                mshr_free_count = mshr_free_count + 3'd1;
                if (!mshr_free_found) begin
                    mshr_free_slot  = 2'(i);
                    mshr_free_found = 1'b1;
                end
            end
        end
    end

    function automatic logic check_mshr_match(
        input  logic [49:0] line_addr,
        output mshr_idx_t   match_idx
    );
        logic [3:0] m_oh;
        for (int i = 0; i < MSHR_DEPTH; i++) begin
            m_oh[i] = mshr_q[i].valid && (mshr_q[i].state != MSHR_DRAIN_WAITERS) &&
                      eq50_tree(mshr_q[i].line_addr, line_addr);
        end
        match_idx = oh4_to_idx(m_oh);
        return |m_oh;
    endfunction

    // Line-Locked AMO Registers (declared ahead of reserved_ways_for_set for strict SV order)
    logic        amo_line_lock_q;
    logic [49:0] amo_lock_addr_q;
    logic [1:0]  amo_lock_way_q;

    function automatic logic [3:0] reserved_ways_for_set(input logic [5:0] set_idx);
        logic [3:0] r;
        r = 4'b0;
        for (int m = 0; m < MSHR_DEPTH; m++) begin
            if (mshr_q[m].valid && (mshr_q[m].line_addr[5:0] == set_idx)) begin
                r |= way_oh4(mshr_q[m].victim_way);
            end
        end
        // Errata E2: Reserve the AMO-locked way against any victim eviction (clean E or dirty M)
        if (SMP_COHERENCE_EN && amo_line_lock_q && (amo_lock_addr_q[5:0] == set_idx)) begin
            r |= way_oh4(amo_lock_way_q);
        end
        return r;
    endfunction

    // Refill Pipeline & DRAM Response Buffer
    logic         refill_busy_q;
    mshr_idx_t    refill_tag_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [511:0] refill_data_q;
    /* verilator lint_on UNUSEDSIGNAL */
    mesi_state_t  refill_state_q;
    logic         refill_has_data_q;

    typedef struct packed {
        mshr_idx_t    tag;
        logic [511:0] data;
        mesi_state_t  state;
        logic         has_data;
    } refill_rsp_entry_t;

    refill_rsp_entry_t rsp_fifo_q [MSHR_DEPTH];
    logic [1:0] rsp_fifo_head_q;
    logic [1:0] rsp_fifo_tail_q;
    logic [2:0] rsp_fifo_count_q;

    // S4-M3 Zicbom & Svpbmt NC/IO Serialized Maintenance FSM (strictly quiescent ROB-head;
    // zero combinational load on Tag-SRAM M1/M2 critical cone when SMP_COHERENCE_EN=1)
    typedef enum logic [2:0] {
        CBO_IDLE        = 3'd0,
        CBO_COH_REQ     = 3'd1,
        CBO_COH_WAIT    = 3'd2,
        CBO_LOCAL_SNOOP = 3'd3,
        CBO_LOCAL_SWAIT = 3'd4,
        CBO_LOCAL_WB    = 3'd5,
        CBO_NC_RD_REQ   = 3'd6,
        CBO_NC_RD_WAIT  = 3'd7
    } cbo_state_t;

    cbo_state_t  cbo_state_q;
    logic [1:0]  cbo_op_q;
    logic [55:3] cbo_pa_q;
    logic        cbo_rsp_valid_q;
    logic [63:0] cbo_rdata_q;
    logic        cbo_local_wb_sent_q;

    assign cbo_rsp_valid_o     = cbo_rsp_valid_q;
    assign cbo_rsp_rdata_o     = cbo_rdata_q;
    assign coh_cbo_req_valid_o = SMP_COHERENCE_EN && (cbo_state_q == CBO_COH_REQ);
    assign coh_cbo_req_flush_o = (cbo_op_q != 2'd0);
    assign coh_cbo_req_addr_o  = cbo_pa_q[55:6];

    // Effective snoop inputs: in SMP=1, direct wire (0 ps); in SMP=0, inject local CBO snoop
    wire        cbo_local_snoop_v = !SMP_COHERENCE_EN && (cbo_state_q == CBO_LOCAL_SNOOP);
    wire        eff_snoop_valid   = SMP_COHERENCE_EN ? snoop_req_valid_i : (cbo_local_snoop_v ? 1'b1 : snoop_req_valid_i);
    wire [49:0] eff_snoop_addr    = SMP_COHERENCE_EN ? snoop_req_addr_i  : (cbo_local_snoop_v ? cbo_pa_q[55:6] : snoop_req_addr_i);
    wire [1:0]  eff_snoop_type    = SMP_COHERENCE_EN ? snoop_req_type_i  : (cbo_local_snoop_v ? ((cbo_op_q == 2'd0) ? SNOOP_GETS : SNOOP_GETM) : snoop_req_type_i);

    wire refill_arriving = bus_rd_rsp_valid_i && (cbo_state_q != CBO_NC_RD_WAIT) && mshr_q[bus_rd_rsp_tag_i].valid;
    wire refill_pending  = (rsp_fifo_count_q != 3'd0) || refill_arriving;

    // Clean-All Maintenance FSM
    typedef enum logic [1:0] {
        CLEAN_IDLE  = 2'd0,
        CLEAN_SWEEP = 2'd1,
        CLEAN_DRAIN = 2'd2,
        CLEAN_DONE  = 2'd3
    } clean_state_t;

    clean_state_t clean_state_q;
    logic [5:0]   clean_set_q;
    logic [1:0]   clean_way_q;
    logic         clean_m2_valid_q;
    logic [5:0]   clean_m2_set_q;
    logic [1:0]   clean_m2_way_q;

    assign dcache_clean_all_done_o = (clean_state_q == CLEAN_DONE);
    wire clean_active = (clean_state_q != CLEAN_IDLE) || dcache_clean_all_req_i;

    // Snoop 2-Stage Sync-SRAM Pipeline Registers (Unified for UP & SMP!)
    logic         snoop_s0_valid_q;
    logic [49:0]  snoop_s0_addr_q;
    logic [1:0]   snoop_s0_type_q;
    logic         snoop_rsp_valid_q;
    logic [49:0]  snoop_rsp_addr_q;
    logic         snoop_rsp_has_data_q;
    logic [511:0] snoop_rsp_data_q;
    logic         snoop_rsp_was_dirty_q;

    // Coherence-Point SC Acquire Registers (amo_line_lock_q/addr_q/way_q declared above)
    logic        sc_busy_q;
    mshr_idx_t   sc_mshr_idx_q;
    logic        sc_aborted_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [55:0] sc_pend_pa_q;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [7:0]  sc_pend_mask_q;
    logic [63:0] sc_pend_data_q;

    // =========================================================================
    // Stage M2 Pipeline Registers (Loads, Store Drain, SC Acquire, PTW Snoop)
    // =========================================================================
    typedef struct packed {
        logic       valid;
        lq_idx_t    lq_idx;
        logic [55:0] pa;
        mem_size_t  size;
        logic       sign_ext;
        preg_t      pnew;
        rob_idx_t   rob_idx;
        rob_epoch_t rob_epoch;
        logic       is_amo;
    } m2_load_t;

    m2_load_t    m2_l0_q;
    /* verilator lint_off UNUSEDSIGNAL */
    m2_load_t    m2_l1_q;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        store_m2_valid_q;
    sq_idx_t     store_m2_sq_idx_q;
    logic [55:0] store_m2_pa_q;
    logic [7:0]  store_m2_mask_q;
    logic [63:0] store_m2_data_q;
    logic        store_m2_is_cbo_zero_q;
    logic        store_m2_retry_backoff_q;

    logic        sc_m2_valid_q;
    logic [55:0] sc_m2_pa_q;
    logic [7:0]  sc_m2_mask_q;
    logic [63:0] sc_m2_data_q;

    logic        ptw_m2_valid_q;
    logic [55:0] ptw_m2_pa_q;
    logic        ptw_rsp_valid_q;
    logic        ptw_rsp_dirty_hit_q;
    logic [63:0] ptw_rsp_data_q;

    logic        p3_bank_stall_q;
    logic        bus_wr_inflight_q;
    wbb_idx_t    bus_wr_inflight_slot_q;

    // =========================================================================
    // Multi-MSHR Concurrent Waiter Drain Engine
    // =========================================================================
    logic [1:0] drain_mshr_idx;
    logic [3:0] drain_waiter_idx;
    logic       raw_drain_found;
    logic       drain_found;

    function automatic logic [4:0] prio16_tree(input logic [15:0] v);
        logic [3:0] grp_v;
        logic [1:0] g_idx, b_idx;
        grp_v[0] = |v[3:0];   grp_v[1] = |v[7:4];
        grp_v[2] = |v[11:8];  grp_v[3] = |v[15:12];
        if      (grp_v[0]) g_idx = 2'd0;
        else if (grp_v[1]) g_idx = 2'd1;
        else if (grp_v[2]) g_idx = 2'd2;
        else               g_idx = 2'd3;
        case (g_idx)
            2'd0:    b_idx = v[0]  ? 2'd0 : (v[1]  ? 2'd1 : (v[2]  ? 2'd2 : 2'd3));
            2'd1:    b_idx = v[4]  ? 2'd0 : (v[5]  ? 2'd1 : (v[6]  ? 2'd2 : 2'd3));
            2'd2:    b_idx = v[8]  ? 2'd0 : (v[9]  ? 2'd1 : (v[10] ? 2'd2 : 2'd3));
            default: b_idx = v[12] ? 2'd0 : (v[13] ? 2'd1 : (v[14] ? 2'd2 : 2'd3));
        endcase
        return {|grp_v, g_idx, b_idx};
    endfunction

    always_comb begin
        logic [MSHR_DEPTH-1:0]      m_has_waiter;
        logic [MSHR_DEPTH-1:0][3:0] m_first_w;
        for (int m = 0; m < MSHR_DEPTH; m++) begin
            logic [15:0] w_elig;
            logic [4:0]  enc;
            logic        m_draining;
            m_draining = mshr_q[m].valid && (mshr_q[m].state == MSHR_DRAIN_WAITERS);
            for (int w = 0; w < LQ_DEPTH; w++) begin
                w_elig[w] = mshr_q[m].waiter_mask[w] && mshr_waiters_q[m][w].waiter_valid;
            end
            enc = prio16_tree(w_elig);
            m_has_waiter[m] = m_draining && enc[4];
            m_first_w[m]    = enc[3:0];
        end
        raw_drain_found = |m_has_waiter;
        if      (m_has_waiter[0]) drain_mshr_idx = 2'd0;
        else if (m_has_waiter[1]) drain_mshr_idx = 2'd1;
        else if (m_has_waiter[2]) drain_mshr_idx = 2'd2;
        else                      drain_mshr_idx = 2'd3;
        drain_waiter_idx = m_first_w[drain_mshr_idx];
        drain_found      = raw_drain_found && !flush_valid_i && !recover_valid_i;
    end

    always_comb begin
        logic [63:0] raw_word;
        refill_comp_valid_o     = drain_found;
        refill_comp_lq_idx_o    = drain_waiter_idx;
        refill_comp_pnew_o      = mshr_waiters_q[drain_mshr_idx][drain_waiter_idx].pnew;
        refill_comp_rob_idx_o   = mshr_waiters_q[drain_mshr_idx][drain_waiter_idx].rob_idx;
        refill_comp_rob_epoch_o = mshr_waiters_q[drain_mshr_idx][drain_waiter_idx].rob_epoch;
        raw_word                = 64'd0;
        if (raw_drain_found) begin
            raw_word = extract_word_from_line(mshr_q[drain_mshr_idx].victim_data,
                                              mshr_waiters_q[drain_mshr_idx][drain_waiter_idx].line_offset);
            refill_comp_data_o = format_load_result_func(
                raw_word,
                mshr_waiters_q[drain_mshr_idx][drain_waiter_idx].line_offset[2:0],
                mshr_waiters_q[drain_mshr_idx][drain_waiter_idx].size,
                mshr_waiters_q[drain_mshr_idx][drain_waiter_idx].sign_ext
            );
        end else begin
            refill_comp_data_o = 64'd0;
        end
    end

    // =========================================================================
    // Synchronous 1R1W Tag & Data Bank SRAM Signals
    // =========================================================================
    logic         tag_p0_ren, tag_p1_ren;
    logic [5:0]   tag_p0_raddr, tag_p1_raddr;
    logic [175:0] tag_p0_rdata, tag_p1_rdata;
    logic         tag_wen;
    logic [5:0]   tag_waddr;
    logic [3:0]   tag_wmask;
    logic [175:0] tag_wdata;

    logic [7:0]        bank_ren;
    logic [7:0][5:0]   bank_raddr;
    logic [7:0][255:0] bank_rdata;
    logic [7:0]        bank_wen;
    logic [7:0][5:0]   bank_waddr;
    logic [7:0][31:0]  bank_wmask;
    logic [7:0][255:0] bank_wdata;

    // Instantiate 2 Mirrored 1R1W 64x176 Tag SRAMs (Strict Invariant I1)
    fursoy_sram_1r1w_64x176 u_tag_sram_p0 (
        .clk_i   (clk_i),
        .ren_i   (tag_p0_ren),
        .raddr_i (tag_p0_raddr),
        .rdata_o (tag_p0_rdata),
        .wen_i   (tag_wen),
        .waddr_i (tag_waddr),
        .wmask_i (tag_wmask),
        .wdata_i (tag_wdata)
    );

    fursoy_sram_1r1w_64x176 u_tag_sram_p1 (
        .clk_i   (clk_i),
        .ren_i   (tag_p1_ren),
        .raddr_i (tag_p1_raddr),
        .rdata_o (tag_p1_rdata),
        .wen_i   (tag_wen),
        .waddr_i (tag_waddr),
        .wmask_i (tag_wmask),
        .wdata_i (tag_wdata)
    );

    // Instantiate 8 Independent 1R1W 64x256 Byte-Masked Data Bank SRAMs (DW0..DW7)
    genvar gb;
    generate
        for (gb = 0; gb < 8; gb = gb + 1) begin : gen_data_bank
            fursoy_sram_1r1w_64x256_bm32 u_bank_sram (
                .clk_i   (clk_i),
                .ren_i   (bank_ren[gb]),
                .raddr_i (bank_raddr[gb]),
                .rdata_o (bank_rdata[gb]),
                .wen_i   (bank_wen[gb]),
                .waddr_i (bank_waddr[gb]),
                .wmask_i (bank_wmask[gb]),
                .wdata_i (bank_wdata[gb])
            );

`ifndef SYNTHESIS
            // Purely observational Verilator debug view for S2SwmrScoreboard (zero RTL reads!)
            always_comb begin
                for (int s = 0; s < L1D_SETS_PARAM; s++) begin
                    for (int w = 0; w < L1D_WAYS; w++) begin
                        bank_data[gb][s][w] = u_bank_sram.mem[s][w*64 +: 64];
                    end
                end
            end
`endif
        end
    endgenerate

`ifndef SYNTHESIS
    always_comb begin
        for (int s = 0; s < L1D_SETS_PARAM; s++) begin
            for (int w = 0; w < L1D_WAYS; w++) begin
                tag_array[s][w] = u_tag_sram_p0.mem[s][w*44 +: 44];
            end
        end
    end
`endif

    // =========================================================================
    // Refill Beat 0 / Beat 1 Control
    // =========================================================================
    wire m2_any_valid = m2_l0_q.valid || m2_l1_q.valid || store_m2_valid_q || sc_m2_valid_q ||
                        snoop_s0_valid_q || clean_m2_valid_q || ptw_m2_valid_q || pf_m2_valid_q;

    wire wbb_vic_rd_launch = wbb_any_data_pend && !wbb_vic_capt_q && !refill_busy_q;

    wire refill_beat0_active = !refill_busy_q && refill_pending &&
                               !wbb_any_data_pend && !wbb_vic_capt_q && !m2_any_valid;

    wire            beat0_fifo_fire   = refill_beat0_active && (rsp_fifo_count_q != 3'd0);
    wire            beat0_bypass_fire = refill_beat0_active && (rsp_fifo_count_q == 3'd0) && refill_arriving;
    wire mshr_idx_t beat0_m_idx       = beat0_fifo_fire ? rsp_fifo_q[rsp_fifo_head_q].tag      : bus_rd_rsp_tag_i;
    wire [511:0]    beat0_data        = beat0_fifo_fire ? rsp_fifo_q[rsp_fifo_head_q].data     : bus_rd_rsp_data_i;
    wire mesi_state_t eff_rsp_state   = SMP_COHERENCE_EN ? bus_rd_rsp_state_i    : MESI_S;
    wire            eff_rsp_has_data  = SMP_COHERENCE_EN ? bus_rd_rsp_has_data_i : 1'b1;
    wire            beat0_has_data    = beat0_fifo_fire ? rsp_fifo_q[rsp_fifo_head_q].has_data : eff_rsp_has_data;
    wire            beat0_upg_rd_line = refill_beat0_active && SMP_COHERENCE_EN && !beat0_has_data;

    wire [5:0]      beat1_set_i       = mshr_q[refill_tag_q].line_addr[5:0];
    /* verilator lint_off UNUSEDSIGNAL */
    wire l1d_meta_snap_t beat1_meta   = read_l1d_meta(beat1_set_i);
    /* verilator lint_on UNUSEDSIGNAL */
    wire [3:0]      beat1_valid_set   = beat1_meta.valid;
    wire            beat1_reissue     = SMP_COHERENCE_EN &&
                                        (mshr_q[refill_tag_q].req_op == COH_UPGRADE) &&
                                        !refill_has_data_q &&
                                        (mshr_q[refill_tag_q].snoop_inv_seen ||
                                         !beat1_valid_set[mshr_q[refill_tag_q].upgrade_way]);
    wire            snoop_req_do_inv  = (snoop_req_type_i[0] == 1'b1) || (snoop_req_type_i == 2'b00);
    wire            beat1_line_snoop_inv = SMP_COHERENCE_EN ? 1'b0 :
                                           (mshr_snoop_invalid_q[refill_tag_q] ||
                                            (snoop_req_valid_i && snoop_req_do_inv &&
                                             eq50_tree(snoop_req_addr_i, mshr_q[refill_tag_q].line_addr)));
    wire mesi_state_t beat1_final_state = beat1_line_snoop_inv ? MESI_I : refill_state_q;

    wire sc_beat1_finish = SMP_COHERENCE_EN && refill_busy_q && !beat1_reissue &&
                           sc_busy_q && (refill_tag_q == sc_mshr_idx_q) && mshr_q[refill_tag_q].is_sc;
    wire sc_beat1_win    = sc_beat1_finish && !sc_aborted_q && sc_res_valid_i;

    // =========================================================================
    // Stage M1 Arbiter (Pure Registered/Input Signals — ZERO Tag SRAM Dependency!)
    // =========================================================================
    wire sram_m1_global_stall = refill_busy_q || refill_pending || wbb_any_data_pend || wbb_vic_capt_q;

    // 1. Snoop M1 Launch (S0)
    // Issue #14: Block snoop acceptance while any MSHR is draining buffered load waiters
    // (pure flop OR — zero address compare or Tag-SRAM load on the tight +16 ps cone).
    logic any_mshr_draining;
    always_comb begin
        any_mshr_draining = 1'b0;
        for (int m = 0; m < MSHR_DEPTH; m++) begin
            if (mshr_q[m].valid && (mshr_q[m].state == MSHR_DRAIN_WAITERS)) begin
                any_mshr_draining = 1'b1;
            end
        end
    end
    wire snoop_s1_blocking = SMP_COHERENCE_EN && snoop_rsp_valid_q && !snoop_rsp_ready_i;
    wire snoop_rsp_consume = !SMP_COHERENCE_EN || snoop_rsp_ready_i;
    // Issue #14 + #29: Block invalidating/exclusive snoops (SNOOP_GETM/SNOOP_INV) while any
    // MSHR is draining buffered load waiters, but allow non-invalidating SNOOP_GETS through
    // so remote read sharing cannot be starved during continuous multi-waiter L1D refills.
    assign snoop_req_ready_o = !sram_m1_global_stall &&
                               (!any_mshr_draining || (snoop_req_type_i == SNOOP_GETS)) &&
                               !snoop_s0_valid_q && !snoop_s1_blocking &&
                               !amo_line_lock_q && !(m2_l0_q.valid && m2_l0_q.is_amo) &&
                               !store_m2_valid_q && !sc_m2_valid_q && !clean_m2_valid_q && !ptw_m2_valid_q &&
                               !pf_m2_valid_q;
    wire snoop_m1_launch = eff_snoop_valid && snoop_req_ready_o;
    wire snoop_s0_do_read = (snoop_s0_type_q[1] == 1'b1);
    wire snoop_s0_do_inv  = (snoop_s0_type_q[0] == 1'b1) || (snoop_s0_type_q == 2'b00);

    // 2. Clean-All Dirty Entry M1 Launch
    /* verilator lint_off UNUSEDSIGNAL */
    wire l1d_meta_snap_t clean_cur_meta = read_l1d_meta(clean_set_q);
    /* verilator lint_on UNUSEDSIGNAL */
    wire clean_cur_is_dirty = (clean_state_q == CLEAN_SWEEP) &&
                              clean_cur_meta.valid[clean_way_q] && clean_cur_meta.dirty[clean_way_q];
    wire clean_m1_launch = !sram_m1_global_stall && !snoop_m1_launch && !snoop_s0_valid_q &&
                           !clean_m2_valid_q && clean_cur_is_dirty && (wbb_avail_count > 0);

    // 3. Store Drain M1 Launch (skip spinning if line already has active MSHR or draining WBB!)
    /* verilator lint_off UNUSEDSIGNAL */
    wire [5:0]  store_req_set  = store_drain_pa_i[11:6];
    wire [49:0] store_req_line = store_drain_pa_i[55:6];
    wire [2:0]  store_req_bank = store_drain_pa_i[5:3];
    /* verilator lint_on UNUSEDSIGNAL */
    mshr_idx_t  store_req_mshr_idx;
    wire        store_req_mshr_match = check_mshr_match(store_req_line, store_req_mshr_idx);
    wbb_idx_t   store_req_wbb_idx;
    wire        store_req_in_wbb      = check_wbb_hit(store_req_line, store_req_wbb_idx);
    wire        store_req_wbb_draining = store_req_in_wbb && wbb_q[store_req_wbb_idx].draining;
    wire        store_req_snoop_haz   = SMP_COHERENCE_EN && snoop_rsp_valid_q &&
                                        eq50_tree(snoop_rsp_addr_q, store_req_line);

    // S4-M2: Yield Tag P0 to a ready Load0 when SQ drain is not urgent (zero starvation:
    // store_drain_urgent_i asserts on sq_occ >= 8, SLF-blocked load, fence/AMO/SC/cbo.zero, or clean)
    wire load0_preempts_store = !store_drain_urgent_i && !dcache_clean_all_req_i &&
                                load0_req_valid_i && !flush_valid_i && !recover_valid_i &&
                                !(m2_l0_q.valid && m2_l0_q.is_amo);
    wire store_m1_launch = store_drain_valid_i && !load0_preempts_store &&
                           !store_m2_valid_q && !store_m2_retry_backoff_q &&
                           !sram_m1_global_stall && !snoop_m1_launch && !snoop_s0_valid_q &&
                           !clean_active && !sc_m2_valid_q && !ptw_m2_valid_q && !pf_m2_valid_q &&
                           !store_req_mshr_match && !store_req_wbb_draining && !store_req_snoop_haz;

    // 4. SC Acquire M1 Launch (SMP only)
    /* verilator lint_off UNUSEDSIGNAL */
    wire [5:0]  sc_req_set  = sc_acquire_pa_i[11:6];
    wire [49:0] sc_req_line = sc_acquire_pa_i[55:6];
    wbb_idx_t   sc_req_wbb_idx;
    mshr_idx_t  sc_req_mshr_idx;
    /* verilator lint_on UNUSEDSIGNAL */
    wire        sc_req_in_wbb     = check_wbb_hit(sc_req_line, sc_req_wbb_idx);
    wire        sc_req_mshr_match = check_mshr_match(sc_req_line, sc_req_mshr_idx);
    wire sc_m1_launch = SMP_COHERENCE_EN && sc_acquire_valid_i && sc_res_valid_i &&
                        !sc_busy_q && !sc_m2_valid_q &&
                        !sram_m1_global_stall && !snoop_m1_launch && !snoop_s0_valid_q &&
                        !snoop_rsp_valid_q && !clean_active && !store_m1_launch && !store_m2_valid_q &&
                        !ptw_m2_valid_q && !pf_m2_valid_q && !sc_req_in_wbb && !sc_req_mshr_match;

    // 5. PTW Dirty Snoop M1 Launch (serialized against m2_l0/m2_l1/pf_m2 dirty evictions & pending WBB capture!)
    /* verilator lint_off UNUSEDSIGNAL */
    wire [2:0]  unused_ptw_lo  = ptw_snoop_pa_i[2:0];
    wire [5:0]  ptw_req_set    = ptw_snoop_pa_i[11:6];
    wire [2:0]  ptw_req_bank   = ptw_snoop_pa_i[5:3];
    /* verilator lint_on UNUSEDSIGNAL */
    wire ptw_want_launch = ptw_snoop_req_valid_i && !ptw_m2_valid_q && !ptw_rsp_valid_q;
    wire ptw_m1_launch   = ptw_want_launch &&
                           !sram_m1_global_stall && !snoop_m1_launch && !snoop_s0_valid_q &&
                           !clean_active && !store_m1_launch && !store_m2_valid_q &&
                           !sc_m1_launch && !sc_m2_valid_q &&
                           !m2_l0_q.valid && !m2_l1_q.valid && !pf_m2_valid_q;

    // 6. Dual Demand Loads M1 Launch (Port 2 / AGU0 & Port 3 / AGU1)
    wire [5:0]  load0_req_set  = load0_req_pa_i[11:6];
    wire [2:0]  load0_req_bank = load0_req_pa_i[5:3];
    wire [5:0]  load1_req_set  = load1_req_pa_i[11:6];
    wire [2:0]  load1_req_bank = load1_req_pa_i[5:3];

    wire load0_misaligned = is_naturally_misaligned(load0_req_pa_i, load0_req_size_i);
    wire load1_misaligned = is_naturally_misaligned(load1_req_pa_i, load1_req_size_i);

    wire rob_dist_t rec_rob_dist = rob_dist(recover_rob_idx_i, rob_head_i);
    wire rob_dist_t l0_dist      = rob_dist(load0_req_rob_idx_i, rob_head_i);
    wire rob_dist_t l1_dist      = rob_dist(load1_req_rob_idx_i, rob_head_i);

    wire load0_squashed = flush_valid_i || (recover_valid_i && (l0_dist > rec_rob_dist));
    wire load1_squashed = flush_valid_i || (recover_valid_i && (l1_dist > rec_rob_dist));

    // Store M2 bank/set exclusion (registered -> zero tag-compare timing dependency!)
    // cbo.zero writes all 8 banks in parallel, so treat it as conflicting with every bank.
    wire [2:0] store_m2_bank = store_m2_pa_q[5:3];
    wire [5:0] store_m2_set  = store_m2_pa_q[11:6];
    wire load0_collides_with_store = store_m2_valid_q && (store_m2_is_cbo_zero_q || (load0_req_bank == store_m2_bank));
    wire load1_collides_with_store = store_m2_valid_q && (store_m2_is_cbo_zero_q || (load1_req_bank == store_m2_bank));
    wire load0_store_m2_haz = store_m2_valid_q && (store_m2_is_cbo_zero_q || (load0_req_bank == store_m2_bank) || (load0_req_set == store_m2_set));
    wire load1_store_m2_haz = store_m2_valid_q && (store_m2_is_cbo_zero_q || (load1_req_bank == store_m2_bank) || (load1_req_set == store_m2_set));
    wire load1_store_m1_haz = store_m1_launch  && (store_drain_is_cbo_zero_i || (load1_req_bank == store_req_bank) || (load1_req_set == store_req_set));

    // Dual-load bank conflict & dynamic ROB age arbitration
    wire dual_load_active    = load0_req_valid_i && load1_req_valid_i && !load0_misaligned && !load1_misaligned;
    wire same_bank_loads     = dual_load_active && (load0_req_bank == load1_req_bank);
    wire same_dw_loads       = same_bank_loads && (load0_req_pa_i[55:3] == load1_req_pa_i[55:3]);
    wire bank_conflict_loads = same_bank_loads && !same_dw_loads;

    logic l0_wins_bank;
    always_comb begin
        if (p3_bank_stall_q) l0_wins_bank = (l0_dist <  l1_dist);
        else                 l0_wins_bank = (l0_dist <= l1_dist);
    end

    wire load0_amo_snoop_stall = SMP_COHERENCE_EN && load0_req_is_amo_i &&
                                 (snoop_req_valid_i || snoop_s0_valid_q || snoop_rsp_valid_q);
    wire tag_p0_busy_bg = snoop_m1_launch || clean_m1_launch || store_m1_launch || sc_m1_launch || ptw_want_launch;

    wire load0_m1_launch = load0_req_valid_i && !load0_squashed && !load0_misaligned &&
                           !sram_m1_global_stall && !snoop_s0_valid_q && !clean_active &&
                           !tag_p0_busy_bg && !sc_m2_valid_q && !load0_store_m2_haz &&
                           !load0_amo_snoop_stall && !(m2_l0_q.valid && m2_l0_q.is_amo) &&
                           !(bank_conflict_loads && !l0_wins_bank);

    wire load1_m1_launch = load1_req_valid_i && !load1_squashed && !load1_misaligned &&
                           !sram_m1_global_stall && !snoop_m1_launch && !snoop_s0_valid_q &&
                           !clean_active && !sc_m1_launch && !sc_m2_valid_q &&
                           !load1_store_m1_haz && !load1_store_m2_haz &&
                           !ptw_want_launch &&
                           !(load0_m1_launch && load0_req_is_amo_i) &&
                           !(bank_conflict_loads && l0_wins_bank);

    assign load0_req_ready_o = load0_m1_launch;
    assign load1_req_ready_o = load1_m1_launch;

    // 7. Lowest-Priority Coherence-Safe L1D Prefetch M1 Launch (idle Tag P0 only, >= 2 free MSHRs)
    wire        pf_q_head_valid = ENABLE_PREFETCH && pf_q_valid_q[pf_q_head_q];
    wire [49:0] pf_q_head_line  = pf_q_line_q[pf_q_head_q];
    /* verilator lint_off UNUSEDSIGNAL */
    mshr_idx_t  pf_q_head_mshr_idx;
    wbb_idx_t   pf_q_head_wbb_idx;
    /* verilator lint_on UNUSEDSIGNAL */
    wire        pf_q_head_in_mshr = check_mshr_match(pf_q_head_line, pf_q_head_mshr_idx);
    wire        pf_q_head_in_wbb  = check_wbb_hit(pf_q_head_line, pf_q_head_wbb_idx);
    wire        pf_q_head_dram    = is_dram_pa({pf_q_head_line, 6'd0}, DRAM_SIZE);
    wire        pf_q_drop_head    = pf_q_head_valid && (!pf_q_head_dram || pf_q_head_in_mshr || pf_q_head_in_wbb);
    wire        pf_m1_launch      = pf_q_head_valid && pf_q_head_dram && !pmp_any_sub4k_i &&
                                    !pf_q_head_in_mshr && !pf_q_head_in_wbb &&
                                    (mshr_free_count >= 3'd2) && (wbb_avail_count > 0) &&
                                    !sram_m1_global_stall && !snoop_m1_launch && !snoop_s0_valid_q &&
                                    !snoop_req_valid_i && !snoop_rsp_valid_q &&
                                    !clean_active && !dcache_clean_all_req_i && !flush_valid_i &&
                                    !cbo_req_valid_i && (cbo_state_q == CBO_IDLE) &&
                                    !amo_line_lock_q &&
                                    !store_m1_launch && !store_m2_valid_q &&
                                    !sc_m1_launch && !sc_m2_valid_q &&
                                    !ptw_want_launch && !ptw_m2_valid_q &&
                                    !load0_m1_launch && !load1_m1_launch && !m2_l0_q.valid && !m2_l1_q.valid &&
                                    !pf_m2_valid_q;
    wire        pf_q_pop          = pf_m1_launch || pf_q_drop_head;

    // =========================================================================
    // Stage M2 Evaluations (Consuming 1-Cycle Sync Tag & Data SRAM rdata_o)
    // =========================================================================

    // Unpack 4-way tags from mirrored sync Tag SRAMs (packed vectors -> zero Yosys $mem!)
    logic [3:0][43:0] tag_p0_w, tag_p1_w;
    always_comb begin
        for (int w = 0; w < 4; w++) begin
            tag_p0_w[w] = tag_p0_rdata[w*44 +: 44];
            tag_p1_w[w] = tag_p1_rdata[w*44 +: 44];
        end
    end

    // Shared P0 Tag Comparator & Metadata Lookup (all 5 P0 users: Snoop, Store, SC,
    // PTW, Load0 are 100% mutually exclusive in M2 -> 1 single 4-way 44b comparator
    // and 1 single 64:1 meta mux instead of 5 copies; fanout on tag_p0_rdata = 1!)
    wire [5:0]  snoop_s0_set = snoop_s0_addr_q[5:0];
    wire [43:0] snoop_s0_tag = snoop_s0_addr_q[49:6];
    wire [5:0]  ptw_m2_set   = ptw_m2_pa_q[11:6];
    wire [43:0] ptw_m2_tag   = ptw_m2_pa_q[55:12];
    wire [49:0] ptw_m2_line  = ptw_m2_pa_q[55:6];
    wire [2:0]  ptw_m2_bank  = ptw_m2_pa_q[5:3];
    wire [43:0] store_m2_tag = store_m2_pa_q[55:12];
    wire [49:0] store_m2_line = store_m2_pa_q[55:6];
    wire [5:0]  sc_m2_set    = sc_m2_pa_q[11:6];
    wire [43:0] sc_m2_tag    = sc_m2_pa_q[55:12];
    wire [49:0] sc_m2_line   = sc_m2_pa_q[55:6];
    wire [2:0]  sc_m2_bank   = sc_m2_pa_q[5:3];
    wire [5:0]  m2_l0_set    = m2_l0_q.pa[11:6];
    wire [43:0] m2_l0_tag    = m2_l0_q.pa[55:12];
    wire [49:0] m2_l0_line   = m2_l0_q.pa[55:6];
    wire [2:0]  m2_l0_bank   = m2_l0_q.pa[5:3];

    wire [5:0]  pf_m2_set    = pf_m2_line_q[5:0];
    wire [43:0] pf_m2_tag    = pf_m2_line_q[49:6];

    wire [5:0]  p0_m2_set = snoop_s0_valid_q ? snoop_s0_set :
                            store_m2_valid_q ? store_m2_set :
                            sc_m2_valid_q    ? sc_m2_set    :
                            ptw_m2_valid_q   ? ptw_m2_set   :
                            pf_m2_valid_q    ? pf_m2_set    : m2_l0_set;
    wire [43:0] p0_m2_tag = snoop_s0_valid_q ? snoop_s0_tag :
                            store_m2_valid_q ? store_m2_tag :
                            sc_m2_valid_q    ? sc_m2_tag    :
                            ptw_m2_valid_q   ? ptw_m2_tag   :
                            pf_m2_valid_q    ? pf_m2_tag    : m2_l0_tag;
    wire l1d_meta_snap_t p0_m2_meta = read_l1d_meta(p0_m2_set);

    logic [3:0] p0_match_oh, p0_em_oh, p0_s_oh;
    always_comb begin
        for (int w = 0; w < 4; w++) begin
            logic eq_w;
            eq_w = p0_m2_meta.valid[w] && eq44_tree(tag_p0_w[w], p0_m2_tag);
            p0_match_oh[w] = eq_w;
            p0_em_oh[w]    = eq_w && (!SMP_COHERENCE_EN || p0_m2_meta.coh[w][1]);
            p0_s_oh[w]     = eq_w && SMP_COHERENCE_EN && (p0_m2_meta.coh[w] == 2'd1);
        end
    end
    wire [1:0] p0_hit_way       = oh4_to_idx(p0_match_oh);
    wire       p0_any_hit       = |p0_match_oh;
    wire       p0_em_any        = |p0_em_oh;
    wire       p0_s_any         = |p0_s_oh;
    wire [3:0] p0_res_ways      = reserved_ways_for_set(p0_m2_set);
    logic [1:0] p0_victim_way;
    logic       p0_found_invalid;
    assign {p0_found_invalid, p0_victim_way} =
        select_victim_way_meta(p0_m2_meta.valid, p0_m2_meta.lru, p0_res_ways);
    wire       p0_victim_is_dirty = p0_m2_meta.valid[p0_victim_way] && p0_m2_meta.dirty[p0_victim_way];
    wire [1:0] p0_vic_mux_way     = clean_m2_valid_q ? clean_m2_way_q : p0_victim_way;
    wire [43:0] p0_vic_tag        = select_tag44_way(tag_p0_rdata, p0_vic_mux_way);

    // --- 2a. External Snoop Evaluation (S0 -> S1) ---
    wire [3:0]  snoop_match_oh  = p0_match_oh;
    wire        snoop_cache_hit = snoop_s0_valid_q && (|p0_match_oh);
    wbb_idx_t   snoop_wbb_idx;
    wire        snoop_wbb_hit   = snoop_s0_valid_q && check_wbb_hit(snoop_s0_addr_q, snoop_wbb_idx);
    /* verilator lint_off UNUSEDSIGNAL */
    mshr_idx_t  snoop_mshr_match_idx;
    /* verilator lint_on UNUSEDSIGNAL */
    wire        snoop_mshr_hit  = snoop_s0_valid_q && check_mshr_match(snoop_s0_addr_q, snoop_mshr_match_idx);

    wire snoop_cache_dirty  = |(p0_match_oh & p0_m2_meta.dirty);
    wire snoop_is_dirty     = (snoop_cache_hit && snoop_cache_dirty) || (snoop_wbb_hit && wbb_q[snoop_wbb_idx].dirty);
    wire snoop_s0_has_data  = snoop_s0_valid_q && snoop_is_dirty && snoop_s0_do_read;
    wire snoop_s0_was_dirty = snoop_s0_valid_q && snoop_is_dirty;

    // Shared 512b line readout mux across all 8 banks (snoop, clean, WBB victim, and
    // Beat-1 upgrade are mutually exclusive -> 1 single 4:1 512b mux instead of 4!)
    logic [3:0]   line512_rd_way_oh;
    logic [511:0] shared_rd_line512;
    always_comb begin
        if (wbb_vic_capt_q)        line512_rd_way_oh = way_oh4(wbb_vic_way_q);
        else if (refill_busy_q)    line512_rd_way_oh = way_oh4(mshr_q[refill_tag_q].upgrade_way);
        else if (clean_m2_valid_q) line512_rd_way_oh = way_oh4(clean_m2_way_q);
        else                       line512_rd_way_oh = snoop_match_oh;

        shared_rd_line512[63:0]    = select_way64_oh(bank_rdata[0], line512_rd_way_oh);
        shared_rd_line512[127:64]  = select_way64_oh(bank_rdata[1], line512_rd_way_oh);
        shared_rd_line512[191:128] = select_way64_oh(bank_rdata[2], line512_rd_way_oh);
        shared_rd_line512[255:192] = select_way64_oh(bank_rdata[3], line512_rd_way_oh);
        shared_rd_line512[319:256] = select_way64_oh(bank_rdata[4], line512_rd_way_oh);
        shared_rd_line512[383:320] = select_way64_oh(bank_rdata[5], line512_rd_way_oh);
        shared_rd_line512[447:384] = select_way64_oh(bank_rdata[6], line512_rd_way_oh);
        shared_rd_line512[511:448] = select_way64_oh(bank_rdata[7], line512_rd_way_oh);
    end

    wire [511:0] snoop_cache_line = shared_rd_line512;
    wire [511:0] snoop_s0_data    = (snoop_cache_hit && snoop_s0_has_data) ? snoop_cache_line :
                                    ((snoop_wbb_hit  && snoop_s0_has_data) ? wbb_q[snoop_wbb_idx].data : 512'd0);

    assign snoop_rsp_valid_o     = snoop_rsp_valid_q;
    assign snoop_rsp_was_dirty_o = snoop_rsp_was_dirty_q;
    assign snoop_rsp_has_data_o  = snoop_rsp_has_data_q;
    assign snoop_rsp_data_o      = snoop_rsp_data_q;
    assign snoop_rsp_ack_only_o  = snoop_rsp_valid_q && !snoop_rsp_has_data_q;

    assign snoop_s0_valid_o      = snoop_s0_valid_q;
    assign snoop_s0_addr_o       = snoop_s0_addr_q;
    assign snoop_s0_do_inv_o     = snoop_s0_valid_q && snoop_s0_do_inv;

    assign event_snoop_query_o   = snoop_s0_valid_q;
    assign event_snoop_hit_o     = snoop_s0_valid_q && (snoop_cache_hit || snoop_wbb_hit || snoop_mshr_hit);

    // --- 2b. Clean-All M2 Dirty Evict Capture ---
    wire [511:0] clean_m2_line = shared_rd_line512;

    // --- 2c. WBB Victim Capture (1 cycle after wbb_vic_rd_launch) ---
    wire [511:0] wbb_vic_line  = shared_rd_line512;

    // --- 2d. Beat-1 COH_UPGRADE Line Capture ---
    wire [511:0] upg_beat1_line = shared_rd_line512;

    // --- 2e. PTW Dirty Snoop M2 Evaluation ---
    wire [3:0]  ptw_dirty_hit_oh    = p0_match_oh & p0_m2_meta.dirty;
    wire        ptw_cache_dirty_hit = ptw_m2_valid_q && (|ptw_dirty_hit_oh);
    wbb_idx_t   ptw_wbb_idx;
    wire        ptw_in_wbb          = check_wbb_hit(ptw_m2_line, ptw_wbb_idx);
    wire        ptw_wbb_dirty_hit   = ptw_m2_valid_q && !ptw_cache_dirty_hit && ptw_in_wbb &&
                                      wbb_q[ptw_wbb_idx].dirty && !(SMP_COHERENCE_EN && wbb_q[ptw_wbb_idx].draining);
    wire [63:0] ptw_cache_dw        = select_way64_oh(bank_rdata[ptw_m2_bank], ptw_dirty_hit_oh);
    wire [63:0] ptw_wbb_dw          = extract_word_from_line(wbb_q[ptw_wbb_idx].data, ptw_m2_pa_q[5:0]);
    wire        ptw_m2_dirty_hit    = ptw_cache_dirty_hit || ptw_wbb_dirty_hit;
    wire [63:0] ptw_m2_data         = ptw_cache_dirty_hit ? ptw_cache_dw :
                                      (ptw_wbb_dirty_hit  ? ptw_wbb_dw   : 64'd0);

    assign ptw_snoop_rsp_valid_o = ptw_rsp_valid_q;
    assign ptw_snoop_dirty_hit_o = ptw_rsp_dirty_hit_q;
    assign ptw_snoop_data_o      = ptw_rsp_data_q;

    // --- 2f. Store Drain M2 Evaluation (1-cycle masked Data Bank write on hit!) ---
    wire       store_m2_writable      = p0_em_any;
    wire       store_m2_needs_upgrade = p0_s_any;

    wbb_idx_t  store_m2_wbb_idx;
    wire       store_m2_in_wbb        = check_wbb_hit(store_m2_line, store_m2_wbb_idx);
    wire       store_m2_wbb_draining  = store_m2_in_wbb && wbb_q[store_m2_wbb_idx].draining;
    wire       store_m2_wbb_hit       = store_m2_in_wbb && !store_m2_wbb_draining;
    mshr_idx_t store_m2_mshr_idx;
    wire       store_m2_mshr_match    = check_mshr_match(store_m2_line, store_m2_mshr_idx);

    wire store_m2_can_alloc_miss  = (mshr_free_count > 0) && (p0_res_ways != 4'b1111) &&
                                    !store_m2_in_wbb && (!p0_victim_is_dirty || (wbb_avail_count > 0));
    wire store_m2_snoop_haz       = SMP_COHERENCE_EN && snoop_rsp_valid_q &&
                                    eq50_tree(snoop_rsp_addr_q, store_m2_line);
    wire store_m2_wr_elig         = store_m2_valid_q && !store_m2_snoop_haz &&
                                    !(store_m2_wbb_hit && wbb_data_pend_q[store_m2_wbb_idx]);

    // Pre-computed pure-flop miss/upgrade eligibilities (1 single gate after p0_any_hit!)
    wire store_m2_miss_base   = store_m2_wr_elig && !store_m2_wbb_hit && !store_m2_mshr_match;
    wire store_m2_miss_elig   = store_m2_miss_base && store_m2_can_alloc_miss;
    wire store_m2_upg_elig    = store_m2_miss_base && (mshr_free_count > 0);

    wire store_m2_wr_fire     = store_m2_wr_elig && store_m2_writable;
    wire store_m2_wbb_fire    = store_m2_wr_elig && !store_m2_writable && store_m2_wbb_hit;
    wire store_m2_join_mshr   = store_m2_wr_elig && !store_m2_writable && !store_m2_wbb_hit && store_m2_mshr_match;
    wire store_m2_alloc_upg   = store_m2_upg_elig  && store_m2_needs_upgrade;
    wire store_m2_alloc_miss  = store_m2_miss_elig && !p0_any_hit;
    wire store_m2_can_drain   = store_m2_wr_fire || store_m2_wbb_fire || store_m2_join_mshr ||
                                store_m2_alloc_upg || store_m2_alloc_miss;
    wire store_m2_need_retry  = store_m2_valid_q && !store_m2_can_drain;

    assign store_drain_ready_o = store_m2_can_drain || (store_drain_valid_i && store_req_mshr_match);
    assign store_drain_done_o  = store_m2_wr_fire || store_m2_wbb_fire;

    // --- 2g. SC Acquire M2 Evaluation (SMP only) ---
    wire       sc_m2_writable      = p0_em_any;
    wire       sc_m2_needs_upgrade = p0_s_any;
    /* verilator lint_off UNUSEDSIGNAL */
    wbb_idx_t  sc_m2_wbb_idx;
    mshr_idx_t sc_m2_mshr_idx;
    /* verilator lint_on UNUSEDSIGNAL */
    wire       sc_m2_in_wbb        = check_wbb_hit(sc_m2_line, sc_m2_wbb_idx);
    wire       sc_m2_mshr_match    = check_mshr_match(sc_m2_line, sc_m2_mshr_idx);
    wire sc_m2_can_alloc_miss  = (mshr_free_count > 0) && (p0_res_ways != 4'b1111) &&
                                 (!p0_victim_is_dirty || (wbb_avail_count > 0));
    wire sc_m2_live            = SMP_COHERENCE_EN && sc_m2_valid_q && sc_acquire_valid_i && sc_res_valid_i &&
                                 !snoop_req_valid_i && !snoop_s0_valid_q && !snoop_rsp_valid_q &&
                                 !sc_m2_in_wbb && !sc_m2_mshr_match;

    wire sc_alloc_miss_elig = sc_m2_live && sc_m2_can_alloc_miss;
    wire sc_alloc_upg_elig  = sc_m2_live && (mshr_free_count > 0);
    wire sc_case_a_fire     = sc_m2_live && sc_m2_writable;
    wire sc_alloc_upg       = sc_alloc_upg_elig  && sc_m2_needs_upgrade;
    wire sc_alloc_miss      = sc_alloc_miss_elig && !p0_any_hit;
    wire sc_alloc_fire      = sc_alloc_upg || sc_alloc_miss;

    assign sc_acquire_accepted_o = sc_alloc_fire;
    assign sc_acquire_done_o     = sc_case_a_fire || sc_beat1_finish;
    assign sc_acquire_ok_o       = sc_case_a_fire || sc_beat1_win;

    // --- 2h. Demand Load 0 M2 Evaluation (Parallel 4-Way Format + Shared P0 Compare!) ---
    wire m2_l0_squashed = flush_valid_i || load0_m2_kill_i ||
                          (recover_valid_i && (rob_dist(m2_l0_q.rob_idx, rob_head_i) > rec_rob_dist));
    wire m2_l0_valid_eff = m2_l0_q.valid && !m2_l0_squashed;

    // [P0-2] M2 Snoop-Collision Guard (incoming S0 snoop or active snoop_s0 invalidation)
    wire m2_l0_snoop_killed = m2_l0_valid_eff && !m2_l0_q.is_amo && (
        (snoop_req_valid_i && snoop_req_do_inv && eq50_tree(snoop_req_addr_i, m2_l0_line)) ||
        (snoop_s0_valid_q  && snoop_s0_do_inv  && eq50_tree(snoop_s0_addr_q,  m2_l0_line))
    );

    wire [3:0] m2_l0_match_oh       = p0_match_oh;
    wire       m2_l0_cache_hit      = (SMP_COHERENCE_EN && m2_l0_q.is_amo) ? p0_em_any : p0_any_hit;

    wbb_idx_t  m2_l0_wbb_idx;
    wire       m2_l0_in_wbb         = check_wbb_hit(m2_l0_line, m2_l0_wbb_idx);
    wire       m2_l0_wbb_draining   = SMP_COHERENCE_EN && m2_l0_in_wbb && wbb_q[m2_l0_wbb_idx].draining;
    wire       m2_l0_wbb_pend       = m2_l0_in_wbb && wbb_data_pend_q[m2_l0_wbb_idx];
    wire       m2_l0_wbb_hit        = m2_l0_in_wbb && !m2_l0_wbb_draining && !m2_l0_wbb_pend &&
                                      !(SMP_COHERENCE_EN && m2_l0_q.is_amo);
    mshr_idx_t m2_l0_mshr_idx;
    wire       m2_l0_mshr_match     = check_mshr_match(m2_l0_line, m2_l0_mshr_idx);

    wire m2_l0_can_alloc_miss  = (mshr_free_count > 0) && (p0_res_ways != 4'b1111) && !m2_l0_in_wbb &&
                                 (!p0_victim_is_dirty || (wbb_avail_count > 0));
    wire m2_l0_snoop_rsp_haz   = SMP_COHERENCE_EN && snoop_rsp_valid_q &&
                                 eq50_tree(snoop_rsp_addr_q, m2_l0_line);
    wire m2_l0_miss_blocked    = snoop_m1_launch || wbb_vic_rd_launch || m2_l0_snoop_rsp_haz ||
                                 m2_l0_wbb_draining || m2_l0_wbb_pend ||
                                 (SMP_COHERENCE_EN && m2_l0_q.is_amo && m2_l0_in_wbb) ||
                                 (m2_l0_mshr_match && SMP_COHERENCE_EN && m2_l0_q.is_amo);

    wire m2_l0_hit_ok          = m2_l0_valid_eff && !m2_l0_snoop_killed && !m2_l0_snoop_rsp_haz &&
                                 (m2_l0_cache_hit || m2_l0_wbb_hit);
    wire m2_l0_is_miss_raw     = m2_l0_valid_eff && !m2_l0_snoop_killed && !m2_l0_hit_ok;

    // Pre-computed pure-flop miss/upgrade eligibilities & MSHR target slot (1-2 gates after p0_any_hit!)
    wire m2_l0_miss_base       = m2_l0_valid_eff && !m2_l0_snoop_killed && !m2_l0_snoop_rsp_haz &&
                                 !m2_l0_wbb_hit && !m2_l0_miss_blocked;
    wire m2_l0_alloc_new_elig  = m2_l0_miss_base && !m2_l0_mshr_match && m2_l0_can_alloc_miss;
    wire m2_l0_alloc_upg_elig  = m2_l0_miss_base && !m2_l0_mshr_match && (mshr_free_count > 0) &&
                                 SMP_COHERENCE_EN && m2_l0_q.is_amo;
    wire mshr_idx_t m2_l0_target_slot = m2_l0_mshr_match ? m2_l0_mshr_idx : mshr_free_slot;
    wire m2_l0_commit_miss_elig = m2_l0_alloc_new_elig || (m2_l0_miss_base && m2_l0_mshr_match);
    wire m2_l0_commit_upg_elig  = m2_l0_alloc_upg_elig ||
                                  (m2_l0_miss_base && m2_l0_mshr_match && SMP_COHERENCE_EN && m2_l0_q.is_amo);

    wire m2_l0_join_mshr       = m2_l0_miss_base && m2_l0_mshr_match && !m2_l0_cache_hit;
    wire m2_l0_alloc_upg       = m2_l0_alloc_upg_elig && p0_s_any;
    wire m2_l0_alloc_new       = m2_l0_alloc_new_elig && !p0_any_hit;
    wire m2_l0_miss_commit     = (m2_l0_commit_miss_elig && !p0_any_hit) || (m2_l0_commit_upg_elig && p0_s_any);
    wire m2_l0_retry           = m2_l0_is_miss_raw && !m2_l0_miss_commit;

    // Parallel 4-way formatting BEFORE 4:1 way select (cuts format_load_result off SRAM launch path!)
    logic [255:0]     m2_l0_bank_raw;
    logic [3:0][63:0] m2_l0_fmt_way;
    logic [63:0]      m2_l0_fmt_cache, m2_l0_fmt_wbb;
    always_comb begin
        m2_l0_bank_raw = bank_rdata[m2_l0_bank];
        for (int w = 0; w < 4; w++) begin
            m2_l0_fmt_way[w] = format_load_result_func(
                m2_l0_bank_raw[w*64 +: 64], m2_l0_q.pa[2:0], m2_l0_q.size, m2_l0_q.sign_ext
            );
        end
        m2_l0_fmt_cache = ({64{m2_l0_match_oh[0]}} & m2_l0_fmt_way[0]) |
                          ({64{m2_l0_match_oh[1]}} & m2_l0_fmt_way[1]) |
                          ({64{m2_l0_match_oh[2]}} & m2_l0_fmt_way[2]) |
                          ({64{m2_l0_match_oh[3]}} & m2_l0_fmt_way[3]);
        m2_l0_fmt_wbb   = format_load_result_func(
            extract_word_from_line(wbb_q[m2_l0_wbb_idx].data, m2_l0_q.pa[5:0]),
            m2_l0_q.pa[2:0], m2_l0_q.size, m2_l0_q.sign_ext
        );
    end

    assign load0_rsp_valid_o        = m2_l0_valid_eff;
    assign load0_rsp_lq_idx_o       = m2_l0_q.lq_idx;
    assign load0_rsp_hit_o          = m2_l0_hit_ok;
    assign load0_rsp_data_o         = m2_l0_wbb_hit ? m2_l0_fmt_wbb : m2_l0_fmt_cache;
    assign load0_rsp_mshr_id_o      = m2_l0_mshr_match ? m2_l0_mshr_idx : mshr_free_slot;
    assign load0_rsp_is_amo_o       = m2_l0_valid_eff && m2_l0_q.is_amo;
    assign load0_rsp_snoop_killed_o = m2_l0_snoop_killed;
    assign load0_rsp_retry_o        = m2_l0_retry;

    // --- 2i. Demand Load 1 M2 Evaluation (Parallel 4-Way Format + Tag Compare!) ---
    wire [5:0]  m2_l1_set  = m2_l1_q.pa[11:6];
    wire [43:0] m2_l1_tag  = m2_l1_q.pa[55:12];
    wire [49:0] m2_l1_line = m2_l1_q.pa[55:6];
    wire [2:0]  m2_l1_bank = m2_l1_q.pa[5:3];

    wire m2_l1_squashed  = flush_valid_i || load1_m2_kill_i ||
                           (recover_valid_i && (rob_dist(m2_l1_q.rob_idx, rob_head_i) > rec_rob_dist));
    wire m2_l1_valid_eff = m2_l1_q.valid && !m2_l1_squashed;

    // [P0-2] M2 Snoop-Collision Guard
    wire m2_l1_snoop_killed = m2_l1_valid_eff && (
        (snoop_req_valid_i && snoop_req_do_inv && eq50_tree(snoop_req_addr_i, m2_l1_line)) ||
        (snoop_s0_valid_q  && snoop_s0_do_inv  && eq50_tree(snoop_s0_addr_q,  m2_l1_line))
    );

    /* verilator lint_off UNUSEDSIGNAL */
    wire l1d_meta_snap_t m2_l1_meta = read_l1d_meta(m2_l1_set);
    /* verilator lint_on UNUSEDSIGNAL */
    logic [3:0] m2_l1_match_oh;
    always_comb begin
        for (int w = 0; w < 4; w++) begin
            m2_l1_match_oh[w] = m2_l1_meta.valid[w] && eq44_tree(tag_p1_w[w], m2_l1_tag);
        end
    end
    wire       m2_l1_cache_hit = |m2_l1_match_oh;
    wire [1:0] m2_l1_hit_way   = oh4_to_idx(m2_l1_match_oh);

    wbb_idx_t  m2_l1_wbb_idx;
    wire       m2_l1_in_wbb       = check_wbb_hit(m2_l1_line, m2_l1_wbb_idx);
    wire       m2_l1_wbb_draining = SMP_COHERENCE_EN && m2_l1_in_wbb && wbb_q[m2_l1_wbb_idx].draining;
    wire       m2_l1_wbb_pend     = m2_l1_in_wbb && wbb_data_pend_q[m2_l1_wbb_idx];
    wire       m2_l1_wbb_hit      = m2_l1_in_wbb && !m2_l1_wbb_draining && !m2_l1_wbb_pend;
    mshr_idx_t m2_l1_mshr_idx;
    wire       m2_l1_mshr_match   = check_mshr_match(m2_l1_line, m2_l1_mshr_idx);

    wire [3:0] m2_l1_res_ways     = reserved_ways_for_set(m2_l1_set);
    logic [1:0] m2_l1_victim_way;
    logic       m2_l1_found_invalid;
    assign {m2_l1_found_invalid, m2_l1_victim_way} =
        select_victim_way_meta(m2_l1_meta.valid, m2_l1_meta.lru, m2_l1_res_ways);
    wire m2_l1_victim_is_dirty = m2_l1_meta.valid[m2_l1_victim_way] && m2_l1_meta.dirty[m2_l1_victim_way];
    wire m2_l1_can_alloc_mshr  = (mshr_free_count > 0) && (m2_l1_res_ways != 4'b1111) && !m2_l1_in_wbb &&
                                 (!m2_l1_victim_is_dirty || (wbb_avail_count > 0));
    wire m2_l1_snoop_rsp_haz   = SMP_COHERENCE_EN && snoop_rsp_valid_q &&
                                 eq50_tree(snoop_rsp_addr_q, m2_l1_line);

    // At most 1 MSHR/WBB allocation per cycle (Store > Load0/Prefetch > Load1); if collided, Load1 retries cleanly next cycle!
    // Use registered m2_l0_valid_eff, pf_m2_valid_q, and store_m2_valid_q (0 Tag-P0 -> Tag-P1 cross-coupling!)
    wire m2_l1_miss_blocked = snoop_m1_launch || wbb_vic_rd_launch || store_m2_valid_q ||
                              m2_l1_snoop_rsp_haz || m2_l1_wbb_draining || m2_l1_wbb_pend ||
                              m2_l0_valid_eff || pf_m2_valid_q;

    wire m2_l1_hit_ok      = m2_l1_valid_eff && !m2_l1_snoop_killed && !m2_l1_snoop_rsp_haz &&
                             !(store_m2_valid_q && m2_l1_wbb_hit && (m2_l1_wbb_idx == store_m2_wbb_idx)) &&
                             (m2_l1_cache_hit || m2_l1_wbb_hit);
    wire m2_l1_is_miss_raw = m2_l1_valid_eff && !m2_l1_snoop_killed && !m2_l1_hit_ok;
    wire m2_l1_miss_base   = m2_l1_valid_eff && !m2_l1_snoop_killed && !m2_l1_snoop_rsp_haz &&
                             !m2_l1_wbb_hit && !m2_l1_miss_blocked;
    wire mshr_idx_t m2_l1_target_slot = m2_l1_mshr_match ? m2_l1_mshr_idx : mshr_free_slot;
    wire m2_l1_join_mshr   = m2_l1_is_miss_raw && !m2_l1_miss_blocked && m2_l1_mshr_match;
    wire m2_l1_alloc_new   = m2_l1_is_miss_raw && !m2_l1_miss_blocked && !m2_l1_mshr_match && m2_l1_can_alloc_mshr;
    wire m2_l1_miss_commit = m2_l1_join_mshr || m2_l1_alloc_new;
    wire m2_l1_retry       = m2_l1_is_miss_raw && !m2_l1_miss_commit;

    logic [255:0]     m2_l1_bank_raw;
    logic [3:0][63:0] m2_l1_fmt_way;
    logic [63:0]      m2_l1_fmt_cache, m2_l1_fmt_wbb;
    always_comb begin
        m2_l1_bank_raw = bank_rdata[m2_l1_bank];
        for (int w = 0; w < 4; w++) begin
            m2_l1_fmt_way[w] = format_load_result_func(
                m2_l1_bank_raw[w*64 +: 64], m2_l1_q.pa[2:0], m2_l1_q.size, m2_l1_q.sign_ext
            );
        end
        m2_l1_fmt_cache = ({64{m2_l1_match_oh[0]}} & m2_l1_fmt_way[0]) |
                          ({64{m2_l1_match_oh[1]}} & m2_l1_fmt_way[1]) |
                          ({64{m2_l1_match_oh[2]}} & m2_l1_fmt_way[2]) |
                          ({64{m2_l1_match_oh[3]}} & m2_l1_fmt_way[3]);
        m2_l1_fmt_wbb   = format_load_result_func(
            extract_word_from_line(wbb_q[m2_l1_wbb_idx].data, m2_l1_q.pa[5:0]),
            m2_l1_q.pa[2:0], m2_l1_q.size, m2_l1_q.sign_ext
        );
    end

    assign load1_rsp_valid_o        = m2_l1_valid_eff;
    assign load1_rsp_lq_idx_o       = m2_l1_q.lq_idx;
    assign load1_rsp_hit_o          = m2_l1_hit_ok;
    assign load1_rsp_data_o         = m2_l1_wbb_hit ? m2_l1_fmt_wbb : m2_l1_fmt_cache;
    assign load1_rsp_mshr_id_o      = m2_l1_mshr_match ? m2_l1_mshr_idx : mshr_free_slot;
    assign load1_rsp_snoop_killed_o = m2_l1_snoop_killed;
    assign load1_rsp_retry_o        = m2_l1_retry;

    // =========================================================================
    // Synchronous SRAM Port Muxes (1R1W Tag P0/P1 & 8x 1R1W Byte-Masked Banks)
    // =========================================================================
    always_comb begin
        // Tag SRAM Write (Refill Beat 1 full-line install only)
        tag_wen   = refill_busy_q && !beat1_reissue && !(SMP_COHERENCE_EN && !refill_has_data_q);
        tag_waddr = beat1_set_i;
        tag_wmask = way_oh4(mshr_q[refill_tag_q].victim_way);
        tag_wdata = {4{mshr_q[refill_tag_q].line_addr[49:6]}};

        // Tag SRAM P0 Read (strict priority: Snoop > Clean > Store > SC > PTW > Load0 > Prefetch)
        tag_p0_ren   = 1'b0;
        tag_p0_raddr = 6'd0;
        if (snoop_m1_launch) begin
            tag_p0_ren   = 1'b1;
            tag_p0_raddr = eff_snoop_addr[5:0];
        end else if (clean_m1_launch) begin
            tag_p0_ren   = 1'b1;
            tag_p0_raddr = clean_set_q;
        end else if (store_m1_launch) begin
            tag_p0_ren   = 1'b1;
            tag_p0_raddr = store_req_set;
        end else if (sc_m1_launch) begin
            tag_p0_ren   = 1'b1;
            tag_p0_raddr = sc_req_set;
        end else if (ptw_m1_launch) begin
            tag_p0_ren   = 1'b1;
            tag_p0_raddr = ptw_req_set;
        end else if (load0_m1_launch) begin
            tag_p0_ren   = 1'b1;
            tag_p0_raddr = load0_req_set;
        end else if (pf_m1_launch) begin
            tag_p0_ren   = 1'b1;
            tag_p0_raddr = pf_q_head_line[5:0];
        end

        // Tag SRAM P1 Read (dedicated Load1)
        tag_p1_ren   = load1_m1_launch;
        tag_p1_raddr = load1_req_set;
    end

    // Data Bank 0..7 Read & Write Port Arbitration
    wire [5:0]  b0_wr_set     = mshr_q[beat0_m_idx].line_addr[5:0];
    wire [3:0]  b0_wr_woh     = way_oh4(mshr_q[beat0_m_idx].victim_way);
    wire        b0_wr_en      = (beat0_fifo_fire || beat0_bypass_fire) && (!SMP_COHERENCE_EN || beat0_has_data);

    wire [3:0]  b1_wr_woh     = way_oh4(mshr_q[refill_tag_q].victim_way);
    wire [3:0]  b1_upg_woh    = way_oh4(mshr_q[refill_tag_q].upgrade_way);
    wire        b1_line_wr_en = refill_busy_q && !beat1_reissue && !(SMP_COHERENCE_EN && !refill_has_data_q);
    wire        b1_sc_upg_wr  = refill_busy_q && !beat1_reissue && SMP_COHERENCE_EN && !refill_has_data_q && sc_beat1_win;
    wire        b1_sc_lo_wr   = b1_line_wr_en && SMP_COHERENCE_EN && sc_beat1_win && !sc_pend_pa_q[5];

    // Decoupled Store/SC Data Bank Write Controls: waddr & wdata depend ONLY on
    // registered flops (0 Tag-SRAM arc!); wen & wmask use 2-level direct p0_em_oh!
    wire        stsc_wr_elig  = store_m2_wr_elig || sc_m2_live;
    wire [2:0]  stsc_wr_bank  = store_m2_valid_q ? store_m2_bank   : sc_m2_bank;
    wire [7:0]  stsc_wr_mask  = store_m2_valid_q ? store_m2_mask_q : sc_m2_mask_q;
    wire [31:0] stsc_wr_wmask = {({8{p0_em_oh[3]}} & stsc_wr_mask),
                                 ({8{p0_em_oh[2]}} & stsc_wr_mask),
                                 ({8{p0_em_oh[1]}} & stsc_wr_mask),
                                 ({8{p0_em_oh[0]}} & stsc_wr_mask)};

    always_comb begin
        for (int b = 0; b < 8; b++) begin
            logic [63:0] b1_dw;
            logic        refill_b_wen;
            logic [31:0] refill_b_wmask;
            b1_dw          = 64'd0;
            refill_b_wen   = 1'b0;
            refill_b_wmask = 32'd0;
            // --- 1R Port per Bank ---
            bank_ren[b]   = 1'b0;
            bank_raddr[b] = 6'd0;
            if (wbb_vic_rd_launch) begin
                bank_ren[b]   = 1'b1;
                bank_raddr[b] = wbb_vic_next_slot ? wbb_rd_set_q[1] : wbb_rd_set_q[0];
            end else if (beat0_upg_rd_line) begin
                bank_ren[b]   = 1'b1;
                bank_raddr[b] = mshr_q[beat0_m_idx].line_addr[5:0];
            end else if (snoop_m1_launch) begin
                bank_ren[b]   = 1'b1;
                bank_raddr[b] = eff_snoop_addr[5:0];
            end else if (clean_m1_launch) begin
                bank_ren[b]   = 1'b1;
                bank_raddr[b] = clean_set_q;
            end else if (ptw_m1_launch && (ptw_req_bank == 3'(b))) begin
                bank_ren[b]   = 1'b1;
                bank_raddr[b] = ptw_req_set;
            end else if (load0_m1_launch && (load0_req_bank == 3'(b))) begin
                bank_ren[b]   = 1'b1;
                bank_raddr[b] = load0_req_set;
            end else if (load1_m1_launch && (load1_req_bank == 3'(b))) begin
                bank_ren[b]   = 1'b1;
                bank_raddr[b] = load1_req_set;
            end

            // --- 1W Port per Bank (Pure-flop waddr/wdata + flat 2-level wen/wmask!) ---
            if (b0_wr_en && (b < 4)) begin
                refill_b_wen   = 1'b1;
                refill_b_wmask = {{8{b0_wr_woh[3]}}, {8{b0_wr_woh[2]}}, {8{b0_wr_woh[1]}}, {8{b0_wr_woh[0]}}};
            end else if (b1_line_wr_en && (b >= 4)) begin
                b1_dw          = (SMP_COHERENCE_EN && sc_beat1_win && (sc_pend_pa_q[5:3] == 3'(b)))
                                 ? merge_word(refill_data_q[b*64 +: 64], sc_pend_mask_q, sc_pend_data_q)
                                 : refill_data_q[b*64 +: 64];
                refill_b_wen   = 1'b1;
                refill_b_wmask = {{8{b1_wr_woh[3]}}, {8{b1_wr_woh[2]}}, {8{b1_wr_woh[1]}}, {8{b1_wr_woh[0]}}};
            end else if (b1_sc_lo_wr && (b < 4) && (sc_pend_pa_q[5:3] == 3'(b))) begin
                refill_b_wen   = 1'b1;
                refill_b_wmask = {({8{b1_wr_woh[3]}} & sc_pend_mask_q),
                                  ({8{b1_wr_woh[2]}} & sc_pend_mask_q),
                                  ({8{b1_wr_woh[1]}} & sc_pend_mask_q),
                                  ({8{b1_wr_woh[0]}} & sc_pend_mask_q)};
            end else if (b1_sc_upg_wr && (sc_pend_pa_q[5:3] == 3'(b))) begin
                refill_b_wen   = 1'b1;
                refill_b_wmask = {({8{b1_upg_woh[3]}} & sc_pend_mask_q),
                                  ({8{b1_upg_woh[2]}} & sc_pend_mask_q),
                                  ({8{b1_upg_woh[1]}} & sc_pend_mask_q),
                                  ({8{b1_upg_woh[0]}} & sc_pend_mask_q)};
            end

            if (b0_wr_en && (b < 4))        bank_waddr[b] = b0_wr_set;
            else if (refill_busy_q)         bank_waddr[b] = beat1_set_i;
            else if (store_m2_valid_q)      bank_waddr[b] = store_m2_set;
            else                            bank_waddr[b] = sc_m2_set;

            if (b0_wr_en && (b < 4))                                   bank_wdata[b] = {4{beat0_data[b*64 +: 64]}};
            else if (b1_line_wr_en && (b >= 4))                        bank_wdata[b] = {4{b1_dw}};
            else if ((b1_sc_lo_wr && (b < 4)) || b1_sc_upg_wr)         bank_wdata[b] = {4{sc_pend_data_q}};
            else if (store_m2_valid_q)                                 bank_wdata[b] = {4{store_m2_data_q}};
            else                                                       bank_wdata[b] = {4{sc_m2_data_q}};

            bank_wen[b]   = refill_b_wen ||
                            (stsc_wr_elig && ((stsc_wr_bank == 3'(b)) || (store_m2_valid_q && store_m2_is_cbo_zero_q)) && p0_em_any);
            bank_wmask[b] = refill_b_wen ? refill_b_wmask : stsc_wr_wmask;
        end
    end

    // =========================================================================
    // Observability & Telemetry Events
    // =========================================================================
    assign event_l1d_hit_o  = m2_l0_hit_ok || m2_l1_hit_ok;
    assign event_l1d_miss_o = m2_l0_miss_commit || m2_l1_miss_commit;

    wire p0_miss_alloc_ev = store_m2_alloc_miss || m2_l0_alloc_new;
    assign event_l1d_miss_cold_o     = ((p0_miss_alloc_ev && p0_found_invalid)     ? 2'd1 : 2'd0) +
                                       ((m2_l1_alloc_new  && m2_l1_found_invalid)  ? 2'd1 : 2'd0);
    assign event_l1d_miss_conflict_o = ((p0_miss_alloc_ev && !p0_found_invalid)    ? 2'd1 : 2'd0) +
                                       ((m2_l1_alloc_new  && !m2_l1_found_invalid) ? 2'd1 : 2'd0);
    assign event_l1d_dirty_evict_o   = ((p0_miss_alloc_ev && p0_victim_is_dirty)   ? 2'd1 : 2'd0) +
                                       ((m2_l1_alloc_new  && m2_l1_victim_is_dirty)? 2'd1 : 2'd0);

    assign event_bank_broadcast_o         = dual_load_active && same_dw_loads && load0_m1_launch && load1_m1_launch;
    assign event_bank_conflict_o          = (dual_load_active && bank_conflict_loads) ||
                                            (load0_req_valid_i && load0_collides_with_store) ||
                                            (load1_req_valid_i && load1_collides_with_store);
    assign event_store_drain_concurrent_o = store_m2_wr_fire &&
                                            ((load0_m1_launch && (load0_req_bank != store_m2_bank)) ||
                                             (load1_m1_launch && (load1_req_bank != store_m2_bank)));
    assign event_bank_access_count_o      = (store_m2_wr_fire ? 2'd1 : 2'd0) +
                                            (load0_m1_launch  ? 2'd1 : 2'd0) +
                                            (load1_m1_launch && !same_dw_loads ? 2'd1 : 2'd0);

    // =========================================================================
    // External Bus Interface Logic (Issue #32: Round-Robin MSHR Bus Arbitration)
    // =========================================================================
    logic [1:0] bus_req_first_q;
    logic [1:0] bus_req_mshr_idx;
    logic       bus_req_mshr_found;
    logic [3:0] mshr_wb_vec;

    always_comb begin
        for (int i = 0; i < MSHR_DEPTH; i++) begin
            mshr_wb_vec[i] = mshr_q[i].valid && (mshr_q[i].state == MSHR_WAIT_BUS);
        end
        bus_req_mshr_found = |mshr_wb_vec;
        bus_req_mshr_idx   = 2'd0;
        case (bus_req_first_q)
            2'd0: begin
                if      (mshr_wb_vec[0]) bus_req_mshr_idx = 2'd0;
                else if (mshr_wb_vec[1]) bus_req_mshr_idx = 2'd1;
                else if (mshr_wb_vec[2]) bus_req_mshr_idx = 2'd2;
                else if (mshr_wb_vec[3]) bus_req_mshr_idx = 2'd3;
            end
            2'd1: begin
                if      (mshr_wb_vec[1]) bus_req_mshr_idx = 2'd1;
                else if (mshr_wb_vec[2]) bus_req_mshr_idx = 2'd2;
                else if (mshr_wb_vec[3]) bus_req_mshr_idx = 2'd3;
                else if (mshr_wb_vec[0]) bus_req_mshr_idx = 2'd0;
            end
            2'd2: begin
                if      (mshr_wb_vec[2]) bus_req_mshr_idx = 2'd2;
                else if (mshr_wb_vec[3]) bus_req_mshr_idx = 2'd3;
                else if (mshr_wb_vec[0]) bus_req_mshr_idx = 2'd0;
                else if (mshr_wb_vec[1]) bus_req_mshr_idx = 2'd1;
            end
            default: begin
                if      (mshr_wb_vec[3]) bus_req_mshr_idx = 2'd3;
                else if (mshr_wb_vec[0]) bus_req_mshr_idx = 2'd0;
                else if (mshr_wb_vec[1]) bus_req_mshr_idx = 2'd1;
                else if (mshr_wb_vec[2]) bus_req_mshr_idx = 2'd2;
            end
        endcase
    end

    wire cbo_nc_rd_req = (cbo_state_q == CBO_NC_RD_REQ);
    assign bus_rd_req_valid_o = cbo_nc_rd_req || bus_req_mshr_found;
    assign bus_rd_req_addr_o  = cbo_nc_rd_req ? cbo_pa_q[55:6] : mshr_q[bus_req_mshr_idx].line_addr;
    assign bus_rd_req_tag_o   = cbo_nc_rd_req ? 2'd0           : bus_req_mshr_idx;
    assign bus_rd_req_op_o    = cbo_nc_rd_req ? COH_GETS_NC    : (SMP_COHERENCE_EN ? mshr_q[bus_req_mshr_idx].req_op : COH_GETS);

    logic     bus_wr_valid;
    wbb_idx_t bus_wr_slot;

    always_comb begin
        bus_wr_valid = 1'b0;
        bus_wr_slot  = 1'b0;
        if (!bus_wr_inflight_q) begin
            for (int i = 0; i < WBB_DEPTH; i++) begin
                if (wbb_q[i].valid && wbb_q[i].dirty && !wbb_q[i].draining && !wbb_data_pend_q[i]) begin
                    if (store_m2_valid_q && store_m2_wbb_hit && (store_m2_wbb_idx == 1'(i))) begin
                        continue;
                    end
                    if (store_drain_valid_i && store_req_in_wbb && (store_req_wbb_idx == 1'(i))) begin
                        continue;
                    end
                    if (snoop_s0_valid_q && snoop_wbb_hit && (snoop_wbb_idx == 1'(i))) begin
                        continue;
                    end
                    bus_wr_valid = 1'b1;
                    bus_wr_slot  = 1'(i);
                    break;
                end
            end
        end
    end

    wire cbo_local_wb_req = !SMP_COHERENCE_EN && (cbo_state_q == CBO_LOCAL_WB) && !cbo_local_wb_sent_q;
    assign bus_wr_req_valid_o = cbo_local_wb_req || bus_wr_valid;
    assign bus_wr_req_addr_o  = cbo_local_wb_req ? cbo_pa_q[55:6]  : wbb_q[bus_wr_slot].line_addr;
    assign bus_wr_req_data_o  = cbo_local_wb_req ? snoop_rsp_data_q : wbb_q[bus_wr_slot].data;
    assign bus_wr_req_dirty_o = 1'b1;

    assign l1d_quiescent_o = (mshr_free_count == 3'd4) && (wbb_free_count == 2'd2) &&
                             (rsp_fifo_count_q == 3'd0) &&
                             !m2_any_valid && !snoop_rsp_valid_q && !wbb_vic_capt_q && !wbb_any_data_pend &&
                             !(SMP_COHERENCE_EN && (amo_line_lock_q || sc_busy_q)) &&
                             !drain_found && !bus_wr_inflight_q && !refill_busy_q &&
                             (cbo_state_q == CBO_IDLE) && !cbo_rsp_valid_q;
    assign dbg_amo_line_lock_o = amo_line_lock_q;
    assign dbg_wbb_valid_any_o = (wbb_free_count != 2'd2);

    // =========================================================================
    // Generated Per-Slot Queues (MSHR, Waiters, WBB, Per-Set Flop Metadata)
    // =========================================================================
    logic [MSHR_DEPTH-1:0][LQ_DEPTH-1:0] waiter_younger;
    always_comb begin
        for (int m = 0; m < MSHR_DEPTH; m++) begin
            for (int w = 0; w < LQ_DEPTH; w++) begin
                waiter_younger[m][w] = rob_dist(mshr_waiters_q[m][w].rob_idx, rob_head_i) > rec_rob_dist;
            end
        end
    end

    // =========================================================================
    // Hoisted Single-Port MSHR / WBB / Per-Set Metadata Write Descriptors
    // (Eliminates 7-deep serial MUX2 chains inside gen_mshr, gen_wbb, gen_l1d_sets!)
    // =========================================================================
    wire [1:0] beat1_rep_way_g    = mshr_q[refill_tag_q].victim_way;
    wire [1:0] beat1_upg_way_g    = mshr_q[refill_tag_q].upgrade_way;
    wire       beat1_sc_upg_win_g = mshr_q[refill_tag_q].is_sc && sc_busy_q &&
                                    (refill_tag_q == sc_mshr_idx_q) && sc_beat1_win;

    // 1. Unified MSHR Allocation Descriptor (1 gate after p0_any_hit / p0_s_any!)
    /* verilator lint_off UNUSEDSIGNAL */
    wbb_idx_t  pf_m2_wbb_idx;
    mshr_idx_t pf_m2_mshr_idx;
    /* verilator lint_on UNUSEDSIGNAL */
    wire pf_m2_in_wbb        = check_wbb_hit(pf_m2_line_q, pf_m2_wbb_idx);
    wire pf_m2_mshr_match    = check_mshr_match(pf_m2_line_q, pf_m2_mshr_idx);
    wire pf_m2_snoop_rsp_haz = SMP_COHERENCE_EN && snoop_rsp_valid_q &&
                               eq50_tree(snoop_rsp_addr_q, pf_m2_line_q);
    wire pf_m2_alloc_elig    = ENABLE_PREFETCH && pf_m2_valid_q && is_dram_pa({pf_m2_line_q, 6'd0}, DRAM_SIZE) &&
                               !pmp_any_sub4k_i &&
                               !flush_valid_i && !clean_active && !dcache_clean_all_req_i &&
                               !cbo_req_valid_i && (cbo_state_q == CBO_IDLE) &&
                               !snoop_m1_launch && !wbb_vic_rd_launch && !pf_m2_snoop_rsp_haz &&
                               !pf_m2_in_wbb && !pf_m2_mshr_match &&
                               (mshr_free_count >= 3'd2) && (p0_res_ways != 4'b1111) &&
                               (!p0_victim_is_dirty || (wbb_avail_count > 0));

    wire p0_alloc_upg_elig  = store_m2_upg_elig || sc_alloc_upg_elig || m2_l0_alloc_upg_elig;
    wire p0_alloc_miss_elig = store_m2_miss_elig || sc_alloc_miss_elig || m2_l0_alloc_new_elig || pf_m2_alloc_elig;
    wire p0_alloc_upg       = p0_alloc_upg_elig  && p0_s_any;
    wire p0_alloc_miss      = p0_alloc_miss_elig && !p0_any_hit;
    wire p0_alloc_any       = p0_alloc_upg || p0_alloc_miss;
    wire mshr_alloc_any     = p0_alloc_any || m2_l1_alloc_new;

    wire [49:0]  p0_alloc_line_addr    = store_m2_valid_q ? store_m2_line :
                                         sc_m2_valid_q    ? sc_m2_line    :
                                         pf_m2_valid_q    ? pf_m2_line_q  : m2_l0_line;
    wire [15:0]  p0_alloc_waiter_mask  = m2_l0_q.valid    ? (16'd1 << m2_l0_q.lq_idx)    : 16'd0;
    wire [15:0]  p0_alloc_store_mask   = store_m2_valid_q ? (16'd1 << store_m2_sq_idx_q) : 16'd0;
    wire [1:0]   p0_alloc_victim_way   = p0_alloc_upg ? p0_hit_way : p0_victim_way;
    wire         p0_alloc_victim_dirty = p0_alloc_upg ? 1'b0       : p0_victim_is_dirty;
    wire coh_req_op_t p0_alloc_req_op  = p0_alloc_upg ? COH_UPGRADE :
                                         ((store_m2_valid_q || sc_m2_valid_q || (SMP_COHERENCE_EN && m2_l0_q.is_amo))
                                          ? COH_GETM : COH_GETS);
    wire [1:0]   p0_alloc_upgrade_way  = p0_alloc_upg ? p0_hit_way : 2'd0;
    wire         p0_alloc_is_amo       = m2_l0_q.valid && SMP_COHERENCE_EN && m2_l0_q.is_amo;
    wire         p0_alloc_is_sc        = sc_m2_valid_q;

    wire [49:0]  mshr_alloc_line_addr    = p0_alloc_any ? p0_alloc_line_addr    : m2_l1_line;
    wire [15:0]  mshr_alloc_waiter_mask  = p0_alloc_any ? p0_alloc_waiter_mask  : (16'd1 << m2_l1_q.lq_idx);
    wire [15:0]  mshr_alloc_store_mask   = p0_alloc_any ? p0_alloc_store_mask   : 16'd0;
    wire [1:0]   mshr_alloc_victim_way   = p0_alloc_any ? p0_alloc_victim_way   : m2_l1_victim_way;
    wire         mshr_alloc_victim_dirty = p0_alloc_any ? p0_alloc_victim_dirty : m2_l1_victim_is_dirty;
    wire coh_req_op_t mshr_alloc_req_op  = p0_alloc_any ? p0_alloc_req_op       : COH_GETS;
    wire [1:0]   mshr_alloc_upgrade_way  = p0_alloc_any ? p0_alloc_upgrade_way  : 2'd0;
    wire         mshr_alloc_is_amo       = p0_alloc_any ? p0_alloc_is_amo       : 1'b0;
    wire         mshr_alloc_is_sc        = p0_alloc_any ? p0_alloc_is_sc        : 1'b0;

    // 2. Unified WBB Allocation Descriptor (all 5 WBB alloc sources are mutually exclusive!)
    wire        p0_wbb_evict        = p0_alloc_miss && p0_victim_is_dirty;
    wire        l1_wbb_evict        = m2_l1_alloc_new && m2_l1_victim_is_dirty;
    wire        wbb_alloc_fire      = p0_wbb_evict || l1_wbb_evict || clean_m2_valid_q;
    wire        wbb_alloc_is_clean  = clean_m2_valid_q;
    wire [5:0]  wbb_alloc_set       = clean_m2_valid_q ? clean_m2_set_q : (l1_wbb_evict ? m2_l1_set        : p0_m2_set);
    wire [1:0]  wbb_alloc_way       = clean_m2_valid_q ? clean_m2_way_q : (l1_wbb_evict ? m2_l1_victim_way : p0_victim_way);
    wire [43:0] wbb_alloc_tag       = l1_wbb_evict ? select_tag44_way(tag_p1_rdata, m2_l1_victim_way) : p0_vic_tag;
    wire [49:0] wbb_alloc_line_addr = {wbb_alloc_tag, wbb_alloc_set};

    // 3. Unified Per-Set Metadata & PLRU Write Descriptor + Pre-Decoded Set Enables
    //    (Flat 2-level p0_match_oh/p0_em_oh/p0_alloc_miss -> meta_p0_way_we[3:0]!)
    wire [5:0]  p0_or_bg_set = refill_busy_q ? beat1_set_i : (clean_m2_valid_q ? clean_m2_set_q : p0_m2_set);
    wire [63:0] set_dec_p0   = 64'd1 << p0_or_bg_set;
    wire [63:0] set_dec_l1   = 64'd1 << m2_l1_set;

    wire        snoop_wr_elig   = snoop_s0_valid_q && (snoop_s0_do_inv || snoop_s0_do_read);
    wire        beat1_meta_en   = refill_busy_q && !beat1_reissue;
    wire        beat1_is_upg    = SMP_COHERENCE_EN && !refill_has_data_q;
    wire        clean_meta_en   = clean_m2_valid_q;

    wire [3:0]  p0_vic_way_oh   = way_oh4(p0_victim_way);
    wire [3:0]  l1_vic_way_oh   = way_oh4(m2_l1_victim_way);
    wire [3:0]  beat1_way_oh    = way_oh4(beat1_is_upg ? beat1_upg_way_g : beat1_rep_way_g);
    wire [3:0]  clean_way_oh    = way_oh4(clean_m2_way_q);

    // Direct 4-way qualified write-enable (ZERO serial meta_p0_en -> way_oh mux!)
    wire [3:0]  bg_meta_way_we  = ({4{beat1_meta_en}} & beat1_way_oh) | ({4{clean_meta_en}} & clean_way_oh);
    wire [3:0]  meta_p0_way_we  = bg_meta_way_we |
                                  ({4{snoop_wr_elig}} & p0_match_oh) |
                                  ({4{stsc_wr_elig}}  & p0_em_oh) |
                                  ({4{p0_alloc_miss}} & p0_vic_way_oh);

    wire        beat1_new_v     = !beat1_line_snoop_inv;
    wire        beat1_new_d     = beat1_is_upg
                                  ? (beat1_sc_upg_win_g ? 1'b1 : (beat1_final_state == MESI_M))
                                  : (SMP_COHERENCE_EN ? (sc_beat1_win || (beat1_final_state == MESI_M)) : 1'b0);
    wire [1:0]  beat1_new_c     = beat1_is_upg
                                  ? (beat1_sc_upg_win_g ? 2'(MESI_M) : 2'(beat1_final_state))
                                  : (SMP_COHERENCE_EN ? (sc_beat1_win ? 2'(MESI_M) : 2'(beat1_final_state)) : 2'(MESI_I));

    // Nearly pure-flop value/update controls (<= 1 gate after p0_any_hit / p0_em_any!)
    wire        meta_p0_upd_v   = beat1_meta_en || (clean_meta_en && SMP_COHERENCE_EN) ||
                                  (snoop_s0_valid_q && snoop_s0_do_inv) || p0_alloc_miss;
    wire        meta_p0_new_v   = beat1_meta_en ? beat1_new_v : 1'b0;
    wire        meta_p0_new_d   = beat1_meta_en ? beat1_new_d : (stsc_wr_elig && p0_em_any);
    wire        meta_p0_upd_c   = beat1_meta_en || snoop_wr_elig || p0_alloc_miss ||
                                  ((clean_meta_en || stsc_wr_elig) && SMP_COHERENCE_EN);
    wire [1:0]  meta_p0_new_c   = beat1_meta_en ? beat1_new_c :
                                  (snoop_s0_valid_q && !snoop_s0_do_inv) ? 2'(MESI_S) :
                                  ((stsc_wr_elig && p0_em_any) ? 2'(MESI_M) : 2'(MESI_I));

    // Unified P0 + L1 PLRU updates (reusing set_dec_p0 & set_dec_l1!)
    wire        p0_plru_hit     = (stsc_wr_elig && p0_em_any) ||
                                  (m2_l0_valid_eff && !m2_l0_snoop_killed && !m2_l0_snoop_rsp_haz && m2_l0_cache_hit);
    wire        p0_plru_en      = p0_plru_hit || p0_alloc_miss;
    wire [1:0]  p0_plru_way     = p0_alloc_miss ? p0_victim_way : p0_hit_way;
    wire        l1_any_en       = (m2_l1_valid_eff && !m2_l1_snoop_killed && !m2_l1_snoop_rsp_haz && m2_l1_cache_hit) ||
                                  m2_l1_alloc_new;
    wire [1:0]  l1_any_way      = m2_l1_cache_hit ? m2_l1_hit_way : m2_l1_victim_way;

    // Dedicated per-slot rsp_fifo_q push (eliminates 3x 4x512b PROC_MUX trees!)
    wire rsp_fifo_push = refill_arriving && (refill_busy_q || !refill_beat0_active || beat0_fifo_fire);

    genvar gm, gw, gs, gf;
    generate
        for (gf = 0; gf < MSHR_DEPTH; gf = gf + 1) begin : gen_rsp_fifo
            always_ff @(posedge clk_i) begin
                if (rst_i) begin
                    rsp_fifo_q[gf] <= '0;
                end else if (rsp_fifo_push && (rsp_fifo_tail_q == 2'(gf))) begin
                    rsp_fifo_q[gf] <= '{
                        tag:      bus_rd_rsp_tag_i,
                        data:     bus_rd_rsp_data_i,
                        state:    eff_rsp_state,
                        has_data: eff_rsp_has_data
                    };
                end
            end
        end

        for (gm = 0; gm < MSHR_DEPTH; gm = gm + 1) begin : gen_mshr
            logic [15:0] gm_wmask_clr, gm_wmask_set, gm_st_set;
            always_comb begin
                gm_wmask_clr = 16'd0;
                if (flush_valid_i) begin
                    gm_wmask_clr = 16'hFFFF;
                end else begin
                    if (recover_valid_i) begin
                        for (int w = 0; w < LQ_DEPTH; w++) begin
                            if (mshr_waiters_q[gm][w].waiter_valid && waiter_younger[gm][w]) begin
                                gm_wmask_clr[w] = 1'b1;
                            end
                        end
                    end
                    if (drain_found && (drain_mshr_idx == mshr_idx_t'(gm))) begin
                        gm_wmask_clr[drain_waiter_idx] = 1'b1;
                    end
                end
                gm_wmask_set = ((m2_l0_join_mshr && (m2_l0_mshr_idx == mshr_idx_t'(gm))) ? (16'd1 << m2_l0_q.lq_idx) : 16'd0) |
                               ((m2_l1_join_mshr && (m2_l1_mshr_idx == mshr_idx_t'(gm))) ? (16'd1 << m2_l1_q.lq_idx) : 16'd0);
                gm_st_set    = ((store_drain_valid_i && store_req_mshr_match && (store_req_mshr_idx == mshr_idx_t'(gm))) ? (16'd1 << store_drain_sq_idx_i) : 16'd0) |
                               ((store_m2_join_mshr && (store_m2_mshr_idx == mshr_idx_t'(gm))) ? (16'd1 << store_m2_sq_idx_q) : 16'd0);
            end

            always_ff @(posedge clk_i) begin
                if (rst_i) begin
                    mshr_q[gm]               <= '0;
                    mshr_snoop_invalid_q[gm] <= 1'b0;
                    mshr_is_pf_q[gm]         <= 1'b0;
                end else if (!mshr_q[gm].valid) begin
                    if (mshr_alloc_any && (mshr_free_slot == mshr_idx_t'(gm))) begin
                        // Leave 512b victim_data untouched on alloc (overwritten on beat0/beat1; cuts 2048-flop fanout!)
                        mshr_q[gm].valid               <= 1'b1;
                        mshr_q[gm].line_addr           <= mshr_alloc_line_addr;
                        mshr_q[gm].state               <= MSHR_WAIT_BUS;
                        mshr_q[gm].bus_tag             <= mshr_free_slot;
                        mshr_q[gm].waiter_mask         <= mshr_alloc_waiter_mask;
                        mshr_q[gm].store_drain_mask    <= mshr_alloc_store_mask;
                        mshr_q[gm].wbb_has_reservation <= 1'b0;
                        mshr_q[gm].wbb_reserved_slot   <= '0;
                        mshr_q[gm].victim_way          <= mshr_alloc_victim_way;
                        mshr_q[gm].victim_tag          <= 44'd0;
                        mshr_q[gm].victim_dirty        <= mshr_alloc_victim_dirty;
                        mshr_q[gm].req_op              <= mshr_alloc_req_op;
                        mshr_q[gm].upgrade_way         <= mshr_alloc_upgrade_way;
                        mshr_q[gm].grant_state         <= MESI_I;
                        mshr_q[gm].grant_has_data      <= 1'b0;
                        mshr_q[gm].grant_committed     <= 1'b0;
                        mshr_q[gm].snoop_inv_seen      <= 1'b0;
                        mshr_q[gm].is_amo              <= mshr_alloc_is_amo;
                        mshr_q[gm].is_sc               <= mshr_alloc_is_sc;
                        mshr_snoop_invalid_q[gm]       <= 1'b0;
                        mshr_is_pf_q[gm]               <= pf_m2_valid_q;
                    end
                end else begin
                    mshr_q[gm].waiter_mask      <= (mshr_q[gm].waiter_mask & ~gm_wmask_clr) | gm_wmask_set;
                    mshr_q[gm].store_drain_mask <= mshr_q[gm].store_drain_mask | gm_st_set;
                    if (|gm_wmask_set) begin
                        mshr_is_pf_q[gm] <= 1'b0;
                    end

                    if (!cbo_nc_rd_req && bus_req_mshr_found && bus_rd_req_ready_i &&
                        (bus_req_mshr_idx == mshr_idx_t'(gm))) begin
                        mshr_q[gm].state <= MSHR_REQ_SENT;
                    end

                    if (snoop_s0_valid_q && (mshr_q[gm].state != MSHR_DRAIN_WAITERS) &&
                        !mshr_q[gm].grant_committed && eq50_tree(mshr_q[gm].line_addr, snoop_s0_addr_q)) begin
                        if (SMP_COHERENCE_EN) begin
                            if (snoop_s0_do_inv && (mshr_q[gm].req_op == COH_UPGRADE)) begin
                                mshr_q[gm].snoop_inv_seen <= 1'b1;
                            end
                        end else if (snoop_s0_do_inv) begin
                            mshr_snoop_invalid_q[gm] <= 1'b1;
                        end
                    end

                    if ((beat0_fifo_fire || beat0_bypass_fire) && (beat0_m_idx == mshr_idx_t'(gm))) begin
                        if (!SMP_COHERENCE_EN || beat0_has_data) begin
                            mshr_q[gm].victim_data <= beat0_data;
                        end
                    end

                    if (refill_busy_q && (refill_tag_q == mshr_idx_t'(gm))) begin
                        if (SMP_COHERENCE_EN && !refill_has_data_q) begin
                            mshr_q[gm].victim_data <= upg_beat1_line;
                        end
                        if (beat1_reissue) begin
                            mshr_q[gm].state           <= MSHR_WAIT_BUS;
                            mshr_q[gm].req_op          <= COH_GETM;
                            mshr_q[gm].snoop_inv_seen  <= 1'b0;
                            mshr_q[gm].grant_committed <= 1'b0;
                            mshr_snoop_invalid_q[gm]   <= 1'b0;
                        end else if (SMP_COHERENCE_EN && !refill_has_data_q) begin
                            mshr_snoop_invalid_q[gm] <= 1'b0;
                            if (mshr_q[gm].is_sc && sc_busy_q && (refill_tag_q == sc_mshr_idx_q)) begin
                                mshr_q[gm].valid <= 1'b0;
                                mshr_q[gm].state <= MSHR_IDLE;
                            end else if (mshr_q[gm].is_amo && !flush_valid_i && (mshr_q[gm].waiter_mask != 16'd0)) begin
                                mshr_q[gm].grant_committed <= 1'b1;
                                mshr_q[gm].state           <= MSHR_DRAIN_WAITERS;
                            end else begin
                                mshr_q[gm].valid <= 1'b0;
                                mshr_q[gm].state <= MSHR_IDLE;
                            end
                        end else begin
                            mshr_snoop_invalid_q[gm] <= 1'b0;
                            if (mshr_q[gm].waiter_mask != 16'd0) begin
                                mshr_q[gm].grant_committed <= 1'b1;
                                mshr_q[gm].state           <= MSHR_DRAIN_WAITERS;
                            end else begin
                                mshr_q[gm].valid <= 1'b0;
                                mshr_q[gm].state <= MSHR_IDLE;
                            end
                        end
                    end else if (mshr_q[gm].state == MSHR_DRAIN_WAITERS) begin
                        if ((mshr_q[gm].waiter_mask == 16'd0) || flush_valid_i ||
                            (drain_found && (drain_mshr_idx == mshr_idx_t'(gm)) &&
                             ((mshr_q[gm].waiter_mask & ~(16'h1 << drain_waiter_idx)) == 16'd0))) begin
                            mshr_q[gm].valid <= 1'b0;
                            mshr_q[gm].state <= MSHR_IDLE;
                        end
                    end
                end
            end

            for (gw = 0; gw < LQ_DEPTH; gw = gw + 1) begin : gen_waiter
                // Speculative pure-flop payload write into currently-invalid waiter slot
                // (ZERO Tag-SRAM dependency on all 1,984 payload DFFs; only 1b waiter_valid uses commit!)
                wire l0_slot_hit = (m2_l0_target_slot == mshr_idx_t'(gm)) && (m2_l0_q.lq_idx == 4'(gw));
                wire l1_slot_hit = (m2_l1_target_slot == mshr_idx_t'(gm)) && (m2_l1_q.lq_idx == 4'(gw));
                wire l0_pay_we   = m2_l0_miss_base && !mshr_waiters_q[gm][gw].waiter_valid && l0_slot_hit;
                wire l1_pay_we   = m2_l1_miss_base && !mshr_waiters_q[gm][gw].waiter_valid && l1_slot_hit;
                wire l0_val_we   = m2_l0_miss_commit && l0_slot_hit;
                wire l1_val_we   = m2_l1_miss_commit && l1_slot_hit;
                wire clr_w       = (recover_valid_i && mshr_q[gm].valid && mshr_q[gm].waiter_mask[gw] &&
                                    mshr_waiters_q[gm][gw].waiter_valid && waiter_younger[gm][gw]) ||
                                   (flush_valid_i && mshr_q[gm].valid) ||
                                   (drain_found && (drain_mshr_idx == mshr_idx_t'(gm)) && (drain_waiter_idx == 4'(gw)));

                always_ff @(posedge clk_i) begin
                    if (rst_i) begin
                        mshr_waiters_q[gm][gw] <= '0;
                    end else begin
                        if (l0_val_we || l1_val_we) begin
                            mshr_waiters_q[gm][gw].waiter_valid <= 1'b1;
                        end else if (clr_w) begin
                            mshr_waiters_q[gm][gw].waiter_valid <= 1'b0;
                        end

                        if (l0_pay_we) begin
                            mshr_waiters_q[gm][gw].lq_idx      <= m2_l0_q.lq_idx;
                            mshr_waiters_q[gm][gw].line_offset <= m2_l0_q.pa[5:0];
                            mshr_waiters_q[gm][gw].size        <= m2_l0_q.size;
                            mshr_waiters_q[gm][gw].sign_ext    <= m2_l0_q.sign_ext;
                            mshr_waiters_q[gm][gw].pnew        <= m2_l0_q.pnew;
                            mshr_waiters_q[gm][gw].rob_idx     <= m2_l0_q.rob_idx;
                            mshr_waiters_q[gm][gw].rob_epoch   <= m2_l0_q.rob_epoch;
                        end else if (l1_pay_we) begin
                            mshr_waiters_q[gm][gw].lq_idx      <= m2_l1_q.lq_idx;
                            mshr_waiters_q[gm][gw].line_offset <= m2_l1_q.pa[5:0];
                            mshr_waiters_q[gm][gw].size        <= m2_l1_q.size;
                            mshr_waiters_q[gm][gw].sign_ext    <= m2_l1_q.sign_ext;
                            mshr_waiters_q[gm][gw].pnew        <= m2_l1_q.pnew;
                            mshr_waiters_q[gm][gw].rob_idx     <= m2_l1_q.rob_idx;
                            mshr_waiters_q[gm][gw].rob_epoch   <= m2_l1_q.rob_epoch;
                        end
                    end
                end
            end
        end

        for (gw = 0; gw < WBB_DEPTH; gw = gw + 1) begin : gen_wbb
            always_ff @(posedge clk_i) begin
                if (rst_i) begin
                    wbb_q[gw]           <= '0;
                    wbb_data_pend_q[gw] <= 1'b0;
                    wbb_rd_set_q[gw]    <= 6'd0;
                    wbb_rd_way_q[gw]    <= 2'd0;
                end else if (!wbb_q[gw].valid) begin
                    if (wbb_alloc_fire && (wbb_alloc_target == wbb_idx_t'(gw))) begin
                        wbb_q[gw].valid      <= 1'b1;
                        wbb_q[gw].dirty      <= 1'b1;
                        wbb_q[gw].draining   <= 1'b0;
                        wbb_q[gw].line_addr  <= wbb_alloc_line_addr;
                        wbb_q[gw].dirty_mask <= '1;
                        wbb_data_pend_q[gw]  <= !wbb_alloc_is_clean;
                        wbb_rd_set_q[gw]     <= wbb_alloc_set;
                        wbb_rd_way_q[gw]     <= wbb_alloc_way;
                    end
                    // Separate 512b clean_m2_line capture (pure flop enable; keeps 1024 flops off Tag-SRAM!)
                    if (clean_m2_valid_q && (wbb_alloc_target == wbb_idx_t'(gw))) begin
                        wbb_q[gw].data <= clean_m2_line;
                    end
                end else begin
                    if (wbb_vic_capt_q && (wbb_vic_slot_q == wbb_idx_t'(gw))) begin
                        wbb_data_pend_q[gw] <= 1'b0;
                        wbb_q[gw].data      <= wbb_vic_line;
                    end

                    if (bus_wr_inflight_q) begin
                        if (bus_wr_rsp_valid_i && (bus_wr_inflight_slot_q == wbb_idx_t'(gw))) begin
                            wbb_q[gw].valid    <= 1'b0;
                            wbb_q[gw].dirty    <= 1'b0;
                            wbb_q[gw].draining <= 1'b0;
                        end
                    end else if (bus_wr_req_valid_o && !cbo_local_wb_req && bus_wr_req_ready_i && (bus_wr_slot == wbb_idx_t'(gw))) begin
                        if (bus_wr_rsp_valid_i) begin
                            wbb_q[gw].valid    <= 1'b0;
                            wbb_q[gw].dirty    <= 1'b0;
                            wbb_q[gw].draining <= 1'b0;
                        end else begin
                            wbb_q[gw].draining <= 1'b1;
                        end
                    end

                    if (snoop_wbb_hit && (snoop_wbb_idx == wbb_idx_t'(gw))) begin
                        if (SMP_COHERENCE_EN) begin
                            if (snoop_s0_do_inv || snoop_s0_do_read) begin
                                wbb_q[gw].dirty <= 1'b0;
                                if (!wbb_q[gw].draining) wbb_q[gw].valid <= 1'b0;
                            end
                        end else begin
                            if (snoop_s0_do_inv)       wbb_q[gw].valid <= 1'b0;
                            else if (snoop_s0_do_read) wbb_q[gw].dirty <= 1'b0;
                        end
                    end

                    if (store_m2_wbb_fire && (store_m2_wbb_idx == wbb_idx_t'(gw))) begin
                        wbb_q[gw].data  <= store_m2_is_cbo_zero_q ? 512'd0
                                           : merge_store_to_line(wbb_q[gw].data, store_m2_pa_q[5:0], store_m2_mask_q, store_m2_data_q);
                        wbb_q[gw].dirty <= 1'b1;
                    end
                end
            end
        end

        for (gs = 0; gs < L1D_SETS_PARAM; gs = gs + 1) begin : gen_l1d_sets
            logic [3:0]      gs_valid_q;
            logic [3:0]      gs_dirty_q;
            logic [3:0][1:0] gs_coh_q;
            logic [2:0]      gs_lru_q;

            always_comb begin
                meta_snap[gs].valid = gs_valid_q;
                meta_snap[gs].dirty = gs_dirty_q;
                meta_snap[gs].coh   = gs_coh_q;
                meta_snap[gs].lru   = gs_lru_q;
`ifndef SYNTHESIS
                for (int w = 0; w < L1D_WAYS; w++) begin
                    valid_array[gs][w]     = gs_valid_q[w];
                    dirty_array[gs][w]     = gs_dirty_q[w];
                    coh_state_array[gs][w] = mesi_state_t'(gs_coh_q[w]);
                end
                lru_array[gs] = gs_lru_q;
`endif
            end

            wire [3:0] p0_way_wr_gs = set_dec_p0[gs] ? meta_p0_way_we : 4'd0;
            wire [3:0] l1_way_wr_gs = (m2_l1_alloc_new && set_dec_l1[gs]) ? l1_vic_way_oh : 4'd0;

            wire p0_plru_gs = p0_plru_en && set_dec_p0[gs];
            wire l1_plru_gs = l1_any_en  && set_dec_l1[gs];

            wire [2:0] nxt_lru_gs = {
                l1_plru_gs ? ~l1_any_way[1] : (p0_plru_gs ? ~p0_plru_way[1] : gs_lru_q[2]),
                (l1_plru_gs && !l1_any_way[1]) ? ~l1_any_way[0] : ((p0_plru_gs && !p0_plru_way[1]) ? ~p0_plru_way[0] : gs_lru_q[1]),
                (l1_plru_gs &&  l1_any_way[1]) ? ~l1_any_way[0] : ((p0_plru_gs &&  p0_plru_way[1]) ? ~p0_plru_way[0] : gs_lru_q[0])
            };

            always_ff @(posedge clk_i) begin
                if (rst_i) begin
                    gs_lru_q   <= 3'd0;
                    gs_valid_q <= 4'd0;
                    gs_dirty_q <= 4'd0;
                    gs_coh_q   <= '0;
                end else begin
                    for (int w = 0; w < L1D_WAYS; w++) begin
                        if (l1_way_wr_gs[w]) begin
                            gs_valid_q[w] <= 1'b0;
                            gs_dirty_q[w] <= 1'b0;
                            gs_coh_q[w]   <= 2'(MESI_I);
                        end else if (p0_way_wr_gs[w]) begin
                            if (meta_p0_upd_v) gs_valid_q[w] <= meta_p0_new_v;
                            gs_dirty_q[w] <= meta_p0_new_d;
                            if (meta_p0_upd_c) gs_coh_q[w]   <= meta_p0_new_c;
                        end
                    end
                    gs_lru_q <= nxt_lru_gs;
                end
            end
        end
    endgenerate

    // =========================================================================
    // Coherence-Safe 16-Entry L1D Stride/Stream Prefetcher (Pure DFF->DFF Train)
    // =========================================================================
    wire [3:0] m2_l0_pf_bits    = line_pf_bit_q[m2_l0_set[L1D_SET_W-1:0]];
    wire [3:0] m2_l1_pf_bits    = line_pf_bit_q[m2_l1_set[L1D_SET_W-1:0]];
    wire       l0_pf_hit_trig   = m2_l0_hit_ok && m2_l0_cache_hit && (|(m2_l0_match_oh & m2_l0_pf_bits));
    wire       l1_pf_hit_trig   = m2_l1_hit_ok && m2_l1_cache_hit && (|(m2_l1_match_oh & m2_l1_pf_bits));
    wire       l0_pf_miss_trig  = (m2_l0_alloc_new && !m2_l0_q.is_amo) ||
                                  (m2_l0_join_mshr && !m2_l0_q.is_amo && mshr_is_pf_q[m2_l0_mshr_idx]);
    wire       l1_pf_miss_trig  = m2_l1_alloc_new ||
                                  (m2_l1_join_mshr && mshr_is_pf_q[m2_l1_mshr_idx]);
    wire       l0_pf_trig       = ENABLE_PREFETCH && (l0_pf_hit_trig || l0_pf_miss_trig);
    wire       l1_pf_trig       = ENABLE_PREFETCH && (l1_pf_hit_trig || l1_pf_miss_trig);

    // 1-cycle delayed pure-DFF stride lookup & candidate generation
    wire        pf_tr_active  = ENABLE_PREFETCH && (pf_tr_l0_valid_q || pf_tr_l1_valid_q);
    wire [49:0] pf_tr_line    = pf_tr_l0_valid_q ? pf_tr_l0_line_q : pf_tr_l1_line_q;
    wire [3:0]  pf_tr_idx     = pf_tr_line[9:6] ^ pf_tr_line[13:10];
    wire [15:0] pf_tr_ptag    = pf_tr_line[21:6];
    wire [5:0]  pf_tr_off     = pf_tr_line[5:0];
    wire        pf_tr_is_dram = is_dram_pa({pf_tr_line, 6'd0}, DRAM_SIZE);

    pf_stride_ent_t pf_cur_ent;
    assign pf_cur_ent = pf_tbl_q[pf_tr_idx];

    wire signed [6:0] pf_diff = $signed({1'b0, pf_tr_off}) - $signed({1'b0, pf_cur_ent.last_off});
    wire              pf_diff_in_rng  = (pf_diff != 7'sd0) && (pf_diff >= -7'sd16) && (pf_diff <= 7'sd15);
    wire              pf_page_hit     = pf_cur_ent.valid && (pf_cur_ent.page_tag == pf_tr_ptag);
    wire              pf_stride_match = pf_page_hit && pf_diff_in_rng && (pf_diff[4:0] == pf_cur_ent.stride);
    wire [1:0]        pf_next_conf    = (pf_cur_ent.conf == 2'd3) ? 2'd3 : (pf_cur_ent.conf + 2'd1);

    wire signed [7:0] pf_next_off1 = $signed({2'b00, pf_tr_off}) + $signed({{3{pf_cur_ent.stride[4]}}, pf_cur_ent.stride});
    wire signed [7:0] pf_next_off2 = $signed({2'b00, pf_tr_off}) + $signed({{2{pf_cur_ent.stride[4]}}, pf_cur_ent.stride, 1'b0});
    wire              pf_cand1_ok  = !pf_next_off1[7] && !pf_next_off1[6]; // strictly within same 4 KiB page [0..63]
    wire              pf_cand2_ok  = (pf_next_conf == 2'd3) && !pf_next_off2[7] && !pf_next_off2[6];
    wire [49:0]       pf_cand1_line = {pf_tr_line[49:6], pf_next_off1[5:0]};
    wire [49:0]       pf_cand2_line = {pf_tr_line[49:6], pf_next_off2[5:0]};

    logic pf_cand1_dup, pf_cand2_dup;
    always_comb begin
        pf_cand1_dup = (pf_m2_valid_q && (pf_m2_line_q == pf_cand1_line));
        pf_cand2_dup = (pf_m2_valid_q && (pf_m2_line_q == pf_cand2_line));
        for (int i = 0; i < PF_Q_DEPTH; i++) begin
            if (pf_q_valid_q[i]) begin
                if (pf_q_line_q[i] == pf_cand1_line) pf_cand1_dup = 1'b1;
                if (pf_q_line_q[i] == pf_cand2_line) pf_cand2_dup = 1'b1;
            end
        end
    end

    /* verilator lint_off UNUSEDSIGNAL */
    mshr_idx_t pf_cand1_mshr_idx, pf_cand2_mshr_idx;
    /* verilator lint_on UNUSEDSIGNAL */
    wire pf_cand1_in_mshr = check_mshr_match(pf_cand1_line, pf_cand1_mshr_idx);
    wire pf_cand2_in_mshr = check_mshr_match(pf_cand2_line, pf_cand2_mshr_idx);
    wire pf_enq_en        = pf_tr_active && pf_tr_is_dram && pf_stride_match && (pf_next_conf >= 2'd2) &&
                            !pmp_any_sub4k_i && !flush_valid_i && !clean_active && !dcache_clean_all_req_i;
    wire pf_push1         = pf_enq_en && pf_cand1_ok && !pf_cand1_dup && !pf_cand1_in_mshr &&
                            !pf_q_valid_q[pf_q_tail_q];
    wire [1:0] pf_tail_p1 = pf_q_tail_q + 2'd1;
    wire [1:0] pf_push2_slot = pf_push1 ? pf_tail_p1 : pf_q_tail_q;
    wire pf_push2         = pf_enq_en && pf_cand2_ok && !pf_cand2_dup && !pf_cand2_in_mshr &&
                            !pf_q_valid_q[pf_push2_slot];

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            for (int i = 0; i < PF_TBL_ENTRIES; i++) pf_tbl_q[i] <= '0;
            pf_q_valid_q      <= '0;
            for (int i = 0; i < PF_Q_DEPTH; i++) pf_q_line_q[i] <= 50'd0;
            pf_q_head_q       <= 2'd0;
            pf_q_tail_q       <= 2'd0;
            line_pf_bit_q     <= '0;
            pf_tr_l0_valid_q  <= 1'b0;
            pf_tr_l0_is_hit_q <= 1'b0;
            pf_tr_l0_way_q    <= 2'd0;
            pf_tr_l0_line_q   <= 50'd0;
            pf_tr_l1_valid_q  <= 1'b0;
            pf_tr_l1_is_hit_q <= 1'b0;
            pf_tr_l1_way_q    <= 2'd0;
            pf_tr_l1_line_q   <= 50'd0;
            pf_m2_valid_q     <= 1'b0;
            pf_m2_line_q      <= 50'd0;
        end else begin
            // Stage M1 -> M2 prefetch lookup register
            pf_m2_valid_q <= pf_m1_launch;
            if (pf_m1_launch) begin
                pf_m2_line_q <= pf_q_head_line;
            end

            // Capture 1-cycle delayed training triggers (pure DFF address capture!
            // Gated on !flush_valid_i && !pmp_any_sub4k_i so pre-flush privilege triggers never survive!)
            pf_tr_l0_valid_q  <= l0_pf_trig && !flush_valid_i && !pmp_any_sub4k_i;
            pf_tr_l0_is_hit_q <= l0_pf_hit_trig;
            pf_tr_l0_way_q    <= p0_hit_way;
            pf_tr_l0_line_q   <= m2_l0_line;

            pf_tr_l1_valid_q  <= l1_pf_trig && !flush_valid_i && !pmp_any_sub4k_i;
            pf_tr_l1_is_hit_q <= l1_pf_hit_trig;
            pf_tr_l1_way_q    <= m2_l1_hit_way;
            pf_tr_l1_line_q   <= m2_l1_line;

            // Per-line prefetch tracking bitmap (set on prefetch refill, clear on demand hit)
            if (pf_tr_l0_valid_q && pf_tr_l0_is_hit_q) begin
                line_pf_bit_q[pf_tr_l0_line_q[L1D_SET_W-1:0]][pf_tr_l0_way_q] <= 1'b0;
            end
            if (pf_tr_l1_valid_q && pf_tr_l1_is_hit_q) begin
                line_pf_bit_q[pf_tr_l1_line_q[L1D_SET_W-1:0]][pf_tr_l1_way_q] <= 1'b0;
            end
            if (beat1_meta_en && !beat1_is_upg) begin
                line_pf_bit_q[beat1_set_i[L1D_SET_W-1:0]][beat1_rep_way_g] <=
                    mshr_is_pf_q[refill_tag_q] && !beat1_line_snoop_inv;
            end

            // Update 16-entry page-indexed stride table (pure DFF->DFF!)
            if (pf_tr_active && pf_tr_is_dram) begin
                if (pf_page_hit) begin
                    if (pf_diff != 7'sd0) begin
                        pf_tbl_q[pf_tr_idx].last_off <= pf_tr_off;
                        if (pf_stride_match) begin
                            pf_tbl_q[pf_tr_idx].conf <= pf_next_conf;
                        end else if (pf_diff_in_rng) begin
                            if (pf_cur_ent.conf <= 2'd1) begin
                                pf_tbl_q[pf_tr_idx].stride <= pf_diff[4:0];
                                pf_tbl_q[pf_tr_idx].conf   <= 2'd1;
                            end else begin
                                pf_tbl_q[pf_tr_idx].conf   <= pf_cur_ent.conf - 2'd1;
                            end
                        end else begin
                            pf_tbl_q[pf_tr_idx].conf <= 2'd0;
                        end
                    end
                end else begin
                    pf_tbl_q[pf_tr_idx].valid    <= 1'b1;
                    pf_tbl_q[pf_tr_idx].page_tag <= pf_tr_ptag;
                    pf_tbl_q[pf_tr_idx].last_off <= pf_tr_off;
                    pf_tbl_q[pf_tr_idx].stride   <= 5'd1; // Optimistic +1 unit stride -> triggers on 2nd sequential miss!
                    pf_tbl_q[pf_tr_idx].conf     <= 2'd1;
                end
            end

            // 4-Entry Prefetch Request Queue (flushed immediately on flush/clean-all/sub-4KiB PMP!)
            if (flush_valid_i || clean_active || dcache_clean_all_req_i || pmp_any_sub4k_i) begin
                pf_q_valid_q <= '0;
                pf_q_head_q  <= 2'd0;
                pf_q_tail_q  <= 2'd0;
            end else begin
                if (pf_q_pop) begin
                    pf_q_valid_q[pf_q_head_q] <= 1'b0;
                    pf_q_head_q               <= pf_q_head_q + 2'd1;
                end
                if (pf_push1) begin
                    pf_q_valid_q[pf_q_tail_q] <= 1'b1;
                    pf_q_line_q[pf_q_tail_q]  <= pf_cand1_line;
                end
                if (pf_push2) begin
                    pf_q_valid_q[pf_push2_slot] <= 1'b1;
                    pf_q_line_q[pf_push2_slot]  <= pf_cand2_line;
                end
                if (pf_push1 && pf_push2) begin
                    pf_q_tail_q <= pf_q_tail_q + 2'd2;
                end else if (pf_push1 || pf_push2) begin
                    pf_q_tail_q <= pf_q_tail_q + 2'd1;
                end
            end
        end
    end

    // =========================================================================
    // Sequential Control & Pipeline Register Management
    // =========================================================================
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            bus_wr_inflight_q        <= 1'b0;
            bus_wr_inflight_slot_q   <= '0;
            clean_state_q            <= CLEAN_IDLE;
            clean_set_q              <= 6'd0;
            clean_way_q              <= 2'd0;
            clean_m2_valid_q         <= 1'b0;
            clean_m2_set_q           <= 6'd0;
            clean_m2_way_q           <= 2'd0;
            wbb_vic_capt_q           <= 1'b0;
            wbb_vic_slot_q           <= 1'b0;
            wbb_vic_way_q            <= 2'd0;
            refill_busy_q            <= 1'b0;
            refill_tag_q             <= 2'd0;
            refill_data_q            <= 512'd0;
            refill_state_q           <= MESI_I;
            refill_has_data_q        <= 1'b0;
            snoop_s0_valid_q         <= 1'b0;
            snoop_s0_addr_q          <= 50'd0;
            snoop_s0_type_q          <= 2'd0;
            snoop_rsp_valid_q        <= 1'b0;
            snoop_rsp_addr_q         <= 50'd0;
            snoop_rsp_has_data_q     <= 1'b0;
            snoop_rsp_data_q         <= 512'd0;
            snoop_rsp_was_dirty_q    <= 1'b0;
            rsp_fifo_head_q          <= 2'd0;
            rsp_fifo_tail_q          <= 2'd0;
            rsp_fifo_count_q         <= 3'd0;
            p3_bank_stall_q          <= 1'b0;
            amo_line_lock_q          <= 1'b0;
            amo_lock_addr_q          <= 50'd0;
            amo_lock_way_q           <= 2'd0;
            sc_busy_q                <= 1'b0;
            sc_mshr_idx_q            <= 2'd0;
            sc_aborted_q             <= 1'b0;
            sc_pend_pa_q             <= 56'd0;
            sc_pend_mask_q           <= 8'd0;
            sc_pend_data_q           <= 64'd0;
            m2_l0_q                  <= '0;
            m2_l1_q                  <= '0;
            store_m2_valid_q         <= 1'b0;
            store_m2_sq_idx_q        <= '0;
            store_m2_pa_q            <= 56'd0;
            store_m2_mask_q          <= 8'd0;
            store_m2_data_q          <= 64'd0;
            store_m2_is_cbo_zero_q   <= 1'b0;
            store_m2_retry_backoff_q <= 1'b0;
            sc_m2_valid_q            <= 1'b0;
            sc_m2_pa_q               <= 56'd0;
            sc_m2_mask_q             <= 8'd0;
            sc_m2_data_q             <= 64'd0;
            ptw_m2_valid_q           <= 1'b0;
            ptw_m2_pa_q              <= 56'd0;
            ptw_rsp_valid_q          <= 1'b0;
            ptw_rsp_dirty_hit_q      <= 1'b0;
            ptw_rsp_data_q           <= 64'd0;
            cbo_state_q              <= CBO_IDLE;
            cbo_op_q                 <= 2'd0;
            cbo_pa_q                 <= 53'd0;
            cbo_rsp_valid_q          <= 1'b0;
            cbo_rdata_q              <= 64'd0;
            cbo_local_wb_sent_q      <= 1'b0;
            bus_req_first_q          <= 2'd0;
        end else begin
            // Issue #32: Rotate MSHR bus-request priority strictly on accepted MSHR bus grant
            if (!cbo_nc_rd_req && bus_req_mshr_found && bus_rd_req_ready_i) begin
                bus_req_first_q <= bus_req_mshr_idx + 2'd1;
            end

            // Stage M1 -> M2 Demand Load Pipeline Advance
            m2_l0_q.valid     <= load0_m1_launch;
            m2_l0_q.lq_idx    <= load0_req_lq_idx_i;
            m2_l0_q.pa        <= load0_req_pa_i;
            m2_l0_q.size      <= load0_req_size_i;
            m2_l0_q.sign_ext  <= load0_req_sign_ext_i;
            m2_l0_q.pnew      <= load0_req_pnew_i;
            m2_l0_q.rob_idx   <= load0_req_rob_idx_i;
            m2_l0_q.rob_epoch <= load0_req_rob_epoch_i;
            m2_l0_q.is_amo    <= load0_req_is_amo_i;

            m2_l1_q.valid     <= load1_m1_launch;
            m2_l1_q.lq_idx    <= load1_req_lq_idx_i;
            m2_l1_q.pa        <= load1_req_pa_i;
            m2_l1_q.size      <= load1_req_size_i;
            m2_l1_q.sign_ext  <= load1_req_sign_ext_i;
            m2_l1_q.pnew      <= load1_req_pnew_i;
            m2_l1_q.rob_idx   <= load1_req_rob_idx_i;
            m2_l1_q.rob_epoch <= load1_req_rob_epoch_i;
            m2_l1_q.is_amo    <= 1'b0;

            // Stage M1 -> M2 Store Drain Pipeline Advance
            store_m2_valid_q         <= store_m1_launch;
            store_m2_sq_idx_q        <= store_drain_sq_idx_i;
            store_m2_pa_q            <= store_drain_pa_i;
            store_m2_mask_q          <= store_drain_is_cbo_zero_i ? 8'hFF : store_drain_mask_i;
            store_m2_data_q          <= store_drain_is_cbo_zero_i ? 64'd0 : store_drain_data_i;
            store_m2_is_cbo_zero_q   <= store_drain_is_cbo_zero_i;
            store_m2_retry_backoff_q <= store_m2_need_retry;

            // Stage M1 -> M2 SC Acquire Pipeline Advance
            sc_m2_valid_q <= sc_m1_launch;
            sc_m2_pa_q    <= sc_acquire_pa_i;
            sc_m2_mask_q  <= sc_acquire_mask_i;
            sc_m2_data_q  <= sc_acquire_data_i;

            // Stage M1 -> M2 -> Rsp PTW Dirty Snoop Pipeline Advance
            ptw_m2_valid_q <= ptw_m1_launch;
            ptw_m2_pa_q    <= ptw_snoop_pa_i;
            if (ptw_m2_valid_q) begin
                ptw_rsp_valid_q     <= 1'b1;
                ptw_rsp_dirty_hit_q <= ptw_m2_dirty_hit;
                ptw_rsp_data_q      <= ptw_m2_data;
            end else begin
                ptw_rsp_valid_q <= 1'b0;
            end

            // WBB Victim Capture Pipeline Advance
            wbb_vic_capt_q <= wbb_vic_rd_launch;
            if (wbb_vic_rd_launch) begin
                wbb_vic_slot_q <= wbb_vic_next_slot;
                wbb_vic_way_q  <= wbb_vic_next_slot ? wbb_rd_way_q[1] : wbb_rd_way_q[0];
            end

            // Clean-All M2 Pipeline Advance
            clean_m2_valid_q <= clean_m1_launch;
            if (clean_m1_launch) begin
                clean_m2_set_q <= clean_set_q;
                clean_m2_way_q <= clean_way_q;
            end

            // Anti-starvation & AMO Lock (Issue #30: preserve amo_line_lock_q across flush
            // whenever the committed AMO store is still draining via store_drain_valid_i!)
            if (flush_valid_i) begin
                p3_bank_stall_q <= 1'b0;
                amo_line_lock_q <= amo_line_lock_q && store_drain_valid_i;
            end else begin
                p3_bank_stall_q <= load1_req_valid_i && bank_conflict_loads && l0_wins_bank;
            end
            if (SMP_COHERENCE_EN && sc_busy_q && !sc_res_valid_i) begin
                sc_aborted_q <= 1'b1;
            end

            // Bus Write In-Flight Tracking (exclude local CBO writeback which uses cbo_local_wb_sent_q)
            if (bus_wr_inflight_q) begin
                if (bus_wr_rsp_valid_i) bus_wr_inflight_q <= 1'b0;
            end else if (bus_wr_valid && !cbo_local_wb_req && bus_wr_req_ready_i) begin
                if (bus_wr_rsp_valid_i) begin
                    bus_wr_inflight_q <= 1'b0;
                end else begin
                    bus_wr_inflight_q      <= 1'b1;
                    bus_wr_inflight_slot_q <= bus_wr_slot;
                end
            end

            // Unified 2-Stage Sync-SRAM Snoop Pipeline (S0 -> S1 Rsp)
            if (snoop_s0_valid_q) begin
                snoop_s0_valid_q      <= 1'b0;
                snoop_rsp_valid_q     <= 1'b1;
                snoop_rsp_addr_q      <= snoop_s0_addr_q;
                snoop_rsp_has_data_q  <= snoop_s0_has_data;
                snoop_rsp_data_q      <= snoop_s0_data;
                snoop_rsp_was_dirty_q <= snoop_s0_was_dirty;
            end else if (snoop_rsp_valid_q && snoop_rsp_consume) begin
                snoop_rsp_valid_q <= 1'b0;
            end
            if (snoop_m1_launch) begin
                snoop_s0_valid_q <= 1'b1;
                snoop_s0_addr_q  <= eff_snoop_addr;
                snoop_s0_type_q  <= eff_snoop_type;
            end

            // S4-M3 Zicbom & Svpbmt NC/IO Serialized Maintenance FSM
            cbo_rsp_valid_q <= 1'b0;
            case (cbo_state_q)
                CBO_IDLE: begin
                    cbo_local_wb_sent_q <= 1'b0;
                    if (cbo_req_valid_i) begin
                        cbo_op_q <= cbo_req_op_i;
                        cbo_pa_q <= cbo_req_pa_i;
                        if (SMP_COHERENCE_EN) begin
                            cbo_state_q <= CBO_COH_REQ;
                        end else begin
                            cbo_state_q <= CBO_LOCAL_SNOOP;
                        end
                    end
                end
                CBO_COH_REQ: begin
                    if (coh_cbo_req_ready_i) begin
                        cbo_state_q <= CBO_COH_WAIT;
                    end
                end
                CBO_COH_WAIT: begin
                    if (coh_cbo_rsp_valid_i) begin
                        if (cbo_op_q == 2'd2) begin
                            cbo_state_q <= CBO_NC_RD_REQ;
                        end else begin
                            cbo_rsp_valid_q <= 1'b1;
                            cbo_state_q     <= CBO_IDLE;
                        end
                    end
                end
                CBO_LOCAL_SNOOP: begin
                    if (snoop_m1_launch) begin
                        cbo_state_q <= CBO_LOCAL_SWAIT;
                    end
                end
                CBO_LOCAL_SWAIT: begin
                    if (snoop_rsp_valid_q) begin
                        if (snoop_rsp_has_data_q) begin
                            cbo_local_wb_sent_q <= 1'b0;
                            cbo_state_q         <= CBO_LOCAL_WB;
                        end else if (cbo_op_q == 2'd2) begin
                            cbo_state_q <= CBO_NC_RD_REQ;
                        end else begin
                            cbo_rsp_valid_q <= 1'b1;
                            cbo_state_q     <= CBO_IDLE;
                        end
                    end
                end
                CBO_LOCAL_WB: begin
                    if (!cbo_local_wb_sent_q) begin
                        if (bus_wr_req_ready_i) begin
                            if (bus_wr_rsp_valid_i) begin
                                if (cbo_op_q == 2'd2) begin
                                    cbo_state_q <= CBO_NC_RD_REQ;
                                end else begin
                                    cbo_rsp_valid_q <= 1'b1;
                                    cbo_state_q     <= CBO_IDLE;
                                end
                            end else begin
                                cbo_local_wb_sent_q <= 1'b1;
                            end
                        end
                    end else if (bus_wr_rsp_valid_i) begin
                        cbo_local_wb_sent_q <= 1'b0;
                        if (cbo_op_q == 2'd2) begin
                            cbo_state_q <= CBO_NC_RD_REQ;
                        end else begin
                            cbo_rsp_valid_q <= 1'b1;
                            cbo_state_q     <= CBO_IDLE;
                        end
                    end
                end
                CBO_NC_RD_REQ: begin
                    if (bus_rd_req_ready_i) begin
                        cbo_state_q <= CBO_NC_RD_WAIT;
                    end
                end
                CBO_NC_RD_WAIT: begin
                    if (bus_rd_rsp_valid_i) begin
                        cbo_rdata_q     <= bus_rd_rsp_data_i[cbo_pa_q[5:3]*64 +: 64];
                        cbo_rsp_valid_q <= 1'b1;
                        cbo_state_q     <= CBO_IDLE;
                    end
                end
                default: cbo_state_q <= CBO_IDLE;
            endcase

            // 2-Cycle Multi-Beat Refill & Response FIFO
            if (!refill_busy_q) begin
                if (!refill_beat0_active) begin
                    if (refill_arriving) begin
                        rsp_fifo_tail_q  <= rsp_fifo_tail_q + 2'd1;
                        rsp_fifo_count_q <= rsp_fifo_count_q + 3'd1;
                    end
                end else if (beat0_fifo_fire) begin
                    refill_busy_q     <= 1'b1;
                    refill_tag_q      <= beat0_m_idx;
                    refill_data_q     <= beat0_data;
                    refill_state_q    <= rsp_fifo_q[rsp_fifo_head_q].state;
                    refill_has_data_q <= beat0_has_data;
                    rsp_fifo_head_q   <= rsp_fifo_head_q + 2'd1;

                    if (refill_arriving) begin
                        rsp_fifo_tail_q <= rsp_fifo_tail_q + 2'd1;
                    end else begin
                        rsp_fifo_count_q <= rsp_fifo_count_q - 3'd1;
                    end
                end else if (beat0_bypass_fire) begin
                    refill_busy_q     <= 1'b1;
                    refill_tag_q      <= beat0_m_idx;
                    refill_data_q     <= bus_rd_rsp_data_i;
                    refill_state_q    <= eff_rsp_state;
                    refill_has_data_q <= eff_rsp_has_data;
                end
            end else begin
                refill_busy_q <= 1'b0;
                if (!beat1_reissue) begin
                    if (SMP_COHERENCE_EN && !refill_has_data_q) begin
                        if (mshr_q[refill_tag_q].is_sc && sc_busy_q && (refill_tag_q == sc_mshr_idx_q)) begin
                            sc_busy_q    <= 1'b0;
                            sc_aborted_q <= 1'b0;
                        end else if (mshr_q[refill_tag_q].is_amo && !flush_valid_i && (mshr_q[refill_tag_q].waiter_mask != 16'd0)) begin
                            amo_line_lock_q <= 1'b1;
                            amo_lock_addr_q <= mshr_q[refill_tag_q].line_addr;
                            amo_lock_way_q  <= mshr_q[refill_tag_q].upgrade_way;
                        end
                    end else begin
                        if (SMP_COHERENCE_EN && mshr_q[refill_tag_q].is_sc && sc_busy_q && (refill_tag_q == sc_mshr_idx_q)) begin
                            sc_busy_q    <= 1'b0;
                            sc_aborted_q <= 1'b0;
                        end
                        if (SMP_COHERENCE_EN && mshr_q[refill_tag_q].is_amo && !flush_valid_i && (mshr_q[refill_tag_q].waiter_mask != 16'd0)) begin
                            amo_line_lock_q <= 1'b1;
                            amo_lock_addr_q <= mshr_q[refill_tag_q].line_addr;
                            amo_lock_way_q  <= mshr_q[refill_tag_q].victim_way;
                        end
                    end
                end

                if (refill_arriving) begin
                    rsp_fifo_tail_q  <= rsp_fifo_tail_q + 2'd1;
                    rsp_fifo_count_q <= rsp_fifo_count_q + 3'd1;
                end
            end

            // Store Drain AMO Unlock & SC Alloc Tracking (Errata E2: unlock on WBB hit too)
            if ((store_m2_wr_fire || store_m2_wbb_fire) && SMP_COHERENCE_EN && amo_line_lock_q && eq50_tree(store_m2_line, amo_lock_addr_q)) begin
                amo_line_lock_q <= 1'b0;
            end
            if (sc_alloc_fire) begin
                sc_busy_q      <= 1'b1;
                sc_mshr_idx_q  <= mshr_free_slot;
                sc_aborted_q   <= 1'b0;
                sc_pend_pa_q   <= sc_m2_pa_q;
                sc_pend_mask_q <= sc_m2_mask_q;
                sc_pend_data_q <= sc_m2_data_q;
            end

            // AMO Hit Line Lock (M2)
            if (m2_l0_hit_ok && m2_l0_cache_hit && SMP_COHERENCE_EN && m2_l0_q.is_amo) begin
                amo_line_lock_q <= 1'b1;
                amo_lock_addr_q <= m2_l0_line;
                amo_lock_way_q  <= p0_hit_way;
            end

            // Clean-All Maintenance FSM
            case (clean_state_q)
                CLEAN_IDLE: begin
                    if (dcache_clean_all_req_i) begin
                        clean_state_q <= SMP_COHERENCE_EN ? CLEAN_DRAIN : CLEAN_SWEEP;
                        clean_set_q   <= 6'd0;
                        clean_way_q   <= 2'd0;
                    end
                end
                CLEAN_SWEEP: begin
                    if (clean_m2_valid_q || sram_m1_global_stall || snoop_m1_launch || snoop_s0_valid_q) begin
                        // Hold while clean_m2 or snoop/refill/WBB-victim completes
                    end else if (clean_cur_is_dirty) begin
                        if (clean_m1_launch) begin
                            if (clean_way_q == 2'd3) begin
                                clean_way_q <= 2'd0;
                                if (clean_set_q == 6'(L1D_SETS_PARAM - 1)) clean_state_q <= CLEAN_DRAIN;
                                else clean_set_q <= clean_set_q + 6'd1;
                            end else begin
                                clean_way_q <= clean_way_q + 2'd1;
                            end
                        end
                    end else begin
                        if (clean_way_q == 2'd3) begin
                            clean_way_q <= 2'd0;
                            if (clean_set_q == 6'(L1D_SETS_PARAM - 1)) clean_state_q <= CLEAN_DRAIN;
                            else clean_set_q <= clean_set_q + 6'd1;
                        end else begin
                            clean_way_q <= clean_way_q + 2'd1;
                        end
                    end
                end
                CLEAN_DRAIN: begin
                    if ((wbb_free_count == 2'd2) && !bus_wr_inflight_q && (mshr_free_count == 3'd4) &&
                        !refill_busy_q && (rsp_fifo_count_q == 3'd0) && !clean_m2_valid_q &&
                        !wbb_vic_capt_q && !wbb_any_data_pend) begin
                        clean_state_q <= CLEAN_DONE;
                    end
                end
                CLEAN_DONE: begin
                    if (!dcache_clean_all_req_i) clean_state_q <= CLEAN_IDLE;
                end
            endcase
        end
    end

`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
        if (!rst_i) begin
            if ((m2_l0_alloc_new || m2_l0_alloc_upg) && (mshr_free_count == 0)) begin
                $fatal(1, "[L1D ASSERTION FAILED] MSHR overflowed on load0!");
            end
            if (m2_l1_alloc_new && (mshr_free_count == 0)) begin
                $fatal(1, "[L1D ASSERTION FAILED] MSHR overflowed on load1!");
            end
            if (m2_l0_alloc_new && p0_victim_is_dirty && (wbb_avail_count == 0)) begin
                $fatal(1, "[L1D ASSERTION FAILED] WBB load0 allocation overflowed!");
            end
            if (m2_l1_alloc_new && m2_l1_victim_is_dirty && (wbb_avail_count == 0)) begin
                $fatal(1, "[L1D ASSERTION FAILED] WBB load1 allocation overflowed!");
            end
            if (store_m2_alloc_miss && p0_victim_is_dirty && (wbb_avail_count == 0)) begin
                $fatal(1, "[L1D ASSERTION FAILED] WBB store allocation overflowed!");
            end
            if (ptw_m2_valid_q && ptw_in_wbb && wbb_data_pend_q[ptw_wbb_idx]) begin
                $fatal(1, "[L1D ASSERTION FAILED] ptw_m2_valid_q matched WBB slot %0d while wbb_data_pend_q=1!", ptw_wbb_idx);
            end
            if (snoop_s0_valid_q && snoop_wbb_hit && wbb_data_pend_q[snoop_wbb_idx]) begin
                $fatal(1, "[L1D ASSERTION FAILED] snoop_s0_valid_q matched WBB slot %0d while wbb_data_pend_q=1!", snoop_wbb_idx);
            end
            if (pf_m1_launch && !is_dram_pa({pf_q_head_line, 6'd0}, DRAM_SIZE)) begin
                $fatal(1, "[L1D ASSERTION FAILED] Prefetch launched to non-DRAM PA 0x%014x!", {pf_q_head_line, 6'd0});
            end
            if (pf_m1_launch && pmp_any_sub4k_i) begin
                $fatal(1, "[L1D ASSERTION FAILED] Prefetch launched while pmp_any_sub4k_i=1!");
            end
            if (pf_m2_alloc_elig && pmp_any_sub4k_i) begin
                $fatal(1, "[L1D ASSERTION FAILED] Prefetch MSHR alloc eligible while pmp_any_sub4k_i=1!");
            end
            if (pf_m2_valid_q && (m2_l0_q.valid || store_m2_valid_q || sc_m2_valid_q || ptw_m2_valid_q || snoop_s0_valid_q)) begin
                $fatal(1, "[L1D ASSERTION FAILED] pf_m2_valid_q overlapped with another P0 M2 user!");
            end
            if (pf_m2_valid_q && p0_alloc_miss && p0_victim_is_dirty && (wbb_avail_count == 0)) begin
                $fatal(1, "[L1D ASSERTION FAILED] WBB prefetch allocation overflowed!");
            end
            if (pf_enq_en && pf_cand1_ok && (pf_cand1_line[49:6] != pf_tr_line[49:6])) begin
                $fatal(1, "[L1D ASSERTION FAILED] Prefetch cand1 crossed 4 KiB page boundary!");
            end
            if (pf_enq_en && pf_cand2_ok && (pf_cand2_line[49:6] != pf_tr_line[49:6])) begin
                $fatal(1, "[L1D ASSERTION FAILED] Prefetch cand2 crossed 4 KiB page boundary!");
            end
            // Errata E2: AMO-locked way/line must NEVER be selected for eviction or evicted into WBB
            if (SMP_COHERENCE_EN && amo_line_lock_q) begin
                if (p0_alloc_miss && (p0_m2_set == amo_lock_addr_q[5:0]) && (p0_victim_way == amo_lock_way_q)) begin
                    $fatal(1, "[L1D ASSERTION FAILED] E2 violation: P0 miss evicted AMO-locked way %0d in set %0d!",
                           amo_lock_way_q, amo_lock_addr_q[5:0]);
                end
                if (m2_l1_alloc_new && (m2_l1_set == amo_lock_addr_q[5:0]) && (m2_l1_victim_way == amo_lock_way_q)) begin
                    $fatal(1, "[L1D ASSERTION FAILED] E2 violation: L1 miss evicted AMO-locked way %0d in set %0d!",
                           amo_lock_way_q, amo_lock_addr_q[5:0]);
                end
                if (wbb_alloc_fire && (wbb_alloc_line_addr == amo_lock_addr_q)) begin
                    $fatal(1, "[L1D ASSERTION FAILED] E2 violation: AMO-locked line 0x%014x evicted into WBB!",
                           {amo_lock_addr_q, 6'd0});
                end
            end
            // S4-M3 P0: Prefetcher / MSHR / WBB must NEVER overlap with CBO NC read or local writeback
            if ((cbo_state_q == CBO_NC_RD_WAIT) && (mshr_free_count != 3'd4)) begin
                $fatal(1, "[L1D ASSERTION FAILED] S4-M3 P0 violation: CBO_NC_RD_WAIT with mshr_free_count=%0d (expected 4)!",
                       mshr_free_count);
            end
            if ((cbo_state_q == CBO_LOCAL_WB) && bus_wr_inflight_q) begin
                $fatal(1, "[L1D ASSERTION FAILED] S4-M3 P0 violation: CBO_LOCAL_WB overlapped with bus_wr_inflight_q=1!");
            end
        end
    end
`endif

endmodule

`endif // FURSOY_S1_L1D_SV
