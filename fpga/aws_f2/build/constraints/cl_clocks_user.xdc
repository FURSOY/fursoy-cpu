# =============================================================================
# Fursoy Slice-3.5 AWS EC2 F2 Clocks & P2-2 CDC Timing Constraints (Pure XDC)
# =============================================================================
# Pinned AWS F2 HDK commit: e023d3b325a1c2215f30a16d7865322daa820929
# Reference: docs/architecture/slice35-v1.md (v1.1-FROZEN, §7 S35-M2 P2-2)
#
# NOTE:
#   - 100% pure Vivado XDC (ZERO `if`, `concat`, or unmanaged Tcl flow).
#   - Shell primary clocks (`clk_main_a0`, `clk_hbm_ref`) are defined EARLY by
#     AWS `generated_cl_clocks_aws.xdc` (full HDK) or `ooc_clocks.xdc` (S35-M2).
#   - Every hierarchical regex uses `(^|.*/)` so constraints match identically
#     in BOTH OOC synthesis (`-top cl_fursoy`, S35-M2) AND full AWS F2 Shell+CL
#     builds (`WRAPPER/CL/...`, S35-M3/M4).
#   - Do NOT apply blanket `set_clock_groups -asynchronous` between clk_main_a0
#     and clk_cpu, because Vivado gives set_clock_groups higher precedence than
#     set_max_delay -datapath_only and would disable Gray-pointer skew bounding!
# =============================================================================

# -----------------------------------------------------------------------------
# 1. Generated CPU Clock (Legally Rename Auto-Derived MMCM Output, No `-source`)
# -----------------------------------------------------------------------------
create_generated_clock -name clk_cpu [get_pins -quiet -hierarchical -regexp {(^|.*/)u_fursoy_cpu_mmcm/CLKOUT0$}]

# -----------------------------------------------------------------------------
# 2. P2-2 Bounded-Skew Multi-Bit CDC Constraints (set_max_delay -datapath_only)
# -----------------------------------------------------------------------------
# 2A. All fursoy_fpga_async_fifo Gray-code pointer crossings (< 4.0 ns fast clk)
set_max_delay -datapath_only \
    -from [get_cells -quiet -hierarchical -regexp {(^|.*/)wr_gray_q_reg(\[.*\])?$}] \
    -to   [get_cells -quiet -hierarchical -regexp {(^|.*/)wr_gray_sync1_q_reg(\[.*\])?$}] \
    3.500

set_max_delay -datapath_only \
    -from [get_cells -quiet -hierarchical -regexp {(^|.*/)rd_gray_q_reg(\[.*\])?$}] \
    -to   [get_cells -quiet -hierarchical -regexp {(^|.*/)rd_gray_sync1_q_reg(\[.*\])?$}] \
    3.500

# 2B. Async FIFO dual-clock RAM read paths (data written strictly before Gray ptr)
set_max_delay -datapath_only \
    -from [get_cells -quiet -hierarchical -regexp {(^|.*/)u_.*_fifo/gen_(bram|dist)\.mem_reg.*}] \
    -to   [get_cells -quiet -hierarchical -regexp {(^|.*/)u_.*_fifo/gen_(bram|dist)\.rdata_q_reg.*}] \
    10.000

# 2C. Glitch-free toggle-handshake telemetry & E3 debug-tap snapshots in fursoy_fpga_ocl_uart_ctrl
set_max_delay -datapath_only \
    -from [get_cells -quiet -hierarchical -regexp {(^|.*/)u_ocl_ctrl/snap_(mcycle|minstret|tx_ovf|dram_err|blk_err|diag|dbg_pc|dbg_core_stat|dbg_mem_stat)_cpu_q_reg.*}] \
    -to   [get_cells -quiet -hierarchical -regexp {(^|.*/)u_ocl_ctrl/(mcycle|minstret|tx_ovf|dram_err|blk_err|diag|dbg_pc|dbg_core_stat|dbg_mem_stat)_main_q_reg.*}] \
    12.000

# Toggle handshake control bits (single-bit 2-FF synchronizers)
set_max_delay -datapath_only \
    -from [get_cells -quiet -hierarchical -regexp {(^|.*/)u_ocl_ctrl/snap_req_main_q_reg$}] \
    -to   [get_cells -quiet -hierarchical -regexp {(^|.*/)u_ocl_ctrl/snap_req_cpu_s1_q_reg$}] \
    3.500

set_max_delay -datapath_only \
    -from [get_cells -quiet -hierarchical -regexp {(^|.*/)u_ocl_ctrl/snap_ack_cpu_q_reg$}] \
    -to   [get_cells -quiet -hierarchical -regexp {(^|.*/)u_ocl_ctrl/snap_ack_main_s1_q_reg$}] \
    3.500

# -----------------------------------------------------------------------------
# 3. P2-2 Targeted False Paths (Static Reset-Latched & Single-Bit 2-FF Syncs)
# -----------------------------------------------------------------------------
# 3A. Static VirtIO-blk sector capacity configured strictly while cpu_rst == 1
set_false_path \
    -from [get_cells -quiet -hierarchical -regexp {(^|.*/)u_ocl_ctrl/blk_cap_q_reg.*}] \
    -to   [get_cells -quiet -hierarchical -regexp {(^|.*/)u_fursoy_shell/blk_cap_cpu_q_reg.*}]

# 3B. Registered flop-to-flop 2-FF busy & reset-ack synchronizers (P1-2)
set_false_path -to [get_cells -quiet -hierarchical -regexp {(^|.*/)(cpu_busy_sync1_q|cpu_running_sync1_q)_reg$}]

# 3C. Active-low 2-FF reset (pure flop cpu_rst_n_main_q -> rst_cpu_n_s1_q, zero CDC-10),
#     frontend_en, MMCM lock, and HBM-ref reset syncs
set_false_path \
    -from [get_cells -quiet -hierarchical -regexp {(^|.*/)u_fursoy_shell/cpu_rst_n_main_q_reg$}] \
    -to   [get_cells -quiet -hierarchical -regexp {(^|.*/)u_fursoy_shell/rst_cpu_n_s1_q_reg$}]
set_false_path -to [get_cells -quiet -hierarchical -regexp {(^|.*/)(fe_cpu_s1_q|rst_main_n_in_cpu_s1_q|rst_hbm_s1_q|mmcm_locked_s1_q)_reg$}]
