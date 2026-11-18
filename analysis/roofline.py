"""Generate Week 5 Roofline and Utilization plots from optimized streamed RTL results."""

from __future__ import annotations

import json
from pathlib import Path
import matplotlib.pyplot as plt
import numpy as np

HERE = Path(__file__).resolve().parent
HW_OPT_JSON = HERE / "hw_results_opt.json"
HW_BASE_JSON = HERE / "hw_results.json"
SW_JSON = HERE / "sw_baselines.json"

# Pre-route iCE40 logic Fmax from synth/reports/summary.txt
ARRAY_FMAX_MHZ = 119.8
SYS_FMAX_MHZ = 82.4


def plot_roofline(results: list[dict], sw_baselines: list[dict]) -> None:
    fig, ax = plt.subplots(figsize=(10.0, 6.2), dpi=150)

    ai_grid = np.logspace(-0.2, 1.6, 400)
    fmax_ghz = SYS_FMAX_MHZ / 1000.0  # 0.0824 GHz

    roof_styles = [
        (4, 8, "#1f77b4", "--", "4x4 Roof (BW=8 B/cyc, 0.66 GB/s @ 82.4 MHz)"),
        (8, 8, "#d62728", "--", "8x8 Roof (BW=8 B/cyc, 0.66 GB/s @ 82.4 MHz)"),
        (8, 16, "#d62728", "-", "8x8 Roof (BW=16 B/cyc, 1.32 GB/s @ 82.4 MHz)"),
        (16, 8, "#9467bd", "--", "16x16 Roof (BW=8 B/cyc, 0.66 GB/s @ 82.4 MHz)"),
    ]

    for n_arr, bw, color, ls, label in roof_styles:
        peak_gops = 2 * n_arr * n_arr * fmax_ghz
        bw_gbps = bw * fmax_ghz
        y_roof = np.minimum(peak_gops, ai_grid * bw_gbps)
        ax.loglog(ai_grid, y_roof, color=color, linestyle=ls, linewidth=1.7, alpha=0.8, label=label)

    # Note: INT4 weight mode effectively doubles OPs per byte on the same bus
    ax.loglog(
        ai_grid,
        np.minimum(2 * 16 * 16 * fmax_ghz, ai_grid * 8 * fmax_ghz),
        color="#9467bd",
        linestyle=":",
        linewidth=1.2,
        alpha=0.5,
    )

    color_map = {4: "#1f77b4", 8: "#d62728", 16: "#9467bd"}
    markers = {1: "o", 4: "^", 8: "D"}

    for r in results:
        n_arr = r["n_arr"]
        bw = r["bw_bytes_per_cycle"]
        m = r["m_batch"]
        w4 = r["w_int4_mode"]
        color = color_map[n_arr]
        fill = color if (bw == 16 or w4) else "none"
        gops = r["ops_per_cycle"] * fmax_ghz
        ai = r["hw_ai_ops_per_byte"]

        ax.scatter(
            [ai],
            [gops],
            marker=markers.get(m, "s"),
            s=90,
            facecolors=fill,
            edgecolors=color,
            linewidths=1.8,
            zorder=5,
        )
        tag = f"{n_arr}x{n_arr} {'I4' if w4 else 'I8'} BW={bw} M={m}"
        y_mul = 1.12 if (w4 or m == 8) else 0.82
        ax.annotate(
            tag,
            (ai, gops),
            xytext=(ai * 1.04, gops * y_mul),
            fontsize=7.2,
            color=color,
        )

    if sw_baselines:
        sw_roof = ai_grid * 18.44
        ax.loglog(
            ai_grid,
            sw_roof,
            color="#2ca02c",
            linestyle="-.",
            linewidth=1.6,
            alpha=0.8,
            label="Intel Xe-LP DRAM Roof (18.44 GB/s)",
        )
        for idx, sw in enumerate(sw_baselines):
            ax.scatter([sw["ai_ops_per_byte"]], [sw["achieved_gops"]], marker="*", s=160, color="#2ca02c", zorder=6)
            y_off = [0.78, 1.02, 1.24][idx % 3]
            ax.annotate(
                f"{sw['name']} ({sw['achieved_gops']:.1f} GOP/s)",
                (sw["ai_ops_per_byte"], sw["achieved_gops"]),
                xytext=(sw["ai_ops_per_byte"] * 1.12, sw["achieved_gops"] * y_off),
                fontsize=7.5,
                color="#2ca02c",
            )

    ax.set_xlabel("Arithmetic Intensity (OPs / External Byte)", fontsize=11)
    ax.set_ylabel(f"Achieved Throughput (GOP/s @ {SYS_FMAX_MHZ:.1f} MHz)", fontsize=11)
    ax.set_title("Optimized Roofline: Streamed K=896 Decode (Reuse + INT4 + 82.4 MHz)", fontsize=12)
    ax.grid(True, which="both", linestyle=":", alpha=0.5)
    ax.legend(loc="lower right", fontsize=7.8)
    fig.tight_layout()
    fig.savefig(HERE / "roofline.png")
    plt.close(fig)


def plot_utilization(results: list[dict]) -> None:
    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(12.0, 5.0), dpi=150)

    labels = [
        f"{r['n_arr']}x{r['n_arr']}\n{'I4' if r['w_int4_mode'] else 'I8'} BW={r['bw_bytes_per_cycle']}\nM={r['m_batch']}"
        for r in results
    ]
    x = np.arange(len(results))
    color_map = {4: "#1f77b4", 8: "#d62728", 16: "#9467bd"}
    colors = [color_map[r["n_arr"]] for r in results]

    utils = [r["array_util_pct"] for r in results]
    ax1.bar(x, utils, color=colors, alpha=0.85)
    ax1.set_xticks(x)
    ax1.set_xticklabels(labels, fontsize=7)
    ax1.set_ylabel("Effective Array Utilization (%)")
    ax1.set_title("Optimized Array Utilization (Streamed + Reuse + INT4)")
    ax1.set_ylim(0, 105)
    ax1.grid(axis="y", linestyle=":", alpha=0.5)
    for xi, u in zip(x, utils):
        ax1.text(xi, u + 1.5, f"{u:.1f}%", ha="center", va="bottom", fontsize=7)

    # Right: Throughput in OP/cycle
    op_cyc = [r["ops_per_cycle"] for r in results]
    ax2.bar(x, op_cyc, color=colors, alpha=0.85)
    ax2.set_xticks(x)
    ax2.set_xticklabels(labels, fontsize=7)
    ax2.set_ylabel("Achieved Throughput (OP / cycle)")
    ax2.set_title("Achieved OPs/cycle (K=896 Streamed)")
    ax2.grid(axis="y", linestyle=":", alpha=0.5)
    for xi, o in zip(x, op_cyc):
        ax2.text(xi, o + 1.5, f"{o:.1f}", ha="center", va="bottom", fontsize=7)

    fig.tight_layout()
    fig.savefig(HERE / "utilization.png")
    plt.close(fig)


def main() -> None:
    json_path = HW_OPT_JSON if HW_OPT_JSON.exists() else HW_BASE_JSON
    results = json.loads(json_path.read_text())
    sw_data = json.loads(SW_JSON.read_text())
    sw_baselines = sw_data.get("baselines", [])
    plot_roofline(results, sw_baselines)
    plot_utilization(results)
    print(f"Generated analysis/roofline.png and analysis/utilization.png from {json_path.name}")


if __name__ == "__main__":
    main()
