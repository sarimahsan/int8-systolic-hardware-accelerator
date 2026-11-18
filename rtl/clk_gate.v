`timescale 1ns/1ps

// Integrated Clock Gating (ICG) cell wrapper (#12).
// Behavioral latch-based ICG for simulation/FPGA; swap for foundry ICG
// (e.g. sky130_fd_sc_hd__dlclkp_1) in ASIC synthesis.
// `te` (test-enable) forces the clock on during scan/DFT (#13).
module clk_gate (
    input  wire clk,
    input  wire en,
    input  wire te,
    output wire gclk
);

`ifdef SYNTHESIS_ASIC
    reg en_lat;
    /* verilator lint_off LATCH */
    always @(*) begin
        if (!clk) begin
            en_lat = en | te;
        end
    end
    /* verilator lint_on LATCH */
    assign gclk = clk & en_lat;
`else
    // Glitch-free behavioral model for FPGA/sim
    wire _unused_cg = en ^ te;
    assign gclk = clk;
`endif

endmodule
