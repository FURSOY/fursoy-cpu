#!/usr/bin/env python3
"""Parameterized Multi-Hart Device Tree Generator for Fursoy Slice-3B RV64GC SMP SoC (S3B-M3b)."""

from __future__ import annotations

import argparse
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_BOOTARGS = "console=ttyS0,115200 earlycon=sbi root=/dev/ram0 rw rdinit=/init"
EXPECTED_ISA = "rv64imafdc_zba_zbb_zicsr_zifencei_zicboz_sstc"
S4_ISA = "rv64imafdc_zicbom_zicbop_zicboz_zicsr_zifencei_zihintpause_zba_zbb_zbs_zcb_zicond_sstc_svinval_svpbmt"
S3B_ISA_EXTS = ["i", "m", "a", "f", "d", "c", "zba", "zbb", "zicsr", "zifencei", "zicboz", "sstc"]
S4_ISA_EXTS = [
    "i", "m", "a", "f", "d", "c",
    "zba", "zbb", "zbs", "zcb", "zicond", "zihintpause",
    "zicbom", "zicbop", "zicboz", "zicsr", "zifencei",
    "sstc", "svinval", "svpbmt",
]


def render_dts(
    num_harts: int,
    bootargs: str = DEFAULT_BOOTARGS,
    timebase_hz: int = 10_000_000,
    dram_size: int = 0x1000_0000,
    s4_isa: bool = False,
) -> str:
    if num_harts < 1 or num_harts > 8:
        raise ValueError(f"Unsupported num_harts={num_harts} (expected 1..8)")

    isa_str = S4_ISA if s4_isa else EXPECTED_ISA
    isa_ext_str = ", ".join(f'"{e}"' for e in (S4_ISA_EXTS if s4_isa else S3B_ISA_EXTS))

    cpu_nodes: list[str] = []
    clint_irqs: list[str] = []
    plic_irqs: list[str] = []

    for h in range(num_harts):
        cpu_nodes.append(
            f"""        cpu@{h} {{
            device_type = "cpu";
            reg = <{h}>;
            status = "okay";
            compatible = "riscv";
            riscv,isa = "{isa_str}";
            riscv,isa-base = "rv64i";
            riscv,isa-extensions = {isa_ext_str};
            riscv,cbom-block-size = <64>;
            riscv,cboz-block-size = <64>;
            mmu-type = "riscv,sv39";

            i-cache-size = <16384>;
            i-cache-block-size = <64>;
            i-cache-sets = <64>;
            d-cache-size = <16384>;
            d-cache-block-size = <64>;
            d-cache-sets = <64>;

            cpu{h}_intc: interrupt-controller {{
                #interrupt-cells = <1>;
                compatible = "riscv,cpu-intc";
                interrupt-controller;
            }};
        }};"""
        )
        # CLINT: M-mode software (3) and M-mode timer (7)
        clint_irqs.append(f"&cpu{h}_intc 3 &cpu{h}_intc 7")
        # PLIC: Context 2*h = M-External (11), Context 2*h+1 = S-External (9)
        plic_irqs.append(f"&cpu{h}_intc 11 &cpu{h}_intc 9")

    cpus_block = "\n\n".join(cpu_nodes)
    clint_irq_str = " ".join(clint_irqs)
    plic_irq_str = " ".join(plic_irqs)
    dram_size_hi = (dram_size >> 32) & 0xFFFF_FFFF
    dram_size_lo = dram_size & 0xFFFF_FFFF

    return f"""/dts-v1/;

/ {{
    #address-cells = <2>;
    #size-cells = <2>;
    compatible = "fursoy,slice3b-smp-soc", "fursoy,fursoy-s3b";
    model = "Fursoy Slice-3B RV64GC SMP RISC-V SoC ({num_harts}-Hart)";

    cpus {{
        #address-cells = <1>;
        #size-cells = <0>;
        timebase-frequency = <{timebase_hz}>;

{cpus_block}
    }};

    memory@80000000 {{
        device_type = "memory";
        reg = <0x0 0x80000000 0x{dram_size_hi:x} 0x{dram_size_lo:08x}>;
    }};

    soc {{
        #address-cells = <2>;
        #size-cells = <2>;
        compatible = "simple-bus";
        ranges;

        clint@2000000 {{
            compatible = "sifive,clint0", "riscv,clint0";
            reg = <0x0 0x02000000 0x0 0x00010000>;
            interrupts-extended = <{clint_irq_str}>;
        }};

        plic: plic@c000000 {{
            compatible = "sifive,plic-1.0.0", "riscv,plic0";
            reg = <0x0 0x0c000000 0x0 0x04000000>;
            #interrupt-cells = <1>;
            interrupt-controller;
            riscv,ndev = <31>;
            interrupts-extended = <{plic_irq_str}>;
        }};

        uart@10000000 {{
            compatible = "ns16550a";
            reg = <0x0 0x10000000 0x0 0x00001000>;
            interrupt-parent = <&plic>;
            interrupts = <1>;
            clock-frequency = <10000000>;
            current-speed = <115200>;
            reg-shift = <2>;
            reg-io-width = <4>;
        }};

        virtio_mmio@10001000 {{
            compatible = "virtio,mmio";
            reg = <0x0 0x10001000 0x0 0x00001000>;
            interrupt-parent = <&plic>;
            interrupts = <2>;
            dma-coherent;
        }};
    }};

    chosen {{
        bootargs = "{bootargs}";
        stdout-path = "/soc/uart@10000000:115200n8";
    }};
}};
"""


def compile_dtb(dts_path: Path, dtb_path: Path) -> None:
    dtb_path.parent.mkdir(parents=True, exist_ok=True)
    cmd = ["dtc", "-I", "dts", "-O", "dtb", "-o", str(dtb_path), str(dts_path)]
    res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"dtc failed for {dts_path}:\n{res.stdout}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate parameterized Fursoy Slice-3B RV64GC SMP DTS/DTB")
    parser.add_argument("--num-harts", type=int, required=True)
    parser.add_argument("--bootargs", default=DEFAULT_BOOTARGS)
    parser.add_argument("--timebase-hz", type=int, default=10_000_000)
    parser.add_argument("--dram-size", type=lambda x: int(x, 0), default=0x1000_0000)
    parser.add_argument("--s4-isa", action="store_true", help="Emit Slice-4 RVA22/23 ISA string & extensions")
    parser.add_argument("--out-dts", type=Path, required=True)
    parser.add_argument("--out-dtb", type=Path, default=None)
    args = parser.parse_args()

    dts_text = render_dts(
        num_harts=args.num_harts,
        bootargs=args.bootargs,
        timebase_hz=args.timebase_hz,
        dram_size=args.dram_size,
        s4_isa=args.s4_isa,
    )
    args.out_dts.parent.mkdir(parents=True, exist_ok=True)
    args.out_dts.write_text(dts_text, encoding="utf-8")
    if args.out_dtb is not None:
        compile_dtb(args.out_dts, args.out_dtb)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
