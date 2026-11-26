`ifndef FURSOY_S1_SQ_PAYLOAD_SV
`define FURSOY_S1_SQ_PAYLOAD_SV

// =============================================================================
// Fursoy Slice-3A Store Queue Indexed Data & VA Payload Regfile (S3A-M1b)
// =============================================================================
// Reference: docs/architecture/slice3-v1.md Section 3.1.3
//
// Isolates 64-bit store data and 64-bit store VA storage from all SQ CAM /
// arbitration loops using per-slot generate flip-flops (zero Yosys $memwr /
// $mem2bits inference) and balanced 16:1 read muxes.
// =============================================================================

`include "fursoy_s1_pkg.sv"

module fursoy_s1_sq_payload
    import fursoy_s1_pkg::*;
(
    input  logic              clk_i,

    // Async WB Snoop Capture (per-slot pre-decoded enable + flat 3-bit source sel)
    // Source encoding: 0=wb0, 1=wb1, 2=wb2, 3=wb3, 4=wb0_fp, 5=p2_fp, 6=p3_fp
    input  logic [SQ_DEPTH-1:0]   snoop_we_i,
    input  logic [SQ_DEPTH*3-1:0] snoop_sel_flat_i,
    input  logic [63:0]         wb0_data_i,
    input  logic [63:0]         wb1_data_i,
    input  logic [63:0]         wb2_data_i,
    input  logic [63:0]         wb3_data_i,
    input  logic [63:0]         wb0_fp_data_i,
    input  logic [63:0]         p2_fp_data_i,
    input  logic [63:0]         p3_fp_data_i,

    // AGU0 Store VA Delivery
    input  logic              agu_va_we_i,
    input  sq_idx_t           agu_va_idx_i,
    input  logic [63:0]       agu_va_data_i,

    // AMO RMW Computed New Value Write (at sq_drain_head_q)
    input  logic              amo_data_we_i,
    input  sq_idx_t           amo_data_idx_i,
    input  logic [63:0]       amo_data_val_i,

    // Dispatch Allocation Writes (Slot 0 & Slot 1)
    input  logic              alloc0_data_we_i,
    input  logic              alloc0_va_zero_i,
    input  sq_idx_t           alloc0_idx_i,
    input  logic [63:0]       alloc0_data_i,

    input  logic              alloc1_data_we_i,
    input  logic              alloc1_va_zero_i,
    input  sq_idx_t           alloc1_idx_i,
    input  logic [63:0]       alloc1_data_i,

    // Read Port 0: SLF Forward Lane 0 (One-Hot Youngest SQ)
    input  logic [SQ_DEPTH-1:0] rd_fwd0_oh_i,
    output logic [63:0]         rd_fwd0_data_o,
    output logic [2:0]          rd_fwd0_va_low_o,

    // Read Port 1: SLF Forward Lane 1 (One-Hot Youngest SQ)
    input  logic [SQ_DEPTH-1:0] rd_fwd1_oh_i,
    output logic [63:0]         rd_fwd1_data_o,
    output logic [2:0]          rd_fwd1_va_low_o,

    // Read Port 2: SQ Drain Head (One-Hot — Drain / SC Acquire / AMO RMW / MMIO Store)
    input  logic [SQ_DEPTH-1:0] rd_drain_oh_i,
    output logic [63:0]         rd_drain_data_o,
    output logic [63:0]         rd_drain_va_o,

    // Read Port 3: Completion Store Candidate VA (Faulting Store tval)
    input  logic [SQ_DEPTH-1:0] rd_comp_oh_i,
    output logic [63:0]         rd_comp_va_o,

    // Read Port 4: TRT Store Delivery VA Low Bits [11:0]
    input  sq_idx_t             rd_trt_idx_i,
    output logic [11:0]         rd_trt_va_low_o
);

    logic [63:0] sq_data_q [SQ_DEPTH];
    logic [63:0] sq_va_q   [SQ_DEPTH];

    function automatic logic [63:0] mux_wb_src(
        input logic [2:0]  sel,
        input logic [63:0] d0,
        input logic [63:0] d1,
        input logic [63:0] d2,
        input logic [63:0] d3,
        input logic [63:0] d4,
        input logic [63:0] d5,
        input logic [63:0] d6
    );
        case (sel)
            3'd0:    return d0;
            3'd1:    return d1;
            3'd2:    return d2;
            3'd3:    return d3;
            3'd4:    return d4;
            3'd5:    return d5;
            default: return d6;
        endcase
    endfunction

    genvar s;
    generate
        for (s = 0; s < SQ_DEPTH; s++) begin : gen_sq_pay
            localparam sq_idx_t S_IDX = sq_idx_t'(s);

            always_ff @(posedge clk_i) begin
                // Data writes: new allocation > AMO RMW > async WB snoop
                if (alloc1_data_we_i && (alloc1_idx_i == S_IDX)) begin
                    sq_data_q[s] <= alloc1_data_i;
                end else if (alloc0_data_we_i && (alloc0_idx_i == S_IDX)) begin
                    sq_data_q[s] <= alloc0_data_i;
                end else if (amo_data_we_i && (amo_data_idx_i == S_IDX)) begin
                    sq_data_q[s] <= amo_data_val_i;
                end else if (snoop_we_i[s]) begin
                    sq_data_q[s] <= mux_wb_src(
                        snoop_sel_flat_i[s*3 +: 3],
                        wb0_data_i, wb1_data_i, wb2_data_i, wb3_data_i,
                        wb0_fp_data_i, p2_fp_data_i, p3_fp_data_i
                    );
                end

                // VA writes: new fence zero > AGU0 store VA
                if ((alloc1_va_zero_i && (alloc1_idx_i == S_IDX)) ||
                    (alloc0_va_zero_i && (alloc0_idx_i == S_IDX))) begin
                    sq_va_q[s] <= 64'd0;
                end else if (agu_va_we_i && (agu_va_idx_i == S_IDX)) begin
                    sq_va_q[s] <= agu_va_data_i;
                end
            end
        end
    endgenerate

    // Balanced 16:1 Read Muxes
    logic [63:0] fwd0_data_mux, fwd1_data_mux, comp_va_mux;
    logic [2:0]  fwd0_va_low_mux, fwd1_va_low_mux;
    logic [63:0] drain_data_mux, drain_va_mux;
    logic [11:0] trt_va_low_mux;

    always_comb begin
        fwd0_data_mux   = 64'd0;
        fwd0_va_low_mux = 3'd0;
        fwd1_data_mux   = 64'd0;
        fwd1_va_low_mux = 3'd0;
        comp_va_mux     = 64'd0;
        drain_data_mux  = 64'd0;
        drain_va_mux    = 64'd0;
        for (int i = 0; i < SQ_DEPTH; i++) begin
            fwd0_data_mux   = fwd0_data_mux   | ({64{rd_fwd0_oh_i[i]}}  & sq_data_q[i]);
            fwd0_va_low_mux = fwd0_va_low_mux | ({3{rd_fwd0_oh_i[i]}}   & sq_va_q[i][2:0]);
            fwd1_data_mux   = fwd1_data_mux   | ({64{rd_fwd1_oh_i[i]}}  & sq_data_q[i]);
            fwd1_va_low_mux = fwd1_va_low_mux | ({3{rd_fwd1_oh_i[i]}}   & sq_va_q[i][2:0]);
            drain_data_mux  = drain_data_mux  | ({64{rd_drain_oh_i[i]}} & sq_data_q[i]);
            drain_va_mux    = drain_va_mux    | ({64{rd_drain_oh_i[i]}} & sq_va_q[i]);
            comp_va_mux     = comp_va_mux     | ({64{rd_comp_oh_i[i]}}  & sq_va_q[i]);
        end

        case (rd_trt_idx_i)
            4'd0:  trt_va_low_mux = sq_va_q[0][11:0];
            4'd1:  trt_va_low_mux = sq_va_q[1][11:0];
            4'd2:  trt_va_low_mux = sq_va_q[2][11:0];
            4'd3:  trt_va_low_mux = sq_va_q[3][11:0];
            4'd4:  trt_va_low_mux = sq_va_q[4][11:0];
            4'd5:  trt_va_low_mux = sq_va_q[5][11:0];
            4'd6:  trt_va_low_mux = sq_va_q[6][11:0];
            4'd7:  trt_va_low_mux = sq_va_q[7][11:0];
            4'd8:  trt_va_low_mux = sq_va_q[8][11:0];
            4'd9:  trt_va_low_mux = sq_va_q[9][11:0];
            4'd10: trt_va_low_mux = sq_va_q[10][11:0];
            4'd11: trt_va_low_mux = sq_va_q[11][11:0];
            4'd12: trt_va_low_mux = sq_va_q[12][11:0];
            4'd13: trt_va_low_mux = sq_va_q[13][11:0];
            4'd14: trt_va_low_mux = sq_va_q[14][11:0];
            default: trt_va_low_mux = sq_va_q[15][11:0];
        endcase
    end

    assign rd_fwd0_data_o   = fwd0_data_mux;
    assign rd_fwd0_va_low_o = fwd0_va_low_mux;
    assign rd_fwd1_data_o   = fwd1_data_mux;
    assign rd_fwd1_va_low_o = fwd1_va_low_mux;
    assign rd_drain_data_o  = drain_data_mux;
    assign rd_drain_va_o    = drain_va_mux;
    assign rd_comp_va_o     = comp_va_mux;
    assign rd_trt_va_low_o  = trt_va_low_mux;

endmodule

`endif // FURSOY_S1_SQ_PAYLOAD_SV
