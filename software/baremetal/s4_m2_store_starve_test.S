/*
 * Fursoy S4-M2 P0 Regression Test: 2-Hart SMP Store-Drain Starvation Livelock
 *
 * Reproduces the exact REVIEWER AI P0 livelock in fursoy_s1_l1d.sv (`load0_preempts_store`)
 * on a classic 2-hart producer-consumer release-and-spin-poll pattern:
 *   - Store #1 writes a shared payload line (triggers L1D MSHR upgrade/refill, holding
 *     SQ drain busy long enough for the subsequent tight spin-poll loop to enter steady state).
 *   - Store #2 releases `flag` (becomes SQ head with sq_occ_cnt == 1 < 8 as soon as Store #1
 *     finishes, while the tight local-L1D-hitting spin-poll continuously drives
 *     `load0_req_valid_i == 1` on every cycle).
 *   - Phase 1 (32 rounds): Hart 0 leads (`sd payload; sd flag_a; poll flag_b`), Hart 1 responds.
 *   - Phase 2 (32 rounds): Roles swapped (Hart 1 leads with `fence rw,w`, Hart 0 responds).
 *   - Phase 3 (32 rounds): Back-to-back release-poll WITHOUT leading fence.
 *
 * On untouched a83b00e (no SQ drain starvation watchdog), Phase 1 livelocks indefinitely
 * because `load0_preempts_store` suppresses `store_m1_launch` on every cycle!
 */

    .option norelax

.equ UART_THR,      0x10000000
.equ PRIV_RAM_BASE, 0x80400000

/* Separate 64B cache lines (poll line +64B and +128B buddies map to same L1D bank 0, distinct DWs!) */
.equ LINE_DATA_A,   0x80500000
.equ LINE_FLAG_A,   0x80500040
.equ LINE_FLAG_B,   0x80500080   /* +0, +64, +128 all bank 0, distinct DWs -> never same_dw_loads! */
.equ LINE_DATA_C,   0x80500200
.equ LINE_FLAG_C,   0x80500240
.equ LINE_FLAG_D,   0x80500280   /* +0, +64, +128 all bank 0, distinct DWs */
.equ LINE_DATA_E,   0x80500400
.equ LINE_FLAG_E,   0x80500440
.equ LINE_FLAG_F,   0x80500480   /* +0, +64, +128 all bank 0, distinct DWs */
.equ LINE_BAR0,     0x80500600
.equ LINE_BAR1,     0x80500640
.equ LINE_BAR2,     0x80500680
.equ LINE_BAR3,     0x805006C0

.equ NUM_ROUNDS,    32

    .section .text.init,"ax",@progbits
    .option norvc
    .globl _start
_start:
    csrr s0, mhartid
    li   t0, 2
    bgeu s0, t0, test_fail

    /* Per-hart stack */
    slli t1, s0, 14
    li   t2, PRIV_RAM_BASE + 0x4000
    add  sp, t2, t1

    /* Basic trap vector */
    csrw mie, zero
    csrci mstatus, 8
    la   t0, trap_fail
    csrw mtvec, t0

    /* Pre-touch poll lines (+64B bank-0 buddy) into local L1D; keep DATA lines shared/cold */
    li   s2, LINE_FLAG_A
    li   s3, LINE_FLAG_B
    li   s4, LINE_FLAG_C
    li   s5, LINE_FLAG_D
    li   s6, LINE_FLAG_E
    li   s7, LINE_FLAG_F
    li   s8, LINE_DATA_A
    li   s9, LINE_DATA_C
    li   s10, LINE_DATA_E

    ld   zero, 0(s3)
    ld   zero, 64(s3)
    ld   zero, 128(s3)
    ld   zero, 0(s5)
    ld   zero, 64(s5)
    ld   zero, 128(s5)
    ld   zero, 0(s7)
    ld   zero, 64(s7)
    ld   zero, 128(s7)

    li   a0, LINE_BAR0
    call barrier_2h

    /* =========================================================================
     * Phase 1: 32 rounds, Hart 0 leads WITH `fence rw, w` + payload/flag release
     *          followed immediately by bank-0-saturated tight spin-poll on flag_b
     * ========================================================================= */
    li   a4, 1
    li   a5, NUM_ROUNDS
    bnez s0, .Lp1_h1

    mv   a1, s3                 /* a1 = &flag_b (bank 0) */
    addi t5, s3, 64             /* t5 = &flag_b + 64 (bank 0, diff DW) */
.Lp1_h0_loop:
    /* Flush all 16 SQ slots with normal cached stores (clears any stale un-reset sq_is_amo/fence bits) */
    li   t6, 16
1:  sd   zero, 0(sp)
    addi t6, t6, -1
    bnez t6, 1b
    sd   a4, 0(s8)              /* Store #1: payload (misses/upgrades -> holds SQ head!) */
    sd   a4, 0(s2)              /* Store #2: flag_a (commits behind Store #1; sq_occ==1 after #1 drains!) */
    .balign 8
.Lp1_h0_poll:
    ld   a0, 0(a1)
    ld   a2, 0(t5)
    ld   a3, 128(a1)
    bne  a0, a4, .Lp1_h0_poll
    addi a4, a4, 1
    ble  a4, a5, .Lp1_h0_loop

    la   a0, msg_p1_pass
    call uart_puts
    j    .Lp1_done

.Lp1_h1:
.Lp1_h1_loop:
.Lp1_h1_poll:
    ld   t0, 0(s2)
    bne  t0, a4, .Lp1_h1_poll
    ld   t1, 0(s8)              /* read payload (downgrades Hart 0 DATA_A -> S for next round!) */
    bne  t1, a4, test_fail
    fence r, w
    sd   a4, 0(s3)
    addi a4, a4, 1
    ble  a4, a5, .Lp1_h1_loop

.Lp1_done:
    li   a0, LINE_BAR1
    call barrier_2h

    /* =========================================================================
     * Phase 2: 32 rounds, ROLES SWAPPED (Hart 1 leads WITH `fence rw, w`)
     * ========================================================================= */
    li   a4, 1
    li   a5, NUM_ROUNDS
    beqz s0, .Lp2_h0

    mv   a1, s5
    addi t5, s5, 64
.Lp2_h1_loop:
    fence rw, w
    sd   a4, 0(s9)
    sd   a4, 0(s4)
    .balign 8
.Lp2_h1_poll:
    ld   a0, 0(a1)
    ld   a2, 0(t5)
    ld   a3, 128(a1)
    bne  a0, a4, .Lp2_h1_poll
    addi a4, a4, 1
    ble  a4, a5, .Lp2_h1_loop
    j    .Lp2_done

.Lp2_h0:
.Lp2_h0_loop:
.Lp2_h0_poll:
    ld   t0, 0(s4)
    bne  t0, a4, .Lp2_h0_poll
    ld   t1, 0(s9)
    bne  t1, a4, test_fail
    fence r, w
    sd   a4, 0(s5)
    addi a4, a4, 1
    ble  a4, a5, .Lp2_h0_loop

    la   a0, msg_p2_pass
    call uart_puts

.Lp2_done:
    li   a0, LINE_BAR2
    call barrier_2h

    /* =========================================================================
     * Phase 3: 32 rounds, back-to-back release-poll WITHOUT leading fence
     * ========================================================================= */
    li   a4, 1
    li   a5, NUM_ROUNDS
    bnez s0, .Lp3_h1

    mv   a1, s7
    addi t5, s7, 64
.Lp3_h0_loop:
    sd   a4, 0(s10)             /* Store #1: payload (no leading fence!) */
    sd   a4, 0(s6)              /* Store #2: release flag_e */
    .balign 8
.Lp3_h0_poll:
    ld   a0, 0(a1)
    ld   a2, 0(t5)
    ld   a3, 128(a1)
    bne  a0, a4, .Lp3_h0_poll
    addi a4, a4, 1
    ble  a4, a5, .Lp3_h0_loop

    la   a0, msg_p3_pass
    call uart_puts
    j    .Lp3_done

.Lp3_h1:
.Lp3_h1_loop:
.Lp3_h1_poll:
    ld   t0, 0(s6)
    bne  t0, a4, .Lp3_h1_poll
    ld   t1, 0(s10)
    bne  t1, a4, test_fail
    sd   a4, 0(s7)
    addi a4, a4, 1
    ble  a4, a5, .Lp3_h1_loop

.Lp3_done:
    li   a0, LINE_BAR3
    call barrier_2h

    bnez s0, .Lpark
    la   a0, msg_all_pass
    call uart_puts

.Lpark:
    wfi
    j    .Lpark

/* 2-hart AMO barrier on cache line address in a0 */
barrier_2h:
    li   t0, 1
    amoadd.w.aqrl zero, t0, (a0)
1:  lw   t1, 0(a0)
    li   t2, 2
    blt  t1, t2, 1b
    fence rw, rw
    ret

uart_puts:
    li   t5, UART_THR
1:  lbu  t6, 0(a0)
    beqz t6, 2f
    sb   t6, 0(t5)
    addi a0, a0, 1
    j    1b
2:  ret

trap_fail:
test_fail:
    bnez s0, .Lpark
    la   a0, msg_fail
    call uart_puts
    j    .Lpark

    .section .rodata
msg_p1_pass:  .asciz "[P1_H0_LEAD_FENCE_PASS]\n"
msg_p2_pass:  .asciz "[P2_H1_LEAD_FENCE_PASS]\n"
msg_p3_pass:  .asciz "[P3_NO_FENCE_PINGPONG_PASS]\n"
msg_all_pass: .asciz "[ALL_PASS]\n"
msg_fail:     .asciz "[FAIL_H0]\n"
