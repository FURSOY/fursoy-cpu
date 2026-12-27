`ifndef FURSOY_S1_RVC_EXPAND_SV
`define FURSOY_S1_RVC_EXPAND_SV

// =============================================================================
// Fursoy Slice-3B (S3B-M1) RV64C (Zca + Zcd) 16-Bit Compressed Expander
// =============================================================================
// Purely combinational 16-bit -> 32-bit RV64DC expander compliant with the
// RISC-V Unprivileged ISA Specification ("C" Standard Extension, RV64 + D):
// - Quadrants C0 (2'b00), C1 (2'b01), and C2 (2'b10).
// - Includes Zcd double-precision FP loads/stores (C.FLD, C.FSD, C.FLDSP, C.FSDSP).
// - Expands all architectural HINTs cleanly to benign 32-bit no-op equivalents.
// - Flags every reserved / illegal 16-bit encoding via illegal_o = 1'b1
//   (including 16'h0000, C.ADDI4SPN nzuimm=0, C.ADDI16SP nzimm=0, C.LUI nzimm=0,
//   C.ADDIW rd=0, C.LWSP rd=0, C.LDSP rd=0, C.JR rs1=0, and all reserved opcodes).
// Reference: docs/architecture/slice3-v1.md §4.1 (S3B-M1)
// =============================================================================

module fursoy_s1_rvc_expand (
    input  logic [15:0] inst16_i,
    output logic [31:0] inst32_o,
    output logic        illegal_o,
    output logic        is_rvc_o
);

    wire [1:0] op     = inst16_i[1:0];
    wire [2:0] funct3 = inst16_i[15:13];
    wire [4:0] rd     = inst16_i[11:7];
    wire [4:0] rs1    = inst16_i[11:7];
    wire [4:0] rs2    = inst16_i[6:2];
    wire [4:0] rd_p   = {2'b01, inst16_i[4:2]};
    wire [4:0] rs1_p  = {2'b01, inst16_i[9:7]};
    wire [4:0] rs2_p  = {2'b01, inst16_i[4:2]};

    assign is_rvc_o = (op != 2'b11);

    always_comb begin
        logic [11:0] uimm_addi4spn;
        logic [11:0] uimm_lw_sw;
        logic [11:0] uimm_ld_sd;
        logic [11:0] uimm_lwsp;
        logic [11:0] uimm_ldsp;
        logic [11:0] uimm_swsp;
        logic [11:0] uimm_sdsp;
        logic [11:0] imm_ci;
        logic [11:0] imm_addi16sp;
        logic [19:0] imm_lui;
        logic [5:0]  shamt6;
        logic [20:1] imm_cj;
        logic [12:1] imm_cb;

        uimm_addi4spn = {2'b00, inst16_i[10:7], inst16_i[12:11], inst16_i[5], inst16_i[6], 2'b00};
        uimm_lw_sw    = {5'b00000, inst16_i[5], inst16_i[12:10], inst16_i[6], 2'b00};
        uimm_ld_sd    = {4'b0000, inst16_i[6:5], inst16_i[12:10], 3'b000};
        uimm_lwsp     = {4'b0000, inst16_i[3:2], inst16_i[12], inst16_i[6:4], 2'b00};
        uimm_ldsp     = {3'b000, inst16_i[4:2], inst16_i[12], inst16_i[6:5], 3'b000};
        uimm_swsp     = {4'b0000, inst16_i[8:7], inst16_i[12:9], 2'b00};
        uimm_sdsp     = {3'b000, inst16_i[9:7], inst16_i[12:10], 3'b000};

        imm_ci        = {{7{inst16_i[12]}}, inst16_i[6:2]};
        imm_addi16sp  = {{3{inst16_i[12]}}, inst16_i[4:3], inst16_i[5], inst16_i[2], inst16_i[6], 4'b0000};
        imm_lui       = {{15{inst16_i[12]}}, inst16_i[6:2]};
        shamt6        = {inst16_i[12], inst16_i[6:2]};

        imm_cj        = {{9{inst16_i[12]}}, inst16_i[12], inst16_i[8], inst16_i[10:9],
                         inst16_i[6], inst16_i[7], inst16_i[2], inst16_i[11], inst16_i[5:3]};
        imm_cb        = {{4{inst16_i[12]}}, inst16_i[12], inst16_i[6:5], inst16_i[2],
                         inst16_i[11:10], inst16_i[4:3]};

        inst32_o  = 32'd0;
        illegal_o = 1'b0;

        case (op)
            // =================================================================
            // Quadrant 0 (op = 2'b00)
            // =================================================================
            2'b00: begin
                case (funct3)
                    // C.ADDI4SPN: addi rd', x2, nzuimm (nzuimm == 0 is illegal, incl. 16'h0000)
                    3'b000: begin
                        if (inst16_i[12:5] == 8'd0) begin
                            illegal_o = 1'b1;
                        end else begin
                            inst32_o = {uimm_addi4spn, 5'd2, 3'b000, rd_p, 7'b0010011};
                        end
                    end

                    // C.FLD (Zcd): fld f_rd', uimm(rs1')
                    3'b001: inst32_o = {uimm_ld_sd, rs1_p, 3'b011, rd_p, 7'b0000111};

                    // C.LW: lw rd', uimm(rs1')
                    3'b010: inst32_o = {uimm_lw_sw, rs1_p, 3'b010, rd_p, 7'b0000011};

                    // C.LD (RV64): ld rd', uimm(rs1')
                    3'b011: inst32_o = {uimm_ld_sd, rs1_p, 3'b011, rd_p, 7'b0000011};

                    // Zcb (S4-M3): C.LBU, C.LHU, C.LH, C.SB, C.SH
                    3'b100: begin
                        logic [11:0] uimm_zcb_b;
                        logic [11:0] uimm_zcb_h;
                        uimm_zcb_b = {10'd0, inst16_i[5], inst16_i[6]};
                        uimm_zcb_h = {10'd0, inst16_i[5], 1'b0};
                        case (inst16_i[12:10])
                            3'b000: inst32_o = {uimm_zcb_b, rs1_p, 3'b100, rd_p, 7'b0000011}; // C.LBU
                            3'b001: begin
                                if (inst16_i[6] == 1'b0)
                                    inst32_o = {uimm_zcb_h, rs1_p, 3'b101, rd_p, 7'b0000011}; // C.LHU
                                else
                                    inst32_o = {uimm_zcb_h, rs1_p, 3'b001, rd_p, 7'b0000011}; // C.LH
                            end
                            3'b010: inst32_o = {uimm_zcb_b[11:5], rs2_p, rs1_p, 3'b000, uimm_zcb_b[4:0], 7'b0100011}; // C.SB
                            3'b011: begin
                                if (inst16_i[6] == 1'b0)
                                    inst32_o = {uimm_zcb_h[11:5], rs2_p, rs1_p, 3'b001, uimm_zcb_h[4:0], 7'b0100011}; // C.SH
                                else
                                    illegal_o = 1'b1; // Reserved
                            end
                            default: illegal_o = 1'b1; // Reserved
                        endcase
                    end

                    // C.FSD (Zcd): fsd f_rs2', uimm(rs1')
                    3'b101: inst32_o = {uimm_ld_sd[11:5], rs2_p, rs1_p, 3'b011, uimm_ld_sd[4:0], 7'b0100111};

                    // C.SW: sw rs2', uimm(rs1')
                    3'b110: inst32_o = {uimm_lw_sw[11:5], rs2_p, rs1_p, 3'b010, uimm_lw_sw[4:0], 7'b0100011};

                    // C.SD (RV64): sd rs2', uimm(rs1')
                    3'b111: inst32_o = {uimm_ld_sd[11:5], rs2_p, rs1_p, 3'b011, uimm_ld_sd[4:0], 7'b0100011};
                endcase
            end

            // =================================================================
            // Quadrant 1 (op = 2'b01)
            // =================================================================
            2'b01: begin
                case (funct3)
                    // C.NOP / C.ADDI (rd=0 or imm=0 are legal NOP/HINTs)
                    3'b000: inst32_o = {imm_ci, rd, 3'b000, rd, 7'b0010011};

                    // C.ADDIW (RV64): addiw rd, rd, imm (rd == 0 is reserved/illegal)
                    3'b001: begin
                        if (rd == 5'd0) begin
                            illegal_o = 1'b1;
                        end else begin
                            inst32_o = {imm_ci, rd, 3'b000, rd, 7'b0011011};
                        end
                    end

                    // C.LI: addi rd, x0, imm (rd == 0 is legal HINT)
                    3'b010: inst32_o = {imm_ci, 5'd0, 3'b000, rd, 7'b0010011};

                    // C.ADDI16SP (rd == 2) / C.LUI (rd != 2; rd == 0 is legal HINT if nzimm != 0)
                    3'b011: begin
                        if ({inst16_i[12], inst16_i[6:2]} == 6'd0) begin
                            illegal_o = 1'b1;
                        end else if (rd == 5'd2) begin
                            inst32_o = {imm_addi16sp, 5'd2, 3'b000, 5'd2, 7'b0010011};
                        end else begin
                            inst32_o = {imm_lui, rd, 7'b0110111};
                        end
                    end

                    // C.SRLI / C.SRAI / C.ANDI / C.SUB / C.XOR / C.OR / C.AND / C.SUBW / C.ADDW
                    3'b100: begin
                        case (inst16_i[11:10])
                            // C.SRLI (RV64: shamt6 == 0 is legal HINT)
                            2'b00: inst32_o = {6'b000000, shamt6, rs1_p, 3'b101, rs1_p, 7'b0010011};

                            // C.SRAI (RV64: shamt6 == 0 is legal HINT)
                            2'b01: inst32_o = {6'b010000, shamt6, rs1_p, 3'b101, rs1_p, 7'b0010011};

                            // C.ANDI
                            2'b10: inst32_o = {imm_ci, rs1_p, 3'b111, rs1_p, 7'b0010011};

                            // Register-register ALU ops
                            2'b11: begin
                                case ({inst16_i[12], inst16_i[6:5]})
                                    3'b000: inst32_o  = {7'b0100000, rs2_p, rs1_p, 3'b000, rs1_p, 7'b0110011}; // C.SUB
                                    3'b001: inst32_o  = {7'b0000000, rs2_p, rs1_p, 3'b100, rs1_p, 7'b0110011}; // C.XOR
                                    3'b010: inst32_o  = {7'b0000000, rs2_p, rs1_p, 3'b110, rs1_p, 7'b0110011}; // C.OR
                                    3'b011: inst32_o  = {7'b0000000, rs2_p, rs1_p, 3'b111, rs1_p, 7'b0110011}; // C.AND
                                    3'b100: inst32_o  = {7'b0100000, rs2_p, rs1_p, 3'b000, rs1_p, 7'b0111011}; // C.SUBW
                                    3'b101: inst32_o  = {7'b0000000, rs2_p, rs1_p, 3'b000, rs1_p, 7'b0111011}; // C.ADDW
                                    // Zcb (S4-M3): C.MUL and unary ZEXT/SEXT/NOT
                                    3'b110: inst32_o  = {7'b0000001, rs2_p, rs1_p, 3'b000, rs1_p, 7'b0110011}; // C.MUL
                                    3'b111: begin
                                        case (inst16_i[4:2])
                                            3'b000: inst32_o  = {12'h0FF, rs1_p, 3'b111, rs1_p, 7'b0010011};                  // C.ZEXT.B -> andi rd', rd', 255
                                            3'b001: inst32_o  = {7'b0110000, 5'b00100, rs1_p, 3'b001, rs1_p, 7'b0010011};     // C.SEXT.B -> sext.b rd', rd'
                                            3'b010: inst32_o  = {7'b0000100, 5'b00000, rs1_p, 3'b100, rs1_p, 7'b0111011};     // C.ZEXT.H -> zext.h rd', rd' (RV64)
                                            3'b011: inst32_o  = {7'b0110000, 5'b00101, rs1_p, 3'b001, rs1_p, 7'b0010011};     // C.SEXT.H -> sext.h rd', rd'
                                            3'b100: inst32_o  = {7'b0000100, 5'b00000, rs1_p, 3'b000, rs1_p, 7'b0111011};     // C.ZEXT.W -> add.uw rd', rd', x0
                                            3'b101: inst32_o  = {12'hFFF, rs1_p, 3'b100, rs1_p, 7'b0010011};                  // C.NOT    -> xori rd', rd', -1
                                            default: illegal_o = 1'b1; // 3'b110, 3'b111 reserved
                                        endcase
                                    end
                                    default: illegal_o = 1'b1;
                                endcase
                            end
                        endcase
                    end

                    // C.J: jal x0, offset
                    3'b101: inst32_o = {imm_cj[20], imm_cj[10:1], imm_cj[11], imm_cj[19:12], 5'd0, 7'b1101111};

                    // C.BEQZ: beq rs1', x0, offset
                    3'b110: inst32_o = {imm_cb[12], imm_cb[10:5], 5'd0, rs1_p, 3'b000, imm_cb[4:1], imm_cb[11], 7'b1100011};

                    // C.BNEZ: bne rs1', x0, offset
                    3'b111: inst32_o = {imm_cb[12], imm_cb[10:5], 5'd0, rs1_p, 3'b001, imm_cb[4:1], imm_cb[11], 7'b1100011};
                endcase
            end

            // =================================================================
            // Quadrant 2 (op = 2'b10)
            // =================================================================
            2'b10: begin
                case (funct3)
                    // C.SLLI (RV64: rd=0 or shamt6=0 are legal HINTs)
                    3'b000: inst32_o = {6'b000000, shamt6, rd, 3'b001, rd, 7'b0010011};

                    // C.FLDSP (Zcd): fld f_rd, uimm(x2) (f0 is legal!)
                    3'b001: inst32_o = {uimm_ldsp, 5'd2, 3'b011, rd, 7'b0000111};

                    // C.LWSP: lw rd, uimm(x2) (rd == 0 is reserved/illegal)
                    3'b010: begin
                        if (rd == 5'd0) begin
                            illegal_o = 1'b1;
                        end else begin
                            inst32_o = {uimm_lwsp, 5'd2, 3'b010, rd, 7'b0000011};
                        end
                    end

                    // C.LDSP (RV64): ld rd, uimm(x2) (rd == 0 is reserved/illegal)
                    3'b011: begin
                        if (rd == 5'd0) begin
                            illegal_o = 1'b1;
                        end else begin
                            inst32_o = {uimm_ldsp, 5'd2, 3'b011, rd, 7'b0000011};
                        end
                    end

                    // C.JR / C.MV / C.EBREAK / C.JALR / C.ADD
                    3'b100: begin
                        if (inst16_i[12] == 1'b0) begin
                            if (rs2 == 5'd0) begin
                                if (rs1 == 5'd0) begin
                                    illegal_o = 1'b1; // Reserved
                                end else begin
                                    inst32_o = {12'd0, rs1, 3'b000, 5'd0, 7'b1100111}; // C.JR
                                end
                            end else begin
                                inst32_o = {7'b0000000, rs2, 5'd0, 3'b000, rd, 7'b0110011}; // C.MV (rd=0 HINT)
                            end
                        end else begin
                            if (rs2 == 5'd0) begin
                                if (rs1 == 5'd0) begin
                                    inst32_o = 32'h0010_0073; // C.EBREAK
                                end else begin
                                    inst32_o = {12'd0, rs1, 3'b000, 5'd1, 7'b1100111}; // C.JALR
                                end
                            end else begin
                                inst32_o = {7'b0000000, rs2, rd, 3'b000, rd, 7'b0110011}; // C.ADD (rd=0 HINT)
                            end
                        end
                    end

                    // C.FSDSP (Zcd): fsd f_rs2, uimm(x2)
                    3'b101: inst32_o = {uimm_sdsp[11:5], rs2, 5'd2, 3'b011, uimm_sdsp[4:0], 7'b0100111};

                    // C.SWSP: sw rs2, uimm(x2)
                    3'b110: inst32_o = {uimm_swsp[11:5], rs2, 5'd2, 3'b010, uimm_swsp[4:0], 7'b0100011};

                    // C.SDSP (RV64): sd rs2, uimm(x2)
                    3'b111: inst32_o = {uimm_sdsp[11:5], rs2, 5'd2, 3'b011, uimm_sdsp[4:0], 7'b0100011};
                endcase
            end

            // Quadrant 3 (op = 2'b11): 32-bit uncompressed instruction (not RVC)
            default: begin
                illegal_o = 1'b1;
                inst32_o  = 32'd0;
            end
        endcase
    end

endmodule

`endif // FURSOY_S1_RVC_EXPAND_SV
