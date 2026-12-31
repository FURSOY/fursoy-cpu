# Fursoy

**Fursoy** is an open-source, clean-room 64-bit Out-of-Order superscalar RISC-V processor (`RV64GC` + `Zba`/`Zbb`/`Zbs`/`Zicond`/`Zcb`/`Zihintpause`/`Sstc`/`Zicboz`/`Zicbom`/`Zicbop`/`Svpbmt`/`Svinval`, Sv39 MMU, 16-entry hardware PMP) and directory-coherent multicore SoC written from scratch in SystemVerilog. It boots unmodified upstream OpenSBI, mainline Linux, and Alpine Linux on real FPGA silicon (`v3.5-fpga`), and is verified end-to-end with open-source simulation, compliance, and static timing toolchains.

Fursoy is built around straightforward engineering principles: real 1-cycle synchronous SRAM macros rather than synthesizable flop arrays, zero proprietary IP blocks, strict adherence to upstream RISC-V software without kernel workarounds, and reproducible machine-readable verification evidence for every claim. Whether you are studying out-of-order execution, exploring cache-coherent SoC design, or evaluating an open-source Linux-capable RISC-V core on FPGA, the entire RTL, FPGA shell, software stack, and test harness live in this repository.

**Architecture & Telemetry Site:** [fursoy.com/cpu](https://fursoy.com/cpu)

---

## Highlights

- **Standard Linux-Capable Scalar RVA22/23 ISA (`Slice-4`):** Implements `RV64IMAFDC` (`Zca` + `Zcd` + `Zcb`), `Zba`, `Zbb`, `Zbs`, `Zicond`, `Zicsr`, `Zifencei`, `Zihintpause`, `Sstc`, `Zicboz`, `Zicbom` (Guard C ROB-head drain + dirty-safe `cbo.inval`), `Zicbop`, `Svpbmt`, `Svinval`, `mconfigptr` (`0xF15`), Sv39 virtual memory (`16`-bit ASIDs, `4 KiB` / `2 MiB` / `1 GiB` pages), and a `16`-entry pre-decoded hardware PMP with Privileged 1.13 WARL-0 unimplemented RV64 CSR decode (`pmpcfg4..14` even, `pmpaddr16..63`). `RVV_EN = 0` is the default (`misa.V = 0`, `mstatus.VS` RO-0, `0` synthesized RVV cells); full `RVV 1.0` compliance is deferred to Slice-5.
- **2-Wide Out-of-Order Core (`Slice-4` Optimized):** 12-stage decoupled pipeline with a `128`-entry ROB (2-bank cold-payload offload + `rob_dist`-ordered oldest-exception tracker), `16`-checkpoint single-cycle branch/trap recovery, `160`-entry integer PRF (FPGA LVT + 4-bank LUTRAM), `64`-entry FP PRF, 8-halfword streaming RVC aligner, 4-halfword de-aliased sync-SRAM BTB/uBTB + TAGE + IBP branch prediction, symmetric Port-0/Port-1 branch/ALU/Zbs/Zicond execution, `16 KiB` L1I, and `16 KiB` L1D with a coherence-safe stride prefetcher.
- **Directory-Coherent Multicore SoC & `2 GiB` FPGA DRAM (`S4-M4`):** Parameterized `1→4`-hart MESI directory-coherent SMP (`fursoy_s2_soc`) backed by a `256 KiB` 8-way inclusive synchronous-SRAM L2, coherent `VirtIO-blk` MMIO v2 DMA, CLINT, PLIC, and a 16550A UART with a 16-byte RX FIFO. Parameterized `DRAM_SIZE` locks AWS F2 FPGA builds to **`2 GiB`** (`0x8000_0000..0xFFFF_FFFF` → `sh_ddr 0x0..0x7FFF_FFFF`, verified in lockstep across `is_dram_pa`, SoC, AXI bridge, and `fursoy_f2_ctl zero-dram`) while keeping local Verilator simulation at `256 MiB` (`0%` sim overhead).
- **Slice-4 Verification & PPA Closure (`$0.00` Local, `rtl_sha256 = 464ca0b2dffb...`):** Official **RISCOF `376/376`** (`0` fail), Sail `0.16` differential co-simulation (`0` mismatches), `1,050,000`-vector FMA differential TB (`0` mismatches), **`45/45` (`256 MiB`) + `5/5` (`2 GiB`) `>= 500 MHz`** Nangate 45nm OpenSTA, calibrated VU47P `u_core = 286,500` LUTs (`<= 290k` target / `<= 295k` hard cap, down from `442,094` in `v3.5-fpga`), uncontended CoreMark S1 **`5.0644 CM/MHz`** (`non-RVC -O3`) / **`5.1149 CM/MHz`** (`RVC -O3`, `101.00%` of non-RVC), `19/19` Embench-IoT geomean **`1.6017`** non-RVC / **`1.6047`** RVC (`100.19%`), and `N=2 10k` / `N=4 1k` RVWMO SMP litmus (`0` forbidden, `100%` SWMR).
- **Real FPGA Silicon (`v3.5-fpga` @ `414f3bb`):** Public AWS EC2 F2 AFI (`agfi-080dbac8d7494f4a5`, AMD VU47P @ `25 MHz`) boots unmodified OpenSBI `v1.5.1`, mainline Linux `6.6.50`, and Alpine Linux `3.21` (`ext4` over coherent `VirtIO-blk`), compiles CoreMark natively on-FPGA with `gcc 14.2.0`, and completed a continuous `35 min` / `52.61B`-cycle / `194M`-atomic soak with zero errors. Slice-4's optional cloud FPGA rebuild (`S4-M5`) is deferred for cloud budget discipline; the public AFI remains pinned to `v3.5-fpga` (`414f3bb`) until a future FPGA release.

---

## Architecture Overview

`fursoy_s1_core` implements a **12-stage decoupled pipeline** (`F0` GenPC → `F1` ITLB/BPU → `F2` L1I/TAGE/IBP/RAS/PMP → `F3` 16-bit Parcel Align / RVC Expand / Early-JAL → `F4` FetchQ16 → `D0` 2W Decode → `RN` 2W Rename → `DS` 2W Dispatch → `IS` OoO Issue → `RF` RegRead → `EX` Execute → `WB` / `CMT` 2W In-Order Retire) integrated into the coherent `fursoy_s2_soc` platform:

```text
  +----------------------+         +----------------------+
  |  fursoy_s1_core #0   |   ...   | fursoy_s1_core #N-1  |  N = 1 (v3.5-fpga) / N = 2, 4 (SMP Sim)
  |  SMP_COHERENCE_EN=1  |         |  SMP_COHERENCE_EN=1  |  2W OoO RV64GC + Scalar RVA22/23 + PMP
  |  L1I 16K · L1D 16K   |         |  L1I 16K · L1D 16K   |  Sync-SRAM L1I/L1D/BPU · Sv39/Svpbmt
  +----+------+------+---+         +----+------+------+---+
       |      |      |                  |      |      |
     MMIO    PTW   L1I / L1D (4-VC)   MMIO    PTW   L1I / L1D (4-VC)
       |      |  VC0_RD / VC0_WR / VC1 / VC2   |      |
       |      +------+------------------+------+------+       +---------------------------+
       |             v                                        |   fursoy_s3_virtio_blk    |
       |   +--------------------------------------------+     |   VirtIO-blk MMIO v2      |
       |   |  fursoy_s2_coherence_mgr + fursoy_s2_l2    |<====|   0x1000_1000 · PLIC IRQ2 |
       |   |  256 KiB 8-Way Inclusive Sync-SRAM L2      | DMA |   64B-Beat ext4 Backing   |
       |   |  19x 1R1W SRAMs · 8 DIR_MSHRs · MESI Dir   |     +-------------+-------------+
       |   +---------------------+----------------------+                   |
       |                         | 512-bit DRAM Port                        |
       v                         v                                          |
  +------------------------------+------------------------------------------+
  |  fursoy_s2_mmio_xbar (4 Slaves)      DRAM: 256 MiB Sim Default / 2 GiB FPGA Lockstep
  +----+-------+-------+-------+         (0x8000_0000..0x8FFF_FFFF sim; ..0xFFFF_FFFF FPGA)
       |       |       |       |          OpenSBI v1.5.1 @ 0x8000_0000; Linux @ 0x8020_0000
       v       v       v       v
    CLINT    PLIC    UART   VirtIO-blk
  0x02000000 0x0C.. 0x10000000 0x10001000
                    (16B RX FIFO, IRQ 1)
```

| Subsystem | Key Parameters | Primary RTL Modules |
| :--- | :--- | :--- |
| **ISA, Privilege & PMP** | `RV64IMAFDC (Zca+Zcd+Zcb) + Zba + Zbb + Zbs + Zicond + Zicsr + Zifencei + Zihintpause + Sstc + Zicboz + Zicbom + Zicbop + Svpbmt + Svinval` · `mconfigptr` (`0xF15`) · `M/S/U` · Sv39 (`16`-bit ASID) · `16`-entry `G=0` pre-decoded PMP (+ Priv 1.13 WARL-0 `pmpcfg4..14` even / `pmpaddr16..63`) | [`rtl/core/fursoy_s1_decode.sv`](rtl/core/fursoy_s1_decode.sv), [`rtl/core/fursoy_s1_csr.sv`](rtl/core/fursoy_s1_csr.sv), [`rtl/core/fursoy_s1_pmp.sv`](rtl/core/fursoy_s1_pmp.sv), [`rtl/core/fursoy_s1_pmp_check.sv`](rtl/core/fursoy_s1_pmp_check.sv) |
| **Frontend, RVC & BPU** | 2-wide fetch/decode (`IALIGN = 16`, 8-halfword streaming RVC aligner, cross-line/cross-page split-fetch, `FETCH_QUEUE_DEPTH = 16`) · **13 sync-SRAM BPU macros:** `1,024`-entry 2-way BTB + `32`-entry uBTB (4-halfword de-aliased), 4-table `512×32` TAGE (`4,096` slots), `128`-entry IBP, `16`-entry pointer-RAS | [`rtl/core/fursoy_s1_frontend.sv`](rtl/core/fursoy_s1_frontend.sv), [`rtl/core/fursoy_s1_rvc_expand.sv`](rtl/core/fursoy_s1_rvc_expand.sv), [`rtl/core/fursoy_s1_bpu.sv`](rtl/core/fursoy_s1_bpu.sv), [`rtl/core/fursoy_s1_fetch_queue.sv`](rtl/core/fursoy_s1_fetch_queue.sv) |
| **Out-of-Order Engine** | `ROB_DEPTH = 128` (2W alloc / 2W retire, 2-bank cold-payload offload) · `NUM_CHECKPOINTS = 16` (1-cycle SRAT/FRAT/GHR/RAS recovery) · `PRF_SIZE = 160` (FPGA LVT + 4-bank LUTRAM), `FPRF_SIZE = 64` · `INT_IQ = 40`, `MEM_IQ = 32`, `FPIQ = 16` · deterministic ALU/MUL + speculative M1 load wakeup | [`rtl/core/fursoy_s1_rob.sv`](rtl/core/fursoy_s1_rob.sv), [`rtl/core/fursoy_s1_substrate.sv`](rtl/core/fursoy_s1_substrate.sv), [`rtl/core/fursoy_s1_int_iq.sv`](rtl/core/fursoy_s1_int_iq.sv), [`rtl/core/fursoy_s1_mem_iq.sv`](rtl/core/fursoy_s1_mem_iq.sv), [`rtl/core/fursoy_s1_fp_iq.sv`](rtl/core/fursoy_s1_fp_iq.sv) |
| **Execution & Vector Gate** | 5 issue ports: **P0** (ALU0/BRU0/CSR/I2F), **P1** (ALU1/BRU1 + 0-cycle empty-FIFO bypass / 3-stage Booth+Wallace+KS MUL / CLZ Radix-4 DIV), **P2/P3** (AGU0/AGU1), **P4** (pipelined FMA / Radix-4 FDIV-FSQRT / FCONV) · `RVV_EN = 0` default (`misa.V = 0`, `mstatus.VS` RO-0, `0` synthesized RVV cells; `RVV_EN = 1` prototype gated for Slice-5) | [`rtl/core/fursoy_s1_multiplier.sv`](rtl/core/fursoy_s1_multiplier.sv), [`rtl/core/fursoy_s1_divider.sv`](rtl/core/fursoy_s1_divider.sv), [`rtl/core/fursoy_s1_fma.sv`](rtl/core/fursoy_s1_fma.sv), [`rtl/core/fursoy_s1_port1_buffers.sv`](rtl/core/fursoy_s1_port1_buffers.sv), [`rtl/core/fursoy_s1_vrf.sv`](rtl/core/fursoy_s1_vrf.sv) |
| **LSU, MMU & Caches** | `LQ = 16`, `SQ = 16`, `TRT = 32`, dual-AGU parallel Data PMP, speculative `S0`/`S1` snoop replay, `Zicboz`/`Zicbom` ROB-head drain, `Svpbmt` `NC`/`IO` handling · Dual-port `64`-entry ITLB/DTLB + `8`-entry superpage CAM + coherent PTW · `16 KiB` 4-way VIPT L1I (10 SRAMs) & L1D (10 SRAMs, `4` MSHRs with round-robin bus arbiter, `2` WBBs, 16-entry stride prefetcher) | [`rtl/core/fursoy_s1_lsu.sv`](rtl/core/fursoy_s1_lsu.sv), [`rtl/core/fursoy_s1_lsu_queues.sv`](rtl/core/fursoy_s1_lsu_queues.sv), [`rtl/core/fursoy_s1_trt.sv`](rtl/core/fursoy_s1_trt.sv), [`rtl/core/fursoy_s1_l1i.sv`](rtl/core/fursoy_s1_l1i.sv), [`rtl/core/fursoy_s1_l1d.sv`](rtl/core/fursoy_s1_l1d.sv) |
| **Coherent L2 & Platform** | `256 KiB` 8-way inclusive L2 (19× 1R1W sync SRAMs, `8` `DIR_MSHR`s, 4 deadlock-free VCs) · Coherent `VirtIO-blk` MMIO v2 DMA (partial-line RMW + `L1I` inval) · 4-slave MMIO crossbar, CLINT, binary-tree PLIC (`31` IRQs), 16550A UART (16B RX FIFO) | [`rtl/platform/fursoy_s2_soc.sv`](rtl/platform/fursoy_s2_soc.sv), [`rtl/platform/fursoy_s2_coherence_mgr.sv`](rtl/platform/fursoy_s2_coherence_mgr.sv), [`rtl/platform/fursoy_s2_l2.sv`](rtl/platform/fursoy_s2_l2.sv), [`rtl/platform/fursoy_s3_virtio_blk.sv`](rtl/platform/fursoy_s3_virtio_blk.sv), [`rtl/platform/fursoy_s0_uart.sv`](rtl/platform/fursoy_s0_uart.sv) |

---

## Repository Layout

| Directory | Contents |
| :--- | :--- |
| [`rtl/core/`](rtl/core/) | `fursoy_s1_core.sv`, package definitions, synchronous SRAM macro templates ([`rtl/core/fursoy_s3_sram_macros.sv`](rtl/core/fursoy_s3_sram_macros.sv)), and all core pipeline, execution, MMU, PMP, and L1 cache modules |
| [`rtl/platform/`](rtl/platform/) | Coherent SMP SoC (`fursoy_s2_soc.sv`), MESI directory & 256 KiB L2, coherent `VirtIO-blk` MMIO v2 DMA, MMIO crossbar, CLINT, PLIC, and 16550A UART |
| [`fpga/`](fpga/) | Pure-SystemVerilog BRAM wrappers ([`fpga/rtl/fursoy_s3_sram_macros_fpga.sv`](fpga/rtl/fursoy_s3_sram_macros_fpga.sv)), AXI4/OCL SoC shell, 3-to-1 512-bit AXI4 interconnect, and AWS EC2 F2 Small Shell (`cl_fursoy.sv`, XDC constraints, Vivado 2024.1 build & post-route audit scripts) |
| [`software/`](software/) | Mainline Linux 6.6.50 defconfigs ([`software/linux/fursoy_s35_fpga_defconfig`](software/linux/fursoy_s35_fpga_defconfig), [`software/linux/fursoy_s3b_defconfig`](software/linux/fursoy_s3b_defconfig)), AWS F2 host runtime ([`software/fpga/host/fursoy_f2_ctl.c`](software/fpga/host/fursoy_f2_ctl.c), [`software/fpga/host/fursoy_f2_regs.h`](software/fpga/host/fursoy_f2_regs.h)), userspace misaligned test, and bare-metal benchmarks/litmus suites |
| [`verification/`](verification/) & [`tb/`](tb/) | Verilator C++ testbenches for FPGA SRAM parity, AXI4/OCL shell bridges, SMP Linux boot, coherent DMA SWMR scoreboarding, and directed pipeline recovery/deadlock regressions |
| [`tools/`](tools/) | Self-contained Python runners for lint, Sail co-simulation, RISCOF, RVWMO litmus, OpenSTA ([`tools/run_s3a_m3_sta.py`](tools/run_s3a_m3_sta.py)), FPGA preflight, and AWS EC2 F2 orchestration ([`tools/s35_aws/`](tools/s35_aws/)) |
| [`docs/`](docs/) | Architecture specifications ([`docs/architecture/`](docs/architecture/)) and the ISA/platform compliance matrix ([`docs/requirements/isa-platform.csv`](docs/requirements/isa-platform.csv)) |
| [`results/`](results/) | Machine-readable JSON verification evidence across FPGA bring-up, compliance, benchmarks, and static timing closure |

---

## Quick Start

### Local Verification (Ubuntu 24.04 Linux / WSL2)

Verified toolchain: `Verilator 5.020`, `g++`, `Python 3`, `device-tree-compiler`, `e2fsprogs` (`mkfs.ext4`, `e2fsck`, `debugfs`), `RISC-V GCC 13.2.0 / 13.3.0`, `sail-riscv 0.16`, `RISCOF 1.25.3`, and for OpenSTA: `sv2v v0.0.13`, `Yosys 0.33`, `OpenSTA 3.1.0`.

```bash
sudo apt-get update && sudo apt-get install -y \
  verilator g++ python3 device-tree-compiler e2fsprogs \
  gcc-riscv64-unknown-elf gcc-riscv64-linux-gnu
```

```bash
# 1. Production RTL lint & Sail-RISC-V directed co-simulation
python3 tools/run_s1_lint.py
python3 tools/run_s1_sail_cosim.py
python3 tools/run_s4_m3_isa_cosim.py
python3 tools/run_s4_m4_bonus_a_pmp.py

# 2. Official RISCOF (376/376), 20-seed RVC Sail fuzzer, FMA diff & 10k-iter RVWMO SMP litmus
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

Prebuilt AWS EC2 F2 AFI details and matching OpenSBI, Linux `6.6.50`, and Alpine `3.21` boot artifacts are published on the repository's **GitHub Releases** page. To build the AFI yourself or operate an `f2.6xlarge` instance from source:

- Architecture, BAR0 register map, 3-SLR floorplan, and DDR4 ECC scrub procedure: [`docs/architecture/slice35-v1.md`](docs/architecture/slice35-v1.md)
- Host BAR0/BAR4 utility (ECC zero-scrub, image load/dump, UART console, reset/telemetry control): [`software/fpga/host/fursoy_f2_ctl.c`](software/fpga/host/fursoy_f2_ctl.c)
- Automated `f2.6xlarge` bring-up, CoreMark, reboot persistence, soak, and host `e2fsck`/`debugfs` harness: [`tools/s35_aws/run_s35_m5_fpga.py`](tools/s35_aws/run_s35_m5_fpga.py)

---

## Verification & Benchmarks

### 1. Slice-4 Closeout Verification (`$0.00` Local · Single Final `rtl_sha256 = 464ca0b2dffb...`)

All Slice-4 (`S4-M0..M4` + external audit fixes `#9–#14, #24, #26, #28–#37`) verification gates pass on a single final RTL SHA (`464ca0b2dffbb56fef76130a9f5ebbb33da1ff8610eb3782d54e733f09f121bc`, [`results/s4-m4-issues-35-37-closeout.json`](results/s4-m4-issues-35-37-closeout.json)):

| Verification Gate | Artifact | Result | Key Metrics |
| :--- | :--- | :---: | :--- |
| **Official `RISCOF` (`1.25.3`, `riscv-arch-test`)** | [`results/s4-m4-issues-35-37-closeout.json`](results/s4-m4-issues-35-37-closeout.json) | **PASS** | **`376 / 376` (100%, `0` fail)** vs `sail-riscv v0.16` (all `16` suites incl. `Zbs`, `Zicond`, `Zcb`, `Zicbop`, `Svpbmt`, `pmp 65/65`, `privilege 21/21`, `vm_sv39 36/36`) |
| **Sail `0.16` Differential Co-Sim & PMP Units** | [`results/s4-m4-issues-35-37-closeout.json`](results/s4-m4-issues-35-37-closeout.json) | **PASS** | S1 `9/9` (`RVV_EN=0/1` + Guard B), S4-M3 `5/5` (`Zbs/Zicond/Zcb/Zihintpause/Zicbop/Zicbom/Svpbmt/Svinval` + `mconfigptr`), Bonus A Priv 1.13 PMP WARL-0 (`312` steps, `17` traps), PMP cosim `3/3` (`1,352` steps), PMP unit TB (`619,481` checks) — **`0` mismatches** |
| **IEEE-754 FMA Diff TB & RVC Fuzzing** | [`results/s4-m4-closeout.json`](results/s4-m4-closeout.json), [`results/s4-m2-issues-closeout.json`](results/s4-m2-issues-closeout.json) | **PASS** | `1,050,000`-vector SP+DP FMA differential TB (`0` mismatches); `20`-seed RVC Sail fuzzer (`247,465` insts, `0` mismatches) |
| **RVWMO SMP Litmus & Guard C `Zicbom` SMP** | [`results/s4-m4-issues-35-37-closeout.json`](results/s4-m4-issues-35-37-closeout.json) | **PASS** | `N=2 × 10,000` (`34.17M` cyc) & `N=4 × 1,000` (`3.96M` cyc) RVWMO litmus (`0` forbidden, `100%` SWMR); `Zicbom`/`Svpbmt` + VirtIO-blk DMA SMP `N=2/4` (`41,990` / `41,869` cyc, `0` SWMR/data viol) |
| **`S4-M4` `2 GiB` FPGA DRAM, Bridge & Scrub Sim** | [`results/s4-m4-issues-35-37-closeout.json`](results/s4-m4-issues-35-37-closeout.json) | **PASS** | `fursoy_fpga_dram_axi_bridge` `2 GiB` boundary/OOB TB, `fursoy_s2_soc -GDRAM_SIZE=64'h80000000` `N=2` SMP + Sv39 + `Zicbom` + `Svpbmt` + DMA (`35,761` cyc, `0` OOB leaks, `0` SWMR viol), `fursoy_f2_ctl zero-dram` mock scrub (`2,147,483,648` B exact), `N=1/2` `2 GiB` DTB round-trip |
| **`45/45` (`256 MiB`) + `5/5` (`2 GiB`) `500 MHz` OpenSTA** | [`results/s4-m4-issues-35-37-closeout.json`](results/s4-m4-issues-35-37-closeout.json) | **PASS** | All `45/45` blocks (`256 MiB`) + `5/5` parameterized `2 GiB` leaves close `>= 500 MHz` (`0` W1216/W441, `0` unexpected BBs); `34/34` untouched blocks `sv2v`-proven byte-identical (`lsu_queues` `+0.098ns` `256M` / `+0.063ns` `2G`; `csr` `+0.073ns`; `l1d` `+0.037ns` `256M` / `+0.026ns` `2G`; `coherence_mgr` `+0.108ns` `2G`) |
| **Calibrated VU47P `u_core` LUT Proxy & Guard B** | [`results/s4-m4-issues-35-37-closeout.json`](results/s4-m4-issues-35-37-closeout.json) | **PASS** | Projected post-route **`u_core = 286,500` LUTs** (`<= 290k` target / `<= 295k` hard cap, `-35.2%` vs `442,094` in `v3.5-fpga`); Guard B (`RVV_EN=0`, `2 GiB` Yosys `ls`): **`54` live core modules, `0` RVV modules** |

### 2. Real-FPGA Silicon Validation (`v3.5-fpga` @ `414f3bb` · `AWS EC2 F2` AMD VU47P, `N=1` @ `25 MHz`)

Pinned to git tag `v3.5-fpga` (`414f3bb`, public AFI `agfi-080dbac8d7494f4a5`; `rtl_sha256 = 3991ab6caae41c204830ddb4298c999c77eca9c5e457d3d6338a6bcbcdd6797e`, `fpga_rtl_sha256 = e0b4f96d5c270556e0525750c3b7f7a16346d874ab0d1d573a2933fa4b17e544`):

| Verification Stage | Evidence Artifact | Measured Result (`f2.6xlarge` VU47P, Small Shell `0x10212415`) |
| :--- | :--- | :--- |
| **VU47P Full P&R & Bitstream** | [`results/s35-m3-closeout.json`](results/s35-m3-closeout.json) | Vivado 2024.1 `SSI_SpreadLogic_high` + single-pass `AggressiveExplore`: overall **`WNS = +0.080 ns`**, **`WHS = +0.010 ns`**, **`WPWS = 0.000 ns`** (`0` failing / `687,238` setup, `686,089` hold); **`clk_cpu` (`25 MHz`) `WNS = +2.046 ns` (`26.35 MHz`)**; **`clk_main_a0` (`250 MHz`) `WNS = +0.091 ns` (`255.82 MHz`)**; **`510,980` LUTs (`45.62%` CL)** across `SLR0/1/2` (`33.84% / 52.04% / 32.48%`), `261,230` FFs, `206` RAMB36, `22` RAMB18, `640,712/640,712` routed (`0` unrouted/DRC errors); exact `68/68` SoC SRAM BRAM parity (`175` RAMB36 + `21` RAMB18, `0` FF fallbacks); **`2,643/2,643` scoped `WRAPPER/CL` Fursoy CDC Safe** (`0` Critical/Unsafe/Unknown); identical AWS backend timing + `write_bitstream` (`00:25:39`) PASS |
| **Alpine Linux `3.21` Cold Boot & Clock** | [`results/s35-m5-closeout.json`](results/s35-m5-closeout.json) | Unmodified `OpenSBI v1.5.1` + unmodified `Linux 6.6.50` + `Alpine 3.21` (`OpenRC`, `1 GiB` `ext4` + `256 MiB` swap) login in **`84.7 s`** (`isa: rv64imafdc_zicboz_zicsr_zifencei_zba_zbb_sstc`); `sleep 10` hardware clock truth **`25,005,936.66 Hz` (`0.0237%` error)**; `282`-check userspace misaligned emulation (`page_straddle_ok=1`), `apk`, `bash 5.2.37`, `gcc 14.2.0`, `python3 -m unittest` PASS |
| **Native On-FPGA `gcc -O2` CoreMark** | [`results/s35-m5-closeout.json`](results/s35-m5-closeout.json) | Compiled natively on Fursoy (`gcc 14.2.0 -O2`, `240.65 s`, per-run build provenance nonce, prebuilt binary verified absent): **`68.8964 it/s` (`2.7559 CM/MHz` under Alpine `musl` PIE)**, exact CRCs, ELF64 RVC double-float ABI |
| **Reboot Persistence, `35 min` Soak & Host Forensics** | [`results/s35-m5-closeout.json`](results/s35-m5-closeout.json) | Cold Reboot #2 `64 MiB` `ext4` persistence without disk reload + `5,120 B` UART RX echo stress PASS; **`35.08 min` (`2,104.75 s`) continuous soak**: **`52.61B` soak cycles** (`60.44B` Boot2+Soak `mcycle`, `48.30B` `minstret`, **`0.7991` avg IPC / `19.98M` IPS**), `65` iters, `32` `gcc -O2` rebuilds, `33` `python3` runs, **`194M` atomic ops**, **`536.3M` DDR4 transactions**, `0` kernel panics/oops/OOM/`ext4` errors, `tx_ovf=0`, `dram_err=0`, `blk_err=0`; quiesced BAR4 `1 GiB` dump verified independently by host **`e2fsck -fn` (`rc=0`)** + **`debugfs`** exact SHA-256 match on both the CoreMark ELF and `64 MiB` file |

### 3. Additional Compliance, SMP Linux & Hardware Unit Suites (`Slice-3B / 3.5`)

| Verification Suite | Artifact | Result | Key Metrics |
| :--- | :--- | :---: | :--- |
| **Official `RISCOF` (`1.25.3`, `riscv-arch-test`)** | [`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | **PASS** | **`352 / 352` (100%, `0` fail)** vs `sail-riscv v0.16`: `245` base (`I`/`M`/`A`/`F`/`D`/`Zba`/`Zbb`/`Zifencei`/priv/`Sv39`) + `33 Zca` + `4 Zcd` + `2 misalign1-c*` + `63 pmp` (`16`-entry `G=0`) + `4 vm_pmp/sv39` + `1 CMO/cbo.zero-01.S` |
| **20-Seed RVC Sail Lockstep Fuzzer** | [`results/s3b-m1-closeout.json`](results/s3b-m1-closeout.json) | **PASS** | **`247,465` retired insts** (`20/20` seeds, `129,237` RVC = `52.22%`, `183,814` GPR, `24,444` FPR, `700` traps) — **`0` mismatches** |
| **Exhaustive RVC Expander & Directed Sail Co-Sim** | [`results/s3b-m1-closeout.json`](results/s3b-m1-closeout.json), [`results/s3b-m2a-closeout.json`](results/s3b-m2a-closeout.json), [`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | **PASS** | `65,536/65,536` 16-bit encodings exact; RVC+base `12/12` (`3,320` steps), PMP `3/3` (`1,352` steps, `42` traps), `Sstc`+`Zicboz` `3/3` (`1,012` steps, `32` traps) — **`0` mismatches** |
| **Contract-Scale `10,000`-Iter RVWMO Litmus** | [`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | **PASS** | All 8 RVWMO patterns + `MP_CTRL` × **`10,000` iters/test** on `N=2` (`30.82M` cyc, `IPC = 1.6117`) & `N=4` (`36.41M` cyc, `IPC = 1.9095`) — **`0` forbidden**, **`0` SWMR violations** |
| **Coherent `VirtIO-blk` DMA-vs-CPU SMP Torture** | [`results/s3b-m3a-closeout.json`](results/s3b-m3a-closeout.json), [`results/s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json) | **PASS** | `T1..T6` (partial-line `DIR_M` RMW, stale L1D/LR-SC DMA-in, DMA code-page `L1I` inval, out-of-DRAM rejection) on `N=2` (`104,799` cyc) & `N=4` (`123,525` cyc) — `disk_t2_ok = 1`, `40` IRQs, **`0` SWMR/meta/inclusion/data violations** |
| **Mainline Linux 6.6.50 `RV64GC` SMP (`N=2`, `N=4`)** | [`results/s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json) | **PASS** | Unmodified OpenSBI `v1.5.1` (`43cace6`, `16`-entry PMP lockdown) + Linux 6.6.50 `RV64GC` SMP (`N=2`: `44.48M` cyc, `IPC = 1.0206`; `N=4`: `53.30M` cyc, `IPC = 1.4049`), `Sstc` timers, `Zicboz`, `VirtIO-blk` `ext4` persistence (`e2fsck -fn` `rc=0` + `debugfs` exact match), UART RX FIFO echo, and oversubscribed FPU preemption (`0` fatals) |
| **FPGA Shell, BRAM Parity & Port-1 Buffer Fuzz** | [`results/s35-m1-closeout.json`](results/s35-m1-closeout.json), [`tools/run_s35_e4_repros.py`](tools/run_s35_e4_repros.py) | **PASS** | `13/13` SRAM macro differential parity (`781,560` checks, `0` mismatches); `5/5` AXI4/OCL bridge & abrupt soft-reset drain suites (`total_fails = 0`); `50,000`-cycle Port-1 recovery golden-reference fuzz (`0` mismatches) |

### 4. Industry Benchmarks (RTL Simulation & On-FPGA)

Bare-metal RTL benchmarks ran unmodified upstream C sources compiled with `riscv64-linux-gnu-gcc 13.3.0` on cycle-accurate Verilator RTL (`500 MHz` reference clock, `0` CPI conservation errors):

| Benchmark Suite | Artifact | Configuration | Verified Result | IPC | Notes |
| :--- | :--- | :--- | :--- | ---: | :--- |
| **EEMBC CoreMark (`Slice-4` S1 A/B)** | [`results/s4-m4-issues-35-37-closeout.json`](results/s4-m4-issues-35-37-closeout.json) | `10` iters (`-O3 -funroll-loops` & `-O2`, all 5 CRCs exact, uncontended) | **`5.0644 CM/MHz`** (`non-RVC -O3`)<br>**`5.1149 CM/MHz`** (`RVC -O3`, **`101.00%`**)<br>**`5.0932 CM/MHz`** (`RVC -O2`) | `1.5306`<br>`1.5459`<br>`1.6227` | `+8.96%` non-RVC & `+15.37%` RVC over `v3.5-fpga` (`4.6495` / `4.4336`); `0.5808x` paired sim wall time vs `S4-M0` |
| **Embench-IoT v2.0 (`19/19`, `Slice-4`)** | [`results/s4-m2-closeout.json`](results/s4-m2-closeout.json) | `19/19` PASS (`0` exclusions), non-RVC vs RVC (`S4-M2`) | Geomean **`1.6017`** (`non-RVC`) / **`1.6047`** (`RVC`, **`100.19%`**) | `1.6017` / `1.6047` | Eliminated `-8.69%` RVC Embench penalty (`1.3925 → 1.6047`) |
| **EEMBC CoreMark (`64B`-Aligned SMP)** | [`results/s4-m0-closeout.json`](results/s4-m0-closeout.json) | Matched `.text` + `64B`-aligned `malloc()`, `N=1 → 4` (`S4-M0` `414f3bb` baseline) | `N=1: 4.7189` → `N=4: 18.8701 CM/MHz` (**`3.9988×`**) | — | Fixed `16B` malloc false-sharing artifact (`4.0595× → 3.9988×`) |
| **EEMBC CoreMark (Native On-FPGA Alpine)** | [`results/s35-m5-closeout.json`](results/s35-m5-closeout.json) | `1,100` iters, native on-FPGA `gcc 14.2.0 -O2` (`v3.5-fpga` VU47P @ `25 MHz`) | **`68.8964 it/s`** (**`2.7559 CM/MHz`**) | — | Real Linux OS + `musl` PIE + real AWS F2 ECC DDR4 latency |
| **McCalpin FP64 STREAM** | [`results/s3a-m3-closeout.json`](results/s3a-m3-closeout.json) | `STREAM_ARRAY_SIZE=65536` (`1.5 MiB = 6× L2`), `N=1, 2, 4`, `2c` & `50c` DRAM | **`2c` Triad:** `2,386.7 → 3,683.5 → 8,548.2 MB/s`<br>**`50c` Triad:** `975.1 → 1,598.4 → 1,839.6 MB/s` | — | Validates `< 1e-13`; `50c` models fixed-latency DRAM stall |
| **Dhrystone 2.1** | [`results/s25-benchmarks.json`](results/s25-benchmarks.json) | Separate-TU (`-O2 -fno-inline-functions`), `2,000` runs | **`1.7127 DMIPS/MHz`** (`856.36 DMIPS @ 500 MHz`) | `1.4836` | Slice-2.5 baseline (`0` CPI errors) |
| **SPEC CPU** | — | — | **Unmeasured** | — | Requires commercial SPEC license; `2 GiB` FPGA DRAM support added in `S4-M4` |

### 5. Pre-Layout `500 MHz` Nangate 45nm OpenSTA (`45 / 45` `256 MiB` + `5 / 5` `2 GiB` PASS)

Synthesized via `sv2v v0.0.13` → `Yosys 0.33` (combinational ABC) → `OpenSTA 3.1.0` on **NangateOpenCellLibrary 45nm Typical (`1.10V, 25C`)** (`NAND2_X1 = 0.798 um²`) + deterministic synchronous SRAM Liberty generated by [`tools/run_s3a_m3_sta.py`](tools/run_s3a_m3_sta.py) (`tCQ = 1.00 ns`, `tSetup = 0.20 ns`, `tHold = 0.05 ns`) at **`500 MHz` (`2.000 ns`)**, `0.05 ns` uncertainty, `0.20 ns` I/O delay, **`0` false/multicycle paths**, **`0` Warning 1216/441**, **`0` `$mul`/`$div`/`$mod`/`$memwr` cells**:

- **Total SoC Closure ([`results/s4-m4-issues-35-37-closeout.json`](results/s4-m4-issues-35-37-closeout.json)):** **`45 / 45` blocks (`256 MiB` default)** plus **`5 / 5` parameterized `2 GiB` leaves** meet `>= 500 MHz` (`38 / 38` core leaf blocks + `fursoy_s1_frontend` glue `@ 590.0 MHz` + `7 / 7` platform/uncore blocks).
- **Slice-4 Active `RVV_EN=0` Single-Core Logic Rollup:** **`2,903.45 kGE`** (38-leaf active) / **`3,002.00 kGE`** (incl. frontend glue), down `-546.86 kGE` from `v3.5-fpga` (`3,548.86 kGE`).

| Block | Artifact | SRAM Macros | Logic Area (kGE) | WNS @ 500 MHz | Est. `Fmax` |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **`fursoy_s2_coherence_mgr`** *(incl. L2, `256M` / `2G`)* | [`results/s4-m4-closeout.json`](results/s4-m4-closeout.json) | 19 | **688.52 / 774.64** | **+0.060 / +0.108 ns** | **515.5 / 528.5 MHz** |
| **`fursoy_s3_virtio_blk`** *(VirtIO-blk v2, `256M` / `2G`)* | [`results/s4-m4-closeout.json`](results/s4-m4-closeout.json) | 0 | **49.55 / 50.42** | **+0.033 / +0.218 ns** | **508.4 / 561.2 MHz** |
| **`fursoy_s0_uart`** *(16550A + 16B RX FIFO)* | [`results/s4-m3-issues-32-34-closeout.json`](results/s4-m3-issues-32-34-closeout.json) | 0 | **2.81** | **+0.948 ns** | **950.6 MHz** |
| **`fursoy_s1_bpu`** *(1024-BTB + uBTB + TAGE + IBP)* | [`results/s4-m2-closeout.json`](results/s4-m2-closeout.json) | 13 | **329.13** | **+0.007 ns** | **501.8 MHz** |
| **`fursoy_s1_int_iq`** *(40-entry, M1 load wakeup)* | [`results/s4-m2-closeout.json`](results/s4-m2-closeout.json) | 0 | **218.72** | **+0.009 ns** | **502.3 MHz** |
| **`fursoy_s1_l1d`** *(16 KiB, `Zicbom`/`Svpbmt`, `256M` / `2G`)* | [`results/s4-m4-closeout.json`](results/s4-m4-closeout.json) | 10 | **235.41 / 235.54** | **+0.037 / +0.026 ns** | **509.4 / 506.6 MHz** |
| **`fursoy_s1_lsu_queues`** *(split LQ/SQ, `256M` / `2G`)* | [`results/s4-m4-issues-35-37-closeout.json`](results/s4-m4-issues-35-37-closeout.json) | 0 | **233.10 / 231.21** | **+0.098 / +0.063 ns** | **525.8 / 516.3 MHz** |
| **`fursoy_s1_csr`** *(PMP + Priv 1.13 + `mconfigptr` + `Zicbom`)* | [`results/s4-m4-issues-35-37-closeout.json`](results/s4-m4-issues-35-37-closeout.json) | 0 | **40.65** | **+0.073 ns** | **518.9 MHz** |
| **`fursoy_s1_frontend`** *(glue, 8-hw RVC aligner, 7 BBs)* | [`results/s4-m4-closeout.json`](results/s4-m4-closeout.json) | 0 | **98.55** | **+0.305 ns** | **590.0 MHz** |

---

## Scope, Disclosures & Reference Documentation

- **AWS F2 / `S4-M5` Cloud Budget Scope Note:** Slice-4 (`S4-M0..M4` + external audit fixes `#9–#14, #24, #26, #28–#37`) was completed with **`$0.00` cloud spend** using full local RTL simulation, Sail `0.16` co-simulation, official RISCOF `376/376`, RVWMO SMP litmus, Nangate 45nm OpenSTA, calibrated VU47P LUT6 proxy, and `2 GiB` AXI-bridge/SMP/ECC-scrub simulation. **`S4-M5` (AWS F2 cloud Vivado synthesis & AFI rebuild) is intentionally deferred for cloud budget discipline.** The public AWS F2 silicon AFI (`agfi-080dbac8d7494f4a5`) remains pinned to git tag **`v3.5-fpga` (`414f3bb`)** until a future FPGA release.
- **Pre-Layout ASIC STA vs. Real FPGA Silicon:** The `45/45` (`256 MiB`) + `5/5` (`2 GiB`) `>= 500 MHz` Nangate 45nm results are pre-layout leaf/uncore synthesis + OpenSTA; full-chip ASIC place-and-route remains future physical design work. Full post-route physical silicon validation (`N=1, SMP_COHERENCE_EN=1`, `25 MHz`) is proven on AWS EC2 F2 AMD VU47P at `v3.5-fpga` ([`results/s35-m3-closeout.json`](results/s35-m3-closeout.json), [`results/s35-m5-closeout.json`](results/s35-m5-closeout.json)).
- **Legacy Slice-0 Historical Archive Note:** `rtl/core/fursoy_s0_*.sv` and `rtl/platform/fursoy_s0_soc.sv` are frozen historical Slice-0 bring-up archive files unused by active Slice-1/2/3/4 or AWS F2 builds. Note precisely that `rtl/platform/fursoy_s0_uart.sv` is active production RTL shared with `fursoy_s2_soc` and AWS F2, while `rtl/platform/fursoy_s0_clint.sv` and `rtl/platform/fursoy_s0_plic.sv` are used only in the single-core `fursoy_s1_soc` simulation harness.
- **ISA & Future Roadmap Boundaries (Slice-5):** Full extension status is tracked in [`docs/requirements/isa-platform.csv`](docs/requirements/isa-platform.csv). Deferred to Slice-5: full `RVV 1.0` (`#15–#18`, currently gated cleanly behind `RVV_EN = 0`), `Zicclsm` (hardware misaligned loads/stores currently trap cleanly to OpenSBI; `0.00%` boot overhead in `S4-M0`), `32 KiB` L1I/L1D, `SRV-001` ECC / `SRV-002` RAS (`#27`), `4-wide` / `8-core` scale-out, `H` (Hypervisor), `Sv48`/`Sv57`, `Smepmp`, `AIA`/`IOMMU`/`PCIe`, `Zicfilp`/`Zicfiss`, and JTAG/Debug (`Sdtrig`).

### Development Milestone & Specification Index

| Development Phase | Specification(s) | Closeout Evidence |
| :--- | :--- | :--- |
| **Slice-4** *(Core LUT/Fmax Diet, RVC/IPC Uplift, Scalar RVA22/23, `2 GiB` FPGA DRAM, Issues `#9–#37`)* | [`docs/architecture/slice4-v1.md`](docs/architecture/slice4-v1.md), [`docs/architecture/pmp-v1.md`](docs/architecture/pmp-v1.md) | [`s4-m0-closeout.json`](results/s4-m0-closeout.json), [`s4-m1-closeout.json`](results/s4-m1-closeout.json), [`s4-m2-closeout.json`](results/s4-m2-closeout.json), [`s4-m3-closeout.json`](results/s4-m3-closeout.json), [`s4-m4-closeout.json`](results/s4-m4-closeout.json), [`s4-m4-issues-35-37-closeout.json`](results/s4-m4-issues-35-37-closeout.json) |
| **Slice-3.5** *(AWS EC2 F2 VU47P FPGA Bring-Up & Alpine Linux)* | [`docs/architecture/slice35-v1.md`](docs/architecture/slice35-v1.md) | [`s35-m1-closeout.json`](results/s35-m1-closeout.json), [`s35-m2-closeout.json`](results/s35-m2-closeout.json), [`s35-m3-closeout.json`](results/s35-m3-closeout.json), [`s35-m5-closeout.json`](results/s35-m5-closeout.json) |
| **Slice-3B** *(`RV64GC` RVC, 16-entry PMP, `Sstc`, `Zicboz`, Coherent `VirtIO-blk` DMA, Linux 6.6.50 SMP)* | [`docs/architecture/slice3-v1.md`](docs/architecture/slice3-v1.md), [`docs/architecture/pmp-v1.md`](docs/architecture/pmp-v1.md) | [`s3b-m1-closeout.json`](results/s3b-m1-closeout.json), [`s3b-m2a-closeout.json`](results/s3b-m2a-closeout.json), [`s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json), [`s3b-m3a-closeout.json`](results/s3b-m3a-closeout.json), [`s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json) |
| **Slice-3A** *(500 MHz Logic Closure, 1-Cycle Sync-SRAMs, HPM-Driven IPC)* | [`docs/architecture/slice3-v1.md`](docs/architecture/slice3-v1.md), [`docs/architecture/slice3-sizing-memo.md`](docs/architecture/slice3-sizing-memo.md) | [`s3a-m2c-closeout.json`](results/s3a-m2c-closeout.json), [`s3a-m3-closeout.json`](results/s3a-m3-closeout.json), [`s3a-m3-hpm-baseline.json`](results/s3a-m3-hpm-baseline.json) |
| **Slice-2 / 2.5** *(Directory-MESI SMP SoC, Compliance & Hardening)* | [`docs/architecture/slice2-smp-v1.md`](docs/architecture/slice2-smp-v1.md) | [`s2-m5-closeout.json`](results/s2-m5-closeout.json), [`s25-riscof.json`](results/s25-riscof.json), [`s25-litmus-10k.json`](results/s25-litmus-10k.json), [`s25-benchmarks.json`](results/s25-benchmarks.json) |
| **Slice-1** *(Single-Core 2-Wide OoO `fursoy_s1_core` & Initial Linux Boot)* | [`docs/architecture/slice1-core-v1.md`](docs/architecture/slice1-core-v1.md), [`docs/architecture/slice1-m9-soc-linux-v1.md`](docs/architecture/slice1-m9-soc-linux-v1.md) | [`s1-m9-closeout.json`](results/s1-m9-closeout.json) |

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
