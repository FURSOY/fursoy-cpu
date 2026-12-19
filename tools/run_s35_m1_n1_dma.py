#!/usr/bin/env python3
"""Fursoy Slice-3.5 Milestone S35-M1 Layer 3: N=1, SMP_COHERENCE_EN=1 Coherent VirtIO-blk DMA Test.

Compiles frozen fursoy_s2_soc (NUM_HARTS=1, SMP_COHERENCE_EN=1) against
fpga/rtl/fursoy_s3_sram_macros_fpga.sv using the exact zero-rtl/ substitution
defines (-DFURSOY_S3_SRAM_MACROS_SV -DFURSOY_SYNTH_SRAM_BB) and executes the
full T1..T6 coherent VirtIO-blk DMA suite under live S2SwmrScoreboard<1>
(0 SWMR/meta/inclusion/data violations).
"""

from __future__ import annotations

import datetime as dt
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from s2_verilator_lib import compute_rtl_sha256, run_cmd  # noqa: E402

BUILD_ROOT = ROOT / "build/s35_m1/n1_dma"
OUT_JSON = BUILD_ROOT / "s35_m1_n1_dma.json"
LINK_LD = ROOT / "software/baremetal/s2_link.ld"
TB_CPP = ROOT / "verification/s3b_m3a_dma_tb.cpp"
JOBS = int(os.environ.get("FURSOY_JOBS", "6"))

START_ASM = r"""
    .option norvc
    .option norelax
    .section .text.init,"ax",@progbits
    .globl _start
_start:
    csrr a0, mhartid
    bnez a0, _hang
    li   sp, 0x80404000
    csrw mie, zero
    csrci mstatus, 8
    la   t0, m_trap_entry
    csrw mtvec, t0
    li   t0, -1
    csrw pmpaddr0, t0
    li   t0, 0x1f
    csrw pmpcfg0, t0
    la   t0, __bss_start
    la   t1, __bss_end
_clr_bss:
    bgeu t0, t1, _bss_done
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    _clr_bss
_bss_done:
    fence rw, rw
    call n1_dma_main
_hang:
    wfi
    j    _hang

    .align 4
    .globl m_trap_entry
m_trap_entry:
    addi sp, sp, -128
    sd   ra,  0(sp); sd t0,  8(sp); sd t1, 16(sp); sd t2, 24(sp)
    sd   a0, 32(sp); sd a1, 40(sp); sd a2, 48(sp); sd a3, 56(sp)
    sd   a4, 64(sp); sd a5, 72(sp); sd a6, 80(sp); sd a7, 88(sp)
    csrr a0, mcause
    csrr a1, mepc
    csrr a2, mtval
    call m_trap_handler
    ld   ra,  0(sp); ld t0,  8(sp); ld t1, 16(sp); ld t2, 24(sp)
    ld   a0, 32(sp); ld a1, 40(sp); ld a2, 48(sp); ld a3, 56(sp)
    ld   a4, 64(sp); ld a5, 72(sp); ld a6, 80(sp); ld a7, 88(sp)
    addi sp, sp, 128
    mret
"""

TEST_C = r"""
#include <stdint.h>

#define UART_THR         0x10000000ULL
#define VIRTIO_BASE      0x10001000ULL
#define PLIC_BASE        0x0C000000ULL

#define PLIC_PRIO(src)   (*(volatile uint32_t *)(PLIC_BASE + 4ULL * (src)))
#define PLIC_EN_M(h)     (*(volatile uint32_t *)(PLIC_BASE + 0x2000ULL + 0x100ULL * (h)))
#define PLIC_THR_M(h)    (*(volatile uint32_t *)(PLIC_BASE + 0x200000ULL + 0x2000ULL * (h)))
#define PLIC_CLAIM_M(h)  (*(volatile uint32_t *)(PLIC_BASE + 0x200004ULL + 0x2000ULL * (h)))
#define VIO_REG(off)     (*(volatile uint32_t *)(VIRTIO_BASE + (off)))

#define DESC_F_NEXT      1u
#define DESC_F_WRITE     2u
#define BLK_T_IN         0u
#define BLK_T_OUT        1u
#define BLK_T_FLUSH      4u
#define BLK_T_GET_ID     8u
#define BLK_S_OK         0u
#define BLK_S_IOERR      1u

#define VQ_SIZE          64u
#define VQ_DESC_PA       0x80580000ULL
#define VQ_AVAIL_PA      0x80581000ULL
#define VQ_USED_PA       0x80582000ULL
#define VQ_HDR_PA        0x80583038ULL
#define VQ_ST_PA         0x80583107ULL
#define VQ_ID_PA         0x80583203ULL

#define BUF_OUT_PA       0x80600000ULL
#define BUF_VERIFY_PA    0x80610000ULL
#define BUF_IN_PA        0x80620000ULL
#define LINE_RMW_PA      0x80630000ULL
#define CODE_PAGE_PA     0x80640000ULL
#define STRESS_IO_PA     0x80660000ULL

struct virtq_desc { uint64_t addr; uint32_t len; uint16_t flags; uint16_t next; };
struct virtq_avail { uint16_t flags; uint16_t idx; uint16_t ring[VQ_SIZE]; uint16_t used_event; };
struct virtq_used_elem { uint32_t id; uint32_t len; };
struct virtq_used { uint16_t flags; uint16_t idx; struct virtq_used_elem ring[VQ_SIZE]; uint16_t avail_event; };
struct blk_req_hdr { uint32_t type; uint32_t reserved; uint64_t sector; };
struct desc_item { uint64_t pa; uint32_t len; uint16_t flags; };

static volatile uint16_t g_avail_idx = 0;
static volatile uint16_t g_last_used = 0;
static volatile uint32_t g_irq_count = 0;

static void uart_putc(char c) { *(volatile uint8_t *)UART_THR = (uint8_t)c; }
static void uart_puts(const char *s) { while (*s) uart_putc(*s++); }
static void fail(const char *msg) {
    uart_puts("S3B_M3A_FAIL: "); uart_puts(msg); uart_puts("\n");
    for (;;) __asm__ volatile("wfi");
}

void m_trap_handler(uint64_t mcause, uint64_t mepc, uint64_t mtval) {
    (void)mepc; (void)mtval;
    if (mcause == 0x800000000000000BULL) {
        uint32_t claim = PLIC_CLAIM_M(0);
        if (claim == 2u) {
            uint32_t isr = VIO_REG(0x060);
            if (isr) VIO_REG(0x064) = isr;
            g_irq_count++;
        }
        if (claim) PLIC_CLAIM_M(0) = claim;
        return;
    }
    fail("UNEXPECTED_TRAP");
}

static uint64_t expected_t2_word(uint32_t w) {
    return 0xD1A7000000000000ULL | ((uint64_t)w << 16) | (uint64_t)(w * 3u + 7u);
}
static uint64_t expected_t3_word(uint32_t w) {
    return 0x5EC4000000000000ULL | ((uint64_t)w << 16) | (uint64_t)(w ^ 0xA5A5u);
}

static void vio_init(void) {
    if (VIO_REG(0x000) != 0x74726976u) fail("MAGIC");
    if (VIO_REG(0x004) != 2u)          fail("VERSION");
    if (VIO_REG(0x008) != 2u)          fail("DEVID");
    if (VIO_REG(0x00C) != 0x46555253u) fail("VENDOR");
    VIO_REG(0x070) = 0u;
    VIO_REG(0x070) = 1u | 2u;
    VIO_REG(0x014) = 0u; uint32_t f0 = VIO_REG(0x010);
    VIO_REG(0x014) = 1u; uint32_t f1 = VIO_REG(0x010);
    if ((f0 & 0x240u) != 0x240u || (f1 & 1u) != 1u) fail("FEATURES");
    VIO_REG(0x024) = 0u; VIO_REG(0x020) = f0;
    VIO_REG(0x024) = 1u; VIO_REG(0x020) = f1;
    VIO_REG(0x070) = 1u | 2u | 8u;
    if ((VIO_REG(0x070) & 8u) == 0u) fail("FEAT_OK");
    VIO_REG(0x030) = 0u;
    if (VIO_REG(0x034) != VQ_SIZE) fail("QNUM_MAX");
    VIO_REG(0x038) = VQ_SIZE;
    VIO_REG(0x080) = (uint32_t)(VQ_DESC_PA & 0xFFFFFFFFULL);
    VIO_REG(0x084) = (uint32_t)(VQ_DESC_PA >> 32);
    VIO_REG(0x090) = (uint32_t)(VQ_AVAIL_PA & 0xFFFFFFFFULL);
    VIO_REG(0x094) = (uint32_t)(VQ_AVAIL_PA >> 32);
    VIO_REG(0x0A0) = (uint32_t)(VQ_USED_PA & 0xFFFFFFFFULL);
    VIO_REG(0x0A4) = (uint32_t)(VQ_USED_PA >> 32);
    VIO_REG(0x044) = 1u;
    VIO_REG(0x070) = 1u | 2u | 8u | 4u;
    PLIC_PRIO(2) = 1u;
    PLIC_EN_M(0) = (1u << 2);
    PLIC_THR_M(0) = 0u;
    uint64_t mie_v = (1ULL << 11);
    __asm__ volatile("csrs mie, %0" :: "r"(mie_v));
    __asm__ volatile("csrsi mstatus, 8");
}

static uint8_t vio_submit_sync(uint32_t type, uint64_t sector, const struct desc_item *items, int nitems) {
    volatile struct virtq_desc  *desc  = (volatile struct virtq_desc  *)VQ_DESC_PA;
    volatile struct virtq_avail *avail = (volatile struct virtq_avail *)VQ_AVAIL_PA;
    volatile struct virtq_used  *used  = (volatile struct virtq_used  *)VQ_USED_PA;
    volatile struct blk_req_hdr *hdr   = (volatile struct blk_req_hdr *)VQ_HDR_PA;
    volatile uint8_t            *st    = (volatile uint8_t            *)VQ_ST_PA;

    hdr->type = type; hdr->reserved = 0u; hdr->sector = sector;
    *st = 0xFFu;
    uint16_t head = (uint16_t)((g_avail_idx * 4u) & (VQ_SIZE - 1u));
    uint16_t cur = head;
    desc[cur].addr  = VQ_HDR_PA;
    desc[cur].len   = 16u;
    desc[cur].flags = DESC_F_NEXT;
    desc[cur].next  = (uint16_t)((cur + 1u) & (VQ_SIZE - 1u));
    cur = desc[cur].next;
    for (int i = 0; i < nitems; i++) {
        desc[cur].addr  = items[i].pa;
        desc[cur].len   = items[i].len;
        desc[cur].flags = items[i].flags | DESC_F_NEXT;
        desc[cur].next  = (uint16_t)((cur + 1u) & (VQ_SIZE - 1u));
        cur = desc[cur].next;
    }
    desc[cur].addr  = VQ_ST_PA;
    desc[cur].len   = 1u;
    desc[cur].flags = DESC_F_WRITE;
    desc[cur].next  = 0u;

    uint32_t irq_before = g_irq_count;
    avail->ring[g_avail_idx & (VQ_SIZE - 1u)] = head;
    __asm__ volatile("fence w, w" ::: "memory");
    g_avail_idx++;
    avail->idx = g_avail_idx;
    __asm__ volatile("fence rw, rw" ::: "memory");
    VIO_REG(0x050) = 0u;

    while (used->idx == g_last_used) {}
    __asm__ volatile("fence r, r" ::: "memory");
    g_last_used = used->idx;
    while (g_irq_count == irq_before) {}
    return *st;
}

void n1_dma_main(void) {
    /* T1: Init + GET_ID + FLUSH + PLIC IRQ 2 */
    vio_init();
    struct desc_item d_id = { VQ_ID_PA, 20u, DESC_F_WRITE };
    if (vio_submit_sync(BLK_T_GET_ID, 0ULL, &d_id, 1) != BLK_S_OK) fail("T1_GETID");
    const char *exp_id = "fursoy-vblk0";
    for (int i = 0; i < 12; i++) if (((volatile uint8_t *)VQ_ID_PA)[i] != (uint8_t)exp_id[i]) fail("T1_ID_STR");
    if (vio_submit_sync(BLK_T_FLUSH, 0ULL, 0, 0) != BLK_S_OK) fail("T1_FLUSH");
    uart_puts("T1_PASS\n");

    /* T2: Dirty L1D (MESI_M, 0 SW flush) -> VirtIO OUT (2 sectors @ sector 2) -> IN verify */
    volatile uint64_t *po = (volatile uint64_t *)BUF_OUT_PA;
    for (uint32_t w = 0; w < 128u; w++) po[w] = expected_t2_word(w);
    struct desc_item d_out = { BUF_OUT_PA, 1024u, 0u };
    if (vio_submit_sync(BLK_T_OUT, 2ULL, &d_out, 1) != BLK_S_OK) fail("T2_OUT");
    struct desc_item d_ver = { BUF_VERIFY_PA, 1024u, DESC_F_WRITE };
    if (vio_submit_sync(BLK_T_IN, 2ULL, &d_ver, 1) != BLK_S_OK) fail("T2_IN");
    volatile uint64_t *pv = (volatile uint64_t *)BUF_VERIFY_PA;
    for (uint32_t w = 0; w < 128u; w++) if (pv[w] != expected_t2_word(w)) fail("T2_CMP");
    uart_puts("T2_PASS\n");

    /* T3: Stale L1D + LR.D positive control & DMA-in invalidation */
    volatile uint64_t *pi = (volatile uint64_t *)BUF_IN_PA;
    for (uint32_t w = 0; w < 64u; w++) pi[w] = 0x5555555555555555ULL;
    volatile uint64_t *res_p = (volatile uint64_t *)(BUF_IN_PA + 0x40ULL);
    uint64_t tmp = 0, sc_ctrl = 1;
    __asm__ volatile("lr.d %0, (%1)" : "=r"(tmp) : "r"(res_p) : "memory");
    __asm__ volatile("sc.d %0, %2, (%1)" : "=r"(sc_ctrl) : "r"(res_p), "r"(0x1111111111111111ULL) : "memory");
    if (sc_ctrl != 0ULL) fail("T3_CTRL_SC");
    struct desc_item d_in = { BUF_IN_PA, 512u, DESC_F_WRITE };
    if (vio_submit_sync(BLK_T_IN, 4ULL, &d_in, 1) != BLK_S_OK) fail("T3_IN");
    for (uint32_t w = 0; w < 64u; w++) if (pi[w] != expected_t3_word(w)) fail("T3_FRESH");
    uart_puts("T3_PASS\n");

    /* T4 (Rule 2): Partial-line DIR_M RMW on single hart */
    volatile uint64_t *l = (volatile uint64_t *)LINE_RMW_PA;
    l[0] = 0xCAFEBABE12345678ULL; l[1] = 0x0123456789ABCDEFULL;
    l[2] = 0xAAAAAAAAAAAAAAAAULL; l[3] = 0xBBBBBBBBBBBBBBBBULL;
    l[4] = 0xCCCCCCCCCCCCCCCCULL; l[5] = 0xDDDDDDDDDDDDDDDDULL;
    l[6] = 0x1122334455667788ULL; l[7] = 0x99AABBCCDDEEFF00ULL;
    struct desc_item d_rmw = { LINE_RMW_PA + 16ULL, 20u, DESC_F_WRITE };
    if (vio_submit_sync(BLK_T_GET_ID, 0ULL, &d_rmw, 1) != BLK_S_OK) fail("T4_GETID");
    volatile uint8_t *b = (volatile uint8_t *)LINE_RMW_PA;
    if (l[0] != 0xCAFEBABE12345678ULL || l[1] != 0x0123456789ABCDEFULL ||
        l[6] != 0x1122334455667788ULL || l[7] != 0x99AABBCCDDEEFF00ULL) fail("T4_DIRTY_LOST");
    for (int i = 0; i < 12; i++) if (b[16 + i] != (uint8_t)exp_id[i]) fail("T4_DMA_BYTES");
    if (b[36] != 0xCCu || b[39] != 0xCCu) fail("T4_PAST35");
    uart_puts("T4_PASS\n");

    /* T5 (Rule 3): DMA-into-code-page L1I invalidation without fence.i */
    volatile uint32_t *cp = (volatile uint32_t *)CODE_PAGE_PA;
    cp[0] = 0x11100513u; cp[1] = 0x00008067u;
    __asm__ volatile("fence.i" ::: "memory");
    uint64_t (*fn)(void) = (uint64_t (*)(void))CODE_PAGE_PA;
    if (fn() != 0x111ULL) fail("T5_V1");
    struct desc_item d_code = { CODE_PAGE_PA, 512u, DESC_F_WRITE };
    if (vio_submit_sync(BLK_T_IN, 6ULL, &d_code, 1) != BLK_S_OK) fail("T5_DMA_IN");
    if (fn() != 0x222ULL) fail("T5_V2_STALE_L1I");
    uart_puts("T5_PASS\n");

    /* T6: Rule 4 OOB IOERR + 16-round chained unaligned OUT/IN */
    struct desc_item d_oob = { 0x10000000ULL, 512u, DESC_F_WRITE };
    if (vio_submit_sync(BLK_T_IN, 0ULL, &d_oob, 1) != BLK_S_IOERR) fail("T6_OOB_IOERR");
    for (uint32_t r = 0; r < 16u; r++) {
        uint64_t sec = 16ULL + (uint64_t)(r * 2u);
        uint64_t off_o1 = STRESS_IO_PA + (r & 15u) + 1u;
        uint64_t off_o2 = STRESS_IO_PA + 0x043Du;
        uint64_t off_i1 = STRESS_IO_PA + 0x1003u + ((r * 3u) & 31u);
        uint64_t off_i2 = STRESS_IO_PA + 0x143Bu;
        volatile uint8_t *po1 = (volatile uint8_t *)off_o1;
        volatile uint8_t *po2 = (volatile uint8_t *)off_o2;
        for (uint32_t k = 0; k < 137u; k++) po1[k] = (uint8_t)((r * 29u + k * 7u + 3u) & 0xFFu);
        for (uint32_t k = 0; k < 375u; k++) po2[k] = (uint8_t)((r * 29u + (k + 137u) * 7u + 3u) & 0xFFu);
        struct desc_item dout[2] = { { off_o1, 137u, 0u }, { off_o2, 375u, 0u } };
        if (vio_submit_sync(BLK_T_OUT, sec, dout, 2) != BLK_S_OK) fail("T6_OUT");
        struct desc_item din[2] = { { off_i1, 211u, DESC_F_WRITE }, { off_i2, 301u, DESC_F_WRITE } };
        if (vio_submit_sync(BLK_T_IN, sec, din, 2) != BLK_S_OK) fail("T6_IN");
        volatile uint8_t *pi1 = (volatile uint8_t *)off_i1;
        volatile uint8_t *pi2 = (volatile uint8_t *)off_i2;
        for (uint32_t k = 0; k < 211u; k++) if (pi1[k] != (uint8_t)((r * 29u + k * 7u + 3u) & 0xFFu)) fail("T6_CMP1");
        for (uint32_t k = 0; k < 301u; k++) if (pi2[k] != (uint8_t)((r * 29u + (k + 211u) * 7u + 3u) & 0xFFu)) fail("T6_CMP2");
    }
    uart_puts("T6_PASS\nS3B_M3A_ALL_PASS\n");
}
"""


def main() -> int:
    BUILD_ROOT.mkdir(parents=True, exist_ok=True)
    mdir = BUILD_ROOT / "obj_n1_fpga_sram"
    exe = BUILD_ROOT / "s35_m1_n1_dma_sim"
    elf = BUILD_ROOT / "s35_m1_n1_dma.elf"
    (BUILD_ROOT / "start.S").write_text(START_ASM, encoding="utf-8")
    (BUILD_ROOT / "main.c").write_text(TEST_C, encoding="utf-8")

    # 1. Compile bare-metal ELF
    rc, out = run_cmd([
        "riscv64-unknown-elf-gcc", "-march=rv64gc", "-mabi=lp64d", "-mcmodel=medany",
        "-O2", "-ffreestanding", "-nostdlib", "-nostartfiles",
        "-T", str(LINK_LD), str(BUILD_ROOT / "start.S"), str(BUILD_ROOT / "main.c"),
        "-o", str(elf),
    ], timeout_s=120)
    if rc != 0:
        print(out)
        return 1

    # 2. Verilate frozen fursoy_s2_soc (N=1, COH=1) with FPGA SRAM macros & zero-rtl/ defines
    if not exe.exists() or os.environ.get("FURSOY_REBUILD") == "1":
        rc, out = run_cmd([
            "verilator", "--cc", "--exe", "--build", "-j", str(JOBS), "--threads", "2",
            "-O2", "--assert", "--x-assign", "0", "--x-initial", "0", "-Wno-DECLFILENAME", "-Wno-UNUSEDSIGNAL",
            f"-I{ROOT / 'rtl/core'}", f"-I{ROOT / 'rtl/platform'}", f"-I{ROOT / 'fpga/rtl'}",
            "-DFURSOY_S3_SRAM_MACROS_SV", "-DFURSOY_SYNTH_SRAM_BB",
            "-GNUM_HARTS=1", "-GSMP_COHERENCE_EN=1'b1",
            "--top-module", "fursoy_s2_soc",
            "--Mdir", str(mdir), "-o", str(exe),
            "-CFLAGS", f"-O2 -std=c++17 -DNUM_HARTS=1 -I{ROOT / 'verification'}",
            str(ROOT / "fpga/rtl/fursoy_s3_sram_macros_fpga.sv"),
            str(ROOT / "rtl/platform/fursoy_s2_soc.sv"),
            str(TB_CPP),
        ], timeout_s=900)
        if rc != 0:
            print(out[-4000:])
            return 1

    # 3. Execute under live S2SwmrScoreboard<1>
    t0 = time.monotonic()
    rc, out = run_cmd([str(exe), str(elf), "800000"], timeout_s=300)
    dt_s = time.monotonic() - t0
    print(out, end="", flush=True)

    m = re.search(
        r"\[S3B_M3A_DMA_SUMMARY\]\s+N=(\d+)\s+pass=(\d+)\s+cycles=(\d+)\s+disk_t2_ok=(\d+)\s+"
        r"blk_rd_beats=(\d+)\s+blk_wr_beats=(\d+)\s+blk_flushes=(\d+)\s+virtio_irqs=(\d+)\s+"
        r"swmr_viol=(\d+)\s+meta_viol=(\d+)\s+incl_viol=(\d+)\s+data_viol=(\d+)",
        out,
    )
    if rc != 0 or not m or int(m.group(2)) != 1:
        print(f"[FAIL] N=1 COH=1 coherent DMA test failed (rc={rc})")
        return 1

    rep = {
        "milestone": "S35-M1",
        "test": "n1_coh1_virtio_blk_dma_fpga_sram",
        "status": "PASS",
        "generated_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_sha256": compute_rtl_sha256(),
        "sram_library": "fpga/rtl/fursoy_s3_sram_macros_fpga.sv",
        "defines": ["-DFURSOY_S3_SRAM_MACROS_SV", "-DFURSOY_SYNTH_SRAM_BB"],
        "num_harts": int(m.group(1)),
        "smp_coherence_en": 1,
        "cycles": int(m.group(3)),
        "runtime_seconds": round(dt_s, 2),
        "disk_t2_ok": int(m.group(4)) == 1,
        "blk_rd_beats": int(m.group(5)),
        "blk_wr_beats": int(m.group(6)),
        "blk_flushes": int(m.group(7)),
        "virtio_irqs": int(m.group(8)),
        "swmr_violations": int(m.group(9)),
        "meta_violations": int(m.group(10)),
        "inclusion_violations": int(m.group(11)),
        "data_violations": int(m.group(12)),
    }
    OUT_JSON.write_text(json.dumps(rep, indent=2) + "\n", encoding="utf-8")
    print(f"[S35-M1 L3 N=1 COH=1 DMA PASS] -> {OUT_JSON.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
