# INT8 Systolic-Array Accelerator for LLM Decode

A 4 to 6 week project (about 4 hours a week) to design, verify, and synthesize a small INT8 matmul accelerator, then compare it against my own Vulkan/CUDA kernels on the same layer shape.

**One-line pitch:** I understood why LLM decode is memory-bound, designed hardware for it, and measured the tradeoffs against my own GPU software.

---

## Goals

1. A working, verified 4x4 INT8 systolic array (RTL).
2. A bit-exact match against a PyTorch reference.
3. Synthesis results: area, max frequency, estimated power (open-source flow).
4. A hardware vs. software comparison (cycles, memory traffic, roofline) against the Vulkan/CUDA kernels.
5. A clean public repo with a short write-up (README or blog post).

## Non-goals

- No full chip, no physical design sign-off, no analog.
- No full LLM running on it. One decode-shaped matmul is enough.
- No FPGA board required (optional stretch).

---

## Tools

| Purpose | Tool |
|---|---|
| RTL | Verilog/SystemVerilog (Chisel optional) |
| Simulation | Verilator or Icarus Verilog, GTKWave for waveforms |
| Verification | cocotb + PyTorch/NumPy reference |
| Synthesis | Yosys (area, timing estimate) |
| Place and route (stretch) | OpenROAD / OpenLane |
| Analysis | Python, matplotlib (roofline plots) |

---

## Design decisions to make in Week 1

- **Dataflow:** output-stationary vs. weight-stationary. Pick one and justify it in the write-up. (Weight-stationary is the classic TPU style; output-stationary is simpler to start with.)
- **Datatypes:** INT8 inputs/weights, INT32 accumulators, optional requantize step back to INT8.
- **Array size:** 4x4 first, parameterized so it can scale to 8x8 / 16x16.
- **Target workload:** one decode-shaped matmul, e.g. a matrix-vector product with the hidden size of Qwen2.5-0.5B (reuse the shapes from the Vulkan decode engine).
- **Memory model:** a simple SRAM/buffer interface with a fixed bandwidth, so the memory-bound behavior can actually be studied.

---

## Plan

### Week 1: Foundations and spec
- [ ] Refresh digital logic: FSMs, registers, pipelining, MAC unit.
- [ ] Read about systolic arrays (the original TPU paper is the standard reference).
- [x] Set up the toolchain: Verilator/Icarus, cocotb, GTKWave, Yosys.
- [x] Write a 1-page spec: dataflow, datatypes, interfaces, target matmul shape.
- [x] Build a bit-exact INT8 matmul reference in NumPy/PyTorch.

### Week 2: The processing element and the array
- [x] Write the PE: INT8 multiply, INT32 accumulate, pass-through registers.
- [x] Unit-test the PE with cocotb (random vectors, edge cases: -128, 127, overflow of accumulators).
- [x] Wire a 4x4 array with correct input skewing.
- [x] Verify a single 4x4 matmul against the reference. Inspect waveforms and confirm the data wavefront moves as expected.

### Week 3: Controller, buffers, and tiling
- [x] Add a controller (FSM) that loads tiles, starts compute, and drains results (with double-buffered load/compute overlap and hardware K-accumulation).
- [x] Add input/weight buffers (synchronous-read ping-pong SRAMs) and an output buffer.
- [x] Support larger matmuls by tiling over the 4x4 array (and narrow-bus `BW < N_ARR` for 16x16).
- [x] Randomized regression tests against the reference (many shapes, many seeds).
- [x] Record cycle counts per tile and for the full matmul.

### Week 4: Synthesis and quantization details
- [x] Synthesize with Yosys: record cell count / area and pre-route ABC9 logic Fmax (`synth_ice40 -abc9` + `cmos2`).
- [x] Parameterize array size and compare 4x4 vs 8x8 (area vs. throughput, array vs. overhead separated).
- [x] Add a requantization step (scale + clamp to INT8, integrated in drain path) and verify it.
- [ ] Optional: OpenROAD/OpenLane (or nextpnr) run for post-P&R area/timing.

### Week 5: Hardware vs. software comparison
- [x] Take the same layer shape from the Vulkan decode engine and the CUDA kernels.
- [x] Measure on the software side: latency, achieved bandwidth, achieved GFLOP/s or GOP/s.
- [x] On the hardware side: cycles from simulation, bytes moved, and arithmetic intensity.
- [x] Build a roofline-style plot showing where each design sits (compute-bound vs. memory-bound).
- [x] Answer: at decode batch size 1, does the array stay idle waiting on memory? How does that change with batch size or weight reuse?

### Week 6: Write-up and polish
- [ ] Clean the repo: README, architecture diagram, how to run tests and synthesis.
- [ ] Write the results section: correctness, area/timing, comparison plots, lessons learned.
- [ ] Record a short waveform walkthrough or diagram of the dataflow.
- [ ] Publish (GitHub, and a Medium post if it reads well).

---

## Suggested repo layout

```
int8-systolic/
  rtl/            # pe.v, array.v, controller.v, buffers.v, top.v
  tb/             # cocotb tests and testbenches
  ref/            # NumPy/PyTorch reference and test-vector generators
  synth/          # Yosys scripts and reports
  analysis/       # roofline plots, comparison notebooks
  docs/           # spec, architecture diagram, write-up
  README.md
```

---

## Success criteria

- **Minimum:** 4x4 array passes randomized tests bit-exact, with a synthesis report.
- **Good:** parameterized array, tiling, requantization, and a hardware vs. software comparison with a roofline plot.
- **Great:** the above plus an OpenROAD run, a precision study (INT8 vs INT4 MAC area/accuracy), and a written report.

---

## Risks and how to handle them

| Risk | Mitigation |
|---|---|
| Skewing/timing bugs in the array | Debug with waveforms on a 2x2 array first |
| Scope creep | Freeze the spec in Week 1; extras go in a "stretch" list |
| Unfair comparison (simulated cycles vs. real GPU time) | State clearly that RTL numbers are cycle counts at an assumed clock and memory bandwidth, and compare efficiency (utilization, bytes per op), not raw speed |
| Time conflicts with papers and applications | Cap at about 4 hours a week; pause if deadlines compete |

---

## Extensions

1. **Precision vs. silicon study:** compare INT8, INT4, and FP16 MACs on area, delay, and accuracy impact on a small model. Natural short-paper material.
2. **Dequant path:** add a QLoRA-style dequantization unit in front of the array.
3. **RISC-V custom instruction:** drive the accelerator from a small RISC-V core.
4. **Tiny Tapeout:** fit a trimmed version into a shuttle (check deadlines and costs first).
5. **FPGA:** run on a cheap board for a real demo.

---

## Optional warm-up (this week)

Get the downloaded Z80 core simulating, run a count-to-10 loop, and read the waveforms. It builds the habit of reading RTL and waveforms that this project needs.