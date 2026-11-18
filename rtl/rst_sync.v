`timescale 1ns/1ps

// Async-assert, sync-deassert 2-FF reset synchronizer (#12 / #29).
module rst_sync (
    input  wire clk,
    input  wire async_rst_n,
    output wire sync_rst_n
);
    reg [1:0] rst_ff;
    always @(posedge clk or negedge async_rst_n) begin
        if (!async_rst_n) begin
            rst_ff <= 2'b00;
        end else begin
            rst_ff <= {rst_ff[0], 1'b1};
        end
    end
    assign sync_rst_n = rst_ff[1];
endmodule
