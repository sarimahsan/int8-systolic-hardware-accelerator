# Post-RTL Roadmap (After `v1.0-rtl` Signoff)

Once `rtl/` is hardened, stress-tested across Icarus + Verilator, and tagged `v1.0-rtl`, these are the hardware, physical-design, and research extensions to build on top of it.

---

## 1. Physical Silicon Design: OpenLane / OpenROAD → GDSII
- **Target PDK:** SkyWater **Sky130 (130nm)** or IHP **SG13G2** via OpenLane 2 / OpenROAD.
- **Goal:** Run RTL-to-GDSII on `top_4x4` (with `sram_dp` blackboxed to OpenRAM / Sky130 SRAM macros) to obtain:
  - Real post-route silicon area ($\text{mm}^2$) and utilization
  - Real Clock Tree Synthesis (CTS) + post-routing Fmax ($\text{MHz}$)
  - Dynamic + leakage power ($\text{mW}$) and `GOP/s/Watt` comparison against Intel Xe-LP (`15–28 W` TDP)
  - Physical 2D/3D chip layout visualization in **KLayout**
- **Stretch:** Trim a `4×4` core to fit a **Tiny Tapeout** shuttle for real silicon fabrication.

---

## 2. Native GGUF `Q4_0` Group-32 Hardware Dequantizer
- **Current state:** `w_int4_mode` unpacks raw signed 4-bit weights (`[-8, 7]`).
- **Next step:** Add a `dequant_q4_group32.v` unit in front of `B` SRAMs that natively consumes **GGUF `block_q4_0`** (`18` bytes = `FP16` scale + `16` packed `INT4` bytes per `32` weights) — matching `D:\vulkan-llm-decode\shaders\bench\gemv_q4_0.comp` 1:1 so the exact same `.gguf` weights run on both GPU software and custom RTL.

---

## 3. Precision & Sparsity Architecture Studies
- **BitNet / Ternary `{-1, 0, +1}` PE Mode:** Replace/bypass the `8×8` multiplier in `pe.v` with an add/subtract/zero mux for 2-bit ternary weights — shrinking PE area ~5–10× and cutting weight memory traffic `4×` vs. `INT8`.
- **2:4 Structured Sparsity:** Store 2 non-zero weights per 4 + 2-bit indices (`50%` weight compression) with a `4:2` activation selector mux for **2× effective decode bandwidth** at `M = 1`.
- **Precision Comparison:** Benchmark `INT8` vs. `INT4` vs. `Ternary` on silicon area, Fmax, and Qwen2.5-0.5B perplexity.

---

## 4. On-Chip Vector Post-Processing Unit (TPU-Style VPU)
- Add hardware **RMSNorm**, **SwiGLU** (`silu` LUT/piecewise-linear), and **Residual Add** blocks alongside `requant.v`.
- **Goal:** Keep intermediate activations on-chip across an entire Qwen2.5-0.5B transformer block (`QKV → Attention → O-Proj → RMSNorm → Gate/Up/SwiGLU → Down`) without round-tripping to external DRAM.

---

## 5. SoC & Bus Integration (AXI4 + RISC-V)
- Wrap `top.v` with an **AXI4-Lite** CSR register bank (command queue, status, performance counters) and an **AXI4** burst DMA master.
- Attach as a co-processor to a small RISC-V CPU (**PicoRV32** or **VexRiscv**) so compiled C firmware dispatches tiled matmuls to the accelerator.

---

## 6. Live FPGA Hardware Demo
- Synthesize and place-and-route (`nextpnr-ecp5` / Vivado) onto a physical FPGA board (e.g., Lattice ECP5 / Xilinx Artix-7).
- Stream real Qwen2.5-0.5B weights over UART/SPI/PCIe and benchmark real wall-clock hardware inference end-to-end against `vulkan-llm-decode`.
