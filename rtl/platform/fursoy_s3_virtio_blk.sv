`ifndef FURSOY_S3_VIRTIO_BLK_SV
`define FURSOY_S3_VIRTIO_BLK_SV

// =============================================================================
// Fursoy Slice-3B Coherent VirtIO-blk MMIO v2 Controller (S3B-M3a)
// =============================================================================
// Specification authority:
//   - docs/architecture/slice3-v1.md §2 (I3, I6), §4.3, §5
//   - OASIS VirtIO 1.1+ MMIO v2 (§4.2.2) & Block Device (§5.2)
//
// Features:
//   - VirtIO MMIO v2 register aperture (4 KiB @ 0x1000_1000, PLIC IRQ 2).
//   - MagicValue=0x74726976, Version=2, DeviceID=2 (Block), VendorID="FURS".
//   - Features: VIRTIO_F_VERSION_1 (bit 32), VIRTIO_BLK_F_BLK_SIZE (bit 6, 512B),
//     VIRTIO_BLK_F_FLUSH (bit 9).
//   - Split virtqueue (QueueNumMax = 64, power-of-2 mask -> 0 % / / *).
//   - Supports VIRTIO_BLK_T_IN (0), VIRTIO_BLK_T_OUT (1), VIRTIO_BLK_T_FLUSH (4),
//     VIRTIO_BLK_T_GET_ID (8), multi-descriptor chaining (NEXT/WRITE), arbitrary
//     byte alignment (fast 1-cycle 64B aligned path + byte-granular unaligned path),
//     strict DRAM bounds enforcement (IOERR), and safe Status=0 reset.
//   - Issues ALL memory accesses through fursoy_s2_coherence_mgr's coherent DMA
//     port (64B lines + 64-bit byte strobe) and talks to a synthesizable 64B-beat
//     backing-store sector interface exposed at fursoy_s2_soc.
// =============================================================================

module fursoy_s3_virtio_blk #(
    parameter logic [63:0] BASE_ADDR      = 64'h0000_0000_1000_1000,
    parameter logic [63:0] DRAM_BASE_ADDR = 64'h0000_0000_8000_0000,
    parameter logic [63:0] DRAM_SIZE      = 64'h0000_0000_1000_0000 // 256 MB
) (
    input  logic         clk_i,
    input  logic         rst_i,

    // Platform MMIO Slave Interface (from fursoy_s2_mmio_xbar)
    input  logic         req_valid_i,
    output logic         req_ready_o,
    input  logic         req_store_i,
    input  logic [63:0]  req_addr_i,
    input  logic [2:0]   req_size_i,
    input  logic [63:0]  req_store_data_i,
    output logic         rsp_valid_o,
    input  logic         rsp_ready_i,
    output logic [63:0]  rsp_data_o,
    output logic         rsp_error_o,
    output logic         access_error_o,

    // Active-High Level Interrupt Output (to PLIC Source 2)
    output logic         irq_o,

    // Coherent DMA Master Interface (to fursoy_s2_coherence_mgr)
    output logic         dma_req_valid_o,
    output logic         dma_req_write_o,
    output logic [49:0]  dma_req_addr_o,
    output logic [511:0] dma_req_wdata_o,
    output logic [63:0]  dma_req_wstrb_o,
    input  logic         dma_req_ready_i,
    input  logic         dma_rsp_valid_i,
    input  logic [511:0] dma_rsp_rdata_i,
    input  logic         dma_rsp_error_i,

    // Synthesizable Host Backing-Store Sector Interface (64B beats, 8 beats = 512B sector)
    input  logic [63:0]  blk_capacity_sectors_i,
    output logic         blk_req_valid_o,
    output logic         blk_req_write_o,
    output logic         blk_req_flush_o,
    output logic [63:0]  blk_req_sector_o,
    output logic [2:0]   blk_req_beat_o,
    output logic [511:0] blk_req_wdata_o,
    input  logic         blk_req_ready_i,
    input  logic         blk_rsp_valid_i,
    input  logic [511:0] blk_rsp_rdata_i,
    input  logic         blk_rsp_error_i
);

    localparam logic [63:0] APERTURE_SIZE  = 64'h0000_0000_0000_1000;
    localparam logic [63:0] DRAM_END_ADDR  = DRAM_BASE_ADDR + DRAM_SIZE;

    localparam logic [31:0] VIRTIO_MAGIC   = 32'h7472_6976; // "virt"
    localparam logic [31:0] VIRTIO_VER     = 32'd2;
    localparam logic [31:0] VIRTIO_DEV_BLK = 32'd2;
    localparam logic [31:0] VIRTIO_VENDOR  = 32'h4655_5253; // "FURS"
    localparam logic [31:0] FEAT_LO        = 32'h0000_0240; // BLK_SIZE(6) | FLUSH(9)
    localparam logic [31:0] FEAT_HI        = 32'h0000_0001; // VERSION_1(32)
    localparam logic [31:0] QUEUE_NUM_MAX  = 32'd64;

    localparam logic [31:0] BLK_T_IN       = 32'd0;
    localparam logic [31:0] BLK_T_OUT      = 32'd1;
    localparam logic [31:0] BLK_T_FLUSH    = 32'd4;
    localparam logic [31:0] BLK_T_GET_ID   = 32'd8;

    localparam logic [7:0]  BLK_S_OK       = 8'd0;
    localparam logic [7:0]  BLK_S_IOERR    = 8'd1;
    localparam logic [7:0]  BLK_S_UNSUPP   = 8'd2;

    // 20-byte ASCII device ID "fursoy-vblk0" (NUL-padded)
    function automatic logic [7:0] get_dev_id_byte(input logic [4:0] idx);
        case (idx)
            5'd0:    return 8'h66; // 'f'
            5'd1:    return 8'h75; // 'u'
            5'd2:    return 8'h72; // 'r'
            5'd3:    return 8'h73; // 's'
            5'd4:    return 8'h6f; // 'o'
            5'd5:    return 8'h79; // 'y'
            5'd6:    return 8'h2d; // '-'
            5'd7:    return 8'h76; // 'v'
            5'd8:    return 8'h62; // 'b'
            5'd9:    return 8'h6c; // 'l'
            5'd10:   return 8'h6b; // 'k'
            5'd11:   return 8'h30; // '0'
            default: return 8'h00;
        endcase
    endfunction

    // Strict DRAM physical-address range validation (no 64-bit wraparound)
    function automatic logic range_in_dram(input logic [63:0] addr, input logic [31:0] len);
        logic [64:0] end_addr;
        end_addr = {1'b0, addr} + {33'd0, len};
        return (len != 32'd0) &&
               (addr >= DRAM_BASE_ADDR) &&
               (addr < DRAM_END_ADDR) &&
               !end_addr[64] &&
               (end_addr[63:0] <= DRAM_END_ADDR);
    endfunction

    // Balanced 6-stage binary-tree 64:1 byte selector (depth=6 MUX2, 500 MHz safe, zero $shiftx)
    function automatic logic [7:0] pick_byte64(input logic [511:0] line, input logic [5:0] off);
        logic [31:0][7:0] s1;
        logic [15:0][7:0] s2;
        logic [7:0][7:0]  s3;
        logic [3:0][7:0]  s4;
        logic [1:0][7:0]  s5;
        for (int i = 0; i < 32; i++) s1[i] = off[0] ? line[(2*i+1)*8 +: 8] : line[(2*i)*8 +: 8];
        for (int i = 0; i < 16; i++) s2[i] = off[1] ? s1[2*i+1] : s1[2*i];
        for (int i = 0; i < 8;  i++) s3[i] = off[2] ? s2[2*i+1] : s2[2*i];
        for (int i = 0; i < 4;  i++) s4[i] = off[3] ? s3[2*i+1] : s3[2*i];
        for (int i = 0; i < 2;  i++) s5[i] = off[4] ? s4[2*i+1] : s4[2*i];
        return off[5] ? s5[1] : s5[0];
    endfunction

    // Balanced 5-stage binary-tree 32:1 halfword selector (2B aligned, depth=5 MUX2)
    function automatic logic [15:0] pick_half32(input logic [511:0] line, input logic [4:0] off_hw);
        logic [15:0][15:0] s1;
        logic [7:0][15:0]  s2;
        logic [3:0][15:0]  s3;
        logic [1:0][15:0]  s4;
        for (int i = 0; i < 16; i++) s1[i] = off_hw[0] ? line[(2*i+1)*16 +: 16] : line[(2*i)*16 +: 16];
        for (int i = 0; i < 8;  i++) s2[i] = off_hw[1] ? s1[2*i+1] : s1[2*i];
        for (int i = 0; i < 4;  i++) s3[i] = off_hw[2] ? s2[2*i+1] : s2[2*i];
        for (int i = 0; i < 2;  i++) s4[i] = off_hw[3] ? s3[2*i+1] : s3[2*i];
        return off_hw[4] ? s4[1] : s4[0];
    endfunction

    // Pure-combinational 4:1 16-byte descriptor selector (16B aligned)
    function automatic logic [127:0] pick_desc4(input logic [511:0] line, input logic [1:0] off_d);
        case (off_d)
            2'd0:    return line[127:0];
            2'd1:    return line[255:128];
            2'd2:    return line[383:256];
            default: return line[511:384];
        endcase
    endfunction

    // =========================================================================
    // 1. VirtIO MMIO v2 Architectural Registers
    // =========================================================================
    logic [1:0]  dev_feat_sel_q;
    logic [3:0]  queue_sel_q;
    logic [7:0]  queue_num_q;     // Power-of-2 queue size (1..64)
    logic        queue_ready_q;
    logic [7:0]  status_q;
    logic        irq_used_q;
    logic        irq_cfg_q;
    logic [63:0] q_desc_q;
    logic [63:0] q_avail_q;
    logic [63:0] q_used_q;
    logic        notify_pend_q;
    logic        dev_reset_pend_q;
    logic        queue_stop_q;
    logic        reset_wait_dma_q;
    logic        reset_wait_blk_q;

    assign irq_o = irq_used_q || irq_cfg_q;

    // Power-of-2 queue index mask (e.g. queue_num=64 -> mask=6'h3f; queue_num=16 -> 6'h0f)
    wire [5:0] queue_mask = (queue_num_q != 8'd0) ? (queue_num_q[5:0] - 6'd1) : 6'd0;

    // MMIO response registers
    logic        rsp_valid_q;
    logic        rsp_error_q;
    logic [63:0] rsp_data_q;

    wire in_aperture   = (req_addr_i >= BASE_ADDR) && (req_addr_i < (BASE_ADDR + APERTURE_SIZE));
    wire [11:0] offset = req_addr_i[11:0];
    wire is_cfg_space  = (offset >= 12'h100) && (offset < 12'h200);
    wire is_ctrl_space = (offset < 12'h100);

    wire size_align_ctrl = (req_size_i == 3'd2) && (req_addr_i[1:0] == 2'b00);
    wire size_align_cfg  = (req_size_i == 3'd0) ||
                           ((req_size_i == 3'd1) && (req_addr_i[0] == 1'b0)) ||
                           ((req_size_i == 3'd2) && (req_addr_i[1:0] == 2'b00)) ||
                           ((req_size_i == 3'd3) && (req_addr_i[2:0] == 3'b000));
    wire valid_access    = in_aperture &&
                           ((is_ctrl_space && size_align_ctrl) ||
                            (is_cfg_space  && size_align_cfg && !req_store_i));

    wire [31:0] wdata_32 = req_addr_i[2] ? req_store_data_i[63:32] : req_store_data_i[31:0];

    assign req_ready_o    = !rsp_valid_q && !queue_stop_q;
    wire   req_fire       = req_valid_i && req_ready_o;
    assign access_error_o = req_fire && !valid_access;

    assign rsp_valid_o    = rsp_valid_q;
    assign rsp_error_o    = rsp_error_q;
    assign rsp_data_o     = rsp_data_q;

    // MMIO Read Data Mux
    logic [31:0] ctrl_rdata32;
    logic [31:0] cfg_rdata32;

    always_comb begin
        ctrl_rdata32 = 32'd0;
        case ({offset[11:2], 2'b00})
            12'h000: ctrl_rdata32 = VIRTIO_MAGIC;
            12'h004: ctrl_rdata32 = VIRTIO_VER;
            12'h008: ctrl_rdata32 = VIRTIO_DEV_BLK;
            12'h00C: ctrl_rdata32 = VIRTIO_VENDOR;
            12'h010: ctrl_rdata32 = (dev_feat_sel_q == 2'd0) ? FEAT_LO :
                                    (dev_feat_sel_q == 2'd1) ? FEAT_HI : 32'd0;
            12'h034: ctrl_rdata32 = (queue_sel_q == 4'd0) ? QUEUE_NUM_MAX : 32'd0;
            12'h044: ctrl_rdata32 = (queue_sel_q == 4'd0) ? {31'd0, queue_ready_q} : 32'd0;
            12'h060: ctrl_rdata32 = {30'd0, irq_cfg_q, irq_used_q};
            12'h070: ctrl_rdata32 = {24'd0, status_q};
            12'h0FC: ctrl_rdata32 = 32'd0; // ConfigGeneration
            default: ctrl_rdata32 = 32'd0;
        endcase

        cfg_rdata32 = 32'd0;
        case ({offset[11:2], 2'b00})
            12'h100: cfg_rdata32 = blk_capacity_sectors_i[31:0];
            12'h104: cfg_rdata32 = blk_capacity_sectors_i[63:32];
            12'h108: cfg_rdata32 = 32'd0;   // size_max
            12'h10C: cfg_rdata32 = 32'd16;  // seg_max
            12'h110: cfg_rdata32 = 32'd0;   // geometry
            12'h114: cfg_rdata32 = 32'd512; // blk_size
            default: cfg_rdata32 = 32'd0;
        endcase
    end

    // =========================================================================
    // 2. Split-Virtqueue Coherent DMA Engine State
    // =========================================================================
    typedef enum logic [4:0] {
        ST_IDLE           = 5'd0,
        ST_RD_AVAIL_IDX   = 5'd1,
        ST_RD_AVAIL_IDX_W = 5'd2,
        ST_RD_AVAIL_RING  = 5'd3,
        ST_RD_AVAIL_RING_W= 5'd4,
        ST_RD_DESC        = 5'd5,
        ST_RD_DESC_W      = 5'd6,
        ST_DEC_DESC       = 5'd7,
        ST_HDR_DMA_RD     = 5'd8,
        ST_HDR_DMA_RD_W   = 5'd9,
        ST_HDR_COPY       = 5'd10,
        ST_BLK_FLUSH      = 5'd11,
        ST_BLK_FLUSH_W    = 5'd12,
        ST_IN_STEP        = 5'd13,
        ST_IN_BLK_RD      = 5'd14,
        ST_IN_BLK_RD_W    = 5'd15,
        ST_IN_DMA_WR      = 5'd16,
        ST_IN_DMA_WR_W    = 5'd17,
        ST_OUT_STEP       = 5'd18,
        ST_OUT_DMA_RD     = 5'd19,
        ST_OUT_DMA_RD_W   = 5'd20,
        ST_OUT_BLK_WR     = 5'd21,
        ST_OUT_BLK_WR_W   = 5'd22,
        ST_GETID_STEP     = 5'd23,
        ST_GETID_DMA_WR   = 5'd24,
        ST_GETID_DMA_WR_W = 5'd25,
        ST_WR_STATUS      = 5'd26,
        ST_WR_STATUS_W    = 5'd27,
        ST_WR_USED_ID     = 5'd28,
        ST_WR_USED_ID_W   = 5'd29,
        ST_WR_USED_LEN    = 5'd30,
        ST_WR_USED_LEN_W  = 5'd31
    } vblk_state_t;

    // Separate tiny sub-phase for final used.idx write (keeps vblk_state_t cleanly 5-bit!)
    logic [1:0]  used_idx_phase_q; // 0=normal, 1=ST_WR_USED_IDX, 2=ST_WR_USED_IDX_W

    vblk_state_t state_q;
    logic [15:0] last_avail_idx_q;
    logic [15:0] head_desc_idx_q;
    logic [15:0] cur_desc_idx_q;
    logic [6:0]  chain_cnt_q;
    logic        hdr_stage_q;

    // Current descriptor fields
    logic [63:0] desc_addr_q;
    logic [31:0] desc_len_q;
    logic [1:0]  desc_flags_q;
    logic [15:0] desc_next_q;

    // Header assembly (16B)
    logic [3:0]   hdr_cnt_q;
    logic [127:0] hdr_buf_q;
    logic [31:0]  req_type_q;
    logic [63:0]  req_sector_q;
    logic [7:0]   req_status_q;
    logic [31:0]  used_len_q;

    // Data transfer state
    logic [63:0]  cur_addr_q;
    logic [31:0]  desc_rem_q;
    logic [2:0]   beat_q;
    logic [5:0]   sec_off_q;
    logic         sec_buf_valid_q;
    logic         dma_buf_valid_q;
    logic [4:0]   id_off_q;

    // Working 64B buffers (only 2x 512b registers total!)
    logic [511:0] sec_buf_q;
    logic [511:0] dma_buf_q;

    // Active DMA request registers
    logic [49:0]  dma_line_addr_q;
    logic [63:0]  dma_wstrb_q;

    // Derived addresses (all simple adds / shifts, zero * / %)
    wire [63:0] avail_idx_addr   = q_avail_q + 64'd2;
    wire [5:0]  avail_ring_slot  = last_avail_idx_q[5:0] & queue_mask;
    wire [63:0] avail_ring_addr  = q_avail_q + 64'd4 + {57'd0, avail_ring_slot, 1'b0};
    wire [63:0] desc_entry_addr  = q_desc_q  + {44'd0, cur_desc_idx_q, 4'b0000};
    wire [63:0] used_id_addr     = q_used_q  + 64'd4 + {55'd0, avail_ring_slot, 3'b000};
    wire [63:0] used_len_addr    = used_id_addr + 64'd4;
    wire [63:0] used_idx_addr    = q_used_q  + 64'd2;
    wire [15:0] next_used_idx    = last_avail_idx_q + 16'd1;

    // Build 4-byte / 2-byte / 1-byte DMA write payloads cleanly from constant slices
    logic [511:0] wr_status_data;
    logic [63:0]  wr_status_strb;
    logic [511:0] wr_uid_data;
    logic [63:0]  wr_uid_strb;
    logic [511:0] wr_ulen_data;
    logic [63:0]  wr_ulen_strb;
    logic [511:0] wr_uidx_data;
    logic [63:0]  wr_uidx_strb;

    always_comb begin
        wr_status_data = {64{req_status_q}};
        wr_status_strb = 64'd0;
        for (int b = 0; b < 64; b++) begin
            wr_status_strb[b] = (desc_addr_q[5:0] == 6'(b));
        end

        wr_uid_data = {16{16'd0, head_desc_idx_q}};
        wr_uid_strb = 64'd0;
        for (int w = 0; w < 16; w++) begin
            wr_uid_strb[w*4 +: 4] = (used_id_addr[5:2] == 4'(w)) ? 4'hF : 4'h0;
        end

        wr_ulen_data = {16{used_len_q}};
        wr_ulen_strb = 64'd0;
        for (int w = 0; w < 16; w++) begin
            wr_ulen_strb[w*4 +: 4] = (used_len_addr[5:2] == 4'(w)) ? 4'hF : 4'h0;
        end

        wr_uidx_data = {32{next_used_idx}};
        wr_uidx_strb = 64'd0;
        for (int h = 0; h < 32; h++) begin
            wr_uidx_strb[h*2 +: 2] = (used_idx_addr[5:1] == 5'(h)) ? 2'b11 : 2'b00;
        end
    end

    // Shared guard for ST_RD_DESC (prevents unauthorized DMA on OOB/cyclic/non-DRAM descriptors)
    wire rd_desc_ok = (cur_desc_idx_q < {8'd0, queue_num_q}) &&
                      (chain_cnt_q < queue_num_q[6:0]) &&
                      range_in_dram(desc_entry_addr, 32'd16);

    // Drive Coherent DMA Master Outputs (unconditionally gated by !(dev_reset_pend_q || queue_stop_q))
    always_comb begin
        dma_req_valid_o = 1'b0;
        dma_req_write_o = 1'b0;
        dma_req_addr_o  = 50'd0;
        dma_req_wdata_o = 512'd0;
        dma_req_wstrb_o = 64'd0;

        if (!(dev_reset_pend_q || queue_stop_q)) begin
            if (used_idx_phase_q == 2'd1) begin
                dma_req_valid_o = 1'b1;
                dma_req_write_o = 1'b1;
                dma_req_addr_o  = used_idx_addr[55:6];
                dma_req_wdata_o = wr_uidx_data;
                dma_req_wstrb_o = wr_uidx_strb;
            end else if (used_idx_phase_q == 2'd0) begin
                case (state_q)
                    ST_RD_AVAIL_IDX: begin
                        dma_req_valid_o = 1'b1;
                        dma_req_write_o = 1'b0;
                        dma_req_addr_o  = avail_idx_addr[55:6];
                    end
                    ST_RD_AVAIL_RING: begin
                        dma_req_valid_o = 1'b1;
                        dma_req_write_o = 1'b0;
                        dma_req_addr_o  = avail_ring_addr[55:6];
                    end
                    ST_RD_DESC: begin
                        dma_req_valid_o = rd_desc_ok;
                        dma_req_write_o = 1'b0;
                        dma_req_addr_o  = desc_entry_addr[55:6];
                    end
                    ST_HDR_DMA_RD, ST_OUT_DMA_RD: begin
                        dma_req_valid_o = 1'b1;
                        dma_req_write_o = 1'b0;
                        dma_req_addr_o  = cur_addr_q[55:6];
                    end
                    ST_IN_DMA_WR, ST_GETID_DMA_WR: begin
                        dma_req_valid_o = 1'b1;
                        dma_req_write_o = 1'b1;
                        dma_req_addr_o  = dma_line_addr_q;
                        dma_req_wdata_o = dma_buf_q;
                        dma_req_wstrb_o = dma_wstrb_q;
                    end
                    ST_WR_STATUS: begin
                        dma_req_valid_o = 1'b1;
                        dma_req_write_o = 1'b1;
                        dma_req_addr_o  = desc_addr_q[55:6];
                        dma_req_wdata_o = wr_status_data;
                        dma_req_wstrb_o = wr_status_strb;
                    end
                    ST_WR_USED_ID: begin
                        dma_req_valid_o = 1'b1;
                        dma_req_write_o = 1'b1;
                        dma_req_addr_o  = used_id_addr[55:6];
                        dma_req_wdata_o = wr_uid_data;
                        dma_req_wstrb_o = wr_uid_strb;
                    end
                    ST_WR_USED_LEN: begin
                        dma_req_valid_o = 1'b1;
                        dma_req_write_o = 1'b1;
                        dma_req_addr_o  = used_len_addr[55:6];
                        dma_req_wdata_o = wr_ulen_data;
                        dma_req_wstrb_o = wr_ulen_strb;
                    end
                    default: ;
                endcase
            end
        end
    end

    // Drive Backing-Store Sector Outputs (unconditionally gated by !(dev_reset_pend_q || queue_stop_q))
    always_comb begin
        blk_req_valid_o  = 1'b0;
        blk_req_write_o  = 1'b0;
        blk_req_flush_o  = 1'b0;
        blk_req_sector_o = req_sector_q;
        blk_req_beat_o   = beat_q;
        blk_req_wdata_o  = sec_buf_q;

        if (!(dev_reset_pend_q || queue_stop_q) && (used_idx_phase_q == 2'd0)) begin
            case (state_q)
                ST_BLK_FLUSH: begin
                    blk_req_valid_o = 1'b1;
                    blk_req_flush_o = 1'b1;
                end
                ST_IN_BLK_RD: begin
                    blk_req_valid_o = 1'b1;
                    blk_req_write_o = 1'b0;
                end
                ST_OUT_BLK_WR: begin
                    blk_req_valid_o = 1'b1;
                    blk_req_write_o = 1'b1;
                end
                default: ;
            endcase
        end
    end

    // Helper: exact pending external responses & same-cycle completion indicator
    wire awaiting_dma_rsp = (used_idx_phase_q == 2'd2) ||
                            ((used_idx_phase_q == 2'd0) &&
                             ((state_q == ST_RD_AVAIL_IDX_W)  ||
                              (state_q == ST_RD_AVAIL_RING_W) ||
                              (state_q == ST_RD_DESC_W)       ||
                              (state_q == ST_HDR_DMA_RD_W)    ||
                              (state_q == ST_IN_DMA_WR_W)     ||
                              (state_q == ST_OUT_DMA_RD_W)    ||
                              (state_q == ST_GETID_DMA_WR_W)  ||
                              (state_q == ST_WR_STATUS_W)     ||
                              (state_q == ST_WR_USED_ID_W)    ||
                              (state_q == ST_WR_USED_LEN_W)));
    wire awaiting_blk_rsp = (used_idx_phase_q == 2'd0) &&
                            ((state_q == ST_BLK_FLUSH_W) ||
                             (state_q == ST_IN_BLK_RD_W) ||
                             (state_q == ST_OUT_BLK_WR_W));
    wire dma_still_inflight = (awaiting_dma_rsp && !dma_rsp_valid_i) || (dma_req_valid_o && dma_req_ready_i);
    wire blk_still_inflight = (awaiting_blk_rsp && !blk_rsp_valid_i) || (blk_req_valid_o && blk_req_ready_i);
    wire used_idx_complete  = !(dev_reset_pend_q || queue_stop_q) && (used_idx_phase_q == 2'd2) && dma_rsp_valid_i;

    // =========================================================================
    // 3. Sequential MMIO + DMA State Machine
    // =========================================================================
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            dev_feat_sel_q   <= 2'd0;
            queue_sel_q      <= 4'd0;
            queue_num_q      <= 8'd0;
            queue_ready_q    <= 1'b0;
            status_q         <= 8'd0;
            irq_used_q       <= 1'b0;
            irq_cfg_q        <= 1'b0;
            q_desc_q         <= 64'd0;
            q_avail_q        <= 64'd0;
            q_used_q         <= 64'd0;
            notify_pend_q    <= 1'b0;
            dev_reset_pend_q <= 1'b0;
            queue_stop_q     <= 1'b0;
            reset_wait_dma_q <= 1'b0;
            reset_wait_blk_q <= 1'b0;

            rsp_valid_q      <= 1'b0;
            rsp_error_q      <= 1'b0;
            rsp_data_q       <= 64'd0;

            state_q          <= ST_IDLE;
            used_idx_phase_q <= 2'd0;
            last_avail_idx_q <= 16'd0;
            head_desc_idx_q  <= 16'd0;
            cur_desc_idx_q   <= 16'd0;
            chain_cnt_q      <= 7'd0;
            hdr_stage_q      <= 1'b0;
            desc_addr_q      <= 64'd0;
            desc_len_q       <= 32'd0;
            desc_flags_q     <= 2'd0;
            desc_next_q      <= 16'd0;
            hdr_cnt_q        <= 4'd0;
            hdr_buf_q        <= 128'd0;
            req_type_q       <= 32'd0;
            req_sector_q     <= 64'd0;
            req_status_q     <= BLK_S_OK;
            used_len_q       <= 32'd0;
            cur_addr_q       <= 64'd0;
            desc_rem_q       <= 32'd0;
            beat_q           <= 3'd0;
            sec_off_q        <= 6'd0;
            sec_buf_valid_q  <= 1'b0;
            dma_buf_valid_q  <= 1'b0;
            id_off_q         <= 5'd0;
            sec_buf_q        <= 512'd0;
            dma_buf_q        <= 512'd0;
            dma_line_addr_q  <= 50'd0;
            dma_wstrb_q      <= 64'd0;
        end else begin
            // -----------------------------------------------------------------
            // A. MMIO Response Handshake
            // -----------------------------------------------------------------
            if (rsp_valid_q && rsp_ready_i) begin
                rsp_valid_q <= 1'b0;
            end

            // -----------------------------------------------------------------
            // B. DMA & Virtqueue FSM Progression
            // -----------------------------------------------------------------
            if (dev_reset_pend_q || queue_stop_q) begin
                // Drain genuinely pending external DMA/blk responses before releasing Status=0 or QueueReady=0
                logic next_wait_dma, next_wait_blk;
                next_wait_dma    = reset_wait_dma_q && !dma_rsp_valid_i;
                next_wait_blk    = reset_wait_blk_q && !blk_rsp_valid_i;
                reset_wait_dma_q <= next_wait_dma;
                reset_wait_blk_q <= next_wait_blk;
                if (!next_wait_dma && !next_wait_blk) begin
                    state_q          <= ST_IDLE;
                    used_idx_phase_q <= 2'd0;
                    queue_stop_q     <= 1'b0;
                    if (dev_reset_pend_q) begin
                        dev_reset_pend_q <= 1'b0;
                        status_q         <= 8'd0;
                    end
                end
            end else if (used_idx_phase_q == 2'd1) begin
                if (dma_req_ready_i) begin
                    used_idx_phase_q <= 2'd2;
                end
            end else if (used_idx_phase_q == 2'd2) begin
                if (dma_rsp_valid_i) begin
                    used_idx_phase_q <= 2'd0;
                    last_avail_idx_q <= next_used_idx;
                    irq_used_q       <= 1'b1;
                    // Immediately re-check avail.idx to drain any additional queued requests
                    if (queue_ready_q && status_q[2] && range_in_dram(avail_idx_addr, 32'd2)) begin
                        state_q <= ST_RD_AVAIL_IDX;
                    end else begin
                        state_q <= ST_IDLE;
                    end
                end
            end else begin
                case (state_q)
                    ST_IDLE: begin
                        if (notify_pend_q && queue_ready_q && status_q[2] && (queue_num_q != 8'd0)) begin
                            notify_pend_q <= 1'b0;
                            if (range_in_dram(avail_idx_addr, 32'd2)) begin
                                state_q <= ST_RD_AVAIL_IDX;
                            end
                        end
                    end

                    ST_RD_AVAIL_IDX: begin
                        if (dma_req_ready_i) state_q <= ST_RD_AVAIL_IDX_W;
                    end

                    ST_RD_AVAIL_IDX_W: begin
                        if (dma_rsp_valid_i) begin
                            logic [15:0] cur_avail_idx;
                            cur_avail_idx = pick_half32(dma_rsp_rdata_i, avail_idx_addr[5:1]);
                            if (dma_rsp_error_i || (cur_avail_idx == last_avail_idx_q)) begin
                                state_q <= ST_IDLE;
                            end else if (range_in_dram(avail_ring_addr, 32'd2)) begin
                                state_q <= ST_RD_AVAIL_RING;
                            end else begin
                                state_q <= ST_IDLE;
                            end
                        end
                    end

                    ST_RD_AVAIL_RING: begin
                        if (dma_req_ready_i) state_q <= ST_RD_AVAIL_RING_W;
                    end

                    ST_RD_AVAIL_RING_W: begin
                        if (dma_rsp_valid_i) begin
                            logic [15:0] h_idx;
                            h_idx = pick_half32(dma_rsp_rdata_i, avail_ring_addr[5:1]);
                            if (dma_rsp_error_i || (h_idx >= {8'd0, queue_num_q})) begin
                                state_q <= ST_IDLE;
                            end else begin
                                head_desc_idx_q <= h_idx;
                                cur_desc_idx_q  <= h_idx;
                                chain_cnt_q     <= 7'd0;
                                hdr_stage_q     <= 1'b1;
                                req_status_q    <= BLK_S_OK;
                                used_len_q      <= 32'd0;
                                beat_q          <= 3'd0;
                                sec_off_q       <= 6'd0;
                                sec_buf_valid_q <= 1'b0;
                                dma_buf_valid_q <= 1'b0;
                                id_off_q        <= 5'd0;
                                dma_wstrb_q     <= 64'd0;
                                dma_buf_q       <= 512'd0;
                                state_q         <= ST_RD_DESC;
                            end
                        end
                    end

                    ST_RD_DESC: begin
                        if (!rd_desc_ok) begin
                            // Malformed ring/cycle/OOB: write used entry cleanly if used ring is valid
                            req_status_q <= BLK_S_IOERR;
                            if (range_in_dram(used_id_addr, 32'd8) && range_in_dram(used_idx_addr, 32'd2)) begin
                                state_q <= ST_WR_USED_ID;
                            end else begin
                                state_q <= ST_IDLE;
                            end
                        end else if (dma_req_ready_i) begin
                            state_q <= ST_RD_DESC_W;
                        end
                    end

                    ST_RD_DESC_W: begin
                        if (dma_rsp_valid_i) begin
                            logic [127:0] d128;
                            d128 = pick_desc4(dma_rsp_rdata_i, desc_entry_addr[5:4]);
                            if (dma_rsp_error_i) begin
                                state_q <= ST_IDLE;
                            end else if (|d128[111:98]) begin
                                // Unsupported/reserved descriptor flag (e.g. INDIRECT not negotiated)
                                req_status_q <= BLK_S_IOERR;
                                if (range_in_dram(used_id_addr, 32'd8) && range_in_dram(used_idx_addr, 32'd2)) begin
                                    state_q <= ST_WR_USED_ID;
                                end else begin
                                    state_q <= ST_IDLE;
                                end
                            end else begin
                                desc_addr_q  <= d128[63:0];
                                desc_len_q   <= d128[95:64];
                                desc_flags_q <= d128[97:96];
                                desc_next_q  <= d128[127:112];
                                chain_cnt_q  <= chain_cnt_q + 7'd1;
                                state_q      <= ST_DEC_DESC;
                            end
                        end
                    end

                    ST_DEC_DESC: begin
                        if (hdr_stage_q) begin
                            // Header descriptor: must be readable (!WRITE), >= 16B, in DRAM, and have NEXT
                            if (desc_flags_q[1] || (desc_len_q < 32'd16) || !range_in_dram(desc_addr_q, 32'd16)) begin
                                req_status_q <= BLK_S_IOERR;
                                hdr_stage_q  <= 1'b0;
                                if (desc_flags_q[0]) begin
                                    cur_desc_idx_q <= desc_next_q;
                                    state_q        <= ST_RD_DESC;
                                end else if (range_in_dram(used_id_addr, 32'd8) && range_in_dram(used_idx_addr, 32'd2)) begin
                                    state_q <= ST_WR_USED_ID;
                                end else begin
                                    state_q <= ST_IDLE;
                                end
                            end else begin
                                cur_addr_q      <= desc_addr_q;
                                hdr_cnt_q       <= 4'd0;
                                hdr_buf_q       <= 128'd0;
                                dma_buf_valid_q <= 1'b0;
                                state_q         <= ST_HDR_DMA_RD;
                            end
                        end else if (!desc_flags_q[0]) begin
                            // Final descriptor in chain (NEXT == 0) = 1-byte writable status descriptor
                            logic partial_sec_err;
                            partial_sec_err = ((req_type_q == BLK_T_IN) || (req_type_q == BLK_T_OUT)) &&
                                              ((sec_off_q != 6'd0) || (beat_q != 3'd0));
                            if (partial_sec_err && (req_status_q == BLK_S_OK)) begin
                                req_status_q <= BLK_S_IOERR;
                            end
                            if (desc_flags_q[1] && (desc_len_q >= 32'd1) && range_in_dram(desc_addr_q, 32'd1)) begin
                                state_q <= ST_WR_STATUS;
                            end else if (range_in_dram(used_id_addr, 32'd8) && range_in_dram(used_idx_addr, 32'd2)) begin
                                state_q <= ST_WR_USED_ID;
                            end else begin
                                state_q <= ST_IDLE;
                            end
                        end else begin
                            // Intermediate Data Descriptor (NEXT == 1)
                            if ((req_status_q != BLK_S_OK) || (desc_len_q == 32'd0)) begin
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end else if (!range_in_dram(desc_addr_q, desc_len_q)) begin
                                req_status_q   <= BLK_S_IOERR;
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end else if (req_type_q == BLK_T_IN) begin
                                if (!desc_flags_q[1]) begin
                                    req_status_q   <= BLK_S_IOERR;
                                    cur_desc_idx_q <= desc_next_q;
                                    state_q        <= ST_RD_DESC;
                                end else begin
                                    cur_addr_q  <= desc_addr_q;
                                    desc_rem_q  <= desc_len_q;
                                    dma_wstrb_q <= 64'd0;
                                    dma_buf_q   <= 512'd0;
                                    state_q     <= ST_IN_STEP;
                                end
                            end else if (req_type_q == BLK_T_OUT) begin
                                if (desc_flags_q[1]) begin
                                    req_status_q   <= BLK_S_IOERR;
                                    cur_desc_idx_q <= desc_next_q;
                                    state_q        <= ST_RD_DESC;
                                end else begin
                                    cur_addr_q      <= desc_addr_q;
                                    desc_rem_q      <= desc_len_q;
                                    dma_buf_valid_q <= 1'b0;
                                    state_q         <= ST_OUT_STEP;
                                end
                            end else if (req_type_q == BLK_T_GET_ID) begin
                                if (!desc_flags_q[1]) begin
                                    req_status_q   <= BLK_S_IOERR;
                                    cur_desc_idx_q <= desc_next_q;
                                    state_q        <= ST_RD_DESC;
                                end else begin
                                    cur_addr_q  <= desc_addr_q;
                                    desc_rem_q  <= desc_len_q;
                                    dma_wstrb_q <= 64'd0;
                                    dma_buf_q   <= 512'd0;
                                    state_q     <= ST_GETID_STEP;
                                end
                            end else begin
                                // FLUSH or other: skip intermediate descriptors
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end
                        end
                    end

                    // --- Header 16B Read (handles arbitrary alignment & 64B line crossing) ---
                    ST_HDR_DMA_RD: begin
                        if (dma_req_ready_i) state_q <= ST_HDR_DMA_RD_W;
                    end

                    ST_HDR_DMA_RD_W: begin
                        if (dma_rsp_valid_i) begin
                            if (dma_rsp_error_i) begin
                                req_status_q <= BLK_S_IOERR;
                                hdr_stage_q  <= 1'b0;
                                if (desc_flags_q[0]) begin
                                    cur_desc_idx_q <= desc_next_q;
                                    state_q        <= ST_RD_DESC;
                                end else begin
                                    state_q <= ST_IDLE;
                                end
                            end else begin
                                dma_buf_q       <= dma_rsp_rdata_i;
                                dma_buf_valid_q <= 1'b1;
                                state_q         <= ST_HDR_COPY;
                            end
                        end
                    end

                    ST_HDR_COPY: begin
                        logic [7:0] hb;
                        logic [127:0] next_hdr;
                        hb       = pick_byte64(dma_buf_q, cur_addr_q[5:0]);
                        next_hdr = hdr_buf_q;
                        for (int k = 0; k < 16; k++) begin
                            if (hdr_cnt_q == 4'(k)) next_hdr[k*8 +: 8] = hb;
                        end
                        hdr_buf_q  <= next_hdr;
                        cur_addr_q <= cur_addr_q + 64'd1;

                        if (hdr_cnt_q == 4'd15) begin
                            logic [31:0] rtype;
                            rtype        = next_hdr[31:0];
                            req_type_q   <= rtype;
                            req_sector_q <= next_hdr[127:64];
                            hdr_stage_q  <= 1'b0;
                            if ((rtype != BLK_T_IN) && (rtype != BLK_T_OUT) &&
                                (rtype != BLK_T_FLUSH) && (rtype != BLK_T_GET_ID)) begin
                                req_status_q <= BLK_S_UNSUPP;
                            end
                            if (rtype == BLK_T_FLUSH) begin
                                state_q <= ST_BLK_FLUSH;
                            end else if (desc_flags_q[0]) begin
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end else begin
                                req_status_q <= BLK_S_IOERR;
                                state_q      <= ST_WR_USED_ID;
                            end
                        end else begin
                            hdr_cnt_q <= hdr_cnt_q + 4'd1;
                            if (cur_addr_q[5:0] == 6'd63) begin
                                // Crossed 64B cache-line boundary mid-header -> fetch next line
                                dma_buf_valid_q <= 1'b0;
                                state_q         <= ST_HDR_DMA_RD;
                            end
                        end
                    end

                    // --- VIRTIO_BLK_T_FLUSH ---
                    ST_BLK_FLUSH: begin
                        if (blk_req_ready_i) state_q <= ST_BLK_FLUSH_W;
                    end

                    ST_BLK_FLUSH_W: begin
                        if (blk_rsp_valid_i) begin
                            if (blk_rsp_error_i) req_status_q <= BLK_S_IOERR;
                            if (desc_flags_q[0]) begin
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end else begin
                                state_q <= ST_WR_USED_ID;
                            end
                        end
                    end

                    // --- VIRTIO_BLK_T_IN (Disk Read -> Coherent DMA Write to Guest RAM) ---
                    ST_IN_STEP: begin
                        if (desc_rem_q == 32'd0) begin
                            if (dma_wstrb_q != 64'd0) begin
                                state_q <= ST_IN_DMA_WR;
                            end else begin
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end
                        end else if (!sec_buf_valid_q) begin
                            if (req_sector_q >= blk_capacity_sectors_i) begin
                                req_status_q <= BLK_S_IOERR;
                                if (dma_wstrb_q != 64'd0) begin
                                    state_q <= ST_IN_DMA_WR;
                                end else begin
                                    cur_desc_idx_q <= desc_next_q;
                                    state_q        <= ST_RD_DESC;
                                end
                            end else begin
                                state_q <= ST_IN_BLK_RD;
                            end
                        end else if ((cur_addr_q[5:0] == 6'd0) && (sec_off_q == 6'd0) &&
                                     (desc_rem_q >= 32'd64) && (dma_wstrb_q == 64'd0)) begin
                            // Fast 1-cycle 64B aligned full-line path!
                            dma_line_addr_q <= cur_addr_q[55:6];
                            dma_buf_q       <= sec_buf_q;
                            dma_wstrb_q     <= 64'hFFFF_FFFF_FFFF_FFFF;
                            sec_buf_valid_q <= 1'b0;
                            cur_addr_q      <= cur_addr_q + 64'd64;
                            desc_rem_q      <= desc_rem_q - 32'd64;
                            used_len_q      <= used_len_q + 32'd64;
                            beat_q          <= beat_q + 3'd1;
                            if (beat_q == 3'd7) req_sector_q <= req_sector_q + 64'd1;
                            state_q         <= ST_IN_DMA_WR;
                        end else begin
                            // Byte-granular unaligned / partial-line copy
                            logic [7:0] sb;
                            sb              = pick_byte64(sec_buf_q, sec_off_q);
                            dma_line_addr_q <= cur_addr_q[55:6];
                            for (int b = 0; b < 64; b++) begin
                                if (cur_addr_q[5:0] == 6'(b)) begin
                                    dma_buf_q[b*8 +: 8] <= sb;
                                    dma_wstrb_q[b]      <= 1'b1;
                                end
                            end
                            cur_addr_q <= cur_addr_q + 64'd1;
                            desc_rem_q <= desc_rem_q - 32'd1;
                            used_len_q <= used_len_q + 32'd1;
                            sec_off_q  <= sec_off_q + 6'd1;
                            if (sec_off_q == 6'd63) begin
                                sec_buf_valid_q <= 1'b0;
                                beat_q          <= beat_q + 3'd1;
                                if (beat_q == 3'd7) req_sector_q <= req_sector_q + 64'd1;
                            end
                            if ((cur_addr_q[5:0] == 6'd63) || (desc_rem_q == 32'd1)) begin
                                state_q <= ST_IN_DMA_WR;
                            end
                        end
                    end

                    ST_IN_BLK_RD: begin
                        if (blk_req_ready_i) state_q <= ST_IN_BLK_RD_W;
                    end

                    ST_IN_BLK_RD_W: begin
                        if (blk_rsp_valid_i) begin
                            if (blk_rsp_error_i) begin
                                req_status_q <= BLK_S_IOERR;
                                if (dma_wstrb_q != 64'd0) begin
                                    state_q <= ST_IN_DMA_WR;
                                end else begin
                                    cur_desc_idx_q <= desc_next_q;
                                    state_q        <= ST_RD_DESC;
                                end
                            end else begin
                                sec_buf_q       <= blk_rsp_rdata_i;
                                sec_buf_valid_q <= 1'b1;
                                sec_off_q       <= 6'd0;
                                state_q         <= ST_IN_STEP;
                            end
                        end
                    end

                    ST_IN_DMA_WR: begin
                        if (dma_req_ready_i) state_q <= ST_IN_DMA_WR_W;
                    end

                    ST_IN_DMA_WR_W: begin
                        if (dma_rsp_valid_i) begin
                            dma_wstrb_q <= 64'd0;
                            dma_buf_q   <= 512'd0;
                            if (dma_rsp_error_i) begin
                                req_status_q   <= BLK_S_IOERR;
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end else if ((req_status_q != BLK_S_OK) || (desc_rem_q == 32'd0)) begin
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end else begin
                                state_q <= ST_IN_STEP;
                            end
                        end
                    end

                    // --- VIRTIO_BLK_T_OUT (Coherent DMA Read from Guest RAM -> Disk Write) ---
                    ST_OUT_STEP: begin
                        if (desc_rem_q == 32'd0) begin
                            cur_desc_idx_q <= desc_next_q;
                            state_q        <= ST_RD_DESC;
                        end else if (!dma_buf_valid_q) begin
                            state_q <= ST_OUT_DMA_RD;
                        end else if ((cur_addr_q[5:0] == 6'd0) && (sec_off_q == 6'd0) && (desc_rem_q >= 32'd64)) begin
                            // Fast 1-cycle 64B aligned full-line path!
                            if (req_sector_q >= blk_capacity_sectors_i) begin
                                req_status_q   <= BLK_S_IOERR;
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end else begin
                                sec_buf_q       <= dma_buf_q;
                                dma_buf_valid_q <= 1'b0;
                                cur_addr_q      <= cur_addr_q + 64'd64;
                                desc_rem_q      <= desc_rem_q - 32'd64;
                                state_q         <= ST_OUT_BLK_WR;
                            end
                        end else begin
                            // Byte-granular unaligned / partial-line copy
                            logic [7:0] db;
                            db = pick_byte64(dma_buf_q, cur_addr_q[5:0]);
                            for (int b = 0; b < 64; b++) begin
                                if (sec_off_q == 6'(b)) sec_buf_q[b*8 +: 8] <= db;
                            end
                            cur_addr_q <= cur_addr_q + 64'd1;
                            desc_rem_q <= desc_rem_q - 32'd1;
                            sec_off_q  <= sec_off_q + 6'd1;
                            if (cur_addr_q[5:0] == 6'd63) begin
                                dma_buf_valid_q <= 1'b0;
                            end
                            if (sec_off_q == 6'd63) begin
                                if (req_sector_q >= blk_capacity_sectors_i) begin
                                    req_status_q   <= BLK_S_IOERR;
                                    cur_desc_idx_q <= desc_next_q;
                                    state_q        <= ST_RD_DESC;
                                end else begin
                                    state_q <= ST_OUT_BLK_WR;
                                end
                            end
                        end
                    end

                    ST_OUT_DMA_RD: begin
                        if (dma_req_ready_i) state_q <= ST_OUT_DMA_RD_W;
                    end

                    ST_OUT_DMA_RD_W: begin
                        if (dma_rsp_valid_i) begin
                            if (dma_rsp_error_i) begin
                                req_status_q   <= BLK_S_IOERR;
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end else begin
                                dma_buf_q       <= dma_rsp_rdata_i;
                                dma_buf_valid_q <= 1'b1;
                                state_q         <= ST_OUT_STEP;
                            end
                        end
                    end

                    ST_OUT_BLK_WR: begin
                        if (blk_req_ready_i) state_q <= ST_OUT_BLK_WR_W;
                    end

                    ST_OUT_BLK_WR_W: begin
                        if (blk_rsp_valid_i) begin
                            if (blk_rsp_error_i) begin
                                req_status_q   <= BLK_S_IOERR;
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end else begin
                                sec_off_q <= 6'd0;
                                beat_q    <= beat_q + 3'd1;
                                if (beat_q == 3'd7) req_sector_q <= req_sector_q + 64'd1;
                                state_q   <= ST_OUT_STEP;
                            end
                        end
                    end

                    // --- VIRTIO_BLK_T_GET_ID (20B ASCII ID -> Guest RAM) ---
                    ST_GETID_STEP: begin
                        if ((desc_rem_q == 32'd0) || (id_off_q >= 5'd20)) begin
                            if (dma_wstrb_q != 64'd0) begin
                                state_q <= ST_GETID_DMA_WR;
                            end else begin
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end
                        end else begin
                            logic [7:0] idb;
                            idb             = get_dev_id_byte(id_off_q);
                            dma_line_addr_q <= cur_addr_q[55:6];
                            for (int b = 0; b < 64; b++) begin
                                if (cur_addr_q[5:0] == 6'(b)) begin
                                    dma_buf_q[b*8 +: 8] <= idb;
                                    dma_wstrb_q[b]      <= 1'b1;
                                end
                            end
                            cur_addr_q <= cur_addr_q + 64'd1;
                            desc_rem_q <= desc_rem_q - 32'd1;
                            used_len_q <= used_len_q + 32'd1;
                            id_off_q   <= id_off_q + 5'd1;
                            if ((cur_addr_q[5:0] == 6'd63) || (desc_rem_q == 32'd1) || (id_off_q == 5'd19)) begin
                                state_q <= ST_GETID_DMA_WR;
                            end
                        end
                    end

                    ST_GETID_DMA_WR: begin
                        if (dma_req_ready_i) state_q <= ST_GETID_DMA_WR_W;
                    end

                    ST_GETID_DMA_WR_W: begin
                        if (dma_rsp_valid_i) begin
                            dma_wstrb_q <= 64'd0;
                            dma_buf_q   <= 512'd0;
                            if (dma_rsp_error_i) begin
                                req_status_q   <= BLK_S_IOERR;
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end else if ((desc_rem_q == 32'd0) || (id_off_q >= 5'd20)) begin
                                cur_desc_idx_q <= desc_next_q;
                                state_q        <= ST_RD_DESC;
                            end else begin
                                state_q <= ST_GETID_STEP;
                            end
                        end
                    end

                    // --- Write Final Status Byte & Used Ring Entry ---
                    ST_WR_STATUS: begin
                        if (dma_req_ready_i) state_q <= ST_WR_STATUS_W;
                    end

                    ST_WR_STATUS_W: begin
                        if (dma_rsp_valid_i) begin
                            if (!dma_rsp_error_i) used_len_q <= used_len_q + 32'd1;
                            if (range_in_dram(used_id_addr, 32'd8) && range_in_dram(used_idx_addr, 32'd2)) begin
                                state_q <= ST_WR_USED_ID;
                            end else begin
                                state_q <= ST_IDLE;
                            end
                        end
                    end

                    ST_WR_USED_ID: begin
                        if (dma_req_ready_i) state_q <= ST_WR_USED_ID_W;
                    end

                    ST_WR_USED_ID_W: begin
                        if (dma_rsp_valid_i) begin
                            if (dma_rsp_error_i || !range_in_dram(used_len_addr, 32'd4))
                                state_q <= ST_IDLE;
                            else
                                state_q <= ST_WR_USED_LEN;
                        end
                    end

                    ST_WR_USED_LEN: begin
                        if (dma_req_ready_i) state_q <= ST_WR_USED_LEN_W;
                    end

                    ST_WR_USED_LEN_W: begin
                        if (dma_rsp_valid_i) begin
                            if (dma_rsp_error_i) begin
                                state_q <= ST_IDLE;
                            end else begin
                                used_idx_phase_q <= 2'd1;
                            end
                        end
                    end

                    default: state_q <= ST_IDLE;
                endcase
            end

            // -----------------------------------------------------------------
            // C. MMIO Request Handling (placed after FSM so Status=0 reset &
            //    InterruptACK/QueueNotify take authoritative priority!)
            // -----------------------------------------------------------------
            if (req_fire) begin
                rsp_valid_q <= 1'b1;
                rsp_error_q <= !valid_access;
                rsp_data_q  <= 64'd0;

                if (valid_access) begin
                    if (!req_store_i) begin
                        if (is_ctrl_space) begin
                            rsp_data_q <= {ctrl_rdata32, ctrl_rdata32};
                        end else if ((offset == 12'h100) && (req_size_i == 3'd3)) begin
                            rsp_data_q <= blk_capacity_sectors_i;
                        end else begin
                            rsp_data_q <= {cfg_rdata32, cfg_rdata32};
                        end
                    end else begin
                        case ({offset[11:2], 2'b00})
                            12'h014: dev_feat_sel_q <= (|wdata_32[31:2]) ? 2'd3 : wdata_32[1:0];
                            12'h020: ; // DriverFeatures (write-only, accepted)
                            12'h024: ; // DriverFeaturesSel (write-only, accepted)
                            12'h030: queue_sel_q    <= (|wdata_32[31:4]) ? 4'hF : wdata_32[3:0];
                            12'h038: begin
                                if (queue_sel_q == 4'd0) begin
                                    queue_num_q <= (wdata_32 > QUEUE_NUM_MAX) ? 8'd64 : wdata_32[7:0];
                                end
                            end
                            12'h044: begin
                                if ((queue_sel_q == 4'd0) && !dev_reset_pend_q) begin
                                    queue_ready_q <= wdata_32[0];
                                    if (!wdata_32[0]) begin
                                        last_avail_idx_q <= 16'd0;
                                        notify_pend_q    <= 1'b0;
                                        state_q          <= ST_IDLE;
                                        used_idx_phase_q <= 2'd0;
                                        if (dma_still_inflight || blk_still_inflight) begin
                                            queue_stop_q     <= 1'b1;
                                            reset_wait_dma_q <= dma_still_inflight;
                                            reset_wait_blk_q <= blk_still_inflight;
                                        end else begin
                                            queue_stop_q     <= 1'b0;
                                            reset_wait_dma_q <= 1'b0;
                                            reset_wait_blk_q <= 1'b0;
                                        end
                                    end
                                end
                            end
                            12'h050: begin
                                if ((wdata_32 == 32'd0) && queue_ready_q && status_q[2]) begin
                                    notify_pend_q <= 1'b1;
                                end
                            end
                            12'h064: begin
                                // Newly completing request has priority over same-cycle InterruptACK
                                if (wdata_32[0] && !used_idx_complete) irq_used_q <= 1'b0;
                                if (wdata_32[1])                       irq_cfg_q  <= 1'b0;
                            end
                            12'h070: begin
                                if (wdata_32 == 32'd0) begin
                                    // VirtIO v2 Device Reset (Status = 0)
                                    logic pend_dma, pend_blk;
                                    pend_dma = dev_reset_pend_q ? (reset_wait_dma_q && !dma_rsp_valid_i) : dma_still_inflight;
                                    pend_blk = dev_reset_pend_q ? (reset_wait_blk_q && !blk_rsp_valid_i) : blk_still_inflight;
                                    dev_feat_sel_q   <= 2'd0;
                                    queue_sel_q      <= 4'd0;
                                    queue_num_q      <= 8'd0;
                                    queue_ready_q    <= 1'b0;
                                    irq_used_q       <= 1'b0;
                                    irq_cfg_q        <= 1'b0;
                                    q_desc_q         <= 64'd0;
                                    q_avail_q        <= 64'd0;
                                    q_used_q         <= 64'd0;
                                    last_avail_idx_q <= 16'd0;
                                    notify_pend_q    <= 1'b0;
                                    state_q          <= ST_IDLE;
                                    used_idx_phase_q <= 2'd0;
                                    queue_stop_q     <= 1'b0;
                                    if (pend_dma || pend_blk) begin
                                        // Hold non-zero status until genuinely pending external responses drain cleanly
                                        status_q         <= 8'h80;
                                        dev_reset_pend_q <= 1'b1;
                                        reset_wait_dma_q <= pend_dma;
                                        reset_wait_blk_q <= pend_blk;
                                    end else begin
                                        status_q         <= 8'd0;
                                        dev_reset_pend_q <= 1'b0;
                                        reset_wait_dma_q <= 1'b0;
                                        reset_wait_blk_q <= 1'b0;
                                    end
                                end else if (!dev_reset_pend_q) begin
                                    status_q <= wdata_32[7:0];
                                end
                            end
                            12'h080: if (queue_sel_q == 4'd0) q_desc_q[31:0]  <= wdata_32;
                            12'h084: if (queue_sel_q == 4'd0) q_desc_q[63:32] <= wdata_32;
                            12'h090: if (queue_sel_q == 4'd0) q_avail_q[31:0] <= wdata_32;
                            12'h094: if (queue_sel_q == 4'd0) q_avail_q[63:32]<= wdata_32;
                            12'h0A0: if (queue_sel_q == 4'd0) q_used_q[31:0]  <= wdata_32;
                            12'h0A4: if (queue_sel_q == 4'd0) q_used_q[63:32] <= wdata_32;
                            default: ;
                        endcase
                    end
                end
            end
        end
    end

`ifndef SYNTHESIS
    always_ff @(posedge clk_i) begin
        if (!rst_i && (dev_reset_pend_q || queue_stop_q)) begin
            if (dma_req_valid_o) begin
                $fatal(1, "fursoy_s3_virtio_blk: dma_req_valid_o asserted while dev_reset_pend_q/queue_stop_q=1");
            end
            if (blk_req_valid_o) begin
                $fatal(1, "fursoy_s3_virtio_blk: blk_req_valid_o asserted while dev_reset_pend_q/queue_stop_q=1");
            end
        end
    end
`endif

endmodule

`endif // FURSOY_S3_VIRTIO_BLK_SV
