`timescale 1ns/1ps

// Double-buffered (ping-pong) synchronous-read SRAM buffers for the N x N array:
// - a_buf: N_ARR simple dual-port SRAM banks (independent a_wr_bank / a_rd_bank for reuse)
// - b_buf: N_ARR simple dual-port SRAM banks (2 sub-banks in wide mode for INT4 unpacking)
// - c_buf: N_ARR x N_ARR INT32 capture buffer + optional INT8 requantized drain buffer
module buffers #(
    parameter integer N_ARR              = 4,
    parameter integer MAX_K              = 256,
    parameter integer BW_BYTES_PER_CYCLE = 8,
    parameter integer ACC_W              = 32,
    parameter integer SRAM_LATENCY       = 1
) (
    input  wire                              clk,
    input  wire                              rst_n,

    // Write ports during L_LOAD_A / L_LOAD_B
    input  wire                              a_wr_bank,
    input  wire                              a_wr_en,
    input  wire                              a_wr_int4,
    input  wire [15:0]                       a_wr_k_base,
    input  wire [15:0]                       a_wr_beat_idx,
    input  wire [15:0]                       a_wr_sub_beat,
    input  wire [BW_BYTES_PER_CYCLE*8-1:0]   a_wr_data,

    input  wire                              b_wr_bank,
    input  wire                              b_wr_en,
    input  wire                              b_wr_int4,
    input  wire [15:0]                       b_wr_k_base,
    input  wire [15:0]                       b_wr_beat_idx,
    input  wire [15:0]                       b_wr_sub_beat,
    input  wire [BW_BYTES_PER_CYCLE*8-1:0]   b_wr_data,

    // Skewed synchronous read port (1-cycle latency)
    input  wire                              a_rd_bank,
    input  wire                              b_rd_bank,
    input  wire                              rd_en,
    input  wire [15:0]                       t_step,
    input  wire [15:0]                       k_len,
    input  wire [15:0]                       m_rows,
    input  wire [15:0]                       n_cols,
    output wire [N_ARR*8-1:0]                a_row_out,
    output wire [N_ARR*8-1:0]                b_col_out,

    // #18: Asymmetric quantization row/col sum accumulators
    input  wire                              sum_clr,
    input  wire                              sum_en,
    output wire [N_ARR*32-1:0]               row_sums,
    output wire [N_ARR*32-1:0]               col_sums,

    // Output buffer capture, requantization writeback, and drain (ping-pong C banks)
    input  wire                              c_wr_bank,
    input  wire                              c_drn_bank,
    input  wire                              c_capture_en,
    input  wire [N_ARR*N_ARR*ACC_W-1:0]      c_in,
    input  wire [15:0]                       rq_rd_idx,
    output reg  signed [ACC_W-1:0]           rq_c_data,
    input  wire                              rq_wr_en,
    input  wire [15:0]                       rq_wr_idx,
    input  wire signed [7:0]                 rq_q_data,
    input  wire                              drain_requant_en,
    input  wire [15:0]                       c_rd_idx,
    output reg  [BW_BYTES_PER_CYCLE*8-1:0]   c_rd_data
);

    localparam [0:0]   WIDE_BUS        = (BW_BYTES_PER_CYCLE >= N_ARR) ? 1'b1 : 1'b0;
    localparam integer SLICES_PER_BEAT = WIDE_BUS ? (BW_BYTES_PER_CYCLE / N_ARR) : 1;
    localparam integer WORDS_PER_BEAT  = BW_BYTES_PER_CYCLE / 4;
    localparam integer BEATS_PER_K     = (MAX_K + SLICES_PER_BEAT - 1) / SLICES_PER_BEAT;
    localparam integer BEATS_HALF      = (BEATS_PER_K + 1) / 2;
    localparam integer SUB_BITS        = (SLICES_PER_BEAT > 1) ? $clog2(SLICES_PER_BEAT) : 1;
    localparam integer HALF_ADDR_W     = (BEATS_HALF > 1) ? $clog2(BEATS_HALF) : 1;
    localparam integer K_ADDR_W        = (MAX_K > 1) ? $clog2(MAX_K) : 1;

    wire _unused_ok = &{1'b0, a_wr_k_base, a_wr_beat_idx, a_wr_sub_beat, a_wr_int4,
                        b_wr_k_base, b_wr_beat_idx, b_wr_sub_beat, b_wr_int4};

    // Parameter sanity checks at elaboration time
    generate
        if (BW_BYTES_PER_CYCLE < 4 || (BW_BYTES_PER_CYCLE % 4) != 0) begin : gen_err_bw
            initial begin
                $error("BW_BYTES_PER_CYCLE (%0d) must be >= 4 and a multiple of 4", BW_BYTES_PER_CYCLE);
            end
        end
        if (WIDE_BUS && (BW_BYTES_PER_CYCLE % N_ARR) != 0) begin : gen_err_wide
            initial begin
                $error("BW_BYTES_PER_CYCLE (%0d) must be a multiple of N_ARR (%0d)", BW_BYTES_PER_CYCLE, N_ARR);
            end
        end
        if (!WIDE_BUS && (N_ARR % BW_BYTES_PER_CYCLE) != 0) begin : gen_err_narrow
            initial begin
                $error("N_ARR (%0d) must be a multiple of BW_BYTES_PER_CYCLE (%0d)", N_ARR, BW_BYTES_PER_CYCLE);
            end
        end
    endgenerate

    // Unpack packed signed INT4 nibbles (2*BW bytes) for a_int4_mode / w_int4_mode
    wire [BW_BYTES_PER_CYCLE*16-1:0] a_int4_unpacked;
    wire [BW_BYTES_PER_CYCLE*16-1:0] b_int4_unpacked;
    genvar bi;
    generate
        for (bi = 0; bi < BW_BYTES_PER_CYCLE; bi = bi + 1) begin : gen_int4_unpack
            wire [7:0] a_raw_byte = a_wr_data[bi*8 +: 8];
            wire [7:0] b_raw_byte = b_wr_data[bi*8 +: 8];
            assign a_int4_unpacked[(2*bi)*8 +: 8]     = {{4{a_raw_byte[3]}}, a_raw_byte[3:0]};
            assign a_int4_unpacked[(2*bi + 1)*8 +: 8] = {{4{a_raw_byte[7]}}, a_raw_byte[7:4]};
            assign b_int4_unpacked[(2*bi)*8 +: 8]     = {{4{b_raw_byte[3]}}, b_raw_byte[3:0]};
            assign b_int4_unpacked[(2*bi + 1)*8 +: 8] = {{4{b_raw_byte[7]}}, b_raw_byte[7:4]};
        end
    endgenerate

    // Simple dual-port synchronous SRAM banks per row (A) and per column (B)
    genvar r, c;
    generate
        if (WIDE_BUS) begin : gen_wide_sram
            localparam integer SRAM_W      = SLICES_PER_BEAT * 8;
            localparam integer B_SUB_DEPTH = 2 * BEATS_HALF;

            for (r = 0; r < N_ARR; r = r + 1) begin : gen_a_bank
                // Two sub-banks (even/odd beat) allow 1-cycle writes of 2x slices in INT4 activation mode
                wire [SRAM_W-1:0]  a_sram_q0;
                wire [SRAM_W-1:0]  a_sram_q1;
                reg                valid_a_d;
                reg                odd_a_d;
                reg [SUB_BITS-1:0] sub_a_d;

                wire [SRAM_W-1:0] a_wr_word_int8;
                wire [SRAM_W-1:0] a_wr_word_int4_lo;
                wire [SRAM_W-1:0] a_wr_word_int4_hi;
                genvar s;
                for (s = 0; s < SLICES_PER_BEAT; s = s + 1) begin : gen_a_pack
                    assign a_wr_word_int8[s*8 +: 8]    = a_wr_data[(s * N_ARR + r) * 8 +: 8];
                    assign a_wr_word_int4_lo[s*8 +: 8] = a_int4_unpacked[(s * N_ARR + r) * 8 +: 8];
                    assign a_wr_word_int4_hi[s*8 +: 8] = a_int4_unpacked[((s + SLICES_PER_BEAT) * N_ARR + r) * 8 +: 8];
                end

                wire [31:0] wr_a_half_32 = a_wr_int4 ? {16'd0, a_wr_beat_idx} : {17'd0, a_wr_beat_idx[15:1]};
                wire        _unused_wah  = &{1'b0, wr_a_half_32};
                wire [HALF_ADDR_W-1:0] wr_a_half_idx = wr_a_half_32[HALF_ADDR_W-1:0];
                wire [HALF_ADDR_W:0]   a_wr_addr     = {a_wr_bank, wr_a_half_idx};
                wire                   a_wr_en_0     = a_wr_en && (wr_a_half_32 < BEATS_HALF) && (a_wr_int4 || !a_wr_beat_idx[0]);
                wire                   a_wr_en_1     = a_wr_en && (wr_a_half_32 < BEATS_HALF) && (a_wr_int4 ||  a_wr_beat_idx[0]);
                wire [SRAM_W-1:0]      a_wr_d_0      = a_wr_int4 ? a_wr_word_int4_lo : a_wr_word_int8;
                wire [SRAM_W-1:0]      a_wr_d_1      = a_wr_int4 ? a_wr_word_int4_hi : a_wr_word_int8;

                wire signed [31:0]     k_a       = $signed({16'd0, t_step}) - r;
                wire                   valid_a   = rd_en && (r < {16'd0, m_rows}) && (k_a >= 0) && (k_a < $signed({16'd0, k_len}));
                wire [31:0]            k_a_u     = valid_a ? k_a[31:0] : 32'd0;
                wire [31:0]            k_a_div   = k_a_u / SLICES_PER_BEAT;
                wire [31:0]            k_a_mod   = k_a_u % SLICES_PER_BEAT;
                wire [31:0]            rd_a_half_32 = {1'b0, k_a_div[31:1]};
                wire                   _unused_ka = &{1'b0, k_a_div, k_a_mod, rd_a_half_32};
                wire [HALF_ADDR_W-1:0] rd_half_a = rd_a_half_32[HALF_ADDR_W-1:0];
                wire                   rd_odd_a  = k_a_div[0];
                wire [SUB_BITS-1:0]    rd_sub_a  = k_a_mod[SUB_BITS-1:0];
                wire [HALF_ADDR_W:0]   a_rd_addr = {a_rd_bank, rd_half_a};

                wire a_par_err0, a_par_err1;
                wire _unused_apar = a_par_err0 | a_par_err1;
                sram_dp #(
                    .DEPTH        (B_SUB_DEPTH),
                    .DATA_W       (SRAM_W),
                    .ADDR_W       (HALF_ADDR_W + 1),
                    .SRAM_LATENCY (SRAM_LATENCY),
                    .BYTE_WE      (0)
                ) u_a_sram_0 (
                    .clk        (clk),
                    .wr_en      (a_wr_en_0),
                    .wr_be      (1'b1),
                    .wr_addr    (a_wr_addr),
                    .wr_data    (a_wr_d_0),
                    .rd_en      (valid_a),
                    .rd_addr    (a_rd_addr),
                    .rd_data    (a_sram_q0),
                    .err_inject (1'b0),
                    .err_parity (a_par_err0)
                );

                sram_dp #(
                    .DEPTH        (B_SUB_DEPTH),
                    .DATA_W       (SRAM_W),
                    .ADDR_W       (HALF_ADDR_W + 1),
                    .SRAM_LATENCY (SRAM_LATENCY),
                    .BYTE_WE      (0)
                ) u_a_sram_1 (
                    .clk        (clk),
                    .wr_en      (a_wr_en_1),
                    .wr_be      (1'b1),
                    .wr_addr    (a_wr_addr),
                    .wr_data    (a_wr_d_1),
                    .rd_en      (valid_a),
                    .rd_addr    (a_rd_addr),
                    .rd_data    (a_sram_q1),
                    .err_inject (1'b0),
                    .err_parity (a_par_err1)
                );

                if (SRAM_LATENCY <= 1) begin : gen_a_d1
                    always @(posedge clk or negedge rst_n) begin
                        if (!rst_n) begin
                            valid_a_d <= 1'b0;
                            odd_a_d   <= 1'b0;
                            sub_a_d   <= {SUB_BITS{1'b0}};
                        end else begin
                            valid_a_d <= valid_a;
                            odd_a_d   <= rd_odd_a;
                            sub_a_d   <= rd_sub_a;
                        end
                    end
                end else begin : gen_a_d2
                    reg                valid_a_d0;
                    reg                odd_a_d0;
                    reg [SUB_BITS-1:0] sub_a_d0;
                    always @(posedge clk or negedge rst_n) begin
                        if (!rst_n) begin
                            valid_a_d0 <= 1'b0;
                            odd_a_d0   <= 1'b0;
                            sub_a_d0   <= {SUB_BITS{1'b0}};
                            valid_a_d  <= 1'b0;
                            odd_a_d    <= 1'b0;
                            sub_a_d    <= {SUB_BITS{1'b0}};
                        end else begin
                            valid_a_d0 <= valid_a;
                            odd_a_d0   <= rd_odd_a;
                            sub_a_d0   <= rd_sub_a;
                            valid_a_d  <= valid_a_d0;
                            odd_a_d    <= odd_a_d0;
                            sub_a_d    <= sub_a_d0;
                        end
                    end
                end

                wire [SRAM_W-1:0] a_word_mux = odd_a_d ? a_sram_q1 : a_sram_q0;
                if (SLICES_PER_BEAT == 1) begin : gen_a_1slice
                    assign a_row_out[r*8 +: 8] = valid_a_d ? a_word_mux[7:0] : 8'sd0;
                end else begin : gen_a_nslice
                    assign a_row_out[r*8 +: 8] = valid_a_d ? a_word_mux[sub_a_d*8 +: 8] : 8'sd0;
                end
            end

            for (c = 0; c < N_ARR; c = c + 1) begin : gen_b_bank
                // Two sub-banks (even/odd beat) allow 1-cycle writes of 2x slices in INT4 mode
                wire [SRAM_W-1:0]  b_sram_q0;
                wire [SRAM_W-1:0]  b_sram_q1;
                reg                valid_b_d;
                reg                odd_b_d;
                reg [SUB_BITS-1:0] sub_b_d;

                wire [SRAM_W-1:0] b_wr_word_int8;
                wire [SRAM_W-1:0] b_wr_word_int4_lo;
                wire [SRAM_W-1:0] b_wr_word_int4_hi;
                genvar s;
                for (s = 0; s < SLICES_PER_BEAT; s = s + 1) begin : gen_b_pack
                    assign b_wr_word_int8[s*8 +: 8]    = b_wr_data[(s * N_ARR + c) * 8 +: 8];
                    assign b_wr_word_int4_lo[s*8 +: 8] = b_int4_unpacked[(s * N_ARR + c) * 8 +: 8];
                    assign b_wr_word_int4_hi[s*8 +: 8] = b_int4_unpacked[((s + SLICES_PER_BEAT) * N_ARR + c) * 8 +: 8];
                end

                wire [31:0] wr_half_32 = b_wr_int4 ? {16'd0, b_wr_beat_idx} : {17'd0, b_wr_beat_idx[15:1]};
                wire        _unused_wh = &{1'b0, wr_half_32};
                wire [HALF_ADDR_W-1:0] wr_half_idx = wr_half_32[HALF_ADDR_W-1:0];
                wire [HALF_ADDR_W:0]   b_wr_addr   = {b_wr_bank, wr_half_idx};
                wire                   wr_en_0     = b_wr_en && (wr_half_32 < BEATS_HALF) && (b_wr_int4 || !b_wr_beat_idx[0]);
                wire                   wr_en_1     = b_wr_en && (wr_half_32 < BEATS_HALF) && (b_wr_int4 ||  b_wr_beat_idx[0]);
                wire [SRAM_W-1:0]      wr_d_0      = b_wr_int4 ? b_wr_word_int4_lo : b_wr_word_int8;
                wire [SRAM_W-1:0]      wr_d_1      = b_wr_int4 ? b_wr_word_int4_hi : b_wr_word_int8;

                wire signed [31:0]     k_b       = $signed({16'd0, t_step}) - c;
                wire                   valid_b   = rd_en && (c < {16'd0, n_cols}) && (k_b >= 0) && (k_b < $signed({16'd0, k_len}));
                wire [31:0]            k_b_u     = valid_b ? k_b[31:0] : 32'd0;
                wire [31:0]            k_b_div   = k_b_u / SLICES_PER_BEAT;
                wire [31:0]            k_b_mod   = k_b_u % SLICES_PER_BEAT;
                wire [31:0]            rd_half_32 = {1'b0, k_b_div[31:1]};
                wire                   _unused_kb = &{1'b0, k_b_div, k_b_mod, rd_half_32};
                wire [HALF_ADDR_W-1:0] rd_half_b = rd_half_32[HALF_ADDR_W-1:0];
                wire                   rd_odd_b  = k_b_div[0];
                wire [SUB_BITS-1:0]    rd_sub_b  = k_b_mod[SUB_BITS-1:0];
                wire [HALF_ADDR_W:0]   b_rd_addr = {b_rd_bank, rd_half_b};

                wire b_par_err0, b_par_err1;
                wire _unused_bpar = b_par_err0 | b_par_err1;
                sram_dp #(
                    .DEPTH        (B_SUB_DEPTH),
                    .DATA_W       (SRAM_W),
                    .ADDR_W       (HALF_ADDR_W + 1),
                    .SRAM_LATENCY (SRAM_LATENCY),
                    .BYTE_WE      (0)
                ) u_b_sram_0 (
                    .clk        (clk),
                    .wr_en      (wr_en_0),
                    .wr_be      (1'b1),
                    .wr_addr    (b_wr_addr),
                    .wr_data    (wr_d_0),
                    .rd_en      (valid_b),
                    .rd_addr    (b_rd_addr),
                    .rd_data    (b_sram_q0),
                    .err_inject (1'b0),
                    .err_parity (b_par_err0)
                );

                sram_dp #(
                    .DEPTH        (B_SUB_DEPTH),
                    .DATA_W       (SRAM_W),
                    .ADDR_W       (HALF_ADDR_W + 1),
                    .SRAM_LATENCY (SRAM_LATENCY),
                    .BYTE_WE      (0)
                ) u_b_sram_1 (
                    .clk        (clk),
                    .wr_en      (wr_en_1),
                    .wr_be      (1'b1),
                    .wr_addr    (b_wr_addr),
                    .wr_data    (wr_d_1),
                    .rd_en      (valid_b),
                    .rd_addr    (b_rd_addr),
                    .rd_data    (b_sram_q1),
                    .err_inject (1'b0),
                    .err_parity (b_par_err1)
                );

                if (SRAM_LATENCY <= 1) begin : gen_b_d1
                    always @(posedge clk or negedge rst_n) begin
                        if (!rst_n) begin
                            valid_b_d <= 1'b0;
                            odd_b_d   <= 1'b0;
                            sub_b_d   <= {SUB_BITS{1'b0}};
                        end else begin
                            valid_b_d <= valid_b;
                            odd_b_d   <= rd_odd_b;
                            sub_b_d   <= rd_sub_b;
                        end
                    end
                end else begin : gen_b_d2
                    reg                valid_b_d0;
                    reg                odd_b_d0;
                    reg [SUB_BITS-1:0] sub_b_d0;
                    always @(posedge clk or negedge rst_n) begin
                        if (!rst_n) begin
                            valid_b_d0 <= 1'b0;
                            odd_b_d0   <= 1'b0;
                            sub_b_d0   <= {SUB_BITS{1'b0}};
                            valid_b_d  <= 1'b0;
                            odd_b_d    <= 1'b0;
                            sub_b_d    <= {SUB_BITS{1'b0}};
                        end else begin
                            valid_b_d0 <= valid_b;
                            odd_b_d0   <= rd_odd_b;
                            sub_b_d0   <= rd_sub_b;
                            valid_b_d  <= valid_b_d0;
                            odd_b_d    <= odd_b_d0;
                            sub_b_d    <= sub_b_d0;
                        end
                    end
                end

                wire [SRAM_W-1:0] b_word_mux = odd_b_d ? b_sram_q1 : b_sram_q0;
                if (SLICES_PER_BEAT == 1) begin : gen_b_1slice
                    assign b_col_out[c*8 +: 8] = valid_b_d ? b_word_mux[7:0] : 8'sd0;
                end else begin : gen_b_nslice
                    assign b_col_out[c*8 +: 8] = valid_b_d ? b_word_mux[sub_b_d*8 +: 8] : 8'sd0;
                end
            end
        end else begin : gen_narrow_sram
            // BW_BYTES_PER_CYCLE < N_ARR: multiple beats per k-slice (INT4 halves beats/slice)
            localparam integer SRAM_DEPTH = 2 * MAX_K;

            for (r = 0; r < N_ARR; r = r + 1) begin : gen_a_bank_narrow
                localparam integer MY_SUB_INT8 = r / BW_BYTES_PER_CYCLE;
                localparam integer MY_OFF_INT8 = r % BW_BYTES_PER_CYCLE;
                localparam integer MY_SUB_INT4 = r / (2 * BW_BYTES_PER_CYCLE);
                localparam integer MY_OFF_INT4 = r % (2 * BW_BYTES_PER_CYCLE);

                wire [7:0] a_sram_q;
                reg        valid_a_d;

                wire               a_sub_match = a_wr_int4 ? ({16'd0, a_wr_sub_beat} == MY_SUB_INT4)
                                                           : ({16'd0, a_wr_sub_beat} == MY_SUB_INT8);
                wire               row_wr_en   = a_wr_en && a_sub_match && ({16'd0, a_wr_k_base} < MAX_K);
                wire [7:0]         row_wr_d    = a_wr_int4 ? a_int4_unpacked[MY_OFF_INT4*8 +: 8]
                                                           : a_wr_data[MY_OFF_INT8*8 +: 8];
                wire signed [31:0] k_a       = $signed({16'd0, t_step}) - r;
                wire               valid_a   = rd_en && (r < {16'd0, m_rows}) && (k_a >= 0) && (k_a < $signed({16'd0, k_len}));
                wire [K_ADDR_W-1:0] rd_k_a   = valid_a ? k_a[K_ADDR_W-1:0] : {K_ADDR_W{1'b0}};
                wire [K_ADDR_W:0]  a_wr_addr = {a_wr_bank, a_wr_k_base[K_ADDR_W-1:0]};
                wire [K_ADDR_W:0]  a_rd_addr = {a_rd_bank, rd_k_a};

                wire an_par_err;
                wire _unused_anpar = an_par_err;
                sram_dp #(
                    .DEPTH        (SRAM_DEPTH),
                    .DATA_W       (8),
                    .ADDR_W       (K_ADDR_W + 1),
                    .SRAM_LATENCY (SRAM_LATENCY),
                    .BYTE_WE      (0)
                ) u_a_sram_narrow (
                    .clk        (clk),
                    .wr_en      (row_wr_en),
                    .wr_be      (1'b1),
                    .wr_addr    (a_wr_addr),
                    .wr_data    (row_wr_d),
                    .rd_en      (valid_a),
                    .rd_addr    (a_rd_addr),
                    .rd_data    (a_sram_q),
                    .err_inject (1'b0),
                    .err_parity (an_par_err)
                );

                if (SRAM_LATENCY <= 1) begin : gen_an_d1
                    always @(posedge clk or negedge rst_n) begin
                        if (!rst_n) begin
                            valid_a_d <= 1'b0;
                        end else begin
                            valid_a_d <= valid_a;
                        end
                    end
                end else begin : gen_an_d2
                    reg valid_a_d0;
                    always @(posedge clk or negedge rst_n) begin
                        if (!rst_n) begin
                            valid_a_d0 <= 1'b0;
                            valid_a_d  <= 1'b0;
                        end else begin
                            valid_a_d0 <= valid_a;
                            valid_a_d  <= valid_a_d0;
                        end
                    end
                end

                assign a_row_out[r*8 +: 8] = valid_a_d ? a_sram_q : 8'sd0;
            end

            for (c = 0; c < N_ARR; c = c + 1) begin : gen_b_bank_narrow
                localparam integer MY_SUB_INT8  = c / BW_BYTES_PER_CYCLE;
                localparam integer MY_OFF_INT8  = c % BW_BYTES_PER_CYCLE;
                localparam integer MY_SUB_INT4  = c / (2 * BW_BYTES_PER_CYCLE);
                localparam integer MY_OFF_INT4  = c % (2 * BW_BYTES_PER_CYCLE);

                wire [7:0] b_sram_q;
                reg        valid_b_d;

                wire               sub_match = b_wr_int4 ? ({16'd0, b_wr_sub_beat} == MY_SUB_INT4)
                                                         : ({16'd0, b_wr_sub_beat} == MY_SUB_INT8);
                wire               col_wr_en = b_wr_en && sub_match && ({16'd0, b_wr_k_base} < MAX_K);
                wire [7:0]         col_wr_d  = b_wr_int4 ? b_int4_unpacked[MY_OFF_INT4*8 +: 8]
                                                         : b_wr_data[MY_OFF_INT8*8 +: 8];
                wire signed [31:0] k_b       = $signed({16'd0, t_step}) - c;
                wire               valid_b   = rd_en && (c < {16'd0, n_cols}) && (k_b >= 0) && (k_b < $signed({16'd0, k_len}));
                wire [K_ADDR_W-1:0] rd_k_b   = valid_b ? k_b[K_ADDR_W-1:0] : {K_ADDR_W{1'b0}};
                wire [K_ADDR_W:0]  b_wr_addr = {b_wr_bank, b_wr_k_base[K_ADDR_W-1:0]};
                wire [K_ADDR_W:0]  b_rd_addr = {b_rd_bank, rd_k_b};

                wire bn_par_err;
                wire _unused_bnpar = bn_par_err;
                sram_dp #(
                    .DEPTH        (SRAM_DEPTH),
                    .DATA_W       (8),
                    .ADDR_W       (K_ADDR_W + 1),
                    .SRAM_LATENCY (SRAM_LATENCY),
                    .BYTE_WE      (0)
                ) u_b_sram_narrow (
                    .clk        (clk),
                    .wr_en      (col_wr_en),
                    .wr_be      (1'b1),
                    .wr_addr    (b_wr_addr),
                    .wr_data    (col_wr_d),
                    .rd_en      (valid_b),
                    .rd_addr    (b_rd_addr),
                    .rd_data    (b_sram_q),
                    .err_inject (1'b0),
                    .err_parity (bn_par_err)
                );

                if (SRAM_LATENCY <= 1) begin : gen_bn_d1
                    always @(posedge clk or negedge rst_n) begin
                        if (!rst_n) begin
                            valid_b_d <= 1'b0;
                        end else begin
                            valid_b_d <= valid_b;
                        end
                    end
                end else begin : gen_bn_d2
                    reg valid_b_d0;
                    always @(posedge clk or negedge rst_n) begin
                        if (!rst_n) begin
                            valid_b_d0 <= 1'b0;
                            valid_b_d  <= 1'b0;
                        end else begin
                            valid_b_d0 <= valid_b;
                            valid_b_d  <= valid_b_d0;
                        end
                    end
                end

                assign b_col_out[c*8 +: 8] = valid_b_d ? b_sram_q : 8'sd0;
            end
        end
    endgenerate

    // Ping-pong Output buffer: 2 banks x N_ARR rows x (N_ARR * ACC_W) bits (#1 + #2 row readout)
    localparam integer ROW_BITS   = N_ARR * ACC_W;
    localparam integer ROW_ADDR_W = (N_ARR > 1) ? $clog2(N_ARR) : 1;
    reg [ROW_BITS-1:0] c_mem_row [0:2*N_ARR-1];
    reg signed [7:0]   q_mem     [0:N_ARR*N_ARR-1];

    integer rr;
    always @(posedge clk) begin
        if (c_capture_en) begin
            for (rr = 0; rr < N_ARR; rr = rr + 1) begin
                c_mem_row[{c_wr_bank, rr[ROW_ADDR_W-1:0]}] <= c_in[rr*ROW_BITS +: ROW_BITS];
            end
        end
        if (rq_wr_en && ({16'd0, rq_wr_idx} < N_ARR * N_ARR)) begin
            q_mem[{16'd0, rq_wr_idx}] <= rq_q_data;
        end
    end

    // Requant row-by-row read mux (N:1 row mux followed by N:1 col mux, #2)
    wire [31:0]           rq_row_32  = {16'd0, rq_rd_idx} / N_ARR;
    wire [31:0]           rq_col_32  = {16'd0, rq_rd_idx} % N_ARR;
    wire [ROW_ADDR_W-1:0] rq_row_idx = rq_row_32[ROW_ADDR_W-1:0];
    wire [ROW_ADDR_W-1:0] rq_col_idx = rq_col_32[ROW_ADDR_W-1:0];
    wire [ROW_BITS-1:0]   rq_row_vec = c_mem_row[{c_drn_bank, rq_row_idx}];
    wire                  _unused_rc = &{1'b0, rq_row_32, rq_col_32};

    always @(*) begin
        if ({16'd0, rq_rd_idx} < N_ARR * N_ARR) begin
            rq_c_data = $signed(rq_row_vec[rq_col_idx*ACC_W +: ACC_W]);
        end else begin
            rq_c_data = {ACC_W{1'b0}};
        end
    end

    // Output buffer drain read (sign-extended 32-bit INT32 words or packed INT8 bytes)
    integer w, b;
    reg [31:0]           drn_elem_idx;
    reg [31:0]           drn_row_32;
    reg [31:0]           drn_col_32;
    reg [ROW_BITS-1:0]   drn_row_vec;
    reg signed [ACC_W-1:0] c_drain_word;
    wire _unused_drn_rc = &{1'b0, drn_row_32, drn_col_32};
    always @(*) begin
        c_rd_data    = {(BW_BYTES_PER_CYCLE*8){1'b0}};
        c_drain_word = {ACC_W{1'b0}};
        drn_elem_idx = 32'd0;
        drn_row_32   = 32'd0;
        drn_col_32   = 32'd0;
        drn_row_vec  = {ROW_BITS{1'b0}};
        if (drain_requant_en) begin
            for (b = 0; b < BW_BYTES_PER_CYCLE; b = b + 1) begin
                if ({16'd0, c_rd_idx} + b < N_ARR * N_ARR) begin
                    c_rd_data[b*8 +: 8] = q_mem[{16'd0, c_rd_idx} + b];
                end
            end
        end else begin
            for (w = 0; w < WORDS_PER_BEAT; w = w + 1) begin
                drn_elem_idx = {16'd0, c_rd_idx} + w;
                if (drn_elem_idx < N_ARR * N_ARR) begin
                    drn_row_32   = drn_elem_idx / N_ARR;
                    drn_col_32   = drn_elem_idx % N_ARR;
                    drn_row_vec  = c_mem_row[{c_drn_bank, drn_row_32[ROW_ADDR_W-1:0]}];
                    c_drain_word = $signed(drn_row_vec[drn_col_32[ROW_ADDR_W-1:0]*ACC_W +: ACC_W]);
                    c_rd_data[w*32 +: 32] = {{(32-ACC_W){c_drain_word[ACC_W-1]}}, c_drain_word};
                end
            end
        end
    end

    // #18: Row-sum (sum A) and Column-sum (sum B) accumulators for asymmetric zero-point
    genvar si;
    generate
        for (si = 0; si < N_ARR; si = si + 1) begin : gen_rc_sums
            reg signed [31:0] r_sum_q;
            reg signed [31:0] c_sum_q;
            wire signed [7:0]  a_elem = $signed(a_row_out[si*8 +: 8]);
            wire signed [7:0]  b_elem = $signed(b_col_out[si*8 +: 8]);
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    r_sum_q <= 32'sd0;
                    c_sum_q <= 32'sd0;
                end else if (sum_clr) begin
                    r_sum_q <= 32'sd0;
                    c_sum_q <= 32'sd0;
                end else if (sum_en) begin
                    r_sum_q <= r_sum_q + {{24{a_elem[7]}}, a_elem};
                    c_sum_q <= c_sum_q + {{24{b_elem[7]}}, b_elem};
                end
            end
            assign row_sums[si*32 +: 32] = r_sum_q;
            assign col_sums[si*32 +: 32] = c_sum_q;
        end
    endgenerate

endmodule
