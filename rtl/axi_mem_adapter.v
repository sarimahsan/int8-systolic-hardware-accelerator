`timescale 1ns/1ps

// AXI4 Master DMA Adapter (#28 / #29).
// Bridges gemm_top's internal mem_rd_* / mem_wr_* handshakes to standard
// AXI4 AR/R and AW/W/B channels using host-configured base addresses.
module axi_mem_adapter #(
    parameter integer BW_BYTES_PER_CYCLE = 8,
    parameter integer IDX_W              = 16
) (
    input  wire                              clk,
    input  wire                              rst_n,

    input  wire [31:0]                       addr_a,
    input  wire [31:0]                       addr_b,
    input  wire [31:0]                       addr_c,
    input  wire                              wr_cnt_clr,

    // Core read port
    input  wire                              mem_rd_req,
    input  wire                              mem_rd_sel,
    input  wire [IDX_W-1:0]                  mem_rd_idx,
    output reg                               mem_rd_valid,
    output reg  [BW_BYTES_PER_CYCLE*8-1:0]   mem_rd_data,

    // Core write port
    input  wire                              mem_wr_valid,
    output wire                              mem_wr_ready,
    input  wire [BW_BYTES_PER_CYCLE*8-1:0]   mem_wr_data,

    // AXI4 Master Read Channels
    output reg  [31:0]                       m_axi_araddr,
    output wire [7:0]                        m_axi_arlen,
    output wire [2:0]                        m_axi_arsize,
    output wire [1:0]                        m_axi_arburst,
    output reg                               m_axi_arvalid,
    input  wire                              m_axi_arready,
    input  wire [BW_BYTES_PER_CYCLE*8-1:0]   m_axi_rdata,
    input  wire [1:0]                        m_axi_rresp,
    input  wire                              m_axi_rlast,
    input  wire                              m_axi_rvalid,
    output wire                              m_axi_rready,

    // AXI4 Master Write Channels
    output reg  [31:0]                       m_axi_awaddr,
    output wire [7:0]                        m_axi_awlen,
    output wire [2:0]                        m_axi_awsize,
    output wire [1:0]                        m_axi_awburst,
    output reg                               m_axi_awvalid,
    input  wire                              m_axi_awready,
    output reg  [BW_BYTES_PER_CYCLE*8-1:0]   m_axi_wdata,
    output wire [BW_BYTES_PER_CYCLE-1:0]     m_axi_wstrb,
    output wire                              m_axi_wlast,
    output reg                               m_axi_wvalid,
    input  wire                              m_axi_wready,
    input  wire [1:0]                        m_axi_bresp,
    input  wire                              m_axi_bvalid,
    output wire                              m_axi_bready
);

    localparam integer DATA_W     = BW_BYTES_PER_CYCLE * 8;
    localparam integer BEAT_SHIFT = $clog2(BW_BYTES_PER_CYCLE);
    localparam [2:0]   AXI_SIZE   = BEAT_SHIFT[2:0];

    wire _unused_axi = &{1'b0, m_axi_rresp, m_axi_rlast, m_axi_bresp};

    assign m_axi_arlen   = 8'd0;
    assign m_axi_arsize  = AXI_SIZE;
    assign m_axi_arburst = 2'b01;

    assign m_axi_awlen   = 8'd0;
    assign m_axi_awsize  = AXI_SIZE;
    assign m_axi_awburst = 2'b01;
    assign m_axi_wstrb   = {BW_BYTES_PER_CYCLE{1'b1}};
    assign m_axi_wlast   = 1'b1;

    // Read FSM
    reg rd_wait_r;
    assign m_axi_rready = rd_wait_r;

    wire [31:0] rd_byte_off = {{(32-IDX_W){1'b0}}, mem_rd_idx} << BEAT_SHIFT;
    wire [31:0] rd_base     = mem_rd_sel ? addr_b : addr_a;

    // Write FSM
    reg        wr_wait_b;
    reg [31:0] wr_beat_cnt;
    wire       wr_busy = m_axi_awvalid || m_axi_wvalid || wr_wait_b;
    assign mem_wr_ready = !wr_busy;
    assign m_axi_bready = wr_wait_b;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_axi_arvalid <= 1'b0;
            m_axi_araddr  <= 32'd0;
            rd_wait_r     <= 1'b0;
            mem_rd_valid  <= 1'b0;
            mem_rd_data   <= {DATA_W{1'b0}};

            m_axi_awvalid <= 1'b0;
            m_axi_awaddr  <= 32'd0;
            m_axi_wvalid  <= 1'b0;
            m_axi_wdata   <= {DATA_W{1'b0}};
            wr_wait_b     <= 1'b0;
            wr_beat_cnt   <= 32'd0;
        end else begin
            mem_rd_valid <= 1'b0;

            // Read channel
            if (!m_axi_arvalid && !rd_wait_r && !mem_rd_valid && mem_rd_req) begin
                m_axi_arvalid <= 1'b1;
                m_axi_araddr  <= rd_base + rd_byte_off;
            end else if (m_axi_arvalid && m_axi_arready) begin
                m_axi_arvalid <= 1'b0;
                rd_wait_r     <= 1'b1;
            end

            if (rd_wait_r && m_axi_rvalid) begin
                rd_wait_r    <= 1'b0;
                mem_rd_valid <= 1'b1;
                mem_rd_data  <= m_axi_rdata;
            end

            // Write channel
            if (wr_cnt_clr) begin
                wr_beat_cnt <= 32'd0;
            end

            if (mem_wr_valid && mem_wr_ready) begin
                m_axi_awvalid <= 1'b1;
                m_axi_awaddr  <= addr_c + (wr_beat_cnt << BEAT_SHIFT);
                m_axi_wvalid  <= 1'b1;
                m_axi_wdata   <= mem_wr_data;
                wr_wait_b     <= 1'b1;
                wr_beat_cnt   <= wr_beat_cnt + 32'd1;
            end else begin
                if (m_axi_awvalid && m_axi_awready) begin
                    m_axi_awvalid <= 1'b0;
                end
                if (m_axi_wvalid && m_axi_wready) begin
                    m_axi_wvalid <= 1'b0;
                end
                if (wr_wait_b && m_axi_bvalid) begin
                    wr_wait_b <= 1'b0;
                end
            end
        end
    end

endmodule
