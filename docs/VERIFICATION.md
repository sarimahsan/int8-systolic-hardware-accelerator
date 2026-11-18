# Verification Plan & Coverage Matrix

This document maps every RTL feature, safety invariant, and numerical corner to its automated test and assertion in `tb/` and `rtl/`.

## 1. Feature ↔ Test ↔ Assertion Matrix

| Feature / Requirement | Testbench / Testcase | Inline Assertion (`ASSERT_ON`) | Golden Reference |
|---|---|---|---|
| PE MAC, `en` stall, `clear_acc`, R8 reset-free `acc_out` | `tb/test_pe.py` (`test_pe_edge_cases`, `test_pe_random_regression`) | — | `np.int32` |
| `N×N` systolic dataflow, pre-skew, stalls | `tb/test_array.py` (`test_array_edge_cases`, `test_array_random_regression`) | — | `ref/int8_matmul_ref.py::int8_matmul_ref` |
| Requantization: `shift=0` (R1), `shift=47`, `mul=±32768/32767`, `rnd_mode` 0/1/2 (R2) | `tb/test_requant.py` (`test_requant_edge_cases`, `test_requant_random`) | — | `ref/int8_matmul_ref.py::requantize_int32_to_int8` |
| Double-buffered load/compute overlap & bank reuse (`skip_load_a/b`) | `tb/test_top.py` (`test_top_hw_accumulate_and_overlap`, `test_top_bank_reuse`) | Loader/Compute bank collision check | `int8_matmul_ref` |
| Hardware K-accumulation (`acc_mode=1`, `drain_en=0`) | `tb/test_top.py` (`test_top_hw_accumulate_and_overlap`, `test_top_tiled_regression`) | R4 `capture_pending` interlock before `C_PRIME` | `int8_matmul_ref` |
| Packed INT4 weight mode (`w_int4_mode=1`) & narrow bus (`BW < N_ARR`) | `tb/test_top.py` (`test_top_int4_weights`, `test_top_16x16_narrow_bus_runner`) | `mem_rd_idx` no-wrap check (R6) | `int8_matmul_ref` |
| Registered external memory I/O & skid buffer (#6) | `tb/test_top.py` (`test_top_with_mem_stalls`, `test_top_stress_50_tiles`) | `skid_buf` valid/data hold while `!out_ready` | `int8_matmul_ref` |
| Runtime command guards (#8) & stale skip check (R3) | `tb/test_top.py` (`test_top_command_guards`) | `bank_full` overflow check | — |
| Watchdog timeout recovery (#8) | `tb/test_top.py` (`test_top_watchdog_runner`) | — | — |
| X-propagation & mid-transaction reset recovery (R8, #10) | `tb/test_top.py` (`test_top_x_prop_and_mid_reset`) | — | `int8_matmul_ref` |
| Directed extremes (`-128/+127`, `K=1`, `K=MAX_K`) (#34) | `tb/test_top.py` (`test_top_directed_corners`) | — | `int8_matmul_ref` / `requantize_int32_to_int8` |
| 50-tile randomized backpressure stress (#10) | `tb/test_top.py` (`test_top_stress_50_tiles`) | All `ASSERT_ON` checks active | `int8_matmul_ref` / `requantize_int32_to_int8` |

## 2. Running Verification Locally

```bash
# Pure Verilog-2001 compile check
iverilog -g2001 -Wall -s top -o /tmp/top.vvp rtl/sram_dp.v rtl/skid_buf.v rtl/pe.v rtl/array.v rtl/requant.v rtl/buffers.v rtl/controller.v rtl/top.v

# Verilator strict lint
verilator --lint-only -Wall -Irtl --top-module top rtl/sram_dp.v rtl/skid_buf.v rtl/pe.v rtl/array.v rtl/requant.v rtl/buffers.v rtl/controller.v rtl/top.v

# Dual-simulator cocotb regression
SIM=icarus pytest tb/ -v
SIM=verilator pytest tb/ -v
```
