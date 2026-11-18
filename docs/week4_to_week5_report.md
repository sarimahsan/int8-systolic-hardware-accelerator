# Week 4 Onwards: Synthesis, Architecture Fixes, Schematics & Roofline Findings

This document summarizes everything built, fixed, measured, and learned from **Week 4 through Week 5** of the `int8-systolic` accelerator project.

---

## 1. Week 4: Synthesis, Requantization & Timing Discovery

### What We Built
1. **Fixed-Point Requantization Unit ([rtl/requant.v](../rtl/requant.v)):**
   - Scales `INT32` accumulators back to `INT8`: `round((c_in * mul) >>> shift)` clamped to `[-128, 127]`, verified bit-exact against `requantize_int32_to_int8` in [ref/int8_matmul_ref.py](../ref/int8_matmul_ref.py) via [tb/test_requant.py](../tb/test_requant.py).
   - **Optimization:** Narrowed `mul` from 32-bit to 16-bit signed (`INT32 x INT16 -> 49-bit`) and pipelined it into **2 stages** (Stage 1: signed multiply; Stage 2: round + arithmetic right shift + clamp), cutting CMOS cell count by more than half (`19,601 -> 9,185` cells) and raising pre-route `requant` Fmax from `50.2 MHz` to `55.6 MHz`.
2. **Yosys Synthesis & Area/Timing Flow ([synth/run_synth.py](../synth/run_synth.py)):**
   - Ran `synth_ice40 -abc9 -flatten` (reporting `SB_LUT4`, `SB_CARRY`, `SB_DFF*`, `SB_RAM40_4K` BRAMs, and pre-route ABC9 critical-path delay/Fmax using IceStorm iCE40 HX1K cell timings) and `abc -g cmos2; ltp -noff` (reporting 2-input CMOS gate counts and combinational logic depth).

### Week 4 Synthesis Results (`4x4` vs `8x8`)
*(Full summary in [synth/reports/summary.txt](../synth/reports/summary.txt))*

#### iCE40 FPGA Resources & Pre-Route Logic Timing (`synth_ice40 -abc9`)
| Design | LUT4 | CARRY | DFF | BRAM4K | Logic Delay (ns) | Est. Logic Fmax (MHz) |
|---|---:|---:|---:|---:|---:|---:|
| `pe` | 401 | 26 | 48 | 0 | 7.72 | 129.5 |
| `requant` (2-stage) | 1,850 | 180 | 64 | 0 | 17.98 | 55.6 |
| `controller_4` | 454 | 314 | 426 | 0 | 5.37 | 186.4 |
| `array_4x4` (`N=4`) | 6,206 | 422 | 704 | 0 | 8.35 | 119.8 |
| `array_8x8` (`N=8`) | 24,826 | 1,690 | 2,944 | 0 | 8.35 | 119.8 |
| `top_4x4` (`N=4, MAX_K=256, BW=8`) | 9,898 | 1,150 | 1,988 | 8 | 18.04 | 55.4 |
| `top_8x8` (`N=8, MAX_K=256, BW=8`) | 30,873 | 2,578 | 6,158 | 16 | 17.98 | 55.6 |

#### Generic 2-Input CMOS Gates (`abc -g cmos2`, compute & control)
| Design | CMOS Cells | DFFs | Comb Gates | Logic Depth |
|---|---:|---:|---:|---:|
| `pe` | 2,537 | 48 | 2,489 | 70 |
| `requant` | 9,185 | 64 | 9,121 | 122 |
| `controller_4` | 2,185 | 426 | 1,759 | 34 |
| `array_4x4` | 39,492 | 704 | 38,772 | 71 |
| `array_8x8` | 156,127 | 2,944 | 153,119 | 73 |

### What We Found in Week 4
1. **The systolic array scales with zero Fmax penalty:** Both `array_4x4` and `array_8x8` achieve **`119.8 MHz`** pre-route logic Fmax (`8.35 ns` delay, `71` vs `73` CMOS gate depth) while scaling **4.0×** in LUTs/cells for **4.0×** peak MACs/cycle (`16 -> 64`).
2. **System Fmax is bottlenecked by `requant` Stage 2, not the array:** The variable 49-bit barrel shifter + rounding adder in `requant` (`17.98 ns`, logic depth `122`) sets the `top_4x4` / `top_8x8` clock ceiling at **`55.4–55.6 MHz`** on LUT4 fabric.
3. **Synchronous-read SRAMs eliminate buffer flip-flop bloat:** Before fixing [rtl/buffers.v](../rtl/buffers.v), combinational reads forced `top_4x4` (`MAX_K=64`) to consume `5,521` DFFs and `22,407` LUT4s. Switching to simple dual-port 1-cycle synchronous reads enabled Yosys to infer **`8` (`4x4`) and `16` (`8x8`) `SB_RAM40_4K` BRAMs**, dropping `top_4x4` (`MAX_K=256`) to **`1,988` DFFs and `9,898` LUT4s** even with 4× deeper double-buffered storage.

---

## 2. Pre-Week-5 Architectural Fixes (Why They Mattered)

Before running the Week 5 roofline comparison, we fixed four issues that would have distorted the cycle counts and area numbers:

1. **Double-Buffered Load/Compute Overlap ([controller.v](../rtl/controller.v), [buffers.v](../rtl/buffers.v)):**
   - Replaced the sequential `LOAD -> COMPUTE -> DRAIN` FSM with decoupled **Loader** and **Compute/Drain** FSMs sharing ping-pong `A`/`B` banks.
   - **Impact:** Time per steady-state tile is now `max(load_time, compute_time)` instead of `load_time + compute_time`, allowing Week 5 to distinguish compute-bound vs. memory-bound regimes accurately.
2. **Hardware `K`-Accumulation (`acc_mode`, `drain_en`):**
   - Added `acc_mode` (skips `C_CLEAR`) and `drain_en` (skips intermediate `C_CAPTURE`/`C_DRAIN`) so `K = 896 > MAX_K = 256` accumulates in-place across 4 chunks (`256+256+256+128`) with **one final drain** instead of host-side partial-sum traffic.
3. **Integrated Drain-Path Requantization (`requant_en`) & Narrow-Bus Support:**
   - Wired `requant.v` into `top.v`'s drain path so `INT8` output beats drain `4×` fewer bytes (`2` beats vs. `8` beats on `4x4` at `BW=8`).
   - Added `BW_BYTES_PER_CYCLE < N_ARR` support and verified `N_ARR=16, BW=8` in [tb/test_top.py](../tb/test_top.py).
4. **Generated Real RTL Schematics ([docs/diagrams/](diagrams/)):**
   - Added [synth/gen_diagrams.sh](../synth/gen_diagrams.sh) using Yosys `show` + Graphviz to render [pe.svg](diagrams/pe.svg), [requant.svg](diagrams/requant.svg), [array_4x4.svg](diagrams/array_4x4.svg), and [top_4x4.svg](diagrams/top_4x4.svg).

**Verification:** `verilator --lint-only -Wall` passes with zero warnings (`N_ARR=4` and `N_ARR=16`), and all **5/5 cocotb test targets** in `pytest tb/ -v` pass in `22.05s`.

---

## 3. Week 5: RTL Decode Sweep vs. Vulkan iGPU (`D:\vulkan-llm-decode`)

### What We Measured
- **Hardware ([analysis/hw_bench.py](../analysis/hw_bench.py), [analysis/bench_sim.py](../analysis/bench_sim.py)):** Simulated `K = 896` (Qwen2.5-0.5B `hidden_size`) on `top.v` across `4x4` and `8x8` arrays, `BW = 8, 16` B/cycle, and batch sizes `M = 1, 2, 4, 8` ([analysis/hw_results.json](../analysis/hw_results.json)).
- **Software (`D:\vulkan-llm-decode\README.md`):** Extracted measured Vulkan 1.4 INT8 GEMV and DP4A results on **Intel(R) UHD Graphics (Xe-LP)** against its **`18.44 GB/s`** streaming DRAM roofline (`16.28 GB/s` GEMV saturation ceiling) into [analysis/sw_baselines.json](../analysis/sw_baselines.json).
- **Plots ([analysis/roofline.py](../analysis/roofline.py)):** Generated [analysis/roofline.png](../analysis/roofline.png) and [analysis/utilization.png](../analysis/utilization.png).

### Hardware RTL Results (`K = 896` strip, `requant_en = 1`)
| Array | BW (B/cyc) | Batch `M` | Total Cycles | Compute Cycles | Mem Rd Cycles | OP/cyc | Array Util | HW AI (OP/B) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `4x4` | 8 | 1 | 1,209 | 920 | 896 | 5.93 | 18.5% | 1.00 |
| `4x4` | 8 | 2 | 1,209 | 920 | 896 | 11.86 | 37.1% | 2.00 |
| `4x4` | 8 | 4 | 1,209 | 920 | 896 | 23.72 | 74.1% | 3.99 |
| `4x4` | 8 | 8 | 2,260 | 1,840 | 1,792 | 25.37 | 79.3% | 3.99 |
| `4x4` | 16 | 1 | 1,080 | 920 | 448 | 6.64 | 20.7% | 1.00 |
| `4x4` | 16 | 4 | 1,080 | 920 | 448 | 26.55 | 83.0% | 3.99 |
| `8x8` | 8 | 1 | 2,031 | 952 | 1,792 | 7.06 | 5.5% | 1.00 |
| `8x8` | 8 | 4 | 2,031 | 952 | 1,792 | 28.23 | 22.1% | 3.98 |
| `8x8` | 8 | 8 | 2,031 | 952 | 1,792 | 56.47 | 44.1% | 7.96 |
| `8x8` | 16 | 1 | 1,291 | 952 | 896 | 11.10 | 8.7% | 1.00 |
| `8x8` | 16 | 8 | 1,291 | 952 | 896 | 88.84 | 69.4% | 7.96 |

### Vulkan iGPU Results (`M = 1`, Intel UHD Xe-LP)
| Kernel | Shape | Latency | Achieved BW | % DRAM Roofline | Throughput | AI (OP/B) |
|---|---|---:|---:|---:|---:|---:|
| `gemv_int8.comp` | `4096 x 4096` | 1.296 ms | 12.96 GB/s | 79.6% (of 16.28) | 25.89 GOP/s | 2.00 |
| `gemv_int8.comp` | `8192 x 8192` | 4.522 ms | 14.85 GB/s | 91.2% (of 16.28) | 29.68 GOP/s | 2.00 |
| `gemv_int8_dp4a.comp` | `8192 x 8192` | 4.085 ms | 16.43 GB/s | ~89.1% (of 18.44) | 32.86 GOP/s | 2.00 |

### Key Week 5 Findings
1. **At `M = 1`, both hardware and GPU software hit the exact same memory wall:**
   - In `vulkan-llm-decode`, enabling hardware `DP4A` (`dotPacked4x8EXT`) yielded **no speedup** (`4.085 ms` vs. `4.041 ms` FP16-unpack) because `AI = 2.0 OP/B` sits right on the `16.28–18.44 GB/s` DRAM ceiling.
   - In RTL, scaling from `4x4` to `8x8` at `BW = 8 B/cyc` and `M = 1` barely improves throughput (`5.93 -> 7.06 OP/cyc`) because `mem_rd_cycles` (`1,792`) is nearly **2×** `compute_cycles` (`952`), leaving the `8x8` array idle over half the time. Doubling bandwidth to `BW = 16` speeds `8x8` up by **1.57×** (`2,031 -> 1,291` cycles).
2. **`M = 1` suffers spatial under-utilization + zero weight reuse:**
   - Only `1/4` rows (`25%`) on `4x4` and `1/8` rows (`12.5%`) on `8x8` do useful work, capping total utilization at `18.5%` (`4x4`) and `5.5%` (`8x8`) at `BW = 8`.
   - Furthermore, padding `A` to `N_ARR` rows per tile drops `M = 1` hardware AI to `1.00 OP/B` (vs. `2.00 OP/B` in the Vulkan GEMV kernel); unpadded `M = 1` DMA packing would halve `A` read traffic.
3. **Batching (`M = 4` / `M = 8`) unlocks the systolic array:**
   - Reusing each weight column across `M = 4` tokens on `4x4` (`BW = 8`) raises AI from `1.00 -> 3.99 OP/B` and throughput **4.0×** (`5.93 -> 23.72 OP/cyc`, `74.1%` util).
   - At `M = 8` on `8x8` (`BW = 16`), AI reaches `7.96 OP/B` and throughput jumps **8.0×** (`11.10 -> 88.84 OP/cyc`, `69.4%` util).

---

## 4. Optimizations Implemented (Post-Week-5) & Before/After Results

### What We Implemented
1. **4-Stage Pipelined `requant.v` ([rtl/requant.v](../rtl/requant.v)):** Split Stage 2 into rounding add + coarse byte shift (`>> 0,8,16,24,32,40`) + fine shift (`>> 0..7`) + clamp.
2. **On-Chip `A`/`B` Bank Reuse ([rtl/controller.v](../rtl/controller.v), [rtl/buffers.v](../rtl/buffers.v)):** Added `skip_load_a` (reuse activations across column strips) and `skip_load_b` (reuse weights across `M`-tiles when `M > N_ARR`), plus zero-idle `C_DONE` chaining.
3. **Packed Signed `INT4` Weight Unpacking (`w_int4_mode`):** Unpacks `2 * BW_BYTES_PER_CYCLE` signed 4-bit weights per external beat into dual sub-banked `B` SRAMs in 1 cycle (halving `B` external memory traffic).
4. **Streamed Multi-Strip Layer Benchmark ([analysis/hw_bench.py](../analysis/hw_bench.py)):** Replaced isolated single-strip runs with back-to-back multi-strip streaming (`MAX_K = 1024`, `K = 896`).

### Before vs. After Synthesis Fmax (`synth_ice40 -abc9`)
| Design | Before Fmax | After Fmax | Speedup | Notes |
|---|---:|---:|---:|---|
| `requant` | 55.6 MHz (`17.98 ns`) | **102.4 MHz** (`9.77 ns`) | **1.84×** | 4-stage coarse/fine shift pipeline |
| `top_4x4` | 55.4 MHz (`18.04 ns`) | **82.4 MHz** (`12.14 ns`) | **1.49×** | `10,211 LUT4`, `2,369 DFF`, `12 BRAM4K` |
| `top_8x8` | 55.6 MHz (`17.98 ns`) | **77.5 MHz** (`12.91 ns`) | **1.39×** | `31,845 LUT4`, `6,548 DFF`, `24 BRAM4K` |

### Before vs. After RTL Simulation (`K = 896`, `BW = 8` B/cyc unless noted)
| Configuration | Before (OP/cyc, Util%) | After (OP/cyc, Util%, Cyc/strip) | Wall-Clock Gain (incl. Fmax) |
|---|---:|---:|---:|
| `4x4`, `INT8`, `BW=8`, `M=1` | 5.93 (18.5%) | **6.90 (21.6%, `1,039.1`)** | **1.73×** (`0.33 -> 0.57 GOP/s`) |
| `4x4`, `INT8`, `BW=8`, `M=4` | 23.72 (74.1%) | **27.59 (86.2%, `1,039.1`)** | **1.73×** (`1.31 -> 2.27 GOP/s`) |
| `4x4`, `INT8`, `BW=8`, `M=8` | 25.37 (79.3%) | **29.17 (91.1%, `1,966.1`)** | **1.71×** (`1.41 -> 2.40 GOP/s`) |
| `8x8`, `INT8`, `BW=8`, `M=1` | 7.06 (5.5%) | **11.82 (9.2%, `1,213.1`)** | **2.33×** (`0.39 -> 0.92 GOP/s`) |
| `8x8`, `INT8`, `BW=8`, `M=8` | 56.47 (44.1%) | **94.54 (73.9%, `1,213.1`)** | **2.33×** (`3.14 -> 7.33 GOP/s`) |
| `8x8`, `INT8`, `BW=16`, `M=8` | 88.84 (69.4%) | **104.54 (81.7%, `1,097.1`)** | **1.64×** (`4.94 -> 8.10 GOP/s`) |
| `16x16`, `INT4` vs `INT8`, `BW=8`, `M=1` | — | **15.14** vs 11.26 (`1,893.2` vs `2,546.2`) | **1.34×** from `INT4` weight packing |

**Key takeaway:** Eliminating redundant `A` reloads (`skip_load_a`) flips `8x8 @ BW=8` from memory-bound (`44.1%` util) to **compute-bound (`73.9%` util, `94.54 OP/cyc`, `14.11 OP/B` AI)**, while `4x4 @ BW=8, M=8` reaches **`91.1%` effective array utilization**.

---

## 5. Next Up: Week 6
- Write the public-facing `README.md` with architecture diagrams, build/test/synthesis instructions, and final results summary.
- Configure `git config user.name` / `user.email` and commit the repository.
