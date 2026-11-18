"""Cocotb tests for rtl/requant.v against ref/int8_matmul_ref.py."""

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

from ref.int8_matmul_ref import requantize_int32_to_int8


async def reset_dut(dut, cycles: int = 2) -> None:
    dut.rst_n.value = 0
    dut.in_valid.value = 0
    dut.c_in.value = 0
    dut.bias.value = 0
    dut.mul.value = 0
    dut.shift.value = 0
    dut.rnd_mode.value = 0
    dut.out_zp.value = 0
    dut.res_en.value = 0
    dut.res_in.value = 0
    dut.clamp_lo.value = -128
    dut.clamp_hi.value = 127
    dut.sat_cnt_clr.value = 0
    for _ in range(cycles):
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1


@cocotb.test()
async def test_requant_edge_cases(dut) -> None:
    """Test saturation, zero shift, rounding half-up, and negative inputs."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)

    cases = [
        # (c, mul, shift)
        (0, 1, 0),
        (127, 1, 0),
        (-128, 1, 0),
        (500, 1, 0),          # clamp +127
        (-500, 1, 0),         # clamp -128
        (1, 1, 1),            # +0.5 tie
        (-1, 1, 1),           # -0.5 tie
        (3, 1, 1),            # +1.5 tie
        (-3, 1, 1),           # -1.5 tie
        (2, 1, 2),            # +0.5 tie (shift=2)
        (-2, 1, 2),           # -0.5 tie (shift=2)
        (6, 1, 2),            # +1.5 tie (shift=2)
        (-6, 1, 2),           # -1.5 tie (shift=2)
        (100000, 16384, 20),  # large intermediate
        (-100000, 16384, 20),
        (2147483647, 1, 24),
        (-2147483648, 1, 24),
        (2147483647, 32767, 47),   # max INT32 * max INT16, max shift=47
        (-2147483648, -32768, 47), # min INT32 * min INT16, max shift=47
        (-2147483648, 32767, 47),
        (1000000, -32768, 16),  # min 16-bit signed mul
        (1000000, 32767, 16),   # max 16-bit signed mul
    ]

    for mode in (0, 1, 2):
        for c_val, mul_val, shift_val in cases:
            await FallingEdge(dut.clk)
            dut.in_valid.value = 1
            dut.c_in.value = c_val
            dut.bias.value = 0
            dut.mul.value = mul_val
            dut.shift.value = shift_val
            dut.rnd_mode.value = mode
            dut.out_zp.value = 0
            dut.res_en.value = 0
            dut.res_in.value = 0
            dut.clamp_lo.value = -128
            dut.clamp_hi.value = 127
            await RisingEdge(dut.clk)
            await FallingEdge(dut.clk)
            dut.in_valid.value = 0

            for _ in range(10):
                await RisingEdge(dut.clk)
                await ReadOnly()
                if int(dut.out_valid.value) == 1:
                    break
            assert int(dut.out_valid.value) == 1

            expected = int(
                requantize_int32_to_int8(
                    np.array([c_val], dtype=np.int32), mul_val, shift_val, rnd_mode=mode
                )[0]
            )
            got = dut.q_out.value.to_signed()
            assert got == expected, (
                f"mode={mode} ({c_val}, {mul_val}, {shift_val}): got {got}, expected {expected}"
            )


@cocotb.test()
async def test_requant_random(dut) -> None:
    """Randomized pipelined regression of 500 vectors against requantize_int32_to_int8."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)

    rng = np.random.default_rng(999)
    expected_q: list[int] = []
    for _ in range(500):
        c_val = int(rng.integers(-1_000_000, 1_000_000))
        mul_val = int(rng.integers(-32768, 32768))
        shift_val = int(rng.integers(0, 48))
        mode = int(rng.integers(0, 3))
        expected = int(
            requantize_int32_to_int8(
                np.array([c_val], dtype=np.int32), mul_val, shift_val, rnd_mode=mode
            )[0]
        )
        expected_q.append(expected)

        await FallingEdge(dut.clk)
        dut.in_valid.value = 1
        dut.c_in.value = c_val
        dut.mul.value = mul_val
        dut.shift.value = shift_val
        dut.rnd_mode.value = mode
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.out_valid.value) == 1:
            exp = expected_q.pop(0)
            got = dut.q_out.value.to_signed()
            assert got == exp, f"got {got}, expected {exp}"

    # Drain remaining pipeline stages
    for _ in range(10):
        await FallingEdge(dut.clk)
        dut.in_valid.value = 0
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.out_valid.value) == 1:
            exp = expected_q.pop(0)
            got = dut.q_out.value.to_signed()
            assert got == exp, f"drain got {got}, expected {exp}"
    assert len(expected_q) == 0


def test_requant_runner() -> None:
    sim = os.getenv("SIM", "icarus")
    runner = get_runner(sim)
    runner.build(
        sources=[REPO_ROOT / "rtl" / "requant.v"],
        hdl_toplevel="requant",
        build_dir=REPO_ROOT / "tb" / f"sim_build_requant_{sim}",
        always=True,
    )
    runner.test(
        hdl_toplevel="requant",
        test_module="test_requant",
    )


if __name__ == "__main__":
    test_requant_runner()
