`timescale 1ns/1ps

// GEMM-level Top Wrapper combining gemm_sequencer (#21/#22) and tile accelerator top.
module gemm_top #(
    parameter integer N_ARR              = 4,
    parameter integer MAX_K              = 256,
    parameter integer BW_BYTES_PER_CYCLE = 8,
    parameter integer ACC_W              = 32,
    parameter integer IDX_W              = 16,
    parameter integer WD_CYCLES          = 65536,
    parameter integer SRAM_LATENCY       = 1,
    parameter integer FIFO_DEPTH         = 8
) (
    input  wire                              clk,
    input  wire                              rst_n,

    // Host GEMM descriptor interface
    input  wire                              gemm_valid,
    output wire                              gemm_ready,
    input  wire [15:0]                       gemm_m,
    input  wire [15:0]                       gemm_n,
    input  wire [15:0]                       gemm_k,
    input  wire                              gemm_loop_order,
    input  wire                              gemm_w_int4,
    input  wire                              gemm_requant_en,
    input  wire signed [15:0]                gemm_requant_mul,
    input  wire [5:0]                        gemm_requant_shift,
    input  wire [1:0]                        gemm_rnd_mode,
    output wire                              gemm_busy,
    output wire                              gemm_done,

    input  wire [6:0]                        err_clr,
    output wire                              err_cfg,
    output wire [6:0]                        err_status,

    // External memory read/write ports
    output wire                              mem_rd_req,
    output wire                              mem_rd_sel,
    output wire [IDX_W-1:0]                  mem_rd_idx,
    input  wire                              mem_rd_valid,
    input  wire [BW_BYTES_PER_CYCLE*8-1:0]   mem_rd_data,

    output wire                              mem_wr_valid,
    input  wire                              mem_wr_ready,
    output wire [BW_BYTES_PER_CYCLE*8-1:0]   mem_wr_data,

    // Telemetry & performance counters
    output wire [31:0]                       tiles_issued,
    output wire [31:0]                       loads_skipped,
    output wire [31:0]                       total_cycles,
    output wire [31:0]                       compute_cycles,
    output wire [31:0]                       mem_rd_cycles,
    output wire [31:0]                       mem_wr_cycles,
    output wire [31:0]                       mem_stall_cycles
);

    wire        tile_start;
    wire        tile_cmd_ready;
    wire        tile_done;
    wire        tile_busy;
    wire [15:0] tile_k_len;
    wire [15:0] tile_m_rows;
    wire [15:0] tile_n_cols;
    wire        tile_acc_mode;
    wire        tile_drain_en;
    wire        tile_requant_en;
    wire signed [15:0] tile_requant_mul;
    wire [5:0]  tile_requant_shift;
    wire [1:0]  tile_rnd_mode;
    wire        tile_skip_load_a;
    wire        tile_skip_load_b;
    wire        tile_w_int4_mode;
    wire [31:0] unused_sat_hi;
    wire [31:0] unused_sat_lo;
    wire        _unused_tile_done = &{1'b0, tile_done, unused_sat_hi, unused_sat_lo};

    gemm_sequencer #(
        .N_ARR      (N_ARR),
        .MAX_K      (MAX_K),
        .FIFO_DEPTH (FIFO_DEPTH)
    ) u_seq (
        .clk                (clk),
        .rst_n              (rst_n),
        .gemm_valid         (gemm_valid),
        .gemm_ready         (gemm_ready),
        .gemm_m             (gemm_m),
        .gemm_n             (gemm_n),
        .gemm_k             (gemm_k),
        .gemm_loop_order    (gemm_loop_order),
        .gemm_w_int4        (gemm_w_int4),
        .gemm_requant_en    (gemm_requant_en),
        .gemm_requant_mul   (gemm_requant_mul),
        .gemm_requant_shift (gemm_requant_shift),
        .gemm_rnd_mode      (gemm_rnd_mode),
        .gemm_busy          (gemm_busy),
        .gemm_done          (gemm_done),
        .tile_start         (tile_start),
        .tile_cmd_ready     (tile_cmd_ready),
        .tile_busy          (tile_busy),
        .tile_k_len         (tile_k_len),
        .tile_m_rows        (tile_m_rows),
        .tile_n_cols        (tile_n_cols),
        .tile_acc_mode      (tile_acc_mode),
        .tile_drain_en      (tile_drain_en),
        .tile_requant_en    (tile_requant_en),
        .tile_requant_mul   (tile_requant_mul),
        .tile_requant_shift (tile_requant_shift),
        .tile_rnd_mode      (tile_rnd_mode),
        .tile_skip_load_a   (tile_skip_load_a),
        .tile_skip_load_b   (tile_skip_load_b),
        .tile_w_int4_mode   (tile_w_int4_mode),
        .tiles_issued       (tiles_issued),
        .loads_skipped      (loads_skipped)
    );

    top #(
        .N_ARR              (N_ARR),
        .MAX_K              (MAX_K),
        .BW_BYTES_PER_CYCLE (BW_BYTES_PER_CYCLE),
        .ACC_W              (ACC_W),
        .IDX_W              (IDX_W),
        .WD_CYCLES          (WD_CYCLES),
        .SRAM_LATENCY       (SRAM_LATENCY)
    ) u_top (
        .clk              (clk),
        .rst_n            (rst_n),
        .start            (tile_start),
        .k_len            (tile_k_len),
        .m_rows           (tile_m_rows),
        .n_cols           (tile_n_cols),
        .acc_mode         (tile_acc_mode),
        .drain_en         (tile_drain_en),
        .requant_en       (tile_requant_en),
        .requant_mul      (tile_requant_mul),
        .requant_shift    (tile_requant_shift),
        .rnd_mode         (tile_rnd_mode),
        .skip_load_a      (tile_skip_load_a),
        .skip_load_b      (tile_skip_load_b),
        .a_int4_mode      (1'b0),
        .w_int4_mode      (tile_w_int4_mode),
        .err_clr          (err_clr),
        .per_ch_en        (1'b0),
        .lut_en           (1'b0),
        .asym_en          (1'b0),
        .out_zp           (8'sd0),
        .clamp_lo         (-8'sd128),
        .clamp_hi         (8'sd127),
        .zp_a             (8'sd0),
        .zp_b             (8'sd0),
        .asym_k_total     (16'd0),
        .pc_wr_en         (1'b0),
        .pc_wr_idx        (16'd0),
        .pc_wr_mul        (16'sd1),
        .pc_wr_shift      (6'd0),
        .pc_wr_bias       (32'sd0),
        .lut_wr_en        (1'b0),
        .lut_wr_addr      (8'd0),
        .lut_wr_data      (8'sd0),
        .sat_cnt_clr      (1'b0),
        .sat_hi_cnt       (unused_sat_hi),
        .sat_lo_cnt       (unused_sat_lo),
        .cmd_ready        (tile_cmd_ready),
        .done             (tile_done),
        .busy             (tile_busy),
        .err_cfg          (err_cfg),
        .err_status       (err_status),
        .mem_rd_req       (mem_rd_req),
        .mem_rd_sel       (mem_rd_sel),
        .mem_rd_idx       (mem_rd_idx),
        .mem_rd_valid     (mem_rd_valid),
        .mem_rd_data      (mem_rd_data),
        .mem_wr_valid     (mem_wr_valid),
        .mem_wr_ready     (mem_wr_ready),
        .mem_wr_data      (mem_wr_data),
        .total_cycles     (total_cycles),
        .compute_cycles   (compute_cycles),
        .mem_rd_cycles    (mem_rd_cycles),
        .mem_wr_cycles    (mem_wr_cycles),
        .mem_stall_cycles (mem_stall_cycles)
    );

endmodule
