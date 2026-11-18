`timescale 1ns/1ps

// Clock-Domain Crossing Primitives (#29).
// - cdc_bit_sync: 2-FF single-bit synchronizer
// - cdc_fifo: Gray-code pointer asynchronous FIFO for multi-bit bus crossings

/* verilator lint_off DECLFILENAME */
module cdc_bit_sync (
    input  wire clk,
    input  wire rst_n,
    input  wire d_in,
    output wire d_out
);
    reg [1:0] sync_ff;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sync_ff <= 2'b00;
        end else begin
            sync_ff <= {sync_ff[0], d_in};
        end
    end
    assign d_out = sync_ff[1];
endmodule

module cdc_fifo #(
    parameter integer DATA_W = 64,
    parameter integer ADDR_W = 4
) (
    input  wire              wr_clk,
    input  wire              wr_rst_n,
    input  wire              wr_en,
    input  wire [DATA_W-1:0] wr_data,
    output wire              wr_full,

    input  wire              rd_clk,
    input  wire              rd_rst_n,
    input  wire              rd_en,
    output reg  [DATA_W-1:0] rd_data,
    output wire              rd_empty
);
    localparam integer DEPTH = 1 << ADDR_W;

    reg [DATA_W-1:0] mem [0:DEPTH-1];
    reg [ADDR_W:0]   wr_bin, wr_gray, wr_gray_r1, wr_gray_r2;
    reg [ADDR_W:0]   rd_bin, rd_gray, rd_gray_w1, rd_gray_w2;

    wire [ADDR_W:0] wr_bin_next  = wr_bin + {{ADDR_W{1'b0}}, (wr_en && !wr_full)};
    wire [ADDR_W:0] wr_gray_next = (wr_bin_next >> 1) ^ wr_bin_next;

    wire [ADDR_W:0] rd_bin_next  = rd_bin + {{ADDR_W{1'b0}}, (rd_en && !rd_empty)};
    wire [ADDR_W:0] rd_gray_next = (rd_bin_next >> 1) ^ rd_bin_next;

    assign wr_full  = (wr_gray_next == {~rd_gray_w2[ADDR_W:ADDR_W-1], rd_gray_w2[ADDR_W-2:0]});
    assign rd_empty = (rd_gray == wr_gray_r2);

    always @(posedge wr_clk or negedge wr_rst_n) begin
        if (!wr_rst_n) begin
            wr_bin     <= {(ADDR_W+1){1'b0}};
            wr_gray    <= {(ADDR_W+1){1'b0}};
            rd_gray_w1 <= {(ADDR_W+1){1'b0}};
            rd_gray_w2 <= {(ADDR_W+1){1'b0}};
        end else begin
            wr_bin     <= wr_bin_next;
            wr_gray    <= wr_gray_next;
            rd_gray_w1 <= rd_gray;
            rd_gray_w2 <= rd_gray_w1;
        end
    end

    always @(posedge wr_clk) begin
        if (wr_en && !wr_full) begin
            mem[wr_bin[ADDR_W-1:0]] <= wr_data;
        end
    end

    always @(posedge rd_clk or negedge rd_rst_n) begin
        if (!rd_rst_n) begin
            rd_bin     <= {(ADDR_W+1){1'b0}};
            rd_gray    <= {(ADDR_W+1){1'b0}};
            wr_gray_r1 <= {(ADDR_W+1){1'b0}};
            wr_gray_r2 <= {(ADDR_W+1){1'b0}};
        end else begin
            rd_bin     <= rd_bin_next;
            rd_gray    <= rd_gray_next;
            wr_gray_r1 <= wr_gray;
            wr_gray_r2 <= wr_gray_r1;
        end
    end

    always @(posedge rd_clk) begin
        if (rd_en && !rd_empty) begin
            rd_data <= mem[rd_bin[ADDR_W-1:0]];
        end
    end

endmodule
