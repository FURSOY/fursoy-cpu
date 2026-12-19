# =============================================================================
# Fursoy Slice-3.5 AWS EC2 F2 Synthesis User Constraints (Pure XDC)
# =============================================================================
# - 100% pure Vivado XDC (ZERO `if`, `concat`, or unmanaged Tcl control flow).
# - Uses `(^|.*/)` hierarchical regexes so constraints match BOTH OOC synthesis
#   (`-top cl_fursoy`, S35-M2) AND full AWS F2 Shell+CL builds (`WRAPPER/CL/...`).
# - Preserves clean module hierarchy on cores, coherence_mgr/L2, shell bridges,
#   and all `fursoy_sram_1r1w_*` SRAM wrappers so S35-M2 utilization_hier.rpt
#   and post-synth BRAM inference audit remain exact under flatten_hierarchy.
# - Bounds high-fanout reset nets to prevent synthesis congestion.
# =============================================================================

# Preserve hierarchy boundaries for empirical S35-M2 sizing & S35-M4 SLR pblocks
set_property KEEP_HIERARCHY SOFT [get_cells -quiet -hierarchical -regexp {(^|.*/)u_fursoy_shell/u_soc/gen_harts\[[0-9]+\]\.u_core$}]
set_property KEEP_HIERARCHY SOFT [get_cells -quiet -hierarchical -regexp {(^|.*/)u_fursoy_shell/u_soc/gen_coherence\.u_coherence_mgr$}]
set_property KEEP_HIERARCHY SOFT [get_cells -quiet -hierarchical -regexp {(^|.*/)u_fursoy_shell/u_soc/gen_coherence\.u_coherence_mgr/u_l2$}]
set_property KEEP_HIERARCHY SOFT [get_cells -quiet -hierarchical -regexp {(^|.*/)u_fursoy_shell/u_(dram_bridge|blk_bridge|axi_xbar|ocl_ctrl)$}]
set_property KEEP_HIERARCHY SOFT [get_cells -quiet -hierarchical -regexp {(^|.*/)u_ddr_reg_slice_slr[12]$}]

# Preserve all fursoy_sram_1r1w_* SRAM wrapper boundaries so Vivado's
# `flatten_hierarchy rebuilt` never absorbs/uniquifies SRAM wrappers before
# the post-synth BRAM-to-FF fallback audit (P0-2).
set_property KEEP_HIERARCHY SOFT [get_cells -quiet -hierarchical -filter {ORIG_REF_NAME =~ fursoy_sram_1r1w_* || REF_NAME =~ fursoy_sram_1r1w_*}]

# Limit reset fanout across the large OoO core & SLR crossings
set_property MAX_FANOUT 64 [get_nets -quiet -of_objects [get_pins -quiet -hierarchical -regexp {(^|.*/)u_fursoy_shell/rst_cpu_n_s2_q_reg/Q$}]]
set_property MAX_FANOUT 64 [get_nets -quiet -of_objects [get_pins -quiet -hierarchical -regexp {(^|.*/)rst_main_slr[12]_n_q_reg/Q$}]]
