`timescale 1ns/1ps

// SoC-ready Top Wrapper (#28 / #29 / #31).
// Exposes standard AXI4-Lite Slave CSR, AXI4 Master DMA, and Interrupt outputs.
module soc_top #(
    parameter integer N_ARR              = 4,
    parameter integer MAX_K              = 256,
    parameter integer BW_BYTES_PER_CYCLE = 8,
    parameter integer ACC_W              = 32,
    parameter integer IDX_W              = 16,
    parameter integer WD_CYCLES          = 65536,
    parameter integer SRAM_LATENCY       = 1,
    parameter integer FIFO_DEPTH         = 8
) (
    input  wire                              clk,
    input  wire                              rst_n,

    // AXI4-Lite Slave CSR Port
    input  wire [7:0]                        s_axi_awaddr,
    input  wire                              s_axi_awvalid,
    output wire                              s_axi_awready,
    input  wire [31:0]                       s_axi_wdata,
    input  wire [3:0]                        s_axi_wstrb,
    input  wire                              s_axi_wvalid,
    output wire                              s_axi_wready,
    output wire [1:0]                        s_axi_bresp,
    output wire                              s_axi_bvalid,
    input  wire                              s_axi_bready,
    input  wire [7:0]                        s_axi_araddr,
    input  wire                              s_axi_arvalid,
    output wire                              s_axi_arready,
    output wire [31:0]                       s_axi_rdata,
    output wire [1:0]                        s_axi_rresp,
    output wire                              s_axi_rvalid,
    input  wire                              s_axi_rready,

    // AXI4 Master DMA Port
    output wire [31:0]                       m_axi_araddr,
    output wire [7:0]                        m_axi_arlen,
    output wire [2:0]                        m_axi_arsize,
    output wire [1:0]                        m_axi_arburst,
    output wire                              m_axi_arvalid,
    input  wire                              m_axi_arready,
    input  wire [BW_BYTES_PER_CYCLE*8-1:0]   m_axi_rdata,
    input  wire [1:0]                        m_axi_rresp,
    input  wire                              m_axi_rlast,
    input  wire                              m_axi_rvalid,
    output wire                              m_axi_rready,

    output wire [31:0]                       m_axi_awaddr,
    output wire [7:0]                        m_axi_awlen,
    output wire [2:0]                        m_axi_awsize,
    output wire [1:0]                        m_axi_awburst,
    output wire                              m_axi_awvalid,
    input  wire                              m_axi_awready,
    output wire [BW_BYTES_PER_CYCLE*8-1:0]   m_axi_wdata,
    output wire [BW_BYTES_PER_CYCLE-1:0]     m_axi_wstrb,
    output wire                              m_axi_wlast,
    output wire                              m_axi_wvalid,
    input  wire                              m_axi_wready,
    input  wire [1:0]                        m_axi_bresp,
    input  wire                              m_axi_bvalid,
    output wire                              m_axi_bready,

    // Interrupts
    output wire                              irq_done,
    output wire                              irq_err,
    output wire                              irq
);

    wire        sync_rst_n;
    rst_sync u_rst_sync (
        .clk         (clk),
        .async_rst_n (rst_n),
        .sync_rst_n  (sync_rst_n)
    );

    wire               gemm_valid, gemm_ready, gemm_busy, gemm_done;
    wire [15:0]        gemm_m, gemm_n, gemm_k;
    wire               gemm_loop_order, gemm_w_int4, gemm_requant_en;
    wire signed [15:0] gemm_requant_mul;
    wire [5:0]         gemm_requant_shift;
    wire [1:0]         gemm_rnd_mode;
    wire [31:0]        addr_a, addr_b, addr_c;
    wire [6:0]         err_clr, err_status;
    wire               err_cfg;

    wire               mem_rd_req, mem_rd_sel, mem_rd_valid;
    wire [IDX_W-1:0]   mem_rd_idx;
    wire [BW_BYTES_PER_CYCLE*8-1:0] mem_rd_data;
    wire               mem_wr_valid, mem_wr_ready;
    wire [BW_BYTES_PER_CYCLE*8-1:0] mem_wr_data;

    wire [31:0]        tiles_issued, loads_skipped;
    wire [31:0]        total_cycles, compute_cycles, mem_rd_cycles, mem_wr_cycles, mem_stall_cycles;

    axi_lite_csr #(.ADDR_W(8)) u_csr (
        .clk                (clk),
        .rst_n              (sync_rst_n),
        .s_axi_awaddr       (s_axi_awaddr),
        .s_axi_awvalid      (s_axi_awvalid),
        .s_axi_awready      (s_axi_awready),
        .s_axi_wdata        (s_axi_wdata),
        .s_axi_wstrb        (s_axi_wstrb),
        .s_axi_wvalid       (s_axi_wvalid),
        .s_axi_wready       (s_axi_wready),
        .s_axi_bresp        (s_axi_bresp),
        .s_axi_bvalid       (s_axi_bvalid),
        .s_axi_bready       (s_axi_bready),
        .s_axi_araddr       (s_axi_araddr),
        .s_axi_arvalid      (s_axi_arvalid),
        .s_axi_arready      (s_axi_arready),
        .s_axi_rdata        (s_axi_rdata),
        .s_axi_rresp        (s_axi_rresp),
        .s_axi_rvalid       (s_axi_rvalid),
        .s_axi_rready       (s_axi_rready),
        .gemm_valid         (gemm_valid),
        .gemm_ready         (gemm_ready),
        .gemm_m             (gemm_m),
        .gemm_n             (gemm_n),
        .gemm_k             (gemm_k),
        .gemm_loop_order    (gemm_loop_order),
        .gemm_w_int4        (gemm_w_int4),
        .gemm_requant_en    (gemm_requant_en),
        .gemm_requant_mul   (gemm_requant_mul),
        .gemm_requant_shift (gemm_requant_shift),
        .gemm_rnd_mode      (gemm_rnd_mode),
        .addr_a             (addr_a),
        .addr_b             (addr_b),
        .addr_c             (addr_c),
        .err_clr            (err_clr),
        .gemm_busy          (gemm_busy),
        .gemm_done          (gemm_done),
        .err_cfg            (err_cfg),
        .err_status         (err_status),
        .total_cycles       (total_cycles),
        .compute_cycles     (compute_cycles),
        .mem_rd_cycles      (mem_rd_cycles),
        .mem_wr_cycles      (mem_wr_cycles),
        .mem_stall_cycles   (mem_stall_cycles),
        .tiles_issued       (tiles_issued),
        .loads_skipped      (loads_skipped),
        .probe_mem_rd_req   (mem_rd_req),
        .probe_mem_wr_valid (mem_wr_valid),
        .probe_rd_stall     (mem_rd_req && !mem_rd_valid),
        .probe_wr_stall     (mem_wr_valid && !mem_wr_ready),
        .irq_done           (irq_done),
        .irq_err            (irq_err),
        .irq                (irq)
    );

    axi_mem_adapter #(
        .BW_BYTES_PER_CYCLE (BW_BYTES_PER_CYCLE),
        .IDX_W              (IDX_W)
    ) u_dma (
        .clk           (clk),
        .rst_n         (sync_rst_n),
        .addr_a        (addr_a),
        .addr_b        (addr_b),
        .addr_c        (addr_c),
        .wr_cnt_clr    (gemm_done),
        .mem_rd_req    (mem_rd_req),
        .mem_rd_sel    (mem_rd_sel),
        .mem_rd_idx    (mem_rd_idx),
        .mem_rd_valid  (mem_rd_valid),
        .mem_rd_data   (mem_rd_data),
        .mem_wr_valid  (mem_wr_valid),
        .mem_wr_ready  (mem_wr_ready),
        .mem_wr_data   (mem_wr_data),
        .m_axi_araddr  (m_axi_araddr),
        .m_axi_arlen   (m_axi_arlen),
        .m_axi_arsize  (m_axi_arsize),
        .m_axi_arburst (m_axi_arburst),
        .m_axi_arvalid (m_axi_arvalid),
        .m_axi_arready (m_axi_arready),
        .m_axi_rdata   (m_axi_rdata),
        .m_axi_rresp   (m_axi_rresp),
        .m_axi_rlast   (m_axi_rlast),
        .m_axi_rvalid  (m_axi_rvalid),
        .m_axi_rready  (m_axi_rready),
        .m_axi_awaddr  (m_axi_awaddr),
        .m_axi_awlen   (m_axi_awlen),
        .m_axi_awsize  (m_axi_awsize),
        .m_axi_awburst (m_axi_awburst),
        .m_axi_awvalid (m_axi_awvalid),
        .m_axi_awready (m_axi_awready),
        .m_axi_wdata   (m_axi_wdata),
        .m_axi_wstrb   (m_axi_wstrb),
        .m_axi_wlast   (m_axi_wlast),
        .m_axi_wvalid  (m_axi_wvalid),
        .m_axi_wready  (m_axi_wready),
        .m_axi_bresp   (m_axi_bresp),
        .m_axi_bvalid  (m_axi_bvalid),
        .m_axi_bready  (m_axi_bready)
    );

    gemm_top #(
        .N_ARR              (N_ARR),
        .MAX_K              (MAX_K),
        .BW_BYTES_PER_CYCLE (BW_BYTES_PER_CYCLE),
        .ACC_W              (ACC_W),
        .IDX_W              (IDX_W),
        .WD_CYCLES          (WD_CYCLES),
        .SRAM_LATENCY       (SRAM_LATENCY),
        .FIFO_DEPTH         (FIFO_DEPTH)
    ) u_gemm_top (
        .clk                (clk),
        .rst_n              (sync_rst_n),
        .gemm_valid         (gemm_valid),
        .gemm_ready         (gemm_ready),
        .gemm_m             (gemm_m),
        .gemm_n             (gemm_n),
        .gemm_k             (gemm_k),
        .gemm_loop_order    (gemm_loop_order),
        .gemm_w_int4        (gemm_w_int4),
        .gemm_requant_en    (gemm_requant_en),
        .gemm_requant_mul   (gemm_requant_mul),
        .gemm_requant_shift (gemm_requant_shift),
        .gemm_rnd_mode      (gemm_rnd_mode),
        .gemm_busy          (gemm_busy),
        .gemm_done          (gemm_done),
        .err_clr            (err_clr),
        .err_cfg            (err_cfg),
        .err_status         (err_status),
        .mem_rd_req         (mem_rd_req),
        .mem_rd_sel         (mem_rd_sel),
        .mem_rd_idx         (mem_rd_idx),
        .mem_rd_valid       (mem_rd_valid),
        .mem_rd_data        (mem_rd_data),
        .mem_wr_valid       (mem_wr_valid),
        .mem_wr_ready       (mem_wr_ready),
        .mem_wr_data        (mem_wr_data),
        .tiles_issued       (tiles_issued),
        .loads_skipped      (loads_skipped),
        .total_cycles       (total_cycles),
        .compute_cycles     (compute_cycles),
        .mem_rd_cycles      (mem_rd_cycles),
        .mem_wr_cycles      (mem_wr_cycles),
        .mem_stall_cycles   (mem_stall_cycles)
    );

endmodule
