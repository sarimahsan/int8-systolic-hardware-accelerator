"""Cocotb tests for rtl/top.v: double-buffered pipeline, reuse, INT4 weights, hw K-acc, requant, and tiling."""

from __future__ import annotations

from dataclasses import dataclass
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


@dataclass
class TileCmd:
    a_tile: np.ndarray
    b_tile: np.ndarray
    acc_mode: int = 0
    drain_en: int = 1
    requant_en: int = 0
    requant_mul: int = 1
    requant_shift: int = 0
    rnd_mode: int = 0
    skip_load_a: int = 0
    skip_load_b: int = 0
    a_int4_mode: int = 0
    w_int4_mode: int = 0
    m_rows: int = 0
    n_cols: int = 0


def pack_a_beat(
    a_tile: np.ndarray,
    beat_idx: int,
    n_arr: int,
    bw: int,
) -> int:
    """Pack one beat of A[n_arr, K] for either wide (BW >= N_ARR) or narrow (BW < N_ARR) bus."""
    packed = 0
    k_dim = a_tile.shape[1]
    if bw >= n_arr:
        slices_per_beat = bw // n_arr
        k_base = beat_idx * slices_per_beat
        for s in range(slices_per_beat):
            k = k_base + s
            for r in range(n_arr):
                val = int(a_tile[r, k]) if k < k_dim else 0
                packed |= (val & 0xFF) << ((s * n_arr + r) * 8)
    else:
        beats_per_slice = n_arr // bw
        k = beat_idx // beats_per_slice
        sub = beat_idx % beats_per_slice
        r_base = sub * bw
        for off in range(bw):
            r = r_base + off
            val = int(a_tile[r, k]) if (k < k_dim and r < n_arr) else 0
            packed |= (val & 0xFF) << (off * 8)
    return packed


def pack_b_beat(
    b_tile: np.ndarray,
    beat_idx: int,
    n_arr: int,
    bw: int,
    w_int4_mode: int = 0,
) -> int:
    """Pack one beat of B[K, n_arr] as INT8 (or packed signed INT4 nibbles when w_int4_mode=1)."""
    k_dim = b_tile.shape[0]
    if w_int4_mode == 0:
        packed = 0
        if bw >= n_arr:
            slices_per_beat = bw // n_arr
            k_base = beat_idx * slices_per_beat
            for s in range(slices_per_beat):
                k = k_base + s
                for c in range(n_arr):
                    val = int(b_tile[k, c]) if k < k_dim else 0
                    packed |= (val & 0xFF) << ((s * n_arr + c) * 8)
        else:
            beats_per_slice = n_arr // bw
            k = beat_idx // beats_per_slice
            sub = beat_idx % beats_per_slice
            c_base = sub * bw
            for off in range(bw):
                c = c_base + off
                val = int(b_tile[k, c]) if (k < k_dim and c < n_arr) else 0
                packed |= (val & 0xFF) << (off * 8)
        return packed

    # Packed signed INT4: 2*bw weights per beat (low nibble = even elem, high nibble = odd elem)
    elems: list[int] = []
    if 2 * bw >= n_arr:
        slices_per_beat = (2 * bw) // n_arr
        k_base = beat_idx * slices_per_beat
        for s in range(slices_per_beat):
            k = k_base + s
            for c in range(n_arr):
                val = int(b_tile[k, c]) if k < k_dim else 0
                elems.append(val & 0xF)
    else:
        beats_per_slice = n_arr // (2 * bw)
        k = beat_idx // beats_per_slice
        sub = beat_idx % beats_per_slice
        c_base = sub * (2 * bw)
        for off in range(2 * bw):
            c = c_base + off
            val = int(b_tile[k, c]) if (k < k_dim and c < n_arr) else 0
            elems.append(val & 0xF)

    packed = 0
    for byte_idx in range(bw):
        lo = elems[2 * byte_idx]
        hi = elems[2 * byte_idx + 1]
        packed |= ((hi << 4) | lo) << (8 * byte_idx)
    return packed


def unpack_c_beat_int32(raw: int, words_per_beat: int) -> list[int]:
    words = []
    for w in range(words_per_beat):
        val = (raw >> (32 * w)) & 0xFFFFFFFF
        if val & 0x80000000:
            val -= 0x100000000
        words.append(val)
    return words


def unpack_c_beat_int8(raw: int, bw: int) -> list[int]:
    vals = []
    for b in range(bw):
        val = (raw >> (8 * b)) & 0xFF
        if val & 0x80:
            val -= 0x100
        vals.append(val)
    return vals


async def reset_dut(dut, cycles: int = 2) -> None:
    dut.rst_n.value = 0
    dut.start.value = 0
    dut.k_len.value = 0
    dut.m_rows.value = 0
    dut.n_cols.value = 0
    dut.acc_mode.value = 0
    dut.drain_en.value = 1
    dut.requant_en.value = 0
    dut.requant_mul.value = 0
    dut.requant_shift.value = 0
    dut.rnd_mode.value = 0
    dut.skip_load_a.value = 0
    dut.skip_load_b.value = 0
    dut.a_int4_mode.value = 0
    dut.w_int4_mode.value = 0
    dut.err_clr.value = 0
    dut.per_ch_en.value = 0
    dut.lut_en.value = 0
    dut.asym_en.value = 0
    dut.out_zp.value = 0
    dut.clamp_lo.value = -128
    dut.clamp_hi.value = 127
    dut.zp_a.value = 0
    dut.zp_b.value = 0
    dut.asym_k_total.value = 0
    dut.pc_wr_en.value = 0
    dut.pc_wr_idx.value = 0
    dut.pc_wr_mul.value = 1
    dut.pc_wr_shift.value = 0
    dut.pc_wr_bias.value = 0
    dut.lut_wr_en.value = 0
    dut.lut_wr_addr.value = 0
    dut.lut_wr_data.value = 0
    dut.sat_cnt_clr.value = 0
    dut.mem_rd_valid.value = 0
    dut.mem_rd_data.value = 0
    dut.mem_wr_ready.value = 0
    for _ in range(cycles):
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1


async def run_tile_pipeline(
    dut,
    cmds: list[TileCmd],
    stall_rd: bool = False,
    stall_wr: bool = False,
) -> tuple[list[np.ndarray], dict[str, int]]:
    """Stream a sequence of TileCmds through the double-buffered accelerator."""
    n_arr = int(dut.N_ARR.value)
    bw = int(dut.BW_BYTES_PER_CYCLE.value)
    words_per_beat = bw // 4

    issue_idx = 0
    load_idx = 0
    load_active = False
    drain_cmd_queue: list[TileCmd] = [c for c in cmds if c.drain_en]
    drain_idx = 0
    current_drain_buf: list[int] = []
    drained_tiles: list[np.ndarray] = []

    cycle = 0
    saw_busy = False

    while True:
        cycle += 1
        assert cycle < 50000, f"Pipeline timed out at cycle {cycle}"

        await ReadOnly()
        cmd_ready = int(dut.cmd_ready.value)
        busy = int(dut.busy.value)
        rd_req = int(dut.mem_rd_req.value)
        rd_sel = int(dut.mem_rd_sel.value)
        rd_idx = int(dut.mem_rd_idx.value)
        wr_valid = int(dut.mem_wr_valid.value)
        wr_data = int(dut.mem_wr_data.value) if wr_valid else 0

        if busy:
            saw_busy = True

        # Finish once all commands are issued and accelerator returns to idle
        if issue_idx == len(cmds) and saw_busy and not busy:
            stats = {
                "total_cycles": int(dut.total_cycles.value),
                "compute_cycles": int(dut.compute_cycles.value),
                "mem_rd_cycles": int(dut.mem_rd_cycles.value),
                "mem_wr_cycles": int(dut.mem_wr_cycles.value),
                "mem_stall_cycles": int(dut.mem_stall_cycles.value),
            }
            break

        await FallingEdge(dut.clk)

        # Issue next command immediately whenever cmd_ready is high
        if issue_idx < len(cmds) and cmd_ready:
            cmd = cmds[issue_idx]
            dut.start.value = 1
            dut.k_len.value = cmd.a_tile.shape[1]
            dut.m_rows.value = cmd.m_rows if cmd.m_rows > 0 else n_arr
            dut.n_cols.value = cmd.n_cols if cmd.n_cols > 0 else n_arr
            dut.acc_mode.value = cmd.acc_mode
            dut.drain_en.value = cmd.drain_en
            dut.requant_en.value = cmd.requant_en
            dut.requant_mul.value = cmd.requant_mul
            dut.requant_shift.value = cmd.requant_shift
            dut.rnd_mode.value = cmd.rnd_mode
            dut.skip_load_a.value = cmd.skip_load_a
            dut.skip_load_b.value = cmd.skip_load_b
            dut.a_int4_mode.value = cmd.a_int4_mode
            dut.w_int4_mode.value = cmd.w_int4_mode
            issue_idx += 1
        else:
            dut.start.value = 0

        # Advance load_idx past commands that skip both A and B
        while load_idx < issue_idx and cmds[load_idx].skip_load_a and cmds[load_idx].skip_load_b:
            load_idx += 1

        # Respond to Loader read requests
        if rd_req:
            load_active = True
            allow_rd = not (stall_rd and (cycle % 2 == 1))
            if allow_rd:
                active_cmd = cmds[load_idx]
                data = (
                    pack_b_beat(active_cmd.b_tile, rd_idx, n_arr, bw, active_cmd.w_int4_mode)
                    if rd_sel
                    else pack_b_beat(active_cmd.a_tile.T, rd_idx, n_arr, bw, active_cmd.a_int4_mode)
                )
                dut.mem_rd_valid.value = 1
                dut.mem_rd_data.value = data
            else:
                dut.mem_rd_valid.value = 0
                dut.mem_rd_data.value = 0
        else:
            if load_active:
                load_idx += 1
                load_active = False
            dut.mem_rd_valid.value = 0
            dut.mem_rd_data.value = 0

        # Capture drained beats
        if wr_valid:
            allow_wr = not (stall_wr and (cycle % 2 == 0))
            dut.mem_wr_ready.value = 1 if allow_wr else 0
            if allow_wr:
                cur_drain_cmd = drain_cmd_queue[drain_idx]
                if cur_drain_cmd.requant_en:
                    current_drain_buf.extend(unpack_c_beat_int8(wr_data, bw))
                else:
                    current_drain_buf.extend(unpack_c_beat_int32(wr_data, words_per_beat))

                if len(current_drain_buf) >= n_arr * n_arr:
                    dtype = np.int8 if cur_drain_cmd.requant_en else np.int32
                    tile_arr = np.array(current_drain_buf[: n_arr * n_arr], dtype=dtype).reshape(n_arr, n_arr)
                    drained_tiles.append(tile_arr)
                    current_drain_buf = []
                    drain_idx += 1
        else:
            dut.mem_wr_ready.value = 0

        await RisingEdge(dut.clk)

    await FallingEdge(dut.clk)
    dut.start.value = 0
    dut.mem_rd_valid.value = 0
    dut.mem_wr_ready.value = 0

    return drained_tiles, stats


async def run_tiled_matmul(
    dut,
    a: np.ndarray,
    b: np.ndarray,
    requant_en: int = 0,
    requant_mul: int = 1,
    requant_shift: int = 0,
    w_int4_mode: int = 0,
) -> tuple[np.ndarray, dict[str, int]]:
    """Tile arbitrary [M, K] x [K, N] matmul using hardware K-accumulation, bank reuse & double-buffering."""
    n_arr = int(dut.N_ARR.value)
    max_k = int(dut.MAX_K.value)
    m_dim, k_dim = a.shape
    n_dim = b.shape[1]

    cmds: list[TileCmd] = []
    tile_coords: list[tuple[int, int, int, int]] = []
    single_k_chunk = k_dim <= max_k

    for m0 in range(0, m_dim, n_arr):
        m_len = min(n_arr, m_dim - m0)
        for n0 in range(0, n_dim, n_arr):
            n_len = min(n_arr, n_dim - n0)
            k_offsets = list(range(0, k_dim, max_k))
            for k_idx, k0 in enumerate(k_offsets):
                k_len = min(max_k, k_dim - k0)
                a_tile = np.zeros((n_arr, k_len), dtype=np.int8)
                b_tile = np.zeros((k_len, n_arr), dtype=np.int8)
                a_tile[:m_len, :] = a[m0 : m0 + m_len, k0 : k0 + k_len]
                b_tile[:, :n_len] = b[k0 : k0 + k_len, n0 : n0 + n_len]

                is_first_k = k_idx == 0
                is_last_k = k_idx == len(k_offsets) - 1
                skip_a = 1 if (single_k_chunk and n0 > 0) else 0
                cmds.append(
                    TileCmd(
                        a_tile=a_tile,
                        b_tile=b_tile,
                        acc_mode=0 if is_first_k else 1,
                        drain_en=1 if is_last_k else 0,
                        requant_en=requant_en if is_last_k else 0,
                        requant_mul=requant_mul,
                        requant_shift=requant_shift,
                        skip_load_a=skip_a,
                        skip_load_b=0,
                        w_int4_mode=w_int4_mode,
                    )
                )
                if is_last_k:
                    tile_coords.append((m0, m_len, n0, n_len))

    drained_tiles, stats = await run_tile_pipeline(dut, cmds)
    assert len(drained_tiles) == len(tile_coords)

    out_dtype = np.int8 if requant_en else np.int32
    c_out = np.zeros((m_dim, n_dim), dtype=out_dtype)
    for tile_arr, (m0, m_len, n0, n_len) in zip(drained_tiles, tile_coords):
        c_out[m0 : m0 + m_len, n0 : n0 + n_len] = tile_arr[:m_len, :n_len]

    return c_out, stats


@cocotb.test()
async def test_top_with_mem_stalls(dut) -> None:
    """Verify single tile execution and cycle counters with read/write stalls."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)
    n_arr = int(dut.N_ARR.value)

    rng = np.random.default_rng(7)
    a = rng.integers(-128, 128, size=(n_arr, 10), dtype=np.int8)
    b = rng.integers(-128, 128, size=(10, n_arr), dtype=np.int8)

    tiles, stats = await run_tile_pipeline(dut, [TileCmd(a, b)], stall_rd=True, stall_wr=True)
    expected = int8_matmul_ref(a, b)
    assert np.array_equal(tiles[0], expected), f"Stalled tile mismatch:\ngot:\n{tiles[0]}\nexpected:\n{expected}"
    assert stats["compute_cycles"] == 10 + 2 * (n_arr - 1)
    assert stats["mem_stall_cycles"] > 0
    dut._log.info(f"Stalled tile stats: {stats}")


@cocotb.test()
async def test_top_hw_accumulate_and_overlap(dut) -> None:
    """Verify hardware K-accumulation (skipping intermediate drains) and load/compute overlap."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)
    n_arr = int(dut.N_ARR.value)

    rng = np.random.default_rng(42)
    a = rng.integers(-128, 128, size=(n_arr, 96), dtype=np.int8)
    b = rng.integers(-128, 128, size=(96, n_arr), dtype=np.int8)

    cmds = [
        TileCmd(a[:, 0:32], b[0:32, :], acc_mode=0, drain_en=0),
        TileCmd(a[:, 32:64], b[32:64, :], acc_mode=1, drain_en=0),
        TileCmd(a[:, 64:96], b[64:96, :], acc_mode=1, drain_en=1),
    ]
    tiles, stats = await run_tile_pipeline(dut, cmds)
    expected = int8_matmul_ref(a, b)
    assert len(tiles) == 1
    assert np.array_equal(tiles[0], expected)
    unoverlapped = stats["mem_rd_cycles"] + stats["compute_cycles"] + stats["mem_wr_cycles"]
    assert unoverlapped > stats["total_cycles"], (
        f"Expected load/compute overlap, got {stats} (unoverlapped={unoverlapped})"
    )
    dut._log.info(f"Overlap + K-acc stats: {stats}")


@cocotb.test()
async def test_top_bank_reuse(dut) -> None:
    """Verify skip_load_a across N-strips and skip_load_b across M-tiles."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)
    n_arr = int(dut.N_ARR.value)

    rng = np.random.default_rng(303)
    a0 = rng.integers(-128, 128, size=(n_arr, 32), dtype=np.int8)
    a1 = rng.integers(-128, 128, size=(n_arr, 32), dtype=np.int8)
    b0 = rng.integers(-128, 128, size=(32, n_arr), dtype=np.int8)
    b1 = rng.integers(-128, 128, size=(32, n_arr), dtype=np.int8)

    # Sequence: (a0*b0), (a0*b1 reuse A), (a1*b1 reuse B), (a1*b0-no: reload b0, reuse A)
    cmds = [
        TileCmd(a0, b0, skip_load_a=0, skip_load_b=0),
        TileCmd(a0, b1, skip_load_a=1, skip_load_b=0),
        TileCmd(a1, b1, skip_load_a=0, skip_load_b=1),
        TileCmd(a1, b0, skip_load_a=1, skip_load_b=0),
    ]
    tiles, stats = await run_tile_pipeline(dut, cmds)
    assert len(tiles) == 4
    assert np.array_equal(tiles[0], int8_matmul_ref(a0, b0))
    assert np.array_equal(tiles[1], int8_matmul_ref(a0, b1))
    assert np.array_equal(tiles[2], int8_matmul_ref(a1, b1))
    assert np.array_equal(tiles[3], int8_matmul_ref(a1, b0))
    dut._log.info(f"Bank reuse stats: {stats}")


@cocotb.test()
async def test_top_int4_weights(dut) -> None:
    """Verify packed signed INT4 weight loading (w_int4_mode=1) bit-exact vs reference."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)
    n_arr = int(dut.N_ARR.value)

    rng = np.random.default_rng(555)
    a = rng.integers(-128, 128, size=(n_arr, 32), dtype=np.int8)
    b_int4 = rng.integers(-8, 8, size=(32, n_arr), dtype=np.int8)

    tiles_i4, stats_i4 = await run_tile_pipeline(dut, [TileCmd(a, b_int4, w_int4_mode=1)])
    tiles_i8, stats_i8 = await run_tile_pipeline(dut, [TileCmd(a, b_int4, w_int4_mode=0)])
    expected = int8_matmul_ref(a, b_int4)
    assert np.array_equal(tiles_i4[0], expected)
    assert np.array_equal(tiles_i8[0], expected)
    assert stats_i4["mem_rd_cycles"] < stats_i8["mem_rd_cycles"], (
        f"Expected INT4 mode to reduce read cycles: i4={stats_i4}, i8={stats_i8}"
    )
    dut._log.info(f"INT4 vs INT8 read cycles: {stats_i4['mem_rd_cycles']} vs {stats_i8['mem_rd_cycles']}")


@cocotb.test()
async def test_top_requant_drain(dut) -> None:
    """Verify integrated 4-stage INT32 -> INT8 drain-path requantization."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)
    n_arr = int(dut.N_ARR.value)

    rng = np.random.default_rng(77)
    a = rng.integers(-128, 128, size=(n_arr, 32), dtype=np.int8)
    b = rng.integers(-128, 128, size=(32, n_arr), dtype=np.int8)
    mul, shift = 137, 14

    got, stats = await run_tiled_matmul(dut, a, b, requant_en=1, requant_mul=mul, requant_shift=shift)
    expected = requantize_int32_to_int8(int8_matmul_ref(a, b), mul, shift)
    assert np.array_equal(got, expected), f"Requant drain mismatch:\ngot:\n{got}\nexpected:\n{expected}"
    dut._log.info(f"Requant drain stats: {stats}")


@cocotb.test()
async def test_top_tiled_regression(dut) -> None:
    """Randomized regression across multiple shapes (including K > MAX_K) and seeds."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)

    max_k = int(dut.MAX_K.value)
    shapes = [
        (1, 16, 16),
        (4, 32, 8),
        (5, 13, 7),
        (9, 37, 11),
        (4, max_k + 44, 8),
    ]

    for seed in [101, 202]:
        rng = np.random.default_rng(seed)
        for m, k, n in shapes:
            a = rng.integers(-128, 128, size=(m, k), dtype=np.int8)
            b = rng.integers(-128, 128, size=(k, n), dtype=np.int8)
            got, stats = await run_tiled_matmul(dut, a, b)
            expected = int8_matmul_ref(a, b)
            assert np.array_equal(got, expected), f"Shape {(m, k, n)} seed={seed} mismatch"
            dut._log.info(f"Shape {(m, k, n)} seed={seed} -> {stats}")


@cocotb.test()
async def test_top_command_guards(dut) -> None:
    """Verify #8 runtime command guards, R3 skip_load stale check, and err_clr."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)
    n_arr = int(dut.N_ARR.value)
    bw = int(dut.BW_BYTES_PER_CYCLE.value)
    max_k = int(dut.MAX_K.value)

    # 1) R3: skip_load_a on cold bank -> ERR_SKIP_STALE (bit 3)
    await FallingEdge(dut.clk)
    dut.start.value = 1
    dut.k_len.value = 4
    dut.skip_load_a.value = 1
    dut.skip_load_b.value = 1
    dut.drain_en.value = 0
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.start.value = 0
    dut.skip_load_a.value = 0
    dut.skip_load_b.value = 0
    for _ in range(100):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.busy.value) == 0:
            break
    assert (int(dut.err_status.value) & (1 << 3)) != 0, f"Expected ERR_SKIP_STALE, got {bin(int(dut.err_status.value))}"
    assert int(dut.err_cfg.value) == 1

    # Clear error bit 3 via W1C
    await FallingEdge(dut.clk)
    dut.err_clr.value = 1 << 3
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.err_clr.value = 0
    await ReadOnly()
    assert int(dut.err_status.value) == 0
    assert int(dut.err_cfg.value) == 0

    # 2) ERR_K_ZERO (bit 0) + ERR_SHIFT_OVER (bit 2): k_len=0 clamped to 1, shift=50 clamped to 47
    await FallingEdge(dut.clk)
    dut.start.value = 1
    dut.k_len.value = 0
    dut.requant_en.value = 1
    dut.requant_shift.value = 50
    dut.drain_en.value = 1
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.start.value = 0
    dut.requant_en.value = 0
    dut.requant_shift.value = 0

    # Serve 1 slice of A and B (k_len clamped to 1)
    for _ in range(200):
        await ReadOnly()
        if int(dut.busy.value) == 0:
            break
        req = int(dut.mem_rd_req.value)
        wr_v = int(dut.mem_wr_valid.value)
        await FallingEdge(dut.clk)
        dut.mem_rd_valid.value = 1 if req else 0
        dut.mem_rd_data.value = 0
        dut.mem_wr_ready.value = 1 if wr_v else 0
        await RisingEdge(dut.clk)
    err = int(dut.err_status.value)
    assert (err & (1 << 0)) != 0, f"Expected ERR_K_ZERO, got {bin(err)}"
    assert (err & (1 << 2)) != 0, f"Expected ERR_SHIFT_OVER, got {bin(err)}"

    # Clear all errors
    await FallingEdge(dut.clk)
    dut.err_clr.value = 0x7F
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.err_clr.value = 0
    await ReadOnly()
    assert int(dut.err_status.value) == 0

    # 3) ERR_K_OVER (bit 1): k_len > MAX_K clamped to MAX_K
    await FallingEdge(dut.clk)
    dut.start.value = 1
    dut.k_len.value = max_k + 10
    dut.drain_en.value = 0
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.start.value = 0
    for _ in range(max_k * 8 + 200):
        await ReadOnly()
        if int(dut.busy.value) == 0:
            break
        req = int(dut.mem_rd_req.value)
        await FallingEdge(dut.clk)
        dut.mem_rd_valid.value = 1 if req else 0
        dut.mem_rd_data.value = 0
        await RisingEdge(dut.clk)
    err = int(dut.err_status.value)
    assert (err & (1 << 1)) != 0, f"Expected ERR_K_OVER, got {bin(err)}"
    assert int(dut.busy.value) == 0


@cocotb.test()
async def test_top_x_prop_and_mid_reset(dut) -> None:
    """Verify no X/Z on control outputs after reset, and clean mid-transaction reset recovery."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)
    await ReadOnly()

    for sig_name in (
        "cmd_ready",
        "done",
        "busy",
        "err_cfg",
        "err_status",
        "mem_rd_req",
        "mem_rd_sel",
        "mem_rd_idx",
        "mem_wr_valid",
    ):
        val = str(getattr(dut, sig_name).value)
        assert "x" not in val.lower() and "z" not in val.lower(), f"X/Z on {sig_name}: {val}"

    assert int(dut.cmd_ready.value) == 1
    assert int(dut.busy.value) == 0

    # Start a tile, then assert rst_n=0 mid-load
    n_arr = int(dut.N_ARR.value)
    await FallingEdge(dut.clk)
    dut.start.value = 1
    dut.k_len.value = 16
    dut.drain_en.value = 1
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.start.value = 0
    for _ in range(4):
        await RisingEdge(dut.clk)

    # Assert reset mid-transaction
    await reset_dut(dut)
    await ReadOnly()
    assert int(dut.busy.value) == 0
    assert int(dut.cmd_ready.value) == 1
    assert int(dut.mem_wr_valid.value) == 0
    await RisingEdge(dut.clk)

    # Verify normal operation after reset recovery
    rng = np.random.default_rng(314)
    a = rng.integers(-128, 128, size=(n_arr, 8), dtype=np.int8)
    b = rng.integers(-128, 128, size=(8, n_arr), dtype=np.int8)
    tiles, _ = await run_tile_pipeline(dut, [TileCmd(a, b)])
    assert np.array_equal(tiles[0], int8_matmul_ref(a, b))


@cocotb.test()
async def test_top_directed_corners(dut) -> None:
    """Directed corner cases: -128/+127, alternating signs, k=1, k=MAX_K, shift=0/47, mul=+-32768/32767."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)
    n_arr = int(dut.N_ARR.value)
    max_k = int(dut.MAX_K.value)

    alt_a = np.array([((-128 if (i + j) % 2 == 0 else 127) for j in range(max_k)) for i in range(n_arr)])
    alt_a = np.fromfunction(lambda r, k: np.where((r + k) % 2 == 0, -128, 127), (n_arr, max_k), dtype=int).astype(np.int8)
    alt_b = np.fromfunction(lambda k, c: np.where((k + c) % 2 == 0, 127, -128), (max_k, n_arr), dtype=int).astype(np.int8)

    corners = [
        (np.full((n_arr, 1), -128, dtype=np.int8), np.full((1, n_arr), -128, dtype=np.int8), 0, 1, 0, 0),
        (np.full((n_arr, max_k), -128, dtype=np.int8), np.full((max_k, n_arr), -128, dtype=np.int8), 1, 32767, 47, 1),
        (np.full((n_arr, max_k), -128, dtype=np.int8), np.full((max_k, n_arr), 127, dtype=np.int8), 1, -32768, 47, 2),
        (alt_a, alt_b, 1, 1, 0, 0),
    ]

    for idx, (a, b, rq_en, mul, shift, rmode) in enumerate(corners):
        tiles, _ = await run_tile_pipeline(
            dut,
            [TileCmd(a, b, requant_en=rq_en, requant_mul=mul, requant_shift=shift, rnd_mode=rmode)],
        )
        ref_i32 = int8_matmul_ref(a, b)
        exp = requantize_int32_to_int8(ref_i32, mul, shift, rnd_mode=rmode) if rq_en else ref_i32
        assert np.array_equal(tiles[0], exp), f"Directed corner {idx} mismatch"


@cocotb.test()
async def test_top_stress_50_tiles(dut) -> None:
    """50-tile randomized pipeline stress with backpressure, varied k_len, requant, and INT4."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)
    n_arr = int(dut.N_ARR.value)
    max_k = int(dut.MAX_K.value)
    seed = 20261118
    dut._log.info(f"test_top_stress_50_tiles seed={seed}")
    rng = np.random.default_rng(seed)

    cmds: list[TileCmd] = []
    expected_outputs: list[np.ndarray] = []
    acc_buf = np.zeros((n_arr, n_arr), dtype=np.int32)

    for i in range(50):
        k_val = int(rng.choice([1, 2, 3, 4, 7, 16, max_k]))
        w_i4 = int(rng.integers(0, 2))
        a = rng.integers(-128, 128, size=(n_arr, k_val), dtype=np.int8)
        b = rng.integers(-8, 8, size=(k_val, n_arr), dtype=np.int8) if w_i4 else rng.integers(-128, 128, size=(k_val, n_arr), dtype=np.int8)
        acc_mode = 1 if (i > 0 and not cmds[-1].drain_en) else 0
        drain_en = 1 if (i == 49 or rng.integers(0, 3) != 0) else 0
        rq_en = int(rng.integers(0, 2)) if drain_en else 0
        mul = int(rng.integers(-32768, 32768))
        shift = int(rng.integers(0, 48))
        rmode = int(rng.integers(0, 3))

        cmds.append(
            TileCmd(
                a_tile=a,
                b_tile=b,
                acc_mode=acc_mode,
                drain_en=drain_en,
                requant_en=rq_en,
                requant_mul=mul,
                requant_shift=shift,
                rnd_mode=rmode,
                w_int4_mode=w_i4,
            )
        )
        tile_p = int8_matmul_ref(a, b)
        acc_buf = (acc_buf + tile_p) if acc_mode else tile_p
        if drain_en:
            expected_outputs.append(
                requantize_int32_to_int8(acc_buf, mul, shift, rnd_mode=rmode) if rq_en else acc_buf.copy()
            )

    tiles, stats = await run_tile_pipeline(dut, cmds, stall_rd=True, stall_wr=True)
    assert len(tiles) == len(expected_outputs)
    for idx, (got, exp) in enumerate(zip(tiles, expected_outputs)):
        assert np.array_equal(got, exp), f"50-tile stress mismatch at drained tile {idx}"
    dut._log.info(f"50-tile stress passed: {stats}")


@cocotb.test()
async def test_top_watchdog_timeout(dut) -> None:
    """Verify #8 watchdog timer raises ERR_TIMEOUT and recovers FSMs to idle."""
    if int(dut.WD_CYCLES.value) > 64:
        dut._log.info("Skipping watchdog test when WD_CYCLES > 64")
        return

    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)

    await FallingEdge(dut.clk)
    dut.start.value = 1
    dut.k_len.value = 4
    dut.drain_en.value = 1
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.start.value = 0

    # Keep mem_rd_valid=0 to trigger watchdog timeout
    for _ in range(int(dut.WD_CYCLES.value) + 10):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if (int(dut.err_status.value) & (1 << 6)) != 0:
            break

    assert (int(dut.err_status.value) & (1 << 6)) != 0, "Expected ERR_TIMEOUT"
    assert int(dut.busy.value) == 0, "Expected FSMs to return to idle after watchdog timeout"


@cocotb.test()
async def test_top_phase3_numerics(dut) -> None:
    """Verify #16 (out_zp, clamp, sat_cnt), #17 (per-ch + bias + LUT), #18 (asym zp), #19 (W4A4)."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)
    n_arr = int(dut.N_ARR.value)
    rng = np.random.default_rng(202603)

    # 1) #16 + #17: Per-channel mul[c], shift[c], bias[c], out_zp, ReLU clamp [0, 127], and LUT
    pc_mul = [120, -90, 200, 64]
    pc_shift = [8, 7, 9, 6]
    pc_bias = [500, -300, 1024, 0]
    for c in range(n_arr):
        await FallingEdge(dut.clk)
        dut.pc_wr_en.value = 1
        dut.pc_wr_idx.value = c
        dut.pc_wr_mul.value = pc_mul[c]
        dut.pc_wr_shift.value = pc_shift[c]
        dut.pc_wr_bias.value = pc_bias[c]
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.pc_wr_en.value = 0

    # Program LUT: f(x) = x // 2 (arithmetic) for testing
    for addr in range(256):
        signed_x = addr - 256 if addr >= 128 else addr
        await FallingEdge(dut.clk)
        dut.lut_wr_en.value = 1
        dut.lut_wr_addr.value = addr
        dut.lut_wr_data.value = signed_x // 2
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.lut_wr_en.value = 0

    dut.per_ch_en.value = 1
    dut.lut_en.value = 1
    dut.out_zp.value = 5
    dut.clamp_lo.value = 0
    dut.clamp_hi.value = 127

    a = rng.integers(-64, 64, size=(n_arr, 16), dtype=np.int8)
    b = rng.integers(-64, 64, size=(16, n_arr), dtype=np.int8)
    tiles, _ = await run_tile_pipeline(dut, [TileCmd(a, b, requant_en=1)])
    c_i32 = int8_matmul_ref(a, b)
    exp = np.zeros((n_arr, n_arr), dtype=np.int8)
    for r in range(n_arr):
        for c in range(n_arr):
            val = np.int32(int(c_i32[r, c]) + pc_bias[c])
            prod = int(val) * pc_mul[c]
            sh = pc_shift[c]
            if sh > 0:
                prod = (prod + (1 << (sh - 1))) >> sh
            q = np.clip(prod + 5, 0, 127)
            exp[r, c] = np.int8(int(q) // 2)
    assert np.array_equal(tiles[0], exp), f"Phase 3 per-ch+bias+zp+ReLU+LUT mismatch:\ngot:\n{tiles[0]}\nexp:\n{exp}"

    # 2) #18 + #19: Asymmetric zero-point (A - zp_a)(B - zp_b) with W4A4 (a_int4_mode=1, w_int4_mode=1)
    await FallingEdge(dut.clk)
    dut.per_ch_en.value = 0
    dut.lut_en.value = 0
    dut.out_zp.value = 0
    dut.clamp_lo.value = -128
    dut.clamp_hi.value = 127
    dut.asym_en.value = 1
    zp_a, zp_b = -3, 2
    k_asym = 16
    dut.zp_a.value = zp_a
    dut.zp_b.value = zp_b
    dut.asym_k_total.value = k_asym

    a4 = rng.integers(-8, 8, size=(n_arr, k_asym), dtype=np.int8)
    b4 = rng.integers(-8, 8, size=(k_asym, n_arr), dtype=np.int8)
    tiles_asym, _ = await run_tile_pipeline(
        dut,
        [TileCmd(a4, b4, requant_en=1, requant_mul=1, requant_shift=0, a_int4_mode=1, w_int4_mode=1)],
    )
    exp_i32 = np.matmul(a4.astype(np.int32) - zp_a, b4.astype(np.int32) - zp_b, dtype=np.int32)
    exp_asym = requantize_int32_to_int8(exp_i32, 1, 0)
    assert np.array_equal(tiles_asym[0], exp_asym), f"Asym W4A4 mismatch:\ngot:\n{tiles_asym[0]}\nexp:\n{exp_asym}"


def _build_and_run(build_name: str, params: dict[str, int], test_filter: str | None = None) -> None:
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
        ],
        hdl_toplevel="top",
        parameters=params,
        defines={"ASSERT_ON": "1"},
        build_dir=REPO_ROOT / "tb" / f"sim_build_{build_name}_{sim}",
        always=True,
    )
    runner.test(
        hdl_toplevel="top",
        test_module="test_top",
        testcase=test_filter,
    )


def test_top_4x4_runner() -> None:
    _build_and_run("top_4x4", {"N_ARR": 4, "MAX_K": 64, "BW_BYTES_PER_CYCLE": 8})


def test_top_16x16_narrow_bus_runner() -> None:
    _build_and_run(
        "top_16x16_bw8",
        {"N_ARR": 16, "MAX_K": 32, "BW_BYTES_PER_CYCLE": 8},
        test_filter="test_top_hw_accumulate_and_overlap,test_top_int4_weights",
    )


def test_top_watchdog_runner() -> None:
    _build_and_run(
        "top_watchdog",
        {"N_ARR": 4, "MAX_K": 16, "BW_BYTES_PER_CYCLE": 8, "WD_CYCLES": 16},
        test_filter="test_top_watchdog_timeout",
    )


if __name__ == "__main__":
    test_top_4x4_runner()
    test_top_16x16_narrow_bus_runner()
