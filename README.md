# FURSOY CPU

**An open-source 64-bit, 2-wide Out-of-Order Superscalar `RV64GC` RISC-V Processor (`RV64IMAFDC [Zca+Zcd] + Zba + Zbb + Zicsr + Zifencei + Sstc + Zicboz` + Sv39 MMU + 16-entry Pre-Decoded Hardware PMP + `RVV 1.0 integer subset [prototype]`) and 1→4-Hart Directory-MESI SMP SoC in SystemVerilog — `45/45` blocks closed `>= 500 MHz` in pre-layout Nangate 45nm OpenSTA with 1-cycle synchronous SRAM macros, verified with `352/352` official `RISCOF`, `247,465`-instruction RVC Sail lockstep fuzzing, `10,000`-iteration RVWMO SMP litmus (`N=2, 4`), Embench `1.5447` / CoreMark `4.8061 CM/MHz` (`4.0595×` SMP), and unmodified upstream OpenSBI `v1.5.1` + mainline Linux 6.6.50 `RV64GC` SMP (`N=2, 4`) mounting a coherent `VirtIO-blk` `ext4` filesystem with interactive 16550A UART RX.**

**Canonical Architecture & Telemetry Site:** [fursoy.com/cpu](https://fursoy.com/cpu)

---

## Status & Frozen Milestone Snapshot

- **Frozen Slice-3 Canonical RTL SHA-256:** `f4e1ff8f1d943c0870a0c5fd48b710e15afa2867e4dd0ba9d1e7ca441c8f826b` (`core_only_rtl_sha256: df511b8effd13bb8613e7180d382360c33c657f364e8b12197f1e4120ed2224f`; governed by frozen [`docs/architecture/slice3-v1.md`](docs/architecture/slice3-v1.md) & [`results/s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json))
  - **Slice-3A (`S3A-M1`..`S3A-M3` — Whole-Core 500 MHz Closure, Sync-SRAM Architecture & HPM-Driven IPC, FROZEN):**
    - **`S3A-M1` 500 MHz Logic Closure:** Eliminated all `8` Slice-2.5 timing walls (`int_iq` `45.7 MHz`, `mem_iq`, `fma`, `fp_iq`, `vec_iq`, `vrat`, `hpm`, `fconv`), split `fursoy_s1_lsu_queues`, and replaced inline behavioral RVV `*` with pipelined `fursoy_s1_vec_mul` (`0` `$mul`/`$div`/`$mod` cells in production RTL).
    - **`S3A-M2` 1-Cycle Sync-SRAM Physical Freeze:** Converted `fursoy_s1_l1i` (10 macros), `fursoy_s1_l1d` (10 macros, realistic 1RW/1R1W banks, `M1→M2` pipeline), `fursoy_s1_bpu` (13 macros), `fursoy_s1_vrf` (2 macros), and `fursoy_s2_l2`/`fursoy_s2_coherence_mgr` (19 macros) to 1-cycle registered synchronous SRAMs (`tCQ = 1.00 ns`, `tSetup = 0.20 ns`, zero combinational shortcuts per Invariant `I1`), cutting `fursoy_s2_coherence_mgr` logic from `3,831.60 kGE` to **`671.70 kGE`** (now **`689.52 kGE`** with coherent DMA, `<= 950 kGE`).
    - **`S3A-M3` HPM-Driven 2-Wide IPC & 50-Cycle DRAM (`results/s3a-m3-closeout.json`):** Guided by the frozen HPM sub-stall attribution study ([`results/s3a-m3-hpm-baseline.json`](results/s3a-m3-hpm-baseline.json)), added a CLZ leading-zero-skip Radix-4 divider (`5.37×` avg speedup), deterministic 1-cycle `ALU→ALU/BR/AGU` early wakeup, 0-cycle Port-1 empty-FIFO bypass, 4-table `512×32` sync-SRAM TAGE (`4,096` slots) + `128`-entry sync-SRAM IBP, and a 16-entry coherence-safe L1D stride prefetcher — lifting Embench-IoT (`19/19`) geomean IPC to **`1.5447`** (`50c` DRAM: **`1.4538`**), CoreMark S1 to **`4.8061 CM/MHz`** (`50c` DRAM: **`4.7990`**), and matched `MEM_MALLOC` CoreMark SMP scaling to **`4.0595×`** (`N=1→4`).
  - **Slice-3B (`S3B-M1`..`S3B-M3` — `RV64GC` + Server Platform + Upstream OpenSBI & Linux `ext4`, FROZEN):**
    - **`S3B-M1` `RVC` (`C` = `Zca` + `Zcd`, `results/s3b-m1-closeout.json`):** 16-bit parcel aligner, cross-line/cross-page split-fetch accumulator (`epc = PC`, `mtval`/`stval = PC + 2`), combinational RVC expander (`65,536/65,536` exhaustive golden match), `IALIGN = 16`, `PC+2`/`PC+4` link PCs, `284/284` RISCOF, `247,465`-inst 20-seed RVC Sail lockstep fuzz (`0` mismatches), **`22.79%`** Embench `.text` reduction (`23.90%` geomean), CoreMark RVC **`4.5671 CM/MHz`** vs **`4.8065 CM/MHz`** non-RVC (`0` CPI errors), and `fursoy_s1_frontend` glue closed at **`+0.358 ns` (`609.0 MHz`)**.
    - **`S3B-M2` `PMP` + `misa` + `Sstc` + `Zicboz` (`results/s3b-m2a-closeout.json`, `results/s3b-m2b-closeout.json`):** Implemented 16-entry `G=0` pre-decoded hardware PMP (`fursoy_s1_pmp.sv`, `fursoy_s1_pmp_check.sv` with full 7-bit `len_bytes` `1..64B`, `OFF`/`TOR`/`NA4`/`NAPOT`, `L`-lock & TOR predecessor lock, PTW bus-suppressed access fault, hardcoded `l1i_pmp_deny` hack deleted), truthful read-only WARL **`misa = 64'h8000_0000_0014_112D`** (`MXL=2`, `I|M|A|F|D|C|S|U`, `V=0`), **`Sstc`** (`stimecmp` `CSR 0x14D`, `menvcfg.STCE`, `mcounteren.TM`, registered `sstc_stip_q`), and **`Zicboz`** (`cbo.zero`, 64B PMP overlap check, SMP `COH_GETM`/`COH_UPGRADE`, local/remote LR/SC invalidation). Closed **`352/352` official `RISCOF`** (`0` fail) and contract-scale **`10,000`-iter RVWMO SMP litmus (`N=2, 4`)** (`0` forbidden, `0` SWMR violations).
    - **`S3B-M3` Coherent `VirtIO-blk` DMA, 16B UART RX FIFO, Unmodified OpenSBI `v1.5.1` & Linux 6.6.50 `RV64GC` SMP (`results/s3b-m3a-closeout.json`, `results/s3b-m3b-closeout.json`):** Added coherent `VirtIO-blk` MMIO v2 (`rtl/platform/fursoy_s3_virtio_blk.sv`, `0x1000_1000`, PLIC IRQ 2, `48.62 kGE` @ `529.1 MHz`) integrated into `fursoy_s2_coherence_mgr` (Rules 1–4 partial/full RMW + `L1I` invalidation, `689.52 kGE` @ `515.7 MHz`), plus a 16-byte circular RX FIFO on `fursoy_s0_uart.sv` (`2.81 kGE` @ `950.6 MHz`, PLIC IRQ 1). Booted **unmodified upstream OpenSBI `v1.5.1` (`43cace6`, `fw_jump`)** + **mainline Linux 6.6.50 `RV64GC` SMP (`N=2` & `N=4`)** with real 16-entry PMP lockdown, `Sstc` timer, `Zicboz` `clear_page()`, coherent `VirtIO-blk` `ext4` mount/write/`fsync`/umount/remount persistence (independently verified by host `e2fsck -fn` + `debugfs`), interactive UART RX FIFO echo, and oversubscribed `CONFIG_FPU=y` preemption (`0` fatals).
  - **Prior Frozen Baselines Retained:** Slice-1 (`fursoy_s1_core`/`fursoy_s1_soc`), Slice-2 (`fursoy_s2_soc` MESI SMP), and Slice-2.5 (`S2.5-M1..M4`) frozen artifacts remain preserved untouched under [`results/`](results/).

- **Design Stage, Scope & Honesty Boundaries:**
  - **Pre-Layout Synthesis & STA (Not Post-P&R Silicon):** All `45/45 >= 500 MHz` timing and area numbers are canonical pre-layout Nangate 45nm Typical (`1.10V, 25C`) leaf/uncore synthesis + OpenSTA (`sv2v v0.0.13` → `Yosys 0.33` → `OpenSTA 3.1.0`, `2.000 ns` period, `0.05 ns` uncertainty, `0.20 ns` I/O delay, behavioral sync-SRAM Liberty `tCQ = 1.00 ns` / `tSetup = 0.20 ns`, `0` false/multicycle paths, `0` W1216/W441). Full-chip top-level hierarchical P&R, wireload/CTS closure, and foundry SRAM compiler `.lef`/`.lib` integration remain future physical design work.
  - **ISA & Platform Scope (see [`docs/requirements/isa-platform.csv`](docs/requirements/isa-platform.csv)):** `RV64IMAFDC (Zca+Zcd) + Zba + Zbb + Zicsr + Zifencei + Sstc + Zicboz + Sv39 + 16-entry PMP` is verified by `RISCOF` (`352/352`), Sail lockstep, and mainline Linux 6.6.50 `RV64GC` SMP. Vector execution remains an **`RVV 1.0 integer subset (prototype)`** with **`misa.V = 0`** held truthfully per Invariant `I2` until full RVV 1.0 audit. **`Zcb`/`Zcmop`**, **`Zicbom`/`Zicbop`**, **`Zicclsm`** (HW misaligned data access — traps cleanly), **`H` (Hypervisor)**, **`Sv48`/`Sv57`/`Svpbmt`/`Svinval`**, **`Smepmp`**, **`ECC`/`RAS`**, **`IOMMU`**, and **JTAG/Debug (`Sdtrig`)** are explicitly deferred to **Slice-4+**.
  - **SPEC CPU:** Unmeasured (requires FPGA prototyping or SimPoint infrastructure beyond Verilator RTL speed).

---

## Core Microarchitecture & Pipeline (`fursoy_s1_core`)

The core implements a **12-stage decoupled pipeline** (`F0` GenPC → `F1` ITLB/BPU → `F2` L1I/TAGE/IBP/RAS/PMP → `F3` 16b Parcel Align/RVC Expand/Early-JAL → `F4` FetchQ16 → `D0` 2W Decode → `RN` 2W Rename → `DS` 2W Dispatch → `IS` OoO Issue → `RF` RegRead → `EX` Execute → `WB` / `CMT` 2W In-Order Retire) with `M/S/U` privilege modes, `medeleg`/`mideleg`, truthful `misa = 64'h8000_0000_0014_112D`, `menvcfg`/`senvcfg`, `stimecmp` (`Sstc`), `cbo.zero` (`Zicboz`), and 16-entry pre-decoded hardware PMP:

| Subsystem | Verified Slice-3 RTL Parameters | Primary Module(s) |
| :--- | :--- | :--- |
| **ISA, Privilege & PMP** | `RV64IMAFDC (Zca+Zcd) + Zba + Zbb + Zicsr + Zifencei + Sstc + Zicboz` + `RVV 1.0 int prototype (misa.V=0)` · M/S/U · Sv39 (16b ASID, 4 KiB / 2 MiB / 1 GiB) · **16-entry `G=0` pre-decoded PMP** (`OFF`/`TOR`/`NA4`/`NAPOT`, `L`-lock, 7b `len_bytes` `1..64B`, 2 shared 4-bank checkers covering F2/NLP/PTW & LSU0/LSU1/TRT/VMEM) · `stimecmp` (`0x14D`, registered `sstc_stip_q`) | `fursoy_s1_decode.sv`, `fursoy_s1_csr.sv`, `fursoy_s1_pmp.sv`, `fursoy_s1_pmp_check.sv` |
| **Frontend, RVC & BPU** | 2-wide fetch/decode (`IALIGN = 16`, 16-bit parcel aligner, cross-line/cross-page split-fetch, `fursoy_s1_rvc_expand`, `FETCH_QUEUE_DEPTH = 16`) · **Sync-SRAM BPU (13 macros):** 512-entry 2-way BTB + uBTB · **4-table `512×32` sync-SRAM TAGE (`4,096` slots)** + adaptive `use_alt_on_na` · **128-entry sync-SRAM IBP** · pointer-RAS (`16`-entry + `16`-chkpt) | `fursoy_s1_frontend.sv`, `fursoy_s1_rvc_expand.sv`, `fursoy_s1_bpu.sv`, `fursoy_s1_fetch_queue.sv` |
| **ROB, PRFs & Recovery** | **`ROB_DEPTH = 128`** (2W alloc / 2W retire, 4-bit epochs) · **`NUM_CHECKPOINTS = 16`** (1-cycle SRAT/FRAT/VRAT/GHR/RAS rollback) · **`PRF_SIZE = 160`** (`128` FL) · **`FPRF_SIZE = 64`** (`32` FL) | `fursoy_s1_pkg.sv`, `fursoy_s1_rob.sv`, `fursoy_s1_substrate.sv`, `fursoy_s1_rat.sv`, `fursoy_s1_frat.sv` |
| **Issue Queues & Scalar Ports** | **`INT_IQ_DEPTH = 40`** (parallel age-matrix, deterministic 1c `ALU→ALU/BR/AGU` early wakeup → **P0**: ALU0 KS / BRU KS / CSR / I2F; **P1**: ALU1 + 0c empty-FIFO `port1_buffers` / 3-stage `65×65` Booth+Wallace+KS MUL [`817.0 MHz`] / CLZ leading-zero-skip Radix-4 DIV [`512.6 MHz`, `5.37×` avg speedup]) · **`MEM_IQ_DEPTH = 32`** (2W → **P2/AGU0**: all mem; **P3/AGU1**: loads) · **`FPIQ_DEPTH = 16`** (1W → **P4**: pipelined FMA / iterative Parallel Radix-4 FDIV-FSQRT [SP `17c`, DP `31c`] / FCONV) | `fursoy_s1_int_iq.sv`, `fursoy_s1_mem_iq.sv`, `fursoy_s1_fp_iq.sv`, `fursoy_s1_multiplier.sv`, `fursoy_s1_divider.sv`, `fursoy_s1_fma.sv`, `fursoy_s1_fdiv.sv`, `fursoy_s1_port1_buffers.sv` |
| **RVV 1.0 Integer Subset (Prototype)** | **`VLEN = 256`**, **`ELEN = 64`**, **`VLENB = 32`** · **Sync-SRAM `VRF` (2 macros, `64×256b`)** · split `vrat`+`vrat_meta` · **`VIQ_DEPTH = 8`** · pipelined `fursoy_s1_vec_mul` & iterative Radix-4 `fursoy_s1_vec_div` · `misa.V = 0` until full RVV 1.0 audit (no vector FP `OPFVV`/`OPFVF`, no whole-reg `vl<nr>r`/`vs<nr>r`) | `fursoy_s1_vrat.sv`, `fursoy_s1_vrat_meta.sv`, `fursoy_s1_vrf.sv`, `fursoy_s1_vec_iq.sv`, `fursoy_s1_vec_mul.sv`, `fursoy_s1_vec_div.sv` |
| **LSU, Disambiguation & `Zicboz`** | **`LQ_DEPTH = 16`**, **`SQ_DEPTH = 16`** (split `lq_payload`/`sq_payload`/`sq_ctrl`/`lsu_disambig`/`slf_cam`/`slf_lane` `>= 500 MHz`), speculative `S0`/`S1` snoop replay, `cbo.zero` ROB-head drain (`COH_GETM`/`COH_UPGRADE`, 64B zeroing, local+remote LR/SC invalidation), atomic MMIO-vs-IRQ interlock | `fursoy_s1_lsu.sv`, `fursoy_s1_lsu_queues.sv`, `fursoy_s1_sq_ctrl.sv`, `fursoy_s1_trt.sv` |

---

## Memory Hierarchy & Multicore SMP Architecture (`fursoy_s2_soc`)

```text
  +----------------------+         +----------------------+
  |  fursoy_s1_core #0   |   ...   | fursoy_s1_core #N-1  |  N = 2 (default) or 4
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

- **Sv39 MMU (`fursoy_s1_itlb`, `fursoy_s1_dtlb`, `fursoy_s1_ptw`):** Dual-port DTLB and ITLB (`64`-entry 4-way Tree-PLRU + `8`-entry 2 MiB / 1 GiB superpage CAM, `16`-bit ASIDs, `32`-entry `TRT`). PTW checks 8-byte PMP & DRAM PMA before issuing bus traffic (suppressing illegal bus reads and raising exact Access Fault `cause 1/5/7`), probes local dirty L1D in 1 cycle, and routes misses coherently via `COH_GETS_NC`.
- **L1I (`fursoy_s1_l1i`, 10 Sync-SRAM Macros):** `16 KiB`, 4-way VIPT (`64` sets × `64 B`), 128-bit 2-bank RVC-ready fetch, PMP-checked page-bounded next-line prefetcher, `2` I-MSHRs with stale-response discard across `FENCE.I`, coherent `COH_GETS_NC` L2 refill + `l1i_inval` on `PutM`/`GETM`/DMA writes.
- **L1D (`fursoy_s1_l1d`, 10 Sync-SRAM Macros):** `16 KiB`, 4-way VIPT (`64` sets × `64 B`), realistic 1RW/1R1W sync-SRAM `M1→M2` pipeline, 16-entry coherence-safe stride prefetcher (automatically gated when any sub-4 KiB PMP rule is active), `4` MSHRs (`COH_GETS`/`COH_GETM`/`COH_UPGRADE`), `2` WBBs (`PutM`), 2-stage snoop pipeline (`S0`/`S1`) with `M2` snoop-collision guard, and `cbo.zero` 64B zeroing.
- **Shared Inclusive L2 & Coherent DMA Hub (`fursoy_s2_l2`, `fursoy_s2_coherence_mgr`, 19 Sync-SRAM Macros):** **`256 KiB` 8-way inclusive L2** (`512` sets × `8` ways × `64 B`, 16× `512×256` data + 2× `512×164` tag + 1× `512×80` dir/meta 1R1W sync SRAMs) behind `8` `DIR_MSHR`s and 4 deadlock-free virtual channels (`VC0_RD`, `VC0_WR`, `VC1`, `VC2`). Arbitrates a serialized **coherent DMA port** (`SRC_DMA_RD`/`SRC_DMA_WR`) obeying all 4 coherence rules: L2-miss partial-`wstrb` DRAM RMW, L2-hit `DIR_M`/`DIR_E` partial-`wstrb` `SNOOP_GETM` merge, mandatory `l1i_inval` on all valid DMA writes, and out-of-DRAM error rejection with zero cache/directory mutation.
- **Server Platform & Unmodified Upstream OpenSBI `v1.5.1`:** 4-slave `fursoy_s2_mmio_xbar`, parameterized `fursoy_s2_clint`, `2*N`-context binary-tree `fursoy_s2_plic` (`31` sources), `fursoy_s0_uart` (16550A TX + **16-byte circular RX FIFO**, PLIC IRQ 1), and coherent `fursoy_s3_virtio_blk` (VirtIO 1.1+ MMIO v2, PLIC IRQ 2). Boots pinned unmodified upstream **OpenSBI `v1.5.1`** (`43cace6`, `PLATFORM=generic`, `fw_jump`) with dynamic FDT discovery and real 16-entry hardware PMP lockdown.

---

## Verified Silicon & Software Proof (Frozen Slice-3 Canonical RTL `f4e1ff8f...`)

### 1. Unmodified Upstream OpenSBI `v1.5.1` + Mainline Linux 6.6.50 `RV64GC` SMP + `ext4` + UART RX

> **Kernel & Firmware Provenance (`S3B-M3b`, [`results/s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json)):** Unmodified upstream **OpenSBI `v1.5.1`** (`43cace6c3671e5172d0df0a8963e552bb04b7b20`, `fw_jump.bin`, SBI v2.0) auto-detects `rv64imafdc`, `sstc`, `zicntr`, `zihpm`, `zicboz`, and `16` PMP regions (`2 bits` granularity, `54` addr bits), locks 6 real PMP regions (`Domain0 Region00..05`), and hands off to mainline **Linux 6.6.50** ([`software/linux/fursoy_s3b_defconfig`](software/linux/fursoy_s3b_defconfig): `CONFIG_RISCV_ISA_C=y`, `CONFIG_FPU=y`, `CONFIG_RISCV_ISA_ZBB=y`, `CONFIG_RISCV_ISA_ZICBOZ=y`, `CONFIG_SMP=y`, `CONFIG_VIRTIO_MMIO=y`, `CONFIG_VIRTIO_BLK=y`, `CONFIG_EXT4_FS=y`, `CONFIG_SERIAL_8250=y`; `EF_RISCV_RVC` verified set on both `vmlinux` and static `s3b_verify`).

| Configuration | Artifact | Cycles | Retired Insts | Aggregate IPC | Verified OS, I/O & Persistence Scope |
| :--- | :--- | ---: | ---: | ---: | :--- |
| **`S3B-M3b` · `N=2` `RV64GC` SMP + `ext4` + RX** | [`results/s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json) | 44,479,433 | 45,396,700 | **1.0206** | Unmodified OpenSBI `v1.5.1` + 16-entry PMP; Linux 6.6.50 `RV64GC` (`2 CPUs`, `sstc` timer `239`/`240`, `Zicboz` `64 KiB` S-mode `clear_page` + U-mode `senvcfg.CBZE=0` `SIGILL` gating); `VirtIO-blk` `ext4` mount/seed/8 KiB write+`fsync`/umount/remount PASS (`1,056` rd / `2,048` wr beats, `18` flushes, `55` IRQ 2, host `e2fsck -fn` `rc=0` + `debugfs` `FNV-1a = 0x1f2a5e0b71519925`); UART RX `18/18B` (`2,249` FIFO-full backpressure cyc, `55` IRQ 1); FPU preemption (`4` thr, `24` mig, `1,536` regs, `5` `frm`); `0` fatals |
| **`S3B-M3b` · `N=4` `RV64GC` SMP + `ext4` + RX** | [`results/s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json) | 53,298,937 | 74,881,103 | **1.4049** | Unmodified OpenSBI `v1.5.1` + 16-entry PMP; Linux 6.6.50 `RV64GC` (`4 CPUs`, `sstc` timer `246`/`185`/`124`/`200`, `Zicboz` check); `VirtIO-blk` `ext4` mount/write/umount/remount PASS (`1,056` rd / `2,048` wr beats, `18` flushes, `56` IRQ 2, host `e2fsck -fn` `rc=0` + `debugfs` `FNV-1a = 0x1f2a5e0b71519925`); UART RX `18/18B` (`2,319` FIFO-full backpressure cyc, `79` IRQ 1); FPU preemption (`8` thr, `48` mig, `3,072` regs, `5` `frm`); `0` fatals |
| **`S3A-M3b` · `N=2` / `N=4` Sync-SRAM (`RV64IMAFD`)** | [`results/s3a-m3-closeout.json`](results/s3a-m3-closeout.json) | 45,838,351 / 53,279,956 | 48,236,241 / 74,452,253 | **1.0523 / 1.3974** | Frozen Slice-3A `CONFIG_SMP=y` + `CONFIG_FPU=y` baseline on sync-SRAM RTL `fb586165...`, `10/10` markers, `0` fatals |
| **`S1-M9` · Single-Core Baseline (`RV64IMA`)** | [`results/s1-m9-closeout.json`](results/s1-m9-closeout.json) | 90,304,592 | 76,281,757 | **0.8447** | Frozen Slice-1 Gate G5 (`SMP_COHERENCE_EN=0`), 20 BusyBox tests + `mem_stress`, **0 CPI conservation errors** |

### 2. Official Compliance (`RISCOF 352/352`), Lockstep Fuzzing, `10k` RVWMO Litmus & Coherent DMA Stress

| Verification Suite | Artifact / Runner | Result | Key Metrics |
| :--- | :--- | :---: | :--- |
| **Official `RISCOF` (`1.25.3`, `riscv-arch-test`)** | [`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | **PASS** | **`352 / 352` (100%, 0 fail)** against `sail-riscv v0.16`: `245` base (`I`/`M`/`A`/`F`/`D`/`B[Zba+Zbb]`/`Zifencei`/`hints`/`privilege`/`vm_sv39`) + `33 C (Zca)` + `4 Zcd` + `2 misalign1-c*` + `63 pmp` (all 16-entry `G=0`) + `4 vm_pmp/sv39` + `1 CMO/cbo.zero-01.S` |
| **20-Seed RVC Sail Lockstep Fuzzer** | [`results/s3b-m1-closeout.json`](results/s3b-m1-closeout.json) | **PASS** | **`247,465` retired insts** (`20/20` seeds, `129,237` RVC = `52.22%`, `183,814` GPR, `24,444` FPR, `700` traps) — **`0` mismatches** (re-verified in `S3B-M2a`/`M2b`) |
| **Exhaustive RVC Expander & Directed Sail Co-Sim** | [`results/s3b-m1-closeout.json`](results/s3b-m1-closeout.json), [`s3b-m2a-closeout.json`](results/s3b-m2a-closeout.json), [`s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | **PASS** | `65,536/65,536` 16-bit encodings exact; RVC+base `12/12` (`3,320` steps), PMP `3/3` (`1,352` steps, `42` traps), `Sstc`+`Zicboz` `3/3` (`1,012` steps, `32` traps, delegated Sstc IRQ) — **`0` mismatches** |
| **Contract-Scale `10,000`-Iter RVWMO Litmus** | [`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json) | **PASS** | All 8 RVWMO patterns + `MP_CTRL` × **`10,000` iters/test** on `N=2` (`30,819,368` cyc, `IPC = 1.6117`) & `N=4` (`36,407,928` cyc, `IPC = 1.9095`) — **`0` forbidden**, **`100%` `S2SwmrScoreboard` checks**, **`0` violations** |
| **Coherent `VirtIO-blk` DMA-vs-CPU SMP Torture** | [`results/s3b-m3a-closeout.json`](results/s3b-m3a-closeout.json), [`s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json) | **PASS** | `T1..T6` (partial-line `DIR_M` RMW, stale L1D/LR-SC DMA-in, DMA code-page `L1I` inval, out-of-DRAM rejection) on `N=2` (`104,799` cyc) & `N=4` (`123,525` cyc) — `disk_t2_ok = 1`, `40` IRQs, **`0` SWMR/meta/inclusion/data violations** |
| **MMIO-vs-MSIP IRQ Stress, UART RX & `S1-M9` Phase C** | [`results/s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json) | **PASS** | `s2_mmio_irq_stress` (`88,866` cyc, `1,036` IPIs, `128/128` PLIC, `0` SWMR violations); UART RX unit TB (`7/7` suites, `0` mismatches) + legacy `24` TX scenarios; `S1-M9` Phase C (`6/6` props, `25,500` ops, `0` mismatches); `S1`/`S2` lint `0W/0E` |

### 3. Standard Industry Benchmarks & `RV64GC` Code-Size / IPC A/B

All benchmarks ran unmodified upstream C sources compiled with `riscv64-linux-gnu-gcc 13.3.0` on cycle-accurate Verilator RTL (`500 MHz` reference clock, **`0` CPI conservation errors**):

| Benchmark Suite | Artifact | Scope & Configuration | Verified Result | IPC | Notes & Disclosures |
| :--- | :--- | :--- | :--- | ---: | :--- |
| **Embench-IoT v2.0 (`19/19`)** | [`results/s3a-m3-closeout.json`](results/s3a-m3-closeout.json) | `19/19` PASS (`0` exclusions, `0` CPI errs), `2c` ideal vs `50c` DRAM | Geomean **`1.5447`** (`2c`) / **`1.4538`** (`50c`, `-5.88%`) | **`1.5447`** (`2c`) · **`1.4538`** (`50c`) | `+23.17%` vs `S3A-M3a` (`1.2541`); `xgboost` `0.9101` (`50c`: `0.8486`), `tarfind` `1.6118` (`50c`: `1.6118`). |
| **EEMBC CoreMark S1 & SMP** | [`results/s3a-m3-closeout.json`](results/s3a-m3-closeout.json) | `10` iters (`-O3 -funroll-loops`, all 5 CRCs exact); matched `MEM_MALLOC` SMP `N=1, 2, 4` | S1: **`4.8061 CM/MHz`** (`2c`) / **`4.7990`** (`50c`, `-0.15%`); SMP `N=4`: **`19.5101 CM/MHz`** (**`4.0595×`**) | `1.4526` (`S1`) | Matched `MEM_MALLOC` scaling `N=1 (4.8060) → N=2 (9.8250, 2.044×) → N=4 (19.5101, 4.0595×)`. |
| **`RV64GC` (RVC) Code-Size & Execution A/B** | [`results/s3b-m1-closeout.json`](results/s3b-m1-closeout.json) (rolled up in [`s3b-m3b-closeout.json`](results/s3b-m3b-closeout.json)) | `rv64imafd_zba_zbb` vs `rv64imafdc_zba_zbb` across `19/19` Embench + CoreMark | Embench `.text`: **`-22.79%`** agg (`244,592B → 188,846B`, **`-23.90%`** geomean); Combined: **`-21.92%`**; CoreMark: **`4.8065`** non-RVC vs **`4.5671 CM/MHz`** RVC | `1.4527` vs `1.3803` | `5/5` RVC Embench kernels PASS (`aha-mont64` `1.3227`, `crc32` `1.5987`, `edn` `1.6832`, `tarfind` `1.5110`, `xgboost` `0.8883`, `0` CPI errs). Core microarchitecture unchanged through `S3B-M3b`. |
| **McCalpin FP64 STREAM** | [`results/s3a-m3-closeout.json`](results/s3a-m3-closeout.json) | `STREAM_ARRAY_SIZE=65536` (`1.5 MiB = 6× L2`), `Solution Validates` (`N=1, 2, 4`), `2c` & `50c` DRAM | **`2c` Triad:** `2,386.7 → 3,683.5 → 8,548.2 MB/s` (`Copy`: `1,963.6 → 3,771.9 → 7,133.2`)<br>**`50c` Triad:** `975.1 → 1,598.4 → 1,839.6 MB/s` (`Copy`: `537.2 → 1,051.7 → 1,294.5`) | — | Both `2c` ideal DRAM and `50c` DRAM latency (`zero_rtl_hacks = True`) validate `< 1e-13`; `50c` models fixed-latency DRAM stall without full DDR4/DDR5 bank/refresh scheduling. |
| **Dhrystone 2.1** | [`results/s25-benchmarks.json`](results/s25-benchmarks.json) | Strict separate-TU (`-O2 -fno-inline-functions`), `2,000` runs (`S2.5` baseline) | **`1.7127 DMIPS/MHz`** (`856.36 DMIPS @ 500 MHz`) | `1.4836` | Historical Slice-2.5 baseline (`0` CPI conservation errors). |
| **SPEC CPU** | — | — | **Unmeasured** | — | Deferred beyond RTL simulation speed. |

### 4. Canonical Pre-Layout `500 MHz` Nangate 45nm OpenSTA & Sync-SRAM Area Closure (`45 / 45` PASS)

Synthesized via `sv2v v0.0.13` → `Yosys 0.33` (combinational ABC only) → `OpenSTA 3.1.0` on **NangateOpenCellLibrary 45nm Typical (1.10V, 25C)** (`NAND2_X1 = 0.798 um²`) + synchronous SRAM Liberty ([`tools/synth/lib/fursoy_s3_sram_sync.lib`](tools/synth/lib/fursoy_s3_sram_sync.lib), `tCQ = 1.00 ns`, `tSetup = 0.20 ns`, `tHold = 0.05 ns`) at **`500 MHz` (`2.000 ns`)**, `0.05 ns` clock uncertainty, `0.20 ns` I/O delay, **`0` `set_false_path` / `set_multicycle_path`**, **`0` Warning 1216 / `0` Warning 441**, **`0` unexpected blackboxes**, **`0` `$mul`/`$div`/`$mod`/`$memwr` cells**:

- **Total SoC Timing Closure:** **`45 / 45` blocks meet `>= 500 MHz`** (`38 / 38` core leaf blocks + `fursoy_s1_frontend` glue `@ 607.5 MHz` + `7 / 7` platform/uncore blocks).
- **Single-Core Area Rollup ([`results/s3b-m2b-closeout.json`](results/s3b-m2b-closeout.json), unchanged through `S3B-M3b`):**
  - **38-leaf comparable:** **`3,491.99 kGE` logic** (`<= 3,550 kGE` stretch) + **`295.74 kGE` SRAM** = **`3,787.73 kGE` incl. SRAM** (`<= 3,850 kGE` hard; down `-29.5%` from Slice-2.5's `5,373.87 kGE` flop-array core).
  - **Frontend-glue-inclusive (`+56.87 kGE`):** **`3,548.86 kGE` logic** (`<= 3,550 kGE` stretch) / **`3,844.60 kGE` incl. SRAM** (`<= 3,850 kGE` hard).
- **Key Slice-3 Uncore, Platform & Core Leaf Closure Summary:**

| Block | Scope / Artifact | SRAM Macros | Logic Area (kGE) | Total Area incl. SRAM (kGE) | WNS @ 500 MHz | Est. `Fmax` |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| **`fursoy_s2_coherence_mgr`** *(incl. `fursoy_s2_l2`)* | `S3B-M3a` (`results/s3b-m3a-closeout.json`) | 19 | **689.52** *(`<= 950`)* | 1,442.65 | **+0.061 ns** | **515.7 MHz** |
| **`fursoy_s2_l2`** *(standalone 256 KiB 8-way L2)* | `S3A-M2c` (`results/s3a-m2c-closeout.json`) | 19 | 132.53 | 885.67 | **+0.174 ns** | **547.6 MHz** |
| **`fursoy_s3_virtio_blk`** *(VirtIO-blk MMIO v2)* | `S3B-M3a` (`results/s3b-m3a-closeout.json`) | 0 | **48.62** | 48.62 | **+0.110 ns** | **529.1 MHz** |
| **`fursoy_s2_plic`** *(8-ctx binary tree)* | `S3B-M3a` (`results/s3b-m3a-closeout.json`) | 0 | 23.36 | 23.36 | **+0.517 ns** | **674.3 MHz** |
| **`fursoy_s2_mmio_xbar`** *(4-slave xbar)* | `S3B-M3a` (`results/s3b-m3a-closeout.json`) | 0 | 4.78 | 4.78 | **+0.660 ns** | **746.3 MHz** |
| **`fursoy_s2_clint`** *(4-hart timer/MSIP)* | `S2.5`/`S3` (`results/s25-core-sta.json`) | 0 | 5.77 | 5.77 | **+0.357 ns** | **608.6 MHz** |
| **`fursoy_s0_uart`** *(16550A + 16B RX FIFO)* | `S3B-M3b` (`results/s3b-m3b-closeout.json`) | 0 | **2.81** | 2.81 | **+0.948 ns** | **950.6 MHz** |
| **`fursoy_s1_bpu`** *(4×512×32 TAGE + 128 IBP)* | `S3B-M1` (`results/s3b-m1-closeout.json`) | 13 | 266.87 | — | **+0.023 ns** | **505.8 MHz** |
| **`fursoy_s1_l1i`** *(16 KiB RVC + PMP scan)* | `S3B-M2a` (`results/s3b-m2a-closeout.json`) | 10 | 62.67 | 131.34 | **+0.068 ns** | **517.6 MHz** |
| **`fursoy_s1_l1d`** *(16 KiB M1→M2 + stride PF + `cbo.zero`)* | `S3B-M2b` (`results/s3b-m2b-closeout.json`) | 10 | 231.40 | 300.07 | **+0.029 ns** | **507.4 MHz** |
| **`fursoy_s1_lsu_queues`** *(split LQ/SQ + PMP)* | `S3B-M2b` (`results/s3b-m2b-closeout.json`) | 0 | 224.47 | 224.47 | **+0.017 ns** | **504.3 MHz** |
| **`fursoy_s1_csr`** *(16-entry PMP + `Sstc` + `misa`)* | `S3B-M2b` (`results/s3b-m2b-closeout.json`) | 0 | 45.19 | 45.19 | **+0.034 ns** | **508.6 MHz** |
| **`fursoy_s1_frontend`** *(glue, 7 child BBs)* | `S3B-M2b` (`results/s3b-m2b-closeout.json`) | 0 | 56.87 | 56.87 | **+0.354 ns** | **607.5 MHz** |

---

## Reproducibility & Open-Source EDA Toolchain

### Verified Environment (Ubuntu 24.04 Linux / WSL2)

- **Simulation & Compilers:** `Verilator 5.020`, `g++`, `Python 3`, `device-tree-compiler`, `e2fsprogs` (`mkfs.ext4`, `e2fsck`, `debugfs`), `RISC-V GCC 13.2.0 / 13.3.0` (`gcc-riscv64-unknown-elf`, `gcc-riscv64-linux-gnu`)
- **Golden Model & Compliance:** `sail-riscv 0.16` (`tools/sail/bin/bin/sail_riscv_sim`), `RISCOF 1.25.3` + `riscv-arch-test`
- **Synthesis & STA:** `sv2v v0.0.13`, `Yosys 0.33`, `OpenSTA 3.1.0`, Nangate 45nm Typical `.lib` + [`tools/synth/lib/fursoy_s3_sram_sync.lib`](tools/synth/lib/fursoy_s3_sram_sync.lib)

```bash
sudo apt-get update && sudo apt-get install -y \
  verilator g++ python3 device-tree-compiler e2fsprogs \
  gcc-riscv64-unknown-elf gcc-riscv64-linux-gnu
```

### Clean-Clone Verification Commands

```bash
# 1. Production RTL lint & Sail-RISC-V v0.16 directed co-simulation (Base, RVC, PMP, Sstc/Zicboz)
python3 tools/run_s1_lint.py
python3 tools/run_s3b_m1_rvc_cosim.py
python3 tools/run_s3b_m2a_pmp_cosim.py
python3 tools/run_s3b_m2b_sstc_zicboz_cosim.py

# 2. Official RISCOF (352/352), 20-Seed RVC Sail Fuzzer (247k insts) & 10k-Iter RVWMO SMP Litmus
python3 tools/run_s3b_m2b_riscof.py
python3 tools/run_s3b_m1_sail_fuzz.py
python3 tools/run_s25_litmus_10k.py

# 3. Coherent VirtIO-blk DMA Torture (N=2, 4), UART RX FIFO Unit + 500 MHz STA, & MMIO/IRQ Stress
python3 tools/run_s3b_m3a_dma_test.py
python3 tools/run_s3b_m3b_uart.py
python3 tools/run_s2_mmio_irq_stress.py

# 4. Unmodified OpenSBI v1.5.1 + Mainline Linux 6.6.50 RV64GC SMP + VirtIO-blk ext4 + UART RX (N=2, 4)
python3 tools/run_s3b_m3b_linux.py --num-harts 2,4

# 5. Physical 500 MHz Nangate45 OpenSTA (Core, PMP/Sstc/Zicboz, Uncore/Coherent DMA, UART RX)
python3 tools/run_s3a_m3_sta.py
python3 tools/run_s3b_m2b_sta.py
python3 tools/run_s3b_m3a_sta.py
python3 tools/run_s3b_m3b_uart.py
```

---

## Repository & RTL Module Hierarchy

| Directory | Key Modules & Artifacts |
| :--- | :--- |
| [`rtl/core/`](rtl/core/) | `fursoy_s1_core.sv` (`fursoy_s1_pkg.sv`, `fursoy_s3_sram_macros.sv`, `frontend`, `rvc_expand`, `bpu`, `fetch_queue`, `decode`, `pmp`, `pmp_check`, `csr`, `hpm`, `substrate`, `rat`/`frat`/`vrat`/`vrat_meta`, `rob`, `prf`/`fprf`/`vrf`, `int_iq`/`mem_iq`/`fp_iq`/`vec_iq`, `ks_adder`, `alu`/`branch_unit`/`multiplier`/`divider`/`fma`/`fdiv`/`fconv`/`vec_mul`/`vec_div`, `port1_buffers`, `agu`/`lsu`/`lsu_queues`/`lq_payload`/`sq_payload`/`sq_ctrl`/`lsu_disambig`/`slf_cam`/`slf_lane`/`trt`, `itlb`/`dtlb`/`ptw`, `l1i`/`l1d`) + Slice-0 reference modules |
| [`rtl/platform/`](rtl/platform/) | **Slice-3 SMP SoC:** `fursoy_s2_soc.sv`, `fursoy_s2_coherence_mgr.sv`, `fursoy_s2_l2.sv`, `fursoy_s3_virtio_blk.sv`, `fursoy_s2_mmio_xbar.sv`, `fursoy_s2_clint.sv`, `fursoy_s2_plic.sv`, `fursoy_s0_uart.sv` (16B RX FIFO) · **Slice-1/0:** `fursoy_s1_soc.sv`, `fursoy_s0_clint.sv`, `fursoy_s0_plic.sv` |
| [`software/`](software/) | Linux 6.6.50 defconfigs (`fursoy_s3b_defconfig`, `fursoy_s2_defconfig`, `fursoy_s0_defconfig`), initramfs tests (`init_s3b.sh`, `s3b_verify.c`, `s2_smp_test.c`), legacy SBI (`fursoy_s1_sbi_*`, `fursoy_s2_sbi_*`), and bare-metal benchmarks / SMP / litmus / coherent DMA / IRQ-stress suites |
| [`verification/`](verification/) | Verilator C++ testbenches (`s2_swmr_scoreboard.h`, `s3b_m3b_linux_tb.cpp`, `s3b_m3b_uart_rx_tb.cpp`, `s3b_m3a_*_tb.cpp`, `s3b_m2a_*_tb.cpp`, `s3b_m1_*_tb.cpp`, `s3a_*_tb.cpp`, `s2_*_tb.cpp`, `s1_*_tb.cpp`) |
| [`tools/`](tools/) | Python runners (`run_s3b_m3b_linux.py`, `run_s3b_m3b_uart.py`, `run_s3b_m3b_closeout.py`, `gen_s3b_dts.py`, `run_s3b_m3a_*.py`, `run_s3b_m2b_*.py`, `run_s3b_m2a_*.py`, `run_s3b_m1_*.py`, `run_s3a_*.py`, `run_s25_*.py`, `run_s2_*.py`, `run_s1_*.py`) + sync-SRAM Liberty (`tools/synth/lib/fursoy_s3_sram_sync.lib`) |
| [`docs/`](docs/) | Frozen contracts ([`docs/architecture/slice3-v1.md`](docs/architecture/slice3-v1.md), [`slice3-sizing-memo.md`](docs/architecture/slice3-sizing-memo.md), [`pmp-v1.md`](docs/architecture/pmp-v1.md), [`slice2-smp-v1.md`](docs/architecture/slice2-smp-v1.md), `slice1-*.md`) & compliance matrix ([`docs/requirements/isa-platform.csv`](docs/requirements/isa-platform.csv)) |
| [`results/`](results/) | Frozen JSON evidence (`s3b-m3b-closeout.json`, `s3b-m3a-closeout.json`, `s3b-m2b-closeout.json`, `s3b-m2a-closeout.json`, `s3b-m1-closeout.json`, `s3a-m3-closeout.json`, `s3a-m3-hpm-baseline.json`, `s3a-m2c-closeout.json`, `s25-*.json`, `s2-*.json`, `s1-*.json`) |

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
