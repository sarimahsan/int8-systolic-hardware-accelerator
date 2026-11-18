"""Cocotb tests for rtl/mbist.v (#13) and rtl/sram_dp.v parity protection (#15)."""

from __future__ import annotations

from pathlib import Path
import os
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, RisingEdge
from cocotb_tools.runner import get_runner

REPO_ROOT = Path(__file__).resolve().parent.parent


@cocotb.test()
async def test_mbist_march_c(dut) -> None:
    """Verify March C- MBIST passes on clean RAM and catches an injected stuck-at fault."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.rst_n.value = 0
    dut.mbist_start.value = 0
    dut.sram_rd_data.value = 0
    for _ in range(2):
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1

    depth = int(dut.DEPTH.value)
    mem = [0] * depth

    # 1) Clean run
    await FallingEdge(dut.clk)
    dut.mbist_start.value = 1
    for _ in range(depth * 10):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.mbist_done.value) == 1:
            break
        if int(dut.sram_wr_en.value) == 1:
            mem[int(dut.sram_wr_addr.value)] = int(dut.sram_wr_data.value)
        rd_val = mem[int(dut.sram_rd_addr.value)] if int(dut.sram_rd_en.value) == 1 else 0
        await FallingEdge(dut.clk)
        dut.sram_rd_data.value = rd_val
    assert int(dut.mbist_done.value) == 1
    assert int(dut.mbist_fail.value) == 0

    await FallingEdge(dut.clk)
    dut.mbist_start.value = 0
    await RisingEdge(dut.clk)

    # 2) Faulty run: stuck-at-1 at address 7
    await FallingEdge(dut.clk)
    dut.mbist_start.value = 1
    for _ in range(depth * 10):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.mbist_done.value) == 1:
            break
        if int(dut.sram_wr_en.value) == 1:
            mem[int(dut.sram_wr_addr.value)] = int(dut.sram_wr_data.value)
        addr = int(dut.sram_rd_addr.value)
        rd_val = 0xFF if (addr == 7) else (mem[addr] if int(dut.sram_rd_en.value) == 1 else 0)
        await FallingEdge(dut.clk)
        dut.sram_rd_data.value = rd_val
    assert int(dut.mbist_done.value) == 1
    assert int(dut.mbist_fail.value) == 1
    assert int(dut.mbist_fail_addr.value) == 7


@cocotb.test()
async def test_sram_parity_injection(dut) -> None:
    """Verify sram_dp PARITY_EN=1 detects soft-error injection via err_inject."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.wr_en.value = 0
    dut.wr_be.value = 1
    dut.wr_addr.value = 0
    dut.wr_data.value = 0
    dut.rd_en.value = 0
    dut.rd_addr.value = 0
    dut.err_inject.value = 0
    await RisingEdge(dut.clk)

    # Clean write + read -> err_parity == 0
    await FallingEdge(dut.clk)
    dut.wr_en.value = 1
    dut.wr_addr.value = 3
    dut.wr_data.value = 0xA5
    dut.err_inject.value = 0
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.wr_en.value = 0
    dut.rd_en.value = 1
    dut.rd_addr.value = 3
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert int(dut.rd_data.value) == 0xA5
    assert int(dut.err_parity.value) == 0

    # Fault-injected write + read -> err_parity == 1
    await FallingEdge(dut.clk)
    dut.rd_en.value = 0
    dut.wr_en.value = 1
    dut.wr_addr.value = 5
    dut.wr_data.value = 0x3C
    dut.err_inject.value = 1
    await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.wr_en.value = 0
    dut.err_inject.value = 0
    dut.rd_en.value = 1
    dut.rd_addr.value = 5
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert int(dut.err_parity.value) == 1


def test_mbist_runner() -> None:
    sim = os.getenv("SIM", "icarus")
    runner = get_runner(sim)
    runner.build(
        sources=[REPO_ROOT / "rtl" / "mbist.v"],
        hdl_toplevel="mbist",
        parameters={"DEPTH": 16, "DATA_W": 8},
        build_dir=REPO_ROOT / "tb" / f"sim_build_mbist_{sim}",
        always=True,
    )
    runner.test(
        hdl_toplevel="mbist",
        test_module="test_dft_parity",
        testcase="test_mbist_march_c",
    )


def test_sram_parity_runner() -> None:
    sim = os.getenv("SIM", "icarus")
    runner = get_runner(sim)
    runner.build(
        sources=[REPO_ROOT / "rtl" / "sram_dp.v"],
        hdl_toplevel="sram_dp",
        parameters={"DEPTH": 16, "DATA_W": 8, "PARITY_EN": 1},
        build_dir=REPO_ROOT / "tb" / f"sim_build_sram_parity_{sim}",
        always=True,
    )
    runner.test(
        hdl_toplevel="sram_dp",
        test_module="test_dft_parity",
        testcase="test_sram_parity_injection",
    )


if __name__ == "__main__":
    test_mbist_runner()
    test_sram_parity_runner()
