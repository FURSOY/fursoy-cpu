# Fursoy

**Fursoy** is an open-source, clean-room 64-bit Out-of-Order superscalar RISC-V processor (`RV64GC` + `Zba`/`Zbb`/`Sstc`/`Zicboz`, Sv39 MMU, 16-entry hardware PMP) and directory-coherent multicore SoC written from scratch in SystemVerilog. It boots unmodified upstream OpenSBI, mainline Linux, and Alpine Linux on real FPGA silicon, and is verified end-to-end with open-source simulation, compliance, and static timing toolchains.

Fursoy is built around straightforward engineering principles: real 1-cycle synchronous SRAM macros rather than synthesizable flop arrays, zero proprietary IP blocks, strict adherence to upstream RISC-V software without kernel workarounds, and reproducible machine-readable verification evidence for every claim. Whether you are studying out-of-order execution, exploring cache-coherent SoC design, or evaluating an open-source Linux-capable RISC-V core on FPGA, the entire RTL, FPGA shell, software stack, and test harness live in this repository.

**Architecture & Telemetry Site:** [fursoy.com/cpu](https://fursoy.com/cpu)

---

## Highlights

- **Standard Linux-Capable ISA:** Implements `RV64IMAFDC` (`Zca` + `Zcd`), `Zba`, `Zbb`, `Zicsr`, `Zifencei`, `Sstc`, `Zicboz`, Sv39 virtual memory (`16`-bit ASIDs, `4 KiB` / `2 MiB` / `1 GiB` pages), and a `16`-entry pre-decoded hardware PMP (`misa = 64'h8000_0000_0014_112D`). An experimental `RVV 1.0` integer subset (`VLEN = 256`) is also present and held truthfully behind `misa.V = 0` pending full vector compliance.
- **2-Wide Out-of-Order Core:** 12-stage decoupled pipeline with a `128`-entry ROB, `16`-checkpoint single-cycle branch/trap recovery, `160`-entry integer PRF, `64`-entry FP PRF, sync-SRAM TAGE + IBP branch prediction, `16 KiB` L1I, and `16 KiB` L1D with a coherence-safe stride prefetcher.
- **Directory-Coherent Multicore SoC:** Parameterized `1→4`-hart MESI directory-coherent SMP (`fursoy_s2_soc`) backed by a `256 KiB` 8-way inclusive synchronous-SRAM L2, coherent `VirtIO-blk` MMIO v2 DMA, CLINT, PLIC, and a 16550A UART with a 16-byte RX FIFO. The current VU47P FPGA silicon build targets the single-core coherent configuration (`N=1`, `SMP_COHERENCE_EN=1`), while multi-hart SMP (`N=2`, `N=4`) is verified in RTL simulation.
- **Live on Real FPGA Silicon:** Runs unmodified upstream OpenSBI `v1.5.1`, mainline Linux `6.6.50`, and Alpine Linux `3.21` (`ext4` over coherent `VirtIO-blk`) on AWS EC2 F2 (AMD Virtex UltraScale+ VU47P @ `25 MHz`), compiling and running benchmarks natively on-FPGA with `gcc 14.2.0` and completing a continuous `35 min` / `52.61B`-cycle / `194M`-atomic soak with zero errors.
- **Open-Source Verification & Physical Closure:** `352/352` official `RISCOF` compliance tests, `247,465`-instruction RVC Sail lockstep fuzzing, `10,000`-iteration RVWMO SMP litmus tests (`N=2, 4`), and `45/45` blocks closed `>= 500 MHz` in pre-layout Nangate 45nm OpenSTA.

---

## Architecture Overview

`fursoy_s1_core` implements a **12-stage decoupled pipeline** (`F0` GenPC → `F1` ITLB/BPU → `F2` L1I/TAGE/IBP/RAS/PMP → `F3` 16-bit Parcel Align / RVC Expand / Early-JAL → `F4` FetchQ16 → `D0` 2W Decode → `RN` 2W Rename → `DS` 2W Dispatch → `IS` OoO Issue → `RF` RegRead → `EX` Execute → `WB` / `CMT` 2W In-Order Retire) integrated into the coherent `fursoy_s2_soc` platform:

```text
  +----------------------+         +----------------------+
  |  fursoy_s1_core #0   |   ...   | fursoy_s1_core #N-1  |  N = 1 (VU47P FPGA) / N = 2, 4 (SMP Sim)
  |  SMP_COHERENCE_EN=1  |         |  SMP_COHERENCE_EN=1  |  2W OoO RV64GC + Sstc + Zicboz + PMP
  |  L1I 16K · L1D 16K   |         |  L1I 16K · L1D 16K   |  Sync-SRAM L1I/L1D/BPU/VRF · Sv39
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
  |  fursoy_s2_mmio_xbar (4 Slaves)      256 MiB Main DRAM (0x8000_0000..0x8FFF_FFFF)
  +----+-------+-------+-------+         (Unmodified OpenSBI v1.5.1 @ 0x8000_0000,
       |       |       |       |          PMP-protected from S/U; Linux @ 0x8020_0000)
       v       v       v       v
    CLINT    PLIC    UART   VirtIO-blk
  0x02000000 0x0C.. 0x10000000 0x10001000
                    (16B RX FIFO, IRQ 1)
```

| Subsystem | Key Parameters | Primary RTL Modules |
| :--- | :--- | :--- |
| **ISA, Privilege & PMP** | `RV64IMAFDC (Zca+Zcd) + Zba + Zbb + Zicsr + Zifencei + Sstc + Zicboz` · `M/S/U` · Sv39 (`16`-bit ASID) · `16`-entry `G=0` pre-decoded PMP (`OFF`/`TOR`/`NA4`/`NAPOT`, `L`-lock, `1..64 B` range check) · `stimecmp` (`0x14D`) | [`rtl/core/fursoy_s1_decode.sv`](rtl/core/fursoy_s1_decode.sv), [`rtl/core/fursoy_s1_csr.sv`](rtl/core/fursoy_s1_csr.sv), [`rtl/core/fursoy_s1_pmp.sv`](rtl/core/fursoy_s1_pmp.sv), [`rtl/core/fursoy_s1_pmp_check.sv`](rtl/core/fursoy_s1_pmp_check.sv) |
| **Frontend, RVC & BPU** | 2-wide fetch/decode (`IALIGN = 16`, 16-bit parcel aligner, cross-line/cross-page split-fetch, `FETCH_QUEUE_DEPTH = 16`) · **13 sync-SRAM BPU macros:** `512`-entry 2-way BTB + uBTB, 4-table `512×32` TAGE (`4,096` slots), `128`-entry IBP, `16`-entry pointer-RAS | [`rtl/core/fursoy_s1_frontend.sv`](rtl/core/fursoy_s1_frontend.sv), [`rtl/core/fursoy_s1_rvc_expand.sv`](rtl/core/fursoy_s1_rvc_expand.sv), [`rtl/core/fursoy_s1_bpu.sv`](rtl/core/fursoy_s1_bpu.sv), [`rtl/core/fursoy_s1_fetch_queue.sv`](rtl/core/fursoy_s1_fetch_queue.sv) |
| **Out-of-Order Engine** | `ROB_DEPTH = 128` (2W alloc / 2W retire) · `NUM_CHECKPOINTS = 16` (1-cycle SRAT/FRAT/VRAT/GHR/RAS recovery) · `PRF_SIZE = 160`, `FPRF_SIZE = 64` · `INT_IQ = 40`, `MEM_IQ = 32`, `FPIQ = 16` · deterministic 1-cycle ALU early wakeup | [`rtl/core/fursoy_s1_rob.sv`](rtl/core/fursoy_s1_rob.sv), [`rtl/core/fursoy_s1_substrate.sv`](rtl/core/fursoy_s1_substrate.sv), [`rtl/core/fursoy_s1_int_iq.sv`](rtl/core/fursoy_s1_int_iq.sv), [`rtl/core/fursoy_s1_mem_iq.sv`](rtl/core/fursoy_s1_mem_iq.sv), [`rtl/core/fursoy_s1_fp_iq.sv`](rtl/core/fursoy_s1_fp_iq.sv) |
| **Execution & Vector Prototype** | 5 issue ports: **P0** (ALU0/BRU/CSR/I2F), **P1** (ALU1 + 0-cycle empty-FIFO bypass / 3-stage Booth+Wallace+KS MUL / CLZ Radix-4 DIV), **P2/P3** (AGU0/AGU1), **P4** (pipelined FMA / Radix-4 FDIV-FSQRT / FCONV) · Experimental `RVV 1.0` integer subset (`VLEN = 256`, `ELEN = 64`, 2-macro sync-SRAM VRF, `misa.V = 0`) | [`rtl/core/fursoy_s1_multiplier.sv`](rtl/core/fursoy_s1_multiplier.sv), [`rtl/core/fursoy_s1_divider.sv`](rtl/core/fursoy_s1_divider.sv), [`rtl/core/fursoy_s1_fma.sv`](rtl/core/fursoy_s1_fma.sv), [`rtl/core/fursoy_s1_port1_buffers.sv`](rtl/core/fursoy_s1_port1_buffers.sv), [`rtl/core/fursoy_s1_vrf.sv`](rtl/core/fursoy_s1_vrf.sv) |
| **LSU, MMU & Caches** | `LQ = 16`, `SQ = 16`, `TRT = 32`, speculative `S0`/`S1` snoop replay, `cbo.zero` ROB-head drain · Dual-port `64`-entry ITLB/DTLB + `8`-entry superpage CAM + coherent PTW · `16 KiB` 4-way VIPT L1I (10 SRAMs) & L1D (10 SRAMs, `4` MSHRs, `2` WBBs, 16-entry stride prefetcher) | [`rtl/core/fursoy_s1_lsu.sv`](rtl/core/fursoy_s1_lsu.sv), [`rtl/core/fursoy_s1_lsu_queues.sv`](rtl/core/fursoy_s1_lsu_queues.sv), [`rtl/core/fursoy_s1_trt.sv`](rtl/core/fursoy_s1_trt.sv), [`rtl/core/fursoy_s1_l1i.sv`](rtl/core/fursoy_s1_l1i.sv), [`rtl/core/fursoy_s1_l1d.sv`](rtl/core/fursoy_s1_l1d.sv) |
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
python3 tools/run_s3b_m1_rvc_cosim.py
python3 tools/run_s3b_m2a_pmp_cosim.py
python3 tools/run_s3b_m2b_sstc_zicboz_cosim.py

# 2. FPGA shell, 13-macro BRAM parity, bridge unit suites & AWS F2 preflight
python3 tools/run_s35_m1_units.py
python3 tools/run_s35_m2_preflight_lint.py
python3 tools/run_s35_m5_preflight.py

# 3. Official RISCOF (352/352), 20-seed RVC Sail fuzzer & 10k-iter RVWMO SMP litmus
python3 tools/run_s3b_m2b_riscof.py
python3 tools/run_s3b_m1_sail_fuzz.py
python3 tools/run_s25_litmus_10k.py

# 4. Coherent VirtIO-blk DMA torture, UART RX FIFO & mainline Linux 6.6.50 SMP boot
python3 tools/run_s3b_m3a_dma_test.py
python3 tools/run_s3b_m3b_uart.py
python3 tools/run_s3b_m3b_linux.py --num-harts 2,4

# 5. Pre-layout 500 MHz Nangate 45nm OpenSTA
python3 tools/run_s3a_m3_sta.py
python3 tools/run_s3b_m2b_sta.py
python3 tools/run_s3b_m3a_sta.py
```

### Running on AWS EC2 F2

Prebuilt AWS EC2 F2 AFI details and matching OpenSBI, Linux `6.6.50`, and Alpine `3.21` boot artifacts are published on the repository's **GitHub Releases** page. To build the AFI yourself or operate an `f2.6xlarge` instance from source:

- Architecture, BAR0 register map, 3-SLR floorplan, and DDR4 ECC scrub procedure: [`docs/architecture/slice35-v1.md`](docs/architecture/slice35-v1.md)
- Host BAR0/BAR4 utility (ECC zero-scrub, image load/dump, UART console, reset/telemetry control): [`software/fpga/host/fursoy_f2_ctl.c`](software/fpga/host/fursoy_f2_ctl.c)
- Automated `f2.6xlarge` bring-up, CoreMark, reboot persistence, soak, and host `e2fsck`/`debugfs` harness: [`tools/s35_aws/run_s35_m5_fpga.py`](tools/s35_aws/run_s35_m5_fpga.py)

---

## Verification & Benchmarks

### 1. Real-FPGA Silicon Validation (`AWS EC2 F2` · AMD VU47P, `N=1` @ `25 MHz`)

Canonical hardware manifest hashes: `rtl_sha256 = 3991ab6caae41c204830ddb4298c999c77eca9c5e457d3d6338a6bcbcdd6797e`, `fpga_rtl_sha256 = e0b4f96d5c270556e0525750c3b7f7a16346d874ab0d1d573a2933fa4b17e544`.

| Verification Stage | Evidence Artifact | Measured Result (`f2.6xlarge` VU47P, Small Shell `0x10212415`) |
| :--- | :--- | :--- |
| **VU47P Full P&R & Bitstream** | [`results/s35-m3-closeout.json`](results/s35-m3-closeout.json) | Vivado 2024.1 `SSI_SpreadLogic_high` + single-pass `AggressiveExplore`: overall **`WNS = +0.080 ns`**, **`WHS = +0.010 ns`**, **`WPWS = 0.000 ns`** (`0` failing / `687,238` setup, `686,089` hold); **`clk_cpu` (`25 MHz`) `WNS = +2.046 ns` (`26.35 MHz`)**; **`clk_main_a0` (`250 MHz`) `WNS = +0.091 ns` (`255.82 MHz`)**; **`510,980` LUTs (`45.62%` CL)** across `SLR0/1/2` (`33.84% / 52.04% / 32.48%`), `261,230` FFs, `206` RAMB36, `22` RAMB18, `640,712/640,712` routed (`0` unrouted/DRC errors); exact `68/68` SoC SRAM BRAM parity (`175` RAMB36 + `21` RAMB18, `0` FF fallbacks); **`2,643/2,643` scoped `WRAPPER/CL` Fursoy CDC Safe** (`0` Critical/Unsafe/Unknown); identical AWS backend timing + `write_bitstream` (`00:25:39`) PASS |
| **Alpine Linux `3.21` Cold Boot & Clock** | [`results/s35-m5-closeout.json`](results/s35-m5-closeout.json) | Unmodified `OpenSBI v1.5.1` + unmodified `Linux 6.6.50` + `Alpine 3.21` (`OpenRC`, `1 GiB` `ext4` + `256 MiB` swap) login in **`84.7 s`** (`isa: rv64imafdc_zicboz_zicsr_zifencei_zba_zbb_sstc`); `sleep 10` hardware clock truth **`25,005,936.66 Hz` (`0.0237%` error)**; `282`-check userspace misaligned emulation (`page_straddle_ok=1`), `apk`, `bash 5.2.37`, `gcc 14.2.0`, `python3 -m unittest` PASS |
| **Native On-FPGA `gcc -O2` CoreMark** | [`results/s35-m5-closeout.json`](results/s35-m5-closeout.json) | Compiled natively on Fursoy (`gcc 14.2.0 -O2`, `240.65 s`, per-run build provenance nonce, prebuilt binary verified absent): **`68.8964 it/s` (`2.7559 CM/MHz` under Alpine `musl` PIE)**, exact CRCs, ELF64 RVC double-float ABI |
| **Reboot Persistence, `35 min` Soak & Host Forensics** | [`results/s35-m5-closeout.json`](results/s35-m5-closeout.json) | Cold Reboot #2 `64 MiB` `ext4` persistence without disk reload + `5,120 B` UART RX echo stress PASS; **`35.08 min` (`2,104.75 s`) continuous soak**: **`52.61B` soak cycles** (`60.44B` Boot2+Soak `mcycle`, `48.30B` `minstret`, **`0.7991` avg IPC / `19.98M` IPS**), `65` iters, `32` `gcc -O2` rebuilds, `33` `python3` runs, **`194M` atomic ops**, **`536.3M` DDR4 transactions**, `0` kernel panics/oops/OOM/`ext4` errors, `tx_ovf=0`, `dram_err=0`, `blk_err=0`; quiesced BAR4 `1 GiB` dump verified independently by host **`e2fsck -fn` (`rc=0`)** + **`debugfs`** exact SHA-256 match on both the CoreMark ELF and `64 MiB` file |

### 2. Compliance, Lockstep Fuzzing & SMP RTL Simulation

| Verification Suite | Artifact | Result | Key Metrics |
| :--- | :--- | :---: | :--- |
| **Official `RISCOF` (`1.25.3`, `riscv-arch-test`)** | [`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | **PASS** | **`352 / 352` (100%, `0` fail)** vs `sail-riscv v0.16`: `245` base (`I`/`M`/`A`/`F`/`D`/`Zba`/`Zbb`/`Zifencei`/priv/`Sv39`) + `33 Zca` + `4 Zcd` + `2 misalign1-c*` + `63 pmp` (`16`-entry `G=0`) + `4 vm_pmp/sv39` + `1 CMO/cbo.zero-01.S` |
| **20-Seed RVC Sail Lockstep Fuzzer** | [`results/s3b-m1-closeout.json`](results/s3b-m1-closeout.json) | **PASS** | **`247,465` retired insts** (`20/20` seeds, `129,237` RVC = `52.22%`, `183,814` GPR, `24,444` FPR, `700` traps) — **`0` mismatches** |
| **Exhaustive RVC Expander & Directed Sail Co-Sim** | [`results/s3b-m1-closeout.json`](results/s3b-m1-closeout.json), [`results/s3b-m2a-closeout.json`](results/s3b-m2a-closeout.json), [`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | **PASS** | `65,536/65,536` 16-bit encodings exact; RVC+base `12/12` (`3,320` steps), PMP `3/3` (`1,352` steps, `42` traps), `Sstc`+`Zicboz` `3/3` (`1,012` steps, `32` traps) — **`0` mismatches** |
| **Contract-Scale `10,000`-Iter RVWMO Litmus** | [`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | **PASS** | All 8 RVWMO patterns + `MP_CTRL` × **`10,000` iters/test** on `N=2` (`30.82M` cyc, `IPC = 1.6117`) & `N=4` (`36.41M` cyc, `IPC = 1.9095`) — **`0` forbidden**, **`0` SWMR violations** |
| **Coherent `VirtIO-blk` DMA-vs-CPU SMP Torture** | [`results/s3b-m3a-closeout.json`](results/s3b-m3a-closeout.json), [`results/s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json) | **PASS** | `T1..T6` (partial-line `DIR_M` RMW, stale L1D/LR-SC DMA-in, DMA code-page `L1I` inval, out-of-DRAM rejection) on `N=2` (`104,799` cyc) & `N=4` (`123,525` cyc) — `disk_t2_ok = 1`, `40` IRQs, **`0` SWMR/meta/inclusion/data violations** |
| **Mainline Linux 6.6.50 `RV64GC` SMP (`N=2`, `N=4`)** | [`results/s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json) | **PASS** | Unmodified OpenSBI `v1.5.1` (`43cace6`, `16`-entry PMP lockdown) + Linux 6.6.50 `RV64GC` SMP (`N=2`: `44.48M` cyc, `IPC = 1.0206`; `N=4`: `53.30M` cyc, `IPC = 1.4049`), `Sstc` timers, `Zicboz`, `VirtIO-blk` `ext4` persistence (`e2fsck -fn` `rc=0` + `debugfs` exact match), UART RX FIFO echo, and oversubscribed FPU preemption (`0` fatals) |
| **FPGA Shell, BRAM Parity & Port-1 Buffer Fuzz** | [`results/s35-m1-closeout.json`](results/s35-m1-closeout.json), [`tools/run_s35_e4_repros.py`](tools/run_s35_e4_repros.py) | **PASS** | `13/13` SRAM macro differential parity (`781,560` checks, `0` mismatches); `5/5` AXI4/OCL bridge & abrupt soft-reset drain suites (`total_fails = 0`); `50,000`-cycle Port-1 recovery golden-reference fuzz (`0` mismatches) |

### 3. Industry Benchmarks (RTL Simulation & On-FPGA)

Bare-metal RTL benchmarks ran unmodified upstream C sources compiled with `riscv64-linux-gnu-gcc 13.3.0` on cycle-accurate Verilator RTL (`500 MHz` reference clock, `0` CPI conservation errors):

| Benchmark Suite | Artifact | Configuration | Verified Result | IPC | Notes |
| :--- | :--- | :--- | :--- | ---: | :--- |
| **Embench-IoT v2.0 (`19/19`)** | [`results/s3a-m3-closeout.json`](results/s3a-m3-closeout.json) | `19/19` PASS (`0` exclusions), `2c` ideal vs `50c` DRAM | Geomean **`1.5447`** (`2c`) / **`1.4538`** (`50c`, `-5.88%`) | `1.5447` / `1.4538` | `xgboost` `0.9101` (`50c`: `0.8486`), `tarfind` `1.6118` |
| **EEMBC CoreMark (Bare-Metal Sim)** | [`results/s3a-m3-closeout.json`](results/s3a-m3-closeout.json) | `10` iters (`-O3 -funroll-loops`, all 5 CRCs exact); matched `MEM_MALLOC` SMP `N=1, 2, 4` | S1: **`4.8061 CM/MHz`** (`2c`) / **`4.7990`** (`50c`, `-0.15%`); SMP `N=4`: **`19.5101 CM/MHz`** (**`4.0595×`**) | `1.4526` (`S1`) | Matched SMP scaling: `N=1 (4.8060) → N=2 (9.8250, 2.044×) → N=4 (19.5101, 4.0595×)` |
| **EEMBC CoreMark (Native On-FPGA Alpine)** | [`results/s35-m5-closeout.json`](results/s35-m5-closeout.json) | `1,100` iters, native on-FPGA `gcc 14.2.0 -O2` (Alpine `musl` PIE, VU47P @ `25 MHz`) | **`68.8964 it/s`** (**`2.7559 CM/MHz`**) | — | Real Linux OS + `musl` PIE + real AWS F2 ECC DDR4 latency |
| **`RV64GC` (RVC) Code-Size & IPC A/B** | [`results/s3b-m1-closeout.json`](results/s3b-m1-closeout.json) | `rv64imafd_zba_zbb` vs `rv64imafdc_zba_zbb` (`19/19` Embench + CoreMark) | Embench `.text`: **`-22.79%`** agg (`-23.90%` geomean); CoreMark: **`4.5671`** RVC vs **`4.8065`** non-RVC | `1.3803` vs `1.4527` | `5/5` RVC Embench kernels PASS (`0` CPI errors) |
| **McCalpin FP64 STREAM** | [`results/s3a-m3-closeout.json`](results/s3a-m3-closeout.json) | `STREAM_ARRAY_SIZE=65536` (`1.5 MiB = 6× L2`), `N=1, 2, 4`, `2c` & `50c` DRAM | **`2c` Triad:** `2,386.7 → 3,683.5 → 8,548.2 MB/s`<br>**`50c` Triad:** `975.1 → 1,598.4 → 1,839.6 MB/s` | — | Validates `< 1e-13`; `50c` models fixed-latency DRAM stall |
| **Dhrystone 2.1** | [`results/s25-benchmarks.json`](results/s25-benchmarks.json) | Separate-TU (`-O2 -fno-inline-functions`), `2,000` runs | **`1.7127 DMIPS/MHz`** (`856.36 DMIPS @ 500 MHz`) | `1.4836` | Slice-2.5 baseline (`0` CPI errors) |
| **SPEC CPU** | — | — | **Unmeasured** | — | Requires commercial SPEC license and `>256 MiB` DRAM capacity; planned for future scaling |

### 4. Pre-Layout `500 MHz` Nangate 45nm OpenSTA (`45 / 45` PASS)

Synthesized via `sv2v v0.0.13` → `Yosys 0.33` (combinational ABC) → `OpenSTA 3.1.0` on **NangateOpenCellLibrary 45nm Typical (`1.10V, 25C`)** (`NAND2_X1 = 0.798 um²`) + deterministic synchronous SRAM Liberty generated by [`tools/run_s3a_m3_sta.py`](tools/run_s3a_m3_sta.py) (`tCQ = 1.00 ns`, `tSetup = 0.20 ns`, `tHold = 0.05 ns`) at **`500 MHz` (`2.000 ns`)**, `0.05 ns` uncertainty, `0.20 ns` I/O delay, **`0` false/multicycle paths**, **`0` Warning 1216/441**, **`0` `$mul`/`$div`/`$mod`/`$memwr` cells**:

- **Total SoC Closure:** **`45 / 45` blocks meet `>= 500 MHz`** (`38 / 38` core leaf blocks + `fursoy_s1_frontend` glue `@ 607.5 MHz` + `7 / 7` platform/uncore blocks).
- **Single-Core Area Rollup ([`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json)):** **`3,491.99 kGE` logic** + **`295.74 kGE` SRAM** = **`3,787.73 kGE` incl. SRAM** (38-leaf comparable), or **`3,548.86 kGE` logic** / **`3,844.60 kGE` incl. SRAM** (frontend-glue-inclusive).

| Block | Artifact | SRAM Macros | Logic Area (kGE) | Total incl. SRAM (kGE) | WNS @ 500 MHz | Est. `Fmax` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| **`fursoy_s2_coherence_mgr`** *(incl. L2)* | [`results/s3b-m3a-closeout.json`](results/s3b-m3a-closeout.json) | 19 | **689.52** | 1,442.65 | **+0.061 ns** | **515.7 MHz** |
| **`fursoy_s2_l2`** *(standalone 256 KiB L2)* | [`results/s3a-m2c-closeout.json`](results/s3a-m2c-closeout.json) | 19 | 132.53 | 885.67 | **+0.174 ns** | **547.6 MHz** |
| **`fursoy_s3_virtio_blk`** *(VirtIO-blk v2)* | [`results/s3b-m3a-closeout.json`](results/s3b-m3a-closeout.json) | 0 | **48.62** | 48.62 | **+0.110 ns** | **529.1 MHz** |
| **`fursoy_s2_plic`** *(8-ctx binary tree)* | [`results/s3b-m3a-closeout.json`](results/s3b-m3a-closeout.json) | 0 | 23.36 | 23.36 | **+0.517 ns** | **674.3 MHz** |
| **`fursoy_s2_mmio_xbar`** *(4-slave xbar)* | [`results/s3b-m3a-closeout.json`](results/s3b-m3a-closeout.json) | 0 | 4.78 | 4.78 | **+0.660 ns** | **746.3 MHz** |
| **`fursoy_s2_clint`** *(4-hart timer/MSIP)* | [`results/s25-core-sta.json`](results/s25-core-sta.json) | 0 | 5.77 | 5.77 | **+0.357 ns** | **608.6 MHz** |
| **`fursoy_s0_uart`** *(16550A + 16B RX FIFO)* | [`results/s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json) | 0 | **2.81** | 2.81 | **+0.948 ns** | **950.6 MHz** |
| **`fursoy_s1_bpu`** *(4×512×32 TAGE + IBP)* | [`results/s3b-m1-closeout.json`](results/s3b-m1-closeout.json) | 13 | 266.87 | — | **+0.023 ns** | **505.8 MHz** |
| **`fursoy_s1_l1i`** *(16 KiB RVC + PMP)* | [`results/s3b-m2a-closeout.json`](results/s3b-m2a-closeout.json) | 10 | 62.67 | 131.34 | **+0.068 ns** | **517.6 MHz** |
| **`fursoy_s1_l1d`** *(16 KiB M1→M2 + PF)* | [`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | 10 | 231.40 | 300.07 | **+0.029 ns** | **507.4 MHz** |
| **`fursoy_s1_lsu_queues`** *(split LQ/SQ)* | [`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | 0 | 224.47 | 224.47 | **+0.017 ns** | **504.3 MHz** |
| **`fursoy_s1_csr`** *(PMP + Sstc + misa)* | [`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | 0 | 45.19 | 45.19 | **+0.034 ns** | **508.6 MHz** |
| **`fursoy_s1_frontend`** *(glue, 7 child BBs)* | [`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | 0 | 56.87 | 56.87 | **+0.354 ns** | **607.5 MHz** |

---

## Scope, Disclosures & Reference Documentation

- **Pre-Layout ASIC STA vs. Real FPGA Silicon:** The `45/45 >= 500 MHz` Nangate 45nm results are pre-layout leaf/uncore synthesis + OpenSTA; full-chip ASIC place-and-route remains future physical design work. Full post-route physical silicon validation (`N=1, SMP_COHERENCE_EN=1`, `25 MHz`) is proven on AWS EC2 F2 AMD VU47P ([`results/s35-m3-closeout.json`](results/s35-m3-closeout.json), [`results/s35-m5-closeout.json`](results/s35-m5-closeout.json)).
- **ISA & Future Roadmap Boundaries:** Full extension status is tracked in [`docs/requirements/isa-platform.csv`](docs/requirements/isa-platform.csv). Vector execution remains an `RVV 1.0` integer prototype (`misa.V = 0` until full compliance). `Zcb`/`Zcmop`, `Zicbom`/`Zicbop`, `Zicclsm` (hardware misaligned loads/stores currently trap cleanly to OpenSBI), `H` (Hypervisor), `Sv48`/`Sv57`/`Svpbmt`/`Svinval`, `Smepmp`, `ECC`/`RAS`, `IOMMU`, and JTAG/Debug (`Sdtrig`) are planned for future slices.

### Development Milestone & Specification Index

| Development Phase | Specification(s) | Closeout Evidence |
| :--- | :--- | :--- |
| **Slice-3.5** *(AWS EC2 F2 VU47P FPGA Bring-Up & Alpine Linux)* | [`docs/architecture/slice35-v1.md`](docs/architecture/slice35-v1.md) | [`s35-m1-closeout.json`](results/s35-m1-closeout.json), [`s35-m2-closeout.json`](results/s35-m2-closeout.json), [`s35-m3-closeout.json`](results/s35-m3-closeout.json), [`s35-m5-closeout.json`](results/s35-m5-closeout.json) |
| **Slice-3B** *(`RV64GC` RVC, 16-entry PMP, `Sstc`, `Zicboz`, Coherent `VirtIO-blk` DMA, Linux 6.6.50 SMP)* | [`docs/architecture/slice3-v1.md`](docs/architecture/slice3-v1.md), [`docs/architecture/pmp-v1.md`](docs/architecture/pmp-v1.md) | [`s3b-m1-closeout.json`](results/s3b-m1-closeout.json), [`s3b-m2a-closeout.json`](results/s3b-m2a-closeout.json), [`s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json), [`s3b-m3a-closeout.json`](results/s3b-m3a-closeout.json), [`s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json) |
| **Slice-3A** *(500 MHz Logic Closure, 1-Cycle Sync-SRAMs, HPM-Driven IPC)* | [`docs/architecture/slice3-v1.md`](docs/architecture/slice3-v1.md), [`docs/architecture/slice3-sizing-memo.md`](docs/architecture/slice3-sizing-memo.md) | [`s3a-m2c-closeout.json`](results/s3a-m2c-closeout.json), [`s3a-m3-closeout.json`](results/s3a-m3-closeout.json), [`s3a-m3-hpm-baseline.json`](results/s3a-m3-hpm-baseline.json) |
| **Slice-2 / 2.5** *(Directory-MESI SMP SoC, Compliance & Hardening)* | [`docs/architecture/slice2-smp-v1.md`](docs/architecture/slice2-smp-v1.md) | [`s2-m5-closeout.json`](results/s2-m5-closeout.json), [`s25-riscof.json`](results/s25-riscof.json), [`s25-litmus-10k.json`](results/s25-litmus-10k.json), [`s25-benchmarks.json`](results/s25-benchmarks.json) |
| **Slice-1** *(Single-Core 2-Wide OoO `fursoy_s1_core` & Initial Linux Boot)* | [`docs/architecture/slice1-core-v1.md`](docs/architecture/slice1-core-v1.md), [`docs/architecture/slice1-m9-soc-linux-v1.md`](docs/architecture/slice1-m9-soc-linux-v1.md) | [`s1-m9-closeout.json`](results/s1-m9-closeout.json) |

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
