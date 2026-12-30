/* ============================================================================
 * Fursoy Issue #32 Regression Test: 2-Hart L2-Set-Contending Linked-List Walk
 * + Committed Store Miss Visibility (MSHR Bus-Request Fairness)
 * ============================================================================
 * Hart 0 continuously misses into L1D/L2 by walking a 16-node linked list
 * spaced at 16 KiB (all 16 nodes map to L2 set 0 / L1D set 0 -> continuous
 * L1D+L2 misses keeping MSHRs 0 & 1 saturated!) while issuing a committed
 * store miss to LINE_FLAG_A and polling LINE_FLAG_B.
 * Hart 1 walks an independent 16-node L2-set-0-contending list (creating
 * coherence/DRAM bus backpressure on Hart 0's bus_rd_req_ready_i!), waits
 * for LINE_FLAG_A == round, and writes LINE_FLAG_B = round.
 * Bounded <= 50,000 cycles, 100%-cycle S2SwmrScoreboard!
 * ============================================================================ */

    .option norvc
    .option norelax

    .equ UART_THR,    0x10000000
    .equ PRIV_RAM,    0x80400000
    .equ LINE_BAR0,   0x80500000
    .equ LINE_BAR1,   0x80500040
    .equ LINE_FLAG_A, 0x80500100
    .equ LINE_FLAG_B, 0x80500140
    /* 16 KiB stride (0x4000) maps every node to L1D set 0 AND L2 set 0! */
    .equ LIST_H0_A,   0x80600000
    .equ LIST_H0_B,   0x80640000
    .equ LIST_H1_S0,  0x80680000
    .equ NUM_ROUNDS,  24

    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrr s0, mhartid
    li   t0, 2
    bgeu s0, t0, _fail

    slli t1, s0, 14
    li   t2, PRIV_RAM + 0x4000
    add  sp, t2, t1
    csrw mie, zero
    csrci mstatus, 8
    la   t0, _fail
    csrw mtvec, t0

    /* Hart 0 builds three 12-node circular linked lists (16 KiB stride -> L2 set 0!) */
    bnez s0, _sync0

    li   t0, LINE_FLAG_A
    sd   zero, 0(t0)
    li   t0, LINE_FLAG_B
    sd   zero, 0(t0)

    li   a0, LIST_H0_A
    call build_list12
    li   a0, LIST_H0_B
    call build_list12
    li   a0, LIST_H1_S0
    call build_list12
    fence rw, rw

_sync0:
    li   a0, LINE_BAR0
    call barrier_2h

    li   s1, 1
    li   s2, NUM_ROUNDS
    li   s3, LINE_FLAG_A
    li   s4, LINE_FLAG_B
    bnez s0, _h1_main

    li   s5, LIST_H0_A
    li   s6, LIST_H0_B
_h0_round:
    /* Issue 2 independent cold linked-list loads (fills MSHRs 0 & 1 simultaneously!) +
     * committed store miss to LINE_FLAG_A (MSHR 2!) */
    ld   s5, 0(s5)
    ld   s6, 0(s6)
    sd   s1, 0(s3)
_h0_poll:
    /* Walk BOTH independent L2-set-0-contending lists continuously while polling LINE_FLAG_B! */
    ld   s5, 0(s5)
    ld   s6, 0(s6)
    ld   t1, 0(s4)
    bne  t1, s1, _h0_poll
    addi s1, s1, 1
    ble  s1, s2, _h0_round
    j    _done_rounds

_h1_main:
    li   s5, LIST_H1_S0
_h1_round:
_h1_poll:
    /* Contend on L2 set 0 (bus backpressure) while polling LINE_FLAG_A == round! */
    ld   s5, 0(s5)
    ld   t0, 0(s3)
    bne  t0, s1, _h1_poll
    sd   s1, 0(s4)
    addi s1, s1, 1
    ble  s1, s2, _h1_round

_done_rounds:
    li   a0, LINE_BAR1
    call barrier_2h
    bnez s0, _park
    la   a0, msg_pass
    call uart_puts
_park:
    wfi
    j    _park

_fail:
    bnez s0, _park
    la   a0, msg_fail
    call uart_puts
    j    _park

/* Build 12-node circular linked list starting at a0 with 16 KiB stride */
build_list12:
    mv   t0, a0
    li   t1, 0
    li   t2, 11
    li   t3, 0x4000
1:
    add  t4, t0, t3
    sd   t4, 0(t0)
    mv   t0, t4
    addi t1, t1, 1
    bltu t1, t2, 1b
    sd   a0, 0(t0)              /* wrap last node back to head */
    ret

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

    .section .rodata
msg_pass: .asciz "[ISSUE32_MSHR_FAIR_PASS]\n[ALL_PASS]\n"
msg_fail: .asciz "[FAIL_ISSUE32]\n"
