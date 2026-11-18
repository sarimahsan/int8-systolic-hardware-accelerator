# 00 — Architecture Overview & Module Map

This folder (`docs/walkthrough/`) explains **every Verilog module, software file, and verification/signoff script** in the repository, starting from the big picture down to each block of code.

---

## 1. How the Hierarchy Stacks Up

Think of the design as 4 nested layers (you can instantiate at any layer depending on what you need):

```
soc_top.v                       (Layer 4: Full SoC IP — AXI4-Lite CSR + AXI4 DMA + IRQ + Reset Sync)
 ├── axi_lite_csr.v             (22 CSRs, interrupts, perf snapshot, 16-entry circular trace buffer)
 ├── axi_mem_adapter.v          (Turns core mem_rd/mem_wr handshakes into AXI4 AR/R and AW/W/B bursts)
 ├── rst_sync.v                 (2-FF async-assert / sync-deassert reset synchronizer)
 └── gemm_top.v                 (Layer 3: GEMM-level accelerator — accepts {M, N, K} descriptors)
      ├── gemm_sequencer.v      (8-deep Command FIFO + 3-level loop nest + A/B-stationary reuse)
      └── top.v                 (Layer 2: Single-tile accelerator — registered I/O + 3-engine pipeline)
           ├── controller.v     (3 independent FSMs: Loader || Compute || Drain + safety guards)
           ├── buffers.v        (Ping-pong A/B SRAMs, ping-pong C row buffer, row/col sums)
           │    └── sram_dp.v   (Explicit 1W1R synchronous SRAM wrapper + optional byte-parity)
           ├── array.v          (Layer 1: N×N output-stationary systolic mesh)
           │    └── pe.v        (Signed INT8×INT8 MAC with operand isolation + optional 2-stage pipe)
           ├── epilogue_tables.v(Per-channel mul/shift/bias, asym ZP correction, 256-entry act LUT)
           ├── requant.v        (6-stage split-multiplier fixed-point INT32→INT8 scaler + clamp)
           └── skid_buf.v       (1-deep registered-output skid buffer on mem_wr_*)
```

Standalone ASIC / DFT building blocks (ready for OpenLane / macro integration):
- `rtl/clk_gate.v`: Integrated Clock Gating (ICG) cell wrapper with `te` (scan test-enable) override.
- `rtl/mbist.v`: March C- SRAM Built-In Self-Test controller.
- `rtl/cdc_sync.v`: `cdc_bit_sync` (2-FF) and `cdc_fifo` (Gray-code async FIFO) for separate bus/core clocks.

---

## 2. End-to-End Dataflow of One Tile

1. **Load (`L_LOAD_A` → `L_LOAD_B`)**: The **Loader FSM** in `controller.v` requests beats from external memory (`mem_rd_req`, `mem_rd_sel`, `mem_rd_idx`) and writes them into the inactive ping-pong bank of `A` and `B` inside `buffers.v` (skipping `A` or `B` if `skip_load_a` / `skip_load_b` is set).
2. **Compute (`C_CLEAR`/`C_PRIME` → `C_COMPUTE` → `C_CAPTURE`)**: While the Loader is already loading the *next* tile into the other bank, the **Compute FSM** streams skewed rows of `A` and columns of `B` into `array.v` (`N×N` `pe`s). Simultaneously, `buffers.v` accumulates `row_sums` (`ΣA`) and `col_sums` (`ΣB`) for asymmetric quantization. At the end of `K + 2(N-1)` cycles, `c_capture_en` latches all `N×N` accumulators in 1 cycle into one bank of the ping-pong `c_mem_row` buffer.
3. **Requant & Drain (`D_REQUANT` → `D_DRAIN` → `D_DRAIN_WAIT`)**: The **Drain FSM** immediately takes over that `C` bank while Compute moves on to the next tile! If `requant_en=1`, elements flow through `epilogue_tables.v` → `requant.v` → `epilogue_tables.v` (LUT) → `q_mem`, and then out through `skid_buf.v` to `mem_wr_valid`/`mem_wr_data`.

---

## 3. Walkthrough Files in This Folder

| File | What It Covers |
|---|---|
| [01_compute_and_memory.md](file:///wsl.localhost/Ubuntu/home/syed_sarim_ahsan/projects/int8-systolic/docs/walkthrough/01_compute_and_memory.md) | `pe.v`, `array.v`, `sram_dp.v`, `buffers.v`, `skid_buf.v` |
| [02_control_and_numerics.md](file:///wsl.localhost/Ubuntu/home/syed_sarim_ahsan/projects/int8-systolic/docs/walkthrough/02_control_and_numerics.md) | `controller.v`, `epilogue_tables.v`, `requant.v`, `gemm_sequencer.v`, `gemm_top.v`, `top.v` |
| [03_soc_dft_sw_and_signoff.md](file:///wsl.localhost/Ubuntu/home/syed_sarim_ahsan/projects/int8-systolic/docs/walkthrough/03_soc_dft_sw_and_signoff.md) | `axi_lite_csr.v`, `axi_mem_adapter.v`, `soc_top.v`, `rst_sync.v`, `cdc_sync.v`, `clk_gate.v`, `mbist.v`, `sw/`, `openlane/`, `synth/`, `tb/` |
