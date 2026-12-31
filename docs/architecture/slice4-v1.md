# Fursoy CPU — Slice-4 Architecture Specification (`v4.0`)

**Status:** `v1.0-FROZEN`  
**Anchor Baseline:** `fursoy-cpu` @ `414f3bb` (`v3.5-fpga`, Slice-3.5 closed; VU47P `N=1 @ 25 MHz`, `u_core = 442,094` post-route LUTs, `3,549 kGE` 45nm logic, CoreMark `4.6495` non-RVC / `4.4336` RVC / `2.7559` Alpine Linux `-O2` `CM/MHz`; pre-PMP `S3B-M1` `4.8065` non-RVC)  
**Phase Theme:** Single-Core Performance, Core LUT/Fmax Optimization & Scalar RVA22/23 Hardening (2-Wide Core, `N=1..4` Local Sim, `N=1/2` AWS F2 VU47P)

---

## 1. Strategic Scope Lock & Out-of-Scope Boundary

Slice-4 transforms the verified `v3.5-fpga` 2-wide RV64GC core into a compact, higher-frequency, RVA22/23-hardened scalar server core without regressing local Verilator iteration speed.

### 1.1 In-Scope (`S4-M0` through `S4-M5`)
- **`S4-M0`:** Extended HPM event instrumentation (zero functional CPU pipeline changes), `bench_libc.c` 64B cache-line `malloc()` alignment fix (`N=1->4` CoreMark scaling `<= 4.00x`), calibrated local Yosys LUT6 proxy, and quantitative bare-metal + Linux/`-O2` attribution report closing the data-gated `Zicclsm`, `32 KiB` L1I, and `S4-M2` stretch-target decisions.
- **`S4-M1`:** Core LUT reduction (`<= 275k` LUTs) and `clk_cpu` Fmax architectural fixes (`RVV_EN=0` full pruning, `u_rob` cold-payload offload, `u_fetch_queue` 5b checkpoint-ID + `fault_addr`/`pred_target` aliasing + `+ actual_pops` removal, `u_fconv` FIFO/shift trim, `u_freelist` cleanup, **mandatory `u_prf` FPGA LVT + 4-bank LUTRAM/RAMB18 refactor**, FPGA `CARRY8` on `fursoy_s1_ks_adder`, and `clk_cpu` Path #1 cut via `snoop_match_q` + `retire_replay_q` before `core_flush_valid`). Full `u_lsu` architectural refactor is **explicitly out-of-scope** for Slice-4.
- **`S4-M2`:** Single-core IPC uplift and RVC `-4.98%` penalty elimination (`RVC >= 99.0%` of non-RVC on CoreMark and Embench-19 geomean; non-RVC CoreMark floor `>= 4.95 CM/MHz`).
- **`S4-M3`:** Mandatory 8 scalar RVA22/23 ISA extensions (**`Zbs`, `Zicond`, `Zcb`, `Zihintpause`, `Zicbom`, `Zicbop`, `Svpbmt`, `Svinval`**) plus data-gated **`Zicclsm`** (strictly conditional on `S4-M0` Linux misaligned-trap cycle share `>= 0.2%`).
- **`S4-M4`:** Parameterized FPGA **`DRAM_SIZE = 2 GiB`** (`0x8000_0000..0xFFFF_FFFF` mapped to `sh_ddr 0x0..0x7FFF_FFFF`), keeping local Verilator sim default at `256 MiB` (`0%` sim overhead) and leaving `FURSOY_BAR4_BLK_BASE = 0x1_0000_0000` untouched.
- **`S4-M5`:** Optional single-run AWS F2 VU47P P&R, AFI generation, and `f2.6xlarge` real-silicon validation governed by the deterministic post-`SynthCL` priority rule (§3.6).

### 1.2 Explicitly Out-of-Scope (Deferred to `Slice-5` / `v5.0`)
The following items are **strictly excluded** from Slice-4 to protect area, timing closure, verification rigor, and local Verilator simulation speed:
- `4-wide` core widening (`ROB256`/`PRF256`) and `8-core` SMP scale-out
- Full `RVV 1.0` (`V`, `Zvfhmin`, `Zvbb`) — gated off cleanly via `RVV_EN = 0` (`misa.V = 0`)
- Hypervisor (`H`, `Sha`, `Ssstateen`, 2-stage MMU)
- `AIA` (`IMSIC`/`APLIC`), `IOMMU`, `PCIe` root complex
- `Sv48`/`Sv57`, Control-Flow Integrity (`Zicfilp`/`Zicfiss`), JTAG/Debug (`Sdtrig`)
- Post-layout ASIC PnR (OpenROAD)
- `VirtIO-net` MMIO networking
- Full `u_lsu` architectural refactor and `32 KiB` L1D expansion (strictly deferred; `32 KiB` L1I 8-way is also deferred unless `S4-M0` proves `> 10%` Linux CPI lost to L1I misses AND LUT/500 MHz gates hold)

---

## 2. Binding Architectural Invariants & Sim-Speed Guardrails

1. **Dual-Target Physical Fidelity (`500 MHz` 45nm OpenSTA + VU47P FPGA):** Every modified/added core and SoC block must close `>= 500 MHz` (`2.000 ns`, `0.05 ns` uncertainty, `0.20 ns` I/O, `tCQ=1.000 ns`, `tSetup=0.200 ns`, `0` false/multicycle paths, `0` W1216/W441, `0` `$div`/`$mod`) on canonical Nangate45 OpenSTA across all `45/45` blocks. FPGA-only optimizations (`CARRY8` in `fursoy_s1_ks_adder`, LVT LUTRAM/RAMB18 in `u_prf`) must be cleanly parameterized/guarded (`FPGA_SYNTH` / target parameter) with bit-identical architectural behavior verified against the ASIC/simulation implementation.
2. **Zero-Gaming Verification & Evidence Separation:** Simulation, Sail `0.16` reference model, RISCOF, Nangate45 OpenSTA, Yosys LUT6 proxy, and Vivado VU47P post-route evidence are distinct tiers and must never be conflated. Frozen historical `results/` artifacts must never be modified.
3. **Hard Local Verilator Sim-Speed Guardrail:**
   - Core remains `2-wide`, `N=1..4` in local simulation with default `RVV_EN = 0` and `DRAM_SIZE = 256 MiB`.
   - **Paired A/B CoreMark S1 (10-iter) wall-time budget:** `<= 1.05x` of the `S4-M0` baseline (**hard fail `> 1.07x`**).
   - `run_s1_lint.py` `<= 5 s` (`0W/0E`); `run_s1_sail_cosim.py` `<= 100 s`; `N=2` Linux boot `<= 5.5 h`.
4. **Canonical RTL Manifest & Single-SHA Provenance:** Every milestone closeout JSON must report a single unified `rtl_sha256` across lint, unit/directed tests, Sail/RISCOF, benchmarks, and STA.

---

## 3. Binding Milestone Specifications & Hard Exit Gates

### 3.1 `S4-M0` — Profiling, HPM Instrumentation, `64B` Malloc Fix & Yosys LUT6 Proxy (`$0.00`)
- **Scope:**
  - Zero functional CPU pipeline modifications.
  - Extend `rtl/core/fursoy_s1_hpm.sv` (and minimal read-only event taps in `fursoy_s1_frontend.sv` / `fursoy_s1_core.sv`) with missing observability events (`0x4B..0x51`: RVC F3 parcel-hold cycles, RVC cross-line `split_hold_q` solo-issue cycles, F3 phantom-BPU redirect cycles, L1I IMSHR-active miss cycles, misaligned load trap count `cause=4`, misaligned store/AMO trap count `cause=6`, and total synchronous traps).
  - Fix `software/benchmarks/common/bench_libc.c` `malloc()` alignment from `16B` to `64B` (cache-line aligned) and re-measure matched `MEM_MALLOC` CoreMark `N=1, 2, 4` on `fursoy_s2_soc` to confirm honest `<= 4.00x` SMP scaling and capture paired baseline wall times.
  - Implement and calibrate `tools/run_s4_lut_proxy.py` (local Yosys `synth_xilinx -family xcup` per-module LUT6 proxy calibrated against real Vivado VU47P `S35-M3v2`/`S35-M3v4` LUT counts).
  - Execute bounded HPM attribution profiles across: (a) bare-metal CoreMark non-RVC vs RVC A/B, (b) `19/19` Embench-IoT non-RVC vs RVC, and (c) fast Linux/`-O2` CoreMark + misaligned-trap & L1I-miss attribution (NO native `gcc` compilation inside Verilator).
- **Hard Exit Gates:**
  - `run_s1_lint.py` PASS (`0W/0E`), `run_s1_sail_cosim.py` PASS (`0` mismatches), `fursoy_s1_hpm` `>= 500 MHz` Nangate45 OpenSTA, `0` CPI conservation errors.
  - `64B`-aligned `N=1->4` SMP CoreMark scaling `<= 4.00x` with exact paired wall times recorded.
  - Calibrated Yosys LUT6 proxy table vs VU47P recorded in `results/s4-m0-closeout.json`.
  - Data-driven resolution recorded for: (1) `Zicclsm` (`>= 0.2%` Linux misaligned-trap cycles), (2) `32 KiB` L1I (`> 10%` Linux CPI lost to L1I misses), and (3) calibrated `S4-M2` Embench/CoreMark stretch targets.

### 3.2 `S4-M1` — Core LUT Reduction & `clk_cpu` Fmax Architecture (`$0.00`)
- **Required Architectural Changes:**
  1. **`RVV_EN = 0` Full Pruning (§4.2 Guard B):** Parameterize `fursoy_s1_core` with `parameter bit RVV_EN = 1'b0` (`RVV_EN = 1` retained only for dedicated vector prototype unit regression). Strip `u_vrf`, `u_vrat`, `u_viq`, `u_vec_mul`, `u_vec_div`, vector CSRs, vector ROB fields, and `vmem` paths in `u_lsu`.
  2. **`u_rob` Cold-Payload Offload (§4.1 Guard A):** Move retire-only alloc-written cold payload (`pc[63:0]`, `inst[31:0]`) out of the 128-entry FF array into an even/odd 2-bank synchronous BRAM/LUTRAM side-table with head-prefetch/bypass, while tracking `exc_val[63:0]` strictly in the `rob_dist`-ordered oldest-exception tracker (§4.1).
  3. **`u_fetch_queue` Refactor:** Replace inline 214b `pre_branch_ghr` + `csr_chkpt` with a 5-bit BPU checkpoint ID, alias `fault_addr` onto `pred_target` when `exception_valid == 1`, and remove the combinational `+ actual_pops` bypass into `avail_slots`/`do_push` (severing `clk_cpu` Path #2).
  4. **`u_fconv` & `u_freelist` Cleanup:** Shrink `u_fconv` dual writeback FIFOs (`16 -> 4` entries) and simplify shifters/incrementers; simplify `u_freelist` 160-bit reconstruction scanner and 4-way mux tree.
  5. **Mandatory `u_prf` FPGA LVT + 4-Bank LUTRAM/RAMB18 Refactor:** Replace the 160×64b 7R4W FF mux fabric on FPGA with a Live Value Table (LVT) + 4-bank Distributed LUTRAM / RAMB18 storage architecture (`FPGA_SYNTH` target; bit-identical 7R4W semantics verified by randomized differential TB).
  6. **FPGA `CARRY8` Path in `fursoy_s1_ks_adder`:** Under `FPGA_SYNTH`, synthesize native `+` (`CARRY8`) across all `45` instantiated `fursoy_s1_ks_adder` instances (`37` live scalar + `8` dead RVV; `17` live scalar 64-bit `(* keep = "true" *)` adders yielding `~5–6k` real VU47P LUT savings under `CARRY8`) while preserving the Kogge-Stone tree for Nangate45 OpenSTA.
  7. **`clk_cpu` Path #1 Cut:** Register `snoop_match_q` in `u_lsu_queues` and `retire_replay_q` before `core_flush_valid` (decoupling `u_coherence_mgr -> u_lsu_queues -> u_rob -> core_flush_valid -> u_l1d/u_agu0/u_slf_cam`).
  8. **Scope Boundary:** Full `u_lsu` architectural refactor is **explicitly out-of-scope** for Slice-4.
- **Hard Exit Gates:**
  - **Core LUTs:** Calibrated `u_core` exit **`<= 275k` LUTs** (post-`M2+M3` hard ceiling **`<= 295k` LUTs**, stretch **`<= 285k` LUTs**).
  - **45nm OpenSTA:** All `45/45` SoC/core blocks **`>= 500 MHz`**, `0` W1216/W441, `0` unexpected BBs.
  - **Zero IPC Regression:** Non-RVC CoreMark **`>= 4.64 CM/MHz`** (calibrated against true `414f3bb` `4.6495 CM/MHz` baseline per §5), `352/352` RISCOF, `20`-seed RVC Sail fuzzer (`0` mismatches), `10k`-iter RVWMO litmus (`N=2, 4`, `0` forbidden), and 50k-cycle ROB golden model (§4.1).
  - **Sim-Speed:** Paired CoreMark wall time `<= 1.00x` of `S4-M0` baseline.

### 3.3 `S4-M2` — Single-Core IPC Uplift & RVC Penalty Elimination (`$0.00`)
- **Required Architectural Changes (HPM-Driven from `S4-M0`):**
  1. **RVC Frontend Fix:** 8-halfword Stage-F3 streaming alignment buffer (eliminating `split_hold_q` solo-issue stalls and `f3_hold_block` L1I fetch pauses) + 4-halfword BPU slot de-aliasing.
  2. **Backend/LSU Targeted Wins:** HPM-justified `LQ_DEPTH` (`16 -> 24`), Port-0/Port-1 execution balancing (reducing `intiq_full` & `2.1x` Port-0 skew), and targeted SLF/prefetch tuning within the LUT ceiling.
  3. **Cache Policy:** `32 KiB` L1D is **strictly deferred** to Slice-5. `32 KiB` L1I (8-way) is **deferred** unless `S4-M0` proves `> 10%` Linux CPI lost to L1I misses AND both `u_core <= 295k` LUTs and `>= 500 MHz` 45nm OpenSTA hold.
- **Hard Exit Gates:**
  - **Primary RVC Gate:** **`RVC >= 99.0%` of non-RVC** on BOTH CoreMark (`CM/MHz`) AND `19/19` Embench-IoT geomean IPC.
  - **Non-RVC Performance Floors:** CoreMark non-RVC **`>= 4.95 CM/MHz`** (`>= +3.0%` on frozen non-RVC ELF; stretch calibrated in `S4-M0`); Embench-IoT `19/19` geomean IPC **`>= 1.60`** (stretch calibrated in `S4-M0`).
  - **Area/Timing/Sim:** Post-`M2` `u_core <= 290k` LUTs (leaving headroom for `M3 <= 295k`), all `45/45` blocks `>= 500 MHz`, paired CoreMark wall time `<= 1.05x` baseline.

### 3.4 `S4-M3` — Scalar RVA22/23 ISA Hardening (`$0.00`)
- **Mandatory 8 Extensions & Verification Matrix:**

| Extension | Hardware Scope | Local RISCOF Coverage (`build/riscof_env`) | Mandatory Additional Verification |
|---|---|---|---|
| **`Zbs`** (`bclr/bext/binv/bset` + `i`) | `fursoy_s1_decode` + `fursoy_s1_alu` (Port 0 & 1) | **Yes (`8` tests in `B/src`)** | Sail `0.16` directed + randomized fuzzer |
| **`Zicond`** (`czero.eqz/nez`) | `fursoy_s1_decode` + `fursoy_s1_alu` (Port 0 & 1) | **Yes (`2` tests in `Zicond/src`)** | Sail `0.16` directed + randomized fuzzer |
| **`Zcb`** (`c.lbu/lh/lhu/sb/sh/zext/sext/not/mul`) | `fursoy_s1_rvc_expand` + `fursoy_s1_decode` | **Yes (`12` tests in `C/src`)** | Exhaustive `65,536/65,536` 16b table + Sail `0.16` fuzzer |
| **`Zihintpause`** (`pause`) | `fursoy_s1_decode` + pipeline yield hint | **No** (absent in local `hints/src`) | Custom self-checking directed test + Sail `0.16` cosim |
| **`Zicbom`** (`cbo.clean/flush/inval`) | `fursoy_s1_decode` + `u_csr` (`CBIE`/`CBCFE`) + `u_lsu`/`u_l1d`/`u_coherence_mgr` (§4.3 Guard C) | **No** (`CMO/src` has `cbo.zero` only) | Custom self-checking + 2-hart SMP & VirtIO-blk DMA `S2SwmrScoreboard` + Sail `0.16` `menvcfg`/`senvcfg`/PMP/Sv39 trap cosim |
| **`Zicbop`** (`prefetch.i/r/w`) | `fursoy_s1_decode` (legal non-trapping HINT, optional L1D hint hook) | **Partial** (`pmpzicbo_prefetch.S` only) | Custom self-checking directed test (no faults/side effects on invalid/MMIO/unmapped VA) + Sail `0.16` cosim (mandatory) |
| **`Svpbmt`** (PTE bits `[62:61]` `PMA/NC/IO`, `menvcfg.PBMTE`) | `u_csr` + `u_ptw` + `u_dtlb` + `u_lsu`/`u_l1d` (uncached/IO bypass, reserved `2'b11` page fault) | **Partial** (`vm_reserved_svpbmt_S_mode.S` only) | Custom self-checking Sv39 PTE/reserved/NC/IO tests + Sail `0.16` cosim + Linux 6.6+ boot (mandatory) |
| **`Svinval`** (`sinval.vma`, `sfence.w.inval`, `sfence.inval.ir`) | `fursoy_s1_decode` + `u_csr`/`u_serialization` + `u_itlb`/`u_dtlb` | **No** | Custom self-checking TLB invalidation + SMP IPI stress + Sail `0.16` cosim + Linux 6.6+ boot |

- **Data-Gated 9th Extension — `Zicclsm` (Hardware Misaligned Load/Store):**
  - **Rule:** Strictly gated on `S4-M0` Linux misaligned-trap cycle share:
    - If **`>= 0.2%`** of Linux cycles: implement non-speculative ROB-head 2-pass sequencer in `u_lsu_queues` with SQ drained before execution (`LR`/`SC`/`AMO` continue to trap `cause=4/6`), budget **`<= 2.5k` LUTs** and **`>= 500 MHz`**, verified against Sail `0.16` + cross-page Sv39/PMP fault tests + Linux boot.
    - If **`< 0.2%`** of Linux cycles: **deferred to Slice-5** (OpenSBI `v1.5.1` emulation retained).
- **Hard Exit Gates:**
  - `100%` PASS on all local RISCOF suites (`352 + 22 = 374/374`) + custom self-checking & Sail `0.16` lockstep tests for all 8 (or 9) extensions (`0` mismatches).
  - Post-`M3` `u_core <= 295k` LUTs (stretch `<= 285k`), all `45/45` blocks `>= 500 MHz`, `10k` RVWMO litmus (`N=2, 4`) PASS, Linux 6.6.50+ SMP (`N=2, 4`) detects and boots cleanly with new ISA string, paired CoreMark wall time `<= 1.05x`.

### 3.5 `S4-M4` — Platform `2 GiB` FPGA DRAM Expansion (`$0.00`)
- **Required Changes:**
  - Lock FPGA **`DRAM_SIZE = 2 GiB`** (`0x8000_0000 .. 0xFFFF_FFFF`, mapping directly to `sh_ddr 0x0000_0000 .. 0x7FFF_FFFF` — completely inside 32-bit PA `[31:0]`).
  - Parameterize `is_dram_pa(pa, DRAM_SIZE)` in `rtl/core/fursoy_s1_pkg.sv` / core modules, keeping local Verilator sim default at **`256 MiB`** (`0%` local sim overhead).
  - Widen `rel_line_delta` in `fpga/rtl/fursoy_fpga_dram_axi_bridge.sv` to `$clog2(CPU_DRAM_SIZE) - 6` (`25` bits for `2 GiB`).
  - Leave **`FURSOY_BAR4_BLK_BASE = 0x1_0000_0000`** (`+4 GiB`) **100% untouched**; update `FURSOY_BAR4_DRAM_SIZE`, `fursoy_f2_ctl.c` bounds/scrub, and FPGA DTB `memory@80000000` (`reg = <0x0 0x80000000 0x0 0x80000000>`).
- **Hard Exit Gates:**
  - Directed `256 MiB` & `2 GiB` PMA/PMP/DMA boundary unit tests + mock-PCI BAR4 guard tests PASS.
  - `cl_fursoy` `N=1` & `N=2` preflight lint (`0W/0E`), `sv2v`, BRAM parity (`0` fallbacks), and `-DSYNTHESIS` shell boot smoke PASS.

### 3.6 `S4-M5` — Optional Cloud AWS F2 VU47P Validation *(Owner Budget Gate)*
- **Deterministic Post-`SynthCL` Single-Run Priority Rule (Zero Ad-Hoc Retries):**
  1. **Priority 1 (`N=2` Dual-Core SMP):** If post-`SynthCL` `u_core <= 295k` LUTs AND `N=2` closes `>= 37.5 MHz` (`50.0 MHz` target) with acceptable routing congestion (`Long <= 5`, max `SLR <= 72%`) → build & validate **`N=2` Dual-Core SMP @ `37.5–50.0 MHz` + `2 GiB` DRAM**.
  2. **Priority 2 (`N=1` High-Fmax):** If `295k < u_core <= 315k` LUTs OR `N=2` hits congestion (`Long >= 6` or `SLR > 72%`) → build & validate **`N=1 @ 50.0 MHz` (`62.5 MHz` stretch) + `2 GiB` DRAM**.
  3. **Hard Abort Gate:** If post-`SynthCL` `u_core > 315k` LUTs → **STOP immediately before `ImplCL`**, sync synth reports, terminate EC2, and fix locally at `$0.00`.
- **Hard Silicon Gates:** Post-route `WNS >= 0`, `WHS >= 0`, `0` DRC, `0` unrouted, `100%` BRAM parity, `0` Unsafe Fursoy CDC; live `f2.6xlarge` boot of OpenSBI + Linux 6.6+ + Alpine `3.21` with `2 GiB` RAM (zero swap required), native `gcc -O2` CoreMark (`>= 165 it/s` on `N=1 @ 50 MHz` or `N=2` SMP parity), reboot persistence, soak `0` errors, host `e2fsck -fn rc=0`.

---

## 4. Mandatory Top-3 Architectural Risk Guards

### 4.1 Guard A — `u_rob` Cold-Payload Offload Correctness (`S4-M1`)
- **Banked Storage & Latency Elimination:** Store alloc-written `pc[63:0]` and `inst[31:0]` in an **even/odd 2-bank synchronous BRAM/LUTRAM** (`entry_idx[0]` selects bank) so dual-issue allocation (`tail_q`, `tail_q+1`) and dual-wide retirement (`head_q`, `head_q+1`) NEVER suffer single-bank port conflicts (`exc_val[63:0]` lives strictly in the `rob_dist`-ordered `oldest_exc_*_q` tracker below, never in the 2-bank RAM).
- **Head-Prefetch & Same-Cycle Bypass:** Maintain a registered 2-entry head-prefetch buffer (`head_cold_q[0..1]`) fed synchronously 1 cycle ahead of retirement, with full same-cycle alloc/completion forwarding bypass when `ROB` occupancy `<= 2` or on flush/recovery refill, guaranteeing **0 added retirement latency**.
- **`rob_dist`-Ordered Multi-Port Oldest-Exception Tracking:** Because 5 completion ports (`comp_valid_i[4:0]`) can report exceptions simultaneously in any order, track a dedicated `oldest_exc_valid_q` / `oldest_exc_rob_idx_q` / `oldest_exc_val_q` register updated via explicit `rob_dist(idx, head_q)` age comparison across all concurrent faulting ports (and cleared on recovery/flush when younger than `recover_rob_idx_i`), avoiding a 5W cold-payload RAM while preserving exact architectural `mtval`/`stval` for the oldest faulting instruction.
- **Mandatory Verification:** Standalone **50,000-cycle randomized C++ ROB golden model** exercising simultaneous 2-alloc + 5-comp (with multi-port exception collisions) + 2-retire + branch recovery + flush + wrap-around (`0` mismatches required before integrating into `fursoy_s1_core`).

### 4.2 Guard B — `RVV_EN = 0` Architectural Truthfulness & Zero-Leakage Pruning (`S4-M1`)
- **Complete Opcode & CSR Illegal-Instruction Gating:** When `RVV_EN == 1'b0`, ALL RVV opcodes (`OP-V 7'b1010111`, vector load `LOAD-FP` widths `000/101/110/111`, vector store `STORE-FP` widths `000/101/110/111`, `vsetvli`/`vsetivli`/`vsetvl`) and ALL vector CSRs (`vstart 0x008`, `vxsat 0x009`, `vxrm 0x00A`, `vcsr 0x00F`, `vl 0xC20`, `vtype 0xC21`, `vlenb 0xC22`) MUST trap synchronously with **`mcause = 2` (Illegal Instruction)** and exact `mtval`/`stval` encoding.
- **`mstatus.VS` & `misa.V`:** `misa.V` remains RO `0`, and `mstatus.VS` (`bits [10:9]`) is strictly **RO `2'b00`** (writes ignored, `mstatus.SD` unaffected by `VS`).
- **Complete Structural Pruning:** Strip `u_vrf`, `u_vrat`, `u_viq`, `u_vec_mul`, `u_vec_div`, ROB vector metadata, and all `vmem` paths in `u_lsu` under `generate if (RVV_EN)`.
- **Mandatory Verification:** (1) Post-synthesis/proxy gate asserting **`0` synthesized RVV cells** inside `u_core` when `RVV_EN == 0`; (2) Sail `0.16` configured with `V=false` lockstep co-simulation; (3) dedicated `isa-negative` directed test sweeping all vector opcode classes, vector CSRs, and `mstatus.VS` writes (`0` mismatches).

### 4.3 Guard C — `Zicbom` Coherence, Ordering & Trap Semantics (`S4-M3`)
- **Non-Speculative Execution & Drain:** `cbo.clean`, `cbo.flush`, and `cbo.inval` execute strictly **non-speculatively at ROB head** after both the **Store Queue (SQ) and L1D Writeback Buffer (WBB) are fully drained**, preventing wrong-path cache invalidations and store-to-CMO reordering hazards.
- **Architectural Dirty-Line Safety on `cbo.inval`:** Under `menvcfg.CBIE` / `senvcfg.CBIE`:
  - `CBIE == 2'b00`: `cbo.inval` traps **`mcause = 2` (Illegal Instruction)**.
  - `CBIE == 2'b01` (flush-on-inval) AND `CBIE == 2'b11` (inval): `cbo.inval` performs **architecturally safe clean+invalidate** whenever a dirty line exists in local L1D or peer L1D/L2, guaranteeing zero silent data loss while remaining 100% compliant with the RISC-V Zicbom specification.
  - `CBCFE == 1'b0` in S/U mode traps `mcause = 2` on `cbo.clean`/`cbo.flush`.
- **Mandatory Verification:** (1) 2-hart SMP + coherent VirtIO-blk DMA `S2SwmrScoreboard` torture tests exercising concurrent `cbo.clean`/`cbo.flush`/`cbo.inval` vs remote loads/stores/LR-SC/DMA (`0` SWMR/inclusion/data violations); (2) Sail `0.16` lockstep co-simulation across the full `menvcfg`/`senvcfg` (`CBIE`/`CBCFE`), PMP (64B partial-overlap), and Sv39 permission/page-fault trap matrix.

---

## 5. `S4-M0` Empirical Calibration Addendum

Populated from [`results/s4-m0-closeout.json`](../../results/s4-m0-closeout.json) (`rtl_sha256 = 89c7a9807eaa...`, `0` functional pipeline changes, `0` CPI conservation errors across all 43 benchmark/Linux runs):

- **Calibrated `v3.5-fpga` (`414f3bb`) Baseline Discovery:**
  - Untouched `414f3bb` CoreMark S1 (`-O3 -funroll-loops`, identical `36,516 B` `.text`) measures **`4.6495 CM/MHz`** (`2,150,752` cyc, `IPC = 1.4052`, non-RVC) vs **`4.4336 CM/MHz`** (`2,255,508` cyc, `IPC = 1.3400`, RVC = `95.36%`, `-4.64%`), and **`4.4370 CM/MHz`** (`12,320 B` `.text`, `-O2` RVC).
  - The `-3.27%` (`+70,235` cyc) delta vs pre-PMP `S3B-M1` (`4.8065 CM/MHz`) is directly attributed to `S3B-M2a`'s 1-cycle registered Data PMP check (`lq_pmp_done_q` / `pmp_cur_q`: `C_mem_stall +56,460`, `C_be_sched +38,772`, `lq_full +57,236`). Accordingly, `S4-M1` zero-IPC-regression anchors honestly at **`>= 4.64 CM/MHz`** on `414f3bb` (while `S4-M2` recovers the PMP penalty + upgrades IPC to **`>= 4.95 CM/MHz`** floor / **`>= 5.10 CM/MHz`** stretch).
  - Embench-IoT `19/19` geomean IPC: **`1.5251`** non-RVC vs **`1.3925`** RVC (**`91.31%`**, `-8.69%`), with **`22.52%`** aggregate cycles in `rvc_f3_hold` (`8.68M` cyc) and **`3.73%`** in `rvc_split_solo` (`1.44M` cyc) vs `0 / 0` on non-RVC.
  - Matched-`.text` + `64B`-aligned `malloc()` SMP CoreMark (`-DMULTITHREAD=4 -DFURSOY_NUM_CONTEXTS=1..4`, bit-identical algorithm addresses): `N=1 = 2,119,146` cyc (`4.7189 CM/MHz`) → `N=4 = 2,119,755` cyc (`18.8701 CM/MHz`, **`3.9988× <= 4.00×`**). *(Note: `N=2` `2.0136×` in `results/s4-m0-closeout.json` used legacy `-DMULTITHREAD=2`; `tools/run_s4_m0_profile.py` is now unified to `-DMULTITHREAD=4` across `N=1, 2, 4`.)*
  - Calibrated Yosys LUT6 proxy: **`22/22` modules `all_ok=True`**, covering **`90.66%`** of `u_core` (`15` direct modules `agg_ratio = 0.5362`, `4` `u_lsu` submodules `lsu_ratio = 0.9233`; `fursoy_s1_ks_adder` has `45` instantiated instances [`37` live scalar + `8` dead RVV; `17` live scalar 64-bit `(* keep = "true" *)` adders yielding `~5–6k` real VU47P LUT savings under `CARRY8`], where `523` LUT6/inst in Yosys is a raw uncalibrated proxy).
  - Paired Verilator sim-speed baseline (`coremark_s1_non_rvc_o3` on `Vs4_m0_hpm_s1`): **`678.0 s`** (`1.05×` target `<= 711.9 s`; `1.07×` hard fail `> 725.5 s`; `Vs4_m0_bench_s2_n1` matched-`.text` baseline = **`546.5 s`**).
- **`Zicclsm` Decision (`>= 0.2%` Linux misaligned-trap cycles): `DEFER TO SLICE-5`** — `0` misaligned load traps + `0` misaligned store traps (`0` handler cycles = **`0.0000%`**) across the `4.5M`-cycle OpenSBI `v1.5.1` + early Linux `6.6.50` RV64GC kernel boot window (`1,102,267`-cycle S-mode window, `U=0`; not Alpine userspace — subject to optional re-evaluation on `S4-M5` userspace HPM data for Slice-5) and `0` across all CoreMark/Embench-19 runs.
- **`32 KiB` L1I Decision (`> 10%` Linux CPI lost to L1I misses): `DEFER TO SLICE-5`** — OpenSBI + early Linux `6.6.50` kernel boot S-mode window (`1,102,267` cyc, `U=0`; not Alpine userspace — subject to optional re-evaluation on `S4-M5` userspace HPM data for Slice-5) shows only **`0.75%`** L1I IMSHR-active cycles (`1.60%` `C_fe_starve`, `0.24%` L1I miss rate); the dominant frontend bottleneck is RVC `rvc_f3_hold` (`15.6%` Linux S-mode, `22.5%` Embench-19, `15.4%` CoreMark).
- **Calibrated `S4-M2` Targets:** Primary **`RVC >= 99.0%`** of non-RVC (CoreMark & Embench-19 geomean); CoreMark non-RVC floor **`>= 4.95 CM/MHz`** (stretch **`>= 5.10 CM/MHz`**); Embench-19 non-RVC geomean floor **`>= 1.60`** (stretch **`>= 1.64`**).

---

## 6. Closeout Status Addendum

- **Completion (`$0.00` Local-Only):** Milestones **`S4-M0` through `S4-M4`** plus all external audit correctness fixes (`#9–#14, #24, #26, #28–#37`, and Priv 1.13 PMP WARL-0) are complete and verified on a single final RTL SHA **`464ca0b2dffbb56fef76130a9f5ebbb33da1ff8610eb3782d54e733f09f121bc`** ([`results/s4-m4-issues-35-37-closeout.json`](../../results/s4-m4-issues-35-37-closeout.json)): official RISCOF `376/376`, Sail `0.16` differential co-simulation (`0` mismatches), `45/45` (`256 MiB`) + `5/5` (`2 GiB`) `>= 500 MHz` Nangate45 OpenSTA, calibrated VU47P `u_core = 286,500` LUTs (`<= 290k` target / `<= 295k` hard cap, `0` RVV cells), CoreMark S1 `5.0644` non-RVC / `5.1149` RVC (`101.00%`), Embench-19 `1.6017` non-RVC / `1.6047` RVC (`100.19%`), `N=2 10k` & `N=4 1k` RVWMO SMP litmus (`0` forbidden, `100%` SWMR), and `2 GiB` FPGA DRAM/bridge/ECC-scrub simulation PASS.
- **`S4-M5` Deferral (Cloud Budget Discipline):** `S4-M5` (AWS EC2 F2 cloud Vivado synthesis, AFI rebuild, and `f2.6xlarge` soak) is intentionally deferred for cloud budget discipline. The public AWS F2 silicon AFI (`agfi-080dbac8d7494f4a5`) remains pinned to git tag **`v3.5-fpga` (`414f3bb`)** until a future FPGA release.
- **Slice-5 Deferred Backlog:**
  - Full `RVV 1.0` compliance (`#15–#18`, currently cleanly gated behind `RVV_EN = 0`),
  - `Zicclsm` hardware misaligned load/store and `32 KiB` L1I/L1D (deferred per `S4-M0` empirical gates),
  - `SRV-001` ECC / `SRV-002` RAS (`#27`, preserving the `S4-M4` lockstep invariant across `is_dram_pa`, `CPU_DRAM_SIZE`, and `fursoy_f2_ctl zero-dram`),
  - `Bonus B` (`mseccfg` CSR and Sail config `"Zkr"` cleanup).
