/* ============================================================================
 * Fursoy S4-M3 P0 Reproducer: L1D Stride Prefetcher vs cbo_state_q Race
 * ============================================================================
 * Runs identically on fursoy_s2_soc (SMP_COHERENCE_EN=1, Hart 0 active) and
 * fursoy_s1_soc (SMP_COHERENCE_EN=0):
 *   Phase A: Strided cold cached load stream (priming pf_q_valid_q) followed
 *            immediately by Svpbmt NC and IO loads to PA_X (0x8060_0000).
 *            Verifies NC/IO loads return exact PA_X sentinel AND prefetched
 *            stream lines Y in L1D are NOT poisoned with PA_X data.
 *   Phase B: Dirty PA_FLUSH (0x8050_0040) + strided cached misses targeting
 *            PA_FLUSH + cbo.flush (PA_FLUSH) -> UART "[PF_CBO_FLUSH_CHECK]"
 *            for backing-DRAM oracle verification + L1D non-collision check.
 * ============================================================================ */

    .option norvc
    .option norelax

    .equ UART_BASE,      0x10000000
    .equ UART_TX,        0x00
    .equ UART_LSR,       0x14

    .equ PT_L2,          0x80420000
    .equ PT_L1_ID,       0x80421000
    .equ PT_L0_NC,       0x80422000
    .equ PT_L1_NC,       0x80423000

    .equ PA_FLUSH_BASE,  0x80500000   /* Stream lines 0..3 -> 0x8050_0000..0x8050_00C0; target PA_FLUSH = 0x8050_0100 */
    .equ PA_FLUSH_LINE,  0x80500100
    .equ PA_X,           0x80600000
    .equ PA_STREAM,      0x80610000   /* 128 cache lines (8 KiB) */

    .equ VA_NC,          0x90000000
    .equ VA_IO,          0x90001000

    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrr a0, mhartid
    beqz a0, _hart0_boot
_secondary_park:
    wfi
    j    _secondary_park
_hart0_boot:

    li   sp, 0x80410000
    csrw mie, zero
    csrci mstatus, 8
    la   t0, _trap_vec
    csrw mtvec, t0

    /* Open PMP0 NAPOT all-memory RWX */
    li   t0, -1
    srli t0, t0, 10
    csrw pmpaddr0, t0
    li   t0, 0x1F
    csrw pmpcfg0, t0

    /* Enable menvcfg: PBMTE (bit 62) | CBZE (7) | CBCFE (6) | CBIE (5:4=11) */
    li   t0, 1
    slli t0, t0, 62
    ori  t0, t0, 0xF0
    csrw 0x30A, t0
    li   t0, 0xF0
    csrw 0x10A, t0

    /* ------------------------------------------------------------------
     * Build Sv39 page tables:
     *   VPN2=2 (0x8000_0000..0xBFFF_FFFF) -> 1GiB gigapage identity PMA (RWX)
     *     actually use L1 2MiB megapages for 0x8000_0000..0x80FF_FFFF +
     *     UART 0x1000_0000 gigapage (VPN2=0, 0x0000_0000..0x3FFF_FFFF IO/PMA)
     *     and VA 0x9000_0000 (VPN2=2, VPN1=128) -> L0:
     *       VPN0=0 (0x9000_0000) -> PA_X with PBMT=01 (NC)
     *       VPN0=1 (0x9000_1000) -> PA_X with PBMT=10 (IO)
     * ------------------------------------------------------------------ */
    /* Zero 4 page-table pages (16 KiB) */
    li   t0, PT_L2
    li   t1, PT_L2 + 0x4000
1:
    sd   zero, 0(t0)
    addi t0, t0, 8
    bltu t0, t1, 1b

    /* L2[0]: 1GiB identity gigapage for 0x0000_0000..0x3FFF_FFFF (UART/CLINT) */
    li   t0, PT_L2
    li   t1, 0x000000CF          /* PPN=0, D=1,A=1,X=1,W=1,R=1,V=1 */
    sd   t1, 0(t0)

    /* L2[2]: pointer to PT_L1_ID (covers 0x8000_0000..0xBFFF_FFFF) */
    li   t1, PT_L1_ID
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01            /* V=1 non-leaf */
    sd   t1, 16(t0)              /* index 2 * 8 = 16 */

    /* L1_ID[0..7]: 2MiB identity megapages covering 0x8000_0000..0x80FF_FFFF (PMA) */
    li   t0, PT_L1_ID
    li   t2, 0                   /* i = 0..7 */
    li   t3, 8
2:
    li   t4, 0x80000000
    slli t5, t2, 21              /* i * 2MiB */
    add  t4, t4, t5
    srli t4, t4, 12
    slli t4, t4, 10
    ori  t4, t4, 0xCF            /* D,A,X,W,R,V (U=0, PBMT=00 PMA) */
    slli t5, t2, 3
    add  t5, t0, t5
    sd   t4, 0(t5)
    addi t2, t2, 1
    bltu t2, t3, 2b

    /* L1_ID[128] (VA 0x9000_0000..0x901F_FFFF): pointer to PT_L0_NC */
    li   t0, PT_L1_ID
    li   t1, PT_L0_NC
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0x01
    li   t2, 128 * 8
    add  t0, t0, t2
    sd   t1, 0(t0)

    /* L0_NC[0] (VA_NC = 0x9000_0000) -> PA_X, PBMT=01 (NC: bit 61) */
    li   t0, PT_L0_NC
    li   t1, PA_X
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0xC7            /* D,A,W,R,V */
    li   t2, 1
    slli t2, t2, 61              /* PBMT=01 NC */
    or   t1, t1, t2
    sd   t1, 0(t0)

    /* L0_NC[1] (VA_IO = 0x9000_1000) -> PA_X, PBMT=10 (IO: bit 62) */
    li   t1, PA_X
    srli t1, t1, 12
    slli t1, t1, 10
    ori  t1, t1, 0xC7
    li   t2, 2
    slli t2, t2, 61              /* PBMT=10 IO */
    or   t1, t1, t2
    sd   t1, 8(t0)

    /* ------------------------------------------------------------------
     * Initialize PA_X, PA_STREAM[0..127], and PA_FLUSH_BASE[0..7]
     * ------------------------------------------------------------------ */
    li   t0, PA_X
    li   t1, 0xA5A55A5A11112222
    sd   t1, 0(t0)
    .insn i 0x0F, 2, zero, t0, 2 /* cbo.flush (t0) */

    li   t0, PA_STREAM
    li   t2, 0
    li   t3, 128
    li   t4, 0xC0DE000000000000
3:
    or   t5, t4, t2
    sd   t5, 0(t0)
    .insn i 0x0F, 2, zero, t0, 2 /* cbo.flush (t0) -> force cold L1D miss later! */
    addi t0, t0, 64
    addi t2, t2, 1
    bltu t2, t3, 3b

    li   t0, PA_FLUSH_BASE
    li   t2, 0
    li   t3, 8
    li   t4, 0xFACE000000000000
4:
    or   t5, t4, t2
    sd   t5, 0(t0)
    .insn i 0x0F, 2, zero, t0, 2 /* cbo.flush (t0) */
    addi t0, t0, 64
    addi t2, t2, 1
    bltu t2, t3, 4b

    fence rw, rw

    /* Enable Sv39 satp = (8 << 60) | (PT_L2 >> 12) */
    li   t0, PT_L2
    srli t0, t0, 12
    li   t1, 8
    slli t1, t1, 60
    or   t0, t0, t1
    csrw satp, t0
    sfence.vma

    /* Drop to S-mode at _smode_entry via mret */
    csrr t0, mstatus
    li   t1, ~(3 << 11)
    and  t0, t0, t1
    li   t1, (1 << 11)           /* MPP = S-mode */
    or   t0, t0, t1
    csrw mstatus, t0
    la   t0, _smode_entry
    csrw mepc, t0
    mret

    .section .smode_text,"ax",@progbits
_smode_entry:
    /* ==================================================================
     * PHASE A: Strided cold cached load stream -> immediate Svpbmt NC & IO
     *          loads to PA_X, then verify both NC/IO data AND unpoisoned
     *          prefetched stream lines!
     * ================================================================== */
    li   s0, PA_STREAM           /* stream cursor */
    li   s1, 0                   /* stream line index */
    li   s2, 16                  /* 16 rounds x 8 lines = 128 lines */
    li   s3, VA_NC
    li   s4, VA_IO
    li   s5, 0xA5A55A5A11112222
    li   s6, 0xC0DE000000000000

_phase_a_loop:
    /* Step 1: 2 cold sequential +1-line cached misses -> trains stride +1 (conf=2)
     * and prefetches lines (s1+2) and (s1+3) into L1D with line_pf_bit_q == 1! */
    ld   t0, 0(s0)
    ld   t1, 64(s0)
    /* Consume t0,t1 and wait ~32 cycles so prefetches of (s1+2)/(s1+3) install cleanly
     * into L1D with line_pf_bit_q=1 and MSHRs become completely quiescent. */
    xor  t6, t0, t1
    andi t6, t6, 0
    addi t6, t6, 20
10:
    addi t6, t6, -1
    bnez t6, 10b

    /* Step 2: Hit the prefetched lines (s1+2) and (s1+3)! Because line_pf_bit_q==1,
     * this fires l0_pf_hit_trig (enqueuing s1+4, s1+5 into pf_q_valid_q on the NEXT
     * cycle) while l1d_quiescent_i STAYS 1!
     * Immediately execute Svpbmt NC load to PA_X right behind it so cbo_state_q enters
     * CBO_COH_REQ / CBO_LOCAL_SNOOP on the exact cycle pf_q_valid_q becomes non-empty! */
    ld   t2, 128(s0)
    ld   t3, 192(s0)
    ld   t4, 0(s3)               /* Svpbmt NC load -> collides with pf_m1_launch(s1+4/5)! */
    ld   t5, 0(s4)               /* Svpbmt IO load */

    /* Verify exact NC and IO load values! */
    bne  t4, s5, _fail_nc_data
    bne  t5, s5, _fail_io_data

    /* Verify first 4 stream lines */
    or   a1, s6, s1
    bne  t0, a1, _fail_stream_data
    addi a2, s1, 1
    or   a1, s6, a2
    bne  t1, a1, _fail_stream_data
    addi a2, s1, 2
    or   a1, s6, a2
    bne  t2, a1, _fail_stream_data
    addi a2, s1, 3
    or   a1, s6, a2
    bne  t3, a1, _fail_stream_data

    /* CRITICAL CHECK: Read the prefetched target lines (s1+4, s1+5, s1+6, s1+7)
     * and verify L1D was NOT poisoned with PA_X (0xA5A55A5A11112222)! */
    ld   t0, 256(s0)
    ld   t1, 320(s0)
    ld   t2, 384(s0)
    ld   t3, 448(s0)

    addi a2, s1, 4
    or   a1, s6, a2
    bne  t0, a1, _fail_poison_y
    addi a2, s1, 5
    or   a1, s6, a2
    bne  t1, a1, _fail_poison_y
    addi a2, s1, 6
    or   a1, s6, a2
    bne  t2, a1, _fail_poison_y
    addi a2, s1, 7
    or   a1, s6, a2
    bne  t3, a1, _fail_poison_y

    addi s0, s0, 512             /* advance 8 lines */
    addi s1, s1, 8
    addi s2, s2, -1
    bnez s2, _phase_a_loop

    la   a0, msg_phase_a_pass
    call _uart_puts

    /* ==================================================================
     * PHASE B: Dirty PA_FLUSH_LINE (0x8050_0100) + strided misses leading
     *          straight into PA_FLUSH_LINE + immediate cbo.flush!
     * ================================================================== */
    li   s0, PA_FLUSH_LINE
    li   s1, 0xF105DEADBEEF1234
    sd   s1, 0(s0)               /* dirty PA_FLUSH_LINE in L1D MESI_M */
    fence rw, rw

    /* Flush lines 0..3 so they miss cold, priming +1 stride right toward line 4 (PA_FLUSH_LINE)! */
    li   t0, PA_FLUSH_BASE
    .insn i 0x0F, 2, zero, t0, 2
    addi t0, t0, 64
    .insn i 0x0F, 2, zero, t0, 2
    addi t0, t0, 64
    .insn i 0x0F, 2, zero, t0, 2
    addi t0, t0, 64
    .insn i 0x0F, 2, zero, t0, 2
    fence rw, rw

    /* Fire 4 sequential cold misses (0,1,2,3) -> stride prefetcher queues line 4 (PA_FLUSH_LINE) & line 5! */
    li   t0, PA_FLUSH_BASE
    ld   t1, 0(t0)
    ld   t2, 64(t0)
    ld   t3, 128(t0)
    ld   t4, 192(t0)

    /* Immediately flush dirty PA_FLUSH_LINE! */
    .insn i 0x0F, 2, zero, s0, 2 /* cbo.flush (PA_FLUSH_LINE) */
    fence rw, rw

    /* Notify TB oracle to inspect raw backing DRAM ram[PA_FLUSH_LINE] == 0xF105DEADBEEF1234 */
    la   a0, msg_flush_check
    call _uart_puts

    /* Re-read PA_FLUSH_LINE and verify exact value survived */
    ld   t5, 0(s0)
    bne  t5, s1, _fail_flush_data

    la   a0, msg_all_pass
    call _uart_puts
    j    _done

_fail_nc_data:
    la   a0, msg_fail_nc
    call _uart_puts
    j    _done

_fail_io_data:
    la   a0, msg_fail_io
    call _uart_puts
    j    _done

_fail_stream_data:
    la   a0, msg_fail_stream
    call _uart_puts
    j    _done

_fail_poison_y:
    la   a0, msg_fail_poison
    call _uart_puts
    j    _done

_fail_flush_data:
    la   a0, msg_fail_flush
    call _uart_puts
    j    _done

_trap_vec:
    la   a0, msg_fail_trap
    call _uart_puts
_done:
    wfi
    j    _done

/* Simple UART puts (a0 = null-terminated string) */
_uart_puts:
    li   t6, UART_BASE
1:
    lbu  t0, 0(a0)
    beqz t0, 3f
2:
    lbu  t1, UART_LSR(t6)
    andi t1, t1, 0x20
    beqz t1, 2b
    sb   t0, UART_TX(t6)
    addi a0, a0, 1
    j    1b
3:
    ret

    .section .rodata
msg_phase_a_pass: .asciz "[PF_CBO_PHASE_A_PASS]\n"
msg_flush_check:  .asciz "[PF_CBO_FLUSH_CHECK]\n"
msg_all_pass:     .asciz "[PF_CBO_RACE_PASS]\n[ALL_PASS]\n"
msg_fail_nc:      .asciz "[FAIL_NC_DATA]\n"
msg_fail_io:      .asciz "[FAIL_IO_DATA]\n"
msg_fail_stream:  .asciz "[FAIL_STREAM_DATA]\n"
msg_fail_poison:  .asciz "[FAIL_L1D_POISON_Y]\n"
msg_fail_flush:   .asciz "[FAIL_FLUSH_DATA]\n"
msg_fail_trap:    .asciz "[FAIL_UNEXPECTED_TRAP]\n"
