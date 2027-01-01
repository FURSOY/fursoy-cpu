#!/usr/bin/env python3
"""Deterministic generator for Fursoy Slice-4 BOOM-style architecture SVGs.

Reads authoritative verified metrics directly from results/*.json and writes
crisp light- and dark-mode vector diagrams to docs/assets/:
  - fursoy_s4_microarch-{light,dark}.svg
  - fursoy_s4_pipeline_evolution-{light,dark}.svg
"""

from __future__ import annotations

import json
import xml.etree.ElementTree as ET
from html import escape
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
RESULTS = REPO / "results"
OUT_DIR = REPO / "docs" / "assets"


def load_verified_metrics() -> dict:
    s4_final = json.loads((RESULTS / "s4-m4-issues-35-37-closeout.json").read_text())
    s4_m4 = json.loads((RESULTS / "s4-m4-closeout.json").read_text())
    s4_m3 = json.loads((RESULTS / "s4-m3-closeout.json").read_text())
    s4_m2 = json.loads((RESULTS / "s4-m2-closeout.json").read_text())
    s35_m3 = json.loads((RESULTS / "s35-m3-closeout.json").read_text())
    s35_m5 = json.loads((RESULTS / "s35-m5-closeout.json").read_text())

    return {
        "rtl_sha_short": s4_final["rtl_sha256"][:12],
        "core_active_kge": s4_final["opensta_45_of_45_and_2gib_spotcheck"]["rollup_45_blocks"]["active_rvv0_38_leaf_logic_kge"],
        "core_incl_fg_kge": s4_final["opensta_45_of_45_and_2gib_spotcheck"]["rollup_45_blocks"]["active_rvv0_incl_frontend_glue_logic_kge"],
        "fg_kge": s4_final["opensta_45_of_45_and_2gib_spotcheck"]["rollup_45_blocks"]["frontend_glue_logic_kge"],
        "u_core_luts_s4": s4_final["lut_proxy_and_guard_b"]["projected_u_core_post_route"],
        "u_core_luts_v35": s35_m3["post_route_results"]["utilization_post_route"]["core0_fursoy_s1_core"]["total_luts"],
        "cm_non_rvc_s4": s4_final["coremark_s1_ab_uncontended"]["non_rvc_o3_cm_per_mhz"],
        "cm_rvc_s4": s4_final["coremark_s1_ab_uncontended"]["rvc_o3_cm_per_mhz"],
        "cm_rvc_pct_s4": s4_final["coremark_s1_ab_uncontended"]["rvc_o3_pct_of_non_rvc"],
        "cm_rvc_v35": s4_m2["benchmarks_s4_m0_to_s4_m2"]["coremark_s1"]["s4_m0_baseline"]["rvc_o3_cm_mhz"],
        "cm_non_rvc_v35": s4_m2["benchmarks_s4_m0_to_s4_m2"]["coremark_s1"]["s4_m0_baseline"]["non_rvc_o3_cm_mhz"],
        "emb_non_rvc_s4": s4_m2["benchmarks_s4_m0_to_s4_m2"]["embench_19"]["s4_m2_final"]["non_rvc_geomean_ipc"],
        "emb_rvc_s4": s4_m2["benchmarks_s4_m0_to_s4_m2"]["embench_19"]["s4_m2_final"]["rvc_geomean_ipc"],
        "emb_rvc_v35": s4_m2["benchmarks_s4_m0_to_s4_m2"]["embench_19"]["s4_m0_baseline"]["rvc_geomean_ipc"],
        "riscof_s4": s4_final["single_sha_regression_matrix"]["official_riscof_376"]["passed"],
        "soak_cycles_b": s35_m5["real_silicon_results"]["continuous_soak"]["delta_mcycle"] / 1e9,
        "lsuq_kge_256": s4_final["opensta_45_of_45_and_2gib_spotcheck"]["fresh_256m_default"]["fursoy_s1_lsu_queues"]["logic_kge"],
        "lsuq_fmax_256": s4_final["opensta_45_of_45_and_2gib_spotcheck"]["fresh_256m_default"]["fursoy_s1_lsu_queues"]["est_fmax_mhz"],
        "csr_fmax": s4_final["opensta_45_of_45_and_2gib_spotcheck"]["fresh_256m_default"]["fursoy_s1_csr"]["est_fmax_mhz"],
        "l1d_kge_256": s4_m4["opensta_45_of_45_and_2gib_spotcheck"]["fresh_256m_default_blocks"]["fursoy_s1_l1d"]["logic_kge"],
        "l1d_fmax_256": s4_m4["opensta_45_of_45_and_2gib_spotcheck"]["fresh_256m_default_blocks"]["fursoy_s1_l1d"]["est_fmax_mhz"],
        "l1d_fmax_2g": s4_m4["opensta_45_of_45_and_2gib_spotcheck"]["fresh_2g_fpga_spotcheck_blocks"]["fursoy_s1_l1d"]["est_fmax_mhz"],
        "cmgr_kge_256": s4_m3["opensta_11_block_and_45_of_45_rollup"]["fresh_11_blocks"]["fursoy_s2_coherence_mgr"]["logic_kge"],
        "cmgr_fmax_256": s4_m3["opensta_11_block_and_45_of_45_rollup"]["fresh_11_blocks"]["fursoy_s2_coherence_mgr"]["est_fmax_mhz"],
        "cmgr_kge_2g": s4_m4["opensta_45_of_45_and_2gib_spotcheck"]["fresh_2g_fpga_spotcheck_blocks"]["fursoy_s2_coherence_mgr"]["logic_kge"],
        "cmgr_fmax_2g": s4_m4["opensta_45_of_45_and_2gib_spotcheck"]["fresh_2g_fpga_spotcheck_blocks"]["fursoy_s2_coherence_mgr"]["est_fmax_mhz"],
        "vblk_kge_256": s4_m4["opensta_45_of_45_and_2gib_spotcheck"]["fresh_256m_default_blocks"]["fursoy_s3_virtio_blk"]["logic_kge"],
        "vblk_fmax_256": s4_m4["opensta_45_of_45_and_2gib_spotcheck"]["fresh_256m_default_blocks"]["fursoy_s3_virtio_blk"]["est_fmax_mhz"],
        "vblk_fmax_2g": s4_m4["opensta_45_of_45_and_2gib_spotcheck"]["fresh_2g_fpga_spotcheck_blocks"]["fursoy_s3_virtio_blk"]["est_fmax_mhz"],
        "bpu_kge": s4_m2["opensta_45_of_45_rollup"]["fresh_s4_m2_blocks"]["fursoy_s1_bpu"]["logic_kge"],
        "bpu_fmax": s4_m2["opensta_45_of_45_rollup"]["fresh_s4_m2_blocks"]["fursoy_s1_bpu"]["est_fmax_mhz"],
        "intiq_kge": s4_m2["opensta_45_of_45_rollup"]["fresh_s4_m2_blocks"]["fursoy_s1_int_iq"]["logic_kge"],
        "intiq_fmax": s4_m2["opensta_45_of_45_rollup"]["fresh_s4_m2_blocks"]["fursoy_s1_int_iq"]["est_fmax_mhz"],
        "memiq_kge": s4_m2["opensta_45_of_45_rollup"]["fresh_s4_m2_blocks"]["fursoy_s1_mem_iq"]["logic_kge"],
        "memiq_fmax": s4_m2["opensta_45_of_45_rollup"]["fresh_s4_m2_blocks"]["fursoy_s1_mem_iq"]["est_fmax_mhz"],
        "rob_kge": s4_m2["opensta_45_of_45_rollup"]["fresh_s4_m2_blocks"]["fursoy_s1_rob"]["logic_kge"],
        "rob_fmax": s4_m2["opensta_45_of_45_rollup"]["fresh_s4_m2_blocks"]["fursoy_s1_rob"]["est_fmax_mhz"],
    }


THEMES = {
    "light": {
        "bg": "#f7faf9",
        "border": "#d2e0dc",
        "title": "#0a2e30",
        "subtitle": "#43605e",
        "text": "#0f2e30",
        "muted": "#456361",
        "card_bg": "#ffffff",
        "card_stroke": "#c4d7d2",
        "pill_bg": "#e6f6f5",
        "pill_text": "#076e77",
        "pill_stroke": "#9cd7d3",
        "fe_bg": "#edf8f8",
        "fe_stroke": "#7fc7c9",
        "fe_head": "#0a6d75",
        "ooo_bg": "#eff4fc",
        "ooo_stroke": "#8fb0e0",
        "ooo_head": "#1e4b8f",
        "lsu_bg": "#fcf6eb",
        "lsu_stroke": "#e0ba78",
        "lsu_head": "#8d5608",
        "soc_bg": "#eef8f2",
        "soc_stroke": "#7cc6a2",
        "soc_head": "#0f6a44",
        "ret_bg": "#f1f5f9",
        "ret_head": "#334155",
        "warn_bg": "#f3f5f7",
        "warn_stroke": "#b9c7d0",
        "warn_text": "#455a64",
        "arrow": "#0e8e9a",
        "arrow_alt": "#2b63b8",
        "arrow_amber": "#b86b0c",
        "arrow_rec": "#c84b31",
        "bar_track": "#dde7e5",
        "bar_v35": "#7a9391",
        "bar_s4": "#0e95a1",
        "bar_s4_alt": "#2563eb",
        "delta_bg": "#e2f7f1",
        "delta_text": "#0b6e4f",
        "delta_stroke": "#89d6bc",
        "status_v35_bg": "#e6f6f5",
        "status_v35_text": "#076c74",
        "status_s4_bg": "#eaf0fd",
        "status_s4_text": "#1d4ed8",
        "footer_bg": "#eef4f3",
    },
    "dark": {
        "bg": "#0b1219",
        "border": "#223445",
        "title": "#edf5f7",
        "subtitle": "#97b2bc",
        "text": "#e4eff2",
        "muted": "#9cb4be",
        "card_bg": "#111c27",
        "card_stroke": "#294054",
        "pill_bg": "#10323c",
        "pill_text": "#5eead4",
        "pill_stroke": "#1f5b69",
        "fe_bg": "#0d2029",
        "fe_stroke": "#1e5c6b",
        "fe_head": "#5eead4",
        "ooo_bg": "#101b2e",
        "ooo_stroke": "#2c4c7c",
        "ooo_head": "#7cc4ff",
        "lsu_bg": "#211a10",
        "lsu_stroke": "#6d4e1f",
        "lsu_head": "#fbbf24",
        "soc_bg": "#0e221b",
        "soc_stroke": "#226148",
        "soc_head": "#6ee7b7",
        "ret_bg": "#182230",
        "ret_head": "#cbd5e1",
        "warn_bg": "#18222e",
        "warn_stroke": "#33475b",
        "warn_text": "#a9becc",
        "arrow": "#2dd4bf",
        "arrow_alt": "#60a5fa",
        "arrow_amber": "#f59e0b",
        "arrow_rec": "#f87171",
        "bar_track": "#1d2d3c",
        "bar_v35": "#5e7688",
        "bar_s4": "#22d3ee",
        "bar_s4_alt": "#60a5fa",
        "delta_bg": "#0f2f27",
        "delta_text": "#6ee7b7",
        "delta_stroke": "#1e6350",
        "status_v35_bg": "#102e35",
        "status_v35_text": "#5eead4",
        "status_s4_bg": "#132645",
        "status_s4_text": "#93c5fd",
        "footer_bg": "#0f1923",
    },
}

FONT_SANS = "Inter, 'Segoe UI', system-ui, -apple-system, sans-serif"
FONT_MONO = "'JetBrains Mono', 'SFMono-Regular', Consolas, 'Liberation Mono', monospace"


def svg_header(w: int, h: int, title: str, t: dict) -> list[str]:
    return [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img" aria-label="{escape(title)}">',
        f"  <title>{escape(title)}</title>",
        "  <defs>",
        f'    <marker id="arr-teal" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse"><path d="M0,1.5 L9,5 L0,8.5 z" fill="{t["arrow"]}"/></marker>',
        f'    <marker id="arr-blue" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse"><path d="M0,1.5 L9,5 L0,8.5 z" fill="{t["arrow_alt"]}"/></marker>',
        f'    <marker id="arr-amber" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse"><path d="M0,1.5 L9,5 L0,8.5 z" fill="{t["arrow_amber"]}"/></marker>',
        f'    <marker id="arr-rec" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse"><path d="M0,1.5 L9,5 L0,8.5 z" fill="{t["arrow_rec"]}"/></marker>',
        "  </defs>",
        f'  <rect x="0.5" y="0.5" width="{w-1}" height="{h-1}" rx="16" fill="{t["bg"]}" stroke="{t["border"]}" stroke-width="1"/>',
    ]


def text(x: float, y: float, content: str, size: float, fill: str, weight: str = "500",
         anchor: str = "start", mono: bool = False) -> str:
    fam = FONT_MONO if mono else FONT_SANS
    return (
        f'  <text x="{x:.1f}" y="{y:.1f}" font-family="{fam}" font-size="{size}" '
        f'font-weight="{weight}" fill="{fill}" text-anchor="{anchor}">{escape(content)}</text>'
    )


def box(x: float, y: float, w: float, h: float, title: str, lines: list[str], t: dict,
        accent: str, footer: str | None = None, rx: int = 10) -> list[str]:
    out = [
        f'  <rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{rx}" fill="{t["card_bg"]}" stroke="{t["card_stroke"]}" stroke-width="1.25"/>',
        f'  <rect x="{x}" y="{y}" width="{w}" height="4" rx="2" fill="{accent}"/>',
        text(x + 12, y + 23, title, 13.5, t["title"], "700"),
    ]
    cy = y + 41
    for ln in lines:
        out.append(text(x + 12, cy, ln, 11.2, t["muted"], "500"))
        cy += 16.5
    if footer:
        fy = y + h - 22
        out.append(
            f'  <rect x="{x + 10}" y="{fy}" width="{w - 20}" height="17" rx="4" fill="{t["pill_bg"]}" stroke="{t["pill_stroke"]}" stroke-width="0.75"/>'
        )
        out.append(text(x + w / 2, fy + 11.8, footer, 9.8, t["pill_text"], "700", "middle", mono=True))
    return out


def build_microarch_svg(theme_name: str, m: dict) -> str:
    t = THEMES[theme_name]
    W, H = 1440, 880
    s = svg_header(
        W, H,
        "Fursoy Slice-4 Microarchitecture — fursoy_s1_core and Coherent fursoy_s2_soc Block Diagram",
        t,
    )

    # Header
    s.append(text(28, 38, "Fursoy Slice-4 Microarchitecture — fursoy_s1_core & Coherent fursoy_s2_soc", 21, t["title"], "800"))
    s.append(
        text(
            28, 59,
            "RV64GC + Scalar RVA22/23 (+8 Ext: Zbs/Zicond/Zcb/Zicbom/Svpbmt/Svinval) · 2-Wide OoO · 33 Core + 19 L2 Sync SRAMs · >= 500 MHz STA",
            11.5, t["subtitle"], "600", mono=True,
        )
    )

    # ===== ZONE 1: FRONTEND =====
    s.append(f'  <rect x="24" y="76" width="1028" height="178" rx="14" fill="{t["fe_bg"]}" stroke="{t["fe_stroke"]}" stroke-width="1.4"/>')
    s.append(text(40, 97, "FRONTEND (F0–F4 → D0) · 23 SYNC SRAMS · 8-HALFWORD STREAMING RVC", 11, t["fe_head"], "700", mono=True))

    s += box(
        40, 108, 224, 134, "16 KiB L1I + Sv39 ITLB",
        [
            "4-way VIPT · 10 Sync SRAMs",
            "128-bit 2-bank fetch · Dual I-MSHR",
            "64-ent ITLB + 8-ent Superpage CAM",
            "PMP-checked next-line prefetcher",
        ],
        t, t["fe_head"], "L1I 517.6 MHz · ITLB 693.5 MHz",
    )
    s += box(
        286, 108, 266, 134, "13-SRAM Branch Predictor (BPU)",
        [
            "1,024-ent 2-way BTB + 32-ent uBTB",
            "4-halfword BTB slot de-aliasing",
            "4× 512×32 TAGE (4,096 slots)",
            "128-ent IBP · 16-ent Pointer-RAS",
        ],
        t, t["fe_head"], f'{m["bpu_kge"]:.2f} kGE · {m["bpu_fmax"]:.1f} MHz',
    )
    s += box(
        574, 108, 232, 134, "RVC Aligner & Expander",
        [
            "8-halfword rotating parcel buffer",
            "0-cycle cut-through · split-fetch",
            "Zca / Zcd / Zcb (65,536/65,536)",
            "Early-JAL & phantom-BPU filter",
        ],
        t, t["fe_head"], f'FE Glue {m["fg_kge"]:.2f} kGE · 590.0 MHz',
    )
    s += box(
        828, 108, 208, 134, "FetchQ & 2-Wide Decode",
        [
            "16-ent Decoupled Fetch Queue",
            "2-Wide RV64GC + RVA22/23 Dec",
            "5-bit BPU checkpoint ID",
            "RVV ops → mcause=2 (RVV_EN=0)",
        ],
        t, t["fe_head"], "FQ 1219.5 · Dec 675.7 MHz",
    )

    # Frontend arrows
    s.append(f'  <line x1="264" y1="172" x2="283" y2="172" stroke="{t["arrow"]}" stroke-width="2" marker-start="url(#arr-teal)" marker-end="url(#arr-teal)"/>')
    s.append(f'  <line x1="552" y1="172" x2="571" y2="172" stroke="{t["arrow"]}" stroke-width="2" marker-end="url(#arr-teal)"/>')
    s.append(f'  <line x1="806" y1="172" x2="825" y2="172" stroke="{t["arrow"]}" stroke-width="2" marker-end="url(#arr-teal)"/>')

    # ===== ZONE 2: OUT-OF-ORDER EXECUTION ENGINE =====
    s.append(f'  <rect x="24" y="270" width="1028" height="326" rx="14" fill="{t["ooo_bg"]}" stroke="{t["ooo_stroke"]}" stroke-width="1.4"/>')
    s.append(text(40, 288, "OUT-OF-ORDER ENGINE (RN / DS / IS / RF / EX / WB) · 5 SCALAR ISSUE PORTS", 10.8, t["ooo_head"], "700", mono=True))
    # RVV_EN=0 gate badge
    s.append(f'  <rect x="706" y="276" width="330" height="19" rx="9.5" fill="{t["warn_bg"]}" stroke="{t["warn_stroke"]}" stroke-width="1"/>')
    s.append(text(871, 288.8, "RVV_EN=0 (Slice-5 Gate · misa.V=0 · 0 RVV cells)", 9.4, t["warn_text"], "700", "middle", mono=True))

    # Top row of OoO (shifted down +10px to y=314 for clean Decode->Rename routing clearance)
    s += box(
        40, 314, 298, 114, "2-Wide Rename & 16 Checkpoints",
        [
            "Int SRAT/ARAT (73.63 kGE · 599.5 MHz)",
            "FP FRAT + 32 FL (64.89 kGE · 581.7 MHz)",
            "4-bank Striped Int Freelist (718.4 MHz)",
            "1-cycle SRAT / FRAT / GHR / RAS rollback",
        ],
        t, t["ooo_head"],
    )
    s += box(
        358, 314, 330, 114, "128-Entry ROB (2W Alloc / 2W Retire)",
        [
            "2-bank cold-payload offload (PC/inst LUTRAM)",
            "rob_dist-ordered oldest-exception tracker",
            "0-cycle dispatch auto-complete (NOP / JAL)",
            f'{m["rob_kge"]:.2f} kGE · {m["rob_fmax"]:.1f} MHz · 0 CPI err',
        ],
        t, t["ooo_head"],
    )
    s += box(
        708, 314, 328, 114, "Unified Physical Register Files",
        [
            "INT PRF: 160 × 64b (FPGA: LVT + 4-bank LUTRAM)",
            "FP PRF: 64 × 64b NaN-boxed (942.5 MHz)",
            "INT PRF 45nm: 618.67 kGE · 861.3 MHz",
            "7R4W scalar bypass + speculative M1 wakeup",
        ],
        t, t["ooo_head"],
    )

    # Down arrow from Decode to Rename with clean clearance below zone header (y=288) and above cards (y=314)
    s.append(f'  <path d="M932,242 L932,262 L648,262 L648,301 L189,301 L189,311" fill="none" stroke="{t["arrow"]}" stroke-width="2" marker-end="url(#arr-teal)"/>')
    s.append(f'  <line x1="338" y1="370" x2="355" y2="370" stroke="{t["arrow_alt"]}" stroke-width="2" marker-end="url(#arr-blue)"/>')
    s.append(f'  <line x1="688" y1="370" x2="705" y2="370" stroke="{t["arrow_alt"]}" stroke-width="2" marker-end="url(#arr-blue)"/>')

    # Distributed Issue Queues strip
    iqs = [
        (40, 444, 344, f'INT_IQ (40-ent) · {m["intiq_kge"]:.1f} kGE · {m["intiq_fmax"]:.1f} MHz', "P0/P1 symmetric · 1c ALU & 3c M1 load wakeup"),
        (402, 444, 328, f'MEM_IQ (32-ent) · {m["memiq_kge"]:.1f} kGE · {m["memiq_fmax"]:.1f} MHz', "Dual-AGU issue · 2c M1 load→AGU wakeup"),
        (748, 444, 288, "FP_IQ (16-ent) · 33.9 kGE · 820.3 MHz", "Age-matrix scalar FP scheduler → Port 4"),
    ]
    for ix, iy, iw, ititle, isub in iqs:
        s.append(f'  <rect x="{ix}" y="{iy}" width="{iw}" height="44" rx="8" fill="{t["card_bg"]}" stroke="{t["ooo_stroke"]}" stroke-width="1.3"/>')
        s.append(text(ix + 12, iy + 18, ititle, 11.2, t["ooo_head"], "700", mono=True))
        s.append(text(ix + 12, iy + 34, isub, 10.6, t["muted"], "500"))
        s.append(f'  <line x1="{ix + iw/2}" y1="428" x2="{ix + iw/2}" y2="442" stroke="{t["arrow_alt"]}" stroke-width="1.6" marker-end="url(#arr-blue)"/>')

    # 5 Scalar Execution Ports
    ports = [
        (40, 504, 212, "P0 · ALU0 / BRU0 / CSR", ["Zba / Zbb / Zbs / Zicond", "16-PMP · Sstc · mconfigptr", f'I2F · CSR {m["csr_fmax"]:.1f} MHz']),
        (264, 504, 224, "P1 · ALU1 / BRU1 / MUL / DIV", ["Zba / Zbb / Zbs / Zicond", "3-stg Booth MUL (689 MHz)", "CLZ Radix-4 DIV (513 MHz)"]),
        (500, 504, 136, "P2 · AGU0", ["64b KS / CARRY8", "Parallel Data PMP", "1,960.8 MHz"]),
        (648, 504, 136, "P3 · AGU1", ["64b KS / CARRY8", "Parallel Data PMP", "2 Loads / Cycle"]),
        (796, 504, 240, "P4 · Scalar FP Pipe", ["LZA FMA (516.8 MHz · 1.05M)", "Radix-4 FDIV / FSQRT (658 MHz)", "Retimed FCONV (570.5 MHz)"]),
    ]
    for px, py, pw, ptitle, plines in ports:
        s += box(px, py, pw, 80, ptitle, plines, t, t["ooo_head"], rx=8)

    # IQ to Port arrows
    s.append(f'  <line x1="146" y1="488" x2="146" y2="501" stroke="{t["arrow_alt"]}" stroke-width="1.6" marker-end="url(#arr-blue)"/>')
    s.append(f'  <line x1="350" y1="488" x2="350" y2="501" stroke="{t["arrow_alt"]}" stroke-width="1.6" marker-end="url(#arr-blue)"/>')
    s.append(f'  <line x1="566" y1="488" x2="566" y2="501" stroke="{t["arrow_alt"]}" stroke-width="1.6" marker-end="url(#arr-blue)"/>')
    s.append(f'  <line x1="712" y1="488" x2="712" y2="501" stroke="{t["arrow_alt"]}" stroke-width="1.6" marker-end="url(#arr-blue)"/>')
    s.append(f'  <line x1="916" y1="488" x2="916" y2="501" stroke="{t["arrow_alt"]}" stroke-width="1.6" marker-end="url(#arr-blue)"/>')

    # ===== ZONE 3: LSU, MMU & L1D =====
    s.append(f'  <rect x="24" y="612" width="1028" height="196" rx="14" fill="{t["lsu_bg"]}" stroke="{t["lsu_stroke"]}" stroke-width="1.4"/>')
    s.append(text(40, 633, "LSU, SV39 MMU & 16 KiB L1D (MEM) · 10 SYNC SRAMS", 10.8, t["lsu_head"], "700", mono=True))
    s.append(text(1036, 633, "DUAL-AGU PARALLEL 16-PMP", 10.2, t["lsu_head"], "700", "end", mono=True))

    s += box(
        40, 644, 310, 150, "Split LSU Queues & TRT",
        [
            "16-ent Load Queue + 16-ent Store Queue",
            "32-ent TRT (675.2 MHz) · SLF CAM",
            "S0/S1 speculative snoop replay",
            "15-cyc store-drain starvation watchdog",
            "Svpbmt NC/IO & Zicbom/Zicboz drain",
        ],
        t, t["lsu_head"], f'{m["lsuq_kge_256"]:.2f} kGE · {m["lsuq_fmax_256"]:.1f} MHz',
    )
    s += box(
        370, 644, 314, 150, "Dual-Port Sv39 MMU & 16-PMP",
        [
            "Dual-Port 64-ent DTLB (653.2 MHz)",
            "8-ent 2 MiB / 1 GiB Superpage CAM",
            "Coherent PMP-gated PTW (996.0 MHz)",
            "Dual-AGU parallel 16-entry G=0 PMP",
            "Priv 1.13 WARL-0 · Svinval · Svpbmt",
        ],
        t, t["lsu_head"], "DTLB 101.28 kGE · PTW 3.53 kGE",
    )
    s += box(
        704, 644, 332, 150, "16 KiB 4-Way VIPT L1D Cache",
        [
            "10 Sync SRAMs (2× Tag + 8× Data banks)",
            "4 MSHRs (round-robin arbiter) · 2 WBBs",
            "16-ent PMP-gated stride prefetcher",
            "AMO way-lock · M2 bypass retire · Zicboz",
            "Serialized Zicbom (clean/flush/inval)",
        ],
        t, t["lsu_head"], f'{m["l1d_kge_256"]:.2f} kGE · {m["l1d_fmax_256"]:.1f} / {m["l1d_fmax_2g"]:.1f} MHz 2G',
    )

    # AGU0/AGU1 down into LSU/MMU + internal LSU links
    s.append(f'  <line x1="568" y1="584" x2="568" y2="641" stroke="{t["arrow_amber"]}" stroke-width="2" marker-end="url(#arr-amber)"/>')
    s.append(f'  <line x1="716" y1="584" x2="716" y2="641" stroke="{t["arrow_amber"]}" stroke-width="2" marker-end="url(#arr-amber)"/>')
    s.append(f'  <line x1="350" y1="716" x2="367" y2="716" stroke="{t["arrow_amber"]}" stroke-width="2" marker-start="url(#arr-amber)" marker-end="url(#arr-amber)"/>')
    s.append(f'  <line x1="684" y1="716" x2="701" y2="716" stroke="{t["arrow_amber"]}" stroke-width="2" marker-start="url(#arr-amber)" marker-end="url(#arr-amber)"/>')

    # ===== ZONE 4: COHERENT L2 & PLATFORM SPINE =====
    s.append(f'  <rect x="1084" y="76" width="332" height="732" rx="14" fill="{t["soc_bg"]}" stroke="{t["soc_stroke"]}" stroke-width="1.4"/>')
    s.append(text(1100, 97, "COHERENT L2 & SOC (fursoy_s2_soc)", 11, t["soc_head"], "700", mono=True))
    s.append(text(1100, 114, "1→4 Harts · 4-VC MESI (VC0_RD/WR, VC1, VC2)", 10, t["muted"], "600", mono=True))

    s += box(
        1100, 126, 300, 186, "256 KiB Inclusive L2 & Directory",
        [
            "8-way · 512 sets × 64 B lines",
            "19× 1R1W Sync SRAMs (Tag/Dir/Data)",
            "8 DIR_MSHRs · 3-stage Directory Pipe",
            "Cross-hart SNOOP_GETS / GETM / INVAL",
            "Zicbom SRC_CBO_CLEAN / FLUSH",
            f'256M: {m["cmgr_kge_256"]:.2f} kGE · {m["cmgr_fmax_256"]:.1f} MHz',
        ],
        t, t["soc_head"], f'2 GiB: {m["cmgr_kge_2g"]:.2f} kGE · {m["cmgr_fmax_2g"]:.1f} MHz',
    )
    s += box(
        1100, 338, 300, 134, "Coherent VirtIO-blk MMIO v2",
        [
            "0x1000_1000 · PLIC IRQ 2",
            "64B-beat DMA · partial-line RMW",
            "Mandatory L1I inval on DMA writes",
            "QueueReady=0 drain · OOB reject",
        ],
        t, t["soc_head"], f'{m["vblk_kge_256"]:.2f} kGE · {m["vblk_fmax_256"]:.1f} / {m["vblk_fmax_2g"]:.1f} MHz 2G',
    )
    s += box(
        1100, 498, 300, 128, "512-Bit DRAM Port (Lockstep)",
        [
            "Local Sim Default: 256 MiB",
            "0x8000_0000 .. 0x8FFF_FFFF",
            "AWS F2 FPGA Locked: 2 GiB (S4-M4)",
            "0x8000_0000 .. 0xFFFF_FFFF (sh_ddr)",
        ],
        t, t["soc_head"], "is_dram_pa + AXI Bridge + ECC Scrub",
    )
    s += box(
        1100, 652, 300, 140, "4-Slave MMIO Xbar & Platform I/O",
        [
            "CLINT (0x0200_0000 · 608.6 MHz)",
            "PLIC (0x0C00_0000 · 31 IRQs · 674 MHz)",
            "16550A UART (16B RX FIFO · 950.6 MHz)",
            "MMIO Xbar (4.78 kGE · 746.3 MHz)",
        ],
        t, t["soc_head"], "Unmodified OpenSBI v1.5.1 + Linux 6.6.50",
    )

    # Core <-> Coherent L2 Spine Interconnects
    s.append(f'  <path d="M1052,172 L1097,172" fill="none" stroke="{t["arrow"]}" stroke-width="2.2" marker-start="url(#arr-teal)" marker-end="url(#arr-teal)"/>')
    s.append(f'  <path d="M1036,716 L1068,716 L1068,240 L1097,240" fill="none" stroke="{t["arrow"]}" stroke-width="2.2" marker-start="url(#arr-teal)" marker-end="url(#arr-teal)"/>')
    s.append(f'  <path d="M1052,754 L1097,754" fill="none" stroke="{t["arrow_amber"]}" stroke-width="1.8" marker-end="url(#arr-amber)"/>')
    # Vertical spine links
    s.append(f'  <line x1="1250" y1="312" x2="1250" y2="335" stroke="{t["arrow"]}" stroke-width="2" marker-start="url(#arr-teal)" marker-end="url(#arr-teal)"/>')
    s.append(f'  <line x1="1250" y1="472" x2="1250" y2="495" stroke="{t["arrow"]}" stroke-width="2" marker-start="url(#arr-teal)" marker-end="url(#arr-teal)"/>')
    s.append(f'  <line x1="1250" y1="626" x2="1250" y2="649" stroke="{t["arrow"]}" stroke-width="1.8" marker-start="url(#arr-teal)" marker-end="url(#arr-teal)"/>')

    # Footer Provenance Bar
    s.append(f'  <rect x="24" y="824" width="1392" height="36" rx="8" fill="{t["footer_bg"]}" stroke="{t["border"]}" stroke-width="1"/>')
    s.append(
        text(
            720, 846,
            f'Provenance: fursoy-cpu main @ 12bb81f (rtl_sha256: {m["rtl_sha_short"]}...) · Active RVV_EN=0 Core: {m["core_active_kge"]:,.2f} kGE ({m["core_incl_fg_kge"]:,.2f} kGE incl. FE glue) · Calibrated VU47P u_core: {m["u_core_luts_s4"]:,} LUTs',
            10.8, t["muted"], "600", "middle", mono=True,
        )
    )

    s.append("</svg>")
    return "\n".join(s)


def build_pipeline_evolution_svg(theme_name: str, m: dict) -> str:
    t = THEMES[theme_name]
    W, H = 1440, 832
    s = svg_header(
        W, H,
        "Fursoy Slice-4 12-Stage Decoupled Pipeline and v3.5-fpga to Slice-4 Architectural Evolution",
        t,
    )

    # Header
    s.append(text(28, 38, "Fursoy Slice-4 12-Stage Pipeline & v3.5-fpga → Slice-4 Architectural Evolution", 21, t["title"], "800"))
    s.append(
        text(
            28, 59,
            "Decoupled Fetch / 2-Wide OoO Execution · Speculative M1 Load Wakeup · 1-Cycle Checkpoint Recovery · Verified Milestone Deltas",
            11.5, t["subtitle"], "600", mono=True,
        )
    )

    # ===== TOP PANEL: 12-STAGE PIPELINE =====
    s.append(f'  <rect x="24" y="76" width="1392" height="394" rx="14" fill="{t["card_bg"]}" stroke="{t["border"]}" stroke-width="1.3"/>')
    s.append(text(40, 99, "12-STAGE DECOUPLED PIPELINE · fursoy_s1_core (SLICE-4)", 11.2, t["fe_head"], "700", mono=True))

    # Recovery arc across top from EX/CMT -> F0
    s.append(
        f'  <path d="M1238,144 L1238,116 L90,116 L90,141" fill="none" stroke="{t["arrow_rec"]}" stroke-width="2" stroke-dasharray="6,4" marker-end="url(#arr-rec)"/>'
    )
    s.append(f'  <rect x="385" y="104" width="550" height="22" rx="11" fill="{t["card_bg"]}" stroke="{t["arrow_rec"]}" stroke-width="1.1"/>')
    s.append(text(660, 118.8, "1-Cycle Checkpoint Recovery Redirect (16 Checkpoints: SRAT / FRAT / GHR / RAS)", 10.2, t["arrow_rec"], "700", "middle", mono=True))

    stages = [
        ("F0", "GenPC", "Next PC / uBTB", t["fe_head"], t["fe_bg"]),
        ("F1", "ITLB/BPU", "BTB · TAGE", t["fe_head"], t["fe_bg"]),
        ("F2", "L1I/PMP", "16K L1I · RAS", t["fe_head"], t["fe_bg"]),
        ("F3", "RVC Align", "8-hw · Zcb", t["fe_head"], t["fe_bg"]),
        ("F4", "FetchQ16", "16-ent Decoup", t["fe_head"], t["fe_bg"]),
        ("D0", "2W Dec", "RV64GC+RVA23", t["ooo_head"], t["ooo_bg"]),
        ("RN", "2W Ren", "SRAT / FRAT", t["ooo_head"], t["ooo_bg"]),
        ("DS", "2W Disp", "ROB128 · IQs", t["ooo_head"], t["ooo_bg"]),
        ("IS", "OoO Issue", "5 Scalar Ports", t["ooo_head"], t["ooo_bg"]),
        ("RF", "RegRead", "PRF160 / FP64", t["ooo_head"], t["ooo_bg"]),
        ("EX", "Execute", "ALU/BRU/MUL", t["ooo_head"], t["ooo_bg"]),
        ("WB/CMT", "2W Retire", "In-Order ROB", t["ret_head"], t["ret_bg"]),
    ]

    sx0 = 40
    sw = 102
    sgap = 12
    sy = 144
    sh = 76
    for idx, (code, name, detail, col, bg) in enumerate(stages):
        x = sx0 + idx * (sw + sgap)
        s.append(f'  <rect x="{x}" y="{sy}" width="{sw}" height="{sh}" rx="9" fill="{bg}" stroke="{col}" stroke-width="1.4"/>')
        s.append(text(x + sw / 2, sy + 22, code, 12.5, col, "800", "middle", mono=True))
        s.append(text(x + sw / 2, sy + 42, name, 12, t["title"], "700", "middle"))
        s.append(text(x + sw / 2, sy + 60, detail, 9.6, t["muted"], "600", "middle"))
        if idx < len(stages) - 1:
            ax1 = x + sw
            ax2 = x + sw + sgap - 2
            s.append(f'  <line x1="{ax1}" y1="{sy + sh/2}" x2="{ax2}" y2="{sy + sh/2}" stroke="{t["arrow"]}" stroke-width="1.8" marker-end="url(#arr-teal)"/>')

    # Parallel Execution Lanes beneath IS -> WB/CMT
    s.append(text(40, 246, "PARALLEL EXECUTION LANES & SPECULATIVE WAKEUP BYPASSES", 10.5, t["muted"], "700", mono=True))

    # Lane A: Integer & Branch (P0 / P1)
    ly1 = 258
    s.append(f'  <rect x="40" y="{ly1}" width="1360" height="48" rx="9" fill="{t["ooo_bg"]}" stroke="{t["ooo_stroke"]}" stroke-width="1"/>')
    s.append(text(56, ly1 + 28, "INT / BR (P0 & P1)", 11, t["ooo_head"], "700", mono=True))
    lane1_boxes = [
        (225, 175, "IntIQ (40-ent)"),
        (428, 175, "Int PRF 160 / Bypass"),
        (631, 315, "ALU0/1 · BRU0/1 · Zbs/Zicond · 3c MUL · DIV"),
        (974, 175, "WB / ROB Complete"),
        (1177, 206, "1c ALU / 3c MUL Wakeup → IS"),
    ]
    for bx, bw, blbl in lane1_boxes:
        is_pill = (bx == 1177)
        fill = t["pill_bg"] if is_pill else t["card_bg"]
        stroke = t["pill_stroke"] if is_pill else t["ooo_stroke"]
        tc = t["pill_text"] if is_pill else t["title"]
        s.append(f'  <rect x="{bx}" y="{ly1 + 9}" width="{bw}" height="30" rx="6" fill="{fill}" stroke="{stroke}" stroke-width="1.1"/>')
        s.append(text(bx + bw / 2, ly1 + 28, blbl, 10.6, tc, "700", "middle", mono=is_pill))
    for x1, x2 in [(400, 425), (603, 628), (946, 971)]:
        s.append(f'  <line x1="{x1}" y1="{ly1 + 24}" x2="{x2}" y2="{ly1 + 24}" stroke="{t["arrow_alt"]}" stroke-width="1.8" marker-end="url(#arr-blue)"/>')

    # Lane B: Load / Store (P2 & P3)
    ly2 = 316
    s.append(f'  <rect x="40" y="{ly2}" width="1360" height="78" rx="9" fill="{t["lsu_bg"]}" stroke="{t["lsu_stroke"]}" stroke-width="1"/>')
    s.append(text(56, ly2 + 27, "LOAD / STORE (P2/P3)", 11, t["lsu_head"], "700", mono=True))
    s.append(text(56, ly2 + 44, "2 Loads / Cyc", 10, t["muted"], "600", mono=True))
    lane2_boxes = [
        (225, 160, "MemIQ (32-ent)"),
        (408, 224, "AGU0/1 · Dual-DTLB · Dual-PMP"),
        (655, 198, "L1D M1 (Tag/Data SRAM)"),
        (876, 218, "L1D M2 (Tag Match / Bypass)"),
        (1117, 266, "WB / Same-Cycle M2 Bypass Retire"),
    ]
    for bx, bw, blbl in lane2_boxes:
        s.append(f'  <rect x="{bx}" y="{ly2 + 10}" width="{bw}" height="30" rx="6" fill="{t["card_bg"]}" stroke="{t["lsu_stroke"]}" stroke-width="1.1"/>')
        s.append(text(bx + bw / 2, ly2 + 29, blbl, 10.6, t["title"], "700", "middle"))
    for x1, x2 in [(385, 405), (632, 652), (853, 873), (1094, 1114)]:
        s.append(f'  <line x1="{x1}" y1="{ly2 + 25}" x2="{x2}" y2="{ly2 + 25}" stroke="{t["arrow_amber"]}" stroke-width="1.8" marker-end="url(#arr-amber)"/>')
    # Speculative M1 load-wakeup bypass arrow beneath Lane B boxes with clean opaque label pill
    s.append(
        f'  <path d="M754,{ly2 + 40} L754,{ly2 + 60} L305,{ly2 + 60} L305,{ly2 + 43}" fill="none" stroke="{t["arrow"]}" stroke-width="1.8" stroke-dasharray="5,3" marker-end="url(#arr-teal)"/>'
    )
    s.append(f'  <rect x="330" y="{ly2 + 49}" width="626" height="20" rx="10" fill="{t["pill_bg"]}" stroke="{t["pill_stroke"]}" stroke-width="0.9"/>')
    s.append(
        text(643, ly2 + 62.5, "Speculative M1 Load Wakeup: 2-cyc → MemIQ (AGU pointer-chase) · 3-cyc → IntIQ (hit-verified)", 9.6, t["pill_text"], "700", "middle", mono=True)
    )

    # Lane C: Scalar FP (P4)
    ly3 = 404
    s.append(f'  <rect x="40" y="{ly3}" width="1360" height="48" rx="9" fill="{t["soc_bg"]}" stroke="{t["soc_stroke"]}" stroke-width="1"/>')
    s.append(text(56, ly3 + 28, "SCALAR FP (P4)", 11, t["soc_head"], "700", mono=True))
    lane3_boxes = [
        (225, 175, "FPIQ (16-ent)"),
        (428, 175, "FP PRF (64 × 64b)"),
        (631, 315, "Pipelined LZA FMA · Radix-4 FDIV/FSQRT · FCONV"),
        (974, 175, "WB / ROB Complete"),
        (1177, 206, "1.05M FMA Vec · 0 Mismatches"),
    ]
    for bx, bw, blbl in lane3_boxes:
        is_pill = (bx == 1177)
        fill = t["pill_bg"] if is_pill else t["card_bg"]
        stroke = t["pill_stroke"] if is_pill else t["soc_stroke"]
        tc = t["pill_text"] if is_pill else t["title"]
        s.append(f'  <rect x="{bx}" y="{ly3 + 9}" width="{bw}" height="30" rx="6" fill="{fill}" stroke="{stroke}" stroke-width="1.1"/>')
        s.append(text(bx + bw / 2, ly3 + 28, blbl, 10.6, tc, "700", "middle", mono=is_pill))
    for x1, x2 in [(400, 425), (603, 628), (946, 971)]:
        s.append(f'  <line x1="{x1}" y1="{ly3 + 24}" x2="{x2}" y2="{ly3 + 24}" stroke="{t["arrow"]}" stroke-width="1.8" marker-end="url(#arr-teal)"/>')

    # ===== BOTTOM PANEL: v3.5-fpga vs SLICE-4 ARCHITECTURAL LEAP =====
    s.append(f'  <rect x="24" y="488" width="1392" height="286" rx="14" fill="{t["card_bg"]}" stroke="{t["border"]}" stroke-width="1.3"/>')
    s.append(text(40, 512, "ARCHITECTURAL EVOLUTION · v3.5-fpga SILICON BASELINE (414f3bb) → SLICE-4 CLOSURE (12bb81f)", 11.2, t["title"], "800", mono=True))

    # Dual transparent status pills
    s.append(f'  <rect x="40" y="524" width="668" height="28" rx="8" fill="{t["status_v35_bg"]}" stroke="{t["pill_stroke"]}" stroke-width="1"/>')
    s.append(
        text(
            374, 542,
            f'v3.5-fpga (414f3bb): LIVE AWS EC2 F2 SILICON · agfi-080dbac8d7494f4a5 · VU47P @ 25 MHz · {m["soak_cycles_b"]:.2f}B-cyc Soak',
            9.7, t["status_v35_text"], "700", "middle", mono=True,
        )
    )
    s.append(f'  <rect x="722" y="524" width="678" height="28" rx="8" fill="{t["status_s4_bg"]}" stroke="{t["ooo_stroke"]}" stroke-width="1"/>')
    s.append(
        text(
            1061, 542,
            "Slice-4 (12bb81f): $0.00 LOCAL RTL / 45nm OpenSTA / RISCOF 376 / RVWMO VERIFIED · S4-M5 F2 Rebuild Deferred",
            9.7, t["status_s4_text"], "700", "middle", mono=True,
        )
    )

    # 4 Comparison Cards
    cw = 326
    ch = 192
    cy = 566
    cgap = 18

    # Card 1: VU47P Core LUTs
    cx = 40
    lut_drop_pct = (1.0 - m["u_core_luts_s4"] / m["u_core_luts_v35"]) * 100.0
    s.append(f'  <rect x="{cx}" y="{cy}" width="{cw}" height="{ch}" rx="11" fill="{t["bg"]}" stroke="{t["card_stroke"]}" stroke-width="1.2"/>')
    s.append(text(cx + 16, cy + 24, "VU47P u_core LUTs", 13.5, t["title"], "800"))
    s.append(f'  <rect x="{cx + 210}" y="{cy + 10}" width="102" height="22" rx="11" fill="{t["delta_bg"]}" stroke="{t["delta_stroke"]}" stroke-width="1"/>')
    s.append(text(cx + 261, cy + 24.5, f"-{lut_drop_pct:.1f}% LUTs", 10.5, t["delta_text"], "800", "middle", mono=True))
    # Bar v3.5
    s.append(text(cx + 16, cy + 56, f'v3.5-fpga (post-route): {m["u_core_luts_v35"]:,}', 11, t["muted"], "600", mono=True))
    s.append(f'  <rect x="{cx + 16}" y="{cy + 64}" width="294" height="14" rx="5" fill="{t["bar_track"]}"/>')
    s.append(f'  <rect x="{cx + 16}" y="{cy + 64}" width="294" height="14" rx="5" fill="{t["bar_v35"]}"/>')
    # Bar S4
    w_s4 = int(294 * m["u_core_luts_s4"] / m["u_core_luts_v35"])
    s.append(text(cx + 16, cy + 102, f'Slice-4 (cal. proxy):   {m["u_core_luts_s4"]:,}', 11, t["title"], "700", mono=True))
    s.append(f'  <rect x="{cx + 16}" y="{cy + 110}" width="294" height="14" rx="5" fill="{t["bar_track"]}"/>')
    s.append(f'  <rect x="{cx + 16}" y="{cy + 110}" width="{w_s4}" height="14" rx="5" fill="{t["bar_s4"]}"/>')
    s.append(text(cx + 16, cy + 152, "RVV_EN=0 full pruning · ROB 2-bank LUTRAM", 10.8, t["muted"], "500"))
    s.append(text(cx + 16, cy + 170, "PRF 4-bank LVT · 3,500 below 290k target", 10.8, t["muted"], "500"))

    # Card 2: RVC CoreMark & Embench-IoT
    cx += cw + cgap
    cm_up = (m["cm_rvc_s4"] / m["cm_rvc_v35"] - 1.0) * 100.0
    emb_up = (m["emb_rvc_s4"] / m["emb_rvc_v35"] - 1.0) * 100.0
    s.append(f'  <rect x="{cx}" y="{cy}" width="{cw}" height="{ch}" rx="11" fill="{t["bg"]}" stroke="{t["card_stroke"]}" stroke-width="1.2"/>')
    s.append(text(cx + 16, cy + 24, "RVC IPC & CoreMark", 13.5, t["title"], "800"))
    s.append(f'  <rect x="{cx + 216}" y="{cy + 10}" width="96" height="22" rx="11" fill="{t["delta_bg"]}" stroke="{t["delta_stroke"]}" stroke-width="1"/>')
    s.append(text(cx + 264, cy + 24.5, f"+{cm_up:.2f}% CM", 10.5, t["delta_text"], "800", "middle", mono=True))
    # CoreMark bars (max 5.5)
    s.append(text(cx + 16, cy + 54, f'CoreMark RVC -O3: {m["cm_rvc_v35"]:.4f} → {m["cm_rvc_s4"]:.4f}', 10.6, t["title"], "700", mono=True))
    s.append(f'  <rect x="{cx + 16}" y="{cy + 62}" width="294" height="10" rx="4" fill="{t["bar_track"]}"/>')
    s.append(f'  <rect x="{cx + 16}" y="{cy + 62}" width="{int(294*m["cm_rvc_v35"]/5.5)}" height="10" rx="4" fill="{t["bar_v35"]}"/>')
    s.append(f'  <rect x="{cx + 16}" y="{cy + 76}" width="294" height="10" rx="4" fill="{t["bar_track"]}"/>')
    s.append(f'  <rect x="{cx + 16}" y="{cy + 76}" width="{int(294*m["cm_rvc_s4"]/5.5)}" height="10" rx="4" fill="{t["bar_s4"]}"/>')
    # Embench bars (max 1.8)
    s.append(text(cx + 16, cy + 108, f'Embench-19 RVC:   {m["emb_rvc_v35"]:.4f} → {m["emb_rvc_s4"]:.4f}', 10.6, t["title"], "700", mono=True))
    s.append(f'  <rect x="{cx + 16}" y="{cy + 116}" width="294" height="10" rx="4" fill="{t["bar_track"]}"/>')
    s.append(f'  <rect x="{cx + 16}" y="{cy + 116}" width="{int(294*m["emb_rvc_v35"]/1.8)}" height="10" rx="4" fill="{t["bar_v35"]}"/>')
    s.append(f'  <rect x="{cx + 16}" y="{cy + 130}" width="294" height="10" rx="4" fill="{t["bar_track"]}"/>')
    s.append(f'  <rect x="{cx + 16}" y="{cy + 130}" width="{int(294*m["emb_rvc_s4"]/1.8)}" height="10" rx="4" fill="{t["bar_s4_alt"]}"/>')
    s.append(text(cx + 16, cy + 160, f'101.00% CoreMark & 100.19% Embench RVC parity', 10.5, t["muted"], "600"))
    s.append(text(cx + 16, cy + 176, f'Embench RVC +{emb_up:.2f}% · 0 CPI conservation errors', 10.5, t["muted"], "500"))

    # Card 3: ISA & Compliance
    cx += cw + cgap
    s.append(f'  <rect x="{cx}" y="{cy}" width="{cw}" height="{ch}" rx="11" fill="{t["bg"]}" stroke="{t["card_stroke"]}" stroke-width="1.2"/>')
    s.append(text(cx + 16, cy + 24, "ISA & RISCOF Compliance", 13.5, t["title"], "800"))
    s.append(f'  <rect x="{cx + 224}" y="{cy + 10}" width="88" height="22" rx="11" fill="{t["delta_bg"]}" stroke="{t["delta_stroke"]}" stroke-width="1"/>')
    s.append(text(cx + 268, cy + 24.5, f'{m["riscof_s4"]}/{m["riscof_s4"]}', 10.5, t["delta_text"], "800", "middle", mono=True))
    s.append(text(cx + 16, cy + 56, "v3.5-fpga:  352 / 352 RISCOF (RV64GC)", 11, t["muted"], "600", mono=True))
    s.append(text(cx + 16, cy + 78, f'Slice-4:    {m["riscof_s4"]} / {m["riscof_s4"]} RISCOF (100%, 0 fail)', 11, t["title"], "700", mono=True))
    s.append(text(cx + 16, cy + 108, "+8 Mandatory Scalar RVA22/23 Extensions:", 11, t["fe_head"], "700"))
    s.append(text(cx + 16, cy + 128, "Zbs · Zicond · Zcb · Zihintpause", 11, t["text"], "600", mono=True))
    s.append(text(cx + 16, cy + 147, "Zicbom · Zicbop · Svpbmt · Svinval", 11, t["text"], "600", mono=True))
    s.append(text(cx + 16, cy + 170, "+ mconfigptr (0xF15) & Priv 1.13 PMP WARL-0", 10.6, t["muted"], "500"))

    # Card 4: FPGA DRAM & 45nm OpenSTA
    cx += cw + cgap
    s.append(f'  <rect x="{cx}" y="{cy}" width="{cw}" height="{ch}" rx="11" fill="{t["bg"]}" stroke="{t["card_stroke"]}" stroke-width="1.2"/>')
    s.append(text(cx + 16, cy + 24, "FPGA DRAM & 45nm STA", 13.5, t["title"], "800"))
    s.append(f'  <rect x="{cx + 226}" y="{cy + 10}" width="86" height="22" rx="11" fill="{t["delta_bg"]}" stroke="{t["delta_stroke"]}" stroke-width="1"/>')
    s.append(text(cx + 269, cy + 24.5, "8× DRAM", 10.5, t["delta_text"], "800", "middle", mono=True))
    s.append(text(cx + 16, cy + 56, "v3.5-fpga:  256 MiB FPGA DRAM", 11, t["muted"], "600", mono=True))
    s.append(text(cx + 16, cy + 78, "Slice-4:    2 GiB FPGA DRAM (S4-M4)", 11, t["title"], "700", mono=True))
    s.append(text(cx + 16, cy + 104, "Lockstep is_dram_pa + AXI bridge + ECC scrub", 10.6, t["muted"], "500"))
    s.append(text(cx + 16, cy + 132, "45/45 (256M) + 5/5 (2G) >= 500 MHz STA", 10.8, t["fe_head"], "700", mono=True))
    s.append(text(cx + 16, cy + 153, f'Core 38-leaf: 3,491.99 → {m["core_active_kge"]:,.2f} kGE', 10.6, t["text"], "600", mono=True))
    s.append(text(cx + 16, cy + 172, "0 W1216/W441 · 256 MiB local sim default", 10.6, t["muted"], "500"))

    # Footer Provenance Bar
    s.append(f'  <rect x="24" y="786" width="1392" height="32" rx="8" fill="{t["footer_bg"]}" stroke="{t["border"]}" stroke-width="1"/>')
    s.append(
        text(
            720, 806,
            f'Authoritative sources: results/s4-m4-issues-35-37-closeout.json (rtl_sha256: {m["rtl_sha_short"]}...), s4-m2-closeout.json, s35-m3-closeout.json, s35-m5-closeout.json',
            10.5, t["muted"], "600", "middle", mono=True,
        )
    )

    s.append("</svg>")
    return "\n".join(s)


def main() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    metrics = load_verified_metrics()
    outputs = []
    for theme in ("light", "dark"):
        p1 = OUT_DIR / f"fursoy_s4_microarch-{theme}.svg"
        svg1 = build_microarch_svg(theme, metrics)
        ET.fromstring(svg1)  # XML validation gate
        p1.write_text(svg1 + "\n", encoding="utf-8")
        outputs.append(p1)

        p2 = OUT_DIR / f"fursoy_s4_pipeline_evolution-{theme}.svg"
        svg2 = build_pipeline_evolution_svg(theme, metrics)
        ET.fromstring(svg2)  # XML validation gate
        p2.write_text(svg2 + "\n", encoding="utf-8")
        outputs.append(p2)

    for p in outputs:
        print(f"Wrote & XML-validated: {p.relative_to(REPO)} ({p.stat().st_size:,} bytes)")


if __name__ == "__main__":
    main()
