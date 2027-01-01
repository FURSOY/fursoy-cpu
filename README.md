# Fursoy

**Fursoy** is an open-source, clean-room 64-bit Out-of-Order superscalar RISC-V processor and directory-coherent multicore SoC written from scratch in SystemVerilog. It boots unmodified upstream OpenSBI, mainline Linux 6.6.50, and Alpine Linux 3.21 on real AMD VU47P FPGA silicon (`v3.5-fpga`), and is verified end-to-end with open-source simulation, compliance, and static timing toolchains.

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-0a7c86.svg)](LICENSE)
[![RISCOF 376/376](https://img.shields.io/badge/RISCOF-376%2F376%20PASS-0f766e.svg)](docs/VERIFICATION.md#1-slice-4-closeout-verification-000-local--single-final-rtl_sha256--464ca0b2dffb)
[![45nm OpenSTA >=500 MHz](https://img.shields.io/badge/Nangate45%20STA-45%2F45%20%E2%89%A5500%20MHz-1d4ed8.svg)](docs/VERIFICATION.md#5-pre-layout-500-mhz-nangate-45nm-opensta-45--45-256-mib--5--5-2-gib-pass)
[![AWS EC2 F2 Live Silicon](https://img.shields.io/badge/AWS%20EC2%20F2-v3.5--fpga%20Live%20AFI-0b5d63.svg)](https://github.com/FURSOY/fursoy-cpu/releases/tag/v3.5-fpga)

**[Interactive Architecture & Telemetry — fursoy.com](https://fursoy.com/)** &nbsp;·&nbsp; **[Full Verification & Audit Report — docs/VERIFICATION.md](docs/VERIFICATION.md)** &nbsp;·&nbsp; **[AWS F2 Releases](https://github.com/FURSOY/fursoy-cpu/releases/tag/v3.5-fpga)**

---

### At a Glance (`Slice-4` RTL + `v3.5-fpga` Real Silicon)

| CoreMark RVC (`-O3`) | Official RISCOF | Pre-Layout 45nm STA | Projected FPGA Core Size | Live AWS F2 Silicon |
| :---: | :---: | :---: | :---: | :---: |
| **`5.11 CM/MHz`**<br><sub>`101.0%` RVC parity (`+15.4%`)</sub> | **`376 / 376`**<br><sub>`100%` PASS · `0` failures</sub> | **`>= 500 MHz`**<br><sub>All 45 blocks pass (`256M` & `2G`)</sub> | **`-35.2%` LUTs**<br><sub>`286.5k` vs `442.1k` VU47P LUTs</sub> | **`52.6B` Cycles**<br><sub>`35 min` Alpine soak · `0` errors</sub> |

---

## Core & Coherent SoC Microarchitecture (`Slice-4`)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/fursoy_s4_microarch-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/fursoy_s4_microarch-light.svg">
  <img alt="Fursoy Slice-4 Microarchitecture Block Diagram — fursoy_s1_core and coherent fursoy_s2_soc" src="docs/assets/fursoy_s4_microarch-light.svg" width="100%">
</picture>

---

## Why Fursoy

- **Real Synchronous SRAM Architecture:** Built around real 1-cycle synchronous SRAM macros (`33` core + `19` L2 = `52` active macros in Slice-4, zero synthesizable flop-array shortcuts) that map cleanly to both Nangate 45nm Liberty models and pure-SystemVerilog UltraScale+ BRAM wrappers (`0` FF fallbacks).
- **Unmodified Upstream Linux & Alpine on Real FPGA Silicon:** Runs unmodified OpenSBI `v1.5.1`, mainline Linux `6.6.50`, and Alpine Linux `3.21` (`ext4` over coherent `VirtIO-blk` DMA) on a public AWS EC2 F2 AMD VU47P image (`v3.5-fpga`), compiling CoreMark natively on-FPGA with `gcc 14.2.0` and completing a `35 min` / `52.61B`-cycle / `194M`-atomic soak with `0` errors.
- **Scalar RVA22/23 & Directory-Coherent Multicore SoC (`1→4` Harts, `2 GiB` FPGA DRAM):** Implements `RV64GC` plus `Zba`/`Zbb`/`Zbs`/`Zicond`/`Zcb`/`Zihintpause`/`Sstc`/`Zicboz`/`Zicbom`/`Zicbop`/`Svpbmt`/`Svinval`, `mconfigptr`, Sv39 virtual memory, `16`-entry hardware PMP (with Priv 1.13 WARL-0), a `256 KiB` 8-way inclusive MESI L2, and lockstep `2 GiB` FPGA DRAM (`256 MiB` local sim default).
- **Reproducible Open-Source Verification (`$0.00` Local Slice-4 Closure):** Every single metric, benchmark, compliance check (`376/376` RISCOF, `1.05M`-vector FMA diff TB, `10k`-iter RVWMO SMP litmus), and `45/45` `>= 500 MHz` OpenSTA result is bound to a single canonical RTL SHA (`464ca0b2dffb...`) in machine-readable [`results/*.json`](results/) artifacts — see the complete audit tables in [`docs/VERIFICATION.md`](docs/VERIFICATION.md).

---

## Pipeline, Evolution & Physical Layout

### 12-Stage Pipeline & `v3.5-fpga` → `Slice-4` Architectural Leap

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/fursoy_s4_pipeline_evolution-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/fursoy_s4_pipeline_evolution-light.svg">
  <img alt="Fursoy Slice-4 12-Stage Pipeline and v3.5-fpga to Slice-4 Architectural Evolution" src="docs/assets/fursoy_s4_pipeline_evolution-light.svg" width="100%">
</picture>

### Slice-4 Full-Core Physical Layout Visualization (`fursoy_s1_core` · `RVV_EN=0` · 33 Sync SRAMs, Nangate 45nm)

<p align="center">
  <img alt="Fursoy Slice-4 fursoy_s1_core Nangate 45nm OpenROAD placement, 14-level H-tree CTS, and 33-SRAM macro layout visualization" src="docs/assets/fursoy_s4_die.png" width="76%">
</p>

> *Real bottom-up Nangate 45nm Slice-4 `fursoy_s1_core` (`RVV_EN=0`, `2,903.45 kGE` active core, `0` RVV modules) assembly → `OpenROAD 2.0` floorplan (`2,433.9 × 2,624.1 µm` die, `63.75%` placement utilization), `33`-SRAM perimeter macro placement (`13` BPU top, `10` L1I left, `10` L1D right; `0` overlaps/overhangs), `1,752,418`-cell global/detailed placement & `14`-level H-tree CTS (`192,873` sinks, `17,657` clock buffers, `0%` post-CTS legalization HPWL delta) at `12bb81f` (`rtl_sha256: 464ca0b2dffb...`; interconnect rendered deterministically from the OpenROAD DEF) — pre-route physical layout visualization, not taped-out ASIC GDSII.*

---

## Architecture Summary

| Subsystem | Key Parameters (`Slice-4`) | Primary RTL & Specifications |
| :--- | :--- | :--- |
| **ISA, Privilege & PMP** | `RV64IMAFDC (Zca+Zcd+Zcb)` + `Zba/Zbb/Zbs/Zicond/Zicsr/Zifencei/Zihintpause/Sstc/Zicboz/Zicbom/Zicbop/Svpbmt/Svinval` · `mconfigptr` (`0xF15`) · `M/S/U` · Sv39 (`16b` ASID) · `16`-entry pre-decoded PMP (+ Priv 1.13 WARL-0) | [`fursoy_s1_decode.sv`](rtl/core/fursoy_s1_decode.sv), [`fursoy_s1_csr.sv`](rtl/core/fursoy_s1_csr.sv), [`fursoy_s1_pmp.sv`](rtl/core/fursoy_s1_pmp.sv) · [`pmp-v1.md`](docs/architecture/pmp-v1.md) |
| **Frontend, RVC & BPU** | 2-wide fetch/decode (`IALIGN = 16`, 8-halfword streaming RVC aligner, `FETCH_QUEUE_DEPTH = 16`) · **13 sync-SRAM BPU:** `1,024`-ent 2-way BTB + `32`-ent uBTB (4-hw de-aliased), `4×512×32` TAGE, `128`-ent IBP, `16`-ent pointer-RAS | [`fursoy_s1_frontend.sv`](rtl/core/fursoy_s1_frontend.sv), [`fursoy_s1_rvc_expand.sv`](rtl/core/fursoy_s1_rvc_expand.sv), [`fursoy_s1_bpu.sv`](rtl/core/fursoy_s1_bpu.sv) · [`slice4-v1.md`](docs/architecture/slice4-v1.md) |
| **Out-of-Order Engine** | `128`-entry ROB (2W alloc/retire, 2-bank cold-payload offload, `rob_dist` oldest-exc) · `16` single-cycle recovery checkpoints · `160`-ent INT PRF (FPGA LVT + 4-bank LUTRAM), `64`-ent FP PRF · `INT_IQ 40`, `MEM_IQ 32`, `FP_IQ 16` | [`fursoy_s1_rob.sv`](rtl/core/fursoy_s1_rob.sv), [`fursoy_s1_substrate.sv`](rtl/core/fursoy_s1_substrate.sv), [`fursoy_s1_int_iq.sv`](rtl/core/fursoy_s1_int_iq.sv), [`fursoy_s1_mem_iq.sv`](rtl/core/fursoy_s1_mem_iq.sv) |
| **5-Port Execution** | **P0:** ALU0/BRU0/CSR/I2F · **P1:** ALU1/BRU1/3-stage Booth MUL/CLZ Radix-4 DIV (`Zba/Zbb/Zbs/Zicond` P0/P1 symmetric) · **P2/P3:** AGU0/AGU1 · **P4:** LZA FMA / Radix-4 FDIV-FSQRT / FCONV · `RVV_EN = 0` default (`0` RVV cells) | [`fursoy_s1_multiplier.sv`](rtl/core/fursoy_s1_multiplier.sv), [`fursoy_s1_divider.sv`](rtl/core/fursoy_s1_divider.sv), [`fursoy_s1_fma.sv`](rtl/core/fursoy_s1_fma.sv), [`fursoy_s1_port1_buffers.sv`](rtl/core/fursoy_s1_port1_buffers.sv) |
| **LSU, MMU & L1 Caches** | `LQ 16`, `SQ 16`, `TRT 32`, dual-AGU parallel Data PMP, `Zicboz`/`Zicbom` ROB-head drain, `Svpbmt` `NC`/`IO` · Dual-port `64`-ent ITLB/DTLB + `8`-ent superpage CAM + coherent PTW · `16 KiB` 4-way VIPT L1I (`10` SRAMs) & L1D (`10` SRAMs, `4` MSHRs RR arbiter, `2` WBBs, stride prefetcher) | [`fursoy_s1_lsu.sv`](rtl/core/fursoy_s1_lsu.sv), [`fursoy_s1_lsu_queues.sv`](rtl/core/fursoy_s1_lsu_queues.sv), [`fursoy_s1_l1i.sv`](rtl/core/fursoy_s1_l1i.sv), [`fursoy_s1_l1d.sv`](rtl/core/fursoy_s1_l1d.sv) |
| **Coherent L2 & Platform** | `256 KiB` 8-way inclusive L2 (`19` sync SRAMs, `8` `DIR_MSHR`s, 4-VC MESI directory, `1→4` harts) · Coherent `VirtIO-blk` MMIO v2 DMA · `256 MiB` sim / `2 GiB` FPGA DRAM (`512`-bit bus) · CLINT, PLIC (`31` IRQs), 16550A UART (`16B` RX FIFO) | [`fursoy_s2_soc.sv`](rtl/platform/fursoy_s2_soc.sv), [`fursoy_s2_coherence_mgr.sv`](rtl/platform/fursoy_s2_coherence_mgr.sv), [`fursoy_s3_virtio_blk.sv`](rtl/platform/fursoy_s3_virtio_blk.sv) · [`slice2-smp-v1.md`](docs/architecture/slice2-smp-v1.md) |

---

## Quick Start

### Local Verification (Ubuntu 24.04 Linux / WSL2)

Verified open-source toolchain: `Verilator 5.020`, `g++`, `Python 3`, `device-tree-compiler`, `e2fsprogs`, `RISC-V GCC 13.2.0 / 13.3.0`, `sail-riscv 0.16`, `RISCOF 1.25.3`, and for OpenSTA: `sv2v v0.0.13`, `Yosys 0.33`, `OpenSTA 3.1.0`.

```bash
sudo apt-get update && sudo apt-get install -y \
  verilator g++ python3 device-tree-compiler e2fsprogs \
  gcc-riscv64-unknown-elf gcc-riscv64-linux-gnu
```

```bash
# 1. Production RTL lint & Sail-RISC-V differential co-simulation
python3 tools/run_s1_lint.py
python3 tools/run_s1_sail_cosim.py
python3 tools/run_s4_m3_isa_cosim.py
python3 tools/run_s4_m4_bonus_a_pmp.py

# 2. Official RISCOF (376/376), 20-seed RVC fuzzer, FMA diff & 10k-iter RVWMO SMP litmus
python3 tools/run_s4_m3_riscof.py
python3 tools/run_s3b_m1_sail_fuzz.py
python3 tools/run_s4_fma_diff.py
python3 tools/run_s25_litmus_10k.py

# 3. Slice-4 Guard C Zicbom/Svpbmt SMP, 2 GiB FPGA DRAM/Bridge/Scrub & FPGA preflight
python3 tools/run_s4_m3_zicbom_smp.py
python3 tools/run_s4_m4_dram_2g.py
python3 tools/run_s35_m1_units.py
python3 tools/run_s35_m2_preflight_lint.py

# 4. Pre-layout 500 MHz Nangate 45nm OpenSTA & calibrated VU47P LUT6 proxy
python3 tools/run_s4_m4_sta.py
python3 tools/run_s4_m4_issues_35_37_sta.py
python3 tools/run_s4_lut_proxy.py
```

### Running on AWS EC2 F2

Prebuilt AWS EC2 F2 AFI details (`agfi-080dbac8d7494f4a5`, `us-east-1`, pinned to `v3.5-fpga @ 414f3bb`) and matching OpenSBI, Linux `6.6.50`, and Alpine `3.21` boot artifacts are published on [GitHub Releases](https://github.com/FURSOY/fursoy-cpu/releases/tag/v3.5-fpga):

- FPGA architecture, BAR0 register map, 3-SLR floorplan & ECC scrub procedure: [`docs/architecture/slice35-v1.md`](docs/architecture/slice35-v1.md)
- Host BAR0/BAR4 controller (`zero-dram`, image load/dump, UART console, telemetry): [`software/fpga/host/fursoy_f2_ctl.c`](software/fpga/host/fursoy_f2_ctl.c)
- Automated `f2.6xlarge` bring-up, CoreMark, reboot persistence, soak & host `e2fsck`/`debugfs` harness: [`tools/s35_aws/run_s35_m5_fpga.py`](tools/s35_aws/run_s35_m5_fpga.py)

---

## Scope, Transparent Disclosures & Roadmap

- **`v3.5-fpga` Live Silicon vs. `Slice-4` Local Closure:** Slice-4 (`S4-M0..M4` + issues `#9–#14, #24, #26, #28–#37`) was completed with **`$0.00` cloud spend** using full local RTL simulation, Sail `0.16`, RISCOF `376/376`, RVWMO litmus, OpenSTA, calibrated VU47P LUT6 proxy, and `2 GiB` FPGA bridge/SMP/ECC-scrub simulation. **`S4-M5` (cloud Vivado AFI rebuild) is deferred for budget discipline**; the public AWS F2 silicon AFI (`agfi-080dbac8d7494f4a5`) remains pinned to **`v3.5-fpga` (`414f3bb`)** until a future FPGA release.
- **Pre-Layout 45nm STA vs. Post-Route FPGA Silicon:** The `45/45` (`256 MiB`) + `5/5` (`2 GiB`) `>= 500 MHz` Nangate 45nm numbers are pre-layout leaf/uncore synthesis + OpenSTA; full-chip ASIC timing signoff remains future work. Full post-route physical silicon validation (`N=1`, `25 MHz`) is proven on AWS EC2 F2 AMD VU47P at `v3.5-fpga`.
- **Legacy `Slice-0` Archive Boundary:** `rtl/core/fursoy_s0_*.sv` and `rtl/platform/fursoy_s0_soc.sv` are frozen historical bring-up archive files unused by active Slice-1/2/3/4 or AWS F2 builds. Note precisely that `rtl/platform/fursoy_s0_uart.sv` is active production RTL across `fursoy_s1_soc`, `fursoy_s2_soc`, and AWS F2, while `rtl/platform/fursoy_s0_clint.sv` and `rtl/platform/fursoy_s0_plic.sv` remain active in single-core `fursoy_s1_soc`.
- **Slice-5 Roadmap:** Tracked in [`docs/requirements/isa-platform.csv`](docs/requirements/isa-platform.csv). Deferred to Slice-5: full `RVV 1.0` compliance (`RVV_EN=0` today), `Zicclsm` hardware misaligned load/store (clean OpenSBI emulation today, `0.00%` boot overhead), `32 KiB` L1I/L1D, `SRV-001` ECC / `SRV-002` RAS, `4-wide` / `8-core` scale-out, `H` (Hypervisor), `Sv48`/`Sv57`, `Smepmp`, `AIA`/`IOMMU`/`PCIe`, `Zicfilp`/`Zicfiss`, and JTAG/Debug (`Sdtrig`).
- **Complete Evidence & Audit Archive:** See **[`docs/VERIFICATION.md`](docs/VERIFICATION.md)** for full verification tables, real-FPGA P&R & soak audits, Embench/CoreMark/STREAM/Dhrystone breakdowns, the full 45-block Nangate 45nm OpenSTA table, repository layout, and milestone/spec index.

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
