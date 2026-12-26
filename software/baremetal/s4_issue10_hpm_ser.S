/*
 * Fursoy Issue #10 Directed Regression: HPM CSR Write Serialization
 *
 * Verifies exact M-mode architectural semantics:
 *   (a) csrw minstret, 0; 4x nop; csrr t0, minstret -> t0 == 4 exact
 *   (b) mcountinhibit toggle: inhibit minstret -> 4x nop -> 0 exact;
 *       re-enable minstret -> 4x nop -> 4 exact
 *   (c) back-to-back csrw mhpmcounter3, 0x1234; csrr t0, mhpmcounter3 -> 0x1234 exact
 */

    .option norelax

.equ UART_THR,      0x10000000
.equ PRIV_RAM_BASE, 0x80400000

    .section .text.init,"ax",@progbits
    .option norvc
    .globl _start
_start:
    csrr s0, mhartid
    bnez s0, park_hart

    li   sp, PRIV_RAM_BASE + 0x4000
    csrw mie, zero
    csrci mstatus, 8
    la   t0, test_fail
    csrw mtvec, t0

    /* (a) csrw minstret, 0; 4x nop; csrr t0, minstret -> t0 == 4 exact */
    csrw mcountinhibit, zero
    csrw minstret, zero
    nop
    nop
    nop
    nop
    csrr t0, minstret
    li   t6, 4
    bne  t0, t6, test_fail

    /* (b) mcountinhibit bit 2 (IR = minstret inhibit) toggle */
    li   t5, 4
    csrw mcountinhibit, t5
    csrw minstret, zero
    nop
    nop
    nop
    nop
    csrr t1, minstret
    bnez t1, test_fail

    csrw mcountinhibit, zero
    nop
    nop
    nop
    nop
    csrr t2, minstret
    li   t6, 4
    bne  t2, t6, test_fail

    /* (c) back-to-back csrw mhpmcounter3, 0x1234; csrr t4, mhpmcounter3 -> 0x1234 exact */
    csrw mhpmevent3, zero
    li   t3, 0x1234
    csrw mhpmcounter3, t3
    csrr t4, mhpmcounter3
    bne  t4, t3, test_fail

    /* Also verify back-to-back csrw mcycle followed by csrr mcycle is monotonic & updated */
    li   t3, 0x55AA00
    csrw mcycle, t3
    csrr t4, mcycle
    bltu t4, t3, test_fail
    addi t5, t3, 200
    bgeu t4, t5, test_fail

    la   a0, msg_pass
    call uart_puts
    la   a0, msg_all_pass
    call uart_puts
    j    park_hart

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
msg_pass:     .asciz "[ISSUE10_HPM_SER_PASS]\n"
msg_all_pass: .asciz "[ALL_PASS]\n"
msg_fail:     .asciz "[FAIL_ISSUE10]\n"
