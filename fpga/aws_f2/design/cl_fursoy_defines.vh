// =============================================================================
// Fursoy Slice-3.5 AWS EC2 F2 Custom Logic Configuration Defines
// =============================================================================
// Pinned upstream AWS F2 HDK reference:
//   Repo:   https://github.com/aws/aws-fpga.git (branch: f2)
//   Commit: e023d3b325a1c2215f30a16d7865322daa820929
//   Shell:  SMALL_SHELL (~88% CL available; PCIS/OCL in SLR1, sh_ddr in SLR2)
//
// Zero-rtl/ SRAM substitution (Invariant I35-1 / I35-2):
//   Compile frozen rtl/** with:
//     -DFURSOY_S3_SRAM_MACROS_SV -DFURSOY_SYNTH_SRAM_BB -DSYNTHESIS
//   and supply fpga/rtl/fursoy_s3_sram_macros_fpga.sv.
// =============================================================================

`ifndef CL_FURSOY_DEFINES_VH
`define CL_FURSOY_DEFINES_VH

`define CL_NAME cl_fursoy

// Default hart count (override via Vivado -verilog_define FURSOY_NUM_HARTS=2 for N=2 SMP AFI)
`ifndef FURSOY_NUM_HARTS
  `define FURSOY_NUM_HARTS 1
`endif

// Default CPU MMCM divider from 1000 MHz VCO (100 MHz clk_hbm_ref * 10):
//   40.0 = 25.00 MHz (default primary target)
//   25.0 = 40.00 MHz (stretch)
//   50.0 = 20.00 MHz (approved fallback #1)
//   60.0 = 16.67 MHz (approved fallback #2)
`ifndef FURSOY_CPU_CLK_DIV
  `define FURSOY_CPU_CLK_DIV 40.0
`endif

// AWS F2 DDR4 DIMM enabled (single 64 GiB DDR4 controller in SLR2)
`ifndef FURSOY_EN_DDR
  `define FURSOY_EN_DDR 1
`endif

`endif // CL_FURSOY_DEFINES_VH
