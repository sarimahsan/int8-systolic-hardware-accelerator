`timescale 1ns/1ps

// Top-level INT8 Systolic-Array Tile Accelerator.
// Integrates:
// - Double-buffered pipelined controller FSM (overlaps load & compute, A/B bank reuse)
// - Synchronous-read ping-pong SRAM buffers (A, B with INT4 weight unpack) + C/Q drain buffer
// - Parameterized N_ARR x N_ARR output-stationary systolic array
// - 4-stage pipelined drain-path INT32 -> INT8 fixed-point requantization unit
module top #(
    parameter integer N_ARR              = 4,
    parameter integer MAX_K              = 256,
    parameter integer BW_BYTES_PER_CYCLE = 8,
    parameter integer ACC_W              = 32,
    parameter integer IDX_W              = 16,
    parameter integer WD_CYCLES          = 65536,
    parameter integer SRAM_LATENCY       = 1
) (
    input  wire                              clk,
    input  wire                              rst_n,

    // Tile command interface
    input  wire                              start,
    input  wire [15:0]                       k_len,
    input  wire [15:0]                       m_rows,
    input  wire [15:0]                       n_cols,
    input  wire                              acc_mode,
    input  wire                              drain_en,
    input  wire                              requant_en,
    input  wire signed [15:0]                requant_mul,
    input  wire [5:0]                        requant_shift,
    input  wire [1:0]                        rnd_mode,
    input  wire                              skip_load_a,
    input  wire                              skip_load_b,
    input  wire                              a_int4_mode,
    input  wire                              w_int4_mode,
    input  wire [6:0]                        err_clr,

    // #16/#17/#18 Epilogue & quantization config
    input  wire                              per_ch_en,
    input  wire                              lut_en,
    input  wire                              asym_en,
    input  wire signed [7:0]                 out_zp,
    input  wire signed [7:0]                 clamp_lo,
    input  wire signed [7:0]                 clamp_hi,
    input  wire signed [7:0]                 zp_a,
    input  wire signed [7:0]                 zp_b,
    input  wire [15:0]                       asym_k_total,
    input  wire                              pc_wr_en,
    input  wire [15:0]                       pc_wr_idx,
    input  wire signed [15:0]                pc_wr_mul,
    input  wire [5:0]                        pc_wr_shift,
    input  wire signed [31:0]                pc_wr_bias,
    input  wire                              lut_wr_en,
    input  wire [7:0]                        lut_wr_addr,
    input  wire signed [7:0]                 lut_wr_data,
    input  wire                              sat_cnt_clr,
    output wire [31:0]                       sat_hi_cnt,
    output wire [31:0]                       sat_lo_cnt,

    output wire                              cmd_ready,
    output wire                              done,
    output wire                              busy,
    output wire                              err_cfg,
    output wire [6:0]                        err_status,

    // External memory read port (L_LOAD_A / L_LOAD_B)
    output wire                              mem_rd_req,
    output wire                              mem_rd_sel,
    output wire [IDX_W-1:0]                  mem_rd_idx,
    input  wire                              mem_rd_valid,
    input  wire [BW_BYTES_PER_CYCLE*8-1:0]   mem_rd_data,

    // External memory write port (C_DRAIN)
    output wire                              mem_wr_valid,
    input  wire                              mem_wr_ready,
    output wire [BW_BYTES_PER_CYCLE*8-1:0]   mem_wr_data,

    // Performance counters
    output wire [31:0]                       total_cycles,
    output wire [31:0]                       compute_cycles,
    output wire [31:0]                       mem_rd_cycles,
    output wire [31:0]                       mem_wr_cycles,
    output wire [31:0]                       mem_stall_cycles
);

    wire                      a_wr_bank;
    wire                      a_wr_en;
    wire                      a_wr_int4;
    wire [15:0]               a_wr_k_base;
    wire [15:0]               a_wr_beat_idx;
    wire [15:0]               a_wr_sub_beat;

    wire                      b_wr_bank;
    wire                      b_wr_en;
    wire                      b_wr_int4;
    wire [15:0]               b_wr_k_base;
    wire [15:0]               b_wr_beat_idx;
    wire [15:0]               b_wr_sub_beat;

    wire                      a_rd_bank;
    wire                      b_rd_bank;
    wire                      buf_rd_en;
    wire [15:0]               t_step;
    wire [15:0]               cmp_k_len;
    wire [15:0]               cmp_m_rows;
    wire [15:0]               cmp_n_cols;
    wire                      c_wr_bank;
    wire                      c_drn_bank;
    wire                      c_capture_en;
    wire [15:0]               c_rd_idx;
    wire                      drain_requant_en;

    wire                      rq_in_valid;
    wire [15:0]               rq_rd_idx;
    wire                      rq_out_valid;
    wire                      epi_rq_in_valid;
    wire                      epi_out_valid;
    wire                      rq_wr_en;
    wire [15:0]               rq_wr_idx;
    wire signed [15:0]        rq_mul_out;
    wire [5:0]                rq_shift_out;
    wire [1:0]                rq_rnd_mode_out;
    wire signed [ACC_W-1:0]   rq_c_data;
    wire signed [ACC_W-1:0]   eff_rq_c;
    wire signed [7:0]         rq_q_raw;
    wire signed [7:0]         rq_q_data;
    wire signed [15:0]        eff_rq_mul;
    wire [5:0]                eff_rq_shift;
    wire signed [31:0]        eff_rq_bias;
    wire [N_ARR*32-1:0]       row_sums;
    wire [N_ARR*32-1:0]       col_sums;

    wire                      clear_acc;
    wire                      array_en;

    wire [N_ARR*8-1:0]           a_row;
    wire [N_ARR*8-1:0]           b_col;
    wire [N_ARR*N_ARR*ACC_W-1:0] c_out;

    // #6: Registered external memory read data & aligned buffer write controls
    reg                              a_wr_bank_r;
    reg                              a_wr_en_r;
    reg                              a_wr_int4_r;
    reg  [15:0]                      a_wr_k_base_r;
    reg  [15:0]                      a_wr_beat_idx_r;
    reg  [15:0]                      a_wr_sub_beat_r;
    reg                              b_wr_bank_r;
    reg                              b_wr_en_r;
    reg                              b_wr_int4_r;
    reg  [15:0]                      b_wr_k_base_r;
    reg  [15:0]                      b_wr_beat_idx_r;
    reg  [15:0]                      b_wr_sub_beat_r;
    reg  [BW_BYTES_PER_CYCLE*8-1:0]  mem_rd_data_r;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            a_wr_en_r <= 1'b0;
            b_wr_en_r <= 1'b0;
        end else begin
            a_wr_en_r <= a_wr_en;
            b_wr_en_r <= b_wr_en;
        end
    end

    always @(posedge clk) begin
        a_wr_bank_r     <= a_wr_bank;
        a_wr_int4_r     <= a_wr_int4;
        a_wr_k_base_r   <= a_wr_k_base;
        a_wr_beat_idx_r <= a_wr_beat_idx;
        a_wr_sub_beat_r <= a_wr_sub_beat;
        b_wr_bank_r     <= b_wr_bank;
        b_wr_int4_r     <= b_wr_int4;
        b_wr_k_base_r   <= b_wr_k_base;
        b_wr_beat_idx_r <= b_wr_beat_idx;
        b_wr_sub_beat_r <= b_wr_sub_beat;
        if (mem_rd_valid) begin
            mem_rd_data_r <= mem_rd_data;
        end
    end

    // #6: Write-path skid buffer signals
    wire                             core_wr_valid;
    wire                             core_wr_ready;
    wire [BW_BYTES_PER_CYCLE*8-1:0]  core_wr_data;
    wire                             wr_skid_busy;

    controller #(
        .N_ARR              (N_ARR),
        .MAX_K              (MAX_K),
        .BW_BYTES_PER_CYCLE (BW_BYTES_PER_CYCLE),
        .IDX_W              (IDX_W),
        .WD_CYCLES          (WD_CYCLES),
        .SRAM_LATENCY       (SRAM_LATENCY)
    ) u_controller (
        .clk              (clk),
        .rst_n            (rst_n),
        .start            (start),
        .k_len            (k_len),
        .m_rows           (m_rows),
        .n_cols           (n_cols),
        .acc_mode         (acc_mode),
        .drain_en         (drain_en),
        .requant_en       (requant_en),
        .requant_mul      (requant_mul),
        .requant_shift    (requant_shift),
        .rnd_mode         (rnd_mode),
        .skip_load_a      (skip_load_a),
        .skip_load_b      (skip_load_b),
        .a_int4_mode      (a_int4_mode),
        .w_int4_mode      (w_int4_mode),
        .err_clr          (err_clr),
        .cmd_ready        (cmd_ready),
        .done             (done),
        .busy             (busy),
        .err_cfg          (err_cfg),
        .err_status       (err_status),
        .mem_rd_req       (mem_rd_req),
        .mem_rd_sel       (mem_rd_sel),
        .mem_rd_idx       (mem_rd_idx),
        .mem_rd_valid     (mem_rd_valid),
        .mem_wr_valid     (core_wr_valid),
        .mem_wr_ready     (core_wr_ready),
        .wr_skid_busy     (wr_skid_busy),
        .a_wr_bank        (a_wr_bank),
        .a_wr_en          (a_wr_en),
        .a_wr_int4        (a_wr_int4),
        .a_wr_k_base      (a_wr_k_base),
        .a_wr_beat_idx    (a_wr_beat_idx),
        .a_wr_sub_beat    (a_wr_sub_beat),
        .b_wr_bank        (b_wr_bank),
        .b_wr_en          (b_wr_en),
        .b_wr_int4        (b_wr_int4),
        .b_wr_k_base      (b_wr_k_base),
        .b_wr_beat_idx    (b_wr_beat_idx),
        .b_wr_sub_beat    (b_wr_sub_beat),
        .a_rd_bank        (a_rd_bank),
        .b_rd_bank        (b_rd_bank),
        .buf_rd_en        (buf_rd_en),
        .t_step           (t_step),
        .cmp_k_len        (cmp_k_len),
        .cmp_m_rows       (cmp_m_rows),
        .cmp_n_cols       (cmp_n_cols),
        .c_wr_bank        (c_wr_bank),
        .c_drn_bank       (c_drn_bank),
        .c_capture_en     (c_capture_en),
        .c_rd_idx         (c_rd_idx),
        .drain_requant_en (drain_requant_en),
        .rq_in_valid      (rq_in_valid),
        .rq_rd_idx        (rq_rd_idx),
        .rq_out_valid     (epi_out_valid),
        .rq_wr_en         (rq_wr_en),
        .rq_wr_idx        (rq_wr_idx),
        .rq_mul_out       (rq_mul_out),
        .rq_shift_out     (rq_shift_out),
        .rq_rnd_mode_out  (rq_rnd_mode_out),
        .clear_acc        (clear_acc),
        .array_en         (array_en),
        .total_cycles     (total_cycles),
        .compute_cycles   (compute_cycles),
        .mem_rd_cycles    (mem_rd_cycles),
        .mem_wr_cycles    (mem_wr_cycles),
        .mem_stall_cycles (mem_stall_cycles)
    );

    buffers #(
        .N_ARR              (N_ARR),
        .MAX_K              (MAX_K),
        .BW_BYTES_PER_CYCLE (BW_BYTES_PER_CYCLE),
        .ACC_W              (ACC_W),
        .SRAM_LATENCY       (SRAM_LATENCY)
    ) u_buffers (
        .clk              (clk),
        .rst_n            (rst_n),
        .a_wr_bank        (a_wr_bank_r),
        .a_wr_en          (a_wr_en_r),
        .a_wr_int4        (a_wr_int4_r),
        .a_wr_k_base      (a_wr_k_base_r),
        .a_wr_beat_idx    (a_wr_beat_idx_r),
        .a_wr_sub_beat    (a_wr_sub_beat_r),
        .a_wr_data        (mem_rd_data_r),
        .b_wr_bank        (b_wr_bank_r),
        .b_wr_en          (b_wr_en_r),
        .b_wr_int4        (b_wr_int4_r),
        .b_wr_k_base      (b_wr_k_base_r),
        .b_wr_beat_idx    (b_wr_beat_idx_r),
        .b_wr_sub_beat    (b_wr_sub_beat_r),
        .b_wr_data        (mem_rd_data_r),
        .a_rd_bank        (a_rd_bank),
        .b_rd_bank        (b_rd_bank),
        .rd_en            (buf_rd_en),
        .t_step           (t_step),
        .k_len            (cmp_k_len),
        .m_rows           (cmp_m_rows),
        .n_cols           (cmp_n_cols),
        .a_row_out        (a_row),
        .b_col_out        (b_col),
        .sum_clr          (clear_acc),
        .sum_en           (array_en),
        .row_sums         (row_sums),
        .col_sums         (col_sums),
        .c_wr_bank        (c_wr_bank),
        .c_drn_bank       (c_drn_bank),
        .c_capture_en     (c_capture_en),
        .c_in             (c_out),
        .rq_rd_idx        (rq_rd_idx),
        .rq_c_data        (rq_c_data),
        .rq_wr_en         (rq_wr_en),
        .rq_wr_idx        (rq_wr_idx),
        .rq_q_data        (rq_q_data),
        .drain_requant_en (drain_requant_en),
        .c_rd_idx         (c_rd_idx),
        .c_rd_data        (core_wr_data)
    );

    skid_buf #(
        .DATA_W (BW_BYTES_PER_CYCLE * 8)
    ) u_wr_skid (
        .clk       (clk),
        .rst_n     (rst_n),
        .in_valid  (core_wr_valid),
        .in_ready  (core_wr_ready),
        .in_data   (core_wr_data),
        .out_valid (mem_wr_valid),
        .out_ready (mem_wr_ready),
        .out_data  (mem_wr_data),
        .busy      (wr_skid_busy)
    );

    epilogue_tables #(
        .N_ARR (N_ARR),
        .ACC_W (ACC_W)
    ) u_epilogue (
        .clk           (clk),
        .rst_n         (rst_n),
        .pc_wr_en      (pc_wr_en),
        .pc_wr_idx     (pc_wr_idx),
        .pc_wr_mul     (pc_wr_mul),
        .pc_wr_shift   (pc_wr_shift),
        .pc_wr_bias    (pc_wr_bias),
        .lut_wr_en     (lut_wr_en),
        .lut_wr_addr   (lut_wr_addr),
        .lut_wr_data   (lut_wr_data),
        .in_valid      (rq_in_valid),
        .c_in          (rq_c_data),
        .per_ch_en     (per_ch_en),
        .lut_en        (lut_en),
        .asym_en       (asym_en),
        .elem_idx      (rq_rd_idx),
        .scalar_mul    (rq_mul_out),
        .scalar_shift  (rq_shift_out),
        .zp_a          (zp_a),
        .zp_b          (zp_b),
        .k_total       (asym_k_total),
        .row_sums      (row_sums),
        .col_sums      (col_sums),
        .rq_in_valid   (epi_rq_in_valid),
        .eff_c         (eff_rq_c),
        .eff_mul       (eff_rq_mul),
        .eff_shift     (eff_rq_shift),
        .eff_bias      (eff_rq_bias),
        .rq_out_valid  (rq_out_valid),
        .rq_q_in       (rq_q_raw),
        .epi_out_valid (epi_out_valid),
        .epi_q_out     (rq_q_data)
    );

    requant #(
        .ACC_W (ACC_W)
    ) u_requant (
        .clk         (clk),
        .rst_n       (rst_n),
        .in_valid    (epi_rq_in_valid),
        .c_in        (eff_rq_c),
        .bias        (eff_rq_bias),
        .mul         (eff_rq_mul),
        .shift       (eff_rq_shift),
        .rnd_mode    (rq_rnd_mode_out),
        .out_zp      (out_zp),
        .res_en      (1'b0),
        .res_in      (8'sd0),
        .clamp_lo    (clamp_lo),
        .clamp_hi    (clamp_hi),
        .sat_cnt_clr (sat_cnt_clr),
        .out_valid   (rq_out_valid),
        .q_out       (rq_q_raw),
        .sat_hi_cnt  (sat_hi_cnt),
        .sat_lo_cnt  (sat_lo_cnt)
    );

    array #(
        .N     (N_ARR),
        .ACC_W (ACC_W)
    ) u_array (
        .clk       (clk),
        .rst_n     (rst_n),
        .clear_acc (clear_acc),
        .en        (array_en),
        .a_row     (a_row),
        .b_col     (b_col),
        .c_out     (c_out)
    );

endmodule
