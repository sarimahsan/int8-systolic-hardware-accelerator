`timescale 1ns/1ps

// Processing Element (PE) for Output-Stationary INT8 Systolic Array.
// Supports:
// - Operand isolation / zero-gating when a_in == 0 or b_in == 0 (#12)
// - Optional 2-stage pipeline (PIPE_PE = 1) for higher ASIC Fmax (#24)
module pe #(
    parameter integer ACC_W   = 32,
    parameter integer PIPE_PE = 0
) (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    clear_acc,
    input  wire                    en,
    input  wire signed [7:0]       a_in,
    input  wire signed [7:0]       b_in,
    output reg  signed [7:0]       a_out,
    output reg  signed [7:0]       b_out,
    output reg  signed [ACC_W-1:0] acc_out
);

    // #12: Operand isolation — gate multiplier inputs when either operand is 0
    wire nz_op = (a_in != 8'sd0) && (b_in != 8'sd0);
    wire signed [7:0]       op_a     = (en && nz_op) ? a_in : 8'sd0;
    wire signed [7:0]       op_b     = (en && nz_op) ? b_in : 8'sd0;
    wire signed [15:0]      prod     = op_a * op_b;
    wire signed [ACC_W-1:0] prod_ext = {{(ACC_W-16){prod[15]}}, prod};

    // Pass-throughs reset on rst_n; accumulator datapath has no async reset (R8), cleared via clear_acc.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            a_out <= 8'sd0;
            b_out <= 8'sd0;
        end else if (en) begin
            a_out <= a_in;
            b_out <= b_in;
        end
    end

    generate
        if (PIPE_PE == 0) begin : gen_pe_1stage
            always @(posedge clk) begin
                if (clear_acc) begin
                    acc_out <= {ACC_W{1'b0}};
                end else if (en && nz_op) begin
                    acc_out <= acc_out + prod_ext;
                end
            end
        end else begin : gen_pe_2stage
            reg                    en_d;
            reg signed [ACC_W-1:0] prod_r;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    en_d <= 1'b0;
                end else begin
                    en_d <= en && nz_op;
                end
            end
            always @(posedge clk) begin
                if (en && nz_op) begin
                    prod_r <= prod_ext;
                end
                if (clear_acc) begin
                    acc_out <= {ACC_W{1'b0}};
                end else if (en_d) begin
                    acc_out <= acc_out + prod_r;
                end
            end
        end
    endgenerate

endmodule
