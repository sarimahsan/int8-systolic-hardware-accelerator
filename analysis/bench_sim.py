"""Cocotb benchmark for Week 5: streams multi-strip Qwen2.5-0.5B K=896 decode layers."""

from __future__ import annotations

import json
import os
from pathlib import Path
import sys
import numpy as np
import cocotb
from cocotb.clock import Clock

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))
if str(REPO_ROOT / "tb") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "tb"))

from test_top import TileCmd, reset_dut, run_tile_pipeline


@cocotb.test()
async def bench_qwen_decode_layer(dut) -> None:
    """Measure pipelined multi-strip RTL cycles for A[M, K] x B[K, N_STRIPS * N_ARR]."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)

    n_arr = int(dut.N_ARR.value)
    max_k = int(dut.MAX_K.value)
    bw = int(dut.BW_BYTES_PER_CYCLE.value)
    m_batch = int(os.environ.get("BENCH_M", str(n_arr)))
    k_dim = int(os.environ.get("BENCH_K", "896"))
    n_strips = int(os.environ.get("BENCH_N_STRIPS", "8"))
    requant_en = int(os.environ.get("BENCH_REQUANT", "1"))
    reuse_a = int(os.environ.get("BENCH_REUSE_A", "1"))
    reuse_b = int(os.environ.get("BENCH_REUSE_B", "1"))
    w_int4_mode = int(os.environ.get("BENCH_W_INT4", "0"))
    out_path = Path(os.environ["BENCH_OUT_JSON"])

    rng = np.random.default_rng(42)
    n_total = n_strips * n_arr
    a = rng.integers(-128, 128, size=(m_batch, k_dim), dtype=np.int8)
    b = (
        rng.integers(-8, 8, size=(k_dim, n_total), dtype=np.int8)
        if w_int4_mode
        else rng.integers(-128, 128, size=(k_dim, n_total), dtype=np.int8)
    )

    cmds: list[TileCmd] = []
    m_tiles = (m_batch + n_arr - 1) // n_arr
    k_offsets = list(range(0, k_dim, max_k))
    single_k = len(k_offsets) == 1

    # Order outer=N_strips when m_tiles==1 (reuse A across all N_strips),
    # or outer=N_strips inner=M_tiles when single_k (reuse B across M_tiles).
    a_bytes_read = 0
    b_bytes_read = 0
    for n_idx in range(n_strips):
        n0 = n_idx * n_arr
        for m_idx in range(m_tiles):
            m0 = m_idx * n_arr
            m_len = min(n_arr, m_batch - m0)
            for k_idx, k0 in enumerate(k_offsets):
                k_len = min(max_k, k_dim - k0)
                a_tile = np.zeros((n_arr, k_len), dtype=np.int8)
                b_tile = np.zeros((k_len, n_arr), dtype=np.int8)
                a_tile[:m_len, :] = a[m0 : m0 + m_len, k0 : k0 + k_len]
                b_tile[:, :] = b[k0 : k0 + k_len, n0 : n0 + n_arr]

                is_first_k = k_idx == 0
                is_last_k = k_idx == len(k_offsets) - 1
                skip_a = 1 if (reuse_a and single_k and m_tiles == 1 and n_idx > 0) else 0
                skip_b = 1 if (reuse_b and single_k and m_idx > 0) else 0

                if not skip_a:
                    a_bytes_read += n_arr * k_len
                if not skip_b:
                    b_bytes_read += (k_len * n_arr) // (2 if w_int4_mode else 1)

                cmds.append(
                    TileCmd(
                        a_tile=a_tile,
                        b_tile=b_tile,
                        acc_mode=0 if is_first_k else 1,
                        drain_en=1 if is_last_k else 0,
                        requant_en=requant_en if is_last_k else 0,
                        requant_mul=1,
                        requant_shift=10,
                        skip_load_a=skip_a,
                        skip_load_b=skip_b,
                        w_int4_mode=w_int4_mode,
                    )
                )

    tiles, stats = await run_tile_pipeline(dut, cmds)
    assert len(tiles) == n_strips * m_tiles

    useful_ops = 2 * m_batch * k_dim * n_total
    c_bytes_written = n_strips * m_tiles * n_arr * n_arr * (1 if requant_en else 4)
    hw_bytes_total = a_bytes_read + b_bytes_read + c_bytes_written

    record = {
        "n_arr": n_arr,
        "max_k": max_k,
        "bw_bytes_per_cycle": bw,
        "m_batch": m_batch,
        "k_dim": k_dim,
        "n_strips": n_strips,
        "n_total": n_total,
        "w_int4_mode": w_int4_mode,
        "reuse_a": reuse_a,
        "reuse_b": reuse_b,
        "requant_en": requant_en,
        "total_cycles": stats["total_cycles"],
        "cycles_per_strip": stats["total_cycles"] / n_strips,
        "compute_cycles": stats["compute_cycles"],
        "mem_rd_cycles": stats["mem_rd_cycles"],
        "mem_wr_cycles": stats["mem_wr_cycles"],
        "mem_stall_cycles": stats["mem_stall_cycles"],
        "useful_ops": useful_ops,
        "hw_bytes_moved": hw_bytes_total,
        "hw_ai_ops_per_byte": useful_ops / hw_bytes_total,
        "ops_per_cycle": useful_ops / stats["total_cycles"],
        "array_util_pct": 100.0 * useful_ops / (2 * n_arr * n_arr * stats["total_cycles"]),
    }

    existing: list[dict] = []
    if out_path.exists():
        existing = json.loads(out_path.read_text())
    existing.append(record)
    out_path.write_text(json.dumps(existing, indent=2) + "\n")
