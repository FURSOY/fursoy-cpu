// Lightweight lint-only mock for Xilinx UltraScale+ BUFG primitive.
// NEVER used in Vivado synthesis.
module BUFG (
    input  logic I,
    output logic O
);
    assign O = I;
endmodule
