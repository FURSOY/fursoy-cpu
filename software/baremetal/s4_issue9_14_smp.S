/*
 * Fursoy Issues #9 & #14 Directed 2-Hart SMP Coherence Regressions
 * (Verified under 100%-cycle S2SwmrScoreboard)
 *
 *   Phase 1 (#9  lrsc_dirty_evict):
 *     Hart 1 dirties X's line (+8 companion word), executes lr.d / sc.d (128 rounds) +
 *     lr.d.aqrl / sc.d.rl (128 rounds) = 256 rounds followed immediately (no fence) by
 *     8 same-set L1D conflict loads (+4 KiB stride, forcing dirty PutM eviction to L2 DIR_E)
 *     while Hart 0 executes 256 amoadd.d increments on X -> assert *X == 512 (0 lost increments).
 *
 *   Phase 2 (#9  corr_dirty_evict_nofence):
 *     256 rounds: Hart 0 monotonically writes X = 1..256; Hart 1 dirties X+8 then issues
 *     unfenced `ld t0, 0(X); ld t1, 0(X)` + 8 same-set conflict loads -> assert t1 >= t0.
 *
 *   Phase 3 (#14 lrsc_mshr_drain_snoop):
 *     200 rounds: Hart 1 evicts X's line, executes `lr.d t0, 0(X)` + 12 loads to offsets
 *     +8..+56 of X's same 64B line (filling MSHR waiters so MSHR_DRAIN_WAITERS stays active!)
 *     + `sc.d` while Hart 0 executes 200 amoadd.d increments on X -> assert *X == 400 (0 lost).
 *
 *   Phase 4 (#14 corr_mshr_drain_nofence):
 *     256 rounds: Hart 0 monotonically writes X = 1..256; Hart 1 evicts X then issues
 *     unfenced `ld t0, 0(X); ld t1, 0(X)` + 7 same-line trailing loads (+8..+56) -> assert t1 >= t0.
 */

    .option norelax

.equ UART_THR,       0x10000000
.equ PRIV_RAM_BASE,  0x80400000

/* 64B-aligned test lines (4 KiB = 0x1000 stride maps to identical L1D set!) */
.equ LINE_X1,        0x80500000
.equ LINE_X2,        0x80510000
.equ LINE_X3,        0x80520000
.equ LINE_X4,        0x80530000
.equ LINE_DONE2,     0x80540000
.equ LINE_DONE4,     0x80540040
.equ LINE_BAR0,      0x80540100
.equ LINE_BAR1,      0x80540140
.equ LINE_BAR2,      0x80540180
.equ LINE_BAR3,      0x805401C0
.equ LINE_BAR4,      0x80540200

.equ P1_ROUNDS,      256
.equ P2_ROUNDS,      256
.equ P3_ROUNDS,      200
.equ P4_ROUNDS,      256

    .section .text.init,"ax",@progbits
    .option norvc
    .globl _start
_start:
    csrr s0, mhartid
    li   t0, 2
    bgeu s0, t0, test_fail

    slli t1, s0, 14
    li   t2, PRIV_RAM_BASE + 0x4000
    add  sp, t2, t1

    csrw mie, zero
    csrci mstatus, 8
    la   t0, test_fail
    csrw mtvec, t0

    /* Hart 0 initializes shared lines before barrier 0 */
    bnez s0, .Linit_bar
    li   t0, LINE_X1
    sd   zero, 0(t0)
    sd   zero, 8(t0)
    li   t0, LINE_X2
    sd   zero, 0(t0)
    sd   zero, 8(t0)
    li   t0, LINE_X3
    sd   zero, 0(t0)
    li   t0, LINE_X4
    sd   zero, 0(t0)
    li   t0, LINE_DONE2
    sd   zero, 0(t0)
    li   t0, LINE_DONE4
    sd   zero, 0(t0)
    fence rw, rw
.Linit_bar:
    li   a0, LINE_BAR0
    call barrier_2h

    /* =========================================================================
     * PHASE 1 (#9): lrsc_dirty_evict (256 rounds: 128 lr.d/sc.d + 128 lr.d.aqrl/sc.d.rl)
     * ========================================================================= */
    li   s1, LINE_X1
    li   s2, P1_ROUNDS
    bnez s0, .Lp1_h1

    /* Hart 0: 256 amoadd.d increments on X1 */
    li   t0, 0
    li   t1, 1
.Lp1_h0_loop:
    amoadd.d.aqrl zero, t1, (s1)
    /* small delay to interleave with Hart 1's dirty eviction window */
    nop
    nop
    nop
    nop
    addi t0, t0, 1
    bltu t0, s2, .Lp1_h0_loop
    j    .Lp1_done

.Lp1_h1:
    /* Hart 1: 128 plain lr.d/sc.d + 128 lr.d.aqrl/sc.d.rl with immediate 8-way same-set eviction */
    li   t0, 0
    li   t4, 128
.Lp1_h1_loop:
    /* Dirty X1's line (+8 companion word) so L1D holds MESI_M */
    sd   t0, 8(s1)
    bltu t0, t4, .Lp1_plain
    lr.d.aqrl t1, (s1)
    j    .Lp1_evict
.Lp1_plain:
    lr.d t1, (s1)
.Lp1_evict:
    /* 8 same-set L1D conflict loads (+4 KiB stride) immediately, NO fence -> forces PutM! */
    li   t5, 0x1000
    add  t6, s1, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)

    addi t1, t1, 1
    bltu t0, t4, .Lp1_sc_plain
    sc.d.rl t2, t1, (s1)
    j    .Lp1_sc_chk
.Lp1_sc_plain:
    sc.d t2, t1, (s1)
.Lp1_sc_chk:
    bnez t2, .Lp1_h1_loop     /* retry on failed SC */
    addi t0, t0, 1
    bltu t0, s2, .Lp1_h1_loop

.Lp1_done:
    li   a0, LINE_BAR1
    call barrier_2h
    bnez s0, .Lp2_start
    ld   t0, 0(s1)
    li   t1, (2 * P1_ROUNDS)
    bne  t0, t1, test_fail
    la   a0, msg_p1_pass
    call uart_puts

    /* =========================================================================
     * PHASE 2 (#9): corr_dirty_evict_nofence (>=256 rounds, 0 non-monotonic CoRR)
     * ========================================================================= */
.Lp2_start:
    li   s1, LINE_X2
    li   s3, LINE_DONE2
    bnez s0, .Lp2_h1

    /* Hart 0: monotonically write X2 = 1, 2, ... with brief pacing so Hart 1's
     * ROB-head ld can commit while still contending heavily on every round */
    li   t0, 1
.Lp2_h0_loop:
    sd   t0, 0(s1)
    addi t0, t0, 1
    li   t2, 16
1:  addi t2, t2, -1
    bnez t2, 1b
    ld   t1, 0(s3)
    beqz t1, .Lp2_h0_loop
    j    .Lp2_done

.Lp2_h1:
    li   t0, 0
    li   s2, P2_ROUNDS
.Lp2_h1_loop:
    sd   t0, 8(s1)            /* dirty companion word on X2's line */
    ld   t1, 0(s1)            /* first unfenced read of X2 */
    ld   t2, 0(s1)            /* second unfenced read of X2 -> MUST be >= t1! */
    /* Immediate 8 same-set conflict loads (+4 KiB stride), NO fence */
    li   t5, 0x1000
    add  t6, s1, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    bltu t2, t1, test_fail    /* CoRR violation: t2 < t1! */
    addi t0, t0, 1
    bltu t0, s2, .Lp2_h1_loop
    li   t1, 1
    sd   t1, 0(s3)
    fence rw, rw

.Lp2_done:
    li   a0, LINE_BAR2
    call barrier_2h
    bnez s0, .Lp3_start
    la   a0, msg_p2_pass
    call uart_puts

    /* =========================================================================
     * PHASE 3 (#14): lrsc_mshr_drain_snoop (200 rounds: lr.d + 12 same-line loads + sc.d)
     * ========================================================================= */
.Lp3_start:
    li   s1, LINE_X3
    li   s2, P3_ROUNDS
    bnez s0, .Lp3_h1

    /* Hart 0: 200 amoadd.d increments on X3 */
    li   t0, 0
    li   t1, 1
.Lp3_h0_loop:
    amoadd.d.aqrl zero, t1, (s1)
    nop
    nop
    nop
    nop
    addi t0, t0, 1
    bltu t0, s2, .Lp3_h0_loop
    j    .Lp3_done

.Lp3_h1:
    li   t0, 0
.Lp3_h1_loop:
    /* Evict X3 from local L1D via 4 same-set conflict loads so lr.d misses into MSHR */
    li   t5, 0x1000
    add  t6, s1, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)

    /* Issue lr.d + 12 loads to offsets +8..+56 of X3's same 64B line -> multi-waiter MSHR drain! */
    lr.d t1, (s1)
    ld   t3, 8(s1)
    ld   t4, 16(s1)
    ld   t3, 24(s1)
    ld   t4, 32(s1)
    ld   t3, 40(s1)
    ld   t4, 48(s1)
    ld   t3, 56(s1)
    ld   t4, 8(s1)
    ld   t3, 16(s1)
    ld   t4, 24(s1)
    ld   t3, 32(s1)
    ld   t4, 40(s1)
    addi t1, t1, 1
    sc.d t2, t1, (s1)
    bnez t2, .Lp3_h1_loop
    addi t0, t0, 1
    bltu t0, s2, .Lp3_h1_loop

.Lp3_done:
    li   a0, LINE_BAR3
    call barrier_2h
    bnez s0, .Lp4_start
    ld   t0, 0(s1)
    li   t1, (2 * P3_ROUNDS)
    bne  t0, t1, test_fail
    la   a0, msg_p3_pass
    call uart_puts

    /* =========================================================================
     * PHASE 4 (#14): corr_mshr_drain_nofence (256 rounds, 7 same-line trailing loads)
     * ========================================================================= */
.Lp4_start:
    li   s1, LINE_X4
    li   s3, LINE_DONE4
    bnez s0, .Lp4_h1

    /* Hart 0: monotonically write X4 = 1, 2, ... with brief pacing */
    li   t0, 1
.Lp4_h0_loop:
    sd   t0, 0(s1)
    addi t0, t0, 1
    li   t2, 16
1:  addi t2, t2, -1
    bnez t2, 1b
    ld   t1, 0(s3)
    beqz t1, .Lp4_h0_loop
    j    .Lp4_done

.Lp4_h1:
    li   t0, 0
    li   s2, P4_ROUNDS
.Lp4_h1_loop:
    /* Evict X4 from local L1D so following loads enter MSHR waiter drain */
    li   t5, 0x1000
    add  t6, s1, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)
    add  t6, t6, t5
    ld   zero, 0(t6)

    /* Unfenced CoRR pair + 7 same-line trailing loads (+8..+56) */
    ld   t1, 0(s1)
    ld   t2, 0(s1)
    ld   t3, 8(s1)
    ld   t4, 16(s1)
    ld   t3, 24(s1)
    ld   t4, 32(s1)
    ld   t3, 40(s1)
    ld   t4, 48(s1)
    ld   t3, 56(s1)
    bltu t2, t1, test_fail    /* CoRR violation: t2 < t1! */
    addi t0, t0, 1
    bltu t0, s2, .Lp4_h1_loop
    li   t1, 1
    sd   t1, 0(s3)
    fence rw, rw

.Lp4_done:
    li   a0, LINE_BAR4
    call barrier_2h
    bnez s0, park_hart
    la   a0, msg_p4_pass
    call uart_puts
    la   a0, msg_all_pass
    call uart_puts
    j    park_hart

/* 2-Hart atomic barrier on 64B line pointed to by a0 */
barrier_2h:
    li   t1, 1
    amoadd.w.aqrl zero, t1, (a0)
1:  lw   t2, 0(a0)
    li   t3, 2
    bltu t2, t3, 1b
    fence rw, rw
    ret

test_fail:
    la   a0, msg_fail
    call uart_puts
park_hart:
    wfi
    j    park_hart

uart_puts:
    li   t6, UART_THR
1:  lbu  t5, 0(a0)
    beqz t5, 2f
    sb   t5, 0(t6)
    addi a0, a0, 1
    j    1b
2:  ret

    .section .rodata
msg_p1_pass:  .asciz "[ISSUE9_LRSC_DIRTY_EVICT_PASS]\n"
msg_p2_pass:  .asciz "[ISSUE9_CORR_DIRTY_EVICT_PASS]\n"
msg_p3_pass:  .asciz "[ISSUE14_LRSC_MSHR_DRAIN_PASS]\n"
msg_p4_pass:  .asciz "[ISSUE14_CORR_MSHR_DRAIN_PASS]\n"
msg_all_pass: .asciz "[ALL_PASS]\n"
msg_fail:     .asciz "[FAIL_H0_ISSUE9_14]\n"
