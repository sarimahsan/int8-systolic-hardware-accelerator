# INT8 Systolic-Array Accelerator — Project Status & Results

## 1. What We Are Making
An open-source, parameterized `N x N` (default `4 x 4`) **output-stationary INT8 systolic-array matmul accelerator** in Verilog/SystemVerilog, targeting LLM decode-shaped matrix multiplications (`C = A * B`, `INT8 x INT8 -> INT32`, with optional drain-path fixed-point requantization back to `INT8`).

The end goal is to:
1. Design and bit-exact verify the RTL against a NumPy/PyTorch reference for Qwen2.5-0.5B decode shapes (`M = 1` and `M = 4`, `K = 896`, `N = 896 / 4864`).
2. Synthesize the design with Yosys to study area, BRAM inference, and timing scaling (`4x4` vs `8x8`).
3. Measure cycle counts and memory-stall behavior under a fixed external memory bandwidth (`BW_BYTES_PER_CYCLE`) with realistic double-buffered load/compute overlap, and compare hardware efficiency (roofline, utilization, bytes/op) against GPU software kernels (Vulkan/CUDA).

---

## 2. Where We Are Now
**Weeks 1 through 4 (plus pre-Week-5 architecture fixes) are complete and verified.**
- **Completed:** Spec & reference (Week 1), PE & `4x4` systolic array (Week 2), double-buffered controller FSM, synchronous-read SRAM buffers, hardware K-accumulation & tiling (Week 3), Yosys synthesis (`4x4` vs `8x8` area + pre-route ABC9 Fmax) & drain-integrated 2-stage pipelined requantization unit (Week 4).
- **Up next:**
  - **Week 5:** Hardware vs. software comparison and roofline analysis (`analysis/`) for decode shapes (`M = 1` vs `M = 4`).
  - **Week 6:** Final repo cleanup, architecture/dataflow diagrams, and write-up (`README.md`).
  - *(Optional stretch)*: OpenROAD/OpenLane or `nextpnr-ice40` run for post-place-and-route area/Fmax.

---

## 3. What Has Been Done So Far

### Week 1: Spec & Bit-Exact Reference
- [docs/spec.md](spec.md): Froze output-stationary dataflow, `INT8` inputs/weights, `INT32` accumulators, `N x N` parameterized array, Qwen2.5-0.5B decode workload shapes, and module interfaces.
- [ref/int8_matmul_ref.py](../ref/int8_matmul_ref.py): Bit-exact `INT8 -> INT32` matmul reference, fixed-point `INT32 -> INT8` requantization (`requantize_int32_to_int8`), edge-case generator, and `.hex` test-vector emitter.

### Week 2: Processing Element & `4x4` Systolic Array
- [rtl/pe.v](../rtl/pe.v): Signed `INT8 x INT8 -> INT32` MAC with `clear_acc`, `en`, and 1-cycle registered `a_out` / `b_out` pass-throughs.
- [rtl/array.v](../rtl/array.v): Parameterized `N x N` (`N = 4` default) systolic mesh wiring PEs horizontally for activations and vertically for weights.
- [tb/test_pe.py](../tb/test_pe.py) & [tb/test_array.py](../tb/test_array.py): Cocotb unit and array tests with pre-skewed inputs, extreme `INT8` values (`-128`, `127`), `en` stalls, and VCD waveform generation.

### Week 3: Double-Buffered Controller, Synchronous SRAM Buffers & Tiling
- [rtl/buffers.v](../rtl/buffers.v): Double-buffered (ping-pong) simple dual-port synchronous-read SRAMs for `A` and `B` (inferring hardware BRAMs instead of flip-flops, supporting both `BW >= N_ARR` and `BW < N_ARR` with elaboration checks), plus `INT32`/`INT8` output capture/drain buffers.
- [rtl/controller.v](../rtl/controller.v): Decoupled Loader (`L_IDLE -> L_LOAD_A -> L_LOAD_B`) and Compute/Drain (`C_IDLE -> C_CLEAR/C_PRIME -> C_COMPUTE -> C_CAPTURE -> C_REQUANT -> C_DRAIN -> C_DONE`) FSMs supporting:
  - Overlapped load & compute across ping-pong banks
  - Hardware `K`-accumulation (`acc_mode`, `drain_en`) across `MAX_K` chunks without intermediate drains
  - Optional drain-path requantization (`requant_en`)
  - 32-bit counters (`total_cycles`, `compute_cycles`, `mem_rd_cycles`, `mem_wr_cycles`, `mem_stall_cycles`)
- [rtl/top.v](../rtl/top.v): Top-level integration of `controller`, `buffers`, `requant`, and `array`.
- [tb/test_top.py](../tb/test_top.py): Cocotb verification of read/write stalls, load/compute overlap, hardware K-accumulation (`K > MAX_K`), requantized drain, `16x16` narrow-bus (`BW=8`), and tiled `[M, K] x [K, N]` regressions.

### Week 4: Synthesis & Pipelined Requantization
- [rtl/requant.v](../rtl/requant.v) & [tb/test_requant.py](../tb/test_requant.py): 2-stage pipelined `INT32 x INT16 -> INT8` fixed-point scaler + clamp (`[-128, 127]`), integrated into `top.v`'s drain path and verified bit-exact against `requantize_int32_to_int8`.
- [synth/run_synth.py](../synth/run_synth.py): Yosys 0.52 synthesis flow running `synth_ice40 -abc9 -flatten` (LUT4, CARRY, DFF, `SB_RAM40_4K` BRAMs, and pre-route ABC9 critical-path delay/Fmax) and `abc -g cmos2; ltp -noff` (2-input CMOS gate counts and combinational logic depth).

---

## 4. Results Till Now

### Functional Verification & Linting
- **Linting:** `verilator --lint-only -Wall` passes with zero warnings for both `N_ARR=4` and `N_ARR=16, BW=8`, and `iverilog -g2012 -Wall` compiles cleanly.
- **Cocotb + Icarus Verilog 12.0 Regression (`pytest tb/ -v`):** **5/5 test targets passed** (`22.05s` total):
  - `tb/test_pe.py`: Edge cases (`-128`, `127`, `en` gating, `clear_acc`) and 500 randomized cycles bit-exact vs. `np.int32`.
  - `tb/test_array.py`: All `4x4` edge cases and randomized `4xK * Kx4` matmuls (`K` in `{1, 2, 4, 7, 16, 32}`) with mid-stream `en = 0` stalls bit-exact vs. `int8_matmul_ref`.
  - `tb/test_requant.py`: Saturation, half-up rounding, negative 16-bit multipliers, and 500 pipelined random vectors bit-exact vs. `requantize_int32_to_int8`.
  - `tb/test_top.py` (`top_4x4` and `top_16x16_bw8`): Verified load/compute overlap (`mem_rd_cycles + compute_cycles + mem_wr_cycles > total_cycles`), hardware K-accumulation across `K > MAX_K`, drain-path requantization, read/write stalls, `16x16` narrow-bus operation, and arbitrary tiled shapes.

### Yosys 0.52 Synthesis Results (`4x4` vs `8x8`)
Full logs are stored in `synth/reports/` and summarized in [synth/reports/summary.txt](../synth/reports/summary.txt):

#### iCE40 FPGA Resource & Pre-Route Logic Timing (`synth_ice40 -abc9`)
| Design | LUT4 | CARRY | DFF | BRAM4K | Logic Delay (ns) | Est. Logic Fmax (MHz) |
|---|---:|---:|---:|---:|---:|---:|
| `pe` | 401 | 26 | 48 | 0 | 7.72 | 129.5 |
| `requant` | 1,850 | 180 | 64 | 0 | 17.98 | 55.6 |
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

#### Area Separation (Array Compute vs. System Overhead)
- **4×4:** Array = `6,206 LUT4, 704 DFF` | Buffers + Controller + Requant = `3,692 LUT4, 1,284 DFF, 8 BRAM4K` | Total = `9,898 LUT4, 1,988 DFF, 8 BRAM4K`
- **8×8:** Array = `24,826 LUT4, 2,944 DFF` | Buffers + Controller + Requant = `6,047 LUT4, 3,214 DFF, 16 BRAM4K` | Total = `30,873 LUT4, 6,158 DFF, 16 BRAM4K`

**Key takeaways so far:**
- Synchronous-read ping-pong SRAMs in [buffers.v](../rtl/buffers.v) map cleanly to **`8` / `16` hardware `SB_RAM40_4K` BRAMs** instead of thousands of flip-flops.
- The systolic array core scales **4.0×** in LUTs/CMOS cells (`4x4 -> 8x8`) with **zero frequency degradation** (`119.8 MHz` pre-route logic Fmax on both).
- System Fmax (`55.4–55.6 MHz` pre-route iCE40 logic) is currently set by the LUT-synthesized 49-bit variable barrel shifter + rounder in `requant` Stage 2 (not the array or controller).
- *(Note: `Est. Logic Fmax` comes from Yosys ABC9 using iCE40 HX1K cell delays; post-routing Fmax requires `nextpnr-ice40` or OpenROAD with a PDK liberty.)*
