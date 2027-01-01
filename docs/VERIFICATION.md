# Fursoy CPU — Verification, Benchmarks & Static Timing Audit Archive

This document preserves the full machine-readable verification tables, real-FPGA silicon evidence, industry benchmark breakdowns, Nangate 45nm pre-layout OpenSTA closure tables, and milestone provenance for **Fursoy CPU** (`fursoy_s1_core` + `fursoy_s2_soc`). For the high-level project overview and quick-start guide, see [`README.md`](../README.md).

---

## 1. Slice-4 Closeout Verification (`$0.00` Local · Single Final `rtl_sha256 = 464ca0b2dffb...`)

All Slice-4 (`S4-M0..M4` + external audit fixes `#9–#14, #24, #26, #28–#37` + Priv 1.13 PMP WARL-0) verification gates pass on a single final canonical RTL SHA (`464ca0b2dffbb56fef76130a9f5ebbb33da1ff8610eb3782d54e733f09f121bc`, [`results/s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json)):

| Verification Gate | Artifact | Result | Key Metrics |
| :--- | :--- | :---: | :--- |
| **Official `RISCOF` (`1.25.3`, `riscv-arch-test`)** | [`results/s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json) | **PASS** | **`376 / 376` (100%, `0` fail)** vs `sail-riscv v0.16` (all `16` suites incl. `Zbs`, `Zicond`, `Zcb`, `Zicbop`, `Svpbmt`, `pmp 65/65`, `privilege 21/21`, `vm_sv39 36/36`) |
| **Sail `0.16` Differential Co-Sim & PMP Units** | [`results/s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json) | **PASS** | S1 `9/9` (`RVV_EN=0/1` + Guard B), S4-M3 `5/5` (`Zbs/Zicond/Zcb/Zihintpause/Zicbop/Zicbom/Svpbmt/Svinval` + `mconfigptr`), Bonus A Priv 1.13 PMP WARL-0 (`312` steps, `17` traps), PMP cosim `3/3` (`1,352` steps), PMP unit TB (`619,481` checks) — **`0` mismatches** |
| **IEEE-754 FMA Diff TB & RVC Fuzzing** | [`results/s4-m4-closeout.json`](../results/s4-m4-closeout.json), [`results/s4-m2-issues-closeout.json`](../results/s4-m2-issues-closeout.json) | **PASS** | `1,050,000`-vector SP+DP FMA differential TB (`0` mismatches); `20`-seed RVC Sail fuzzer (`247,465` insts, `0` mismatches) |
| **RVWMO SMP Litmus & Guard C `Zicbom` SMP** | [`results/s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json) | **PASS** | `N=2 × 10,000` (`34.17M` cyc) & `N=4 × 1,000` (`3.96M` cyc) RVWMO litmus (`0` forbidden, `100%` SWMR); `Zicbom`/`Svpbmt` + VirtIO-blk DMA SMP `N=2/4` (`41,990` / `41,869` cyc, `0` SWMR/data viol) |
| **`S4-M4` `2 GiB` FPGA DRAM, Bridge & Scrub Sim** | [`results/s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json) | **PASS** | `fursoy_fpga_dram_axi_bridge` `2 GiB` boundary/OOB TB, `fursoy_s2_soc -GDRAM_SIZE=64'h80000000` `N=2` SMP + Sv39 + `Zicbom` + `Svpbmt` + DMA (`35,761` cyc, `0` OOB leaks, `0` SWMR viol), `fursoy_f2_ctl zero-dram` mock scrub (`2,147,483,648` B exact), `N=1/2` `2 GiB` DTB round-trip |
| **`45/45` (`256 MiB`) + `5/5` (`2 GiB`) `500 MHz` OpenSTA** | [`results/s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json) | **PASS** | All `45/45` blocks (`256 MiB`) + `5/5` parameterized `2 GiB` leaves close `>= 500 MHz` (`0` W1216/W441, `0` unexpected BBs); `34/34` untouched blocks `sv2v`-proven byte-identical (`lsu_queues` `+0.098ns` `256M` / `+0.063ns` `2G`; `csr` `+0.073ns`; `l1d` `+0.037ns` `256M` / `+0.026ns` `2G`; `coherence_mgr` `+0.108ns` `2G`) |
| **Calibrated VU47P `u_core` LUT Proxy & Guard B** | [`results/s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json) | **PASS** | Projected post-route **`u_core = 286,500` LUTs** (`<= 290k` target / `<= 295k` hard cap, `-35.2%` vs `442,094` in `v3.5-fpga`); Guard B (`RVV_EN=0`, `2 GiB` Yosys `ls`): **`54` live core modules, `0` RVV modules** |
| **Directed Hardening & Liveness Suites** | [`results/s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json) | **PASS** | `run_s1_lint` (`0W/0E`), `cl_fursoy N=1/2 -DSYNTHESIS -DFPGA_SYNTH` (`0W/0E`), `s1_soc RVV_EN=1` (`0W/0E`), `issues_35_36` (`PASS`), `pf_cbo_race` (`PASS`), `issues_directed` (`4/4`), `issues_29_30_31` (`4/4`), `issues_32_34` (`4/4`), `store_starve` 6-phase (`33,554` cyc, `0` viol), `E4` (`12/12`), `deadlock` (`4/4`) |

### Slice-4 Canonical Provenance Hashes (`main @ 12bb81f`)

- **Canonical Production SoC RTL (`rtl_sha256`):** `464ca0b2dffbb56fef76130a9f5ebbb33da1ff8610eb3782d54e733f09f121bc`
- **Core Manifest (`core_rtl_manifest_sha256`):** `33973a56f0094deec503d035074bf4bef2f47fb6c5035781b25641452724d950`
- **SoC Manifest (`soc_rtl_manifest_sha256`):** `cc14106aad4e06500c9d43a5bbabc541de4f30c0e2adb5b454721b90e4f5f6e5`
- **FPGA Shell (`fpga_rtl_sha256`, `S4-M4`):** `b58dc4cdc5c59a7059a8b29022e435a02be3c7a097933e9a3034a39f36344562`

---

## 2. Real-FPGA Silicon Validation (`v3.5-fpga` @ `414f3bb` · AWS EC2 F2 AMD VU47P, `N=1` @ `25 MHz`)

Pinned to git tag **`v3.5-fpga`** (`414f3bb`, public AWS EC2 F2 AFI **`agfi-080dbac8d7494f4a5`** in `us-east-1`; `rtl_sha256 = 3991ab6caae41c204830ddb4298c999c77eca9c5e457d3d6338a6bcbcdd6797e`, `fpga_rtl_sha256 = e0b4f96d5c270556e0525750c3b7f7a16346d874ab0d1d573a2933fa4b17e544`):

| Verification Stage | Evidence Artifact | Measured Result (`f2.6xlarge` VU47P, Small Shell `0x10212415`) |
| :--- | :--- | :--- |
| **VU47P Full P&R & Bitstream** | [`results/s35-m3-closeout.json`](../results/s35-m3-closeout.json) | Vivado 2024.1 `SSI_SpreadLogic_high` + single-pass `AggressiveExplore`: overall **`WNS = +0.080 ns`**, **`WHS = +0.010 ns`**, **`WPWS = 0.000 ns`** (`0` failing / `687,238` setup, `686,089` hold); **`clk_cpu` (`25 MHz`) `WNS = +2.046 ns` (`26.35 MHz`)**; **`clk_main_a0` (`250 MHz`) `WNS = +0.091 ns` (`255.82 MHz`)**; **`510,980` LUTs (`45.62%` CL)** across `SLR0/1/2` (`33.84% / 52.04% / 32.48%`), `261,230` FFs, `206` RAMB36, `22` RAMB18, `640,712/640,712` routed (`0` unrouted/DRC errors); exact `68/68` SoC SRAM BRAM parity (`175` RAMB36 + `21` RAMB18, `0` FF fallbacks); **`2,643/2,643` scoped `WRAPPER/CL` Fursoy CDC Safe** (`0` Critical/Unsafe/Unknown); identical AWS backend timing + `write_bitstream` (`00:25:39`) PASS |
| **Alpine Linux `3.21` Cold Boot & Clock** | [`results/s35-m5-closeout.json`](../results/s35-m5-closeout.json) | Unmodified `OpenSBI v1.5.1` + unmodified `Linux 6.6.50` + `Alpine 3.21` (`OpenRC`, `1 GiB` `ext4` + `256 MiB` swap) login in **`84.7 s`** (`isa: rv64imafdc_zicboz_zicsr_zifencei_zba_zbb_sstc`); `sleep 10` hardware clock truth **`25,005,936.66 Hz` (`0.0237%` error)**; `282`-check userspace misaligned emulation (`page_straddle_ok=1`), `apk`, `bash 5.2.37`, `gcc 14.2.0`, `python3 -m unittest` PASS |
| **Native On-FPGA `gcc -O2` CoreMark** | [`results/s35-m5-closeout.json`](../results/s35-m5-closeout.json) | Compiled natively on Fursoy (`gcc 14.2.0 -O2`, `240.65 s`, per-run build provenance nonce, prebuilt binary verified absent): **`68.8964 it/s`** (**`2.7559 CM/MHz`** under Alpine `musl` PIE), exact CRCs, ELF64 RVC double-float ABI |
| **Reboot Persistence, `35 min` Soak & Host Forensics** | [`results/s35-m5-closeout.json`](../results/s35-m5-closeout.json) | Cold Reboot #2 `64 MiB` `ext4` persistence without disk reload + `5,120 B` UART RX echo stress PASS; **`35.08 min` (`2,104.75 s`) continuous soak**: **`52.61B` soak cycles** (`60.44B` Boot2+Soak `mcycle`, `48.30B` `minstret`, **`0.7991` avg IPC / `19.98M` IPS**), `65` iters, `32` `gcc -O2` rebuilds, `33` `python3` runs, **`194M` atomic ops**, **`536.3M` DDR4 transactions**, `0` kernel panics/oops/OOM/`ext4` errors, `tx_ovf=0`, `dram_err=0`, `blk_err=0`; quiesced BAR4 `1 GiB` dump verified independently by host **`e2fsck -fn` (`rc=0`)** + **`debugfs`** exact SHA-256 match on both the CoreMark ELF and `64 MiB` file |

> **Scope Note (`S4-M5` Deferral):** Slice-4 (`S4-M0..M4` + issues `#9–#37`) closed at `$0.00` cloud spend using local simulation, compliance, OpenSTA, calibrated LUT6 proxy, and `2 GiB` FPGA bridge/SMP/ECC-scrub simulation. The optional cloud Vivado rebuild (`S4-M5`) is deferred for cloud budget discipline; `agfi-080dbac8d7494f4a5` remains pinned to `v3.5-fpga` (`414f3bb`) until a future FPGA release.

---

## 3. Additional Compliance, SMP Linux `6.6.50` (`N=2`, `N=4`) & Hardware Unit Suites (`Slice-3B / 3.5`)

| Verification Suite | Artifact | Result | Key Metrics |
| :--- | :--- | :---: | :--- |
| **Official `RISCOF` (`1.25.3`, `riscv-arch-test`)** | [`results/s3b-m2b-closeout.json`](../results/s3b-m2b-closeout.json) | **PASS** | **`352 / 352` (100%, `0` fail)** vs `sail-riscv v0.16`: `245` base (`I`/`M`/`A`/`F`/`D`/`Zba`/`Zbb`/`Zifencei`/priv/`Sv39`) + `33 Zca` + `4 Zcd` + `2 misalign1-c*` + `63 pmp` (`16`-entry `G=0`) + `4 vm_pmp/sv39` + `1 CMO/cbo.zero-01.S` |
| **20-Seed RVC Sail Lockstep Fuzzer** | [`results/s3b-m1-closeout.json`](../results/s3b-m1-closeout.json) | **PASS** | **`247,465` retired insts** (`20/20` seeds, `129,237` RVC = `52.22%`, `183,814` GPR, `24,444` FPR, `700` traps) — **`0` mismatches** |
| **Exhaustive RVC Expander & Directed Sail Co-Sim** | [`results/s3b-m1-closeout.json`](../results/s3b-m1-closeout.json), [`results/s3b-m2a-closeout.json`](../results/s3b-m2a-closeout.json), [`results/s3b-m2b-closeout.json`](../results/s3b-m2b-closeout.json) | **PASS** | `65,536/65,536` 16-bit encodings exact; RVC+base `12/12` (`3,320` steps), PMP `3/3` (`1,352` steps, `42` traps), `Sstc`+`Zicboz` `3/3` (`1,012` steps, `32` traps) — **`0` mismatches** |
| **Contract-Scale `10,000`-Iter RVWMO Litmus** | [`results/s3b-m2b-closeout.json`](../results/s3b-m2b-closeout.json) | **PASS** | All 8 RVWMO patterns + `MP_CTRL` × **`10,000` iters/test** on `N=2` (`30.82M` cyc, `IPC = 1.6117`) & `N=4` (`36.41M` cyc, `IPC = 1.9095`) — **`0` forbidden**, **`0` SWMR violations** |
| **Coherent `VirtIO-blk` DMA-vs-CPU SMP Torture** | [`results/s3b-m3a-closeout.json`](../results/s3b-m3a-closeout.json), [`results/s3b-m3b-closeout.json`](../results/s3b-m3b-closeout.json) | **PASS** | `T1..T6` (partial-line `DIR_M` RMW, stale L1D/LR-SC DMA-in, DMA code-page `L1I` inval, out-of-DRAM rejection) on `N=2` (`104,799` cyc) & `N=4` (`123,525` cyc) — `disk_t2_ok = 1`, `40` IRQs, **`0` SWMR/meta/inclusion/data violations** |
| **Mainline Linux 6.6.50 `RV64GC` SMP (`N=2`, `N=4`)** | [`results/s3b-m3b-closeout.json`](../results/s3b-m3b-closeout.json) | **PASS** | Unmodified OpenSBI `v1.5.1` (`43cace6`, `16`-entry PMP lockdown) + Linux 6.6.50 `RV64GC` SMP (`N=2`: `44.48M` cyc, `IPC = 1.0206`; `N=4`: `53.30M` cyc, `IPC = 1.4049`), `Sstc` timers, `Zicboz`, `VirtIO-blk` `ext4` persistence (`e2fsck -fn` `rc=0` + `debugfs` exact match), UART RX FIFO echo, and oversubscribed FPU preemption (`0` fatals) |
| **FPGA Shell, BRAM Parity & Port-1 Buffer Fuzz** | [`results/s35-m1-closeout.json`](../results/s35-m1-closeout.json), [`tools/run_s35_e4_repros.py`](../tools/run_s35_e4_repros.py) | **PASS** | `13/13` SRAM macro differential parity (`781,560` checks, `0` mismatches); `5/5` AXI4/OCL bridge & abrupt soft-reset drain suites (`total_fails = 0`); `50,000`-cycle Port-1 recovery golden-reference fuzz (`0` mismatches) |

---

## 4. Full Industry Benchmark Table (RTL Simulation & On-FPGA)

Bare-metal RTL benchmarks ran unmodified upstream C sources compiled with `riscv64-linux-gnu-gcc 13.3.0` on cycle-accurate Verilator RTL (`500 MHz` reference clock, `0` CPI conservation errors):

| Benchmark Suite | Artifact | Configuration | Verified Result | IPC | Notes |
| :--- | :--- | :--- | :--- | ---: | :--- |
| **EEMBC CoreMark (`Slice-4` S1 A/B)** | [`results/s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json) | `10` iters (`-O3 -funroll-loops` & `-O2`, all 5 CRCs exact, uncontended) | **`5.0644 CM/MHz`** (`non-RVC -O3`)<br>**`5.1149 CM/MHz`** (`RVC -O3`, **`101.00%`**)<br>**`5.0932 CM/MHz`** (`RVC -O2`) | `1.5306`<br>`1.5459`<br>`1.6227` | `+8.96%` non-RVC & `+15.37%` RVC over `v3.5-fpga` (`4.6495` / `4.4336`); `0.5808x` paired sim wall time vs `S4-M0` (`393.8 s` vs `678.0 s`) |
| **Embench-IoT v2.0 (`19/19`, `Slice-4`)** | [`results/s4-m2-closeout.json`](../results/s4-m2-closeout.json) | `19/19` PASS (`0` exclusions), non-RVC vs RVC (`S4-M2`) | Geomean **`1.6017`** (`non-RVC`) / **`1.6047`** (`RVC`, **`100.19%`**) | `1.6017` / `1.6047` | Eliminated `-8.69%` RVC Embench penalty (`1.3925 → 1.6047`, `+15.24%` RVC uplift) |
| **EEMBC CoreMark (`64B`-Aligned SMP)** | [`results/s4-m0-closeout.json`](../results/s4-m0-closeout.json) | Matched `.text` + `64B`-aligned `malloc()`, `N=1 → 4` (`S4-M0` `414f3bb` baseline) | `N=1: 4.7189` → `N=4: 18.8701 CM/MHz` (**`3.9988×`**) | — | Fixed `16B` malloc false-sharing & `-DMULTITHREAD=1` odd-slot alignment artifact (`4.0595× → 3.9988×`) |
| **EEMBC CoreMark (Native On-FPGA Alpine)** | [`results/s35-m5-closeout.json`](../results/s35-m5-closeout.json) | `1,100` iters, native on-FPGA `gcc 14.2.0 -O2` (`v3.5-fpga` VU47P @ `25 MHz`) | **`68.8964 it/s`** (**`2.7559 CM/MHz`**) | — | Real Linux OS + `musl` PIE + real AWS F2 ECC DDR4 latency |
| **McCalpin FP64 STREAM** | [`results/s3a-m3-closeout.json`](../results/s3a-m3-closeout.json) | `STREAM_ARRAY_SIZE=65536` (`1.5 MiB = 6× L2`), `N=1, 2, 4`, `2c` & `50c` DRAM | **`2c` Triad:** `2,386.7 → 3,683.5 → 8,548.2 MB/s`<br>**`50c` Triad:** `975.1 → 1,598.4 → 1,839.6 MB/s` | — | Validates `< 1e-13`; `50c` models fixed-latency DRAM stall |
| **Dhrystone 2.1** | [`results/s25-benchmarks.json`](../results/s25-benchmarks.json) | Separate-TU (`-O2 -fno-inline-functions`), `2,000` runs | **`1.7127 DMIPS/MHz`** (`856.36 DMIPS @ 500 MHz`) | `1.4836` | Slice-2.5 baseline (`0` CPI errors) |
| **SPEC CPU** | — | — | **Unmeasured** | — | Requires commercial SPEC license; `2 GiB` FPGA DRAM support added in `S4-M4` |

---

## 5. Pre-Layout `500 MHz` Nangate 45nm OpenSTA (`45 / 45` `256 MiB` + `5 / 5` `2 GiB` PASS)

Synthesized via `sv2v v0.0.13` → `Yosys 0.33` (combinational ABC) → `OpenSTA 3.1.0` on **NangateOpenCellLibrary 45nm Typical (`1.10V, 25C`)** (`NAND2_X1 = 0.798 um²`) + deterministic synchronous SRAM Liberty generated by [`tools/run_s3a_m3_sta.py`](../tools/run_s3a_m3_sta.py) (`tCQ = 1.00 ns`, `tSetup = 0.20 ns`, `tHold = 0.05 ns`) at **`500 MHz` (`2.000 ns`)**, `0.05 ns` uncertainty, `0.20 ns` I/O delay, **`0` false/multicycle paths**, **`0` Warning 1216/441**, **`0` `$mul`/`$div`/`$mod`/`$memwr` cells**:

- **Total SoC Closure ([`results/s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json)):** **`45 / 45` blocks (`256 MiB` default)** plus **`5 / 5` parameterized `2 GiB` leaves** meet `>= 500 MHz` (`38 / 38` core leaf blocks + `fursoy_s1_frontend` glue `@ 590.0 MHz` + `7 / 7` platform/uncore blocks).
- **Slice-4 Active `RVV_EN=0` Single-Core Logic Rollup:** **`2,903.45 kGE`** (38-leaf active) / **`3,002.00 kGE`** (incl. frontend glue `98.55 kGE`), down `-546.86 kGE` from `v3.5-fpga` (`3,548.86 kGE`).

### Key Critical & `2 GiB` Parameterized Blocks

| Block | Artifact | SRAM Macros | Logic Area (kGE) | WNS @ 500 MHz | Est. `Fmax` |
| :--- | :--- | ---: | ---: | ---: | ---: |
| **`fursoy_s2_coherence_mgr`** *(incl. L2, `256M` / `2G`)* | [`s4-m3`](../results/s4-m3-closeout.json) / [`s4-m4`](../results/s4-m4-closeout.json) | 19 | **770.01 / 774.64** | **+0.060 / +0.108 ns** | **515.5 / 528.5 MHz** |
| **`fursoy_s3_virtio_blk`** *(VirtIO-blk v2, `256M` / `2G`)* | [`s4-m4-closeout.json`](../results/s4-m4-closeout.json) | 0 | **49.55 / 50.42** | **+0.033 / +0.218 ns** | **508.4 / 561.2 MHz** |
| **`fursoy_s0_uart`** *(16550A + 16B RX FIFO)* | [`s4-m3-issues-32-34-closeout.json`](../results/s4-m3-issues-32-34-closeout.json) | 0 | **2.81** | **+0.948 ns** | **950.6 MHz** |
| **`fursoy_s1_bpu`** *(1024-BTB + uBTB + TAGE + IBP)* | [`s4-m2-closeout.json`](../results/s4-m2-closeout.json) | 13 | **329.13** | **+0.007 ns** | **501.8 MHz** |
| **`fursoy_s1_int_iq`** *(40-entry, M1 load wakeup)* | [`s4-m2-closeout.json`](../results/s4-m2-closeout.json) | 0 | **218.72** | **+0.009 ns** | **502.3 MHz** |
| **`fursoy_s1_l1d`** *(16 KiB, `Zicbom`/`Svpbmt`, `256M` / `2G`)* | [`s4-m4-closeout.json`](../results/s4-m4-closeout.json) | 10 | **235.41 / 235.54** | **+0.037 / +0.026 ns** | **509.4 / 506.6 MHz** |
| **`fursoy_s1_lsu_queues`** *(split LQ/SQ, `256M` / `2G`)* | [`s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json) | 0 | **233.10 / 231.21** | **+0.098 / +0.063 ns** | **525.8 / 516.3 MHz** |
| **`fursoy_s1_csr`** *(PMP + Priv 1.13 + `mconfigptr` + `Zicbom`)* | [`s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json) | 0 | **40.65** | **+0.073 ns** | **518.9 MHz** |
| **`fursoy_s1_ptw`** *(PMP-gated Sv39 PTW, `256M` / `2G`)* | [`s4-m4-closeout.json`](../results/s4-m4-closeout.json) | 0 | **3.53 / 3.52** | **+0.996 / +0.889 ns** | **996.0 / 900.1 MHz** |
| **`fursoy_s1_frontend`** *(glue, 8-hw RVC aligner, 7 BBs)* | [`s4-m4-closeout.json`](../results/s4-m4-closeout.json) | 0 | **98.55** | **+0.305 ns** | **590.0 MHz** |

### Complete Slice-4 45-Block Rollup (`33` Active Core Leaves + `5` `RVV_EN=0`-Pruned Leaves + `7` Uncore)

All untouched leaves are `sv2v`-proven byte-identical across subsequent commits; `RVV_EN=0` removes the 5 vector leaves (`vrf`, `vrat`, `vec_iq`, `vec_mul`, `vec_div`, contributing `0.00 kGE` and `0` SRAMs in default Slice-4 builds while remaining verified `>= 500 MHz` when `RVV_EN=1`):

| Block | Group | SRAMs | Logic Area (kGE) | WNS @ 500 MHz | Est. `Fmax` | Latest Provenance |
| :--- | :--- | ---: | ---: | ---: | ---: | :--- |
| `fursoy_s2_coherence_mgr` | Uncore · L2+Dir (`256M`) | 19 | 770.01 | +0.060 ns | 515.5 MHz | `s4-m3` (`2G`: `774.64 kGE`, `+0.108 ns`) |
| `fursoy_s3_virtio_blk` | Uncore · DMA (`256M`) | 0 | 49.55 | +0.033 ns | 508.4 MHz | `s4-m4` (`2G`: `50.42 kGE`, `+0.218 ns`) |
| `fursoy_s2_l2` | Uncore · 256K L2 | 19* | 132.53 | +0.174 ns | 547.6 MHz | `s3a-m2c` (sub-block of `coherence_mgr`) |
| `fursoy_s2_clint` | Uncore · Timer | 0 | 5.77 | +0.357 ns | 608.6 MHz | `s3a-m2c` |
| `fursoy_s2_plic` | Uncore · IRQ | 0 | 23.36 | +0.517 ns | 674.3 MHz | `s3b-m3a` |
| `fursoy_s2_mmio_xbar` | Uncore · Bus | 0 | 4.78 | +0.660 ns | 746.3 MHz | `s3b-m3a` |
| `fursoy_s0_uart` | Uncore · UART | 0 | 2.81 | +0.948 ns | 950.6 MHz | `s4-m3-issues-32-34` |
| `fursoy_s1_prf` | Core · Int PRF | 0 | 618.67 | +0.839 ns | 861.3 MHz | `s4-m1` |
| `fursoy_s1_bpu` | Core · Sync-SRAM | 13 | 329.13 | +0.007 ns | 501.8 MHz | `s4-m2` |
| `fursoy_s1_rob` | Core · ROB (2-bank) | 0 | 268.57 | +0.234 ns | 566.3 MHz | `s4-m2` |
| `fursoy_s1_l1d` | Core · Sync-SRAM | 10 | 235.41 | +0.037 ns | 509.4 MHz | `s4-m4` (`2G`: `235.54 kGE`, `+0.026 ns`) |
| `fursoy_s1_lsu_queues` | Core · Split LSQ | 0 | 233.10 | +0.098 ns | 525.8 MHz | `s4-m4-issues-35-37` (`2G`: `231.21 kGE`) |
| `fursoy_s1_int_iq` | Core · Int IQ | 0 | 218.72 | +0.009 ns | 502.3 MHz | `s4-m2` |
| `fursoy_s1_mem_iq` | Core · Mem IQ | 0 | 120.53 | +0.314 ns | 593.1 MHz | `s4-m2` |
| `fursoy_s1_fprf` | Core · FP PRF | 0 | 102.71 | +0.939 ns | 942.5 MHz | `s4-m1` (untouched) |
| `fursoy_s1_dtlb` | Core · Sv39 MMU | 0 | 101.28 | +0.469 ns | 653.2 MHz | `s4-m3` |
| `fursoy_s1_itlb` | Core · Sv39 MMU | 0 | 78.69 | +0.558 ns | 693.5 MHz | `s4-m3` |
| `fursoy_s1_rat` | Core · Rename | 0 | 73.63 | +0.332 ns | 599.5 MHz | `s4-m1` (untouched) |
| `fursoy_s1_frat` | Core · Rename | 0 | 64.89 | +0.281 ns | 581.7 MHz | `s4-m1` (untouched) |
| `fursoy_s1_fma` | Core · Scalar FP | 0 | 63.61 | +0.065 ns | 516.8 MHz | `s4-m2-issues` |
| `fursoy_s1_l1i` | Core · Sync-SRAM | 10 | 62.67 | +0.068 ns | 517.6 MHz | `s4-m1` (untouched) |
| `fursoy_s1_hpm` | Core · HPM | 0 | 60.83 | +0.620 ns | 724.6 MHz | `s4-m1` |
| `fursoy_s1_csr` | Core · CSR/PMP | 0 | 40.65 | +0.073 ns | 518.9 MHz | `s4-m4-issues-35-37` |
| `fursoy_s1_multiplier` | Core · Arith | 0 | 37.99 | +0.549 ns | 689.2 MHz | `s4-m2` |
| `fursoy_s1_fp_iq` | Core · FP IQ | 0 | 33.89 | +0.781 ns | 820.3 MHz | `s4-m1` (untouched) |
| `fursoy_s1_fetch_queue` | Core · Frontend | 0 | 32.41 | +1.180 ns | 1,219.5 MHz | `s4-m1` |
| `fursoy_s1_fconv` | Core · Scalar FP | 0 | 24.94 | +0.247 ns | 570.5 MHz | `s4-m1` |
| `fursoy_s1_fdiv` | Core · Scalar FP | 0 | 22.89 | +0.480 ns | 657.9 MHz | `s4-m1` (untouched) |
| `fursoy_s1_trt` | Core · LSU | 0 | 20.64 | +0.519 ns | 675.2 MHz | `s4-m3` |
| `fursoy_s1_freelist` | Core · Rename | 0 | 13.77 | +0.608 ns | 718.4 MHz | `s4-m1` |
| `fursoy_s1_port1_buffers` | Core · Exec | 0 | 8.72 | +0.603 ns | 715.8 MHz | `s4-m2` |
| `fursoy_s1_alu` | Core · Exec | 0 | 7.07 | +0.310 ns | 591.7 MHz | `s4-m3` |
| `fursoy_s1_prf_status` | Core · RF | 0 | 6.56 | +0.960 ns | 961.5 MHz | `s4-m1` (untouched) |
| `fursoy_s1_divider` | Core · Arith | 0 | 5.23 | +0.049 ns | 512.6 MHz | `s4-m1` (untouched) |
| `fursoy_s1_decode` | Core · Decode | 0 | 4.45 | +0.520 ns | 675.7 MHz | `s4-m3` |
| `fursoy_s1_ptw` | Core · Sv39 MMU | 0 | 3.53 | +0.996 ns | 996.0 MHz | `s4-m4` (`2G`: `3.52 kGE`, `+0.889 ns`) |
| `fursoy_s1_fprf_status` | Core · RF | 0 | 2.80 | +1.108 ns | 1,121.1 MHz | `s4-m1` (untouched) |
| `fursoy_s1_branch_unit` | Core · Exec | 0 | 2.36 | +0.947 ns | 949.7 MHz | `s4-m1` (untouched) |
| `fursoy_s1_serialization` | Core · Ctrl | 0 | 2.04 | +0.612 ns | 720.5 MHz | `s4-m1` (untouched) |
| `fursoy_s1_agu` | Core · Exec | 0 | 1.07 | +1.490 ns | 1,960.8 MHz | `s4-m1` (untouched) |
| `fursoy_s1_vrf` | Core · Pruned (`RVV_EN=0`) | 0 (16†) | 0.00 | +0.707 ns† | 773.4 MHz† | Guard B pruned (`RVV_EN=1` ref) |
| `fursoy_s1_vrat` | Core · Pruned (`RVV_EN=0`) | 0 | 0.00 | +0.433 ns† | 638.2 MHz† | Guard B pruned (`RVV_EN=1` ref) |
| `fursoy_s1_vec_iq` | Core · Pruned (`RVV_EN=0`) | 0 | 0.00 | +0.725 ns† | 784.3 MHz† | Guard B pruned (`RVV_EN=1` ref) |
| `fursoy_s1_vec_mul` | Core · Pruned (`RVV_EN=0`) | 0 | 0.00 | +0.794 ns† | 829.2 MHz† | Guard B pruned (`RVV_EN=1` ref) |
| `fursoy_s1_vec_div` | Core · Pruned (`RVV_EN=0`) | 0 | 0.00 | +0.887 ns† | 898.5 MHz† | Guard B pruned (`RVV_EN=1` ref) |
| **`fursoy_s1_frontend`** *(parent glue)* | Core · Frontend Glue | 0 | **98.55** | **+0.305 ns** | **590.0 MHz** | `s4-m4` (not counted inside 38-leaf sum) |

*\* `fursoy_s2_l2`'s 19 SRAMs are the same 19 macros instantiated inside `fursoy_s2_coherence_mgr` (total active SoC macros = `33` core + `19` L2 = `52` SRAMs).*  
*† `RVV_EN=1` prototype timing reference; synthesized to `0` cells / `0` SRAMs in default Slice-4 (`RVV_EN=0`).*

---

## 6. Repository Layout & Development Milestone / Specification Index

### Repository Layout

| Directory | Contents |
| :--- | :--- |
| [`rtl/core/`](../rtl/core/) | `fursoy_s1_core.sv`, package definitions, synchronous SRAM macro templates ([`rtl/core/fursoy_s3_sram_macros.sv`](../rtl/core/fursoy_s3_sram_macros.sv)), and all core pipeline, execution, MMU, PMP, and L1 cache modules |
| [`rtl/platform/`](../rtl/platform/) | Coherent SMP SoC (`fursoy_s2_soc.sv`), MESI directory & 256 KiB L2, coherent `VirtIO-blk` MMIO v2 DMA, MMIO crossbar, CLINT, PLIC, and 16550A UART |
| [`fpga/`](../fpga/) | Pure-SystemVerilog BRAM wrappers ([`fpga/rtl/fursoy_s3_sram_macros_fpga.sv`](../fpga/rtl/fursoy_s3_sram_macros_fpga.sv)), AXI4/OCL SoC shell, 3-to-1 512-bit AXI4 interconnect, and AWS EC2 F2 Small Shell (`cl_fursoy.sv`, XDC constraints, Vivado 2024.1 build & post-route audit scripts) |
| [`software/`](../software/) | Mainline Linux 6.6.50 defconfigs ([`software/linux/fursoy_s35_fpga_defconfig`](../software/linux/fursoy_s35_fpga_defconfig), [`software/linux/fursoy_s3b_defconfig`](../software/linux/fursoy_s3b_defconfig)), AWS F2 host runtime ([`software/fpga/host/fursoy_f2_ctl.c`](../software/fpga/host/fursoy_f2_ctl.c), [`software/fpga/host/fursoy_f2_regs.h`](../software/fpga/host/fursoy_f2_regs.h)), userspace misaligned test, and bare-metal benchmarks/litmus suites |
| [`verification/`](../verification/) & [`tb/`](../tb/) | Verilator C++ testbenches for FPGA SRAM parity, AXI4/OCL shell bridges, SMP Linux boot, coherent DMA SWMR scoreboarding, and directed pipeline recovery/deadlock regressions |
| [`tools/`](../tools/) | Self-contained Python runners for lint, Sail co-simulation, RISCOF, RVWMO litmus, OpenSTA ([`tools/run_s3a_m3_sta.py`](../tools/run_s3a_m3_sta.py)), FPGA preflight, and AWS EC2 F2 orchestration ([`tools/s35_aws/`](../tools/s35_aws/)) |
| [`docs/`](../docs/) | Architecture specifications ([`docs/architecture/`](../docs/architecture/)), visual assets & generators ([`docs/assets/`](../docs/assets/)), and the ISA/platform compliance matrix ([`docs/requirements/isa-platform.csv`](../docs/requirements/isa-platform.csv)) |
| [`results/`](../results/) | Machine-readable JSON verification evidence across FPGA bring-up, compliance, benchmarks, and static timing closure |

### Development Milestone & Specification Index (`Slice-1` through `Slice-4`)

| Development Phase | Specification(s) | Closeout Evidence |
| :--- | :--- | :--- |
| **Slice-4** *(Core LUT/Fmax Diet, RVC/IPC Uplift, Scalar RVA22/23, `2 GiB` FPGA DRAM, Issues `#9–#37`)* | [`docs/architecture/slice4-v1.md`](architecture/slice4-v1.md), [`docs/architecture/pmp-v1.md`](architecture/pmp-v1.md) | [`s4-m0-closeout.json`](../results/s4-m0-closeout.json), [`s4-m1-closeout.json`](../results/s4-m1-closeout.json), [`s4-m2-closeout.json`](../results/s4-m2-closeout.json), [`s4-m2-issues-closeout.json`](../results/s4-m2-issues-closeout.json), [`s4-m3-closeout.json`](../results/s4-m3-closeout.json), [`s4-m3-patch-closeout.json`](../results/s4-m3-patch-closeout.json), [`s4-m3-issues-32-34-closeout.json`](../results/s4-m3-issues-32-34-closeout.json), [`s4-m4-closeout.json`](../results/s4-m4-closeout.json), [`s4-m4-issues-35-37-closeout.json`](../results/s4-m4-issues-35-37-closeout.json) |
| **Slice-3.5** *(AWS EC2 F2 VU47P FPGA Bring-Up & Alpine Linux)* | [`docs/architecture/slice35-v1.md`](architecture/slice35-v1.md) | [`s35-m1-closeout.json`](../results/s35-m1-closeout.json), [`s35-m2-closeout.json`](../results/s35-m2-closeout.json), [`s35-m3-closeout.json`](../results/s35-m3-closeout.json), [`s35-m5-closeout.json`](../results/s35-m5-closeout.json) |
| **Slice-3B** *(`RV64GC` RVC, 16-entry PMP, `Sstc`, `Zicboz`, Coherent `VirtIO-blk` DMA, Linux 6.6.50 SMP)* | [`docs/architecture/slice3-v1.md`](architecture/slice3-v1.md), [`docs/architecture/pmp-v1.md`](architecture/pmp-v1.md) | [`s3b-m1-closeout.json`](../results/s3b-m1-closeout.json), [`s3b-m2a-closeout.json`](../results/s3b-m2a-closeout.json), [`s3b-m2b-closeout.json`](../results/s3b-m2b-closeout.json), [`s3b-m3a-closeout.json`](../results/s3b-m3a-closeout.json), [`s3b-m3b-closeout.json`](../results/s3b-m3b-closeout.json) |
| **Slice-3A** *(500 MHz Logic Closure, 1-Cycle Sync-SRAMs, HPM-Driven IPC)* | [`docs/architecture/slice3-v1.md`](architecture/slice3-v1.md), [`docs/architecture/slice3-sizing-memo.md`](architecture/slice3-sizing-memo.md) | [`s3a-m2c-closeout.json`](../results/s3a-m2c-closeout.json), [`s3a-m3-closeout.json`](../results/s3a-m3-closeout.json), [`s3a-m3-hpm-baseline.json`](../results/s3a-m3-hpm-baseline.json) |
| **Slice-2 / 2.5** *(Directory-MESI SMP SoC, Compliance & Hardening)* | [`docs/architecture/slice2-smp-v1.md`](architecture/slice2-smp-v1.md) | [`s2-m5-closeout.json`](../results/s2-m5-closeout.json), [`s25-riscof.json`](../results/s25-riscof.json), [`s25-litmus-10k.json`](../results/s25-litmus-10k.json), [`s25-benchmarks.json`](../results/s25-benchmarks.json) |
| **Slice-1** *(Single-Core 2-Wide OoO `fursoy_s1_core` & Initial Linux Boot)* | [`docs/architecture/slice1-core-v1.md`](architecture/slice1-core-v1.md), [`docs/architecture/slice1-m9-soc-linux-v1.md`](architecture/slice1-m9-soc-linux-v1.md) | [`s1-m9-closeout.json`](../results/s1-m9-closeout.json) |
