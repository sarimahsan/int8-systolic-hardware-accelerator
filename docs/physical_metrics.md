# Physical ASIC Measurements (`openlane/config_4x4.json`)

This document records and explains the physical implementation metrics observed from the OpenLane2 (`2.3.10`) SKY130 (`sky130_fd_sc_hd`) run `RUN_2026-11-18_17-33-35` for `top` (`N_ARR=4`, `MAX_K=256`, `BW_BYTES_PER_CYCLE=8`, target clock `10.0 ns` / `100 MHz`).

> **Note:** Timing, power, and floorplan metrics below are from completed stages (`13-openroad-floorplan` and `42-openroad-stamidpnr-3`, post-CTS & post-global-routing). Wirelength/via metrics are from `43-openroad-detailedrouting` (Optimization Iteration 2, while Detailed Routing is still running).

---

## 1. Die, Core & Cell Area (`13-openroad-floorplan`)

| Metric | Observed Value | What It Means |
|---|---|---|
| **Die Bounding Box** | `1868.66 µm × 1879.38 µm` (~`1.87 × 1.88 mm`) | Total outer silicon rectangle of the block, including the I/O margin ring. |
| **Die Area** | `3,511,920 µm²` (`3.51 mm²`) | Total silicon footprint (`width × height`). |
| **Core Bounding Box** | `(5.52, 10.88)` to `(1863.0, 1865.92)` µm | Inner placement region where standard cells and power rails live. |
| **Core Area** | `3,445,700 µm²` (`3.45 mm²`) | Area available inside the core for standard cells and routing tracks. |
| **Standard-Cell Area** | `1,897,911.50 µm²` (`1.90 mm²`) | Sum of the physical areas of all synthesized logic gates and flip-flops. |
| **Core Utilization** | `55.08%` (`FP_CORE_UTIL=55`) | Fraction of core area occupied by cells (`1.90 / 3.45`). The remaining ~`45%` is space for routing wires, clock buffers, filler, and decap cells. |
| **I/O Pins** | `621` (`design__io`) | Total signal ports on the `top` module boundary. |

---

## 2. Logic & Register Breakdown

| Metric | Observed Value | What It Means |
|---|---|---|
| **Synthesized Cells** | `137,888` | Total standard cells from Yosys synthesis (`567` inverters, `39,157` sequential cells, `98,164` multi-input combinational cells). |
| **Flip-Flops (`sram_dp` + logic)** | `39,157` sequential cells (`37,628` `dfxtp_2` + `1,517` `dfrtp_2` + `12` `dfstp_2`) | Because `MAX_K=256` expands behavioral `sram_dp` arrays into registers instead of hard SRAM macros, flip-flops account for ~44% of synthesized cell area. |
| **Post-Routing Components** | `241,499` components (`184,440` nets) | Total placed instances entering Detailed Routing (the `137,888` logic cells plus CTS clock buffers, resizer buffers, antenna diodes, tap cells, and decaps). |

---

## 3. Timing & Clock Tree (`42-openroad-stamidpnr-3`, `nom_tt_025C_1v80`)

| Metric | Observed Value | What It Means |
|---|---|---|
| **Target Clock Period** | `10.00 ns` (`100.00 MHz`) | Defined in `synth/constraints.sdc` (`create_clock -period 10.0`). |
| **Min Clock Period / Fmax** | `9.96 ns` / **`100.44 MHz`** | Fastest period reported by `report_clock_min_period` for internal paths. |
| **Reg-to-Reg Setup WNS** | **`+0.044 ns`** (`0` violations) | **Worst Negative Slack** between internal flip-flops. Positive means all internal register-to-register paths meet `100 MHz`. |
| **Overall Setup WNS / TNS** | `-0.495 ns` / `-2.145 ns` (`8` violations) | Worst slack including I/O pin boundary delays (`35%` I/O delay budget in SDC). |
| **Hold WNS / Violations** | `+0.044 ns` (`0` violations) | Positive hold slack across all paths (no data races where a signal arrives too early). |
| **Clock Latency (min / max)** | `1.317 ns` / `1.638 ns` (rise) | Time for the clock edge to travel from the `clk` pin through the CTS buffer tree to the nearest and farthest flip-flops. |
| **Clock Skew** | `0.321 ns` (rise), `0.271 ns` (fall) | Difference between max and min clock arrival times across all `39k+` flip-flops. |
| **DRV Violations (Slew/Fanout/Cap)** | `0` / `0` / `0` | Design Rule Violations for electrical transitions — all clean. |

---

## 4. Estimated Power (`42-openroad-stamidpnr-3`, `nom_tt_025C_1v80`)

| Group | Internal | Switching | Leakage | Total | Share |
|---|---:|---:|---:|---:|---:|
| **Combinational** | `95.7 mW` | `121.3 mW` | `0.88 µW` | `217.0 mW` | `43.3%` |
| **Sequential (FFs)** | `164.3 mW` | `8.4 mW` | `0.32 µW` | `172.7 mW` | `34.5%` |
| **Clock Tree** | `54.8 mW` | `56.2 mW` | `0.05 µW` | `111.1 mW` | `22.2%` |
| **Total** | `314.9 mW` | `186.0 mW` | `1.25 µW` | **`500.8 mW`** | `100.0%` |

- **Internal Power (`62.9%`)**: Energy burned inside cells during switching (short-circuit current + internal node capacitance).
- **Switching Power (`37.1%`)**: Energy burned charging/discharging external routing wires (`C * V^2 * f`).
- **Leakage Power (`~0.0%`, `1.25 µW`)**: Static power burned when transistors are idle.

---

## 5. Metal Routing & Vias (`43-openroad-detailedrouting`, Iter 2)

| Layer / Metric | Observed Value | What It Means |
|---|---|---|
| **Total Wire Length** | **`7,345,857 µm` (`7.35 meters`)** | Total length of copper interconnect routed across the `1.87 × 1.88 mm` die. |
| `li1` (Local Interconnect) | `0 µm` (router) | Used inside standard cells themselves. |
| `met1` (Metal 1) | `2,998,442 µm` (`3.00 m`) | Lowest routing layer (pin access + short local nets; primary congestion bottleneck). |
| `met2` (Metal 2) | `2,979,155 µm` (`2.98 m`) | Second routing layer (orthogonal to `met1`). |
| `met3` (Metal 3) | `806,210 µm` (`0.81 m`) | Medium-distance buses and clock/control routes. |
| `met4` (Metal 4) | `538,985 µm` (`0.54 m`) | Longer cross-chip routes and power grid straps. |
| `met5` (Metal 5) | `23,062 µm` (`0.02 m`) | Top-level power straps and sparse long-haul routes. |
| **Total Vias** | **`1,403,997`** | Vertical metal plugs connecting layers (`li1→met1`: `629,387`; `met1→met2`: `722,077`; `met2→met3`: `38,275`; `met3→met4`: `13,928`; `met4→met5`: `330`). |

---

## 6. Final Post-Route Signoff (`Stages 54–78`)

| Check / Metric | Final Result | Notes |
|---|---|---|
| **Magic DRC** | **Passed** | `0` physical design-rule violations. |
| **Netgen LVS** | **Passed** | `Circuits match uniquely` (`188,553` devices, `187,721` nets). |
| **Post-Route Fmax (`nom_tt_025C_1v80`, typical)** | **`85.81 MHz`** (`11.65 ns` min period) | `-1.654 ns` setup WNS, `-0.411 ns` hold WNS (`[hold in-reg]` I/O-boundary paths). |
| **Post-Route Fmax (`nom_ss_100C_1v60`, slow)** | **`45.38 MHz`** (`22.03 ns` min period) | `-12.034 ns` setup WNS, `-0.478 ns` hold WNS (`2.980–3.843 ns` clock latency, `0.863 ns` skew). |
| **Post-Route Fmax (`nom_ff_n40C_1v95`, fast)** | **`133.96 MHz`** (`7.47 ns` min period) | `0.000 ns` setup WNS (clean), `-0.279 ns` hold WNS (`1.272–1.607 ns` clock latency, `0.336 ns` skew). |
| **Clock Latency / Skew (Post-Route)** | `1.795–2.284 ns` / `0.489 ns` (rise) | `1.664–2.064 ns` / `0.400 ns` (fall). |
| **Antenna (`OpenROAD.CheckAntennas`)** | `352` pin / `258` net violations | Long wires requiring extra antenna diodes. |
| **GDSII Outputs** | `56-magic-streamout/top.gds` (`461 MB`)<br>`57-klayout-streamout/top.klayout.gds` (`203 MB`) | Visualized in `docs/diagrams/chip_4x4_sky130.jpg`. |

---

## 7. Why `MAX_K=256` Is Heavy (and How to Run Fast Smoke Tests)

In `openlane/config_4x4.json`, `MAX_K=256` turns the behavioral `sram_dp` memories into ~`37.6k` individual flip-flops, which expands the design to `241k` components and `7.35 m` of wire. For fast PnR/GDSII iterations without hard OpenRAM macros, set `"MAX_K=32"` in `openlane/config_4x4.json`.
