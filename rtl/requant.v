`timescale 1ns/1ps

// 6-stage pipelined Fixed-point INT32 -> INT8 requantization & epilogue unit (#16/#17).
//   Stage 0: INT32 + INT32 bias add
//   Stage 1: Split signed (ACC_W+1) x INT16 multiply into (hi * mul) and (lo_u * mul)
//   Stage 2: Combine (hi << 16) + lo
//   Stage 3: Rounding addition (rnd_mode 0: half-up, 1: half-away-from-zero, 2: half-even)
//   Stage 4: Coarse byte-aligned arithmetic right shift (>> 0,8,16,24,32,40,48)
//   Stage 5: Fine shift (>> 0..7) + out_zp + optional residual + clamp [clamp_lo, clamp_hi]
module requant #(
    parameter integer ACC_W = 32
) (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    in_valid,
    input  wire signed [ACC_W-1:0] c_in,
    input  wire signed [31:0]      bias,
    input  wire signed [15:0]      mul,
    input  wire [5:0]              shift,
    input  wire [1:0]              rnd_mode,
    input  wire signed [7:0]       out_zp,
    input  wire                    res_en,
    input  wire signed [7:0]       res_in,
    input  wire signed [7:0]       clamp_lo,
    input  wire signed [7:0]       clamp_hi,
    input  wire                    sat_cnt_clr,
    output reg                     out_valid,
    output reg  signed [7:0]       q_out,
    output reg  [31:0]             sat_hi_cnt,
    output reg  [31:0]             sat_lo_cnt
);

    // Stage 0 adds 32-bit bias -> 33-bit signed sum (handled in ACC_W+1 bits)
    localparam integer BIAS_W    = (ACC_W >= 32) ? (ACC_W + 1) : 33;
    localparam integer PROD_W    = BIAS_W + 17;
    localparam integer MAX_SHIFT = (PROD_W - 2 > 47) ? 47 : (PROD_W - 2);
    localparam integer HI_W      = BIAS_W - 16;

    // Stage 0: bias add
    reg                       s0_valid;
    reg signed [BIAS_W-1:0]   s0_biased;
    reg signed [15:0]         s0_mul;
    reg [5:0]                 s0_shift;
    reg [1:0]                 s0_rnd_mode;
    reg signed [7:0]          s0_out_zp;
    reg                       s0_res_en;
    reg signed [7:0]          s0_res_in;

    // Stage 1: split multiply (lo 16-bit unsigned * mul, hi signed * mul)
    reg                       s1_valid;
    reg signed [32:0]         s1_prod_lo;
    reg signed [HI_W+15:0]    s1_prod_hi;
    reg [5:0]                 s1_shift;
    reg [1:0]                 s1_rnd_mode;
    reg signed [7:0]          s1_out_zp;
    reg                       s1_res_en;
    reg signed [7:0]          s1_res_in;

    // Stage 2: combine partial products
    reg                       s2_valid;
    reg signed [PROD_W-1:0]   s2_prod;
    reg [5:0]                 s2_shift;
    reg [1:0]                 s2_rnd_mode;
    reg signed [7:0]          s2_out_zp;
    reg                       s2_res_en;
    reg signed [7:0]          s2_res_in;

    // Stage 3: rounding constant + addition (R1: shift==0 -> 0; R2: rnd_mode 0/1/2)
    wire signed [PROD_W-1:0] half_val = {{(PROD_W-1){1'b0}}, 1'b1} <<< (s2_shift - 6'd1);
    wire                     tie_bit  = s2_prod[s2_shift];
    reg  signed [PROD_W-1:0] round_const;
    always @(*) begin
        if (s2_shift == 6'd0) begin
            round_const = {PROD_W{1'b0}};
        end else begin
            case (s2_rnd_mode)
                2'd1:    round_const = s2_prod[PROD_W-1] ? (half_val - {{(PROD_W-1){1'b0}}, 1'b1}) : half_val;
                2'd2:    round_const = (half_val - {{(PROD_W-1){1'b0}}, 1'b1}) + {{(PROD_W-1){1'b0}}, tie_bit};
                default: round_const = half_val;
            endcase
        end
    end

    reg                       s3_valid;
    reg signed [PROD_W-1:0]   s3_sum;
    reg [5:0]                 s3_shift;
    reg signed [7:0]          s3_out_zp;
    reg                       s3_res_en;
    reg signed [7:0]          s3_res_in;

    // Stage 4: coarse byte-aligned shift (shift[5:3] * 8)
    reg                       s4_valid;
    reg signed [PROD_W-1:0]   s4_coarse;
    reg [2:0]                 s4_fine_shift;
    reg signed [7:0]          s4_out_zp;
    reg                       s4_res_en;
    reg signed [7:0]          s4_res_in;

    reg signed [PROD_W-1:0]   coarse_next;
    always @(*) begin
        case (s3_shift[5:3])
            3'd0:    coarse_next = s3_sum;
            3'd1:    coarse_next = s3_sum >>> 8;
            3'd2:    coarse_next = s3_sum >>> 16;
            3'd3:    coarse_next = s3_sum >>> 24;
            3'd4:    coarse_next = s3_sum >>> 32;
            3'd5:    coarse_next = s3_sum >>> 40;
            default: coarse_next = s3_sum >>> 48;
        endcase
    end

    // Stage 5: fine shift (0..7) + out_zp + residual
    reg                       s5_valid;
    reg signed [PROD_W-1:0]   s5_rounded;
    wire signed [PROD_W-1:0] zp_ext  = {{(PROD_W-8){s4_out_zp[7]}}, s4_out_zp};
    wire signed [PROD_W-1:0] res_ext = s4_res_en ? {{(PROD_W-8){s4_res_in[7]}}, s4_res_in} : {PROD_W{1'b0}};
    wire signed [PROD_W-1:0] rounded = (s4_coarse >>> s4_fine_shift) + zp_ext + res_ext;

    // Stage 6: configurable clamp + saturation counters
    wire signed [PROD_W-1:0] clamp_hi_ext = {{(PROD_W-8){clamp_hi[7]}}, clamp_hi};
    wire signed [PROD_W-1:0] clamp_lo_ext = {{(PROD_W-8){clamp_lo[7]}}, clamp_lo};
    wire                     hit_hi       = (s5_rounded > clamp_hi_ext);
    wire                     hit_lo       = (s5_rounded < clamp_lo_ext);

    reg signed [7:0] q_clamped;
    always @(*) begin
        if (hit_hi) begin
            q_clamped = clamp_hi;
        end else if (hit_lo) begin
            q_clamped = clamp_lo;
        end else begin
            q_clamped = s5_rounded[7:0];
        end
    end

    // Control/valid bits & saturation counters have async reset; datapath registers do not (R8).
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s0_valid   <= 1'b0;
            s1_valid   <= 1'b0;
            s2_valid   <= 1'b0;
            s3_valid   <= 1'b0;
            s4_valid   <= 1'b0;
            s5_valid   <= 1'b0;
            out_valid  <= 1'b0;
            sat_hi_cnt <= 32'd0;
            sat_lo_cnt <= 32'd0;
        end else begin
            s0_valid  <= in_valid;
            s1_valid  <= s0_valid;
            s2_valid  <= s1_valid;
            s3_valid  <= s2_valid;
            s4_valid  <= s3_valid;
            s5_valid  <= s4_valid;
            out_valid <= s5_valid;

            if (sat_cnt_clr) begin
                sat_hi_cnt <= 32'd0;
                sat_lo_cnt <= 32'd0;
            end else if (s5_valid) begin
                if (hit_hi && (sat_hi_cnt != 32'hFFFF_FFFF)) begin
                    sat_hi_cnt <= sat_hi_cnt + 32'd1;
                end
                if (hit_lo && (sat_lo_cnt != 32'hFFFF_FFFF)) begin
                    sat_lo_cnt <= sat_lo_cnt + 32'd1;
                end
            end
        end
    end

    wire signed [BIAS_W-1:0] c_ext    = {{(BIAS_W-ACC_W){c_in[ACC_W-1]}}, c_in};
    wire signed [BIAS_W-1:0] bias_ext = {{(BIAS_W-32){bias[31]}}, bias};
    wire signed [16:0]       c_lo_u   = $signed({1'b0, s0_biased[15:0]});
    wire signed [HI_W-1:0]   c_hi_s   = $signed(s0_biased[BIAS_W-1:16]);
    wire signed [PROD_W-1:0] lo_ext   = {{(PROD_W-33){s1_prod_lo[32]}}, s1_prod_lo};
    wire signed [PROD_W-1:0] hi_ext   = {{(PROD_W-HI_W-32){s1_prod_hi[HI_W+15]}}, s1_prod_hi, 16'd0};

    always @(posedge clk) begin
        if (in_valid) begin
            s0_biased   <= c_ext + bias_ext;
            s0_mul      <= mul;
            s0_shift    <= (shift > MAX_SHIFT[5:0]) ? MAX_SHIFT[5:0] : shift;
            s0_rnd_mode <= rnd_mode;
            s0_out_zp   <= out_zp;
            s0_res_en   <= res_en;
            s0_res_in   <= res_in;
        end
        if (s0_valid) begin
            s1_prod_lo  <= c_lo_u * $signed(s0_mul);
            s1_prod_hi  <= c_hi_s * $signed(s0_mul);
            s1_shift    <= s0_shift;
            s1_rnd_mode <= s0_rnd_mode;
            s1_out_zp   <= s0_out_zp;
            s1_res_en   <= s0_res_en;
            s1_res_in   <= s0_res_in;
        end
        if (s1_valid) begin
            s2_prod     <= hi_ext + lo_ext;
            s2_shift    <= s1_shift;
            s2_rnd_mode <= s1_rnd_mode;
            s2_out_zp   <= s1_out_zp;
            s2_res_en   <= s1_res_en;
            s2_res_in   <= s1_res_in;
        end
        if (s2_valid) begin
            s3_sum    <= s2_prod + round_const;
            s3_shift  <= s2_shift;
            s3_out_zp <= s2_out_zp;
            s3_res_en <= s2_res_en;
            s3_res_in <= s2_res_in;
        end
        if (s3_valid) begin
            s4_coarse     <= coarse_next;
            s4_fine_shift <= s3_shift[2:0];
            s4_out_zp     <= s3_out_zp;
            s4_res_en     <= s3_res_en;
            s4_res_in     <= s3_res_in;
        end
        if (s4_valid) begin
            s5_rounded <= rounded;
        end
        if (s5_valid) begin
            q_out <= q_clamped;
        end
    end

endmodule
