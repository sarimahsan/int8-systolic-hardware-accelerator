`timescale 1ns/1ps

// Registered-output 1-deep skid buffer (full throughput with registered valid/data).
// Breaks combinational paths on ready/valid output ports.
module skid_buf #(
    parameter integer DATA_W = 64
) (
    input  wire              clk,
    input  wire              rst_n,

    // Upstream (core) interface
    input  wire              in_valid,
    output wire              in_ready,
    input  wire [DATA_W-1:0] in_data,

    // Downstream (external memory) interface
    output reg               out_valid,
    input  wire              out_ready,
    output reg  [DATA_W-1:0] out_data,

    output wire              busy
);

    reg              skid_valid;
    reg [DATA_W-1:0] skid_data;

    assign in_ready = !skid_valid;
    assign busy     = out_valid || skid_valid;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid  <= 1'b0;
            skid_valid <= 1'b0;
        end else begin
            if (in_valid && in_ready) begin
                if (!out_valid || out_ready) begin
                    out_valid <= 1'b1;
                end else begin
                    skid_valid <= 1'b1;
                end
            end else if (out_valid && out_ready) begin
                if (skid_valid) begin
                    out_valid  <= 1'b1;
                    skid_valid <= 1'b0;
                end else begin
                    out_valid <= 1'b0;
                end
            end
        end
    end

    // Datapath payload registers (no async reset, R8)
    always @(posedge clk) begin
        if (in_valid && in_ready) begin
            if (!out_valid || out_ready) begin
                out_data <= in_data;
            end else begin
                skid_data <= in_data;
            end
        end else if (out_valid && out_ready && skid_valid) begin
            out_data <= skid_data;
        end
    end

`ifdef ASSERT_ON
    reg              prev_out_valid_chk;
    reg              prev_out_ready_chk;
    reg [DATA_W-1:0] prev_out_data_chk;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            prev_out_valid_chk <= 1'b0;
            prev_out_ready_chk <= 1'b0;
            prev_out_data_chk  <= {DATA_W{1'b0}};
        end else begin
            if (prev_out_valid_chk && !prev_out_ready_chk) begin
                if (!out_valid) begin
                    $error("Handshake error: out_valid dropped while !out_ready");
                end
                if (out_data !== prev_out_data_chk) begin
                    $error("Handshake error: out_data changed while out_valid && !out_ready");
                end
            end
            prev_out_valid_chk <= out_valid;
            prev_out_ready_chk <= out_ready;
            prev_out_data_chk  <= out_data;
        end
    end
`endif

endmodule
