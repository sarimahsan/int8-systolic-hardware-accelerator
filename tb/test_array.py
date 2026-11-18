"""Cocotb tests for rtl/array.v against ref/int8_matmul_ref.py."""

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

from ref.int8_matmul_ref import generate_edge_cases, int8_matmul_ref


def pack_int8_vec(vals: list[int] | np.ndarray) -> int:
    """Pack N signed int8 values into an (N*8)-bit unsigned integer."""
    packed = 0
    for idx, val in enumerate(vals):
        packed |= (int(val) & 0xFF) << (8 * idx)
    return packed


def unpack_c_out(raw: int, n: int) -> np.ndarray:
    """Unpack (N*N*32)-bit c_out bus into an (N, N) int32 numpy array."""
    out = np.zeros((n, n), dtype=np.int32)
    for r in range(n):
        for c in range(n):
            word = (raw >> (32 * (r * n + c))) & 0xFFFFFFFF
            if word & 0x80000000:
                word -= 0x100000000
            out[r, c] = np.int32(word)
    return out


async def reset_dut(dut, cycles: int = 2) -> None:
    dut.rst_n.value = 0
    dut.clear_acc.value = 0
    dut.en.value = 0
    dut.a_row.value = 0
    dut.b_col.value = 0
    for _ in range(cycles):
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    # Accumulator datapath has no async reset (R8); clear_acc=1 initializes it.
    dut.clear_acc.value = 1
    await RisingEdge(dut.clk)
    await ReadOnly()
    n = int(dut.N.value)
    assert np.array_equal(unpack_c_out(int(dut.c_out.value), n), np.zeros((n, n), dtype=np.int32))
    await FallingEdge(dut.clk)
    dut.clear_acc.value = 0


async def run_matmul_tile(
    dut,
    a: np.ndarray,
    b: np.ndarray,
    n: int = 4,
    stall_cycles: set[int] | None = None,
) -> np.ndarray:
    """Clear accumulators, stream skewed A[n, K] and B[K, n], return C[n, n]."""
    k_dim = a.shape[1]
    assert a.shape == (n, k_dim) and b.shape == (k_dim, n)
    total_cycles = k_dim + 2 * (n - 1)

    # Clear accumulators for 1 cycle before streaming
    await FallingEdge(dut.clk)
    dut.clear_acc.value = 1
    dut.en.value = 0
    dut.a_row.value = 0
    dut.b_col.value = 0
    await RisingEdge(dut.clk)

    t = 0
    step = 0
    while t < total_cycles:
        await FallingEdge(dut.clk)
        dut.clear_acc.value = 0
        if stall_cycles and step in stall_cycles:
            dut.en.value = 0
            dut.a_row.value = 0
            dut.b_col.value = 0
            await RisingEdge(dut.clk)
            step += 1
            continue

        a_vec = [
            int(a[r, t - r]) if 0 <= (t - r) < k_dim else 0
            for r in range(n)
        ]
        b_vec = [
            int(b[t - c, c]) if 0 <= (t - c) < k_dim else 0
            for c in range(n)
        ]
        dut.en.value = 1
        dut.a_row.value = pack_int8_vec(a_vec)
        dut.b_col.value = pack_int8_vec(b_vec)
        await RisingEdge(dut.clk)
        t += 1
        step += 1

    # Deassert en and sample accumulated outputs
    await FallingEdge(dut.clk)
    dut.en.value = 0
    dut.a_row.value = 0
    dut.b_col.value = 0
    await ReadOnly()
    return unpack_c_out(int(dut.c_out.value), n)


@cocotb.test()
async def test_array_edge_cases(dut) -> None:
    """Verify all 4x4 edge cases from ref/int8_matmul_ref.py."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)
    n = int(dut.N.value)

    for name, a, b in generate_edge_cases(size=n):
        got = await run_matmul_tile(dut, a, b, n=n)
        expected = int8_matmul_ref(a, b)
        assert np.array_equal(got, expected), (
            f"Edge case '{name}' mismatch:\ngot:\n{got}\nexpected:\n{expected}"
        )


@cocotb.test()
async def test_array_random_k_and_stalls(dut) -> None:
    """Verify randomized 4xK * Kx4 matmuls across multiple K values and stalls."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)
    n = int(dut.N.value)
    rng = np.random.default_rng(2026)

    for k_dim in [1, 2, 4, 7, 16, 32]:
        for trial in range(3):
            a = rng.integers(-128, 128, size=(n, k_dim), dtype=np.int8)
            b = rng.integers(-128, 128, size=(k_dim, n), dtype=np.int8)
            stalls = {1, 4} if (k_dim >= 4 and trial == 1) else None
            got = await run_matmul_tile(dut, a, b, n=n, stall_cycles=stalls)
            expected = int8_matmul_ref(a, b)
            assert np.array_equal(got, expected), (
                f"Random K={k_dim} trial={trial} mismatch:\ngot:\n{got}\nexpected:\n{expected}"
            )


def test_array_runner() -> None:
    sim = os.getenv("SIM", "icarus")
    waves = os.getenv("WAVES", "0") == "1"
    runner = get_runner(sim)
    runner.build(
        sources=[REPO_ROOT / "rtl" / "pe.v", REPO_ROOT / "rtl" / "array.v"],
        hdl_toplevel="array",
        build_dir=REPO_ROOT / "tb" / f"sim_build_array_{sim}",
        waves=waves,
        always=True,
    )
    runner.test(
        hdl_toplevel="array",
        test_module="test_array",
        waves=waves,
    )


if __name__ == "__main__":
    test_array_runner()
