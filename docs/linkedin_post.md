# Project Story, Motivation & LinkedIn Post (`vulkan-llm-decode` → `int8-systolic`)

## 1. Motivation: Why Build a Systolic Array After `vulkan-llm-decode`?

In my previous project (**`vulkan-llm-decode`**), I wrote custom Vulkan INT8/DP4A compute shaders (`gemv_int8.comp`, `gemv_int8_dp4a.comp`) to push LLM decode (`M=1` GEMV) on an integrated GPU as close to the hardware memory wall as possible — reaching **89–91% of theoretical memory bandwidth** (`16.43 GB/s`, `32.86 GOP/s` at an arithmetic intensity of **`2.00 OP/Byte`**).

Hitting that memory wall in software raised a natural next question:
> **What does it take to go one layer deeper — below Vulkan and drivers — and design, verify, and physically lay out the matrix-multiply silicon itself?**

That led to **`int8-systolic`**: a parameterizable INT8/INT4 systolic-array accelerator in Verilog-2001, taken all the way from RTL simulation and Yosys synthesis to a **DRC-clean, LVS-clean SKY130 GDSII chip layout** using OpenLane2.

---

## 2. Key Measured Stats

### A. Previous Software Baseline (`vulkan-llm-decode` on iGPU)
| Shader / Mode | Workload | Effective BW | % Roofline | Throughput | AI |
|---|---|---:|---:|---:|---:|
| `gemv_int8.comp` | `8192×8192`, `M=1` | `14.85 GB/s` | `91.2%` | `29.68 GOP/s` | `2.00 OP/B` |
| `gemv_int8_dp4a.comp` | `8192×8192`, `M=1` | `16.43 GB/s` | `89.1%` | `32.86 GOP/s` | `2.00 OP/B` |

### B. RTL Architecture & Optimization (`int8-systolic`)
- **3-Engine Overlap:** Concurrent `Loader || Compute || Drain` FSMs (`rtl/controller.v`) with double-buffered A/B SRAMs, ping-pong C readout, A/B-stationary reuse (`skip_load_a`, `skip_load_b`), packed INT4 support, and an 8-entry GEMM command FIFO (`rtl/gemm_sequencer.v`).
- **Fused Epilogue (`rtl/epilogue_tables.v`, `rtl/requant.v`):** Asymmetric `(A - zp_a)(B - zp_b)` correction, per-channel `INT32` bias + `INT16` multiplier/shift, 3 rounding modes, residual add, 256-entry activation LUT, and `[clamp_lo, clamp_hi]` saturation.
- **SoC, DFT & SW:** AXI4-Lite CSRs + IRQ + 16-entry trace buffer (`rtl/axi_lite_csr.v`), AXI4 burst DMA (`rtl/axi_mem_adapter.v`), March C- SRAM BIST (`rtl/mbist.v`), SRAM parity + error injection, scan-aware clock gating (`rtl/clk_gate.v`), C driver (`sw/systolic_drv.c`), and Python GEMM tiler (`sw/compile_gemm.py`).
- **RTL Speedups (`K=896` Qwen2.5-0.5B decode benchmark, Yosys iCE40 pre-route):**
  - `requant`: `55.6 MHz` → **`102.4 MHz`** (**1.84×**)
  - `top_4x4`: `55.4 MHz` → **`82.4 MHz`** (**1.49×**), up to **91.1% array utilization** (`M=8`, `29.17 OP/cyc`, `2.40 GOP/s`)
  - `top_8x8`: `55.6 MHz` → **`77.5 MHz`** (**1.39×**), up to **81.7% array utilization** (`BW=16`, `M=8`, `104.54 OP/cyc`, `8.10 GOP/s`, **2.33×** wall-clock speedup at `BW=8`)

### C. Physical ASIC Layout (OpenLane2 `2.3.10`, SKY130 `sky130_fd_sc_hd`, `4×4`, `MAX_K=256`)
- **Die Area:** `1868.66 µm × 1879.38 µm` (**`3.51 mm²`**, `55.08%` core utilization)
- **Scale:** `137,888` synthesized cells → **`188,553` LVS-matched devices**, **`187,721` nets** (`241,499` placed components incl. CTS/fill/decap)
- **Interconnect:** **`7.35 meters`** (`7,345,857 µm`) of on-chip copper across `met1`–`met5` and **`1,403,997` vias**
- **Post-Route Timing (`nom_tt_025C_1v80`):** **`85.81 MHz`** (`11.65 ns` min period), `500.8 mW` estimated power
- **Signoff:** **Magic DRC Passed**, **Netgen LVS Passed** (`Circuits match uniquely`), GDSII generated (`top.gds` / `top.klayout.gds`)

---

## 3. Ready-to-Post LinkedIn Copy

> After building **vulkan-llm-decode** — writing raw Vulkan INT8/DP4A compute shaders and hitting **~91% of iGPU memory bandwidth** (`16.43 GB/s`, `32.86 GOP/s` at `2.00 OP/Byte`) — I kept wondering what happens one layer below the GPU driver.
>
> So I designed, verified, and physically laid out my own **INT8/INT4 Systolic Array Matrix-Multiply Accelerator** from scratch in Verilog-2001, and ran it through **OpenLane2** on **SkyWater SKY130 (130nm CMOS)** all the way to a **GDSII** chip layout.
>
> **What I built (`int8-systolic`):**
> - Parameterizable `N×N` output-stationary systolic array (`4×4`, `8×8`, `16×16`) with `INT32` accumulation, operand isolation, and scan-aware clock gating
> - Concurrent 3-engine `Loader || Compute || Drain` pipeline with double-buffered A/B SRAMs, ping-pong C readout, A/B-stationary reuse, packed INT4 support, and an 8-entry GEMM command FIFO
> - Fused epilogue: asymmetric zero-point correction, per-channel `INT32` bias + `INT16` requantization, 3 rounding modes, residual add, and a 256-entry activation LUT
> - Full SoC & DFT stack: AXI4-Lite CSRs + IRQ, AXI4 burst DMA, March C- SRAM BIST + parity, C driver, Python GEMM tiler, dual-simulator cocotb verification (`Icarus` + `Verilator`), and Yosys formal equivalence
>
> **Some fun numbers from the run:**
> - **1.49×–1.84×** logic Fmax speedup after pipelining & synchronous SRAM refactoring (reaching **91.1%** array utilization on `4×4` and **81.7%** on `8×8`)
> - **1.87 × 1.88 mm** (`3.51 mm²`) SKY130 die with **188,553** LVS-matched devices and **187,721** nets
> - **7.35 meters** of on-chip metal routing (`met1`–`met5`) and **1.40 million vias**
> - **85.81 MHz** post-route Fmax, **Magic DRC Passed**, **Netgen LVS Passed**
>
> Repo (Verilog RTL, cocotb tests, C/Python stack, OpenLane2 configs & walkthrough docs):
> https://github.com/sarimahsan/int8-systolic-hardware-accelerator
>
> #RTL #Verilog #ASIC #OpenLane #SKY130 #SystolicArray #HardwareAcceleration #AIHardware #ComputerArchitecture #VLSI

---

## 4. Recommended Images to Attach on LinkedIn (Carousel)
1. `docs/diagrams/chip_4x4_sky130.jpg` — KLayout SKY130 GDSII die shot (eye-catcher!)
2. `docs/diagrams/architecture.png` — System block diagram
3. `analysis/roofline.png` — Roofline comparison (`vulkan-llm-decode` vs RTL `4×4`/`8×8`)
