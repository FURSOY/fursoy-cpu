/*
 * Fursoy Issue #24 Directed Sv39 Regression (S-mode AND U-mode):
 *   FENCE / FENCE.I must NEVER issue to AGU0/DTLB/u_lsu_queues with VA 0.
 *
 * Variant A (VA 0 Unmapped — S-mode & U-mode):
 *   - 100 iterations of `fence rw,w; sd; fence rw,rw` + `fence.i`
 *   - Assert 0 unexpected traps, exact final store value (100), AND
 *     event_dtlb_miss_o (HPM event 0x2C) == 1 strictly (only the single initial
 *     data-page walk; 0 VA-0 DTLB misses / PTWs from FENCE or FENCE.I!).
 *
 * Variant B (VA 0 Mapped RW Canary 0xDEAD_BEEF_CAFE_BABE — S-mode & U-mode):
 *   - 100 iterations of `fence rw,w; sd; fence rw,rw` + `fence.i` in S-mode & U-mode
 *   - Assert all 8 doublewords at VA 0 canary page remain 0xDEAD_BEEF_CAFE_BABE
 *     and 0 unexpected traps / 0 $fatal SQ assertions fire.
 */

    .option norelax

.equ UART_THR,       0x10000000
.equ PRIV_RAM_BASE,  0x80400000
.equ DATA_PAGE_PA,   0x80500000
.equ CANARY_PAGE_PA, 0x80510000
.equ PT_L2_PA,       0x80520000
.equ PT_L1_VA0_PA,   0x80521000
.equ PT_L0_VA0_PA,   0x80522000

.equ HPM_EV_DTLB_MISS, 0x2C
.equ CANARY_VAL,       0xDEADBEEFCAFEBABE
.equ NUM_ITERS,        100

    .section .text.init,"ax",@progbits
    .option norvc
    .globl _start
_start:
    csrr s0, mhartid
    bnez s0, park_hart

    li   sp, PRIV_RAM_BASE + 0x4000
    csrw mie, zero
    csrci mstatus, 8

    /* Permissive PMP entry 0 (NAPOT full address space, RWX) for S/U-mode */
    li   t0, -1
    csrw pmpaddr0, t0
    li   t0, 0x1F
    csrw pmpcfg0, t0

    /* Delegate nothing: all traps (including S/U ecall) come to M-mode handler */
    csrw medeleg, zero
    csrw mideleg, zero
    la   t0, m_trap_handler
    csrw mtvec, t0

    /* Zero out page tables (3 x 4 KiB) */
    li   t0, PT_L2_PA
    li   t1, PT_L2_PA + 0x3000
1:  sd   zero, 0(t0)
    addi t0, t0, 8
    bltu t0, t1, 1b

    /* Build Sv39 L2 root table at PT_L2_PA:
     *   VPN[2]=2 (0x8000_0000..0xBFFF_FFFF): 1 GiB leaf PTE:
     *     - S-mode: U=0, R|W|X|A|D|V = 0xCF (Sv39 forbids S-mode execution of U=1 pages!)
     *     - U-mode: U=1, R|W|X|A|D|V = 0xDF
     *   VPN[2]=0 (0x0000_0000..0x3FFF_FFFF): initially UNMAPPED (0) for Variant A!
     */
    li   t0, PT_L2_PA
    li   t1, (0x80000 << 10) | 0xCF
    sd   t1, 16(t0)           /* index 2 = 2*8 = 16 (S-mode U=0) */

    /* Prepare SATP: MODE=8 (Sv39), ASID=0, PPN = PT_L2_PA >> 12 */
    li   t0, PT_L2_PA
    srli t0, t0, 12
    li   t1, 8
    slli t1, t1, 60
    or   s9, t0, t1           /* s9 = satp value */
    csrw satp, s9
    sfence.vma

    /* Enable HPM counter 3 for EV_DTLB_MISSES (0x2C) */
    csrw mcountinhibit, zero
    li   t0, HPM_EV_DTLB_MISS
    csrw mhpmevent3, t0
    li   s11, 0               /* ecall phase counter (0..3) */

    /* =========================================================================
     * VARIANT A1: S-mode, VA 0 UNMAPPED -> assert 0 traps, data==100, dtlb_miss==1
     * ========================================================================= */
    li   t0, DATA_PAGE_PA
    sd   zero, 0(t0)
    li   s10, 0               /* unexpected trap counter */
    sfence.vma
    csrw mhpmcounter3, zero

    /* Enter S-mode (mstatus.MPP = 01, bits [12:11]) at worker_loop */
    li   t0, (3 << 11)
    csrc mstatus, t0
    li   t0, (1 << 11)
    csrs mstatus, t0
    la   t0, worker_loop
    csrw mepc, t0
    mret
after_a1:
    csrr s4, mhpmcounter3
    li   a7, '1'
    bnez s10, test_fail_code
    li   t0, DATA_PAGE_PA
    ld   t1, 0(t0)
    li   t2, NUM_ITERS
    li   a7, '2'
    bne  t1, t2, test_fail_code
    li   t2, 1
    addi a7, s4, '0'
    bne  s4, t2, test_fail_code /* STRICTLY 1 DTLB miss (initial DATA_PAGE walk only!) */

    la   a0, msg_va0_sm_pass
    call uart_puts

    /* =========================================================================
     * VARIANT A2: U-mode, VA 0 UNMAPPED -> assert 0 traps, data==100, dtlb_miss==1
     * ========================================================================= */
    /* Flip VPN[2]=2 to U=1 (0xDF) for U-mode execution/access */
    li   t0, PT_L2_PA
    li   t1, (0x80000 << 10) | 0xDF
    sd   t1, 16(t0)
    li   t0, DATA_PAGE_PA
    sd   zero, 0(t0)
    li   s10, 0
    sfence.vma
    csrw mhpmcounter3, zero

    /* Enter U-mode (mstatus.MPP = 00) at worker_loop */
    li   t0, (3 << 11)
    csrc mstatus, t0
    la   t0, worker_loop
    csrw mepc, t0
    mret
after_a2:
    csrr s5, mhpmcounter3
    li   a7, 'x'
    bnez s10, test_fail_code
    li   t0, DATA_PAGE_PA
    ld   t1, 0(t0)
    li   t2, NUM_ITERS
    li   a7, 'y'
    bne  t1, t2, test_fail_code
    li   t2, 1
    addi a7, s5, '0'
    bne  s5, t2, test_fail_code /* STRICTLY 1 DTLB miss in U-mode too! */

    la   a0, msg_va0_um_pass
    call uart_puts

    /* =========================================================================
     * VARIANT B: Map VA 0x0000_0000 RW (U=1) to CANARY_PAGE_PA (0x8051_0000)
     *            pre-filled with 0xDEAD_BEEF_CAFE_BABE; run S-mode & U-mode!
     * ========================================================================= */
    li   t0, CANARY_PAGE_PA
    li   t1, CANARY_VAL
    sd   t1, 0(t0)
    sd   t1, 8(t0)
    sd   t1, 16(t0)
    sd   t1, 24(t0)
    sd   t1, 32(t0)
    sd   t1, 40(t0)
    sd   t1, 48(t0)
    sd   t1, 56(t0)

    /* Wire L2[0] -> PT_L1_VA0_PA, L1[0] -> PT_L0_VA0_PA, L0[0] -> CANARY_PAGE_PA (V|R|W|U|A|D = 0xD7) */
    li   t0, PT_L2_PA
    li   t1, PT_L1_VA0_PA
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 1            /* non-leaf V=1 */
    sd   t1, 0(t0)

    li   t0, PT_L1_VA0_PA
    li   t1, PT_L0_VA0_PA
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 1            /* non-leaf V=1 */
    sd   t1, 0(t0)

    li   t0, PT_L0_VA0_PA
    li   t1, CANARY_PAGE_PA
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0xD7         /* leaf V|R|W|U|A|D */
    sd   t1, 0(t0)

    sfence.vma

    /* B1: S-mode with VA 0 mapped canary (set VPN[2]=2 U=0=0xCF and VA0 leaf U=0=0xC7) */
    li   t0, PT_L2_PA
    li   t1, (0x80000 << 10) | 0xCF
    sd   t1, 16(t0)
    li   t0, PT_L0_VA0_PA
    li   t1, CANARY_PAGE_PA
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0xC7         /* S-mode leaf V|R|W|A|D (U=0) */
    sd   t1, 0(t0)
    sfence.vma
    li   t0, DATA_PAGE_PA
    sd   zero, 0(t0)
    li   s10, 0
    li   t0, (3 << 11)
    csrc mstatus, t0
    li   t0, (1 << 11)
    csrs mstatus, t0
    la   t0, worker_loop
    csrw mepc, t0
    mret
after_b1:
    bnez s10, test_fail

    /* B2: U-mode with VA 0 mapped canary (set VPN[2]=2 U=1=0xDF and VA0 leaf U=1=0xD7) */
    li   t0, PT_L2_PA
    li   t1, (0x80000 << 10) | 0xDF
    sd   t1, 16(t0)
    li   t0, PT_L0_VA0_PA
    li   t1, CANARY_PAGE_PA
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0xD7         /* U-mode leaf V|R|W|U|A|D */
    sd   t1, 0(t0)
    sfence.vma
    li   t0, DATA_PAGE_PA
    sd   zero, 0(t0)
    li   s10, 0
    li   t0, (3 << 11)
    csrc mstatus, t0
    la   t0, worker_loop
    csrw mepc, t0
    mret
after_b2:
    bnez s10, test_fail

    /* Verify all 8 doublewords of CANARY_PAGE_PA remain bit-identical 0xDEAD_BEEF_CAFE_BABE */
    li   t0, CANARY_PAGE_PA
    li   t1, CANARY_VAL
    li   t2, 8
2:  ld   t3, 0(t0)
    bne  t3, t1, test_fail
    addi t0, t0, 8
    addi t2, t2, -1
    bnez t2, 2b

    /* Also verify final store value == NUM_ITERS */
    li   t0, DATA_PAGE_PA
    ld   t1, 0(t0)
    li   t2, NUM_ITERS
    bne  t1, t2, test_fail

    la   a0, msg_canary_pass
    call uart_puts
    la   a0, msg_all_pass
    call uart_puts
    j    park_hart

/* Shared S-mode / U-mode worker loop:
 *   1. Single initial data-page access (`amoadd.d t0, zero, (a3)` -> `add a3, a3, t0`)
 *      creates a true data dependency on the single initial DTLB refill before the loop
 *      so zero speculative duplicate misses occur on DATA_PAGE_PA.
 *   2. 100 iterations of `fence rw,w; sd; fence rw,rw` + `fence.i`: proves FENCE/FENCE.I
 *      trigger strictly 0 VA-0 DTLB misses / PTWs -> total event_dtlb_miss_o == 1 exact! */
.align 4
worker_loop:
    li   a1, 1
    li   a2, NUM_ITERS
    li   a3, DATA_PAGE_PA
    amoadd.d t0, zero, (a3)   /* DATA_PAGE_PA==0 -> returns t0=0 AFTER single DTLB refill! */
    add  a3, a3, t0           /* true data dependency: loop stores wait for DTLB refill */
.Lw_next:
    fence rw, w
    sd   a1, 0(a3)
    fence rw, rw
    fence.i
    addi a1, a1, 1
    ble  a1, a2, .Lw_next
    ecall

/* M-mode trap handler: routes ecall returns (phase counter in s11) & flags any unexpected trap */
.align 4
m_trap_handler:
    csrr t0, mcause
    li   t1, 8                /* ECALL from U-mode */
    beq  t0, t1, .Lecall_ret
    li   t1, 9                /* ECALL from S-mode */
    beq  t0, t1, .Lecall_ret
    /* Unexpected trap (e.g. page fault or access fault on VA 0!) */
    addi s10, s10, 1
    addi a7, t0, 'A'
    j    test_fail_code

.Lecall_ret:
    /* Advance phase counter s11 = 0 -> after_a1, 1 -> after_a2, 2 -> after_b1, 3 -> after_b2 */
    /* Return directly to M-mode by setting MPP=3 */
    li   t2, (3 << 11)
    csrs mstatus, t2
    beqz s11, .Lret_a1
    li   t2, 1
    beq  s11, t2, .Lret_a2
    li   t2, 2
    beq  s11, t2, .Lret_b1
    la   t3, after_b2
    j    .Ldo_ret
.Lret_a1:
    la   t3, after_a1
    j    .Ldo_ret
.Lret_a2:
    la   t3, after_a2
    j    .Ldo_ret
.Lret_b1:
    la   t3, after_b1
.Ldo_ret:
    addi s11, s11, 1
    csrw mepc, t3
    mret

test_fail_code:
    li   t6, UART_THR
    sb   a7, 0(t6)
    li   t5, '\n'
    sb   t5, 0(t6)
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
msg_va0_sm_pass: .asciz "[ISSUE24_VA0_UNMAPPED_SM_PASS]\n"
msg_va0_um_pass: .asciz "[ISSUE24_VA0_UNMAPPED_UM_PASS]\n"
msg_canary_pass: .asciz "[ISSUE24_VA0_CANARY_SM_UM_PASS]\n"
msg_all_pass:    .asciz "[ALL_PASS]\n"
msg_fail:        .asciz "[FAIL_H0_ISSUE24]\n"
