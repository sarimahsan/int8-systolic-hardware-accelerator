# CSR Register Map

*Auto-generated from [sw/regs.yaml](../sw/regs.yaml) by [tools/gen_csr.py](../tools/gen_csr.py).* 

| Offset | Name | Access | Reset | Description |
|---|---|---|---|---|
| `0x00` | `CTRL` | RW | `0x00000000` | Control register: [0]START (W1P), [1]LOOP_ORDER (0:A-stat,1:B-stat), [2]W_INT4, [3]REQUANT_EN, [5:4]RND_MODE, [6]PER_CH_EN, [7]LUT_EN, [8]ASYM_EN, [9]PERF_SNAP (W1P), [10]PERF_CLR (W1P) |
| `0x04` | `STATUS` | RO | `0x00000000` | Status register: [0]BUSY, [1]READY, [2]DONE_STICKY, [3]ERR_CFG |
| `0x08` | `IRQ_EN` | RW | `0x00000000` | Interrupt enable: [0]IRQ_DONE_EN, [1]IRQ_ERR_EN |
| `0x0C` | `IRQ_STATUS` | W1C | `0x00000000` | Interrupt status (W1C): [0]IRQ_DONE, [1]IRQ_ERR |
| `0x10` | `ERR_STATUS` | W1C | `0x00000000` | Error flags (W1C): [0]K_ZERO, [1]K_OVER, [2]SHIFT_OVER, [3]SKIP_STALE, [4]BANK_OVF, [5]PARITY, [6]TIMEOUT |
| `0x14` | `GEMM_M` | RW | `0x00000004` | GEMM M dimension (rows of A and C) |
| `0x18` | `GEMM_N` | RW | `0x00000004` | GEMM N dimension (cols of B and C) |
| `0x1C` | `GEMM_K` | RW | `0x00000004` | GEMM K dimension (shared inner dim) |
| `0x20` | `REQUANT_CFG` | RW | `0x00000001` | Requant config: [15:0]MUL (signed), [21:16]SHIFT (0..47), [29:22]OUT_ZP (signed) |
| `0x24` | `CLAMP_CFG` | RW | `0x00007F80` | Clamp & asym ZP: [7:0]CLAMP_LO (signed, default -128), [15:8]CLAMP_HI (signed, default 127), [23:16]ZP_A, [31:24]ZP_B |
| `0x28` | `ADDR_A_LO` | RW | `0x00000000` | DMA base address for A matrix (lower 32 bits) |
| `0x2C` | `ADDR_B_LO` | RW | `0x00000000` | DMA base address for B matrix (lower 32 bits) |
| `0x30` | `ADDR_C_LO` | RW | `0x00000000` | DMA base address for C output matrix (lower 32 bits) |
| `0x40` | `PERF_TOTAL_CYC` | RO | `0x00000000` | Total active cycles (snapshot or live) |
| `0x44` | `PERF_COMPUTE_CYC` | RO | `0x00000000` | Array compute cycles |
| `0x48` | `PERF_MEM_RD_CYC` | RO | `0x00000000` | Memory read active cycles |
| `0x4C` | `PERF_MEM_WR_CYC` | RO | `0x00000000` | Memory write active cycles |
| `0x50` | `PERF_STALL_CYC` | RO | `0x00000000` | Memory read+write stall cycles |
| `0x54` | `PERF_TILES_ISSUED` | RO | `0x00000000` | Total tile commands issued by GEMM sequencer |
| `0x58` | `PERF_LOADS_SKIPPED` | RO | `0x00000000` | Tile operand loads skipped via A/B reuse |
| `0x60` | `TRACE_CTRL` | RW | `0x00000000` | Trace buffer read index [3:0] (circular 16-entry FSM+stall trace) |
| `0x64` | `TRACE_DATA` | RO | `0x00000000` | Trace entry at TRACE_CTRL: [0]busy, [1]mem_rd_req, [2]mem_wr_valid, [3]rd_stall, [4]wr_stall, [5]gemm_done, [31:16]cycle_lsb |
