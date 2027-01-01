`ifndef FURSOY_S1_LSU_QUEUES_SV
`define FURSOY_S1_LSU_QUEUES_SV

// =============================================================================
// Fursoy Slice-3A Load Queue (LQ) & Store Queue (SQ) — S3A-M1b Timing Closure
// =============================================================================
// Reference: docs/architecture/slice3-v1.md Section 3.1.3 & Invariant I6
//            docs/architecture/slice1-m3-memory-v1.md Sections 5, 6, 7
//
// S3A-M1b Structural Split & 500 MHz Architecture:
// 1. Eliminates monolithic unpacked struct arrays (lq_q[16]/sq_q[16]) and
//    Yosys PROC_MUX/$memwr blowup via per-slot generate flip-flops for narrow
//    control/tag state + dedicated indexed payload submodules:
//      - fursoy_s1_lq_payload (16x64b VA + 16x64b result data)
//      - fursoy_s1_sq_payload (16x64b VA + 16x64b store data)
// 2. Decoupled 2 x SQ_DEPTH SLF CAM (fursoy_s1_slf_cam):
//      - Registered 16x16 LQ allocation-order age matrix (lq_age_col_q) selects
//        exact oldest-2 load issue candidates (cand0, cand1) in parallel via a
//        4-level (any, two) reduction tree (zero serial rob_dist chains).
//      - Runs only 2 parallel 1 x 16 SLF CAMs (32 comparators total vs. 256).
//      - Stalled candidates step aside via lq_fwd_blocked_q (cleared on any SQ
//        wakeup event) so independent younger loads maintain 2/cycle throughput.
// 3. Preserves 100% of RVWMO ordering, snoop-LQ replay, store-to-load
//    forwarding & disambiguation, AMO FSM, LR/SC reservation & coherence-point
//    SC acquire, MMIO serialization, branch recovery, flush, and all assertions.
// =============================================================================

`include "fursoy_s1_pkg.sv"
`include "fursoy_s1_ks_adder.sv"
`include "fursoy_s1_lq_payload.sv"
`include "fursoy_s1_sq_payload.sv"
`include "fursoy_s1_sq_ctrl.sv"
`include "fursoy_s1_lsu_disambig.sv"
`include "fursoy_s1_slf_cam.sv"
`include "fursoy_s1_pmp_check.sv"

module fursoy_s1_lsu_queues
    import fursoy_s1_pkg::*;
#(
    /* verilator lint_off UNUSEDPARAM */
    parameter bit SMP_COHERENCE_EN = 1'b0,
    parameter bit RVV_EN           = 1'b0,
    parameter logic [63:0] DRAM_SIZE = DRAM_DEFAULT_SIZE
    /* verilator lint_on UNUSEDPARAM */
) (
    input  logic              clk_i,
    input  logic              rst_i,
    input  logic              flush_valid_i,
    input  logic              recover_valid_i,
    input  rob_idx_t          recover_rob_idx_i,
    input  rob_idx_t          rob_head_i,
    input  rob_idx_t          rob_head_next_i,

    // -------------------------------------------------------------------------
    // Allocation Interface (from Dispatch Stage)
    // -------------------------------------------------------------------------
    output logic [1:0]        lq_ready_o,
    output logic [1:0]        sq_ready_o,
    output logic [4:0]        lq_count_o,
    output lq_idx_t           alloc_lq_slot0_o,
    output lq_idx_t           alloc_lq_slot1_o,
    output sq_idx_t           alloc_sq_slot0_o,
    output sq_idx_t           alloc_sq_slot1_o,

    input  logic [1:0]        rename_ack_i,

    // Uop 0 Dispatch
    input  logic              uop0_valid_i,
    input  uop_class_t        uop0_class_i,
    input  uop_subop_t        uop0_subop_i,
    input  mem_size_t         uop0_size_i,
    input  logic              uop0_sign_ext_i,
    input  preg_t             uop0_pnew_i,
    input  preg_t             uop0_prs2_i,
    input  logic              uop0_prs2_ready_i,
    input  rob_idx_t          uop0_rob_idx_i,
    input  rob_epoch_t        uop0_rob_epoch_i,
    input  logic              uop0_replay_safe_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]       uop0_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */
    // Milestone 8 Phase C FP Memory Extensions
    input  logic              uop0_is_fp_i,
    input  fpreg_t            uop0_prd_fp_i,
    input  fpreg_t            uop0_prs2_fp_i,
    input  logic              uop0_prs2_fp_ready_i,

    // Uop 1 Dispatch
    input  logic              uop1_valid_i,
    input  uop_class_t        uop1_class_i,
    input  uop_subop_t        uop1_subop_i,
    input  mem_size_t         uop1_size_i,
    input  logic              uop1_sign_ext_i,
    input  preg_t             uop1_pnew_i,
    input  preg_t             uop1_prs2_i,
    input  logic              uop1_prs2_ready_i,
    input  rob_idx_t          uop1_rob_idx_i,
    input  rob_epoch_t        uop1_rob_epoch_i,
    input  logic              uop1_replay_safe_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]       uop1_pc_i,
    /* verilator lint_on UNUSEDSIGNAL */
    // Milestone 8 Phase C FP Memory Extensions
    input  logic              uop1_is_fp_i,
    input  fpreg_t            uop1_prd_fp_i,
    input  fpreg_t            uop1_prs2_fp_i,
    input  logic              uop1_prs2_fp_ready_i,

    // -------------------------------------------------------------------------
    // Port 2 AGU Address Generation Delivery Interface
    // -------------------------------------------------------------------------
    input  logic              agu_valid_i,
    input  logic              agu_is_store_i,
    input  lq_idx_t           agu_lq_idx_i,
    input  sq_idx_t           agu_sq_idx_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  uop_subop_t        agu_sub_op_i,
    input  mem_size_t         agu_size_i,
    input  logic              agu_sign_ext_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [63:0]       agu_va_i,
    input  logic [7:0]        agu_byte_mask_i,
    input  logic              agu_align_fault_i,
    input  logic [4:0]        agu_exc_cause_i,

    // DTLB Translation Hit/Miss on Same Cycle
    input  logic              dtlb_hit_i,
    input  logic [55:0]       dtlb_pa_i,
    input  logic              dtlb_page_fault_i,
    input  logic              dtlb_access_fault_i,
    input  logic [1:0]        dtlb_pbmt_i,
    output logic              dtlb_miss_alloc_o,
    output logic              dtlb_miss_is_store_o,
    output logic              dtlb_miss_is_read_perm_o,
    output logic [3:0]        dtlb_miss_q_idx_o,
    output logic [26:0]       dtlb_miss_vpn_o,
    output rob_idx_t          dtlb_miss_rob_idx_o,
    output rob_epoch_t        dtlb_miss_rob_epoch_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  tr_id_t            trt_assigned_tr_id_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic              trt_alloc_ready_i,

    // -------------------------------------------------------------------------
    // Port 3 AGU Address Generation Delivery Interface (Loads Strictly)
    // -------------------------------------------------------------------------
    input  logic              agu1_valid_i,
    input  lq_idx_t           agu1_lq_idx_i,
    input  logic [63:0]       agu1_va_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [7:0]        agu1_byte_mask_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic              agu1_align_fault_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [4:0]        agu1_exc_cause_i,
    /* verilator lint_on UNUSEDSIGNAL */

    // DTLB Translation Hit/Miss for Port 3
    input  logic              dtlb1_hit_i,
    input  logic [55:0]       dtlb1_pa_i,
    input  logic              dtlb1_page_fault_i,
    input  logic              dtlb1_access_fault_i,
    input  logic [1:0]        dtlb1_pbmt_i,
    output logic              port2_busy_o,
    output logic              port3_busy_o,

    // Translation Delivery from TRT (Asynchronous PTW Response)
    input  logic              trt_delivery_valid_i,
    input  logic              trt_delivery_is_store_i,
    input  logic [3:0]        trt_delivery_q_idx_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [55:0]       trt_delivery_pa_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic              trt_delivery_page_fault_i,
    input  logic              trt_delivery_access_fault_i,
    input  logic [1:0]        trt_delivery_pbmt_i,
    input  rob_idx_t          trt_delivery_rob_idx_i,
    input  rob_epoch_t        trt_delivery_rob_epoch_i,

    // -------------------------------------------------------------------------
    // Asynchronous Store Data Capture (PRF Read Port 5 & WB Snoop)
    // -------------------------------------------------------------------------
    input  logic [63:0]       prf_r5_data_i,
    input  logic              wb0_valid_i,
    input  logic              wb0_comp_ack_i,
    input  preg_t             wb0_pnew_i,
    input  logic [63:0]       wb0_data_i,
    input  logic              wb1_valid_i,
    input  logic              wb1_comp_ack_i,
    input  preg_t             wb1_pnew_i,
    input  logic [63:0]       wb1_data_i,
    input  logic              wb2_valid_i,
    input  logic              wb2_comp_ack_i,
    input  logic              wb2_comp_exception_i,
    input  preg_t             wb2_pnew_i,
    input  logic [63:0]       wb2_data_i,
    input  logic              wb3_valid_i,
    input  logic              wb3_comp_ack_i,
    input  logic              wb3_comp_exception_i,
    input  preg_t             wb3_pnew_i,
    input  logic [63:0]       wb3_data_i,

    // Milestone 8 Phase C FP Store Data & Writeback Snoop
    input  logic [63:0]       fprf_r3_data_i,
    input  logic              wb0_fp_valid_i,
    input  fpreg_t            wb0_fp_paddr_i,
    input  logic [63:0]       wb0_fp_data_i,

    // -------------------------------------------------------------------------
    // L1D Cache Interface
    // -------------------------------------------------------------------------
    // Speculative Load Issue to L1D — Port 0 (Lane 0)
    output logic              l1d_load0_req_valid_o,
    output lq_idx_t           l1d_load0_req_lq_idx_o,
    output logic [55:0]       l1d_load0_req_pa_o,
    output mem_size_t         l1d_load0_req_size_o,
    output logic              l1d_load0_req_sign_ext_o,
    output preg_t             l1d_load0_req_pnew_o,
    output rob_idx_t          l1d_load0_req_rob_idx_o,
    output rob_epoch_t        l1d_load0_req_rob_epoch_o,
    output logic              l1d_load0_req_is_amo_o,
    input  logic              l1d_load0_req_ready_i,

    input  logic              l1d_load0_rsp_valid_i,
    input  lq_idx_t           l1d_load0_rsp_lq_idx_i,
    input  logic              l1d_load0_rsp_hit_i,
    input  logic [63:0]       l1d_load0_rsp_data_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  mshr_idx_t         l1d_load0_rsp_mshr_id_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic              l1d_load0_rsp_is_amo_i,
    input  logic              l1d_load0_rsp_snoop_killed_i,
    input  logic              l1d_load0_rsp_retry_i,

    // Speculative Load Issue to L1D — Port 1 (Lane 1)
    output logic              l1d_load1_req_valid_o,
    output lq_idx_t           l1d_load1_req_lq_idx_o,
    output logic [55:0]       l1d_load1_req_pa_o,
    output mem_size_t         l1d_load1_req_size_o,
    output logic              l1d_load1_req_sign_ext_o,
    output preg_t             l1d_load1_req_pnew_o,
    output rob_idx_t          l1d_load1_req_rob_idx_o,
    output rob_epoch_t        l1d_load1_req_rob_epoch_o,
    input  logic              l1d_load1_req_ready_i,

    input  logic              l1d_load1_rsp_valid_i,
    input  lq_idx_t           l1d_load1_rsp_lq_idx_i,
    input  logic              l1d_load1_rsp_hit_i,
    input  logic [63:0]       l1d_load1_rsp_data_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  mshr_idx_t         l1d_load1_rsp_mshr_id_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic              l1d_load1_rsp_snoop_killed_i,
    input  logic              l1d_load1_rsp_retry_i,

    // MSHR Refill Completion to LQ
    input  logic              mshr_refill_valid_i,
    input  lq_idx_t           mshr_refill_lq_idx_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  preg_t             mshr_refill_pnew_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  rob_idx_t          mshr_refill_rob_idx_i,
    input  rob_epoch_t        mshr_refill_rob_epoch_i,
    input  logic [63:0]       mshr_refill_data_i,

    // Committed Store Drain to L1D
    output logic              l1d_store_drain_valid_o,
    output logic              l1d_store_drain_urgent_o,
    output sq_idx_t           l1d_store_drain_sq_idx_o,
    output logic [55:0]       l1d_store_drain_pa_o,
    output logic [7:0]        l1d_store_drain_mask_o,
    output logic [63:0]       l1d_store_drain_data_o,
    output logic              l1d_store_drain_is_cbo_zero_o,
    input  logic              l1d_store_drain_done_i,
    input  logic              l1d_quiescent_i,
    output logic              sq_empty_o,

    // S4-M3 Zicbom & Svpbmt NC/IO Maintenance Interface (to/from L1D)
    output logic              cbo_req_valid_o,
    output logic [1:0]        cbo_req_op_o,
    output logic [55:3]       cbo_req_pa_o,
    input  logic              cbo_rsp_valid_i,
    input  logic [63:0]       cbo_rsp_rdata_i,

    // Coherence-Point SC Acquire Channel & Non-Speculative IRQ Interlock (Slice-2)
    output logic              l1d_sc_acquire_valid_o,
    output logic [55:0]       l1d_sc_acquire_pa_o,
    output logic [7:0]        l1d_sc_acquire_mask_o,
    output logic [63:0]       l1d_sc_acquire_data_o,
    output logic              l1d_sc_res_valid_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic              l1d_sc_acquire_accepted_i,
    input  logic              l1d_sc_acquire_done_i,
    input  logic              l1d_sc_acquire_ok_i,
    input  logic              irq_pending_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic              atomic_irq_inhibit_o,

    // -------------------------------------------------------------------------
    // In-Order Store Retirement Handshake at ROB Head (Section 5.2)
    // -------------------------------------------------------------------------
    input  logic [1:0]        retire_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  preg_t             retire_pnew_i         [1:0],
    input  logic [63:0]       retire_pc_i           [1:0],
    /* verilator lint_on UNUSEDSIGNAL */
    input  rob_idx_t          retire_rob_idx_i      [1:0],
    input  rob_epoch_t        retire_epoch_i        [1:0],

    // -------------------------------------------------------------------------
    // Port 2 Writeback & Completion Interface (to M1 Substrate & PRF W2)
    // -------------------------------------------------------------------------
    output logic              comp_valid_o,
    output rob_idx_t          comp_rob_idx_o,
    output rob_epoch_t        comp_epoch_o,
    output preg_t             comp_preg_o,
    output logic              comp_exception_o,
    output logic [4:0]        comp_cause_o,
    output logic [63:0]       wb_data_o,
    input  logic              comp_ack_i,

    // -------------------------------------------------------------------------
    // Port 3 Writeback & Completion Interface (to M1 Substrate & PRF W3)
    // -------------------------------------------------------------------------
    output logic              p3_comp_valid_o,
    output rob_idx_t          p3_comp_rob_idx_o,
    output rob_epoch_t        p3_comp_epoch_o,
    output preg_t             p3_comp_preg_o,
    output logic              p3_comp_exception_o,
    output logic [4:0]        p3_comp_cause_o,
    output logic [63:0]       p3_wb_data_o,
    input  logic              p3_comp_ack_i,

    // Milestone 8 Phase C Floating-Point Completion Outputs
    output logic              comp_is_fp_o,
    output fpreg_t            comp_prd_fp_o,
    output logic              p3_comp_is_fp_o,
    output fpreg_t            p3_comp_prd_fp_o,

    output logic              p2_fp_wb_valid_o,
    output fpreg_t            p2_fp_wb_paddr_o,
    output logic [63:0]       p2_fp_wb_data_o,

    output logic              p3_fp_wb_valid_o,
    output fpreg_t            p3_fp_wb_paddr_o,
    output logic [63:0]       p3_fp_wb_data_o,

    // S4-M2: Early M1 load-hit speculative wakeup (off SLF CAM & off L1D ready!)
    output logic              ld_m1_wake0_valid_o,
    output preg_t             ld_m1_wake0_pnew_o,
    output logic              ld_m1_wake1_valid_o,
    output preg_t             ld_m1_wake1_pnew_o,

    // Observability & Telemetry (Milestone 5)
    output logic              event_load_fwd_exact_o,
    output logic              event_load_fwd_partial_o,
    output logic              event_load_speculative_o,
    output logic              rob_head_is_mem_stall_o,

    // Milestone 5 Phase B1 Speculative Disambiguation Interface
    output logic              lsu_violation_valid_o,
    output rob_idx_t          lsu_violation_rob_idx_o,
    output rob_epoch_t        lsu_violation_rob_epoch_o,
    output logic              lsu_retire0_allow_o,
    output logic              lsu_retire1_allow_o,

    // External Coherence Snoop Interface (Milestone 7 §8.3, PROP_M7_36 & Slice-2 S0/S1)
    input  logic              snoop_req_valid_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [55:0]       snoop_req_addr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [1:0]        snoop_req_type_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic              snoop_req_ready_i,
    input  logic              l1d_snoop_s0_valid_i,
    input  logic [49:0]       l1d_snoop_s0_addr_i,
    input  logic              l1d_snoop_s0_do_inv_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic              event_snoop_replay_o,

    // -------------------------------------------------------------------------
    // Dedicated Uncached MMIO Master Channel (§4.1)
    // -------------------------------------------------------------------------
    output logic              mmio_req_valid_o,
    output logic [63:0]       mmio_req_addr_o,
    output logic              mmio_req_is_store_o,
    output logic [2:0]        mmio_req_size_o,      // 0=1B, 1=2B, 2=4B, 3=8B
    output logic [63:0]       mmio_req_wdata_o,
    output logic [7:0]        mmio_req_wstrb_o,     // Byte enable mask
    input  logic              mmio_req_ready_i,

    input  logic              mmio_rsp_valid_i,
    input  logic [63:0]       mmio_rsp_rdata_i,
    input  logic              mmio_rsp_error_i,
    output logic              mmio_rsp_ready_o,

    // -------------------------------------------------------------------------
    // Slice-3B S3B-M2a Pre-Decoded Data PMP Interface (Invariant I5)
    // -------------------------------------------------------------------------
    input  logic              pmp_check_en_i,       // 1 in core/SoC; 0 in legacy standalone TB -> M-mode
    input  logic [1:0]        priv_mode_i,          // 00=U, 01=S, 11=M
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]       mstatus_i,            // MPRV[17], MPP[12:11]
    /* verilator lint_on UNUSEDSIGNAL */
    input  pmp_bus_t          pmp_bus_i,
    output logic              l1d_load0_m2_kill_o,  // 1-cycle registered M2 PMP kill (off SRAM path)
    output logic              l1d_load1_m2_kill_o,
    // Shared non-speculative vector memory PMP query (reuses u_pmp_chk when LSU quiescent)
    input  logic              vmem_pmp_req_valid_i,
    input  logic              vmem_pmp_req_is_store_i,
    input  mem_size_t         vmem_pmp_req_size_i,
    input  logic [55:0]       vmem_pmp_req_pa_i,
    output logic              vmem_pmp_rsp_valid_o,
    output logic              vmem_pmp_allow_o,

    // Errata E3: Read-only debug-tap
    output logic              dbg_lq_wait_trans_any_o,
    output logic              dbg_sq_wait_trans_any_o,
    output logic [2:0]        dbg_amo_state_o,
    output logic [1:0]        dbg_sc_state_o,
    output logic              dbg_p3_dtlb_retry_o
);

    // =========================================================================
    // 0. Fast Parallel Bit-Manipulation & Age-Matrix Helpers (Zero Serial Loops)
    // =========================================================================
    // 4-level parallel prefix-OR LSB / MSB one-hot isolators
    function automatic logic [15:0] lsb_onehot16(input logic [15:0] v);
        logic [15:0] p1, p2, p4, p8;
        p1 = v  | {v[14:0], 1'b0};
        p2 = p1 | {p1[13:0], 2'b0};
        p4 = p2 | {p2[11:0], 4'b0};
        p8 = p4 | {p4[7:0],  8'b0};
        return p8 & ~{p8[14:0], 1'b0};
    endfunction

    function automatic logic [15:0] msb_onehot16(input logic [15:0] v);
        logic [15:0] p1, p2, p4, p8;
        p1 = v  | {1'b0, v[15:1]};
        p2 = p1 | {2'b0, p1[15:2]};
        p4 = p2 | {4'b0, p2[15:4]};
        p8 = p4 | {8'b0, p4[15:8]};
        return p8 & ~{1'b0, p8[15:1]};
    endfunction

    function automatic logic [3:0] oh16_to_idx(input logic [15:0] oh);
        return {
            |(oh & 16'hFF00),
            |(oh & 16'hF0F0),
            |(oh & 16'hCCCC),
            |(oh & 16'hAAAA)
        };
    endfunction

    // Zero-$shl 4-to-16 one-hot decoder (prevents Yosys 3.13 SAT SHARE overhead)
    function automatic logic [15:0] dec16(input logic [3:0] idx);
        logic [15:0] r;
        for (int i = 0; i < 16; i++) begin
            r[i] = (idx == 4'(i));
        end
        return r;
    endfunction

    // Balanced 16-bit popcount tree
    function automatic logic [4:0] popcount16(input logic [15:0] v);
        logic [2:0] c0, c1, c2, c3;
        logic [3:0] s0, s1;
        c0 = {2'b0, v[0]}  + {2'b0, v[1]}  + {2'b0, v[2]}  + {2'b0, v[3]};
        c1 = {2'b0, v[4]}  + {2'b0, v[5]}  + {2'b0, v[6]}  + {2'b0, v[7]};
        c2 = {2'b0, v[8]}  + {2'b0, v[9]}  + {2'b0, v[10]} + {2'b0, v[11]};
        c3 = {2'b0, v[12]} + {2'b0, v[13]} + {2'b0, v[14]} + {2'b0, v[15]};
        s0 = {1'b0, c0} + {1'b0, c1};
        s1 = {1'b0, c2} + {1'b0, c3};
        return {1'b0, s0} + {1'b0, s1};
    endfunction

    // 3-stage mux byte shifters (zero $shr/$shl cells -> eliminates Yosys SAT SHARE pass!)
    function automatic logic [63:0] format_load_fast(
        input logic [63:0] data,
        input logic [2:0]  off,
        input mem_size_t   sz,
        input logic        sign_ext
    );
        logic [63:0] s1, s2, shifted;
        s1      = off[0] ? {8'd0,  data[63:8]}  : data;
        s2      = off[1] ? {16'd0, s1[63:16]}   : s1;
        shifted = off[2] ? {32'd0, s2[63:32]}   : s2;
        case (sz)
            MEM_SIZE_BYTE:   return sign_ext ? {{56{shifted[7]}},  shifted[7:0]}  : {56'd0, shifted[7:0]};
            MEM_SIZE_HALF:   return sign_ext ? {{48{shifted[15]}}, shifted[15:0]} : {48'd0, shifted[15:0]};
            MEM_SIZE_WORD:   return sign_ext ? {{32{shifted[31]}}, shifted[31:0]} : {32'd0, shifted[31:0]};
            MEM_SIZE_DOUBLE: return shifted;
            default:         return shifted;
        endcase
    endfunction

    function automatic logic [63:0] format_store_fast(
        input logic [63:0] data,
        input logic [2:0]  off,
        input mem_size_t   sz
    );
        logic [63:0] masked, s1, s2;
        case (sz)
            MEM_SIZE_BYTE:   masked = {56'd0, data[7:0]};
            MEM_SIZE_HALF:   masked = {48'd0, data[15:0]};
            MEM_SIZE_WORD:   masked = {32'd0, data[31:0]};
            MEM_SIZE_DOUBLE: masked = data;
            default:         masked = data;
        endcase
        s1 = off[0] ? {masked[55:0], 8'd0}  : masked;
        s2 = off[1] ? {s1[47:0],     16'd0} : s1;
        return off[2] ? {s2[31:0], 32'd0} : s2;
    endfunction

    // Single-shift SLF data formatter:
    // Because (sq_mask & lq_mask) == lq_mask holds on full containment,
    // format_load_result(format_store_payload(sq_data, sq_off, sq_size), lq_off, lq_size, sign_ext)
    // is mathematically identical to format_load_result(sq_data, lq_off - sq_off, lq_size, sign_ext).
    function automatic logic [63:0] format_slf_data(
        input logic [63:0] sq_data,
        input logic [2:0]  sq_va_low,
        input logic [2:0]  lq_pa_low,
        input mem_size_t   lq_size,
        input logic        lq_sign_ext,
        input logic        lq_is_flw
    );
        logic [2:0]  rel_off;
        logic [63:0] raw_res;
        rel_off = lq_pa_low - sq_va_low;
        raw_res = format_load_fast(sq_data, rel_off, lq_size, lq_sign_ext);
        return lq_is_flw ? {32'hFFFF_FFFF, raw_res[31:0]} : raw_res;
    endfunction

    // Compact 3-stage mux byte-lane mask (zero $shl cells -> eliminates Yosys SHARE overhead)
    function automatic logic [7:0] bmask8_fast(input logic [2:0] off, input mem_size_t sz);
        logic [7:0] base, s1, s2;
        case (sz)
            MEM_SIZE_BYTE: base = 8'h01;
            MEM_SIZE_HALF: base = 8'h03;
            MEM_SIZE_WORD: base = 8'h0F;
            default:       base = 8'hFF;
        endcase
        s1 = off[0] ? {base[6:0], 1'b0} : base;
        s2 = off[1] ? {s1[5:0],   2'b0} : s1;
        return off[2] ? {s2[3:0], 4'b0} : s2;
    endfunction

    // Fast AMO RMW ALU using pre-computed carry-select 64b & 32b sum/compare results
    function automatic logic [63:0] select_amo_new_val(
        input uop_subop_t  sub_op,
        input logic [63:0] old_val,
        input logic [63:0] rs2_val,
        input logic [63:0] sum64,
        input logic        lt64_u,
        input logic        lt64_s,
        input logic [31:0] sum32,
        input logic        lt32_u,
        input logic        lt32_s
    );
        case (sub_op)
            AMO_SWAP_W: return {32'd0, rs2_val[31:0]};
            AMO_SWAP_D: return rs2_val;
            AMO_ADD_W:  return {32'd0, sum32};
            AMO_ADD_D:  return sum64;
            AMO_XOR_W:  return {32'd0, old_val[31:0] ^ rs2_val[31:0]};
            AMO_XOR_D:  return old_val ^ rs2_val;
            AMO_AND_W:  return {32'd0, old_val[31:0] & rs2_val[31:0]};
            AMO_AND_D:  return old_val & rs2_val;
            AMO_OR_W:   return {32'd0, old_val[31:0] | rs2_val[31:0]};
            AMO_OR_D:   return old_val | rs2_val;
            AMO_MIN_W:  return lt32_s ? {32'd0, old_val[31:0]} : {32'd0, rs2_val[31:0]};
            AMO_MIN_D:  return lt64_s ? old_val : rs2_val;
            AMO_MAX_W:  return lt32_s ? {32'd0, rs2_val[31:0]} : {32'd0, old_val[31:0]};
            AMO_MAX_D:  return lt64_s ? rs2_val : old_val;
            AMO_MINU_W: return lt32_u ? {32'd0, old_val[31:0]} : {32'd0, rs2_val[31:0]};
            AMO_MINU_D: return lt64_u ? old_val : rs2_val;
            AMO_MAXU_W: return lt32_u ? {32'd0, rs2_val[31:0]} : {32'd0, old_val[31:0]};
            AMO_MAXU_D: return lt64_u ? rs2_val : old_val;
            default:    return rs2_val;
        endcase
    endfunction

    // =========================================================================
    // 1. Narrow Control/Tag Flops (Per-Slot Generate, Zero Unpacked Structs)
    // =========================================================================
    // Load Queue Narrow Control/Tag State (LQ_DEPTH = 16)
    logic [LQ_DEPTH-1:0] lq_valid_q;
    uop_subop_t          lq_sub_op_q         [LQ_DEPTH];
    mem_size_t           lq_size_q           [LQ_DEPTH];
    logic [LQ_DEPTH-1:0] lq_sign_ext_q;
    preg_t               lq_pnew_q           [LQ_DEPTH];
    rob_idx_t            lq_rob_idx_q        [LQ_DEPTH];
    rob_epoch_t          lq_rob_epoch_q      [LQ_DEPTH];
    logic [55:0]         lq_pa_q             [LQ_DEPTH];
    logic [LQ_DEPTH-1:0] lq_pa_valid_q;
    logic [LQ_DEPTH-1:0] lq_wait_trans_q;
    logic [SQ_DEPTH-1:0] lq_sq_older_mask_q  [LQ_DEPTH];
    logic [SQ_DEPTH-1:0] lq_sq_unres_mask_q  [LQ_DEPTH];
    logic [LQ_DEPTH-1:0] lq_is_spec_q;
    logic [LQ_DEPTH-1:0] lq_replay_safe_q;
    logic [LQ_DEPTH-1:0] lq_violated_q;
    logic [LQ_DEPTH-1:0] lq_wb_done_q;
    logic [LQ_DEPTH-1:0] lq_is_mmio_q;
    logic [LQ_DEPTH-1:0] lq_is_nc_q;
    logic [LQ_DEPTH-1:0] lq_is_lr_q;
    logic [LQ_DEPTH-1:0] lq_align_fault_q;
    logic [LQ_DEPTH-1:0] lq_page_fault_q;
    logic [LQ_DEPTH-1:0] lq_access_fault_q;
    logic [LQ_DEPTH-1:0] lq_pmp_done_q;        // S3B-M2a: 1-cycle registered Data PMP check completed
    logic [LQ_DEPTH-1:0] lq_pmp_defer_q;       // S3B-M2a: TRT load waiting 1 cycle in pmp_trt_q
    logic [LQ_DEPTH-1:0] lq_issued_q;
    logic [LQ_DEPTH-1:0] lq_forwarded_q;
    logic [LQ_DEPTH-1:0] lq_completed_q;
    logic [LQ_DEPTH-1:0] lq_in_l1d_m2_q;       // S3A-M2b [P0-2]: LQ entry currently in L1D M1->M2 sync SRAM
    logic [LQ_DEPTH-1:0] lq_is_fp_q;
    fpreg_t              lq_prd_fp_q         [LQ_DEPTH];
    logic [LQ_DEPTH-1:0] lq_fwd_blocked_q;     // S3A-M1b: stalled cand steps aside until SQ wakes
    logic [LQ_DEPTH-1:0] lq_lr_head_ready_q;   // Registered LR-at-ROB-head predicate (keeps rob_head_i off SLF cone)
    logic [LQ_DEPTH-1:0] lq_has_older_fence_q; // Registered older fence/AMO/NC-store(for LR) barrier per LQ slot
    logic [LQ_DEPTH-1:0] lq_has_unres_pa_q;    // Monotonic 1->0 registered older unresolved-PA barrier per LQ slot
    logic [LQ_DEPTH-1:0] lq_base_ready_n_vec;  // Pre-SLF base readiness fed into u_slf_cam.lq_pre_ready_q

    // Registered 16x16 LQ Allocation-Order Age Matrix:
    // lq_age_col_q[j][i] == 1 iff valid LQ entry i was allocated strictly older than j
    logic [LQ_DEPTH-1:0] lq_age_col_q        [LQ_DEPTH];

    // Registered 2-lane SLF Forward Data Readout Stage (decouples SLF CAM from sq_payload -> format -> lq_payload)
    logic                fwd0_pend_valid_q, fwd1_pend_valid_q;
    lq_idx_t             fwd0_pend_lq_idx_q, fwd1_pend_lq_idx_q;
    logic [SQ_DEPTH-1:0] fwd0_pend_sq_oh_q, fwd1_pend_sq_oh_q;
    logic [2:0]          fwd0_pend_pa_low_q, fwd1_pend_pa_low_q;
    mem_size_t           fwd0_pend_size_q, fwd1_pend_size_q;
    logic                fwd0_pend_sign_ext_q, fwd1_pend_sign_ext_q;
    logic                fwd0_pend_is_flw_q, fwd1_pend_is_flw_q;

    // Registered load telemetry pulses (breaks SLF -> HPM output path)
    logic                event_load_fwd_exact_q;
    logic                event_load_fwd_partial_q;
    logic                event_load_speculative_q;
    logic                sq_comp_wakeup_q; // Breaks cand_store -> p2_comp -> sq_any_wakeup -> u_slf_cam path under SMP=1

    // 1-cycle registered internal FP load-to-store snoop pipe (breaks u_lsu_disambig -> u_lq_payload -> u_sq_ctrl -> u_sq_payload!)
    logic                p2_fp_snoop_valid_q, p3_fp_snoop_valid_q;
    fpreg_t              p2_fp_snoop_paddr_q, p3_fp_snoop_paddr_q;
    logic [63:0]         p2_fp_snoop_data_q,  p3_fp_snoop_data_q;

    // Store Queue Submodule Wires (driven by fursoy_s1_sq_ctrl u_sq_ctrl)
    logic [SQ_DEPTH-1:0]          sq_valid_q;
    logic [SQ_DEPTH-1:0]          sq_drained_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [SQ_DEPTH-1:0]          sq_pa_valid_q;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [SQ_DEPTH*53-1:0]       sq_pa_word_flat;
    logic [SQ_DEPTH*8-1:0]        sq_mask_flat;
    logic [SQ_DEPTH-1:0]          sq_data_valid_q;
    logic [SQ_DEPTH-1:0]          sq_is_sc_q;
    logic [SQ_DEPTH-1:0]          sq_is_amo_q;
    logic [SQ_DEPTH-1:0]          sq_is_fence_q;
    logic [SQ_DEPTH-1:0]          sq_is_cbo_zero_q;
    logic [SQ_DEPTH-1:0]          sq_is_cbo_mgmt_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [SQ_DEPTH-1:0]          sq_is_nc_q;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [SQ_DEPTH*2-1:0]        sq_size_flat;
    logic [SQ_DEPTH-1:0]          sq_completed_q;
    logic [SQ_DEPTH-1:0]          sq_sc_success_q;
    logic [SQ_DEPTH-1:0]          sq_blocks_spec_q;
    logic [SQ_DEPTH-1:0]          sq_unres_pa_q;
    logic [SQ_DEPTH-1:0]          sq_live_pa_q;
    logic [SQ_DEPTH*SQ_DEPTH-1:0] sq_age_col_flat;

    sq_idx_t             sq_drain_head_q;
    logic [SQ_DEPTH-1:0] sq_drain_head_oh_q;
    logic                sq_alloc0_fire, sq_alloc1_fire;
    sq_idx_t             sq_slot0, sq_target_slot1;
    logic [SQ_DEPTH-1:0] sq_snoop_we;
    logic [SQ_DEPTH*3-1:0] sq_snoop_sel_flat;
    logic                sq_alloc0_dv, sq_alloc1_dv;
    logic [63:0]         sq_alloc0_data, sq_alloc1_data;
    logic                sq_hd_valid, sq_hd_committed, sq_hd_completed, sq_hd_drained;
    logic                sq_hd_exc_pend, sq_hd_is_sc, sq_hd_is_amo, sq_hd_is_cbo_zero;
    logic                sq_hd_is_cbo_mgmt, sq_hd_is_nc;
    logic                sq_hd_is_mmio, sq_hd_pa_valid, sq_hd_pmp_done, sq_hd_data_valid;
    logic                sq_hd_head_match;
    logic [55:0]         sq_hd_pa;
    logic [7:0]          sq_hd_mask;
    mem_size_t           sq_hd_size;
    uop_subop_t          sq_hd_sub_op;
    preg_t               sq_hd_pnew;
    rob_idx_t            sq_hd_rob_idx;
    rob_epoch_t          sq_hd_rob_epoch;
    logic [SQ_DEPTH-1:0] sq_dealloc_comb;
    logic [SQ_DEPTH-1:0] lq0_initial_sq_mask, lq1_initial_sq_mask;
    logic                agu_store_resolve, trt_sq_match, trt_store_resolve;
    rob_idx_t            agu_sq_rob_idx, trt_sq_rob_idx;
    rob_epoch_t          agu_sq_rob_epoch, trt_sq_rob_epoch;
    logic [7:0]          trt_sq_mask;
    logic                mmio_sq_live, sq_head_uncomp_any;
    logic                store0_retiring, store1_retiring;
    logic [49:0]         retire0_sq_line, retire1_sq_line;
    logic [SQ_DEPTH-1:0] cand_store_oh;
    logic                has_store;
    sq_idx_t             cand_store;
    rob_idx_t            st_rob_idx;
    rob_epoch_t          st_rob_epoch;
    logic                store_is_exc;
    logic [4:0]          store_exc_cause;
    logic                st_is_sc, st_is_amo;
    preg_t               store_preg;
    logic [63:0]         store_data;
    logic                store_sc_ok;
    logic                agu_store_recover_squash;

    // Architectural LR/SC Reservation Registers (Section 14)
    logic        res_valid_q;
    logic [55:0] res_pa_q;
    mem_size_t   res_size_q;

    // Slice-2 Coherence-Point SC Acquire & LFSR Livelock Backoff State
    typedef enum logic [1:0] {
        SC_IDLE       = 2'd0,
        SC_WAIT_L1D   = 2'd1,
        SC_READY_COMP = 2'd2
    } sc_state_t;

    sc_state_t   sc_state_q;
    logic        sc_acq_ok_q;
    logic [3:0]  sc_fail_streak_q;
    logic [3:0]  sc_backoff_cnt_q;
    logic [3:0]  sc_lfsr_q;

    // Milestone 5 Phase B1: Dual-Channel Store Resolution CAM & Violation Tracking
    /* verilator lint_off UNUSEDSIGNAL */
    logic        m2_valid_q;
    sq_idx_t     m2_sq_idx_q;
    logic [55:0] m2_pa_q;
    logic [7:0]  m2_mask_q;
    rob_idx_t    m2_rob_idx_q;
    rob_epoch_t  m2_rob_epoch_q;

    logic        m2_trt_valid_q;
    sq_idx_t     m2_trt_sq_idx_q;
    logic [55:0] m2_trt_pa_q;
    logic [7:0]  m2_trt_mask_q;
    rob_idx_t    m2_trt_rob_idx_q;
    rob_epoch_t  m2_trt_rob_epoch_q;
    /* verilator lint_on UNUSEDSIGNAL */

    logic        m3_viol_valid_q;
    rob_idx_t    m3_viol_rob_idx_q;
    rob_epoch_t  m3_viol_rob_epoch_q;
    // S4-M1a clk_cpu Path #1 cut: snoop CAM violation is merged into registered
    // m3_viol_valid_q (pure flop lsu_violation_valid_o, zero rob_head_i fanout!).
    // Stale-load retirement on the snoop cycle itself is prevented by gating
    // lsu_retire0/1_allow_o with pure flop-driven snoop_chk_valid (no 50b PA CAM).
    logic        snoop_replay_ev_q;

    // Architectural RV64A Indivisible Read-Modify-Write AMO Engine (S3A-M2b [P0-1]: explicit AMO_WAIT_HIT)
    // Uses 1-cycle registered AMO_COMPUTE beat so AMO ALU starts from registered amo_old_val_q
    typedef enum logic [2:0] {
        AMO_IDLE        = 3'd0,
        AMO_WAIT_HIT    = 3'd1,
        AMO_WAIT_REFILL = 3'd2,
        AMO_READY_COMP  = 3'd3,
        AMO_COMPUTE     = 3'd4
    } amo_state_t;

    amo_state_t  amo_state_q;
    logic [63:0] amo_old_val_q;
    logic [63:0] amo_rs2_val_q;
    uop_subop_t  amo_sub_op_q;
    logic        amo_is_cmp_q;
    sq_idx_t     amo_sq_idx_q;

    // Milestone 7 Dual-AGU: Port 3 DTLB Miss Retry Tracking
    logic        p3_dtlb_retry_q;
    lq_idx_t     p3_retry_lq_idx_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0] p3_retry_va_q;
    logic [7:0]  p3_retry_byte_mask_q;
    /* verilator lint_on UNUSEDSIGNAL */

    // S3B-M2a 1-Cycle Registered Data PMP Check Pipeline (Zero Chaining After DTLB!)
    typedef struct packed {
        logic        valid;
        logic        is_store;
        logic        is_amo;
        logic        is_cbo_zero;
        logic        is_cbo_mgmt;
        logic        is_vmem;
        logic        from_pend;
        logic [3:0]  q_idx;
        logic [55:0] pa;
        mem_size_t   size;
        rob_idx_t    rob_idx;
        rob_epoch_t  rob_epoch;
    } pmp_pipe_t;

    typedef struct packed {
        logic        valid;
        logic [3:0]  q_idx;
        logic [55:0] pa;
        mem_size_t   size;
        rob_idx_t    rob_idx;
        rob_epoch_t  rob_epoch;
    } pmp_pipe1_t;

    pmp_pipe_t           pmp_cur_q;
    pmp_pipe1_t          pmp_cur1_q; // S4-M2: Dedicated AGU1 load 1-cycle parallel Data PMP checker
    logic [1:0]          pmp_bank_q;
    logic                pmp_prev_lt_s_q, pmp_prev_lt_e_q;
    logic [SQ_DEPTH-1:0] sq_pmp_pend_q;
    logic                vmem_pmp_rsp_valid_q, vmem_pmp_allow_q;
    logic                l1d_l0_m2_kill_q, l1d_l1_m2_kill_q;

    assign l1d_load0_m2_kill_o  = l1d_l0_m2_kill_q;
    assign l1d_load1_m2_kill_o  = l1d_l1_m2_kill_q;
    assign vmem_pmp_rsp_valid_o = vmem_pmp_rsp_valid_q;
    assign vmem_pmp_allow_o     = vmem_pmp_allow_q;

    // Errata E1: Include registered dtlb_miss_alloc_o in port2/port3 busy so the 1-cycle
    // registered miss allocation cannot overrun TRT when occupancy transitions 31->32.
    assign port2_busy_o = p3_dtlb_retry_q || dtlb_miss_alloc_o || !trt_alloc_ready_i;
    assign port3_busy_o = p3_dtlb_retry_q || dtlb_miss_alloc_o || !trt_alloc_ready_i;

    // Errata E3: Read-only debug-tap assignments
    assign dbg_lq_wait_trans_any_o = |(lq_valid_q & lq_wait_trans_q);
    assign dbg_amo_state_o         = amo_state_q;
    assign dbg_sc_state_o          = sc_state_q;
    assign dbg_p3_dtlb_retry_o     = p3_dtlb_retry_q;

    // Pre-computed per-slot branch-recovery survival mask
    rob_dist_t           recover_dist_head;
    logic [LQ_DEPTH-1:0] lq_recover_squash;
    always_comb begin
        recover_dist_head = rob_dist(recover_rob_idx_i, rob_head_i);
        for (int l = 0; l < LQ_DEPTH; l++) begin
            lq_recover_squash[l] = recover_valid_i && (rob_dist(lq_rob_idx_q[l], rob_head_i) > recover_dist_head);
        end
    end

    // Per-slot FLW indicator & constant-slice packed wires for submodules
    logic [LQ_DEPTH-1:0]             lq_is_flw_vec;
    logic [7:0]                      lq_bmask_arr [LQ_DEPTH];
    logic [LQ_DEPTH*56-1:0]          lq_pa_flat;
    logic [LQ_DEPTH*2-1:0]           lq_size_flat;
    logic [LQ_DEPTH*8-1:0]           lq_bmask_flat;
    logic [LQ_DEPTH*8-1:0]           lq_sub_op_flat;
    logic [LQ_DEPTH*PRF_IDX_W-1:0]   lq_pnew_flat;
    logic [LQ_DEPTH*FPRF_IDX_W-1:0]  lq_prd_fp_flat;
    logic [LQ_DEPTH*ROB_IDX_W-1:0]   lq_rob_idx_flat;
    logic [LQ_DEPTH*ROB_EPOCH_W-1:0] lq_rob_epoch_flat;
    logic [LQ_DEPTH*SQ_DEPTH-1:0]    lq_sq_older_mask_flat;
    logic [LQ_DEPTH*SQ_DEPTH-1:0]    lq_sq_unres_mask_flat;
    logic [LQ_DEPTH*LQ_DEPTH-1:0]    lq_age_col_flat;

    genvar gp;
    generate
        for (gp = 0; gp < LQ_DEPTH; gp++) begin : gen_pack_lq
            assign lq_is_flw_vec[gp]                              = (lq_sub_op_q[gp] == MEM_FLW);
            assign lq_bmask_arr[gp]                               = bmask8_fast(lq_pa_q[gp][2:0], lq_size_q[gp]);
            assign lq_pa_flat[gp*56 +: 56]                        = lq_pa_q[gp];
            assign lq_size_flat[gp*2 +: 2]                        = lq_size_q[gp];
            assign lq_bmask_flat[gp*8 +: 8]                       = lq_bmask_arr[gp];
            assign lq_sub_op_flat[gp*8 +: 8]                      = lq_sub_op_q[gp];
            assign lq_pnew_flat[gp*PRF_IDX_W +: PRF_IDX_W]        = lq_pnew_q[gp];
            assign lq_prd_fp_flat[gp*FPRF_IDX_W +: FPRF_IDX_W]    = lq_prd_fp_q[gp];
            assign lq_rob_idx_flat[gp*ROB_IDX_W +: ROB_IDX_W]     = lq_rob_idx_q[gp];
            assign lq_rob_epoch_flat[gp*ROB_EPOCH_W +: ROB_EPOCH_W] = lq_rob_epoch_q[gp];
            assign lq_sq_older_mask_flat[gp*SQ_DEPTH +: SQ_DEPTH] = lq_sq_older_mask_q[gp];
            assign lq_sq_unres_mask_flat[gp*SQ_DEPTH +: SQ_DEPTH] = lq_sq_unres_mask_q[gp];
            assign lq_age_col_flat[gp*LQ_DEPTH +: LQ_DEPTH]       = lq_age_col_q[gp];
        end
    endgenerate

    // =========================================================================
    // 2. Snoop Hazard, Stage M2 Disambiguation, ROB-Head Lookup & Load Comp Unit
    // =========================================================================
    wire        snoop_do_inv        = (snoop_req_type_i[0] == 1'b1) || (snoop_req_type_i == 2'b00);
    wire        snoop_req_inv_valid = snoop_req_valid_i && snoop_do_inv;
    wire [49:0] snoop_req_line_addr = snoop_req_addr_i[55:6];
    wire        snoop_s0_inv_valid  = l1d_snoop_s0_valid_i && l1d_snoop_s0_do_inv_i;
    wire [49:0] snoop_s0_line_addr  = l1d_snoop_s0_addr_i;
    wire        snoop_chk_valid     = snoop_req_inv_valid || snoop_s0_inv_valid;

    function automatic logic matches_inv_snoop(input logic [49:0] line_pa);
        return (snoop_req_inv_valid && (line_pa == snoop_req_line_addr)) ||
               (snoop_s0_inv_valid  && (line_pa == snoop_s0_line_addr));
    endfunction

    wire m2_agu_active = m2_valid_q && !flush_valid_i &&
        !(recover_valid_i && (rob_dist(m2_rob_idx_q, rob_head_i) > recover_dist_head));
    wire m2_trt_active = m2_trt_valid_q && !flush_valid_i &&
        !(recover_valid_i && (rob_dist(m2_trt_rob_idx_q, rob_head_i) > recover_dist_head));

    logic [LQ_DEPTH-1:0] snoop_lq_match;
    logic                snoop_match_found;
    rob_idx_t            snoop_viol_rob_idx;
    rob_epoch_t          snoop_viol_rob_epoch;
    logic [LQ_DEPTH-1:0] snoop_inflight_match;
    logic                snoop_inflight_viol_found;
    rob_idx_t            snoop_inflight_rob_idx;
    rob_epoch_t          snoop_inflight_rob_epoch;

    logic [LQ_DEPTH-1:0] cam_match;
    logic                viol_found;
    rob_idx_t            viol_rob_idx;
    rob_epoch_t          viol_rob_epoch;

    logic [LQ_DEPTH-1:0] head0_lq_oh;
    logic                head0_lq_found, head1_lq_found;
    lq_idx_t             head0_lq_idx;
    logic                hd0_wb_done, hd0_completed, hd0_violated;
    /* verilator lint_off UNUSEDSIGNAL */
    logic                hd0_snoop_hit; // S4-M1a Path #1: retired-load snoop gate moved to flop snoop_chk_valid
    /* verilator lint_on UNUSEDSIGNAL */
    logic                hd0_is_mmio, hd0_pa_valid, hd0_any_fault, hd0_is_fp;
    logic [SQ_DEPTH-1:0] hd0_unres_mask, hd0_older_mask;
    logic [55:0]         hd0_pa;
    mem_size_t           hd0_size;
    uop_subop_t          hd0_sub_op;
    preg_t               hd0_pnew;
    fpreg_t              hd0_prd_fp;
    rob_epoch_t          hd0_rob_epoch;
    logic                hd1_wb_done, hd1_completed, hd1_violated;
    /* verilator lint_off UNUSEDSIGNAL */
    logic                hd1_snoop_hit; // S4-M1a Path #1: retired-load snoop gate moved to flop snoop_chk_valid
    /* verilator lint_on UNUSEDSIGNAL */
    logic [SQ_DEPTH-1:0] hd1_unres_mask;

    logic [LQ_DEPTH-1:0] comp_l0_oh, comp_l1_oh;
    logic                has_l0, has_l1;
    lq_idx_t             cand_l0, cand_l1;
    rob_idx_t            l0_rob_idx, l1_rob_idx;
    rob_epoch_t          l0_epoch, l1_epoch;
    preg_t               l0_preg, l1_preg;
    logic                l0_exc, l1_exc;
    logic [4:0]          l0_cause, l1_cause;
    logic                l0_is_fp, l1_is_fp;
    fpreg_t              l0_prd_fp, l1_prd_fp;
    logic                l0_is_lr, l1_is_lr;
    logic [55:0]         l0_pa, l1_pa;
    mem_size_t           l0_size, l1_size;

    fursoy_s1_lsu_disambig #(
        .SMP_COHERENCE_EN (SMP_COHERENCE_EN)
    ) u_lsu_disambig (
        .rob_head_i                  (rob_head_i),
        .rob_head_next_i             (rob_head_next_i),

        .lq_valid_i                  (lq_valid_q),
        .lq_pa_valid_i               (lq_pa_valid_q),
        .lq_completed_i              (lq_completed_q),
        .lq_wb_done_i                (lq_wb_done_q),
        .lq_forwarded_i              (lq_forwarded_q),
        .lq_issued_i                 (lq_issued_q),
        .lq_in_l1d_m2_i              (lq_in_l1d_m2_q),
        .lq_is_spec_i                (lq_is_spec_q),
        .lq_violated_i               (lq_violated_q),
        .lq_is_mmio_i                (lq_is_mmio_q),
        .lq_is_lr_i                  (lq_is_lr_q),
        .lq_is_fp_i                  (lq_is_fp_q),
        .lq_align_fault_i            (lq_align_fault_q),
        .lq_page_fault_i             (lq_page_fault_q),
        .lq_access_fault_i           (lq_access_fault_q),
        .lq_pa_flat_i                (lq_pa_flat),
        .lq_size_flat_i              (lq_size_flat),
        .lq_bmask_flat_i             (lq_bmask_flat),
        .lq_sub_op_flat_i            (lq_sub_op_flat),
        .lq_pnew_flat_i              (lq_pnew_flat),
        .lq_prd_fp_flat_i            (lq_prd_fp_flat),
        .lq_rob_idx_flat_i           (lq_rob_idx_flat),
        .lq_rob_epoch_flat_i         (lq_rob_epoch_flat),
        .lq_sq_older_mask_flat_i     (lq_sq_older_mask_flat),
        .lq_sq_unres_mask_flat_i     (lq_sq_unres_mask_flat),
        .lq_age_col_flat_i           (lq_age_col_flat),

        .snoop_req_inv_valid_i       (snoop_req_inv_valid),
        .snoop_req_line_addr_i       (snoop_req_line_addr),
        .snoop_s0_inv_valid_i        (snoop_s0_inv_valid),
        .snoop_s0_line_addr_i        (snoop_s0_line_addr),
        .l1d_load0_rsp_valid_i       (l1d_load0_rsp_valid_i),
        .l1d_load0_rsp_hit_i         (l1d_load0_rsp_hit_i),
        .l1d_load0_rsp_lq_idx_i      (l1d_load0_rsp_lq_idx_i),
        .l1d_load0_rsp_is_amo_i      (l1d_load0_rsp_is_amo_i),
        .l1d_load0_rsp_snoop_killed_i(l1d_load0_rsp_snoop_killed_i),
        .l1d_load1_rsp_valid_i       (l1d_load1_rsp_valid_i),
        .l1d_load1_rsp_hit_i         (l1d_load1_rsp_hit_i),
        .l1d_load1_rsp_lq_idx_i      (l1d_load1_rsp_lq_idx_i),
        .l1d_load1_rsp_snoop_killed_i(l1d_load1_rsp_snoop_killed_i),
        .mshr_refill_valid_i         (mshr_refill_valid_i),
        .mshr_refill_lq_idx_i        (mshr_refill_lq_idx_i),

        .m2_valid_i                  (m2_valid_q),
        .m2_sq_idx_i                 (m2_sq_idx_q),
        .m2_pa_word_i                (m2_pa_q[55:3]),
        .m2_mask_i                   (m2_mask_q),
        .m2_trt_valid_i              (m2_trt_valid_q),
        .m2_trt_sq_idx_i             (m2_trt_sq_idx_q),
        .m2_trt_pa_word_i            (m2_trt_pa_q[55:3]),
        .m2_trt_mask_i               (m2_trt_mask_q),

        .snoop_lq_match_o            (snoop_lq_match),
        .snoop_match_found_o         (snoop_match_found),
        .snoop_viol_rob_idx_o        (snoop_viol_rob_idx),
        .snoop_viol_rob_epoch_o      (snoop_viol_rob_epoch),
        .snoop_inflight_match_o      (snoop_inflight_match),
        .snoop_inflight_viol_found_o (snoop_inflight_viol_found),
        .snoop_inflight_rob_idx_o    (snoop_inflight_rob_idx),
        .snoop_inflight_rob_epoch_o  (snoop_inflight_rob_epoch),

        .cam_match_o                 (cam_match),
        .viol_found_o                (viol_found),
        .viol_rob_idx_o              (viol_rob_idx),
        .viol_rob_epoch_o            (viol_rob_epoch),

        .head0_lq_oh_o               (head0_lq_oh),
        .head0_lq_found_o            (head0_lq_found),
        .head1_lq_found_o            (head1_lq_found),
        .head0_lq_idx_o              (head0_lq_idx),
        .hd0_wb_done_o               (hd0_wb_done),
        .hd0_completed_o             (hd0_completed),
        .hd0_violated_o              (hd0_violated),
        .hd0_snoop_hit_o             (hd0_snoop_hit),
        .hd0_is_mmio_o               (hd0_is_mmio),
        .hd0_pa_valid_o              (hd0_pa_valid),
        .hd0_any_fault_o             (hd0_any_fault),
        .hd0_is_fp_o                 (hd0_is_fp),
        .hd0_unres_mask_o            (hd0_unres_mask),
        .hd0_older_mask_o            (hd0_older_mask),
        .hd0_pa_o                    (hd0_pa),
        .hd0_size_o                  (hd0_size),
        .hd0_sub_op_o                (hd0_sub_op),
        .hd0_pnew_o                  (hd0_pnew),
        .hd0_prd_fp_o                (hd0_prd_fp),
        .hd0_rob_epoch_o             (hd0_rob_epoch),
        .hd1_wb_done_o               (hd1_wb_done),
        .hd1_completed_o             (hd1_completed),
        .hd1_violated_o              (hd1_violated),
        .hd1_snoop_hit_o             (hd1_snoop_hit),
        .hd1_unres_mask_o            (hd1_unres_mask),

        .comp_l0_oh_o                (comp_l0_oh),
        .comp_l1_oh_o                (comp_l1_oh),
        .has_l0_o                    (has_l0),
        .has_l1_o                    (has_l1),
        .cand_l0_o                   (cand_l0),
        .cand_l1_o                   (cand_l1),
        .l0_rob_idx_o                (l0_rob_idx),
        .l0_epoch_o                  (l0_epoch),
        .l0_preg_o                   (l0_preg),
        .l0_exc_o                    (l0_exc),
        .l0_cause_o                  (l0_cause),
        .l0_is_fp_o                  (l0_is_fp),
        .l0_prd_fp_o                 (l0_prd_fp),
        .l0_is_lr_o                  (l0_is_lr),
        .l0_pa_o                     (l0_pa),
        .l0_size_o                   (l0_size),
        .l1_rob_idx_o                (l1_rob_idx),
        .l1_epoch_o                  (l1_epoch),
        .l1_preg_o                   (l1_preg),
        .l1_exc_o                    (l1_exc),
        .l1_cause_o                  (l1_cause),
        .l1_is_fp_o                  (l1_is_fp),
        .l1_prd_fp_o                 (l1_prd_fp),
        .l1_is_lr_o                  (l1_is_lr),
        .l1_pa_o                     (l1_pa),
        .l1_size_o                   (l1_size)
    );

    assign event_snoop_replay_o      = snoop_replay_ev_q;

    // Pure registered outputs: 0 combinational levels on lsu_violation_*_o!
    assign lsu_violation_valid_o     = m3_viol_valid_q;
    assign lsu_violation_rob_idx_o   = m3_viol_rob_idx_q;
    assign lsu_violation_rob_epoch_o = m3_viol_rob_epoch_q;

    // =========================================================================
    // 3. LQ Free Count, Parallel LQ Allocator & Payload Read Outputs
    // =========================================================================
    logic [4:0]  lq_free_count;
    logic [3:0]  lq_slot0, lq_slot1;
    logic        lq_s0_found, lq_s1_found;
    logic [15:0] lq_free_mask, lq_slot0_oh, lq_slot1_oh;

    always_comb begin
        lq_free_mask  = ~lq_valid_q;
        lq_free_count = popcount16(lq_free_mask);
        lq_slot0_oh   = lsb_onehot16(lq_free_mask);
        lq_slot1_oh   = msb_onehot16(lq_free_mask);
        lq_s0_found   = |lq_free_mask;
        lq_s1_found   = |(lq_free_mask & ~lq_slot0_oh);
        lq_slot0      = oh16_to_idx(lq_slot0_oh);
        lq_slot1      = oh16_to_idx(lq_slot1_oh);
    end

    assign lq_ready_o[0]    = (lq_free_count >= 5'd1) && !flush_valid_i;
    assign lq_ready_o[1]    = (lq_free_count >= 5'd2) && !flush_valid_i;
    assign alloc_lq_slot0_o = lq_slot0;
    assign alloc_lq_slot1_o = lq_slot1;
    assign lq_count_o       = 5'd16 - lq_free_count;

    // LQ Allocation Fires
    wire uop0_is_load   = (uop0_class_i == UOP_LOAD);
    wire uop1_is_load   = (uop1_class_i == UOP_LOAD);
    wire uop0_v_load    = uop0_valid_i && uop0_is_load;
    wire lq_alloc0_fire = uop0_v_load && rename_ack_i[0] && !flush_valid_i && !recover_valid_i && lq_s0_found;
    wire lq_alloc1_fire = uop1_valid_i && uop1_is_load && rename_ack_i[1] && !flush_valid_i && !recover_valid_i &&
                          (uop0_v_load ? lq_s1_found : lq_s0_found);

    // Payload submodule read outputs (declared here for drain/SC/AMO/MMIO/SLF wiring)
    logic [63:0] sq_drain_data, sq_drain_va;
    logic [63:0] sq_fwd0_data, sq_fwd1_data;
    logic [2:0]  sq_fwd0_va_low, sq_fwd1_va_low;
    logic [63:0] sq_comp_va;
    logic [11:0] sq_trt_va_low;

    logic [63:0] lq_comp0_data_mux, lq_comp1_data_mux;
    logic [63:0] lq_mmio_va_mux;
    logic [11:0] lq_trt_va_low;

    // Shared PMA checks (computed once, fed into u_sq_ctrl & gen_lq_ctrl)
    wire [55:0] trt_sq_full_pa          = {trt_delivery_pa_i[55:12], sq_trt_va_low};
    wire [55:0] trt_lq_full_pa          = {trt_delivery_pa_i[55:12], lq_trt_va_low};
    wire        agu0_is_dram            = is_dram_pa(dtlb_pa_i, DRAM_SIZE);
    wire        agu1_is_dram            = is_dram_pa(dtlb1_pa_i, DRAM_SIZE);
    wire        trt_lq_is_dram          = is_dram_pa(trt_lq_full_pa, DRAM_SIZE);
    wire        trt_sq_is_dram          = is_dram_pa(trt_sq_full_pa, DRAM_SIZE);
    wire        agu0_is_cbo_valid_pa    = is_cbo_mgmt_valid_pa(dtlb_pa_i, DRAM_SIZE);
    wire        trt_sq_is_cbo_valid_pa  = is_cbo_mgmt_valid_pa(trt_sq_full_pa, DRAM_SIZE);

    // =========================================================================
    // 4b. Slice-3B S3B-M2a Shared 4-Bank Pre-Decoded Data PMP Checker (I5)
    //     Single 4-entry x 4-bank checker serving AGU0, AGU1, TRT & VMEM:
    //       - 1-cycle fast-path when bank_active[3:1]==0 (parallel with L1D M1)
    //       - Deferred LQ/SQ/VMEM scan for dual-loads or entries 4..15 active
    // =========================================================================
    function automatic logic [6:0] mem_size_to_len7(input mem_size_t sz);
        case (sz)
            MEM_SIZE_BYTE:   return 7'd1;
            MEM_SIZE_HALF:   return 7'd2;
            MEM_SIZE_WORD:   return 7'd4;
            default:         return 7'd8;
        endcase
    endfunction

    function automatic logic pmp_bank_has_more(input logic [1:0] cur_b, input logic [2:0] b_act_hi);
        case (cur_b)
            2'd0:    return |b_act_hi[2:0];
            2'd1:    return |b_act_hi[2:1];
            2'd2:    return b_act_hi[2];
            default: return 1'b0;
        endcase
    endfunction

    // Effective data privilege: M-mode with mstatus.MPRV=1 uses mstatus.MPP
    wire [1:0] data_eff_priv  = !pmp_check_en_i ? 2'b11 :
                                ((priv_mode_i == 2'b11) && mstatus_i[17]) ? mstatus_i[12:11] : priv_mode_i;
    // S4-M2: M-mode with all 16 PMP entries OFF (bank_active==0) is architecturally unconditional allow
    wire       pmp_bypass_all = !pmp_check_en_i || ((data_eff_priv == 2'b11) && (pmp_bus_i.bank_active == 4'b0000));

    wire       pmp_fast_1cyc  = (pmp_bus_i.bank_active[3:1] == 3'b000);
    wire [1:0] pmp_cur_op     = pmp_cur_q.is_amo                              ? PMP_OP_AMO   :
                                (pmp_cur_q.is_store && !pmp_cur_q.is_cbo_mgmt) ? PMP_OP_STORE : PMP_OP_LOAD;

    logic pmp_chk_any_ov, pmp_chk_allow;
    logic pmp_chk_last_lt_s, pmp_chk_last_lt_e;
    /* verilator lint_off PINCONNECTEMPTY */
    fursoy_s1_pmp_check #(
        .ALIGNED_SAME_HI (1'b1),
        .TRI_WORD_MODE   (1'b0)
    ) u_pmp_chk (
        .pmp_bus_i       (pmp_bus_i),
        .bank_sel_i      (pmp_bank_q),
        .prev_lt_start_i (pmp_prev_lt_s_q),
        .prev_lt_end_i   (pmp_prev_lt_e_q),
        .prev_lt_w2_i    (1'b0),
        .req_addr_i      (pmp_cur_q.pa),
        .req_len_bytes_i ((pmp_cur_q.is_cbo_zero || pmp_cur_q.is_cbo_mgmt) ? 7'd64 : mem_size_to_len7(pmp_cur_q.size)),
        .req_op_i        (pmp_cur_op),
        .req_priv_i      (data_eff_priv),
        .any_ov_o        (pmp_chk_any_ov),
        .allow_o         (pmp_chk_allow),
        .last_lt_start_o (pmp_chk_last_lt_s),
        .last_lt_end_o   (pmp_chk_last_lt_e),
        .last_lt_w2_o    (),
        .tri_ov_o        (),
        .tri_allow_o     ()
    );

    // S4-M2: Dedicated parallel 1-cycle bank-0 Data PMP checker for AGU1 loads
    // Eliminates AGU0/AGU1 Data PMP serialization stalls on dual-issue memory cycles.
    logic pmp_chk1_allow;
    fursoy_s1_pmp_check #(
        .ALIGNED_SAME_HI (1'b1),
        .TRI_WORD_MODE   (1'b0)
    ) u_pmp_chk1 (
        .pmp_bus_i       (pmp_bus_i),
        .bank_sel_i      (2'd0),
        .prev_lt_start_i (1'b0),
        .prev_lt_end_i   (1'b0),
        .prev_lt_w2_i    (1'b0),
        .req_addr_i      (pmp_cur1_q.pa),
        .req_len_bytes_i (mem_size_to_len7(pmp_cur1_q.size)),
        .req_op_i        (PMP_OP_LOAD),
        .req_priv_i      (data_eff_priv),
        .any_ov_o        (),
        .allow_o         (pmp_chk1_allow),
        .last_lt_start_o (),
        .last_lt_end_o   (),
        .last_lt_w2_o    (),
        .tri_ov_o        (),
        .tri_allow_o     ()
    );
    /* verilator lint_on PINCONNECTEMPTY */

    wire pmp_cur_has_more = pmp_bank_has_more(pmp_bank_q, pmp_bus_i.bank_active[3:1]);
    wire pmp_cur_done     = pmp_cur_q.valid && (pmp_chk_any_ov || !pmp_cur_has_more);

    // Live-entry qualification prevents squashed/recycled slots from getting stale verdicts
    wire pmp_cur_rec_kill = recover_valid_i && !pmp_cur_q.is_vmem &&
                            (pmp_cur_q.from_pend ||
                             (rob_dist(pmp_cur_q.rob_idx, rob_head_i) > recover_dist_head));

    wire pmp_cur_live_lq   = pmp_cur_q.valid && !flush_valid_i && !pmp_cur_rec_kill &&
                             !pmp_cur_q.is_vmem && !pmp_cur_q.is_store &&
                             lq_valid_q[pmp_cur_q.q_idx] &&
                             (lq_rob_idx_q[pmp_cur_q.q_idx] == pmp_cur_q.rob_idx) &&
                             (lq_rob_epoch_q[pmp_cur_q.q_idx] == pmp_cur_q.rob_epoch);
    wire pmp_cur_live_sq   = pmp_cur_q.valid && !flush_valid_i && !pmp_cur_rec_kill &&
                             !pmp_cur_q.is_vmem && pmp_cur_q.is_store &&
                             sq_valid_q[pmp_cur_q.q_idx];
    wire pmp_cur_live_vmem = RVV_EN && pmp_cur_q.valid && pmp_cur_q.is_vmem && vmem_pmp_req_valid_i;
    wire pmp_cur_live      = pmp_cur_live_lq || pmp_cur_live_sq || pmp_cur_live_vmem;
    wire pmp_cur_hold      = pmp_cur_live && !pmp_cur_done;

    wire pmp_cur1_rec_kill = recover_valid_i &&
                             (rob_dist(pmp_cur1_q.rob_idx, rob_head_i) > recover_dist_head);
    wire pmp_cur1_live_lq  = pmp_cur1_q.valid && !flush_valid_i && !pmp_cur1_rec_kill &&
                             lq_valid_q[pmp_cur1_q.q_idx] &&
                             (lq_rob_idx_q[pmp_cur1_q.q_idx] == pmp_cur1_q.rob_idx) &&
                             (lq_rob_epoch_q[pmp_cur1_q.q_idx] == pmp_cur1_q.rob_epoch);

    wire [LQ_DEPTH-1:0] pmp_cur_lq_oh      = (pmp_cur_live_lq && pmp_cur_done) ? dec16(pmp_cur_q.q_idx) : 16'd0;
    wire [LQ_DEPTH-1:0] pmp_cur1_lq_oh     = pmp_cur1_live_lq ? dec16(pmp_cur1_q.q_idx) : 16'd0;
    wire [LQ_DEPTH-1:0] lq_pmp_done_set_oh = pmp_bypass_all ? 16'hFFFF : (pmp_cur_lq_oh | pmp_cur1_lq_oh);
    wire [LQ_DEPTH-1:0] lq_pmp_deny_set_oh = pmp_bypass_all ? 16'd0 :
                                             (((pmp_cur_live_lq && pmp_cur_done && !pmp_chk_allow) ? pmp_cur_lq_oh : 16'd0) |
                                              ((pmp_cur1_live_lq && !pmp_chk1_allow) ? pmp_cur1_lq_oh : 16'd0));

    wire [SQ_DEPTH-1:0] pmp_cur_sq_oh      = (pmp_cur_live_sq && pmp_cur_done) ? dec16(pmp_cur_q.q_idx) : 16'd0;
    wire [SQ_DEPTH-1:0] sq_pmp_done_set_oh = pmp_bypass_all ? 16'hFFFF : pmp_cur_sq_oh;
    wire [SQ_DEPTH-1:0] sq_pmp_deny_set_oh = (pmp_bypass_all || !pmp_cur_live_sq || !pmp_cur_done || pmp_chk_allow) ? 16'd0 : pmp_cur_sq_oh;

    // =========================================================================
    // 5. Decoupled Oldest-2 Load Select & 2 x SQ_DEPTH SLF CAM (Single-Cone)
    // =========================================================================
    // Forward declaration of S4-M3 CBO / Svpbmt NC/IO maintenance controller state
    typedef enum logic [1:0] {
        CBO_IDLE      = 2'd0,
        CBO_LAUNCH    = 2'd1,
        CBO_WAIT_RSP  = 2'd2,
        CBO_MMIO_NOOP = 2'd3
    } cbo_state_t;

    typedef enum logic [1:0] {
        CBO_KIND_MGMT        = 2'd0,
        CBO_KIND_NC_LD       = 2'd1,
        CBO_KIND_NC_ST_FLUSH = 2'd2
    } cbo_kind_t;

    cbo_state_t cbo_state_q;

    // Non-speculative Indivisible AMO Read Trigger at ROB & SQ Head
    wire amo_cand_ready = (amo_state_q == AMO_IDLE) && (cbo_state_q == CBO_IDLE) && !flush_valid_i && !recover_valid_i &&
                          (!SMP_COHERENCE_EN || (!irq_pending_i && (sc_state_q == SC_IDLE))) &&
                          sq_hd_valid && !sq_hd_committed &&
                          !sq_hd_completed && !sq_hd_exc_pend &&
                          sq_hd_is_amo && !sq_hd_is_mmio &&
                          sq_hd_pa_valid && sq_hd_pmp_done && sq_hd_data_valid &&
                          sq_hd_head_match && l1d_quiescent_i;
    wire amo_l1d_override = amo_cand_ready || (amo_state_q != AMO_IDLE) || (cbo_state_q != CBO_IDLE);

    // Suppress new load issue on the single cycle flush_valid_i or recover_valid_i asserts,
    // or while a committed NC/IO store at SQ head is waiting for L1D quiescence to drain (#36).
    wire nc_st_flush_wait = sq_hd_valid && sq_hd_committed && sq_hd_is_nc && sq_hd_drained;
    wire load_issue_en = !amo_l1d_override && !nc_st_flush_wait && !flush_valid_i && !recover_valid_i;

    logic [LQ_DEPTH-1:0] cand0_oh, cand1_oh;
    lq_idx_t             cand_slot0, cand_slot1;
    logic [55:0]         c0_pa, c1_pa;
    mem_size_t           c0_size, c1_size;
    logic                c0_can_l1d, c0_fwd_success, c0_fwd_stall;
    logic [SQ_DEPTH-1:0] c0_youngest_oh;
    /* verilator lint_off UNUSEDSIGNAL */
    sq_idx_t             c0_youngest_idx;
    /* verilator lint_on UNUSEDSIGNAL */
    logic                c1_can_l1d, c1_fwd_success, c1_fwd_stall;
    logic                c0_issue_fire, c1_issue_fire;
    logic [SQ_DEPTH-1:0] c1_youngest_oh;
    /* verilator lint_off UNUSEDSIGNAL */
    sq_idx_t             c1_youngest_idx;
    /* verilator lint_on UNUSEDSIGNAL */

    // Any SQ progress wakes up lq_fwd_blocked_q entries (assigned after dual-completion matrix)
    logic sq_any_wakeup;

    fursoy_s1_slf_cam u_slf_cam (
        .clk_i                   (clk_i),
        .rst_i                   (rst_i),
        .lq_base_ready_n_i       (lq_base_ready_n_vec),
        .sq_any_wakeup_i         (sq_any_wakeup),
        .load_issue_en_i         (load_issue_en),
        .l1d0_req_ready_i        (l1d_load0_req_ready_i),
        .l1d1_req_ready_i        (l1d_load1_req_ready_i),
        .lq_pa_flat_i            (lq_pa_flat),
        .lq_size_flat_i          (lq_size_flat),
        .lq_bmask_flat_i         (lq_bmask_flat),
        .lq_sq_older_mask_flat_i (lq_sq_older_mask_flat),
        .lq_age_col_flat_i       (lq_age_col_flat),

        .sq_live_pa_i            (sq_live_pa_q),
        .sq_pa_word_flat_i       (sq_pa_word_flat),
        .sq_mask_flat_i          (sq_mask_flat),
        .sq_data_valid_i         (sq_data_valid_q),
        .sq_is_sc_i              (sq_is_sc_q),
        .sq_completed_i          (sq_completed_q),
        .sq_sc_success_i         (sq_sc_success_q),
        .sq_age_col_flat_i       (sq_age_col_flat),

        .cand0_oh_o              (cand0_oh),
        .cand_slot0_o            (cand_slot0),
        .c0_pa_o                 (c0_pa),
        .c0_size_o               (c0_size),
        .c0_can_l1d_o            (c0_can_l1d),
        .c0_fwd_success_o        (c0_fwd_success),
        .c0_fwd_stall_o          (c0_fwd_stall),
        .c0_issue_fire_o         (c0_issue_fire),
        .c0_youngest_oh_o        (c0_youngest_oh),
        .c0_youngest_idx_o       (c0_youngest_idx),

        .cand1_oh_o              (cand1_oh),
        .cand_slot1_o            (cand_slot1),
        .c1_pa_o                 (c1_pa),
        .c1_size_o               (c1_size),
        .c1_can_l1d_o            (c1_can_l1d),
        .c1_fwd_success_o        (c1_fwd_success),
        .c1_fwd_stall_o          (c1_fwd_stall),
        .c1_issue_fire_o         (c1_issue_fire),
        .c1_youngest_oh_o        (c1_youngest_oh),
        .c1_youngest_idx_o       (c1_youngest_idx)
    );

    wire [LQ_DEPTH-1:0] lq_issue_fire_oh = (c0_issue_fire ? cand0_oh : 16'd0) |
                                           (c1_issue_fire ? cand1_oh : 16'd0);

    // Local per-LQ speculative flag using pre-registered sq_unres_pa_q (off SLF CAM cone!)
    logic [LQ_DEPTH-1:0] lq_has_unres_vec;
    always_comb begin
        for (int l = 0; l < LQ_DEPTH; l++) begin
            lq_has_unres_vec[l] = |(lq_sq_older_mask_q[l] & sq_unres_pa_q);
        end
    end
    wire c0_is_spec = |(cand0_oh & lq_has_unres_vec);
    wire c1_is_spec = |(cand1_oh & lq_has_unres_vec);

    // Non-SLF candidate metadata mux (in parallel with SLF CAM — zero dependency on SLF result!)
    logic        c0_sign_ext, c1_sign_ext;
    logic        c0_is_flw, c1_is_flw;
    logic        c0_is_fp, c1_is_fp;
    preg_t       c0_pnew, c1_pnew;
    rob_idx_t    c0_rob_idx, c1_rob_idx;
    rob_epoch_t  c0_rob_epoch, c1_rob_epoch;

    always_comb begin
        c0_sign_ext = |(cand0_oh & lq_sign_ext_q);
        c0_is_flw   = |(cand0_oh & lq_is_flw_vec);
        c0_is_fp    = |(cand0_oh & lq_is_fp_q);
        c1_sign_ext = |(cand1_oh & lq_sign_ext_q);
        c1_is_flw   = |(cand1_oh & lq_is_flw_vec);
        c1_is_fp    = |(cand1_oh & lq_is_fp_q);
        c0_pnew = '0; c0_rob_idx = '0; c0_rob_epoch = '0;
        c1_pnew = '0; c1_rob_idx = '0; c1_rob_epoch = '0;
        for (int l = 0; l < LQ_DEPTH; l++) begin
            c0_pnew      = c0_pnew      | ({PRF_IDX_W{cand0_oh[l]}}   & lq_pnew_q[l]);
            c0_rob_idx   = c0_rob_idx   | ({ROB_IDX_W{cand0_oh[l]}}   & lq_rob_idx_q[l]);
            c0_rob_epoch = c0_rob_epoch | ({ROB_EPOCH_W{cand0_oh[l]}} & lq_rob_epoch_q[l]);
            c1_pnew      = c1_pnew      | ({PRF_IDX_W{cand1_oh[l]}}   & lq_pnew_q[l]);
            c1_rob_idx   = c1_rob_idx   | ({ROB_IDX_W{cand1_oh[l]}}   & lq_rob_idx_q[l]);
            c1_rob_epoch = c1_rob_epoch | ({ROB_EPOCH_W{cand1_oh[l]}} & lq_rob_epoch_q[l]);
        end
    end

    // S4-M2: Early M1 load-hit speculative wakeup to IntIQ (pure flop -> oldest-2, off SLF/L1D!)
    assign ld_m1_wake0_valid_o = load_issue_en && (|cand0_oh) && !c0_is_fp && (c0_pnew != preg_t'(0));
    assign ld_m1_wake0_pnew_o  = c0_pnew;
    assign ld_m1_wake1_valid_o = load_issue_en && (|cand1_oh) && !c1_is_fp && (c1_pnew != preg_t'(0)) && (c1_pnew != c0_pnew);
    assign ld_m1_wake1_pnew_o  = c1_pnew;

    // Stage 2 SLF Data Readout & Format (registered 1 cycle after fwd0/1_issue_fire)
    // Suppress commit if the 1-cycle parallel Data PMP check denied the load!
    wire fwd0_pend_commit = fwd0_pend_valid_q && !flush_valid_i &&
                            lq_valid_q[fwd0_pend_lq_idx_q] && !lq_recover_squash[fwd0_pend_lq_idx_q] &&
                            !lq_access_fault_q[fwd0_pend_lq_idx_q];
    wire fwd1_pend_commit = fwd1_pend_valid_q && !flush_valid_i &&
                            lq_valid_q[fwd1_pend_lq_idx_q] && !lq_recover_squash[fwd1_pend_lq_idx_q] &&
                            !lq_access_fault_q[fwd1_pend_lq_idx_q];

    wire [63:0] c0_fwd_data = format_slf_data(sq_fwd0_data, sq_fwd0_va_low, fwd0_pend_pa_low_q, fwd0_pend_size_q, fwd0_pend_sign_ext_q, fwd0_pend_is_flw_q);
    wire [63:0] c1_fwd_data = format_slf_data(sq_fwd1_data, sq_fwd1_va_low, fwd1_pend_pa_low_q, fwd1_pend_size_q, fwd1_pend_sign_ext_q, fwd1_pend_is_flw_q);

    wire fwd0_issue_fire = load_issue_en && c0_fwd_success;
    wire l1d0_issue_fire = load_issue_en && c0_can_l1d && l1d_load0_req_ready_i;

    wire fwd1_issue_fire = load_issue_en && c1_fwd_success;
    wire l1d1_issue_fire = load_issue_en && c1_can_l1d && l1d_load1_req_ready_i;

    assign event_load_fwd_exact_o   = event_load_fwd_exact_q;
    assign event_load_fwd_partial_o = event_load_fwd_partial_q;
    assign event_load_speculative_o = event_load_speculative_q;

    // Speculative Load Issue / Non-Speculative AMO Read Issue to L1D (Port 0 / Lane 0)
    assign l1d_load0_req_valid_o     = amo_cand_ready ? 1'b1 : (load_issue_en && c0_can_l1d);
    assign l1d_load0_req_lq_idx_o    = amo_cand_ready ? 4'd0 : cand_slot0;
    assign l1d_load0_req_pa_o        = amo_cand_ready ? sq_hd_pa : c0_pa;
    assign l1d_load0_req_size_o      = amo_cand_ready ? sq_hd_size : c0_size;
    assign l1d_load0_req_sign_ext_o  = amo_cand_ready ? 1'b1 : c0_sign_ext;
    assign l1d_load0_req_pnew_o      = amo_cand_ready ? sq_hd_pnew : c0_pnew;
    assign l1d_load0_req_rob_idx_o   = amo_cand_ready ? sq_hd_rob_idx : c0_rob_idx;
    assign l1d_load0_req_rob_epoch_o = amo_cand_ready ? sq_hd_rob_epoch : c0_rob_epoch;
    assign l1d_load0_req_is_amo_o    = amo_cand_ready;

    // Speculative Load Issue to L1D (Port 1 / Lane 1)
    assign l1d_load1_req_valid_o     = load_issue_en && c1_can_l1d;
    assign l1d_load1_req_lq_idx_o    = cand_slot1;
    assign l1d_load1_req_pa_o        = c1_pa;
    assign l1d_load1_req_size_o      = c1_size;
    assign l1d_load1_req_sign_ext_o  = c1_sign_ext;
    assign l1d_load1_req_pnew_o      = c1_pnew;
    assign l1d_load1_req_rob_idx_o   = c1_rob_idx;
    assign l1d_load1_req_rob_epoch_o = c1_rob_epoch;

    // =========================================================================
    // 6. Committed Store In-Order Drain & Coherence-Point SC Acquire Channel
    // =========================================================================
    wire sc_head_eligible = SMP_COHERENCE_EN &&
                            sq_hd_valid && !sq_hd_committed &&
                            !sq_hd_completed && !sq_hd_exc_pend &&
                            sq_hd_is_sc && !sq_hd_is_mmio &&
                            sq_hd_pa_valid && sq_hd_pmp_done && sq_hd_data_valid &&
                            sq_hd_head_match;
    wire sc_res_snoop_hit = SMP_COHERENCE_EN && res_valid_q && matches_inv_snoop(res_pa_q[55:6]);
    wire sc_local_res_ok  = res_valid_q && !sc_res_snoop_hit &&
                            (res_pa_q == sq_hd_pa) &&
                            (res_size_q == sq_hd_size);
    wire sc_written_uncommitted = SMP_COHERENCE_EN &&
                                  sq_hd_valid && !sq_hd_committed &&
                                  sq_hd_is_sc && sq_hd_drained;

    wire [63:0] sq_drain_payload = format_store_fast(sq_drain_data, sq_drain_va[2:0], sq_hd_size);

    assign l1d_sc_acquire_valid_o = (sc_state_q == SC_IDLE) && sc_head_eligible && sc_local_res_ok &&
                                    !irq_pending_i && (amo_state_q == AMO_IDLE) && !flush_valid_i && !recover_valid_i;
    assign l1d_sc_acquire_pa_o    = sq_hd_pa;
    assign l1d_sc_acquire_mask_o  = sq_hd_mask;
    assign l1d_sc_acquire_data_o  = sq_drain_payload;
    assign l1d_sc_res_valid_o     = sc_local_res_ok;

    // S4-M2 P0 + Issue #28 Fix: 4-bit saturating store-drain starvation watchdog (resets ONLY
    // when no drain is valid or when L1D actually completes a drain via l1d_store_drain_done_i).
    logic [3:0] sq_drain_starve_cnt_q;
    logic       sq_drain_starve_urgent_q;
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            sq_drain_starve_cnt_q    <= 4'd0;
            sq_drain_starve_urgent_q <= 1'b0;
        end else if (!l1d_store_drain_valid_o || l1d_store_drain_done_i) begin
            sq_drain_starve_cnt_q    <= 4'd0;
            sq_drain_starve_urgent_q <= 1'b0;
        end else begin
            if (sq_drain_starve_cnt_q != 4'hF) begin
                sq_drain_starve_cnt_q <= sq_drain_starve_cnt_q + 4'd1;
            end
            if (sq_drain_starve_cnt_q >= 4'hE) begin
                sq_drain_starve_urgent_q <= 1'b1;
            end
        end
    end

    // S4-M2: Signal L1D when SQ drain is urgent (>=8 entries, SLF-blocked load,
    // starvation watchdog >=15 cyc, or live fence/AMO/SC/cbo.zero)
    logic [4:0] sq_occ_cnt;
    always_comb begin
        sq_occ_cnt = 5'd0;
        for (int s = 0; s < SQ_DEPTH; s++) begin
            sq_occ_cnt = sq_occ_cnt + {4'd0, sq_valid_q[s]};
        end
    end
    assign l1d_store_drain_urgent_o = sq_drain_starve_urgent_q ||
                                      (sq_occ_cnt >= 5'd8) || (|lq_fwd_blocked_q) ||
                                      (sq_hd_valid && (sq_hd_is_cbo_zero || sq_hd_is_nc)) ||
                                      (|(sq_valid_q & (sq_is_fence_q | sq_is_amo_q | sq_is_sc_q | sq_is_cbo_mgmt_q)));

    assign l1d_store_drain_sq_idx_o = sq_drain_head_q;
    assign l1d_store_drain_pa_o     = sq_hd_pa;
    assign l1d_store_drain_mask_o   = sq_hd_mask;
    assign l1d_store_drain_data_o        = sq_drain_payload;
    assign l1d_store_drain_is_cbo_zero_o = sq_hd_is_cbo_zero;

    // =========================================================================
    // 7. In-Order LQ Retirement Matching & Structural Retirement Interlocks
    // =========================================================================
    logic [LQ_DEPTH-1:0] retire0_lq_oh, retire1_lq_oh;
    logic [3:0]          retire0_lq_slot, retire1_lq_slot;
    logic                retire0_lq_found, retire1_lq_found;

    always_comb begin
        logic [LQ_DEPTH-1:0] l0_m, l1_m;
        for (int l = 0; l < LQ_DEPTH; l++) begin
            l0_m[l] = lq_valid_q[l] &&
                      (lq_rob_idx_q[l] == retire_rob_idx_i[0]) &&
                      (lq_rob_epoch_q[l] == retire_epoch_i[0]);
            l1_m[l] = lq_valid_q[l] &&
                      (lq_rob_idx_q[l] == retire_rob_idx_i[1]) &&
                      (lq_rob_epoch_q[l] == retire_epoch_i[1]);
        end
        retire0_lq_oh    = lsb_onehot16(l0_m);
        retire1_lq_oh    = lsb_onehot16(l1_m & ~retire0_lq_oh);
        retire0_lq_found = |retire0_lq_oh;
        retire1_lq_found = |retire1_lq_oh;
        retire0_lq_slot  = oh16_to_idx(retire0_lq_oh);
        retire1_lq_slot  = oh16_to_idx(retire1_lq_oh);
    end

    // ROB-head memory stall telemetry (head0/head1 lookup driven by u_lsu_disambig)
    assign rob_head_is_mem_stall_o =
        (head0_lq_found && (!hd0_completed || (hd0_unres_mask != 16'd0))) ||
        sq_head_uncomp_any;

    // =========================================================================
    // 8. Uncached MMIO Pipeline Controller (§4, PROP_M9_07..PROP_M9_12)
    // =========================================================================
    typedef enum logic [1:0] {
        MMIO_IDLE     = 2'd0,
        MMIO_REQ      = 2'd1,
        MMIO_WAIT_RSP = 2'd2
    } mmio_state_t;

    mmio_state_t mmio_state_q;
    logic        mmio_is_store_q;
    lq_idx_t     mmio_lq_idx_q;
    sq_idx_t     mmio_sq_idx_q;
    rob_idx_t    mmio_rob_idx_q;
    rob_epoch_t  mmio_rob_epoch_q;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0] mmio_addr_q;
    logic [63:0] mmio_va_q;
    logic [2:0]  mmio_size_q;
    uop_subop_t  mmio_subop_q;
    preg_t       mmio_pnew_q;
    logic        mmio_is_fp_q;
    fpreg_t      mmio_prd_fp_q;
    logic [63:0] mmio_wdata_q;
    logic [7:0]  mmio_wstrb_q;
    /* verilator lint_on UNUSEDSIGNAL */

    assign mmio_rsp_ready_o = 1'b1;

    // S4-M3 Zicbom (Guard C) & Svpbmt NC/IO Non-Speculative Controller
    cbo_kind_t   cbo_kind_q;
    logic [1:0]  cbo_op_q;
    logic [55:0] cbo_pa_q;
    lq_idx_t     cbo_lq_idx_q;
    sq_idx_t     cbo_sq_idx_q;
    rob_idx_t    cbo_rob_idx_q;
    rob_epoch_t  cbo_rob_epoch_q;
    mem_size_t   cbo_size_q;
    uop_subop_t  cbo_subop_q;
    preg_t       cbo_pnew_q;
    logic        cbo_is_fp_q;
    fpreg_t      cbo_prd_fp_q;

    wire hd0_is_nc = lq_is_nc_q[head0_lq_idx];

    wire cbo_store_done_uncommitted = sq_hd_valid && !sq_hd_committed &&
                                      sq_hd_is_cbo_mgmt && sq_hd_drained &&
                                      (sq_hd_rob_idx == rob_head_i);
    wire nc_load_done_uncommitted   = head0_lq_found && hd0_is_nc &&
                                      hd0_completed && hd0_wb_done && !hd0_any_fault;
    wire cbo_irq_inhibit            = (cbo_state_q != CBO_IDLE) ||
                                      cbo_store_done_uncommitted ||
                                      nc_load_done_uncommitted;

    wire mmio_store_done_uncommitted = sq_hd_valid && !sq_hd_committed &&
                                       sq_hd_is_mmio && !sq_hd_is_amo && !sq_hd_is_cbo_mgmt && !sq_hd_is_sc &&
                                       sq_hd_drained && (sq_hd_rob_idx == rob_head_i);
    wire mmio_load_done_uncommitted  = head0_lq_found && hd0_is_mmio &&
                                       hd0_completed && hd0_wb_done && !hd0_any_fault;
    wire mmio_irq_inhibit            = (mmio_state_q != MMIO_IDLE) ||
                                       mmio_store_done_uncommitted ||
                                       mmio_load_done_uncommitted;

    assign atomic_irq_inhibit_o = (SMP_COHERENCE_EN &&
                                   ((sc_state_q != SC_IDLE) || sc_written_uncommitted || (amo_state_q != AMO_IDLE))) ||
                                  mmio_irq_inhibit || cbo_irq_inhibit;

    wire mmio_en_global = !flush_valid_i && !recover_valid_i && !irq_pending_i &&
                          (cbo_state_q == CBO_IDLE) &&
                          (!SMP_COHERENCE_EN || ((sc_state_q == SC_IDLE) && (amo_state_q == AMO_IDLE)));

    wire mmio_ld_cand = mmio_en_global && head0_lq_found && hd0_is_mmio && hd0_pa_valid &&
                        (pmp_bypass_all || lq_pmp_done_q[head0_lq_idx]) &&
                        !hd0_completed && !hd0_any_fault &&
                        (hd0_older_mask == 16'd0) && sq_empty_o;

    wire mmio_st_cand = mmio_en_global && sq_hd_valid && !sq_hd_committed &&
                        sq_hd_is_mmio && !sq_hd_is_amo && !sq_hd_is_cbo_mgmt && !sq_hd_is_sc &&
                        sq_hd_pa_valid && sq_hd_pmp_done && sq_hd_data_valid &&
                        !sq_hd_completed && !sq_hd_drained && !sq_hd_exc_pend &&
                        (sq_hd_rob_idx == rob_head_i);

    // S4-M3 Non-Speculative CBO / NC Candidates (mutually exclusive with MMIO)
    wire cbo_en_global    = !flush_valid_i && !recover_valid_i && !irq_pending_i &&
                            (mmio_state_q == MMIO_IDLE) &&
                            (!SMP_COHERENCE_EN || ((sc_state_q == SC_IDLE) && (amo_state_q == AMO_IDLE)));
    wire nc_st_flush_cand = (cbo_state_q == CBO_IDLE) && (mmio_state_q == MMIO_IDLE) &&
                            sq_hd_valid && sq_hd_committed && sq_hd_is_nc && sq_hd_drained && l1d_quiescent_i;
    wire cbo_mgmt_cand    = (cbo_state_q == CBO_IDLE) && cbo_en_global &&
                            sq_hd_valid && !sq_hd_committed && sq_hd_is_cbo_mgmt &&
                            !sq_hd_completed && !sq_hd_drained && !sq_hd_exc_pend &&
                            sq_hd_pa_valid && sq_hd_pmp_done && sq_hd_head_match && l1d_quiescent_i;
    wire nc_ld_cand       = (cbo_state_q == CBO_IDLE) && cbo_en_global &&
                            head0_lq_found && hd0_is_nc && hd0_pa_valid &&
                            (pmp_bypass_all || lq_pmp_done_q[head0_lq_idx]) &&
                            !hd0_completed && !hd0_any_fault &&
                            (hd0_older_mask == 16'd0) && sq_empty_o && l1d_quiescent_i;

    wire cbo_rsp_arrived    = ((cbo_state_q == CBO_WAIT_RSP) && cbo_rsp_valid_i) ||
                              (cbo_state_q == CBO_MMIO_NOOP);
    wire nc_post_flush_done = (cbo_state_q == CBO_WAIT_RSP) && cbo_rsp_valid_i &&
                              (cbo_kind_q == CBO_KIND_NC_ST_FLUSH);
    wire cbo_comp_valid     = cbo_rsp_arrived && !flush_valid_i &&
                              (cbo_kind_q != CBO_KIND_NC_ST_FLUSH);
    wire cbo_comp_is_store  = (cbo_kind_q == CBO_KIND_MGMT);
    wire cbo_comp_is_load   = (cbo_kind_q == CBO_KIND_NC_LD);

    logic [63:0] cbo_formatted_rdata;
    always_comb begin
        logic [63:0] raw_fmt;
        logic sign_ext;
        case (cbo_subop_q)
            MEM_LB, MEM_LH, MEM_LW, MEM_LR_W: sign_ext = 1'b1;
            default:                           sign_ext = 1'b0;
        endcase
        raw_fmt = format_load_fast(cbo_rsp_rdata_i, cbo_pa_q[2:0], cbo_size_q, sign_ext);
        cbo_formatted_rdata = (cbo_subop_q == MEM_FLW) ? {32'hFFFF_FFFF, raw_fmt[31:0]} : raw_fmt;
    end

    wire        mmio_cand_valid     = mmio_st_cand || mmio_ld_cand;
    wire        mmio_cand_is_store  = mmio_st_cand;
    wire lq_idx_t    mmio_cand_lq_idx    = mmio_st_cand ? '0 : head0_lq_idx;
    wire sq_idx_t    mmio_cand_sq_idx    = mmio_st_cand ? sq_drain_head_q : '0;
    wire rob_idx_t   mmio_cand_rob_idx   = mmio_st_cand ? sq_hd_rob_idx   : rob_head_i;
    wire rob_epoch_t mmio_cand_rob_epoch = mmio_st_cand ? sq_hd_rob_epoch : hd0_rob_epoch;
    wire [63:0]      mmio_cand_addr      = mmio_st_cand ? {8'd0, sq_hd_pa} : {8'd0, hd0_pa};
    wire [63:0]      mmio_cand_va        = mmio_st_cand ? sq_drain_va      : lq_mmio_va_mux;
    wire mem_size_t  mmio_cand_size      = mmio_st_cand ? sq_hd_size       : hd0_size;
    wire uop_subop_t mmio_cand_subop     = mmio_st_cand ? sq_hd_sub_op     : hd0_sub_op;
    wire preg_t      mmio_cand_pnew      = mmio_st_cand ? sq_hd_pnew       : hd0_pnew;
    // Issue #12: MMIO stores never write back an FP destination register
    wire             mmio_cand_is_fp     = mmio_st_cand ? 1'b0             : hd0_is_fp;
    wire fpreg_t     mmio_cand_prd_fp    = mmio_st_cand ? '0               : hd0_prd_fp;
    wire [63:0]      mmio_cand_wdata     = mmio_st_cand ? sq_drain_payload : 64'd0;
    wire [7:0]       mmio_cand_wstrb     = mmio_st_cand ? sq_hd_mask       : 8'd0;

    wire mmio_rsp_arrived = ((mmio_state_q == MMIO_WAIT_RSP) ||
                             (mmio_state_q == MMIO_REQ && mmio_req_ready_i)) && mmio_rsp_valid_i;
    wire mmio_entry_live  = !flush_valid_i && (mmio_is_store_q
        ? mmio_sq_live
        : (lq_valid_q[mmio_lq_idx_q] && lq_is_mmio_q[mmio_lq_idx_q] &&
           (lq_rob_idx_q[mmio_lq_idx_q] == mmio_rob_idx_q) &&
           (lq_rob_epoch_q[mmio_lq_idx_q] == mmio_rob_epoch_q)));
    wire mmio_comp_valid  = mmio_rsp_arrived && mmio_entry_live;

    logic [63:0] mmio_formatted_rdata;
    always_comb begin
        if (mmio_is_store_q) begin
            mmio_formatted_rdata = 64'd0;
        end else begin
            logic [63:0] raw_fmt;
            logic sign_ext;
            case (mmio_subop_q)
                MEM_LB, MEM_LH, MEM_LW, MEM_LR_W: sign_ext = 1'b1;
                default:                           sign_ext = 1'b0;
            endcase
            raw_fmt = format_load_fast(mmio_rsp_rdata_i, mmio_addr_q[2:0], mem_size_t'(mmio_size_q[1:0]), sign_ext);
            mmio_formatted_rdata = (mmio_subop_q == MEM_FLW) ? {32'hFFFF_FFFF, raw_fmt[31:0]} : raw_fmt;
        end
    end

    // Retirement Interlocks (exact 6 conditions + S4-M2 same-cycle M2 L1D bypass load retirement)
    always_comb begin
        lsu_retire0_allow_o = 1'b1;
        if (head0_lq_found) begin
            if (!hd0_wb_done && !hd0_completed &&
                !(mmio_comp_valid && !mmio_is_store_q && head0_lq_oh[mmio_lq_idx_q]) &&
                !(cbo_comp_valid  && cbo_comp_is_load && head0_lq_oh[cbo_lq_idx_q]) &&
                !(byp0_elig && head0_lq_oh[l1d_load0_rsp_lq_idx_i]) &&
                !(byp1_elig && head0_lq_oh[l1d_load1_rsp_lq_idx_i])) begin
                lsu_retire0_allow_o = 1'b0;
            end
            if (hd0_unres_mask != 16'd0) begin
                lsu_retire0_allow_o = 1'b0;
            end
            if (m2_valid_q && hd0_unres_mask[m2_sq_idx_q]) begin
                lsu_retire0_allow_o = 1'b0;
            end
            if (m2_trt_valid_q && hd0_unres_mask[m2_trt_sq_idx_q]) begin
                lsu_retire0_allow_o = 1'b0;
            end
            if (m3_viol_valid_q && (m3_viol_rob_idx_q == rob_head_i)) begin
                lsu_retire0_allow_o = 1'b0;
            end
            if (hd0_violated || (SMP_COHERENCE_EN && snoop_chk_valid)) begin
                lsu_retire0_allow_o = 1'b0;
            end
        end
    end

    always_comb begin
        lsu_retire1_allow_o = 1'b1;
        if (mmio_comp_valid || cbo_comp_valid) begin
            lsu_retire1_allow_o = 1'b0;
        end else if (head1_lq_found) begin
            if (!hd1_wb_done && !hd1_completed &&
                !(byp0_elig && (byp0_rob_idx == rob_head_next_i)) &&
                !(byp1_elig && (byp1_rob_idx == rob_head_next_i))) begin
                lsu_retire1_allow_o = 1'b0;
            end
            if (hd1_unres_mask != 16'd0) begin
                lsu_retire1_allow_o = 1'b0;
            end
            if (m2_valid_q && hd1_unres_mask[m2_sq_idx_q]) begin
                lsu_retire1_allow_o = 1'b0;
            end
            if (m2_trt_valid_q && hd1_unres_mask[m2_trt_sq_idx_q]) begin
                lsu_retire1_allow_o = 1'b0;
            end
            if (m3_viol_valid_q && (m3_viol_rob_idx_q == rob_head_next_i)) begin
                lsu_retire1_allow_o = 1'b0;
            end
            if (hd1_violated || (SMP_COHERENCE_EN && snoop_chk_valid)) begin
                lsu_retire1_allow_o = 1'b0;
            end
        end
    end

    // =========================================================================
    // 9. Port 2 & Port 3 Dual Completion Assignment Matrix (Table 5.2 / §5.1)
    //    Includes S3A-M2b [P1-1] Direct M2 L1D Hit -> p2/p3_comp WB Bypass!
    // =========================================================================
    // (Oldest-2 load completion candidates driven by u_lsu_disambig;
    //  oldest ready store completion candidate driven by u_sq_ctrl.)
    wire load0_rsp_normal       = l1d_load0_rsp_valid_i && !l1d_load0_rsp_is_amo_i;
    wire load0_rsp_normal_hit   = load0_rsp_normal && l1d_load0_rsp_hit_i &&
                                  !l1d_load0_rsp_snoop_killed_i && !l1d_load0_rsp_retry_i;
    wire load0_rsp_normal_retry = load0_rsp_normal && (l1d_load0_rsp_retry_i || l1d_load0_rsp_snoop_killed_i);
    wire load1_rsp_normal_hit   = l1d_load1_rsp_valid_i && l1d_load1_rsp_hit_i &&
                                  !l1d_load1_rsp_snoop_killed_i && !l1d_load1_rsp_retry_i;
    wire load1_rsp_normal_retry = l1d_load1_rsp_valid_i && (l1d_load1_rsp_retry_i || l1d_load1_rsp_snoop_killed_i);

    wire [LQ_DEPTH-1:0] l1d0_rsp_oh = dec16(l1d_load0_rsp_lq_idx_i);
    wire [LQ_DEPTH-1:0] l1d1_rsp_oh = dec16(l1d_load1_rsp_lq_idx_i);

    wire [LQ_DEPTH-1:0] lq_byp_ok_vec = lq_valid_q & ~lq_completed_q & ~lq_wb_done_q & ~lq_violated_q &
                                        ~lq_is_lr_q & ~lq_is_mmio_q & ~lq_is_nc_q &
                                        ~lq_align_fault_q & ~lq_page_fault_q & ~lq_access_fault_q &
                                        ~snoop_lq_match & ~snoop_inflight_match &
                                        ~((m2_valid_q || m2_trt_valid_q) ? cam_match : 16'd0);

    // S4-M1a: suppress 0-cycle M2 L1D WB bypass on branch recovery cycle (surviving hits still
    // latch into lq_data_q and complete 1 cycle later), severing rob_head_i -> p3_fp_wb_data_o!
    wire byp0_elig = load0_rsp_normal_hit && !flush_valid_i && !recover_valid_i && (|(l1d0_rsp_oh & lq_byp_ok_vec));
    wire byp1_elig = load1_rsp_normal_hit && !flush_valid_i && !recover_valid_i && (|(l1d1_rsp_oh & lq_byp_ok_vec)) &&
                     !(byp0_elig && (l1d_load1_rsp_lq_idx_i == l1d_load0_rsp_lq_idx_i));

    rob_idx_t   byp0_rob_idx, byp1_rob_idx;
    rob_epoch_t byp0_epoch,   byp1_epoch;
    preg_t      byp0_preg,    byp1_preg;
    logic       byp0_is_fp,   byp1_is_fp;
    fpreg_t     byp0_prd_fp,  byp1_prd_fp;
    logic       byp0_is_flw,  byp1_is_flw;

    always_comb begin
        byp0_rob_idx = '0; byp0_epoch = '0; byp0_preg = '0; byp0_prd_fp = '0;
        byp1_rob_idx = '0; byp1_epoch = '0; byp1_preg = '0; byp1_prd_fp = '0;
        byp0_is_fp   = |(l1d0_rsp_oh & lq_is_fp_q);
        byp1_is_fp   = |(l1d1_rsp_oh & lq_is_fp_q);
        byp0_is_flw  = |(l1d0_rsp_oh & lq_is_flw_vec);
        byp1_is_flw  = |(l1d1_rsp_oh & lq_is_flw_vec);
        for (int l = 0; l < LQ_DEPTH; l++) begin
            byp0_rob_idx = byp0_rob_idx | ({ROB_IDX_W{l1d0_rsp_oh[l]}}   & lq_rob_idx_q[l]);
            byp0_epoch   = byp0_epoch   | ({ROB_EPOCH_W{l1d0_rsp_oh[l]}} & lq_rob_epoch_q[l]);
            byp0_preg    = byp0_preg    | ({PRF_IDX_W{l1d0_rsp_oh[l]}}   & lq_pnew_q[l]);
            byp0_prd_fp  = byp0_prd_fp  | ({FPRF_IDX_W{l1d0_rsp_oh[l]}}  & lq_prd_fp_q[l]);
            byp1_rob_idx = byp1_rob_idx | ({ROB_IDX_W{l1d1_rsp_oh[l]}}   & lq_rob_idx_q[l]);
            byp1_epoch   = byp1_epoch   | ({ROB_EPOCH_W{l1d1_rsp_oh[l]}} & lq_rob_epoch_q[l]);
            byp1_preg    = byp1_preg    | ({PRF_IDX_W{l1d1_rsp_oh[l]}}   & lq_pnew_q[l]);
            byp1_prd_fp  = byp1_prd_fp  | ({FPRF_IDX_W{l1d1_rsp_oh[l]}}  & lq_prd_fp_q[l]);
        end
    end

    wire [63:0] byp0_data = byp0_is_flw ? {32'hFFFF_FFFF, l1d_load0_rsp_data_i[31:0]} : l1d_load0_rsp_data_i;
    wire [63:0] byp1_data = byp1_is_flw ? {32'hFFFF_FFFF, l1d_load1_rsp_data_i[31:0]} : l1d_load1_rsp_data_i;

    logic        p2_comp_valid;
    rob_idx_t    p2_comp_rob_idx;
    rob_epoch_t  p2_comp_epoch;
    preg_t       p2_comp_preg;
    logic        p2_comp_exception;
    logic [4:0]  p2_comp_cause;
    logic [63:0] p2_comp_data;
    lq_idx_t     p2_cleared_lq_idx;
    sq_idx_t     p2_cleared_sq_idx;
    logic        p2_clear_lq, p2_clear_sq;
    logic        p2_comp_is_fp;
    fpreg_t      p2_comp_prd_fp;
    logic        p2_comp_is_lr;
    logic [55:0] p2_comp_pa;
    mem_size_t   p2_comp_size;
    logic        p2_comp_is_sc, p2_comp_is_amo;
    logic        sc_ok;

    logic        p3_comp_valid;
    rob_idx_t    p3_comp_rob_idx;
    rob_epoch_t  p3_comp_epoch;
    preg_t       p3_comp_preg;
    logic        p3_comp_exception;
    logic [4:0]  p3_comp_cause;
    logic [63:0] p3_comp_data;
    lq_idx_t     p3_cleared_lq_idx;
    logic        p3_clear_lq;
    logic        p3_comp_is_fp;
    fpreg_t      p3_comp_prd_fp;
    logic        p3_comp_is_lr;
    logic [55:0] p3_comp_pa;
    mem_size_t   p3_comp_size;

    always_comb begin
        p2_comp_valid     = 1'b0;
        p2_comp_rob_idx   = '0;
        p2_comp_epoch     = '0;
        p2_comp_preg      = preg_t'(0);
        p2_comp_exception = 1'b0;
        p2_comp_cause     = 5'd0;
        p2_comp_data      = 64'd0;
        p2_clear_lq       = 1'b0;
        p2_cleared_lq_idx = '0;
        p2_clear_sq       = 1'b0;
        p2_cleared_sq_idx = '0;
        p2_comp_is_fp     = 1'b0;
        p2_comp_prd_fp    = 6'd0;
        p2_comp_is_lr     = 1'b0;
        p2_comp_pa        = 56'd0;
        p2_comp_size      = MEM_SIZE_BYTE;
        p2_comp_is_sc     = 1'b0;
        p2_comp_is_amo    = 1'b0;
        sc_ok             = 1'b0;

        p3_comp_valid     = 1'b0;
        p3_comp_rob_idx   = '0;
        p3_comp_epoch     = '0;
        p3_comp_preg      = preg_t'(0);
        p3_comp_exception = 1'b0;
        p3_comp_cause     = 5'd0;
        p3_comp_data      = 64'd0;
        p3_clear_lq       = 1'b0;
        p3_cleared_lq_idx = '0;
        p3_comp_is_fp     = 1'b0;
        p3_comp_prd_fp    = 6'd0;
        p3_comp_is_lr     = 1'b0;
        p3_comp_pa        = 56'd0;
        p3_comp_size      = MEM_SIZE_BYTE;

        if (cbo_comp_valid) begin
            p2_comp_valid     = 1'b1;
            p2_comp_rob_idx   = cbo_rob_idx_q;
            p2_comp_epoch     = cbo_rob_epoch_q;
            p2_comp_preg      = cbo_comp_is_store ? preg_t'(0) : cbo_pnew_q;
            p2_comp_exception = 1'b0;
            p2_comp_cause     = 5'd0;
            p2_comp_data      = cbo_comp_is_store ? 64'd0 : cbo_formatted_rdata;
            p2_comp_is_fp     = cbo_comp_is_store ? 1'b0  : cbo_is_fp_q;
            p2_comp_prd_fp    = cbo_comp_is_store ? '0    : cbo_prd_fp_q;
            p2_comp_is_lr     = 1'b0;
            p2_comp_pa        = cbo_pa_q;
            p2_comp_size      = cbo_size_q;
            p2_clear_lq       = cbo_comp_is_load;
            p2_cleared_lq_idx = cbo_lq_idx_q;
            p2_clear_sq       = cbo_comp_is_store;
            p2_cleared_sq_idx = cbo_sq_idx_q;
            sc_ok             = 1'b0;
        end else if (mmio_comp_valid) begin
            p2_comp_valid     = 1'b1;
            p2_comp_rob_idx   = mmio_rob_idx_q;
            p2_comp_epoch     = mmio_rob_epoch_q;
            p2_comp_preg      = mmio_pnew_q;
            p2_comp_exception = mmio_rsp_error_i;
            p2_comp_cause     = mmio_is_store_q ? 5'd7 : 5'd5;
            p2_comp_data      = mmio_rsp_error_i ? mmio_va_q : mmio_formatted_rdata;
            p2_comp_is_fp     = mmio_is_fp_q;
            p2_comp_prd_fp    = mmio_prd_fp_q;
            p2_clear_lq       = !mmio_is_store_q;
            p2_cleared_lq_idx = mmio_lq_idx_q;
            p2_clear_sq       = mmio_is_store_q;
            p2_cleared_sq_idx = mmio_sq_idx_q;
            sc_ok             = 1'b0;
        end else if (has_store && has_l0) begin
            p2_comp_valid     = 1'b1;
            p2_comp_rob_idx   = st_rob_idx;
            p2_comp_epoch     = st_rob_epoch;
            p2_comp_preg      = store_preg;
            p2_comp_exception = store_is_exc;
            p2_comp_cause     = store_exc_cause;
            p2_comp_data      = store_is_exc ? sq_comp_va : store_data;
            p2_clear_sq       = 1'b1;
            p2_cleared_sq_idx = cand_store;
            p2_comp_is_sc     = st_is_sc && !store_is_exc;
            p2_comp_is_amo    = st_is_amo;
            sc_ok             = store_sc_ok;

            p3_comp_valid     = 1'b1;
            p3_comp_rob_idx   = l0_rob_idx;
            p3_comp_epoch     = l0_epoch;
            p3_comp_preg      = l0_preg;
            p3_comp_exception = l0_exc;
            p3_comp_cause     = l0_cause;
            p3_comp_data      = lq_comp0_data_mux;
            p3_comp_is_fp     = l0_is_fp;
            p3_comp_prd_fp    = l0_prd_fp;
            p3_comp_is_lr     = l0_is_lr;
            p3_comp_pa        = l0_pa;
            p3_comp_size      = l0_size;
            p3_clear_lq       = 1'b1;
            p3_cleared_lq_idx = cand_l0;
        end else if (has_store) begin
            p2_comp_valid     = 1'b1;
            p2_comp_rob_idx   = st_rob_idx;
            p2_comp_epoch     = st_rob_epoch;
            p2_comp_preg      = store_preg;
            p2_comp_exception = store_is_exc;
            p2_comp_cause     = store_exc_cause;
            p2_comp_data      = store_is_exc ? sq_comp_va : store_data;
            p2_clear_sq       = 1'b1;
            p2_cleared_sq_idx = cand_store;
            p2_comp_is_sc     = st_is_sc && !store_is_exc;
            p2_comp_is_amo    = st_is_amo;
            sc_ok             = store_sc_ok;

            if (byp0_elig) begin
                p3_comp_valid     = 1'b1;
                p3_comp_rob_idx   = byp0_rob_idx;
                p3_comp_epoch     = byp0_epoch;
                p3_comp_preg      = byp0_preg;
                p3_comp_data      = byp0_data;
                p3_comp_is_fp     = byp0_is_fp;
                p3_comp_prd_fp    = byp0_prd_fp;
                p3_clear_lq       = 1'b1;
                p3_cleared_lq_idx = l1d_load0_rsp_lq_idx_i;
            end else if (byp1_elig) begin
                p3_comp_valid     = 1'b1;
                p3_comp_rob_idx   = byp1_rob_idx;
                p3_comp_epoch     = byp1_epoch;
                p3_comp_preg      = byp1_preg;
                p3_comp_data      = byp1_data;
                p3_comp_is_fp     = byp1_is_fp;
                p3_comp_prd_fp    = byp1_prd_fp;
                p3_clear_lq       = 1'b1;
                p3_cleared_lq_idx = l1d_load1_rsp_lq_idx_i;
            end
        end else if (has_l0 && has_l1) begin
            p2_comp_valid     = 1'b1;
            p2_comp_rob_idx   = l0_rob_idx;
            p2_comp_epoch     = l0_epoch;
            p2_comp_preg      = l0_preg;
            p2_comp_exception = l0_exc;
            p2_comp_cause     = l0_cause;
            p2_comp_data      = lq_comp0_data_mux;
            p2_comp_is_fp     = l0_is_fp;
            p2_comp_prd_fp    = l0_prd_fp;
            p2_comp_is_lr     = l0_is_lr;
            p2_comp_pa        = l0_pa;
            p2_comp_size      = l0_size;
            p2_clear_lq       = 1'b1;
            p2_cleared_lq_idx = cand_l0;

            p3_comp_valid     = 1'b1;
            p3_comp_rob_idx   = l1_rob_idx;
            p3_comp_epoch     = l1_epoch;
            p3_comp_preg      = l1_preg;
            p3_comp_exception = l1_exc;
            p3_comp_cause     = l1_cause;
            p3_comp_data      = lq_comp1_data_mux;
            p3_comp_is_fp     = l1_is_fp;
            p3_comp_prd_fp    = l1_prd_fp;
            p3_comp_is_lr     = l1_is_lr;
            p3_comp_pa        = l1_pa;
            p3_comp_size      = l1_size;
            p3_clear_lq       = 1'b1;
            p3_cleared_lq_idx = cand_l1;
        end else if (has_l0) begin
            p2_comp_valid     = 1'b1;
            p2_comp_rob_idx   = l0_rob_idx;
            p2_comp_epoch     = l0_epoch;
            p2_comp_preg      = l0_preg;
            p2_comp_exception = l0_exc;
            p2_comp_cause     = l0_cause;
            p2_comp_data      = lq_comp0_data_mux;
            p2_comp_is_fp     = l0_is_fp;
            p2_comp_prd_fp    = l0_prd_fp;
            p2_comp_is_lr     = l0_is_lr;
            p2_comp_pa        = l0_pa;
            p2_comp_size      = l0_size;
            p2_clear_lq       = 1'b1;
            p2_cleared_lq_idx = cand_l0;

            if (byp0_elig) begin
                p3_comp_valid     = 1'b1;
                p3_comp_rob_idx   = byp0_rob_idx;
                p3_comp_epoch     = byp0_epoch;
                p3_comp_preg      = byp0_preg;
                p3_comp_data      = byp0_data;
                p3_comp_is_fp     = byp0_is_fp;
                p3_comp_prd_fp    = byp0_prd_fp;
                p3_clear_lq       = 1'b1;
                p3_cleared_lq_idx = l1d_load0_rsp_lq_idx_i;
            end else if (byp1_elig) begin
                p3_comp_valid     = 1'b1;
                p3_comp_rob_idx   = byp1_rob_idx;
                p3_comp_epoch     = byp1_epoch;
                p3_comp_preg      = byp1_preg;
                p3_comp_data      = byp1_data;
                p3_comp_is_fp     = byp1_is_fp;
                p3_comp_prd_fp    = byp1_prd_fp;
                p3_clear_lq       = 1'b1;
                p3_cleared_lq_idx = l1d_load1_rsp_lq_idx_i;
            end
        end else if (byp0_elig) begin
            p2_comp_valid     = 1'b1;
            p2_comp_rob_idx   = byp0_rob_idx;
            p2_comp_epoch     = byp0_epoch;
            p2_comp_preg      = byp0_preg;
            p2_comp_data      = byp0_data;
            p2_comp_is_fp     = byp0_is_fp;
            p2_comp_prd_fp    = byp0_prd_fp;
            p2_clear_lq       = 1'b1;
            p2_cleared_lq_idx = l1d_load0_rsp_lq_idx_i;

            if (byp1_elig) begin
                p3_comp_valid     = 1'b1;
                p3_comp_rob_idx   = byp1_rob_idx;
                p3_comp_epoch     = byp1_epoch;
                p3_comp_preg      = byp1_preg;
                p3_comp_data      = byp1_data;
                p3_comp_is_fp     = byp1_is_fp;
                p3_comp_prd_fp    = byp1_prd_fp;
                p3_clear_lq       = 1'b1;
                p3_cleared_lq_idx = l1d_load1_rsp_lq_idx_i;
            end
        end else if (byp1_elig) begin
            p2_comp_valid     = 1'b1;
            p2_comp_rob_idx   = byp1_rob_idx;
            p2_comp_epoch     = byp1_epoch;
            p2_comp_preg      = byp1_preg;
            p2_comp_data      = byp1_data;
            p2_comp_is_fp     = byp1_is_fp;
            p2_comp_prd_fp    = byp1_prd_fp;
            p2_clear_lq       = 1'b1;
            p2_cleared_lq_idx = l1d_load1_rsp_lq_idx_i;
        end
    end

    assign comp_valid_o        = p2_comp_valid && !flush_valid_i;
    assign comp_rob_idx_o      = p2_comp_rob_idx;
    assign comp_epoch_o        = p2_comp_epoch;
    assign comp_preg_o         = p2_comp_preg;
    assign comp_exception_o    = p2_comp_exception;
    assign comp_cause_o        = p2_comp_cause;
    assign wb_data_o           = p2_comp_data;

    assign p3_comp_valid_o     = p3_comp_valid && !flush_valid_i;
    assign p3_comp_rob_idx_o   = p3_comp_rob_idx;
    assign p3_comp_epoch_o     = p3_comp_epoch;
    assign p3_comp_preg_o      = p3_comp_preg;
    assign p3_comp_exception_o = p3_comp_exception;
    assign p3_comp_cause_o     = p3_comp_cause;
    assign p3_wb_data_o        = p3_comp_data;

    assign comp_is_fp_o        = p2_comp_is_fp;
    assign comp_prd_fp_o       = p2_comp_prd_fp;
    assign p3_comp_is_fp_o     = p3_comp_is_fp;
    assign p3_comp_prd_fp_o    = p3_comp_prd_fp;

    assign p2_fp_wb_valid_o    = p2_comp_valid && !flush_valid_i && p2_comp_is_fp && !p2_comp_exception;
    assign p2_fp_wb_paddr_o    = p2_comp_prd_fp;
    assign p2_fp_wb_data_o     = p2_comp_data;

    assign p3_fp_wb_valid_o    = p3_comp_valid && !flush_valid_i && p3_comp_is_fp && !p3_comp_exception;
    assign p3_fp_wb_paddr_o    = p3_comp_prd_fp;
    assign p3_fp_wb_data_o     = p3_comp_data;

    // S3A-M1b P2-2 Handoff: gate internal FP load-to-store snoop capture with comp_ack
    wire p2_fp_wb_fire = p2_comp_valid && comp_ack_i    && !flush_valid_i && p2_comp_is_fp && !p2_comp_exception;
    wire p3_fp_wb_fire = p3_comp_valid && p3_comp_ack_i && !flush_valid_i && p3_comp_is_fp && !p3_comp_exception;

    // =========================================================================
    // 10. TRT Delivery, MSHR Refill & Stage M2 Dual-CAM Disambiguation
    // =========================================================================
    wire trt_is_squashed = flush_valid_i ||
        (recover_valid_i && (rob_dist(trt_delivery_rob_idx_i, rob_head_i) > recover_dist_head));

    wire trt_lq_match = trt_delivery_valid_i && !trt_delivery_is_store_i && !trt_is_squashed &&
                        lq_valid_q[trt_delivery_q_idx_i] &&
                        lq_wait_trans_q[trt_delivery_q_idx_i] &&
                        (lq_rob_idx_q[trt_delivery_q_idx_i] == trt_delivery_rob_idx_i) &&
                        (lq_rob_epoch_q[trt_delivery_q_idx_i] == trt_delivery_rob_epoch_i);

    wire mshr_refill_squashed = flush_valid_i ||
        (recover_valid_i && (rob_dist(mshr_refill_rob_idx_i, rob_head_i) > recover_dist_head));

    wire mshr_lq_match = mshr_refill_valid_i && (amo_state_q != AMO_WAIT_REFILL) && !mshr_refill_squashed &&
                         lq_valid_q[mshr_refill_lq_idx_i] &&
                         lq_issued_q[mshr_refill_lq_idx_i] &&
                         !lq_completed_q[mshr_refill_lq_idx_i] &&
                         (lq_rob_idx_q[mshr_refill_lq_idx_i] == mshr_refill_rob_idx_i) &&
                         (lq_rob_epoch_q[mshr_refill_lq_idx_i] == mshr_refill_rob_epoch_i);

    // =========================================================================
    // 11. Dedicated Store Queue Control Submodule & AMO Kogge-Stone ALU
    // =========================================================================
    wire sc_drain_mark_head = !flush_valid_i && SMP_COHERENCE_EN &&
                              (((sc_state_q == SC_IDLE) && l1d_sc_acquire_valid_o && l1d_sc_acquire_done_i && l1d_sc_acquire_ok_i) ||
                               ((sc_state_q == SC_WAIT_L1D) && l1d_sc_acquire_done_i && l1d_sc_acquire_ok_i));

    fursoy_s1_sq_ctrl #(
        .SMP_COHERENCE_EN (SMP_COHERENCE_EN)
    ) u_sq_ctrl (
        .clk_i                      (clk_i),
        .rst_i                      (rst_i),
        .flush_valid_i              (flush_valid_i),
        .recover_valid_i            (recover_valid_i),
        .recover_dist_head_i        (recover_dist_head),
        .rob_head_i                 (rob_head_i),

        .rename_ack_i               (rename_ack_i),
        .uop0_valid_i               (uop0_valid_i),
        .uop0_class_i               (uop0_class_i),
        .uop0_subop_i               (uop0_subop_i),
        .uop0_size_i                (uop0_size_i),
        .uop0_pnew_i                (uop0_pnew_i),
        .uop0_prs2_i                (uop0_prs2_i),
        .uop0_prs2_ready_i          (uop0_prs2_ready_i),
        .uop0_rob_idx_i             (uop0_rob_idx_i),
        .uop0_rob_epoch_i           (uop0_rob_epoch_i),
        .uop0_is_fp_i               (uop0_is_fp_i),
        .uop0_prs2_fp_i             (uop0_prs2_fp_i),
        .uop0_prs2_fp_ready_i       (uop0_prs2_fp_ready_i),

        .uop1_valid_i               (uop1_valid_i),
        .uop1_class_i               (uop1_class_i),
        .uop1_subop_i               (uop1_subop_i),
        .uop1_size_i                (uop1_size_i),
        .uop1_pnew_i                (uop1_pnew_i),
        .uop1_prs2_i                (uop1_prs2_i),
        .uop1_prs2_ready_i          (uop1_prs2_ready_i),
        .uop1_rob_idx_i             (uop1_rob_idx_i),
        .uop1_rob_epoch_i           (uop1_rob_epoch_i),
        .uop1_is_fp_i               (uop1_is_fp_i),
        .uop1_prs2_fp_i             (uop1_prs2_fp_i),
        .uop1_prs2_fp_ready_i       (uop1_prs2_fp_ready_i),

        .sq_ready_o                 (sq_ready_o),
        .alloc_sq_slot0_o           (sq_slot0),
        .alloc_sq_slot1_o           (alloc_sq_slot1_o),
        .sq_empty_o                 (sq_empty_o),
        .sq_alloc0_fire_o           (sq_alloc0_fire),
        .sq_alloc1_fire_o           (sq_alloc1_fire),
        .sq_target_slot1_o          (sq_target_slot1),

        .agu_valid_i                (agu_valid_i),
        .agu_is_store_i             (agu_is_store_i),
        .agu_sq_idx_i               (agu_sq_idx_i),
        .agu_byte_mask_i            (agu_byte_mask_i),
        .agu_align_fault_i          (agu_align_fault_i),
        .agu_exc_cause_i            (agu_exc_cause_i),
        .dtlb_hit_i                 (dtlb_hit_i),
        .dtlb_pa_i                  (dtlb_pa_i),
        .dtlb_page_fault_i          (dtlb_page_fault_i),
        .dtlb_access_fault_i        (dtlb_access_fault_i),
        .dtlb_pbmt_i                (dtlb_pbmt_i),
        .agu0_is_dram_i             (agu0_is_dram),
        .agu0_is_cbo_valid_pa_i     (agu0_is_cbo_valid_pa),

        .trt_delivery_valid_i       (trt_delivery_valid_i),
        .trt_delivery_is_store_i    (trt_delivery_is_store_i),
        .trt_is_squashed_i          (trt_is_squashed),
        .trt_delivery_q_idx_i       (trt_delivery_q_idx_i),
        .trt_sq_full_pa_i           (trt_sq_full_pa),
        .trt_delivery_page_fault_i  (trt_delivery_page_fault_i),
        .trt_delivery_access_fault_i(trt_delivery_access_fault_i),
        .trt_delivery_pbmt_i        (trt_delivery_pbmt_i),
        .trt_delivery_rob_idx_i     (trt_delivery_rob_idx_i),
        .trt_delivery_rob_epoch_i   (trt_delivery_rob_epoch_i),
        .trt_sq_is_dram_i           (trt_sq_is_dram),
        .trt_sq_is_cbo_valid_pa_i   (trt_sq_is_cbo_valid_pa),
        .sq_pmp_done_set_i          (sq_pmp_done_set_oh),
        .sq_pmp_deny_set_i          (sq_pmp_deny_set_oh),

        .prf_r5_data_i              (prf_r5_data_i),
        .fprf_r3_data_i             (fprf_r3_data_i),
        .wb0_valid_i                (wb0_valid_i),
        .wb0_comp_ack_i             (wb0_comp_ack_i),
        .wb0_pnew_i                 (wb0_pnew_i),
        .wb0_data_i                 (wb0_data_i),
        .wb1_valid_i                (wb1_valid_i),
        .wb1_comp_ack_i             (wb1_comp_ack_i),
        .wb1_pnew_i                 (wb1_pnew_i),
        .wb1_data_i                 (wb1_data_i),
        .wb2_valid_i                (wb2_valid_i),
        .wb2_comp_ack_i             (wb2_comp_ack_i),
        .wb2_comp_exception_i       (wb2_comp_exception_i),
        .wb2_pnew_i                 (wb2_pnew_i),
        .wb2_data_i                 (wb2_data_i),
        .wb3_valid_i                (wb3_valid_i),
        .wb3_comp_ack_i             (wb3_comp_ack_i),
        .wb3_comp_exception_i       (wb3_comp_exception_i),
        .wb3_pnew_i                 (wb3_pnew_i),
        .wb3_data_i                 (wb3_data_i),
        .wb0_fp_valid_i             (wb0_fp_valid_i),
        .wb0_fp_paddr_i             (wb0_fp_paddr_i),
        .wb0_fp_data_i              (wb0_fp_data_i),
        .p2_fp_wb_fire_i            (p2_fp_snoop_valid_q && !flush_valid_i),
        .p2_comp_prd_fp_i           (p2_fp_snoop_paddr_q),
        .p2_comp_data_i             (p2_fp_snoop_data_q),
        .p3_fp_wb_fire_i            (p3_fp_snoop_valid_q && !flush_valid_i),
        .p3_comp_prd_fp_i           (p3_fp_snoop_paddr_q),
        .p3_comp_data_i             (p3_fp_snoop_data_q),

        .retire_valid_i             (retire_valid_i),
        .retire_rob_idx_i           (retire_rob_idx_i),
        .retire_epoch_i             (retire_epoch_i),

        .l1d_quiescent_i            (l1d_quiescent_i),
        .l1d_store_drain_done_i     (l1d_store_drain_done_i),
        .sc_state_i                 (sc_state_q),
        .sc_acq_ok_i                (sc_acq_ok_q),
        .sc_local_res_ok_i          (sc_local_res_ok),
        .sc_drain_mark_head_i       (sc_drain_mark_head),
        .amo_state_i                (amo_state_q),
        .amo_old_val_i              (amo_old_val_q),
        .res_valid_i                (res_valid_q),
        .res_pa_i                   (res_pa_q),
        .res_size_i                 (res_size_q),
        .p2_comp_fire_sq_i          (!flush_valid_i && p2_comp_valid && comp_ack_i && p2_clear_sq),
        .p2_cleared_sq_idx_i        (p2_cleared_sq_idx),
        .sc_ok_i                    (sc_ok),
        .mmio_comp_store_i          (mmio_comp_valid && mmio_is_store_q),
        .mmio_sq_idx_i              (mmio_sq_idx_q),
        .mmio_rob_idx_i             (mmio_rob_idx_q),
        .mmio_rob_epoch_i           (mmio_rob_epoch_q),
        .cbo_comp_store_i           (cbo_comp_valid && cbo_comp_is_store),
        .cbo_sq_idx_i               (cbo_sq_idx_q),
        .nc_post_flush_done_i       (nc_post_flush_done),

        .sq_snoop_we_o              (sq_snoop_we),
        .sq_snoop_sel_flat_o        (sq_snoop_sel_flat),
        .sq_alloc0_dv_o             (sq_alloc0_dv),
        .sq_alloc0_data_o           (sq_alloc0_data),
        .sq_alloc1_dv_o             (sq_alloc1_dv),
        .sq_alloc1_data_o           (sq_alloc1_data),

        .sq_valid_o                 (sq_valid_q),
        .sq_drained_o               (sq_drained_q),
        .sq_pa_valid_o              (sq_pa_valid_q),
        .sq_pa_word_flat_o          (sq_pa_word_flat),
        .sq_mask_flat_o             (sq_mask_flat),
        .sq_data_valid_o            (sq_data_valid_q),
        .sq_is_sc_o                 (sq_is_sc_q),
        .sq_is_amo_o                (sq_is_amo_q),
        .sq_is_fence_o              (sq_is_fence_q),
        .sq_is_cbo_zero_o           (sq_is_cbo_zero_q),
        .sq_is_cbo_mgmt_o           (sq_is_cbo_mgmt_q),
        .sq_is_nc_o                 (sq_is_nc_q),
        .sq_size_flat_o             (sq_size_flat),
        .sq_completed_o             (sq_completed_q),
        .sq_sc_success_o            (sq_sc_success_q),
        .sq_blocks_spec_o           (sq_blocks_spec_q),
        .sq_unres_pa_o              (sq_unres_pa_q),
        .sq_live_pa_o               (sq_live_pa_q),
        .sq_age_col_flat_o          (sq_age_col_flat),

        .sq_drain_head_o            (sq_drain_head_q),
        .sq_drain_head_oh_o         (sq_drain_head_oh_q),
        .sq_hd_valid_o              (sq_hd_valid),
        .sq_hd_committed_o          (sq_hd_committed),
        .sq_hd_completed_o          (sq_hd_completed),
        .sq_hd_drained_o            (sq_hd_drained),
        .sq_hd_exc_pend_o           (sq_hd_exc_pend),
        .sq_hd_is_sc_o              (sq_hd_is_sc),
        .sq_hd_is_amo_o             (sq_hd_is_amo),
        .sq_hd_is_mmio_o            (sq_hd_is_mmio),
        .sq_hd_is_cbo_zero_o        (sq_hd_is_cbo_zero),
        .sq_hd_is_cbo_mgmt_o        (sq_hd_is_cbo_mgmt),
        .sq_hd_is_nc_o              (sq_hd_is_nc),
        .sq_hd_pa_valid_o           (sq_hd_pa_valid),
        .sq_hd_pmp_done_o           (sq_hd_pmp_done),
        .sq_hd_data_valid_o         (sq_hd_data_valid),
        .sq_hd_head_match_o         (sq_hd_head_match),
        .sq_hd_pa_o                 (sq_hd_pa),
        .sq_hd_mask_o               (sq_hd_mask),
        .sq_hd_size_o               (sq_hd_size),
        .sq_hd_sub_op_o             (sq_hd_sub_op),
        .sq_hd_pnew_o               (sq_hd_pnew),
        .sq_hd_rob_idx_o            (sq_hd_rob_idx),
        .sq_hd_rob_epoch_o          (sq_hd_rob_epoch),
        .l1d_store_drain_valid_o    (l1d_store_drain_valid_o),

        .sq_dealloc_comb_o          (sq_dealloc_comb),
        .lq0_initial_sq_mask_o      (lq0_initial_sq_mask),
        .lq1_initial_sq_mask_o      (lq1_initial_sq_mask),
        .agu_store_resolve_o        (agu_store_resolve),
        .agu_sq_rob_idx_o           (agu_sq_rob_idx),
        .agu_sq_rob_epoch_o         (agu_sq_rob_epoch),
        .trt_sq_match_o             (trt_sq_match),
        .trt_store_resolve_o        (trt_store_resolve),
        .trt_sq_mask_o              (trt_sq_mask),
        .trt_sq_rob_idx_o           (trt_sq_rob_idx),
        .trt_sq_rob_epoch_o         (trt_sq_rob_epoch),
        .mmio_sq_live_o             (mmio_sq_live),
        .sq_head_uncomp_any_o       (sq_head_uncomp_any),
        .store0_retiring_o          (store0_retiring),
        .store1_retiring_o          (store1_retiring),
        .retire0_sq_line_o          (retire0_sq_line),
        .retire1_sq_line_o          (retire1_sq_line),

        .cand_store_oh_o            (cand_store_oh),
        .has_store_o                (has_store),
        .cand_store_o               (cand_store),
        .st_rob_idx_o               (st_rob_idx),
        .st_rob_epoch_o             (st_rob_epoch),
        .store_is_exc_o             (store_is_exc),
        .store_exc_cause_o          (store_exc_cause),
        .st_is_sc_o                 (st_is_sc),
        .st_is_amo_o                (st_is_amo),
        .store_preg_o               (store_preg),
        .store_data_o               (store_data),
        .store_sc_ok_o              (store_sc_ok),
        .agu_store_recover_squash_o (agu_store_recover_squash),
        .dbg_sq_wait_trans_any_o    (dbg_sq_wait_trans_any_o)
    );
    assign alloc_sq_slot0_o = sq_slot0;

    // AMO RMW write enable & Kogge-Stone 64-bit ALU (with kept prefix cut-points -> ~0.55 ns!)
    // Operates purely on registered flops latched on entry to AMO_COMPUTE!
    wire amo_data_we = !flush_valid_i && (amo_state_q == AMO_COMPUTE);
    wire sq_hd_amo_is_cmp = (sq_hd_sub_op == AMO_MIN_W)  || (sq_hd_sub_op == AMO_MAX_W)  ||
                            (sq_hd_sub_op == AMO_MIN_D)  || (sq_hd_sub_op == AMO_MAX_D)  ||
                            (sq_hd_sub_op == AMO_MINU_W) || (sq_hd_sub_op == AMO_MAXU_W) ||
                            (sq_hd_sub_op == AMO_MINU_D) || (sq_hd_sub_op == AMO_MAXU_D);
    wire [63:0] amo_ks_b = amo_is_cmp_q ? ~amo_rs2_val_q : amo_rs2_val_q;
    logic [63:0] amo_ks_sum;

    fursoy_s1_ks_adder #(.WIDTH(64)) u_amo_ks_adder (
        .a_i   (amo_old_val_q),
        .b_i   (amo_ks_b),
        .cin_i (amo_is_cmp_q),
        .sum_o (amo_ks_sum)
    );

    // Exact carry-out reconstruction from sum & operands (2 gates, zero extra adder!)
    wire amo_cout32 = amo_old_val_q[32] ^ amo_ks_b[32] ^ amo_ks_sum[32];
    wire amo_cout64 = (amo_old_val_q[63] & amo_ks_b[63]) | ((amo_old_val_q[63] ^ amo_ks_b[63]) & ~amo_ks_sum[63]);
    wire amo_lt64_u = !amo_cout64;
    wire amo_lt64_s = (amo_old_val_q[63] != amo_rs2_val_q[63]) ? amo_old_val_q[63] : amo_lt64_u;
    wire amo_lt32_u = !amo_cout32;
    wire amo_lt32_s = (amo_old_val_q[31] != amo_rs2_val_q[31]) ? amo_old_val_q[31] : amo_lt32_u;

    wire [63:0] amo_new_val = select_amo_new_val(
        amo_sub_op_q, amo_old_val_q, amo_rs2_val_q,
        amo_ks_sum, amo_lt64_u, amo_lt64_s,
        amo_ks_sum[31:0], amo_lt32_u, amo_lt32_s
    );

    // =========================================================================
    // 12. Dedicated Synthesizable Indexed Payload Submodules (Zero Blackboxes)
    // =========================================================================
    fursoy_s1_lq_payload u_lq_payload (
        .clk_i              (clk_i),

        .agu0_va_we_i       (agu_valid_i && !flush_valid_i && !agu_is_store_i),
        .agu0_va_idx_i      (agu_lq_idx_i),
        .agu0_va_data_i     (agu_va_i),

        .agu1_va_we_i       (agu1_valid_i && !flush_valid_i),
        .agu1_va_idx_i      (agu1_lq_idx_i),
        .agu1_va_data_i     (agu1_va_i),

        .l1d_rsp0_we_i      (load0_rsp_normal_hit && !flush_valid_i),
        .l1d_rsp0_idx_i     (l1d_load0_rsp_lq_idx_i),
        .l1d_rsp0_data_i    (l1d_load0_rsp_data_i),

        .l1d_rsp1_we_i      (load1_rsp_normal_hit && !flush_valid_i),
        .l1d_rsp1_idx_i     (l1d_load1_rsp_lq_idx_i),
        .l1d_rsp1_data_i    (l1d_load1_rsp_data_i),

        .mshr_we_i          (mshr_lq_match),
        .mshr_idx_i         (mshr_refill_lq_idx_i),
        .mshr_data_i        (mshr_refill_data_i),

        .fwd0_we_i          (fwd0_pend_commit),
        .fwd0_idx_i         (fwd0_pend_lq_idx_q),
        .fwd0_data_i        (c0_fwd_data),

        .fwd1_we_i          (fwd1_pend_commit),
        .fwd1_idx_i         (fwd1_pend_lq_idx_q),
        .fwd1_data_i        (c1_fwd_data),

        .mmio_we_i          ((mmio_comp_valid && !mmio_is_store_q) || (cbo_comp_valid && cbo_comp_is_load)),
        .mmio_idx_i         ((cbo_comp_valid && cbo_comp_is_load) ? cbo_lq_idx_q        : mmio_lq_idx_q),
        .mmio_data_i        ((cbo_comp_valid && cbo_comp_is_load) ? cbo_formatted_rdata : mmio_formatted_rdata),

        .lq_is_flw_i        (lq_is_flw_vec),

        .rd_comp0_oh_i      (comp_l0_oh),
        .rd_comp0_is_exc_i  (l0_exc),
        .rd_comp0_data_o    (lq_comp0_data_mux),

        .rd_comp1_oh_i      (comp_l1_oh),
        .rd_comp1_is_exc_i  (l1_exc),
        .rd_comp1_data_o    (lq_comp1_data_mux),

        .rd_mmio_oh_i       (head0_lq_oh),
        .rd_mmio_va_o       (lq_mmio_va_mux),

        .rd_trt_idx_i       (trt_delivery_q_idx_i),
        .rd_trt_va_low_o    (lq_trt_va_low)
    );

    fursoy_s1_sq_payload u_sq_payload (
        .clk_i              (clk_i),

        .snoop_we_i         (sq_snoop_we),
        .snoop_sel_flat_i   (sq_snoop_sel_flat),
        .wb0_data_i         (wb0_data_i),
        .wb1_data_i         (wb1_data_i),
        .wb2_data_i         (wb2_data_i),
        .wb3_data_i         (wb3_data_i),
        .wb0_fp_data_i      (wb0_fp_data_i),
        .p2_fp_data_i       (p2_fp_snoop_data_q),
        .p3_fp_data_i       (p3_fp_snoop_data_q),

        .agu_va_we_i        (agu_valid_i && !flush_valid_i && agu_is_store_i),
        .agu_va_idx_i       (agu_sq_idx_i),
        .agu_va_data_i      (agu_va_i),

        .amo_data_we_i      (amo_data_we),
        .amo_data_idx_i     (amo_sq_idx_q),
        .amo_data_val_i     (amo_new_val),

        .alloc0_data_we_i   (sq_alloc0_fire && sq_alloc0_dv),
        .alloc0_va_zero_i   (sq_alloc0_fire && (uop0_class_i == UOP_FENCE)),
        .alloc0_idx_i       (sq_slot0),
        .alloc0_data_i      (sq_alloc0_data),

        .alloc1_data_we_i   (sq_alloc1_fire && sq_alloc1_dv),
        .alloc1_va_zero_i   (sq_alloc1_fire && (uop1_class_i == UOP_FENCE)),
        .alloc1_idx_i       (sq_target_slot1),
        .alloc1_data_i      (sq_alloc1_data),

        .rd_fwd0_oh_i       (fwd0_pend_sq_oh_q),
        .rd_fwd0_data_o     (sq_fwd0_data),
        .rd_fwd0_va_low_o   (sq_fwd0_va_low),

        .rd_fwd1_oh_i       (fwd1_pend_sq_oh_q),
        .rd_fwd1_data_o     (sq_fwd1_data),
        .rd_fwd1_va_low_o   (sq_fwd1_va_low),

        .rd_drain_oh_i      (sq_drain_head_oh_q),
        .rd_drain_data_o    (sq_drain_data),
        .rd_drain_va_o      (sq_drain_va),

        .rd_comp_oh_i       (cand_store_oh),
        .rd_comp_va_o       (sq_comp_va),

        .rd_trt_idx_i       (trt_delivery_q_idx_i),
        .rd_trt_va_low_o    (sq_trt_va_low)
    );

    // =========================================================================
    // 13. Per-Slot Generate Sequential Updates — LQ & SQ Control/Tag Flops
    // =========================================================================
    // Errata E1: Gate AGU0/AGU1 DTLB misses against same-cycle branch-recovery squash and
    // require trt_alloc_ready_i && !dtlb_miss_alloc_o on p3_retry_fire so zero misses overrun TRT.
    // Reuses pre-computed sq_recover_squash[agu_sq_idx_i] / lq_recover_squash[agu_lq_idx_i]
    // to avoid adding extra rob_head_i fanout.
    wire agu0_recover_squash = agu_is_store_i ? agu_store_recover_squash
                                              : lq_recover_squash[agu_lq_idx_i];
    wire agu1_recover_squash = lq_recover_squash[agu1_lq_idx_i];
    wire agu0_dtlb_miss = agu_valid_i && !flush_valid_i && !agu0_recover_squash && !agu_align_fault_i && !dtlb_hit_i;
    wire agu1_dtlb_miss = agu1_valid_i && !flush_valid_i && !agu1_recover_squash && !agu1_align_fault_i && !dtlb1_hit_i;
    wire p3_retry_fire  = !agu1_valid_i && p3_dtlb_retry_q && !flush_valid_i &&
                          !lq_recover_squash[p3_retry_lq_idx_q] && !agu0_dtlb_miss &&
                          trt_alloc_ready_i && !dtlb_miss_alloc_o;

    // Pre-decoded 16-bit one-hot LQ event vectors (decoded ONCE instead of 16x -> cuts Yosys runtime!)
    wire [LQ_DEPTH-1:0] lq_kill_oh =
        (retire_valid_i[0] ? retire0_lq_oh : 16'd0) |
        (retire_valid_i[1] ? retire1_lq_oh : 16'd0) |
        lq_recover_squash | {LQ_DEPTH{flush_valid_i}};
    wire [LQ_DEPTH-1:0] lq_surviving_valid_mask = lq_valid_q & ~lq_kill_oh;

    wire [LQ_DEPTH-1:0] lq_alloc0_oh    = lq_alloc0_fire ? lq_slot0_oh : 16'd0;
    wire [LQ_DEPTH-1:0] lq_alloc1_oh    = lq_alloc1_fire ? (uop0_v_load ? lq_slot1_oh : lq_slot0_oh) : 16'd0;
    wire [LQ_DEPTH-1:0] lq_alloc_any_oh = lq_alloc0_oh | lq_alloc1_oh;

    wire [LQ_DEPTH-1:0] lq_agu0_oh      = (agu_valid_i && !flush_valid_i && !agu_is_store_i) ? dec16(agu_lq_idx_i) : 16'd0;
    wire [LQ_DEPTH-1:0] lq_agu1_oh      = (agu1_valid_i && !flush_valid_i)                   ? dec16(agu1_lq_idx_i) : 16'd0;
    wire [LQ_DEPTH-1:0] lq_p3_retry_oh  = p3_retry_fire                                      ? dec16(p3_retry_lq_idx_q) : 16'd0;
    wire [LQ_DEPTH-1:0] lq_trt_oh       = (!trt_sq_match && trt_lq_match)                    ? dec16(trt_delivery_q_idx_i) : 16'd0;
    wire [LQ_DEPTH-1:0] lq_mmio_comp_oh = ((mmio_comp_valid && !mmio_is_store_q) ? dec16(mmio_lq_idx_q) : 16'd0) |
                                          ((cbo_comp_valid  && cbo_comp_is_load) ? dec16(cbo_lq_idx_q)  : 16'd0);

    wire [LQ_DEPTH-1:0] lq_rsp_comp_oh =
        ((load0_rsp_normal_hit && !flush_valid_i) ? l1d0_rsp_oh : 16'd0) |
        ((load1_rsp_normal_hit && !flush_valid_i) ? l1d1_rsp_oh : 16'd0) |
        (mshr_lq_match    ? dec16(mshr_refill_lq_idx_i) : 16'd0) |
        (fwd0_pend_commit ? dec16(fwd0_pend_lq_idx_q)   : 16'd0) |
        (fwd1_pend_commit ? dec16(fwd1_pend_lq_idx_q)   : 16'd0);

    wire [LQ_DEPTH-1:0] lq_l1d_issue_oh   = (l1d0_issue_fire ? cand0_oh : 16'd0) |
                                            (l1d1_issue_fire ? cand1_oh : 16'd0);
    wire [LQ_DEPTH-1:0] lq_l1d_rsp_clr_oh = ((load0_rsp_normal && !flush_valid_i)      ? l1d0_rsp_oh : 16'd0) |
                                            ((l1d_load1_rsp_valid_i && !flush_valid_i) ? l1d1_rsp_oh : 16'd0);
    wire [LQ_DEPTH-1:0] lq_l1d_retry_oh   = ((load0_rsp_normal_retry && !flush_valid_i) ? l1d0_rsp_oh : 16'd0) |
                                            ((load1_rsp_normal_retry && !flush_valid_i) ? l1d1_rsp_oh : 16'd0);

    wire [LQ_DEPTH-1:0] lq_wb_done_oh =
        (!flush_valid_i && p2_comp_valid && comp_ack_i && p2_clear_lq    ? dec16(p2_cleared_lq_idx) : 16'd0) |
        (!flush_valid_i && p3_comp_valid && p3_comp_ack_i && p3_clear_lq ? dec16(p3_cleared_lq_idx) : 16'd0);

    wire [LQ_DEPTH-1:0] lq_viol_set_oh = flush_valid_i ? 16'd0 : (
        ((m2_agu_active || m2_trt_active) ? (cam_match & ~lq_recover_squash) : 16'd0) |
        (snoop_chk_valid                  ? snoop_lq_match : 16'd0) |
        snoop_inflight_match
    );

    assign sq_any_wakeup = (|sq_dealloc_comb) || (|sq_snoop_we) ||
                           agu_store_resolve || trt_store_resolve ||
                           sq_comp_wakeup_q ||
                           flush_valid_i || recover_valid_i;

    // Mask of SQ slots that should be cleared from LQ sq_older_mask / sq_unres_mask
    wire [SQ_DEPTH-1:0] sq_clear_from_lq_mask = sq_dealloc_comb | (~sq_valid_q) | sq_drained_q;
    wire [SQ_DEPTH-1:0] m2_sq_oh              = dec16(m2_sq_idx_q);
    wire [SQ_DEPTH-1:0] m2_trt_sq_oh          = dec16(m2_trt_sq_idx_q);
    wire [SQ_DEPTH-1:0] m2_unres_clear_mask   = (m2_agu_active ? m2_sq_oh : 16'd0) |
                                                (m2_trt_active ? m2_trt_sq_oh : 16'd0);

    wire [LQ_DEPTH-1:0] lq_fwd_fire_oh   = (fwd0_issue_fire  ? cand0_oh : 16'd0) |
                                           (fwd1_issue_fire  ? cand1_oh : 16'd0);
    wire [LQ_DEPTH-1:0] lq_fwd_stall_oh  = ((load_issue_en && c0_fwd_stall) ? cand0_oh : 16'd0) |
                                           ((load_issue_en && c1_fwd_stall) ? cand1_oh : 16'd0);

    wire sc_backoff_ok_next   = !SMP_COHERENCE_EN || (sc_backoff_cnt_q <= 4'd1);

    // Next-cycle Data PMP pipeline routing (Checker 0: AGU0+SQ+pend+vmem; Checker 1: dedicated AGU1 load)
    wire agu0_need_pmp = !pmp_bypass_all && agu_valid_i && !flush_valid_i &&
                         !agu_align_fault_i && dtlb_hit_i && !dtlb_page_fault_i && !dtlb_access_fault_i &&
                         !(agu_is_store_i && sq_is_fence_q[agu_sq_idx_i]) &&
                         !(agu_is_store_i && (sq_is_amo_q[agu_sq_idx_i] || sq_is_cbo_zero_q[agu_sq_idx_i] || sq_is_sc_q[agu_sq_idx_i]) && !agu0_is_dram) &&
                         !(agu_is_store_i && sq_is_cbo_mgmt_q[agu_sq_idx_i] && !agu0_is_cbo_valid_pa) &&
                         !agu0_recover_squash;
    wire agu0_ld_need  = agu0_need_pmp && !agu_is_store_i && !(lq_is_lr_q[agu_lq_idx_i] && !agu0_is_dram);
    wire agu0_st_need  = agu0_need_pmp &&  agu_is_store_i;
    wire agu1_ld_need  = !pmp_bypass_all && agu1_valid_i && !flush_valid_i &&
                         !agu1_align_fault_i && dtlb1_hit_i && !dtlb1_page_fault_i && !dtlb1_access_fault_i &&
                         !(lq_is_lr_q[agu1_lq_idx_i] && !agu1_is_dram) &&
                         !lq_recover_squash[agu1_lq_idx_i];
    wire trt_sq_need_pmp = !pmp_bypass_all && trt_sq_match && !sq_is_fence_q[trt_delivery_q_idx_i] &&
                           !trt_delivery_page_fault_i && !trt_delivery_access_fault_i &&
                           !((sq_is_amo_q[trt_delivery_q_idx_i] || sq_is_cbo_zero_q[trt_delivery_q_idx_i] || sq_is_sc_q[trt_delivery_q_idx_i]) && !trt_sq_is_dram) &&
                           !(sq_is_cbo_mgmt_q[trt_delivery_q_idx_i] && !trt_sq_is_cbo_valid_pa);
    wire trt_lq_need_pmp = !pmp_bypass_all && !trt_sq_match && trt_lq_match &&
                           !trt_delivery_page_fault_i && !trt_delivery_access_fault_i &&
                           !(lq_is_lr_q[trt_delivery_q_idx_i] && !trt_lq_is_dram);

    // 1-cycle fast-path direct launch (parallel with L1D M1 / SLF Stage 1 when bank_active[3:1]==0!)
    // S4-M2: AGU0 (ld or st) uses Checker 0; AGU1 (ld) uses dedicated Checker 1 with zero contention!
    wire pmp_can_direct = pmp_fast_1cyc && !pmp_cur_hold;
    wire agu0_ld_direct = agu0_ld_need && pmp_can_direct;
    wire agu0_st_direct = agu0_st_need && pmp_can_direct;
    wire agu1_ld_direct = agu1_ld_need && pmp_fast_1cyc;

    // Any load not granted the 1-cycle fast path is deferred until u_pmp_chk completes it
    wire [LQ_DEPTH-1:0] lq_pmp_defer_set_oh =
        ((agu0_ld_need && !agu0_ld_direct) ? dec16(agu_lq_idx_i)         : 16'd0) |
        ((agu1_ld_need && !agu1_ld_direct) ? dec16(agu1_lq_idx_i)        : 16'd0) |
        (trt_lq_need_pmp                   ? dec16(trt_delivery_q_idx_i) : 16'd0);

    // Pending SQ entries waiting for shared u_pmp_chk
    wire [SQ_DEPTH-1:0] sq_pmp_pend_set_oh =
        ((agu0_st_need && !agu0_st_direct) ? dec16(agu_sq_idx_i)         : 16'd0) |
        (trt_sq_need_pmp                   ? dec16(trt_delivery_q_idx_i) : 16'd0);

    // Background picker for deferred LQ / pending SQ / VMEM entries (only consumed when !pmp_cur_hold).
    // When !pmp_cur_hold, any live pmp_cur_q entry is guaranteed done, so masking by pmp_cur_q.q_idx
    // (pure flop) is boolean-identical to ~lq_pmp_done_set_oh / ~sq_pmp_done_set_oh while removing
    // the entire u_pmp_chk cone from lsb_onehot16 -> pmp_cur_q.pa!
    wire [LQ_DEPTH-1:0] pmp_cur_lq_mask  = pmp_bypass_all ? 16'hFFFF :
                                           (pmp_cur_live_lq ? dec16(pmp_cur_q.q_idx) : 16'd0);
    wire [SQ_DEPTH-1:0] pmp_cur_sq_mask  = pmp_bypass_all ? 16'hFFFF :
                                           (pmp_cur_live_sq ? dec16(pmp_cur_q.q_idx) : 16'd0);

    wire [LQ_DEPTH-1:0] lq_pend_cand_vec = lq_valid_q & lq_pmp_defer_q & ~lq_pmp_done_q &
                                           ~pmp_cur_lq_mask & ~lq_kill_oh & ~lq_recover_squash;
    wire [LQ_DEPTH-1:0] lq_pend_pick_oh  = lsb_onehot16(lq_pend_cand_vec);
    wire                lq_pend_has      = |lq_pend_cand_vec;
    wire [3:0]          lq_pend_idx      = oh16_to_idx(lq_pend_pick_oh);

    wire [SQ_DEPTH-1:0] sq_pend_cand_vec = sq_valid_q & sq_pmp_pend_q & ~pmp_cur_sq_mask & ~sq_dealloc_comb;
    wire [SQ_DEPTH-1:0] sq_pend_pick_oh  = lsb_onehot16(sq_pend_cand_vec);
    wire                sq_pend_has      = |sq_pend_cand_vec;
    wire [3:0]          sq_pend_idx      = oh16_to_idx(sq_pend_pick_oh);

    logic [52:0] sq_pend_pa_w;
    logic [3:0]  sq_pend_mask_lo;
    logic [1:0]  sq_pend_sz_raw;
    always_comb begin
        sq_pend_pa_w    = 53'd0;
        sq_pend_mask_lo = 4'd0;
        sq_pend_sz_raw  = 2'd0;
        for (int i = 0; i < SQ_DEPTH; i++) begin
            if (sq_pend_pick_oh[i]) begin
                sq_pend_pa_w    |= sq_pa_word_flat[i*53 +: 53];
                sq_pend_mask_lo |= sq_mask_flat[i*8 +: 4];
                sq_pend_sz_raw  |= sq_size_flat[i*2 +: 2];
            end
        end
    end
    wire [55:0]     sq_pend_pa56 = {sq_pend_pa_w, ~(|sq_pend_mask_lo), 2'b00};
    wire mem_size_t sq_pend_sz   = mem_size_t'(sq_pend_sz_raw);

    genvar l;
    generate
        for (l = 0; l < LQ_DEPTH; l++) begin : gen_lq_ctrl
            wire [SQ_DEPTH-1:0] l_unres_now = lq_sq_older_mask_q[l] & sq_unres_pa_q;

            // Un-reset 56-bit PA array (strictly qualified by synchronously-reset lq_pa_valid_q[l])
            always_ff @(posedge clk_i) begin
                if (lq_trt_oh[l]) begin
                    lq_pa_q[l] <= trt_lq_full_pa;
                end else if (lq_agu1_oh[l] && !agu1_align_fault_i && dtlb1_hit_i) begin
                    lq_pa_q[l] <= dtlb1_pa_i;
                end else if (lq_agu0_oh[l] && !agu_align_fault_i && dtlb_hit_i) begin
                    lq_pa_q[l] <= dtlb_pa_i;
                end
            end

            // Un-reset allocation-only static LQ metadata (strictly qualified by synchronously-reset lq_valid_q[l])
            always_ff @(posedge clk_i) begin
                if (lq_alloc1_oh[l]) begin
                    lq_sub_op_q[l]      <= uop1_subop_i;
                    lq_size_q[l]        <= uop1_size_i;
                    lq_sign_ext_q[l]    <= uop1_sign_ext_i;
                    lq_pnew_q[l]        <= uop1_pnew_i;
                    lq_rob_idx_q[l]     <= uop1_rob_idx_i;
                    lq_rob_epoch_q[l]   <= uop1_rob_epoch_i;
                    lq_replay_safe_q[l] <= uop1_replay_safe_i;
                    lq_is_lr_q[l]       <= (uop1_subop_i == MEM_LR_W) || (uop1_subop_i == MEM_LR_D);
                    lq_is_fp_q[l]       <= uop1_is_fp_i;
                    lq_prd_fp_q[l]      <= uop1_prd_fp_i;
                end else if (lq_alloc0_oh[l]) begin
                    lq_sub_op_q[l]      <= uop0_subop_i;
                    lq_size_q[l]        <= uop0_size_i;
                    lq_sign_ext_q[l]    <= uop0_sign_ext_i;
                    lq_pnew_q[l]        <= uop0_pnew_i;
                    lq_rob_idx_q[l]     <= uop0_rob_idx_i;
                    lq_rob_epoch_q[l]   <= uop0_rob_epoch_i;
                    lq_replay_safe_q[l] <= uop0_replay_safe_i;
                    lq_is_lr_q[l]       <= (uop0_subop_i == MEM_LR_W) || (uop0_subop_i == MEM_LR_D);
                    lq_is_fp_q[l]       <= uop0_is_fp_i;
                    lq_prd_fp_q[l]      <= uop0_prd_fp_i;
                end
            end

            // Dedicated minimal-mux sequential blocks for wide 16-bit LQ masks
            always_ff @(posedge clk_i) begin
                if (rst_i || flush_valid_i) begin
                    lq_age_col_q[l] <= 16'd0;
                end else if (lq_alloc1_oh[l]) begin
                    lq_age_col_q[l] <= lq_surviving_valid_mask | (lq_alloc0_fire ? lq_slot0_oh : 16'd0);
                end else if (lq_alloc0_oh[l]) begin
                    lq_age_col_q[l] <= lq_surviving_valid_mask;
                end else begin
                    lq_age_col_q[l] <= lq_age_col_q[l] & lq_surviving_valid_mask;
                end
            end

            always_ff @(posedge clk_i) begin
                if (rst_i) begin
                    lq_sq_older_mask_q[l] <= 16'd0;
                end else if (lq_alloc1_oh[l]) begin
                    lq_sq_older_mask_q[l] <= lq1_initial_sq_mask;
                end else if (lq_alloc0_oh[l]) begin
                    lq_sq_older_mask_q[l] <= lq0_initial_sq_mask;
                end else if (lq_valid_q[l]) begin
                    lq_sq_older_mask_q[l] <= lq_sq_older_mask_q[l] & ~sq_clear_from_lq_mask;
                end
            end

            // Continuously track l_unres_now while !lq_issued_q[l], then freeze & clear after issue!
            // Completely removes u_slf_cam (lq_issue_fire_oh) from all 256 lq_sq_unres_mask_q flops!
            wire [SQ_DEPTH-1:0] l_unres_clrmask = sq_clear_from_lq_mask | (flush_valid_i ? 16'd0 : m2_unres_clear_mask);
            always_ff @(posedge clk_i) begin
                if (rst_i || lq_alloc_any_oh[l]) begin
                    lq_sq_unres_mask_q[l] <= 16'd0;
                end else if (lq_valid_q[l]) begin
                    lq_sq_unres_mask_q[l] <= (lq_issued_q[l] ? lq_sq_unres_mask_q[l] : l_unres_now) & ~l_unres_clrmask;
                end
            end

            // Flat bitwise next-state expressions (zero duplicate PROC_MUX trees!)
            wire l_agu0_hit = lq_agu0_oh[l] && !agu_align_fault_i  && dtlb_hit_i;
            wire l_agu1_hit = lq_agu1_oh[l] && !agu1_align_fault_i && dtlb1_hit_i;
            wire l_v_n      = lq_alloc_any_oh[l] || lq_surviving_valid_mask[l];
            wire l_pv_n     = !lq_alloc_any_oh[l] &&
                              (lq_pa_valid_q[l] || lq_trt_oh[l] ||
                               (lq_agu0_oh[l] && (agu_align_fault_i  || dtlb_hit_i)) ||
                               (lq_agu1_oh[l] && (agu1_align_fault_i || dtlb1_hit_i)));
            wire l_wt_n     = !lq_alloc_any_oh[l] && !lq_trt_oh[l] &&
                              (lq_wait_trans_q[l] ||
                               (lq_agu0_oh[l] && !agu_align_fault_i  && !dtlb_hit_i) ||
                               (lq_agu1_oh[l] && !agu1_align_fault_i && !dtlb1_hit_i && !agu0_dtlb_miss) ||
                               lq_p3_retry_oh[l]);
            wire l_cp_n     = lq_mmio_comp_oh[l] || (!lq_alloc_any_oh[l] && (lq_completed_q[l] || lq_rsp_comp_oh[l]));
            wire l_af_n     = lq_alloc_any_oh[l] ? 1'b0 :
                              (lq_agu1_oh[l] ? agu1_align_fault_i :
                               (lq_agu0_oh[l] ? agu_align_fault_i : lq_align_fault_q[l]));
            wire l_pf_n     = lq_alloc_any_oh[l] ? 1'b0 :
                              (lq_trt_oh[l]  ? trt_delivery_page_fault_i :
                               (l_agu1_hit   ? dtlb1_page_fault_i :
                                (l_agu0_hit  ? dtlb_page_fault_i : lq_page_fault_q[l])));
            wire l_ac_n     = lq_alloc_any_oh[l] ? 1'b0 :
                              (lq_pmp_deny_set_oh[l] ? 1'b1 :
                               (lq_trt_oh[l]  ? (trt_delivery_access_fault_i || (lq_is_lr_q[l] && !trt_lq_is_dram)) :
                                (l_agu1_hit   ? (dtlb1_access_fault_i        || (lq_is_lr_q[l] && !agu1_is_dram))   :
                                 (l_agu0_hit  ? (dtlb_access_fault_i         || (lq_is_lr_q[l] && !agu0_is_dram))   : lq_access_fault_q[l]))));
            wire l_pmp_dn_n = !lq_alloc_any_oh[l] && (lq_pmp_done_q[l] || lq_pmp_done_set_oh[l]);
            wire l_pmp_df_n = !lq_alloc_any_oh[l] && !lq_pmp_done_set_oh[l] && (lq_pmp_defer_set_oh[l] || lq_pmp_defer_q[l]);
            wire l_mm_n     = lq_alloc_any_oh[l] ? 1'b0 :
                              (lq_trt_oh[l]  ? !trt_lq_is_dram :
                               (l_agu1_hit   ? !agu1_is_dram :
                                (l_agu0_hit  ? !agu0_is_dram : lq_is_mmio_q[l])));
            wire l_nc_n     = (lq_alloc_any_oh[l] || lq_is_lr_q[l]) ? 1'b0 :
                              (lq_trt_oh[l]  ? (trt_lq_is_dram && (trt_delivery_pbmt_i != 2'b00)) :
                               (l_agu1_hit   ? (agu1_is_dram   && (dtlb1_pbmt_i        != 2'b00)) :
                                (l_agu0_hit  ? (agu0_is_dram   && (dtlb_pbmt_i         != 2'b00)) : lq_is_nc_q[l])));
            wire l_rob_head_eq = (lq_rob_idx_q[l] == rob_head_i);
            wire l_lr_hd_n     = !lq_alloc_any_oh[l] && lq_surviving_valid_mask[l] && lq_is_lr_q[l] && l_rob_head_eq;
            wire l_fnc_n       = lq_alloc_any_oh[l] ||
                                 (|(lq_sq_older_mask_q[l] & (sq_blocks_spec_q | (sq_is_nc_q & {SQ_DEPTH{lq_is_lr_q[l]}}))));
            wire l_unr_n       = lq_alloc_any_oh[l] || (|(lq_sq_older_mask_q[l] & sq_unres_pa_q));
            wire l_can_spec_n  = !l_mm_n && !l_nc_n && !lq_is_lr_q[l] && !lq_replay_safe_q[l] && !l_pf_n && !l_ac_n && !l_af_n;
            // Pre-SLF base readiness (zero SLF dependency -> feeds u_slf_cam.lq_pre_ready_q!)
            // On alloc l_pv_n == 0 so lq_base_ready_n_vec[l] == 0.
            // Faulting loads (!l_pf_n && !l_ac_n) and buffered TRT loads (!l_pmp_df_n) never issue to L1D/SLF;
            // non-speculative LR waits for l_pmp_dn_n so a PMP-denied LR never sets a reservation.
            assign lq_base_ready_n_vec[l] = !lq_kill_oh[l] && lq_valid_q[l] && l_pv_n && !l_cp_n && !(lq_issued_q[l] && !lq_l1d_retry_oh[l]) &&
                                            !l_af_n && !l_pf_n && !l_ac_n && !l_mm_n && !l_nc_n && !l_pmp_df_n &&
                                            (sq_any_wakeup || !lq_fwd_blocked_q[l]) &&
                                            (!lq_is_lr_q[l] || (l_rob_head_eq && sc_backoff_ok_next && (pmp_bypass_all || l_pmp_dn_n))) &&
                                            !l_fnc_n && (l_can_spec_n || !l_unr_n);

            always_ff @(posedge clk_i) begin
                if (rst_i) begin
                    lq_valid_q[l]           <= 1'b0;
                    lq_pa_valid_q[l]        <= 1'b0;
                    lq_wait_trans_q[l]      <= 1'b0;
                    lq_is_spec_q[l]         <= 1'b0;
                    lq_violated_q[l]        <= 1'b0;
                    lq_wb_done_q[l]         <= 1'b0;
                    lq_is_mmio_q[l]         <= 1'b0;
                    lq_is_nc_q[l]           <= 1'b0;
                    lq_align_fault_q[l]     <= 1'b0;
                    lq_page_fault_q[l]      <= 1'b0;
                    lq_access_fault_q[l]    <= 1'b0;
                    lq_pmp_done_q[l]        <= 1'b0;
                    lq_pmp_defer_q[l]       <= 1'b0;
                    lq_issued_q[l]          <= 1'b0;
                    lq_in_l1d_m2_q[l]       <= 1'b0;
                    lq_forwarded_q[l]       <= 1'b0;
                    lq_completed_q[l]       <= 1'b0;
                    lq_fwd_blocked_q[l]     <= 1'b0;
                    lq_lr_head_ready_q[l]   <= 1'b0;
                    lq_has_older_fence_q[l] <= 1'b0;
                    lq_has_unres_pa_q[l]    <= 1'b0;
                end else begin
                    lq_valid_q[l]           <= l_v_n;
                    lq_pa_valid_q[l]        <= l_pv_n;
                    lq_wait_trans_q[l]      <= l_wt_n;
                    lq_completed_q[l]       <= l_cp_n;
                    lq_align_fault_q[l]     <= l_af_n;
                    lq_page_fault_q[l]      <= l_pf_n;
                    lq_access_fault_q[l]    <= l_ac_n;
                    lq_pmp_done_q[l]        <= l_pmp_dn_n;
                    lq_pmp_defer_q[l]       <= l_pmp_df_n;
                    lq_is_mmio_q[l]         <= l_mm_n;
                    lq_is_nc_q[l]           <= l_nc_n;
                    lq_lr_head_ready_q[l]   <= l_lr_hd_n;
                    lq_has_older_fence_q[l] <= l_fnc_n;
                    lq_has_unres_pa_q[l]    <= l_unr_n;
                    lq_wb_done_q[l]         <= lq_mmio_comp_oh[l] || (!lq_alloc_any_oh[l] && (lq_wb_done_q[l] || lq_wb_done_oh[l]));
                    lq_violated_q[l]        <= lq_viol_set_oh[l]  || (!lq_alloc_any_oh[l] && lq_violated_q[l]);
                    lq_issued_q[l]          <= !lq_alloc_any_oh[l] && !lq_l1d_retry_oh[l] && (lq_issued_q[l] || lq_issue_fire_oh[l]);
                    lq_in_l1d_m2_q[l]       <= !lq_alloc_any_oh[l] && !lq_kill_oh[l] && !lq_pmp_deny_set_oh[l] &&
                                               (lq_l1d_issue_oh[l] || (lq_in_l1d_m2_q[l] && !lq_l1d_rsp_clr_oh[l]));
                    lq_forwarded_q[l]       <= !lq_alloc_any_oh[l] && (lq_forwarded_q[l] || lq_fwd_fire_oh[l]);
                    lq_is_spec_q[l]         <= lq_alloc_any_oh[l] ? 1'b0 : (lq_issued_q[l] ? lq_is_spec_q[l] : (|l_unres_now));
                    lq_fwd_blocked_q[l]     <= (lq_alloc_any_oh[l] || sq_any_wakeup) ? 1'b0 : (lq_fwd_blocked_q[l] || lq_fwd_stall_oh[l]);
                end
            end
        end
    endgenerate

    // Un-reset 128-bit FP snoop data payload registers (strictly qualified by p2/p3_fp_snoop_valid_q)
    always_ff @(posedge clk_i) begin
        p2_fp_snoop_paddr_q <= p2_comp_prd_fp;
        p2_fp_snoop_data_q  <= p2_comp_data;
        p3_fp_snoop_paddr_q <= p3_comp_prd_fp;
        p3_fp_snoop_data_q  <= p3_comp_data;
    end

    // =========================================================================
    // 14. Scalar Control FSMs (TRT Miss, AMO, SC, Reservation, M2/M3, MMIO)
    // =========================================================================
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            dtlb_miss_alloc_o        <= 1'b0;
            dtlb_miss_is_store_o     <= 1'b0;
            dtlb_miss_is_read_perm_o <= 1'b0;
            dtlb_miss_q_idx_o        <= '0;
            dtlb_miss_vpn_o     <= '0;
            dtlb_miss_rob_idx_o <= '0;
            dtlb_miss_rob_epoch_o <= '0;
            p3_dtlb_retry_q     <= 1'b0;
            p3_retry_lq_idx_q   <= '0;
            p3_retry_va_q       <= 64'd0;
            p3_retry_byte_mask_q<= 8'd0;
            res_valid_q         <= 1'b0;
            res_pa_q            <= '0;
            res_size_q          <= MEM_SIZE_BYTE;
            m2_valid_q          <= 1'b0;
            m2_sq_idx_q         <= '0;
            m2_pa_q             <= '0;
            m2_mask_q           <= '0;
            m2_rob_idx_q        <= '0;
            m2_rob_epoch_q      <= '0;
            m2_trt_valid_q      <= 1'b0;
            m2_trt_sq_idx_q     <= '0;
            m2_trt_pa_q         <= '0;
            m2_trt_mask_q       <= '0;
            m2_trt_rob_idx_q    <= '0;
            m2_trt_rob_epoch_q  <= '0;
            m3_viol_valid_q        <= 1'b0;
            m3_viol_rob_idx_q      <= '0;
            m3_viol_rob_epoch_q    <= '0;
            snoop_replay_ev_q      <= 1'b0;
            amo_state_q         <= AMO_IDLE;
            amo_old_val_q       <= 64'd0;
            amo_rs2_val_q       <= 64'd0;
            amo_sub_op_q        <= AMO_SWAP_W;
            amo_is_cmp_q        <= 1'b0;
            amo_sq_idx_q        <= '0;
            sc_state_q          <= SC_IDLE;
            sc_acq_ok_q         <= 1'b0;
            sc_fail_streak_q    <= 4'd0;
            sc_backoff_cnt_q    <= 4'd0;
            sc_lfsr_q           <= 4'h5;
            mmio_state_q        <= MMIO_IDLE;
            mmio_req_valid_o    <= 1'b0;
            mmio_req_addr_o     <= '0;
            mmio_req_is_store_o <= 1'b0;
            mmio_req_size_o     <= 3'd0;
            mmio_req_wdata_o    <= '0;
            mmio_req_wstrb_o    <= 8'd0;
            mmio_is_store_q     <= 1'b0;
            mmio_lq_idx_q       <= '0;
            mmio_sq_idx_q       <= '0;
            mmio_rob_idx_q      <= '0;
            mmio_rob_epoch_q    <= '0;
            mmio_addr_q         <= '0;
            mmio_va_q           <= '0;
            mmio_size_q         <= 3'd0;
            mmio_subop_q        <= MEM_LB;
            mmio_pnew_q         <= '0;
            mmio_is_fp_q        <= 1'b0;
            mmio_prd_fp_q       <= '0;
            mmio_wdata_q        <= '0;
            mmio_wstrb_q        <= 8'd0;
            fwd0_pend_valid_q   <= 1'b0;
            fwd0_pend_lq_idx_q  <= '0;
            fwd0_pend_sq_oh_q   <= 16'd0;
            fwd0_pend_pa_low_q  <= 3'd0;
            fwd0_pend_size_q    <= MEM_SIZE_BYTE;
            fwd0_pend_sign_ext_q<= 1'b0;
            fwd0_pend_is_flw_q  <= 1'b0;
            fwd1_pend_valid_q   <= 1'b0;
            fwd1_pend_lq_idx_q  <= '0;
            fwd1_pend_sq_oh_q   <= 16'd0;
            fwd1_pend_pa_low_q  <= 3'd0;
            fwd1_pend_size_q    <= MEM_SIZE_BYTE;
            fwd1_pend_sign_ext_q<= 1'b0;
            fwd1_pend_is_flw_q  <= 1'b0;
            event_load_fwd_exact_q   <= 1'b0;
            event_load_fwd_partial_q <= 1'b0;
            event_load_speculative_q <= 1'b0;
            sq_comp_wakeup_q         <= 1'b0;
            p2_fp_snoop_valid_q      <= 1'b0;
            p3_fp_snoop_valid_q      <= 1'b0;
            pmp_cur_q                <= '0;
            pmp_cur1_q               <= '0;
            pmp_bank_q               <= 2'd0;
            pmp_prev_lt_s_q          <= 1'b0;
            pmp_prev_lt_e_q          <= 1'b0;
            sq_pmp_pend_q            <= 16'd0;
            vmem_pmp_rsp_valid_q     <= 1'b0;
            vmem_pmp_allow_q         <= 1'b1;
            l1d_l0_m2_kill_q         <= 1'b0;
            l1d_l1_m2_kill_q         <= 1'b0;
            cbo_state_q              <= CBO_IDLE;
            cbo_req_valid_o          <= 1'b0;
            cbo_req_op_o             <= 2'd0;
            cbo_req_pa_o             <= 53'd0;
            cbo_kind_q               <= CBO_KIND_MGMT;
            cbo_op_q                 <= 2'd0;
            cbo_pa_q                 <= 56'd0;
            cbo_lq_idx_q             <= '0;
            cbo_sq_idx_q             <= '0;
            cbo_rob_idx_q            <= '0;
            cbo_rob_epoch_q          <= '0;
            cbo_size_q               <= MEM_SIZE_BYTE;
            cbo_subop_q              <= MEM_LB;
            cbo_pnew_q               <= '0;
            cbo_is_fp_q              <= 1'b0;
            cbo_prd_fp_q             <= '0;
        end else begin
            dtlb_miss_alloc_o <= 1'b0;
            cbo_req_valid_o   <= 1'b0;

            // S3B-M2a Shared 4-Bank Data PMP Checker Pipeline & L1D M2 Kill Latch
            l1d_l0_m2_kill_q <= !flush_valid_i && l1d0_issue_fire && (|(cand0_oh & lq_pmp_deny_set_oh));
            l1d_l1_m2_kill_q <= !flush_valid_i && l1d1_issue_fire && (|(cand1_oh & lq_pmp_deny_set_oh));

            vmem_pmp_rsp_valid_q <= 1'b0;
            if (RVV_EN && pmp_cur_live_vmem && pmp_cur_done) begin
                vmem_pmp_rsp_valid_q <= 1'b1;
                vmem_pmp_allow_q     <= pmp_chk_allow;
            end

            // Pending SQ mask (cleared on flush, dealloc, squash, or PMP completion)
            if (flush_valid_i) begin
                sq_pmp_pend_q <= 16'd0;
            end else begin
                sq_pmp_pend_q <= ((sq_pmp_pend_q & sq_valid_q & ~sq_dealloc_comb & ~sq_pmp_done_set_oh) | sq_pmp_pend_set_oh);
            end

            // Dedicated AGU1 1-cycle Data PMP checker register
            if (flush_valid_i || !agu1_ld_direct) begin
                pmp_cur1_q.valid <= 1'b0;
            end else begin
                pmp_cur1_q.valid     <= 1'b1;
                pmp_cur1_q.q_idx     <= agu1_lq_idx_i;
                pmp_cur1_q.pa        <= dtlb1_pa_i;
                pmp_cur1_q.size      <= lq_size_q[agu1_lq_idx_i];
                pmp_cur1_q.rob_idx   <= lq_rob_idx_q[agu1_lq_idx_i];
                pmp_cur1_q.rob_epoch <= lq_rob_epoch_q[agu1_lq_idx_i];
            end

            if (flush_valid_i) begin
                pmp_cur_q       <= '0;
                pmp_bank_q      <= 2'd0;
                pmp_prev_lt_s_q <= 1'b0;
                pmp_prev_lt_e_q <= 1'b0;
            end else if (pmp_cur_hold) begin
                // Continue multi-bank scan (only when bank_active[3:1] != 0 and lower banks missed)
                pmp_bank_q      <= pmp_bank_q + 2'd1;
                pmp_prev_lt_s_q <= pmp_chk_last_lt_s;
                pmp_prev_lt_e_q <= pmp_chk_last_lt_e;
            end else begin
                pmp_bank_q      <= 2'd0;
                pmp_prev_lt_s_q <= 1'b0;
                pmp_prev_lt_e_q <= 1'b0;
                if (agu0_ld_direct) begin
                    pmp_cur_q.valid       <= 1'b1;
                    pmp_cur_q.is_store    <= 1'b0;
                    pmp_cur_q.is_amo      <= 1'b0;
                    pmp_cur_q.is_cbo_zero <= 1'b0;
                    pmp_cur_q.is_cbo_mgmt <= 1'b0;
                    pmp_cur_q.is_vmem     <= 1'b0;
                    pmp_cur_q.from_pend   <= 1'b0;
                    pmp_cur_q.q_idx       <= agu_lq_idx_i;
                    pmp_cur_q.pa          <= dtlb_pa_i;
                    pmp_cur_q.size        <= agu_size_i;
                    pmp_cur_q.rob_idx     <= lq_rob_idx_q[agu_lq_idx_i];
                    pmp_cur_q.rob_epoch   <= lq_rob_epoch_q[agu_lq_idx_i];
                end else if (agu0_st_direct) begin
                    pmp_cur_q.valid       <= 1'b1;
                    pmp_cur_q.is_store    <= 1'b1;
                    pmp_cur_q.is_amo      <= sq_is_amo_q[agu_sq_idx_i];
                    pmp_cur_q.is_cbo_zero <= sq_is_cbo_zero_q[agu_sq_idx_i];
                    pmp_cur_q.is_cbo_mgmt <= sq_is_cbo_mgmt_q[agu_sq_idx_i];
                    pmp_cur_q.is_vmem     <= 1'b0;
                    pmp_cur_q.from_pend   <= 1'b0;
                    pmp_cur_q.q_idx       <= agu_sq_idx_i;
                    pmp_cur_q.pa          <= (sq_is_cbo_zero_q[agu_sq_idx_i] || sq_is_cbo_mgmt_q[agu_sq_idx_i]) ? {dtlb_pa_i[55:6], 6'd0} : dtlb_pa_i;
                    pmp_cur_q.size        <= agu_size_i;
                    pmp_cur_q.rob_idx     <= agu_sq_rob_idx;
                    pmp_cur_q.rob_epoch   <= agu_sq_rob_epoch;
                end else if (lq_pend_has) begin
                    pmp_cur_q.valid       <= 1'b1;
                    pmp_cur_q.is_store    <= 1'b0;
                    pmp_cur_q.is_amo      <= 1'b0;
                    pmp_cur_q.is_cbo_zero <= 1'b0;
                    pmp_cur_q.is_cbo_mgmt <= 1'b0;
                    pmp_cur_q.is_vmem     <= 1'b0;
                    pmp_cur_q.from_pend   <= 1'b1;
                    pmp_cur_q.q_idx       <= lq_pend_idx;
                    pmp_cur_q.pa          <= lq_pa_q[lq_pend_idx];
                    pmp_cur_q.size        <= lq_size_q[lq_pend_idx];
                    pmp_cur_q.rob_idx     <= lq_rob_idx_q[lq_pend_idx];
                    pmp_cur_q.rob_epoch   <= lq_rob_epoch_q[lq_pend_idx];
                end else if (sq_pend_has && !recover_valid_i) begin
                    pmp_cur_q.valid       <= 1'b1;
                    pmp_cur_q.is_store    <= 1'b1;
                    pmp_cur_q.is_amo      <= sq_is_amo_q[sq_pend_idx];
                    pmp_cur_q.is_cbo_zero <= sq_is_cbo_zero_q[sq_pend_idx];
                    pmp_cur_q.is_cbo_mgmt <= sq_is_cbo_mgmt_q[sq_pend_idx];
                    pmp_cur_q.is_vmem     <= 1'b0;
                    pmp_cur_q.from_pend   <= 1'b1;
                    pmp_cur_q.q_idx       <= sq_pend_idx;
                    pmp_cur_q.pa          <= (sq_is_cbo_zero_q[sq_pend_idx] || sq_is_cbo_mgmt_q[sq_pend_idx]) ? {sq_pend_pa56[55:6], 6'd0} : sq_pend_pa56;
                    pmp_cur_q.size        <= sq_pend_sz;
                    pmp_cur_q.rob_idx     <= '0;
                    pmp_cur_q.rob_epoch   <= '0;
                end else if (RVV_EN && vmem_pmp_req_valid_i && !vmem_pmp_rsp_valid_q && !(pmp_cur_live_vmem && pmp_cur_done)) begin
                    pmp_cur_q.valid       <= 1'b1;
                    pmp_cur_q.is_store    <= vmem_pmp_req_is_store_i;
                    pmp_cur_q.is_amo      <= 1'b0;
                    pmp_cur_q.is_cbo_zero <= 1'b0;
                    pmp_cur_q.is_cbo_mgmt <= 1'b0;
                    pmp_cur_q.is_vmem     <= 1'b1;
                    pmp_cur_q.from_pend   <= 1'b0;
                    pmp_cur_q.q_idx       <= 4'd0;
                    pmp_cur_q.pa          <= vmem_pmp_req_pa_i;
                    pmp_cur_q.size        <= vmem_pmp_req_size_i;
                    pmp_cur_q.rob_idx     <= '0;
                    pmp_cur_q.rob_epoch   <= '0;
                end else begin
                    pmp_cur_q.valid <= 1'b0;
                end
            end

            // Registered internal FP load-to-store snoop valid bits
            p2_fp_snoop_valid_q <= p2_fp_wb_fire;
            p3_fp_snoop_valid_q <= p3_fp_wb_fire;
            sq_comp_wakeup_q    <= p2_comp_valid && comp_ack_i && p2_clear_sq;

            // Registered load telemetry pulses
            event_load_fwd_exact_q   <= fwd0_issue_fire || fwd1_issue_fire;
            event_load_fwd_partial_q <= (load_issue_en && (c0_fwd_stall || c1_fwd_stall)) || (|lq_fwd_blocked_q);
            event_load_speculative_q <= ((l1d0_issue_fire || fwd0_issue_fire) && c0_is_spec) ||
                                        ((l1d1_issue_fire || fwd1_issue_fire) && c1_is_spec);

            // Registered 2-lane SLF forward readout latch (Cycle T -> Cycle T+1)
            if (flush_valid_i) begin
                fwd0_pend_valid_q <= 1'b0;
                fwd1_pend_valid_q <= 1'b0;
            end else begin
                fwd0_pend_valid_q    <= fwd0_issue_fire;
                fwd0_pend_lq_idx_q   <= cand_slot0;
                fwd0_pend_sq_oh_q    <= c0_youngest_oh;
                fwd0_pend_pa_low_q   <= c0_pa[2:0];
                fwd0_pend_size_q     <= c0_size;
                fwd0_pend_sign_ext_q <= c0_sign_ext;
                fwd0_pend_is_flw_q   <= c0_is_flw;

                fwd1_pend_valid_q    <= fwd1_issue_fire;
                fwd1_pend_lq_idx_q   <= cand_slot1;
                fwd1_pend_sq_oh_q    <= c1_youngest_oh;
                fwd1_pend_pa_low_q   <= c1_pa[2:0];
                fwd1_pend_size_q     <= c1_size;
                fwd1_pend_sign_ext_q <= c1_sign_ext;
                fwd1_pend_is_flw_q   <= c1_is_flw;
            end

            // DTLB Miss Allocation & P3 Retry Tracking
            if (agu0_dtlb_miss) begin
                dtlb_miss_alloc_o        <= 1'b1;
                dtlb_miss_is_store_o     <= agu_is_store_i;
                dtlb_miss_is_read_perm_o <= agu_is_store_i && sq_is_cbo_mgmt_q[agu_sq_idx_i];
                dtlb_miss_q_idx_o        <= agu_is_store_i ? agu_sq_idx_i : agu_lq_idx_i;
                dtlb_miss_vpn_o          <= agu_va_i[38:12];
                dtlb_miss_rob_idx_o      <= agu_is_store_i ? agu_sq_rob_idx   : lq_rob_idx_q[agu_lq_idx_i];
                dtlb_miss_rob_epoch_o    <= agu_is_store_i ? agu_sq_rob_epoch : lq_rob_epoch_q[agu_lq_idx_i];
            end

            if (agu1_dtlb_miss) begin
                if (agu0_dtlb_miss) begin
                    p3_dtlb_retry_q      <= 1'b1;
                    p3_retry_lq_idx_q    <= agu1_lq_idx_i;
                    p3_retry_va_q        <= agu1_va_i;
                    p3_retry_byte_mask_q <= agu1_byte_mask_i;
                end else begin
                    dtlb_miss_alloc_o        <= 1'b1;
                    dtlb_miss_is_store_o     <= 1'b0;
                    dtlb_miss_is_read_perm_o <= 1'b0;
                    dtlb_miss_q_idx_o        <= agu1_lq_idx_i;
                    dtlb_miss_vpn_o          <= agu1_va_i[38:12];
                    dtlb_miss_rob_idx_o      <= lq_rob_idx_q[agu1_lq_idx_i];
                    dtlb_miss_rob_epoch_o    <= lq_rob_epoch_q[agu1_lq_idx_i];
                end
            end else if (p3_retry_fire) begin
                dtlb_miss_alloc_o        <= 1'b1;
                dtlb_miss_is_store_o     <= 1'b0;
                dtlb_miss_is_read_perm_o <= 1'b0;
                dtlb_miss_q_idx_o        <= p3_retry_lq_idx_q;
                dtlb_miss_vpn_o          <= p3_retry_va_q[38:12];
                dtlb_miss_rob_idx_o      <= lq_rob_idx_q[p3_retry_lq_idx_q];
                dtlb_miss_rob_epoch_o    <= lq_rob_epoch_q[p3_retry_lq_idx_q];
                p3_dtlb_retry_q          <= 1'b0;
            end

            if (flush_valid_i || (p3_dtlb_retry_q && lq_recover_squash[p3_retry_lq_idx_q])) begin
                p3_dtlb_retry_q <= 1'b0;
            end

            // AMO FSM (S3A-M2b [P0-1]: explicit AMO_WAIT_HIT stage for M1->M2 sync-SRAM L1D)
            if (flush_valid_i) begin
                amo_state_q <= AMO_IDLE;
            end else begin
                case (amo_state_q)
                    AMO_IDLE: begin
                        if (amo_cand_ready && l1d_load0_req_ready_i) begin
                            amo_state_q <= AMO_WAIT_HIT;
                        end
                    end
                    AMO_WAIT_HIT: begin
                        if (l1d_load0_rsp_valid_i && l1d_load0_rsp_is_amo_i) begin
                            if (l1d_load0_rsp_retry_i) begin
                                amo_state_q <= AMO_IDLE;
                            end else if (l1d_load0_rsp_hit_i) begin
                                amo_old_val_q <= l1d_load0_rsp_data_i;
                                amo_rs2_val_q <= sq_drain_data;
                                amo_sub_op_q  <= sq_hd_sub_op;
                                amo_is_cmp_q  <= sq_hd_amo_is_cmp;
                                amo_sq_idx_q  <= sq_drain_head_q;
                                amo_state_q   <= AMO_COMPUTE;
                            end else begin
                                amo_state_q   <= AMO_WAIT_REFILL;
                            end
                        end
                    end
                    AMO_WAIT_REFILL: begin
                        if (mshr_refill_valid_i) begin
                            amo_old_val_q <= mshr_refill_data_i;
                            amo_rs2_val_q <= sq_drain_data;
                            amo_sub_op_q  <= sq_hd_sub_op;
                            amo_is_cmp_q  <= sq_hd_amo_is_cmp;
                            amo_sq_idx_q  <= sq_drain_head_q;
                            amo_state_q   <= AMO_COMPUTE;
                        end
                    end
                    AMO_COMPUTE: begin
                        amo_state_q <= AMO_READY_COMP;
                    end
                    AMO_READY_COMP: begin
                        if (p2_comp_valid && comp_ack_i && p2_clear_sq && p2_comp_is_amo) begin
                            amo_state_q <= AMO_IDLE;
                        end
                    end
                    default: amo_state_q <= AMO_IDLE;
                endcase
            end

            // Coherence-Point SC Acquire FSM & LFSR Livelock Backoff
            sc_lfsr_q <= (sc_lfsr_q == 4'd0) ? 4'h5 : {sc_lfsr_q[2:0], sc_lfsr_q[3] ^ sc_lfsr_q[2]};
            if (sc_backoff_cnt_q != 4'd0) begin
                sc_backoff_cnt_q <= sc_backoff_cnt_q - 4'd1;
            end

            if (flush_valid_i) begin
                if (sc_state_q != SC_READY_COMP) begin
                    sc_state_q <= SC_IDLE;
                end
            end else if (SMP_COHERENCE_EN) begin
                case (sc_state_q)
                    SC_IDLE: begin
                        if (l1d_sc_acquire_valid_o) begin
                            if (l1d_sc_acquire_done_i) begin
                                sc_acq_ok_q <= l1d_sc_acquire_ok_i;
                                sc_state_q  <= SC_READY_COMP;
                            end else if (l1d_sc_acquire_accepted_i) begin
                                sc_state_q  <= SC_WAIT_L1D;
                            end
                        end
                    end
                    SC_WAIT_L1D: begin
                        if (l1d_sc_acquire_done_i) begin
                            sc_acq_ok_q <= l1d_sc_acquire_ok_i;
                            sc_state_q  <= SC_READY_COMP;
                        end
                    end
                    SC_READY_COMP: begin
                        if (p2_comp_valid && comp_ack_i && p2_clear_sq && p2_comp_is_sc) begin
                            sc_state_q <= SC_IDLE;
                        end
                    end
                    default: sc_state_q <= SC_IDLE;
                endcase
            end

            // LR/SC Reservation & SC Backoff Streak (Zero variable-index lq_pa_q -> 0 sv2v $mul!)
            if (flush_valid_i) begin
                res_valid_q <= 1'b0;
            end else begin
                if (p2_comp_valid && comp_ack_i && p2_clear_lq && p2_comp_is_lr) begin
                    // Unconditionally latch res_pa_q/res_size_q (don't-care when res_valid_q=0)
                    // to sever retire_epoch_i -> store1_retiring -> 56b res_pa_q mux enable path.
                    res_pa_q   <= p2_comp_pa;
                    res_size_q <= p2_comp_size;
                    if ((SMP_COHERENCE_EN && matches_inv_snoop(p2_comp_pa[55:6])) ||
                        (retire_valid_i[0] &&
                         (p2_comp_rob_idx == retire_rob_idx_i[0]) &&
                         (p2_comp_epoch == retire_epoch_i[0]) &&
                         store1_retiring && (retire1_sq_line == p2_comp_pa[55:6]))) begin
                        res_valid_q <= 1'b0;
                    end else begin
                        res_valid_q <= 1'b1;
                    end
                end else if (p3_comp_valid && p3_comp_ack_i && p3_clear_lq && p3_comp_is_lr) begin
                    res_pa_q   <= p3_comp_pa;
                    res_size_q <= p3_comp_size;
                    if ((SMP_COHERENCE_EN && matches_inv_snoop(p3_comp_pa[55:6])) ||
                        (retire_valid_i[0] &&
                         (p3_comp_rob_idx == retire_rob_idx_i[0]) &&
                         (p3_comp_epoch == retire_epoch_i[0]) &&
                         store1_retiring && (retire1_sq_line == p3_comp_pa[55:6]))) begin
                        res_valid_q <= 1'b0;
                    end else begin
                        res_valid_q <= 1'b1;
                    end
                end else if ((store0_retiring && (retire0_sq_line == res_pa_q[55:6])) ||
                             (store1_retiring && (retire1_sq_line == res_pa_q[55:6])) ||
                             (cbo_req_valid_o && (cbo_req_op_o == 2'd1) && (cbo_req_pa_o[55:6] == res_pa_q[55:6])) ||
                             (SMP_COHERENCE_EN && res_valid_q && matches_inv_snoop(res_pa_q[55:6])) ||
                             (SMP_COHERENCE_EN && l1d_sc_acquire_done_i) ||
                             (p2_comp_valid && comp_ack_i && p2_clear_sq && p2_comp_is_sc)) begin
                    res_valid_q <= 1'b0;
                end

                if (p2_comp_valid && comp_ack_i && p2_clear_sq && p2_comp_is_sc && SMP_COHERENCE_EN) begin
                    if (sc_ok) begin
                        sc_fail_streak_q <= 4'd0;
                    end else begin
                        sc_fail_streak_q <= (sc_fail_streak_q == 4'd15) ? 4'd15 : (sc_fail_streak_q + 4'd1);
                        if (sc_fail_streak_q >= 4'd3) begin
                            sc_backoff_cnt_q <= (sc_lfsr_q[3:2] == 2'b00) ? {2'b01, sc_lfsr_q[1:0]} : sc_lfsr_q[3:0];
                        end
                    end
                end
            end

            // Stage M1 -> M2 -> M3 Dual-Channel Disambiguation Pipeline
            // Single post-CAM recovery check on oldest viol_rob_idx is mathematically
            // identical to per-slot pre-CAM gating (since surviving loads are strictly
            // older than squashed loads in lq_age_col_q) and removes rob_head_i from u_lsu_disambig.
            // Parallel pairwise distance comparisons avoid serial best_d muxing on l1d_snoop_s0_addr_i.
            if (flush_valid_i) begin
                m2_valid_q        <= 1'b0;
                m2_trt_valid_q    <= 1'b0;
                m3_viol_valid_q   <= 1'b0;
                snoop_replay_ev_q <= 1'b0;
            end else begin
                logic     m2_viol_eff;
                logic     snoop_match_eff;
                logic     snoop_inflight_eff;
                rob_idx_t d_m2, d_sinf, d_smatch;
                logic     pick_smatch, pick_sinf;

                d_m2     = rob_dist(viol_rob_idx, rob_head_i);
                d_sinf   = rob_dist(snoop_inflight_rob_idx, rob_head_i);
                d_smatch = rob_dist(snoop_viol_rob_idx, rob_head_i);

                m2_viol_eff        = (m2_agu_active || m2_trt_active) && viol_found &&
                                     !(recover_valid_i && (d_m2 > recover_dist_head));
                snoop_inflight_eff = SMP_COHERENCE_EN && snoop_inflight_viol_found &&
                                     !(recover_valid_i && (d_sinf > recover_dist_head));
                snoop_match_eff    = SMP_COHERENCE_EN && snoop_match_found &&
                                     !(recover_valid_i && (d_smatch > recover_dist_head));
                snoop_replay_ev_q  <= snoop_match_eff;

                pick_smatch = snoop_match_eff &&
                              (!m2_viol_eff        || (d_smatch < d_m2)) &&
                              (!snoop_inflight_eff || (d_smatch < d_sinf));
                pick_sinf   = snoop_inflight_eff && !pick_smatch &&
                              (!m2_viol_eff || (d_sinf < d_m2));

                m3_viol_valid_q     <= m2_viol_eff || snoop_inflight_eff || snoop_match_eff;
                m3_viol_rob_idx_q   <= pick_smatch ? snoop_viol_rob_idx :
                                       (pick_sinf  ? snoop_inflight_rob_idx : viol_rob_idx);
                m3_viol_rob_epoch_q <= pick_smatch ? snoop_viol_rob_epoch :
                                       (pick_sinf  ? snoop_inflight_rob_epoch : viol_rob_epoch);

                if (agu_store_resolve) begin
                    m2_valid_q     <= 1'b1;
                    m2_sq_idx_q    <= agu_sq_idx_i;
                    m2_pa_q        <= dtlb_pa_i;
                    m2_mask_q      <= agu_byte_mask_i;
                    m2_rob_idx_q   <= agu_sq_rob_idx;
                    m2_rob_epoch_q <= agu_sq_rob_epoch;
                end else begin
                    m2_valid_q     <= 1'b0;
                end

                if (trt_store_resolve) begin
                    m2_trt_valid_q     <= 1'b1;
                    m2_trt_sq_idx_q    <= trt_delivery_q_idx_i;
                    m2_trt_pa_q        <= trt_sq_full_pa;
                    m2_trt_mask_q      <= trt_sq_mask;
                    m2_trt_rob_idx_q   <= trt_sq_rob_idx;
                    m2_trt_rob_epoch_q <= trt_sq_rob_epoch;
                end else begin
                    m2_trt_valid_q     <= 1'b0;
                end
            end

            // Uncached MMIO FSM
            case (mmio_state_q)
                MMIO_IDLE: begin
                    mmio_req_valid_o <= 1'b0;
                    if (mmio_cand_valid && !flush_valid_i) begin
                        mmio_state_q        <= MMIO_REQ;
                        mmio_req_valid_o    <= 1'b1;
                        mmio_req_addr_o     <= mmio_cand_addr;
                        mmio_req_is_store_o <= mmio_cand_is_store;
                        mmio_req_size_o     <= {1'b0, mmio_cand_size};
                        mmio_req_wdata_o    <= mmio_cand_wdata;
                        mmio_req_wstrb_o    <= mmio_cand_wstrb;

                        mmio_is_store_q     <= mmio_cand_is_store;
                        mmio_lq_idx_q       <= mmio_cand_lq_idx;
                        mmio_sq_idx_q       <= mmio_cand_sq_idx;
                        mmio_rob_idx_q      <= mmio_cand_rob_idx;
                        mmio_rob_epoch_q    <= mmio_cand_rob_epoch;
                        mmio_addr_q         <= mmio_cand_addr;
                        mmio_va_q           <= mmio_cand_va;
                        mmio_size_q         <= {1'b0, mmio_cand_size};
                        mmio_subop_q        <= mmio_cand_subop;
                        mmio_pnew_q         <= mmio_cand_pnew;
                        mmio_is_fp_q        <= mmio_cand_is_fp;
                        mmio_prd_fp_q       <= mmio_cand_prd_fp;
                        mmio_wdata_q        <= mmio_cand_wdata;
                        mmio_wstrb_q        <= mmio_cand_wstrb;
                    end
                end

                MMIO_REQ: begin
                    if (flush_valid_i && !mmio_req_ready_i) begin
                        mmio_req_valid_o <= 1'b0;
                        mmio_state_q     <= MMIO_IDLE;
                    end else if (mmio_req_ready_i) begin
                        mmio_req_valid_o <= 1'b0;
                        if (mmio_rsp_valid_i) begin
                            mmio_state_q <= MMIO_IDLE;
                        end else begin
                            mmio_state_q <= MMIO_WAIT_RSP;
                        end
                    end
                end

                MMIO_WAIT_RSP: begin
                    mmio_req_valid_o <= 1'b0;
                    if (mmio_rsp_valid_i) begin
                        mmio_state_q <= MMIO_IDLE;
                    end
                end

                default: begin
                    mmio_state_q     <= MMIO_IDLE;
                    mmio_req_valid_o <= 1'b0;
                end
            endcase

            // S4-M3 Zicbom (Guard C) & Svpbmt NC/IO Maintenance FSM
            case (cbo_state_q)
                CBO_IDLE: begin
                    if (nc_st_flush_cand) begin
                        cbo_kind_q   <= CBO_KIND_NC_ST_FLUSH;
                        cbo_op_q     <= 2'd1;
                        cbo_pa_q     <= {sq_hd_pa[55:6], 6'd0};
                        cbo_sq_idx_q <= sq_drain_head_q;
                        cbo_state_q  <= CBO_LAUNCH;
                    end else if (cbo_mgmt_cand) begin
                        cbo_kind_q      <= CBO_KIND_MGMT;
                        cbo_op_q        <= (sq_hd_sub_op == MEM_CBO_CLEAN) ? 2'd0 : 2'd1;
                        cbo_pa_q        <= {sq_hd_pa[55:6], 6'd0};
                        cbo_sq_idx_q    <= sq_drain_head_q;
                        cbo_rob_idx_q   <= sq_hd_rob_idx;
                        cbo_rob_epoch_q <= sq_hd_rob_epoch;
                        cbo_subop_q     <= sq_hd_sub_op;
                        cbo_state_q     <= !is_dram_pa(sq_hd_pa, DRAM_SIZE) ? CBO_MMIO_NOOP : CBO_LAUNCH;
                    end else if (nc_ld_cand) begin
                        cbo_kind_q      <= CBO_KIND_NC_LD;
                        cbo_op_q        <= 2'd2;
                        cbo_pa_q        <= hd0_pa;
                        cbo_lq_idx_q    <= head0_lq_idx;
                        cbo_rob_idx_q   <= rob_head_i;
                        cbo_rob_epoch_q <= hd0_rob_epoch;
                        cbo_size_q      <= hd0_size;
                        cbo_subop_q     <= hd0_sub_op;
                        cbo_pnew_q      <= hd0_pnew;
                        cbo_is_fp_q     <= hd0_is_fp;
                        cbo_prd_fp_q    <= hd0_prd_fp;
                        cbo_state_q     <= CBO_LAUNCH;
                    end
                end

                CBO_LAUNCH: begin
                    if (flush_valid_i && (cbo_kind_q != CBO_KIND_NC_ST_FLUSH)) begin
                        cbo_state_q <= CBO_IDLE;
                    end else if (l1d_quiescent_i) begin
                        cbo_req_valid_o <= 1'b1;
                        cbo_req_op_o    <= cbo_op_q;
                        cbo_req_pa_o    <= cbo_pa_q[55:3];
                        cbo_state_q     <= CBO_WAIT_RSP;
                    end
                end

                CBO_WAIT_RSP: begin
                    if (cbo_rsp_valid_i) begin
                        cbo_state_q <= CBO_IDLE;
                    end
                end

                CBO_MMIO_NOOP: begin
                    cbo_state_q <= CBO_IDLE;
                end

                default: cbo_state_q <= CBO_IDLE;
            endcase
        end
    end

`ifndef SYNTHESIS
    logic [63:0] dbg_lsu_cycle;
    always_ff @(posedge clk_i) begin
        if (rst_i) dbg_lsu_cycle <= '0;
        else dbg_lsu_cycle <= dbg_lsu_cycle + 1'b1;
    end

    // Simulation Assertions (Section 17.3 + Phase B1 + S3A-M1b LQ Age-Matrix & Cross-Queue Invariants)
    // (SQ-local assertions live inside fursoy_s1_sq_ctrl u_sq_ctrl.)
    always_ff @(posedge clk_i) begin
        if (!rst_i) begin
            // S3A-M1b Monotonic LQ Barrier & Pre-Eligibility Soundness Invariant
            for (int i = 0; i < LQ_DEPTH; i++) begin
                logic ref_can_spec, ref_elig;
                if (lq_valid_q[i] && !lq_has_older_fence_q[i] && (|(lq_sq_older_mask_q[i] & sq_blocks_spec_q))) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] lq_has_older_fence_q[%0d]=0 while older fence/AMO active!", i);
                end
                if (lq_valid_q[i] && lq_is_lr_q[i] && !lq_has_older_fence_q[i] && !lq_has_unres_pa_q[i] &&
                    (|(lq_sq_older_mask_q[i] & sq_is_nc_q))) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] LR slot %0d unblocked while older NC/IO store active!", i);
                end
                if (lq_valid_q[i] && !lq_has_unres_pa_q[i] && (|(lq_sq_older_mask_q[i] & sq_unres_pa_q))) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] lq_has_unres_pa_q[%0d]=0 while older store PA unresolved!", i);
                end
                ref_can_spec = !lq_is_mmio_q[i] && !lq_is_nc_q[i] && !lq_is_lr_q[i] && !lq_replay_safe_q[i] &&
                               !lq_page_fault_q[i] && !lq_access_fault_q[i] && !lq_align_fault_q[i];
                ref_elig = lq_valid_q[i] && lq_pa_valid_q[i] && !lq_completed_q[i] &&
                           !lq_issued_q[i] && !lq_align_fault_q[i] && !lq_page_fault_q[i] &&
                           !lq_access_fault_q[i] && !lq_is_mmio_q[i] && !lq_is_nc_q[i] && !lq_pmp_defer_q[i] &&
                           !lq_fwd_blocked_q[i] &&
                           (!lq_is_lr_q[i] || (lq_lr_head_ready_q[i] && (!SMP_COHERENCE_EN || (sc_backoff_cnt_q == 4'd0)) && (pmp_bypass_all || lq_pmp_done_q[i]))) &&
                           !lq_has_older_fence_q[i] && (ref_can_spec || !lq_has_unres_pa_q[i]);
                if (u_slf_cam.lq_pre_ready_q[i] !== ref_elig) begin
                    $fatal(1, "[LSU QUEUES ASSERTION FAILED] lq_pre_ready_q[%0d]=%0d != ref_pre_ready=%0d!", i, u_slf_cam.lq_pre_ready_q[i], ref_elig);
                end
            end

            // S3A-M1b LQ Age Matrix Invariant: exact equivalence with program order
            for (int i = 0; i < LQ_DEPTH; i++) begin
                for (int j = 0; j < LQ_DEPTH; j++) begin
                    if (lq_valid_q[i] && lq_valid_q[j] && (i != j)) begin
                        if (lq_age_col_q[j][i] !== (rob_dist(lq_rob_idx_q[i], rob_head_i) < rob_dist(lq_rob_idx_q[j], rob_head_i))) begin
                            $fatal(1, "[LSU QUEUES ASSERTION FAILED] LQ age matrix mismatch for pair (%0d, %0d): age=%0d rob_i=%0d rob_j=%0d head=%0d",
                                   i, j, lq_age_col_q[j][i], lq_rob_idx_q[i], lq_rob_idx_q[j], rob_head_i);
                        end
                    end
                end
            end

            // Assertion (P0-1): Pipeline flush must never cancel an in-flight uncached MMIO bus transaction
            if (flush_valid_i && (mmio_state_q != MMIO_IDLE)) begin
                $fatal(1, "[LSU QUEUES ASSERTION FAILED] Pipeline flush occurred while uncached MMIO in flight!");
            end
            // Issue #38 PMA RsrvNone belt-and-suspenders invariants: non-DRAM LR/SC must never reach MMIO bus
            if (mmio_st_cand && sq_hd_is_sc) begin
                $fatal(1, "[LSU QUEUES ASSERTION FAILED] Non-DRAM SC attempted MMIO store issue!");
            end
            if (mmio_ld_cand && lq_is_lr_q[head0_lq_idx]) begin
                $fatal(1, "[LSU QUEUES ASSERTION FAILED] Non-DRAM LR attempted MMIO load issue!");
            end
            // Assertion 4: Loads must NEVER access memory while older store PA unresolved unless speculative
            if (l1d0_issue_fire && (lq_replay_safe_q[cand_slot0] || lq_is_mmio_q[cand_slot0] || lq_is_lr_q[cand_slot0])) begin
                for (int si = 0; si < SQ_DEPTH; si++) begin
                    if (lq_sq_older_mask_q[cand_slot0][si] && sq_valid_q[si] && !sq_drained_q[si] && !sq_pa_valid_q[si]) begin
                        $fatal(1, "[LSU QUEUES ASSERTION FAILED] Lane 0 ineligible/replay-safe load issued to L1D with older store PA unresolved!");
                    end
                end
            end
            if (l1d1_issue_fire && (lq_replay_safe_q[cand_slot1] || lq_is_mmio_q[cand_slot1] || lq_is_lr_q[cand_slot1])) begin
                for (int si = 0; si < SQ_DEPTH; si++) begin
                    if (lq_sq_older_mask_q[cand_slot1][si] && sq_valid_q[si] && !sq_drained_q[si] && !sq_pa_valid_q[si]) begin
                        $fatal(1, "[LSU QUEUES ASSERTION FAILED] Lane 1 ineligible/replay-safe load issued to L1D with older store PA unresolved!");
                    end
                end
            end
            // Assertion 5: Forwarding must NEVER occur on partial overlap
            if (fwd0_issue_fire && c0_fwd_stall) begin
                $fatal(1, "[LSU QUEUES ASSERTION FAILED] Lane 0 forwarding occurred during partial overlap stall!");
            end
            if (fwd1_issue_fire && c1_fwd_stall) begin
                $fatal(1, "[LSU QUEUES ASSERTION FAILED] Lane 1 forwarding occurred during partial overlap stall!");
            end

            // P0-3 Assertion: Failed SC must NEVER forward
            if (fwd0_issue_fire && sq_is_sc_q[c0_youngest_idx] && (!sq_completed_q[c0_youngest_idx] || !sq_sc_success_q[c0_youngest_idx])) begin
                $fatal(1, "[LSU QUEUES ASSERTION FAILED] Failed or unresolved SC forwarded data to Lane 0 load!");
            end
            if (fwd1_issue_fire && sq_is_sc_q[c1_youngest_idx] && (!sq_completed_q[c1_youngest_idx] || !sq_sc_success_q[c1_youngest_idx])) begin
                $fatal(1, "[LSU QUEUES ASSERTION FAILED] Failed or unresolved SC forwarded data to Lane 1 load!");
            end

            // P2-1 Assertion: Live load's older-mask cannot refer to newly allocated store slot
            if (sq_alloc0_fire) begin
                for (int li = 0; li < LQ_DEPTH; li++) begin
                    if (lq_valid_q[li] && lq_sq_older_mask_q[li][sq_slot0]) begin
                        $fatal(1, "[LSU QUEUES ASSERTION FAILED] Live load older mask referred to newly allocated SQ slot %0d!", sq_slot0);
                    end
                end
            end
            if (sq_alloc1_fire) begin
                for (int li = 0; li < LQ_DEPTH; li++) begin
                    if (lq_valid_q[li] && lq_sq_older_mask_q[li][sq_target_slot1]) begin
                        $fatal(1, "[LSU QUEUES ASSERTION FAILED] Live load older mask referred to newly allocated SQ slot %0d!", sq_target_slot1);
                    end
                end
            end

            // Milestone 5 Phase B1 Assertions (Rule 31)
            if (retire_valid_i[0] && retire0_lq_found && lq_violated_q[retire0_lq_slot]) begin
                $fatal(1, "[B1_ASSERTION FAILED] Violated load retired at slot 0!");
            end
            if (retire_valid_i[1] && retire1_lq_found && lq_violated_q[retire1_lq_slot]) begin
                $fatal(1, "[B1_ASSERTION FAILED] Violated load retired at slot 1!");
            end
            if (retire_valid_i[0] && retire0_lq_found && lsu_violation_valid_o && (lsu_violation_rob_idx_o == retire_rob_idx_i[0])) begin
                $fatal(1, "[B1_ASSERTION FAILED] Same-cycle violation did not dominate retirement at slot 0!");
            end
            if (retire_valid_i[1] && retire1_lq_found && lsu_violation_valid_o && (lsu_violation_rob_idx_o == retire_rob_idx_i[1])) begin
                $fatal(1, "[B1_ASSERTION FAILED] Same-cycle violation did not dominate retirement at slot 1!");
            end
            if (retire_valid_i[0] && retire0_lq_found && (lq_sq_unres_mask_q[retire0_lq_slot] != 16'd0)) begin
                $fatal(1, "[B1_ASSERTION FAILED] Load retired at slot 0 with unresolved store checks!");
            end
            if (retire_valid_i[1] && retire1_lq_found && (lq_sq_unres_mask_q[retire1_lq_slot] != 16'd0)) begin
                $fatal(1, "[B1_ASSERTION FAILED] Load retired at slot 1 with unresolved store checks!");
            end
            if (retire_valid_i[0] && retire0_lq_found &&
                ((m2_valid_q && lq_sq_unres_mask_q[retire0_lq_slot][m2_sq_idx_q]) ||
                 (m2_trt_valid_q && lq_sq_unres_mask_q[retire0_lq_slot][m2_trt_sq_idx_q]))) begin
                $fatal(1, "[B1_ASSERTION FAILED] Slot 0 speculative load retired while store check in M2!");
            end
            if (retire_valid_i[1] && retire1_lq_found &&
                ((m2_valid_q && lq_sq_unres_mask_q[retire1_lq_slot][m2_sq_idx_q]) ||
                 (m2_trt_valid_q && lq_sq_unres_mask_q[retire1_lq_slot][m2_trt_sq_idx_q]))) begin
                $fatal(1, "[B1_ASSERTION FAILED] Slot 1 speculative load retired while store check in M2!");
            end
            if (l1d0_issue_fire && lq_replay_safe_q[cand_slot0] && (lq_sq_unres_mask_q[cand_slot0] != 16'd0)) begin
                $fatal(1, "[B1_ASSERTION FAILED] Lane 0 replay-safe load issued speculatively!");
            end
            if (l1d1_issue_fire && lq_replay_safe_q[cand_slot1] && (lq_sq_unres_mask_q[cand_slot1] != 16'd0)) begin
                $fatal(1, "[B1_ASSERTION FAILED] Lane 1 replay-safe load issued speculatively!");
            end
            if ((l1d0_issue_fire || fwd0_issue_fire) && (lq_is_mmio_q[cand_slot0] || lq_is_lr_q[cand_slot0]) && c0_is_spec) begin
                $fatal(1, "[B1_ASSERTION FAILED] Lane 0 MMIO or LR load marked speculative!");
            end
            if ((l1d1_issue_fire || fwd1_issue_fire) && (lq_is_mmio_q[cand_slot1] || lq_is_lr_q[cand_slot1]) && c1_is_spec) begin
                $fatal(1, "[B1_ASSERTION FAILED] Lane 1 MMIO or LR load marked speculative!");
            end
        end
    end
`endif

endmodule

`endif // FURSOY_S1_LSU_QUEUES_SV
