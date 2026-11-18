`timescale 1ns/1ps

// March C- SRAM Memory BIST (MBIST) Controller (#13).
// Tests a 1W1R synchronous SRAM (DEPTH x DATA_W) with:
//   Phase 0: Write 0x00 ascending
//   Phase 1: Read 0x00, Write 0xFF ascending
//   Phase 2: Read 0xFF, Write 0x00 descending
//   Phase 3: Read 0x00 descending
module mbist #(
    parameter integer DEPTH  = 256,
    parameter integer DATA_W = 8,
    parameter integer ADDR_W = (DEPTH > 1) ? $clog2(DEPTH) : 1
) (
    input  wire              clk,
    input  wire              rst_n,
    input  wire              mbist_start,
    output reg               mbist_done,
    output reg               mbist_fail,
    output reg  [ADDR_W-1:0] mbist_fail_addr,

    // SRAM test port
    output reg               sram_wr_en,
    output reg  [ADDR_W-1:0] sram_wr_addr,
    output reg  [DATA_W-1:0] sram_wr_data,
    output reg               sram_rd_en,
    output reg  [ADDR_W-1:0] sram_rd_addr,
    input  wire [DATA_W-1:0] sram_rd_data
);

    localparam [DATA_W-1:0] PAT_ZERO = {DATA_W{1'b0}};
    localparam [DATA_W-1:0] PAT_ONE  = {DATA_W{1'b1}};
    localparam integer      MAX_ADDR_I = DEPTH - 1;
    wire [ADDR_W-1:0]       max_addr   = MAX_ADDR_I[ADDR_W-1:0];

    localparam [3:0]
        M_IDLE     = 4'd0,
        M_W0_ASC   = 4'd1,
        M_R0W1_RD  = 4'd2,
        M_R0W1_CHK = 4'd3,
        M_R1W0_RD  = 4'd4,
        M_R1W0_CHK = 4'd5,
        M_R0_RD    = 4'd6,
        M_R0_CHK   = 4'd7,
        M_DONE     = 4'd8;

    reg [3:0]        state;
    reg [ADDR_W-1:0] addr;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state           <= M_IDLE;
            addr            <= {ADDR_W{1'b0}};
            mbist_done      <= 1'b0;
            mbist_fail      <= 1'b0;
            mbist_fail_addr <= {ADDR_W{1'b0}};
            sram_wr_en      <= 1'b0;
            sram_wr_addr    <= {ADDR_W{1'b0}};
            sram_wr_data    <= PAT_ZERO;
            sram_rd_en      <= 1'b0;
            sram_rd_addr    <= {ADDR_W{1'b0}};
        end else begin
            sram_wr_en <= 1'b0;
            sram_rd_en <= 1'b0;

            case (state)
                M_IDLE: begin
                    if (mbist_start) begin
                        mbist_done      <= 1'b0;
                        mbist_fail      <= 1'b0;
                        mbist_fail_addr <= {ADDR_W{1'b0}};
                        addr            <= {ADDR_W{1'b0}};
                        state           <= M_W0_ASC;
                    end
                end

                M_W0_ASC: begin
                    sram_wr_en   <= 1'b1;
                    sram_wr_addr <= addr;
                    sram_wr_data <= PAT_ZERO;
                    if (addr == max_addr) begin
                        addr  <= {ADDR_W{1'b0}};
                        state <= M_R0W1_RD;
                    end else begin
                        addr <= addr + {{(ADDR_W-1){1'b0}}, 1'b1};
                    end
                end

                M_R0W1_RD: begin
                    sram_rd_en   <= 1'b1;
                    sram_rd_addr <= addr;
                    state        <= M_R0W1_CHK;
                end

                M_R0W1_CHK: begin
                    if (sram_rd_data !== PAT_ZERO) begin
                        mbist_fail      <= 1'b1;
                        mbist_fail_addr <= addr;
                    end
                    sram_wr_en   <= 1'b1;
                    sram_wr_addr <= addr;
                    sram_wr_data <= PAT_ONE;
                    if (addr == max_addr) begin
                        addr  <= max_addr;
                        state <= M_R1W0_RD;
                    end else begin
                        addr  <= addr + {{(ADDR_W-1){1'b0}}, 1'b1};
                        state <= M_R0W1_RD;
                    end
                end

                M_R1W0_RD: begin
                    sram_rd_en   <= 1'b1;
                    sram_rd_addr <= addr;
                    state        <= M_R1W0_CHK;
                end

                M_R1W0_CHK: begin
                    if (sram_rd_data !== PAT_ONE) begin
                        mbist_fail      <= 1'b1;
                        mbist_fail_addr <= addr;
                    end
                    sram_wr_en   <= 1'b1;
                    sram_wr_addr <= addr;
                    sram_wr_data <= PAT_ZERO;
                    if (addr == {ADDR_W{1'b0}}) begin
                        addr  <= max_addr;
                        state <= M_R0_RD;
                    end else begin
                        addr  <= addr - {{(ADDR_W-1){1'b0}}, 1'b1};
                        state <= M_R1W0_RD;
                    end
                end

                M_R0_RD: begin
                    sram_rd_en   <= 1'b1;
                    sram_rd_addr <= addr;
                    state        <= M_R0_CHK;
                end

                M_R0_CHK: begin
                    if (sram_rd_data !== PAT_ZERO) begin
                        mbist_fail      <= 1'b1;
                        mbist_fail_addr <= addr;
                    end
                    if (addr == {ADDR_W{1'b0}}) begin
                        state <= M_DONE;
                    end else begin
                        addr  <= addr - {{(ADDR_W-1){1'b0}}, 1'b1};
                        state <= M_R0_RD;
                    end
                end

                M_DONE: begin
                    mbist_done <= 1'b1;
                    if (!mbist_start) begin
                        state <= M_IDLE;
                    end
                end

                default: state <= M_IDLE;
            endcase
        end
    end

endmodule
