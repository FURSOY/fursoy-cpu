# Fursoy Slice-3 — Whole-Core 500 MHz Physical Closure, Synchronous SRAM & RV64GC Server Platform Specification

- **Document ID:** `docs/architecture/slice3-v1.md`
- **Status:** `v1.0-FROZEN` *(Approved `READY TO FREEZE` by `REVIEWER AI` Pass 2 on `04d7380`, `0 P0/P1/P2/P3`)*
- **Baseline Anchor:** `origin/main` @ `fcd97da0089a5fcbe3005b3eabd069f7c4f8b8a2` (Frozen Slice-2.5 Hardening, Compliance & Physical Characterization)
- **Canonical Baseline RTL SHA-256:** `3da97dcef426ef3d3bfebd6c21399df21ba24ea9fce2ce4fd5503e1b408da7dc` (`44` `CORE_RTL` + `4` `PLATFORM_RTL` manifest files; `71` total `.sv` files under `rtl/` hashed by `compute_rtl_sha256()`)
- **Target Core / SoC:** Hardened 2-wide `fursoy_s1_core` + `fursoy_s2_soc` (`NUM_HARTS = 2, 4`, `RV64IMAFDC_Zba_Zbb_Zicsr_Zifencei_Zicboz_Sstc_Sv39_PMP16`, `misa = 64'h8000_0000_0014_112D` with `misa.V = 0`)
- **Target Frequency / Library:** `500 MHz` (`2.000 ns` clock period) on Nangate45 Typical (`1.10V, 25C`), registered synchronous SRAM macros (`tCQ = 1.00 ns`, `tSetup = 0.20 ns`, `tHold = 0.05 ns`), `0.05 ns` clock uncertainty, `0.20 ns` input/output delay, `0` false/multicycle paths, `0` Warning 1216/441.
- **Authoritative References:** `CPU_MASTER_PLAN.md`, `docs/decisions/001-server-target.md`, `docs/requirements/isa-platform.csv`, `docs/architecture/slice2-smp-v1.md`, `docs/architecture/slice3-sizing-memo.md`, `docs/architecture/pmp-v1.md`, `docs/architecture/plic-v1.md`, `docs/architecture/rv64a-v1.md`.

---

## 1. Executive Scope, Two-Freeze Structure & Explicit Deferrals

### 1.1 Frozen Slice-2.5 Evidence Anchor & Errata Note
Slice-3 builds strictly atop the immutable Slice-2.5 baseline (`fcd97da`, `rtl_sha256 = 3da97dcef426ef3d3bfebd6c21399df21ba24ea9fce2ce4fd5503e1b408da7dc`). All before/after KPI gates are measured against the following seven frozen evidence digests:

| Frozen Slice-2.5 Artifact | SHA-256 Digest | Key Quantitative Baseline |
| :--- | :--- | :--- |
| `results/s25-core-sta.json` | `7d72170b43c7c151b856017162d0a093b36541853b119323eab0254b8be73fab` | `35/37` core leaves (`27` pass `500 MHz`, `8` violate, worst `int_iq` `45.7 MHz`, `2` timeouts: `lsu_queues` & `bpu` `15.1 GiB`); `5,373.87 kGE` / `316,450 DFFs` core leaf sum; `coherence_mgr` `3,831.60 kGE` inclusive (`3,269.96 kGE` L2 + `561.64 kGE` standalone). |
| `results/s25-m1b-arith.json` | `49688e1e9690739296e62c5d84611e315c2b22bd183747be71ff0290390da8e7` | `fdiv` `657.9 MHz`, `vec_div` `898.5 MHz`, `multiplier` `817.0 MHz`; `0` `$div`/`$mod` cells; `4,908` Sail steps / `0` mismatches. |
| `results/s25-riscof.json` | `cece63347e3fc1a80f39eea38b1004597f29fb7df5b242749007fb9880b3b898` | Official `RISCOF` (`riscv-arch-test` vs `sail-riscv v0.16`): `245/245` (`100.0%`), `hw_data_misaligned_support = false`. |
| `results/s25-sail-fuzz.json` | `a33500350d07229454dd70dccf7c3c2bba35b83c6cb405d294f9310d6d02e9b7` | `20/20` seeds, `157,972` retired insts, `0` mismatches. |
| `results/s25-litmus-10k.json` | `fddd7ea91f3e834fe2830be78d93d064362679afec507b72f54f74521e4af3ab` | `8/8` RVWMO patterns × `10,000` iters on `N=2` (`37.83M` cyc) & `N=4` (`44.27M` cyc): `0` forbidden, `0` SWMR violations. |
| `results/s25-benchmarks.json` | `630d2aefb85fe21719bc5760672f689bbf251696048ad34bd94c39a02a0bc7bc` | CoreMark `3.7748 CM/MHz` (`N=1`) / `15.2235` (`N=4`); Embench-IoT `19/19` geomean `IPC = 1.2874` (`xgboost 0.6599`, `qrduino 0.8167`, `tarfind 0.7160`); STREAM Triad `10,699.8 MB/s` (`N=4`, 2-cyc DRAM); Dhrystone `1.7127 DMIPS/MHz`. |
| `results/s25-linux-fpu-smp.json` | `43ef44bc750aed45a7ebf40d2ee0e557f0783a691313d046afafc2cf4a8d70be` | Linux 6.6.50 `CONFIG_SMP=y` + `CONFIG_FPU=y` (`0` RVC, custom SBI): `N=2` (`45.28M` cyc) & `N=4` (`52.73M` cyc), `10/10` markers, `0` fatals. |

> **Errata for Frozen `docs/architecture/slice3-sizing-memo.md` (Recorded Here; Frozen Memo Left Untouched):**
> 1. `slice3-sizing-memo.md:144` cites `software/baremetal/s2_opensbi_shim.S` (non-existent); the authoritative Slice-2 custom M-mode SBI firmware is `software/firmware/fursoy_s2_sbi_entry.S` and `software/firmware/fursoy_s2_sbi_core.c`.
> 2. `slice3-sizing-memo.md:172` lists `32`-entry ITLB/DTLB; actual Slice-2.5 RTL implements **64-entry 4-way base TLBs + 8-entry superpage CAMs = 72 entries each** (`rtl/core/fursoy_s1_itlb.sv:80-81,151`, `rtl/core/fursoy_s1_dtlb.sv:130-131,174`).
> 3. `slice3-sizing-memo.md:141,163` cites `fursoy_s1_core.sv:1858` for `VEC_VMUL`; exact lines are `rtl/core/fursoy_s1_core.sv:1859` (`VEC_VMUL: return (op2 * op1) & em;`) and `rtl/core/fursoy_s1_core.sv:2538` (`vec_va_q <= vec_rs1_data + ({55'd0, vec_exec_q.vstart} * init_stride);`).

### 1.2 Two-Freeze Execution Structure (`Slice-3A` → Freeze → `Slice-3B`)
To enforce `CPU_MASTER_PLAN.md` Gate `G2`/`G6` discipline (never layer new ISA/firmware features atop unclosed `45.7 MHz` timing walls or `15.1 GiB` Yosys OOM flop arrays) while staying 100% executable on the local `16`-thread / `15.5 GiB` RAM WSL2 host, Slice-3 is strictly partitioned into **two independently frozen phases**:

1. **`Slice-3A` (`S3A-M1` .. `S3A-M3`) — Physical 500 MHz Closure, Synchronous 1-Cycle SRAM Macros & HPM-Driven 2-Wide IPC Recovery:**
   - Closes all 8 timing violations, both Yosys synthesis timeouts, and both remaining inline RVV `*` operators (`S3A-M1`).
   - Converts `L1I`, `L1D`, `L2`, `BPU`, and `VRF` to physical 1-cycle synchronous SRAM macros with cycle-identical behavioral models (`S3A-M2` — **Physical Freeze Gate**, co-designing RVC-ready frontend interfaces so `Slice-3B` never re-opens SRAM wrappers).
   - Executes a mandatory HPM sub-stall attribution gate before applying targeted 2-wide microarchitectural upgrades (SRAM BPU scaling, L1D stride prefetcher, HPM-justified rename/LSU sizing) and realistic 50-cycle DRAM evaluation (`S3A-M3` — **`Slice-3A` Freeze**).
2. **`Slice-3B` (`S3B-M1` .. `S3B-M3`) — Full `RV64GC` ISA, Server Security/Timer/CMO & Mainline OpenSBI + `VirtIO-blk` Linux Distro Platform:**
   - Adds `RVC` (`C` + `Zcd`) 16-bit compressed fetch/align/decode/branch/trap support (`S3B-M1`).
   - Integrates pre-decoded 16-entry `PMP`, truthful non-zero `misa`, `Sstc` (`stimecmp`), and `Zicboz` (`cbo.zero`) (`S3B-M2`).
   - Adds UART RX FIFO, `VirtIO-blk` MMIO with coherent directory DMA (`dma-coherent`), retires custom `fursoy_s2_sbi*` in favor of unmodified upstream **OpenSBI `fw_jump`**, and validates mainline Linux 6.6+ `RV64GC` SMP+FPU with persistent ext4 rootfs on `N=2` and `N=4` (`S3B-M3` — **`Slice-3B` Freeze**).

### 1.3 Authoritative IN-Scope vs. Deferred Boundary Table

| Category | **IN `Slice-3A` (`S3A-M1..M3`)** | **IN `Slice-3B` (`S3B-M1..M3`)** | **EXPLICITLY DEFERRED TO SLICE-4+** |
| :--- | :--- | :--- | :--- |
| **Core Width & Timing** | 2-wide hardened core; **`37/37` core + `6/6` uncore `>= 500 MHz`** (`WNS >= 0`); `lsu_queues` split; inline RVV `*` pipelined. | Maintain `37/37 + 6/6 >= 500 MHz` across all new ISA/platform blocks. | **4-wide core redesign** (`ROB256`, `PRF256`, 3–4 ALUs, 4-wide rename/commit). |
| **Memory & SRAMs** | 1-cyc sync SRAMs (`L1I`, `L1D`, `L2`, `BPU`, `VRF`), `M1->M2` L1D pipeline, RVC-ready 128b/2-bank L1I, pointer-RAS, HPM-justified LQ/SQ/chkpt/prefetcher, 50-cyc DRAM TB mode. | Coherent DMA port on `fursoy_s2_coherence_mgr` (`SRC_DMA_RD`/`WR`). | **`N=8` server uncore** (private L2 + 4–8 banked shared L3 / ring or mesh NoC), cycle-accurate DDR4/DDR5 controller, L2 STLB. |
| **Unprivileged ISA** | Zero ISA changes (100% `RV64IMAFD_Zba_Zbb_Zicsr_Zifencei` parity). | **`RVC` (`C` + `Zcd`)**, **`Zicboz` (`cbo.zero`)**. | **`Zicclsm`** *(OpenSBI `sbi_misaligned_ldst.c` emulation suffices for RV64GC Linux)*, **`Zicbom`/`Zicbop`** *(unneeded with `dma-coherent`)*, **RVV FP / full RVV 1.0 (`misa.V`)**, `Zfhmin`/`Zfa`, `Zicond`, `Zbs`, `Zimop`/`Zcmop`, `Zawrs`, `Zkt`/`Zvkt`. |
| **Privileged / Security** | Unchanged Sv39 + M/S/U. | **16-entry `PMP`** (pre-decoded, ITLB/DTLB/PTW), **`misa = 64'h8000_0000_0014_112D`** (`misa.V = 0`), **`Sstc` (`stimecmp`)**. | Hypervisor **`H`/`Sha`/`Ssstateen`**, **`Svpbmt`/`Svinval`/`Svnapot`**, **`Sscofpmf`**, **`Supm`/`Ssnpm`**, JTAG Debug/`Sdtrig`. |
| **Platform / OS / RAS** | Unchanged Slice-2 SoC + 50-cyc DRAM TB option. | **UART RX 16B FIFO**, **`VirtIO-blk` MMIO (`0x1000_1000`, PLIC IRQ 2)**, unmodified upstream **OpenSBI `fw_jump`**, mainline **Linux 6.6+ `RV64GC`** + ext4 RW. | **SRAM SECDED ECC / RAS / scrubbing** (`SRV-001..003`), **IOMMU** (`SRV-004`), formal bounded coherence proof, **FPGA (`G8`)**, HTTP/PostgreSQL sustained loads (`SRV-005` tail). |

---

## 2. Six Non-Negotiable Architectural Invariants

The following six invariants are binding across every milestone of `Slice-3A` and `Slice-3B`. Any implementation violating an invariant is a **`P0` freeze blocker**:

1. **Invariant I1 — Behavioral/Physical Sync-SRAM Parity:** Every `FURSOY_SYNTH_SRAM_BB` macro (`L1I`, `L1D`, `L2`, `BPU`, `VRF`) MUST have a **cycle-identical 1-cycle registered behavioral counterpart** simulated in Verilator (`#ifndef FURSOY_SYNTH_SRAM_BB`). Zero 0-cycle combinational behavioral shortcuts are permitted after `S3A-M2`. Both behavioral and Liberty models enforce identical read-enable/write-enable port counts, 1-cycle read latency, and explicit write-first/no-conflict hazard rules.
2. **Invariant I2 — `misa` Truthfulness (`misa.V == 0`):** Because Fursoy's Slice-1/2/3 RVV engine implements an integer subset prototype (lacking Vector FP, indexed/segmented ops, and full RVV 1.0 compliance), **`misa.V` (bit 21) is strictly hardwired `0` throughout Slice-3**. Once `RVC` lands (`S3B-M2`), `misa` (`12'h301`) MUST read exact `64'h8000_0000_0014_112D` (`MXL=2`, `I|M|A|F|D|C|S|U`, zero speculative bits). Before `S3B-M2`, `misa` remains `64'd0` (Slice-2.5 baseline).
3. **Invariant I3 — Coherent DMA Only (`dma-coherent`):** `VirtIO-blk` DMA MUST enter `fursoy_s2_coherence_mgr` via dedicated coherent directory ports (`SRC_DMA_RD` via `COH_GETS_NC` snooping any `MESI_M` owner; `SRC_DMA_WR` enforcing the full 4-rule RMW / `SNOOP_GETM` / `L1I`-inval / non-DRAM error contract in §4.3). Non-coherent DMA hacks are prohibited. All DMA transactions MUST be continuously audited by `S2SwmrScoreboard` (`0` SWMR/inclusion/data-coherence violations) and declared `dma-coherent;` in the DTB.
4. **Invariant I4 — RVC-Ready `S3A-M2` Frontend Contracts:** To prevent rewriting SRAM wrappers twice between `Slice-3A` and `Slice-3B`, `S3A-M2` MUST lock three RVC-ready frontend structural interfaces up front:
   - `L1I` data SRAM delivers **128-bit (or 2×64-bit interleaved bank)** aligned fetch blocks (supporting 32-bit instructions straddling an 8-byte boundary in 1 access and feeding a 16-bit parcel buffer in `S3B-M1`).
   - `BPU` SRAM BTB entries encode a **2-bit or 3-bit halfword-slot offset** (`PC[2:1]` for 8B fetch block or `PC[3:1]` for 16B fetch block) + `is_rvc` / end-offset field rather than the legacy 1-bit `slot` (`fursoy_s1_bpu.sv:155`).
   - `BPU` RAS checkpointing replaces the **49,584-DFF full-array copies** (`ras_chkpt_table[32]` + `chkpt_ras_table[16]` × `1,033` bits at `rtl/core/fursoy_s1_bpu.sv:249-250`) with **compact pointer + TOS/undo checkpoints** (TOS pointer + depth + overwritten-slot undo entry per checkpoint).
5. **Invariant I5 — Pre-Decoded Pipelined PMP & Correct PTW Fault Taxonomy:**
   - PMP address bounds/NAPOT masks MUST be pre-computed and registered on `pmpcfg*`/`pmpaddr*` CSR writes (never recomputed combinationally on every fetch/load).
   - PMP permission checks MUST execute **in parallel with `F2` (L1I tag/data), `M1` (L1D tag/data), and PTW `PTW_REQ_MEM`** — never chained in combinational series after `itlb`/`dtlb` lookup.
   - All PMP checks MUST pass a **7-bit byte length** (`req_size_i` / `len_bytes` supporting **`1/2/4/8/64B`**, e.g., `3'd6 -> 7'd64` for `cbo.zero`) to enforce `pmp-v1.md` partial-overlap boundary-crossing immediate denial across scalar loads/stores, multi-parcel 128-bit IFetch blocks (§4.2), and 64-byte cache-block zero operations.
   - Remove the hardcoded `[0x8000_0000, 0x8020_0000)` SoC `l1i_pmp_deny` hack at `rtl/platform/fursoy_s2_soc.sv:353-355` and `rtl/platform/fursoy_s2_soc.sv:522-524` once architectural PMP is wired.
   - Fix `rtl/core/fursoy_s1_ptw.sv:324-334` so that PMP (or unmapped PMA) denial of a PTE read suppresses `mem_req_valid_o` AND raises **Access Fault (`rsp_access_fault_q <= 1'b1`, `cause 1/5/7`)**, never Page Fault (`cause 12/13/15`).
6. **Invariant I6 — Zero-Regression Timing & Anti-Gaming Discipline:**
   - Every STA gate uses canonical Nangate45 constraints (`T = 2.000 ns` / `500 MHz`, `0.05 ns` uncertainty, `0.20 ns` input/output delay, `[all_inputs -no_clocks]`, `0` `set_false_path`, `0` `set_multicycle_path`, `0` Warning 1216, `0` Warning 441).
   - `0` Yosys `$div`/`$mod` cells and `0` unpipelined behavioral `*` operators in production core/platform RTL.
   - `0` weakened assertions, masked failures (`|| true`), or unjustified `lint_off`. Any contract-authorized refinement of Phase B4 IQ oldest-2 assertions (`rtl/core/fursoy_s1_int_iq.sv:690-719`) MUST be explicitly specified in §3.1 below before RTL edits.

---

## 3. Slice-3A Subsystem Specifications (`S3A-M1` .. `S3A-M3`)

### 3.1 `S3A-M1` — Whole-Core `500 MHz` Logic Closure, LSQ Split & Pipelined RVV Multiply
Target: Close all `8` timing-violating blocks (`45.7–492.4 MHz`), the `fursoy_s1_lsu_queues` Yosys timeout (`>600 s`), the `fursoy_s1_vrat` `9.4 GiB` RSS spike, and the `2` inline RVV `*` operators (`fursoy_s1_core.sv:1859,2538`) without altering ISA semantics or cache/SRAM interfaces (`S3A-M2` handles `bpu` and SRAM conversion).

#### 3.1.1 Issue Queues (`fursoy_s1_int_iq`, `fursoy_s1_mem_iq`, `fursoy_s1_fp_iq`, `fursoy_s1_vec_iq`)
- **Verified Slice-2.5 Root Causes:**
  - `fursoy_s1_int_iq.sv:374-460`: `45.7 MHz` (`WNS = -19.883 ns`), two back-to-back serial 32-entry `for`-loop `rob_dist` scans (`u0` -> `u1`/bipartite) + combinational `32:1` entry payload mux.
  - `fursoy_s1_mem_iq.sv:157-180,296-317`: `47.2 MHz` (`WNS = -19.165 ns`), two serial 32-entry `rob_dist` scans feeding `issue0/1_fire` directly into `slot_free[i]` -> `free_count_o` / `mem_ready_o`.
  - `fursoy_s1_fp_iq.sv:254-264`: `194.7 MHz` (`WNS = -3.136 ns`), 16-entry serial `rob_dist` scan.
  - `fursoy_s1_vec_iq.sv:206-229`: `329.3 MHz` (`WNS = -1.037 ns`), 8-entry serial `rob_dist` loop combined with vector operand readiness reduction.
- **Required Microarchitecture:**
  1. **Registered Allocation-Order Age Matrix (`N×N`):** Replace runtime `rob_dist(entries_q[i].rob_idx, rob_head_i)` arithmetic on the select path with a registered `N×N` strictly-older matrix `age_q[i][j]` (`32×32` for `int_iq`/`mem_iq`, `16×16` for `fp_iq`, `8×8` for `vec_iq`; `age_q[i][j] == 1` iff entry `i` was allocated strictly older than entry `j`, with intra-cycle `uop0 < uop1` ordering on dual-alloc).
     - Oldest ready vector is a single 2-level reduction: `oldest_oh[i] = req[i] & ~(|(age_q_col[i] & req))` (zero subtractors, zero `rob_head_i` input delay on the select cone).
  2. **Parallel Non-Cascaded Dual-Port Select (Closing `P1` IQ Timing Hazard):**
     - **IntIQ (`Port 0` ALU0/BR/SYS, `Port 1` ALU1/MUL/DIV):** Compute `oldest_p0_oh` over `ready_p0` and `oldest_p1_oh` over `ready_p1` **in parallel** using the same `age_q` matrix. If `oldest_p0_oh != oldest_p1_oh`, both issue directly in 1 cycle with zero serial cascade! In the collision case (`oldest_p0_oh == oldest_p1_oh`, i.e., the single oldest ready uop is flexible `port_mask == 2'b11`), award that uop to Port 0 and select Port 1 from an **independent parallel secondary candidate** (either oldest-ready in `is_p1_only`, or a static odd/even banked second-oldest `age_q` grant over `ready_p1 & ~oldest_p0_oh` evaluated via single-level masking / banked split).
     - **Explicit Phase B4 Assertion Contract (`fursoy_s1_int_iq.sv:690-719`):**
       - *Policy A (Exact Oldest-2 via Masked Parallel Grant):* If `int_iq` clears `>= 500 MHz` with exact `oldest_p0_oh` + masked 1-level `age_q` second-oldest on `ready_p1`, preserve `fursoy_s1_int_iq.sv:690-719` verbatim (zero assertion changes).
       - *Policy B (Banked/Port-Partitioned Secondary Select):* If `int_iq` uses parallel `oldest_p0_oh` (exact oldest overall on `ready_p0`) + independent banked/class-partitioned Port 1 select to meet `500 MHz`, then Assertion `4a` (`L691-701`: younger branch never bypasses older ready ALU without that ALU issuing on Port 1) and `4b` (`L704-719`: Port 0 strictly picks the global oldest ready `ready_p0` entry unless it issued on Port 1) MUST BOTH STILL HOLD for **Port 0**; only Port 1's second-oldest tie-break among non-Port-0-selected flex uops is relaxed to oldest-in-bank. No weakened assertion on Port 0 oldest-first priority or mutual exclusion (`sel_p0_idx != sel_p1_idx`) is ever permitted.
     - **MemIQ (`Port 2` Store/AMO/Fence/Load, `Port 3` Load-only):** Use parallel `age_q` oldest-ready select over `{all mem}` (Port 2) and `{loads}` (Port 3) with single-level conflict resolution; **decouple `free_count_o` / `mem_ready_o` (`fursoy_s1_mem_iq.sv:296-317`) from combinational `issue0_fire`/`issue1_fire`** by computing `slot_free[i] = !entries_q[i].valid` (matching `fursoy_s1_fp_iq.sv:171-178`, eliminating the `rob_head_i -> issue_fire -> free_count_o` path at `<0.1%` IPC cost).
  3. **Move `32:1` Payload Mux Across Existing `IS -> RF` Register Boundary (`0` Added Cycles):**
     - Currently `fursoy_s1_int_iq.sv` outputs the full `iq_entry_t` (`issue0_uop_o`/`issue1_uop_o`) combinationally after select, and `fursoy_s1_backend.sv:788-815` registers it into `rf0_uop_q`/`rf1_uop_q`.
     - Register the selected one-hot/index grant (`sel_p0_oh_q`/`sel_p1_oh_q`) at the IQ output or absorb the `rf0_uop_q`/`rf1_uop_q` flop directly inside the IQ read-out stage (with `is0_squashed`/`is1_squashed` gating preserved cleanly) so the `IS` stage does only `age_q` select and the `32:1` payload read/mux happens cleanly on the next cycle's `RF` budget (`0` added pipeline latency).

#### 3.1.2 `fursoy_s1_fma`, `fursoy_s1_vrat`, `fursoy_s1_hpm`, `fursoy_s1_fconv`
- **`fursoy_s1_fma` (`187.4 MHz`, `WNS = -3.337 ns`):** Replace the serial `for (int k = 78/162; k >= 0; k--)` LZC loops (`fursoy_s1_fma.sv:734-742,845-853`) with balanced binary-tree parallel-prefix LZCs (`lzc80` / `lzc164`, 7–8 logic levels). Unify SP completion to **Stage EX4** (matching DP's 4-cycle pipeline, removing SP rounding from Stage EX3) and register `wb_valid_o`/`wb_data_o`/`wb_fflags_o` cleanly after the output hold-FIFO mux (`fursoy_s1_fma.sv:1025-1055`). Because `fursoy_s1_backend.sv:1607-1670,1718` arbitrates Port 4 dynamically on `fma_out_valid`, this requires zero scheduler changes.
- **`fursoy_s1_vrat` (`391.8 MHz`, `WNS = -0.552 ns`, `9,429 MiB` Yosys RSS):**
  1. Replace the single-cycle combinational 32-bit popcount rank scan (`fursoy_s1_vrat.sv:107-156`) with the preferred **pre-ranked next-8 free-slot cache register derived from `fl_free_q`** (updated on `fl_free_q` mutations, preserving exact bitmap-based ARAT flush reconstruction and out-of-order `pold`/`pnew` reclamation). Any alternative checkpointed head-pointer free-FIFO MUST provably guarantee exact out-of-order flush and retirement reconstruction of `fl_free_q` without leaking or duplicating physical vector registers.
  2. Split the wide 128-entry ROB vector-rename metadata (`rob_meta_pnew_q[128]` / `rob_meta_pold_q[128]`, `17,120 DFFs`, `fursoy_s1_vrat.sv:92-96`) into a dedicated compact `fursoy_s1_vrat_meta` submodule (indexed by ROB slot, clean register/SRAM inference) so `fursoy_s1_vrat` clears `>= 500 MHz` with **`< 4 GiB` Yosys RSS**.
- **`fursoy_s1_hpm` (`402.4 MHz`, `WNS = -0.485 ns`):** Register `mispred_retiring` (`fursoy_s1_hpm.sv:198-208`) by 1 clock cycle before feeding `event_val` into the 64-bit `mhpmcounter` adders. CPI conservation predicates (`L152-158`) are completely unaffected.
- **`fursoy_s1_fconv` (`492.4 MHz`, `WNS = -0.031 ns`):** Rebalance the final rounding-increment / output-FIFO enqueue mux (`31 ps` shortfall) to clear `>= 525 MHz`.

#### 3.1.3 `fursoy_s1_lsu_queues` Structural Split & Decoupled SLF CAM
- **Verified Slice-2.5 Root Cause:** Unpacked `lq_q[16]` (`403b`) and `sq_q[16]` (`326b`) inside one monolithic `always_ff` (`fursoy_s1_lsu_queues.sv:355-356`) lower to `12,314` Yosys `$memwr/$mem2bits` nodes and time out (`>600 s`, `2,675 MiB`).
- **Required Microarchitecture:**
  1. Split into explicit submodules/arrays:
     - **Narrow Tag/Status CAM Arrays:** Packed `lq_meta_q` (`valid`, `pa_valid`, `pa[55:3]`, `byte_mask`, `rob_idx`, `sq_older_mask`, state bits) and `sq_meta_q` (`valid`, `pa_valid`, `data_valid`, `committed`, `pa[55:3]`, `byte_mask`, `rob_idx`).
     - **Indexed Data Payload Regfiles:** Separate `sq_data_q[SQ_DEPTH][63:0]` and `lq_result_q[LQ_DEPTH][63:0]` (plus `va`/`pc` cold-metadata arrays) accessed strictly by resolved slot index — never bundled in CAM loops.
  2. **Decoupled `2 × SQ_DEPTH` Store-to-Load Forwarding (SLF) CAM:** Instead of running an `LQ_DEPTH × SQ_DEPTH` (`16×16` -> `32×32`) all-pairs CAM every cycle, first pick up to **2 ready load issue candidates (`cand_slot0`, `cand_slot1`)** from `lq_meta_q` (via age-matrix / oldest-ready), then run **only 2 parallel `1 × SQ_DEPTH` SLF CAMs** against `sq_meta_q`! This guarantees O(`SQ_DEPTH`) area and `< 120 s` / `< 2 GiB` Yosys synthesis even when `LQ`/`SQ` expand in `S3A-M3`.

#### 3.1.4 Pipelined Vector Multiply (`fursoy_s1_core.sv:1859,2538`)
- Replace inline `VEC_VMUL: return (op2 * op1) & em;` (`fursoy_s1_core.sv:1859`) with a dedicated **3-stage pipelined Booth+Wallace vector lane multiplier** (instantiating the `S2.5-M1b` `fursoy_s1_multiplier` architecture across the active SIMD lane, driven by a dedicated `VEC_EXEC_MUL` beat state in `fursoy_s1_core.sv`'s vector FSM).
- Replace inline `vec_va_q <= vec_rs1_data + ({55'd0, vec_exec_q.vstart} * init_stride);` (`fursoy_s1_core.sv:2538`) with a bounded iterative shift-and-add (9-bit `vstart` -> at most 9 cycles when `vstart != 0`; 0 extra cycles fast-path when `vstart == 0`, which is >99.9% of instructions).
- Gate check: `0` unpipelined `*`, `$div`, or `$mod` cells across all production core/platform RTL.

---

### 3.2 `S3A-M2` — Synchronous 1-Cycle SRAM Macro Architecture (*Physical Freeze Gate*)
Target: Eliminate all flop-based bulk storage arrays, replace the unphysical 0-cycle combinational SRAM models with **real 1-cycle registered synchronous SRAM macros** (satisfying **Invariant I1** and **Invariant I4**), and close **`P0-1`**, **`P0-2`**, and **`P1-1`**.

#### 3.2.1 `fursoy_s1_l1d` + `fursoy_s1_lsu_queues` (`M1 -> M2` Pipeline, Closing `P0-1`, `P0-2`, `P1-1`)
- **Closing `P1-1` (Unphysical 6R/3W Blackbox at `fursoy_s1_l1d.sv:37-49`):**
  - Replace `fursoy_s1_l1d_bank_sram` (currently 6 concurrent read ports + 3 write ports) with **8 physically realistic 1RW (or 1R1W) synchronous SRAM banks** (`64 sets × 4 ways × 64b` per bank, plus **1R1W/1RW synchronous tag+MESI SRAM**):
    - **Normal Cycle (`M1`):** Up to 2 loads (`load0`, `load1`, hitting distinct banks or broadcasting identical DW) + 1 draining store (hitting a 3rd distinct bank) launch parallel set-indexed SRAM reads across all 4 ways (eliminating the Slice-2 serial `tag -> hit_way -> bank_sram` combinational chain).
    - **Arbitrated / Multi-Cycle Background Accesses (Zero Extra SRAM Ports):**
      - `snoop_dirty_read` (`S1` stage) claims the 8 banks exclusively for 1 cycle (already gated via `snoop_claims_banks`!).
      - `wbb_victim` read uses a 1-cycle arbitrated bank-read beat before allocating the victim into `wbb_q` (stalling demand loads for 1 cycle on dirty-victim miss only).
      - `ptw_snoop` (read-only dirty check) arbitrates a single idle bank slot (1–2 cycle latency on rare PTW-vs-L1D bank collision; `fursoy_s1_ptw` is already multi-cycle handshake-based).
- **1-Cycle Sync-SRAM Pipeline (`M1` Launch → `M2` Compare/Select/Bypass):**
  - **Stage `M1`:** `lsu_queues` issues `load0`/`load1` PA; L1D checks bank/snoop/MSHR hazards (`load0/1_accept`), latches `m2_l0_q`/`m2_l1_q` metadata, and launches 1-cycle sync tag + 4-way data SRAM reads.
  - **Stage `M2`:** Registered SRAM `Q` arrives; L1D evaluates 4-way tag compare, 4:1 way-mux, byte-align/sign-extend, and drives `load0_rsp_valid_o`/`load1_rsp_valid_o` (1 cycle after `load0/1_accept`).
  - **Direct L1D-Hit → `p2/p3_comp` Writeback Bypass:** To neutralize the `+1c` sync-SRAM L1D hit latency, bypass `l1d_load0/1_rsp_data_i` directly to `p2_comp`/`p3_comp` writeback in `fursoy_s1_lsu_queues.sv` on the `M2` cycle (simultaneously updating `lq_q[idx].completed <= 1'b1`), reclaiming the extra cycle that Slice-2 spent latching `lq_q.result_data` before WB arbitration!
- **Closing `P0-1` (AMO Response Mis-Routing under 1-Cycle L1D Pipeline):**
  - *Hazard:* In Slice-2 (`fursoy_s1_lsu_queues.sv:1989,2077`), `AMO_IDLE` checked `if (amo_cand_ready && l1d_load0_rsp_valid_i)` and normal loads checked `if (l1d_load0_rsp_valid_i && !amo_cand_ready)` assuming 0-cycle same-cycle response. Under a 1-cycle `M1 -> M2` L1D pipeline, an older normal load's `M2` response arriving on the cycle `amo_cand_ready` asserts would be misrouted into `AMO`, or the `AMO`'s `M2` response arriving 1 cycle later would be dropped or routed into `lq_q`!
  - *Mandatory Resolution:*
    1. Export `output logic load0_rsp_is_amo_o` from `fursoy_s1_l1d` (latched from `load0_req_is_amo_i` in `m2_l0_q`) to `fursoy_s1_lsu_queues`.
    2. Add an explicit **`AMO_WAIT_HIT`** state to `amo_state_q` (`AMO_IDLE -> AMO_WAIT_HIT -> {AMO_READY_COMP | AMO_WAIT_REFILL}`):
       - In `AMO_IDLE`, when `amo_cand_ready && l1d_load0_req_ready_i` fires `M1`, transition to `AMO_WAIT_HIT` (deasserting `amo_cand_ready` so `AMO` issues exactly once).
       - In `AMO_WAIT_HIT`, wait strictly for `l1d_load0_rsp_valid_i && l1d_load0_rsp_is_amo_i`: on hit, latch `amo_old_val_q`, compute `new_val`, and enter `AMO_READY_COMP`; on miss, enter `AMO_WAIT_REFILL`.
       - Normal load response capture (`fursoy_s1_lsu_queues.sv:2077`) gates strictly on `l1d_load0_rsp_valid_i && !l1d_load0_rsp_is_amo_i && !flush_valid_i`.
       - `atomic_irq_inhibit_o` remains asserted throughout `AMO_WAIT_HIT`, `AMO_WAIT_REFILL`, and `AMO_READY_COMP`, and `amo_line_lock_q` asserts in `M2` upon AMO `E/M` hit (with `snoop_req_ready_o = 0` from `M1` AMO accept through `AMO` store drain).
- **Closing `P0-2` (RVWMO Snoop-vs-In-Flight `M1->M2` Load Replay Window):**
  - *Hazard:* Slice-2's `snoop_lq_match` / `snoop_inflight_match` (`fursoy_s1_lsu_queues.sv:471-509`) and `snoop_hazard_load0/1` (`fursoy_s1_l1d.sv:1190-1197`) assume no load sits between L1D accept (`M1`) and L1D response (`M2`). If an invalidating snoop (`SNOOP_INV`/`SNOOP_GETM`) enters `S0` on the cycle a speculative load sits in `m2_l0_q`/`m2_l1_q`, that load read stale data in `M1` before invalidation and could complete in `M2` without triggering `lsu_violation_valid_o`, violating RVWMO `MP`/`LB`/`IRIW`!
  - *Mandatory Resolution (Defense in Depth):*
    1. **Inside `fursoy_s1_l1d` (`M2` Snoop-Collision Guard):** Compare `m2_l0_q.line_addr` and `m2_l1_q.line_addr` against both incoming `snoop_req_valid_i && snoop_do_inv` (entering `S0`) and registered `snoop_s0_valid_q && snoop_s0_do_inv_q`. If a matching invalidating snoop arrives while a load is in `M2`, assert `load0_rsp_snoop_killed_o` / `load1_rsp_snoop_killed_o` (forcing `load0/1_rsp_hit_o = 0` or flagging an immediate LQ replay).
    2. **Inside `fursoy_s1_lsu_queues` (`snoop_lq_match` Extension):** Track `lq_q[l].in_l1d_m2` (set on `M1` accept, cleared on `M2` response) and include `lq_q[l].in_l1d_m2` alongside `(completed || wb_done || forwarded)` in `snoop_lq_match[l]` (`fursoy_s1_lsu_queues.sv:471-474`) AND cover `load0/1_rsp_snoop_killed_i` in `snoop_inflight_match[l]` (`L494-501`). Any load whose line is invalidated while in `M1->M2` is guaranteed to trigger a precise ROB-head replay (`lsu_violation_valid_o`).

#### 3.2.2 `fursoy_s1_l1i` (F1-Launch VIPT Sync SRAM, RVC-Ready 128-bit / 2-Bank)
- Launch VIPT index `f0_pc_q[11:6]` into **1-cycle synchronous tag SRAM + 2×64-bit interleaved (128-bit effective) data SRAM** at the end of Stage `F1` (`0` added fetch latency!).
- SRAM `Q` arrives at the start of Stage `F2` aligned with registered `f2_pa_q`: perform 4-way tag compare + 4:1 way mux -> Stage `F3`.
- Add an **F2 output hold-register (`f2_sram_hold_q`)** capturing SRAM `Q` on the first stall cycle (`f2_hold`) so stalled `F2` never loses synchronous SRAM outputs.
- Serve NLP `cand_set` tag probes (`fursoy_s1_l1i.sv:242-250`) via either a dedicated 1R1W compact tag SRAM read port or idle-cycle arbitration (never adding combinational dual-read flops).
- Area target: drops `fursoy_s1_l1i` from `1,805.03 kGE` (`143,354 DFFs`) to `<= 250 kGE` logic (`-1,550+ kGE`).

#### 3.2.3 `fursoy_s2_l2` + `fursoy_s2_coherence_mgr` (Sync Tag + Directory + Data SRAM)
- Convert L2 `tag_arr`, `valid_arr`, `l2_dirty_arr`, `dir_state_arr`, `sharer_arr`, `owner_arr`, and `plru_arr` (`212,480 DFFs`, `3,269.96 kGE` at `fursoy_s2_l2.sv:118-152,345-427`) AND `u_data_sram` (`fursoy_s2_l2.sv:177-189`) to **1-cycle synchronous 1R1W SRAM macros** (1 read port for `Stage C1`, 1 arbitrated write port merging `upd0`/`upd1` with C1 bypass or 2-bank interleaving).
- Pipeline strategy: **Launch L2 tag/dir/data SRAM read from `c0_grant_addr[8:0]` at the end of Stage `C0`** (with a 1-cycle stall or register bypass if `c0_grant_addr[8:0]` matches an active `c2_upd0_set` write in flight) — achieving **`0` added L2 hit cycles** while meeting `>= 500 MHz` under `tCQ = 1.00 ns`. (If `C0 -> SRAM` capture margin is tight, insert a clean `C1a -> C1b` pipeline register at `+1c` L2 hit latency.)
- Area target: drops `fursoy_s2_coherence_mgr` inclusive-of-L2 from `3,831.60 kGE` to **`<= 950 kGE`** (`>= 75%` reduction).

#### 3.2.4 `fursoy_s1_bpu` (Sync SRAM BTB/TAGE + Flop uBTB + Pointer-RAS + RVC Hooks)
- **Eliminate `15.1 GiB` Yosys OOM (`fursoy_s1_bpu.sv:159,249-250,362-376`):**
  1. Move **BTB** (`btb_array`) and **TAGE tables** (`t0..t4_table`) into **1-cycle synchronous 1R1W SRAM macros** launched on `next_fetch_pc` at end of `F0` (prediction ready in `F1`, with 1-cycle `F1` override if taken).
  2. Add a tiny **16-to-32-entry flop micro-BTB (`uBTB`)** queried in `F0` for **0-cycle next-line taken redirects** on hot loops (overridden cleanly in `F1` by the backing SRAM BTB+TAGE if they disagree, matching `CPU_MASTER_PLAN.md:94`).
  3. **Replace 49,584-DFF Full-RAS Copies (`fursoy_s1_bpu.sv:249-250`):** Replace `ras_chkpt_table[32]` (`32 × 1,033b`) and `chkpt_ras_table[16]` (`16 × 1,033b`) with a single **pointer + TOS-undo RAS** (16→32-entry circular RAS array + per-checkpoint `{tos_ptr, depth, saved_tos_entry}` = `~74` bits/checkpoint × 48 = `3,552` DFFs, reclaiming **`~46,000 DFFs` / `~260 kGE`**!).
  4. **RVC Hooks (Invariant I4):** Each BTB entry carries a `2`/`3`-bit halfword-slot offset (`PC[2:1]` or `PC[3:1]`) + `is_rvc` flag (`0` in `Slice-3A`, activated in `S3B-M1`).

#### 3.2.5 `fursoy_s1_vrf` (Banked 1-Cycle Sync SRAM)
- Convert `64 × 256b` flop `fursoy_s1_vrf` (`332.37 kGE`, `16,384 DFFs`) into **4 banked 1-cycle synchronous SRAM macros** (`64 × 64b` per bank). Align the `fursoy_s1_core.sv` vector FSM read-issue beat with the 1-cycle registered VRF output (reclaiming `~280 kGE` / `~15k DFFs`).

---

### 3.3 `S3A-M3` — HPM-Attributed 2-Wide IPC Upgrades & 50-Cycle DRAM Sweep (*`Slice-3A` Freeze*)
- **Mandatory Pre-Upgrade HPM Sub-Stall Attribution Gate:**
  - Before sizing ANY rename/LSU capacity change in `S3A-M3`, run a read-only HPM diagnostic sweep on the `S3A-M2` frozen RTL across `CoreMark` and `Embench-IoT` (specifically `tarfind`, `ud`, `xgboost`, `qrduino`, `huffbench`, `sglib-combined`), dumping exact per-resource stall counts from `fursoy_s1_hpm.sv:236-290`:
    - `ev_stall_rob_full` (`0x14`), `ev_stall_intiq_full` (`0x15`), `ev_stall_memiq_full` (`0x16`), `ev_stall_lq_full` (`0x17`), `ev_stall_sq_full` (`0x18`), `ev_stall_chkpt_full` (`0x19`), `ev_stall_freelist` (`0x48`), `ev_fp_rename_stall` (`0x3C`), `ev_stall_serialize` (`0x4A`), plus the **dual-store dispatch serialization** at `rtl/core/fursoy_s1_lsu.sv:371,501` (`(!uop1_is_store || (!uop0_v_store && sq_ready[0]))`, single `r5_paddr_o` store-data PRF read port).
  - Commit the HPM sub-stall JSON breakdown as part of the `S3A-M3` evidence artifact; every rename/LSU resize MUST cite its exact HPM stall-cycle share!
- **Targeted 2-Wide Upgrades:**
  1. **SRAM BPU Scaling:** Scale SRAM BTB to **2K entries (4-way, 512 sets)**, upgrade TAGE to **6 tagged tables + base (`T0..T6`, geometric history up to `256b`)**, expand pointer-RAS to **32 entries**, and scale IBP to **256 entries** (directly attacking `C_br_recover`: `xgboost 31.9%`, `qrduino 27.7%`, `huffbench 20.0%`, `sglib-combined 18.9%`).
  2. **Coherence-Safe L1D Stride Prefetcher:** Add a 16-entry PC-indexed stride prefetcher issuing low-priority `COH_GETS` prefetches into a dedicated/idle L1D MSHR slot (strictly same-4KiB-page bounded, aborted on `SFENCE.VMA`/trap/unmapped PMA, zero coherence protocol changes).
  3. **HPM-Justified Rename/LSU Upgrades:** Based on the HPM gate, apply only empirically justified expansions (candidates: `LQ=24` or `32`, `SQ=24` or `32`, `MSHR=6` or `8`, `NUM_CHECKPOINTS=24` or `32`, `FPRF=96`, and/or dual-store dispatch via `r5`+`r7` if dual-store serialization proves dominant in `tarfind`/`CoreMark`).
  4. **Benchmark Methodology Fixes (`S2.5-M3a P2-1` & `P2-2`):**
     - Standardize `CoreMark` `N=1, 2, 4` on identical **`MEM_MALLOC`** (while also reporting `N=1 MEM_STACK` for exact apples-to-apples Slice-2.5 comparison).
     - Add an optional **realistic 50-cycle DRAM latency model** (`+DRAM_LATENCY_CYC=50`) in the Verilator TB alongside the 2-cycle baseline so `STREAM FP64` and `CoreMark` report both apples-to-apples 2-cycle A/B and realistic main-memory latency sensitivity.

---

## 4. Slice-3B Subsystem Specifications (`S3B-M1` .. `S3B-M3`)

### 4.1 `S3B-M1` — `RVC` (`C` + `Zcd` 16-bit Compressed Instructions)
- **Fetch & Alignment (`fursoy_s1_frontend.sv`, `fursoy_s1_l1i.sv`):**
  - Replace fixed 8B/4B `seq_next_pc` (`fursoy_s1_frontend.sv:364-366`) and fixed 2×32b F3 slot extraction (`fursoy_s1_frontend.sv:779-788`) with a **16-bit parcel aligner** consuming the `S3A-M2` 128-bit (8×16b parcel) L1I fetch block (`PC[3:1]` or `PC[2:1]` start offset) and emitting up to **2 aligned instructions/cycle** (`16b` if `parcel[1:0] != 2'b11`, `32b` if `parcel[1:0] == 2'b11`) into `fursoy_s1_fetch_queue`.
  - **Cross-Line (`PA[5:1] == 5'h1f`) & Cross-Page (`VA[11:1] == 11'h7ff`) Split-Fetch Accumulator:** When the last 16-bit parcel of a cache line or 4 KiB page has `parcel[1:0] == 2'b11` (lower half of a 32-bit instruction), latch `{low16, start_pc, bpu_meta}` into a 1-entry `split_hold_q` register and fetch the sequential line/page (`start_pc + 2`).
    - If the upper half's fetch succeeds, reassemble `{high16, low16}` with `entry.pc = start_pc`, `entry.is_rvc = 1'b0`.
    - **Precise Cross-Page Fault Semantics:** If the upper half (`start_pc + 2`) hits an ITLB Page Fault (`cause 12`) or PMP/bus Access Fault (`cause 1`), emit a single faulting fetch entry with **`epc = start_pc`** and **`fault_addr` (`mtval`/`stval`) `= start_pc + 2`** (fixing `fursoy_s1_csr.sv:911,933`, which currently overwrites `mtval/stval <= retire_exc_pc_i` for causes `1`/`12` — MUST use `retire_exc_val_i` so `tval = PC + 2` is preserved!).
  - Extend Stage `F3` early-JAL checker (`fursoy_s1_frontend.sv:791-814`) to cover `C.J` (`16b`), and preserve raw 16-bit encodings (`{48'd0, inst16}`) for illegal-instruction `mtval`/`stval` (`cause 2`).
- **Decode (`fursoy_s1_decode.sv`):** Insert a pure combinational **RVC `C` + `Zcd` expander** (`C.ADDI4SPN`, `C.FLD`/`C.FSD`, `C.LW`/`C.LD`/`C.SW`/`C.SD`, `C.ADDI`/`C.ADDIW`/`C.LI`/`C.ADDI16SP`/`C.LUI`, `C.SRLI`/`C.SRAI`/`C.ANDI`/`C.SUB`/`C.XOR`/`C.OR`/`C.AND`/`C.SUBW`/`C.ADDW`, `C.J`, `C.BEQZ`/`C.BNEZ`, `C.SLLI`, `C.FLDSP`/`C.FSDSP`, `C.LWSP`/`C.LDSP`/`C.SWSP`/`C.SDSP`, `C.JR`/`C.MV`/`C.EBREAK`/`C.JALR`/`C.ADD`, trapping all reserved/HINT-illegal encodings such as `16'h0000` and `C.ADDI16SP nzimm=0` cleanly with `cause 2` and raw `16b` `tval`).
- **Branch Unit, Backend, BPU & CSRs:**
  - `fursoy_s1_branch_unit.sv:71,89,158-176`: Add `input logic is_rvc_i`; replace hardcoded `add_b[1] = 64'd4` with `is_rvc_i ? 64'd2 : 64'd4` for both link register (`JAL`/`JALR`/`C.JALR`) and not-taken fall-through target.
  - `fursoy_s1_backend.sv:1041-1044`: Disable `target_misaligned` (`cause 0`) on 2-byte targets (`br_actual_target[1:0] == 2'b10`) when `RVC` (`IALIGN = 16`) is enabled (`target_misaligned = br_actual_target[0]`, always `0` for valid targets).
  - `fursoy_s1_bpu.sv:573,579,589,595`: Update RAS push return address from `commit_pc + 64'd4` to `commit_pc + (commit_is_rvc ? 64'd2 : 64'd4)`, and activate the `S3A-M2` BTB halfword-slot offset field.
  - `fursoy_s1_csr.sv:1142,1166,1231,1233`: Change `mepc_q` and `sepc_q` write masks from `{write_val[63:2], 2'b00}` to **`{write_val[63:1], 1'b0}`** so bit `[1]` is writable per RV64C Privileged Spec.

### 4.2 `S3B-M2` — 16-Entry Pre-Decoded `PMP`, `misa`, `Sstc` & `Zicboz`
- **16-Entry Pre-Decoded `PMP` (Invariant I5, `docs/architecture/pmp-v1.md`):**
  - Instantiate `fursoy_s1_pmp` (derived from frozen `rtl/core/fursoy_s0_pmp.sv`) inside `fursoy_s1_csr.sv`, exposing M-mode-only `pmpcfg0` (`0x3a0`), `pmpcfg2` (`0x3a2`), and `pmpaddr0..15` (`0x3b0..0x3bf`); odd `pmpcfg1`/`pmpcfg3` raise illegal instruction (`cause 2`). Writes to any PMP CSR serialize and flush the pipeline (updating pre-decoded `{base_addr[55:0], end_addr[55:0], mode, r, w, x, l}` registers on retirement).
  - Instantiate parallel pre-decoded `fursoy_s1_pmp_check` engines (each receiving `priv`, `pa[55:0]`, a **7-bit byte length** `len_bytes` supporting **`1/2/4/8/64B`** [`3'd6 -> 7'd64`], and `op_type` [`FETCH`/`LOAD`/`STORE`/`AMO`]):
    1. **Two-Tier IFetch PMP Enforcement (`F2`/`F3` across the 128-bit `L1I` Fetch Block):**
       - *(a) Fetch-Block Refill & NLP Gate (`F2`):* Evaluate demand `f2_pa_q` (`len_bytes = 7'd2`, `priv_mode_i`, `FETCH`) in parallel with `L1I` tag/data SRAM read to gate `L1I` MSHR bus refills and NLP prefetches (preventing speculative memory fetches into denied PMP regions).
       - *(b) Per-Instruction / Per-Parcel Check (`F2`/`F3`):* Evaluate pre-decoded PMP permissions over the exact `2B`/`4B` physical span of each emitted instruction (`inst0`, `inst1`, up to 2/cycle — or via per-halfword parcel masks evaluated in `F2`/`F3` across the 128-bit block) so that:
         * An allowed instruction at `f2_pa_q` followed by a denied `NA4`/`TOR` region at `f2_pa_q + 2` or `f2_pa_q + 4` faults precisely on the second instruction (`cause 1`, never skipped).
         * A 32-bit instruction straddling a 4-byte PMP boundary where `[PC, PC+1]` is allowed and `[PC+2, PC+3]` is denied faults precisely with **`epc = PC`**, **`mtval`/`stval = PC + 2`** (matching §4.1's cross-page split-fetch fault semantics).
         * Instructions following a taken branch/jump within the same 128-bit fetch block are masked prior to Fetch Queue enqueue and never trigger spurious false-positive PMP faults.
    2. **Load/Store/AMO/`cbo.zero` Port 0 & Port 1 (`M1` in parallel with `L1D` tag/data SRAM read):** Uses `dtlb_pa`, effective data privilege (`MPRV`/`MPP`), exact 7-bit `len_bytes` (`1/2/4/8B` for scalar loads/stores/AMOs; **`64B`** over `[PA & ~63, (PA & ~63) + 63]` for `cbo.zero` to detect any `< 64B` `NA4`/`TOR`/`NAPOT` partial overlap), and `OP_AMO` requiring `R && W`; denial raises Load/Store/AMO Access Fault (`cause 5/7`) with zero L1D/MMIO mutation.
    3. **PTW (`PTW_REQ_MEM` in `fursoy_s1_ptw.sv:324-334`):** Evaluates `active_pte_addr` (`len_bytes = 7'd8`, `LOAD`, `S-mode` effective privilege). On PMP (or unmapped PMA) denial, suppresses `mem_req_valid_o <= 1'b0` and sets **`rsp_access_fault_q <= 1'b1`, `rsp_page_fault_q <= 1'b0`** (`cause 1/5/7`), eliminating the Slice-2 page-fault misclassification and preventing PTW bus deadlock.
  - Delete the hardcoded `[0x8000_0000, 0x8020_0000)` `l1i_pmp_deny` hack at `rtl/platform/fursoy_s2_soc.sv:353-355,522-524`.
- **Truthful Non-Zero `misa` (Invariant I2):** Update `rtl/core/fursoy_s1_csr.sv:406` from `64'd0` to **`64'h8000_0000_0014_112D`** (`MXL=2`, `I|M|A|F|D|C|S|U`, `V=0`), read-only WARL (writes ignored without trap).
- **`Sstc` (`stimecmp` CSR `0x14D`):**
  - Extend `menvcfg_q` (`12'h30A`, `fursoy_s1_csr.sv:1140`) to support bit `63` (`STCE`, reset `0`).
  - Add 64-bit `stimecmp_q` (`12'h14D`, reset `64'hFFFF_FFFF_FFFF_FFFF`); S-mode read/write permitted iff `menvcfg_q[63] && mcounteren_q[1]` (otherwise illegal instruction `cause 2`; M-mode always permitted).
  - Wire existing `mtime_i` into `fursoy_s1_csr.sv` and register `sstc_stip_q <= (mtime_i >= stimecmp_q)` (mirroring `fursoy_s2_clint`'s registered comparator for `500 MHz` timing!).
  - Drive `mip_val[5] = menvcfg_q[63] ? sstc_stip_q : mip_q[5]` (`fursoy_s1_csr.sv:273`); when `menvcfg_q[63] == 1`, `mip.STIP`/`sip.STIP` are read-only hardware-driven.
- **`Zicboz` (`cbo.zero`):**
  - Enable `menvcfg.CBZE` (**bit `7`**, `64'h80`) and `senvcfg.CBZE` (**bit `7`**, `64'h80`) in `fursoy_s1_csr.sv:1140,1164`.
  - Decode `cbo.zero` (`opcode = 7'b0001111`, `funct3 = 3'b010`, `imm12 = 12'h004`, `rd = 0`) in `fursoy_s1_decode.sv` (trapping with `cause 2` if `CBZE == 0` in `menvcfg`/`senvcfg` for current S/U privilege).
  - Execute serialized at ROB head (reusing `MEM_SQ` / `AMO`-style ROB-head path) with four mandatory architectural rules:
    1. **64B Translation & PMP Width:** Translate `rs1` via DTLB (store permission: `W=1, A=1, D=1`) and evaluate `fursoy_s1_pmp_check` with `len_bytes = 7'd64` over the aligned 64-byte block `[PA & ~63, (PA & ~63) + 63]` (denying any partial overlap with `< 64B` `NA4`/`TOR`/`NAPOT` regions).
    2. **Non-DRAM / MMIO PMA:** `cbo.zero` targeting unmapped or non-cacheable MMIO physical addresses MUST raise **Store/AMO Access Fault (`cause 7`)** without issuing any MMIO or cache write.
    3. **Faulting `mtval`/`stval` (Empirically Verified vs. `sail-riscv v0.16`):** On any `cbo.zero` Store/AMO Page Fault (`cause 15`) or Store/AMO Access Fault (`cause 7`, including unmapped PMA, PMP full-denial, and PMP 64B partial-overlap), **`mtval`/`stval` MUST capture the raw unaligned `rs1` virtual address** (never `rs1 & ~64'h3F`), matching verified `sail-riscv v0.16` golden traces (`0x50000023` PMA, `0x80003005` PMP partial-overlap, `0x80003053` PMP full-denial, `0x00001023` Sv39 page fault).
    4. **Cache Zeroing & LR/SC Reservation Invalidation:** Acquire `MESI_M` via `COH_GETM`/`COH_UPGRADE`, zero all 8 doublewords (64 bytes) atomically in L1D, and invalidate any matching 64B-granule LR/SC reservation on **both remote harts** (via `COH_GETM`/`SNOOP_INV`) **and the executing hart's own local `res_valid_q`** (`rtl/core/fursoy_s1_lsu_queues.sv:363`).

### 4.3 `S3B-M3` — Upstream OpenSBI `fw_jump`, UART RX, Coherent `VirtIO-blk` DMA & Linux 6.6 `RV64GC` (*`Slice-3B` Freeze*)
- **UART RX 16-Byte FIFO (`rtl/platform/fursoy_s0_uart.sv`):**
  - Add `input logic rx_valid_i`, `input logic [7:0] rx_data_i`, `output logic rx_ready_o` and a 16-entry circular RX FIFO.
  - Implement `RBR` read (`0x000`, `DLAB=0`, pops FIFO), `LSR[0]` (`DR = !rx_empty`, `L110` becomes `{1'b0, 1'b1, 1'b1, 4'b0, !rx_empty}`), `IER[0]` (`ERBFI`), and `IIR` priority (`0x04` RX Data Available > `0x02` THRE > `0x01` none; `irq_o = (ier_q[0] && !rx_empty) || (ier_q[1] && thrempty_irq_pending_q)`). Preserve all 4 existing TX safety assertions (`L215-240`).
- **`VirtIO-blk` MMIO (`0x1000_1000`, 4 KiB, PLIC IRQ 2) + Coherent Directory DMA (Invariant I3):**
  - Add 4th slave `TGT_VIRTIO` (`64'h0000_0000_1000_1000 .. 64'h0000_0000_1000_1FFF`) to `rtl/platform/fursoy_s2_mmio_xbar.sv:19,81,91-96,145-148` and wire `virtio_irq` to `plic_irq_sources[2]` at `rtl/platform/fursoy_s2_soc.sv:285`.
  - Implement VirtIO MMIO v2 (`magic = 0x74726976`, `version = 2`, `device_id = 2` [block], `VIRTIO_F_VERSION_1`) controller in `rtl/platform/fursoy_s3_virtio_blk.sv` backed by a Verilator host disk-image bridge (ext4 image).
  - **Coherent DMA Port on `fursoy_s2_coherence_mgr`:** Add a single serialized coherent DMA master port (`dma_req_{valid,write,addr[49:0],wdata[511:0],wstrb[63:0],ready}`, `dma_rsp_{valid,rdata[511:0],error}`) arbitrated in Stage `C0` alongside hart ports:
    - **`SRC_DMA_RD`:** Issues `COH_GETS_NC` (snoops any `MESI_M` owner L1D, reads coherent 64B line from owner/L2/DRAM without adding DMA to `sharer_vec`). Out-of-range / non-DRAM `dma_req_addr` returns `dma_rsp_error = 1` without mutating L2/directory state.
    - **`SRC_DMA_WR` (Mandatory 4-Rule Coherence Truth Table — Partial & Full `wstrb`):**

      | Case | L2 / Directory State & `wstrb` | Mandatory `fursoy_s2_coherence_mgr` Action |
      | :--- | :--- | :--- |
      | **Rule 1** | **L2 Miss + Partial `wstrb`** (`wstrb != 64'hFFFF_FFFF_FFFF_FFFF`, e.g., 1B/2B/8B VirtIO ring/status write) | Mandatory **Read-Modify-Write**: evict dirty victim if needed → `DMSHR_DRAM_RD` fetches authoritative 64B line from DRAM → merge `wstrb` bytes → install merged line in L2 (`l2_dirty = 1`, `dir_state = DIR_I`, `sharer_vec = 0`) or write back merged 64B line to DRAM. Never corrupt adjacent non-`wstrb` bytes. |
      | **Rule 2** | **L2 Hit + `DIR_M`/`DIR_E` Owner + Partial `wstrb`** | MUST strictly issue **`SNOOP_GETM`** (never `SNOOP_INV`) on `VC1` to retrieve dirty non-overwritten bytes from the owner's L1D before merging `wstrb` into L2 (`l2_dirty = 1`, `dir_state = DIR_I`, `sharer_vec = 0`). **`SNOOP_INV`** is permitted **only** for `DIR_S` sharers or full-line overwrites (`wstrb == 64'hFFFF_FFFF_FFFF_FFFF`) where all 64 bytes are replaced. |
      | **Rule 3** | **All Valid `SRC_DMA_WR` Completions** (Hit or Miss, Partial or Full) | MUST assert **`l1i_inval_valid_o`** / **`l1i_inval_addr_o`** (matching `PutM`/`GETM` at `rtl/platform/fursoy_s2_coherence_mgr.sv:616,685,846-848`) so executable pages/modules DMA'd from ext4 never hit stale `L1I` lines. |
      | **Rule 4** | **Out-of-Range / Non-DRAM `dma_req_addr`** | MUST return **`dma_rsp_error = 1`** cleanly without mutating L2, directory, or issuing DRAM/snoop traffic. |

    - Verified at `>= 500 MHz` and continuously checked by `S2SwmrScoreboard` under concurrent multi-hart CPU-vs-DMA stress (including partial-line `DIR_M` RMW and DMA-into-code-page `L1I` invalidation).
- **Unmodified Upstream OpenSBI `fw_jump` & Mainline Linux 6.6+ `RV64GC`:**
  - Retire custom `software/firmware/fursoy_s2_sbi_*` in favor of pinned unmodified upstream **OpenSBI `fw_jump`** (`PLATFORM=generic`, FDT-driven discovery of `clint`, `plic`, `ns16550a` UART, `virtio_mmio` with `dma-coherent;`, and `cpus` with `riscv,isa-extensions = "i","m","a","f","d","c","zba","zbb","zicsr","zifencei","zicboz","sstc"`).
  - Rebuild mainline Linux 6.6+ with **`CONFIG_RISCV_ISA_C=y`**, `CONFIG_SMP=y`, `CONFIG_FPU=y`, `CONFIG_RISCV_TIMER=y` (`Sstc` active), `CONFIG_VIRTIO_MMIO=y`, `CONFIG_VIRTIO_BLK=y`, `CONFIG_EXT4_FS=y`, and `CONFIG_SERIAL_8250=y` (RX enabled).

---

## 5. Authoritative Milestone Exit Gates & Verification Matrix

All `6` milestones must satisfy **zero-trust independent `REVIEWER AI` signoff** before freezing. Every JSON evidence artifact MUST record exact `rtl_sha256`, git SHA, tool versions, seeds, and commands.

| Milestone | Core Scope | Hard Measurable Exit Gates (Must ALL Pass) |
| :--- | :--- | :--- |
| **`S3A-M1`**<br>500 MHz Logic Closure & LSQ/RVV Hardening | `int_iq`, `mem_iq`, `fp_iq`, `vec_iq`, `fma`, `vrat`, `hpm`, `fconv`, split `lsu_queues`, pipelined RVV `*`. | • **`36/37`** core leaf blocks (all except pre-SRAM `bpu`) **PASS `>= 500 MHz`** (`WNS >= 0.000 ns`, `0` false/multicycle, `0` Warning 1216/441).<br>• `fursoy_s1_lsu_queues` synthesizes in **`< 120 s`** and **`< 2 GiB` RSS**; `fursoy_s1_vrat` **`< 4 GiB` RSS**.<br>• `0` `$div`/`$mod` cells and `0` unpipelined behavioral `*` in production RTL.<br>• Non-regression: `RISCOF 245/245`, `158k` Sail fuzz `0` mismatches, full `S1` + `S2-M1..M3` + `s2_mmio_irq_stress` PASS; CoreMark/Embench IPC delta `<= 1.0%`. |
| **`S3A-M2`**<br>1-Cycle Sync SRAM Macros<br>*(Physical Freeze)* | Sync SRAMs for `l1i` (128b/2-bank RVC-ready), `l1d` (`M1->M2` + `AMO_WAIT_HIT` + M2 snoop guard + realistic 1RW/1R1W banks), `l2`/`coherence_mgr`, `bpu` (uBTB + pointer-RAS + RVC slot), `vrf`. | • **`37/37` core + `6/6` uncore blocks PASS `>= 500 MHz`** under registered sync SRAM Liberty (`tCQ = 1.00 ns`, `tSetup = 0.20 ns`, `0` timeouts, `0` W1216/W441).<br>• **Invariant I1 audit:** `0` combinational 0-cycle SRAM shortcuts in Verilator behavioral models.<br>• **Area & RAM Gates:** Characterized single-core leaf area **`<= 3,850 kGE`** (target **`<= 3,550 kGE`** with L1D tag SRAM; down from `5,373.87 kGE`); `coherence_mgr` inclusive **`<= 950 kGE`** (down from `3,831.60 kGE`); peak Yosys RSS **`< 8 GiB`** across all 43 blocks.<br>• **Correctness:** `10k` RVWMO litmus (`N=2, 4`): `0` forbidden, `0` `S2SwmrScoreboard` violations; directed **`P0-1` AMO-vs-load-M2** and **`P0-2` M2-snoop-collision** regression tests PASS; `RISCOF 245/245` + `158k` Sail fuzz PASS. |
| **`S3A-M3`**<br>HPM-Driven 2-Wide IPC & 50-Cyc DRAM<br>*(**`Slice-3A` Freeze**)* | Pre-upgrade HPM sub-stall audit, 2K 4-way BTB + 6-table TAGE + 32-RAS + 256-IBP, L1D stride prefetcher, HPM-justified rename/LSU upgrades, 50-cyc DRAM TB mode. | • Pre-upgrade HPM sub-stall attribution report committed (`CoreMark` + `Embench-IoT`).<br>• **`37/37` + `6/6` `>= 500 MHz`** preserved.<br>• **A/B Benchmark Gates (2-cyc DRAM, `0` CPI conservation errors):** Embench-IoT `19/19` geomean IPC **`>= 1.38`** (stretch **`>= 1.42`**; vs `1.2874`), `xgboost >= 0.80` (vs `0.66`), `tarfind >= 0.90` (vs `0.72`); CoreMark S1 **`>= 3.85 CM/MHz`** (stretch **`>= 4.00`**; vs `3.7748`), matched `MEM_MALLOC` SMP scaling `N=1->4 >= 3.85×`.<br>• 50-cyc DRAM latency baseline recorded on `STREAM FP64` + `CoreMark` (`Solution Validates`).<br>• `10k` litmus (`N=2, 4`) + Linux 6.6.50 `CONFIG_FPU=y` SMP (`N=2, 4`) non-regression PASS. |
| **`S3B-M1`**<br>`RVC` (`C` + `Zcd`) | 16-bit parcel aligner, cross-line/cross-page split-fetch accumulator, RVC expander, `PC+2`/`PC+4`, `mepc[1]`/`sepc[1]`, cause-0 2B update. | • **`RISCOF 296/296`** (`100%`: baseline `245` + `45 C` + `4 D_Zcd` + `2 privilege/misalign1-c*`, `hw_data_misaligned_support = false`).<br>• Extended 20-seed Sail lockstep fuzzer (RVC enabled): **`>= 200,000` retired insts, `0` mismatches**.<br>• Directed tests PASS: cross-line 32b fetch, cross-page 32b split-fetch fault (`epc = PC`, `tval = PC + 2`), 16b/32b illegal `mtval`, `C.JALR` link `PC + 2`, `mepc[1]`/`sepc[1]` RW.<br>• Embench/Linux `.text` code-size reduction **`>= 20%`**; **`37/37` `>= 500 MHz`** preserved. |
| **`S3B-M2`**<br>`PMP` + `misa` + `Sstc` + `Zicboz` | 16-entry pre-decoded PMP (ITLB/DTLB/PTW), `misa = 64'h8000_0000_0014_112D` (`V=0`), `Sstc` (`stimecmp`), `Zicboz` (`cbo.zero`), remove SoC PMP hack. | • **`RISCOF 371/371`** (`100%`: `296` + `70 pmp` + `4 vm_pmp Sv39` + `1 CMO/cbo.zero`).<br>• Directed & Sail co-sim tests PASS: PMP TOR/NA4/NAPOT/Lock/TOR-predecessor-lock/M-bypass/partial-overlap/PTW-Access-Fault (`cause 1/5/7`, bus suppressed), `Sstc` `menvcfg.STCE` + `mcounteren.TM` + hardware `mip[5]`, `misa.V == 0`, `cbo.zero` SMP coherence.<br>• Modified `csr`/`itlb`/`dtlb`/`ptw`/`l1i`/`l1d`/`coherence_mgr` **`>= 500 MHz`**.<br>• `10k` RVWMO litmus (`N=2, 4`) PASS (`0` forbidden, `0` SWMR violations). |
| **`S3B-M3`**<br>OpenSBI + `VirtIO-blk` + Linux `RV64GC`<br>*(**`Slice-3B` Freeze**)* | UART RX FIFO, `VirtIO-blk` MMIO + coherent DMA on `coherence_mgr`, upstream OpenSBI `fw_jump`, Linux 6.6+ `RV64GC` + ext4 RW. | • Coherent DMA `fursoy_s2_coherence_mgr` **`>= 500 MHz`** + `S2SwmrScoreboard` DMA-vs-CPU stress (`0` SWMR/inclusion/data violations).<br>• Unmodified upstream **OpenSBI `fw_jump`** (SBI v2.0 `Base`/`Timer`/`IPI`/`RFENCE`/`HSM`/`SRST` parity) + mainline **Linux 6.6+ `RV64GC`** (`CONFIG_RISCV_ISA_C=y`, `CONFIG_SMP=y`, `CONFIG_FPU=y`, `Sstc` active) boots cleanly on **`N=2` and `N=4`** (`0` panics/oops/RCU/SBI errors, FPU migration stress PASS).<br>• UART RX FIFO echo + IRQ PASS; `VirtIO-blk` ext4 RW write/sync/remount checksum persistence PASS.<br>• `S1-M9` non-regression PASS, full `37/37 + 6/6` OpenSTA + RV64GC benchmark A/B report + updated `docs/requirements/isa-platform.csv` closed. |

---

## 6. Local Compute & Regression Turnaround Budget (`16` Threads / `15.5 GiB` RAM WSL2)

All six milestones are explicitly bounded for deterministic local execution on the project WSL2 host (`16` logical CPUs, `15,863 MiB` RAM):
- **Fast Per-Commit Gates (`< 10 min`):** Verilator lint (`< 30 s`), `RISCOF` (`245` → `371` tests: `~4.5–7 min`), `200k`-inst Sail lockstep fuzzer (`~4–5 min`), directed `P0`/`P1` unit suites (`< 2 min`), targeted OpenSTA per modified leaf block (`< 3 min`, `< 4 GiB` RSS).
- **Overnight Milestone Freeze Gates (`12–16 h`):** `10k`-iter RVWMO litmus (`N=2` ~`5 h`, `N=4` ~`14–16 h`, `< 350 MiB` RSS), mainline Linux 6.6+ `RV64GC` SMP+FPU+VirtIO boot (`N=2` ~`5 h`, `N=4` ~`14–16 h`, `< 350 MiB` RSS), full `43`-block sequential Nangate45 OpenSTA sweep (`~45–60 min`, peak RSS `< 8 GiB` after `S3A-M2`).
- **Why 4-Wide and `N=8` Remain Deferred to Slice-4:** Both would push local `N=4`/`N=8` Linux/litmus turnaround past `24–45 h` and risk `12–16+ GiB` Yosys OOM on 4-wide `ROB256`/`PRF256`. Slice-3 freezes a clean, timing-closed `500 MHz` SRAM-backed `RV64GC` SMP server core first.

---

## 7. Signoff Checklist (For Independent `REVIEWER AI` Audit)

Before transitioning this document from `v1.0-DRAFT` to `FROZEN` and starting `S3A-M1` RTL work, `REVIEWER AI` should verify:
1. All `4` **`P0`** hazards are structurally closed: `P0-1` (`AMO_WAIT_HIT` + `load0_rsp_is_amo_o`), `P0-2` (`M1->M2` snoop-collision guard + `lq_q.in_l1d_m2` replay), `P0-3` (behavioral/physical sync-SRAM parity, Invariant I1), `P0-4` (coherent DMA via `fursoy_s2_coherence_mgr` + `S2SwmrScoreboard`, Invariant I3).
2. All `6` **`P1`** hazards are structurally closed: `P1-1` (realistic 1RW/1R1W L1D SRAM banks replacing 6R/3W blackbox), `P1-2` (RVC-ready 128b L1I + BTB halfword-slot + pointer-RAS locked in `S3A-M2`, Invariant I4), `P1-3` (pre-decoded pipelined PMP + `req_size_i` + PTW Access Fault fix + removal of `fursoy_s2_soc.sv:353,522` hack, Invariant I5), `P1-4` (pre-upgrade HPM sub-stall attribution gate before `S3A-M3` rename/LSU sizing), `P1-5` (`misa.V == 0` truthfulness, `misa = 64'h8000_0000_0014_112D`, Invariant I2), `P1-6` (explicit IQ oldest-selection & Phase B4 assertion contract at `fursoy_s1_int_iq.sv:690-719`, §3.1.1).
3. All quantitative gates (`RISCOF 245 -> 296 -> 371`, core area `<= 3,850` / `<= 3,550 kGE`, `coherence_mgr <= 950 kGE`, `37/37 + 6/6 >= 500 MHz`, Embench `>= 1.38`, CoreMark `>= 3.85`) are unambiguous, verifiable, and non-gameable.
