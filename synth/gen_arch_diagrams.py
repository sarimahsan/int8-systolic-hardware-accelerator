"""Generate detailed 4x4 and 8x8 hardware architecture diagrams (SVG + PNG).

Shows:
- Exact N x N grid of PE boxes with horizontal (a) and vertical (b) systolic links
- Per-row A SRAM banks (ping-pong) and per-column B SRAM sub-banks + INT4 unpacker
- Controller Dual-FSM, C/Q output buffer, and 4-stage Requantizer
- Exact Yosys-synthesized LUT4, DFF, BRAM4K, CMOS gate counts, and Fmax annotations
"""

from __future__ import annotations

from pathlib import Path
import subprocess

OUT_DIR = Path(__file__).resolve().parent.parent / "docs" / "diagrams"


def build_dot(n: int) -> str:
    if n == 4:
        stats_line = (
            "Synthesized (Yosys): 10,211 LUT4 | 2,369 DFF | 12 SB_RAM40_4K BRAMs | "
            "Array = 39,492 CMOS2 cells (704 DFF + 38,772 gates) | 82.4 MHz sys / 119.8 MHz array"
        )
        pe_sub = "INT8xINT8->INT32\\n2,537 CMOS2 | 48 DFF"
    else:
        stats_line = (
            "Synthesized (Yosys): 31,845 LUT4 | 6,548 DFF | 24 SB_RAM40_4K BRAMs | "
            "Array = 156,127 CMOS2 cells (2,944 DFF + 153,119 gates) | 77.5 MHz sys / 119.8 MHz array"
        )
        pe_sub = "INT8xINT8->INT32"

    lines: list[str] = [
        f'digraph arch_{n}x{n} {{',
        '  rankdir=TB;',
        '  splines=ortho;',
        '  nodesep=0.22;',
        '  ranksep=0.38;',
        '  bgcolor="white";',
        '  fontname="Helvetica";',
        f'  label="{n}x{n} INT8 Systolic-Array Accelerator Microarchitecture\\n{stats_line}";',
        '  labelloc="t";',
        '  fontsize=13;',
        '  node [fontname="Helvetica", shape=box, style="rounded,filled", fontsize=9, penwidth=1.2];',
        '  edge [fontname="Helvetica", fontsize=8, penwidth=1.1];',
        '',
        '  // External Memory & Unpacker',
        '  ext_in [label="External Memory\\n(BW_BYTES_PER_CYCLE = 8-16 B/cyc)", fillcolor="#f1f5f9", color="#475569", width=2.8];',
        '  int4 [label="INT4 Weight Unpacker\\n(w_int4_mode: 2xBW weights/beat)", fillcolor="#dbeafe", color="#2563eb", width=2.6];',
        '  ctrl [label="controller.v (Dual-FSM)\\nLoader + Compute/Drain\\nskip_load_a/b | acc_mode | Counters\\n(2,656 CMOS2 | 528 LUT4 | 186.4 MHz)", fillcolor="#fef3c7", color="#d97706"];',
        '  { rank=same; ext_in; int4; ctrl; }',
        '  ext_in -> int4 [label="B beats", color="#2563eb"];',
        '',
        '  // Top B SRAM Banks (one per column c = 0..N-1)',
    ]

    b_nodes = [f"b_sram_{c}" for c in range(n)]
    for c in range(n):
        lines.append(
            f'  b_sram_{c} [label="B SRAM col {c}\\nEven/Odd Banks\\n(t - {c})", fillcolor="#dbeafe", color="#2563eb"];'
        )
    lines.append(f'  {{ rank=same; {"; ".join(b_nodes)}; }}')
    for c in range(n):
        lines.append(f'  int4 -> b_sram_{c} [color="#2563eb", constraint=true];')

    # Array rows: A SRAM on left + N PEs
    lines.append('')
    lines.append(f'  // {n}x{n} Systolic Array Grid + Per-Row A SRAMs')
    for r in range(n):
        row_nodes = [f"a_sram_{r}"] + [f"pe_{r}_{c}" for c in range(n)]
        lines.append(
            f'  a_sram_{r} [label="A SRAM row {r}\\nPing-Pong 0/1\\nSkew (t - {r})", fillcolor="#dbeafe", color="#2563eb"];'
        )
        for c in range(n):
            lines.append(
                f'  pe_{r}_{c} [label="PE({r},{c})\\n{pe_sub}", fillcolor="#dcfce7", color="#16a34a"];'
            )
        lines.append(f'  {{ rank=same; {"; ".join(row_nodes)}; }}')

        # Horizontal activation links
        lines.append(f'  a_sram_{r} -> pe_{r}_0 [label="a{r}", color="#16a34a"];')
        for c in range(n - 1):
            lines.append(f'  pe_{r}_{c} -> pe_{r}_{c+1} [color="#16a34a"];')

    # Vertical weight links
    for c in range(n):
        lines.append(f'  b_sram_{c} -> pe_0_{c} [label="b{c}", color="#2563eb"];')
        for r in range(n - 1):
            lines.append(f'  pe_{r}_{c} -> pe_{r+1}_{c} [color="#2563eb"];')

    # External A feed into a_sram_0
    lines.append('  ext_in -> a_sram_0 [label="A beats", color="#2563eb"];')
    for r in range(n - 1):
        lines.append(f'  a_sram_{r} -> a_sram_{r+1} [style=invis];')

    # Output buffer, Requantizer, External Drain
    lines.extend([
        '',
        '  // Output Buffer, 4-Stage Requantizer, External Drain',
        f'  c_buf [label="C / Q Output Buffer (buffers.v)\\n{n*n} x INT32 Capture / {n*n} x INT8 Drain", fillcolor="#dbeafe", color="#2563eb", width=2.8];',
        '  req [label="requant.v (4-Stage Pipeline)\\nMul(32x16) -> Round -> Shift(>>8k) -> Clamp\\n(9,434 CMOS2 | 1,834 LUT4 | 102.4 MHz)", fillcolor="#f3e8ff", color="#9333ea"];',
        '  ext_out [label="External Memory (Drain)\\nINT32 or Packed INT8 Beats", fillcolor="#f1f5f9", color="#475569"];',
        '  { rank=same; c_buf; req; ext_out; }',
        f'  pe_{n-1}_{n//2} -> c_buf [label="c_out[{n*n*32}]", color="#16a34a"];',
        '  c_buf -> req [label="INT32", color="#9333ea"];',
        '  req -> c_buf [label="INT8", color="#9333ea"];',
        '  c_buf -> ext_out [label="mem_wr_data", color="#475569"];',
        '  ctrl -> b_sram_0 [label="ctrl", style=dashed, color="#d97706", constraint=false];',
        '  ctrl -> a_sram_0 [style=dashed, color="#d97706", constraint=false];',
        '}',
    ])
    return "\n".join(lines) + "\n"


def main() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    for n in (4, 8):
        dot_path = OUT_DIR / f"arch_{n}x{n}.dot"
        svg_path = OUT_DIR / f"arch_{n}x{n}.svg"
        png_path = OUT_DIR / f"arch_{n}x{n}.png"
        dot_path.write_text(build_dot(n))
        subprocess.run(["dot", "-Tsvg", str(dot_path), "-o", str(svg_path)], check=True)
        subprocess.run(["dot", "-Tpng", str(dot_path), "-o", str(png_path)], check=True)
        dot_path.unlink()
        print(f"Generated {svg_path.name} and {png_path.name}")


if __name__ == "__main__":
    main()
