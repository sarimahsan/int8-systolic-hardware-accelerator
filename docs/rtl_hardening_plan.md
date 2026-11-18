# RTL Hardening, Optimization & Signoff Plan (v2: Pre-GDSII → Next-Level)

Original items #1–#10 are kept (numbering unchanged) and corrected where the review found conflicts. New items are #11–#40. Priorities: **P0** = blocks tapeout/correctness, **P1** = big win, **P2** = differentiator / stretch.

---

## Tier 0: Review Findings on the Current Design (read first)

### A. The design is load-bound, not compute-bound (biggest finding)
Per-tile numbers with `K = MAX_K = 256`, `BW = 8 B/cyc`, no reuse:

| Config | Compute (`K+2(N-1)`) | A load (`N*K/BW`) | B load (`N*K/BW`) | Load total | Bound |
|---|---:|---:|---:|---:|---|
| `4×4` | 262 | 128 | 128 | 256 | balanced (~98% util possible) |
| `8×8` | 270 | 256 | 256 | 512 | **load-bound: array idle ~47%** |
| `16×16` | 286 | 512 | 512 | 1024 | **load-bound: array idle ~72%** |

Consequences: the 3rd-engine drain split (#1) alone will not raise `8×8` throughput. You need **operand reuse** (#11), **wider/INT4 B** (already present), and an **A-stationary or B-stationary loop order** (#12). Add a built-in roofline/utilization model to the repo (#33) so every RTL change is judged against it.

### B. Tier 1 #1 and #2 conflict as written
- #2 proposes shifting `c_out` down the PE columns. That **freezes the array during drain**, which defeats #1 (overlapping the next tile with drain).
- **Resolution:** capture once into a **ping-pong `c_mem` (2 × N² × INT32)** or a row-shift capture register, then let the Drain engine read it N words/cycle. The PEs are released after the 1-cycle `C_CAPTURE`. Cost: 2× `c_mem` (use SRAM macro/BRAM above 8×8, not flops).

### C. Correctness risks to guard (add to Tier 3)
| # | Risk | Fix |
|---|---|---|
| R1 | `requant_shift == 0` makes `1 << (shift-1)` undefined/wrong | Rounding constant = `shift==0 ? 0 : 1<<(shift-1)` |
| R2 | Half-up rounding is not what TFLite/gemmlowp/PyTorch do (ties away from zero / half-even for negatives) | Pick one mode, implement `rnd_mode` (#16), and make the golden model bit-exact |
| R3 | `skip_load_a/b` + `k_len` change between tiles reuses stale/short data | Latch `k_len` per bank; assert `k_len <= loaded_k[bank]` when skipping (error flag) |
| R4 | `acc_mode=1` after a tile with `drain_en=1` re-primes from stale PE state if next tile starts before capture finishes | Assertion + controller interlock (`capture_done` before `C_PRIME`) |
| R5 | 32-bit accumulator is oversized | Max `|sum| = K·2^14`; `K=256` needs only **24 bits**. Make `ACC_W` a parameter (`16 + $clog2(MAX_K) + 1`, default 32 only for K-split chaining). 32→24 saves 8 DFFs and 8 adder bits per PE (~17% of PE flops) |
| R6 | `mem_rd_idx` is 16-bit but `MAX_K` and `N_ARR` scaling can exceed this on large GEMMs | Width derived from parameters; assert no wrap |
| R7 | Counters (`32-bit`) wrap silently | Saturating counters or sticky overflow flag |
| R8 | Datapath registers have reset | Remove reset from datapath (keep on control/valid bits): smaller, faster, lower power; reset-recovery tests prove no X-propagation matters |

---

## Tier 1: Architectural & Microarchitectural Improvements (High Impact)

### 1. Decouple Requant + Drain into a 3rd Pipeline Engine (P1)
- **Problem:** `C_COMPUTE -> C_CAPTURE -> C_REQUANT -> C_DRAIN` is sequential in one FSM. The array idles for `N²+4` requant cycles (`20` / `68` / `260` on `4×4` / `8×8` / `16×16`) plus drain.
- **Fix:** Third **Drain FSM** (`Loader || Compute || Drain`). **Requires ping-pong `c_mem`** (see Tier 0-B) and a 2-entry `c_full[1:0]` occupancy queue mirroring `bank_full`. Compute stalls only if both C banks are full.
- **Exit gate:** array utilization within 2% of the roofline model for `K ≥ 64` when loads are hidden.

### 2. Replace the `N²:1` `c_mem` Mux & `N²·32` Bus with Row Readout (P1)
- Capture all `N²` accumulators in 1 cycle into the ping-pong C buffer, then read **row-by-row (`N:1` mux)** or via a **shift chain inside the C buffer** (not through the PEs; see Tier 0-B). Cuts the global read mux by `N×`.
- For `N ≥ 16`, replace flop-based `c_mem` with a 2-bank SRAM, one row (`N × INT32`) per word.

### 3. Split the `32×16` Multiplier in Requant Stage 1 (P1)
- Two `16×16` multiplies (`lo`, `hi`) summed `(hi<<16)+lo` in Stage 2; maps to `SB_MAC16` / ASIC DSP-style macros. Target `top` Fmax `82.4 → ~115–120 MHz`.
- **Add:** parameter `REQ_LANES` (1, `N`, or `BW/4`) so throughput scales: 1 lane = `N²` cycles, `N` lanes = `N` cycles. See #17 for the full post-processing unit.

### 4. Unpadded `M < N_ARR` Activation Loading (`m_rows`) (P1)
- Add `m_rows (1..N_ARR)`; load only rows `< m_rows`, gate the rest to zero. Cuts `M=1` activation loads `4×/8×/16×`.
- **Add:** equivalent `n_cols` for ragged right-edge tiles; gate the unused columns' clock/enable (also saves power).

---

## Tier 2: Synthesis, Physical-Design & ASIC Readiness (GDSII Blockers)

### 5. Explicit Dual-Port SRAM Wrapper `rtl/sram_dp.v` (P0)
- Factor all A/B/C memories into `sram_dp.v` with a clean 1W1R sync interface. Sim/FPGA = behavioral; ASIC = Sky130/OpenRAM macro swap in one file.
- **Add:** a `sram_sp`/`sram_2p` variants list, byte-write-enable ports, and a **macro-availability table** (sizes OpenRAM can generate) so `MAX_K`, `SLICES_PER_BEAT`, and bank count are chosen to *fit real macros*, not arbitrary depths.
- **Add:** parameter `SRAM_LATENCY` (1 or 2) so macros with registered outputs work without re-timing the whole skew logic.

### 6. Register All External Memory Output Paths (P0)
- Register `mem_wr_data`, `mem_wr_valid`, `mem_rd_req`, `mem_rd_idx`, `mem_rd_sel`; register inputs `mem_rd_valid/data`, `mem_wr_ready` through a **skid buffer** (full throughput with registered ready).
- Write a `constraints.sdc` with input/output delays (`set_input_delay` / `set_output_delay`) at ~30–40% of the clock period.

### 7. Pure Verilog-2001 Portability (P0)
- Remove `/`, `%`, `16'(...)` casts; use `$clog2` shifts and masks. Add **`verilator --lint-only -Wall`**, **`iverilog -g2001`**, and **`yosys -p "read_verilog; synth -top top"`** as CI gates (zero warnings).

### 11. Hierarchical, Macro-Friendly Floorplan (P1) — NEW
- Harden **`pe` (or a `4×4` PE cluster) as a macro**, replicate it; abutment-friendly pins (A/B flow left→right and top→bottom, matching the dataflow). Gives predictable timing/congestion on `16×16+` and lets OpenROAD route a regular mesh.
- Provide an `openlane/config.json` per size (`4×4`, `8×8`, `16×16`) with utilization targets, macro placement for SRAM, and PDN straps.

### 12. Clock & Power Architecture (P1) — NEW
- **Clock gating (ICG cell wrapper `clk_gate.v`)** per PE row/column and per SRAM bank; gate on `en`, `m_rows/n_cols`, and idle states.
- **Operand isolation / zero-gating in the PE:** if `a_in==0 || b_in==0`, freeze the multiplier inputs (saves toggle power on sparse/padded data, which is common after ReLU).
- Reset: **async-assert / sync-deassert** reset synchronizer (`rst_sync.v`); no async reset on datapath (R8).
- Document power domains for later UPF (array / SRAM / controller).

### 13. Design-for-Test (DFT) (P0 for real tapeout) — NEW
- **Scan insertion** (OpenLane/Fault or commercial) with scan-enable and test-mode ports; ensure ICG cells have test-enable override.
- **MBIST** wrapper for A/B/C SRAMs (March C- FSM + status/fail address register).
- **JTAG/TAP** or simple scan-port debug interface, plus a **PE self-test mode** (known A/B ramp → checksum compare).
- Boundary/IO isolation for macro tests.

### 14. SDC, Multi-Corner & Signoff Flow (P0) — NEW
- Write full SDC (clock uncertainty, generated/gated clocks, false/multicycle paths for config registers, I/O budgets).
- Signoff checklist: STA at SS/TT/FF corners (setup + hold), DRC/LVS clean, antenna, IR-drop / EM on PDN, formal **equivalence (RTL vs netlist)** with Yosys `equiv` or Conformal-like, power report from SAIF/VCD of a real GEMM.

---

## Tier 3: Hardware Safety, Assertions & Signoff Verification

### 8. Runtime Command Guards (P0)
- Clamp `1 <= k_len <= MAX_K`, `1 <= m_rows,n_cols <= N_ARR`, `requant_shift <= 47`.
- Sticky **`err_cfg`** plus an **error status register** (bitfield: `ERR_K_ZERO`, `ERR_K_OVER`, `ERR_SKIP_STALE` (R3), `ERR_BANK_OVF`, `ERR_PARITY`, `ERR_TIMEOUT`) with write-1-to-clear.
- **Watchdog timer:** if no handshake progress for `WD_CYCLES`, raise `err_timeout` and return FSMs to idle (prevents deadlock on a dead memory).

### 9. Inline Assertions (Bank-Collision & Protocol Invariants) (P0)
- Loader/Compute never access the same bank on the same cycle; `bank_full` never over/underflows; `c_capture_en` never overlaps C-bank drain (updated for ping-pong C: capture target bank ≠ draining bank).
- Handshake rules: `mem_*_valid` must hold until `ready`; data stable while `valid && !ready`; `done` is exactly 1 cycle; `busy` covers `[start, done]`.
- Keep assertions in `` `ifdef FORMAL / `ifdef ASSERT_ON `` blocks (synthesis-ignored). Run **SymbiYosys** BMC on the controller (depth ≥ 40) and k-induction on the queue logic.

### 10. Dual-Simulator Stress & Reset-Recovery Testbench (P0)
- cocotb under **Icarus (4-state)** and **Verilator (2-state)**; random backpressure on both ports, 50+ queued tiles, boundaries (`k_len=1,2,MAX_K`, `shift=0..47`, `mul=±32768/32767`), mid-transaction reset.
- **Add:** X-propagation check (Icarus: no X on outputs after reset deassert), seed logging so every failure is reproducible, and a **bit-exact numpy golden model** (see #34).

### 15. Memory Protection (P1) — NEW
- Parity (1 bit/byte) or SECDED ECC on A/B/C SRAMs (parameter `ECC_EN`). On error: set `ERR_PARITY`, optionally poison the tile result, keep running.
- Soft-error injection port (sim only) to prove detection.

---

## Tier 4: Numerics & Post-Processing (a real "neural" datapath) — NEW

### 16. Complete Requantization (P1)
- Bit-exact modes via `rnd_mode`: half-up, half-away-from-zero, half-even; match **TFLite / gemmlowp / PyTorch fbgemm** reference exactly (R2).
- **Output zero-point** (`out_zp`) add before clamp; **configurable clamp range** (`clamp_lo/hi`, enables fused ReLU/ReLU6 for free).
- **Saturation counters** (`sat_hi_cnt`, `sat_lo_cnt`) for calibration/debug.

### 17. Per-Channel Requant + Bias + Fused Epilogue Unit (P1)
- **Per-output-channel** `mul[c]`, `shift[c]` (small `N`-entry register file/SRAM) — required for modern INT8 CNN/transformer weights.
- **Bias add** (`INT32 bias[c]`) before requant, preloaded or streamed.
- **Residual add** (INT8 skip tensor read during drain) and **activation LUT** (256-entry INT8→INT8 for GELU/SiLU/sigmoid, loaded over the memory port).
- Epilogue order (documented and tested): `acc → +bias → ×mul → round → >>shift → +out_zp → [+residual] → LUT/clamp → INT8`.

### 18. Asymmetric Quantization / Zero-Point Support (P1)
- Hardware **row-sum (`ΣA`) and column-sum (`ΣB`) accumulators** computed as data streams into SRAM, so `(A−zp_a)(B−zp_b)` corrections are applied in the epilogue with no extra pass.

### 19. Precision Modes (P1/P2)
- **INT4 activations** (`a_int4_mode`) in addition to INT4 weights (W4A4 / W4A8), **INT16×INT8** via 2-pass, **ternary/binary** (BitNet-style) mode using add/sub only.
- **FP8 (E4M3/E5M2)** and **BF16** PE variant behind a parameter for LLM inference (P2).
- Accumulator-width parameter `ACC_W` (R5) tied to the mode so area scales down in INT4/INT8-only builds.

### 20. Structured Sparsity (P2)
- **2:4 weight sparsity:** store 2 values + 2-bit index per 4 weights; a mux in front of the A row selects the matching activations → effective 2× throughput on pruned models. Needs a compressed B format in `L_LOAD_B`.

---

## Tier 5: Performance Architecture (close the roofline gap) — NEW

### 21. Hardware GEMM Sequencer (Tile Loop Nest Generator) (P0 for usability)
- Host issues **one** command: `{M, N, K, addrA, addrB, addrC, strides, flags}`. A hardware loop nest generates all tile commands, ragged-edge `m_rows/n_cols`, K-splits (`acc_mode` chaining), and `drain_en` on the last K-slice automatically.
- Command **FIFO (depth ≥ 8)** with descriptor chaining → zero-gap back-to-back GEMMs.

### 22. Operand Reuse & Loop-Order Control (P0 for 8×8+)
- `skip_load_a/b` already exist; promote them into a **blocking policy** in the sequencer:
  - **A-stationary:** keep one `A` strip, sweep many `B` tiles (good when `N_total ≫ N_ARR`).
  - **B-stationary:** keep `B`, sweep `A` (good for weight-heavy/decode).
- Report `reuse_factor` in performance counters. Target: hide all loads behind compute for `8×8` at `BW = 8`.

### 23. Deeper Buffering & Prefetch (P1)
- Generalize ping-pong (2 slots) to **`NBUF` slots (2–4)** for A/B, parameterized; absorbs bursty external memory latency.
- **Prefetch engine** that starts the next tile's loads as soon as a bank frees, with outstanding-request support (multiple in-flight `mem_rd_idx`).

### 24. Pipelined PE & Higher-Fmax Array (P1)
- 2-stage PE (multiply | accumulate) or **carry-save accumulator** (resolve carry only at capture) → PE depth `70 → ~35` gate levels, array Fmax toward `200+ MHz` on ASIC. The skew formula becomes `t = k + r + c + L_pe`; update `buffers.v` skew and controller `compute_total`.
- Use **radix-4 Booth** multiplier in ASIC builds (Yosys `booth` pass) to shrink the `2,489`-gate PE.

### 25. Optional Dataflow Modes (P2)
- Add **weight-stationary** mode (pre-load B in PEs, stream A) selected per command — better for `M ≫ N` workloads and for decode with INT4 weights resident.
- **Row-broadcast mode** for `M=1` GEMV: broadcast the single activation vector to all rows instead of skewing (removes `2(N−1)` fill/drain overhead).

### 26. Scaling Out (P2)
- **Multi-core / tiled-array wrapper:** `CORES × N_ARR²` with a shared command distributor and shared external port arbiter.
- Parameterize to `16×16` and `32×32`; add a **resource/Fmax scaling table** (extends Section 4 of the architecture doc).

### 27. Convolution & Transformer Primitives (P2)
- **Implicit im2col** address generator (stride, pad, dilation, `C_in` blocking) feeding `L_LOAD_A`: convolutions without a software im2col pass.
- **Attention helpers:** transposed-B load (`Kᵀ` without a copy), INT8 softmax approximation unit (max-subtract + LUT-exp + reciprocal), LayerNorm/RMSNorm integer helper.

---

## Tier 6: SoC Integration & Software Interface — NEW

### 28. Standard Bus Interfaces (P0 for integration)
- Replace the custom `mem_rd_*/mem_wr_*` with **AXI4 (burst) master** or **AXI4-Stream** data ports; keep the current handshake as an internal adapter.
- **AXI4-Lite / APB CSR block** for config (`k_len`, `acc_mode`, requant params, `m_rows`, sequencer descriptors, status, interrupt mask).
- **Interrupts:** `irq_done`, `irq_err`; optional per-tile done queue.

### 29. DMA & Clock-Domain Crossing (P1)
- Built-in read/write DMA with descriptor rings (removes the host-driven `mem_rd_idx` beat protocol).
- Async FIFOs / handshake synchronizers (`cdc_*.v`) if the bus and the core run on separate clocks; CDC lint (`verilator`/`SpyGlass-style`) in CI.

### 30. Software Stack (P1)
- **C driver + register header** auto-generated from a single YAML/SystemRDL source (RTL CSRs, docs, and header stay in sync).
- **Python/numpy reference + `compile_gemm()`** that tiles a real PyTorch/ONNX INT8 layer into descriptors; end-to-end demo: **MNIST/MobileNet-tiny layer bit-exact vs PyTorch quantized output**.

### 31. Observability & Debug (P1)
- Extend counters: `stall_load_cycles`, `stall_drain_cycles`, `array_idle_cycles`, `util_pct`, `tiles_done`, `err_flags`; saturating 32-bit with a snapshot/clear command.
- **Trace/ILA-lite:** small circular buffer of FSM state + stall reasons; debug read via CSR.

---

## Tier 7: Verification Infrastructure — NEW

### 32. Verification Plan & Coverage (P0)
- Written plan listing every feature ↔ test ↔ coverage point. Functional coverage: `k_len` bins, `skip_*` combos, `acc_mode × drain_en × requant_en`, backpressure patterns, queue depth, INT4/INT8 modes, error injection.
- Code coverage (Verilator `--coverage`) with a ≥ 95% line / ≥ 90% toggle gate in CI.

### 33. Performance Model & Roofline Regression (P1)
- Python cycle model (`tools/perf_model.py`) reproducing the Tier 0-A table; CI test fails if RTL `total_cycles` deviates > 2% from the model for canonical GEMMs (`1×K`, `N×N×256`, `128×128×128`, ragged sizes).

### 34. Golden Model & Directed Corner Suite (P0)
- Bit-exact numpy/C model of the *entire* pipeline (PE → accumulate → bias → requant → LUT → clamp). Directed corners: all `−128`, all `+127`, alternating signs, max accumulator at `K=MAX_K` (checks R5), `shift=0/47`, `mul=±32768`, rounding ties for positive/negative values.
- **Randomized tile-sequence fuzzing** (millions of cycles nightly) + **formal equivalence** of `requant.v` against a reference model (SymbiYosys or a SAT-based miter).

### 35. CI/CD (P0)
- GitHub Actions: lint → unit sims (Icarus + Verilator) → formal → synth (Yosys: LUT/Fmax regression table, fail on > 3% area or Fmax regression) → OpenLane smoke run on `4×4`.
- Auto-publish the Section 4 resource table from CI so docs never go stale.

### 36. FPGA Prototype & Hardware-in-the-Loop (P1)
- Target an iCE40/ECP5/Artix board (or Zynq with PS-side driver); run the same cocotb vectors via a UART/AXI bridge; measure real `total_cycles`, power, Fmax post-route (current numbers are *pre-route*).

---

## Tier 8: Documentation, Release & Process — NEW

### 37. Documentation Set
- `README.md` (quickstart, build/sim/synth commands, block diagram), `ARCHITECTURE.md` (current doc, kept in sync via CI), `CSR_MAP.md` (generated), `VERIFICATION.md`, `PERF.md` (roofline + measured), `INTEGRATION.md` (bus/clock/reset/DFT guide), `CHANGELOG.md`.
- Add timing diagrams (WaveDrom) for the memory handshake, the skew wavefront, and the drain protocol.

### 38. Licensing, Provenance & Reproducibility
- Pick a license (Apache-2.0 recommended for open silicon), add SPDX headers, pin tool versions (Yosys 0.52, Verilator, OpenLane, PDK commit) in a `Dockerfile`/`flake.nix` so any result is reproducible.

### 39. Tapeout Readiness Review Checklist
- All P0 items closed; zero lint/CDC/formal failures; coverage gates met; STA clean all corners; DRC/LVS clean; DFT coverage ≥ 95% stuck-at; power/IR within budget; golden-model sign-off report; frozen tag `v1.0-rtl`, then `v1.0-gds`.

### 40. Stretch / Research Directions (P2)
- Dynamic per-tensor activation quantization (hardware absmax → scale), KV-cache-aware decode path with `M=1` GEMV mode (#4 + #25), on-chip weight decompression (INT4 group-quant with per-group scales), approximate/low-power multiplier option, PE-array fault tolerance (spare row/column + remap).

---

## Updated Execution Order

| Phase | Items | Goal / Exit gate |
|---|---|---|
| **0. Review fixes** (days) | Tier 0 R1–R8, #8 | No known correctness holes; guards + sticky errors |
| **1. Portability & verification base** (wk 1–2) | #7, #5, #6, #9, #10, #32, #34, #35 | Lint-clean, dual-simulator, formal on controller, golden model bit-exact, CI green |
| **2. Close the roofline** (wk 3–4) | #21, #22, #4, #1 (+ping-pong C), #2, #3, #33 | `8×8` hides loads; util within 2% of model; top Fmax ≥ 115 MHz |
| **3. Numerics** (wk 5) | #16, #17, #18, #19 | Per-channel requant + bias + ReLU fused; bit-exact vs PyTorch layer |
| **4. SoC & software** (wk 6–7) | #28, #29, #30, #31 | AXI + CSR + driver; FPGA HIL demo (#36) |
| **5. ASIC signoff** (wk 8–10) | #11, #12, #13, #14, #15, #24, #39 | OpenLane `4×4`/`8×8` clean at all corners, scan + MBIST |
| **6. Freeze** | #37, #38, `v1.0-rtl` tag | Docs complete; reproducible build |
| **7. Next-level (post-v1)** | #20, #25, #26, #27, #40 | Sparsity, WS mode, multi-core, conv/attention |

### Suggested Top-Level Target Architecture (v2)
```mermaid
flowchart LR
    HOST["Host / CPU"] -->|"AXI4-Lite CSR"| CSR["CSR + Cmd FIFO<br/>GEMM Descriptors"]
    CSR --> SEQ["GEMM Sequencer<br/>(M,N,K loop nest, reuse policy)"]
    MEM["External Memory"] <-->|"AXI4 burst"| DMA["DMA + Skid Buffers<br/>(INT4/INT8 unpack, m_rows/n_cols)"]
    DMA --> BUF["A / B NBUF-way SRAM<br/>(sram_dp macros, ECC)"]
    SEQ -.-> CTL["Loader || Compute || Drain FSMs"]
    BUF --> ARR["N×N PE Array<br/>(pipelined PE, clock/operand gated)"]
    ARR --> CB["Ping-Pong C Buffer<br/>(row readout)"]
    CB --> EPI["Epilogue: +bias, per-ch requant,<br/>round, zp, residual, LUT/clamp"]
    EPI --> DMA
    MBIST["DFT: scan + MBIST + JTAG"] -.-> BUF & ARR & CB
    CTL -.-> BUF & ARR & CB & EPI
    CTL --> IRQ["irq_done / irq_err / perf counters"]
```

---

## What Was Missing (Summary)
1. **Bandwidth/reuse analysis**: the design is load-bound at `8×8`+ (Tier 0-A), and nothing in the old plan fixed it.
2. **Conflict between #1 and #2**, resolved with ping-pong `C`.
3. **Correctness holes**: `shift=0`, rounding mode vs frameworks, stale `skip_load`, oversized accumulator.
4. **No GEMM-level sequencer, DMA, AXI/CSR, interrupts, or driver**: the block was not integrable.
5. **Incomplete numerics**: no per-channel scale, bias, zero-point, activation/residual fusion.
6. **No DFT/MBIST, SDC, multi-corner signoff, clock gating, hierarchical floorplan**: the true GDSII blockers.
7. **No golden model, coverage, formal, CI, FPGA post-route numbers**: verification infrastructure.
8. **No scaling story** beyond `N_ARR` (multi-core, sparsity, dataflow modes, conv/attention).