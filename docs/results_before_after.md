# INT8 Systolic-Array Accelerator — Before & After Optimization Results

This document summarizes the measured **Before** vs. **After** synthesis, timing, RTL simulation, and Vulkan iGPU comparison results for the `int8-systolic` project.

---

## 1. Summary of Optimizations Applied
1. **4-Stage Pipelined `requant.v`:** Split rounding addition, coarse byte-aligned shift (`>> 0,8,16,24,32,40`), and fine shift (`>> 0..7`) + clamp across pipeline stages (narrowed `mul` from 32-bit to 16-bit).
2. **Synchronous-Read Ping-Pong SRAMs (`buffers.v`):** Replaced combinational buffer reads with simple dual-port synchronous reads so Yosys infers hardware `SB_RAM40_4K` BRAMs instead of thousands of flip-flops.
3. **On-Chip `A`/`B` Bank Reuse & Zero-Idle `C_DONE` Chaining (`controller.v`):** Added `skip_load_a` (reuse activations across column strips) and `skip_load_b` (reuse weights across `M`-tiles when `M > N_ARR`).
4. **Packed Signed `INT4` Weight Loading (`w_int4_mode`):** Dual-subbank `B` SRAMs unpack `2 * BW_BYTES_PER_CYCLE` signed 4-bit weights per external beat in 1 cycle.
5. **Streamed Multi-Strip Benchmark (`analysis/hw_bench.py`):** Switched from isolated single-strip runs (`MAX_K = 256`, 4 K-chunks) to back-to-back streamed layers (`MAX_K = 1024`, `K = 896`).

---

## 2. Synthesis & Clock Frequency (Yosys `synth_ice40 -abc9` & `cmos2`)

### Pre-Route iCE40 Logic Fmax (`synth_ice40 -abc9`)
| Design | Before Delay / Fmax | After Delay / Fmax | Fmax Speedup | Resources (After) |
|---|---:|---:|---:|---|
| `requant` | 17.98 ns / 55.6 MHz *(2-stage)* | **9.77 ns / 102.4 MHz** *(4-stage)* | **1.84×** | `1,834 LUT4`, `173 DFF` (`9,434` CMOS cells) |
| `controller_4` | 5.37 ns / 186.4 MHz | **5.37 ns / 186.4 MHz** | 1.00× | `528 LUT4`, `436 DFF` (`2,656` CMOS cells) |
| `array_4x4` | 8.35 ns / 119.8 MHz | **8.35 ns / 119.8 MHz** | 1.00× | `6,206 LUT4`, `704 DFF` (`39,492` CMOS cells) |
| `array_8x8` | 8.35 ns / 119.8 MHz | **8.35 ns / 119.8 MHz** | 1.00× | `24,826 LUT4`, `2,944 DFF` (`156,127` CMOS cells) |
| `top_4x4` | 18.04 ns / 55.4 MHz | **12.14 ns / 82.4 MHz** | **1.49×** | `10,211 LUT4`, `2,369 DFF`, `12 BRAM4K` |
| `top_8x8` | 17.98 ns / 55.6 MHz | **12.91 ns / 77.5 MHz** | **1.39×** | `31,845 LUT4`, `6,548 DFF`, `24 BRAM4K` |

*(Note: Before synchronous-read SRAMs, `top_4x4` (`MAX_K=64`) used `22,407 LUT4` and `5,521 DFF` with `0` BRAMs; after, `top_4x4` (`MAX_K=256`) uses `10,211 LUT4`, `2,369 DFF`, and `12 SB_RAM40_4K` BRAMs.)*

---

## 3. RTL Decode Simulation: Before vs. After (`K = 896`, Qwen2.5-0.5B)

- **Before (`analysis/hw_results.json`):** Isolated single strip (`MAX_K = 256`), `INT8` weights, no `A`/`B` reuse, `55.4 MHz` (`4x4`) / `55.6 MHz` (`8x8`).
- **After (`analysis/hw_results_opt.json`):** Streamed multi-strip (`MAX_K = 1024`), `skip_load_a` / `skip_load_b`, `82.4 MHz` (`4x4`) / `77.5 MHz` (`8x8`), plus optional `w_int4_mode`.

| Config | Before Cyc/strip | After Cyc/strip | Before OP/cyc (Util%) | After OP/cyc (Util%) | Before -> After GOP/s | Wall-Clock Speedup |
|---|---:|---:|---:|---:|---:|---:|
| `4x4`, `INT8`, `BW=8`, `M=1` | 1,209 | **1,039.1** | 5.93 (18.5%) | **6.90 (21.6%)** | 0.33 → **0.57** | **1.73×** |
| `4x4`, `INT8`, `BW=8`, `M=4` | 1,209 | **1,039.1** | 23.72 (74.1%) | **27.59 (86.2%)** | 1.31 → **2.27** | **1.73×** |
| `4x4`, `INT8`, `BW=8`, `M=8` | 2,260 | **1,966.1** | 25.37 (79.3%) | **29.17 (91.1%)** | 1.41 → **2.40** | **1.71×** |
| `4x4`, `INT4`, `BW=8`, `M=1` | — | **1,011.1** | — | **7.09 (22.2%)** | **0.58** | — |
| `8x8`, `INT8`, `BW=8`, `M=1` | 2,031 | **1,213.1** | 7.06 (5.5%) | **11.82 (9.2%)** | 0.39 → **0.92** | **2.33×** |
| `8x8`, `INT8`, `BW=8`, `M=8` | 2,031 | **1,213.1** | 56.47 (44.1%) | **94.54 (73.9%)** | 3.14 → **7.33** | **2.33×** |
| `8x8`, `INT8`, `BW=16`, `M=8` | 1,291 | **1,097.1** | 88.84 (69.4%) | **104.54 (81.7%)** | 4.94 → **8.10** | **1.64×** |
| `16x16`, `INT8`, `BW=8`, `M=1` | — | 2,546.2 | — | 11.26 (2.2%) | — | — |
| `16x16`, `INT4`, `BW=8`, `M=1` | — | **1,893.2** | — | **15.14 (3.0%)** | — | **1.34×** *(vs INT8)* |

---

## 4. Hardware vs. Vulkan iGPU (`D:\vulkan-llm-decode`)

| Platform / Mode | Workload | Effective BW | % BW Roofline | Throughput | AI (OP/Byte) |
|---|---|---:|---:|---:|---:|
| **Vulkan INT8 GEMV** (`gemv_int8.comp`) | `4096x4096`, `M=1` | 12.96 GB/s | 79.6% (of 16.28) | 25.89 GOP/s | 2.00 |
| **Vulkan INT8 GEMV** (`gemv_int8.comp`) | `8192x8192`, `M=1` | 14.85 GB/s | 91.2% (of 16.28) | 29.68 GOP/s | 2.00 |
| **Vulkan INT8 DP4A** (`gemv_int8_dp4a.comp`) | `8192x8192`, `M=1` | 16.43 GB/s | 89.1% (of 18.44) | 32.86 GOP/s | 2.00 |
| **RTL `4x4` After** (`BW=8 @ 82.4 MHz`) | `K=896`, `M=4` | 0.32 GB/s (eff) | 48.6% (of 0.66) | 2.27 GOP/s | 7.08 |
| **RTL `8x8` After** (`BW=8 @ 77.5 MHz`) | `K=896`, `M=8` | 0.52 GB/s (eff) | 83.9% (of 0.62) | 7.33 GOP/s | 14.11 |
| **RTL `8x8` After** (`BW=16 @ 77.5 MHz`) | `K=896`, `M=8` | 0.57 GB/s (eff) | 46.3% (of 1.24) | 8.10 GOP/s | 14.11 |

### Why RTL Does Not Beat Vulkan in Raw `GOP/s` at `M = 1`
1. **28× Memory Bandwidth Gap:** `0.66 GB/s` (`8 B/cyc @ 82.4 MHz` iCE40 logic) vs. `18.44 GB/s` Intel Xe-LP system DRAM.
2. **Physical `M = 1` Ceiling:** At `M = 1`, `AI <= 2.0 OP/B`, so no hardware on an `18.44 GB/s` bus can exceed `~36.9 GOP/s` in INT8; `vulkan-llm-decode` already saturates `91.2%–95.5%` of DRAM.
3. **Where Hardware Wins:**
   - **Batched Decode (`M >= 8`) at ASIC clocks (`1 GHz`):** `8x8` raises AI `7×` (`2.0 -> 14.11 OP/B`), reaching `94.5 GOP/s` using only `6.7 GB/s` of DRAM, whereas the iGPU becomes EU compute-bound on batched GEMMs.
   - **Efficiency:** `4x4` (`10.2k LUT4`) and `8x8` (`31.8k LUT4`) reach `73.9%–91.1%` array utilization in milliwatts vs. a full `15–28 W` integrated GPU.
