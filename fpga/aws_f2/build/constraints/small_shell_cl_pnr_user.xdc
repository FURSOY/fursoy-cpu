# =============================================================================
# Fursoy Slice-3.5 AWS EC2 F2 Small Shell 3-SLR P&R Floorplan Constraints (Pure XDC)
# =============================================================================
# Anchored strictly to upstream AWS F2 HDK commit e023d3b325a1c2215f30a16d7865322daa820929:
#   - hdk/docs/shell_floorplan.md (SMALL_SHELL: PCIS/OCL in SLR1, SH_DDR in SLR2)
#   - hdk/cl/examples/cl_dram_hbm_dma/build/constraints/small_shell_cl_pnr_user.xdc
#   - Loaded by build_level_1_cl.tcl:56 during full AWS Shell+CL P&R (100% pure XDC).
#
# Placement Plan (Updated from Empirical S35-M2 FALLBACK_N1_AFI Sizing):
#   - Empirical N=1 core0 = 448,639 LUT6 (> ~380k single-SLR0 Small Shell LUT
#     capacity), while total N=1 CL = 517,974 LUT6 (46.25% across all 3 SLRs).
#   - SLR2: SH_DDR (64 GiB DDR4, 25.8k LUTs) + DDR Stat Pipes + SLR2 Reg Slice
#   - SLR1: Small Shell PCIS/OCL Anchor + Uncore (coherence_mgr + 256 KiB L2 +
#           VirtIO + PLIC + CLINT + UART) + OCL/Xbar/DRAM/BLK Bridges + SLR1 Slice
#           (~36.7k LUTs total)
#   - Core 0 (gen_harts[0].u_core, 448.6k LUTs): intentionally NOT hard-locked
#     to SLR0 so Vivado `SSI_SpreadLogic_high` spreads Core 0 cleanly across
#     SLR0 + SLR1 + SLR2 inside parent `pblock_CL` (avoiding Place 30-640 SLR0
#     overflow while keeping +21 ns clk_cpu margin at 25 MHz!).
# =============================================================================

# -----------------------------------------------------------------------------
# SLR2 Pblock (SH_DDR + SLR2 AXI4 Reg Slice — Anchored to Physical DDR4 Pins)
# -----------------------------------------------------------------------------
create_pblock pblock_CL_SLR2
resize_pblock pblock_CL_SLR2 -add {CLOCKREGION_X0Y8:CLOCKREGION_X7Y11}
set_property parent pblock_CL [get_pblocks pblock_CL_SLR2]

add_cells_to_pblock pblock_CL_SLR2 [get_cells -quiet [list \
    WRAPPER/CL/SH_DDR \
    WRAPPER/CL/u_ddr_reg_slice_slr2 \
    WRAPPER/CL/ddr_stat_in_pipe* \
    WRAPPER/CL/ddr_stat_out_pipe* \
]]

# -----------------------------------------------------------------------------
# SLR1 Pblock (Small Shell PCIS/OCL Anchor + Uncore + L2 + 3:1 Xbar + SLR1 Slice)
# Exact Small Shell SLR1 coordinates from AWS small_shell_cl_pnr_user.xdc
# -----------------------------------------------------------------------------
create_pblock pblock_CL_SLR1
resize_pblock pblock_CL_SLR1 -add {CLOCKREGION_X0Y4:CLOCKREGION_X3Y7}
resize_pblock pblock_CL_SLR1 -add {CLOCKREGION_X5Y4:CLOCKREGION_X5Y7}
resize_pblock pblock_CL_SLR1 -add {CLOCKREGION_X4Y6:CLOCKREGION_X4Y7}
resize_pblock pblock_CL_SLR1 -add {CLOCKREGION_X4Y4:CLOCKREGION_X4Y4}
resize_pblock pblock_CL_SLR1 -add {SLICE_X122Y300:SLICE_X145Y359 \
                                   DSP48E2_X16Y114:DSP48E2_X19Y137 \
                                   RAMB18_X9Y120:RAMB18_X9Y143 \
                                   RAMB36_X9Y60:RAMB36_X9Y71 \
                                   URAM288_X2Y80:URAM288_X2Y95}
resize_pblock pblock_CL_SLR1 -add {RAMB18_X8Y120:RAMB18_X8Y143 \
                                   RAMB36_X8Y60:RAMB36_X8Y71}
set_property SNAPPING_MODE ON [get_pblocks pblock_CL_SLR1]
set_property parent pblock_CL [get_pblocks pblock_CL_SLR1]

add_cells_to_pblock pblock_CL_SLR1 [get_cells -quiet [list \
    WRAPPER/CL/u_ddr_reg_slice_slr1 \
    WRAPPER/CL/u_fursoy_shell/u_ocl_ctrl \
    WRAPPER/CL/u_fursoy_shell/u_axi_xbar \
    WRAPPER/CL/u_fursoy_shell/u_dram_bridge \
    WRAPPER/CL/u_fursoy_shell/u_blk_bridge \
    WRAPPER/CL/u_fursoy_shell/u_soc/gen_coherence.u_coherence_mgr \
    WRAPPER/CL/u_fursoy_shell/u_soc/u_virtio_blk \
    WRAPPER/CL/u_fursoy_shell/u_soc/u_mmio_xbar \
    WRAPPER/CL/u_fursoy_shell/u_soc/u_plic \
    WRAPPER/CL/u_fursoy_shell/u_soc/u_clint \
    WRAPPER/CL/u_fursoy_shell/u_soc/u_uart \
]]

# Core 0 (gen_harts[0].u_core, 448.6k LUTs) intentionally remains unpinned inside
# parent `pblock_CL` so `SSI_SpreadLogic_high` spreads it across SLR0/SLR1/SLR2
# without creating an unused empty `pblock_CL_SLR0` pblock (P2-1).
