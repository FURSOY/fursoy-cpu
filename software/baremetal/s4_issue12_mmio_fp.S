/*
 * Fursoy Issue #12 Directed Regression: MMIO FP Store/Load (fsw/fsd/flw/fld)
 *
 * Verifies:
 *   1. Phase A (initial fprf[0] live in f0):
 *      - Valid MMIO fsd to CLINT mtimecmp[0] (0x0200_4000) & fsw to msip[0] (0x0200_0000)
 *      - Faulting MMIO fsd & fsw to unmapped MMIO (0x0000_1000) -> exact mcause=7
 *      - ALL 32 architectural FPRs (f0..f31) remain bit-exact uncorrupted
 *      - Valid MMIO fld (0x0200_4000) & flw (0x0200_0000) load exact 64b / NaN-boxed 32b values
 *   2. Phase B (recycled fprf[0] reallocated to live architectural FPR via >=48 FP writes):
 *      - Repeat all valid + faulting MMIO fsd/fsw and valid fld/flw
 *      - ALL 32 architectural FPRs (f0..f31) remain bit-exact uncorrupted
 */

    .option norelax

.equ UART_THR,       0x10000000
.equ CLINT_MSIP0,    0x02000000
.equ CLINT_MTIMECMP, 0x02004000
.equ BAD_MMIO_ADDR,  0x00001000
.equ PRIV_RAM_BASE,  0x80400000

    .section .text.init,"ax",@progbits
    .option norvc
    .globl _start
_start:
    csrr s0, mhartid
    bnez s0, park_hart

    li   sp, PRIV_RAM_BASE + 0x4000
    csrw mie, zero
    csrci mstatus, 8

    /* Enable FP (mstatus.FS = 01, bit 13) */
    li   t0, 0x2000
    csrs mstatus, t0

    /* Install trap handler for mcause=7 store access fault */
    la   t0, trap_handler
    csrw mtvec, t0
    li   s11, 0               /* fault counter */

    /* Helper macro: load deterministic 64-bit sentinel into f_i:
     *   sentinel(i) = 0x3FF0_0000_0000_0000 | (i << 40) | (i * 0x01010101)
     * Note: f0 starts mapped to physical fprf[0] on reset, and we also overwrite f0 once
     * in Phase A (still checking all 32 FPRs) and then rotate >=48 times in Phase B so
     * fprf[0] is guaranteed recycled onto a live architectural register (e.g. f9).
     */
.macro SET_SENTINEL reg, idx, base_off
    li   t0, (0x3FF0000000000000 + (\idx << 40) + (\base_off << 32) + (\idx * 0x00110011) + 0x123456)
    fmv.d.x \reg, t0
.endm

.macro CHK_SENTINEL reg, idx, base_off
    li   t0, (0x3FF0000000000000 + (\idx << 40) + (\base_off << 32) + (\idx * 0x00110011) + 0x123456)
    fmv.x.d t1, \reg
    bne  t0, t1, test_fail
.endm

    /* =========================================================================
     * PHASE A: Initial FPR mappings (f0 holds fprf[0] right out of reset?
     * Check first WITHOUT rewriting f0 so initial fprf[0]==0 is tested live too!)
     * ========================================================================= */
    /* Leave f0 untouched (fprf[0] = 0), initialize f1..f31 */
    SET_SENTINEL f1,  1,  0
    SET_SENTINEL f2,  2,  0
    SET_SENTINEL f3,  3,  0
    SET_SENTINEL f4,  4,  0
    SET_SENTINEL f5,  5,  0
    SET_SENTINEL f6,  6,  0
    SET_SENTINEL f7,  7,  0
    SET_SENTINEL f8,  8,  0
    SET_SENTINEL f9,  9,  0
    SET_SENTINEL f10, 10, 0
    SET_SENTINEL f11, 11, 0
    SET_SENTINEL f12, 12, 0
    SET_SENTINEL f13, 13, 0
    SET_SENTINEL f14, 14, 0
    SET_SENTINEL f15, 15, 0
    SET_SENTINEL f16, 16, 0
    SET_SENTINEL f17, 17, 0
    SET_SENTINEL f18, 18, 0
    SET_SENTINEL f19, 19, 0
    SET_SENTINEL f20, 20, 0
    SET_SENTINEL f21, 21, 0
    SET_SENTINEL f22, 22, 0
    SET_SENTINEL f23, 23, 0
    SET_SENTINEL f24, 24, 0
    SET_SENTINEL f25, 25, 0
    SET_SENTINEL f26, 26, 0
    SET_SENTINEL f27, 27, 0
    SET_SENTINEL f28, 28, 0
    SET_SENTINEL f29, 29, 0
    SET_SENTINEL f30, 30, 0
    SET_SENTINEL f31, 31, 0

    /* Valid MMIO fsd to mtimecmp[0] and valid MMIO fsw (0.0f -> msip[0]=0) */
    li   s1, CLINT_MTIMECMP
    li   s2, CLINT_MSIP0
    li   s3, BAD_MMIO_ADDR

    fsd  f15, 0(s1)
    fsw  f0,  0(s2)

    /* Faulting MMIO fsd & fsw to unmapped MMIO -> must raise mcause=7 twice */
    fsd  f16, 0(s3)
    fsw  f17, 0(s3)
    li   t0, 2
    bne  s11, t0, test_fail

    /* Verify f0 (still initial fprf[0] == 0!) and f1..f31 all uncorrupted! */
    fmv.x.d t1, f0
    bnez t1, test_fail
    CHK_SENTINEL f1,  1,  0
    CHK_SENTINEL f2,  2,  0
    CHK_SENTINEL f3,  3,  0
    CHK_SENTINEL f4,  4,  0
    CHK_SENTINEL f5,  5,  0
    CHK_SENTINEL f6,  6,  0
    CHK_SENTINEL f7,  7,  0
    CHK_SENTINEL f8,  8,  0
    CHK_SENTINEL f9,  9,  0
    CHK_SENTINEL f10, 10, 0
    CHK_SENTINEL f11, 11, 0
    CHK_SENTINEL f12, 12, 0
    CHK_SENTINEL f13, 13, 0
    CHK_SENTINEL f14, 14, 0
    CHK_SENTINEL f15, 15, 0
    CHK_SENTINEL f16, 16, 0
    CHK_SENTINEL f17, 17, 0
    CHK_SENTINEL f18, 18, 0
    CHK_SENTINEL f19, 19, 0
    CHK_SENTINEL f20, 20, 0
    CHK_SENTINEL f21, 21, 0
    CHK_SENTINEL f22, 22, 0
    CHK_SENTINEL f23, 23, 0
    CHK_SENTINEL f24, 24, 0
    CHK_SENTINEL f25, 25, 0
    CHK_SENTINEL f26, 26, 0
    CHK_SENTINEL f27, 27, 0
    CHK_SENTINEL f28, 28, 0
    CHK_SENTINEL f29, 29, 0
    CHK_SENTINEL f30, 30, 0
    CHK_SENTINEL f31, 31, 0

    /* Valid MMIO fld & flw readback check */
    fld  f20, 0(s1)
    fmv.x.d t0, f15
    fmv.x.d t1, f20
    bne  t0, t1, test_fail

    /* Write 1 to msip[0] via fsw (LSB=1), read back via flw -> NaN-boxed 0xFFFF_FFFF_0000_0001, then clear */
    li   t0, 1
    fmv.w.x f21, t0
    fsw  f21, 0(s2)
    flw  f22, 0(s2)
    li   t0, 0xFFFFFFFF00000001
    fmv.x.d t1, f22
    bne  t0, t1, test_fail
    fsw  f0,  0(s2)           /* clear msip[0] = 0 */

    la   a0, msg_phase_a
    call uart_puts

    /* =========================================================================
     * PHASE B: Recycle fprf[0] onto a live architectural FPR (>=48 FP writes)
     *          so fprf[0] holds a non-zero live architectural register (e.g. f9),
     *          then hammer valid + faulting MMIO fsd/fsw and valid fld/flw!
     * ========================================================================= */
    /* First round of 32 writes frees original fprf[0..31] */
    SET_SENTINEL f0,  0,  1
    SET_SENTINEL f1,  1,  1
    SET_SENTINEL f2,  2,  1
    SET_SENTINEL f3,  3,  1
    SET_SENTINEL f4,  4,  1
    SET_SENTINEL f5,  5,  1
    SET_SENTINEL f6,  6,  1
    SET_SENTINEL f7,  7,  1
    SET_SENTINEL f8,  8,  1
    SET_SENTINEL f9,  9,  1
    SET_SENTINEL f10, 10, 1
    SET_SENTINEL f11, 11, 1
    SET_SENTINEL f12, 12, 1
    SET_SENTINEL f13, 13, 1
    SET_SENTINEL f14, 14, 1
    SET_SENTINEL f15, 15, 1
    SET_SENTINEL f16, 16, 1
    SET_SENTINEL f17, 17, 1
    SET_SENTINEL f18, 18, 1
    SET_SENTINEL f19, 19, 1
    SET_SENTINEL f20, 20, 1
    SET_SENTINEL f21, 21, 1
    SET_SENTINEL f22, 22, 1
    SET_SENTINEL f23, 23, 1
    SET_SENTINEL f24, 24, 1
    SET_SENTINEL f25, 25, 1
    SET_SENTINEL f26, 26, 1
    SET_SENTINEL f27, 27, 1
    SET_SENTINEL f28, 28, 1
    SET_SENTINEL f29, 29, 1
    SET_SENTINEL f30, 30, 1
    SET_SENTINEL f31, 31, 1

    /* Second round of 32 writes reallocates fprf[0] into a live arch FPR! */
    SET_SENTINEL f0,  0,  2
    SET_SENTINEL f1,  1,  2
    SET_SENTINEL f2,  2,  2
    SET_SENTINEL f3,  3,  2
    SET_SENTINEL f4,  4,  2
    SET_SENTINEL f5,  5,  2
    SET_SENTINEL f6,  6,  2
    SET_SENTINEL f7,  7,  2
    SET_SENTINEL f8,  8,  2
    SET_SENTINEL f9,  9,  2
    SET_SENTINEL f10, 10, 2
    SET_SENTINEL f11, 11, 2
    SET_SENTINEL f12, 12, 2
    SET_SENTINEL f13, 13, 2
    SET_SENTINEL f14, 14, 2
    SET_SENTINEL f15, 15, 2
    SET_SENTINEL f16, 16, 2
    SET_SENTINEL f17, 17, 2
    SET_SENTINEL f18, 18, 2
    SET_SENTINEL f19, 19, 2
    SET_SENTINEL f20, 20, 2
    SET_SENTINEL f21, 21, 2
    SET_SENTINEL f22, 22, 2
    SET_SENTINEL f23, 23, 2
    SET_SENTINEL f24, 24, 2
    SET_SENTINEL f25, 25, 2
    SET_SENTINEL f26, 26, 2
    SET_SENTINEL f27, 27, 2
    SET_SENTINEL f28, 28, 2
    SET_SENTINEL f29, 29, 2
    SET_SENTINEL f30, 30, 2
    SET_SENTINEL f31, 31, 2

    /* Execute valid & faulting MMIO fsd/fsw (without Issue #12 fix, mmio_cand_is_fp=1
     * writes back 0 to fprf[0], silently corrupting whichever architectural FPR owns fprf[0]!) */
    fsd  f12, 0(s1)           /* valid MMIO fsd -> mtimecmp[0] */
    fsd  f13, 0(s1)
    fsw  f14, 0(s2)           /* valid MMIO fsw -> msip[0] */
    fsd  f18, 0(s3)           /* faulting MMIO fsd -> mcause=7 */
    fsw  f19, 0(s3)           /* faulting MMIO fsw -> mcause=7 */
    li   t0, 4
    bne  s11, t0, test_fail

    /* Check ALL 32 architectural FPRs f0..f31 bit-for-bit! */
    CHK_SENTINEL f0,  0,  2
    CHK_SENTINEL f1,  1,  2
    CHK_SENTINEL f2,  2,  2
    CHK_SENTINEL f3,  3,  2
    CHK_SENTINEL f4,  4,  2
    CHK_SENTINEL f5,  5,  2
    CHK_SENTINEL f6,  6,  2
    CHK_SENTINEL f7,  7,  2
    CHK_SENTINEL f8,  8,  2
    CHK_SENTINEL f9,  9,  2
    CHK_SENTINEL f10, 10, 2
    CHK_SENTINEL f11, 11, 2
    CHK_SENTINEL f12, 12, 2
    CHK_SENTINEL f13, 13, 2
    CHK_SENTINEL f14, 14, 2
    CHK_SENTINEL f15, 15, 2
    CHK_SENTINEL f16, 16, 2
    CHK_SENTINEL f17, 17, 2
    CHK_SENTINEL f18, 18, 2
    CHK_SENTINEL f19, 19, 2
    CHK_SENTINEL f20, 20, 2
    CHK_SENTINEL f21, 21, 2
    CHK_SENTINEL f22, 22, 2
    CHK_SENTINEL f23, 23, 2
    CHK_SENTINEL f24, 24, 2
    CHK_SENTINEL f25, 25, 2
    CHK_SENTINEL f26, 26, 2
    CHK_SENTINEL f27, 27, 2
    CHK_SENTINEL f28, 28, 2
    CHK_SENTINEL f29, 29, 2
    CHK_SENTINEL f30, 30, 2
    CHK_SENTINEL f31, 31, 2

    /* Verify MMIO fld & flw readback still exact */
    fld  f25, 0(s1)
    fmv.x.d t0, f13
    fmv.x.d t1, f25
    bne  t0, t1, test_fail
    flw  f26, 0(s2)
    fmv.x.d t0, f14
    andi t0, t0, 1            /* msip[0] only stores bit 0 */
    li   t2, 0xFFFFFFFF00000000
    or   t0, t0, t2
    fmv.x.d t1, f26
    bne  t0, t1, test_fail

    /* Restore CLINT mtimecmp = -1, msip[0] = 0 */
    li   t0, -1
    sd   t0, 0(s1)
    sw   zero, 0(s2)

    la   a0, msg_phase_b
    call uart_puts
    la   a0, msg_all_pass
    call uart_puts
    j    park_hart

.align 4
trap_handler:
    csrr t0, mcause
    li   t1, 7                /* Store/AMO access fault */
    bne  t0, t1, test_fail
    addi s11, s11, 1
    csrr t0, mepc
    addi t0, t0, 4
    csrw mepc, t0
    mret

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
msg_phase_a:  .asciz "[ISSUE12_PHASE_A_INIT_FPRF0_PASS]\n"
msg_phase_b:  .asciz "[ISSUE12_PHASE_B_RECYCLED_FPRF0_PASS]\n"
msg_all_pass: .asciz "[ALL_PASS]\n"
msg_fail:     .asciz "[FAIL_ISSUE12]\n"
