# 02 — Control, Numerics & GEMM Sequencer

---

## 1. `rtl/controller.v` — 3-Engine Tile Controller
**Role:** Coordinates **three independent FSMs** (`Loader || Compute || Drain`) so memory loads, systolic compute, and requant/drain overlap across ping-pong banks.

### Engine 1: Loader FSM (`ldr_state`)
- States: `L_IDLE → L_LOAD_A → L_LOAD_B`
- Accepts a tile command when `start && cmd_ready` (`!bank_full[wr_bank]`).
- Clamps `k_len` (`1..MAX_K`), `m_rows`/`n_cols` (`1..N_ARR`), and `requant_shift` (`<= 47`) (#8).
- Tracks `a_loaded_k[0:1]` and `b_loaded_k[0:1]` (R3): if `skip_load_a/b` is used on an unloaded bank or with `k_len > loaded_k`, raises `ERR_SKIP_STALE`.
- Supports wide/narrow bus and `a_int4_mode`/`w_int4_mode` beat termination (`a_slice_last`, `b_slice_last`) without `/` or `%`.
- On completion (`ldr_commit`), sets `bank_full[wr_bank] <= 1` and toggles `wr_bank`.

### Engine 2: Compute FSM (`cmp_state`)
- States: `C_IDLE → C_CLEAR / C_PRIME → [C_PRIME2] → C_COMPUTE → [C_WAIT_C] → C_CAPTURE`
- Waits for `bank_full[rd_bank]` (and `!capture_pending` before `C_PRIME`, R4 interlock).
- `C_CLEAR` clears PE accumulators (`clear_acc=1`); `C_PRIME` keeps accumulators for `acc_mode=1` K-splitting. `C_PRIME2` is used if `SRAM_LATENCY == 2`.
- Runs `C_COMPUTE` for `cmp_k_len + 2*(N_ARR-1)` cycles, frees `bank_full[rd_bank]`, and if `cmp_drain_en=1`, waits for `!c_full[c_wr_bank]` and pulses `c_capture_en` for 1 cycle, setting `c_full[c_wr_bank] <= 1`.

### Engine 3: Drain FSM (`drn_state`, #1)
- States: `D_IDLE → [D_REQUANT] → D_DRAIN → D_DRAIN_WAIT → D_DONE`
- Picks up `c_full[c_drn_bank]` independently while Compute runs the next tile!
- `D_REQUANT`: feeds `N_ARR²` elements into `epilogue_tables` → `requant` → `q_mem`.
- `D_DRAIN` / `D_DRAIN_WAIT`: streams beats to `skid_buf` and waits for `!wr_skid_busy` before clearing `c_full[c_drn_bank]`, toggling `c_drn_bank`, and pulsing `done`.

### Safety, Counters & Assertions (#8, #9, R7)
- **Watchdog (`WD_CYCLES`):** If `rd_stall || wr_stall` persists for `WD_CYCLES`, sets `err_status[6]` (`ERR_TIMEOUT`) and resets all 3 FSMs to idle.
- **Error Status (`err_status[6:0]`):** `[0]K_ZERO`, `[1]K_OVER`, `[2]SHIFT_OVER`, `[3]SKIP_STALE`, `[4]BANK_OVF`, `[5]PARITY`, `[6]TIMEOUT`, cleared via write-1-to-clear `err_clr`.
- **Saturating Counters (R7):** `total_cycles`, `compute_cycles`, `mem_rd_cycles`, `mem_wr_cycles`, `mem_stall_cycles` saturate at `32'hFFFF_FFFF`.
- **Inline Assertions (`` `ifdef ASSERT_ON ``):** Checks R4, bank overflow, Loader/Compute bank collisions, `c_capture_en` bank collisions, `done` 1-cycle pulse, `busy` bounds, and `mem_rd_idx` wrap.

---

## 2. `rtl/epilogue_tables.v` — Per-Channel Tables, Asym ZP & Activation LUT (#17, #18)
**Role:** Stores per-output-channel config and applies asymmetric zero-point correction before `requant`, plus an activation LUT after `requant`.
- **Tables:** `pc_mul[0:N_ARR-1]`, `pc_shift[0:N_ARR-1]`, `pc_bias[0:N_ARR-1]` (written via `pc_wr_*`), and 256-entry `act_lut[0:255]` (written via `lut_wr_*`).
- **2-Stage Pre-Requant Pipeline (`E0 → E1`):**
  - `E0`: looks up `r_sum`, `c_sum`, `base_bias`, `mul`, `shift`, and computes `zp_a*zp_b`, `zp_b*r_sum`, `zp_a*c_sum`.
  - `E1`: computes `k_total*zp_ab` and combines `eff_bias = base_bias + k_total*zp_a*zp_b - zp_b*r_sum - zp_a*c_sum` when `asym_en=1`.
- **Post-Requant Stage:** Registers `lut_en ? act_lut[rq_q_in] : rq_q_in` onto `epi_q_out`.

---

## 3. `rtl/requant.v` — 7-Stage Pipelined Requantization Unit (#3, #16)
**Role:** Converts `ACC_W`-bit signed accumulators to `INT8` bit-exact with `ref/int8_matmul_ref.py`:
- **Stage 0:** `s0_biased <= c_in + bias` (33-bit signed).
- **Stage 1:** Splits `(ACC_W+1) × 16` signed multiply into `c_lo_u * mul` and `c_hi_s * mul` (#3).
- **Stage 2:** Combines `(s1_prod_hi <<< 16) + s1_prod_lo`.
- **Stage 3:** Adds rounding constant (`R1`: `0` when `shift==0`; `R2`: `rnd_mode` `0`=half-up, `1`=half-away-from-zero, `2`=half-even).
- **Stage 4:** Coarse byte-aligned arithmetic right shift (`>> 0, 8, 16, 24, 32, 40, 48`).
- **Stage 5:** Fine shift (`>> 0..7`) + `out_zp` + optional `res_in` (`res_en`).
- **Stage 6:** Configurable clamp `[clamp_lo, clamp_hi]` (e.g. `[0, 127]` for fused ReLU) and saturating `sat_hi_cnt` / `sat_lo_cnt` counters.

---

## 4. `rtl/top.v` — Tile-Level Top Integration
Connects `controller`, `buffers`, `epilogue_tables`, `requant`, `array`, and `skid_buf`, and registers `mem_rd_data` + `a_wr_*`/`b_wr_*` at the memory boundary (#6).

---

## 5. `rtl/gemm_sequencer.v` & `rtl/gemm_top.v` — Hardware GEMM Sequencer (#21, #22)
**Role:** Sits in front of `top.v` so the host issues **one** `{M, N, K, loop_order, w_int4, requant_*}` descriptor instead of individual tiles.
- **8-Entry Command FIFO:** Queues up to 8 GEMM descriptors back-to-back.
- **3-Level Loop Nest (`mt_off`, `nt_off`, `kc_off`):**
  - Automatically clamps ragged `tile_m_rows` / `tile_n_cols` (#4) and K-splits (`tile_acc_mode`, `tile_drain_en`).
  - `loop_order=0` (A-stationary): keeps `A` strip, sweeps `N`, sets `tile_skip_load_a=1` for `nt_off > 0`.
  - `loop_order=1` (B-stationary): keeps `B` strip, sweeps `M`, sets `tile_skip_load_b=1` for `mt_off > 0`.
  - Exports `tiles_issued` and `loads_skipped` telemetry.
