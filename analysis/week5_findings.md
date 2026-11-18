# Week 5 Findings: Decode Roofline & Memory-Bound Behavior

## 1. Measured RTL Results (`K = 896`, Qwen2.5-0.5B `hidden_size`)
Simulated directly on [top.v](../rtl/top.v) (`MAX_K = 256`, hardware `K`-accumulation across 4 chunks `256+256+256+128`, drain-path `requant_en = 1`):

| Array | BW (B/cyc) | Batch `M` | Total Cycles | Compute Cycles | Mem Rd Cycles | Mem Wr Cycles | OP/cyc | Array Util | HW AI (OP/B) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `4x4` | 8 | 1 | 1,209 | 920 | 896 | 2 | 5.93 | 18.5% | 1.00 |
| `4x4` | 8 | 2 | 1,209 | 920 | 896 | 2 | 11.86 | 37.1% | 2.00 |
| `4x4` | 8 | 4 | 1,209 | 920 | 896 | 2 | 23.72 | 74.1% | 3.99 |
| `4x4` | 8 | 8 | 2,260 | 1,840 | 1,792 | 4 | 25.37 | 79.3% | 3.99 |
| `4x4` | 16 | 1 | 1,080 | 920 | 448 | 1 | 6.64 | 20.7% | 1.00 |
| `4x4` | 16 | 4 | 1,080 | 920 | 448 | 1 | 26.55 | 83.0% | 3.99 |
| `8x8` | 8 | 1 | 2,031 | 952 | 1,792 | 8 | 7.06 | 5.5% | 1.00 |
| `8x8` | 8 | 4 | 2,031 | 952 | 1,792 | 8 | 28.23 | 22.1% | 3.98 |
| `8x8` | 8 | 8 | 2,031 | 952 | 1,792 | 8 | 56.47 | 44.1% | 7.96 |
| `8x8` | 16 | 1 | 1,291 | 952 | 896 | 4 | 11.10 | 8.7% | 1.00 |
| `8x8` | 16 | 4 | 1,291 | 952 | 896 | 4 | 44.42 | 34.7% | 3.98 |
| `8x8` | 16 | 8 | 1,291 | 952 | 896 | 4 | 88.84 | 69.4% | 7.96 |

*(Full JSON in [hw_results.json](hw_results.json); plots in [roofline.png](roofline.png) and [utilization.png](utilization.png).)*

## 2. Full Qwen2.5-0.5B Layer Cycle Projection (Single-Tile Strip Scaled)
Each `[M, 896] x [896, N]` layer executes `N / N_ARR` independent column strips:
- **Attention Q/K/V/O (`N = 896`, `224` strips on `4x4`, `112` strips on `8x8`):**
  - `4x4 @ BW=8`: `224 * 1,209 = 270,816` cycles (`4.89 ms` @ `55.4 MHz` system clock)
  - `8x8 @ BW=8`: `112 * 2,031 = 227,472` cycles (`4.09 ms` @ `55.6 MHz`)
  - `8x8 @ BW=16`: `112 * 1,291 = 144,592` cycles (`2.60 ms` @ `55.6 MHz`)
- **MLP Up/Gate (`N = 4864`, `1,216` strips on `4x4`, `608` strips on `8x8`):**
  - `4x4 @ BW=8`: `1,216 * 1,209 = 1,470,144` cycles (`26.5 ms` @ `55.4 MHz`)
  - `8x8 @ BW=16`: `608 * 1,291 = 784,928` cycles (`14.1 ms` @ `55.6 MHz`)

## 3. Answers to Week 5 Questions
1. **At decode batch size `M = 1`, does the array stay idle waiting on memory?**
   - **Yes, in two ways:**
     1. **Spatial idleness (always at `M = 1`):** `75%` of `4x4` PEs (`3/4` rows) and `87.5%` of `8x8` PEs (`7/8` rows) multiply zeros every cycle, capping effective utilization at **18.5%** (`4x4`) and **5.5%** (`8x8`) at `BW = 8`.
     2. **Temporal memory-stall idleness (on larger arrays):** On `8x8 @ BW = 8`, loading `A` + `B` takes **`1,792` cycles** while computing takes only **`952` cycles**, so the `8x8` array sits idle waiting on memory for **over half the execution** (`952 / 2,031 = 46.9%` active). Doubling bandwidth to `BW = 16` cuts `8x8` cycles by **1.57×** (`2,031 -> 1,291`).
2. **How does that change with batch size `M` or weight reuse?**
   - Increasing batch size from `M = 1` to `M = 4` (on `4x4`) or `M = 8` (on `8x8`) reuses each loaded weight column across `4` or `8` tokens, raising Arithmetic Intensity from **`1.00 -> 3.99` (`4x4`)** and **`1.00 -> 7.96` (`8x8`) OPs/Byte**, and multiplying achieved throughput by **4.0×** (`5.93 -> 23.72 OP/cyc`) and **8.0×** (`11.10 -> 88.84 OP/cyc` at `BW=16`).
   - Note that `4x4` at `M = 8` (`2` `M`-tiles) still reloads `B` per `M`-tile (`AI` stays `3.99`), showing why tiling `M <= N_ARR` without weight-stationary/SRAM weight caching caps reuse at `N_ARR`.

## 4. Hardware vs. Software Comparison (`D:\vulkan-llm-decode`)
From `D:\vulkan-llm-decode\README.md` (Intel UHD Graphics Xe-LP, Vulkan 1.4, `18.44 GB/s` streaming DRAM roofline / `16.28 GB/s` GEMV saturation baseline):

| Implementation | Workload (`M = 1`) | Latency | Achieved BW | % BW Roofline | Throughput | AI (OP/Byte) |
|---|---|---:|---:|---:|---:|---:|
| **Vulkan INT8 GEMV** (`gemv_int8.comp`) | `4096 x 4096` | 1.296 ms | 12.96 GB/s | 79.6% (of 16.28) | 25.89 GOP/s | 2.00 |
| **Vulkan INT8 GEMV** (`gemv_int8.comp`) | `8192 x 8192` | 4.522 ms | 14.85 GB/s | 91.2% (of 16.28) | 29.68 GOP/s | 2.00 |
| **Vulkan INT8 DP4A** (`gemv_int8_dp4a.comp`) | `8192 x 8192` | 4.085 ms | 16.43 GB/s | ~89.1% (of 18.44) | 32.86 GOP/s | 2.00 |
| **RTL 4x4** (`BW=8, @ 55.4 MHz`) | `K = 896` slice | 21.8 us/strip | 0.33 GB/s (eff) | 74.1% (of 0.44) | 0.33 GOP/s | 1.00 |
| **RTL 4x4** (`M=4, BW=8, @ 55.4 MHz`) | `K = 896` slice | 21.8 us/strip | 0.33 GB/s (eff) | 74.1% (of 0.44) | 1.31 GOP/s | 3.99 |
| **RTL 8x8** (`M=8, BW=16, @ 55.4 MHz`) | `K = 896` slice | 23.3 us/strip | 0.62 GB/s (eff) | 69.4% (of 0.89) | 4.92 GOP/s | 7.96 |

*(Note: RTL numbers reflect a single small array at `55.4 MHz` pre-route iCE40 logic clock and `8–16 B/cyc` bus; the key comparison is **efficiency, bytes/op, and roofline position**, not raw clock-scaled speed.)*

- **Same fundamental bottleneck at `M = 1`:** In `vulkan-llm-decode`, enabling hardware `DP4A` (`dotPacked4x8EXT`) gave **zero** speedup (`4.085 ms` vs `4.041 ms` FP16-unpack) because both kernels sit against the `16.28–18.44 GB/s` DRAM wall at `AI = 2.0 OP/B`. Likewise, doubling our systolic array from `4x4` to `8x8` at `BW = 8 B/cyc` and `M = 1` gives almost no throughput gain (`5.93 -> 7.06 OP/cyc`) because the `8x8` array stalls waiting on memory.
- **Why `vulkan-llm-decode` hits `AI = 2.0` vs initial RTL `AI = 1.0` at `M = 1`:** Initially, padding `A` to `N_ARR` rows per strip halved `M = 1` AI to `1.00 OP/B`; adding on-chip `A` bank reuse (`skip_load_a`) amortizes `A` across strips and lifts `M = 1` AI to `1.77 OP/B` (`3.18 OP/B` in `INT4` mode).

## 5. Post-Optimization Streamed Sweep (`hw_results_opt.json`)
Re-running with **4-stage pipelined `requant.v` (`82.4 MHz` `top_4x4` / `77.5 MHz` `top_8x8`)**, **`MAX_K = 1024` + `skip_load_a`/`skip_load_b` bank reuse**, and **packed `INT4` weight mode (`w_int4_mode`)**:

| Array | Weights | BW (B/cyc) | `M` | Cyc/strip | OP/cyc | Util% | HW AI (OP/B) | GOP/s (@ 82.4/77.5 MHz) |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `4x4` | INT8 | 8 | 1 | 1,039.1 | 6.90 | 21.6% | 1.77 | 0.57 |
| `4x4` | INT8 | 8 | 4 | 1,039.1 | 27.59 | 86.2% | 7.08 | 2.27 |
| `4x4` | INT8 | 8 | 8 | 1,966.1 | 29.17 | **91.1%** | 5.32 | 2.40 |
| `8x8` | INT8 | 8 | 1 | 1,213.1 | 11.82 | 9.2% | 1.76 | 0.92 |
| `8x8` | INT8 | 8 | 8 | 1,213.1 | 94.54 | **73.9%** | **14.11** | 7.33 |
| `8x8` | INT8 | 16 | 8 | 1,097.1 | 104.54 | **81.7%** | **14.11** | 8.10 |
| `16x16` | INT4 | 8 | 1 | 1,893.2 | 15.14 | 3.0% | 2.60 | — |

- `8x8 @ BW=8, M=8` improves **1.67×** in cycles/strip (`2,031 -> 1,213.1`) and **2.33×** in GOP/s (`3.14 -> 7.33 GOP/s`), confirming that amortizing `A` across strips eliminates the `8x8` memory wall.
