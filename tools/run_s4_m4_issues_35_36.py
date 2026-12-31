#!/usr/bin/env python3
"""
Fursoy S4-M4 Directed Reproducer & Regression Runner for Issues #35 and #36.

Runs on N=2 fursoy_s2_soc with 100%-cycle S2SwmrScoreboard:
  1. Issue #35 (lrsc_nc, Sv39 PBMT=1 NC, PBMT=2 IO, PBMT=0 PMA):
     - 35A: Remote Hart 1 store between Hart 0 LR.D and SC.D MUST fail SC.D (rd != 0).
     - 35B: Dual-hart 500-iter LR.D/SC.D shared counter on PBMT=1/2/0 MUST equal 1000.
     - 35C: Older unresolved NC/IO store (div-delayed address) -> younger LR.D handoff
            verifies exact forwarded/drained data & zero $fatal assertions.
  2. Issue #36 (scan_nc, Sv39 PBMT=1 NC, PBMT=2 IO, PBMT=0 PMA):
     - Hart 0 writes NC/IO word, writes PBMT=0 flag (NO fence), then scans 4 adjacent words
       in a tight loop waiting for Hart 1's reply (64 rounds, max_cycles=50,000).
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import (  # noqa: E402
    compute_rtl_sha256,
    ensure_soc_lib,
    get_build_jobs,
    get_verilator_threads,
    link_verilator_tb,
)

BUILD_DIR = ROOT / "build/s4_m4/issues_35_36"
OUT_JSON = BUILD_DIR / "issues_35_36_report.json"
LINK_LD = ROOT / "software/baremetal/s2_link.ld"
TB_CPP = ROOT / "verification/s2_m4_litmus_tb.cpp"

COMMON_START_ASM = r"""
    .option norvc
    .option norelax

    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrr a0, mhartid
    li   t0, 2
    bgeu a0, t0, _hang

    addi t1, a0, 1
    slli t1, t1, 14
    li   t2, 0x80400000
    add  sp, t2, t1

    csrw mie, zero
    csrci mstatus, 8
    la   t0, _trap_vec
    csrw mtvec, t0

    /* Open PMP all-memory RWX so S-mode Sv39 phases run cleanly */
    li   t0, -1
    srli t0, t0, 10
    csrw pmpaddr0, t0
    li   t0, 0x1F
    csrw pmpcfg0, t0

    call main_hart
_hang:
    wfi
    j    _hang

    .balign 4
_trap_vec:
    csrr t0, mcause
    li   t1, 9
    beq  t0, t1, _handle_secall
    csrr a0, mcause
    csrr a1, mepc
    csrr a2, mtval
    call trap_unexpected
    j    _hang

_handle_secall:
    li   t0, (3 << 11)
    csrs mstatus, t0
    csrw mepc, s2
    mret

    .globl enter_smode_call
enter_smode_call:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   s0, 8(sp)
    sd   s1, 16(sp)
    sd   s2, 24(sp)
    mv   s0, a0
    mv   s1, a1
    li   t0, (3 << 11)
    csrc mstatus, t0
    li   t0, (1 << 11) | (1 << 18)
    csrs mstatus, t0
    la   t0, _smode_tramp
    csrw mepc, t0
    la   s2, _smode_done
    mret

_smode_tramp:
    mv   a0, s1
    jalr ra, 0(s0)
    ecall

_smode_done:
    ld   ra, 0(sp)
    ld   s0, 8(sp)
    ld   s1, 16(sp)
    ld   s2, 24(sp)
    addi sp, sp, 32
    ret
"""

COMMON_SV39_HEADER = r"""
#include <stdint.h>

#define UART_THR       0x10000000ULL
#define PT_L2_PA       0x80500000ULL
#define PT_L1_PA       0x80501000ULL
#define PT_L0_PA       0x80502000ULL

/* Physical data page at 0x8051_0000 aliased across 3 VAs with PBMT=0, 1, 2 */
#define DATA_PA        0x80510000ULL
#define VA_PMA         0x80600000ULL
#define VA_NC          0x80601000ULL
#define VA_IO          0x80602000ULL

/* Shared M-mode/S-mode synchronization page (identity mapped PBMT=0) */
#define SYNC_PA        0x80520000ULL

extern uint64_t enter_smode_call(uint64_t (*fn)(uint64_t), uint64_t arg0);

static inline void uart_putc(char c) { *(volatile uint8_t *)UART_THR = (uint8_t)c; }
static void uart_puts(const char *s) { while (*s) uart_putc(*s++); }
static void uart_hex(uint64_t v) {
    uart_puts("0x");
    for (int i = 60; i >= 0; i -= 4) {
        uint64_t d = (v >> i) & 0xFULL;
        uart_putc((char)(d < 10 ? ('0' + d) : ('a' + d - 10)));
    }
}

static void fail(const char *msg, uint64_t a, uint64_t b) {
    uart_puts("[FAIL] ");
    uart_puts(msg);
    uart_puts(" a="); uart_hex(a);
    uart_puts(" b="); uart_hex(b);
    uart_puts("\n[LITMUS_FAIL]\n");
    while (1) asm volatile("wfi");
}

void trap_unexpected(uint64_t cause, uint64_t epc, uint64_t tval) {
    uart_puts("[FAIL] UNEXPECTED_TRAP cause="); uart_hex(cause);
    uart_puts(" epc="); uart_hex(epc);
    uart_puts(" tval="); uart_hex(tval);
    uart_puts("\n[LITMUS_FAIL]\n");
    while (1) asm volatile("wfi");
}

static void build_sv39_tables_hart0(void) {
    volatile uint64_t *l2 = (volatile uint64_t *)PT_L2_PA;
    volatile uint64_t *l1 = (volatile uint64_t *)PT_L1_PA;
    volatile uint64_t *l0 = (volatile uint64_t *)PT_L0_PA;
    for (int i = 0; i < 512; i++) { l2[i] = 0; l1[i] = 0; l0[i] = 0; }

    /* L2[0]: 0x0000_0000..0x3FFF_FFFF (UART MMIO 1 GiB leaf RW) */
    l2[0] = (0ULL << 10) | 0xC7ULL;
    /* L2[2]: 0x8000_0000..0xBFFF_FFFF -> L1 */
    l2[2] = ((PT_L1_PA >> 12) << 10) | 0x01ULL;
    /* L1[0..127]: 2 MiB identity leaf RWX across 256 MiB DRAM */
    for (int i = 0; i < 128; i++) {
        uint64_t pa = 0x80000000ULL + ((uint64_t)i << 21);
        l1[i] = ((pa >> 12) << 10) | 0xCFULL;
    }
    /* L1[3] (0x8060_0000..0x807F_FFFF) -> L0 table with PBMT=0, 1, 2 aliases to DATA_PA */
    l1[3] = ((PT_L0_PA >> 12) << 10) | 0x01ULL;
    l0[0] = ((DATA_PA >> 12) << 10) | 0xC7ULL | (0ULL << 61); /* VA_PMA */
    l0[1] = ((DATA_PA >> 12) << 10) | 0xC7ULL | (1ULL << 61); /* VA_NC  */
    l0[2] = ((DATA_PA >> 12) << 10) | 0xC7ULL | (2ULL << 61); /* VA_IO  */
    asm volatile("fence rw, rw" ::: "memory");
}

static void enable_sv39_local(void) {
    uint64_t menv = (1ULL << 62) | (1ULL << 7) | (1ULL << 6) | (3ULL << 4);
    asm volatile("csrw 0x30a, %0" :: "r"(menv));
    uint64_t satp_val = (8ULL << 60) | (PT_L2_PA >> 12);
    asm volatile("csrw satp, %0; sfence.vma" :: "r"(satp_val) : "memory");
}
"""

TEST_35_C = COMMON_SV39_HEADER + r"""
static volatile uint64_t *const g_pt_ready  = (volatile uint64_t *)(SYNC_PA + 0x00);
static volatile uint64_t *const g_cmd       = (volatile uint64_t *)(SYNC_PA + 0x40);
static volatile uint64_t *const g_ack       = (volatile uint64_t *)(SYNC_PA + 0x80);
static volatile uint64_t *const g_go_cnt    = (volatile uint64_t *)(SYNC_PA + 0xC0);
static volatile uint64_t *const g_h1_cnt    = (volatile uint64_t *)(SYNC_PA + 0x100);
static volatile uint64_t *const g_cur_va    = (volatile uint64_t *)(SYNC_PA + 0x140);

static uint64_t smode_h0_35(uint64_t arg) {
    (void)arg;
    const uint64_t vas[3] = {VA_NC, VA_IO, VA_PMA};

    /* 35A: Remote Hart 1 store between Hart 0 LR.D and SC.D MUST invalidate reservation */
    for (int m = 0; m < 3; m++) {
        uint64_t va = vas[m];
        *(volatile uint64_t *)VA_PMA = 0x11110000ULL + (uint64_t)m;
        asm volatile("fence rw, rw" ::: "memory");

        uint64_t lr_val = 0, sc_res = 0;
        asm volatile("lr.d %0, (%1)" : "=r"(lr_val) : "r"(va) : "memory");
        *g_cmd = (uint64_t)(m + 1);
        asm volatile("fence rw, w" ::: "memory");
        while (*g_ack < (uint64_t)(m + 1)) {}
        asm volatile("fence r, rw" ::: "memory");

        asm volatile("sc.d %0, %2, (%1)" : "=r"(sc_res) : "r"(va), "r"(0xBAD00000ULL + (uint64_t)m) : "memory");
        if (sc_res == 0) {
            fail("I35A_SC_FALSE_SUCCESS", (uint64_t)m, lr_val);
        }
    }
    uart_puts("[I35A_REMOTE_INV_PASS]\n");

    /* 35B: Dual-hart 500-iter LR.D/SC.D shared counter across PBMT=1 (NC), 2 (IO), 0 (PMA) */
    for (int m = 0; m < 3; m++) {
        uint64_t va = vas[m] + 0x80;
        *(volatile uint64_t *)(VA_PMA + 0x80) = 0;
        *g_cur_va = va;
        *g_h1_cnt = 0;
        asm volatile("fence rw, w" ::: "memory");
        *g_go_cnt = (uint64_t)(m + 1);
        asm volatile("fence rw, w" ::: "memory");

        for (int i = 0; i < 500; i++) {
            uint64_t tmp, sc_res;
            do {
                asm volatile("lr.d %0, (%1)" : "=r"(tmp) : "r"(va) : "memory");
                asm volatile("sc.d %0, %2, (%1)" : "=r"(sc_res) : "r"(va), "r"(tmp + 1ULL) : "memory");
            } while (sc_res != 0);
        }
        while (*g_h1_cnt < (uint64_t)(m + 1)) {}
        asm volatile("fence r, rw" ::: "memory");
        uint64_t final_sum = *(volatile uint64_t *)(VA_PMA + 0x80);
        if (final_sum != 1000ULL) {
            fail("I35B_COUNTER_LOST_UPDATES", (uint64_t)m, final_sum);
        }
    }
    uart_puts("[I35B_DUAL_COUNTER_PASS]\n");

    /* 35C: Older unresolved NC/IO store (div-delayed addr) -> younger LR.D T->T+1 handoff */
    for (int m = 0; m < 2; m++) {
        uint64_t base_va = vas[m] + 0x100;
        for (int r = 0; r < 16; r++) {
            uint64_t expected = 0x35C00000ULL + ((uint64_t)m << 8) + (uint64_t)r;
            uint64_t num = 0x123456789ULL + (uint64_t)r;
            uint64_t den = 7ULL + (uint64_t)(r & 3);
            uint64_t q1, q2, delayed_addr, lr_val;
            asm volatile(
                "divu %0, %3, %4\n"
                "divu %1, %0, %4\n"
                "xor  %2, %1, %1\n"
                "add  %2, %2, %5\n"
                "sd   %6, 0(%2)\n"
                "lr.d %7, 0(%5)\n"
                : "=&r"(q1), "=&r"(q2), "=&r"(delayed_addr), "+r"(num), "+r"(den), "+r"(base_va), "+r"(expected), "=r"(lr_val)
                :
                : "memory"
            );
            if (lr_val != expected) {
                fail("I35C_UNRES_NC_ST_TO_LR", lr_val, expected);
            }
        }
    }
    uart_puts("[I35C_UNRES_NC_ST_LR_HANDOFF_PASS]\n");
    return 0;
}

static uint64_t smode_h1_35(uint64_t arg) {
    (void)arg;
    /* 35A: Remote store on VA_PMA to invalidate Hart 0's NC/IO/PMA reservation */
    for (int m = 0; m < 3; m++) {
        while (*g_cmd < (uint64_t)(m + 1)) {}
        asm volatile("fence r, rw" ::: "memory");
        *(volatile uint64_t *)VA_PMA = 0x22220000ULL + (uint64_t)m;
        asm volatile("fence rw, w" ::: "memory");
        *g_ack = (uint64_t)(m + 1);
    }

    /* 35B: Dual-hart 500-iter LR/SC increments */
    for (int m = 0; m < 3; m++) {
        while (*g_go_cnt < (uint64_t)(m + 1)) {}
        asm volatile("fence r, rw" ::: "memory");
        uint64_t va = *g_cur_va;
        for (int i = 0; i < 500; i++) {
            uint64_t tmp, sc_res;
            do {
                asm volatile("lr.d %0, (%1)" : "=r"(tmp) : "r"(va) : "memory");
                asm volatile("sc.d %0, %2, (%1)" : "=r"(sc_res) : "r"(va), "r"(tmp + 1ULL) : "memory");
            } while (sc_res != 0);
        }
        asm volatile("fence rw, w" ::: "memory");
        *g_h1_cnt = (uint64_t)(m + 1);
    }
    return 0;
}

void main_hart(uint64_t hartid) {
    if (hartid == 0) {
        *g_pt_ready = 0; *g_cmd = 0; *g_ack = 0; *g_go_cnt = 0; *g_h1_cnt = 0;
        build_sv39_tables_hart0();
        *g_pt_ready = 1;
        asm volatile("fence rw, w" ::: "memory");
        enable_sv39_local();
        enter_smode_call(smode_h0_35, 0);
        uart_puts("[ISSUE35_LRSC_NC_PASS]\n");
        uart_puts("[ALL_PASS]\n");
        uart_puts("[LITMUS_ALL_PASS]\n");
    } else {
        while (*g_pt_ready == 0) {}
        asm volatile("fence r, rw" ::: "memory");
        enable_sv39_local();
        enter_smode_call(smode_h1_35, 0);
    }
    while (1) asm volatile("wfi");
}
"""

TEST_36_C = COMMON_SV39_HEADER + r"""
static volatile uint64_t *const g_pt_ready = (volatile uint64_t *)(SYNC_PA + 0x00);
static volatile uint64_t *const g_flag     = (volatile uint64_t *)(SYNC_PA + 0x40);
static volatile uint64_t *const g_reply    = (volatile uint64_t *)(SYNC_PA + 0x80);
static volatile uint64_t *const g_mode_idx = (volatile uint64_t *)(SYNC_PA + 0xC0);

/* Tight 4-word scan loop (adjacent words in same page) after NC/IO store + PBMT=0 flag (NO fence!) */
static uint64_t smode_h0_36(uint64_t arg) {
    (void)arg;
    const uint64_t vas[3] = {VA_NC, VA_IO, VA_PMA};
    volatile uint64_t *scan = (volatile uint64_t *)(SYNC_PA + 0x200);
    scan[0] = 0; scan[1] = 0; scan[2] = 0; scan[3] = 0;

    for (int m = 0; m < 3; m++) {
        volatile uint64_t *msg_va = (volatile uint64_t *)(vas[m] + 0x40);
        *g_mode_idx = (uint64_t)m;
        for (uint64_t r = 1; r <= 32; r++) {
            uint64_t token = ((uint64_t)(m + 1) << 32) | r;
            /* Write NC/IO word, then write PBMT=0 flag with NO fence, then tight 4-load scan loop! */
            *msg_va = token;
            *g_flag = token;
            uint64_t r0, r1, r2, r3, got;
            asm volatile(
                "1:\n"
                "  ld  %0, 0(%5)\n"
                "  ld  %1, 8(%5)\n"
                "  ld  %2, 16(%5)\n"
                "  ld  %3, 24(%5)\n"
                "  ld  %4, 0(%6)\n"
                "  bne %4, %7, 1b\n"
                : "=&r"(r0), "=&r"(r1), "=&r"(r2), "=&r"(r3), "=&r"(got)
                : "r"(scan), "r"(g_reply), "r"(token)
                : "memory"
            );
            (void)r0; (void)r1; (void)r2; (void)r3;
        }
    }
    return 0;
}

static uint64_t smode_h1_36(uint64_t arg) {
    (void)arg;
    const uint64_t vas[3] = {VA_NC, VA_IO, VA_PMA};
    for (int m = 0; m < 3; m++) {
        volatile uint64_t *msg_va = (volatile uint64_t *)(vas[m] + 0x40);
        for (uint64_t r = 1; r <= 32; r++) {
            uint64_t token = ((uint64_t)(m + 1) << 32) | r;
            while (*g_flag != token) {}
            /* Wait until Hart 0's NC/IO store is visible (on buggy RTL, Hart 0's scan loop starves sq_hd_is_nc drain!) */
            while (*msg_va != token) {}
            *g_reply = token;
        }
    }
    return 0;
}

void main_hart(uint64_t hartid) {
    if (hartid == 0) {
        *g_pt_ready = 0; *g_flag = 0; *g_reply = 0; *g_mode_idx = 0;
        build_sv39_tables_hart0();
        *g_pt_ready = 1;
        asm volatile("fence rw, w" ::: "memory");
        enable_sv39_local();
        enter_smode_call(smode_h0_36, 0);
        uart_puts("[ISSUE36_SCAN_NC_PASS]\n");
        uart_puts("[ALL_PASS]\n");
        uart_puts("[LITMUS_ALL_PASS]\n");
    } else {
        while (*g_pt_ready == 0) {}
        asm volatile("fence r, rw" ::: "memory");
        enable_sv39_local();
        enter_smode_call(smode_h1_36, 0);
    }
    while (1) asm volatile("wfi");
}
"""


def compile_elf(name: str, c_src: str) -> Path:
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    s_path = BUILD_DIR / f"{name}_start.S"
    c_path = BUILD_DIR / f"{name}.c"
    elf = BUILD_DIR / f"{name}.elf"
    s_path.write_text(COMMON_START_ASM, encoding="utf-8")
    c_path.write_text(c_src, encoding="utf-8")
    res = subprocess.run(
        [
            "riscv64-linux-gnu-gcc", "-march=rv64imafd_zba_zbb_zicsr_zifencei", "-mabi=lp64d",
            "-mcmodel=medany", "-O2", "-nostdlib", "-ffreestanding", "-static", "-Wl,--build-id=none",
            "-T", str(LINK_LD), str(s_path), str(c_path), "-o", str(elf),
        ],
        cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    if res.returncode != 0:
        raise RuntimeError(f"GCC failed for {name}:\n{res.stdout}")
    return elf


def run_case(sim_bin: Path, name: str, elf: Path, max_cycles: int, req_tags: list[str]) -> dict:
    t0 = time.monotonic()
    proc = subprocess.run(
        [str(sim_bin), str(elf), str(max_cycles)],
        cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    out = proc.stdout
    for ln in out.splitlines():
        if ln.startswith("[UART]") or "FAIL" in ln or "ASSERTION" in ln or "cycles" in ln:
            print(f"  [{name}] {ln}")
    tags_ok = all(t in out for t in req_tags) and ("[FAIL]" not in out) and ("ASSERTION FAILED" not in out)
    m_cyc = re.search(r'"cycles"\s*:\s*(\d+)', out)
    m_sb = re.search(r'"sb_ok"\s*:\s*(true|false)', out)
    m_swmr = re.search(r'"swmr_violations"\s*:\s*(\d+)', out)
    cycles = int(m_cyc.group(1)) if m_cyc else max_cycles
    sb_ok = (m_sb.group(1) == "true") if m_sb else False
    swmr_v = int(m_swmr.group(1)) if m_swmr else -1
    passed = tags_ok and sb_ok and (swmr_v == 0) and (cycles < max_cycles)
    return {
        "name": name,
        "status": "PASS" if passed else "FAIL",
        "cycles": cycles,
        "max_cycles": max_cycles,
        "tags_ok": tags_ok,
        "sb_ok": sb_ok,
        "swmr_violations": swmr_v,
        "fatal_hit": ("ASSERTION FAILED" in out) or ("$fatal" in out),
        "elapsed_seconds": round(time.monotonic() - t0, 2),
        "fail_lines": [ln for ln in out.splitlines() if "FAIL" in ln or "ASSERTION" in ln][:5],
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Run Issues #35 (lrsc_nc) and #36 (scan_nc) directed SMP suite")
    ap.add_argument("--max-cycles-35", type=int, default=350000)
    ap.add_argument("--max-cycles-36", type=int, default=50000)
    ap.add_argument("--out", type=Path, default=OUT_JSON)
    args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    jobs = get_build_jobs()
    threads = get_verilator_threads()
    soc_mdir, soc_lib, g_objs, _, _ = ensure_soc_lib(num_harts=2, jobs=jobs, threads=threads, smp_coherence_en=1)
    sim_bin = BUILD_DIR / "Vs2_issues_35_36"
    link_verilator_tb(2, TB_CPP, soc_mdir, soc_lib, g_objs, sim_bin, threads)

    elf35 = compile_elf("issue35_lrsc_nc", TEST_35_C)
    elf36 = compile_elf("issue36_scan_nc", TEST_36_C)

    print("=== [1/2] Issue #35: lrsc_nc (N=2, Sv39 PBMT=1,2,0, 100% SWMR) ===")
    r35 = run_case(
        sim_bin, "issue35_lrsc_nc", elf35, args.max_cycles_35,
        ["[I35A_REMOTE_INV_PASS]", "[I35B_DUAL_COUNTER_PASS]", "[I35C_UNRES_NC_ST_LR_HANDOFF_PASS]", "[ISSUE35_LRSC_NC_PASS]", "[ALL_PASS]"],
    )
    print("=== [2/2] Issue #36: scan_nc (N=2, Sv39 PBMT=1,2,0, max_cycles=50,000, 100% SWMR) ===")
    r36 = run_case(
        sim_bin, "issue36_scan_nc", elf36, args.max_cycles_36,
        ["[ISSUE36_SCAN_NC_PASS]", "[ALL_PASS]"],
    )

    overall = (r35["status"] == "PASS") and (r36["status"] == "PASS")
    report = {
        "schema_version": "fursoy.s4_m4.issues_35_36.v1",
        "timestamp_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "status": "PASS" if overall else "FAIL",
        "issue35_lrsc_nc": r35,
        "issue36_scan_nc": r36,
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"[ISSUES #35/#36] OVERALL={report['status']} | #35={r35['status']} ({r35['cycles']} cyc) | #36={r36['status']} ({r36['cycles']} cyc) -> {args.out}")
    return 0 if overall else 1


if __name__ == "__main__":
    raise SystemExit(main())
