#!/usr/bin/env python3
"""Fursoy Slice-3B (S3B-M2b) Dedicated SMP (N=2 & N=4) Zicboz cbo.zero + Sstc Coherence & IRQ Runner.

Compiles a multi-hart bare-metal test exercising:
  1. Hardware stimecmp reset == 0xFFFF_FFFF_FFFF_FFFF on all N harts (frozen slice3-v1.md §4.2)
  2. Local LR.D -> cbo.zero -> SC.D invalidation on same 64B line (frozen slice3-v1.md §4.2)
  3. Cross-hart SMP cbo.zero coherence under S2SwmrScoreboard:
     - 3a: Hart 0 dirty-in-M + active LR.D -> Hart 1 cbo.zero -> Hart 0 SC.D fails & all N harts read 8x0
           (adjacent +/-64B lines preserved)
     - 3b: All N harts shared-in-S -> Hart (N-1) cbo.zero (COH_UPGRADE) -> all N harts read 8x0
     - 3c: 16-round rotating fill + unaligned cbo.zero across all N harts
  4. All N harts live CLINT mtime + S-mode Sstc timer IRQ (scause=0x8000000000000005):
     - Shot 1: active spin wait with stimecmp = rdtime + delta
     - Shot 2: WFI wakeup via Sstc timer IRQ
     - Plus S-mode cbo.zero with menvcfg.CBZE=1 on per-hart private line

Runs on BOTH N=2 and N=4 with full S2SwmrScoreboard (0 SWMR/meta/inclusion/data violations).
Writes report strictly to build/s3b_m2b/smp_sstc_zicboz.json.
"""

from __future__ import annotations

import json
import sys
import time
from datetime import datetime, timezone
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
    run_cmd,
)

BUILD_ROOT = ROOT / "build/s3b_m2b/smp_test"
REPORT = ROOT / "build/s3b_m2b/smp_sstc_zicboz.json"
LINK_LD = ROOT / "software/baremetal/s2_link.ld"
TB_CPP = ROOT / "verification/s2_m2_tb.cpp"

SMP_TEST_ASM = r"""
    .option norvc
    .option norelax

#ifndef NUM_HARTS
#define NUM_HARTS 2
#endif

.equ UART_THR,        0x10000000
.equ PRIV_RAM_BASE,   0x80400000
.equ SHM_BASE,        0x80500000

/* Test lines (64B aligned, separated for clean adjacency checks) */
.equ LINE_LOCAL,      0x80500040
.equ LINE_A_ADJ0,     0x80500100
.equ LINE_A,          0x80500140
.equ LINE_A_ADJ1,     0x80500180
.equ LINE_B,          0x80500200
.equ LINE_C,          0x80500300
.equ PRIV_CZ_BASE,    0x80501000  /* 64B per hart */
.equ BAR_BASE,        0x80510000  /* 64B per barrier round */

    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrr s0, mhartid
    li   t0, NUM_HARTS
    bgeu s0, t0, test_fail

    /* -------------------------------------------------------------------------
     * Test 1: Hardware stimecmp reset MUST equal 0xFFFF_FFFF_FFFF_FFFF on all N harts!
     * (Must execute BEFORE any write to stimecmp!)
     * ------------------------------------------------------------------------- */
    csrr t0, 0x14d
    li   t1, -1
    bne  t0, t1, test_fail

    /* Per-hart stack */
    slli t1, s0, 14
    li   t2, PRIV_RAM_BASE + 0x4000
    add  sp, t2, t1

    /* Basic CSR init + all-memory PMP entry 0 (NAPOT RWX) for S-mode */
    csrw mie, zero
    csrci mstatus, 8
    la   t0, m_trap_entry
    csrw mtvec, t0
    li   t0, -1
    csrw pmpaddr0, t0
    li   t0, 0x1f
    csrw pmpcfg0, t0

    /* Barrier round counter in s1 */
    li   s1, 0

    /* -------------------------------------------------------------------------
     * Test 2: Local LR.D -> cbo.zero -> SC.D invalidation (Hart 0)
     * ------------------------------------------------------------------------- */
    bnez s0, .Lt2_done
    li   s2, LINE_LOCAL
    li   t0, 0x1122334455667788
    li   t1, 0
    li   t2, 64
1:  add  t3, s2, t1
    sd   t0, 0(t3)
    addi t1, t1, 8
    blt  t1, t2, 1b

    addi t4, s2, 8
    lr.d t5, (t4)
    bne  t5, t0, test_fail
    addi a0, s2, 0x37
    .word 0x0045200f            /* cbo.zero (a0) -> MUST invalidate local LR/SC reservation! */
    li   t6, 0xdeadbeef
    sc.d t5, t6, (t4)
    beqz t5, test_fail          /* SC.D MUST FAIL (t5 != 0)! */

    /* Verify all 8 DWs of LINE_LOCAL == 0 */
    li   t1, 0
2:  add  t3, s2, t1
    ld   t5, 0(t3)
    bnez t5, test_fail
    addi t1, t1, 8
    blt  t1, t2, 2b
    la   a0, msg_t12_pass
    call uart_puts
.Lt2_done:
    call barrier

    /* -------------------------------------------------------------------------
     * Test 3a: Cross-hart dirty-in-M + remote LR.D invalidated by Hart 1 cbo.zero
     * ------------------------------------------------------------------------- */
    bnez s0, .Lt3a_other
    /* Hart 0 fills LINE_A_ADJ0, LINE_A (dirty M), LINE_A_ADJ1 and acquires LR.D on LINE_A+0x10 */
    li   s2, LINE_A_ADJ0
    li   t0, 0xaaaa111122223333
    li   t1, 0
    li   t2, 64
1:  add  t3, s2, t1
    sd   t0, 0(t3)
    addi t1, t1, 8
    blt  t1, t2, 1b

    li   s2, LINE_A
    li   t0, 0xbbbb444455556666
    li   t1, 0
2:  add  t3, s2, t1
    sd   t0, 0(t3)
    addi t1, t1, 8
    blt  t1, t2, 2b

    li   s2, LINE_A_ADJ1
    li   t0, 0xcccc777788889999
    li   t1, 0
3:  add  t3, s2, t1
    sd   t0, 0(t3)
    addi t1, t1, 8
    blt  t1, t2, 3b

    li   s2, LINE_A + 0x10
    lr.d t5, (s2)               /* Hold active reservation on LINE_A! */
    li   t0, 0xbbbb444455556666
    bne  t5, t0, test_fail
.Lt3a_other:
    call barrier

    /* Hart 1 executes unaligned cbo.zero on LINE_A + 0x29 -> COH_GETM invalidates Hart 0! */
    li   t0, 1
    bne  s0, t0, .Lt3a_after_cz
    li   a0, LINE_A + 0x29
    .word 0x0045200f            /* cbo.zero (a0) */
.Lt3a_after_cz:
    call barrier

    /* Hart 0 executes SC.D on LINE_A+0x10 -> MUST FAIL because Hart 1 cbo.zero snooped-invalidated it! */
    bnez s0, .Lt3a_verify
    li   s2, LINE_A + 0x10
    li   t6, 0x9999999999999999
    sc.d t5, t6, (s2)
    beqz t5, test_fail          /* Remote SC.D MUST FAIL! */
.Lt3a_verify:
    call barrier

    /* ALL N harts verify LINE_A == 8x0 and adjacent lines intact! */
    li   s2, LINE_A
    li   t1, 0
    li   t2, 64
1:  add  t3, s2, t1
    ld   t5, 0(t3)
    bnez t5, test_fail
    addi t1, t1, 8
    blt  t1, t2, 1b

    li   t0, 0xaaaa111122223333
    li   s2, LINE_A_ADJ0
    ld   t5, 0(s2)
    bne  t5, t0, test_fail
    ld   t5, 56(s2)
    bne  t5, t0, test_fail

    li   t0, 0xcccc777788889999
    li   s2, LINE_A_ADJ1
    ld   t5, 0(s2)
    bne  t5, t0, test_fail
    ld   t5, 56(s2)
    bne  t5, t0, test_fail
    call barrier

    /* -------------------------------------------------------------------------
     * Test 3b: Shared-in-S across all N harts -> Hart (N-1) cbo.zero (COH_UPGRADE)
     * ------------------------------------------------------------------------- */
    bnez s0, .Lt3b_rd
    li   s2, LINE_B
    li   t0, 0x5555aaaa3333cccc
    li   t1, 0
    li   t2, 64
1:  add  t3, s2, t1
    sd   t0, 0(t3)
    addi t1, t1, 8
    blt  t1, t2, 1b
.Lt3b_rd:
    call barrier
    /* Every hart reads LINE_B -> transitions line into MESI_S across all N L1Ds */
    li   s2, LINE_B
    li   t0, 0x5555aaaa3333cccc
    ld   t5, 0(s2)
    bne  t5, t0, test_fail
    ld   t5, 56(s2)
    bne  t5, t0, test_fail
    call barrier

    /* Hart (N-1) issues cbo.zero on LINE_B + 0x3F -> COH_UPGRADE invalidates all other harts! */
    li   t0, NUM_HARTS - 1
    bne  s0, t0, .Lt3b_chk
    li   a0, LINE_B + 0x3f
    .word 0x0045200f
.Lt3b_chk:
    call barrier
    /* All N harts verify LINE_B == 8x0 */
    li   s2, LINE_B
    li   t1, 0
    li   t2, 64
1:  add  t3, s2, t1
    ld   t5, 0(t3)
    bnez t5, test_fail
    addi t1, t1, 8
    blt  t1, t2, 1b
    call barrier

    /* -------------------------------------------------------------------------
     * Test 3c: 16-round rotating fill + unaligned cbo.zero across all N harts
     * ------------------------------------------------------------------------- */
    li   s3, 0
    li   s4, 16
.Lt3c_loop:
    /* writer = s3 % NUM_HARTS */
    li   t0, NUM_HARTS - 1
    and  t1, s3, t0
    bne  s0, t1, .Lt3c_after_wr
    li   s2, LINE_C
    li   t2, 0xcafe0000
    or   t2, t2, s3
    li   t3, 0
    li   t4, 64
1:  add  t5, s2, t3
    sd   t2, 0(t5)
    addi t3, t3, 8
    blt  t3, t4, 1b
.Lt3c_after_wr:
    call barrier
    /* zeroer = (s3 + 1) % NUM_HARTS */
    addi t1, s3, 1
    li   t0, NUM_HARTS - 1
    and  t1, t1, t0
    bne  s0, t1, .Lt3c_after_cz
    slli t2, s3, 2
    andi t2, t2, 63
    li   a0, LINE_C
    add  a0, a0, t2
    .word 0x0045200f
.Lt3c_after_cz:
    call barrier
    li   s2, LINE_C
    li   t3, 0
    li   t4, 64
1:  add  t5, s2, t3
    ld   t6, 0(t5)
    bnez t6, test_fail
    addi t3, t3, 8
    blt  t3, t4, 1b
    call barrier
    addi s3, s3, 1
    blt  s3, s4, .Lt3c_loop
    bnez s0, .Lt3_msg_done
    la   a0, msg_t3_pass
    call uart_puts
.Lt3_msg_done:

    /* -------------------------------------------------------------------------
     * Test 4: All N harts live CLINT mtime + S-mode Sstc Timer IRQ (spin + WFI)
     *         + S-mode cbo.zero with menvcfg.CBZE=1
     * ------------------------------------------------------------------------- */
    li   t0, 0x222
    csrw mideleg, t0
    li   t0, 7
    csrw mcounteren, t0         /* CY | TM | IR */
    li   t0, 1
    slli t0, t0, 63
    ori  t0, t0, 0x80           /* menvcfg.STCE=1 | menvcfg.CBZE=1 */
    csrw 0x30a, t0
    la   t0, s_irq_handler
    csrw stvec, t0
    li   t0, 0x20
    csrw sie, t0                /* STIE */
    li   t0, -1
    csrw 0x14d, t0              /* disarm */

    /* Fill private S-mode cbo.zero target line with non-zero pattern */
    slli t1, s0, 6
    li   s5, PRIV_CZ_BASE
    add  s5, s5, t1
    li   t2, 0x1234567890abcdef
    sd   t2, 0(s5)
    sd   t2, 56(s5)

    /* Enter S-mode */
    li   s6, 0                  /* S-mode timer IRQ count */
    la   t0, s_mode_entry
    csrw mepc, t0
    li   t1, (1 << 11)          /* MPP=S */
    csrw mstatus, t1
    mret

s_mode_entry:
    /* S-mode cbo.zero on private line (menvcfg.CBZE=1) */
    addi a0, s5, 0x1b
    .word 0x0045200f
    ld   t0, 0(s5)
    ld   t1, 56(s5)
    or   t0, t0, t1
    bnez t0, s_fail

    /* Enable S-mode interrupts */
    csrsi sstatus, 2            /* SIE=1 */

    /* Shot 1: schedule stimecmp = rdtime + 40 + hartid*16 and spin */
    csrr t0, time
    slli t1, s0, 4
    addi t1, t1, 40
    add  t0, t0, t1
    csrw 0x14d, t0
1:  li   t2, 1
    blt  s6, t2, 1b

    /* Shot 2: schedule stimecmp = rdtime + 40 + hartid*16 and wait in WFI */
    csrr t0, time
    slli t1, s0, 4
    addi t1, t1, 40
    add  t0, t0, t1
    csrw 0x14d, t0
2:  li   t2, 2
    bge  s6, t2, 3f
    wfi
    j    2b
3:
    csrci sstatus, 2
    csrr t0, sip
    andi t0, t0, 0x20
    bnez t0, s_fail             /* STIP must be 0 after handler wrote stimecmp=-1 */
    ecall                       /* return cleanly to M-mode */

s_fail:
    /* Trigger recognizable trap to fail */
    li   t0, 0xdead
    csrw sscratch, t0
    ebreak

after_smode:
    call barrier
    bnez s0, .Lpark
    la   a0, msg_t4_pass
    call uart_puts
    la   a0, msg_all_pass
    call uart_puts
.Lpark:
    wfi
    j    .Lpark

test_fail:
    la   a0, msg_fail
    call uart_puts
    li   t0, UART_THR
    addi t1, s0, '0'
    sb   t1, 0(t0)
    li   t1, ']'
    sb   t1, 0(t0)
    li   t1, '\n'
    sb   t1, 0(t0)
1:  wfi
    j    1b

/* =============================================================================
 * S-Mode Trap Handler (Sstc Supervisor Timer Interrupt)
 * ============================================================================= */
    .balign 4
s_irq_handler:
    csrr t0, scause
    li   t1, 1
    slli t1, t1, 63
    ori  t1, t1, 5
    bne  t0, t1, s_fail
    li   t2, -1
    csrw 0x14d, t2              /* clear STIP */
    addi s6, s6, 1
    sret

/* =============================================================================
 * M-Mode Trap Handler (S-mode ECALL return)
 * ============================================================================= */
    .balign 4
m_trap_entry:
    csrr t0, mcause
    li   t1, 9
    bne  t0, t1, test_fail
    li   t0, (3 << 11)
    csrs mstatus, t0
    la   t0, after_smode
    csrw mepc, t0
    mret

/* =============================================================================
 * Multi-Hart Barrier (one 64B line per round, 1 byte per hart)
 * ============================================================================= */
barrier:
    slli t0, s1, 6
    li   t1, BAR_BASE
    add  t1, t1, t0
    fence rw, rw
    add  t2, t1, s0
    li   t3, 1
    sb   t3, 0(t2)
    fence rw, rw
1:  li   t4, 0
    li   t5, NUM_HARTS
2:  add  t6, t1, t4
    lbu  t3, 0(t6)
    beqz t3, 1b
    addi t4, t4, 1
    blt  t4, t5, 2b
    fence rw, rw
    addi s1, s1, 1
    ret

uart_puts:
    li   t0, UART_THR
1:  lbu  t1, 0(a0)
    beqz t1, 2f
    sb   t1, 0(t0)
    addi a0, a0, 1
    j    1b
2:  ret

    .section .rodata
msg_t12_pass: .asciz "[T1_STIMECMP_RESET_AND_T2_LOCAL_LRSC_CBOZERO_PASS]\n"
msg_t3_pass:  .asciz "[T3_SMP_CBOZERO_COH_AND_REMOTE_LRSC_PASS]\n"
msg_t4_pass:  .asciz "[T4_ALL_HARTS_SSTC_SPIN_WFI_IRQ_PASS]\n"
msg_all_pass: .asciz "[ALL_PASS]\n"
msg_fail:     .asciz "[FAIL_H"
"""


def run_config(num_harts: int) -> dict:
    cfg_dir = BUILD_ROOT / f"n{num_harts}"
    cfg_dir.mkdir(parents=True, exist_ok=True)
    asm_path = cfg_dir / f"s3b_m2b_smp_n{num_harts}.S"
    elf_path = cfg_dir / f"s3b_m2b_smp_n{num_harts}.elf"
    asm_path.write_text(SMP_TEST_ASM, encoding="utf-8")

    gcc_cmd = [
        "riscv64-unknown-elf-gcc",
        "-O2",
        "-march=rv64ima_zicsr_zifencei",
        "-mabi=lp64",
        "-mcmodel=medany",
        "-mno-relax",
        "-nostdlib",
        "-nostartfiles",
        "-Wl,--no-relax",
        "-Wl,--build-id=none",
        f"-DNUM_HARTS={num_harts}",
        "-T", str(LINK_LD),
        str(asm_path),
        "-o", str(elf_path),
    ]
    rc, out = run_cmd(gcc_cmd)
    if rc != 0:
        raise RuntimeError(f"GCC failed for N={num_harts}:\n{out}")

    jobs = get_build_jobs()
    threads = get_verilator_threads()
    soc_mdir, soc_lib, global_objs, soc_s, rebuilt = ensure_soc_lib(
        num_harts, jobs=jobs, threads=threads, log_path=cfg_dir / "build.log"
    )
    sim_bin, link_s = link_verilator_tb(
        num_harts, TB_CPP, soc_mdir, soc_lib, global_objs,
        cfg_dir / f"Vs3b_m2b_smp_n{num_harts}_t{threads}", threads,
        extra_include_dirs=[ROOT / "verification"],
    )
    t_sim0 = time.monotonic()
    rc, sim_out = run_cmd([str(sim_bin), str(elf_path), "400000"])
    sim_s = time.monotonic() - t_sim0
    (cfg_dir / "sim.log").write_text(sim_out, encoding="utf-8")
    print(sim_out, flush=True)

    json_start = sim_out.rfind('{\n  "status":')
    tb_data = json.loads(sim_out[json_start:]) if json_start != -1 else {"status": "fail"}
    required_tags = (
        "[T1_STIMECMP_RESET_AND_T2_LOCAL_LRSC_CBOZERO_PASS]",
        "[T3_SMP_CBOZERO_COH_AND_REMOTE_LRSC_PASS]",
        "[T4_ALL_HARTS_SSTC_SPIN_WFI_IRQ_PASS]",
        "[ALL_PASS]",
    )
    tags_ok = all(tag in sim_out for tag in required_tags) and ("[FAIL_H" not in sim_out)
    sb_ok = (
        tb_data.get("sb_ok") is True
        and tb_data.get("swmr_violations") == 0
        and tb_data.get("metadata_violations") == 0
        and tb_data.get("inclusion_violations") == 0
        and tb_data.get("data_coherence_violations") == 0
        and int(tb_data.get("cycles", 0)) > 0
        and tb_data.get("sb_cycle_checks") == tb_data.get("cycles")
    )
    commits = tb_data.get("per_hart_commits", [])
    harts_ok = (len(commits) == num_harts) and all(int(c) > 1000 for c in commits)
    passed = tags_ok and sb_ok and harts_ok
    tb_data["tags_ok"] = tags_ok
    tb_data["harts_ok"] = harts_ok
    tb_data["status"] = "pass" if passed else "fail"
    tb_data["sim_seconds"] = round(sim_s, 2)
    if not passed:
        raise RuntimeError(
            f"S3B-M2b SMP test FAILED for N={num_harts} "
            f"(tags_ok={tags_ok}, sb_ok={sb_ok}, harts_ok={harts_ok})"
        )
    return tb_data


def main() -> int:
    t0 = time.time()
    BUILD_ROOT.mkdir(parents=True, exist_ok=True)
    results = {}
    all_pass = True

    for n in (2, 4):
        print(f"\n=== [S3B-M2b SMP cbo.zero + Sstc Test N={n}] ===", flush=True)
        try:
            results[f"n{n}"] = run_config(n)
        except Exception as exc:
            print(f"ERROR: {exc}", file=sys.stderr)
            results[f"n{n}"] = {"status": "fail", "error": str(exc)}
            all_pass = False

    report = {
        "schema_version": "fursoy.s3b_m2b.smp_sstc_zicboz.v1",
        "milestone": "S3B-M2b",
        "status": "pass" if all_pass else "fail",
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "elapsed_seconds": round(time.time() - t0, 2),
        "rtl_sha256": compute_rtl_sha256(),
        "configs": results,
    }
    REPORT.parent.mkdir(parents=True, exist_ok=True)
    REPORT.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"\n=== S3B-M2b SMP Test Overall: {report['status'].upper()} ({report['elapsed_seconds']}s) ===")
    print(f"Report written: {REPORT.relative_to(ROOT)}")
    return 0 if all_pass else 1


if __name__ == "__main__":
    raise SystemExit(main())
