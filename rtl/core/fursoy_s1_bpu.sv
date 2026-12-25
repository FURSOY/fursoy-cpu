`ifndef FURSOY_S1_BPU_SV
`define FURSOY_S1_BPU_SV

// =============================================================================
// Fursoy Slice-3A Branch Prediction Subsystem (BPU) — 1-Cycle Sync SRAM
// =============================================================================
// Integrates (docs/architecture/slice3-v1.md §2 I1/I4/I6, §3.2.4):
// - 16-Entry 2-Way Flop uBTB (8 sets x 2 ways) queried in F0 for 0-cycle
//   next-line taken redirects on hot loops.
// - 512-Entry Sync-SRAM BTB (256 sets x 2 ways x 128b, fursoy_sram_1r1w_256x256)
//   with RVC-ready 3-bit halfword-slot offset (slot_hw[2:0]) + is_rvc flag (I4).
// - Sync-SRAM TAGE-Lite Direction Predictor (T0 1024x4b + T1..T4 256x32b
//   banked 2-slot 1R1W SRAMs = 512 entries/table, mirrored fetch+train banks,
//   with valid + useful bits packed directly inside 16-bit SRAM slots and
//   256-cycle hardware reset scrubber + idle-cycle aging).
// - 64-Entry Sync-SRAM Indirect Branch Predictor (fursoy_sram_1r1w_64x80).
// - Compact Linked-Node Pointer + TOS-Undo RAS Checkpointing (32-node circular
//   speculative linked RAS + 32x74b fetch-side + 16x74b rename checkpoints +
//   16-entry architectural commit RAS; reclaims ~45k DFFs vs full-array copies).
// - 1-cycle F1 backing prediction override (f1_override_valid_o / target_o)
//   when backing sync-SRAM BTB+TAGE+RAS+IBP disagrees with F0 uBTB steering.
// - 2-stage pipelined sync-SRAM RMW training (T0 read -> T1 compute -> T2 write)
//   with 1-entry forwarding bypass; zero SRAM-launch-to-capture combinational loops.
// =============================================================================

`include "fursoy_s1_pkg.sv"
`include "fursoy_s3_sram_macros.sv"

/* verilator lint_off UNUSEDSIGNAL */
module fursoy_s1_bpu
    import fursoy_s1_pkg::*;
#(
    /* verilator lint_off UNUSEDPARAM */
    parameter bit INDEXED_RAS_CHKPT = 1'b1
    /* verilator lint_on UNUSEDPARAM */
) (
    input  logic              clk_i,
    input  logic              rst_i,

    // -------------------------------------------------------------------------
    // Stage F0 Launch & uBTB Fast Prediction Interface
    // -------------------------------------------------------------------------
    input  logic [63:0]       fetch_pc_i,           // F0/F1 fetch block PC
    input  logic              fetch_lookup_valid_i, // Launching valid fetch into F1/F2
    input  logic              bpu_pipe_flush_i,     // Flush in-flight F1 BPU stage (any_redirect)

    // 0-Cycle F0 uBTB Next-Line Redirect (active when fetch_pc_i hits uBTB)
    output logic              ubtb_redirect_o,
    output logic [63:0]       ubtb_target_o,
    output logic              ubtb_slot_o,

    // 1-Cycle F1 Backing Sync-SRAM Override (when backing BPU disagrees with F0 uBTB)
    output logic              f1_override_valid_o,
    output logic [63:0]       f1_override_target_o,
    output logic              f1_pred_valid_o,

    // -------------------------------------------------------------------------
    // Stage F1 Authoritative Prediction Outputs (1 cycle after fetch_lookup_valid_i)
    // -------------------------------------------------------------------------
    output logic              pred_redirect_o,      // Backing BPU predicted taken
    output logic [63:0]       pred_target_o,        // Backing BPU predicted target
    output logic              pred_slot_o,          // Which slot predicted taken (0 or 1)

    // Slot 0 Metadata
    output logic              slot0_btb_hit_o,
    output logic              slot0_pred_taken_o,
    output logic [63:0]       slot0_pred_target_o,
    output branch_type_t      slot0_br_type_o,
    output logic [1:0]        slot0_slot_hw_o,
    output ghr_t              slot0_pre_ghr_o,
    output ras_chkpt_t        slot0_ras_chkpt_o,
    output ras_chkpt_id_t     slot0_ras_id_o,
    output tage_csr_bundle_t  slot0_csr_chkpt_o,

    // Slot 1 Metadata
    output logic              slot1_btb_hit_o,
    output logic              slot1_pred_taken_o,
    output logic [63:0]       slot1_pred_target_o,
    output branch_type_t      slot1_br_type_o,
    output logic [1:0]        slot1_slot_hw_o,
    output ghr_t              slot1_pre_ghr_o,
    output ras_chkpt_t        slot1_ras_chkpt_o,
    output ras_chkpt_id_t     slot1_ras_id_o,
    output tage_csr_bundle_t  slot1_csr_chkpt_o,

    // -------------------------------------------------------------------------
    // Early Stage F3 JAL Correction Interface
    // -------------------------------------------------------------------------
    input  logic              early_jal_valid_i,
    input  ghr_t              early_jal_restore_ghr_i,
    input  ras_chkpt_t        early_jal_restore_ras_i,
    input  ras_chkpt_id_t     early_jal_restore_ras_id_i,
    input  tage_csr_bundle_t  early_jal_restore_csr_i,

    // -------------------------------------------------------------------------
    // Branch Checkpoint Allocation at Rename (from M1 Substrate)
    // -------------------------------------------------------------------------
    input  logic              chkpt_alloc_valid0_i,
    input  chkpt_idx_t        chkpt_alloc_id0_i,
    input  ghr_t              chkpt_alloc_ghr0_i,
    input  ras_chkpt_t        chkpt_alloc_ras0_i,
    input  ras_chkpt_id_t     chkpt_alloc_ras_id0_i,
    input  tage_csr_bundle_t  chkpt_alloc_csr0_i,

    input  logic              chkpt_alloc_valid1_i,
    input  chkpt_idx_t        chkpt_alloc_id1_i,
    input  ghr_t              chkpt_alloc_ghr1_i,
    input  ras_chkpt_t        chkpt_alloc_ras1_i,
    input  ras_chkpt_id_t     chkpt_alloc_ras_id1_i,
    input  tage_csr_bundle_t  chkpt_alloc_csr1_i,

    // -------------------------------------------------------------------------
    // Backend Resolution & Recovery Interface (Port 0 EX/WB)
    // -------------------------------------------------------------------------
    input  logic              recover_valid_i,
    input  chkpt_idx_t        recover_chkpt_id_i,
    input  logic              recover_actual_taken_i,
    input  logic [63:0]       recover_actual_target_i,

    // Full Flush (Traps, Interrupts, System Serialization)
    input  logic              flush_valid_i,

    // Predictor Training / Update from Committed Control-Flow
    input  logic              train_valid_i,
    input  logic [63:0]       train_pc_i,
    input  logic              train_actual_taken_i,
    input  logic [63:0]       train_actual_target_i,
    input  branch_type_t      train_br_type_i,
    input  ghr_t              train_ghr_i,
    input  logic              train_is_rvc_i,

    // Architectural Commit History Interface
    input  logic              commit_valid0_i,
    input  logic [63:0]       commit_pc0_i,
    input  branch_type_t      commit_br_type0_i,
    input  logic              commit_taken0_i,
    input  logic              commit_is_rvc0_i,
    input  logic              commit_valid1_i,
    input  logic [63:0]       commit_pc1_i,
    input  branch_type_t      commit_br_type1_i,
    input  logic              commit_taken1_i,
    input  logic              commit_is_rvc1_i,

    // -------------------------------------------------------------------------
    // Diagnostic / Verification Probes
    // -------------------------------------------------------------------------
    output logic              slot0_tage_pred_o,
    output logic              slot1_tage_pred_o,
    output logic [2:0]        slot0_tage_prov_o,
    output logic [2:0]        slot0_tage_alt_o,
    output logic              slot0_tage_alt_used_o,
    output logic [2:0]        slot1_tage_prov_o,
    output logic [2:0]        slot1_tage_alt_o,
    output logic              slot1_tage_alt_used_o,

    // -------------------------------------------------------------------------
    // Performance Event Probes
    // -------------------------------------------------------------------------
    output logic              event_btb_hit_o,
    output logic              event_btb_miss_o,
    output logic              event_cond_pred_o,
    output logic              event_ras_call_o,
    output logic              event_ras_ret_o
);

    // =========================================================================
    // 1. Packed Entry Formats (RVC-Ready Invariant I4)
    // =========================================================================
    localparam int BTB_TAG_W = 52; // S4-M2: PC[63:12] for 512-set BTB

    // 128-bit RVC-ready BTB SRAM entry (2 ways x 128b = 256b per set)
    // slot_hw[2:0] encodes halfword offset PC[3:1]; in Slice-3A slot_hw = {1'b0, pc[2], 1'b0}
    typedef struct packed {
        logic [4:0]           rsv;     // [127:123] reserved (0)
        logic                 is_rvc;  // [122]     RVC 16-bit flag
        logic [2:0]           slot_hw; // [121:119] 3-bit halfword-slot offset (I4)
        branch_type_t         br_type; // [118:116]
        logic [BTB_TAG_W-1:0] tag;     // [115:64]
        logic [63:0]          target;  // [63:0]
    } btb_sram_entry_t; // Exact 128 bits

    // 16-bit TAGE SRAM slot entry (2 slots x 16b = 32b per set)
    // Valid and useful (u) bits are packed directly in SRAM (reclaims 4,096 DFFs!).
    typedef struct packed {
        logic        rsv;   // [15]
        logic        valid; // [14]
        logic        u;     // [13]
        logic [9:0]  tag;   // [12:3] T1/T2 use [7:0], T3 uses [8:0], T4 uses [9:0]
        logic [2:0]  ctr;   // [2:0]
    } tage_sram_slot_t; // Exact 16 bits

    // 32-Entry 2-Way Flop uBTB (16 sets x 2 ways) for 0-cycle F0 redirects
    localparam int UBTB_SETS  = 16;
    localparam int UBTB_WAYS  = 2;
    localparam int UBTB_TAG_W = 57; // PC[63:7]
    typedef struct packed {
        logic [UBTB_TAG_W-1:0] tag;
        logic [63:0]           target;
        branch_type_t          br_type;
        logic [2:0]            slot_hw;
        logic                  is_rvc;
    } ubtb_payload_t;

    logic [UBTB_SETS-1:0][UBTB_WAYS-1:0] ubtb_valid_q;   // 32 DFFs (reset)
    ubtb_payload_t                       ubtb_data_q [UBTB_SETS][UBTB_WAYS]; // cold payload (no reset)
    logic [UBTB_SETS-1:0]                ubtb_plru_q;    // 16 DFFs (reset)

    // 1-entry registered uBTB write buffer (decouples ubtb_data_q from F1 SRAM launch!)
    logic          ubtb_wb_valid_q;
    logic          ubtb_wb_set_valid_q;
    logic [3:0]    ubtb_wb_set_q;
    logic          ubtb_wb_way_q;
    ubtb_payload_t ubtb_wb_data_q;

    // 64-Entry Direct-Mapped Flop Conditional-Branch Hint Table for F0 Speculative GHR Advance
    // Records BTB-resident conditional slots per 8B fetch block so back-to-back NT and dual-slot
    // conditional fetches index F0 TAGE/IBP SRAMs with the exact GHR/CSR that F1 exports.
    localparam int NT_HINT_SETS  = 64;
    localparam int NT_HINT_TAG_W = 10; // PC[18:9]
    logic [NT_HINT_SETS-1:0]  nt_hint_valid_q;                  // 64 DFFs (reset)
    logic [NT_HINT_TAG_W-1:0] nt_hint_tag_q [NT_HINT_SETS];     // cold payload (no reset)
    logic [NT_HINT_SETS-1:0]  nt_hint_s0_q;                     // cold payload (no reset)
    logic [NT_HINT_SETS-1:0]  nt_hint_s1_q;                     // cold payload (no reset)

    // 1-entry registered nt_cond_hint write buffer (decouples 64-entry array from F1 SRAM launch!)
    logic                     nt_wb_valid_q;
    logic                     nt_wb_set_valid_q;
    logic [5:0]               nt_wb_set_q;
    logic [NT_HINT_TAG_W-1:0] nt_wb_tag_q;
    logic                     nt_wb_s0_q;
    logic                     nt_wb_s1_q;

    // In-order commit pairing tracker for same-8B dual-slot conditional/indirect branches:
    // preserves sequential GHR in chkpt_ghr_table while training Slot 1 with block-entry GHR/CSR.
    logic                     last_s0_cond_valid_q;
    logic [60:0]              last_s0_cond_blk_q;
    ghr_t                     last_s0_cond_ghr_q;
    tage_csr_bundle_t         last_s0_cond_csr_q;

    // Compact Flop Valid / PLRU Bitmaps for BTB & 128-Entry IBP
    logic [BTB_SETS-1:0][BTB_WAYS-1:0] btb_valid_q; // 512 DFFs
    logic [BTB_SETS-1:0]               btb_plru_q;  // 256 DFFs
    logic [127:0]                      ibp_valid_q; // 128 DFFs

    // TAGE T1..T4 Hardware Reset Scrubber (512 sets) + Idle-Cycle Aging + Adaptive use_alt_on_na
    logic        sram_scrub_done_q;
    logic [8:0]  sram_scrub_idx_q;
    logic [18:0] branch_retire_cnt_q;
    logic [8:0]  aging_set_q;
    logic        aging_pending_q;
    logic        aging_rd_q;
    logic [3:0]  use_alt_on_na_q; // 4-bit saturating counter (reset 8): >=8 uses alt on weak new alloc

    // =========================================================================
    // 2. Linked-Node Pointer + TOS-Undo RAS Checkpointing (Reclaims ~45k DFFs)
    // =========================================================================
    localparam int RAS_NODES = 32;
    typedef struct packed {
        logic [63:0] addr;
        logic [4:0]  prev_idx;
    } ras_node_t; // 69 bits

    typedef struct packed {
        logic [4:0]  node_idx;
        logic [4:0]  prev_idx;
        logic [4:0]  depth;
        logic [63:0] tos_val;
    } ras_ptr_chkpt_t; // 79 bits

    ras_node_t      ras_node_q [RAS_NODES];               // 2,208 DFFs (no reset)
    logic [4:0]     ras_cur_node_q;
    logic [4:0]     ras_cur_prev_q;
    logic [4:0]     ras_cur_depth_q;
    logic [63:0]    ras_top_val_q;
    logic [4:0]     ras_node_alloc_q;

    // 1-entry registered write buffers decoupling SRAM-launch from 2,208-DFF ras_node_q & 2,368-DFF ras_chkpt_meta_q
    logic           ras_wb_valid_q;
    logic [4:0]     ras_wb_idx_q;
    logic [63:0]    ras_wb_addr_q;
    logic [4:0]     ras_wb_prev_q;

    logic           ras_chkpt_wb_valid_q;
    ras_chkpt_id_t  ras_chkpt_wb_id_q;
    ras_ptr_chkpt_t ras_chkpt_wb_meta_q;

    ras_ptr_chkpt_t ras_chkpt_meta_q [RAS_CHKPT_ENTRIES]; // 2,368 DFFs (slot 0 reset only)
    ras_ptr_chkpt_t chkpt_ras_meta_q [NUM_CHECKPOINTS];   // 1,184 DFFs (no reset)
    ras_chkpt_id_t  ras_cur_id_q;
    ras_chkpt_id_t  ras_alloc_id_q;

    // 1-entry forwarding helper for ras_chkpt_meta_q reads
    function automatic ras_ptr_chkpt_t read_ras_chkpt(input ras_chkpt_id_t id);
        if (ras_chkpt_wb_valid_q && (id == ras_chkpt_wb_id_q)) return ras_chkpt_wb_meta_q;
        else                                                   return ras_chkpt_meta_q[id];
    endfunction

    // Rename GHR/CSR checkpoint tables (written on alloc before read -> no reset needed)
    ghr_t             chkpt_ghr_table [NUM_CHECKPOINTS];
    tage_csr_bundle_t chkpt_csr_table [NUM_CHECKPOINTS];

    // Live Speculative History:
    // - ghr_q / csr_q: authoritative F1-verified history (exports slot0/1_pre_ghr_o & checkpoints)
    // - f0_csr_q: speculative F0 lookup CSR bundle (1 fetch ahead for back-to-back SRAM indexing)
    ghr_t             ghr_q;
    tage_csr_bundle_t csr_q;
    tage_csr_bundle_t f0_csr_q;

    // Architectural Commit History (16-entry circular RAS for exact trap flush)
    ghr_t              arch_ghr_q;
    tage_csr_bundle_t  arch_csr_q;
    logic [15:0][63:0] arch_ras_array_q; // cold payload (no reset; gated by arch_ras_depth_q)
    logic [3:0]        arch_ras_tos_q;
    logic [4:0]        arch_ras_depth_q;

    function automatic ras_chkpt_id_t next_ras_alloc_id(input ras_chkpt_id_t id);
        if (id == RAS_CHKPT_IDX_W'(RAS_CHKPT_ENTRIES - 1)) begin
            return RAS_CHKPT_IDX_W'(1);
        end else begin
            return id + RAS_CHKPT_IDX_W'(1);
        end
    endfunction

    // =========================================================================
    // 3. Fast Carry-Select Incrementers & CSR Folding / Hashing Functions
    // =========================================================================
    // 3-level 4x4x4 CLA incrementers with (* keep *) on group-propagate wires (~0.36 ns vs 1.78 ns)
    (* keep *) logic [15:0] f0_inc_g4,  c0_inc_g4,  c1_inc_g4;
    (* keep *) logic [3:0]  f0_inc_g16, c0_inc_g16, c1_inc_g16;
    logic [61:0] f0_inc_out, c0_inc_out, c1_inc_out;

    always_comb begin
        logic [61:0] v_f0, v_c0, v_c1;
        v_f0 = {1'b0, fetch_pc_i[63:3]};
        v_c0 = commit_pc0_i[63:2];
        v_c1 = commit_pc1_i[63:2];
        for (int i = 0; i < 15; i++) begin
            f0_inc_g4[i] = &v_f0[i*4 +: 4];
            c0_inc_g4[i] = &v_c0[i*4 +: 4];
            c1_inc_g4[i] = &v_c1[i*4 +: 4];
        end
        f0_inc_g4[15] = &v_f0[61:60];
        c0_inc_g4[15] = &v_c0[61:60];
        c1_inc_g4[15] = &v_c1[61:60];
        for (int j = 0; j < 4; j++) begin
            f0_inc_g16[j] = &f0_inc_g4[j*4 +: 4];
            c0_inc_g16[j] = &c0_inc_g4[j*4 +: 4];
            c1_inc_g16[j] = &c1_inc_g4[j*4 +: 4];
        end
        for (int b = 0; b < 62; b++) begin
            int g4i, g16i;
            logic f_c16, f_c4, f_c1, a_c16, a_c4, a_c1, b_c16, b_c4, b_c1;
            g4i  = b / 4;
            g16i = b / 16;
            f_c16 = (g16i == 0) ? 1'b1 : (g16i == 1) ? f0_inc_g16[0] : (g16i == 2) ? (f0_inc_g16[0] & f0_inc_g16[1]) : (f0_inc_g16[0] & f0_inc_g16[1] & f0_inc_g16[2]);
            f_c4  = ((g4i % 4) == 0) ? 1'b1 : ((g4i % 4) == 1) ? f0_inc_g4[g16i*4] : ((g4i % 4) == 2) ? (f0_inc_g4[g16i*4] & f0_inc_g4[g16i*4+1]) : (f0_inc_g4[g16i*4] & f0_inc_g4[g16i*4+1] & f0_inc_g4[g16i*4+2]);
            f_c1  = ((b % 4) == 0) ? 1'b1 : ((b % 4) == 1) ? v_f0[g4i*4] : ((b % 4) == 2) ? (v_f0[g4i*4] & v_f0[g4i*4+1]) : (v_f0[g4i*4] & v_f0[g4i*4+1] & v_f0[g4i*4+2]);
            f0_inc_out[b] = v_f0[b] ^ (f_c16 & f_c4 & f_c1);

            a_c16 = (g16i == 0) ? 1'b1 : (g16i == 1) ? c0_inc_g16[0] : (g16i == 2) ? (c0_inc_g16[0] & c0_inc_g16[1]) : (c0_inc_g16[0] & c0_inc_g16[1] & c0_inc_g16[2]);
            a_c4  = ((g4i % 4) == 0) ? 1'b1 : ((g4i % 4) == 1) ? c0_inc_g4[g16i*4] : ((g4i % 4) == 2) ? (c0_inc_g4[g16i*4] & c0_inc_g4[g16i*4+1]) : (c0_inc_g4[g16i*4] & c0_inc_g4[g16i*4+1] & c0_inc_g4[g16i*4+2]);
            a_c1  = ((b % 4) == 0) ? 1'b1 : ((b % 4) == 1) ? v_c0[g4i*4] : ((b % 4) == 2) ? (v_c0[g4i*4] & v_c0[g4i*4+1]) : (v_c0[g4i*4] & v_c0[g4i*4+1] & v_c0[g4i*4+2]);
            c0_inc_out[b] = v_c0[b] ^ (a_c16 & a_c4 & a_c1);

            b_c16 = (g16i == 0) ? 1'b1 : (g16i == 1) ? c1_inc_g16[0] : (g16i == 2) ? (c1_inc_g16[0] & c1_inc_g16[1]) : (c1_inc_g16[0] & c1_inc_g16[1] & c1_inc_g16[2]);
            b_c4  = ((g4i % 4) == 0) ? 1'b1 : ((g4i % 4) == 1) ? c1_inc_g4[g16i*4] : ((g4i % 4) == 2) ? (c1_inc_g4[g16i*4] & c1_inc_g4[g16i*4+1]) : (c1_inc_g4[g16i*4] & c1_inc_g4[g16i*4+1] & c1_inc_g4[g16i*4+2]);
            b_c1  = ((b % 4) == 0) ? 1'b1 : ((b % 4) == 1) ? v_c1[g4i*4] : ((b % 4) == 2) ? (v_c1[g4i*4] & v_c1[g4i*4+1]) : (v_c1[g4i*4] & v_c1[g4i*4+1] & v_c1[g4i*4+2]);
            c1_inc_out[b] = v_c1[b] ^ (b_c16 & b_c4 & b_c1);
        end
    end

    wire [63:0] f0_seq_pc_fast = {f0_inc_out[60:0], 3'b000};
    // S3B-M1: RVC-aware +2/+4 architectural commit RAS return PC using existing CLA incrementer
    wire [63:0] c0_pc_p4_fast  = commit_is_rvc0_i
                               ? (commit_pc0_i[1] ? {c0_inc_out, 2'b00} : {commit_pc0_i[63:2], 2'b10})
                               : {c0_inc_out, commit_pc0_i[1:0]};
    wire [63:0] c1_pc_p4_fast  = commit_is_rvc1_i
                               ? (commit_pc1_i[1] ? {c1_inc_out, 2'b00} : {commit_pc1_i[63:2], 2'b10})
                               : {c1_inc_out, commit_pc1_i[1:0]};

    function automatic logic [2:0] sat_upd3(input logic [2:0] c, input logic up);
        if (up) return (c == 3'd7) ? 3'd7 : (c + 3'd1);
        else    return (c == 3'd0) ? 3'd0 : (c - 3'd1);
    endfunction

    // Balanced 3-level 58-bit equality tree for uBTB tag compare
    function automatic logic eq58_tree(input logic [57:0] a, input logic [57:0] b);
        logic [57:0] x;
        logic [14:0] g1;
        logic [3:0]  g2;
        x = ~(a ^ b);
        for (int i = 0; i < 14; i++) g1[i] = &x[i*4 +: 4];
        g1[14] = &x[57:56];
        g2[0] = &g1[3:0];
        g2[1] = &g1[7:4];
        g2[2] = &g1[11:8];
        g2[3] = &g1[14:12];
        return &g2;
    endfunction

    // Balanced 3-level 53-bit equality tree (breaks Yosys linear comparator chain)
    function automatic logic eq53_tree(input logic [52:0] a, input logic [52:0] b);
        logic [52:0] x;
        logic [13:0] g1;
        logic [3:0]  g2;
        x = ~(a ^ b);
        for (int i = 0; i < 13; i++) g1[i] = &x[i*4 +: 4];
        g1[13] = x[52];
        g2[0] = &g1[3:0];
        g2[1] = &g1[7:4];
        g2[2] = &g1[11:8];
        g2[3] = &g1[13:12];
        return &g2;
    endfunction

    function automatic logic [8:0] update_csr_9(
        input logic [8:0] csr_curr, input logic b, input logic ghr_out, input int L
    );
        logic [8:0] rot, out_mask;
        rot = {csr_curr[7:0], csr_curr[8]};
        out_mask = '0;
        out_mask[L % 9] = ghr_out;
        return rot ^ {8'd0, b} ^ out_mask;
    endfunction

    function automatic logic [7:0] update_csr_8(
        input logic [7:0] csr_curr, input logic b, input logic ghr_out, input int L
    );
        logic [7:0] rot, out_mask;
        rot = {csr_curr[6:0], csr_curr[7]};
        out_mask = '0;
        out_mask[L % 8] = ghr_out;
        return rot ^ {7'd0, b} ^ out_mask;
    endfunction

    function automatic logic [9:0] update_csr_10(
        input logic [9:0] csr_curr, input logic b, input logic ghr_out, input int L
    );
        logic [9:0] rot, out_mask;
        rot = {csr_curr[8:0], csr_curr[9]};
        out_mask = '0;
        out_mask[L % 10] = ghr_out;
        return rot ^ {9'd0, b} ^ out_mask;
    endfunction

    function automatic tage_csr_bundle_t update_csr_bundle(
        input tage_csr_bundle_t curr, input logic b, input logic [107:0] ghr
    );
        tage_csr_bundle_t next;
        next.csr_idx1  = update_csr_9 (curr.csr_idx1,  b, ghr[3],   4);
        next.csr_taga1 = update_csr_8 (curr.csr_taga1, b, ghr[3],   4);
        next.csr_tagb1 = update_csr_8 (curr.csr_tagb1, b, ghr[1],   2);
        next.csr_idx2  = update_csr_9 (curr.csr_idx2,  b, ghr[11], 12);
        next.csr_taga2 = update_csr_8 (curr.csr_taga2, b, ghr[11], 12);
        next.csr_tagb2 = update_csr_8 (curr.csr_tagb2, b, ghr[5],   6);
        next.csr_idx3  = update_csr_9 (curr.csr_idx3,  b, ghr[35], 36);
        next.csr_taga3 = update_csr_9 (curr.csr_taga3, b, ghr[35], 36);
        next.csr_tagb3 = update_csr_9 (curr.csr_tagb3, b, ghr[17], 18);
        next.csr_idx4  = update_csr_9 (curr.csr_idx4,  b, ghr[107], 108);
        next.csr_taga4 = update_csr_10(curr.csr_taga4, b, ghr[107], 108);
        next.csr_tagb4 = update_csr_10(curr.csr_tagb4, b, ghr[53],  54);
        return next;
    endfunction

    function automatic tage_csr_bundle_t fold_all_csr(input logic [107:0] ghr);
        tage_csr_bundle_t bundle;
        bundle = '0;
        for (int i = 0; i < 4; i++) begin
            bundle.csr_idx1[i % 9]  = bundle.csr_idx1[i % 9]  ^ ghr[i];
            bundle.csr_taga1[i % 8] = bundle.csr_taga1[i % 8] ^ ghr[i];
        end
        for (int i = 0; i < 2; i++) begin
            bundle.csr_tagb1[i % 8] = bundle.csr_tagb1[i % 8] ^ ghr[i];
        end
        for (int i = 0; i < 12; i++) begin
            bundle.csr_idx2[i % 9]  = bundle.csr_idx2[i % 9]  ^ ghr[i];
            bundle.csr_taga2[i % 8] = bundle.csr_taga2[i % 8] ^ ghr[i];
        end
        for (int i = 0; i < 6; i++) begin
            bundle.csr_tagb2[i % 8] = bundle.csr_tagb2[i % 8] ^ ghr[i];
        end
        for (int i = 0; i < 36; i++) begin
            bundle.csr_idx3[i % 9]  = bundle.csr_idx3[i % 9]  ^ ghr[i];
            bundle.csr_taga3[i % 9] = bundle.csr_taga3[i % 9] ^ ghr[i];
        end
        for (int i = 0; i < 18; i++) begin
            bundle.csr_tagb3[i % 9] = bundle.csr_tagb3[i % 9] ^ ghr[i];
        end
        for (int i = 0; i < 108; i++) begin
            bundle.csr_idx4[i % 9]   = bundle.csr_idx4[i % 9]   ^ ghr[i];
            bundle.csr_taga4[i % 10] = bundle.csr_taga4[i % 10] ^ ghr[i];
        end
        for (int i = 0; i < 54; i++) begin
            bundle.csr_tagb4[i % 10] = bundle.csr_tagb4[i % 10] ^ ghr[i];
        end
        return bundle;
    endfunction

    function automatic logic [8:0] calc_idx9(input logic [63:0] pc, input logic [8:0] csr_idx);
        return pc[11:3] ^ csr_idx;
    endfunction

    function automatic logic [7:0] calc_tag1(input logic [63:0] pc, input logic [7:0] a, input logic [7:0] b);
        return pc[19:12] ^ a ^ {b[6:0], 1'b0};
    endfunction
    function automatic logic [7:0] calc_tag2(input logic [63:0] pc, input logic [7:0] a, input logic [7:0] b);
        return pc[19:12] ^ a ^ {b[6:0], 1'b0};
    endfunction
    function automatic logic [8:0] calc_tag3(input logic [63:0] pc, input logic [8:0] a, input logic [8:0] b);
        return pc[20:12] ^ a ^ {b[7:0], 1'b0};
    endfunction
    function automatic logic [9:0] calc_tag4(input logic [63:0] pc, input logic [9:0] a, input logic [9:0] b);
        return pc[21:12] ^ a ^ {b[8:0], 1'b0};
    endfunction

    function automatic logic [6:0] calc_ibp_idx(input logic [63:0] pc, input tage_csr_bundle_t csr);
        return pc[9:3] ^ csr.csr_idx2[6:0] ^ csr.csr_idx1[8:2];
    endfunction
    function automatic logic [15:0] calc_ibp_tag(input logic [63:0] pc, input tage_csr_bundle_t csr);
        return pc[23:8] ^ {csr.csr_taga2, csr.csr_tagb1};
    endfunction

    // Architectural commit next-state
    ghr_t              next_arch_ghr;
    tage_csr_bundle_t  next_arch_csr;
    logic [15:0][63:0] next_arch_ras_array;
    logic [3:0]        next_arch_ras_tos;
    logic [4:0]        next_arch_ras_depth;

    always_comb begin
        next_arch_ghr       = arch_ghr_q;
        next_arch_csr       = arch_csr_q;
        next_arch_ras_array = arch_ras_array_q;
        next_arch_ras_tos   = arch_ras_tos_q;
        next_arch_ras_depth = arch_ras_depth_q;

        if (commit_valid0_i) begin
            if (commit_br_type0_i == BR_TYPE_COND) begin
                next_arch_csr = update_csr_bundle(next_arch_csr, commit_taken0_i, next_arch_ghr);
                next_arch_ghr = {next_arch_ghr[106:0], commit_taken0_i};
            end else if (commit_br_type0_i == BR_TYPE_CALL) begin
                next_arch_ras_tos                      = 4'(next_arch_ras_tos + 4'd1);
                next_arch_ras_array[next_arch_ras_tos] = c0_pc_p4_fast;
                if (next_arch_ras_depth < 5'd16) next_arch_ras_depth = next_arch_ras_depth + 5'd1;
            end else if ((commit_br_type0_i == BR_TYPE_RET) && (next_arch_ras_depth > 5'd0)) begin
                next_arch_ras_tos   = 4'(next_arch_ras_tos - 4'd1);
                next_arch_ras_depth = next_arch_ras_depth - 5'd1;
            end else if (commit_br_type0_i == BR_TYPE_CORO) begin
                next_arch_ras_array[next_arch_ras_tos] = c0_pc_p4_fast;
            end
        end

        if (commit_valid1_i) begin
            if (commit_br_type1_i == BR_TYPE_COND) begin
                next_arch_csr = update_csr_bundle(next_arch_csr, commit_taken1_i, next_arch_ghr);
                next_arch_ghr = {next_arch_ghr[106:0], commit_taken1_i};
            end else if (commit_br_type1_i == BR_TYPE_CALL) begin
                next_arch_ras_tos                      = 4'(next_arch_ras_tos + 4'd1);
                next_arch_ras_array[next_arch_ras_tos] = c1_pc_p4_fast;
                if (next_arch_ras_depth < 5'd16) next_arch_ras_depth = next_arch_ras_depth + 5'd1;
            end else if ((commit_br_type1_i == BR_TYPE_RET) && (next_arch_ras_depth > 5'd0)) begin
                next_arch_ras_tos   = 4'(next_arch_ras_tos - 4'd1);
                next_arch_ras_depth = next_arch_ras_depth - 5'd1;
            end else if (commit_br_type1_i == BR_TYPE_CORO) begin
                next_arch_ras_array[next_arch_ras_tos] = c1_pc_p4_fast;
            end
        end
    end

    // =========================================================================
    // 4. Stage F0: Flop uBTB 0-Cycle Lookup & Sync-SRAM Fetch Launch
    // =========================================================================
    wire [3:0]            f0_ubtb_set = fetch_pc_i[6:3];
    wire [UBTB_TAG_W-1:0] f0_ubtb_tag = fetch_pc_i[63:7];

    logic          ubtb_hit_s0, ubtb_hit_s1;
    ubtb_payload_t ubtb_ent_s0, ubtb_ent_s1;
    logic          ubtb_way_s0, ubtb_way_s1;

    always_comb begin
        ubtb_hit_s0 = 1'b0; ubtb_ent_s0 = '0; ubtb_way_s0 = 1'b0;
        ubtb_hit_s1 = 1'b0; ubtb_ent_s1 = '0; ubtb_way_s1 = 1'b0;
        for (int w = 0; w < UBTB_WAYS; w++) begin
            logic          ev_v;
            ubtb_payload_t ev_d;
            if (ubtb_wb_valid_q && (f0_ubtb_set == ubtb_wb_set_q) && (1'(w) == ubtb_wb_way_q)) begin
                ev_v = ubtb_wb_set_valid_q;
                ev_d = ubtb_wb_data_q;
            end else begin
                ev_v = ubtb_valid_q[f0_ubtb_set][w];
                ev_d = ubtb_data_q[f0_ubtb_set][w];
            end
            if (ev_v && eq58_tree({1'b0, ev_d.tag}, {1'b0, f0_ubtb_tag})) begin
                if (ev_d.slot_hw[1] == 1'b0) begin
                    if (!fetch_pc_i[2] && (ev_d.slot_hw[0] || !fetch_pc_i[1])) begin
                        if (!ubtb_hit_s0 || (!ev_d.slot_hw[0] && ubtb_ent_s0.slot_hw[0])) begin
                            ubtb_hit_s0 = 1'b1;
                            ubtb_ent_s0 = ev_d;
                            ubtb_way_s0 = 1'(w);
                        end
                    end
                end else begin
                    if (!fetch_pc_i[2] || ev_d.slot_hw[0] || !fetch_pc_i[1]) begin
                        if (!ubtb_hit_s1 || (!ev_d.slot_hw[0] && ubtb_ent_s1.slot_hw[0])) begin
                            ubtb_hit_s1 = 1'b1;
                            ubtb_ent_s1 = ev_d;
                            ubtb_way_s1 = 1'(w);
                        end
                    end
                end
            end
        end
    end

    logic        ubtb_pred_taken;
    logic [63:0] ubtb_pred_target;
    logic        ubtb_pred_slot;
    logic [1:0]  ubtb_pred_slot_hw;
    logic        ubtb_pred_way;

    // Note: uBTB only installs entries with target != 0, so non-RET/CORO hits are always valid targets!
    wire ubtb_ras_ok = (ras_cur_depth_q > 5'd0) && (ras_top_val_q != 64'd0);
    always_comb begin
        ubtb_pred_taken   = 1'b0;
        ubtb_pred_target  = 64'd0;
        ubtb_pred_slot    = 1'b0;
        ubtb_pred_slot_hw = 2'd0;
        ubtb_pred_way     = 1'b0;

        if (ubtb_hit_s0) begin
            ubtb_pred_slot    = 1'b0;
            ubtb_pred_slot_hw = ubtb_ent_s0.slot_hw[1:0];
            ubtb_pred_way     = ubtb_way_s0;
            if ((ubtb_ent_s0.br_type == BR_TYPE_RET) || (ubtb_ent_s0.br_type == BR_TYPE_CORO)) begin
                ubtb_pred_taken  = ubtb_ras_ok;
                ubtb_pred_target = ras_top_val_q;
            end else begin
                ubtb_pred_taken  = 1'b1;
                ubtb_pred_target = ubtb_ent_s0.target;
            end
        end else if (ubtb_hit_s1) begin
            ubtb_pred_slot    = 1'b1;
            ubtb_pred_slot_hw = ubtb_ent_s1.slot_hw[1:0];
            ubtb_pred_way     = ubtb_way_s1;
            if ((ubtb_ent_s1.br_type == BR_TYPE_RET) || (ubtb_ent_s1.br_type == BR_TYPE_CORO)) begin
                ubtb_pred_taken  = ubtb_ras_ok;
                ubtb_pred_target = ras_top_val_q;
            end else begin
                ubtb_pred_taken  = 1'b1;
                ubtb_pred_target = ubtb_ent_s1.target;
            end
        end
    end

    assign ubtb_redirect_o = ubtb_pred_taken;
    assign ubtb_target_o   = ubtb_pred_target;
    assign ubtb_slot_o     = ubtb_pred_slot;

    // Stage F0 Conditional-Branch Hint Lookup (pure DFF + 1-entry WB bypass -> finishes ~0.30 ns!)
    wire [5:0]               f0_nt_set = fetch_pc_i[8:3];
    wire [NT_HINT_TAG_W-1:0] f0_nt_tag = fetch_pc_i[18:9];
    logic                    f0_nt_ev_v;
    logic [NT_HINT_TAG_W-1:0] f0_nt_ev_tag;
    logic                    f0_nt_ev_s0, f0_nt_ev_s1;
    always_comb begin
        if (nt_wb_valid_q && (f0_nt_set == nt_wb_set_q)) begin
            f0_nt_ev_v   = nt_wb_set_valid_q;
            f0_nt_ev_tag = nt_wb_tag_q;
            f0_nt_ev_s0  = nt_wb_s0_q;
            f0_nt_ev_s1  = nt_wb_s1_q;
        end else begin
            f0_nt_ev_v   = nt_hint_valid_q[f0_nt_set];
            f0_nt_ev_tag = nt_hint_tag_q[f0_nt_set];
            f0_nt_ev_s0  = nt_hint_s0_q[f0_nt_set];
            f0_nt_ev_s1  = nt_hint_s1_q[f0_nt_set];
        end
    end
    wire f0_nt_hit = f0_nt_ev_v && (f0_nt_ev_tag == f0_nt_tag);
    wire f0_nt_s0  = f0_nt_ev_s0;
    wire f0_nt_s1  = f0_nt_ev_s1;

    // F0 Speculative GHR Advance Mode (0=NONE, 1=SH0, 2=SH1, 3=SH00, 4=SH01)
    // Purely DFF/input-driven so all 5 candidate F0 next-GHR/CSR bundles finish ~600 ps before SRAM tCQ.
    wire        f0_hint_en = fetch_lookup_valid_i && !bpu_pipe_flush_i;
    logic [2:0] f0_hint_mode;
    always_comb begin
        logic s0_nt_c, s1_nt_c, s1_t_c;
        s0_nt_c      = !fetch_pc_i[2] && f0_nt_hit && f0_nt_s0;
        s1_nt_c      = f0_nt_hit && f0_nt_s1;
        s1_t_c       = (ubtb_ent_s1.br_type == BR_TYPE_COND);
        f0_hint_mode = 3'd0;
        if (f0_hint_en) begin
            if (ubtb_pred_taken && !ubtb_pred_slot) begin
                f0_hint_mode = (ubtb_ent_s0.br_type == BR_TYPE_COND) ? 3'd2 : 3'd0;
            end else if (ubtb_pred_taken && ubtb_pred_slot) begin
                case ({s0_nt_c, s1_t_c})
                    2'b11:   f0_hint_mode = 3'd4; // SH01
                    2'b10:   f0_hint_mode = 3'd1; // SH0
                    2'b01:   f0_hint_mode = 3'd2; // SH1
                    default: f0_hint_mode = 3'd0; // NONE
                endcase
            end else begin
                case ({s0_nt_c, s1_nt_c})
                    2'b11:   f0_hint_mode = 3'd3; // SH00
                    2'b10,
                    2'b01:   f0_hint_mode = 3'd1; // SH0
                    default: f0_hint_mode = 3'd0; // NONE
                endcase
            end
        end
    end

    // F0 Sync-SRAM Read Addresses (from fetch_pc_i + registered speculative f0_csr_q -> zero SRAM loop!)
    wire [8:0] f0_btb_set = fetch_pc_i[11:3];
    wire [9:0] f0_t0_set  = fetch_pc_i[12:3];
    wire [8:0] f0_t1_idx  = calc_idx9(fetch_pc_i, f0_csr_q.csr_idx1);
    wire [8:0] f0_t2_idx  = calc_idx9(fetch_pc_i, f0_csr_q.csr_idx2);
    wire [8:0] f0_t3_idx  = calc_idx9(fetch_pc_i, f0_csr_q.csr_idx3);
    wire [8:0] f0_t4_idx  = calc_idx9(fetch_pc_i, f0_csr_q.csr_idx4);
    wire [6:0] f0_ibp_idx = calc_ibp_idx(fetch_pc_i, f0_csr_q);

    // =========================================================================
    // 5. Training Stage-2 Writeback Signals (Declared Before SRAM Instances)
    // =========================================================================
    logic         tr_s2_btb_wen_q;
    logic [8:0]   tr_s2_btb_set_q;
    logic [1:0]   tr_s2_btb_wmask_q;
    logic [255:0] tr_s2_btb_wdata_q;
    logic         tr_s2_btb_plru_q;

    logic         tr_s2_t0_wen_q;
    logic [9:0]   tr_s2_t0_set_q;
    logic [1:0]   tr_s2_t0_wmask_q;
    logic [3:0]   tr_s2_t0_wdata_q;

    logic         tr_s2_t1_wen_q, tr_s2_t2_wen_q, tr_s2_t3_wen_q, tr_s2_t4_wen_q;
    logic [8:0]   tr_s2_t1_idx_q, tr_s2_t2_idx_q, tr_s2_t3_idx_q, tr_s2_t4_idx_q;
    logic [1:0]   tr_s2_t1_wmask_q, tr_s2_t2_wmask_q, tr_s2_t3_wmask_q, tr_s2_t4_wmask_q;
    logic [31:0]  tr_s2_t1_wdata_q, tr_s2_t2_wdata_q, tr_s2_t3_wdata_q, tr_s2_t4_wdata_q;

    logic         tr_s1_valid_q;
    logic         tr_s1b_valid_q;

    // Training Stage-0 read indices (with same-8B dual-slot block-entry GHR/CSR pairing!)
    wire                   tr0_s1_paired = train_pc_i[2] && last_s0_cond_valid_q &&
                                           (train_pc_i[63:3] == last_s0_cond_blk_q) &&
                                           (train_ghr_i == {last_s0_cond_ghr_q[106:0], 1'b0});
    wire tage_csr_bundle_t tr0_csr_raw   = fold_all_csr(train_ghr_i);
    wire tage_csr_bundle_t tr0_csr       = tr0_s1_paired ? last_s0_cond_csr_q : tr0_csr_raw;
    wire [8:0]             tr0_btb_set = train_pc_i[11:3];
    wire [9:0]             tr0_t0_set  = train_pc_i[12:3];
    wire                   aging_launch = sram_scrub_done_q && aging_pending_q &&
                                          !train_valid_i && !tr_s1_valid_q && !tr_s1b_valid_q && !aging_rd_q;
    wire [8:0]             tr0_t1_idx  = aging_launch ? aging_set_q : calc_idx9(train_pc_i, tr0_csr.csr_idx1);
    wire [8:0]             tr0_t2_idx  = aging_launch ? aging_set_q : calc_idx9(train_pc_i, tr0_csr.csr_idx2);
    wire [8:0]             tr0_t3_idx  = aging_launch ? aging_set_q : calc_idx9(train_pc_i, tr0_csr.csr_idx3);
    wire [8:0]             tr0_t4_idx  = aging_launch ? aging_set_q : calc_idx9(train_pc_i, tr0_csr.csr_idx4);
    wire [6:0]             tr0_ibp_idx = calc_ibp_idx(train_pc_i, tr0_csr);
    wire [15:0]            tr0_ibp_tag = calc_ibp_tag(train_pc_i, tr0_csr);
    wire                   tr0_ibp_wen = train_valid_i && train_actual_taken_i && (train_actual_target_i != 64'd0) &&
                                         ((train_br_type_i == BR_TYPE_IND) || (train_br_type_i == BR_TYPE_JALR));

    // Effective T1..T4 SRAM write ports (hardware scrubber during !sram_scrub_done_q)
    wire        t1_wr_en   = !sram_scrub_done_q ? 1'b1             : tr_s2_t1_wen_q;
    wire [8:0]  t1_wr_idx  = !sram_scrub_done_q ? sram_scrub_idx_q : tr_s2_t1_idx_q;
    wire [1:0]  t1_wr_mask = !sram_scrub_done_q ? 2'b11            : tr_s2_t1_wmask_q;
    wire [31:0] t1_wr_data = !sram_scrub_done_q ? 32'd0            : tr_s2_t1_wdata_q;

    wire        t2_wr_en   = !sram_scrub_done_q ? 1'b1             : tr_s2_t2_wen_q;
    wire [8:0]  t2_wr_idx  = !sram_scrub_done_q ? sram_scrub_idx_q : tr_s2_t2_idx_q;
    wire [1:0]  t2_wr_mask = !sram_scrub_done_q ? 2'b11            : tr_s2_t2_wmask_q;
    wire [31:0] t2_wr_data = !sram_scrub_done_q ? 32'd0            : tr_s2_t2_wdata_q;

    wire        t3_wr_en   = !sram_scrub_done_q ? 1'b1             : tr_s2_t3_wen_q;
    wire [8:0]  t3_wr_idx  = !sram_scrub_done_q ? sram_scrub_idx_q : tr_s2_t3_idx_q;
    wire [1:0]  t3_wr_mask = !sram_scrub_done_q ? 2'b11            : tr_s2_t3_wmask_q;
    wire [31:0] t3_wr_data = !sram_scrub_done_q ? 32'd0            : tr_s2_t3_wdata_q;

    wire        t4_wr_en   = !sram_scrub_done_q ? 1'b1             : tr_s2_t4_wen_q;
    wire [8:0]  t4_wr_idx  = !sram_scrub_done_q ? sram_scrub_idx_q : tr_s2_t4_idx_q;
    wire [1:0]  t4_wr_mask = !sram_scrub_done_q ? 2'b11            : tr_s2_t4_wmask_q;
    wire [31:0] t4_wr_data = !sram_scrub_done_q ? 32'd0            : tr_s2_t4_wdata_q;

    // =========================================================================
    // 6. Canonical 1-Cycle Synchronous 1R1W SRAM Instances (Invariant I1)
    // =========================================================================
    logic [255:0] btb_fetch_rdata;
    logic [255:0] btb_train_rdata;

    fursoy_sram_1r1w_512x256 u_btb_fetch (
        .clk_i   (clk_i),
        .ren_i   (1'b1),
        .raddr_i (f0_btb_set),
        .rdata_o (btb_fetch_rdata),
        .wen_i   (tr_s2_btb_wen_q),
        .waddr_i (tr_s2_btb_set_q),
        .wdata_i (tr_s2_btb_wdata_q)
    );
    fursoy_sram_1r1w_512x256 u_btb_train (
        .clk_i   (clk_i),
        .ren_i   (1'b1),
        .raddr_i (tr0_btb_set),
        .rdata_o (btb_train_rdata),
        .wen_i   (tr_s2_btb_wen_q),
        .waddr_i (tr_s2_btb_set_q),
        .wdata_i (tr_s2_btb_wdata_q)
    );

    // TAGE T0 Base Bimodal Fetch + Train SRAMs (1024 x 4b; stored XOR 2'b01 so 0 == weakly-NT)
    logic [3:0] t0_fetch_rdata;
    logic [3:0] t0_train_rdata;

    fursoy_sram_1r1w_1024x4 u_t0_fetch (
        .clk_i   (clk_i),
        .ren_i   (1'b1),
        .raddr_i (f0_t0_set),
        .rdata_o (t0_fetch_rdata),
        .wen_i   (tr_s2_t0_wen_q),
        .waddr_i (tr_s2_t0_set_q),
        .wmask_i (tr_s2_t0_wmask_q),
        .wdata_i (tr_s2_t0_wdata_q)
    );
    fursoy_sram_1r1w_1024x4 u_t0_train (
        .clk_i   (clk_i),
        .ren_i   (1'b1),
        .raddr_i (tr0_t0_set),
        .rdata_o (t0_train_rdata),
        .wen_i   (tr_s2_t0_wen_q),
        .waddr_i (tr_s2_t0_set_q),
        .wmask_i (tr_s2_t0_wmask_q),
        .wdata_i (tr_s2_t0_wdata_q)
    );

    // TAGE T1..T4 Tagged Fetch + Train SRAMs (512 sets x 2 slots x 16b = 512 x 32b each; 4,096 slots!)
    logic [31:0] t1_fetch_rdata, t2_fetch_rdata, t3_fetch_rdata, t4_fetch_rdata;
    logic [31:0] t1_train_rdata, t2_train_rdata, t3_train_rdata, t4_train_rdata;

    fursoy_sram_1r1w_512x32 u_t1_fetch (
        .clk_i(clk_i), .ren_i(1'b1), .raddr_i(f0_t1_idx), .rdata_o(t1_fetch_rdata),
        .wen_i(t1_wr_en), .waddr_i(t1_wr_idx), .wmask_i(t1_wr_mask), .wdata_i(t1_wr_data)
    );
    fursoy_sram_1r1w_512x32 u_t1_train (
        .clk_i(clk_i), .ren_i(1'b1), .raddr_i(tr0_t1_idx), .rdata_o(t1_train_rdata),
        .wen_i(t1_wr_en), .waddr_i(t1_wr_idx), .wmask_i(t1_wr_mask), .wdata_i(t1_wr_data)
    );

    fursoy_sram_1r1w_512x32 u_t2_fetch (
        .clk_i(clk_i), .ren_i(1'b1), .raddr_i(f0_t2_idx), .rdata_o(t2_fetch_rdata),
        .wen_i(t2_wr_en), .waddr_i(t2_wr_idx), .wmask_i(t2_wr_mask), .wdata_i(t2_wr_data)
    );
    fursoy_sram_1r1w_512x32 u_t2_train (
        .clk_i(clk_i), .ren_i(1'b1), .raddr_i(tr0_t2_idx), .rdata_o(t2_train_rdata),
        .wen_i(t2_wr_en), .waddr_i(t2_wr_idx), .wmask_i(t2_wr_mask), .wdata_i(t2_wr_data)
    );

    fursoy_sram_1r1w_512x32 u_t3_fetch (
        .clk_i(clk_i), .ren_i(1'b1), .raddr_i(f0_t3_idx), .rdata_o(t3_fetch_rdata),
        .wen_i(t3_wr_en), .waddr_i(t3_wr_idx), .wmask_i(t3_wr_mask), .wdata_i(t3_wr_data)
    );
    fursoy_sram_1r1w_512x32 u_t3_train (
        .clk_i(clk_i), .ren_i(1'b1), .raddr_i(tr0_t3_idx), .rdata_o(t3_train_rdata),
        .wen_i(t3_wr_en), .waddr_i(t3_wr_idx), .wmask_i(t3_wr_mask), .wdata_i(t3_wr_data)
    );

    fursoy_sram_1r1w_512x32 u_t4_fetch (
        .clk_i(clk_i), .ren_i(1'b1), .raddr_i(f0_t4_idx), .rdata_o(t4_fetch_rdata),
        .wen_i(t4_wr_en), .waddr_i(t4_wr_idx), .wmask_i(t4_wr_mask), .wdata_i(t4_wr_data)
    );
    fursoy_sram_1r1w_512x32 u_t4_train (
        .clk_i(clk_i), .ren_i(1'b1), .raddr_i(tr0_t4_idx), .rdata_o(t4_train_rdata),
        .wen_i(t4_wr_en), .waddr_i(t4_wr_idx), .wmask_i(t4_wr_mask), .wdata_i(t4_wr_data)
    );

    // IBP Sync SRAM (128 x 80b, direct-mapped overwrite-only on train)
    logic [79:0] ibp_fetch_rdata;
    fursoy_sram_1r1w_128x80 u_ibp_fetch (
        .clk_i   (clk_i),
        .ren_i   (1'b1),
        .raddr_i (f0_ibp_idx),
        .rdata_o (ibp_fetch_rdata),
        .wen_i   (tr0_ibp_wen),
        .waddr_i (tr0_ibp_idx),
        .wdata_i ({tr0_ibp_tag, train_actual_target_i})
    );

    // =========================================================================
    // 7. Stage F1 Pipeline Registers & Backing Sync-SRAM Evaluation
    // =========================================================================
    logic             f1_valid_q;
    logic [63:0]      f1_pc_q;
    logic [63:0]      f1_seq_pc_q;    // Precomputed {fetch_pc[63:3]+1, 3'b000} in F0 (0-adder F1!)
    logic             f1_ubtb_taken_q;
    logic [63:0]      f1_ubtb_target_q;
    logic             f1_ubtb_slot_q;
    logic [1:0]       f1_ubtb_slot_hw_q;
    logic             f1_ubtb_hit_q;
    logic             f1_ubtb_way_q;
    logic             f1_nt_hit_q;
    logic             f1_nt_s0_q;
    logic             f1_nt_s1_q;
    tage_csr_bundle_t f1_tage_csr_q;
    logic [6:0]       f1_ibp_idx_q;
    logic [1:0]       f1_btb_valid_q; // Pre-fetched BTB valid bits for f1_pc_q[10:3]

    // 1-cycle fetch-vs-train write-collision bypass registers (tag pre-evaluated in F0; tgt_eq in F1 DFF->DFF)
    logic [1:0]       f1_btb_byp_mask_q;
    logic [255:0]     f1_btb_byp_data_q;
    logic [1:0]       f1_btb_byp_tag_eq_q;
    logic             f1_ibp_byp_hit_q;
    logic             f1_ibp_byp_tag_eq_q;
    logic [79:0]      f1_ibp_byp_data_q;

    assign f1_pred_valid_o = f1_valid_q;

    wire [BTB_TAG_W-1:0] f1_btb_tag = f1_pc_q[63:12];
    wire [63:0]          f1_pc_s0   = {f1_pc_q[63:3], 3'b000};
    wire [63:0]          f1_pc_s1   = {f1_pc_q[63:3], 3'b100};
    wire [63:0]          f1_seq_pc  = f1_seq_pc_q;

    // Direct SRAM tag/target comparison with (* keep *) balanced 3-level eq53 tree (~0.18 ns!)
    wire btb_sram_entry_t sram_btb_w0 = btb_sram_entry_t'(btb_fetch_rdata[127:0]);
    wire btb_sram_entry_t sram_btb_w1 = btb_sram_entry_t'(btb_fetch_rdata[255:128]);
    wire btb_sram_entry_t byp_btb_w0  = btb_sram_entry_t'(f1_btb_byp_data_q[127:0]);
    wire btb_sram_entry_t byp_btb_w1  = btb_sram_entry_t'(f1_btb_byp_data_q[255:128]);

    (* keep *) logic [12:0] btb_w0_eq_g1, btb_w1_eq_g1;
    (* keep *) logic [3:0]  btb_w0_eq_g2, btb_w1_eq_g2;
    logic                   sram_btb_w0_eq, sram_btb_w1_eq;
    always_comb begin
        logic [51:0] x0, x1;
        x0 = ~(sram_btb_w0.tag ^ f1_btb_tag);
        x1 = ~(sram_btb_w1.tag ^ f1_btb_tag);
        for (int i = 0; i < 13; i++) begin
            btb_w0_eq_g1[i] = &x0[i*4 +: 4];
            btb_w1_eq_g1[i] = &x1[i*4 +: 4];
        end
        btb_w0_eq_g2[0] = &btb_w0_eq_g1[3:0];   btb_w1_eq_g2[0] = &btb_w1_eq_g1[3:0];
        btb_w0_eq_g2[1] = &btb_w0_eq_g1[7:4];   btb_w1_eq_g2[1] = &btb_w1_eq_g1[7:4];
        btb_w0_eq_g2[2] = &btb_w0_eq_g1[11:8];  btb_w1_eq_g2[2] = &btb_w1_eq_g1[11:8];
        btb_w0_eq_g2[3] = btb_w0_eq_g1[12];     btb_w1_eq_g2[3] = btb_w1_eq_g1[12];
        sram_btb_w0_eq  = &btb_w0_eq_g2;
        sram_btb_w1_eq  = &btb_w1_eq_g2;
    end

    // Balanced 3-level (* keep *) 64-bit target equality trees (eliminates Yosys linear compare chain!)
    (* keep *) logic [15:0] btb_w0_teq_g1, btb_w1_teq_g1, ibp_teq_g1;
    (* keep *) logic [3:0]  btb_w0_teq_g2, btb_w1_teq_g2, ibp_teq_g2;
    logic                   sram_btb_w0_tgt_eq, sram_btb_w1_tgt_eq, sram_ibp_tgt_eq;
    always_comb begin
        logic [63:0] t0, t1, ti;
        t0 = ~(sram_btb_w0.target ^ f1_ubtb_target_q);
        t1 = ~(sram_btb_w1.target ^ f1_ubtb_target_q);
        ti = ~(ibp_fetch_rdata[63:0] ^ f1_ubtb_target_q);
        for (int i = 0; i < 16; i++) begin
            btb_w0_teq_g1[i] = &t0[i*4 +: 4];
            btb_w1_teq_g1[i] = &t1[i*4 +: 4];
            ibp_teq_g1[i]    = &ti[i*4 +: 4];
        end
        for (int j = 0; j < 4; j++) begin
            btb_w0_teq_g2[j] = &btb_w0_teq_g1[j*4 +: 4];
            btb_w1_teq_g2[j] = &btb_w1_teq_g1[j*4 +: 4];
            ibp_teq_g2[j]    = &ibp_teq_g1[j*4 +: 4];
        end
        sram_btb_w0_tgt_eq = &btb_w0_teq_g2;
        sram_btb_w1_tgt_eq = &btb_w1_teq_g2;
        sram_ibp_tgt_eq    = &ibp_teq_g2;
    end

    btb_sram_entry_t     f1_btb_way [BTB_WAYS];
    logic [BTB_WAYS-1:0] f1_btb_way_hit;
    logic [BTB_WAYS-1:0] f1_btb_way_tgt_eq_ubtb;

    always_comb begin
        f1_btb_way[0]             = f1_btb_byp_mask_q[0] ? byp_btb_w0 : sram_btb_w0;
        f1_btb_way[1]             = f1_btb_byp_mask_q[1] ? byp_btb_w1 : sram_btb_w1;
        f1_btb_way_hit[0]         = f1_btb_valid_q[0] && (f1_btb_byp_mask_q[0] ? f1_btb_byp_tag_eq_q[0] : sram_btb_w0_eq);
        f1_btb_way_hit[1]         = f1_btb_valid_q[1] && (f1_btb_byp_mask_q[1] ? f1_btb_byp_tag_eq_q[1] : sram_btb_w1_eq);
        f1_btb_way_tgt_eq_ubtb[0] = f1_btb_byp_mask_q[0] ? (byp_btb_w0.target == f1_ubtb_target_q) : sram_btb_w0_tgt_eq;
        f1_btb_way_tgt_eq_ubtb[1] = f1_btb_byp_mask_q[1] ? (byp_btb_w1.target == f1_ubtb_target_q) : sram_btb_w1_tgt_eq;
    end

    wire [1:0] w_valid_s0 = {
        !f1_btb_way[1].slot_hw[1] && !f1_pc_q[2] && (f1_btb_way[1].slot_hw[0] || !f1_pc_q[1]),
        !f1_btb_way[0].slot_hw[1] && !f1_pc_q[2] && (f1_btb_way[0].slot_hw[0] || !f1_pc_q[1])
    };
    wire [1:0] w_valid_s1 = {
        f1_btb_way[1].slot_hw[1] && (!f1_pc_q[2] || f1_btb_way[1].slot_hw[0] || !f1_pc_q[1]),
        f1_btb_way[0].slot_hw[1] && (!f1_pc_q[2] || f1_btb_way[0].slot_hw[0] || !f1_pc_q[1])
    };
    wire s0_11_w1 = w_valid_s0[1] && !(w_valid_s0[0] && !f1_btb_way[0].slot_hw[0] && f1_btb_way[1].slot_hw[0]);
    wire s0_11_w0 = w_valid_s0[0] && !s0_11_w1;
    wire s0_11_both = w_valid_s0[0] && w_valid_s0[1];
    wire s1_11_w1 = w_valid_s1[1] && !(w_valid_s1[0] && !f1_btb_way[0].slot_hw[0] && f1_btb_way[1].slot_hw[0]);
    wire s1_11_w0 = w_valid_s1[0] && !s1_11_w1;
    wire s1_11_both = w_valid_s1[0] && w_valid_s1[1];

    wire w0_is_s0 = f1_btb_way_hit[0] && w_valid_s0[0];
    wire w1_is_s0 = f1_btb_way_hit[1] && w_valid_s0[1];
    wire w0_is_s1 = f1_btb_way_hit[0] && w_valid_s1[0];
    wire w1_is_s1 = f1_btb_way_hit[1] && w_valid_s1[1];

    wire slot0_hit = w0_is_s0 || w1_is_s0;
    wire slot1_hit = w0_is_s1 || w1_is_s1;
    // Earlier halfword in each 4B half (hw0 before hw1; hw2 before hw3)
    wire slot0_early_w1 = w1_is_s0 && !(w0_is_s0 && !f1_btb_way[0].slot_hw[0] && f1_btb_way[1].slot_hw[0]);
    wire slot1_early_w1 = w1_is_s1 && !(w0_is_s1 && !f1_btb_way[0].slot_hw[0] && f1_btb_way[1].slot_hw[0]);
    wire btb_sram_entry_t slot0_early_entry = slot0_early_w1 ? f1_btb_way[1] : (w0_is_s0 ? f1_btb_way[0] : '0);

    assign slot0_btb_hit_o = slot0_hit;
    assign slot1_btb_hit_o = slot1_hit;

    // Decode TAGE SRAM outputs (valid + u live directly inside SRAM slots!)
    wire [1:0] s0_t0_val = t0_fetch_rdata[1:0] ^ 2'b01;
    wire [1:0] s1_t0_val = t0_fetch_rdata[3:2] ^ 2'b01;

    wire tage_sram_slot_t s0_t1 = tage_sram_slot_t'(t1_fetch_rdata[15:0]);
    wire tage_sram_slot_t s1_t1 = tage_sram_slot_t'(t1_fetch_rdata[31:16]);
    wire tage_sram_slot_t s0_t2 = tage_sram_slot_t'(t2_fetch_rdata[15:0]);
    wire tage_sram_slot_t s1_t2 = tage_sram_slot_t'(t2_fetch_rdata[31:16]);
    wire tage_sram_slot_t s0_t3 = tage_sram_slot_t'(t3_fetch_rdata[15:0]);
    wire tage_sram_slot_t s1_t3 = tage_sram_slot_t'(t3_fetch_rdata[31:16]);
    wire tage_sram_slot_t s0_t4 = tage_sram_slot_t'(t4_fetch_rdata[15:0]);
    wire tage_sram_slot_t s1_t4 = tage_sram_slot_t'(t4_fetch_rdata[31:16]);

    wire [7:0] f1_tag1 = calc_tag1(f1_pc_s0, f1_tage_csr_q.csr_taga1, f1_tage_csr_q.csr_tagb1);
    wire [7:0] f1_tag2 = calc_tag2(f1_pc_s0, f1_tage_csr_q.csr_taga2, f1_tage_csr_q.csr_tagb2);
    wire [8:0] f1_tag3 = calc_tag3(f1_pc_s0, f1_tage_csr_q.csr_taga3, f1_tage_csr_q.csr_tagb3);
    wire [9:0] f1_tag4 = calc_tag4(f1_pc_s0, f1_tage_csr_q.csr_taga4, f1_tage_csr_q.csr_tagb4);

    // Balanced 2-level (* keep *) TAGE T1..T4 tag compares (~0.15 ns vs 0.27 ns unbalanced!)
    (* keep *) logic [2:0] s0_m1_g, s0_m2_g, s1_m1_g, s1_m2_g;
    (* keep *) logic [3:0] s0_m3_g, s0_m4_g, s1_m3_g, s1_m4_g;
    (* keep *) logic       s0_match1, s0_match2, s0_match3, s0_match4;
    (* keep *) logic       s1_match1, s1_match2, s1_match3, s1_match4;
    always_comb begin
        logic [7:0] x01, x02, x11, x12;
        logic [8:0] x03, x13;
        logic [9:0] x04, x14;
        x01 = ~(s0_t1.tag[7:0] ^ f1_tag1); x11 = ~(s1_t1.tag[7:0] ^ f1_tag1);
        x02 = ~(s0_t2.tag[7:0] ^ f1_tag2); x12 = ~(s1_t2.tag[7:0] ^ f1_tag2);
        x03 = ~(s0_t3.tag[8:0] ^ f1_tag3); x13 = ~(s1_t3.tag[8:0] ^ f1_tag3);
        x04 = ~(s0_t4.tag[9:0] ^ f1_tag4); x14 = ~(s1_t4.tag[9:0] ^ f1_tag4);

        s0_m1_g = {sram_scrub_done_q && s0_t1.valid, &x01[7:4], &x01[3:0]};
        s1_m1_g = {sram_scrub_done_q && s1_t1.valid, &x11[7:4], &x11[3:0]};
        s0_m2_g = {sram_scrub_done_q && s0_t2.valid, &x02[7:4], &x02[3:0]};
        s1_m2_g = {sram_scrub_done_q && s1_t2.valid, &x12[7:4], &x12[3:0]};
        s0_m3_g = {sram_scrub_done_q && s0_t3.valid, &x03[8:6], &x03[5:3], &x03[2:0]};
        s1_m3_g = {sram_scrub_done_q && s1_t3.valid, &x13[8:6], &x13[5:3], &x13[2:0]};
        s0_m4_g = {sram_scrub_done_q && s0_t4.valid, &x04[9:8], &x04[7:4], &x04[3:0]};
        s1_m4_g = {sram_scrub_done_q && s1_t4.valid, &x14[9:8], &x14[7:4], &x14[3:0]};

        s0_match1 = &s0_m1_g; s1_match1 = &s1_m1_g;
        s0_match2 = &s0_m2_g; s1_match2 = &s1_m2_g;
        s0_match3 = &s0_m3_g; s1_match3 = &s1_m3_g;
        s0_match4 = &s0_m4_g; s1_match4 = &s1_m4_g;
    end

    // Direct IBP SRAM tag/target compare with balanced 3-level (* keep *) eq16 tree (~0.17 ns!)
    wire [15:0] f1_ibp_tag    = calc_ibp_tag(f1_pc_s0, f1_tage_csr_q);
    (* keep *) logic [3:0] ibp_eq_g1;
    logic                  sram_ibp_tag_eq;
    always_comb begin
        logic [15:0] xi;
        xi = ~(ibp_fetch_rdata[79:64] ^ f1_ibp_tag);
        ibp_eq_g1[0]    = &xi[3:0];
        ibp_eq_g1[1]    = &xi[7:4];
        ibp_eq_g1[2]    = &xi[11:8];
        ibp_eq_g1[3]    = &xi[15:12];
        sram_ibp_tag_eq = &ibp_eq_g1;
    end
    (* keep *) wire f1_ibp_hit = ibp_valid_q[f1_ibp_idx_q] &&
                                 (f1_ibp_byp_hit_q ? f1_ibp_byp_tag_eq_q : sram_ibp_tag_eq);
    wire [63:0] f1_ibp_tgt    = f1_ibp_byp_hit_q ? f1_ibp_byp_data_q[63:0] : ibp_fetch_rdata[63:0];
    wire        f1_ibp_tgt_eq = f1_ibp_byp_hit_q ? (f1_ibp_byp_data_q[63:0] == f1_ubtb_target_q) : sram_ibp_tgt_eq;
    wire        f1_ras_tgt_nz = (ras_cur_depth_q > 5'd0) && (ras_top_val_q != 64'd0);
    wire        f1_ras_tgt_eq = (ras_top_val_q == f1_ubtb_target_q);

    // Slot 0 & Slot 1 16-Entry LUT TAGE Selection: all weak-provider muxes finish at ~1.08ns
    // BEFORE m1..m4 tag compares finish, then {m4,m3,m2,m1} indexes a 2-level 16:1 1-bit mux!
    wire use_alt_en = use_alt_on_na_q[3];
    wire s0_w1 = use_alt_en && ((s0_t1.ctr == 3'd3) || (s0_t1.ctr == 3'd4)) && !s0_t1.u;
    wire s0_w2 = use_alt_en && ((s0_t2.ctr == 3'd3) || (s0_t2.ctr == 3'd4)) && !s0_t2.u;
    wire s0_w3 = use_alt_en && ((s0_t3.ctr == 3'd3) || (s0_t3.ctr == 3'd4)) && !s0_t3.u;
    wire s0_w4 = use_alt_en && ((s0_t4.ctr == 3'd3) || (s0_t4.ctr == 3'd4)) && !s0_t4.u;

    wire [15:0] s0_lut = {
        (s0_w4 ? s0_t3.ctr[2] : s0_t4.ctr[2]), // 1111
        (s0_w4 ? s0_t3.ctr[2] : s0_t4.ctr[2]), // 1110
        (s0_w4 ? s0_t3.ctr[2] : s0_t4.ctr[2]), // 1101
        (s0_w4 ? s0_t3.ctr[2] : s0_t4.ctr[2]), // 1100
        (s0_w4 ? s0_t2.ctr[2] : s0_t4.ctr[2]), // 1011
        (s0_w4 ? s0_t2.ctr[2] : s0_t4.ctr[2]), // 1010
        (s0_w4 ? s0_t1.ctr[2] : s0_t4.ctr[2]), // 1001
        (s0_w4 ? s0_t0_val[1] : s0_t4.ctr[2]), // 1000
        (s0_w3 ? s0_t2.ctr[2] : s0_t3.ctr[2]), // 0111
        (s0_w3 ? s0_t2.ctr[2] : s0_t3.ctr[2]), // 0110
        (s0_w3 ? s0_t1.ctr[2] : s0_t3.ctr[2]), // 0101
        (s0_w3 ? s0_t0_val[1] : s0_t3.ctr[2]), // 0100
        (s0_w2 ? s0_t1.ctr[2] : s0_t2.ctr[2]), // 0011
        (s0_w2 ? s0_t0_val[1] : s0_t2.ctr[2]), // 0010
        (s0_w1 ? s0_t0_val[1] : s0_t1.ctr[2]), // 0001
        s0_t0_val[1]                           // 0000
    };
    (* keep *) wire s0_tage_pred = s0_lut[{s0_match4, s0_match3, s0_match2, s0_match1}];
    (* keep *) wire s0_tage_tgt  = s0_lut[{s0_match4, s0_match3, s0_match2, s0_match1}];

    wire [2:0] s0_prov_id   = s0_match4 ? 3'd4 : s0_match3 ? 3'd3 : s0_match2 ? 3'd2 : s0_match1 ? 3'd1 : 3'd0;
    wire [2:0] s0_lo_top_id = s0_match2 ? 3'd2 : (s0_match1 ? 3'd1 : 3'd0);
    wire [2:0] s0_alt_id    = s0_match4 ? (s0_match3 ? 3'd3 : s0_lo_top_id)
                            : s0_match3 ? s0_lo_top_id
                            : s0_match2 ? (s0_match1 ? 3'd1 : 3'd0)
                            :             3'd0;
    wire       s0_weak_prov = s0_match4 ? s0_w4 : s0_match3 ? s0_w3 : s0_match2 ? s0_w2 : s0_match1 ? s0_w1 : 1'b0;

    wire s1_w1 = use_alt_en && ((s1_t1.ctr == 3'd3) || (s1_t1.ctr == 3'd4)) && !s1_t1.u;
    wire s1_w2 = use_alt_en && ((s1_t2.ctr == 3'd3) || (s1_t2.ctr == 3'd4)) && !s1_t2.u;
    wire s1_w3 = use_alt_en && ((s1_t3.ctr == 3'd3) || (s1_t3.ctr == 3'd4)) && !s1_t3.u;
    wire s1_w4 = use_alt_en && ((s1_t4.ctr == 3'd3) || (s1_t4.ctr == 3'd4)) && !s1_t4.u;

    wire [15:0] s1_lut = {
        (s1_w4 ? s1_t3.ctr[2] : s1_t4.ctr[2]),
        (s1_w4 ? s1_t3.ctr[2] : s1_t4.ctr[2]),
        (s1_w4 ? s1_t3.ctr[2] : s1_t4.ctr[2]),
        (s1_w4 ? s1_t3.ctr[2] : s1_t4.ctr[2]),
        (s1_w4 ? s1_t2.ctr[2] : s1_t4.ctr[2]),
        (s1_w4 ? s1_t2.ctr[2] : s1_t4.ctr[2]),
        (s1_w4 ? s1_t1.ctr[2] : s1_t4.ctr[2]),
        (s1_w4 ? s1_t0_val[1] : s1_t4.ctr[2]),
        (s1_w3 ? s1_t2.ctr[2] : s1_t3.ctr[2]),
        (s1_w3 ? s1_t2.ctr[2] : s1_t3.ctr[2]),
        (s1_w3 ? s1_t1.ctr[2] : s1_t3.ctr[2]),
        (s1_w3 ? s1_t0_val[1] : s1_t3.ctr[2]),
        (s1_w2 ? s1_t1.ctr[2] : s1_t2.ctr[2]),
        (s1_w2 ? s1_t0_val[1] : s1_t2.ctr[2]),
        (s1_w1 ? s1_t0_val[1] : s1_t1.ctr[2]),
        s1_t0_val[1]
    };
    (* keep *) wire s1_tage_pred = s1_lut[{s1_match4, s1_match3, s1_match2, s1_match1}];
    (* keep *) wire s1_tage_tgt  = s1_lut[{s1_match4, s1_match3, s1_match2, s1_match1}];

    wire [2:0] s1_prov_id   = s1_match4 ? 3'd4 : s1_match3 ? 3'd3 : s1_match2 ? 3'd2 : s1_match1 ? 3'd1 : 3'd0;
    wire [2:0] s1_lo_top_id = s1_match2 ? 3'd2 : (s1_match1 ? 3'd1 : 3'd0);
    wire [2:0] s1_alt_id    = s1_match4 ? (s1_match3 ? 3'd3 : s1_lo_top_id)
                            : s1_match3 ? s1_lo_top_id
                            : s1_match2 ? (s1_match1 ? 3'd1 : 3'd0)
                            :             3'd0;
    wire       s1_weak_prov = s1_match4 ? s1_w4 : s1_match3 ? s1_w3 : s1_match2 ? s1_w2 : s1_match1 ? s1_w1 : 1'b0;

    // Diagnostic probes
    assign slot0_tage_pred_o     = s0_tage_pred;
    assign slot1_tage_pred_o     = s1_tage_pred;
    assign slot0_tage_prov_o     = s0_prov_id;
    assign slot0_tage_alt_o      = s0_alt_id;
    assign slot0_tage_alt_used_o = s0_weak_prov;
    assign slot1_tage_prov_o     = s1_prov_id;
    assign slot1_tage_alt_o      = s1_alt_id;
    assign slot1_tage_alt_used_o = s1_weak_prov;

    // Precompute carried GHR/CSR transitions from registered ghr_q / csr_q (arrives BEFORE SRAM tCQ!)
    wire s0_is_cond_br = slot0_hit && (slot0_early_entry.br_type == BR_TYPE_COND);
    wire [107:0]           ghr_q_sh0  = {ghr_q[106:0], 1'b0};
    wire [107:0]           ghr_q_sh1  = {ghr_q[106:0], 1'b1};
    wire [107:0]           ghr_q_sh00 = {ghr_q[105:0], 2'b00};
    wire [107:0]           ghr_q_sh01 = {ghr_q[105:0], 2'b01};
    wire tage_csr_bundle_t csr_q_sh0  = update_csr_bundle(csr_q, 1'b0, ghr_q);
    wire tage_csr_bundle_t csr_q_sh1  = update_csr_bundle(csr_q, 1'b1, ghr_q);
    wire tage_csr_bundle_t csr_q_sh00 = update_csr_bundle(csr_q_sh0, 1'b0, ghr_q_sh0);
    wire tage_csr_bundle_t csr_q_sh01 = update_csr_bundle(csr_q_sh0, 1'b1, ghr_q_sh0);

    function automatic tage_csr_bundle_t flip_csr_lsb(input tage_csr_bundle_t c);
        tage_csr_bundle_t o;
        o = c;
        o.csr_idx1[0]  = ~c.csr_idx1[0];
        o.csr_taga1[0] = ~c.csr_taga1[0];
        o.csr_tagb1[0] = ~c.csr_tagb1[0];
        o.csr_idx2[0]  = ~c.csr_idx2[0];
        o.csr_taga2[0] = ~c.csr_taga2[0];
        o.csr_tagb2[0] = ~c.csr_tagb2[0];
        o.csr_idx3[0]  = ~c.csr_idx3[0];
        o.csr_taga3[0] = ~c.csr_taga3[0];
        o.csr_tagb3[0] = ~c.csr_tagb3[0];
        o.csr_idx4[0]  = ~c.csr_idx4[0];
        o.csr_taga4[0] = ~c.csr_taga4[0];
        o.csr_tagb4[0] = ~c.csr_tagb4[0];
        return o;
    endfunction

    function automatic tage_csr_bundle_t apply_f0_hint_csr(
        input tage_csr_bundle_t c, input ghr_t g, input logic [2:0] mode
    );
        ghr_t             g0;
        tage_csr_bundle_t c0, c1, c00, c01;
        g0  = {g[106:0], 1'b0};
        c0  = update_csr_bundle(c,  1'b0, g);
        c1  = flip_csr_lsb(c0);
        c00 = update_csr_bundle(c0, 1'b0, g0);
        c01 = flip_csr_lsb(c00);
        case (mode)
            3'd1:    return c0;
            3'd2:    return c1;
            3'd3:    return c00;
            3'd4:    return c01;
            default: return c;
        endcase
    endfunction

    // Pre-mux flush/recover/early_jal override GHR/CSR in DFF-only cone (0 gates after 1-hot mux!)
    wire              hist_override = flush_valid_i || recover_valid_i || early_jal_valid_i;
    ghr_t             rec_next_ghr, hist_base_ghr;
    tage_csr_bundle_t rec_next_csr, hist_base_csr;
    always_comb begin
        rec_next_ghr  = {chkpt_ghr_table[recover_chkpt_id_i][106:0], recover_actual_taken_i};
        rec_next_csr  = update_csr_bundle(chkpt_csr_table[recover_chkpt_id_i],
                                          recover_actual_taken_i,
                                          chkpt_ghr_table[recover_chkpt_id_i]);
        hist_base_ghr = flush_valid_i     ? next_arch_ghr :
                        recover_valid_i   ? rec_next_ghr :
                        early_jal_valid_i ? early_jal_restore_ghr_i : ghr_q;
        hist_base_csr = flush_valid_i     ? next_arch_csr :
                        recover_valid_i   ? rec_next_csr :
                        early_jal_valid_i ? early_jal_restore_csr_i : csr_q;
    end

    // Pre-apply F0 hint advance to all 5 registered F1 CSR outcomes in DFF-only cone (~0.70 ns)
    tage_csr_bundle_t f0_c_base_raw, f0_c_base, f0_c_sh0, f0_c_sh1, f0_c_sh00, f0_c_sh01;
    always_comb begin
        f0_c_base_raw = apply_f0_hint_csr(csr_q,      ghr_q,      f0_hint_mode);
        f0_c_base     = hist_override ? hist_base_csr : f0_c_base_raw;
        f0_c_sh0      = apply_f0_hint_csr(csr_q_sh0,  ghr_q_sh0,  f0_hint_mode);
        f0_c_sh1      = apply_f0_hint_csr(csr_q_sh1,  ghr_q_sh1,  f0_hint_mode);
        f0_c_sh00     = apply_f0_hint_csr(csr_q_sh00, ghr_q_sh00, f0_hint_mode);
        f0_c_sh01     = apply_f0_hint_csr(csr_q_sh01, ghr_q_sh01, f0_hint_mode);
    end

    logic [107:0]     s1_pre_ghr;
    tage_csr_bundle_t s1_pre_csr;
    always_comb begin
        if (s0_is_cond_br) begin
            s1_pre_ghr = {ghr_q[106:0], s0_tage_pred};
            s1_pre_csr = s0_tage_pred ? csr_q_sh1 : csr_q_sh0;
        end else begin
            s1_pre_ghr = ghr_q;
            s1_pre_csr = csr_q;
        end
    end

    assign slot0_pre_ghr_o   = ghr_q;
    assign slot0_csr_chkpt_o = csr_q;
    assign slot1_pre_ghr_o   = s1_pre_ghr;
    assign slot1_csr_chkpt_o = s1_pre_csr;

    assign slot0_ras_id_o    = ras_cur_id_q;
    assign slot1_ras_id_o    = ras_cur_id_q;
    assign slot0_ras_chkpt_o = '0;
    assign slot1_ras_chkpt_o = '0;

    // Parallel Per-Way Branch Decode (0% TAGE dependency -> TAGE enters ONLY at final 2:1 mux!)
    logic [BTB_WAYS-1:0] w_is_cond;
    logic [BTB_WAYS-1:0] w_uncond_taken;
    logic [BTB_WAYS-1:0] w_raw_tgt_nz;
    logic [BTB_WAYS-1:0] w_raw_tgt_eq;
    logic [BTB_WAYS-1:0] w_raw_use_ras;
    logic [BTB_WAYS-1:0] w_raw_use_ibp;
    logic [BTB_WAYS-1:0] w_raw_use_btb;

    always_comb begin
        for (int w = 0; w < BTB_WAYS; w++) begin
            w_is_cond[w]      = 1'b0;
            w_uncond_taken[w] = 1'b0;
            w_raw_tgt_nz[w]   = 1'b0;
            w_raw_tgt_eq[w]   = 1'b0;
            w_raw_use_ras[w]  = 1'b0;
            w_raw_use_ibp[w]  = 1'b0;
            w_raw_use_btb[w]  = 1'b0;
            case (f1_btb_way[w].br_type)
                BR_TYPE_COND: begin
                    w_is_cond[w]     = 1'b1;
                    w_raw_tgt_nz[w]  = 1'b1; // Non-zero target enforced on BTB install
                    w_raw_tgt_eq[w]  = f1_btb_way_tgt_eq_ubtb[w];
                    w_raw_use_btb[w] = 1'b1;
                end
                BR_TYPE_JAL, BR_TYPE_CALL: begin
                    w_uncond_taken[w] = 1'b1;
                    w_raw_tgt_nz[w]   = 1'b1; // Non-zero target enforced on BTB install
                    w_raw_tgt_eq[w]   = f1_btb_way_tgt_eq_ubtb[w];
                    w_raw_use_btb[w]  = 1'b1;
                end
                BR_TYPE_RET, BR_TYPE_CORO: begin
                    w_uncond_taken[w] = f1_ras_tgt_nz;
                    w_raw_tgt_nz[w]   = f1_ras_tgt_nz;
                    w_raw_tgt_eq[w]   = f1_ras_tgt_eq;
                    w_raw_use_ras[w]  = 1'b1;
                end
                BR_TYPE_JALR, BR_TYPE_IND: begin
                    w_uncond_taken[w] = 1'b1;
                    w_raw_tgt_nz[w]   = 1'b1; // Non-zero target enforced on both BTB & IBP install (0% IBP dependency on sel_tgt_final!)
                    w_raw_tgt_eq[w]   = f1_ibp_hit ? f1_ibp_tgt_eq : f1_btb_way_tgt_eq_ubtb[w];
                    w_raw_use_ibp[w]  = f1_ibp_hit;
                    w_raw_use_btb[w]  = !f1_ibp_hit;
                end
                default: ;
            endcase
        end
    end

    // S4-M2 4-Halfword Same-4B-Half De-Aliasing:
    // Precompute same-4B-half late-way promotion flags (0% TAGE / 0% eq53 dependency)
    wire s0_11_e_uncond = s0_11_w1 ? w_uncond_taken[1] : (s0_11_w0 && w_uncond_taken[0]);
    wire s0_11_e_cond   = s0_11_w1 ? w_is_cond[1]      : (s0_11_w0 && w_is_cond[0]);
    wire s0_11_l_uncond = s0_11_w1 ? w_uncond_taken[0] : w_uncond_taken[1];
    wire s0_11_l_cond   = s0_11_w1 ? w_is_cond[0]      : w_is_cond[1];
    wire s0_11_ul_t0    = s0_11_both && !s0_11_e_uncond && s0_11_l_uncond;
    wire s0_11_ul_t1    = s0_11_both && !(s0_11_e_uncond || s0_11_e_cond) && (s0_11_l_uncond || s0_11_l_cond);

    wire s1_11_e_uncond = s1_11_w1 ? w_uncond_taken[1] : (s1_11_w0 && w_uncond_taken[0]);
    wire s1_11_e_cond   = s1_11_w1 ? w_is_cond[1]      : (s1_11_w0 && w_is_cond[0]);
    wire s1_11_l_uncond = s1_11_w1 ? w_uncond_taken[0] : w_uncond_taken[1];
    wire s1_11_l_cond   = s1_11_w1 ? w_is_cond[0]      : w_is_cond[1];
    wire s1_11_ul_t0    = s1_11_both && !s1_11_e_uncond && s1_11_l_uncond;
    wire s1_11_ul_t1    = s1_11_both && !(s1_11_e_uncond || s1_11_e_cond) && (s1_11_l_uncond || s1_11_l_cond);

    wire slot0_early_is_cond = slot0_early_w1 ? w_is_cond[1]      : (w0_is_s0 && w_is_cond[0]);
    wire slot0_early_uncond  = slot0_early_w1 ? w_uncond_taken[1] : (w0_is_s0 && w_uncond_taken[0]);
    wire slot0_both_ways     = w0_is_s0 && w1_is_s0;
    wire slot0_use_late      = slot0_both_ways && (s0_tage_pred ? s0_11_ul_t1 : s0_11_ul_t0);
    wire slot0_sel_w1        = slot0_use_late ? !slot0_early_w1 : slot0_early_w1;

    wire slot1_early_is_cond = slot1_early_w1 ? w_is_cond[1]      : (w0_is_s1 && w_is_cond[0]);
    wire slot1_both_ways     = w0_is_s1 && w1_is_s1;
    wire slot1_use_late      = slot1_both_ways && (s1_tage_pred ? s1_11_ul_t1 : s1_11_ul_t0);
    wire slot1_sel_w1        = slot1_use_late ? !slot1_early_w1 : slot1_early_w1;

    wire btb_sram_entry_t slot0_entry = slot0_sel_w1 ? f1_btb_way[1] : (w0_is_s0 ? f1_btb_way[0] : '0);
    wire btb_sram_entry_t slot1_entry = slot1_sel_w1 ? f1_btb_way[1] : (w0_is_s1 ? f1_btb_way[0] : '0);

    assign slot0_slot_hw_o = slot0_entry.slot_hw[1:0];
    assign slot1_slot_hw_o = slot1_entry.slot_hw[1:0];

    // Flat per-way taken OR (0 serial slot_sel_w1 depth -> cuts ~250 ps off pred_slot_o & slot*_pred_taken_o!)
    wire w0_s0_take_t = w0_is_s0 && (w_uncond_taken[0] || (w_is_cond[0] && s0_tage_pred)) && w_raw_tgt_nz[0];
    wire w1_s0_take_t = w1_is_s0 && (w_uncond_taken[1] || (w_is_cond[1] && s0_tage_pred)) && w_raw_tgt_nz[1];
    wire w0_s1_take_t = w0_is_s1 && (w_uncond_taken[0] || (w_is_cond[0] && s1_tage_pred)) && w_raw_tgt_nz[0];
    wire w1_s1_take_t = w1_is_s1 && (w_uncond_taken[1] || (w_is_cond[1] && s1_tage_pred)) && w_raw_tgt_nz[1];

    wire slot0_taken       = w0_s0_take_t || w1_s0_take_t;
    wire slot1_taken       = w0_s1_take_t || w1_s1_take_t;
    wire slot1_is_cond_eff = !slot0_early_uncond && slot1_early_is_cond; // nt_hint tracks cond in slot1

    // Precompute 4-bit 1-hot target select & override-disagree for all 4 cases of {s1_tage_pred, s0_tage_pred}
    // IN PARALLEL with TAGE SRAMs (0% TAGE before final 4:1 mux!) and all 4 cases of {h1, h0} in parallel with eq53!
    // Pre-mux IBP into per-way effective target so sel_tgt_final is a single flat 4-bit 1-hot!
    wire [1:0] w_is_ind   = {
        (f1_btb_way[1].br_type == BR_TYPE_JALR) || (f1_btb_way[1].br_type == BR_TYPE_IND),
        (f1_btb_way[0].br_type == BR_TYPE_JALR) || (f1_btb_way[0].br_type == BR_TYPE_IND)
    };
    wire [63:0] w0_eff_tgt = (w_is_ind[0] && f1_ibp_hit) ? f1_ibp_tgt : f1_btb_way[0].target;
    wire [63:0] w1_eff_tgt = (w_is_ind[1] && f1_ibp_hit) ? f1_ibp_tgt : f1_btb_way[1].target;

    // Note: slot0_pred_target_o and slot1_pred_target_o are only consumed when their
    // slot is the predicted redirect slot (pred_redirect_o == 1), where f1_pred_target
    // is the exact 4-halfword de-aliased target (shares 1 flat 64b 4:1 mux -> 500 MHz clean!).
    assign slot0_pred_taken_o  = slot0_taken;
    assign slot0_pred_target_o = f1_pred_target;
    assign slot0_br_type_o     = slot0_hit ? slot0_entry.br_type : BR_TYPE_COND;

    // S3B-M1 Fix 1 [P0-1]: Mask slot1_pred_taken_o when slot0 is predicted taken so
    // a phantom slot0 redirect can never be suppressed by a concurrent slot1 hit.
    assign slot1_pred_taken_o  = !slot0_taken && slot1_taken;
    assign slot1_pred_target_o = f1_pred_target;
    assign slot1_br_type_o     = slot1_hit ? slot1_entry.br_type : BR_TYPE_COND;

    // Flat 5-bit 1-hot F1 history transition select {SH01, SH00, SH1, SH0, NONE}
    // Pre-selected over BOTH {h1, h0} (parallel with eq53!) and {s1_tage_pred, s0_tage_pred},
    // with hist_override folded in (no intermediate (* keep *) barriers so ABC can balance & clone drivers!).
    function automatic logic [4:0] eval_hist_sel_case(input logic t1_p, input logic t0_p);
        logic [4:0] s01, s10, s11;
        logic       s0c_01, s1c_01, s0c_10, s1c_10, s0c_11, s0u_11, s1c_11;
        if (!f1_valid_q || hist_override) return 5'b00001;
        // {h1, h0} == 2'b01 (way 0 only; w_valid_s0[0] and w_valid_s1[0] are mutually exclusive)
        s0c_01 = w_valid_s0[0] && w_is_cond[0];
        s1c_01 = w_valid_s1[0] && w_is_cond[0];
        s01    = s0c_01 ? (t0_p ? 5'b00100 : 5'b00010)
                        : (s1c_01 ? (t1_p ? 5'b00100 : 5'b00010) : 5'b00001);
        // {h1, h0} == 2'b10 (way 1 only; w_valid_s0[1] and w_valid_s1[1] are mutually exclusive)
        s0c_10 = w_valid_s0[1] && w_is_cond[1];
        s1c_10 = w_valid_s1[1] && w_is_cond[1];
        s10    = s0c_10 ? (t0_p ? 5'b00100 : 5'b00010)
                        : (s1c_10 ? (t1_p ? 5'b00100 : 5'b00010) : 5'b00001);
        // {h1, h0} == 2'b11 (both ways hit; earlier halfword wins on same 4B half)
        s0c_11 = s0_11_w1 ? w_is_cond[1]      : (s0_11_w0 && w_is_cond[0]);
        s0u_11 = s0_11_w1 ? w_uncond_taken[1] : (s0_11_w0 && w_uncond_taken[0]);
        s1c_11 = !s0u_11 && (s1_11_w1 ? w_is_cond[1] : (s1_11_w0 && w_is_cond[0]));
        s11    = s0c_11 ? (t0_p ? 5'b00100 : (s1c_11 ? (t1_p ? 5'b10000 : 5'b01000) : 5'b00010))
                        : (s1c_11 ? (t1_p ? 5'b00100 : 5'b00010) : 5'b00001);
        case ({f1_btb_way_hit[1], f1_btb_way_hit[0]})
            2'b00: return 5'b00001;
            2'b01: return s01;
            2'b10: return s10;
            2'b11: return s11;
        endcase
    endfunction

    logic [4:0] hs_t00, hs_t01, hs_t10, hs_t11;
    logic [4:0] f1_hist_sel_g, f1_hist_sel_c, f1_hist_sel_f0;
    always_comb begin
        logic [4:0] sel;
        hs_t00 = eval_hist_sel_case(1'b0, 1'b0);
        hs_t01 = eval_hist_sel_case(1'b0, 1'b1);
        hs_t10 = eval_hist_sel_case(1'b1, 1'b0);
        hs_t11 = eval_hist_sel_case(1'b1, 1'b1);
        case ({s1_tage_pred, s0_tage_pred})
            2'b00: sel = hs_t00;
            2'b01: sel = hs_t01;
            2'b10: sel = hs_t10;
            2'b11: sel = hs_t11;
        endcase
        f1_hist_sel_g  = sel;
        f1_hist_sel_c  = sel;
        f1_hist_sel_f0 = sel;
    end

    wire ghr_t f1_next_ghr = ({108{f1_hist_sel_g[4]}} & ghr_q_sh01) |
                             ({108{f1_hist_sel_g[3]}} & ghr_q_sh00) |
                             ({108{f1_hist_sel_g[2]}} & ghr_q_sh1)  |
                             ({108{f1_hist_sel_g[1]}} & ghr_q_sh0)  |
                             ({108{f1_hist_sel_g[0]}} & hist_base_ghr);
    wire tage_csr_bundle_t f1_next_csr = tage_csr_bundle_t'(
                             ({106{f1_hist_sel_c[4]}} & 106'(csr_q_sh01)) |
                             ({106{f1_hist_sel_c[3]}} & 106'(csr_q_sh00)) |
                             ({106{f1_hist_sel_c[2]}} & 106'(csr_q_sh1))  |
                             ({106{f1_hist_sel_c[1]}} & 106'(csr_q_sh0))  |
                             ({106{f1_hist_sel_c[0]}} & 106'(hist_base_csr)));
    wire tage_csr_bundle_t f0_next_csr = tage_csr_bundle_t'(
                             ({106{f1_hist_sel_f0[4]}} & 106'(f0_c_sh01)) |
                             ({106{f1_hist_sel_f0[3]}} & 106'(f0_c_sh00)) |
                             ({106{f1_hist_sel_f0[2]}} & 106'(f0_c_sh1))  |
                             ({106{f1_hist_sel_f0[1]}} & 106'(f0_c_sh0))  |
                             ({106{f1_hist_sel_f0[0]}} & 106'(f0_c_base)));

    wire [3:0] w0_sel_vec = {!w_raw_use_ras[0], 1'b0,              w_raw_use_ras[0], 1'b0};
    wire [3:0] w1_sel_vec = {1'b0,              !w_raw_use_ras[1], w_raw_use_ras[1], 1'b0};
    (* keep *) wire w0_dis = !f1_ubtb_taken_q || !w_raw_tgt_eq[0] || (f1_ubtb_slot_hw_q != f1_btb_way[0].slot_hw[1:0]);
    (* keep *) wire w1_dis = !f1_ubtb_taken_q || !w_raw_tgt_eq[1] || (f1_ubtb_slot_hw_q != f1_btb_way[1].slot_hw[1:0]);

    function automatic logic [4:0] eval_sel_dis_case(input logic t1_p, input logic t0_p);
        logic [1:0] wt;
        logic       w0_ot, w1_ot;
        logic [3:0] s01, s10, s11, sf;
        logic       d01, d10, d11, df;
        wt[0] = f1_valid_q && (w_uncond_taken[0] || (w_is_cond[0] && (w_valid_s1[0] ? t1_p : t0_p))) && w_raw_tgt_nz[0];
        wt[1] = f1_valid_q && (w_uncond_taken[1] || (w_is_cond[1] && (w_valid_s1[1] ? t1_p : t0_p))) && w_raw_tgt_nz[1];
        w0_ot = (w_valid_s0[0] || w_valid_s1[0]) && wt[0];
        w1_ot = (w_valid_s0[1] || w_valid_s1[1]) && wt[1];
        s01   = w0_ot ? w0_sel_vec : 4'b0001;
        d01   = w0_ot ? w0_dis     : f1_ubtb_taken_q;
        s10   = w1_ot ? w1_sel_vec : 4'b0001;
        d10   = w1_ot ? w1_dis     : f1_ubtb_taken_q;
        if (s0_11_w1 && wt[1]) begin
            s11 = w1_sel_vec; d11 = w1_dis;
        end else if (s0_11_w0 && wt[0]) begin
            s11 = w0_sel_vec; d11 = w0_dis;
        end else if (s0_11_both && (s0_11_w1 ? wt[0] : wt[1])) begin
            s11 = s0_11_w1 ? w0_sel_vec : w1_sel_vec;
            d11 = s0_11_w1 ? w0_dis     : w1_dis;
        end else if (s1_11_w1 && wt[1]) begin
            s11 = w1_sel_vec; d11 = w1_dis;
        end else if (s1_11_w0 && wt[0]) begin
            s11 = w0_sel_vec; d11 = w0_dis;
        end else if (s1_11_both && (s1_11_w1 ? wt[0] : wt[1])) begin
            s11 = s1_11_w1 ? w0_sel_vec : w1_sel_vec;
            d11 = s1_11_w1 ? w0_dis     : w1_dis;
        end else begin
            s11 = 4'b0001;    d11 = f1_ubtb_taken_q;
        end
        case ({f1_btb_way_hit[1], f1_btb_way_hit[0]})
            2'b00: begin sf = 4'b0001; df = f1_ubtb_taken_q; end
            2'b01: begin sf = s01;     df = d01;             end
            2'b10: begin sf = s10;     df = d10;             end
            2'b11: begin sf = s11;     df = d11;             end
        endcase
        return {df, sf};
    endfunction

    (* keep *) logic [4:0] sd_t00, sd_t01, sd_t10, sd_t11;
    always_comb begin
        sd_t00 = eval_sel_dis_case(1'b0, 1'b0);
        sd_t01 = eval_sel_dis_case(1'b0, 1'b1);
        sd_t10 = eval_sel_dis_case(1'b1, 1'b0);
        sd_t11 = eval_sel_dis_case(1'b1, 1'b1);
    end

    (* keep *) logic [3:0] sel_tgt_lo, sel_tgt_hi;
    (* keep *) logic       f1_disagrees_ubtb;
    (* keep *) logic       f1_pred_taken_w;
    always_comb begin
        case ({s1_tage_tgt, s0_tage_tgt})
            2'b00: begin sel_tgt_lo = sd_t00[3:0]; sel_tgt_hi = sd_t00[3:0]; f1_disagrees_ubtb = sd_t00[4]; f1_pred_taken_w = !sd_t00[0]; end
            2'b01: begin sel_tgt_lo = sd_t01[3:0]; sel_tgt_hi = sd_t01[3:0]; f1_disagrees_ubtb = sd_t01[4]; f1_pred_taken_w = !sd_t01[0]; end
            2'b10: begin sel_tgt_lo = sd_t10[3:0]; sel_tgt_hi = sd_t10[3:0]; f1_disagrees_ubtb = sd_t10[4]; f1_pred_taken_w = !sd_t10[0]; end
            2'b11: begin sel_tgt_lo = sd_t11[3:0]; sel_tgt_hi = sd_t11[3:0]; f1_disagrees_ubtb = sd_t11[4]; f1_pred_taken_w = !sd_t11[0]; end
        endcase
    end

    wire f1_take_s0 = f1_valid_q && slot0_taken;
    wire f1_take_s1 = f1_valid_q && !slot0_taken && slot1_taken;
    wire f1_pred_taken       = f1_pred_taken_w;
    wire f1_pred_slot        = f1_take_s1;
    wire branch_type_t f1_pred_br_type = f1_take_s0 ? slot0_entry.br_type : (f1_take_s1 ? slot1_entry.br_type : BR_TYPE_COND);
    wire [2:0]         f1_pred_slot_hw = f1_take_s0 ? slot0_entry.slot_hw : (f1_take_s1 ? slot1_entry.slot_hw : 3'd0);
    wire               f1_pred_is_rvc  = f1_take_s0 ? slot0_entry.is_rvc  : (f1_take_s1 ? slot1_entry.is_rvc  : 1'b0);

    wire [63:0] f1_pred_target = {
        ({32{sel_tgt_hi[3]}} & w0_eff_tgt[63:32])    |
        ({32{sel_tgt_hi[2]}} & w1_eff_tgt[63:32])    |
        ({32{sel_tgt_hi[1]}} & ras_top_val_q[63:32]) |
        ({32{sel_tgt_hi[0]}} & f1_seq_pc_q[63:32]),
        ({32{sel_tgt_lo[3]}} & w0_eff_tgt[31:0])     |
        ({32{sel_tgt_lo[2]}} & w1_eff_tgt[31:0])     |
        ({32{sel_tgt_lo[1]}} & ras_top_val_q[31:0])  |
        ({32{sel_tgt_lo[0]}} & f1_seq_pc_q[31:0])
    };

    assign pred_redirect_o      = f1_pred_taken;
    assign pred_target_o        = f1_pred_target;
    assign pred_slot_o          = f1_pred_slot;
    assign f1_override_valid_o  = f1_valid_q && f1_disagrees_ubtb;
    assign f1_override_target_o = f1_pred_target;

    // Performance Events (RAS call/ret HPM pulses registered 1 cycle -> 0 SRAM->output path!)
    logic event_ras_call_q, event_ras_ret_q;
    assign event_btb_hit_o   = f1_valid_q && (slot0_hit || slot1_hit);
    assign event_btb_miss_o  = f1_valid_q && !slot0_hit && !slot1_hit;
    assign event_cond_pred_o = f1_valid_q && (slot0_early_is_cond || slot1_early_is_cond);
    assign event_ras_call_o  = event_ras_call_q;
    assign event_ras_ret_o   = event_ras_ret_q;

    // Speculative RAS next-state for Stage F1 (single-level 32:1 mux via cached ras_cur_prev_q!)
    wire [4:0]  ras_pop_node = ras_cur_prev_q;
    wire [4:0]  ras_pop_prev = (ras_wb_valid_q && (ras_cur_prev_q == ras_wb_idx_q))
                             ? ras_wb_prev_q
                             : ras_node_q[ras_cur_prev_q].prev_idx;
    wire [63:0] ras_pop_top  = (ras_cur_depth_q > 5'd1)
                             ? ((ras_wb_valid_q && (ras_cur_prev_q == ras_wb_idx_q))
                                ? ras_wb_addr_q
                                : ras_node_q[ras_cur_prev_q].addr)
                             : 64'd0;

    wire [4:0] ras_depth_inc  = (ras_cur_depth_q < 5'd16) ? (ras_cur_depth_q + 5'd1) : 5'd16;
    wire [4:0] ras_depth_dec  = ras_cur_depth_q - 5'd1;
    wire       ras_depth_nz   = (ras_cur_depth_q > 5'd0);
    wire [4:0] ras_coro_prev  = ras_depth_nz ? ras_pop_node    : ras_cur_node_q;
    wire [4:0] ras_coro_depth = ras_depth_nz ? ras_cur_depth_q : 5'd1;

    wire w0_call = (f1_btb_way[0].br_type == BR_TYPE_CALL);
    wire w1_call = (f1_btb_way[1].br_type == BR_TYPE_CALL);
    wire w0_ret  = (f1_btb_way[0].br_type == BR_TYPE_RET);
    wire w1_ret  = (f1_btb_way[1].br_type == BR_TYPE_RET);
    wire w0_coro = (f1_btb_way[0].br_type == BR_TYPE_CORO);
    wire w1_coro = (f1_btb_way[1].br_type == BR_TYPE_CORO);

    // S3B-M1: Zero-adder per-way speculative RAS return PC (PC+2 for RVC, PC+4 for 32-bit)
    wire [63:0] w0_ret_pc = {
        (f1_btb_way[0].slot_hw[1] && (f1_btb_way[0].slot_hw[0] || !f1_btb_way[0].is_rvc)) ? f1_seq_pc_q[63:3] : f1_pc_q[63:3],
        2'(f1_btb_way[0].slot_hw[1:0] + (f1_btb_way[0].is_rvc ? 2'd1 : 2'd2)),
        1'b0
    };
    wire [63:0] w1_ret_pc = {
        (f1_btb_way[1].slot_hw[1] && (f1_btb_way[1].slot_hw[0] || !f1_btb_way[1].is_rvc)) ? f1_seq_pc_q[63:3] : f1_pc_q[63:3],
        2'(f1_btb_way[1].slot_hw[1:0] + (f1_btb_way[1].is_rvc ? 2'd1 : 2'd2)),
        1'b0
    };

    // Parallel {h1, h0} & {t1_p, t0_p} pre-select for RAS op flags:
    // Because BTB has 2 ways, s0_11_both (both in s0), s1_11_both (both in s1), and
    // cross-slot (1 in s0, 1 in s1) are strictly mutually exclusive — cuts 4+ logic levels!
    // Output bits [6:0]: {mut, alloc, push_w0, push_w1, do_call, do_ret, do_coro}
    wire       w0_ret_v = w0_ret && ras_depth_nz;
    wire       w1_ret_v = w1_ret && ras_depth_nz;
    wire [6:0] w0_ras_vec = {w0_call || w0_ret_v || w0_coro, w0_call || w0_coro, w0_call || w0_coro, 1'b0, w0_call, w0_ret_v, w0_coro};
    wire [6:0] w1_ras_vec = {w1_call || w1_ret_v || w1_coro, w1_call || w1_coro, 1'b0, w1_call || w1_coro, w1_call, w1_ret_v, w1_coro};
    wire       w0_ras_any = w0_call || w0_ret_v || w0_coro;
    wire       w1_ras_any = w1_call || w1_ret_v || w1_coro;

    function automatic logic [6:0] eval_ras_ops_11(input logic t1_p, input logic t0_p);
        logic       s0_e_taken, s1_e_taken, w0_s0_blk, w1_s0_blk;
        logic [6:0] r_s0_both, r_s1_both, r_cross;
        // Case A: both ways in slot0 (slot1 empty)
        s0_e_taken = s0_11_w1 ? (w_uncond_taken[1] || (w_is_cond[1] && t0_p))
                              : (w_uncond_taken[0] || (w_is_cond[0] && t0_p));
        r_s0_both  = s0_11_w1 ? (s0_e_taken ? w1_ras_vec : w0_ras_vec)
                              : (s0_e_taken ? w0_ras_vec : w1_ras_vec);
        // Case B: both ways in slot1 (slot0 empty)
        s1_e_taken = s1_11_w1 ? (w_uncond_taken[1] || (w_is_cond[1] && t1_p))
                              : (w_uncond_taken[0] || (w_is_cond[0] && t1_p));
        r_s1_both  = s1_11_w1 ? (s1_e_taken ? w1_ras_vec : w0_ras_vec)
                              : (s1_e_taken ? w0_ras_vec : w1_ras_vec);
        // Case C: at most 1 way in slot0 and 1 way in slot1 (no same-half competition)
        w0_s0_blk  = w_valid_s0[0] && (w0_ras_any || w_uncond_taken[0] || (w_is_cond[0] && t0_p));
        w1_s0_blk  = w_valid_s0[1] && (w1_ras_any || w_uncond_taken[1] || (w_is_cond[1] && t0_p));
        if (w_valid_s0[0] && w_valid_s1[1])      r_cross = w0_s0_blk ? w0_ras_vec : w1_ras_vec;
        else if (w_valid_s0[1] && w_valid_s1[0]) r_cross = w1_s0_blk ? w1_ras_vec : w0_ras_vec;
        else if (w_valid_s0[0] || w_valid_s1[0]) r_cross = w0_ras_vec;
        else if (w_valid_s0[1] || w_valid_s1[1]) r_cross = w1_ras_vec;
        else                                     r_cross = 7'd0;

        if (s0_11_both)      return r_s0_both;
        else if (s1_11_both) return r_s1_both;
        else                 return r_cross;
    endfunction

    wire [6:0] ras_ops_01 = (w_valid_s0[0] || w_valid_s1[0]) ? w0_ras_vec : 7'd0;
    wire [6:0] ras_ops_10 = (w_valid_s0[1] || w_valid_s1[1]) ? w1_ras_vec : 7'd0;
    (* keep *) logic [6:0] ras_ops_t00, ras_ops_t01, ras_ops_t10, ras_ops_t11;
    (* keep *) logic [6:0] ras_ops_final;
    always_comb begin
        logic [6:0] r11_00, r11_01, r11_10, r11_11;
        r11_00 = eval_ras_ops_11(1'b0, 1'b0);
        r11_01 = eval_ras_ops_11(1'b0, 1'b1);
        r11_10 = eval_ras_ops_11(1'b1, 1'b0);
        r11_11 = eval_ras_ops_11(1'b1, 1'b1);
        case ({f1_btb_way_hit[1], f1_btb_way_hit[0]})
            2'b00: begin ras_ops_t00 = 7'd0;       ras_ops_t01 = 7'd0;       ras_ops_t10 = 7'd0;       ras_ops_t11 = 7'd0;       end
            2'b01: begin ras_ops_t00 = ras_ops_01; ras_ops_t01 = ras_ops_01; ras_ops_t10 = ras_ops_01; ras_ops_t11 = ras_ops_01; end
            2'b10: begin ras_ops_t00 = ras_ops_10; ras_ops_t01 = ras_ops_10; ras_ops_t10 = ras_ops_10; ras_ops_t11 = ras_ops_10; end
            2'b11: begin ras_ops_t00 = r11_00;     ras_ops_t01 = r11_01;     ras_ops_t10 = r11_10;     ras_ops_t11 = r11_11;     end
        endcase
        case ({s1_tage_pred, s0_tage_pred})
            2'b00: ras_ops_final = ras_ops_t00;
            2'b01: ras_ops_final = ras_ops_t01;
            2'b10: ras_ops_final = ras_ops_t10;
            2'b11: ras_ops_final = ras_ops_t11;
        endcase
    end

    wire        spec_ras_mutated    = ras_ops_final[6];
    wire        spec_ras_alloc_node = ras_ops_final[5];
    wire        ras_push_w0         = ras_ops_final[4];
    wire        ras_push_w1         = ras_ops_final[3];
    wire        ras_do_call         = ras_ops_final[2];
    wire        ras_do_ret          = ras_ops_final[1];
    wire        ras_do_coro         = ras_ops_final[0];
    wire [63:0] spec_ras_push_addr  = ras_push_w0 ? w0_ret_pc : (ras_push_w1 ? w1_ret_pc : 64'd0);
    wire [4:0]  spec_ras_push_prev  = ras_do_coro ? ras_coro_prev : ras_cur_node_q;
    wire [4:0]  spec_ras_next_node  = spec_ras_alloc_node ? ras_node_alloc_q : (ras_do_ret ? ras_pop_node : ras_cur_node_q);
    wire [4:0]  spec_ras_next_prev  = spec_ras_alloc_node ? spec_ras_push_prev : (ras_do_ret ? ras_pop_prev : ras_cur_prev_q);
    wire [4:0]  spec_ras_next_depth = ras_do_call ? ras_depth_inc :
                                      ras_do_ret  ? ras_depth_dec :
                                      ras_do_coro ? ras_coro_depth : ras_cur_depth_q;

    // Flat 1-hot next-state muxes for RAS controls (pre-selects flush/recover/early_jal/hold in DFF-only cone!)
    wire        ras_override_en = flush_valid_i || recover_valid_i || early_jal_valid_i;
    ras_ptr_chkpt_t ras_ej_meta;
    always_comb ras_ej_meta = read_ras_chkpt(early_jal_restore_ras_id_i);
    wire [63:0] ras_ej_top_val  = ras_ej_meta.tos_val;
    wire [63:0] ras_base_top    = flush_valid_i     ? ((next_arch_ras_depth > 5'd0) ? next_arch_ras_array[next_arch_ras_tos] : 64'd0)
                                : recover_valid_i   ? chkpt_ras_meta_q[recover_chkpt_id_i].tos_val
                                : early_jal_valid_i ? ras_ej_top_val
                                :                     ras_top_val_q;
    wire [4:0]  ras_base_prev   = flush_valid_i     ? {1'b0, 4'(next_arch_ras_tos - 4'd1)}
                                : recover_valid_i   ? chkpt_ras_meta_q[recover_chkpt_id_i].prev_idx
                                : early_jal_valid_i ? ras_ej_meta.prev_idx
                                :                     ras_cur_prev_q;
    wire [4:0]  ras_base_node   = flush_valid_i     ? {1'b0, next_arch_ras_tos}
                                : recover_valid_i   ? chkpt_ras_meta_q[recover_chkpt_id_i].node_idx
                                : early_jal_valid_i ? ras_ej_meta.node_idx
                                :                     ras_cur_node_q;
    wire [4:0]  ras_base_depth  = flush_valid_i     ? next_arch_ras_depth
                                : recover_valid_i   ? chkpt_ras_meta_q[recover_chkpt_id_i].depth
                                : early_jal_valid_i ? ras_ej_meta.depth
                                :                     ras_cur_depth_q;
    wire [4:0]  ras_base_alloc  = flush_valid_i     ? 5'd16 : ras_node_alloc_q;
    wire ras_chkpt_id_t ras_base_cid = (flush_valid_i || recover_valid_i) ? '0
                                     : early_jal_valid_i                  ? early_jal_restore_ras_id_i
                                     :                                      ras_cur_id_q;
    wire ras_chkpt_id_t ras_base_aid = (flush_valid_i || recover_valid_i) ? RAS_CHKPT_IDX_W'(1)
                                     : early_jal_valid_i                  ? next_ras_alloc_id(early_jal_restore_ras_id_i)
                                     :                                      ras_alloc_id_q;
    wire ras_chkpt_id_t ras_aid_inc  = next_ras_alloc_id(ras_alloc_id_q);
    wire [4:0]  ras_node_alloc_inc   = ras_node_alloc_q + 5'd1;
    wire        ras_spec_en     = !ras_override_en && f1_valid_q;

    wire ras_top_sel_w0   = ras_spec_en && ras_push_w0;
    wire ras_top_sel_w1   = ras_spec_en && ras_push_w1;
    wire ras_top_sel_pop  = ras_spec_en && ras_do_ret;
    wire ras_top_sel_base = !(ras_spec_en && spec_ras_mutated);

    wire ras_prev_sel_call = ras_spec_en && ras_do_call;
    wire ras_prev_sel_coro = ras_spec_en && ras_do_coro;
    wire ras_prev_sel_pop  = ras_spec_en && ras_do_ret;
    wire ras_prev_sel_base = ras_top_sel_base;

    wire [63:0] ras_next_top_flat  = ({64{ras_top_sel_w0}}   & w0_ret_pc)    |
                                     ({64{ras_top_sel_w1}}   & w1_ret_pc)    |
                                     ({64{ras_top_sel_pop}}  & ras_pop_top)  |
                                     ({64{ras_top_sel_base}} & ras_base_top);

    // Direct {s1_tage_pred, s0_tage_pred} 4:1 final muxes for RAS depth/node/prev (cuts 2 levels off TAGE->RAS!)
    function automatic logic [4:0] ras_depth_for_ops(input logic [6:0] ops);
        if (!ras_spec_en || !ops[6]) return ras_base_depth;
        else if (ops[2])             return ras_depth_inc;
        else if (ops[1])             return ras_depth_dec;
        else if (ops[0])             return ras_coro_depth;
        else                         return ras_base_depth;
    endfunction
    function automatic logic [4:0] ras_node_for_ops(input logic [6:0] ops);
        if (!ras_spec_en || !ops[6]) return ras_base_node;
        else if (ops[5])             return ras_node_alloc_q;
        else if (ops[1])             return ras_pop_node;
        else                         return ras_base_node;
    endfunction
    function automatic logic [4:0] ras_prev_for_ops(input logic [6:0] ops);
        if (!ras_spec_en || !ops[6]) return ras_base_prev;
        else if (ops[2])             return ras_cur_node_q;
        else if (ops[0])             return ras_coro_prev;
        else if (ops[1])             return ras_pop_prev;
        else                         return ras_base_prev;
    endfunction

    (* keep *) wire [4:0] ras_d_t00 = ras_depth_for_ops(ras_ops_t00);
    (* keep *) wire [4:0] ras_d_t01 = ras_depth_for_ops(ras_ops_t01);
    (* keep *) wire [4:0] ras_d_t10 = ras_depth_for_ops(ras_ops_t10);
    (* keep *) wire [4:0] ras_d_t11 = ras_depth_for_ops(ras_ops_t11);
    (* keep *) wire [4:0] ras_n_t00 = ras_node_for_ops(ras_ops_t00);
    (* keep *) wire [4:0] ras_n_t01 = ras_node_for_ops(ras_ops_t01);
    (* keep *) wire [4:0] ras_n_t10 = ras_node_for_ops(ras_ops_t10);
    (* keep *) wire [4:0] ras_n_t11 = ras_node_for_ops(ras_ops_t11);
    (* keep *) wire [4:0] ras_p_t00 = ras_prev_for_ops(ras_ops_t00);
    (* keep *) wire [4:0] ras_p_t01 = ras_prev_for_ops(ras_ops_t01);
    (* keep *) wire [4:0] ras_p_t10 = ras_prev_for_ops(ras_ops_t10);
    (* keep *) wire [4:0] ras_p_t11 = ras_prev_for_ops(ras_ops_t11);

    logic [4:0] ras_next_prev_flat, ras_next_node_flat, ras_next_depth_flat;
    always_comb begin
        case ({s1_tage_pred, s0_tage_pred})
            2'b00: begin ras_next_depth_flat = ras_d_t00; ras_next_node_flat = ras_n_t00; ras_next_prev_flat = ras_p_t00; end
            2'b01: begin ras_next_depth_flat = ras_d_t01; ras_next_node_flat = ras_n_t01; ras_next_prev_flat = ras_p_t01; end
            2'b10: begin ras_next_depth_flat = ras_d_t10; ras_next_node_flat = ras_n_t10; ras_next_prev_flat = ras_p_t10; end
            2'b11: begin ras_next_depth_flat = ras_d_t11; ras_next_node_flat = ras_n_t11; ras_next_prev_flat = ras_p_t11; end
        endcase
    end
    wire        ras_spec_alloc_en   = ras_spec_en && spec_ras_alloc_node;
    wire        ras_spec_mut_en     = ras_spec_en && spec_ras_mutated;
    wire [4:0]  ras_next_alloc_flat = ras_spec_alloc_en ? ras_node_alloc_inc : ras_base_alloc;
    wire ras_chkpt_id_t ras_next_cid_flat = ras_spec_mut_en ? ras_alloc_id_q : ras_base_cid;
    wire ras_chkpt_id_t ras_next_aid_flat = ras_spec_mut_en ? ras_aid_inc    : ras_base_aid;

    wire [63:0] spec_ras_next_top = ras_push_w0 ? w0_ret_pc :
                                    ras_push_w1 ? w1_ret_pc :
                                    ras_do_ret  ? ras_pop_top : ras_top_val_q;

    // =========================================================================
    // 8. Stage T1: Pipelined Sync-SRAM Training Compute (T0 RD -> T1 Eval -> T2 WR)
    // =========================================================================
    logic [63:0]      tr_s1_pc_q;
    logic             tr_s1_taken_q;
    logic [63:0]      tr_s1_target_q;
    branch_type_t     tr_s1_br_type_q;
    logic             tr_s1_is_rvc_q;
    tage_csr_bundle_t tr_s1_csr_q;
    logic [8:0]       tr_s1_btb_set_q;
    logic [9:0]       tr_s1_t0_set_q;
    logic [8:0]       tr_s1_t1_idx_q, tr_s1_t2_idx_q, tr_s1_t3_idx_q, tr_s1_t4_idx_q;

    // 1-cycle train-write-to-train-read forwarding when T2 writes same index T0 read
    logic [1:0]       tr_s1_btb_byp_mask_q;
    logic [255:0]     tr_s1_btb_byp_data_q;
    logic [1:0]       tr_s1_t0_byp_mask_q;
    logic [3:0]       tr_s1_t0_byp_data_q;
    logic [1:0]       tr_s1_t1_byp_mask_q, tr_s1_t2_byp_mask_q, tr_s1_t3_byp_mask_q, tr_s1_t4_byp_mask_q;
    logic [31:0]      tr_s1_t1_byp_data_q, tr_s1_t2_byp_data_q, tr_s1_t3_byp_data_q, tr_s1_t4_byp_data_q;

    wire                 tr1_slot    = tr_s1_pc_q[2];
    wire [BTB_TAG_W-1:0] tr1_btb_tag = tr_s1_pc_q[63:12];

    // Effective BTB ways for T1 (with T2 forwarding + live T2 bypass)
    btb_sram_entry_t tr1_btb_w [BTB_WAYS];
    logic [1:0]      tr1_btb_v;
    logic            tr1_btb_plru;
    always_comb begin
        logic [255:0] raw_btb;
        raw_btb[127:0]   = tr_s1_btb_byp_mask_q[0] ? tr_s1_btb_byp_data_q[127:0]   : btb_train_rdata[127:0];
        raw_btb[255:128] = tr_s1_btb_byp_mask_q[1] ? tr_s1_btb_byp_data_q[255:128] : btb_train_rdata[255:128];
        if (tr_s2_btb_wen_q && (tr_s2_btb_set_q == tr_s1_btb_set_q)) begin
            if (tr_s2_btb_wmask_q[0]) raw_btb[127:0]   = tr_s2_btb_wdata_q[127:0];
            if (tr_s2_btb_wmask_q[1]) raw_btb[255:128] = tr_s2_btb_wdata_q[255:128];
            tr1_btb_v    = btb_valid_q[tr_s1_btb_set_q] | tr_s2_btb_wmask_q;
            tr1_btb_plru = tr_s2_btb_plru_q;
        end else begin
            tr1_btb_v    = btb_valid_q[tr_s1_btb_set_q];
            tr1_btb_plru = btb_plru_q[tr_s1_btb_set_q];
        end
        tr1_btb_w[0] = btb_sram_entry_t'(raw_btb[127:0]);
        tr1_btb_w[1] = btb_sram_entry_t'(raw_btb[255:128]);
    end

    logic tr1_btb_way;
    always_comb begin
        tr1_btb_way = tr1_btb_plru;
        for (int w = 0; w < BTB_WAYS; w++) begin
            if (tr1_btb_v[w] && (tr1_btb_w[w].tag == tr1_btb_tag) && (tr1_btb_w[w].slot_hw[1:0] == tr_s1_pc_q[2:1])) begin
                tr1_btb_way = 1'(w);
            end
        end
    end

    // Stage T1a -> T1b Pipeline Registers for TAGE Training (breaks u_t0..t4_train SRAM launch!)
    logic             tr_s1b_slot_q;
    logic             tr_s1b_taken_q;
    logic [9:0]       tr_s1b_t0_set_q;
    logic [8:0]       tr_s1b_t1_idx_q, tr_s1b_t2_idx_q, tr_s1b_t3_idx_q, tr_s1b_t4_idx_q;
    logic [7:0]       tr_s1b_tag1_q, tr_s1b_tag2_q;
    logic [8:0]       tr_s1b_tag3_q;
    logic [9:0]       tr_s1b_tag4_q;
    logic [1:0]       tr_s1b_t0_raw_q;
    tage_sram_slot_t  tr_s1b_t1_ent_q, tr_s1b_t2_ent_q, tr_s1b_t3_ent_q, tr_s1b_t4_ent_q;

    // Stage T1a: 1-level slot + bypass capture directly from T0..T4 train SRAMs (< 0.15 ns comb!)
    wire tr1a_s2_t0_hit = tr_s2_t0_wen_q && (tr_s2_t0_set_q == tr_s1_t0_set_q) && tr_s2_t0_wmask_q[tr1_slot];
    wire tr1a_s2_t1_hit = tr_s2_t1_wen_q && (tr_s2_t1_idx_q == tr_s1_t1_idx_q) && tr_s2_t1_wmask_q[tr1_slot];
    wire tr1a_s2_t2_hit = tr_s2_t2_wen_q && (tr_s2_t2_idx_q == tr_s1_t2_idx_q) && tr_s2_t2_wmask_q[tr1_slot];
    wire tr1a_s2_t3_hit = tr_s2_t3_wen_q && (tr_s2_t3_idx_q == tr_s1_t3_idx_q) && tr_s2_t3_wmask_q[tr1_slot];
    wire tr1a_s2_t4_hit = tr_s2_t4_wen_q && (tr_s2_t4_idx_q == tr_s1_t4_idx_q) && tr_s2_t4_wmask_q[tr1_slot];

    wire [1:0] tr1a_t0_raw = tr1a_s2_t0_hit                ? (tr1_slot ? tr_s2_t0_wdata_q[3:2] : tr_s2_t0_wdata_q[1:0]) :
                             tr_s1_t0_byp_mask_q[tr1_slot] ? (tr1_slot ? tr_s1_t0_byp_data_q[3:2] : tr_s1_t0_byp_data_q[1:0]) :
                                                             (tr1_slot ? t0_train_rdata[3:2] : t0_train_rdata[1:0]);
    wire tage_sram_slot_t tr1a_t1_ent = tage_sram_slot_t'(
        tr1a_s2_t1_hit                ? (tr1_slot ? tr_s2_t1_wdata_q[31:16] : tr_s2_t1_wdata_q[15:0]) :
        tr_s1_t1_byp_mask_q[tr1_slot] ? (tr1_slot ? tr_s1_t1_byp_data_q[31:16] : tr_s1_t1_byp_data_q[15:0]) :
                                        (tr1_slot ? t1_train_rdata[31:16] : t1_train_rdata[15:0]));
    wire tage_sram_slot_t tr1a_t2_ent = tage_sram_slot_t'(
        tr1a_s2_t2_hit                ? (tr1_slot ? tr_s2_t2_wdata_q[31:16] : tr_s2_t2_wdata_q[15:0]) :
        tr_s1_t2_byp_mask_q[tr1_slot] ? (tr1_slot ? tr_s1_t2_byp_data_q[31:16] : tr_s1_t2_byp_data_q[15:0]) :
                                        (tr1_slot ? t2_train_rdata[31:16] : t2_train_rdata[15:0]));
    wire tage_sram_slot_t tr1a_t3_ent = tage_sram_slot_t'(
        tr1a_s2_t3_hit                ? (tr1_slot ? tr_s2_t3_wdata_q[31:16] : tr_s2_t3_wdata_q[15:0]) :
        tr_s1_t3_byp_mask_q[tr1_slot] ? (tr1_slot ? tr_s1_t3_byp_data_q[31:16] : tr_s1_t3_byp_data_q[15:0]) :
                                        (tr1_slot ? t3_train_rdata[31:16] : t3_train_rdata[15:0]));
    wire tage_sram_slot_t tr1a_t4_ent = tage_sram_slot_t'(
        tr1a_s2_t4_hit                ? (tr1_slot ? tr_s2_t4_wdata_q[31:16] : tr_s2_t4_wdata_q[15:0]) :
        tr_s1_t4_byp_mask_q[tr1_slot] ? (tr1_slot ? tr_s1_t4_byp_data_q[31:16] : tr_s1_t4_byp_data_q[15:0]) :
                                        (tr1_slot ? t4_train_rdata[31:16] : t4_train_rdata[15:0]));

    // Stage T1b: Pure DFF->DFF TAGE Provider/Alloc Compute (with live T2 write forwarding)
    wire tr1b_s2_t0_hit = tr_s2_t0_wen_q && (tr_s2_t0_set_q == tr_s1b_t0_set_q) && tr_s2_t0_wmask_q[tr_s1b_slot_q];
    wire tr1b_s2_t1_hit = tr_s2_t1_wen_q && (tr_s2_t1_idx_q == tr_s1b_t1_idx_q) && tr_s2_t1_wmask_q[tr_s1b_slot_q];
    wire tr1b_s2_t2_hit = tr_s2_t2_wen_q && (tr_s2_t2_idx_q == tr_s1b_t2_idx_q) && tr_s2_t2_wmask_q[tr_s1b_slot_q];
    wire tr1b_s2_t3_hit = tr_s2_t3_wen_q && (tr_s2_t3_idx_q == tr_s1b_t3_idx_q) && tr_s2_t3_wmask_q[tr_s1b_slot_q];
    wire tr1b_s2_t4_hit = tr_s2_t4_wen_q && (tr_s2_t4_idx_q == tr_s1b_t4_idx_q) && tr_s2_t4_wmask_q[tr_s1b_slot_q];

    wire [1:0] tr1_t0_val = (tr1b_s2_t0_hit ? (tr_s1b_slot_q ? tr_s2_t0_wdata_q[3:2] : tr_s2_t0_wdata_q[1:0]) : tr_s1b_t0_raw_q) ^ 2'b01;
    wire tage_sram_slot_t tr1_t1_ent = tr1b_s2_t1_hit ? tage_sram_slot_t'(tr_s1b_slot_q ? tr_s2_t1_wdata_q[31:16] : tr_s2_t1_wdata_q[15:0]) : tr_s1b_t1_ent_q;
    wire tage_sram_slot_t tr1_t2_ent = tr1b_s2_t2_hit ? tage_sram_slot_t'(tr_s1b_slot_q ? tr_s2_t2_wdata_q[31:16] : tr_s2_t2_wdata_q[15:0]) : tr_s1b_t2_ent_q;
    wire tage_sram_slot_t tr1_t3_ent = tr1b_s2_t3_hit ? tage_sram_slot_t'(tr_s1b_slot_q ? tr_s2_t3_wdata_q[31:16] : tr_s2_t3_wdata_q[15:0]) : tr_s1b_t3_ent_q;
    wire tage_sram_slot_t tr1_t4_ent = tr1b_s2_t4_hit ? tage_sram_slot_t'(tr_s1b_slot_q ? tr_s2_t4_wdata_q[31:16] : tr_s2_t4_wdata_q[15:0]) : tr_s1b_t4_ent_q;

    wire [7:0] tr1_tag1 = tr_s1b_tag1_q;
    wire [7:0] tr1_tag2 = tr_s1b_tag2_q;
    wire [8:0] tr1_tag3 = tr_s1b_tag3_q;
    wire [9:0] tr1_tag4 = tr_s1b_tag4_q;

    wire tr1_v1 = sram_scrub_done_q && tr1_t1_ent.valid;
    wire tr1_v2 = sram_scrub_done_q && tr1_t2_ent.valid;
    wire tr1_v3 = sram_scrub_done_q && tr1_t3_ent.valid;
    wire tr1_v4 = sram_scrub_done_q && tr1_t4_ent.valid;

    wire tr1_u1 = tr1_t1_ent.u;
    wire tr1_u2 = tr1_t2_ent.u;
    wire tr1_u3 = tr1_t3_ent.u;
    wire tr1_u4 = tr1_t4_ent.u;

    wire tr1_m1 = tr1_v1 && (tr1_t1_ent.tag[7:0] == tr1_tag1);
    wire tr1_m2 = tr1_v2 && (tr1_t2_ent.tag[7:0] == tr1_tag2);
    wire tr1_m3 = tr1_v3 && (tr1_t3_ent.tag[8:0] == tr1_tag3);
    wire tr1_m4 = tr1_v4 && (tr1_t4_ent.tag[9:0] == tr1_tag4);

    // Parallel per-table weak flag & next counter computation
    wire tr1_w1 = ((tr1_t1_ent.ctr == 3'd3) || (tr1_t1_ent.ctr == 3'd4)) && !tr1_u1;
    wire tr1_w2 = ((tr1_t2_ent.ctr == 3'd3) || (tr1_t2_ent.ctr == 3'd4)) && !tr1_u2;
    wire tr1_w3 = ((tr1_t3_ent.ctr == 3'd3) || (tr1_t3_ent.ctr == 3'd4)) && !tr1_u3;
    wire tr1_w4 = ((tr1_t4_ent.ctr == 3'd3) || (tr1_t4_ent.ctr == 3'd4)) && !tr1_u4;

    wire [1:0] tr1_t0_next_ctr = tr_s1b_taken_q
                               ? ((tr1_t0_val == 2'b11) ? 2'b11 : (tr1_t0_val + 2'd1))
                               : ((tr1_t0_val == 2'b00) ? 2'b00 : (tr1_t0_val - 2'd1));
    wire [2:0] tr1_t1_next_ctr = sat_upd3(tr1_t1_ent.ctr, tr_s1b_taken_q);
    wire [2:0] tr1_t2_next_ctr = sat_upd3(tr1_t2_ent.ctr, tr_s1b_taken_q);
    wire [2:0] tr1_t3_next_ctr = sat_upd3(tr1_t3_ent.ctr, tr_s1b_taken_q);
    wire [2:0] tr1_t4_next_ctr = sat_upd3(tr1_t4_ent.ctr, tr_s1b_taken_q);

    logic [2:0] tr1_prov_id;
    logic       tr1_pred_prov, tr1_pred_alt, tr1_raw_weak_prov;
    always_comb begin
        if (tr1_m4) begin
            tr1_prov_id = 3'd4; tr1_pred_prov = tr1_t4_ent.ctr[2]; tr1_raw_weak_prov = tr1_w4;
            if (tr1_m3)      tr1_pred_alt = tr1_t3_ent.ctr[2];
            else if (tr1_m2) tr1_pred_alt = tr1_t2_ent.ctr[2];
            else if (tr1_m1) tr1_pred_alt = tr1_t1_ent.ctr[2];
            else             tr1_pred_alt = tr1_t0_val[1];
        end else if (tr1_m3) begin
            tr1_prov_id = 3'd3; tr1_pred_prov = tr1_t3_ent.ctr[2]; tr1_raw_weak_prov = tr1_w3;
            if (tr1_m2)      tr1_pred_alt = tr1_t2_ent.ctr[2];
            else if (tr1_m1) tr1_pred_alt = tr1_t1_ent.ctr[2];
            else             tr1_pred_alt = tr1_t0_val[1];
        end else if (tr1_m2) begin
            tr1_prov_id = 3'd2; tr1_pred_prov = tr1_t2_ent.ctr[2]; tr1_raw_weak_prov = tr1_w2;
            if (tr1_m1)      tr1_pred_alt = tr1_t1_ent.ctr[2];
            else             tr1_pred_alt = tr1_t0_val[1];
        end else if (tr1_m1) begin
            tr1_prov_id = 3'd1; tr1_pred_prov = tr1_t1_ent.ctr[2]; tr1_raw_weak_prov = tr1_w1;
            tr1_pred_alt = tr1_t0_val[1];
        end else begin
            tr1_prov_id = 3'd0; tr1_pred_prov = tr1_t0_val[1]; tr1_raw_weak_prov = 1'b0;
            tr1_pred_alt = tr1_t0_val[1];
        end
    end

    wire tr1_weak_prov  = use_alt_on_na_q[3] && tr1_raw_weak_prov;
    wire tr1_final_pred = tr1_weak_prov ? tr1_pred_alt : tr1_pred_prov;
    wire tr1_mispred    = (tr1_final_pred != tr_s1b_taken_q);

    wire tr1_can_a1 = !tr1_m4 && !tr1_m3 && !tr1_m2 && !tr1_m1 && (!tr1_v1 || !tr1_u1);
    wire tr1_can_a2 = !tr1_m4 && !tr1_m3 && !tr1_m2 &&            (!tr1_v2 || !tr1_u2);
    wire tr1_can_a3 = !tr1_m4 && !tr1_m3 &&                       (!tr1_v3 || !tr1_u3);
    wire tr1_can_a4 = !tr1_m4 &&                                  (!tr1_v4 || !tr1_u4);

    // S4-M2: Canonical Seznec TAGE ping-pong allocation (when >=2 higher tables free,
    // skip shortest free table 1/4 of the time so long-history branches spread across T2..T4)
    wire       tr1_skip_first   = (branch_retire_cnt_q[1:0] == 2'b11);
    wire [2:0] tr1_alloc_first  = tr1_can_a1 ? 3'd1 :
                                  tr1_can_a2 ? 3'd2 :
                                  tr1_can_a3 ? 3'd3 :
                                  tr1_can_a4 ? 3'd4 : 3'd0;
    wire [2:0] tr1_alloc_second = (tr1_can_a1 && tr1_can_a2) ? 3'd2 :
                                  (tr1_can_a1 && tr1_can_a3) ? 3'd3 :
                                  (tr1_can_a1 && tr1_can_a4) ? 3'd4 :
                                  (tr1_can_a2 && tr1_can_a3) ? 3'd3 :
                                  (tr1_can_a2 && tr1_can_a4) ? 3'd4 :
                                  (tr1_can_a3 && tr1_can_a4) ? 3'd4 : tr1_alloc_first;
    wire [2:0] tr1_alloc_id     = tr1_skip_first ? tr1_alloc_second : tr1_alloc_first;
    wire       tr1_alloc_ok     = tr1_can_a1 || tr1_can_a2 || tr1_can_a3 || tr1_can_a4;
    wire       tr1_alt_is_t0    = (tr1_prov_id == 3'd1) ||
                                  ((tr1_prov_id == 3'd2) && !tr1_m1) ||
                                  ((tr1_prov_id == 3'd3) && !tr1_m2 && !tr1_m1) ||
                                  ((tr1_prov_id == 3'd4) && !tr1_m3 && !tr1_m2 && !tr1_m1);

    // Helper: clear useful bit in both slots of a 32-bit TAGE row for idle-cycle aging
    function automatic logic [31:0] clear_row_u(input logic [31:0] row);
        tage_sram_slot_t s0, s1;
        s0 = tage_sram_slot_t'(row[15:0]);
        s1 = tage_sram_slot_t'(row[31:16]);
        s0.u = 1'b0;
        s1.u = 1'b0;
        return {s1, s0};
    endfunction

    // =========================================================================
    // 9. Sequential State Management (Minimal-Reset Control + Cold Payloads)
    // =========================================================================
    // Control & valid/pointer registers with synchronous reset
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            ghr_q               <= '0;
            csr_q               <= '0;
            f0_csr_q            <= '0;
            arch_ghr_q          <= '0;
            arch_csr_q          <= '0;
            arch_ras_tos_q      <= 4'd0;
            arch_ras_depth_q    <= 5'd0;

            ras_cur_node_q      <= 5'd0;
            ras_cur_prev_q      <= 5'd0;
            ras_cur_depth_q     <= 5'd0;
            ras_top_val_q       <= 64'd0;
            ras_node_alloc_q    <= 5'd0;
            ras_cur_id_q        <= '0;
            ras_alloc_id_q      <= RAS_CHKPT_IDX_W'(1);
            ras_wb_valid_q      <= 1'b0;
            ras_chkpt_wb_valid_q <= 1'b0;
            event_ras_call_q    <= 1'b0;
            event_ras_ret_q     <= 1'b0;

            ubtb_valid_q        <= '0;
            ubtb_plru_q         <= '0;
            ubtb_wb_valid_q     <= 1'b0;
            nt_hint_valid_q     <= '0;
            nt_wb_valid_q       <= 1'b0;
            last_s0_cond_valid_q <= 1'b0;
            btb_valid_q         <= '0;
            btb_plru_q          <= '0;
            ibp_valid_q         <= '0;

            sram_scrub_done_q   <= 1'b0;
            sram_scrub_idx_q    <= 9'd0;
            branch_retire_cnt_q <= 19'd0;
            aging_set_q         <= 9'd0;
            aging_pending_q     <= 1'b0;
            aging_rd_q          <= 1'b0;
            use_alt_on_na_q     <= 4'd8;

            f1_valid_q          <= 1'b0;
            f1_btb_byp_mask_q   <= 2'b00;
            f1_ibp_byp_hit_q    <= 1'b0;

            tr_s1_valid_q        <= 1'b0;
            tr_s1b_valid_q       <= 1'b0;
            tr_s1_btb_byp_mask_q <= 2'b00;
            tr_s1_t0_byp_mask_q  <= 2'b00;
            tr_s1_t1_byp_mask_q  <= 2'b00;
            tr_s1_t2_byp_mask_q  <= 2'b00;
            tr_s1_t3_byp_mask_q  <= 2'b00;
            tr_s1_t4_byp_mask_q  <= 2'b00;

            tr_s2_btb_wen_q     <= 1'b0;
            tr_s2_t0_wen_q      <= 1'b0;
            tr_s2_t1_wen_q      <= 1'b0;
            tr_s2_t2_wen_q      <= 1'b0;
            tr_s2_t3_wen_q      <= 1'b0;
            tr_s2_t4_wen_q      <= 1'b0;
        end else begin
            // Hardware TAGE T1..T4 post-reset scrubber (512 cycles)
            if (!sram_scrub_done_q) begin
                if (sram_scrub_idx_q == 9'h1FF) begin
                    sram_scrub_done_q <= 1'b1;
                end else begin
                    sram_scrub_idx_q <= sram_scrub_idx_q + 9'd1;
                end
            end

            // Idle-cycle aging FSM
            if (aging_launch) begin
                aging_pending_q <= 1'b0;
                aging_rd_q      <= 1'b1;
            end else if (aging_rd_q) begin
                aging_rd_q  <= 1'b0;
                aging_set_q <= aging_set_q + 9'd1;
            end

            // A. Architectural Commit History Control
            arch_ghr_q       <= next_arch_ghr;
            arch_csr_q       <= next_arch_csr;
            arch_ras_tos_q   <= next_arch_ras_tos;
            arch_ras_depth_q <= next_arch_ras_depth;

            // C. Stage F0 -> F1 Valid/Bypass Control
            if (flush_valid_i || recover_valid_i || early_jal_valid_i || bpu_pipe_flush_i) begin
                f1_valid_q        <= 1'b0;
                f1_btb_byp_mask_q <= 2'b00;
                f1_ibp_byp_hit_q  <= 1'b0;
            end else begin
                f1_valid_q        <= fetch_lookup_valid_i;
                f1_btb_byp_mask_q <= (tr_s2_btb_wen_q && (tr_s2_btb_set_q == f0_btb_set)) ? tr_s2_btb_wmask_q : 2'b00;
                f1_ibp_byp_hit_q  <= tr0_ibp_wen && (tr0_ibp_idx == f0_ibp_idx);
            end

            // D. GHR, CSR & Linked-Node RAS Control
            // Flat 1-hot history register capture (flush/recover/early_jal pre-folded into f1_hist_sel!)
            ghr_q                <= f1_next_ghr;
            csr_q                <= f1_next_csr;
            f0_csr_q             <= f0_next_csr;
            // Flat 1-hot RAS control capture (flush/recover/early_jal pre-folded in DFF cone!)
            ras_top_val_q        <= ras_next_top_flat;
            ras_cur_prev_q       <= ras_next_prev_flat;
            ras_cur_node_q       <= ras_next_node_flat;
            ras_cur_depth_q      <= ras_next_depth_flat;
            ras_node_alloc_q     <= ras_next_alloc_flat;
            ras_cur_id_q         <= ras_next_cid_flat;
            ras_alloc_id_q       <= ras_next_aid_flat;
            ras_wb_valid_q       <= ras_spec_alloc_en;
            ras_chkpt_wb_valid_q <= ras_spec_mut_en;
            event_ras_call_q     <= f1_valid_q && spec_ras_alloc_node;
            event_ras_ret_q      <= f1_valid_q && (ras_do_ret || ras_do_coro);

            // E2. Flop Conditional-Branch Hint Table Valid Maintenance (single shared write port!)
            begin
                logic       nt_tr_en;
                logic [5:0] nt_wr_set;
                logic       nt_wr_v;
                nt_tr_en  = tr_s1_valid_q && tr_s1_taken_q && (tr_s1_br_type_q == BR_TYPE_COND);
                nt_wr_set = nt_wb_valid_q ? nt_wb_set_q       : tr_s1_pc_q[8:3];
                nt_wr_v   = nt_wb_valid_q ? nt_wb_set_valid_q : 1'b1;
                if (nt_wb_valid_q || nt_tr_en) begin
                    nt_hint_valid_q[nt_wr_set] <= nt_wr_v;
                end
            end
            begin
                logic f1_nt_exp_s0, f1_nt_exp_s1, f1_nt_exp_v, f1_nt_mismatch;
                f1_nt_exp_s0   = f1_pc_q[2] ? (f1_nt_hit_q ? f1_nt_s0_q : 1'b0) : slot0_early_is_cond;
                f1_nt_exp_s1   = slot1_is_cond_eff;
                f1_nt_exp_v    = f1_nt_exp_s0 || f1_nt_exp_s1;
                f1_nt_mismatch = (f1_nt_hit_q != f1_nt_exp_v) ||
                                 (f1_nt_hit_q && ((f1_nt_s0_q != f1_nt_exp_s0) || (f1_nt_s1_q != f1_nt_exp_s1)));
                nt_wb_valid_q <= f1_valid_q && f1_nt_mismatch;
            end

            // E3. Same-8B Dual-Slot Commit Pairing Valid Control
            if (flush_valid_i) begin
                last_s0_cond_valid_q <= 1'b0;
            end else if (train_valid_i) begin
                last_s0_cond_valid_q <= !train_pc_i[2] && (train_br_type_i == BR_TYPE_COND) && !train_actual_taken_i;
            end

            // E. Flop uBTB Valid/PLRU Maintenance via 1-Entry Write Buffer (0 SRAM launch to ubtb_data_q!)
            if (ubtb_wb_valid_q) begin
                ubtb_valid_q[ubtb_wb_set_q][ubtb_wb_way_q] <= ubtb_wb_set_valid_q;
                if (ubtb_wb_set_valid_q) begin
                    ubtb_plru_q[ubtb_wb_set_q] <= ~ubtb_wb_way_q;
                end
            end else if (tr_s1_valid_q && tr_s1_taken_q && (tr_s1_target_q != 64'd0)) begin
                logic [3:0]            u_set;
                logic [UBTB_TAG_W-1:0] u_tag;
                logic                  u_way;
                u_set = tr_s1_pc_q[6:3];
                u_tag = tr_s1_pc_q[63:7];
                u_way = ubtb_plru_q[u_set];
                for (int w = 0; w < UBTB_WAYS; w++) begin
                    if (ubtb_valid_q[u_set][w] && (ubtb_data_q[u_set][w].tag == u_tag) &&
                        (ubtb_data_q[u_set][w].slot_hw[1:0] == tr_s1_pc_q[2:1])) begin
                        u_way = 1'(w);
                    end
                end
                ubtb_valid_q[u_set][u_way] <= 1'b1;
                ubtb_plru_q[u_set]         <= ~u_way;
            end

            // Capture F1 override into 1-entry uBTB write buffer (only 132 flops!)
            ubtb_wb_valid_q <= f1_valid_q && f1_disagrees_ubtb && (f1_pred_taken || f1_ubtb_hit_q);

            // F. Stage T2 Bitmap Commits
            if (tr0_ibp_wen) begin
                ibp_valid_q[tr0_ibp_idx] <= 1'b1;
            end
            if (tr_s2_btb_wen_q) begin
                btb_valid_q[tr_s2_btb_set_q] <= btb_valid_q[tr_s2_btb_set_q] | tr_s2_btb_wmask_q;
                btb_plru_q[tr_s2_btb_set_q]  <= tr_s2_btb_plru_q;
            end

            // G. Stage T0 -> T1a -> T1b Valid/Bypass Control
            tr_s1_valid_q        <= train_valid_i;
            tr_s1b_valid_q       <= tr_s1_valid_q && (tr_s1_br_type_q == BR_TYPE_COND);
            tr_s1_btb_byp_mask_q <= (tr_s2_btb_wen_q && (tr_s2_btb_set_q == tr0_btb_set)) ? tr_s2_btb_wmask_q : 2'b00;
            tr_s1_t0_byp_mask_q  <= (tr_s2_t0_wen_q  && (tr_s2_t0_set_q  == tr0_t0_set))  ? tr_s2_t0_wmask_q  : 2'b00;
            tr_s1_t1_byp_mask_q  <= (tr_s2_t1_wen_q  && (tr_s2_t1_idx_q  == tr0_t1_idx))  ? tr_s2_t1_wmask_q  : 2'b00;
            tr_s1_t2_byp_mask_q  <= (tr_s2_t2_wen_q  && (tr_s2_t2_idx_q  == tr0_t2_idx))  ? tr_s2_t2_wmask_q  : 2'b00;
            tr_s1_t3_byp_mask_q  <= (tr_s2_t3_wen_q  && (tr_s2_t3_idx_q  == tr0_t3_idx))  ? tr_s2_t3_wmask_q  : 2'b00;
            tr_s1_t4_byp_mask_q  <= (tr_s2_t4_wen_q  && (tr_s2_t4_idx_q  == tr0_t4_idx))  ? tr_s2_t4_wmask_q  : 2'b00;

            // H. Stage T1a (BTB) + T1b (TAGE) -> T2 Write Enable Control
            // Enforce non-zero target on BTB install (except RET/CORO which source target from RAS)
            tr_s2_btb_wen_q <= tr_s1_valid_q && tr_s1_taken_q &&
                               ((tr_s1_target_q != 64'd0) || (tr_s1_br_type_q == BR_TYPE_RET) || (tr_s1_br_type_q == BR_TYPE_CORO));
            tr_s2_t0_wen_q  <= 1'b0;
            tr_s2_t1_wen_q  <= 1'b0;
            tr_s2_t2_wen_q  <= 1'b0;
            tr_s2_t3_wen_q  <= 1'b0;
            tr_s2_t4_wen_q  <= 1'b0;

            if (aging_rd_q && sram_scrub_done_q) begin
                tr_s2_t1_wen_q <= 1'b1;
                tr_s2_t2_wen_q <= 1'b1;
                tr_s2_t3_wen_q <= 1'b1;
                tr_s2_t4_wen_q <= 1'b1;
            end else if (tr_s1b_valid_q) begin
                if (branch_retire_cnt_q[8:0] == 9'h1FF) begin
                    aging_pending_q <= 1'b1;
                end
                if (branch_retire_cnt_q == 19'd262143) begin
                    branch_retire_cnt_q <= 19'd0;
                end else begin
                    branch_retire_cnt_q <= branch_retire_cnt_q + 19'd1;
                end

                // Adaptive use_alt_on_na update when a newly allocated weak provider disagrees with altpred
                if ((tr1_prov_id != 3'd0) && tr1_raw_weak_prov && (tr1_pred_prov != tr1_pred_alt)) begin
                    if (tr1_pred_alt == tr_s1b_taken_q) begin
                        if (use_alt_on_na_q != 4'd15) use_alt_on_na_q <= use_alt_on_na_q + 4'd1;
                    end else begin
                        if (use_alt_on_na_q != 4'd0)  use_alt_on_na_q <= use_alt_on_na_q - 4'd1;
                    end
                end

                if ((tr1_prov_id == 3'd0) || (tr1_weak_prov && tr1_alt_is_t0)) tr_s2_t0_wen_q <= 1'b1;
                if (sram_scrub_done_q) begin
                    if (tr1_prov_id == 3'd1) tr_s2_t1_wen_q <= 1'b1;
                    if (tr1_prov_id == 3'd2) tr_s2_t2_wen_q <= 1'b1;
                    if (tr1_prov_id == 3'd3) tr_s2_t3_wen_q <= 1'b1;
                    if (tr1_prov_id == 3'd4) tr_s2_t4_wen_q <= 1'b1;
                    if (tr1_mispred) begin
                        if (tr1_alloc_ok) begin
                            if (tr1_alloc_id == 3'd1) tr_s2_t1_wen_q <= 1'b1;
                            if (tr1_alloc_id == 3'd2) tr_s2_t2_wen_q <= 1'b1;
                            if (tr1_alloc_id == 3'd3) tr_s2_t3_wen_q <= 1'b1;
                            if (tr1_alloc_id == 3'd4) tr_s2_t4_wen_q <= 1'b1;
                        end else begin
                            if (tr1_prov_id < 3'd1) tr_s2_t1_wen_q <= 1'b1;
                            if (tr1_prov_id < 3'd2) tr_s2_t2_wen_q <= 1'b1;
                            if (tr1_prov_id < 3'd3) tr_s2_t3_wen_q <= 1'b1;
                            if (tr1_prov_id < 3'd4) tr_s2_t4_wen_q <= 1'b1;
                        end
                    end
                end
            end
        end
    end

    // Cold data payload registers (no synchronous reset muxes -> cuts ~13k gates & rst_i fanout!)
    always_ff @(posedge clk_i) begin
        // Architectural RAS payload
        arch_ras_array_q <= next_arch_ras_array;

        // Rename Checkpoint Payload Capture (with 1-entry RAS chkpt write-buffer bypass!)
        if (chkpt_alloc_valid0_i) begin
            chkpt_ghr_table[chkpt_alloc_id0_i]  <= chkpt_alloc_ghr0_i;
            chkpt_csr_table[chkpt_alloc_id0_i]  <= chkpt_alloc_csr0_i;
            chkpt_ras_meta_q[chkpt_alloc_id0_i] <= read_ras_chkpt(chkpt_alloc_ras_id0_i);
        end
        if (chkpt_alloc_valid1_i) begin
            chkpt_ghr_table[chkpt_alloc_id1_i]  <= chkpt_alloc_ghr1_i;
            chkpt_csr_table[chkpt_alloc_id1_i]  <= chkpt_alloc_csr1_i;
            chkpt_ras_meta_q[chkpt_alloc_id1_i] <= read_ras_chkpt(chkpt_alloc_ras_id1_i);
        end

        // Stage F0 -> F1 Data Payloads & Pre-Evaluated Bypass Comparisons
        begin
            btb_sram_entry_t tr2_w0, tr2_w1;
            logic [15:0]     f0_ibp_tag_c;
            tr2_w0       = btb_sram_entry_t'(tr_s2_btb_wdata_q[127:0]);
            tr2_w1       = btb_sram_entry_t'(tr_s2_btb_wdata_q[255:128]);
            f0_ibp_tag_c = calc_ibp_tag({fetch_pc_i[63:3], 3'b000}, f0_csr_q);

            f1_pc_q             <= fetch_pc_i;
            f1_seq_pc_q         <= f0_seq_pc_fast;
            f1_ubtb_taken_q     <= ubtb_pred_taken;
            f1_ubtb_target_q    <= ubtb_pred_target;
            f1_ubtb_slot_q      <= ubtb_pred_slot;
            f1_ubtb_slot_hw_q   <= ubtb_pred_slot_hw;
            f1_ubtb_hit_q       <= ubtb_hit_s0 || ubtb_hit_s1;
            f1_ubtb_way_q       <= ubtb_pred_way;
            f1_nt_hit_q         <= f0_nt_hit;
            f1_nt_s0_q          <= f0_nt_s0;
            f1_nt_s1_q          <= f0_nt_s1;
            f1_tage_csr_q       <= f0_csr_q;
            f1_ibp_idx_q        <= f0_ibp_idx;
            f1_btb_valid_q      <= (tr_s2_btb_wen_q && (tr_s2_btb_set_q == f0_btb_set))
                                 ? (btb_valid_q[f0_btb_set] | tr_s2_btb_wmask_q)
                                 : btb_valid_q[f0_btb_set];
            f1_btb_byp_data_q   <= tr_s2_btb_wdata_q;
            f1_btb_byp_tag_eq_q <= {tr2_w1.tag == fetch_pc_i[63:12], tr2_w0.tag == fetch_pc_i[63:12]};
            f1_ibp_byp_data_q   <= {tr0_ibp_tag, train_actual_target_i};
            f1_ibp_byp_tag_eq_q <= (tr0_ibp_tag == f0_ibp_tag_c);
        end

        // Commit 1-Entry RAS Node & Checkpoint Write Buffers (pure DFF->DFF, 0 SRAM launch!)
        if (!rst_i) begin
            if (ras_wb_valid_q) begin
                ras_node_q[ras_wb_idx_q].addr     <= ras_wb_addr_q;
                ras_node_q[ras_wb_idx_q].prev_idx <= ras_wb_prev_q;
            end
            if (ras_chkpt_wb_valid_q) begin
                ras_chkpt_meta_q[ras_chkpt_wb_id_q] <= ras_chkpt_wb_meta_q;
            end
        end

        // RAS Write Buffer Capture (only 155 flops on F1 path!) & Recovery Overrides
        ras_wb_idx_q             <= ras_node_alloc_q;
        ras_wb_addr_q            <= spec_ras_push_addr;
        ras_wb_prev_q            <= spec_ras_push_prev;
        ras_chkpt_wb_id_q            <= ras_alloc_id_q;
        ras_chkpt_wb_meta_q.node_idx <= spec_ras_next_node;
        ras_chkpt_wb_meta_q.prev_idx <= spec_ras_next_prev;
        ras_chkpt_wb_meta_q.depth    <= spec_ras_next_depth;
        ras_chkpt_wb_meta_q.tos_val  <= spec_ras_next_top;

        if (rst_i) begin
            ras_chkpt_meta_q[0] <= '0;
        end else if (flush_valid_i) begin
            for (int i = 0; i < 16; i++) begin
                ras_node_q[i].addr     <= next_arch_ras_array[i];
                ras_node_q[i].prev_idx <= 5'(4'(i) - 4'd1);
            end
            ras_chkpt_meta_q[0].node_idx <= {1'b0, next_arch_ras_tos};
            ras_chkpt_meta_q[0].prev_idx <= {1'b0, 4'(next_arch_ras_tos - 4'd1)};
            ras_chkpt_meta_q[0].depth    <= next_arch_ras_depth;
            ras_chkpt_meta_q[0].tos_val  <= (next_arch_ras_depth > 5'd0) ? next_arch_ras_array[next_arch_ras_tos] : 64'd0;
        end else if (recover_valid_i) begin
            if (chkpt_ras_meta_q[recover_chkpt_id_i].depth > 5'd0) begin
                ras_node_q[chkpt_ras_meta_q[recover_chkpt_id_i].node_idx].addr <= chkpt_ras_meta_q[recover_chkpt_id_i].tos_val;
            end
            ras_chkpt_meta_q[0] <= chkpt_ras_meta_q[recover_chkpt_id_i];
        end else if (early_jal_valid_i) begin
            ras_ptr_chkpt_t ej_meta;
            ej_meta = read_ras_chkpt(early_jal_restore_ras_id_i);
            if (ej_meta.depth > 5'd0) begin
                ras_node_q[ej_meta.node_idx].addr <= ej_meta.tos_val;
            end
        end

        // Flop uBTB Data Payload Maintenance via 1-Entry Write Buffer (pure DFF->DFF commit!)
        begin
            logic [3:0] f1_u_set;
            logic       f1_u_way;
            f1_u_set = f1_pc_q[6:3];
            f1_u_way = f1_pred_taken
                     ? ((f1_ubtb_hit_q && (f1_ubtb_slot_hw_q == f1_pred_slot_hw[1:0])) ? f1_ubtb_way_q : ubtb_plru_q[f1_u_set])
                     : f1_ubtb_way_q;
            ubtb_wb_set_valid_q     <= f1_pred_taken;
            ubtb_wb_set_q           <= f1_u_set;
            ubtb_wb_way_q           <= f1_u_way;
            ubtb_wb_data_q.tag      <= f1_pc_q[63:7];
            ubtb_wb_data_q.target   <= f1_pred_target;
            ubtb_wb_data_q.br_type  <= f1_pred_br_type;
            ubtb_wb_data_q.slot_hw  <= f1_pred_slot_hw;
            ubtb_wb_data_q.is_rvc   <= f1_pred_is_rvc;
        end

        if (!rst_i) begin
            if (ubtb_wb_valid_q) begin
                if (ubtb_wb_set_valid_q) begin
                    ubtb_data_q[ubtb_wb_set_q][ubtb_wb_way_q] <= ubtb_wb_data_q;
                end
            end else if (tr_s1_valid_q && tr_s1_taken_q && (tr_s1_target_q != 64'd0)) begin
                logic [3:0]            u_set;
                logic [UBTB_TAG_W-1:0] u_tag;
                logic                  u_way;
                u_set = tr_s1_pc_q[6:3];
                u_tag = tr_s1_pc_q[63:7];
                u_way = ubtb_plru_q[u_set];
                for (int w = 0; w < UBTB_WAYS; w++) begin
                    if (ubtb_valid_q[u_set][w] && (ubtb_data_q[u_set][w].tag == u_tag) &&
                        (ubtb_data_q[u_set][w].slot_hw[1:0] == tr_s1_pc_q[2:1])) begin
                        u_way = 1'(w);
                    end
                end
                ubtb_data_q[u_set][u_way].tag     <= u_tag;
                ubtb_data_q[u_set][u_way].target  <= tr_s1_target_q;
                ubtb_data_q[u_set][u_way].br_type <= tr_s1_br_type_q;
                ubtb_data_q[u_set][u_way].slot_hw <= {1'b0, tr_s1_pc_q[2:1]};
                ubtb_data_q[u_set][u_way].is_rvc  <= tr_s1_is_rvc_q;
            end
        end

        // Conditional-Branch Hint Table Write Buffer Capture & Single-Port Cold Payload Maintenance
        begin
            logic f1_nt_exp_s0, f1_nt_exp_s1;
            f1_nt_exp_s0      = f1_pc_q[2] ? (f1_nt_hit_q ? f1_nt_s0_q : 1'b0) : slot0_early_is_cond;
            f1_nt_exp_s1      = slot1_is_cond_eff;
            nt_wb_set_valid_q <= f1_nt_exp_s0 || f1_nt_exp_s1;
            nt_wb_set_q       <= f1_pc_q[8:3];
            nt_wb_tag_q       <= f1_pc_q[18:9];
            nt_wb_s0_q        <= f1_nt_exp_s0;
            nt_wb_s1_q        <= f1_nt_exp_s1;
        end
        if (!rst_i) begin
            logic                     nt_tr_en, nt_wr_en, t_same;
            logic [5:0]               t_set, nt_wr_set;
            logic [NT_HINT_TAG_W-1:0] t_tag, nt_wr_tag;
            logic                     nt_wr_s0, nt_wr_s1;
            nt_tr_en  = tr_s1_valid_q && tr_s1_taken_q && (tr_s1_br_type_q == BR_TYPE_COND);
            t_set     = tr_s1_pc_q[8:3];
            t_tag     = tr_s1_pc_q[18:9];
            t_same    = nt_hint_valid_q[t_set] && (nt_hint_tag_q[t_set] == t_tag);
            nt_wr_en  = (nt_wb_valid_q && nt_wb_set_valid_q) || (!nt_wb_valid_q && nt_tr_en);
            nt_wr_set = nt_wb_valid_q ? nt_wb_set_q : t_set;
            nt_wr_tag = nt_wb_valid_q ? nt_wb_tag_q : t_tag;
            nt_wr_s0  = nt_wb_valid_q ? nt_wb_s0_q  : ((!tr_s1_pc_q[2]) ? 1'b1 : (t_same ? nt_hint_s0_q[t_set] : 1'b0));
            nt_wr_s1  = nt_wb_valid_q ? nt_wb_s1_q  : (( tr_s1_pc_q[2]) ? 1'b1 : (t_same ? nt_hint_s1_q[t_set] : 1'b0));
            if (nt_wr_en) begin
                nt_hint_tag_q[nt_wr_set] <= nt_wr_tag;
                nt_hint_s0_q[nt_wr_set]  <= nt_wr_s0;
                nt_hint_s1_q[nt_wr_set]  <= nt_wr_s1;
            end
        end

        // Same-8B Dual-Slot Commit Pairing Payload Capture
        if (train_valid_i && !train_pc_i[2] && (train_br_type_i == BR_TYPE_COND) && !train_actual_taken_i) begin
            last_s0_cond_blk_q <= train_pc_i[63:3];
            last_s0_cond_ghr_q <= train_ghr_i;
            last_s0_cond_csr_q <= tr0_csr_raw;
        end

        // Stage T0 -> T1a Data Payloads
        tr_s1_pc_q           <= train_pc_i;
        tr_s1_taken_q        <= train_actual_taken_i;
        tr_s1_target_q       <= train_actual_target_i;
        tr_s1_br_type_q      <= train_br_type_i;
        tr_s1_is_rvc_q       <= train_is_rvc_i;
        tr_s1_csr_q          <= tr0_csr;
        tr_s1_btb_set_q      <= tr0_btb_set;
        tr_s1_t0_set_q       <= tr0_t0_set;
        tr_s1_t1_idx_q       <= tr0_t1_idx;
        tr_s1_t2_idx_q       <= tr0_t2_idx;
        tr_s1_t3_idx_q       <= tr0_t3_idx;
        tr_s1_t4_idx_q       <= tr0_t4_idx;
        tr_s1_btb_byp_data_q <= tr_s2_btb_wdata_q;
        tr_s1_t0_byp_data_q  <= tr_s2_t0_wdata_q;
        tr_s1_t1_byp_data_q  <= tr_s2_t1_wdata_q;
        tr_s1_t2_byp_data_q  <= tr_s2_t2_wdata_q;
        tr_s1_t3_byp_data_q  <= tr_s2_t3_wdata_q;
        tr_s1_t4_byp_data_q  <= tr_s2_t4_wdata_q;

        // Stage T1a -> T1b TAGE Training Capture Payloads (breaks SRAM launch!)
        tr_s1b_slot_q   <= tr1_slot;
        tr_s1b_taken_q  <= tr_s1_taken_q;
        tr_s1b_t0_set_q <= tr_s1_t0_set_q;
        tr_s1b_t1_idx_q <= tr_s1_t1_idx_q;
        tr_s1b_t2_idx_q <= tr_s1_t2_idx_q;
        tr_s1b_t3_idx_q <= tr_s1_t3_idx_q;
        tr_s1b_t4_idx_q <= tr_s1_t4_idx_q;
        tr_s1b_tag1_q   <= calc_tag1(tr_s1_pc_q, tr_s1_csr_q.csr_taga1, tr_s1_csr_q.csr_tagb1);
        tr_s1b_tag2_q   <= calc_tag2(tr_s1_pc_q, tr_s1_csr_q.csr_taga2, tr_s1_csr_q.csr_tagb2);
        tr_s1b_tag3_q   <= calc_tag3(tr_s1_pc_q, tr_s1_csr_q.csr_taga3, tr_s1_csr_q.csr_tagb3);
        tr_s1b_tag4_q   <= calc_tag4(tr_s1_pc_q, tr_s1_csr_q.csr_taga4, tr_s1_csr_q.csr_tagb4);
        tr_s1b_t0_raw_q <= tr1a_t0_raw;
        tr_s1b_t1_ent_q <= tr1a_t1_ent;
        tr_s1b_t2_ent_q <= tr1a_t2_ent;
        tr_s1b_t3_ent_q <= tr1a_t3_ent;
        tr_s1b_t4_ent_q <= tr1a_t4_ent;

        // Stage T1a -> T2 BTB Writeback Payload
        if (tr_s1_valid_q && tr_s1_taken_q) begin
            btb_sram_entry_t new_btb;
            new_btb.rsv     = 5'd0;
            new_btb.is_rvc  = tr_s1_is_rvc_q;
            new_btb.slot_hw = {1'b0, tr_s1_pc_q[2:1]};
            new_btb.br_type = tr_s1_br_type_q;
            new_btb.tag     = tr1_btb_tag;
            new_btb.target  = tr_s1_target_q;

            tr_s2_btb_set_q   <= tr_s1_btb_set_q;
            tr_s2_btb_wmask_q <= tr1_btb_way ? 2'b10 : 2'b01;
            tr_s2_btb_wdata_q <= tr1_btb_way ? {new_btb, tr1_btb_w[0]} : {tr1_btb_w[1], new_btb};
            tr_s2_btb_plru_q  <= ~tr1_btb_way;
        end

        // Stage T1b -> T2 TAGE Writeback Payloads (pure DFF->DFF!)
        if (aging_rd_q && sram_scrub_done_q) begin
            tr_s2_t1_idx_q   <= aging_set_q; tr_s2_t1_wmask_q <= 2'b11; tr_s2_t1_wdata_q <= clear_row_u(t1_train_rdata);
            tr_s2_t2_idx_q   <= aging_set_q; tr_s2_t2_wmask_q <= 2'b11; tr_s2_t2_wdata_q <= clear_row_u(t2_train_rdata);
            tr_s2_t3_idx_q   <= aging_set_q; tr_s2_t3_wmask_q <= 2'b11; tr_s2_t3_wdata_q <= clear_row_u(t3_train_rdata);
            tr_s2_t4_idx_q   <= aging_set_q; tr_s2_t4_wmask_q <= 2'b11; tr_s2_t4_wdata_q <= clear_row_u(t4_train_rdata);
        end else if (tr_s1b_valid_q) begin
            logic [1:0] smask;
            smask = tr_s1b_slot_q ? 2'b10 : 2'b01;

            tr_s2_t1_idx_q <= tr_s1b_t1_idx_q; tr_s2_t1_wmask_q <= smask;
            tr_s2_t2_idx_q <= tr_s1b_t2_idx_q; tr_s2_t2_wmask_q <= smask;
            tr_s2_t3_idx_q <= tr_s1b_t3_idx_q; tr_s2_t3_wmask_q <= smask;
            tr_s2_t4_idx_q <= tr_s1b_t4_idx_q; tr_s2_t4_wmask_q <= smask;

            // 1. Provider Counter + Useful Bit Update (plus T0 update when weak provider uses T0 altpred!)
            if ((tr1_prov_id == 3'd0) || (tr1_weak_prov && tr1_alt_is_t0)) begin
                tr_s2_t0_set_q   <= tr_s1b_t0_set_q;
                tr_s2_t0_wmask_q <= smask;
                tr_s2_t0_wdata_q <= {tr1_t0_next_ctr ^ 2'b01, tr1_t0_next_ctr ^ 2'b01};
            end
            case (tr1_prov_id)
                3'd0: ;
                3'd1: begin
                    tage_sram_slot_t ne1;
                    ne1 = tr1_t1_ent;
                    ne1.ctr = tr1_t1_next_ctr;
                    if (tr1_pred_prov != tr1_pred_alt) ne1.u = (tr1_pred_prov == tr_s1b_taken_q);
                    tr_s2_t1_wdata_q <= {ne1, ne1};
                end
                3'd2: begin
                    tage_sram_slot_t ne2;
                    ne2 = tr1_t2_ent;
                    ne2.ctr = tr1_t2_next_ctr;
                    if (tr1_pred_prov != tr1_pred_alt) ne2.u = (tr1_pred_prov == tr_s1b_taken_q);
                    tr_s2_t2_wdata_q <= {ne2, ne2};
                end
                3'd3: begin
                    tage_sram_slot_t ne3;
                    ne3 = tr1_t3_ent;
                    ne3.ctr = tr1_t3_next_ctr;
                    if (tr1_pred_prov != tr1_pred_alt) ne3.u = (tr1_pred_prov == tr_s1b_taken_q);
                    tr_s2_t3_wdata_q <= {ne3, ne3};
                end
                3'd4: begin
                    tage_sram_slot_t ne4;
                    ne4 = tr1_t4_ent;
                    ne4.ctr = tr1_t4_next_ctr;
                    if (tr1_pred_prov != tr1_pred_alt) ne4.u = (tr1_pred_prov == tr_s1b_taken_q);
                    tr_s2_t4_wdata_q <= {ne4, ne4};
                end
                default: ;
            endcase

            // 2. Allocation on Misprediction (or useful decrement when all higher tables useful)
            if (tr1_mispred && sram_scrub_done_q) begin
                if (tr1_alloc_ok) begin
                    tage_sram_slot_t ae;
                    ae.rsv   = 1'b0;
                    ae.valid = 1'b1;
                    ae.u     = 1'b0;
                    ae.ctr   = tr_s1b_taken_q ? 3'd4 : 3'd3;
                    case (tr1_alloc_id)
                        3'd1: begin ae.tag = {2'd0, tr1_tag1}; tr_s2_t1_wdata_q <= {ae, ae}; end
                        3'd2: begin ae.tag = {2'd0, tr1_tag2}; tr_s2_t2_wdata_q <= {ae, ae}; end
                        3'd3: begin ae.tag = {1'd0, tr1_tag3}; tr_s2_t3_wdata_q <= {ae, ae}; end
                        3'd4: begin ae.tag = tr1_tag4;         tr_s2_t4_wdata_q <= {ae, ae}; end
                        default: ;
                    endcase
                end else begin
                    tage_sram_slot_t d1, d2, d3, d4;
                    d1 = tr1_t1_ent; d1.u = 1'b0;
                    d2 = tr1_t2_ent; d2.u = 1'b0;
                    d3 = tr1_t3_ent; d3.u = 1'b0;
                    d4 = tr1_t4_ent; d4.u = 1'b0;
                    if (tr1_prov_id < 3'd1) tr_s2_t1_wdata_q <= {d1, d1};
                    if (tr1_prov_id < 3'd2) tr_s2_t2_wdata_q <= {d2, d2};
                    if (tr1_prov_id < 3'd3) tr_s2_t3_wdata_q <= {d3, d3};
                    if (tr1_prov_id < 3'd4) tr_s2_t4_wdata_q <= {d4, d4};
                end
            end
        end
    end

endmodule

`endif // FURSOY_S1_BPU_SV
