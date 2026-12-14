# int8-systolic

Parameterizable **INT8/INT4 Systolic Array Matrix-Multiply Accelerator** in Verilog-2001 with cocotb dual-simulator verification, AXI4-Lite CSR + AXI4 Master DMA SoC wrapper, C/Python software stack, and OpenLane2 SKY130 ASIC flow.

## Motivation (`vulkan-llm-decode` → Custom Silicon)
In a prior project (**`vulkan-llm-decode`**), custom Vulkan INT8/DP4A compute shaders (`gemv_int8.comp`, `gemv_int8_dp4a.comp`) for LLM decode (`M=1` GEMV) reached **89–91% of an integrated GPU's memory-bandwidth roofline** (`16.43 GB/s`, `32.86 GOP/s` at `AI = 2.00 OP/Byte`).

Hitting that memory wall in software motivated going one layer deeper — below Vulkan and GPU drivers — to design, verify, and physically lay out a matrix-multiply accelerator in Verilog-2001 and take it through **OpenLane2** on **SkyWater SKY130**.  
**This is an RTL design, verification, and physical-implementation study, not a faster alternative to the iGPU** (the iGPU reaches `32.86 GOP/s` on `M=1` GEMV vs. `8.10 GOP/s` modeled for the `8×8` RTL configuration below).

![System Architecture](docs/diagrams/architecture.png)

## Features
- **Compute Core (`rtl/pe.v`, `rtl/array.v`)**: Parameterized `N_ARR × N_ARR` output-stationary systolic array (`ACC_W=32`, optional `PIPE_PE`, operand isolation for zero-skipping).
- **3-Engine Overlap (`rtl/controller.v`, `rtl/buffers.v`, `rtl/sram_dp.v`)**: Concurrent `Loader || Compute || Drain` FSMs with double-buffered A/B SRAMs, ping-pong C readout, `a_int4_mode` (W4A4), `w_int4_mode`, `m_rows`/`n_cols` ragged tile support, and optional SRAM parity + error injection.
- **Fused Epilogue & Requantization (`rtl/epilogue_tables.v`, `rtl/requant.v`)**: Asymmetric `(A - zp_a)(B - zp_b)` correction, per-channel `INT32` bias + `INT16` multiplier + shift, rounding modes (`half-up`, `half-away-from-zero`, `half-even`), residual add, 256-entry activation LUT, and `[clamp_lo, clamp_hi]` saturation counters.
- **SoC & GEMM Sequencer (`rtl/soc_top.v`, `rtl/gemm_top.v`, `rtl/gemm_sequencer.v`, `rtl/axi_lite_csr.v`, `rtl/axi_mem_adapter.v`)**: 8-entry command FIFO with A/B-stationary reuse, AXI4-Lite CSRs + IRQ + 16-entry trace buffer, AXI4 burst DMA, reset/CDC synchronizers.
- **DFT (`rtl/clk_gate.v`, `rtl/mbist.v`)**: Scan-aware clock gating (`te` override) and March C- SRAM BIST.

## Modeled Performance & Pre-Route Synthesis (RTL & Roofline)
Cycle counts and array utilizations below come from **RTL simulation (`K = 896`, Qwen2.5-0.5B decode)**; wall-clock **GOP/s** figures are **modeled** by combining simulated cycles with **pre-route** Yosys `synth_ice40 -abc9` Fmax ([full breakdown](docs/results_before_after.md)).

> **FPGA fit note:** `synth_ice40 -abc9` is used purely as a portable LUT4/BRAM4K area and pre-route delay proxy. Neither `top_4x4` (`10,211 LUT4`, `12 BRAM4K`) nor `top_8x8` (`31,845 LUT4`, `24 BRAM4K`) fits in the largest Lattice iCE40 device (`iCE40HX8K` has `7,680` LUT4s); targeting real FPGA hardware requires a larger family (e.g., Lattice ECP5 or Xilinx Artix-7).

| Design / Config | Before | After Optimization | Improvement |
|---|---:|---:|---:|
| `requant` pre-route Fmax | `55.6 MHz` *(2-stage)* | **`102.4 MHz`** *(4-stage)* | **1.84×** |
| `top_4x4` pre-route Fmax | `55.4 MHz` | **`82.4 MHz`** (`10,211 LUT4`, `12 BRAM4K`) | **1.49×** |
| `top_8x8` pre-route Fmax | `55.6 MHz` | **`77.5 MHz`** (`31,845 LUT4`, `24 BRAM4K`) | **1.39×** |
| `4×4` (`INT8`, `BW=8`, `M=8`) | `79.3%` util (`1.41 GOP/s` modeled) | **`91.1%`** util (**`2.40 GOP/s`** modeled) | **1.71×** |
| `8×8` (`INT8`, `BW=8`, `M=8`) | `44.1%` util (`3.14 GOP/s` modeled) | **`73.9%`** util (**`7.33 GOP/s`** modeled) | **2.33×** |
| `8×8` (`INT8`, `BW=16`, `M=8`) | `69.4%` util (`4.94 GOP/s` modeled) | **`81.7%`** util (**`8.10 GOP/s`** modeled) | **1.64×** |

![Roofline Comparison](analysis/roofline.png)

## SKY130 ASIC Layout (`4×4`, `MAX_K=256`)
OpenLane2 (`2.3.10`) `sky130_fd_sc_hd` RTL-to-GDSII run targeting `10.0 ns` (`100 MHz`) ([full physical metrics](docs/physical_metrics.md)):

- **Die Area & Why It Is Large:** `1868.66 µm × 1879.38 µm` (**`3.51 mm²`**, `55.08%` core utilization), `137,888` synthesized cells → **`188,553` LVS-matched devices**, **`187,721` nets**, **`7.35 m`** of `met1`–`met5` wire, and **`1,403,997` vias**. The `4×4` array is this large because the behavioral `sram_dp` double-buffered `A`/`B` scratchpads (`MAX_K=256`) were synthesized directly into **`37,628` `sky130_fd_sc_hd__dfxtp_2` flip-flops** (~44% of synthesized cell area) rather than hard SRAM macros (e.g., OpenRAM).
- **Physical Verification:** **Magic DRC Passed** (`0` violations), **Netgen LVS Passed** (`Circuits match uniquely`).
- **Post-Route Multi-Corner STA (`10.0 ns` / `100 MHz` target):**

| Corner | Min Period / Fmax | Setup WNS | Hold WNS | Status |
|---|---:|---:|---:|---|
| **`nom_tt_025C_1v80`** *(typical, 25 °C, 1.80 V)* | `11.65 ns` / **`85.81 MHz`** | `-1.654 ns` | `-0.411 ns` | Fails `100 MHz` setup & I/O hold |
| **`nom_ss_100C_1v60`** *(slow, 100 °C, 1.60 V)* | `22.03 ns` / **`45.38 MHz`** | `-12.034 ns` | `-0.478 ns` | Fails `100 MHz` setup & I/O hold |
| **`nom_ff_n40C_1v95`** *(fast, −40 °C, 1.95 V)* | `7.47 ns` / **`133.96 MHz`** | `0.000 ns` | `-0.279 ns` | Setup clean; fails I/O hold |

- **Known Signoff Limitations:**
  - **Timing:** Not tapeout-clean at `100 MHz` across PVT corners (`45.38 MHz` at slow corner `nom_ss_100C_1v60`, `85.81 MHz` typical). Hold violations (`-0.279` to `-0.478 ns`) occur on external `[hold in-reg]` I/O-boundary paths due to `set_input_delay -min 0.5` in `synth/constraints.sdc` relative to post-route clock tree latency.
  - **Antenna:** `OpenROAD.CheckAntennas` reports **`352` pin / `258` net violations** (requires additional antenna diode insertion or layer jumping for fabrication).
  - **SRAM Macros:** Replacing flop-synthesized `sram_dp` arrays with hard OpenRAM/DFFRAM macros (or lowering `MAX_K`) is needed to shrink die area, routing congestion, and slow-corner delay.

![SKY130 4x4 Systolic Array Layout](docs/diagrams/chip_4x4_sky130.jpg)

## Repository Layout
```text
int8-systolic/
├── rtl/          # Verilog-2001 RTL modules
├── tb/           # cocotb + pytest testbenches (Icarus & Verilator)
├── ref/          # Bit-exact Python golden reference model
├── sw/           # Register map (regs.yaml), C driver, Python GEMM tiler
├── tools/        # CSR generator (gen_csr.py) and roofline cycle model (perf_model.py)
├── synth/        # Yosys synthesis scripts, SDC constraints, formal equiv check
├── openlane/     # OpenLane2 SKY130 configs (4x4, 8x8, 16x16)
├── analysis/     # Roofline and hardware benchmark scripts/results
└── docs/         # Walkthroughs, physical metrics, CSR map, verification matrix
```

## Quickstart

### 1. Run Simulation (Icarus Verilog or Verilator)
```bash
# Icarus Verilog
SIM=icarus ASSERT_ON=1 pytest tb/ -v

# Verilator
SIM=verilator ASSERT_ON=1 pytest tb/ -v
```

### 2. Lint & Formal Equivalence
```bash
iverilog -g2001 -Wall -o /dev/null rtl/*.v
verilator --lint-only -Wall --top-module soc_top -Irtl rtl/*.v
python3 synth/equiv_check.py
```

### 3. Yosys Synthesis & OpenLane2 ASIC Flow (SKY130)
```bash
# Yosys synthesis benchmark
python3 synth/run_synth.py --targets requant top_4x4

# OpenLane2 RTL-to-GDSII via Docker
docker run --rm -it \
  -v "$PWD":/work -w /work \
  -v "$HOME/.volare":/root/.volare \
  ghcr.io/efabless/openlane2:2.3.10 \
  openlane openlane/config_4x4.json
```

### 4. Software Driver & CSR Generation
```bash
python3 tools/gen_csr.py
gcc -Wall -Wextra -c sw/systolic_drv.c -o /tmp/systolic_drv.o
python3 sw/compile_gemm.py
```

## Documentation
- [Walkthrough Overview](docs/walkthrough/00_overview.md)
- [Compute & Memory](docs/walkthrough/01_compute_and_memory.md)
- [Control & Numerics](docs/walkthrough/02_control_and_numerics.md)
- [SoC, DFT, Software & Signoff](docs/walkthrough/03_soc_dft_sw_and_signoff.md)
- [SKY130 Physical Metrics](docs/physical_metrics.md)
- [Before & After Results](docs/results_before_after.md)
- [Verification Matrix](docs/VERIFICATION.md)
- [CSR Register Map](docs/CSR_MAP.md)

## License
Licensed under the [Apache License 2.0](LICENSE).

## Author
**Syed Sarim Ahsan** — [@sarimahsan](https://github.com/sarimahsan)
