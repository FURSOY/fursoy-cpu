// =============================================================================
// Fursoy Slice-3.5 Generic 2-Entry Skid Buffer (Breaks VALID and READY Paths)
// =============================================================================
`ifndef CL_FURSOY_AXI_SKID_SV
`define CL_FURSOY_AXI_SKID_SV

module cl_fursoy_axi_skid #(
    parameter int unsigned W = 64
) (
    input  logic         clk_i,
    input  logic         rst_n_i,
    input  logic         s_valid_i,
    output logic         s_ready_o,
    input  logic [W-1:0] s_data_i,
    output logic         m_valid_o,
    input  logic         m_ready_i,
    output logic [W-1:0] m_data_o
);
    logic         out_valid_q;
    logic [W-1:0] out_data_q;
    logic         skid_valid_q;
    logic [W-1:0] skid_data_q;

    assign m_valid_o = out_valid_q;
    assign m_data_o  = out_data_q;
    assign s_ready_o = !skid_valid_q;

    always_ff @(posedge clk_i) begin
        if (!rst_n_i) begin
            out_valid_q  <= 1'b0;
            out_data_q   <= '0;
            skid_valid_q <= 1'b0;
            skid_data_q  <= '0;
        end else begin
            if (!out_valid_q || m_ready_i) begin
                if (skid_valid_q) begin
                    out_valid_q  <= 1'b1;
                    out_data_q   <= skid_data_q;
                    skid_valid_q <= 1'b0;
                end else if (s_valid_i) begin
                    out_valid_q  <= 1'b1;
                    out_data_q   <= s_data_i;
                end else begin
                    out_valid_q  <= 1'b0;
                end
            end else if (s_valid_i && !skid_valid_q) begin
                skid_valid_q <= 1'b1;
                skid_data_q  <= s_data_i;
            end
        end
    end
endmodule

`endif // CL_FURSOY_AXI_SKID_SV
