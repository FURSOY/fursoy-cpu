/*
 * Fursoy Slice-3.5 AWS EC2 F2 Host Register & Window Definitions
 *
 * Exact match against frozen FPGA RTL:
 *   - fpga/aws_f2/design/cl_id_defines.vh
 *   - fpga/rtl/fursoy_fpga_ocl_uart_ctrl.sv:284-335
 *   - fpga/rtl/fursoy_fpga_dram_axi_bridge.sv:21-22
 *   - fpga/rtl/fursoy_fpga_blk_axi_bridge.sv:22-23
 */
#ifndef FURSOY_F2_REGS_H
#define FURSOY_F2_REGS_H

#include <stdint.h>

/* PCIe AppPF0 IDs (cl_id_defines.vh / AFI PciId) */
#define FURSOY_PCI_VENDOR_ID        0x1D0FU
#define FURSOY_PCI_DEVICE_ID        0xF035U
#define FURSOY_PCI_SUBSYS_VENDOR_ID 0xFEDCU
#define FURSOY_PCI_SUBSYS_DEVICE_ID 0x1D51U

/* BAR0 OCL AXI4-Lite Register Byte Offsets (word_idx << 2) */
#define FURSOY_REG_CTRL         0x00U /* RW: [0]=cpu_rst, [1]=frontend_en */
#define FURSOY_REG_STAT         0x04U /* RO: pure clk_main_a0 status */
#define FURSOY_REG_UART_TX      0x08U /* RO: [31]=valid, [7:0]=tx_byte (pops FIFO) */
#define FURSOY_REG_UART_RX      0x0CU /* WO: [7:0]=rx_byte (pushes FIFO when !cpu_rst) */
#define FURSOY_REG_TX_OVF       0x10U /* RO: sticky 32-bit TX FIFO overflow count */
#define FURSOY_REG_BLK_CAP_LO   0x14U /* RW: blk_capacity_sectors[31:0] */
#define FURSOY_REG_BLK_CAP_HI   0x18U /* RW: blk_capacity_sectors[63:32] */
#define FURSOY_REG_DRAM_ERR     0x1CU /* RO: DRAM bridge error counter */
#define FURSOY_REG_BLK_ERR      0x20U /* RO: VirtIO-blk bridge error counter */
#define FURSOY_REG_MCYCLE_LO    0x24U /* RO: hart0 mcycle[31:0] (latches HI) */
#define FURSOY_REG_MCYCLE_HI    0x28U /* RO: latched hart0 mcycle[63:32] */
#define FURSOY_REG_MINSTRET_LO  0x2CU /* RO: hart0 minstret[31:0] (latches HI) */
#define FURSOY_REG_MINSTRET_HI  0x30U /* RO: latched hart0 minstret[63:32] */
#define FURSOY_REG_MAGIC        0x34U /* RO: 0x46555235 ("FUR5") */
#define FURSOY_REG_DIAG         0x38U /* RO: [3:0]=wfi_sleep, [7:4]=retire_exc */
/* Read-only Hart 0 Debug-Tap (latched via snap_req/snap_ack toggle CDC) */
#define FURSOY_REG_DBG_PC_LO     0x40U /* RO: hart0 rob_head_pc[31:0] (latches HI) */
#define FURSOY_REG_DBG_PC_HI     0x44U /* RO: latched hart0 rob_head_pc[63:32] */
#define FURSOY_REG_DBG_CORE_STAT 0x48U /* RO: hart0 core/ROB/LSU/L1D/PTW/TRT status */
#define FURSOY_REG_DBG_MEM_STAT  0x4CU /* RO: hart0 ITLB/L1I/WBB/Coherence/AGU status */

/* REG_DBG_CORE_STAT (0x48) bitfields */
#define FURSOY_DBG_CORE_ROB_EMPTY        (1U << 0)
#define FURSOY_DBG_CORE_ROB_FULL         (1U << 1)
#define FURSOY_DBG_CORE_ROB_COUNT_SHIFT  2U
#define FURSOY_DBG_CORE_ROB_COUNT_MASK   0xFFU
#define FURSOY_DBG_CORE_PRIV_SHIFT       10U
#define FURSOY_DBG_CORE_PRIV_MASK        0x3U
#define FURSOY_DBG_CORE_SSTATUS_SIE      (1U << 12)
#define FURSOY_DBG_CORE_LQ_WAIT_TRANS    (1U << 13)
#define FURSOY_DBG_CORE_SQ_WAIT_TRANS    (1U << 14)
#define FURSOY_DBG_CORE_SQ_EMPTY         (1U << 15)
#define FURSOY_DBG_CORE_L1D_QUIESCENT    (1U << 16)
#define FURSOY_DBG_CORE_AMO_LINE_LOCK    (1U << 17)
#define FURSOY_DBG_CORE_AMO_STATE_SHIFT  18U
#define FURSOY_DBG_CORE_AMO_STATE_MASK   0x7U
#define FURSOY_DBG_CORE_SC_STATE_SHIFT   21U
#define FURSOY_DBG_CORE_SC_STATE_MASK    0x3U
#define FURSOY_DBG_CORE_PTW_STATE_SHIFT  23U
#define FURSOY_DBG_CORE_PTW_STATE_MASK   0x7U
#define FURSOY_DBG_CORE_TRT_ANY_VALID    (1U << 26)
#define FURSOY_DBG_CORE_L1D_MSHR_VALID   (1U << 27)

/* REG_DBG_MEM_STAT (0x4C) bitfields */
#define FURSOY_DBG_MEM_ITLB_BUSY         (1U << 0)
#define FURSOY_DBG_MEM_L1I_MSHR_VALID    (1U << 1)
#define FURSOY_DBG_MEM_L1D_WBB_VALID     (1U << 2)
#define FURSOY_DBG_MEM_COH_DMSHR_VALID   (1U << 3)
#define FURSOY_DBG_MEM_COH_SNOOP_ACTIVE  (1U << 4)
#define FURSOY_DBG_MEM_COH_DMA_BUSY      (1U << 5)
#define FURSOY_DBG_MEM_PORT2_BUSY        (1U << 6)
#define FURSOY_DBG_MEM_PORT3_BUSY        (1U << 7)
#define FURSOY_DBG_MEM_P3_DTLB_RETRY     (1U << 8)
#define FURSOY_DBG_MEM_DTLB_MISS_ALLOC   (1U << 9)
#define FURSOY_DBG_MEM_LQ_COUNT_SHIFT    10U
#define FURSOY_DBG_MEM_LQ_COUNT_MASK     0x1FU

#define FURSOY_SHELL_MAGIC      0x46555235U /* "FUR5" */
#define FURSOY_BAR0_MAP_SIZE    0x1000U

/* REG_CTRL bits */
#define FURSOY_CTRL_CPU_RST     (1U << 0)
#define FURSOY_CTRL_FRONTEND_EN (1U << 1)

/* REG_STAT bits (fursoy_fpga_ocl_uart_ctrl.sv:307-315) */
#define FURSOY_STAT_CPU_RST     (1U << 0)
#define FURSOY_STAT_MMCM_LOCKED (1U << 1)
#define FURSOY_STAT_DDR_READY   (1U << 2)
#define FURSOY_STAT_BLK_IDLE    (1U << 3)
#define FURSOY_STAT_TX_EMPTY    (1U << 4)
#define FURSOY_STAT_TX_FULL     (1U << 5)
#define FURSOY_STAT_DRAM_IDLE   (1U << 6)
#define FURSOY_STAT_RX_FULL     (1U << 7)
#define FURSOY_STAT_HARTS_SHIFT 8U
#define FURSOY_STAT_HARTS_MASK  0xFFU
#define FURSOY_STAT_TXCNT_SHIFT 16U
#define FURSOY_STAT_TXCNT_MASK  0x7FFFU

/* Mandatory BAR4 PCIS safety mask (prevents AWS 8us PCIS timeout) */
#define FURSOY_STAT_BAR4_SAFE_MASK \
    (FURSOY_STAT_CPU_RST | FURSOY_STAT_MMCM_LOCKED | FURSOY_STAT_DDR_READY | \
     FURSOY_STAT_BLK_IDLE | FURSOY_STAT_DRAM_IDLE)

/* REG_UART_TX bits */
#define FURSOY_UART_TX_VALID    (1U << 31)
#define FURSOY_UART_TX_DATA_MASK 0xFFU

/* BAR4 PCIS DDR4 physical windows inside sh_ddr (64 GiB DIMM) */
#define FURSOY_BAR4_DRAM_BASE   0x000000000ULL /* Maps CPU PA 0x8000_0000 */
#define FURSOY_BAR4_DRAM_SIZE   0x080000000ULL /* 2 GiB (S4-M4: 0x8000_0000..0xFFFF_FFFF) */
#define FURSOY_BAR4_FW_OFF      0x000000000ULL /* OpenSBI fw_jump.bin @ 0x8000_0000 */
#define FURSOY_BAR4_KERNEL_OFF  0x000200000ULL /* Linux Image @ 0x8020_0000 */
#define FURSOY_BAR4_BLK_BASE    0x100000000ULL /* +4 GiB VirtIO-blk backing store */
#define FURSOY_BAR4_BLK_SIZE    0x080000000ULL /* 2 GiB max (4,194,304 sectors) */
#define FURSOY_BLK_MAX_SECTORS  0x000400000ULL /* 2 GiB / 512 B */

#endif /* FURSOY_F2_REGS_H */
