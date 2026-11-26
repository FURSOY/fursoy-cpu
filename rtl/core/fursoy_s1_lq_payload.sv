`ifndef FURSOY_S1_LQ_PAYLOAD_SV
`define FURSOY_S1_LQ_PAYLOAD_SV

// =============================================================================
// Fursoy Slice-3A Load Queue Indexed Data & VA Payload Regfile (S3A-M1b)
// =============================================================================
// Reference: docs/architecture/slice3-v1.md Section 3.1.3
//
// Isolates cold 64-bit load VA and 64-bit load result data storage from all
// LQ CAM/arbitration loops using per-slot generate flip-flops (zero Yosys
// $memwr/$mem2bits inference) and balanced one-hot OR-tree read muxes.
// =============================================================================

`include "fursoy_s1_pkg.sv"

module fursoy_s1_lq_payload
    import fursoy_s1_pkg::*;
(
    input  logic              clk_i,

    // VA Write Ports (AGU0 Load & AGU1 Load)
    input  logic              agu0_va_we_i,
    input  lq_idx_t           agu0_va_idx_i,
    input  logic [63:0]       agu0_va_data_i,

    input  logic              agu1_va_we_i,
    input  lq_idx_t           agu1_va_idx_i,
    input  logic [63:0]       agu1_va_data_i,

    // Result Data Write Ports (L1D Rsp 0/1, MSHR Refill, SLF Fwd 0/1, MMIO Comp)
    input  logic              l1d_rsp0_we_i,
    input  lq_idx_t           l1d_rsp0_idx_i,
    input  logic [63:0]       l1d_rsp0_data_i,

    input  logic              l1d_rsp1_we_i,
    input  lq_idx_t           l1d_rsp1_idx_i,
    input  logic [63:0]       l1d_rsp1_data_i,

    input  logic              mshr_we_i,
    input  lq_idx_t           mshr_idx_i,
    input  logic [63:0]       mshr_data_i,

    input  logic              fwd0_we_i,
    input  lq_idx_t           fwd0_idx_i,
    input  logic [63:0]       fwd0_data_i,

    input  logic              fwd1_we_i,
    input  lq_idx_t           fwd1_idx_i,
    input  logic [63:0]       fwd1_data_i,

    input  logic              mmio_we_i,
    input  lq_idx_t           mmio_idx_i,
    input  logic [63:0]       mmio_data_i,

    // Per-slot FLW indicator for NaN-boxing on L1D/MSHR writes
    input  logic [LQ_DEPTH-1:0] lq_is_flw_i,

    // Read Port 0: Completion Candidate L0 (returns VA on exception, else result)
    input  logic [LQ_DEPTH-1:0] rd_comp0_oh_i,
    input  logic                rd_comp0_is_exc_i,
    output logic [63:0]         rd_comp0_data_o,

    // Read Port 1: Completion Candidate L1 (returns VA on exception, else result)
    input  logic [LQ_DEPTH-1:0] rd_comp1_oh_i,
    input  logic                rd_comp1_is_exc_i,
    output logic [63:0]         rd_comp1_data_o,

    // Read Port 2: MMIO Load Candidate VA (at ROB head)
    input  logic [LQ_DEPTH-1:0] rd_mmio_oh_i,
    output logic [63:0]         rd_mmio_va_o,

    // Read Port 3: TRT Delivery VA Low Bits [11:0]
    input  lq_idx_t             rd_trt_idx_i,
    output logic [11:0]         rd_trt_va_low_o
);

    logic [63:0] lq_va_q     [LQ_DEPTH];
    logic [63:0] lq_result_q [LQ_DEPTH];

    genvar l;
    generate
        for (l = 0; l < LQ_DEPTH; l++) begin : gen_lq_pay
            localparam lq_idx_t L_IDX = lq_idx_t'(l);

            always_ff @(posedge clk_i) begin
                // VA updates (AGU0, AGU1 are mutually exclusive per slot)
                if (agu1_va_we_i && (agu1_va_idx_i == L_IDX)) begin
                    lq_va_q[l] <= agu1_va_data_i;
                end else if (agu0_va_we_i && (agu0_va_idx_i == L_IDX)) begin
                    lq_va_q[l] <= agu0_va_data_i;
                end

                // Result data updates (mutually exclusive completion sources per slot)
                if (mmio_we_i && (mmio_idx_i == L_IDX)) begin
                    lq_result_q[l] <= mmio_data_i;
                end else if (fwd1_we_i && (fwd1_idx_i == L_IDX)) begin
                    lq_result_q[l] <= fwd1_data_i;
                end else if (fwd0_we_i && (fwd0_idx_i == L_IDX)) begin
                    lq_result_q[l] <= fwd0_data_i;
                end else if (mshr_we_i && (mshr_idx_i == L_IDX)) begin
                    lq_result_q[l] <= lq_is_flw_i[l] ? {32'hFFFF_FFFF, mshr_data_i[31:0]} : mshr_data_i;
                end else if (l1d_rsp1_we_i && (l1d_rsp1_idx_i == L_IDX)) begin
                    lq_result_q[l] <= lq_is_flw_i[l] ? {32'hFFFF_FFFF, l1d_rsp1_data_i[31:0]} : l1d_rsp1_data_i;
                end else if (l1d_rsp0_we_i && (l1d_rsp0_idx_i == L_IDX)) begin
                    lq_result_q[l] <= lq_is_flw_i[l] ? {32'hFFFF_FFFF, l1d_rsp0_data_i[31:0]} : l1d_rsp0_data_i;
                end
            end
        end
    endgenerate

    // Balanced 16:1 One-Hot OR-Tree Read Muxes
    logic [63:0] comp0_res_mux, comp0_va_mux;
    logic [63:0] comp1_res_mux, comp1_va_mux;
    logic [63:0] mmio_va_mux;
    logic [11:0] trt_va_low_mux;

    always_comb begin
        comp0_res_mux = 64'd0;
        comp0_va_mux  = 64'd0;
        comp1_res_mux = 64'd0;
        comp1_va_mux  = 64'd0;
        mmio_va_mux   = 64'd0;
        for (int i = 0; i < LQ_DEPTH; i++) begin
            comp0_res_mux = comp0_res_mux | ({64{rd_comp0_oh_i[i]}} & lq_result_q[i]);
            comp0_va_mux  = comp0_va_mux  | ({64{rd_comp0_oh_i[i]}} & lq_va_q[i]);
            comp1_res_mux = comp1_res_mux | ({64{rd_comp1_oh_i[i]}} & lq_result_q[i]);
            comp1_va_mux  = comp1_va_mux  | ({64{rd_comp1_oh_i[i]}} & lq_va_q[i]);
            mmio_va_mux   = mmio_va_mux   | ({64{rd_mmio_oh_i[i]}}  & lq_va_q[i]);
        end

        case (rd_trt_idx_i)
            4'd0:  trt_va_low_mux = lq_va_q[0][11:0];
            4'd1:  trt_va_low_mux = lq_va_q[1][11:0];
            4'd2:  trt_va_low_mux = lq_va_q[2][11:0];
            4'd3:  trt_va_low_mux = lq_va_q[3][11:0];
            4'd4:  trt_va_low_mux = lq_va_q[4][11:0];
            4'd5:  trt_va_low_mux = lq_va_q[5][11:0];
            4'd6:  trt_va_low_mux = lq_va_q[6][11:0];
            4'd7:  trt_va_low_mux = lq_va_q[7][11:0];
            4'd8:  trt_va_low_mux = lq_va_q[8][11:0];
            4'd9:  trt_va_low_mux = lq_va_q[9][11:0];
            4'd10: trt_va_low_mux = lq_va_q[10][11:0];
            4'd11: trt_va_low_mux = lq_va_q[11][11:0];
            4'd12: trt_va_low_mux = lq_va_q[12][11:0];
            4'd13: trt_va_low_mux = lq_va_q[13][11:0];
            4'd14: trt_va_low_mux = lq_va_q[14][11:0];
            default: trt_va_low_mux = lq_va_q[15][11:0];
        endcase
    end

    assign rd_comp0_data_o = rd_comp0_is_exc_i ? comp0_va_mux : comp0_res_mux;
    assign rd_comp1_data_o = rd_comp1_is_exc_i ? comp1_va_mux : comp1_res_mux;
    assign rd_mmio_va_o    = mmio_va_mux;
    assign rd_trt_va_low_o = trt_va_low_mux;

endmodule

`endif // FURSOY_S1_LQ_PAYLOAD_SV
