"""Sweep optimized RTL configurations on streamed Qwen2.5-0.5B K=896 decode layers."""

from __future__ import annotations

import json
import os
from pathlib import Path
from cocotb_tools.runner import get_runner

REPO_ROOT = Path(__file__).resolve().parent.parent
OUT_JSON = Path(__file__).resolve().parent / "hw_results_opt.json"


def main() -> None:
    if OUT_JSON.exists():
        OUT_JSON.unlink()

    rtl_srcs = [
        REPO_ROOT / "rtl" / "sram_dp.v",
        REPO_ROOT / "rtl" / "skid_buf.v",
        REPO_ROOT / "rtl" / "pe.v",
        REPO_ROOT / "rtl" / "array.v",
        REPO_ROOT / "rtl" / "epilogue_tables.v",
        REPO_ROOT / "rtl" / "requant.v",
        REPO_ROOT / "rtl" / "buffers.v",
        REPO_ROOT / "rtl" / "controller.v",
        REPO_ROOT / "rtl" / "top.v",
    ]

    # Compare streamed multi-strip (N_STRIPS=8) with MAX_K=1024 (fits K=896 in 1 pass, A/B reuse)
    configs = [
        # (n_arr, max_k, bw, n_strips, m, w_int4)
        (4, 1024, 8, 8, 1, 0),
        (4, 1024, 8, 8, 4, 0),
        (4, 1024, 8, 8, 8, 0),
        (4, 1024, 8, 8, 1, 1),
        (8, 1024, 8, 8, 1, 0),
        (8, 1024, 8, 8, 8, 0),
        (8, 1024, 8, 8, 1, 1),
        (8, 1024, 16, 8, 8, 0),
        (16, 1024, 8, 4, 1, 0),
        (16, 1024, 8, 4, 1, 1),
    ]

    runner = get_runner("icarus")
    built: set[tuple[int, int, int]] = set()

    for n_arr, max_k, bw, n_strips, m, w_int4 in configs:
        key = (n_arr, max_k, bw)
        build_dir = REPO_ROOT / "tb" / f"sim_build_opt_{n_arr}x{n_arr}_k{max_k}_bw{bw}"
        if key not in built:
            runner.build(
                sources=rtl_srcs,
                hdl_toplevel="top",
                parameters={"N_ARR": n_arr, "MAX_K": max_k, "BW_BYTES_PER_CYCLE": bw},
                build_dir=build_dir,
                always=True,
            )
            built.add(key)

        runner.test(
            hdl_toplevel="top",
            test_module="bench_sim",
            build_dir=build_dir,
            extra_env={
                "PYTHONPATH": f"{REPO_ROOT / 'analysis'}:{REPO_ROOT / 'tb'}:{REPO_ROOT}",
                "BENCH_M": str(m),
                "BENCH_K": "896",
                "BENCH_N_STRIPS": str(n_strips),
                "BENCH_REQUANT": "1",
                "BENCH_REUSE_A": "1",
                "BENCH_REUSE_B": "1",
                "BENCH_W_INT4": str(w_int4),
                "BENCH_OUT_JSON": str(OUT_JSON),
            },
        )

    results = json.loads(OUT_JSON.read_text())
    print(f"\n{'Array':<6} {'Wt':>4} {'BW':>3} {'M':>3} | {'Cyc/strp':>8} {'Comp':>6} {'Rd':>6} | {'OP/cyc':>7} {'Util%':>6} {'AI(hw)':>7}")
    print("-" * 78)
    for r in results:
        wt = "INT4" if r["w_int4_mode"] else "INT8"
        print(
            f"{r['n_arr']}x{r['n_arr']:<3} {wt:>4} {r['bw_bytes_per_cycle']:>3} {r['m_batch']:>3} | "
            f"{r['cycles_per_strip']:>8.1f} {r['compute_cycles']:>6,d} {r['mem_rd_cycles']:>6,d} | "
            f"{r['ops_per_cycle']:>7.2f} {r['array_util_pct']:>5.1f}% {r['hw_ai_ops_per_byte']:>7.2f}"
        )


if __name__ == "__main__":
    main()
