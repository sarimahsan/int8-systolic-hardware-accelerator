`timescale 1ns/1ps

// Hardware GEMM Sequencer with 8-entry Command FIFO (#21) and Operand Reuse (#22).
// Expands host-level {M, N, K, loop_order, requant/int4 flags} descriptors into
// back-to-back tile commands for controller/top with automatic:
//   - Ragged-edge m_rows / n_cols clamping (#4)
//   - K-split accumulation (acc_mode / drain_en) when K > MAX_K
//   - A-stationary (loop_order=0) or B-stationary (loop_order=1) skip_load reuse
module gemm_sequencer #(
    parameter integer N_ARR      = 4,
    parameter integer MAX_K      = 256,
    parameter integer FIFO_DEPTH = 8
) (
    input  wire               clk,
    input  wire               rst_n,

    // Host GEMM descriptor interface
    input  wire               gemm_valid,
    output wire               gemm_ready,
    input  wire [15:0]        gemm_m,
    input  wire [15:0]        gemm_n,
    input  wire [15:0]        gemm_k,
    input  wire               gemm_loop_order,     // 0: A-stationary, 1: B-stationary
    input  wire               gemm_w_int4,
    input  wire               gemm_requant_en,
    input  wire signed [15:0] gemm_requant_mul,
    input  wire [5:0]         gemm_requant_shift,
    input  wire [1:0]         gemm_rnd_mode,
    output wire               gemm_busy,
    output reg                gemm_done,

    // Tile command interface -> top/controller
    output reg                tile_start,
    input  wire               tile_cmd_ready,
    input  wire               tile_busy,
    output reg  [15:0]        tile_k_len,
    output reg  [15:0]        tile_m_rows,
    output reg  [15:0]        tile_n_cols,
    output reg                tile_acc_mode,
    output reg                tile_drain_en,
    output reg                tile_requant_en,
    output reg  signed [15:0] tile_requant_mul,
    output reg  [5:0]         tile_requant_shift,
    output reg  [1:0]         tile_rnd_mode,
    output reg                tile_skip_load_a,
    output reg                tile_skip_load_b,
    output reg                tile_w_int4_mode,

    // Reuse telemetry (#22)
    output reg  [31:0]        tiles_issued,
    output reg  [31:0]        loads_skipped
);

    localparam integer PTR_W = (FIFO_DEPTH > 1) ? $clog2(FIFO_DEPTH) : 1;
    localparam integer CNT_W = $clog2(FIFO_DEPTH + 1);

    // Command FIFO storage
    reg [15:0]        fifo_m          [0:FIFO_DEPTH-1];
    reg [15:0]        fifo_n          [0:FIFO_DEPTH-1];
    reg [15:0]        fifo_k          [0:FIFO_DEPTH-1];
    reg               fifo_loop_order [0:FIFO_DEPTH-1];
    reg               fifo_w_int4     [0:FIFO_DEPTH-1];
    reg               fifo_rq_en      [0:FIFO_DEPTH-1];
    reg signed [15:0] fifo_rq_mul     [0:FIFO_DEPTH-1];
    reg [5:0]         fifo_rq_shift   [0:FIFO_DEPTH-1];
    reg [1:0]         fifo_rnd_mode   [0:FIFO_DEPTH-1];

    reg [PTR_W-1:0]   wr_ptr;
    reg [PTR_W-1:0]   rd_ptr;
    reg [CNT_W-1:0]   fifo_cnt;

    wire fifo_full  = (fifo_cnt == FIFO_DEPTH[CNT_W-1:0]);
    wire fifo_empty = (fifo_cnt == {CNT_W{1'b0}});
    assign gemm_ready = !fifo_full;

    // Active GEMM descriptor & loop-nest state
    localparam [1:0]
        S_IDLE  = 2'd0,
        S_ISSUE = 2'd1,
        S_WAIT  = 2'd2;

    reg [1:0]         seq_state;
    reg [15:0]        cur_m;
    reg [15:0]        cur_n;
    reg [15:0]        cur_k;
    reg               cur_loop_order;
    reg               cur_w_int4;
    reg               cur_rq_en;
    reg signed [15:0] cur_rq_mul;
    reg [5:0]         cur_rq_shift;
    reg [1:0]         cur_rnd_mode;

    reg [15:0]        mt_off;
    reg [15:0]        nt_off;
    reg [15:0]        kc_off;

    wire [15:0] m_rem = cur_m - mt_off;
    wire [15:0] n_rem = cur_n - nt_off;
    wire [15:0] k_rem = cur_k - kc_off;

    wire [15:0] next_m_rows = ({16'd0, m_rem} > N_ARR) ? N_ARR[15:0] : m_rem;
    wire [15:0] next_n_cols = ({16'd0, n_rem} > N_ARR) ? N_ARR[15:0] : n_rem;
    wire [15:0] next_k_len  = ({16'd0, k_rem} > MAX_K) ? MAX_K[15:0] : k_rem;
    wire        last_k      = ({16'd0, k_rem} <= MAX_K);
    wire        last_m      = ({16'd0, m_rem} <= N_ARR);
    wire        last_n      = ({16'd0, n_rem} <= N_ARR);
    wire        single_k    = ({16'd0, cur_k} <= MAX_K);

    wire        next_skip_a = (!cur_loop_order) && single_k && (nt_off != 16'd0);
    wire        next_skip_b = ( cur_loop_order) && single_k && (mt_off != 16'd0);

    wire        last_tile_of_gemm = last_k && last_m && last_n;

    assign gemm_busy = (seq_state != S_IDLE) || !fifo_empty || tile_busy || tile_start;

    wire do_push = gemm_valid && gemm_ready;
    wire do_pop  = (seq_state == S_IDLE) && !fifo_empty;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_ptr             <= {PTR_W{1'b0}};
            rd_ptr             <= {PTR_W{1'b0}};
            fifo_cnt           <= {CNT_W{1'b0}};
            seq_state          <= S_IDLE;
            gemm_done          <= 1'b0;
            tile_start         <= 1'b0;
            tile_k_len         <= 16'd0;
            tile_m_rows        <= 16'd0;
            tile_n_cols        <= 16'd0;
            tile_acc_mode      <= 1'b0;
            tile_drain_en      <= 1'b0;
            tile_requant_en    <= 1'b0;
            tile_requant_mul   <= 16'sd0;
            tile_requant_shift <= 6'd0;
            tile_rnd_mode      <= 2'd0;
            tile_skip_load_a   <= 1'b0;
            tile_skip_load_b   <= 1'b0;
            tile_w_int4_mode   <= 1'b0;
            cur_m              <= 16'd0;
            cur_n              <= 16'd0;
            cur_k              <= 16'd0;
            cur_loop_order     <= 1'b0;
            cur_w_int4         <= 1'b0;
            cur_rq_en          <= 1'b0;
            cur_rq_mul         <= 16'sd0;
            cur_rq_shift       <= 6'd0;
            cur_rnd_mode       <= 2'd0;
            mt_off             <= 16'd0;
            nt_off             <= 16'd0;
            kc_off             <= 16'd0;
            tiles_issued       <= 32'd0;
            loads_skipped      <= 32'd0;
        end else begin
            gemm_done  <= 1'b0;
            tile_start <= 1'b0;

            if (do_push) begin
                fifo_m[wr_ptr]          <= (gemm_m == 16'd0) ? 16'd1 : gemm_m;
                fifo_n[wr_ptr]          <= (gemm_n == 16'd0) ? 16'd1 : gemm_n;
                fifo_k[wr_ptr]          <= (gemm_k == 16'd0) ? 16'd1 : gemm_k;
                fifo_loop_order[wr_ptr] <= gemm_loop_order;
                fifo_w_int4[wr_ptr]     <= gemm_w_int4;
                fifo_rq_en[wr_ptr]      <= gemm_requant_en;
                fifo_rq_mul[wr_ptr]     <= gemm_requant_mul;
                fifo_rq_shift[wr_ptr]   <= gemm_requant_shift;
                fifo_rnd_mode[wr_ptr]   <= gemm_rnd_mode;
                wr_ptr                  <= (wr_ptr + {{(PTR_W-1){1'b0}}, 1'b1});
            end

            if (do_pop) begin
                rd_ptr <= (rd_ptr + {{(PTR_W-1){1'b0}}, 1'b1});
            end

            if (do_push && !do_pop) begin
                fifo_cnt <= fifo_cnt + {{(CNT_W-1){1'b0}}, 1'b1};
            end else if (!do_push && do_pop) begin
                fifo_cnt <= fifo_cnt - {{(CNT_W-1){1'b0}}, 1'b1};
            end

            case (seq_state)
                S_IDLE: begin
                    if (!fifo_empty) begin
                        cur_m          <= fifo_m[rd_ptr];
                        cur_n          <= fifo_n[rd_ptr];
                        cur_k          <= fifo_k[rd_ptr];
                        cur_loop_order <= fifo_loop_order[rd_ptr];
                        cur_w_int4     <= fifo_w_int4[rd_ptr];
                        cur_rq_en      <= fifo_rq_en[rd_ptr];
                        cur_rq_mul     <= fifo_rq_mul[rd_ptr];
                        cur_rq_shift   <= fifo_rq_shift[rd_ptr];
                        cur_rnd_mode   <= fifo_rnd_mode[rd_ptr];
                        mt_off         <= 16'd0;
                        nt_off         <= 16'd0;
                        kc_off         <= 16'd0;
                        seq_state      <= S_ISSUE;
                    end
                end

                S_ISSUE: begin
                    if (tile_cmd_ready && !tile_start) begin
                        tile_start         <= 1'b1;
                        tile_k_len         <= next_k_len;
                        tile_m_rows        <= next_m_rows;
                        tile_n_cols        <= next_n_cols;
                        tile_acc_mode      <= (kc_off != 16'd0);
                        tile_drain_en      <= last_k;
                        tile_requant_en    <= cur_rq_en && last_k;
                        tile_requant_mul   <= cur_rq_mul;
                        tile_requant_shift <= cur_rq_shift;
                        tile_rnd_mode      <= cur_rnd_mode;
                        tile_skip_load_a   <= next_skip_a;
                        tile_skip_load_b   <= next_skip_b;
                        tile_w_int4_mode   <= cur_w_int4;

                        if (tiles_issued != 32'hFFFF_FFFF) begin
                            tiles_issued <= tiles_issued + 32'd1;
                        end
                        if ((next_skip_a || next_skip_b) && (loads_skipped != 32'hFFFF_FFFF)) begin
                            loads_skipped <= loads_skipped + 32'd1;
                        end

                        if (last_tile_of_gemm) begin
                            seq_state <= S_WAIT;
                        end else if (!last_k) begin
                            kc_off <= kc_off + MAX_K[15:0];
                        end else begin
                            kc_off <= 16'd0;
                            if (!cur_loop_order) begin
                                // A-stationary: sweep N inner, M outer
                                if (!last_n) begin
                                    nt_off <= nt_off + N_ARR[15:0];
                                end else begin
                                    nt_off <= 16'd0;
                                    mt_off <= mt_off + N_ARR[15:0];
                                end
                            end else begin
                                // B-stationary: sweep M inner, N outer
                                if (!last_m) begin
                                    mt_off <= mt_off + N_ARR[15:0];
                                end else begin
                                    mt_off <= 16'd0;
                                    nt_off <= nt_off + N_ARR[15:0];
                                end
                            end
                        end
                    end
                end

                S_WAIT: begin
                    if (!tile_busy && !tile_start) begin
                        gemm_done <= 1'b1;
                        seq_state <= S_IDLE;
                    end
                end

                default: seq_state <= S_IDLE;
            endcase
        end
    end

endmodule
