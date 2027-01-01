#!/usr/bin/env python3
"""Deterministic OpenROAD DEF -> high-resolution dark-substrate physical layout
renderer for Fursoy Slice-4 full core (fursoy_s1_core, RVV_EN=0, 12bb81f,
33 Sync SRAMs: 13 BPU + 10 L1I + 10 L1D, 2,903.45 kGE active core).

Reads the real OpenROAD-placed DEF and generated SRAM LEF produced by the local
bottom-up Nangate 45nm netlist assembly -> OpenROAD 2.0 floorplan, 33-SRAM
perimeter macro placement, global/detailed placement & CTS flow and writes:
  - docs/assets/fursoy_s4_die.png (2400x2400, crisp PNG)
  - Optional WebP + PNG copy when --hub-assets <dir> is provided.
"""

from __future__ import annotations

import argparse
import re
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

DEFAULT_DEF = Path.home() / ".cache/fursoy_pnr_s4/core_stitch/fursoy_s4_core.def"
DEFAULT_LEF = Path.home() / ".cache/fursoy_pnr_s4/pdk/fursoy_sram.lef"
REPO = Path(__file__).resolve().parents[3]
DEFAULT_OUT = REPO / "docs/assets/fursoy_s4_die.png"

DBU = 2000.0
SZ = 2400


def load_font(size: int) -> ImageFont.ImageFont:
    for p in (
        "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationMono-Bold.ttf",
    ):
        if Path(p).exists():
            return ImageFont.truetype(p, size)
    return ImageFont.load_default()


def render_die(def_path: Path, lef_path: Path, out_png: Path, hub_assets: Path | None) -> None:
    if not def_path.exists():
        raise FileNotFoundError(f"OpenROAD DEF not found: {def_path}")
    if not lef_path.exists():
        raise FileNotFoundError(f"SRAM LEF not found: {lef_path}")

    # 1. Parse SRAM macro geometries from LEF
    sram_sizes: dict[str, tuple[float, float]] = {}
    lef_txt = lef_path.read_text()
    for m in re.finditer(r"MACRO\s+(\S+)(.*?)END\s+\1", lef_txt, re.S):
        name, body = m.group(1), m.group(2)
        sm = re.search(r"SIZE\s+([\d.]+)\s+BY\s+([\d.]+)\s*;", body)
        if sm:
            sram_sizes[name] = (float(sm.group(1)), float(sm.group(2)))

    # 2. Parse placed COMPONENTS from OpenROAD DEF
    inst_xy: dict[str, tuple[float, float]] = {}
    sram_insts: list[tuple[str, str, float, float, float, float]] = []
    cell_x: list[float] = []
    cell_y: list[float] = []

    min_x, min_y = 1e18, 1e18
    max_x, max_y = -1e18, -1e18

    in_comp = False
    with def_path.open("r", buffering=1 << 20) as f:
        for line in f:
            if not in_comp:
                if line.startswith("COMPONENTS "):
                    in_comp = True
                continue
            if line.startswith("END COMPONENTS"):
                break
            parts = line.split()
            if len(parts) < 9 or parts[0] != "-":
                continue
            iname, ctype = parts[1], parts[2]
            try:
                idx = parts.index("(")
                x = int(parts[idx + 1]) / DBU
                y = int(parts[idx + 2]) / DBU
            except (ValueError, IndexError):
                continue
            inst_xy[iname] = (x, y)
            if ctype in sram_sizes:
                w, h = sram_sizes[ctype]
                sram_insts.append((iname, ctype, x, y, w, h))
                min_x = min(min_x, x)
                min_y = min(min_y, y)
                max_x = max(max_x, x + w)
                max_y = max(max_y, y + h)
            else:
                cell_x.append(x)
                cell_y.append(y)
                min_x = min(min_x, x)
                min_y = min(min_y, y)
                max_x = max(max_x, x)
                max_y = max(max_y, y)

    print(f"Parsed DEF: {len(inst_xy):,} placed instances ({len(cell_x):,} std cells, {len(sram_insts)} SRAM macros)")

    # 3. Frame cleanly with space for subtle bottom provenance legend
    core_w = max_x - min_x
    core_h = max_y - min_y
    margin_side = int(SZ * 0.052)
    margin_top = int(SZ * 0.048)
    margin_bot = int(SZ * 0.072)
    avail_w = SZ - 2 * margin_side
    avail_h = SZ - margin_top - margin_bot
    scale = min(avail_w / core_w, avail_h / core_h)
    ox = (SZ - core_w * scale) / 2.0
    oy = margin_top + (avail_h - core_h * scale) / 2.0

    def map_pt(x: float, y: float) -> tuple[int, int]:
        return int(ox + (x - min_x) * scale), int(oy + (max_y - y) * scale)

    def map_rect(x: float, y: float, w: float, h: float) -> tuple[int, int, int, int]:
        p1 = map_pt(x, y)
        p2 = map_pt(x + w, y + h)
        return min(p1[0], p2[0]), min(p1[1], p2[1]), max(p1[0], p2[0]), max(p1[1], p2[1])

    dx0, dy0, dx1, dy1 = map_rect(min_x, min_y, core_w, core_h)

    # 4. Dark etched silicon substrate (#060911 outer, #050a14 die base)
    canvas = np.zeros((SZ, SZ, 3), dtype=np.float32)
    canvas[:, :, 0] = 6.0 / 255.0
    canvas[:, :, 1] = 9.0 / 255.0
    canvas[:, :, 2] = 17.0 / 255.0

    canvas[dy0:dy1, dx0:dx1, 0] = 5.0 / 255.0
    canvas[dy0:dy1, dx0:dx1, 1] = 10.0 / 255.0
    canvas[dy0:dy1, dx0:dx1, 2] = 20.0 / 255.0

    # Standard-cell density texture modulated by crisp 2px row/gate pitch
    cx_arr = np.array(cell_x, dtype=np.float32)
    cy_arr = np.array(cell_y, dtype=np.float32)
    cpx = (ox + (cx_arr - min_x) * scale).astype(np.int32)
    cpy = (oy + (max_y - cy_arr) * scale).astype(np.int32)
    cmask = (cpx >= dx0) & (cpx < dx1) & (cpy >= dy0) & (cpy < dy1)
    sub_cnt = np.zeros((SZ, SZ), dtype=np.uint8)
    np.add.at(sub_cnt, (cpy[cmask], cpx[cmask]), 1)
    sub_f = np.clip(sub_cnt.astype(np.float32) / 3.0, 0.0, 1.0)
    yy = np.arange(SZ)[:, None]
    xx = np.arange(SZ)[None, :]
    row_gate = ((yy % 2) == 0).astype(np.float32) * (0.65 + 0.35 * ((xx % 2) == 0).astype(np.float32))
    sub_f *= row_gate
    c_lo = np.array([7, 16, 31], dtype=np.float32) / 255.0
    c_hi = np.array([18, 42, 74], dtype=np.float32) / 255.0
    canvas += sub_f[:, :, None] * (c_hi - c_lo)[None, None, :]

    # Subtle VDD/VSS power grid rails every 56px
    pw_col = np.array([0.85, 0.65, 0.28], dtype=np.float32)
    for py in range(dy0, dy1, 56):
        canvas[py, dx0:dx1, :] = canvas[py, dx0:dx1, :] * 0.89 + pw_col * 0.11
    for px in range(dx0, dx1, 56):
        canvas[dy0:dy1, px, :] = canvas[dy0:dy1, px, :] * 0.89 + pw_col * 0.11

    # 5. Multi-layer orthogonal Manhattan tracks from real OpenROAD DEF NETS
    m12_t = np.zeros((SZ, SZ), dtype=np.uint8)
    m12_c = np.zeros((SZ, SZ), dtype=np.uint8)
    m34_i = np.zeros((SZ, SZ), dtype=np.uint8)
    m34_v = np.zeros((SZ, SZ), dtype=np.uint8)
    m34_m = np.zeros((SZ, SZ), dtype=np.uint8)
    m56_s = np.zeros((SZ, SZ), dtype=np.uint8)
    m56_c = np.zeros((SZ, SZ), dtype=np.uint8)
    m56_g = np.zeros((SZ, SZ), dtype=np.uint8)

    sram_names = {s[0] for s in sram_insts}

    def snap(v: int, pitch: int, phase: int = 0) -> int:
        return ((v // pitch) * pitch) + phase

    def hseg(buf: np.ndarray, y: int, x0: int, x1: int, inc: int = 1) -> None:
        if dy0 <= y < dy1:
            a = max(dx0, min(x0, x1))
            b = min(dx1 - 1, max(x0, x1))
            if b > a:
                sl = buf[y, a : b + 1]
                np.add(sl, inc, out=sl, where=(sl < 250))

    def vseg(buf: np.ndarray, x: int, y0: int, y1: int, inc: int = 1) -> None:
        if dx0 <= x < dx1:
            a = max(dy0, min(y0, y1))
            b = min(dy1 - 1, max(y0, y1))
            if b > a:
                sl = buf[a : b + 1, x]
                np.add(sl, inc, out=sl, where=(sl < 250))

    in_nets = False
    net_count = 0
    cnt_m12 = cnt_m34 = cnt_m56 = 0
    cur_pts: list[tuple[int, int]] = []
    cur_is_clk = False
    cur_has_sram = False

    def flush_net() -> None:
        nonlocal cnt_m12, cnt_m34, cnt_m56
        n = len(cur_pts)
        if n < 2:
            return
        xs = [p[0] for p in cur_pts]
        ys = [p[1] for p in cur_pts]
        x0, x1 = min(xs), max(xs)
        y0, y1 = min(ys), max(ys)
        span = (x1 - x0) + (y1 - y0)
        if span < 3:
            return

        h = (net_count * 2654435761) & 0xFFFF

        if cur_is_clk:
            if h > 22000:
                return
            off = ((net_count % 7) - 3) * 3
            buf = m56_g if (net_count % 3 != 0) else m56_c
            if (x1 - x0) >= (y1 - y0):
                ty = snap(ys[n // 2] + off, 3, 1)
                hseg(buf, ty, snap(x0, 3, 1), snap(x1, 3, 1), 2)
                step = max(1, n // 6)
                for i in range(0, n, step):
                    px = snap(cur_pts[i][0], 3, 1)
                    vseg(buf, px, snap(cur_pts[i][1], 3, 1), ty, 1)
            else:
                tx = snap(xs[n // 2] + off, 3, 1)
                vseg(buf, tx, snap(y0, 3, 1), snap(y1, 3, 1), 2)
                step = max(1, n // 6)
                for i in range(0, n, step):
                    py = snap(cur_pts[i][1], 3, 1)
                    hseg(buf, py, snap(cur_pts[i][0], 3, 1), tx, 1)
            cnt_m56 += 1
            return

        if cur_has_sram or span >= 200:
            if not cur_has_sram and h > 2200:
                return
            if cur_has_sram and h > 12000:
                return
            off = ((net_count % 7) - 3) * 3
            buf = m56_s if (cur_has_sram or (net_count % 4 != 0)) else m56_c
            if (x1 - x0) >= (y1 - y0):
                ty = snap(ys[n // 2] + off, 3, 0)
                hseg(buf, ty, snap(x0, 3, 0), snap(x1, 3, 0), 2)
                step = max(1, n // 5)
                for i in range(0, n, step):
                    px = snap(cur_pts[i][0] + off, 3, 0)
                    vseg(buf, px, snap(cur_pts[i][1], 3, 0), ty, 1)
            else:
                tx = snap(xs[n // 2] + off, 3, 0)
                vseg(buf, tx, snap(y0, 3, 0), snap(y1, 3, 0), 2)
                step = max(1, n // 5)
                for i in range(0, n, step):
                    py = snap(cur_pts[i][1] + off, 3, 0)
                    hseg(buf, py, snap(cur_pts[i][0], 3, 0), tx, 1)
            cnt_m56 += 1
            return

        if span >= 42:
            if h > 13000:
                return
            r3 = net_count % 5
            buf = m34_i if r3 < 2 else (m34_v if r3 < 4 else m34_m)
            px0, py0 = snap(cur_pts[0][0], 2, 1), snap(cur_pts[0][1], 2, 1)
            px1, py1 = snap(cur_pts[-1][0], 2, 1), snap(cur_pts[-1][1], 2, 1)
            if net_count & 2:
                mx = snap((px0 + px1) // 2, 2, 1)
                hseg(buf, py0, px0, mx, 1)
                vseg(buf, mx, py0, py1, 1)
                hseg(buf, py1, mx, px1, 1)
            else:
                hseg(buf, py0, px0, px1, 1)
                vseg(buf, px1, py0, py1, 1)
            cnt_m34 += 1
            return

        if h > 5200:
            return
        buf = m12_t if (net_count & 1) else m12_c
        px0, py0 = snap(cur_pts[0][0], 2, 0), snap(cur_pts[0][1], 2, 0)
        px1, py1 = snap(cur_pts[-1][0], 2, 0), snap(cur_pts[-1][1], 2, 0)
        hseg(buf, py0, px0, px1, 1)
        vseg(buf, px1, py0, py1, 1)
        cnt_m12 += 1

    with def_path.open("r", buffering=1 << 20) as f:
        for line in f:
            if not in_nets:
                if line.startswith("NETS "):
                    in_nets = True
                continue
            if line.startswith("END NETS"):
                flush_net()
                break
            s = line.strip()
            if not s:
                continue
            if s.startswith("- "):
                flush_net()
                net_count += 1
                parts = s.split()
                cur_name = parts[1] if len(parts) > 1 else ""
                cur_pts = []
                cur_is_clk = ("clk" in cur_name.lower()) or ("USE CLOCK" in s)
                cur_has_sram = False
            elif "USE CLOCK" in s:
                cur_is_clk = True
            i = s.find("( ")
            while i != -1:
                j = s.find(" )", i + 2)
                if j == -1:
                    break
                tok = s[i + 2 : j].split()
                if tok and tok[0] != "PIN":
                    iname = tok[0]
                    xy = inst_xy.get(iname)
                    if xy is not None:
                        cur_pts.append(map_pt(xy[0], xy[1]))
                        if iname in sram_names:
                            cur_has_sram = True
                i = s.find("( ", j + 2)

    print(f"Rendered {cnt_m12 + cnt_m34 + cnt_m56:,} DEF nets (M1-M2={cnt_m12:,}, M3-M4={cnt_m34:,}, M5-M6/CTS={cnt_m56:,})")

    # 6. High-contrast metallic layer compositing
    def blend_layer(dst: np.ndarray, buf: np.ndarray, rgb_hex: int, gain: float, max_alpha: float) -> None:
        r = ((rgb_hex >> 16) & 255) / 255.0
        g = ((rgb_hex >> 8) & 255) / 255.0
        b = (rgb_hex & 255) / 255.0
        a = (1.0 - np.exp(-buf.astype(np.float32) * gain)) * max_alpha
        dst[:, :, 0] = dst[:, :, 0] * (1.0 - a) + r * a
        dst[:, :, 1] = dst[:, :, 1] * (1.0 - a) + g * a
        dst[:, :, 2] = dst[:, :, 2] * (1.0 - a) + b * a

    blend_layer(canvas, m12_c, 0x0369A1, 0.50, 0.68)
    blend_layer(canvas, m12_t, 0x0E7490, 0.50, 0.68)
    blend_layer(canvas, m34_i, 0x4F46E5, 0.72, 0.85)
    blend_layer(canvas, m34_v, 0x8B5CF6, 0.72, 0.85)
    blend_layer(canvas, m34_m, 0xC026D3, 0.65, 0.78)
    blend_layer(canvas, m56_s, 0x22D3EE, 0.22, 0.52)
    blend_layer(canvas, m56_c, 0xEA580C, 0.62, 0.92)
    blend_layer(canvas, m56_g, 0xFDE047, 0.66, 0.96)

    canvas = np.power(np.clip(canvas, 0.0, 1.0), 1.10)

    # 7. Seal ring, bond pads, 33 grouped Slice-4 SRAM macros (13 BPU, 10 L1I, 10 L1D), and honest technical legend
    overlay = Image.new("RGBA", (SZ, SZ), (0, 0, 0, 0))
    sd = ImageDraw.Draw(overlay)

    r_outer = 34
    r_inner = 15
    sd.rectangle([dx0 - r_outer, dy0 - r_outer, dx1 + r_outer, dy1 + r_outer], outline=(75, 110, 155, 230), width=3)
    sd.rectangle([dx0 - r_outer + 6, dy0 - r_outer + 6, dx1 + r_outer - 6, dy1 + r_outer - 6], outline=(35, 58, 92, 190), width=2)
    sd.rectangle([dx0 - r_inner, dy0 - r_inner, dx1 + r_inner, dy1 + r_inner], outline=(125, 211, 252, 165), width=2)

    pad_step = 22
    for px in range(dx0 + 8, dx1 - 8, pad_step):
        sd.rectangle([px, dy0 - r_outer + 9, px + 8, dy0 - r_inner - 3], fill=(45, 76, 112, 200), outline=(125, 211, 252, 160), width=1)
        sd.rectangle([px, dy1 + r_inner + 3, px + 8, dy1 + r_outer - 9], fill=(45, 76, 112, 200), outline=(125, 211, 252, 160), width=1)
    for py in range(dy0 + 8, dy1 - 8, pad_step):
        sd.rectangle([dx0 - r_outer + 9, py, dx0 - r_inner - 3, py + 8], fill=(45, 76, 112, 200), outline=(251, 191, 36, 150), width=1)
        sd.rectangle([dx1 + r_inner + 3, py, dx1 + r_outer - 9, py + 8], fill=(45, 76, 112, 200), outline=(251, 191, 36, 150), width=1)

    for iname, ctype, x, y, w, h in sram_insts:
        rx0, ry0, rx1, ry1 = map_rect(x, y, w, h)
        bw, bh = rx1 - rx0, ry1 - ry0
        if bw < 4 or bh < 4:
            continue
        sd.rectangle([rx0, ry0, rx1, ry1], fill=(7, 16, 31, 255))
        for bx in range(rx0 + 3, rx1 - 2, 3):
            sd.line([(bx, ry0 + 2), (bx, ry1 - 2)], fill=(26, 56, 96, 180), width=1)
        for by in range(ry0 + 5, ry1 - 2, 6):
            sd.line([(rx0 + 2, by), (rx1 - 2, by)], fill=(18, 40, 72, 150), width=1)
        if bw > 14 and bh > 14:
            sd.line([(rx0 + bw // 2, ry0 + 2), (rx0 + bw // 2, ry1 - 2)], fill=(251, 191, 36, 240), width=2)
            sd.line([(rx0 + 2, ry0 + bh // 2), (rx1 - 2, ry0 + bh // 2)], fill=(245, 158, 11, 215), width=1)
        for py in range(ry0 + 4, ry1 - 3, 6):
            sd.line([(rx0 - 2, py), (rx0 + 2, py)], fill=(251, 191, 36, 215), width=1)
            sd.line([(rx1 - 2, py), (rx1 + 2, py)], fill=(251, 191, 36, 215), width=1)
        # Subtle subsystem border tint: BPU indigo-sky, L1I teal, L1D cyan
        border_col = (125, 211, 252, 255)
        if "u_bpu" in iname:
            border_col = (165, 180, 252, 255)
        elif "u_l1i" in iname:
            border_col = (94, 234, 212, 255)
        elif "u_l1d" in iname:
            border_col = (125, 211, 252, 255)
        sd.rectangle([rx0, ry0, rx1, ry1], outline=border_col, width=2)

    # Subtle honest technical provenance legend at the bottom margin
    font_main = load_font(22)
    font_sub = load_font(17)
    leg_y = dy1 + r_outer + 26
    legend_l = (
        f"FURSOY SLICE-4 · fursoy_s1_core (RVV_EN=0 · "
        f"{len(sram_insts)} Sync SRAMs · {len(cell_x):,} Placed Cells)"
    )
    legend_r = (
        "OpenROAD 2.0 Placement & CTS (Nangate 45nm, 2,903.45 kGE active core) "
        "— Pre-Route Physical Visualization, Not Taped-Out ASIC GDSII"
    )
    sd.text((dx0 - r_outer, leg_y), legend_l, fill=(148, 226, 232, 235), font=font_main)
    sd.text((dx0 - r_outer, leg_y + 30), legend_r, fill=(148, 168, 184, 215), font=font_sub)

    ov_arr = np.asarray(overlay, dtype=np.float32) / 255.0
    oa = ov_arr[:, :, 3:4]
    canvas = canvas * (1.0 - oa) + ov_arr[:, :, :3] * oa

    out_img = Image.fromarray(np.clip(canvas * 255.0, 0, 255).astype(np.uint8), mode="RGB")
    out_png.parent.mkdir(parents=True, exist_ok=True)
    out_img.save(out_png, optimize=True)
    print(f"Saved PNG: {out_png} ({out_png.stat().st_size:,} bytes, {SZ}x{SZ})")

    if hub_assets is not None:
        hub_assets.mkdir(parents=True, exist_ok=True)
        hub_png = hub_assets / "fursoy-s4-die.png"
        hub_webp = hub_assets / "fursoy-s4-die.webp"
        out_img.save(hub_png, optimize=True)
        out_img.save(hub_webp, format="WEBP", quality=90, method=6)
        print(f"Saved Hub PNG:  {hub_png} ({hub_png.stat().st_size:,} bytes)")
        print(f"Saved Hub WebP: {hub_webp} ({hub_webp.stat().st_size:,} bytes)")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--def-path", type=Path, default=DEFAULT_DEF)
    ap.add_argument("--lef-path", type=Path, default=DEFAULT_LEF)
    ap.add_argument("--out-png", type=Path, default=DEFAULT_OUT)
    ap.add_argument("--hub-assets", type=Path, default=None)
    args = ap.parse_args()
    render_die(args.def_path, args.lef_path, args.out_png, args.hub_assets)


if __name__ == "__main__":
    main()
