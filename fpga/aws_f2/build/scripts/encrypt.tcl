# =============================================================================
# Fursoy Slice-3.5 S35-M3/M4 AWS EC2 F2 Source Staging / Optional Encryption
# =============================================================================
# Sourced by AWS F2 HDK `build_all.tcl` (`source encrypt.tcl`) prior to
# `synth_cl_fursoy.tcl`. Mirrors `cl_dram_hbm_dma/build/scripts/encrypt.tcl`.
#
# Note: Frozen Fursoy core/platform RTL (`rtl/**`) and FPGA shell (`fpga/rtl/**`)
# remain 100% unmodified in `$FURSOY_REPO_DIR` per Invariant I35-1 and are
# compiled via `fursoy_cl_unit.sv` in `synth_cl_fursoy.tcl`. This script stages
# the `cl_fursoy` top-level design files from `$CL_DIR/design/` into
# `$src_post_enc_dir` as required by the AWS F2 HDK build flow.
# =============================================================================

# Remove any stale files from previous runs
if {[llength [glob -nocomplain -dir $src_post_enc_dir *]] != 0} {
  eval file delete -force [glob $src_post_enc_dir/*]
}

# Stage cl_fursoy top-level wrapper files (DO NOT include AWS shell RTL)
file copy -force $CL_DIR/design/cl_id_defines.vh              $src_post_enc_dir
file copy -force $CL_DIR/design/cl_fursoy_defines.vh          $src_post_enc_dir
file copy -force $CL_DIR/design/cl_fursoy_axi_skid.sv         $src_post_enc_dir
file copy -force $CL_DIR/design/cl_fursoy_axi_reg_slice.sv    $src_post_enc_dir
file copy -force $CL_DIR/design/cl_fursoy.sv                  $src_post_enc_dir

# Ensure writable permissions for optional encryption step
exec chmod +w {*}[glob ${src_post_enc_dir}/*]

# Optional Vivado HDL encryption (disabled when aws_build_dcp_from_cl.py --no-encrypt is used)
if {$ENCRYPT} {
  print "Encryption enabled. Encrypting cl_fursoy HDL files."
  encrypt -k ${HDK_SHELL_DIR}/build/scripts/vivado_keyfile.txt -lang verilog -quiet [glob -nocomplain -- ${src_post_enc_dir}/*.{v,sv,vh,inc}]
} else {
  print "Encryption disabled (--no-encrypt)."
}
