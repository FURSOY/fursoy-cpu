# =============================================================================
# Fursoy Slice-3.5 S35-M2 / S35-M4 AWS EC2 F2 Vivado Synthesis Script
# =============================================================================
# Supports BOTH:
#   1. S35-M2 Quick N=1 Synth + Utilization + BRAM Audit + report_cdc (~30-45m)
#      (set FURSOY_QUICK_SYNTH_ONLY=1, FURSOY_NUM_HARTS=1)
#   2. S35-M3/M4 Full AWS F2 HDK Build Flow (sourced by aws_build_dcp_from_cl.py)
#      (FURSOY_NUM_HARTS=2 for primary N=2 SMP AFI, or 1 if N=1 fallback)
#
# Invariants I35-1 / I35-2 enforced:
#   - Compiles 100% unmodified frozen rtl/** with:
#       -DFURSOY_S3_SRAM_MACROS_SV -DFURSOY_SYNTH_SRAM_BB -DSYNTHESIS
#   - Supplies fpga/rtl/fursoy_s3_sram_macros_fpga.sv directly to Vivado.
# =============================================================================

set DEVICE_TYPE "xcvu47p-fsvh2892-2-e"
set CL          "cl_fursoy"

if {[info exists ::env(FURSOY_REPO_DIR)]} {
    set FURSOY_REPO_DIR $::env(FURSOY_REPO_DIR)
} else {
    set FURSOY_REPO_DIR [file normalize [file join [file dirname [info script]] .. .. .. ..]]
}

set FURSOY_NUM_HARTS   [expr {[info exists ::env(FURSOY_NUM_HARTS)]   ? $::env(FURSOY_NUM_HARTS)   : 1}]
set FURSOY_CPU_CLK_DIV [expr {[info exists ::env(FURSOY_CPU_CLK_DIV)] ? $::env(FURSOY_CPU_CLK_DIV) : 40.0}]
set FURSOY_EN_DDR      [expr {[info exists ::env(FURSOY_EN_DDR)]      ? $::env(FURSOY_EN_DDR)      : 1}]
set QUICK_SYNTH_ONLY   [expr {[info exists ::env(FURSOY_QUICK_SYNTH_ONLY)] ? $::env(FURSOY_QUICK_SYNTH_ONLY) : 0}]
set OUT_DIR            [expr {[info exists ::env(FURSOY_SYNTH_OUT_DIR)] ? $::env(FURSOY_SYNTH_OUT_DIR) : ([info exists reports_dir] ? $reports_dir : [file join $FURSOY_REPO_DIR build s35_m2_synth])}]

file mkdir $OUT_DIR

if {$QUICK_SYNTH_ONLY} {
    puts "=== Fursoy S35-M2 Quick N=${FURSOY_NUM_HARTS} Vivado Synth + BRAM + CDC Gate ==="
    set_param general.maxThreads 8
    set_param sta.enableAutoGenClkNamePersistence 0
    create_project -in_memory -part $DEVICE_TYPE -force
    set_property XPM_LIBRARIES {XPM_CDC XPM_MEMORY XPM_FIFO} [current_project]

    if {![info exists ::env(HDK_SHELL_DESIGN_DIR)] || ![info exists ::env(HDK_SHELL_DIR)] || ![info exists ::env(HDK_IP_SRC_DIR)]} {
        error "S35-M2 ERROR: HDK_SHELL_DESIGN_DIR, HDK_SHELL_DIR, and HDK_IP_SRC_DIR must be set (source aws-fpga/hdk_setup.sh first)."
    }
    set HDK_SHELL_DESIGN_DIR $::env(HDK_SHELL_DESIGN_DIR)
    set HDK_SHELL_DIR        $::env(HDK_SHELL_DIR)
    set HDK_IP_SRC_DIR       $::env(HDK_IP_SRC_DIR)

    # Read exact common AWS F2 lib + sh_ddr files matching synth_cl_header.tcl:37-61 (P1-1)
    read_verilog -sv [ list \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/interfaces.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/aws_clk_gen.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/aws_clk_regs.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/axil_to_cfg_cnv.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/axis_flop_fifo.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/lib_pipe.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/bram_1w1r.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/bram_2rw.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/xpm_fifo.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/flop_fifo.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/flop_fifo_in.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/cdc_async_fifo.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/cdc_sync.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/ft_fifo_p.v \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/ft_fifo.v \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/ram_fifo_ft.sv \
        ${HDK_SHELL_DESIGN_DIR}/../../lib/rr_arb.sv \
        ${HDK_SHELL_DESIGN_DIR}/sh_ddr/synth/sync.v \
        ${HDK_SHELL_DESIGN_DIR}/sh_ddr/synth/flop_ccf.sv \
        ${HDK_SHELL_DESIGN_DIR}/sh_ddr/synth/ccf_ctl.v \
        ${HDK_SHELL_DESIGN_DIR}/sh_ddr/synth/mgt_acc_axl.sv \
        ${HDK_SHELL_DESIGN_DIR}/sh_ddr/synth/mgt_gen_axl.sv \
        ${HDK_SHELL_DESIGN_DIR}/sh_ddr/synth/sh_ddr.sv \
        ${HDK_SHELL_DESIGN_DIR}/interfaces/cl_ports.vh \
    ]
    if {$FURSOY_EN_DDR} {
        foreach req_ip {cl_ddr4/cl_ddr4.xci cl_axi_interconnect_64G_ddr/cl_axi_interconnect_64G_ddr.xci} {
            set ip_path "${HDK_IP_SRC_DIR}/${req_ip}"
            if {![file exists $ip_path]} {
                error "S35-M2 ERROR: Required AWS F2 DDR4 IP missing: ${ip_path} (verify git-lfs checkout & hdk_setup.sh)."
            }
            read_ip [list $ip_path]
        }
        foreach opt_ip {
            cl_axi_clock_converter/cl_axi_clock_converter.xci
            cl_axi_clock_converter_light/cl_axi_clock_converter_light.xci
        } {
            set ip_path "${HDK_IP_SRC_DIR}/${opt_ip}"
            if {[file exists $ip_path]} {
                read_ip [list $ip_path]
            }
        }
    }
    # Emit EARLY OOC primary shell clocks matching AWS generated_cl_clocks_aws.xdc
    # so cl_ddr_timing_aws.xdc and cl_clocks_user.xdc see clk_main_a0 & clk_hbm_ref
    # without needing Tcl `if` inside pure-XDC files.
    set ooc_clocks_xdc [file join $OUT_DIR ooc_clocks.xdc]
    set cfp [open $ooc_clocks_xdc w]
    puts $cfp "create_clock -name clk_main_a0 -period 4.000 \[get_ports clk_main_a0\]"
    puts $cfp "create_clock -name clk_hbm_ref -period 10.000 \[get_ports clk_hbm_ref\]"
    close $cfp
    read_xdc $ooc_clocks_xdc
    set_property USED_IN {synthesis implementation OUT_OF_CONTEXT} [get_files ooc_clocks.xdc]
    set_property PROCESSING_ORDER EARLY [get_files ooc_clocks.xdc]

    read_xdc ${HDK_SHELL_DIR}/build/constraints/cl_pins.xdc
    read_xdc -ref ${CL} ${HDK_SHELL_DIR}/build/constraints/cl_ddr_timing_aws.xdc
    set_property USED_IN {synthesis implementation} [get_files cl_ddr_timing_aws.xdc]
    set_property PROCESSING_ORDER LATE [get_files cl_ddr_timing_aws.xdc]
    set constraints_dir [file join $FURSOY_REPO_DIR fpga aws_f2 build constraints]
} else {
    # Full AWS F2 HDK build flow (sourced inside build_all.tcl)
    source ${HDK_SHELL_DIR}/build/scripts/synth_cl_header.tcl
    if {$FURSOY_EN_DDR} {
        foreach req_ip {cl_ddr4/cl_ddr4.xci cl_axi_interconnect_64G_ddr/cl_axi_interconnect_64G_ddr.xci} {
            set ip_path "${HDK_IP_SRC_DIR}/${req_ip}"
            if {![file exists $ip_path]} {
                error "S35-M2 ERROR: Required AWS F2 DDR4 IP missing: ${ip_path} (verify git-lfs checkout & hdk_setup.sh)."
            }
            read_ip [list $ip_path]
        }
        foreach opt_ip {
            cl_axi_clock_converter/cl_axi_clock_converter.xci
            cl_axi_clock_converter_light/cl_axi_clock_converter_light.xci
        } {
            set ip_path "${HDK_IP_SRC_DIR}/${opt_ip}"
            if {[file exists $ip_path]} {
                read_ip [list $ip_path]
            }
        }
    }
    set constraints_dir "${CL_DIR}/build/constraints"
}

# -----------------------------------------------------------------------------
# Read Fursoy FPGA SRAM Wrappers + Shell + cl_fursoy Top (ZERO edits to rtl/**)
# -----------------------------------------------------------------------------
set inc_dirs [list \
    [file join $FURSOY_REPO_DIR rtl] \
    [file join $FURSOY_REPO_DIR rtl common] \
    [file join $FURSOY_REPO_DIR rtl core] \
    [file join $FURSOY_REPO_DIR rtl platform] \
    [file join $FURSOY_REPO_DIR fpga rtl] \
    [file join $FURSOY_REPO_DIR fpga aws_f2 design] \
]
if {[info exists HDK_SHELL_DESIGN_DIR]} {
    lappend inc_dirs [file join $HDK_SHELL_DESIGN_DIR interfaces]
    lappend inc_dirs [file join $HDK_SHELL_DESIGN_DIR sh_ddr synth]
    lappend inc_dirs [file normalize [file join $HDK_SHELL_DESIGN_DIR .. .. lib]]
}
set_property include_dirs $inc_dirs [current_fileset]

# Assemble a single SystemVerilog compilation unit for Fursoy RTL so:
#   (1) all 11 un-included rtl/core/fursoy_s1_*.sv submodules are visible to
#       Vivado without requiring Verilator's -I module auto-discovery,
#   (2) `ifndef include guards (e.g. FURSOY_S1_PKG_SV, FURSOY_S3_SRAM_MACROS_SV)
#       work cleanly across all Fursoy files without duplicate package defs, and
#   (3) AWS F2 lib/* and encrypted sh_ddr.sv remain in their native compile units.
set fursoy_unit_sv [file join $OUT_DIR fursoy_cl_unit.sv]
set ufp [open $fursoy_unit_sv w]
puts $ufp "`include \"fursoy_s3_sram_macros_fpga.sv\""
puts $ufp "`include \"fursoy_s1_pkg.sv\""
puts $ufp "`include \"fursoy_s1_alu.sv\""
puts $ufp "`include \"fursoy_s1_branch_unit.sv\""
puts $ufp "`include \"fursoy_s1_divider.sv\""
puts $ufp "`include \"fursoy_s1_int_iq.sv\""
puts $ufp "`include \"fursoy_s1_multiplier.sv\""
puts $ufp "`include \"fursoy_s1_port1_buffers.sv\""
puts $ufp "`include \"fursoy_s1_prf.sv\""
puts $ufp "`include \"fursoy_s1_vec_iq.sv\""
puts $ufp "`include \"fursoy_s1_vrat.sv\""
puts $ufp "`include \"fursoy_s1_vrat_meta.sv\""
puts $ufp "`include \"fursoy_s1_vrf.sv\""
puts $ufp "`include \"cl_fursoy.sv\""
close $ufp

read_verilog -sv [list $fursoy_unit_sv]

# Read Fursoy Clocks, P2-2 CDC & Synthesis Constraints
read_xdc [list \
    [file join $constraints_dir cl_clocks_user.xdc] \
    [file join $constraints_dir cl_synth_user.xdc] \
]
set_property PROCESSING_ORDER LATE [get_files cl_clocks_user.xdc]
set_property PROCESSING_ORDER LATE [get_files cl_synth_user.xdc]

update_compile_order -fileset sources_1

# -----------------------------------------------------------------------------
# Out-of-Context Synthesis (Strict Zero-rtl/ Substitution Defines)
# -----------------------------------------------------------------------------
synth_design -mode out_of_context \
             -top ${CL} \
             -part ${DEVICE_TYPE} \
             -include_dirs $inc_dirs \
             -verilog_define XSDB_SLV_DIS \
             -verilog_define SYNTHESIS \
             -verilog_define FURSOY_S3_SRAM_MACROS_SV \
             -verilog_define FURSOY_SYNTH_SRAM_BB \
             -verilog_define FURSOY_NUM_HARTS=${FURSOY_NUM_HARTS} \
             -verilog_define FURSOY_CPU_CLK_DIV=${FURSOY_CPU_CLK_DIV} \
             -verilog_define FURSOY_EN_DDR=${FURSOY_EN_DDR} \
             -keep_equivalent_registers

# -----------------------------------------------------------------------------
# Post-Synth Constraint Integrity Assertions (Fail Loudly on Missing Targets, P0-1)
# -----------------------------------------------------------------------------
if {[llength [get_clocks -quiet clk_cpu]] == 0} {
    error "S35-M2 CONSTRAINT ASSERT FAILED: generated clock `clk_cpu` is missing after synth_design!"
}
set required_targets [list \
    [list "wr_gray_q"        {(^|.*/)wr_gray_q_reg(\[.*\])?$}] \
    [list "rd_gray_q"        {(^|.*/)rd_gray_q_reg(\[.*\])?$}] \
    [list "blk_cap_cpu_q"    {(^|.*/)u_fursoy_shell/blk_cap_cpu_q_reg(\[.*\])?$}] \
    [list "cpu_rst_n_main_q" {(^|.*/)u_fursoy_shell/cpu_rst_n_main_q_reg$}] \
    [list "rst_hbm_s1_q"     {(^|.*/)rst_hbm_s1_q_reg$}] \
    [list "mmcm_locked_s1_q" {(^|.*/)mmcm_locked_s1_q_reg$}] \
    [list "u_fursoy_shell"   {(^|.*/)u_fursoy_shell$}] \
]
foreach pair $required_targets {
    set tname [lindex $pair 0]
    set treg  [lindex $pair 1]
    set hits  [get_cells -quiet -hierarchical -regexp $treg]
    if {[llength $hits] == 0} {
        error "S35-M2 CONSTRAINT ASSERT FAILED: required target `${tname}` (${treg}) matched 0 cells!"
    }
    puts "  \[ASSERT OK\] ${tname}: [llength $hits] cell(s) matched"
}

# -----------------------------------------------------------------------------
# Mandatory S35-M2 Reports & Checkpoint (Utilization, BRAM Inference Audit, CDC, Timing)
# -----------------------------------------------------------------------------
report_utilization -hierarchical -hierarchical_depth 5 -file [file join $OUT_DIR utilization_hier.rpt]
report_utilization -file [file join $OUT_DIR utilization_top.rpt]
report_cdc -details -file [file join $OUT_DIR report_cdc.rpt]
report_cdc -summary -file [file join $OUT_DIR report_cdc_summary.rpt]
report_timing_summary -delay_type max -max_paths 25 -file [file join $OUT_DIR timing_synth.rpt]

# Automated BRAM-to-FF Fallback Audit across all fursoy_sram_1r1w_* instances (P0-2)
set fp [open [file join $OUT_DIR bram_inference_audit.rpt] w]
puts $fp "# Fursoy Slice-3.5 Post-Synth BRAM Inference Audit (N=${FURSOY_NUM_HARTS})"
puts $fp "# Expected: 0 FDRE-only macro fallbacks across all 49*N + 19 SoC SRAM macros"
set sram_cells [get_cells -quiet -hierarchical -filter {ORIG_REF_NAME =~ fursoy_sram_1r1w_* || REF_NAME =~ fursoy_sram_1r1w_*}]
puts $fp "TOTAL_SRAM_MACRO_INSTANCES=[llength $sram_cells]"
set total_bram36 0
set total_bram18 0
set total_lutram 0
set fallback_ff_count 0
foreach c $sram_cells {
    set rname  [get_property REF_NAME $c]
    set cname  [get_property NAME $c]
    set b36    [llength [get_cells -quiet -hierarchical -filter "NAME =~ ${cname}/* && PRIMITIVE_SUBGROUP == BRAM && REF_NAME =~ RAMB36*"]]
    set b18    [llength [get_cells -quiet -hierarchical -filter "NAME =~ ${cname}/* && PRIMITIVE_SUBGROUP == BRAM && REF_NAME =~ RAMB18*"]]
    set dram   [llength [get_cells -quiet -hierarchical -filter "NAME =~ ${cname}/* && PRIMITIVE_SUBGROUP == DMEM"]]
    set fdre   [llength [get_cells -quiet -hierarchical -filter "NAME =~ ${cname}/* && PRIMITIVE_SUBGROUP == FLOP_LATCH"]]
    incr total_bram36 $b36
    incr total_bram18 $b18
    incr total_lutram $dram
    set status "OK"
    if {$b36 == 0 && $b18 == 0 && $dram == 0} {
        set status "FALLBACK_FF_FAIL"
        incr fallback_ff_count
    }
    puts $fp [format "%-16s | %-30s | BRAM36=%3d BRAM18=%3d LUTRAM=%4d FDRE=%5d | %s" $status $rname $b36 $b18 $dram $fdre $cname]
}
puts $fp "SUMMARY_BRAM36=${total_bram36}"
puts $fp "SUMMARY_BRAM18=${total_bram18}"
puts $fp "SUMMARY_LUTRAM=${total_lutram}"
puts $fp "SUMMARY_FALLBACK_FF_MACROS=${fallback_ff_count}"
close $fp

if {!$QUICK_SYNTH_ONLY} {
    source ${HDK_SHELL_DIR}/build/scripts/synth_cl_footer.tcl
} else {
    write_checkpoint -force [file join $OUT_DIR synth_opt.dcp]
    close_project
    set_param sta.enableAutoGenClkNamePersistence 1
    puts "=== Fursoy S35-M2 Quick Synth Complete -> ${OUT_DIR} ==="
}
