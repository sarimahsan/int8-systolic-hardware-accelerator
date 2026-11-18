# 03 — SoC Wrapper, DFT, Software Stack & Signoff

---

## 1. SoC Integration Modules (`rtl/`)

### `rtl/axi_lite_csr.v` (#28, #31)
Standard 32-bit AXI4-Lite slave implementing the 22 registers defined in `sw/regs.yaml`:
- **Control & Config (`0x00–0x30`):** `CTRL` (`START`, `LOOP_ORDER`, `W_INT4`, `REQUANT_EN`, `RND_MODE`, `PERF_SNAP`, `PERF_CLR`), `IRQ_EN`/`IRQ_STATUS`, `ERR_STATUS` (W1C), `GEMM_M/N/K`, `REQUANT_CFG`, `ADDR_A/B/C_LO`.
- **Observability (`0x40–0x64`):** Performance counters (`PERF_SNAP` freezes a coherent snapshot across all 7 counters) + a 16-entry circular trace buffer (`TRACE_CTRL`, `TRACE_DATA`) recording `{total_cycles[15:0], gemm_done, wr_stall, rd_stall, mem_wr_valid, mem_rd_req, gemm_busy}` every active cycle.
- **Interrupts:** `irq_done`, `irq_err`, and combined `irq`.

### `rtl/axi_mem_adapter.v` (#28, #29)
Bridges `gemm_top`'s internal `mem_rd_*` / `mem_wr_*` handshakes to standard **AXI4 Master** channels:
- **Read (`AR`/`R`):** Computes `araddr = (mem_rd_sel ? addr_b : addr_a) + (mem_rd_idx << log2(BW))` and pulses `mem_rd_valid` when `m_axi_rvalid` arrives.
- **Write (`AW`/`W`/`B`):** Computes `awaddr = addr_c + (wr_beat_cnt << log2(BW))`, issues `AW` + `W` (`wlast=1`), and waits for `bvalid` before accepting the next beat.

### `rtl/soc_top.v`
Top-level SoC IP combining `rst_sync` + `axi_lite_csr` + `axi_mem_adapter` + `gemm_top`.

### `rtl/rst_sync.v` & `rtl/cdc_sync.v` (#12, #29)
- `rst_sync`: 2-FF async-assert, sync-deassert reset synchronizer.
- `cdc_bit_sync`: 2-FF single-bit clock-domain synchronizer.
- `cdc_fifo`: Gray-code pointer asynchronous FIFO for crossing multi-bit buses between separate `bus_clk` and `core_clk` domains.

---

## 2. ASIC Power & DFT Modules (`rtl/`)

### `rtl/clk_gate.v` (#12)
Integrated Clock Gating (ICG) wrapper (`clk`, `en`, `te` test-enable override, `gclk`). Uses a negative-level latch + AND gate when `` `ifdef SYNTHESIS_ASIC `` is defined (ready for `sky130_fd_sc_hd__dlclkp`), and passes `clk` through cleanly in FPGA/sim.

### `rtl/mbist.v` (#13)
March C- SRAM Memory BIST FSM:
1. `M_W0_ASC`: Write `0x00` ascending `0 → DEPTH-1`
2. `M_R0W1_RD/CHK`: Read `0x00`, write `0xFF` ascending
3. `M_R1W0_RD/CHK`: Read `0xFF`, write `0x00` descending
4. `M_R0_RD/CHK`: Read `0x00` descending
Reports `mbist_done`, `mbist_fail`, and `mbist_fail_addr`.

---

## 3. Software Stack & Generators (`sw/`, `tools/`)

- `sw/regs.yaml` + `tools/gen_csr.py`: Single-source register definition generating both `sw/systolic_regs.h` (C `#define`s) and `docs/CSR_MAP.md`.
- `sw/systolic_drv.h` / `sw/systolic_drv.c`: Portable C driver (`systolic_init`, `systolic_submit_gemm`, `systolic_wait_done`, `systolic_read_perf`, `systolic_clear_errors`).
- `sw/compile_gemm.py`: Python `compile_gemm()` tiler that splits `(M, K) × (K, N)` into `TileDescriptor`s and verifies against `ref/int8_matmul_ref.py`.
- `tools/perf_model.py`: Cycle-accurate roofline & utilization model comparing 2-engine vs 3-engine and naive vs A/B-stationary reuse.

---

## 4. Verification, Synthesis & OpenLane (`tb/`, `synth/`, `openlane/`, `.github/`)

| File | Purpose |
|---|---|
| `tb/test_pe.py`, `tb/test_array.py`, `tb/test_requant.py` | Unit tests for PE, systolic array, and 7-stage requant (3 rounding modes + directed corners) |
| `tb/test_top.py` | Tile-level tests: stalls, K-acc, INT4, command guards, X-prop/mid-reset, 50-tile stress, watchdog, Phase 3 numerics |
| `tb/test_gemm_top.py` | End-to-end GEMM sequencer, A/B-stationary reuse, ragged shapes, K-split |
| `tb/test_soc_top.py` | Full SoC test via AXI4-Lite CSRs + AXI4 Master DMA + `irq_done` + `PERF_SNAP` + trace buffer |
| `tb/test_dft_parity.py` | March C- MBIST fault detection + `sram_dp` parity error injection |
| `synth/run_synth.py` | Yosys `synth_ice40 -abc9` (LUT4/DFF/BRAM/Fmax) and `abc -g cmos2` gate-count/depth flow |
| `synth/equiv_check.py` | Yosys formal RTL-vs-netlist equivalence (`skid_buf`, `controller`, `mbist`) |
| `synth/constraints.sdc` | 100 MHz SDC clock + 35% I/O delay constraints |
| `openlane/config_{4x4,8x8,16x16}.json` | OpenLane2 Sky130 ASIC flow configurations |
| `.github/workflows/ci.yml` | CI pipeline: `iverilog -g2001`, `verilator --lint-only -Wall`, `yosys`, dual-sim `pytest` |
