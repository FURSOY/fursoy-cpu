// =============================================================================
// Fursoy Slice-3.5 AWS EC2 F2 PCIe Identification Defines
// =============================================================================
// Parsed directly by AWS F2 HDK's aws_build_dcp_from_cl.py (get_pcie_ids()).
// - Amazon Vendor ID 0x1D0F permits Device IDs in [0xF000 .. 0xF0FF].
// =============================================================================

`ifndef CL_ID_DEFINES_VH
`define CL_ID_DEFINES_VH

// 31:16 = PCIe Device ID (0xF035 = Fursoy Slice-3.5), 15:0 = Vendor ID (0x1D0F)
`define CL_SH_ID0       32'hF035_1D0F

// 31:16 = PCIe Subsystem ID (0x1D51), 15:0 = Subsystem Vendor ID (0xFEDC)
`define CL_SH_ID1       32'h1D51_FEDC

`endif // CL_ID_DEFINES_VH
