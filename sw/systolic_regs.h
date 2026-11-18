/* Auto-generated from sw/regs.yaml by tools/gen_csr.py. Do not edit manually. */
#ifndef SYSTOLIC_REGS_H
#define SYSTOLIC_REGS_H

#include <stdint.h>

#define SYSTOLIC_REG_CTRL               0x00U  /* RW: Control register: [0]START (W1P), [1]LOOP_ORDER (0:A-stat,1:B-stat), [2]W_INT4, [3]REQUANT_EN, [5:4]RND_MODE, [6]PER_CH_EN, [7]LUT_EN, [8]ASYM_EN, [9]PERF_SNAP (W1P), [10]PERF_CLR (W1P) */
#define SYSTOLIC_REG_STATUS             0x04U  /* RO: Status register: [0]BUSY, [1]READY, [2]DONE_STICKY, [3]ERR_CFG */
#define SYSTOLIC_REG_IRQ_EN             0x08U  /* RW: Interrupt enable: [0]IRQ_DONE_EN, [1]IRQ_ERR_EN */
#define SYSTOLIC_REG_IRQ_STATUS         0x0CU  /* W1C: Interrupt status (W1C): [0]IRQ_DONE, [1]IRQ_ERR */
#define SYSTOLIC_REG_ERR_STATUS         0x10U  /* W1C: Error flags (W1C): [0]K_ZERO, [1]K_OVER, [2]SHIFT_OVER, [3]SKIP_STALE, [4]BANK_OVF, [5]PARITY, [6]TIMEOUT */
#define SYSTOLIC_REG_GEMM_M             0x14U  /* RW: GEMM M dimension (rows of A and C) */
#define SYSTOLIC_REG_GEMM_N             0x18U  /* RW: GEMM N dimension (cols of B and C) */
#define SYSTOLIC_REG_GEMM_K             0x1CU  /* RW: GEMM K dimension (shared inner dim) */
#define SYSTOLIC_REG_REQUANT_CFG        0x20U  /* RW: Requant config: [15:0]MUL (signed), [21:16]SHIFT (0..47), [29:22]OUT_ZP (signed) */
#define SYSTOLIC_REG_CLAMP_CFG          0x24U  /* RW: Clamp & asym ZP: [7:0]CLAMP_LO (signed, default -128), [15:8]CLAMP_HI (signed, default 127), [23:16]ZP_A, [31:24]ZP_B */
#define SYSTOLIC_REG_ADDR_A_LO          0x28U  /* RW: DMA base address for A matrix (lower 32 bits) */
#define SYSTOLIC_REG_ADDR_B_LO          0x2CU  /* RW: DMA base address for B matrix (lower 32 bits) */
#define SYSTOLIC_REG_ADDR_C_LO          0x30U  /* RW: DMA base address for C output matrix (lower 32 bits) */
#define SYSTOLIC_REG_PERF_TOTAL_CYC     0x40U  /* RO: Total active cycles (snapshot or live) */
#define SYSTOLIC_REG_PERF_COMPUTE_CYC   0x44U  /* RO: Array compute cycles */
#define SYSTOLIC_REG_PERF_MEM_RD_CYC    0x48U  /* RO: Memory read active cycles */
#define SYSTOLIC_REG_PERF_MEM_WR_CYC    0x4CU  /* RO: Memory write active cycles */
#define SYSTOLIC_REG_PERF_STALL_CYC     0x50U  /* RO: Memory read+write stall cycles */
#define SYSTOLIC_REG_PERF_TILES_ISSUED  0x54U  /* RO: Total tile commands issued by GEMM sequencer */
#define SYSTOLIC_REG_PERF_LOADS_SKIPPED 0x58U  /* RO: Tile operand loads skipped via A/B reuse */
#define SYSTOLIC_REG_TRACE_CTRL         0x60U  /* RW: Trace buffer read index [3:0] (circular 16-entry FSM+stall trace) */
#define SYSTOLIC_REG_TRACE_DATA         0x64U  /* RO: Trace entry at TRACE_CTRL: [0]busy, [1]mem_rd_req, [2]mem_wr_valid, [3]rd_stall, [4]wr_stall, [5]gemm_done, [31:16]cycle_lsb */

/* CTRL register bitfields */
#define SYSTOLIC_CTRL_START        (1U << 0)
#define SYSTOLIC_CTRL_B_STAT       (1U << 1)
#define SYSTOLIC_CTRL_W_INT4       (1U << 2)
#define SYSTOLIC_CTRL_REQUANT_EN   (1U << 3)
#define SYSTOLIC_CTRL_RND_SHIFT    4U
#define SYSTOLIC_CTRL_PER_CH_EN    (1U << 6)
#define SYSTOLIC_CTRL_LUT_EN       (1U << 7)
#define SYSTOLIC_CTRL_ASYM_EN      (1U << 8)
#define SYSTOLIC_CTRL_PERF_SNAP    (1U << 9)
#define SYSTOLIC_CTRL_PERF_CLR     (1U << 10)

/* STATUS register bitfields */
#define SYSTOLIC_STATUS_BUSY       (1U << 0)
#define SYSTOLIC_STATUS_READY      (1U << 1)
#define SYSTOLIC_STATUS_DONE       (1U << 2)
#define SYSTOLIC_STATUS_ERR_CFG    (1U << 3)

#endif /* SYSTOLIC_REGS_H */
