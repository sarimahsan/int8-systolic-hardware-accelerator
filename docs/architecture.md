# INT8 Systolic-Array Accelerator — Current Hardware Architecture

This document describes the complete microarchitecture of the parameterized `N_ARR × N_ARR` output-stationary INT8 systolic-array accelerator implemented in `rtl/`.

---

## 1. System Overview

![System Architecture](diagrams/architecture.png)

```mermaid
flowchart LR
    EXT_IN["External Memory<br/>(BW_BYTES_PER_CYCLE = 8–16 B/cyc)"]
    INT4["INT4 Unpacker<br/>(w_int4_mode: 2×BW weights/beat)"]
    A_SRAM["buffers.v: A SRAM (Ping-Pong 0/1)<br/>N_ARR × MAX_K INT8<br/>Skewed Sync Read (t - r)"]
    B_SRAM["buffers.v: B SRAM (Ping-Pong 0/1)<br/>N_ARR × MAX_K INT8<br/>Even/Odd Sub-banks (t - c)"]
    CTRL["controller.v: Dual-FSM<br/>• Loader (L_LOAD_A/B)<br/>• Compute / Drain<br/>• skip_load_a/b, acc_mode"]
    ARR["array.v: N_ARR × N_ARR<br/>Output-Stationary PE Mesh<br/>(INT8 × INT8 → INT32)"]
    C_BUF["buffers.v: C / Q Buffer<br/>N_ARR² × INT32 / INT8"]
    REQ["requant.v: 4-Stage Pipeline<br/>Mul(32×16) → Round → Shift → Clamp"]
    EXT_OUT["External Drain Port<br/>(INT32 or Packed INT8)"]

    EXT_IN -->|"A tile"| A_SRAM
    EXT_IN -->|"B tile"| INT4 --> B_SRAM
    A_SRAM -->|"a_row[N*8]"| ARR
    B_SRAM -->|"b_col[N*8]"| ARR
    ARR -->|"c_out[N²*32]"| C_BUF
    C_BUF -->|"rq_c_data (INT32)"| REQ
    REQ -->|"rq_q_data (INT8)"| C_BUF
    C_BUF -->|"mem_wr_data"| EXT_OUT
    CTRL -.->|"wr/rd bank, t_step, en"| A_SRAM & B_SRAM & ARR & REQ
```

### `4×4` vs `8×8` Grid Microarchitectures
- **`4×4` Microarchitecture (`16` PEs, `12` BRAM4Ks):** [arch_4x4.png](diagrams/arch_4x4.png) | [arch_4x4.svg](diagrams/arch_4x4.svg)
- **`8×8` Microarchitecture (`64` PEs, `24` BRAM4Ks):** [arch_8x8.png](diagrams/arch_8x8.png) | [arch_8x8.svg](diagrams/arch_8x8.svg)

---

## 2. Top-Level Parameters & Port Interface ([rtl/top.v](../rtl/top.v))

### Parameters
| Parameter | Default | Description |
|---|---:|---|
| `N_ARR` | `4` | Systolic array dimension (`4` for `4×4`, `8` for `8×8`, `16` for `16×16`) |
| `MAX_K` | `256` | Maximum `K` depth per SRAM bank (`2 × MAX_K` total per row/column across ping-pong banks) |
| `BW_BYTES_PER_CYCLE` | `8` | External memory bus width in bytes/cycle (`>= 4`, multiple of `4`; supports `BW >= N_ARR` and `BW < N_ARR`) |

### Ports
| Group | Signal | Dir | Width | Description |
|---|---|---|---:|---|
| **Clock / Reset** | `clk`, `rst_n` | In | `1` | System clock (`posedge`) and active-low reset (`negedge`) |
| **Command** | `start` | In | `1` | Issues a tile command when `cmd_ready == 1` |
| | `k_len` | In | `16` | Active `K` length for this tile (`1 .. MAX_K`) |
| | `acc_mode` | In | `1` | `0`: clear PE accumulators (`C_CLEAR`); `1`: accumulate onto existing PEs (`C_PRIME`) |
| | `drain_en` | In | `1` | `1`: capture & drain tile output after compute; `0`: keep partial sum in PEs |
| | `requant_en` | In | `1` | `1`: run `INT32 -> INT8` requantizer before draining packed `INT8` beats; `0`: drain `INT32` |
| | `requant_mul` | In | `16` | Signed 16-bit fixed-point multiplier (`[-32768, 32767]`) |
| | `requant_shift` | In | `6` | Right-shift amount (`0 .. 47`) |
| | `skip_load_a` | In | `1` | `1`: reuse `A` bank already in on-chip SRAM without external `L_LOAD_A` |
| | `skip_load_b` | In | `1` | `1`: reuse `B` bank already in on-chip SRAM without external `L_LOAD_B` |
| | `w_int4_mode` | In | `1` | `1`: unpack `2 * BW` signed `INT4` weights per `B` beat (`2×` weight load bandwidth) |
| | `cmd_ready` | Out | `1` | High when Loader is idle and the next ping-pong slot is free |
| | `done`, `busy` | Out | `1` | `done`: 1-cycle pulse on tile completion; `busy`: high while any tile is active/queued |
| **Memory Read** | `mem_rd_req` | Out | `1` | High during `L_LOAD_A` and `L_LOAD_B` |
| | `mem_rd_sel` | Out | `1` | `0`: reading `A` tile; `1`: reading `B` tile |
| | `mem_rd_idx` | Out | `16` | Beat index (`0, 1, 2, ...`) |
| | `mem_rd_valid` | In | `1` | External memory data valid (`valid`/`ready` handshake) |
| | `mem_rd_data` | In | `BW*8` | Packed `INT8` (or `INT4` when `mem_rd_sel=1 && w_int4_mode=1`) beat |
| **Memory Write** | `mem_wr_valid` | Out | `1` | High during `C_DRAIN` |
| | `mem_wr_ready` | In | `1` | External memory ready to accept drain beat |
| | `mem_wr_data` | Out | `BW*8` | Drained `INT32` words (`BW/4` per beat) or packed `INT8` bytes (`BW` per beat) |
| **Counters** | `total_cycles` | Out | `32` | Wall-clock cycles while `busy == 1` |
| | `compute_cycles` | Out | `32` | Cycles spent actively multiplying in `C_COMPUTE` |
| | `mem_rd_cycles` | Out | `32` | Cycles with `mem_rd_req == 1` |
| | `mem_wr_cycles` | Out | `32` | Cycles with `mem_wr_valid == 1` |
| | `mem_stall_cycles` | Out | `32` | Cycles stalled on `!mem_rd_valid` or `!mem_wr_ready` |

---

## 3. Module-by-Module Microarchitecture

### 3.1 Processing Element ([rtl/pe.v](../rtl/pe.v)) — [pe.svg](diagrams/pe.svg)
- **Datapath:**
  - `prod = $signed(a_in) * $signed(b_in)` (`8×8 → 16-bit` exact two's-complement signed product).
  - Sign-extended to 32 bits (`prod_ext`) and added to `acc_out` (`32-bit` signed accumulator).
- **Registers (`48` DFFs total per PE):**
  - `a_out` (`8` bits): 1-cycle horizontal pass-through register (enabled by `en`).
  - `b_out` (`8` bits): 1-cycle vertical pass-through register (enabled by `en`).
  - `acc_out` (`32` bits): cleared to `0` when `clear_acc == 1`, else accumulates `acc_out + prod_ext` when `en == 1`.
- **Synthesized size:** `2,537` CMOS2 cells (`48` DFFs + `2,489` gates, logic depth `70`) | `401 LUT4`, `26 CARRY`, `48 DFF` (`129.5 MHz` on iCE40).

### 3.2 Systolic Mesh ([rtl/array.v](../rtl/array.v)) — [array_4x4.svg](diagrams/array_4x4.svg)
- **Dataflow:** Output-stationary `N × N` grid of `pe` instances.
  - Row `r` receives skewed activation `a_row[r*8 +: 8]` at its left edge (`PE(r, 0)`) and forwards `a_out → a_in` left-to-right across columns `c = 0 .. N-1`.
  - Column `c` receives skewed weight `b_col[c*8 +: 8]` at its top edge (`PE(0, c)`) and forwards `b_out → b_in` top-to-bottom down rows `r = 0 .. N-1`.
- **Wavefront timing:** Because `buffers.v` delays row `r` by `r` cycles and column `c` by `c` cycles, `A[r, k]` and `B[k, c]` arrive together at `PE(r, c)` on cycle `t = k + r + c`.
- **Active compute duration:** `K + 2*(N - 1)` cycles (`K + 6` for `4×4`, `K + 14` for `8×8`).

### 3.3 Ping-Pong Synchronous SRAM Buffers ([rtl/buffers.v](../rtl/buffers.v))
- **`A` Activation SRAMs (`N_ARR` banks):**
  - Simple dual-port 1W1R synchronous SRAMs with depth `2 * (MAX_K / SLICES_PER_BEAT)` and width `SLICES_PER_BEAT * 8` bits (`WIDE_BUS`), or depth `2 * MAX_K` and width `8` bits (`!WIDE_BUS`).
  - Independent `a_wr_bank` and `a_rd_bank` allow Loader to fill one bank while Compute reads the other, or keep `A` pinned across strips via `skip_load_a`.
  - **Skewed Read:** On cycle `t_step`, row `r` computes `k_a = t_step - r`, reads `{a_rd_bank, k_a}` synchronously on `posedge clk`, and gates out-of-range indices (`k_a < 0` or `k_a >= k_len`) to `0` using a registered `valid_a_d` bit.
- **`B` Weight SRAMs (`N_ARR` columns × 2 Even/Odd Sub-banks) & `INT4` Unpacker:**
  - Combinational `gen_int4_unpack` sign-extends low/high nibbles of every incoming byte (`{{4{b[3]}}, b[3:0]}` and `{{4{b[7]}}, b[7:4]}`).
  - In `WIDE_BUS` mode (`BW >= N_ARR`), each column `c` uses two sub-banks (`b_mem_0` for even beats, `b_mem_1` for odd beats) so `w_int4_mode == 1` writes **both** sub-banks (`2 * SLICES_PER_BEAT` slices) in a single clock cycle.
  - Infers **`12` `SB_RAM40_4K` BRAMs** on `4×4` (`4` for `A` + `8` for `B`) and **`24` `SB_RAM40_4K` BRAMs** on `8×8`.
- **`C / Q` Output Capture & Drain Buffers:**
  - `c_mem`: `N_ARR * N_ARR` `INT32` registers capturing `c_out` in 1 cycle (`C_CAPTURE`).
  - `q_mem`: `N_ARR * N_ARR` `INT8` registers storing requantized outputs during `C_REQUANT`.

### 3.4 Decoupled Dual-FSM Controller ([rtl/controller.v](../rtl/controller.v))
```mermaid
stateDiagram-v2
    state "Loader FSM (Producer)" as Loader {
        [*] --> L_IDLE
        L_IDLE --> L_LOAD_A : start & cmd_ready & !skip_load_a
        L_IDLE --> L_LOAD_B : start & cmd_ready & skip_load_a & !skip_load_b
        L_IDLE --> L_IDLE : start & cmd_ready & skip_load_a & skip_load_b (commit)
        L_LOAD_A --> L_LOAD_B : A done & !skip_load_b
        L_LOAD_A --> L_IDLE : A done & skip_load_b (commit)
        L_LOAD_B --> L_IDLE : B done (commit)
    }
    state "Compute & Drain FSM (Consumer)" as Compute {
        [*] --> C_IDLE
        C_IDLE --> C_CLEAR : bank_full & !acc_mode
        C_IDLE --> C_PRIME : bank_full & acc_mode
        C_CLEAR --> C_COMPUTE : prefetch t=0 & clear PEs
        C_PRIME --> C_COMPUTE : prefetch t=0 (keep PEs)
        C_COMPUTE --> C_CAPTURE : compute done & drain_en
        C_COMPUTE --> C_DONE : compute done & !drain_en
        C_CAPTURE --> C_REQUANT : requant_en
        C_CAPTURE --> C_DRAIN : !requant_en
        C_REQUANT --> C_DRAIN : N² outputs valid
        C_DRAIN --> C_DONE : all beats drained
        C_DONE --> C_CLEAR : next bank_full & !acc_mode
        C_DONE --> C_PRIME : next bank_full & acc_mode
        C_DONE --> C_IDLE : !bank_full
    }
```
- **2-Slot Occupancy Queue (`bank_full[1:0]`):** Coordinates the Loader and Compute FSMs so `L_LOAD_A`/`L_LOAD_B` of tile $i+1$ overlaps with `C_COMPUTE`/`C_DRAIN` of tile $i$.
- **Zero-Cycle Prefetch Overlap:** `C_CLEAR` and `C_PRIME` issue the synchronous SRAM read for `t_step = 0` on the same clock cycle before `C_COMPUTE` begins.

### 3.5 4-Stage Pipelined Requantizer ([rtl/requant.v](../rtl/requant.v)) — [requant.svg](diagrams/requant.svg)
Computes `clamp(((c_in * mul) + (1 << (shift - 1))) >>> shift, -128, 127)` across 4 registered stages:
1. **Stage 1 (`s1_prod`):** Signed `32 × 16 → 49-bit` multiply (`$signed(c_in) * $signed(mul)`).
2. **Stage 2 (`s2_sum`):** Half-up rounding constant generation (`1 <<< (shift - 1)`) + 49-bit addition.
3. **Stage 3 (`s3_coarse`):** Coarse byte-aligned arithmetic right shift (`>>> 0, 8, 16, 24, 32, 40` via `s2_shift[5:3]`).
4. **Stage 4 (`q_out`):** Fine arithmetic right shift (`>>> 0..7` via `s3_fine_shift`) + saturation clamp to `[-128, 127]`.

---

## 4. Synthesized Hardware Summary (Yosys 0.52)

| Module / Config | iCE40 LUT4 | CARRY | DFF | BRAM4K | Pre-Route Fmax | CMOS2 Cells | CMOS2 Gates | Gate Depth |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `pe` | 401 | 26 | 48 | 0 | **129.5 MHz** (`7.72 ns`) | 2,537 | 2,489 | 70 |
| `requant` (4-stage) | 1,834 | 180 | 173 | 0 | **102.4 MHz** (`9.77 ns`) | 9,434 | 9,261 | 86 |
| `controller_4` | 528 | 343 | 436 | 0 | **186.4 MHz** (`5.37 ns`) | 2,656 | 2,220 | 34 |
| `array_4x4` | 6,206 | 422 | 704 | 0 | **119.8 MHz** (`8.35 ns`) | 39,492 | 38,772 | 71 |
| `array_8x8` | 24,826 | 1,690 | 2,944 | 0 | **119.8 MHz** (`8.35 ns`) | 156,127 | 153,119 | 73 |
| `top_4x4` (`MAX_K=256, BW=8`) | 10,211 | 1,195 | 2,369 | **12** | **82.4 MHz** (`12.14 ns`) | — | — | — |
| `top_8x8` (`MAX_K=256, BW=8`) | 31,845 | 2,636 | 6,548 | **24** | **77.5 MHz** (`12.91 ns`) | — | — | — |
