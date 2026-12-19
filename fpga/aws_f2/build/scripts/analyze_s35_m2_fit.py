#!/usr/bin/env python3
"""Fursoy Slice-3.5 S35-M2 Empirical Vivado Utilization, BRAM & CDC Analyzer.

Parses post-synthesis reports from `synth_cl_fursoy.tcl` (N=1, SMP_COHERENCE_EN=1):
  - utilization_hier.rpt     (dynamic header + module-name LUT6/FF/BRAM parsing)
  - bram_inference_audit.rpt (verifies 0 BRAM-to-FF macro fallbacks across >= 68 SRAMs)
  - report_cdc_summary.rpt   (dynamic fail-closed real-Vivado 2024.1+ CDC summary parser)

Computes projected N=2 SMP CL LUT6/BRAM/FF utilization on AWS EC2 F2 VU47P
Small Shell (~1,120,000 CL LUT6 available) and emits the Go/No-Go decision:
  - GO_N2_SMP_PRIMARY_AFI: core_luts <= 340,000 AND projected_n2_luts <= 840,000 (<= 75% CL)
  - FALLBACK_N1_AFI:       otherwise (or if utilization parsing fails closed)
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import re
from pathlib import Path
from typing import Any

VU47P_SMALL_SHELL_CL_LUTS = 1_120_000
VU47P_SMALL_SHELL_CL_FFS = 2_250_000
VU47P_SMALL_SHELL_CL_BRAM36 = 1_750
N2_CORE_LUT_GATE = 340_000
N2_TOTAL_LUT_GATE = 840_000  # 75% routability knee of 1.12M CL LUTs

_UTIL_HEADER_ALIASES: dict[str, tuple[str, ...]] = {
    "instance": ("instance",),
    "module": ("module",),
    "total_luts": ("total luts",),
    "logic_luts": ("logic luts",),
    "lutrams": ("lutrams",),
    "srls": ("srls",),
    "ffs": ("ffs",),
    "ramb36": ("ramb36",),
    "ramb18": ("ramb18",),
    "uram": ("uram",),
    "dsp": ("dsp blocks", "dsps", "dsp"),
}
_UTIL_REQUIRED_COLS = ("instance", "module", "total_luts", "ffs", "ramb36", "ramb18")


def _norm_col(name: str) -> str:
    return re.sub(r"\s+", " ", name.strip().lower())


def _is_sep_row(cols: list[str]) -> bool:
    return all(re.fullmatch(r"[-+=:\s]*", c) is not None for c in cols)


def _to_int(val: str) -> int | None:
    s = val.strip().replace(",", "")
    if not s:
        return None
    try:
        return int(s)
    except ValueError:
        try:
            f = float(s)
            if f.is_integer():
                return int(f)
        except ValueError:
            pass
        return None


def parse_hier_util(path: Path) -> dict[str, Any]:
    """Dynamically parse Vivado `report_utilization -hierarchical` pipe table.

    Fails closed (`valid = False`) if the file is missing, no valid header with
    required columns is found, or 0 data rows are parsed. Preserves all rows in
    a list so duplicate leaf instance names never clobber each other.
    """
    result: dict[str, Any] = {"valid": False, "rows": [], "header_map": {}}
    if not path.exists():
        return result

    hdr_map: dict[str, int] = {}
    rows: list[dict[str, Any]] = []

    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.strip()
        if not line.startswith("|"):
            continue
        cols = [c.strip() for c in line.strip("|").split("|")]
        if not cols or _is_sep_row(cols):
            continue

        normed = [_norm_col(c) for c in cols]
        if "instance" in normed and "module" in normed:
            cand: dict[str, int] = {}
            for key, aliases in _UTIL_HEADER_ALIASES.items():
                for idx, cname in enumerate(normed):
                    if cname in aliases and key not in cand:
                        cand[key] = idx
                        break
            if all(req in cand for req in _UTIL_REQUIRED_COLS):
                hdr_map = cand
            else:
                hdr_map = {}
            continue

        if not hdr_map:
            continue
        if max(hdr_map.values()) >= len(cols):
            continue

        total_luts = _to_int(cols[hdr_map["total_luts"]])
        ffs = _to_int(cols[hdr_map["ffs"]])
        ramb36 = _to_int(cols[hdr_map["ramb36"]])
        ramb18 = _to_int(cols[hdr_map["ramb18"]])
        if None in (total_luts, ffs, ramb36, ramb18):
            continue

        def opt_int(field: str) -> int:
            idx = hdr_map.get(field)
            if idx is None or idx >= len(cols):
                return 0
            v = _to_int(cols[idx])
            return v if v is not None else 0

        rows.append({
            "instance": cols[hdr_map["instance"]],
            "module": cols[hdr_map["module"]],
            "total_luts": total_luts,
            "logic_luts": opt_int("logic_luts"),
            "lutrams": opt_int("lutrams"),
            "srls": opt_int("srls"),
            "ffs": ffs,
            "ramb36": ramb36,
            "ramb18": ramb18,
            "uram": opt_int("uram"),
            "dsp": opt_int("dsp"),
        })

    result["header_map"] = hdr_map
    result["rows"] = rows
    result["valid"] = bool(hdr_map) and (len(rows) > 0)
    return result


def parse_bram_audit(path: Path) -> dict[str, Any]:
    res: dict[str, Any] = {
        "total_sram_macro_instances": 0,
        "bram36": 0,
        "bram18": 0,
        "lutram": 0,
        "fallback_ff_macros": -1,
        "soc_physical_bram36": None,
        "soc_physical_bram18": None,
        "expected_soc_bram36": 175,
        "expected_soc_bram18": 21,
        "post_route_bram_parity_ok": None,
        "pass": False,
    }
    if not path.exists():
        return res
    txt = path.read_text(encoding="utf-8", errors="replace")
    for key, field in [
        ("TOTAL_SRAM_MACRO_INSTANCES", "total_sram_macro_instances"),
        ("SUMMARY_BRAM36", "bram36"),
        ("SUMMARY_BRAM18", "bram18"),
        ("SUMMARY_LUTRAM", "lutram"),
        ("SUMMARY_FALLBACK_FF_MACROS", "fallback_ff_macros"),
        ("SOC_PHYSICAL_BRAM36", "soc_physical_bram36"),
        ("SOC_PHYSICAL_BRAM18", "soc_physical_bram18"),
        ("EXPECTED_SOC_BRAM36", "expected_soc_bram36"),
        ("EXPECTED_SOC_BRAM18", "expected_soc_bram18"),
        ("POST_ROUTE_BRAM_PARITY_OK", "post_route_bram_parity_ok"),
    ]:
        m = re.search(rf"^{key}=(\d+)", txt, re.M)
        if m:
            res[field] = int(m.group(1))

    macro_ok = (res["total_sram_macro_instances"] >= 68) and (res["fallback_ff_macros"] == 0)
    phys_ok = (
        res["fallback_ff_macros"] == 0
        and res["soc_physical_bram36"] is not None
        and res["soc_physical_bram18"] is not None
        and res["soc_physical_bram36"] >= max(175, res["expected_soc_bram36"])
        and res["soc_physical_bram18"] >= max(21, res["expected_soc_bram18"])
        and (res["post_route_bram_parity_ok"] != 0)
    )
    res["pass"] = macro_ok or phys_ok
    return res


def parse_cdc_summary(path: Path) -> dict[str, Any]:
    """Fail-closed dynamic parser for real Vivado 2024.1+ `report_cdc -summary`.

    Supports:
      1. Real Vivado 2024.1+ space-padded fixed-width table:
           Severity  Source Clock  Destination Clock  CDC Type  Exceptions  Endpoints  Safe  Unsafe  Unknown  No ASYNC_REG
           --------  ------------  -----------------  --------  ----------  ---------  ----  ------  -------  ------------
      2. Pipe-delimited bucket tables (`| Severity | From Clock | To Clock | Safe | Unsafe | Unknown |`)
      3. Pipe-delimited rule/count tables (`| Rule/ID | Severity | Count | ... |`)

    Separates Fursoy user-logic clock crossings (`clk_cpu`, `clk_main_a0 <-> clk_hbm_ref`)
    from AWS encrypted `SH_DDR` internal clocks (`mmcm_clkout*`, `CLK_DIMM_DP`, `pll_clk*`)
    while reporting both total and Fursoy-scoped counts transparently.

    Fails closed (`pass = False`) if:
      - file is missing or 0 valid data rows are parsed, OR
      - `fursoy_critical > 0`, `fursoy_unsafe > 0`, or `fursoy_unknown > 0`.
    """
    res: dict[str, Any] = {
        "parsed_rows": 0,
        "critical": 0,
        "unsafe": 0,
        "unknown": 0,
        "safe": 0,
        "fursoy_rows": 0,
        "fursoy_critical": 0,
        "fursoy_unsafe": 0,
        "fursoy_unknown": 0,
        "fursoy_safe": 0,
        "aws_sh_ddr_unsafe": 0,
        "pass": False,
        "all_clocks_zero_unsafe": False,
    }
    if not path.exists():
        return res

    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    parsed_rows = 0
    crit = unsafe = unknown = safe = 0
    f_rows = f_crit = f_unsafe = f_unknown = f_safe = 0
    ddr_unsafe = 0

    def is_aws_sh_ddr_clock_pair(src_clk: str, dst_clk: str) -> bool:
        clks = f"{src_clk} {dst_clk}"
        return any(tok in clks for tok in ("CLK_DIMM", "mmcm_clkout", "pll_clk"))

    # Pass 1: Real Vivado 2024.1+ fixed-width dash-underlined table
    for i in range(len(lines) - 1):
        hdr_line = lines[i]
        sep_line = lines[i + 1]
        if (
            "Severity" in hdr_line
            and "Unsafe" in hdr_line
            and "Unknown" in hdr_line
            and re.match(r"^\s*-{3,}\s+-{3,}", sep_line)
        ):
            spans = [(m.start(), m.end()) for m in re.finditer(r"-+", sep_line)]
            col_names = [_norm_col(hdr_line[s:e]) for s, e in spans]
            col_idx = {name: idx for idx, name in enumerate(col_names)}
            if not all(k in col_idx for k in ("severity", "safe", "unsafe", "unknown")):
                continue
            for row_line in lines[i + 2 :]:
                if not row_line.strip() or row_line.lstrip().startswith("-"):
                    if parsed_rows > 0:
                        break
                    continue
                vals = [row_line[s:e].strip() if s < len(row_line) else "" for s, e in spans]
                s_val = _to_int(vals[col_idx["safe"]])
                u_val = _to_int(vals[col_idx["unsafe"]])
                k_val = _to_int(vals[col_idx["unknown"]])
                if None in (s_val, u_val, k_val):
                    continue
                sev = vals[col_idx["severity"]].lower()
                src_c = vals[col_idx["source clock"]] if "source clock" in col_idx else ""
                dst_c = vals[col_idx["destination clock"]] if "destination clock" in col_idx else ""
                parsed_rows += 1
                safe += s_val
                unsafe += u_val
                unknown += k_val
                row_crit = (u_val + k_val) if ("critical" in sev and (u_val + k_val) > 0) else 0
                crit += row_crit
                if is_aws_sh_ddr_clock_pair(src_c, dst_c):
                    ddr_unsafe += u_val
                else:
                    f_rows += 1
                    f_safe += s_val
                    f_unsafe += u_val
                    f_unknown += k_val
                    f_crit += row_crit
            break

    # Pass 2: Pipe-delimited fallback tables (Vivado summary-by-rule / synthetic tables)
    if parsed_rows == 0:
        table_mode = ""
        hdr_map: dict[str, int] = {}
        for raw in lines:
            line = raw.strip()
            if not line.startswith("|"):
                if not line or line.startswith("+"):
                    continue
                table_mode = ""
                hdr_map = {}
                continue

            cols = [c.strip() for c in line.strip("|").split("|")]
            if not cols or _is_sep_row(cols):
                continue

            normed = [_norm_col(c) for c in cols]
            if ("unsafe" in normed and ("safe" in normed or "unknown" in normed)) or (
                "severity" in normed and "count" in normed
            ):
                hdr_map = {}
                for idx, cname in enumerate(normed):
                    if cname in ("severity", "safe", "unsafe", "unknown", "count", "total", "from clock", "to clock", "source clock", "destination clock"):
                        if cname not in hdr_map:
                            hdr_map[cname] = idx
                if "unsafe" in hdr_map:
                    table_mode = "bucket"
                elif "severity" in hdr_map and "count" in hdr_map:
                    table_mode = "count"
                else:
                    table_mode = ""
                    hdr_map = {}
                continue

            if not table_mode or max(hdr_map.values()) >= len(cols):
                continue

            if table_mode == "bucket":
                u_val = _to_int(cols[hdr_map["unsafe"]])
                s_val = _to_int(cols[hdr_map["safe"]]) if "safe" in hdr_map else 0
                k_val = _to_int(cols[hdr_map["unknown"]]) if "unknown" in hdr_map else 0
                if u_val is None or s_val is None or k_val is None:
                    continue
                parsed_rows += 1
                safe += s_val
                unsafe += u_val
                unknown += k_val
                row_crit = 0
                if "severity" in hdr_map and "critical" in cols[hdr_map["severity"]].lower():
                    t_val = _to_int(cols[hdr_map["total"]]) if "total" in hdr_map else None
                    row_crit = u_val + k_val
                    if row_crit == 0 and t_val is not None and t_val > 0:
                        row_crit = t_val
                    elif row_crit == 0 and s_val > 0:
                        row_crit = s_val
                    crit += row_crit
                f_rows += 1
                f_safe += s_val
                f_unsafe += u_val
                f_unknown += k_val
                f_crit += row_crit
            elif table_mode == "count":
                cnt = _to_int(cols[hdr_map["count"]])
                if cnt is None:
                    continue
                sev = cols[hdr_map["severity"]].lower()
                parsed_rows += 1
                f_rows += 1
                if "critical" in sev:
                    crit += cnt
                    f_crit += cnt
                elif "unsafe" in sev:
                    unsafe += cnt
                    f_unsafe += cnt
                elif "unknown" in sev:
                    unknown += cnt
                    f_unknown += cnt
                elif "safe" in sev or "info" in sev or "warning" in sev:
                    safe += cnt
                    f_safe += cnt
                else:
                    unknown += cnt
                    f_unknown += cnt

    res.update({
        "parsed_rows": parsed_rows,
        "critical": crit,
        "unsafe": unsafe,
        "unknown": unknown,
        "safe": safe,
        "fursoy_rows": f_rows,
        "fursoy_critical": f_crit,
        "fursoy_unsafe": f_unsafe,
        "fursoy_unknown": f_unknown,
        "fursoy_safe": f_safe,
        "aws_sh_ddr_unsafe": ddr_unsafe,
        "all_clocks_zero_unsafe": (parsed_rows > 0) and (crit == 0) and (unsafe == 0) and (unknown == 0),
        "pass": (f_rows > 0) and (f_crit == 0) and (f_unsafe == 0) and (f_unknown == 0),
    })
    return res


def _find_util_row(
    rows: list[dict[str, Any]],
    module_exact: tuple[str, ...] = (),
    module_prefixes: tuple[str, ...] = (),
    instance_substrings: tuple[str, ...] = (),
) -> dict[str, Any] | None:
    for r in rows:
        mod = r["module"]
        if mod in module_exact or any(mod.startswith(p) for p in module_prefixes):
            return r
    for r in rows:
        inst = r["instance"]
        if any(sub in inst for sub in instance_substrings):
            return r
    return None


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--synth-dir", type=Path, required=True)
    ap.add_argument("--out-json", type=Path, required=True)
    args = ap.parse_args()

    util = parse_hier_util(args.synth_dir / "utilization_hier.rpt")
    bram = parse_bram_audit(args.synth_dir / "bram_inference_audit.rpt")
    cdc = parse_cdc_summary(args.synth_dir / "report_cdc_summary.rpt")

    rows = util["rows"]
    zero_row: dict[str, Any] = {"instance": "", "module": "", "total_luts": 0, "ffs": 0, "ramb36": 0, "ramb18": 0, "uram": 0, "dsp": 0}
    top_row = _find_util_row(rows, module_exact=("(top)",), instance_substrings=("cl_fursoy",))
    core0_row = _find_util_row(rows, module_prefixes=("fursoy_s1_core",), instance_substrings=("u_core",))
    coh_row = _find_util_row(rows, module_prefixes=("fursoy_s2_coherence_mgr",), instance_substrings=("u_coherence_mgr",))

    util_parsed = util["valid"] and (top_row is not None) and (core0_row is not None) and (coh_row is not None)
    top = top_row or zero_row
    core0 = core0_row or zero_row
    coh = coh_row or zero_row

    # Project N=2 CL totals: N=1 total + 1 extra core + ~15% coherence_mgr scaling for 2nd hart
    n1_luts = top["total_luts"]
    core_luts = core0["total_luts"]
    coh_extra_luts = int(coh["total_luts"] * 0.15)
    proj_n2_luts = n1_luts + core_luts + coh_extra_luts
    proj_n2_lut_pct = round(100.0 * proj_n2_luts / VU47P_SMALL_SHELL_CL_LUTS, 2) if n1_luts else 0.0

    proj_n2_ffs = top["ffs"] + core0["ffs"] + int(coh["ffs"] * 0.15)
    proj_n2_bram36 = top["ramb36"] + core0["ramb36"] + (top["ramb18"] + core0["ramb18"] + 1) // 2

    n2_fits = (
        util_parsed
        and n1_luts > 0
        and core_luts > 0
        and core_luts <= N2_CORE_LUT_GATE
        and proj_n2_luts <= N2_TOTAL_LUT_GATE
    )
    decision = "GO_N2_SMP_PRIMARY_AFI" if n2_fits else "FALLBACK_N1_AFI"

    report = {
        "milestone": "S35-M2",
        "generated_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "aws_f2_hdk_commit": "e023d3b325a1c2215f30a16d7865322daa820929",
        "shell_mode": "small_shell",
        "empirical_n1": {
            "cl_fursoy_total": top,
            "core0_u_core": core0,
            "coherence_mgr_l2": coh,
        },
        "projected_n2_small_shell": {
            "luts": proj_n2_luts,
            "lut_pct_of_1120k_cl": proj_n2_lut_pct,
            "ffs": proj_n2_ffs,
            "ff_pct_of_2250k_cl": round(100.0 * proj_n2_ffs / VU47P_SMALL_SHELL_CL_FFS, 2) if proj_n2_ffs else 0.0,
            "bram36_equiv": proj_n2_bram36,
            "bram_pct_of_1750_cl": round(100.0 * proj_n2_bram36 / VU47P_SMALL_SHELL_CL_BRAM36, 2) if proj_n2_bram36 else 0.0,
        },
        "bram_inference_audit": bram,
        "cdc_audit": cdc,
        "decision": decision,
        "gates": {
            "utilization_parsed": util_parsed,
            "zero_bram_to_ff_fallback": bram["pass"],
            "zero_critical_unsafe_unknown_cdc": cdc["pass"],
            "n2_lut_budget_ok": n2_fits,
        },
    }

    args.out_json.parent.mkdir(parents=True, exist_ok=True)
    args.out_json.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"[S35-M2 FIT ANALYSIS] util_parsed={util_parsed} | N=1 total={n1_luts:,} LUTs (core0={core_luts:,}) -> "
          f"Proj N=2={proj_n2_luts:,} LUTs ({proj_n2_lut_pct}% CL) | "
          f"BRAM fallback={bram['fallback_ff_macros']} | "
          f"CDC rows={cdc['parsed_rows']} crit/unsafe/unk={cdc['critical']}/{cdc['unsafe']}/{cdc['unknown']} pass={cdc['pass']} | "
          f"DECISION={decision}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
