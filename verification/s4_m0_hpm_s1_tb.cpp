// =============================================================================
// Fursoy Slice-3A Milestone S3A-M3a Pre-Upgrade HPM Sub-Stall Attribution TB
// =============================================================================
// Non-invasive read-only Verilator harness on unmodified S3A-M2 fursoy_s1_soc
// (using verification/s3a_m3_hpm_probes.vlt, ZERO RTL edits).
//
// Measures inside each benchmark's exact ROI window (UART 0x01..0x02):
//   1. Exact 8-bucket single-owner CPI conservation (cpi_conservation_errors==0)
//      plus probe_cpi_sync_errors==0 verifying exact pre-posedge phase alignment.
//   2. Per-resource rename/backend stall breakdown:
//        - Slot-0 total stall cycles per resource
//        - C_be_rename-owned total cycles per resource
//        - C_be_rename-owned EXCLUSIVE (sole-blocker) cycles per resource
//          (conserved: sum(exclusive) + multi_blocker + other == C_be_rename)
//        - Slot-1 half-width stall cycles (int_rename_ack==2'b01 & sub_uop1_valid),
//          explicitly isolating dual_store_dispatch_limit (both total & sole-blocker).
//        - C_idle_other sub-diagnosis (ROB empty vs non-empty, IQ empty vs non-empty).
//   3. Frontend & BPU sub-attribution:
//        - uBTB F0/F1 hits & misses, BPU F1 override cycles
//        - L1I hits/misses, ITLB misses, BTB queries/hits, early JAL, RAS calls/rets
//        - Retired control-flow branches split by branch_type_t (cond/jal/jalr/call/ret/ind/coro)
//        - Mispredicts split by BTB/TAGE/RAS/JALR (+ HPM retired dir/tgt/ras cross-check)
//   4. Memory / LSU sub-attribution:
//        - L1D hits/misses, cold vs conflict misses, dirty evicts
//        - SLF exact forwards vs SLF partial/data-not-ready stalls, retire_replay
//        - MSHR occupancy sum, MSHR full cycles, MSHR-full demand-miss blocked cycles
//        - WBB full cycles, L1D bank conflicts, DTLB misses, DRAM reads/writes
// =============================================================================

#include <array>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <deque>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vfursoy_s1_soc.h"
#include "Vfursoy_s1_soc___024root.h"
#include "verilated.h"

static constexpr uint64_t RAM_BASE = 0x80000000ULL;
static constexpr uint64_t RAM_SIZE = 256 * 1024 * 1024ULL;

struct DRAMRdInFlight {
  uint64_t line_addr;
  uint8_t mid;
  uint8_t tag;
  uint64_t ready_cycle;
};

struct DRAMWrInFlight {
  uint64_t ready_cycle;
};

static uint64_t get64(const std::vector<uint8_t> &b, size_t o) {
  uint64_t v = 0;
  for (int i = 0; i < 8; i++) v |= uint64_t(b[o + i]) << (8 * i);
  return v;
}
static uint32_t get32(const std::vector<uint8_t> &b, size_t o) { return uint32_t(get64(b, o) & 0xffffffff); }
static uint16_t get16(const std::vector<uint8_t> &b, size_t o) { return uint16_t(b[o] | (uint16_t(b[o + 1]) << 8)); }

static void load_elf(const char *path, std::vector<uint8_t> &ram) {
  std::ifstream f(path, std::ios::binary);
  if (!f) throw std::runtime_error(std::string("Cannot open ELF: ") + path);
  std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), {});
  if (b.size() < 64 || get32(b, 0) != 0x464c457f || b[4] != 2 || b[5] != 1 || get16(b, 18) != 243) {
    throw std::runtime_error(std::string("Invalid RISC-V ELF64: ") + path);
  }
  uint64_t phoff = get64(b, 32);
  uint16_t entsz = get16(b, 54), count = get16(b, 56);
  for (unsigned i = 0; i < count; i++) {
    size_t o = phoff + i * entsz;
    if (get32(b, o) != 1) continue;
    uint64_t fileoff = get64(b, o + 8);
    uint64_t paddr   = get64(b, o + 24);
    uint64_t filesz  = get64(b, o + 32);
    uint64_t memsz   = get64(b, o + 40);
    if (paddr < RAM_BASE || memsz > RAM_SIZE || paddr - RAM_BASE > RAM_SIZE - memsz || fileoff + filesz > b.size()) {
      throw std::runtime_error("ELF segment outside RAM bounds");
    }
    std::memcpy(&ram[paddr - RAM_BASE], &b[fileoff], filesz);
  }
}

static std::string json_escape(const std::string &s) {
  std::string out;
  out.reserve(s.size() + 8);
  for (char c : s) {
    if (c == '\\') out += "\\\\";
    else if (c == '"') out += "\\\"";
    else if (c == '\r') continue;
    else if (static_cast<unsigned char>(c) < 0x20) continue;
    else out.push_back(c);
  }
  return out;
}

enum ResIdx : int {
  RES_ROB = 0,
  RES_INTIQ = 1,
  RES_MEMIQ = 2,
  RES_LQ = 3,
  RES_SQ = 4,
  RES_CHKPT = 5,
  RES_INT_FL = 6,
  RES_FP_FL = 7,
  RES_FPIQ = 8,
  RES_VEC = 9,
  RES_SYS_BLOCKED = 10,
  RES_SERIALIZE = 11,
  RES_COUNT = 12
};

static constexpr const char *kResNames[RES_COUNT] = {
    "rob_full",
    "intiq_full",
    "memiq_full",
    "lq_full",
    "sq_full",
    "chkpt_full",
    "int_freelist_empty",
    "fp_freelist_empty",
    "fpiq_full",
    "vec_stall",
    "sys_blocked",
    "serialize",
};

struct RoiStats {
  uint64_t roi_cycles = 0;
  std::array<uint64_t, 8> sampled_cpi{};

  // Pipeline width & throughput
  uint64_t retire_0_cycles = 0;
  uint64_t retire_1_cycles = 0;
  uint64_t retire_2_cycles = 0;
  uint64_t rename_0_cycles = 0;
  uint64_t rename_1_cycles = 0;
  uint64_t rename_2_cycles = 0;
  uint64_t rename_uops_total = 0;
  uint64_t fetch_uops_total = 0;
  uint64_t fetch_fq_full_cycles = 0;
  uint64_t fetch_fq_starved_cycles = 0;
  uint64_t mem_dual_issue_cycles = 0;
  uint64_t issue_p0 = 0;
  uint64_t issue_p1_alu = 0;
  uint64_t issue_p1_mul = 0;
  uint64_t issue_p1_div = 0;
  uint64_t issue_p2_agu = 0;
  uint64_t fp_issue = 0;
  uint64_t fp_fma_busy = 0;
  uint64_t fp_fdiv_stall = 0;

  // Rename/backend stall attribution
  uint64_t slot0_stall_total_cycles = 0;
  std::array<uint64_t, RES_COUNT> slot0_stall_res{};
  std::array<uint64_t, RES_COUNT> cpi_ren_res_total{};
  std::array<uint64_t, RES_COUNT> cpi_ren_res_exclusive{};
  uint64_t cpi_ren_multi_blocker = 0;
  uint64_t cpi_ren_fp_or_vec_slot1_only = 0;
  uint64_t cpi_ren_unclassified = 0;

  // Hardware HPM built-in ev_stall_* counters (cross-check)
  uint64_t hpm_ev_stall_rob = 0;
  uint64_t hpm_ev_stall_intiq = 0;
  uint64_t hpm_ev_stall_memiq = 0;
  uint64_t hpm_ev_stall_lq = 0;
  uint64_t hpm_ev_stall_sq = 0;
  uint64_t hpm_ev_stall_chkpt = 0;
  uint64_t hpm_ev_stall_freelist = 0;
  uint64_t hpm_ev_stall_recovery = 0;
  uint64_t hpm_ev_stall_serialize = 0;
  uint64_t hpm_rename_fp_stall = 0;
  uint64_t hpm_rename_vec_stall = 0;

  // Slot-1 half-width stall (int_rename_ack == 2'b01 && sub_uop1_valid)
  uint64_t slot1_half_width_total = 0;
  uint64_t dual_store_dispatch_limit = 0;
  uint64_t dual_store_sole_blocker = 0;
  std::array<uint64_t, RES_COUNT> slot1_stall_res{};

  // C_idle_other sub-diagnosis
  uint64_t idle_other_rob_empty = 0;
  uint64_t idle_other_rob_nonempty_iq_nonempty = 0;
  uint64_t idle_other_rob_nonempty_intiq_only_empty = 0;
  uint64_t idle_other_rob_nonempty_memiq_only_empty = 0;
  uint64_t idle_other_rename_active_2 = 0;
  uint64_t idle_other_rename_active_1 = 0;
  uint64_t idle_other_rename_active_0 = 0;
  uint64_t idle_other_with_dual_store_limit = 0;

  // Occupancy sums for averages
  uint64_t rob_count_sum = 0;
  uint64_t chkpt_used_sum = 0;
  uint64_t int_fl_free_sum = 0;

  // Frontend & BPU sub-attribution
  uint64_t f0_valid_cycles = 0;
  uint64_t f1_fire_cycles = 0;
  uint64_t bpu_f0_lookups = 0;
  uint64_t ubtb_f0_hits = 0;
  uint64_t ubtb_f0_misses = 0;
  uint64_t ubtb_f0_redirects = 0;
  uint64_t bpu_f1_valid_cycles = 0;
  uint64_t ubtb_f1_hits = 0;
  uint64_t ubtb_f1_misses = 0;
  uint64_t bpu_f1_override_cycles = 0;
  uint64_t bpu_f1_override_from_ubtb_miss = 0;
  uint64_t bpu_f1_override_from_ubtb_hit = 0;
  uint64_t l1i_hits = 0;
  uint64_t l1i_misses = 0;
  uint64_t itlb_misses = 0;
  uint64_t btb_queries = 0;
  uint64_t btb_hits = 0;
  uint64_t bpu_cond_preds = 0;
  uint64_t bpu_early_jal = 0;
  uint64_t ras_call_push = 0;
  uint64_t ras_ret_pop = 0;

  uint64_t retired_ctrl_total = 0;
  std::array<uint64_t, 8> retired_br_by_type{};
  uint64_t recover_valid_events = 0;
  uint64_t mispred_btb = 0;
  uint64_t mispred_tage = 0;
  uint64_t mispred_ras = 0;
  uint64_t mispred_jalr = 0;
  uint64_t hpm_dir_mispred = 0;
  uint64_t hpm_tgt_mispred = 0;
  uint64_t hpm_ras_mispred = 0;

  // Memory / LSU sub-attribution
  uint64_t l1d_hits = 0;
  uint64_t l1d_misses = 0;
  uint64_t l1d_miss_cold = 0;
  uint64_t l1d_miss_conflict = 0;
  uint64_t l1d_dirty_evict = 0;
  uint64_t load_issued = 0;
  uint64_t slf_exact_fwd = 0;
  uint64_t slf_partial_or_not_ready = 0;
  uint64_t retire_replay = 0;
  uint64_t mshr_occ_sum = 0;
  uint64_t mshr_full_cycles = 0;
  uint64_t mshr_full_miss_blocked_cycles = 0;
  uint64_t m2_l0_miss_blocked_cycles = 0;
  uint64_t m2_l1_miss_blocked_cycles = 0;
  uint64_t wbb_full_cycles = 0;
  uint64_t l1d_bank_conflicts = 0;
  uint64_t dtlb_misses = 0;

  // S4-M0 RVC frontend, L1I IMSHR-active, and trap attribution
  uint64_t rvc_f3_hold = 0;
  uint64_t rvc_split_solo = 0;
  uint64_t rvc_f3_phantom = 0;
  uint64_t f3_step_active_cycles = 0;
  uint64_t l1i_imshr_active_cycles = 0;
  uint64_t trap_misalign_ld = 0;
  uint64_t trap_misalign_st = 0;
  uint64_t trap_sync_total = 0;
};

static inline void sample_roi_cycle(const Vfursoy_s1_soc___024root *r, RoiStats &s) {
  s.roi_cycles++;

  // Exact CPI owner from u_hpm (pre-posedge)
  const uint8_t cpi_owner = r->fursoy_s1_soc__DOT__u_core__DOT__u_hpm__DOT__cpi_owner;
  for (int k = 0; k < 8; k++) {
    if ((cpi_owner >> k) & 1u) s.sampled_cpi[k]++;
  }
  const bool is_cpi_rename = ((cpi_owner >> 4) & 1u) != 0;
  const bool is_cpi_idle   = ((cpi_owner >> 7) & 1u) != 0;

  // Width / throughput counters
  const uint8_t rv = r->fursoy_s1_soc__DOT__u_core__DOT__retire_valid_o & 0x3u;
  if (rv == 0) s.retire_0_cycles++;
  else if (rv == 3) s.retire_2_cycles++;
  else s.retire_1_cycles++;

  const uint8_t ack = r->fursoy_s1_soc__DOT__u_core__DOT__int_rename_ack & 0x3u;
  const uint64_t ren_uops = ((ack & 1u) ? 1ULL : 0ULL) + ((ack & 2u) ? 1ULL : 0ULL);
  if (ren_uops == 0) s.rename_0_cycles++;
  else if (ren_uops == 1) s.rename_1_cycles++;
  else s.rename_2_cycles++;
  s.rename_uops_total += ren_uops;

  s.fetch_uops_total        += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_fetch_uops;
  s.fetch_fq_full_cycles    += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_fetch_fq_full;
  s.fetch_fq_starved_cycles += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_fetch_fq_starved;
  s.mem_dual_issue_cycles   += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_mem_dual_issue;
  s.issue_p0                += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_issue_p0;
  s.issue_p1_alu            += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_issue_p1_alu;
  s.issue_p1_mul            += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_issue_p1_mul;
  s.issue_p1_div            += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_issue_p1_div;
  s.issue_p2_agu            += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_issue_p2_agu;
  s.fp_issue                += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_fp_issue;
  s.fp_fma_busy             += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_fp_fma_busy;
  s.fp_fdiv_stall           += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_fp_fdiv_stall;

  // Occupancy sums
  const uint64_t rob_cnt = r->fursoy_s1_soc__DOT__u_core__DOT__rob_count_o;
  const uint64_t chk_free = r->fursoy_s1_soc__DOT__u_core__DOT__chkpt_free_count_o;
  s.rob_count_sum   += rob_cnt;
  s.chkpt_used_sum  += (chk_free <= 16 ? (16 - chk_free) : 0);
  s.int_fl_free_sum += r->fursoy_s1_soc__DOT__u_core__DOT__freelist_count_o;

  // Built-in HPM ev_stall_* cross-check
  s.hpm_ev_stall_rob       += r->fursoy_s1_soc__DOT__u_core__DOT__ev_stall_rob_full;
  s.hpm_ev_stall_intiq     += r->fursoy_s1_soc__DOT__u_core__DOT__ev_stall_intiq_full;
  s.hpm_ev_stall_memiq     += r->fursoy_s1_soc__DOT__u_core__DOT__ev_stall_memiq_full;
  s.hpm_ev_stall_lq        += r->fursoy_s1_soc__DOT__u_core__DOT__ev_stall_lq_full;
  s.hpm_ev_stall_sq        += r->fursoy_s1_soc__DOT__u_core__DOT__ev_stall_sq_full;
  s.hpm_ev_stall_chkpt     += r->fursoy_s1_soc__DOT__u_core__DOT__ev_stall_chkpt_full;
  s.hpm_ev_stall_freelist  += r->fursoy_s1_soc__DOT__u_core__DOT__ev_stall_freelist;
  s.hpm_ev_stall_recovery  += r->fursoy_s1_soc__DOT__u_core__DOT__ev_stall_recovery;
  s.hpm_ev_stall_serialize += r->fursoy_s1_soc__DOT__u_core__DOT__ev_stall_serialize;
  s.hpm_rename_fp_stall    += r->fursoy_s1_soc__DOT__u_core__DOT__rename_fp_stall;
  s.hpm_rename_vec_stall   += r->fursoy_s1_soc__DOT__u_core__DOT__rename_vec_stall;

  // Exact raw dispatch readiness signals
  const bool u0_v = r->fursoy_s1_soc__DOT__u_core__DOT__sub_uop0_valid != 0;
  const bool u1_v = r->fursoy_s1_soc__DOT__u_core__DOT__sub_uop1_valid != 0;
  const bool sys_blk = r->fursoy_s1_soc__DOT__u_core__DOT__u_substrate__DOT__sys_blocked != 0;
  const bool u0_rob_ok = r->fursoy_s1_soc__DOT__u_core__DOT__u_substrate__DOT__uop0_rob_ok != 0;
  const bool u1_rob_ok = r->fursoy_s1_soc__DOT__u_core__DOT__u_substrate__DOT__uop1_rob_ok != 0;
  const bool u0_fl_ok  = r->fursoy_s1_soc__DOT__u_core__DOT__u_substrate__DOT__uop0_fl_ok != 0;
  const bool u1_fl_ok  = r->fursoy_s1_soc__DOT__u_core__DOT__u_substrate__DOT__uop1_fl_ok != 0;
  const bool u0_fl_fp_ok = r->fursoy_s1_soc__DOT__u_core__DOT__u_substrate__DOT__uop0_fl_fp_ok != 0;
  const bool u1_fl_fp_ok = r->fursoy_s1_soc__DOT__u_core__DOT__u_substrate__DOT__uop1_fl_fp_ok != 0;
  const bool u0_chk_ok = r->fursoy_s1_soc__DOT__u_core__DOT__u_substrate__DOT__uop0_chkpt_ok != 0;
  const bool u1_chk_ok = r->fursoy_s1_soc__DOT__u_core__DOT__u_substrate__DOT__uop1_chkpt_ok != 0;

  const bool u0_is_mem  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__uop0_is_mem != 0;
  const bool u1_is_mem  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__uop1_is_mem != 0;
  const bool u0_is_fpiq = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__uop0_is_fpiq != 0;
  const bool u1_is_fpiq = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__uop1_is_fpiq != 0;
  const bool u0_is_vec  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__uop0_is_vec != 0;
  const bool u1_is_vec  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__uop1_is_vec != 0;
  const bool u0_is_int  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__uop0_is_int != 0;
  const bool u1_is_int  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__uop1_is_int != 0;
  const uint8_t intiq_rdy = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__int_dispatch_ready;
  const uint8_t fpiq_rdy  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__fp_dispatch_ready;
  const uint8_t vec_rdy   = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__vec_dispatch_ready_i;
  const bool vec_act      = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__vec_active_i != 0;

  const bool u0_is_load  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__uop0_is_load != 0;
  const bool u0_is_store = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__uop0_is_store != 0;
  const bool u1_is_load  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__uop1_is_load != 0;
  const bool u1_is_store = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__uop1_is_store != 0;
  const bool u0_v_load   = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__uop0_v_load != 0;
  const bool u0_v_store  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__uop0_v_store != 0;
  const bool u0_v_mem    = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__uop0_v_mem != 0;
  const bool u1_v_store  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__uop1_v_store != 0;
  const uint8_t memiq_rdy = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__memiq_ready;
  const uint8_t lq_rdy    = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__lq_ready;
  const uint8_t sq_rdy    = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__sq_ready;

  const bool ev_ser = r->fursoy_s1_soc__DOT__u_core__DOT__ev_serialize_cycles != 0;

  // Slot-0 blockers
  std::array<bool, RES_COUNT> b0{};
  if (u0_v && ((ack & 1u) == 0)) {
    s.slot0_stall_total_cycles++;
    b0[RES_ROB]         = !u0_rob_ok;
    b0[RES_INTIQ]       = u0_is_int && ((intiq_rdy & 1u) == 0);
    b0[RES_MEMIQ]       = u0_is_mem && ((memiq_rdy & 1u) == 0);
    b0[RES_LQ]          = u0_is_load && ((lq_rdy & 1u) == 0);
    b0[RES_SQ]          = u0_is_store && ((sq_rdy & 1u) == 0);
    b0[RES_CHKPT]       = !u0_chk_ok;
    b0[RES_INT_FL]      = !u0_fl_ok;
    b0[RES_FP_FL]       = !u0_fl_fp_ok;
    b0[RES_FPIQ]        = u0_is_fpiq && ((fpiq_rdy & 1u) == 0);
    b0[RES_VEC]         = (u0_is_vec && ((vec_rdy & 1u) == 0)) || (u0_is_mem && vec_act);
    b0[RES_SYS_BLOCKED] = sys_blk;
    b0[RES_SERIALIZE]   = ev_ser;
    for (int i = 0; i < RES_COUNT; i++) {
      if (b0[i]) s.slot0_stall_res[i]++;
    }
  }

  // Exact C_be_rename-owned decomposition (conserved!)
  if (is_cpi_rename) {
    int cnt = 0;
    int sole = -1;
    for (int i = 0; i < RES_COUNT; i++) {
      if (b0[i]) {
        s.cpi_ren_res_total[i]++;
        cnt++;
        sole = i;
      }
    }
    if (cnt == 1) {
      s.cpi_ren_res_exclusive[sole]++;
    } else if (cnt > 1) {
      s.cpi_ren_multi_blocker++;
    } else {
      // Slot 0 actually dispatched (ack[0]==1), so cpi_be_rename fired due to rename_fp_stall or rename_vec_stall on slot 1,
      // OR fe_fetch_queue_empty_o==0 while sub_uop0_valid==0 (e.g. FQ pipeline bubble).
      if (r->fursoy_s1_soc__DOT__u_core__DOT__rename_fp_stall ||
          r->fursoy_s1_soc__DOT__u_core__DOT__rename_vec_stall) {
        s.cpi_ren_fp_or_vec_slot1_only++;
      } else {
        s.cpi_ren_unclassified++;
      }
    }
  }

  // Slot-1 half-width stall (slot 0 dispatched, slot 1 valid & blocked!)
  const bool dual_store_hit = u0_v_store && u1_v_store;
  if (u0_v && (ack == 1u) && u1_v) {
    s.slot1_half_width_total++;
    std::array<bool, RES_COUNT> b1{};
    b1[RES_ROB]         = !u1_rob_ok;
    b1[RES_INTIQ]       = u1_is_int && (((u0_is_int ? (intiq_rdy >> 1) : intiq_rdy) & 1u) == 0);
    b1[RES_MEMIQ]       = u1_is_mem && (((u0_v_mem ? (memiq_rdy >> 1) : memiq_rdy) & 1u) == 0);
    b1[RES_LQ]          = u1_is_load && (((u0_v_load ? (lq_rdy >> 1) : lq_rdy) & 1u) == 0);
    b1[RES_SQ]          = u1_is_store && !u0_v_store && ((sq_rdy & 1u) == 0);
    b1[RES_CHKPT]       = !u1_chk_ok;
    b1[RES_INT_FL]      = !u1_fl_ok;
    b1[RES_FP_FL]       = !u1_fl_fp_ok;
    b1[RES_FPIQ]        = u1_is_fpiq && (((u0_is_fpiq ? (fpiq_rdy >> 1) : fpiq_rdy) & 1u) == 0);
    b1[RES_VEC]         = (u1_is_vec && (((u0_is_vec ? (vec_rdy >> 1) : vec_rdy) & 1u) == 0)) ||
                          (u1_is_mem && (vec_act || u0_is_vec));
    b1[RES_SYS_BLOCKED] = sys_blk;
    b1[RES_SERIALIZE]   = ev_ser;

    int other_b1 = 0;
    for (int i = 0; i < RES_COUNT; i++) {
      if (b1[i]) {
        s.slot1_stall_res[i]++;
        other_b1++;
      }
    }
    if (dual_store_hit) {
      s.dual_store_dispatch_limit++;
      // Sole blocker if SQ actually has >= 2 free slots (sq_rdy[1]==1) and no other slot-1 blocker!
      if (other_b1 == 0 && ((sq_rdy >> 1) & 1u)) {
        s.dual_store_sole_blocker++;
      }
    }
  }

  // C_idle_other sub-diagnosis
  if (is_cpi_idle) {
    const bool intiq_e = r->fursoy_s1_soc__DOT__u_core__DOT__be_event_intiq_empty != 0;
    const bool memiq_e = r->fursoy_s1_soc__DOT__u_core__DOT__be_event_memiq_empty != 0;
    if (rob_cnt == 0) {
      s.idle_other_rob_empty++;
    } else if (!intiq_e && !memiq_e) {
      s.idle_other_rob_nonempty_iq_nonempty++;
    } else if (intiq_e && !memiq_e) {
      s.idle_other_rob_nonempty_intiq_only_empty++;
    } else if (!intiq_e && memiq_e) {
      s.idle_other_rob_nonempty_memiq_only_empty++;
    }
    if (ren_uops == 2) s.idle_other_rename_active_2++;
    else if (ren_uops == 1) s.idle_other_rename_active_1++;
    else s.idle_other_rename_active_0++;
    if (u0_v && (ack == 1u) && u1_v && dual_store_hit) {
      s.idle_other_with_dual_store_limit++;
    }
  }

  // Frontend & BPU sub-attribution
  s.f0_valid_cycles += r->fursoy_s1_soc__DOT__u_core__DOT__u_frontend__DOT__f0_valid_q;
  s.f1_fire_cycles  += r->fursoy_s1_soc__DOT__u_core__DOT__u_frontend__DOT__f1_fire;
  if (r->fursoy_s1_soc__DOT__u_core__DOT__u_frontend__DOT__bpu_lookup_valid) {
    s.bpu_f0_lookups++;
    const bool ubtb_hit = (r->fursoy_s1_soc__DOT__u_core__DOT__u_frontend__DOT__u_bpu__DOT__ubtb_hit_s0 != 0) ||
                          (r->fursoy_s1_soc__DOT__u_core__DOT__u_frontend__DOT__u_bpu__DOT__ubtb_hit_s1 != 0);
    if (ubtb_hit) s.ubtb_f0_hits++;
    else s.ubtb_f0_misses++;
    if (r->fursoy_s1_soc__DOT__u_core__DOT__u_frontend__DOT__bpu_ubtb_redirect) {
      s.ubtb_f0_redirects++;
    }
  }
  if (r->fursoy_s1_soc__DOT__u_core__DOT__u_frontend__DOT__u_bpu__DOT__f1_valid_q) {
    s.bpu_f1_valid_cycles++;
    const bool f1_uhit = r->fursoy_s1_soc__DOT__u_core__DOT__u_frontend__DOT__u_bpu__DOT__f1_ubtb_hit_q != 0;
    if (f1_uhit) s.ubtb_f1_hits++;
    else s.ubtb_f1_misses++;
    if (r->fursoy_s1_soc__DOT__u_core__DOT__u_frontend__DOT__bpu_f1_override) {
      s.bpu_f1_override_cycles++;
      if (f1_uhit) s.bpu_f1_override_from_ubtb_hit++;
      else s.bpu_f1_override_from_ubtb_miss++;
    }
  } else if (r->fursoy_s1_soc__DOT__u_core__DOT__u_frontend__DOT__bpu_f1_override) {
    s.bpu_f1_override_cycles++;
  }

  s.l1i_hits       += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_l1i_hits;
  s.l1i_misses     += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_l1i_misses;
  s.itlb_misses    += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_itlb_misses;
  s.btb_queries    += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_btb_queries;
  s.btb_hits       += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_btb_hits;
  s.bpu_cond_preds += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_bpu_cond_pred;
  s.bpu_early_jal  += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_early_jal;
  s.ras_call_push  += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_ras_call_push;
  s.ras_ret_pop    += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_ras_ret_pop;

  // Retired control-flow branches split by branch_type_t (bits [110:108] of ctrl_commit_meta_t)
  if (r->fursoy_s1_soc__DOT__u_core__DOT__retire_commit_ctrl0) {
    const uint32_t br_t = (r->fursoy_s1_soc__DOT__u_core__DOT__ctrl_meta_ret0[3] >> 12) & 0x7u;
    s.retired_ctrl_total++;
    s.retired_br_by_type[br_t]++;
  }
  if (r->fursoy_s1_soc__DOT__u_core__DOT__retire_commit_ctrl1) {
    const uint32_t br_t = (r->fursoy_s1_soc__DOT__u_core__DOT__ctrl_meta_ret1[3] >> 12) & 0x7u;
    s.retired_ctrl_total++;
    s.retired_br_by_type[br_t]++;
  }

  s.recover_valid_events += r->fursoy_s1_soc__DOT__u_core__DOT__int_recover_valid;
  s.mispred_btb          += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_bpu_miss_btb;
  s.mispred_tage         += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_bpu_miss_tage;
  s.mispred_ras          += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_bpu_miss_ras;
  s.mispred_jalr         += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_bpu_miss_jalr;
  s.hpm_dir_mispred      += r->fursoy_s1_soc__DOT__u_core__DOT__u_hpm__DOT__ev_bpu_dir_mispred_q;
  s.hpm_tgt_mispred      += r->fursoy_s1_soc__DOT__u_core__DOT__u_hpm__DOT__ev_bpu_tgt_mispred_q;
  s.hpm_ras_mispred      += r->fursoy_s1_soc__DOT__u_core__DOT__u_hpm__DOT__ev_ras_ret_mispred_q;

  // Memory / LSU sub-attribution
  s.l1d_hits                 += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_l1d_hits;
  s.l1d_misses               += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_l1d_misses;
  s.l1d_miss_cold            += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_l1d_miss_cold;
  s.l1d_miss_conflict        += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_l1d_miss_conflict;
  s.l1d_dirty_evict          += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_l1d_dirty_evict;
  s.load_issued              += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_load_issued;
  s.slf_exact_fwd            += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_load_fwd_exact;
  s.slf_partial_or_not_ready += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_load_fwd_partial;
  s.retire_replay            += r->fursoy_s1_soc__DOT__u_core__DOT__retire_replay;
  s.mshr_occ_sum             += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_l1d_mshr_occ;
  s.wbb_full_cycles          += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_l1d_wbb_full;
  s.l1d_bank_conflicts       += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_bank_conflict;
  s.dtlb_misses              += r->fursoy_s1_soc__DOT__u_core__DOT__be_event_dtlb_misses;

  // S4-M0 RVC, L1I IMSHR-active, and trap sampling
  s.rvc_f3_hold             += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_rvc_f3_hold;
  s.rvc_split_solo          += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_rvc_split_solo;
  s.rvc_f3_phantom          += r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_rvc_f3_phantom;
  s.f3_step_active_cycles   += r->fursoy_s1_soc__DOT__u_core__DOT__u_frontend__DOT__f3_step_active_q;
  if (r->fursoy_s1_soc__DOT__u_core__DOT__fe_event_l1i_imshr_occ != 0) s.l1i_imshr_active_cycles++;
  s.trap_misalign_ld        += r->fursoy_s1_soc__DOT__u_core__DOT__u_hpm__DOT__ev_trap_misalign_ld_q;
  s.trap_misalign_st        += r->fursoy_s1_soc__DOT__u_core__DOT__u_hpm__DOT__ev_trap_misalign_st_q;
  s.trap_sync_total         += r->fursoy_s1_soc__DOT__u_core__DOT__u_hpm__DOT__ev_trap_sync_total_q;

  const uint8_t mshr_free = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__mshr_free_count;
  const bool l0_miss_raw  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__m2_l0_is_miss_raw != 0;
  const bool l1_miss_raw  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__m2_l1_is_miss_raw != 0;
  const bool l0_mshr_hit  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__m2_l0_mshr_match != 0;
  const bool l1_mshr_hit  = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__m2_l1_mshr_match != 0;
  const bool st_miss_base = r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__store_m2_miss_base != 0;

  if (mshr_free == 0) {
    s.mshr_full_cycles++;
    if ((l0_miss_raw && !l0_mshr_hit) || (l1_miss_raw && !l1_mshr_hit) || st_miss_base) {
      s.mshr_full_miss_blocked_cycles++;
    }
  }
  if (l0_miss_raw && r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__m2_l0_miss_blocked) {
    s.m2_l0_miss_blocked_cycles++;
  }
  if (l1_miss_raw && r->fursoy_s1_soc__DOT__u_core__DOT__u_backend__DOT__u_lsu__DOT__u_l1d__DOT__m2_l1_miss_blocked) {
    s.m2_l1_miss_blocked_cycles++;
  }
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  if (argc < 2) {
    std::cerr << "Usage: " << argv[0] << " <elf> [max_cycles] [dram_rd_lat] [dram_wr_lat]\n";
    return 1;
  }
  const char *elf_path = argv[1];
  uint64_t max_cycles = (argc >= 3) ? std::stoull(argv[2], nullptr, 0) : 50000000ULL;
  uint64_t dram_rd_lat = (argc >= 4) ? std::stoull(argv[3], nullptr, 0) : 2ULL;
  uint64_t dram_wr_lat = (argc >= 5) ? std::stoull(argv[4], nullptr, 0) : 1ULL;

  std::vector<uint8_t> ram(RAM_SIZE, 0);
  load_elf(elf_path, ram);

  Vfursoy_s1_soc dut;
  dut.clk_i = 0;
  dut.rst_i = 1;
  dut.frontend_en_i = 1;
  dut.irq_sources_i = 0;
  dut.irq_external_i = 0;
  dut.dram_req_ready_i = 1;
  dut.dram_rd_rsp_valid_i = 0;
  dut.dram_rd_rsp_mid_i = 0;
  dut.dram_rd_rsp_tag_i = 0;
  std::memset((void *)&dut.dram_rd_rsp_data_i, 0, sizeof(dut.dram_rd_rsp_data_i));
  dut.dram_rd_rsp_error_i = 0;
  dut.dram_wr_rsp_valid_i = 0;
  dut.eval();

  for (int r = 0; r < 10; r++) {
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
  }
  dut.rst_i = 0;

  std::deque<DRAMRdInFlight> rd_q;
  std::deque<DRAMWrInFlight> wr_q;

  uint64_t cycles = 0;
  uint64_t commits = 0;
  uint64_t last_commits = 0;
  uint64_t stall_cycles = 0;
  uint64_t dram_reads = 0;
  uint64_t dram_writes = 0;
  uint64_t cpi_checks = 0;
  uint64_t cpi_conservation_errors = 0;

  bool has_window = false;
  bool window_open = false;
  std::array<uint64_t, 8> cpi_start{};
  std::array<uint64_t, 8> cpi_end{};
  uint64_t mcycle_start = 0, mcycle_end = 0;
  uint64_t minstret_start = 0, minstret_end = 0;
  uint64_t dram_rd_start = 0, dram_rd_end = 0;
  uint64_t dram_wr_start = 0, dram_wr_end = 0;

  RoiStats roi_stats{};
  RoiStats full_stats{};

  bool seen_exit = false;
  bool seen_fail = false;
  bool seen_trap = false;
  bool watchdog_stall = false;
  int exit_rc = -1;
  uint64_t post_exit_drain = 0;

  std::string line_buf;
  std::vector<std::string> uart_lines;
  constexpr uint64_t kWatchdogLimit = 500000ULL;
  auto t0 = std::chrono::steady_clock::now();

  while (cycles < max_cycles) {
    dut.clk_i = 0;
    if (!wr_q.empty() && wr_q.front().ready_cycle <= cycles) {
      dut.dram_wr_rsp_valid_i = 1;
      wr_q.pop_front();
    } else {
      dut.dram_wr_rsp_valid_i = 0;
    }

    if (!rd_q.empty() && rd_q.front().ready_cycle <= cycles) {
      DRAMRdInFlight rsp = rd_q.front();
      rd_q.pop_front();
      dut.dram_rd_rsp_valid_i = 1;
      dut.dram_rd_rsp_mid_i = rsp.mid;
      dut.dram_rd_rsp_tag_i = rsp.tag;
      dut.dram_rd_rsp_error_i = 0;
      uint64_t byte_addr = rsp.line_addr << 6;
      if (byte_addr >= RAM_BASE && byte_addr + 64 <= RAM_BASE + RAM_SIZE) {
        std::memcpy((void *)&dut.dram_rd_rsp_data_i, &ram[byte_addr - RAM_BASE], 64);
      } else {
        std::memset((void *)&dut.dram_rd_rsp_data_i, 0, 64);
        dut.dram_rd_rsp_error_i = 1;
      }
    } else {
      dut.dram_rd_rsp_valid_i = 0;
    }

    dut.eval();

    // Sample pre-posedge probes in exact phase alignment with fursoy_s1_hpm
    sample_roi_cycle(dut.rootp, full_stats);
    if (window_open) {
      sample_roi_cycle(dut.rootp, roi_stats);
    }

    if (dut.dram_req_valid_o && dut.dram_req_ready_i) {
      uint64_t line_addr = dut.dram_req_addr_o;
      uint64_t byte_addr = line_addr << 6;
      if (dut.dram_req_write_o) {
        dram_writes++;
        if (byte_addr >= RAM_BASE && byte_addr + 64 <= RAM_BASE + RAM_SIZE) {
          std::memcpy(&ram[byte_addr - RAM_BASE], (const void *)&dut.dram_req_wdata_o, 64);
        }
        uint64_t ready = wr_q.empty() ? (cycles + dram_wr_lat) : std::max(cycles + dram_wr_lat, wr_q.back().ready_cycle);
        wr_q.push_back({ready});
      } else {
        dram_reads++;
        uint64_t ready = rd_q.empty() ? (cycles + dram_rd_lat) : std::max(cycles + dram_rd_lat, rd_q.back().ready_cycle);
        rd_q.push_back({line_addr, uint8_t(dut.dram_req_mid_o), uint8_t(dut.dram_req_tag_o), ready});
      }
    }

    dut.clk_i = 1;
    dut.eval();

    uint8_t rv = dut.retire_valid_o;
    if (rv & 1u) commits++;
    if (rv & 2u) commits++;

    // Per-cycle 8-bucket CPI conservation check
    {
      uint64_t cpi_sum = 0;
      for (int k = 0; k < 8; k++) cpi_sum += dut.cpi_category_o[k];
      cpi_checks++;
      if (cpi_sum != dut.mcycle_o) {
        if (cpi_conservation_errors < 8) {
          std::cerr << "[CPI ERROR] cycle=" << cycles << " sum=" << cpi_sum
                    << " mcycle=" << dut.mcycle_o << "\n";
        }
        cpi_conservation_errors++;
      }
    }

    if (dut.uart_tx_valid_o) {
      unsigned char uch = static_cast<unsigned char>(dut.uart_tx_data_o);
      if (uch == 0x01u) {
        window_open = true;
        roi_stats = RoiStats{};
        mcycle_start = dut.mcycle_o;
        minstret_start = dut.minstret_o;
        dram_rd_start = dram_reads;
        dram_wr_start = dram_writes;
        for (int k = 0; k < 8; k++) cpi_start[k] = dut.cpi_category_o[k];
      } else if (uch == 0x02u) {
        if (window_open) {
          has_window = true;
          window_open = false;
          mcycle_end = dut.mcycle_o;
          minstret_end = dut.minstret_o;
          dram_rd_end = dram_reads;
          dram_wr_end = dram_writes;
          for (int k = 0; k < 8; k++) cpi_end[k] = dut.cpi_category_o[k];
        }
      } else if (uch == '\n') {
        uart_lines.push_back(line_buf);
        if (line_buf.rfind("[BENCH_EXIT] rc=", 0) == 0) {
          exit_rc = std::stoi(line_buf.substr(16));
          seen_exit = true;
        } else if (line_buf == "[BENCH_FAIL]") {
          seen_fail = true;
        } else if (line_buf.rfind("[BENCH_TRAP]", 0) == 0) {
          seen_trap = true;
        }
        line_buf.clear();
      } else if (uch != '\r') {
        line_buf.push_back(static_cast<char>(uch));
      }
    }

    cycles++;
    if (commits != last_commits) {
      last_commits = commits;
      stall_cycles = 0;
    } else if (!seen_exit && !seen_fail) {
      stall_cycles++;
      if (stall_cycles >= kWatchdogLimit) {
        watchdog_stall = true;
        std::cerr << "[WATCHDOG ERROR] No commit for " << kWatchdogLimit << " cycles at cyc=" << cycles << "\n";
        break;
      }
    }

    if (seen_exit || seen_fail) {
      post_exit_drain++;
      if (post_exit_drain >= 64) break;
    }
  }

  double wall_s = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
  std::array<uint64_t, 8> cpi_out{};
  uint64_t win_mcycle = dut.mcycle_o;
  uint64_t win_minstret = dut.minstret_o;
  uint64_t win_dram_rd = dram_reads;
  uint64_t win_dram_wr = dram_writes;
  const RoiStats &st = has_window ? roi_stats : full_stats;
  if (has_window) {
    win_mcycle = mcycle_end - mcycle_start;
    win_minstret = minstret_end - minstret_start;
    win_dram_rd = dram_rd_end - dram_rd_start;
    win_dram_wr = dram_wr_end - dram_wr_start;
    for (int k = 0; k < 8; k++) cpi_out[k] = cpi_end[k] - cpi_start[k];
  } else {
    for (int k = 0; k < 8; k++) cpi_out[k] = dut.cpi_category_o[k];
  }

  // Self-check: verify pre-posedge sampled CPI buckets match hardware cpi_category_o delta bit-for-bit!
  uint64_t probe_cpi_sync_errors = 0;
  for (int k = 0; k < 8; k++) {
    if (st.sampled_cpi[k] != cpi_out[k]) probe_cpi_sync_errors++;
  }
  uint64_t ren_conserve_sum = st.cpi_ren_multi_blocker + st.cpi_ren_fp_or_vec_slot1_only + st.cpi_ren_unclassified;
  for (int i = 0; i < RES_COUNT; i++) ren_conserve_sum += st.cpi_ren_res_exclusive[i];
  const bool ren_conserved = (ren_conserve_sum == cpi_out[4]);

  bool passed = seen_exit && (exit_rc == 0) && !seen_fail && !seen_trap && !watchdog_stall &&
                (cpi_checks > 0) && (cpi_conservation_errors == 0) &&
                (probe_cpi_sync_errors == 0) && ren_conserved;

  std::cout << "{\n"
            << "  \"status\": \"" << (passed ? "pass" : "fail") << "\",\n"
            << "  \"soc\": \"fursoy_s1_soc\",\n"
            << "  \"elf\": \"" << json_escape(elf_path) << "\",\n"
            << "  \"exit_rc\": " << exit_rc << ",\n"
            << "  \"seen_exit\": " << (seen_exit ? "true" : "false") << ",\n"
            << "  \"seen_fail\": " << (seen_fail ? "true" : "false") << ",\n"
            << "  \"seen_trap\": " << (seen_trap ? "true" : "false") << ",\n"
            << "  \"watchdog_stall\": " << (watchdog_stall ? "true" : "false") << ",\n"
            << "  \"total_cycles\": " << cycles << ",\n"
            << "  \"total_commits\": " << commits << ",\n"
            << "  \"has_window\": " << (has_window ? "true" : "false") << ",\n"
            << "  \"window_mcycle\": " << win_mcycle << ",\n"
            << "  \"window_minstret\": " << win_minstret << ",\n"
            << "  \"window_ipc\": " << std::fixed << std::setprecision(6)
            << (win_mcycle ? double(win_minstret) / double(win_mcycle) : 0.0) << ",\n"
            << "  \"window_dram_reads\": " << win_dram_rd << ",\n"
            << "  \"window_dram_writes\": " << win_dram_wr << ",\n"
            << "  \"total_dram_reads\": " << dram_reads << ",\n"
            << "  \"total_dram_writes\": " << dram_writes << ",\n"
            << "  \"cpi_checks\": " << cpi_checks << ",\n"
            << "  \"cpi_conservation_errors\": " << cpi_conservation_errors << ",\n"
            << "  \"probe_cpi_sync_errors\": " << probe_cpi_sync_errors << ",\n"
            << "  \"rename_conservation_ok\": " << (ren_conserved ? "true" : "false") << ",\n"
            << "  \"cpi_breakdown\": {\n"
            << "    \"C_serialize\": " << cpi_out[0] << ",\n"
            << "    \"C_br_recover\": " << cpi_out[1] << ",\n"
            << "    \"C_productive\": " << cpi_out[2] << ",\n"
            << "    \"C_mem_stall\": " << cpi_out[3] << ",\n"
            << "    \"C_be_rename\": " << cpi_out[4] << ",\n"
            << "    \"C_be_sched\": " << cpi_out[5] << ",\n"
            << "    \"C_fe_starve\": " << cpi_out[6] << ",\n"
            << "    \"C_idle_other\": " << cpi_out[7] << "\n"
            << "  },\n";

  // Pipeline throughput & occupancy
  std::cout << "  \"pipeline_stats\": {\n"
            << "    \"roi_cycles\": " << st.roi_cycles << ",\n"
            << "    \"retire_0_cycles\": " << st.retire_0_cycles << ",\n"
            << "    \"retire_1_cycles\": " << st.retire_1_cycles << ",\n"
            << "    \"retire_2_cycles\": " << st.retire_2_cycles << ",\n"
            << "    \"rename_0_cycles\": " << st.rename_0_cycles << ",\n"
            << "    \"rename_1_cycles\": " << st.rename_1_cycles << ",\n"
            << "    \"rename_2_cycles\": " << st.rename_2_cycles << ",\n"
            << "    \"rename_uops_total\": " << st.rename_uops_total << ",\n"
            << "    \"fetch_uops_total\": " << st.fetch_uops_total << ",\n"
            << "    \"fetch_fq_full_cycles\": " << st.fetch_fq_full_cycles << ",\n"
            << "    \"fetch_fq_starved_cycles\": " << st.fetch_fq_starved_cycles << ",\n"
            << "    \"mem_dual_issue_cycles\": " << st.mem_dual_issue_cycles << ",\n"
            << "    \"issue_p0\": " << st.issue_p0 << ",\n"
            << "    \"issue_p1_alu\": " << st.issue_p1_alu << ",\n"
            << "    \"issue_p1_mul\": " << st.issue_p1_mul << ",\n"
            << "    \"issue_p1_div\": " << st.issue_p1_div << ",\n"
            << "    \"issue_p2_agu\": " << st.issue_p2_agu << ",\n"
            << "    \"fp_issue\": " << st.fp_issue << ",\n"
            << "    \"fp_fma_busy\": " << st.fp_fma_busy << ",\n"
            << "    \"fp_fdiv_stall\": " << st.fp_fdiv_stall << ",\n"
            << "    \"avg_rob_occ\": " << std::fixed << std::setprecision(3)
            << (st.roi_cycles ? double(st.rob_count_sum) / double(st.roi_cycles) : 0.0) << ",\n"
            << "    \"avg_chkpt_used\": "
            << (st.roi_cycles ? double(st.chkpt_used_sum) / double(st.roi_cycles) : 0.0) << ",\n"
            << "    \"avg_int_fl_free\": "
            << (st.roi_cycles ? double(st.int_fl_free_sum) / double(st.roi_cycles) : 0.0) << "\n"
            << "  },\n";

  // Per-resource rename/backend stall breakdown
  std::cout << "  \"rename_stall_attribution\": {\n"
            << "    \"slot0_stall_total_cycles\": " << st.slot0_stall_total_cycles << ",\n"
            << "    \"slot0_stall_by_resource\": {\n";
  for (int i = 0; i < RES_COUNT; i++) {
    std::cout << "      \"" << kResNames[i] << "\": " << st.slot0_stall_res[i]
              << (i + 1 < RES_COUNT ? "," : "") << "\n";
  }
  std::cout << "    },\n"
            << "    \"cpi_be_rename_by_resource_total\": {\n";
  for (int i = 0; i < RES_COUNT; i++) {
    std::cout << "      \"" << kResNames[i] << "\": " << st.cpi_ren_res_total[i]
              << (i + 1 < RES_COUNT ? "," : "") << "\n";
  }
  std::cout << "    },\n"
            << "    \"cpi_be_rename_by_resource_exclusive\": {\n";
  for (int i = 0; i < RES_COUNT; i++) {
    std::cout << "      \"" << kResNames[i] << "\": " << st.cpi_ren_res_exclusive[i] << ",\n";
  }
  std::cout << "      \"multi_blocker_overlap\": " << st.cpi_ren_multi_blocker << ",\n"
            << "      \"fp_or_vec_slot1_only\": " << st.cpi_ren_fp_or_vec_slot1_only << ",\n"
            << "      \"unclassified_other\": " << st.cpi_ren_unclassified << "\n"
            << "    },\n"
            << "    \"slot1_half_width_stall\": {\n"
            << "      \"total_cycles\": " << st.slot1_half_width_total << ",\n"
            << "      \"dual_store_dispatch_limit\": " << st.dual_store_dispatch_limit << ",\n"
            << "      \"dual_store_sole_blocker\": " << st.dual_store_sole_blocker << ",\n"
            << "      \"by_resource\": {\n";
  for (int i = 0; i < RES_COUNT; i++) {
    std::cout << "        \"" << kResNames[i] << "\": " << st.slot1_stall_res[i]
              << (i + 1 < RES_COUNT ? "," : "") << "\n";
  }
  std::cout << "      }\n"
            << "    },\n"
            << "    \"hpm_builtin_crosscheck\": {\n"
            << "      \"ev_stall_rob_full\": " << st.hpm_ev_stall_rob << ",\n"
            << "      \"ev_stall_intiq_full\": " << st.hpm_ev_stall_intiq << ",\n"
            << "      \"ev_stall_memiq_full\": " << st.hpm_ev_stall_memiq << ",\n"
            << "      \"ev_stall_lq_full\": " << st.hpm_ev_stall_lq << ",\n"
            << "      \"ev_stall_sq_full\": " << st.hpm_ev_stall_sq << ",\n"
            << "      \"ev_stall_chkpt_full\": " << st.hpm_ev_stall_chkpt << ",\n"
            << "      \"ev_stall_freelist\": " << st.hpm_ev_stall_freelist << ",\n"
            << "      \"ev_stall_recovery\": " << st.hpm_ev_stall_recovery << ",\n"
            << "      \"ev_stall_serialize\": " << st.hpm_ev_stall_serialize << ",\n"
            << "      \"rename_fp_stall\": " << st.hpm_rename_fp_stall << ",\n"
            << "      \"rename_vec_stall\": " << st.hpm_rename_vec_stall << "\n"
            << "    },\n"
            << "    \"idle_other_subdiagnosis\": {\n"
            << "      \"rob_empty\": " << st.idle_other_rob_empty << ",\n"
            << "      \"rob_nonempty_iq_nonempty\": " << st.idle_other_rob_nonempty_iq_nonempty << ",\n"
            << "      \"rob_nonempty_intiq_only_empty\": " << st.idle_other_rob_nonempty_intiq_only_empty << ",\n"
            << "      \"rob_nonempty_memiq_only_empty\": " << st.idle_other_rob_nonempty_memiq_only_empty << ",\n"
            << "      \"rename_active_2\": " << st.idle_other_rename_active_2 << ",\n"
            << "      \"rename_active_1\": " << st.idle_other_rename_active_1 << ",\n"
            << "      \"rename_active_0\": " << st.idle_other_rename_active_0 << ",\n"
            << "      \"with_dual_store_limit\": " << st.idle_other_with_dual_store_limit << "\n"
            << "    }\n"
            << "  },\n";

  // Frontend & BPU sub-attribution
  std::cout << "  \"frontend_bpu_attribution\": {\n"
            << "    \"f0_valid_cycles\": " << st.f0_valid_cycles << ",\n"
            << "    \"f1_fire_cycles\": " << st.f1_fire_cycles << ",\n"
            << "    \"bpu_f0_lookups\": " << st.bpu_f0_lookups << ",\n"
            << "    \"ubtb_f0_hits\": " << st.ubtb_f0_hits << ",\n"
            << "    \"ubtb_f0_misses\": " << st.ubtb_f0_misses << ",\n"
            << "    \"ubtb_f0_redirects\": " << st.ubtb_f0_redirects << ",\n"
            << "    \"bpu_f1_valid_cycles\": " << st.bpu_f1_valid_cycles << ",\n"
            << "    \"ubtb_f1_hits\": " << st.ubtb_f1_hits << ",\n"
            << "    \"ubtb_f1_misses\": " << st.ubtb_f1_misses << ",\n"
            << "    \"bpu_f1_override_cycles\": " << st.bpu_f1_override_cycles << ",\n"
            << "    \"bpu_f1_override_from_ubtb_miss\": " << st.bpu_f1_override_from_ubtb_miss << ",\n"
            << "    \"bpu_f1_override_from_ubtb_hit\": " << st.bpu_f1_override_from_ubtb_hit << ",\n"
            << "    \"l1i_hits\": " << st.l1i_hits << ",\n"
            << "    \"l1i_misses\": " << st.l1i_misses << ",\n"
            << "    \"itlb_misses\": " << st.itlb_misses << ",\n"
            << "    \"btb_queries\": " << st.btb_queries << ",\n"
            << "    \"btb_hits\": " << st.btb_hits << ",\n"
            << "    \"bpu_cond_preds\": " << st.bpu_cond_preds << ",\n"
            << "    \"bpu_early_jal\": " << st.bpu_early_jal << ",\n"
            << "    \"ras_call_push\": " << st.ras_call_push << ",\n"
            << "    \"ras_ret_pop\": " << st.ras_ret_pop << ",\n"
            << "    \"retired_ctrl_total\": " << st.retired_ctrl_total << ",\n"
            << "    \"retired_ctrl_by_type\": {\n"
            << "      \"cond\": " << st.retired_br_by_type[0] << ",\n"
            << "      \"jal\": " << st.retired_br_by_type[1] << ",\n"
            << "      \"jalr\": " << st.retired_br_by_type[2] << ",\n"
            << "      \"call\": " << st.retired_br_by_type[3] << ",\n"
            << "      \"ret\": " << st.retired_br_by_type[4] << ",\n"
            << "      \"ind\": " << st.retired_br_by_type[5] << ",\n"
            << "      \"coro\": " << st.retired_br_by_type[6] << "\n"
            << "    },\n"
            << "    \"recover_valid_events\": " << st.recover_valid_events << ",\n"
            << "    \"mispred_by_cause\": {\n"
            << "      \"btb\": " << st.mispred_btb << ",\n"
            << "      \"tage_cond\": " << st.mispred_tage << ",\n"
            << "      \"ras_ret\": " << st.mispred_ras << ",\n"
            << "      \"jalr_ind\": " << st.mispred_jalr << "\n"
            << "    },\n"
            << "    \"hpm_retired_mispred\": {\n"
            << "      \"dir_cond\": " << st.hpm_dir_mispred << ",\n"
            << "      \"tgt_ind_jalr\": " << st.hpm_tgt_mispred << ",\n"
            << "      \"ras_ret\": " << st.hpm_ras_mispred << "\n"
            << "    }\n"
            << "  },\n";

  // Memory / LSU sub-attribution
  std::cout << "  \"memory_lsu_attribution\": {\n"
            << "    \"l1d_hits\": " << st.l1d_hits << ",\n"
            << "    \"l1d_misses\": " << st.l1d_misses << ",\n"
            << "    \"l1d_miss_cold\": " << st.l1d_miss_cold << ",\n"
            << "    \"l1d_miss_conflict\": " << st.l1d_miss_conflict << ",\n"
            << "    \"l1d_dirty_evict\": " << st.l1d_dirty_evict << ",\n"
            << "    \"load_issued\": " << st.load_issued << ",\n"
            << "    \"slf_exact_fwd\": " << st.slf_exact_fwd << ",\n"
            << "    \"slf_partial_or_not_ready\": " << st.slf_partial_or_not_ready << ",\n"
            << "    \"retire_replay\": " << st.retire_replay << ",\n"
            << "    \"avg_mshr_occ\": " << std::fixed << std::setprecision(4)
            << (st.roi_cycles ? double(st.mshr_occ_sum) / double(st.roi_cycles) : 0.0) << ",\n"
            << "    \"mshr_occ_sum\": " << st.mshr_occ_sum << ",\n"
            << "    \"mshr_full_cycles\": " << st.mshr_full_cycles << ",\n"
            << "    \"mshr_full_miss_blocked_cycles\": " << st.mshr_full_miss_blocked_cycles << ",\n"
            << "    \"m2_l0_miss_blocked_cycles\": " << st.m2_l0_miss_blocked_cycles << ",\n"
            << "    \"m2_l1_miss_blocked_cycles\": " << st.m2_l1_miss_blocked_cycles << ",\n"
            << "    \"wbb_full_cycles\": " << st.wbb_full_cycles << ",\n"
            << "    \"l1d_bank_conflicts\": " << st.l1d_bank_conflicts << ",\n"
            << "    \"dtlb_misses\": " << st.dtlb_misses << "\n"
            << "  },\n"
            << "  \"s4_m0_rvc_and_trap_attribution\": {\n"
            << "    \"rvc_f3_hold\": " << st.rvc_f3_hold << ",\n"
            << "    \"rvc_split_solo\": " << st.rvc_split_solo << ",\n"
            << "    \"rvc_f3_phantom\": " << st.rvc_f3_phantom << ",\n"
            << "    \"f3_step_active_cycles\": " << st.f3_step_active_cycles << ",\n"
            << "    \"l1i_imshr_active_cycles\": " << st.l1i_imshr_active_cycles << ",\n"
            << "    \"trap_misalign_ld\": " << st.trap_misalign_ld << ",\n"
            << "    \"trap_misalign_st\": " << st.trap_misalign_st << ",\n"
            << "    \"trap_sync_total\": " << st.trap_sync_total << "\n"
            << "  },\n";

  std::cout << "  \"wall_seconds\": " << std::fixed << std::setprecision(3) << wall_s << ",\n"
            << "  \"uart_lines\": [\n";
  for (size_t i = 0; i < uart_lines.size(); i++) {
    std::cout << "    \"" << json_escape(uart_lines[i]) << "\"" << (i + 1 < uart_lines.size() ? "," : "") << "\n";
  }
  std::cout << "  ]\n}\n";

  return passed ? 0 : 1;
}
