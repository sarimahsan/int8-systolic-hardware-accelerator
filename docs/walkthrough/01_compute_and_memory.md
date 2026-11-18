# 01 — Core Compute & Memory Modules

---

## 1. `rtl/pe.v` — Processing Element (MAC)
**Role:** One cell of the `N×N` output-stationary systolic array. Holds one accumulator `acc_out`, multiplies `a_in * b_in`, and forwards `a_in → a_out` (right) and `b_in → b_out` (down) by 1 clock cycle.

### Key Code Sections
- **Parameters:** `ACC_W = 32` (accumulator width, R5), `PIPE_PE = 0` (set to `1` for a 2-stage multiply | accumulate pipeline for higher ASIC Fmax, #24).
- **Operand Isolation (#12):**
  ```verilog
  wire nz_op = (a_in != 8'sd0) && (b_in != 8'sd0);
  wire signed [7:0] op_a = (en && nz_op) ? a_in : 8'sd0;
  wire signed [7:0] op_b = (en && nz_op) ? b_in : 8'sd0;
  ```
  If either input is `0` (common after ReLU or padding), the multiplier inputs are clamped to `0` and the accumulator clock-enable (`en && nz_op`) is gated off to save dynamic toggle power.
- **Reset-Free Datapath (R8):** `a_out` and `b_out` reset on `!rst_n`, while `acc_out` has **no async reset**—it is cleared synchronously by `clear_acc` before each non-accumulating tile (`C_CLEAR`), saving 32 reset flops per PE.

---

## 2. `rtl/array.v` — `N×N` Systolic Mesh
**Role:** Instantiates an `N×N` grid of `pe` modules using nested `generate` loops (`gen_pe_row`, `gen_pe_col`).
- `a_wire[r][0]` comes from `a_row[r*8 +: 8]`; `a_wire[r][c+1]` connects to the next PE to the right.
- `b_wire[0][c]` comes from `b_col[c*8 +: 8]`; `b_wire[r+1][c]` connects to the next PE below.
- All `N×N` accumulators are flattened onto `c_out[(r*N + c)*ACC_W +: ACC_W]`.

---

## 3. `rtl/sram_dp.v` — Explicit 1W1R Dual-Port SRAM Wrapper (#5, #15)
**Role:** Single-file abstraction for all on-chip A/B SRAMs. In simulation and FPGA (`synth_ice40`), Yosys infers hardware `SB_RAM40_4K` BRAMs. For ASIC tapeout, you swap the behavioral body in this one file for an OpenRAM/Sky130 SRAM macro.
- **Latency (`SRAM_LATENCY`):** `1` = standard 1-cycle synchronous read (`rd_q`); `2` = adds a second output register (`rd_q2`) for registered-output SRAM macros.
- **Byte Write Enable (`BYTE_WE`):** When `1`, `wr_be` masks individual bytes.
- **Parity Protection (`PARITY_EN`, #15):** When `1`, computes 1 even-parity bit per byte on write (`wr_par`), flips bit 0 if `err_inject=1` (for fault-injection testing), and checks parity on read (`err_parity`).

---

## 4. `rtl/buffers.v` — Ping-Pong A/B SRAMs, C Row Buffer & Row/Col Sums
**Role:** Manages all on-chip buffering and systolic wavefront skewing.

### Part A: INT4 Unpacking (`gen_int4_unpack`)
Unpacks each incoming `BW_BYTES_PER_CYCLE`-byte beat into `2 * BW_BYTES_PER_CYCLE` sign-extended INT8 values (low nibble `[3:0]` = even element, high nibble `[7:4]` = odd element) for `a_wr_int4` (#19) and `b_wr_int4`.

### Part B: A & B Banks (`gen_wide_sram` vs `gen_narrow_sram`)
- **Wide Bus (`BW >= N_ARR`):** Each row `r` of `A` and column `c` of `B` has **two half-depth `sram_dp` sub-banks** (`u_a_sram_0/1`, `u_b_sram_0/1`), allowing 1-cycle writes of `2×` slices per beat in INT4 mode. Each bank holds 2 ping-pong slots (`a_wr_bank`/`a_rd_bank`, `b_wr_bank`/`b_rd_bank`).
- **Narrow Bus (`BW < N_ARR`):** Multiple beats build one `k`-slice; `MY_SUB` and `MY_OFF` route each byte to its matching row/column bank.
- **Systolic Skewing & Ragged Gating (#4):**
  ```verilog
  wire signed [31:0] k_a = $signed({16'd0, t_step}) - r;
  wire valid_a = rd_en && (r < {16'd0, m_rows}) && (k_a >= 0) && (k_a < $signed({16'd0, k_len}));
  ```
  Row `r` is delayed by `r` cycles (`t_step - r`) and column `c` by `c` cycles (`t_step - c`), automatically zero-padding outside `[0, k_len)` or beyond `m_rows` / `n_cols`.

### Part C: Ping-Pong C Buffer & Row Readout (#1, #2)
- `c_mem_row` has `2 * N_ARR` entries of `N_ARR * ACC_W` bits (2 ping-pong banks × `N_ARR` rows).
- On `c_capture_en`, all `N_ARR` rows are written into bank `c_wr_bank` in 1 cycle.
- Drain reads bank `c_drn_bank` via a 2-stage **row mux (`N:1`) → column mux (`N:1`)** instead of an `N²:1` mux (#2).

### Part D: Row/Col Sum Accumulators (`gen_rc_sums`, #18)
Accumulates `row_sums[r] += a_row_out[r]` and `col_sums[c] += b_col_out[c]` as data streams into the array (`sum_en = array_en`, cleared on `sum_clr = clear_acc`), giving exact `ΣA` and `ΣB` across K-chunks for asymmetric zero-point correction.

---

## 5. `rtl/skid_buf.v` — 1-Deep Registered-Output Skid Buffer (#6)
**Role:** Sits on `top.v`'s `mem_wr_*` output port so `mem_wr_valid` and `mem_wr_data` are pure flip-flop outputs while sustaining 1 beat/cycle when `mem_wr_ready=1`.
- If `out_ready` drops while `out_valid=1`, the incoming beat is parked in `skid_data` (`skid_valid <= 1`) and `in_ready` (`!skid_valid`) deasserts on the next cycle.
- Includes `` `ifdef ASSERT_ON `` checks verifying `out_valid` and `out_data` never change while `out_valid && !out_ready`.
