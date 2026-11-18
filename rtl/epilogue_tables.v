`timescale 1ns/1ps

// Per-channel requant/bias tables (#17), 256-entry INT8->INT8 activation LUT (#17),
// and asymmetric zero-point bias correction (#18).
module epilogue_tables #(
    parameter integer N_ARR = 4,
    parameter integer ACC_W = 32
) (
    input  wire                    clk,
    input  wire                    rst_n,

    // Per-channel config write port (c = 0..N_ARR-1)
    input  wire                    pc_wr_en,
    input  wire [15:0]             pc_wr_idx,
    input  wire signed [15:0]      pc_wr_mul,
    input  wire [5:0]              pc_wr_shift,
    input  wire signed [31:0]      pc_wr_bias,

    // 256-entry INT8 -> INT8 activation LUT write port
    input  wire                    lut_wr_en,
    input  wire [7:0]              lut_wr_addr,
    input  wire signed [7:0]       lut_wr_data,

    // Pre-requant registered lookup interface
    input  wire                    in_valid,
    input  wire signed [ACC_W-1:0] c_in,
    input  wire                    per_ch_en,
    input  wire                    lut_en,
    input  wire                    asym_en,
    input  wire [15:0]             elem_idx,       // 0..N_ARR*N_ARR-1
    input  wire signed [15:0]      scalar_mul,
    input  wire [5:0]              scalar_shift,
    input  wire signed [7:0]       zp_a,
    input  wire signed [7:0]       zp_b,
    input  wire [15:0]             k_total,
    input  wire [N_ARR*32-1:0]     row_sums,
    input  wire [N_ARR*32-1:0]     col_sums,

    output reg                     rq_in_valid,
    output reg  signed [ACC_W-1:0] eff_c,
    output reg  signed [15:0]      eff_mul,
    output reg  [5:0]              eff_shift,
    output reg  signed [31:0]      eff_bias,

    // Post-requant registered LUT lookup
    input  wire                    rq_out_valid,
    input  wire signed [7:0]       rq_q_in,
    output reg                     epi_out_valid,
    output reg  signed [7:0]       epi_q_out
);

    localparam integer RC_W = (N_ARR > 1) ? $clog2(N_ARR) : 1;

    reg signed [15:0] pc_mul   [0:N_ARR-1];
    reg [5:0]         pc_shift [0:N_ARR-1];
    reg signed [31:0] pc_bias  [0:N_ARR-1];
    reg signed [7:0]  act_lut  [0:255];

    integer i;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (i = 0; i < N_ARR; i = i + 1) begin
                pc_mul[i]   <= 16'sd1;
                pc_shift[i] <= 6'd0;
                pc_bias[i]  <= 32'sd0;
            end
        end else if (pc_wr_en && ({16'd0, pc_wr_idx} < N_ARR)) begin
            pc_mul[pc_wr_idx[RC_W-1:0]]   <= pc_wr_mul;
            pc_shift[pc_wr_idx[RC_W-1:0]] <= pc_wr_shift;
            pc_bias[pc_wr_idx[RC_W-1:0]]  <= pc_wr_bias;
        end
    end

    always @(posedge clk) begin
        if (lut_wr_en) begin
            act_lut[lut_wr_addr] <= lut_wr_data;
        end
    end

    wire [31:0]     row_32 = {16'd0, elem_idx} / N_ARR;
    wire [31:0]     col_32 = {16'd0, elem_idx} % N_ARR;
    wire [RC_W-1:0] row_i  = row_32[RC_W-1:0];
    wire [RC_W-1:0] col_i  = col_32[RC_W-1:0];
    wire            _unused_rc = &{1'b0, row_32, col_32};

    wire signed [31:0] r_sum = $signed(row_sums[row_i*32 +: 32]);
    wire signed [31:0] c_sum = $signed(col_sums[col_i*32 +: 32]);

    wire signed [31:0] base_bias = per_ch_en ? pc_bias[col_i] : 32'sd0;
    wire signed [15:0] next_mul   = per_ch_en ? pc_mul[col_i]   : scalar_mul;
    wire [5:0]         next_shift = per_ch_en ? pc_shift[col_i] : scalar_shift;

    // 2-stage pre-requant pipeline (E0: mux + 32x8/8x8 muls; E1: 16x16 mul + 3-input bias sum)
    reg                    e0_valid;
    reg signed [ACC_W-1:0] e0_c;
    reg signed [15:0]      e0_mul;
    reg [5:0]              e0_shift;
    reg signed [31:0]      e0_base_bias;
    reg signed [15:0]      e0_zp_ab;
    reg signed [31:0]      e0_term_a;
    reg signed [31:0]      e0_term_b;
    reg [15:0]             e0_k_total;

    wire signed [15:0] zp_ab_w  = $signed(zp_a) * $signed(zp_b);
    wire signed [31:0] term_a_w = $signed({{24{zp_b[7]}}, zp_b}) * r_sum;
    wire signed [31:0] term_b_w = $signed({{24{zp_a[7]}}, zp_a}) * c_sum;
    wire signed [31:0] term_k_w = $signed({16'd0, e0_k_total}) * $signed({{16{e0_zp_ab[15]}}, e0_zp_ab});

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            e0_valid      <= 1'b0;
            rq_in_valid   <= 1'b0;
            epi_out_valid <= 1'b0;
        end else begin
            e0_valid      <= in_valid;
            rq_in_valid   <= e0_valid;
            epi_out_valid <= rq_out_valid;
        end
    end

    reg signed [7:0] lut_q;
    always @(posedge clk) begin
        if (in_valid) begin
            e0_c         <= c_in;
            e0_mul       <= next_mul;
            e0_shift     <= next_shift;
            e0_base_bias <= base_bias;
            e0_zp_ab     <= zp_ab_w;
            e0_term_a    <= term_a_w;
            e0_term_b    <= term_b_w;
            e0_k_total   <= k_total;
        end
        if (e0_valid) begin
            eff_c     <= e0_c;
            eff_mul   <= e0_mul;
            eff_shift <= e0_shift;
            eff_bias  <= asym_en ? (e0_base_bias + term_k_w - e0_term_a - e0_term_b) : e0_base_bias;
        end
        lut_q <= act_lut[rq_q_in[7:0]];
        if (rq_out_valid) begin
            epi_q_out <= lut_en ? act_lut[rq_q_in[7:0]] : rq_q_in;
        end
    end
    wire signed [7:0] _unused_lut_q = lut_q;

endmodule
