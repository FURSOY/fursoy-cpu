# =============================================================================
# Fursoy Slice-3.5 S35-M3/M4 Post-Route Hard Gate Audit Script (Vivado Batch)
# =============================================================================
# Invoked after `ImplCL` completes on the non-violated post-route checkpoint:
#   vivado -mode batch -source post_route_audit.tcl \
#       -tclargs <post_route_dcp> <out_dir> <num_harts>
#
# Hard Post-Route Exit Gates (fail loudly with `error` on ANY violation):
#   1. Setup timing closed:  WNS >= 0.000 ns
#   2. Hold timing closed:   WHS >= 0.000 ns
#   3. Routing 100% clean:   0 unrouted nets, 0 routing errors, 0 partially routed
#   4. DRC 100% clean:       0 DRC ERROR violations
#   5. SRAM BRAM integrity:  exact 49*N + 19 fursoy_sram_1r1w_* instances with
#                            0 BRAM-to-FF fallbacks, OR (if opt_design dissolves
#                            KEEP_HIERARCHY SOFT) physical SoC BRAM parity under
#                            WRAPPER/CL/u_fursoy_shell/u_soc (RAMB36 >= 103*N+72,
#                            RAMB18 >= 13*N+8) with 0 FF fallbacks on surviving
#                            wrappers (P1-1)
#   6. Exports `report_cdc -cells $cl_cell -summary/-details` strictly scoped to
#      `WRAPPER/CL` (P0-1) for fail-closed CDC gating (`analyze_s35_m2_fit.py`),
#      plus diagnostic unscoped `report_cdc_top_summary.rpt`.
# =============================================================================

if {$argc < 3} {
    error "Usage: post_route_audit.tcl <post_route_dcp> <out_dir> <num_harts>"
}

set POST_ROUTE_DCP  [lindex $argv 0]
set OUT_DIR         [lindex $argv 1]
set FURSOY_NUM_HARTS [lindex $argv 2]

if {![file exists $POST_ROUTE_DCP]} {
    error "POST-ROUTE AUDIT ERROR: checkpoint does not exist: ${POST_ROUTE_DCP}"
}
if {[string match "*VIOLATED.dcp" $POST_ROUTE_DCP]} {
    error "POST-ROUTE AUDIT ERROR: refusing to audit timing-violated checkpoint: ${POST_ROUTE_DCP}"
}

file mkdir $OUT_DIR
set_param general.maxThreads 8

puts "=== Fursoy S35-M3 Post-Route Hard Gate Audit ==="
puts "  DCP       : ${POST_ROUTE_DCP}"
puts "  OUT_DIR   : ${OUT_DIR}"
puts "  NUM_HARTS : ${FURSOY_NUM_HARTS}"

open_checkpoint $POST_ROUTE_DCP

# Verify mandatory CL and SoC hierarchy anchors exist (fail loudly; never run unscoped)
set cl_cell [get_cells -quiet WRAPPER/CL]
if {[llength $cl_cell] == 0} {
    error "POST-ROUTE AUDIT ERROR: required CL cell `WRAPPER/CL` not found in ${POST_ROUTE_DCP}!"
}
set soc_cell [get_cells -quiet WRAPPER/CL/u_fursoy_shell/u_soc]
if {[llength $soc_cell] == 0} {
    error "POST-ROUTE AUDIT ERROR: required SoC cell `WRAPPER/CL/u_fursoy_shell/u_soc` not found in ${POST_ROUTE_DCP}!"
}

# -----------------------------------------------------------------------------
# 1. Full Post-Route Timing, Routing, DRC, Utilization, and Scoped CL CDC Reports
# -----------------------------------------------------------------------------
report_timing_summary -delay_type min_max -max_paths 25 \
    -file [file join $OUT_DIR post_route_timing.rpt]
set route_str [report_route_status -return_string]
set rfp [open [file join $OUT_DIR post_route_route_status.rpt] w]
puts $rfp $route_str
close $rfp

report_drc -file [file join $OUT_DIR post_route_drc.rpt]
# P0-1: Scope gated CDC reports strictly to WRAPPER/CL so locked AWS small_shell
# (WRAPPER/SH, WRAPPER/IO_SHIM) internal crossings cannot falsely fail Fursoy CDC.
report_cdc -cells $cl_cell -details -file [file join $OUT_DIR report_cdc.rpt]
report_cdc -cells $cl_cell -summary -file [file join $OUT_DIR report_cdc_summary.rpt]
# Diagnostic unscoped top-level CDC summary (non-gating visibility only)
report_cdc -summary -file [file join $OUT_DIR report_cdc_top_summary.rpt]
report_utilization -hierarchical -hierarchical_depth 6 \
    -file [file join $OUT_DIR utilization_hier.rpt]
report_utilization -file [file join $OUT_DIR utilization_top.rpt]

# -----------------------------------------------------------------------------
# 2. Extract WNS & WHS from Live Timing Engine
# -----------------------------------------------------------------------------
set setup_paths [get_timing_paths -max_paths 1 -setup -sort_by slack]
set hold_paths  [get_timing_paths -max_paths 1 -hold  -sort_by slack]
if {[llength $setup_paths] == 0 || [llength $hold_paths] == 0} {
    error "POST-ROUTE AUDIT ERROR: unable to query setup/hold timing paths!"
}
set wns [get_property SLACK [lindex $setup_paths 0]]
set whs [get_property SLACK [lindex $hold_paths  0]]
puts [format "  \[TIMING\] Post-route WNS = %.3f ns | WHS = %.3f ns" $wns $whs]

# -----------------------------------------------------------------------------
# 3. Parse Route Status Counts (Unrouted / Routing Errors / Partially Routed)
# -----------------------------------------------------------------------------
# Note: Vivado 2024.1 omits `# of unrouted nets` when all routable nets are
# fully routed; parse `# of routable nets`, `# of fully routed nets`, and
# `# of nets with routing errors` cleanly, plus optional unrouted/partial lines.
set routable_nets 0
set fully_routed_nets 0
set unrouted_nets 0
set routing_errors 0
set partial_nets 0
if {[regexp {# of routable nets[.\s]*:\s*([0-9]+)} $route_str -> m_rt]} {
    set routable_nets $m_rt
} else {
    error "POST-ROUTE AUDIT ERROR: failed to parse '# of routable nets' from report_route_status!"
}
if {[regexp {# of fully routed nets[.\s]*:\s*([0-9]+)} $route_str -> m_fr]} {
    set fully_routed_nets $m_fr
} else {
    error "POST-ROUTE AUDIT ERROR: failed to parse '# of fully routed nets' from report_route_status!"
}
if {[regexp {# of unrouted nets[.\s]*:\s*([0-9]+)} $route_str -> m_unr]} {
    set unrouted_nets $m_unr
} else {
    set unrouted_nets [expr {$routable_nets - $fully_routed_nets}]
}
if {[regexp {# of nets with routing errors[.\s]*:\s*([0-9]+)} $route_str -> m_err]} {
    set routing_errors $m_err
} else {
    error "POST-ROUTE AUDIT ERROR: failed to parse '# of nets with routing errors' from report_route_status!"
}
if {[regexp {# of partially routed nets[.\s]*:\s*([0-9]+)} $route_str -> m_part]} {
    set partial_nets $m_part
}
puts "  \[ROUTE\]  routable=${routable_nets} fully_routed=${fully_routed_nets} unrouted=${unrouted_nets} routing_errors=${routing_errors} partially_routed=${partial_nets}"

# -----------------------------------------------------------------------------
# 4. Count Post-Route DRC Errors
# -----------------------------------------------------------------------------
set drc_err_objs [get_drc_violations -quiet -filter {SEVERITY == Error || SEVERITY == "Critical Warning"}]
set drc_errors [llength [get_drc_violations -quiet -filter {SEVERITY == Error}]]
set drc_crit   [llength [get_drc_violations -quiet -filter {SEVERITY == "Critical Warning"}]]
puts "  \[DRC\]    errors=${drc_errors} critical_warnings=${drc_crit}"

# -----------------------------------------------------------------------------
# 5. Post-Route SRAM Macro & Physical SoC BRAM Parity Audit (P1-1)
# -----------------------------------------------------------------------------
set expected_srams   [expr {49 * $FURSOY_NUM_HARTS + 19}]
set expected_soc_b36 [expr {103 * $FURSOY_NUM_HARTS + 72}]
set expected_soc_b18 [expr {13 * $FURSOY_NUM_HARTS + 8}]
set fp [open [file join $OUT_DIR bram_inference_audit.rpt] w]
puts $fp "# Fursoy Slice-3.5 Post-Route BRAM Integrity Audit (N=${FURSOY_NUM_HARTS})"
puts $fp "# Expected: ${expected_srams} macros (0 FDRE-only fallbacks) OR physical SoC BRAM parity (RAMB36>=${expected_soc_b36}, RAMB18>=${expected_soc_b18}, 0 fallbacks)"
set sram_cells [get_cells -quiet -hierarchical -filter {NAME =~ WRAPPER/CL/* && (ORIG_REF_NAME =~ fursoy_sram_1r1w_* || REF_NAME =~ fursoy_sram_1r1w_*)}]
set total_srams [llength $sram_cells]
puts $fp "TOTAL_SRAM_MACRO_INSTANCES=${total_srams}"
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

# Direct physical SoC BRAM primitive count under WRAPPER/CL/u_fursoy_shell/u_soc
# (robust when opt_design dissolves KEEP_HIERARCHY SOFT on some SRAM wrappers)
set soc_b36 [llength [get_cells -quiet -hierarchical -filter {NAME =~ WRAPPER/CL/u_fursoy_shell/u_soc/* && PRIMITIVE_SUBGROUP == BRAM && REF_NAME =~ RAMB36*}]]
set soc_b18 [llength [get_cells -quiet -hierarchical -filter {NAME =~ WRAPPER/CL/u_fursoy_shell/u_soc/* && PRIMITIVE_SUBGROUP == BRAM && REF_NAME =~ RAMB18*}]]
set macro_audit_ok [expr {$total_srams == $expected_srams && $fallback_ff_count == 0}]
set physical_parity_ok [expr {$fallback_ff_count == 0 && $soc_b36 >= $expected_soc_b36 && $soc_b18 >= $expected_soc_b18}]
set post_route_bram_parity_ok [expr {($macro_audit_ok || $physical_parity_ok) ? 1 : 0}]

puts $fp "SUMMARY_BRAM36=${total_bram36}"
puts $fp "SUMMARY_BRAM18=${total_bram18}"
puts $fp "SUMMARY_LUTRAM=${total_lutram}"
puts $fp "SUMMARY_FALLBACK_FF_MACROS=${fallback_ff_count}"
puts $fp "SOC_PHYSICAL_BRAM36=${soc_b36}"
puts $fp "SOC_PHYSICAL_BRAM18=${soc_b18}"
puts $fp "EXPECTED_SOC_BRAM36=${expected_soc_b36}"
puts $fp "EXPECTED_SOC_BRAM18=${expected_soc_b18}"
puts $fp "POST_ROUTE_BRAM_PARITY_OK=${post_route_bram_parity_ok}"
close $fp
puts "  \[BRAM\]   macros=${total_srams}/${expected_srams} wrapper_b36=${total_bram36} wrapper_b18=${total_bram18} soc_phys_b36=${soc_b36}/${expected_soc_b36} soc_phys_b18=${soc_b18}/${expected_soc_b18} fallback_ff=${fallback_ff_count} parity_ok=${post_route_bram_parity_ok}"

# -----------------------------------------------------------------------------
# 6. Write Machine-Readable Summary & Enforce Hard Exit Gates
# -----------------------------------------------------------------------------
set sfp [open [file join $OUT_DIR post_route_gate_summary.txt] w]
puts $sfp "WNS_NS=${wns}"
puts $sfp "WHS_NS=${whs}"
puts $sfp "UNROUTED_NETS=${unrouted_nets}"
puts $sfp "ROUTING_ERRORS=${routing_errors}"
puts $sfp "PARTIALLY_ROUTED_NETS=${partial_nets}"
puts $sfp "DRC_ERRORS=${drc_errors}"
puts $sfp "DRC_CRITICAL_WARNINGS=${drc_crit}"
puts $sfp "SRAM_MACROS_FOUND=${total_srams}"
puts $sfp "SRAM_MACROS_EXPECTED=${expected_srams}"
puts $sfp "SRAM_BRAM36=${total_bram36}"
puts $sfp "SRAM_BRAM18=${total_bram18}"
puts $sfp "SRAM_LUTRAM=${total_lutram}"
puts $sfp "SRAM_FALLBACK_FF=${fallback_ff_count}"
puts $sfp "SOC_PHYSICAL_BRAM36=${soc_b36}"
puts $sfp "SOC_PHYSICAL_BRAM18=${soc_b18}"
puts $sfp "EXPECTED_SOC_BRAM36=${expected_soc_b36}"
puts $sfp "EXPECTED_SOC_BRAM18=${expected_soc_b18}"
puts $sfp "POST_ROUTE_BRAM_PARITY_OK=${post_route_bram_parity_ok}"
close $sfp

close_design

set gate_failures [list]
if {$wns < 0.0} {
    lappend gate_failures "WNS_NS=${wns} < 0.000"
}
if {$whs < 0.0} {
    lappend gate_failures "WHS_NS=${whs} < 0.000"
}
if {$unrouted_nets != 0 || $routing_errors != 0 || $partial_nets != 0} {
    lappend gate_failures "routing not clean (unrouted=${unrouted_nets}, errors=${routing_errors}, partial=${partial_nets})"
}
if {$drc_errors != 0} {
    lappend gate_failures "DRC_ERRORS=${drc_errors} != 0"
}
if {!$post_route_bram_parity_ok} {
    lappend gate_failures "SRAM BRAM audit failed (macros=${total_srams}/${expected_srams}, fallback_ff=${fallback_ff_count}, soc_phys_b36=${soc_b36}/${expected_soc_b36}, soc_phys_b18=${soc_b18}/${expected_soc_b18})"
}

if {[llength $gate_failures] > 0} {
    error "POST-ROUTE HARD GATE FAILED: [join $gate_failures {; }]"
}

puts "=== Fursoy S35-M3 Post-Route Hard Gate Audit PASSED ==="
