/* Minimal C driver implementation for the INT8 Systolic Accelerator (#30). */
#include "systolic_drv.h"

static inline void reg_wr(systolic_dev_t *dev, uint32_t off, uint32_t val) {
    dev->base[off >> 2] = val;
}

static inline uint32_t reg_rd(systolic_dev_t *dev, uint32_t off) {
    return dev->base[off >> 2];
}

void systolic_init(systolic_dev_t *dev, uintptr_t base_addr) {
    dev->base = (volatile uint32_t *)base_addr;
    reg_wr(dev, SYSTOLIC_REG_IRQ_EN, 0x3U);
    reg_wr(dev, SYSTOLIC_REG_IRQ_STATUS, 0x3U);
    reg_wr(dev, SYSTOLIC_REG_ERR_STATUS, 0x7FU);
}

int systolic_submit_gemm(systolic_dev_t *dev, const systolic_gemm_desc_t *desc) {
    uint32_t status = reg_rd(dev, SYSTOLIC_REG_STATUS);
    if ((status & SYSTOLIC_STATUS_READY) == 0U) {
        return -1;
    }

    reg_wr(dev, SYSTOLIC_REG_GEMM_M, desc->m);
    reg_wr(dev, SYSTOLIC_REG_GEMM_N, desc->n);
    reg_wr(dev, SYSTOLIC_REG_GEMM_K, desc->k);

    uint32_t rq_cfg = ((uint32_t)(uint16_t)desc->requant_mul) |
                      (((uint32_t)(desc->requant_shift & 0x3FU)) << 16);
    reg_wr(dev, SYSTOLIC_REG_REQUANT_CFG, rq_cfg);

    reg_wr(dev, SYSTOLIC_REG_ADDR_A_LO, desc->addr_a);
    reg_wr(dev, SYSTOLIC_REG_ADDR_B_LO, desc->addr_b);
    reg_wr(dev, SYSTOLIC_REG_ADDR_C_LO, desc->addr_c);

    uint32_t ctrl = SYSTOLIC_CTRL_START;
    if (desc->loop_order) ctrl |= SYSTOLIC_CTRL_B_STAT;
    if (desc->w_int4)     ctrl |= SYSTOLIC_CTRL_W_INT4;
    if (desc->requant_en) ctrl |= SYSTOLIC_CTRL_REQUANT_EN;
    ctrl |= ((uint32_t)(desc->rnd_mode & 0x3U)) << SYSTOLIC_CTRL_RND_SHIFT;

    reg_wr(dev, SYSTOLIC_REG_CTRL, ctrl);
    return 0;
}

int systolic_wait_done(systolic_dev_t *dev, uint32_t max_polls) {
    for (uint32_t i = 0; i < max_polls; i++) {
        uint32_t st = reg_rd(dev, SYSTOLIC_REG_STATUS);
        if ((st & SYSTOLIC_STATUS_BUSY) == 0U) {
            return (st & SYSTOLIC_STATUS_ERR_CFG) ? -2 : 0;
        }
    }
    return -1;
}

void systolic_read_perf(systolic_dev_t *dev, systolic_perf_t *perf) {
    reg_wr(dev, SYSTOLIC_REG_CTRL, SYSTOLIC_CTRL_PERF_SNAP);
    perf->total_cycles     = reg_rd(dev, SYSTOLIC_REG_PERF_TOTAL_CYC);
    perf->compute_cycles   = reg_rd(dev, SYSTOLIC_REG_PERF_COMPUTE_CYC);
    perf->mem_rd_cycles    = reg_rd(dev, SYSTOLIC_REG_PERF_MEM_RD_CYC);
    perf->mem_wr_cycles    = reg_rd(dev, SYSTOLIC_REG_PERF_MEM_WR_CYC);
    perf->mem_stall_cycles = reg_rd(dev, SYSTOLIC_REG_PERF_STALL_CYC);
    perf->tiles_issued     = reg_rd(dev, SYSTOLIC_REG_PERF_TILES_ISSUED);
    perf->loads_skipped    = reg_rd(dev, SYSTOLIC_REG_PERF_LOADS_SKIPPED);
    reg_wr(dev, SYSTOLIC_REG_CTRL, SYSTOLIC_CTRL_PERF_CLR);
}

uint32_t systolic_clear_errors(systolic_dev_t *dev) {
    uint32_t err = reg_rd(dev, SYSTOLIC_REG_ERR_STATUS);
    reg_wr(dev, SYSTOLIC_REG_ERR_STATUS, err);
    return err;
}
