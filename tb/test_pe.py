"""Cocotb unit tests for rtl/pe.v."""

from __future__ import annotations

from pathlib import Path
import os
import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge
from cocotb_tools.runner import get_runner


async def reset_dut(dut, cycles: int = 2) -> None:
    dut.rst_n.value = 0
    dut.clear_acc.value = 0
    dut.en.value = 0
    dut.a_in.value = 0
    dut.b_in.value = 0
    for _ in range(cycles):
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    # Datapath registers have no async reset (R8); clear_acc=1 initializes them cleanly.
    dut.clear_acc.value = 1
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert dut.a_out.value.to_signed() == 0
    assert dut.b_out.value.to_signed() == 0
    assert dut.acc_out.value.to_signed() == 0
    await FallingEdge(dut.clk)
    dut.clear_acc.value = 0


@cocotb.test()
async def test_pe_edge_cases(dut) -> None:
    """Test reset, en gating, clear_acc, and INT8 extreme values."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)

    # Drive edge cases on negedge / after RisingEdge
    vectors = [
        # (en, clear_acc, a, b, expected_a_out, expected_b_out, expected_acc)
        (1, 0, -128, -128, -128, -128, 16384),
        (1, 0, -128, 127, -128, 127, 16384 - 16256),  # 128
        (1, 0, 127, 127, 127, 127, 128 + 16129),      # 16257
        (0, 0, -1, -1, 127, 127, 16257),              # en=0 holds all outputs
        (0, 1, 5, 6, 127, 127, 0),                    # clear_acc=1 clears acc even if en=0
        (1, 0, -5, 10, -5, 10, -50),                  # fresh accumulation
        (1, 1, 12, 12, 12, 12, 0),                    # clear_acc overrides accumulate, en passes a/b
    ]

    for en, clr, a, b, exp_a, exp_b, exp_acc in vectors:
        await FallingEdge(dut.clk)
        dut.en.value = en
        dut.clear_acc.value = clr
        dut.a_in.value = a
        dut.b_in.value = b
        await RisingEdge(dut.clk)
        await ReadOnly()
        assert dut.a_out.value.to_signed() == exp_a, (
            f"a_out mismatch: got {dut.a_out.value.to_signed()}, expected {exp_a}"
        )
        assert dut.b_out.value.to_signed() == exp_b, (
            f"b_out mismatch: got {dut.b_out.value.to_signed()}, expected {exp_b}"
        )
        assert dut.acc_out.value.to_signed() == exp_acc, (
            f"acc_out mismatch: got {dut.acc_out.value.to_signed()}, expected {exp_acc}"
        )


@cocotb.test()
async def test_pe_random_regression(dut) -> None:
    """Randomized cycle-accurate check against np.int32 reference model."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    await reset_dut(dut)

    rng = np.random.default_rng(12345)
    model_a = 0
    model_b = 0
    model_acc = np.int32(0)

    for cycle in range(500):
        en = int(rng.integers(0, 5) != 0)        # 80% active
        clr = int(rng.integers(0, 25) == 0)       # occasional clear
        a = int(rng.integers(-128, 128))
        b = int(rng.integers(-128, 128))

        await FallingEdge(dut.clk)
        dut.en.value = en
        dut.clear_acc.value = clr
        dut.a_in.value = a
        dut.b_in.value = b

        if en:
            model_a = a
            model_b = b
        if clr:
            model_acc = np.int32(0)
        elif en:
            model_acc = np.int32(int(model_acc) + a * b)

        await RisingEdge(dut.clk)
        await ReadOnly()

        got_a = dut.a_out.value.to_signed()
        got_b = dut.b_out.value.to_signed()
        got_acc = dut.acc_out.value.to_signed()

        assert got_a == model_a, f"cycle {cycle}: a_out={got_a}, expected={model_a}"
        assert got_b == model_b, f"cycle {cycle}: b_out={got_b}, expected={model_b}"
        assert got_acc == int(model_acc), f"cycle {cycle}: acc_out={got_acc}, expected={int(model_acc)}"


def test_pe_runner() -> None:
    repo_root = Path(__file__).resolve().parent.parent
    sim = os.getenv("SIM", "icarus")
    runner = get_runner(sim)
    runner.build(
        sources=[repo_root / "rtl" / "pe.v"],
        hdl_toplevel="pe",
        build_dir=repo_root / "tb" / f"sim_build_pe_{sim}",
        always=True,
    )
    runner.test(
        hdl_toplevel="pe",
        test_module="test_pe",
    )


if __name__ == "__main__":
    test_pe_runner()
