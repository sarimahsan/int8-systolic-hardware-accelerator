# INT8 Systolic-Array Accelerator — Week 1 Spec

## 1. Overview
A parameterized `N x N` (default `4 x 4`) INT8 systolic-array matmul accelerator targeting LLM decode-shaped matrix multiplications (`C = A * B`, where `A` is `[M, K]` and `B` is `[K, N]`).

---

## 2. Design Decisions

### 2.1 Dataflow: Output-Stationary (OS)
- **Choice:** Output-stationary.
- **How it works:** Each Processing Element (PE) at `(r, c)` holds one `INT32` accumulator for output element `C[r, c]`. Activations (`A`) stream left-to-right across rows; weights (`B`) stream top-to-bottom down columns. Inputs are skewed by `r` and `c` cycles respectively so `A[r, k]` and `B[k, c]` meet at PE `(r, c)` on cycle `k + r + c`.
- **Justification:** Simpler control and PE datapath for a first RTL implementation—no separate weight-preload phase before compute, and each PE only needs a single `INT32` accumulator register plus two `INT8` pass-through registers.

### 2.2 Datatypes & Arithmetic
| Signal | Type | Range | Notes |
|---|---|---|---|
| Inputs (`A`) | Signed `INT8` | `[-128, 127]` | Two's complement |
| Weights (`B`) | Signed `INT8` | `[-128, 127]` | Two's complement |
| Product (`A * B`) | Signed `INT16` | `[-16256, 16384]` | Exact `8x8 -> 16` signed multiply |
| Accumulator (`C`) | Signed `INT32` | `[-2^31, 2^31 - 1]` | Exact for `K <= 131072` (no overflow possible for target `K`) |
| Requantized output (Week 4) | Signed `INT8` | `[-128, 127]` | Fixed-point scale/shift + clamp |

### 2.3 Array Size
- **Baseline:** `4 x 4` (`ARRAY_SIZE = 4`), parameterized in RTL (`parameter N = 4`) to scale to `8 x 8` / `16 x 16` in Week 4.

### 2.4 Target Workload (LLM Decode)
- **Model reference:** Qwen2.5-0.5B (`hidden_size = 896`, `intermediate_size = 4864`).
- **Primary decode matmul shape:**
  - Single-token decode (`M = 1`): `A[1, 896] x B[896, 896]` (attention projection) or `A[1, 896] x B[896, 4864]` (MLP up/gate).
  - Small-batch decode (`M = 4`, matches `4x4` tile height): `A[4, 896] x B[896, 896]`.
- **Tiling:** Arbitrary `[M, K] x [K, N]` is decomposed into `4 x 4` output tiles, accumulating over `K` in chunks of `4` (or streaming `K` continuously before draining `C`).

---

## 3. Interfaces

### 3.1 PE Interface (`pe.v`)
- `clk`, `rst_n`
- `clear_acc` (1-bit): resets `acc` to `0` on next clock edge (start of new tile).
- `en` (1-bit): advances pipeline registers and MAC.
- `a_in` (`signed [7:0]`), `b_in` (`signed [7:0]`)
- `a_out` (`signed [7:0]`), `b_out` (`signed [7:0]`): registered pass-throughs (`1` cycle delay).
- `acc_out` (`signed [31:0]`): current accumulator value.

### 3.2 Array Interface (`array.v`)
- `clk`, `rst_n`, `clear_acc`, `en`
- `a_row[0..N-1]` (`signed [7:0]`): pre-skewed activation inputs entering left edge.
- `b_col[0..N-1]` (`signed [7:0]`): pre-skewed weight inputs entering top edge.
- `c_out[0..N-1][0..N-1]` (`signed [31:0]`): accumulated tile outputs.

### 3.3 Memory / Buffer Model (`buffers.v`, `controller.v`, `top.v`, `requant.v`)
To model memory-bound decode behavior accurately in Week 5:
- **Double-buffered synchronous-read SRAMs (`buffers.v`):** Ping-pong input (`A`) and weight (`B`) banks with 1-cycle synchronous read latency (for BRAM/SRAM inference) overlap loading the next tile/chunk with computing the current one.
- **Hardware K-accumulation (`acc_mode`, `drain_en`):** Splits large `K` dimensions (e.g., `K = 896`) across `MAX_K` chunks in hardware without draining or host-summing intermediate `INT32` partial products.
- **Fixed external bandwidth model:** `BW_BYTES_PER_CYCLE` (e.g., `8` or `16` bytes/cycle, supporting both `BW >= N_ARR` multi-slice beats and `BW < N_ARR` multi-beat slices).
- **Integrated drain-path requantization (`requant.v`):** Optional `requant_en` mode scales captured `INT32` tile outputs (`signed [15:0] mul`, `[5:0] shift`) and clamps to `INT8` before draining packed `INT8` beats.
- **Handshake & counters:** `cmd_ready`/`start` pipelined command interface and `valid`/`ready` memory handshakes, tracking `total_cycles`, `compute_cycles`, `mem_rd_cycles`, `mem_wr_cycles`, and `mem_stall_cycles`.
