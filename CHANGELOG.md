# Changelog

All notable changes to `int8-systolic` are documented in this file.

## [Unreleased]

### Phase 5 — ASIC Signoff, DFT & Formal
- Added scan-aware clock-gating wrapper (`rtl/clk_gate.v`) with `te` test-enable override.
- Added operand isolation (`nz_op`) and `PIPE_PE` pipelining option to `rtl/pe.v`.
- Added March C- SRAM BIST controller (`rtl/mbist.v`) and parity checking/injection (`PARITY_EN`, `err_inject`, `err_parity`) in `rtl/sram_dp.v` and `rtl/buffers.v`.
- Added OpenLane2 SKY130 configurations (`openlane/config_4x4.json`, `openlane/config_8x8.json`, `openlane/config_16x16.json`) and Yosys formal equivalence checks (`synth/equiv_check.py`).
- Added `tb/test_dft_parity.py`.

### Phase 4 — SoC Integration & Software Stack
- Added `sw/regs.yaml` and `tools/gen_csr.py` to generate `sw/systolic_regs.h` and `docs/CSR_MAP.md`.
- Added AXI4-Lite CSR slave (`rtl/axi_lite_csr.v`), AXI4 burst DMA master (`rtl/axi_mem_adapter.v`), reset/CDC synchronizers (`rtl/rst_sync.v`, `rtl/cdc_sync.v`), and SoC top (`rtl/soc_top.v`).
- Added C driver (`sw/systolic_drv.h`, `sw/systolic_drv.c`), Python GEMM tiler (`sw/compile_gemm.py`), and end-to-end SoC testbench (`tb/test_soc_top.py`).

### Phase 3 — Fused Epilogue & Numerics
- Added per-channel `INT32` bias, `INT16` multiplier/shift, output zero-point, residual add, 256-entry activation LUT, and `[clamp_lo, clamp_hi]` saturation counters (`rtl/epilogue_tables.v`, `rtl/requant.v`).
- Added `a_int4_mode` (W4A4) and streaming `row_sums`/`col_sums` for asymmetric `(A - zp_a)(B - zp_b)` quantization.

### Phase 2 — Roofline & 3-Engine Overlap
- Split `rtl/controller.v` into concurrent `Loader || Compute || Drain` FSMs with ping-pong C readout and `m_rows`/`n_cols` ragged tile support.
- Added 8-entry GEMM command FIFO with A/B-stationary reuse (`rtl/gemm_sequencer.v`, `rtl/gemm_top.v`, `tb/test_gemm_top.py`).
- Added Python cycle & roofline model (`tools/perf_model.py`).

### Phase 1 — Portability & Verification Base
- Added synchronous 1W1R `rtl/sram_dp.v` wrapper and registered skid buffer (`rtl/skid_buf.v`).
- Added `synth/constraints.sdc` (100 MHz SDC), protocol assertions (`ASSERT_ON`), dual-simulator (`SIM=icarus`/`verilator`) cocotb tests, `docs/VERIFICATION.md`, and `.github/workflows/ci.yml`.

### Phase 0 — Hardening Fixes
- Parameterized `ACC_W=32` and `IDX_W`, clamped `k_len`/`requant_shift`, added rounding modes (`0`/`1`/`2`) in `rtl/requant.v` and `ref/int8_matmul_ref.py`, sticky `err_status` + `WD_CYCLES` watchdog, and `capture_pending` interlock.
