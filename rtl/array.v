`timescale 1ns/1ps

// Parameterized N x N Output-Stationary INT8 Systolic Array.
// Expects pre-skewed activation inputs on a_row (row r delayed by r cycles)
// and pre-skewed weight inputs on b_col (col c delayed by c cycles).
// Packed port layout:
//   a_row[r*8 +: 8]           -> activation entering left edge of row r
//   b_col[c*8 +: 8]           -> weight entering top edge of col c
//   c_out[(r*N+c)*32 +: 32]   -> INT32 accumulator of PE(r, c)
module array #(
    parameter integer N     = 4,
    parameter integer ACC_W = 32
) (
    input  wire                    clk,
    input  wire                    rst_n,
    input  wire                    clear_acc,
    input  wire                    en,
    input  wire [N*8-1:0]          a_row,
    input  wire [N*8-1:0]          b_col,
    output wire [N*N*ACC_W-1:0]    c_out
);

    // Horizontal activation wires: a_wire[r][c] enters PE(r, c)
    wire signed [7:0] a_wire [0:N-1][0:N];
    // Vertical weight wires: b_wire[r][c] enters PE(r, c)
    wire signed [7:0] b_wire [0:N][0:N-1];

    genvar r, c;
    generate
        for (r = 0; r < N; r = r + 1) begin : gen_row
            assign a_wire[r][0] = $signed(a_row[r*8 +: 8]);
        end

        for (c = 0; c < N; c = c + 1) begin : gen_col
            assign b_wire[0][c] = $signed(b_col[c*8 +: 8]);
        end

        for (r = 0; r < N; r = r + 1) begin : gen_pe_row
            for (c = 0; c < N; c = c + 1) begin : gen_pe_col
                wire signed [ACC_W-1:0] pe_acc;

                pe #(
                    .ACC_W (ACC_W)
                ) u_pe (
                    .clk       (clk),
                    .rst_n     (rst_n),
                    .clear_acc (clear_acc),
                    .en        (en),
                    .a_in      (a_wire[r][c]),
                    .b_in      (b_wire[r][c]),
                    .a_out     (a_wire[r][c+1]),
                    .b_out     (b_wire[r+1][c]),
                    .acc_out   (pe_acc)
                );

                assign c_out[(r * N + c) * ACC_W +: ACC_W] = pe_acc;
            end
        end
    endgenerate

endmodule
