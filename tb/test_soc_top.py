"""Cocotb tests for rtl/soc_top.v: AXI4-Lite CSR, AXI4 Master DMA, IRQ, perf snapshot, and trace."""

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
from tb.test_top import pack_a_beat, pack_b_beat, unpack_c_beat_int8


async def axi_lite_write(dut, addr: int, data: int) -> None:
    await FallingEdge(dut.clk)
    dut.s_axi_awaddr.value = addr
    dut.s_axi_awvalid.value = 1
    dut.s_axi_wdata.value = data & 0xFFFFFFFF
    dut.s_axi_wstrb.value = 0xF
    dut.s_axi_wvalid.value = 1
    dut.s_axi_bready.value = 1
    for _ in range(100):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.s_axi_bvalid.value) == 1:
            break
        await FallingEdge(dut.clk)
        dut.s_axi_awvalid.value = 0
        dut.s_axi_wvalid.value = 0
    else:
        raise AssertionError(f"axi_lite_write(0x{addr:02x}) timed out")
    await FallingEdge(dut.clk)
    dut.s_axi_awvalid.value = 0
    dut.s_axi_wvalid.value = 0
    dut.s_axi_bready.value = 0


async def axi_lite_read(dut, addr: int) -> int:
    await FallingEdge(dut.clk)
    dut.s_axi_araddr.value = addr
    dut.s_axi_arvalid.value = 1
    dut.s_axi_rready.value = 1
    for _ in range(100):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.s_axi_rvalid.value) == 1:
            val = int(dut.s_axi_rdata.value)
            break
    else:
        raise AssertionError(f"axi_lite_read(0x{addr:02x}) timed out")
    await FallingEdge(dut.clk)
    dut.s_axi_arvalid.value = 0
    dut.s_axi_rready.value = 0
    return val


@cocotb.test()
async def test_soc_axi_gemm_and_irq(dut) -> None:
    """Verify full GEMM execution via AXI4-Lite CSRs, AXI4 Master DMA, IRQ, and trace buffer."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())

    dut.rst_n.value = 0
    dut.s_axi_awaddr.value = 0
    dut.s_axi_awvalid.value = 0
    dut.s_axi_wdata.value = 0
    dut.s_axi_wstrb.value = 0
    dut.s_axi_wvalid.value = 0
    dut.s_axi_bready.value = 0
    dut.s_axi_araddr.value = 0
    dut.s_axi_arvalid.value = 0
    dut.s_axi_rready.value = 0
    dut.m_axi_arready.value = 0
    dut.m_axi_rdata.value = 0
    dut.m_axi_rresp.value = 0
    dut.m_axi_rlast.value = 0
    dut.m_axi_rvalid.value = 0
    dut.m_axi_awready.value = 0
    dut.m_axi_wready.value = 0
    dut.m_axi_bresp.value = 0
    dut.m_axi_bvalid.value = 0
    for _ in range(4):
        await RisingEdge(dut.clk)
    await FallingEdge(dut.clk)
    dut.rst_n.value = 1
    # Wait for 2-FF rst_sync to deassert sync_rst_n
    for _ in range(3):
        await RisingEdge(dut.clk)

    n_arr = int(dut.N_ARR.value)
    bw = int(dut.BW_BYTES_PER_CYCLE.value)
    rng = np.random.default_rng(1234)
    a = rng.integers(-64, 64, size=(4, 16), dtype=np.int8)
    b = rng.integers(-64, 64, size=(16, 4), dtype=np.int8)
    mul, shift = 137, 12

    addr_a = 0x1000_0000
    addr_b = 0x2000_0000
    addr_c = 0x3000_0000

    # Configure via AXI4-Lite CSRs
    await axi_lite_write(dut, 0x08, 0x3)  # IRQ_EN: done + err
    await axi_lite_write(dut, 0x14, 4)    # GEMM_M
    await axi_lite_write(dut, 0x18, 4)    # GEMM_N
    await axi_lite_write(dut, 0x1C, 16)   # GEMM_K
    await axi_lite_write(dut, 0x20, (mul & 0xFFFF) | ((shift & 0x3F) << 16))
    await axi_lite_write(dut, 0x28, addr_a)
    await axi_lite_write(dut, 0x2C, addr_b)
    await axi_lite_write(dut, 0x30, addr_c)
    # Start GEMM (START=1, REQUANT_EN=1)
    await axi_lite_write(dut, 0x00, (1 << 0) | (1 << 3))

    # Serve AXI4 Master DMA transactions
    c_bytes: list[int] = []
    ar_pending = False
    ar_addr = 0
    aw_seen = False
    w_seen = False
    b_pending = False

    for cycle in range(5000):
        await ReadOnly()
        irq_done = int(dut.irq_done.value)
        arvalid = int(dut.m_axi_arvalid.value)
        arready = int(dut.m_axi_arready.value)
        cur_araddr = int(dut.m_axi_araddr.value)
        awvalid = int(dut.m_axi_awvalid.value)
        awready = int(dut.m_axi_awready.value)
        wvalid = int(dut.m_axi_wvalid.value)
        wready = int(dut.m_axi_wready.value)
        wdata = int(dut.m_axi_wdata.value)

        if irq_done and len(c_bytes) >= 16:
            break

        await FallingEdge(dut.clk)

        # Read channel: serve R beat 1 cycle after AR handshake
        if ar_pending:
            beat_idx = (ar_addr - (addr_b if ar_addr >= addr_b else addr_a)) // bw
            data = pack_b_beat(b, beat_idx, n_arr, bw, 0) if ar_addr >= addr_b else pack_a_beat(a, beat_idx, n_arr, bw)
            dut.m_axi_rvalid.value = 1
            dut.m_axi_rlast.value = 1
            dut.m_axi_rdata.value = data
            ar_pending = False
        else:
            dut.m_axi_rvalid.value = 0
            dut.m_axi_rlast.value = 0

        if arvalid and not arready:
            dut.m_axi_arready.value = 1
            ar_addr = cur_araddr
            ar_pending = True
        else:
            dut.m_axi_arready.value = 0

        # Write channel: accept AW+W, then assert BVALID on the next cycle
        if b_pending:
            dut.m_axi_bvalid.value = 1
            b_pending = False
        else:
            dut.m_axi_bvalid.value = 0

        if awvalid and not awready:
            dut.m_axi_awready.value = 1
            aw_seen = True
        else:
            dut.m_axi_awready.value = 0

        if wvalid and not wready:
            dut.m_axi_wready.value = 1
            w_seen = True
            c_bytes.extend(unpack_c_beat_int8(wdata, bw))
        else:
            dut.m_axi_wready.value = 0

        if aw_seen and w_seen:
            b_pending = True
            aw_seen = False
            w_seen = False

        await RisingEdge(dut.clk)
    else:
        raise AssertionError("SoC AXI GEMM timed out")

    got = np.array(c_bytes[:16], dtype=np.int8).reshape(4, 4)
    exp = requantize_int32_to_int8(int8_matmul_ref(a, b), mul, shift)
    assert np.array_equal(got, exp), f"SoC AXI GEMM mismatch:\ngot:\n{got}\nexp:\n{exp}"

    # Verify perf counters, snapshot, trace buffer, and IRQ W1C
    await axi_lite_write(dut, 0x00, (1 << 9))  # PERF_SNAP
    tot = await axi_lite_read(dut, 0x40)
    tiles = await axi_lite_read(dut, 0x54)
    assert tot > 0 and tiles == 1
    await axi_lite_write(dut, 0x60, 0)  # TRACE_CTRL = 0
    tr0 = await axi_lite_read(dut, 0x64)
    assert tr0 != 0
    await axi_lite_write(dut, 0x0C, 0x1)  # Clear IRQ_DONE
    await ReadOnly()
    assert int(dut.irq.value) == 0


def test_soc_top_runner() -> None:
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
            REPO_ROOT / "rtl" / "rst_sync.v",
            REPO_ROOT / "rtl" / "cdc_sync.v",
            REPO_ROOT / "rtl" / "axi_lite_csr.v",
            REPO_ROOT / "rtl" / "axi_mem_adapter.v",
            REPO_ROOT / "rtl" / "soc_top.v",
        ],
        hdl_toplevel="soc_top",
        parameters={"N_ARR": 4, "MAX_K": 32, "BW_BYTES_PER_CYCLE": 8},
        defines={"ASSERT_ON": "1"},
        build_dir=REPO_ROOT / "tb" / f"sim_build_soc_top_{sim}",
        always=True,
    )
    runner.test(
        hdl_toplevel="soc_top",
        test_module="test_soc_top",
    )


if __name__ == "__main__":
    test_soc_top_runner()
