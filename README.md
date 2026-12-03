# int8-systolic

Parameterizable **INT8/INT4 Systolic Array Matrix-Multiply Accelerator** in Verilog-2001 with cocotb dual-simulator verification, AXI4-Lite CSR + AXI4 Master DMA SoC wrapper, C/Python software stack, and OpenLane2 SKY130 ASIC flow.

## Motivation (`vulkan-llm-decode` → Custom Silicon)
In a prior project (**`vulkan-llm-decode`**), I wrote custom Vulkan INT8/DP4A compute shaders (`gemv_int8.comp`, `gemv_int8_dp4a.comp`) for LLM decode (`M=1` GEMV) and pushed an integrated GPU to **89–91% of its memory-bandwidth roofline** (`16.43 GB/s`, `32.86 GOP/s` at `AI = 2.00 OP/Byte`).

Hitting that memory wall in software raised the next question: **what does it take to go one layer deeper — below Vulkan and GPU drivers — and design, verify, and physically lay out the matrix-multiply hardware itself?**  
`int8-systolic` answers that end-to-end: from cycle-accurate Verilog-2001 RTL and dual-simulator verification (`Icarus` + `Verilator`) to a **DRC-clean, LVS-clean SKY130 GDSII layout** via OpenLane2.

![System Architecture](docs/diagrams/architecture.png)

## Features
- **Compute Core (`rtl/pe.v`, `rtl/array.v`)**: Parameterized `N_ARR × N_ARR` output-stationary systolic array (`ACC_W=32`, optional `PIPE_PE`, operand isolation for zero-skipping).
- **3-Engine Overlap (`rtl/controller.v`, `rtl/buffers.v`, `rtl/sram_dp.v`)**: Concurrent `Loader || Compute || Drain` FSMs with double-buffered A/B SRAMs, ping-pong C readout, `a_int4_mode` (W4A4), `w_int4_mode`, `m_rows`/`n_cols` ragged tile support, and optional SRAM parity + error injection.
- **Fused Epilogue & Requantization (`rtl/epilogue_tables.v`, `rtl/requant.v`)**: Asymmetric `(A - zp_a)(B - zp_b)` correction, per-channel `INT32` bias + `INT16` multiplier + shift, rounding modes (`half-up`, `half-away-from-zero`, `half-even`), residual add, 256-entry activation LUT, and `[clamp_lo, clamp_hi]` saturation counters.
- **SoC & GEMM Sequencer (`rtl/soc_top.v`, `rtl/gemm_top.v`, `rtl/gemm_sequencer.v`, `rtl/axi_lite_csr.v`, `rtl/axi_mem_adapter.v`)**: 8-entry command FIFO with A/B-stationary reuse, AXI4-Lite CSRs + IRQ + 16-entry trace buffer, AXI4 burst DMA, reset/CDC synchronizers.
- **DFT (`rtl/clk_gate.v`, `rtl/mbist.v`)**: Scan-aware clock gating (`te` override) and March C- SRAM BIST.

## Key Results (RTL & Roofline)
Measured on `K = 896` (Qwen2.5-0.5B decode) and Yosys `synth_ice40 -abc9` pre-route synthesis ([full breakdown](docs/results_before_after.md)):

| Design / Config | Before | After Optimization | Improvement |
|---|---:|---:|---:|
| `requant` Fmax | `55.6 MHz` *(2-stage)* | **`102.4 MHz`** *(4-stage)* | **1.84×** |
| `top_4x4` Fmax | `55.4 MHz` | **`82.4 MHz`** (`12 BRAM4K`) | **1.49×** |
| `top_8x8` Fmax | `55.6 MHz` | **`77.5 MHz`** (`24 BRAM4K`) | **1.39×** |
| `4×4` (`INT8`, `BW=8`, `M=8`) | `79.3%` util (`1.41 GOP/s`) | **`91.1%`** util (**`2.40 GOP/s`**) | **1.71×** |
| `8×8` (`INT8`, `BW=8`, `M=8`) | `44.1%` util (`3.14 GOP/s`) | **`73.9%`** util (**`7.33 GOP/s`**) | **2.33×** |
| `8×8` (`INT8`, `BW=16`, `M=8`) | `69.4%` util (`4.94 GOP/s`) | **`81.7%`** util (**`8.10 GOP/s`**) | **1.64×** |

![Roofline Comparison](analysis/roofline.png)

## SKY130 ASIC Layout (`4×4`, `MAX_K=256`)
OpenLane2 (`2.3.10`) `sky130_fd_sc_hd` RTL-to-GDSII run ([full physical metrics](docs/physical_metrics.md)):
- **Die Area:** `1868.66 µm × 1879.38 µm` (**`3.51 mm²`**, `55.08%` core utilization)
- **Scale:** `137,888` synthesized cells → **`188,553` LVS-matched devices**, **`187,721` nets**
- **Interconnect:** **`7.35 meters`** (`7,345,857 µm`) of `met1`–`met5` wire and **`1,403,997` vias**
- **Post-Route Signoff:** **`85.81 MHz`** (`nom_tt_025C_1v80`), **Magic DRC Passed**, **Netgen LVS Passed**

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
- [Project Story & LinkedIn Post](docs/linkedin_post.md)

## License
Licensed under the [Apache License 2.0](LICENSE).
