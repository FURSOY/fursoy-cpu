# Fursoy CPU — Slice-3.5 Architecture Specification (FPGA Bring-Up & Real Linux Distribution)

- **Document:** `docs/architecture/slice35-v1.md`
- **Status:** `CANONICAL FINAL SPECIFICATION — VERIFIED ON AWS EC2 F2 (AMD VU47P)`
- **Hardware Scope:** `RV64IMAFDC (Zca+Zcd) + Zba + Zbb + Zicsr + Zifencei + Sstc + Zicboz + Sv39 + 16-entry PMP` (`misa = 64'h8000_0000_0014_112D`, `misa.V = 0`) · `fursoy_s2_soc` (`NUM_HARTS = 1`, `SMP_COHERENCE_EN = 1`, `256 KiB` 8-way inclusive sync-SRAM L2, coherent `VirtIO-blk` MMIO v2 DMA, 16B 16550A UART RX FIFO)
- **Canonical Hardware Manifest Hashes:**
  - `rtl_sha256`: `3991ab6caae41c204830ddb4298c999c77eca9c5e457d3d6338a6bcbcdd6797e`
  - `core_only_rtl_sha256`: `171d2de12283c0fc50d511959650f23d3af8396ff300215811a14c871f7893b7`
  - `fpga_rtl_sha256`: `e0b4f96d5c270556e0525750c3b7f7a16346d874ab0d1d573a2933fa4b17e544`
  - `sram_fpga_sha256`: `fa736b0e4e4d9765ede6af5a1310fee7c48b0dccbe7c22fde9ad2be4b5f4362e`

---

## 1. Objective & Design Invariants

Slice-3.5 brings the Fursoy CPU onto physical FPGA silicon (**AWS EC2 F2 `f2.6xlarge`**, AMD Virtex UltraScale+ **VU47P**, `xcvu47p-fsvh2892-2-e`) running **unmodified upstream OpenSBI `v1.5.1`**, **unmodified mainline Linux `6.6.50`**, and a full **Alpine Linux `3.21` (`riscv64` / `musl`)** root filesystem over coherent `VirtIO-blk` `ext4` with native on-FPGA `gcc 14.2.0 -O2` compilation, cold-reboot persistence, and sustained multi-billion-cycle stability soaking.

1. **ASIC / FPGA Parity:** The production `fursoy_s1_core` and `fursoy_s2_soc` RTL executes unchanged on FPGA; all `13` synchronous SRAM macro templates (`68` instances for `N=1`: `49` core + `19` L2) are substituted at compile time via `-DFURSOY_S3_SRAM_MACROS_SV -DFURSOY_SYNTH_SRAM_BB` with pure-SystemVerilog BRAM-inferring wrappers in [`fpga/rtl/fursoy_s3_sram_macros_fpga.sv`](../../fpga/rtl/fursoy_s3_sram_macros_fpga.sv) verified cycle-for-cycle against [`rtl/core/fursoy_s3_sram_macros.sv`](../../rtl/core/fursoy_s3_sram_macros.sv).
2. **True BRAM Inference (`0` FF Fallback):** Split-way sub-arrays for non-byte-masked SRAMs and explicit byte-lane `wmask` write loops ensure all `68/68` SoC SRAM macros infer exact physical **`175` RAMB36 + `21` RAMB18** (`0` LUTRAM, `0` FDRE fallback).
3. **Clean Clock-Domain Crossing & Reset Interlock:** All crossings between `clk_cpu` (`25 MHz`, derived via local `MMCME4_ADV` from `clk_hbm_ref = 100 MHz`) and `clk_main_a0` (`250 MHz`) use Gray-coded async FIFOs, registered 2-FF synchronizers, or toggle-handshake snapshot registers, constrained with `set_max_delay -datapath_only` / `set_false_path` in [`fpga/aws_f2/build/constraints/cl_clocks_user.xdc`](../../fpga/aws_f2/build/constraints/cl_clocks_user.xdc).
4. **Quiesced BAR4 Host Access Interlock:** Host `PCIS` BAR4 DDR4 reads/writes (`M0` on the 3-to-1 512-bit AXI4 interconnect) are gated by the registered `m0_pcis_enable_main_q` interlock (`cpu_rst_main && dram_idle_main && blk_idle_main`), preventing host-vs-SoC DDR4 collisions while running and guaranteeing clean filesystem dumps after `sync && poweroff`.

---

## 2. FPGA Shell & AWS EC2 F2 Small Shell Architecture

Per AWS F2 HDK (`small_shell`, `ShellVersion = 0x10212415`, `PciId = 0x1d0f:0xf035`), Small Shell anchors `PCIS` and `OCL` in **SLR1** and the single `64 GiB` 72-bit ECC DDR4 DIMM controller (`sh_ddr.sv`) in **SLR2**. Host DDR4 load/dump uses **Small Shell BAR4 (`resource4_wc` `mmap`)** while OCL control/UART uses **BAR0 (`32`-bit AXI4-Lite @ `250 MHz`)**:

```text
+======================================================================================+
|  AWS EC2 f2.6xlarge Host (Linux)                                                     |
|  - fursoy_f2_ctl: BAR4 resource4_wc mmap DDR4 ECC zero-scrub/load/dump,              |
|    BAR0 OCL UART console & reset/telemetry control, host e2fsck/debugfs forensics    |
+========================+====================================+========================+
                         | Small Shell OCL (32b AXI4-Lite)    | Small Shell PCIS (512b AXI4)
                         | @ clk_main_a0 = 250 MHz (SLR1)     | BAR4 resource4_wc mmap (SLR1)
                         v                                    v
+======================================================================================+
|  AMD VU47P Custom Logic (cl_fursoy) — Local MMCM: clk_hbm_ref (100 MHz) -> 25 MHz    |
|  Reset gate: cpu_rst_eff = ocl_cpu_rst_q || !mmcm_locked || !sh_cl_ddr_stat_ready    |
|                                                                                      |
|  [SLR0 / SLR1 / SLR2 — Unpinned across parent pblock_CL via SSI_SpreadLogic_high]    |
|   +-------------------------------------------------------------------------------+  |
|   |  Core 0 (fursoy_s1_core, 442.1k LUTs, 103 RAMB36 + 13 RAMB18)                 |  |
|   +---------------------------------------+---------------------------------------+  |
|                                           |                                          |
|  [SLR1 — pblock_CL_SLR1 (PCIS / OCL Anchor + Uncore)]                                |
|   +---------------------------+  +------------------------------------------------+  |
|   | OCL Control & UART Bridge |  | fursoy_s2_coherence_mgr + 256 KiB L2 (72/8)    |  |
|   | - BAR0 0x00..0x4C regs    |  | + fursoy_s3_virtio_blk + PLIC + CLINT + UART   |  |
|   | - 16 KiB TX / 4 KiB RX    |  +-----------+----------------------+-------------+  |
|   |   Async BRAM FIFOs        |              | dram_* (M1)          | blk_* (M2)     |
|   +---------------------------+              v (CDC 25<->250 MHz)   v (CDC)          |
|                                  +------------------------------------------------+  |
|                                  | 3-to-1 512-bit AXI4 Interconnect @ 250 MHz     |  |
|                                  |  M0: PCIS BAR4 (gated by m0_pcis_enable_main_q)|  |
|                                  |  M1: SoC DRAM  [0x00_0000_0000..0x00_0FFF_FFFF]|  |
|                                  |      (256 MiB, sub 0x8000_0000, bounds check)  |  |
|                                  |  M2: VirtIO    [0x01_0000_0000..0x01_7FFF_FFFF]|  |
|                                  |      (2 GiB window, OOB -> blk_rsp_error_i=1)  |  |
|                                  +-----------------------+------------------------+  |
|                                                          | 512b AXI4 Register Slices |
|  [SLR2 — pblock_CL_SLR2 (sh_ddr Physical Anchor)]        v (SLR1 <-> SLR2 crossing)  |
|                                          +----------------------------------------+  |
|                                          | AWS F2 Single 64 GiB ECC DDR4 (`sh_ddr`)|  |
|                                          |  - [0x00_0000_0000..0x00_0FFF_FFFF]    |  |
|                                          |    256 MiB Fursoy CPU Main DRAM        |  |
|                                          |  - [0x01_0000_0000..0x01_7FFF_FFFF]    |  |
|                                          |    2 GiB VirtIO-blk Backing Window     |  |
|                                          +----------------------------------------+  |
+======================================================================================+
```

### 2.1 OCL BAR0 Register Map (`fursoy_fpga_ocl_uart_ctrl.sv` / `software/fpga/host/fursoy_f2_regs.h`)

| Offset | Register | Access | Description |
| :--- | :--- | :---: | :--- |
| `0x00` | `REG_CTRL` | RW | `bit[0]` `cpu_rst` (reset default `1`), `bit[1]` `frontend_en` |
| `0x04` | `REG_STAT` | RO | Pure `clk_main_a0` status: `[0]=cpu_rst`, `[1]=mmcm_locked`, `[2]=ddr_ready`, `[3]=blk_idle`, `[4]=tx_empty`, `[5]=tx_full_main` (`tx_count >= 16384`), `[6]=dram_idle`, `[7]=rx_full_main`, `[15:8]=NUM_HARTS`, `[30:16]=tx_fifo_rd_count` (15-bit live TX FIFO occupancy). `BAR4` safe mask is `cpu_rst \| mmcm_locked \| ddr_ready \| blk_idle \| dram_idle` (`0x4F`). |
| `0x08` | `REG_UART_TX` | RO | Pop `16 KiB` async TX FIFO (`bit[31]` valid, `bits[7:0]` byte) |
| `0x0C` | `REG_UART_RX` | WO | Push `4 KiB` async RX FIFO (`bits[7:0]` byte, gated by `!cpu_rst`) |
| `0x10` | `REG_TX_OVF` | RO | Sticky 32-bit TX FIFO overflow counter (must stay `0`) |
| `0x14`..`0x18` | `REG_BLK_CAP_LO`, `REG_BLK_CAP_HI` | RW | `VirtIO-blk` capacity in 512-byte sectors (`[31:0]` / `[63:32]`, latched in reset) |
| `0x1C` | `REG_DRAM_ERR` | RO | DRAM AXI4 bridge error counter (must stay `0`) |
| `0x20` | `REG_BLK_ERR` | RO | `VirtIO-blk` AXI4 bridge error counter (must stay `0`) |
| `0x24`..`0x28` | `REG_MCYCLE_LO`, `REG_MCYCLE_HI` | RO | Hart 0 `mcycle[31:0]` / `[63:32]` (reading `LO` coherently latches `HI` from internal toggle-handshake CDC snapshot) |
| `0x2C`..`0x30` | `REG_MINSTRET_LO`, `REG_MINSTRET_HI` | RO | Hart 0 `minstret[31:0]` / `[63:32]` (reading `LO` coherently latches `HI`) |
| `0x34` | `REG_MAGIC` | RO | `0x46555235` (`"FUR5"`) |
| `0x38` | `REG_DIAG` | RO | `[3:0]=wfi_sleep`, `[7:4]=retire_exc` (`0x3C` reserved, reads `0`) |
| `0x40`..`0x4C` | `REG_DBG_PC_LO/HI`, `REG_DBG_CORE_STAT`, `REG_DBG_MEM_STAT` | RO | Read-only Hart 0 `rob_head_pc` (reading `LO` latches `HI`), core/ROB/LSU/L1D/AMO/PTW/TRT status (`0x48`), and ITLB/L1I/WBB/Coherence/AGU status (`0x4C`) inside the toggle-handshake CDC snapshot |

### 2.2 DDR4 ECC Initialization
AWS F2 `sh_ddr` operates 72-bit ECC DDR4 and signals uncorrectable ECC via AXI `RRESP != 0` on unwritten DIMM lines. Before releasing CPU reset, `fursoy_f2_ctl zero` scrubs the entire `256 MiB` `M1` DRAM window (`0x00_0000_0000..0x00_0FFF_FFFF`) over BAR4 (`~734 ms` cold, `~75 ms` warm) before loading OpenSBI and Linux.

---

## 3. Linux Distribution & Software Stack

- **Firmware:** Unmodified upstream **OpenSBI `v1.5.1`** (`43cace6`, `fw_jump`), providing M-mode misaligned load/store emulation (`lib/sbi/sbi_trap_ldst.c` with `mstatus.MPRV`/`MXR` across Sv39 and 16-entry PMP) and real 16-entry PMP lockdown.
- **Kernel:** Unmodified mainline **Linux `6.6.50`** built with [`software/linux/fursoy_s35_fpga_defconfig`](../../software/linux/fursoy_s35_fpga_defconfig) (`CONFIG_INITRAMFS_SOURCE=""`, `root=/dev/vda rw rootwait console=ttyS0,115200 earlycon=sbi`, `CONFIG_RISCV_ISA_C=y`, `CONFIG_FPU=y`, `CONFIG_RISCV_ISA_ZBB=y`, `CONFIG_RISCV_ISA_ZICBOZ=y`, `CONFIG_SWAP=y`, `CONFIG_EXT4_FS=y`, `CONFIG_VIRTIO_BLK=y`, `CONFIG_SERIAL_8250=y`).
- **Root Filesystem:** **`1 GiB` `Alpine Linux 3.21` (`riscv64` / `musl`) `ext4`** image containing `alpine-base`, `openrc`, `build-base` (`gcc 14.2.0`, `make`, `binutils`, `musl-dev`), `python3` (`3.12.16`), `bash` (`5.2.37`), `coreutils`, `util-linux`, a dense `256 MiB` `/swapfile` (verified non-sparse via `debugfs`), the userspace misaligned access suite (`s35_misalign_test`), and raw CoreMark C sources (prebuilt binary verified absent prior to on-FPGA build).

---

## 4. Verification Milestones & Achieved VU47P Silicon Results

| Milestone | Scope & Artifact | Verified Technical Result |
| :--- | :--- | :--- |
| **`S35-M1`** | Local FPGA SRAM wrappers, AXI4/OCL shell, `N=1` coherent DMA & Alpine smoke ([`results/s35-m1-closeout.json`](../../results/s35-m1-closeout.json)) | `13/13` SRAM differential parity (`781,560` checks, `0` mismatches); dual-define Verilator lint `0W/0E`; `5/5` bridge suites PASS; `N=1` coherent DMA `T1..T6` PASS (`0` SWMR violations); `-DSYNTHESIS` shell OpenSBI+Linux boot smoke PASS. |
| **`S35-M2`** | Vivado 2024.1 `N=1` VU47P synthesis, BRAM/CDC audit & sizing ([`results/s35-m2-closeout.json`](../../results/s35-m2-closeout.json)) | `cl_fursoy` = `517,974` LUTs (`46.25%` CL), `core0` = `448,639` LUTs (projected `N=2` = `86.73%` CL -> selected `N=1, SMP_COHERENCE_EN=1`); `68/68` SRAM macros in BRAM (`175` RAMB36 + `21` RAMB18, `0` FF fallbacks); `+21.002 ns` post-synth `clk_cpu` slack. |
| **`S35-M3`** | Full AWS F2 Small Shell VU47P P&R, post-route hard audit & bitstream generation ([`results/s35-m3-closeout.json`](../../results/s35-m3-closeout.json)) | `SSI_SpreadLogic_high` + single-pass `AggressiveExplore` routing (`640,712 / 640,712` nets, `0` unrouted/errors, `0` DRC errors/crit warnings); overall **`WNS = +0.080 ns`**, **`WHS = +0.010 ns`**, **`WPWS = 0.000 ns`** (`0` failing / `687,238` setup); **`clk_cpu` (`25 MHz`) `WNS = +2.046 ns` (`26.35 MHz`)**; **`clk_main_a0` (`250 MHz`) `WNS = +0.091 ns` (`255.82 MHz`)**; `CL = 510,980` LUTs (`45.62%`), `261,230` FFs, `206` RAMB36, `22` RAMB18, `3` DSP (`SLR0/1/2` = `33.84% / 52.04% / 32.48%`); `u_soc` exact `175/21` BRAM parity (`POST_ROUTE_BRAM_PARITY_OK=1`); scoped `WRAPPER/CL` Fursoy CDC **`2,643 / 2,643` Safe** (`0` Critical/Unsafe/Unknown); identical AWS backend timing + `write_bitstream` `00:25:39` PASS. |
| **`S35-M5`** | Real-FPGA `f2.6xlarge` Alpine Linux bring-up, native `gcc -O2` CoreMark, reboot persistence & `35 min` soak ([`results/s35-m5-closeout.json`](../../results/s35-m5-closeout.json)) | **`8 / 8` gates PASS:** Unmodified `OpenSBI v1.5.1` + `Linux 6.6.50` + `Alpine 3.21` OpenRC login in **`84.7 s`** (`isa: rv64imafdc_zicboz_zicsr_zifencei_zba_zbb_sstc`, `256 MiB` swap active); measured clock **`25,005,936.66 Hz` (`0.0237%` err)**; `s35_misalign_test` (`282` checks, `page_straddle_ok=1`), `apk`, `bash`, `gcc 14.2.0`, `python3 -m unittest` PASS; native on-FPGA `gcc -O2` CoreMark (`240.65 s` compile, per-run build provenance nonce) **`68.8964 it/s` (`2.7559 CM/MHz`)**, exact CRCs; Cold Reboot #2 `64 MiB` persistence without disk reload + `5,120 B` UART RX echo PASS; **`35.08 min` continuous soak** (`52.61B` soak cycles, `60.44B` Boot2+Soak `mcycle`, `48.30B` `minstret`, `0.7991` avg IPC / `19.98M` IPS, `65` iters, `32` `gcc -O2` rebuilds, `33` `python3` runs, `194M` atomic ops, `536.3M` DDR4 txns, `0` kernel/hardware errors, `tx_ovf=0`, `dram_err=0`, `blk_err=0`); quiesced BAR4 `1 GiB` dump verified by host **`e2fsck -fn` (`rc=0`)** + **`debugfs`** exact SHA-256 match on both CoreMark ELF and `64 MiB` file. |

> **Milestone Numbering & Baseline Note:** `S35-M3` combines full Vivado VU47P P&R (`M3`) and AWS F2 bitstream/AFI generation (`M4`) into a single closeout artifact (`M1 → M2 → M3 → M5`). [`results/s35-m1-closeout.json`](../../results/s35-m1-closeout.json) records the initial pre-hardening shell/bridge/DMA integration baseline; preflight lint, BRAM parity, bridge suites, and `N=1` coherent DMA were re-verified on the final `3991ab6c...` / `e0b4f96d...` silicon baseline.
