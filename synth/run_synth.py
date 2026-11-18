"""Run Yosys synthesis for compute modules and full top designs (4x4 vs 8x8).

- Runs `synth_ice40 -abc9 -flatten` on all targets to capture LUT4, CARRY, DFF,
  BRAM (SB_RAM40_4K) inference, and ABC9 pre-route critical-path delay / Fmax.
- Runs `synth -flatten; abc -g cmos2; ltp -noff` on logic/compute blocks
  (pe, requant, controller, array_4x4, array_8x8) to capture 2-input CMOS gate
  counts and combinational gate depth without expanding SRAM arrays into FFs.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from pathlib import Path
import re
import subprocess

REPO_ROOT = Path(__file__).resolve().parent.parent
REPORTS_DIR = Path(__file__).resolve().parent / "reports"


@dataclass
class SynthResult:
    name: str
    ice40_luts: int
    ice40_carrys: int
    ice40_dffs: int
    ice40_brams: int
    ice40_delay_ps: float | None
    cmos_cells: int | None
    cmos_dffs: int | None
    cmos_gates: int | None
    cmos_depth: int | None

    @property
    def est_fmax_mhz(self) -> float | None:
        if self.ice40_delay_ps and self.ice40_delay_ps > 0:
            return 1_000_000.0 / self.ice40_delay_ps
        return None


def run_yosys(script: str) -> str:
    proc = subprocess.run(
        ["yosys", "-p", script],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=True,
    )
    return proc.stdout + proc.stderr


def parse_ice40_stat(log: str) -> tuple[int, int, int, int, float | None]:
    """Parse final `stat` block and ABC9 critical-path delay (ps)."""
    sections = log.split("Printing statistics.")
    tail = sections[-1]
    luts = 0
    carrys = 0
    dffs = 0
    brams = 0
    for m in re.finditer(r"^\s+(SB_\S+)\s+(\d+)\s*$", tail, re.MULTILINE):
        cell_type, count = m.group(1), int(m.group(2))
        if cell_type == "SB_LUT4":
            luts += count
        elif cell_type == "SB_CARRY":
            carrys += count
        elif cell_type.startswith("SB_DFF"):
            dffs += count
        elif cell_type.startswith("SB_RAM40"):
            brams += count

    delay_matches = re.findall(r"ABC:.*Del\s*=\s*(\d+(?:\.\d+)?)", log)
    delay_ps = float(delay_matches[-1]) if delay_matches else None
    return luts, carrys, dffs, brams, delay_ps


def parse_cmos_stat(log: str) -> tuple[int, int, int, int | None]:
    """Parse flattened cmos2 `stat` block and `ltp -noff` depth."""
    sections = log.split("Printing statistics.")
    tail = sections[-1]
    cells = int(re.search(r"Number of cells:\s+(\d+)", tail).group(1))
    dffs = 0
    gates = 0
    for m in re.finditer(r"^\s+(\S+)\s+(\d+)\s*$", tail, re.MULTILINE):
        cell_type, count = m.group(1), int(m.group(2))
        if cell_type.startswith("$_DFF"):
            dffs += count
        elif cell_type.startswith("$_"):
            gates += count

    depth_match = re.findall(r"Longest topological path in .*?\(length=(\d+)\):", log)
    depth = int(depth_match[-1]) if depth_match else None
    return cells, dffs, gates, depth


def synth_target(
    name: str,
    top: str,
    srcs: list[str],
    params: dict[str, int] | None,
    run_cmos: bool,
) -> SynthResult:
    read_cmd = " ".join(f"read_verilog -sv {s};" for s in srcs)
    param_cmd = ""
    if params:
        param_cmd = " ".join(f"chparam -set {k} {v} {top};" for k, v in params.items())

    ice_script = f"{read_cmd} {param_cmd} synth_ice40 -top {top} -abc9 -flatten; stat"
    ice_log = run_yosys(ice_script)
    (REPORTS_DIR / f"{name}_ice40.log").write_text(ice_log)
    luts, carrys, ice_dffs, brams, delay_ps = parse_ice40_stat(ice_log)

    cmos_cells = cmos_dffs = cmos_gates = cmos_depth = None
    if run_cmos:
        cmos_script = f"{read_cmd} {param_cmd} synth -top {top} -flatten; abc -g cmos2; ltp -noff; stat"
        cmos_log = run_yosys(cmos_script)
        (REPORTS_DIR / f"{name}_cmos2.log").write_text(cmos_log)
        cmos_cells, cmos_dffs, cmos_gates, cmos_depth = parse_cmos_stat(cmos_log)

    return SynthResult(
        name=name,
        ice40_luts=luts,
        ice40_carrys=carrys,
        ice40_dffs=ice_dffs,
        ice40_brams=brams,
        ice40_delay_ps=delay_ps,
        cmos_cells=cmos_cells,
        cmos_dffs=cmos_dffs,
        cmos_gates=cmos_gates,
        cmos_depth=cmos_depth,
    )


def main() -> None:
    parser = argparse.ArgumentParser(description="Yosys synthesis runner and report parser")
    parser.add_argument("--parse-only", action="store_true", help="Parse existing logs in synth/reports/")
    parser.add_argument("--targets", nargs="*", default=None, help="Subset of target names to synthesize")
    args = parser.parse_args()

    REPORTS_DIR.mkdir(parents=True, exist_ok=True)
    all_rtl = [
        "rtl/sram_dp.v",
        "rtl/skid_buf.v",
        "rtl/pe.v",
        "rtl/array.v",
        "rtl/epilogue_tables.v",
        "rtl/requant.v",
        "rtl/buffers.v",
        "rtl/controller.v",
        "rtl/top.v",
    ]
    targets = [
        ("pe", "pe", ["rtl/pe.v"], None, True),
        ("requant", "requant", ["rtl/requant.v"], None, True),
        ("controller_4", "controller", ["rtl/controller.v"], {"N_ARR": 4, "BW_BYTES_PER_CYCLE": 8}, True),
        ("array_4x4", "array", ["rtl/pe.v", "rtl/array.v"], {"N": 4}, True),
        ("array_8x8", "array", ["rtl/pe.v", "rtl/array.v"], {"N": 8}, True),
        ("top_4x4", "top", all_rtl, {"N_ARR": 4, "MAX_K": 256, "BW_BYTES_PER_CYCLE": 8}, False),
        ("top_8x8", "top", all_rtl, {"N_ARR": 8, "MAX_K": 256, "BW_BYTES_PER_CYCLE": 8}, False),
    ]

    results: list[SynthResult] = []
    for name, top, srcs, params, run_cmos in targets:
        should_run = not args.parse_only and (args.targets is None or name in args.targets)
        if not should_run:
            ice_log = (REPORTS_DIR / f"{name}_ice40.log").read_text()
            luts, carrys, ice_dffs, brams, delay_ps = parse_ice40_stat(ice_log)
            cmos_cells = cmos_dffs = cmos_gates = cmos_depth = None
            if run_cmos:
                cmos_log = (REPORTS_DIR / f"{name}_cmos2.log").read_text()
                cmos_cells, cmos_dffs, cmos_gates, cmos_depth = parse_cmos_stat(cmos_log)
            results.append(
                SynthResult(name, luts, carrys, ice_dffs, brams, delay_ps, cmos_cells, cmos_dffs, cmos_gates, cmos_depth)
            )
        else:
            results.append(synth_target(name, top, srcs, params, run_cmos))

    lines = [
        "=== iCE40 FPGA Resource & Pre-Route Logic Timing (Yosys synth_ice40 -abc9) ===",
        f"{'Design':<14} | {'LUT4':>7} | {'CARRY':>6} | {'DFF':>6} | {'BRAM4K':>6} | {'Delay(ns)':>9} | {'Fmax(MHz)':>9}",
        "-" * 74,
    ]
    for r in results:
        del_s = f"{r.ice40_delay_ps / 1000.0:.2f}" if r.ice40_delay_ps else "N/A"
        fmax_s = f"{r.est_fmax_mhz:.1f}" if r.est_fmax_mhz else "N/A"
        lines.append(
            f"{r.name:<14} | {r.ice40_luts:>7,d} | {r.ice40_carrys:>6,d} | "
            f"{r.ice40_dffs:>6,d} | {r.ice40_brams:>6,d} | {del_s:>9} | {fmax_s:>9}"
        )

    lines.extend([
        "",
        "=== Generic 2-Input CMOS Gate Synthesis (Yosys abc -g cmos2, compute/control) ===",
        f"{'Design':<14} | {'CMOS Cells':>10} | {'DFFs':>7} | {'Comb Gates':>10} | {'Logic Depth':>11}",
        "-" * 65,
    ])
    for r in results:
        if r.cmos_cells is not None:
            depth_s = f"{r.cmos_depth}" if r.cmos_depth is not None else "N/A"
            lines.append(
                f"{r.name:<14} | {r.cmos_cells:>10,d} | {r.cmos_dffs:>7,d} | "
                f"{r.cmos_gates:>10,d} | {depth_s:>11}"
            )

    by_name = {r.name: r for r in results}
    lines.extend([
        "",
        "=== Area Breakdown: Array Compute vs. Buffers + Controller + Requant (iCE40 LUT4 / DFF / BRAM) ===",
    ])
    for sz in ["4x4", "8x8"]:
        arr = by_name[f"array_{sz}"]
        top_r = by_name[f"top_{sz}"]
        overhead_lut = top_r.ice40_luts - arr.ice40_luts
        overhead_dff = top_r.ice40_dffs - arr.ice40_dffs
        lines.append(
            f"  {sz}: Array = {arr.ice40_luts:,d} LUT4, {arr.ice40_dffs:,d} DFF | "
            f"System Overhead (Buf+Ctrl+Requant) = {overhead_lut:,d} LUT4, {overhead_dff:,d} DFF, {top_r.ice40_brams} BRAM4K | "
            f"Total = {top_r.ice40_luts:,d} LUT4, {top_r.ice40_dffs:,d} DFF, {top_r.ice40_brams} BRAM4K"
        )

    summary = "\n".join(lines)
    print(summary)
    (REPORTS_DIR / "summary.txt").write_text(summary + "\n")


if __name__ == "__main__":
    main()
