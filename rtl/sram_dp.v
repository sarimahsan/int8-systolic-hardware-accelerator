`timescale 1ns/1ps

// Explicit 1W1R Dual-Port Synchronous SRAM Wrapper.
// Behavioral model for simulation and FPGA BRAM inference; swap in an
// OpenRAM / Sky130 / foundry macro here for ASIC signoff.
//
// Macro-availability note (OpenRAM Sky130 typical depths x widths):
//   256x8, 256x16, 256x32, 512x8, 512x16, 512x32, 1024x32
// Choose MAX_K and SLICES_PER_BEAT so 2*BEATS_PER_K <= 512 or 1024.
module sram_dp #(
    parameter integer DEPTH        = 256,
    parameter integer DATA_W       = 8,
    parameter integer ADDR_W       = (DEPTH > 1) ? $clog2(DEPTH) : 1,
    parameter integer SRAM_LATENCY = 1,
    parameter integer BYTE_WE      = 0,
    parameter integer PARITY_EN    = 0  // #15: 1 bit/byte even parity
) (
    input  wire                                       clk,
    // Write port
    input  wire                                       wr_en,
    input  wire [((BYTE_WE != 0) ? (DATA_W/8) : 1)-1:0] wr_be,
    input  wire [ADDR_W-1:0]                          wr_addr,
    input  wire [DATA_W-1:0]                          wr_data,
    // Read port
    input  wire                                       rd_en,
    input  wire [ADDR_W-1:0]                          rd_addr,
    output wire [DATA_W-1:0]                          rd_data,
    // #15: Parity fault injection & error flag
    input  wire                                       err_inject,
    output wire                                       err_parity
);

    localparam integer BE_W   = (BYTE_WE != 0) ? (DATA_W / 8) : 1;
    localparam integer PAR_W  = (DATA_W >= 8) ? (DATA_W / 8) : 1;

    reg [DATA_W-1:0] mem [0:DEPTH-1];
    reg [DATA_W-1:0] rd_q;

    integer b;
    always @(posedge clk) begin
        if (wr_en) begin
            if (BYTE_WE != 0) begin
                for (b = 0; b < BE_W; b = b + 1) begin
                    if (wr_be[b]) begin
                        mem[wr_addr][b*8 +: 8] <= wr_data[b*8 +: 8];
                    end
                end
            end else begin
                mem[wr_addr] <= wr_data;
            end
        end
        if (rd_en) begin
            rd_q <= mem[rd_addr];
        end
    end

    generate
        if (SRAM_LATENCY <= 1) begin : gen_lat1
            assign rd_data = rd_q;
        end else begin : gen_lat2
            reg [DATA_W-1:0] rd_q2;
            always @(posedge clk) begin
                rd_q2 <= rd_q;
            end
            assign rd_data = rd_q2;
        end

        if (PARITY_EN != 0) begin : gen_parity
            reg [PAR_W-1:0] p_mem [0:DEPTH-1];
            reg [PAR_W-1:0] p_q;
            reg             rd_en_d;
            wire [PAR_W-1:0] wr_par;
            wire [PAR_W-1:0] rd_par_chk;

            genvar pb;
            for (pb = 0; pb < PAR_W; pb = pb + 1) begin : gen_pb
                assign wr_par[pb]     = (^wr_data[pb*8 +: 8]) ^ (err_inject && (pb == 0));
                assign rd_par_chk[pb] = (^rd_q[pb*8 +: 8]) ^ p_q[pb];
            end

            always @(posedge clk) begin
                if (wr_en) begin
                    p_mem[wr_addr] <= wr_par;
                end
                if (rd_en) begin
                    p_q <= p_mem[rd_addr];
                end
                rd_en_d <= rd_en;
            end
            assign err_parity = rd_en_d && (|rd_par_chk);
        end else begin : gen_no_parity
            wire _unused_par = err_inject;
            assign err_parity = 1'b0;
        end
    endgenerate

endmodule
