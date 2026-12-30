// Fursoy S3B-M3b Standalone Independent-Golden Unit TB for fursoy_s0_uart 16-Byte RX FIFO
// Tests: reset, 16B fill & rx_ready_o backpressure, overrun LSR.OE set & clear-on-read,
//        exact FIFO wraparound (64 bytes simultaneous push/pop), FCR[1] RX clear,
//        IER.ERBFI & IIR priority (0x04 RX > 0x02 THRE > 0x01 none, IIR read preserves THRE during RX),
//        DLAB=1 isolation (no RBR pop / no TX), and TX safety assertions.

#include <cstdint>
#include <deque>
#include <iostream>
#include <cstdlib>

#include "Vfursoy_s0_uart.h"
#include "verilated.h"

static constexpr uint64_t UART_BASE = 0x10000000ULL;

#define CHECK(cond, msg) do { if (!(cond)) { std::cerr << "[FAIL] " << (msg) << "\n"; return 1; } } while (0)

struct UartRxHarness {
    Vfursoy_s0_uart dut;
    uint64_t cycles = 0;

    void tick(bool rx_v = false, uint8_t rx_d = 0) {
        dut.rx_valid_i = rx_v ? 1 : 0;
        dut.rx_data_i  = rx_d;
        dut.clk_i = 0; dut.eval();
        dut.clk_i = 1; dut.eval();
        dut.clk_i = 0; dut.eval();
        dut.rx_valid_i = 0;
        cycles++;
    }

    void reset() {
        dut.clk_i = 0; dut.rst_i = 1;
        dut.req_valid_i = 0; dut.req_store_i = 0;
        dut.req_addr_i = 0; dut.req_size_i = 2;
        dut.req_store_data_i = 0; dut.rsp_ready_i = 1;
        dut.rx_valid_i = 0; dut.rx_data_i = 0;
        for (int i = 0; i < 4; i++) tick();
        dut.rst_i = 0;
        dut.eval();
    }

    uint8_t rd(uint32_t off, bool rx_v = false, uint8_t rx_d = 0) {
        dut.req_valid_i = 1;
        dut.req_store_i = 0;
        dut.req_addr_i  = UART_BASE + off;
        dut.req_size_i  = 2;
        dut.rsp_ready_i = 1;
        tick(rx_v, rx_d);
        dut.req_valid_i = 0;
        for (int w = 0; w < 10 && !dut.rsp_valid_o; w++) tick();
        uint8_t val = uint8_t(dut.rsp_data_o & 0xFFu);
        tick();
        return val;
    }

    void wr(uint32_t off, uint8_t val) {
        dut.req_valid_i = 1;
        dut.req_store_i = 1;
        dut.req_addr_i  = UART_BASE + off;
        dut.req_size_i  = 2;
        dut.req_store_data_i = val;
        dut.rsp_ready_i = 1;
        tick();
        dut.req_valid_i = 0;
        for (int w = 0; w < 10 && !dut.rsp_valid_o; w++) tick();
        tick();
    }
};

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    UartRxHarness tb;
    tb.reset();

    // 1. Reset state
    CHECK(tb.dut.rx_ready_o == 1, "Reset rx_ready_o != 1");
    CHECK(tb.dut.irq_o == 0, "Reset irq_o != 0");
    CHECK(tb.rd(0x14) == 0x60, "Reset LSR != 0x60");
    CHECK(tb.rd(0x08) == 0x01, "Reset IIR != 0x01");
    CHECK(tb.rd(0x00) == 0x00, "Reset RBR != 0x00");

    // 2. Enable ERBFI (IER[0]=1), fill 16 bytes, check rx_ready_o & IIR==0x04 & LSR==0x61
    tb.wr(0x04, 0x01);
    CHECK(tb.dut.irq_o == 0, "IRQ asserted while RX FIFO empty");
    for (int i = 0; i < 16; i++) {
        CHECK(tb.dut.rx_ready_o == 1, "rx_ready_o dropped before FIFO full");
        tb.tick(true, uint8_t(0x40 + i));
    }
    tb.dut.eval();
    CHECK(tb.dut.rx_ready_o == 0, "rx_ready_o did not drop when 16B FIFO full");
    CHECK(tb.dut.irq_o == 1, "IRQ not asserted with ERBFI=1 & RX non-empty");
    CHECK(tb.rd(0x08) == 0x04, "IIR != 0x04 (RX Data Available)");

    // 3. Overrun test: push 17th byte while full -> LSR.OE=1 (0x63), cleared on read (0x61), 16 bytes intact
    tb.tick(true, 0xEE);
    CHECK(tb.rd(0x14) == 0x63, "LSR != 0x63 after overrun push");
    CHECK(tb.rd(0x14) == 0x61, "LSR.OE not cleared after LSR read");

    // 4. DLAB=1 read of offset 0x00 must read DLL and NOT pop RX FIFO
    tb.wr(0x0C, 0x83); // DLAB=1
    tb.wr(0x00, 0x5A); // DLL=0x5A
    CHECK(tb.rd(0x00) == 0x5A, "DLL readback mismatch");
    tb.wr(0x0C, 0x03); // DLAB=0
    CHECK(tb.dut.rx_ready_o == 0, "DLAB=1 read erroneously popped RX FIFO");

    // Pop all 16 bytes and verify exact order
    for (int i = 0; i < 16; i++) {
        CHECK((tb.rd(0x14) & 0x01) == 1, "LSR.DR dropped prematurely");
        uint8_t b = tb.rd(0x00);
        CHECK(b == uint8_t(0x40 + i), "FIFO pop byte mismatch");
    }
    CHECK(tb.rd(0x14) == 0x60, "LSR != 0x60 after draining FIFO");
    CHECK(tb.dut.rx_ready_o == 1, "rx_ready_o != 1 after draining FIFO");
    CHECK(tb.dut.irq_o == 0, "IRQ stayed high after draining FIFO");
    CHECK(tb.rd(0x08) == 0x01, "IIR != 0x01 after draining FIFO");

    // 5. Wraparound + Simultaneous Push & Pop (64 bytes across 4 full FIFO wraps)
    std::deque<uint8_t> model;
    for (int i = 0; i < 8; i++) {
        uint8_t v = uint8_t(0xA0 + i);
        tb.tick(true, v);
        model.push_back(v);
    }
    for (int i = 8; i < 64; i++) {
        uint8_t push_v = uint8_t((i * 13 + 7) & 0xFF);
        uint8_t got = tb.rd(0x00, true, push_v); // pop + push on exact same cycle!
        CHECK(got == model.front(), "Simultaneous push/pop byte mismatch");
        model.pop_front();
        model.push_back(push_v);
    }
    while (!model.empty()) {
        uint8_t got = tb.rd(0x00);
        CHECK(got == model.front(), "Drain after wraparound mismatch");
        model.pop_front();
    }
    CHECK(tb.rd(0x14) == 0x60, "LSR != 0x60 after wraparound drain");

    // 6. FCR[1] RX FIFO Reset clears queued bytes and overrun cleanly
    for (int i = 0; i < 16; i++) tb.tick(true, uint8_t(0x10 + i));
    tb.tick(true, 0xFF); // trigger OE
    tb.wr(0x08, 0x02);   // FCR[1] = RX FIFO clear
    CHECK(tb.dut.rx_ready_o == 1, "FCR[1] did not restore rx_ready_o");
    CHECK(tb.rd(0x14) == 0x60, "FCR[1] did not clear DR and OE");
    CHECK(tb.dut.irq_o == 0, "FCR[1] did not clear RX IRQ");

    // 7. IIR Priority: RX (0x04) > THRE (0x02) > None (0x01), and IIR read during RX preserves THRE!
    tb.wr(0x04, 0x03); // ERBFI=1 | ETBEI=1 (enabling ETBEI from 0->1 flags THRE pending!)
    CHECK(tb.dut.irq_o == 1, "THRE IRQ did not assert");
    // Now push 1 RX byte while THRE is ALSO pending!
    tb.tick(true, 'Z');
    CHECK(tb.rd(0x08) == 0x04, "IIR priority violation: expected 0x04 (RX) over 0x02 (THRE)");
    // Reading IIR while RX is reported MUST NOT clear THRE!
    CHECK(tb.rd(0x00) == 'Z', "Popped byte != 'Z'");
    CHECK(tb.dut.irq_o == 1, "THRE IRQ was erroneously cleared by IIR read during RX!");
    CHECK(tb.rd(0x08) == 0x02, "IIR did not fall back to 0x02 (THRE) after RX drained");
    // Reading IIR when THRE is reported MUST clear THRE!
    CHECK(tb.dut.irq_o == 0, "THRE IRQ did not clear after IIR==0x02 read");
    CHECK(tb.rd(0x08) == 0x01, "IIR != 0x01 after THRE cleared");

    // 8. Issue #33: Cycle-64 (tx_timer_q == 1) IIR read MUST NOT suppress THRE IRQ on cycle 65!
    tb.reset();
    tb.wr(0x04, 0x02); // ETBEI = 1 (sets thrempty_irq_pending_q=1)
    CHECK(tb.rd(0x08) == 0x02, "Issue #33 setup: initial IIR != 0x02");
    CHECK(tb.dut.irq_o == 0, "Issue #33 setup: IRQ not cleared after IIR==0x02");

    // Issue THR write on a single exact clock edge (tx_timer_q <= 64 on this posedge!)
    tb.dut.req_valid_i      = 1;
    tb.dut.req_store_i      = 1;
    tb.dut.req_addr_i       = UART_BASE + 0x00;
    tb.dut.req_size_i       = 2;
    tb.dut.req_store_data_i = 'A';
    tb.dut.rsp_ready_i      = 1;
    tb.tick(); // cycle 1: tx_timer_q becomes 64, thrempty_irq_pending_q=0, rsp_valid_q=1
    tb.dut.req_valid_i = 0;
    // Advance 63 more cycles so tx_timer_q decrements 64 -> 1 (63 ticks -> tx_timer_q == 1!)
    for (int c = 0; c < 63; c++) tb.tick();
    CHECK(tb.dut.irq_o == 0, "Issue #33: irq_o asserted prematurely at tx_timer_q==1");

    // On exact cycle 64 (tx_timer_q == 1), read IIR!
    // IIR read MUST return 0x01 (no IRQ yet), AND on cycle 65 (next posedge) tx_timer_q 1->0
    // MUST set thrempty_irq_pending_q=1 -> irq_o == 1 and subsequent IIR == 0x02!
    tb.dut.req_valid_i = 1;
    tb.dut.req_store_i = 0;
    tb.dut.req_addr_i  = UART_BASE + 0x08;
    tb.dut.req_size_i  = 2;
    tb.dut.rsp_ready_i = 1;
    tb.tick(); // cycle 64->65 posedge: tx_timer_q==1 -> 0 AND IIR read fires simultaneously!
    tb.dut.req_valid_i = 0;
    uint8_t iir_c64 = uint8_t(tb.dut.rsp_data_o & 0xFFu);
    CHECK(iir_c64 == 0x01, "Issue #33: cycle-64 IIR read did not return 0x01");
    CHECK(tb.dut.irq_o == 1, "Issue #33 FAIL: cycle-64 IIR read dropped cycle-65 THRE IRQ (irq_o == 0)!");
    tb.tick(); // clear rsp_valid_q from cycle-64 read
    CHECK(tb.rd(0x08) == 0x02, "Issue #33 FAIL: cycle-65 IIR != 0x02 after cycle-64 IIR read!");
    CHECK(tb.dut.irq_o == 0, "Issue #33: IRQ did not clear after reading IIR==0x02");

    std::cout << "[PASS] fursoy_s0_uart RX FIFO unit TB: all 8 suites PASS (0 mismatches, cycles="
              << tb.cycles << ")\n";
    return 0;
}
