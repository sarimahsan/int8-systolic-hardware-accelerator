"""Cocotb tests for rtl/gemm_top.v: GEMM sequencer (#21), A/B-stationary reuse (#22), and #4 ragged tiles."""

from __future__ import annotations

from pathlib import Path
import os
import sys
import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge
from cocotb_tools.runner import get_runner

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from ref.int8_matmul_ref import int8_matmul_ref, requantize_int32_to_int8
from tb.test_top import pack_a_beat, pack_b_beat, unpack_c_beat_int32, unpack_c_beat_int8


async def reset_gemm_dut(dut, cycles: int = 2) -> None:
    dut.rst_n.value = 0
    dut.gemm_valid.value = 0
    dut.gemm_m.value = 0
    dut.gemm_n.value = 0
    dut.gemm_k.value = 0
    dut.gemm_loop_order.value = 0
    dut.gemm_w_int4.value = 0
    dut.gemm_requant_en.value = 0
    dut.gemm_requant_mul.value = 0
    dut.gemm_requant_shift.value = 0
    dut.gemm_rnd_mode.value = 0
    dut.err_clr.value = 0
    dut.mem_rd_valid.value = 0
    dut.mem_rd_data.value = 0
    dut.mem_wr_ready.value = 0
    for _ in range(cycles):
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1


async def run_gemm(
    dut,
    a: np.ndarray,
    b: np.ndarray,
    loop_order: int = 0,
    requant_en: int = 0,
    requant_mul: int = 1,
    requant_shift: int = 0,
    rnd_mode: int = 0,
) -> np.ndarray:
    n_arr = int(dut.N_ARR.value)
    max_k = int(dut.MAX_K.value)
    bw = int(dut.BW_BYTES_PER_CYCLE.value)
    words_per_beat = bw // 4

    m, k = a.shape
    _, n = b.shape
    m_pad = ((m + n_arr - 1) // n_arr) * n_arr
    n_pad = ((n + n_arr - 1) // n_arr) * n_arr
    a_pad = np.zeros((m_pad, k), dtype=np.int8)
    b_pad = np.zeros((k, n_pad), dtype=np.int8)
    a_pad[:m, :n] if False else None
    a_pad[:m, :] = a
    b_pad[:, :n] = b

    # Build expected tile load schedule matching gemm_sequencer
    k_chunks = (k + max_k - 1) // max_k
    m_tiles = range(0, m, n_arr)
    n_tiles = range(0, n, n_arr)
    single_k = k <= max_k

    load_queue: list[tuple[np.ndarray, np.ndarray, bool, bool]] = []
    drain_coords: list[tuple[int, int]] = []

    if loop_order == 0:
        for mt in m_tiles:
            for nt in n_tiles:
                skip_a = single_k and (nt > 0)
                for kc in range(0, k, max_k):
                    k_len = min(max_k, k - kc)
                    a_sub = a_pad[mt : mt + n_arr, kc : kc + k_len]
                    b_sub = b_pad[kc : kc + k_len, nt : nt + n_arr]
                    load_queue.append((a_sub, b_sub, skip_a, False))
                    if kc + max_k >= k:
                        drain_coords.append((mt, nt))
    else:
        for nt in n_tiles:
            for mt in m_tiles:
                skip_b = single_k and (mt > 0)
                for kc in range(0, k, max_k):
                    k_len = min(max_k, k - kc)
                    a_sub = a_pad[mt : mt + n_arr, kc : kc + k_len]
                    b_sub = b_pad[kc : kc + k_len, nt : nt + n_arr]
                    load_queue.append((a_sub, b_sub, False, skip_b))
                    if kc + max_k >= k:
                        drain_coords.append((mt, nt))

    # Issue single GEMM descriptor
    await FallingEdge(dut.clk)
    dut.gemm_valid.value = 1
    dut.gemm_m.value = m
    dut.gemm_n.value = n
    dut.gemm_k.value = k
    dut.gemm_loop_order.value = loop_order
    dut.gemm_w_int4.value = 0
    dut.gemm_requant_en.value = requant_en
    dut.gemm_requant_mul.value = requant_mul
    dut.gemm_requant_shift.value = requant_shift
    dut.gemm_rnd_mode.value = rnd_mode
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.gemm_valid.value = 0

    out_dtype = np.int8 if requant_en else np.int32
    c_out = np.zeros((m_pad, n_pad), dtype=out_dtype)

    load_idx = 0
    load_active = False
    drain_idx = 0
    cur_buf: list[int] = []

    for cycle in range(50000):
        await ReadOnly()
        busy = int(dut.gemm_busy.value)
        rd_req = int(dut.mem_rd_req.value)
        rd_sel = int(dut.mem_rd_sel.value)
        rd_idx = int(dut.mem_rd_idx.value)
        wr_valid = int(dut.mem_wr_valid.value)
        wr_data = int(dut.mem_wr_data.value) if wr_valid else 0

        if not busy and drain_idx == len(drain_coords):
            break

        await FallingEdge(dut.clk)
        while load_idx < len(load_queue) and load_queue[load_idx][2] and load_queue[load_idx][3]:
            load_idx += 1

        if rd_req:
            load_active = True
            a_sub, b_sub, _, _ = load_queue[load_idx]
            data = pack_b_beat(b_sub, rd_idx, n_arr, bw, 0) if rd_sel else pack_a_beat(a_sub, rd_idx, n_arr, bw)
            dut.mem_rd_valid.value = 1
            dut.mem_rd_data.value = data
        else:
            if load_active:
                load_idx += 1
                load_active = False
            dut.mem_rd_valid.value = 0
            dut.mem_rd_data.value = 0

        if wr_valid:
            dut.mem_wr_ready.value = 1
            if requant_en:
                cur_buf.extend(unpack_c_beat_int8(wr_data, bw))
            else:
                cur_buf.extend(unpack_c_beat_int32(wr_data, words_per_beat))
            if len(cur_buf) >= n_arr * n_arr:
                mt, nt = drain_coords[drain_idx]
                c_out[mt : mt + n_arr, nt : nt + n_arr] = np.array(
                    cur_buf[: n_arr * n_arr], dtype=out_dtype
                ).reshape(n_arr, n_arr)
                cur_buf.clear()
                drain_idx += 1
        else:
            dut.mem_wr_ready.value = 0

        await RisingEdge(dut.clk)
    else:
        raise AssertionError("GEMM timed out")

    return c_out[:m, :n]


@cocotb.test()
async def test_gemm_sequencer_reuse_and_ragged(dut) -> None:
    """Verify A-stationary, B-stationary, ragged shapes, K-split, and requant via gemm_top."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_gemm_dut(dut)

    rng = np.random.default_rng(777)

    # 1) A-stationary (loop_order=0) with reuse
    a1 = rng.integers(-128, 128, size=(8, 16), dtype=np.int8)
    b1 = rng.integers(-128, 128, size=(16, 12), dtype=np.int8)
    got1 = await run_gemm(dut, a1, b1, loop_order=0)
    assert np.array_equal(got1, int8_matmul_ref(a1, b1))
    skipped_after_1 = int(dut.loads_skipped.value)
    assert skipped_after_1 == 4, f"Expected 4 A-reuse skips on 2x3 tiles, got {skipped_after_1}"

    # 2) B-stationary (loop_order=1) with ragged M, N and requant
    a2 = rng.integers(-128, 128, size=(7, 16), dtype=np.int8)
    b2 = rng.integers(-128, 128, size=(16, 9), dtype=np.int8)
    got2 = await run_gemm(dut, a2, b2, loop_order=1, requant_en=1, requant_mul=113, requant_shift=12, rnd_mode=2)
    exp2 = requantize_int32_to_int8(int8_matmul_ref(a2, b2), 113, 12, rnd_mode=2)
    assert np.array_equal(got2, exp2)

    # 3) K > MAX_K (hardware K-accumulation across 2 chunks)
    max_k = int(dut.MAX_K.value)
    a3 = rng.integers(-128, 128, size=(5, max_k + 12), dtype=np.int8)
    b3 = rng.integers(-128, 128, size=(max_k + 12, 6), dtype=np.int8)
    got3 = await run_gemm(dut, a3, b3, loop_order=0)
    assert np.array_equal(got3, int8_matmul_ref(a3, b3))


def test_gemm_top_runner() -> None:
    sim = os.getenv("SIM", "icarus")
    runner = get_runner(sim)
    runner.build(
        sources=[
            REPO_ROOT / "rtl" / "sram_dp.v",
            REPO_ROOT / "rtl" / "skid_buf.v",
            REPO_ROOT / "rtl" / "pe.v",
            REPO_ROOT / "rtl" / "array.v",
            REPO_ROOT / "rtl" / "epilogue_tables.v",
            REPO_ROOT / "rtl" / "requant.v",
            REPO_ROOT / "rtl" / "buffers.v",
            REPO_ROOT / "rtl" / "controller.v",
            REPO_ROOT / "rtl" / "top.v",
            REPO_ROOT / "rtl" / "gemm_sequencer.v",
            REPO_ROOT / "rtl" / "gemm_top.v",
        ],
        hdl_toplevel="gemm_top",
        parameters={"N_ARR": 4, "MAX_K": 32, "BW_BYTES_PER_CYCLE": 8},
        defines={"ASSERT_ON": "1"},
        build_dir=REPO_ROOT / "tb" / f"sim_build_gemm_top_{sim}",
        always=True,
    )
    runner.test(
        hdl_toplevel="gemm_top",
        test_module="test_gemm_top",
    )


if __name__ == "__main__":
    test_gemm_top_runner()
