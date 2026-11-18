`timescale 1ns/1ps

// AXI4-Lite Slave CSR Block (#28) + Observability Snapshot/Trace (#31).
// Register map matches sw/regs.yaml and sw/systolic_regs.h.
module axi_lite_csr #(
    parameter integer ADDR_W = 8
) (
    input  wire              clk,
    input  wire              rst_n,

    // AXI4-Lite Slave Interface
    input  wire [ADDR_W-1:0] s_axi_awaddr,
    input  wire              s_axi_awvalid,
    output reg               s_axi_awready,
    input  wire [31:0]       s_axi_wdata,
    input  wire [3:0]        s_axi_wstrb,
    input  wire              s_axi_wvalid,
    output reg               s_axi_wready,
    output reg  [1:0]        s_axi_bresp,
    output reg               s_axi_bvalid,
    input  wire              s_axi_bready,
    input  wire [ADDR_W-1:0] s_axi_araddr,
    input  wire              s_axi_arvalid,
    output reg               s_axi_arready,
    output reg  [31:0]       s_axi_rdata,
    output reg  [1:0]        s_axi_rresp,
    output reg               s_axi_rvalid,
    input  wire              s_axi_rready,

    // GEMM Sequencer & Core Control Outputs
    output reg               gemm_valid,
    input  wire              gemm_ready,
    output reg  [15:0]       gemm_m,
    output reg  [15:0]       gemm_n,
    output reg  [15:0]       gemm_k,
    output reg               gemm_loop_order,
    output reg               gemm_w_int4,
    output reg               gemm_requant_en,
    output reg  signed [15:0] gemm_requant_mul,
    output reg  [5:0]        gemm_requant_shift,
    output reg  [1:0]        gemm_rnd_mode,
    output reg  [31:0]       addr_a,
    output reg  [31:0]       addr_b,
    output reg  [31:0]       addr_c,
    output reg  [6:0]        err_clr,

    // Core Status & Telemetry Inputs
    input  wire              gemm_busy,
    input  wire              gemm_done,
    input  wire              err_cfg,
    input  wire [6:0]        err_status,
    input  wire [31:0]       total_cycles,
    input  wire [31:0]       compute_cycles,
    input  wire [31:0]       mem_rd_cycles,
    input  wire [31:0]       mem_wr_cycles,
    input  wire [31:0]       mem_stall_cycles,
    input  wire [31:0]       tiles_issued,
    input  wire [31:0]       loads_skipped,

    // Trace probes (#31)
    input  wire              probe_mem_rd_req,
    input  wire              probe_mem_wr_valid,
    input  wire              probe_rd_stall,
    input  wire              probe_wr_stall,

    // Interrupts
    output wire              irq_done,
    output wire              irq_err,
    output wire              irq
);

    reg [1:0]  irq_en;
    reg [1:0]  irq_status;
    reg        done_sticky;
    reg [3:0]  trace_rd_idx;
    reg [31:0] trace_buf [0:15];
    reg [3:0]  trace_wr_ptr;
    reg        perf_snap_valid;
    reg [31:0] snap_total, snap_compute, snap_rd, snap_wr, snap_stall, snap_tiles, snap_skips;

    reg [ADDR_W-1:0] awaddr_hold;
    reg              aw_seen, w_seen;
    wire _unused_wstrb = &{1'b0, s_axi_wstrb, s_axi_araddr[1:0], awaddr_hold[1:0]};

    assign irq_done = irq_status[0] && irq_en[0];
    assign irq_err  = irq_status[1] && irq_en[1];
    assign irq      = irq_done || irq_err;

    wire [31:0] eff_total   = perf_snap_valid ? snap_total   : total_cycles;
    wire [31:0] eff_compute = perf_snap_valid ? snap_compute : compute_cycles;
    wire [31:0] eff_rd      = perf_snap_valid ? snap_rd      : mem_rd_cycles;
    wire [31:0] eff_wr      = perf_snap_valid ? snap_wr      : mem_wr_cycles;
    wire [31:0] eff_stall   = perf_snap_valid ? snap_stall   : mem_stall_cycles;
    wire [31:0] eff_tiles   = perf_snap_valid ? snap_tiles   : tiles_issued;
    wire [31:0] eff_skips   = perf_snap_valid ? snap_skips   : loads_skipped;

    wire wr_fire = aw_seen && w_seen && !s_axi_bvalid;

    integer ti;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s_axi_awready <= 1'b1;
            s_axi_wready  <= 1'b1;
            s_axi_bvalid  <= 1'b0;
            s_axi_bresp   <= 2'b00;
            s_axi_arready <= 1'b1;
            s_axi_rvalid  <= 1'b0;
            s_axi_rresp   <= 2'b00;
            s_axi_rdata   <= 32'd0;
            aw_seen       <= 1'b0;
            w_seen        <= 1'b0;
            awaddr_hold   <= {ADDR_W{1'b0}};

            gemm_valid         <= 1'b0;
            gemm_m             <= 16'd4;
            gemm_n             <= 16'd4;
            gemm_k             <= 16'd4;
            gemm_loop_order    <= 1'b0;
            gemm_w_int4        <= 1'b0;
            gemm_requant_en    <= 1'b0;
            gemm_requant_mul   <= 16'sd1;
            gemm_requant_shift <= 6'd0;
            gemm_rnd_mode      <= 2'd0;
            addr_a             <= 32'd0;
            addr_b             <= 32'd0;
            addr_c             <= 32'd0;
            err_clr            <= 7'd0;

            irq_en             <= 2'b00;
            irq_status         <= 2'b00;
            done_sticky        <= 1'b0;
            trace_rd_idx       <= 4'd0;
            trace_wr_ptr       <= 4'd0;
            perf_snap_valid    <= 1'b0;
            snap_total         <= 32'd0;
            snap_compute       <= 32'd0;
            snap_rd            <= 32'd0;
            snap_wr            <= 32'd0;
            snap_stall         <= 32'd0;
            snap_tiles         <= 32'd0;
            snap_skips         <= 32'd0;
            for (ti = 0; ti < 16; ti = ti + 1) begin
                trace_buf[ti] <= 32'd0;
            end
        end else begin
            // Clear 1-cycle pulses
            err_clr <= 7'd0;
            if (gemm_valid && gemm_ready) begin
                gemm_valid <= 1'b0;
            end

            // Latch interrupts & done
            if (gemm_done) begin
                irq_status[0] <= 1'b1;
                done_sticky   <= 1'b1;
            end
            if (err_cfg) begin
                irq_status[1] <= 1'b1;
            end

            // Circular trace buffer (#31)
            if (gemm_busy || gemm_done) begin
                trace_buf[trace_wr_ptr] <= {total_cycles[15:0], 10'd0,
                                            gemm_done, probe_wr_stall, probe_rd_stall,
                                            probe_mem_wr_valid, probe_mem_rd_req, gemm_busy};
                trace_wr_ptr <= trace_wr_ptr + 4'd1;
            end

            // AXI4-Lite Write channel
            if (s_axi_awvalid && s_axi_awready) begin
                aw_seen       <= 1'b1;
                awaddr_hold   <= s_axi_awaddr;
                s_axi_awready <= 1'b0;
            end
            if (s_axi_wvalid && s_axi_wready) begin
                w_seen       <= 1'b1;
                s_axi_wready <= 1'b0;
            end

            if (wr_fire) begin
                s_axi_bvalid  <= 1'b1;
                s_axi_bresp   <= 2'b00;
                aw_seen       <= 1'b0;
                w_seen        <= 1'b0;
                s_axi_awready <= 1'b1;
                s_axi_wready  <= 1'b1;

                case (awaddr_hold[7:2])
                    6'h00: begin // CTRL (0x00)
                        gemm_loop_order <= s_axi_wdata[1];
                        gemm_w_int4     <= s_axi_wdata[2];
                        gemm_requant_en <= s_axi_wdata[3];
                        gemm_rnd_mode   <= s_axi_wdata[5:4];
                        if (s_axi_wdata[0]) begin
                            gemm_valid  <= 1'b1;
                            done_sticky <= 1'b0;
                        end
                        if (s_axi_wdata[9]) begin
                            perf_snap_valid <= 1'b1;
                            snap_total      <= total_cycles;
                            snap_compute    <= compute_cycles;
                            snap_rd         <= mem_rd_cycles;
                            snap_wr         <= mem_wr_cycles;
                            snap_stall      <= mem_stall_cycles;
                            snap_tiles      <= tiles_issued;
                            snap_skips      <= loads_skipped;
                        end
                        if (s_axi_wdata[10]) begin
                            perf_snap_valid <= 1'b0;
                        end
                    end
                    6'h02: irq_en             <= s_axi_wdata[1:0];       // 0x08
                    6'h03: irq_status         <= irq_status & ~s_axi_wdata[1:0]; // 0x0C W1C
                    6'h04: err_clr            <= s_axi_wdata[6:0];       // 0x10 W1C
                    6'h05: gemm_m             <= s_axi_wdata[15:0];      // 0x14
                    6'h06: gemm_n             <= s_axi_wdata[15:0];      // 0x18
                    6'h07: gemm_k             <= s_axi_wdata[15:0];      // 0x1C
                    6'h08: begin                                         // 0x20 REQUANT_CFG
                        gemm_requant_mul   <= $signed(s_axi_wdata[15:0]);
                        gemm_requant_shift <= s_axi_wdata[21:16];
                    end
                    6'h0A: addr_a             <= s_axi_wdata;            // 0x28
                    6'h0B: addr_b             <= s_axi_wdata;            // 0x2C
                    6'h0C: addr_c             <= s_axi_wdata;            // 0x30
                    6'h18: trace_rd_idx       <= s_axi_wdata[3:0];       // 0x60
                    default: ;
                endcase
            end else if (s_axi_bvalid && s_axi_bready) begin
                s_axi_bvalid <= 1'b0;
            end

            // AXI4-Lite Read channel
            if (s_axi_arvalid && s_axi_arready) begin
                s_axi_rvalid  <= 1'b1;
                s_axi_rresp   <= 2'b00;
                s_axi_arready <= 1'b0;
                case (s_axi_araddr[7:2])
                    6'h00: s_axi_rdata <= {26'd0, gemm_rnd_mode, gemm_requant_en, gemm_w_int4, gemm_loop_order, 1'b0};
                    6'h01: s_axi_rdata <= {28'd0, err_cfg, done_sticky, gemm_ready, gemm_busy};
                    6'h02: s_axi_rdata <= {30'd0, irq_en};
                    6'h03: s_axi_rdata <= {30'd0, irq_status};
                    6'h04: s_axi_rdata <= {25'd0, err_status};
                    6'h05: s_axi_rdata <= {16'd0, gemm_m};
                    6'h06: s_axi_rdata <= {16'd0, gemm_n};
                    6'h07: s_axi_rdata <= {16'd0, gemm_k};
                    6'h08: s_axi_rdata <= {10'd0, gemm_requant_shift, gemm_requant_mul};
                    6'h0A: s_axi_rdata <= addr_a;
                    6'h0B: s_axi_rdata <= addr_b;
                    6'h0C: s_axi_rdata <= addr_c;
                    6'h10: s_axi_rdata <= eff_total;
                    6'h11: s_axi_rdata <= eff_compute;
                    6'h12: s_axi_rdata <= eff_rd;
                    6'h13: s_axi_rdata <= eff_wr;
                    6'h14: s_axi_rdata <= eff_stall;
                    6'h15: s_axi_rdata <= eff_tiles;
                    6'h16: s_axi_rdata <= eff_skips;
                    6'h18: s_axi_rdata <= {28'd0, trace_rd_idx};
                    6'h19: s_axi_rdata <= trace_buf[trace_rd_idx];
                    default: s_axi_rdata <= 32'd0;
                endcase
            end else if (s_axi_rvalid && s_axi_rready) begin
                s_axi_rvalid  <= 1'b0;
                s_axi_arready <= 1'b1;
            end
        end
    end

endmodule
