/* Minimal C driver for the INT8 Systolic Accelerator (#30). */
#ifndef SYSTOLIC_DRV_H
#define SYSTOLIC_DRV_H

#include <stdint.h>
#include "systolic_regs.h"

typedef struct {
    volatile uint32_t *base;
} systolic_dev_t;

typedef struct {
    uint16_t m;
    uint16_t n;
    uint16_t k;
    uint8_t  loop_order;    /* 0: A-stationary, 1: B-stationary */
    uint8_t  w_int4;
    uint8_t  requant_en;
    int16_t  requant_mul;
    uint8_t  requant_shift;
    uint8_t  rnd_mode;
    uint32_t addr_a;
    uint32_t addr_b;
    uint32_t addr_c;
} systolic_gemm_desc_t;

typedef struct {
    uint32_t total_cycles;
    uint32_t compute_cycles;
    uint32_t mem_rd_cycles;
    uint32_t mem_wr_cycles;
    uint32_t mem_stall_cycles;
    uint32_t tiles_issued;
    uint32_t loads_skipped;
} systolic_perf_t;

void systolic_init(systolic_dev_t *dev, uintptr_t base_addr);
int  systolic_submit_gemm(systolic_dev_t *dev, const systolic_gemm_desc_t *desc);
int  systolic_wait_done(systolic_dev_t *dev, uint32_t max_polls);
void systolic_read_perf(systolic_dev_t *dev, systolic_perf_t *perf);
uint32_t systolic_clear_errors(systolic_dev_t *dev);

#endif /* SYSTOLIC_DRV_H */
