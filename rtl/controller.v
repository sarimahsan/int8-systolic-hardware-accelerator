`timescale 1ns/1ps

// Double-buffered pipelined Tile Controller FSM for the N x N Systolic Array.
// Supports:
// - Overlapped load & compute across ping-pong banks
// - Hardware K-accumulation (acc_mode, drain_en)
// - On-chip A/B bank reuse (skip_load_a, skip_load_b)
// - Packed INT4 -> INT8 weight loading (w_int4_mode)
// - Integrated drain-path INT32 -> INT8 requantization (requant_en)
module controller #(
    parameter integer N_ARR              = 4,
    parameter integer MAX_K              = 256,
    parameter integer BW_BYTES_PER_CYCLE = 8,
    parameter integer IDX_W              = 16,
    parameter integer WD_CYCLES          = 65536,
    parameter integer SRAM_LATENCY       = 1
) (
    input  wire        clk,
    input  wire        rst_n,

    // Host command interface
    input  wire        start,
    input  wire [15:0] k_len,
    input  wire [15:0] m_rows,        // 1..N_ARR active rows (0 treated as N_ARR)
    input  wire [15:0] n_cols,        // 1..N_ARR active cols (0 treated as N_ARR)
    input  wire        acc_mode,      // 0: clear PEs before compute, 1: accumulate
    input  wire        drain_en,      // 1: capture & drain output, 0: skip drain
    input  wire        requant_en,    // 1: INT32->INT8 requant before drain
    input  wire signed [15:0] requant_mul,
    input  wire [5:0]  requant_shift,
    input  wire [1:0]  rnd_mode,      // 0: half-up, 1: half-away-from-zero, 2: half-even
    input  wire        skip_load_a,   // 1: reuse A buffer from previous tile
    input  wire        skip_load_b,   // 1: reuse B buffer from previous tile
    input  wire        a_int4_mode,   // 1: A beats contain packed signed INT4 activations (#19)
    input  wire        w_int4_mode,   // 1: B beats contain packed signed INT4 weights
    input  wire [6:0]  err_clr,       // Write-1-to-clear for err_status
    output wire        cmd_ready,     // Ready to accept next tile start
    output wire        done,          // 1-cycle pulse on tile completion
    output wire        busy,          // High while any tile is active or queued
    output wire        err_cfg,       // High when any sticky error bit is set
    output reg  [6:0]  err_status,    // [0]K_ZERO [1]K_OVER [2]SHIFT_OVER [3]SKIP_STALE [4]BANK_OVF [5]PARITY [6]TIMEOUT

    // External memory read handshake (L_LOAD_A / L_LOAD_B)
    output wire             mem_rd_req,
    output wire             mem_rd_sel,    // 0: A tile, 1: B tile
    output wire [IDX_W-1:0] mem_rd_idx,
    input  wire             mem_rd_valid,

    // External memory write handshake (C_DRAIN -> skid_buf)
    output wire        mem_wr_valid,
    input  wire        mem_wr_ready,
    input  wire        wr_skid_busy,

    // Buffer control
    output reg         a_wr_bank,
    output wire        a_wr_en,
    output wire        a_wr_int4,
    output wire [15:0] a_wr_k_base,
    output wire [15:0] a_wr_beat_idx,
    output wire [15:0] a_wr_sub_beat,

    output reg         b_wr_bank,
    output wire        b_wr_en,
    output wire        b_wr_int4,
    output wire [15:0] b_wr_k_base,
    output wire [15:0] b_wr_beat_idx,
    output wire [15:0] b_wr_sub_beat,

    output reg         a_rd_bank,
    output reg         b_rd_bank,
    output wire        buf_rd_en,
    output wire [15:0] t_step,
    output reg  [15:0] cmp_k_len,
    output reg  [15:0] cmp_m_rows,
    output reg  [15:0] cmp_n_cols,
    output reg         c_wr_bank,
    output reg         c_drn_bank,
    output wire        c_capture_en,
    output reg  [15:0] c_rd_idx,
    output wire        drain_requant_en,

    // Requantization control
    output wire        rq_in_valid,
    output reg  [15:0] rq_rd_idx,
    input  wire        rq_out_valid,
    output wire        rq_wr_en,
    output reg  [15:0] rq_wr_idx,
    output reg  signed [15:0] rq_mul_out,
    output reg  [5:0]  rq_shift_out,
    output reg  [1:0]  rq_rnd_mode_out,

    // Array control
    output wire        clear_acc,
    output wire        array_en,

    // Performance counters (accumulate across pipelined runs while busy)
    output reg  [31:0] total_cycles,
    output reg  [31:0] compute_cycles,
    output reg  [31:0] mem_rd_cycles,
    output reg  [31:0] mem_wr_cycles,
    output reg  [31:0] mem_stall_cycles
);

    localparam [0:0]   WIDE_BUS        = (BW_BYTES_PER_CYCLE >= N_ARR) ? 1'b1 : 1'b0;
    localparam integer SLICES_PER_BEAT = WIDE_BUS ? (BW_BYTES_PER_CYCLE / N_ARR) : 1;

    localparam [0:0]   WIDE_B_INT4     = ((2 * BW_BYTES_PER_CYCLE) >= N_ARR) ? 1'b1 : 1'b0;
    localparam integer B_INT4_SLICES   = WIDE_B_INT4 ? ((2 * BW_BYTES_PER_CYCLE) / N_ARR) : 1;

    localparam integer WORDS_PER_BEAT  = BW_BYTES_PER_CYCLE / 4;
    localparam integer C_TOTAL_WORDS   = N_ARR * N_ARR;

    // Loader states
    localparam [1:0]
        L_IDLE   = 2'd0,
        L_LOAD_A = 2'd1,
        L_LOAD_B = 2'd2;

    // Compute states
    localparam [3:0]
        C_IDLE    = 4'd0,
        C_CLEAR   = 4'd1,
        C_PRIME   = 4'd2,
        C_COMPUTE = 4'd3,
        C_CAPTURE = 4'd4,
        C_PRIME2  = 4'd5,
        C_WAIT_C  = 4'd6;

    // Drain states (3rd independent engine, #1)
    localparam [2:0]
        D_IDLE       = 3'd0,
        D_REQUANT    = 3'd1,
        D_DRAIN      = 3'd2,
        D_DRAIN_WAIT = 3'd3,
        D_DONE       = 3'd4;

    reg [1:0]  ldr_state;
    reg [15:0] ldr_k_len;
    reg [15:0] ldr_m_rows;
    reg [15:0] ldr_n_cols;
    reg        ldr_acc_mode;
    reg        ldr_drain_en;
    reg        ldr_requant_en;
    reg signed [15:0] ldr_mul;
    reg [5:0]  ldr_shift;
    reg [1:0]  ldr_rnd_mode;
    reg        ldr_skip_b;
    reg        ldr_a_int4;
    reg        ldr_w_int4;
    reg        ldr_a_bank;
    reg        ldr_b_bank;
    reg [15:0] k_base;
    reg [IDX_W-1:0] beat_idx;
    reg [15:0] sub_beat;

    reg        wr_bank;
    reg        rd_bank;
    reg        a_active_bank;
    reg        b_active_bank;

    // R3: track loaded k_len and validity per A/B bank
    reg [15:0] a_loaded_k [0:1];
    reg [15:0] b_loaded_k [0:1];
    reg [1:0]  a_bank_valid;
    reg [1:0]  b_bank_valid;

    // R4: track whether a capture is active (interlock before C_PRIME)
    reg        capture_pending;
    reg [31:0] wd_cnt;

    reg [3:0]         cmp_state;
    reg               cmp_drain_en;
    reg               cmp_requant_en;
    reg signed [15:0] cmp_mul;
    reg [5:0]         cmp_shift;
    reg [1:0]         cmp_rnd_mode;
    reg [15:0]        cmp_cnt;

    // Drain FSM & ping-pong C-bank occupancy queue
    reg [2:0]         drn_state;
    reg               drn_requant_en;
    reg [1:0]         c_full;
    reg               c_bank_requant_en [0:1];
    reg signed [15:0] c_bank_mul        [0:1];
    reg [5:0]         c_bank_shift      [0:1];
    reg [1:0]         c_bank_rnd_mode   [0:1];

    // Per-slot metadata and occupancy flags
    reg [1:0]  bank_full;
    reg [15:0] bank_k_len      [0:1];
    reg [15:0] bank_m_rows     [0:1];
    reg [15:0] bank_n_cols     [0:1];
    reg        bank_acc_mode   [0:1];
    reg        bank_drain_en   [0:1];
    reg        bank_requant_en [0:1];
    reg signed [15:0] bank_mul [0:1];
    reg [5:0]  bank_shift      [0:1];
    reg [1:0]  bank_rnd_mode   [0:1];
    reg        bank_a_sel      [0:1];
    reg        bank_b_sel      [0:1];

    // #8: Runtime command clamping
    wire        cfg_k_zero     = (k_len == 16'd0);
    wire        cfg_k_over     = ({16'd0, k_len} > MAX_K);
    wire        cfg_shift_over = (requant_shift > 6'd47);
    wire [15:0] k_len_clamped  = cfg_k_zero ? 16'd1 : (cfg_k_over ? MAX_K[15:0] : k_len);
    wire [15:0] m_rows_clamped = ((m_rows == 16'd0) || ({16'd0, m_rows} > N_ARR)) ? N_ARR[15:0] : m_rows;
    wire [15:0] n_cols_clamped = ((n_cols == 16'd0) || ({16'd0, n_cols} > N_ARR)) ? N_ARR[15:0] : n_cols;
    wire [5:0]  shift_clamped  = cfg_shift_over ? 6'd47 : requant_shift;

    wire        skip_a_stale   = skip_load_a && (!a_bank_valid[a_active_bank] || (k_len_clamped > a_loaded_k[a_active_bank]));
    wire        skip_b_stale   = skip_load_b && (!b_bank_valid[b_active_bank] || (k_len_clamped > b_loaded_k[b_active_bank]));

    assign err_cfg = |err_status;

    localparam integer SKEW_CYCLES     = 2 * (N_ARR - 1);
    wire [15:0] skew_cycles_16  = SKEW_CYCLES[15:0];
    wire [15:0] bw_16           = BW_BYTES_PER_CYCLE[15:0];
    wire [15:0] words_beat_16   = WORDS_PER_BEAT[15:0];
    wire [15:0] slices_beat_16  = SLICES_PER_BEAT[15:0];
    wire [15:0] b_i4_slices_16  = B_INT4_SLICES[15:0];

    wire [15:0] compute_total = cmp_k_len + skew_cycles_16;
    wire [15:0] drain_step    = drn_requant_en ? bw_16 : words_beat_16;

    wire        cur_a_wide   = ldr_a_int4 ? WIDE_B_INT4 : WIDE_BUS;
    wire [15:0] cur_a_slices = ldr_a_int4 ? b_i4_slices_16 : slices_beat_16;
    wire [15:0] cur_a_eff_bw = ldr_a_int4 ? {bw_16[14:0], 1'b0} : bw_16;

    wire        cur_b_wide   = ldr_w_int4 ? WIDE_B_INT4 : WIDE_BUS;
    wire [15:0] cur_b_slices = ldr_w_int4 ? b_i4_slices_16 : slices_beat_16;
    wire [15:0] cur_b_eff_bw = ldr_w_int4 ? {bw_16[14:0], 1'b0} : bw_16;

    // #4: Unpadded ragged-tile beat termination (avoids division)
    wire [31:0] a_bytes_done = ({16'd0, sub_beat} + 32'd1) * {16'd0, cur_a_eff_bw};
    wire [31:0] b_bytes_done = ({16'd0, sub_beat} + 32'd1) * {16'd0, cur_b_eff_bw};
    wire        a_slice_last = (a_bytes_done >= {16'd0, ldr_m_rows});
    wire        b_slice_last = (b_bytes_done >= {16'd0, ldr_n_cols});

    wire ldr_finishing_a = (ldr_state == L_LOAD_A) && mem_rd_valid &&
                           (cur_a_wide ? (k_base + cur_a_slices >= ldr_k_len)
                                       : (a_slice_last && (k_base + 16'd1 >= ldr_k_len)));

    wire ldr_finishing_b = (ldr_state == L_LOAD_B) && mem_rd_valid &&
                           (cur_b_wide ? (k_base + cur_b_slices >= ldr_k_len)
                                       : (b_slice_last && (k_base + 16'd1 >= ldr_k_len)));

    wire ldr_commit = ((ldr_state == L_IDLE) && start && cmd_ready && skip_load_a && skip_load_b) ||
                      (ldr_finishing_a && ldr_skip_b) ||
                      ldr_finishing_b;

    wire cmp_finishing = (cmp_state == C_COMPUTE) && (cmp_cnt + 16'd1 >= compute_total);

    // Combinational outputs
    assign cmd_ready        = (ldr_state == L_IDLE) && !bank_full[wr_bank];
    assign done             = (drn_state == D_DONE);
    assign busy             = (ldr_state != L_IDLE) || (cmp_state != C_IDLE) || (drn_state != D_IDLE) ||
                              (bank_full != 2'b00) || (c_full != 2'b00) || wr_skid_busy;

    assign mem_rd_req       = (ldr_state == L_LOAD_A) || (ldr_state == L_LOAD_B);
    assign mem_rd_sel       = (ldr_state == L_LOAD_B);
    assign mem_rd_idx       = beat_idx;
    assign mem_wr_valid     = (drn_state == D_DRAIN);

    assign a_wr_en          = (ldr_state == L_LOAD_A) && mem_rd_valid;
    assign a_wr_int4        = ldr_a_int4;
    assign a_wr_k_base      = k_base;
    assign a_wr_beat_idx    = beat_idx;
    assign a_wr_sub_beat    = sub_beat;

    assign b_wr_en          = (ldr_state == L_LOAD_B) && mem_rd_valid;
    assign b_wr_int4        = ldr_w_int4;
    assign b_wr_k_base      = k_base;
    assign b_wr_beat_idx    = beat_idx;
    assign b_wr_sub_beat    = sub_beat;

    // Fetch t=0 during C_CLEAR/C_PRIME, t=1 during C_PRIME2 (if SRAM_LATENCY==2), then t=cmp_cnt+SRAM_LATENCY during C_COMPUTE
    assign buf_rd_en        = (cmp_state == C_CLEAR) || (cmp_state == C_PRIME) || (cmp_state == C_PRIME2) ||
                              ((cmp_state == C_COMPUTE) && (cmp_cnt + SRAM_LATENCY[15:0] < compute_total));
    assign t_step           = ((cmp_state == C_CLEAR) || (cmp_state == C_PRIME)) ? 16'd0 :
                              (cmp_state == C_PRIME2) ? 16'd1 :
                              (cmp_cnt + SRAM_LATENCY[15:0]);

    assign clear_acc        = (cmp_state == C_CLEAR);
    assign array_en         = (cmp_state == C_COMPUTE);
    assign c_capture_en     = (cmp_state == C_CAPTURE);
    assign drain_requant_en = drn_requant_en;

    assign rq_in_valid      = (drn_state == D_REQUANT) && ({16'd0, rq_rd_idx} < C_TOTAL_WORDS);
    assign rq_wr_en         = (drn_state == D_REQUANT) && rq_out_valid;

    wire rd_stall = mem_rd_req && !mem_rd_valid;
    wire wr_stall = mem_wr_valid && !mem_wr_ready;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ldr_state          <= L_IDLE;
            ldr_k_len          <= 16'd0;
            ldr_m_rows         <= N_ARR[15:0];
            ldr_n_cols         <= N_ARR[15:0];
            ldr_acc_mode       <= 1'b0;
            ldr_drain_en       <= 1'b0;
            ldr_requant_en     <= 1'b0;
            ldr_mul            <= 16'sd0;
            ldr_shift          <= 6'd0;
            ldr_rnd_mode       <= 2'd0;
            ldr_skip_b         <= 1'b0;
            ldr_a_int4         <= 1'b0;
            ldr_w_int4         <= 1'b0;
            ldr_a_bank         <= 1'b0;
            ldr_b_bank         <= 1'b0;
            k_base             <= 16'd0;
            beat_idx           <= {IDX_W{1'b0}};
            sub_beat           <= 16'd0;

            wr_bank            <= 1'b0;
            rd_bank            <= 1'b0;
            a_active_bank      <= 1'b0;
            b_active_bank      <= 1'b0;
            a_wr_bank          <= 1'b0;
            b_wr_bank          <= 1'b0;
            a_rd_bank          <= 1'b0;
            b_rd_bank          <= 1'b0;

            a_loaded_k[0]      <= 16'd0;
            a_loaded_k[1]      <= 16'd0;
            b_loaded_k[0]      <= 16'd0;
            b_loaded_k[1]      <= 16'd0;
            a_bank_valid       <= 2'b00;
            b_bank_valid       <= 2'b00;
            capture_pending    <= 1'b0;
            wd_cnt             <= 32'd0;
            err_status         <= 7'd0;

            cmp_state          <= C_IDLE;
            cmp_k_len          <= 16'd0;
            cmp_m_rows         <= N_ARR[15:0];
            cmp_n_cols         <= N_ARR[15:0];
            cmp_drain_en       <= 1'b0;
            cmp_requant_en     <= 1'b0;
            cmp_mul            <= 16'sd0;
            cmp_shift          <= 6'd0;
            cmp_rnd_mode       <= 2'd0;
            cmp_cnt            <= 16'd0;

            drn_state          <= D_IDLE;
            drn_requant_en     <= 1'b0;
            c_full             <= 2'b00;
            c_wr_bank          <= 1'b0;
            c_drn_bank         <= 1'b0;
            c_bank_requant_en[0] <= 1'b0;
            c_bank_requant_en[1] <= 1'b0;
            c_bank_mul[0]      <= 16'sd0;
            c_bank_mul[1]      <= 16'sd0;
            c_bank_shift[0]    <= 6'd0;
            c_bank_shift[1]    <= 6'd0;
            c_bank_rnd_mode[0] <= 2'd0;
            c_bank_rnd_mode[1] <= 2'd0;

            c_rd_idx           <= 16'd0;
            rq_rd_idx          <= 16'd0;
            rq_wr_idx          <= 16'd0;
            rq_mul_out         <= 16'sd0;
            rq_shift_out       <= 6'd0;
            rq_rnd_mode_out    <= 2'd0;

            bank_full          <= 2'b00;
            bank_k_len[0]      <= 16'd0;
            bank_k_len[1]      <= 16'd0;
            bank_m_rows[0]     <= N_ARR[15:0];
            bank_m_rows[1]     <= N_ARR[15:0];
            bank_n_cols[0]     <= N_ARR[15:0];
            bank_n_cols[1]     <= N_ARR[15:0];
            bank_acc_mode[0]   <= 1'b0;
            bank_acc_mode[1]   <= 1'b0;
            bank_drain_en[0]   <= 1'b0;
            bank_drain_en[1]   <= 1'b0;
            bank_requant_en[0] <= 1'b0;
            bank_requant_en[1] <= 1'b0;
            bank_mul[0]        <= 16'sd0;
            bank_mul[1]        <= 16'sd0;
            bank_shift[0]      <= 6'd0;
            bank_shift[1]      <= 6'd0;
            bank_rnd_mode[0]   <= 2'd0;
            bank_rnd_mode[1]   <= 2'd0;
            bank_a_sel[0]      <= 1'b0;
            bank_a_sel[1]      <= 1'b0;
            bank_b_sel[0]      <= 1'b0;
            bank_b_sel[1]      <= 1'b0;

            total_cycles       <= 32'd0;
            compute_cycles     <= 32'd0;
            mem_rd_cycles      <= 32'd0;
            mem_wr_cycles      <= 32'd0;
            mem_stall_cycles   <= 32'd0;
        end else begin
            // Write-1-to-clear error status bits
            err_status <= err_status & ~err_clr;

            // Performance counters: reset when starting from idle, else saturate at 32'hFFFF_FFFF (R7)
            if (!busy && start) begin
                total_cycles     <= 32'd0;
                compute_cycles   <= 32'd0;
                mem_rd_cycles    <= 32'd0;
                mem_wr_cycles    <= 32'd0;
                mem_stall_cycles <= 32'd0;
            end else if (busy) begin
                if (total_cycles != 32'hFFFF_FFFF) begin
                    total_cycles <= total_cycles + 32'd1;
                end
                if ((cmp_state == C_COMPUTE) && (compute_cycles != 32'hFFFF_FFFF)) begin
                    compute_cycles <= compute_cycles + 32'd1;
                end
                if (mem_rd_req && (mem_rd_cycles != 32'hFFFF_FFFF)) begin
                    mem_rd_cycles <= mem_rd_cycles + 32'd1;
                end
                if (mem_wr_valid && (mem_wr_cycles != 32'hFFFF_FFFF)) begin
                    mem_wr_cycles <= mem_wr_cycles + 32'd1;
                end
                if ((rd_stall || wr_stall) && (mem_stall_cycles != 32'hFFFF_FFFF)) begin
                    mem_stall_cycles <= mem_stall_cycles + 32'd1;
                end
            end

            // Watchdog timer for stalled external memory handshakes (#8)
            if (rd_stall || wr_stall) begin
                if (wd_cnt != 32'hFFFF_FFFF) begin
                    wd_cnt <= wd_cnt + 32'd1;
                end
            end else begin
                wd_cnt <= 32'd0;
            end

            if (start && !cmd_ready) begin
                err_status[4] <= 1'b1; // ERR_BANK_OVF
            end

            if ((WD_CYCLES > 0) && (rd_stall || wr_stall) && (wd_cnt >= WD_CYCLES)) begin
                err_status[6]   <= 1'b1; // ERR_TIMEOUT
                ldr_state       <= L_IDLE;
                cmp_state       <= C_IDLE;
                drn_state       <= D_IDLE;
                bank_full       <= 2'b00;
                c_full          <= 2'b00;
                wr_bank         <= 1'b0;
                rd_bank         <= 1'b0;
                c_wr_bank       <= 1'b0;
                c_drn_bank      <= 1'b0;
                capture_pending <= 1'b0;
                wd_cnt          <= 32'd0;
            end else begin
                // Slot occupancy flags
                if (ldr_commit) begin
                    bank_full[wr_bank] <= 1'b1;
                end
                if (cmp_finishing) begin
                    bank_full[rd_bank] <= 1'b0;
                end

                // ---------------------------------------------------------
                // Loader FSM
                // ---------------------------------------------------------
                case (ldr_state)
                    L_IDLE: begin
                        if (start && cmd_ready) begin
                            if (cfg_k_zero)     err_status[0] <= 1'b1;
                            if (cfg_k_over)     err_status[1] <= 1'b1;
                            if (cfg_shift_over) err_status[2] <= 1'b1;
                            if (skip_a_stale || skip_b_stale) err_status[3] <= 1'b1;

                            ldr_k_len      <= k_len_clamped;
                            ldr_m_rows     <= m_rows_clamped;
                            ldr_n_cols     <= n_cols_clamped;
                            ldr_acc_mode   <= acc_mode;
                            ldr_drain_en   <= drain_en;
                            ldr_requant_en <= requant_en;
                            ldr_mul        <= requant_mul;
                            ldr_shift      <= shift_clamped;
                            ldr_rnd_mode   <= rnd_mode;
                            ldr_skip_b     <= skip_load_b;
                            ldr_a_int4     <= a_int4_mode;
                            ldr_w_int4     <= w_int4_mode;
                            k_base         <= 16'd0;
                            beat_idx       <= {IDX_W{1'b0}};
                            sub_beat       <= 16'd0;

                            if (!skip_load_a) begin
                                ldr_a_bank                     <= ~a_active_bank;
                                a_wr_bank                      <= ~a_active_bank;
                                a_active_bank                  <= ~a_active_bank;
                                a_loaded_k[~a_active_bank]     <= k_len_clamped;
                                a_bank_valid[~a_active_bank]   <= 1'b1;
                            end else begin
                                ldr_a_bank    <= a_active_bank;
                            end

                            if (!skip_load_b) begin
                                ldr_b_bank                     <= ~b_active_bank;
                                b_wr_bank                      <= ~b_active_bank;
                                b_active_bank                  <= ~b_active_bank;
                                b_loaded_k[~b_active_bank]     <= k_len_clamped;
                                b_bank_valid[~b_active_bank]   <= 1'b1;
                            end else begin
                                ldr_b_bank    <= b_active_bank;
                            end

                            if (skip_load_a && skip_load_b) begin
                                bank_k_len[wr_bank]      <= k_len_clamped;
                                bank_m_rows[wr_bank]     <= m_rows_clamped;
                                bank_n_cols[wr_bank]     <= n_cols_clamped;
                                bank_acc_mode[wr_bank]   <= acc_mode;
                                bank_drain_en[wr_bank]   <= drain_en;
                                bank_requant_en[wr_bank] <= requant_en;
                                bank_mul[wr_bank]        <= requant_mul;
                                bank_shift[wr_bank]      <= shift_clamped;
                                bank_rnd_mode[wr_bank]   <= rnd_mode;
                                bank_a_sel[wr_bank]      <= a_active_bank;
                                bank_b_sel[wr_bank]      <= b_active_bank;
                                wr_bank                  <= ~wr_bank;
                                ldr_state                <= L_IDLE;
                            end else if (skip_load_a) begin
                                ldr_state <= L_LOAD_B;
                            end else begin
                                ldr_state <= L_LOAD_A;
                            end
                        end
                    end

                    L_LOAD_A: begin
                        if (mem_rd_valid) begin
                            if (ldr_finishing_a) begin
                                k_base   <= 16'd0;
                                beat_idx <= {IDX_W{1'b0}};
                                sub_beat <= 16'd0;
                                if (ldr_skip_b) begin
                                    bank_k_len[wr_bank]      <= ldr_k_len;
                                bank_m_rows[wr_bank]     <= ldr_m_rows;
                                bank_n_cols[wr_bank]     <= ldr_n_cols;
                                    bank_m_rows[wr_bank]     <= ldr_m_rows;
                                    bank_n_cols[wr_bank]     <= ldr_n_cols;
                                    bank_acc_mode[wr_bank]   <= ldr_acc_mode;
                                    bank_drain_en[wr_bank]   <= ldr_drain_en;
                                    bank_requant_en[wr_bank] <= ldr_requant_en;
                                    bank_mul[wr_bank]        <= ldr_mul;
                                    bank_shift[wr_bank]      <= ldr_shift;
                                    bank_rnd_mode[wr_bank]   <= ldr_rnd_mode;
                                    bank_a_sel[wr_bank]      <= ldr_a_bank;
                                    bank_b_sel[wr_bank]      <= ldr_b_bank;
                                    wr_bank                  <= ~wr_bank;
                                    ldr_state                <= L_IDLE;
                                end else begin
                                    ldr_state <= L_LOAD_B;
                                end
                            end else if (cur_a_wide) begin
                                k_base   <= k_base + cur_a_slices;
                                beat_idx <= beat_idx + {{(IDX_W-1){1'b0}}, 1'b1};
                            end else begin
                                beat_idx <= beat_idx + {{(IDX_W-1){1'b0}}, 1'b1};
                                if (a_slice_last) begin
                                    sub_beat <= 16'd0;
                                    k_base   <= k_base + 16'd1;
                                end else begin
                                    sub_beat <= sub_beat + 16'd1;
                                end
                            end
                        end
                    end

                    L_LOAD_B: begin
                        if (mem_rd_valid) begin
                            if (ldr_finishing_b) begin
                                bank_k_len[wr_bank]      <= ldr_k_len;
                                bank_m_rows[wr_bank]     <= ldr_m_rows;
                                bank_n_cols[wr_bank]     <= ldr_n_cols;
                                bank_acc_mode[wr_bank]   <= ldr_acc_mode;
                                bank_drain_en[wr_bank]   <= ldr_drain_en;
                                bank_requant_en[wr_bank] <= ldr_requant_en;
                                bank_mul[wr_bank]        <= ldr_mul;
                                bank_shift[wr_bank]      <= ldr_shift;
                                bank_rnd_mode[wr_bank]   <= ldr_rnd_mode;
                                bank_a_sel[wr_bank]      <= ldr_a_bank;
                                bank_b_sel[wr_bank]      <= ldr_b_bank;
                                wr_bank                  <= ~wr_bank;
                                k_base                   <= 16'd0;
                                beat_idx                 <= {IDX_W{1'b0}};
                                sub_beat                 <= 16'd0;
                                ldr_state                <= L_IDLE;
                            end else if (cur_b_wide) begin
                                k_base   <= k_base + cur_b_slices;
                                beat_idx <= beat_idx + {{(IDX_W-1){1'b0}}, 1'b1};
                            end else begin
                                beat_idx <= beat_idx + {{(IDX_W-1){1'b0}}, 1'b1};
                                if (b_slice_last) begin
                                    sub_beat <= 16'd0;
                                    k_base   <= k_base + 16'd1;
                                end else begin
                                    sub_beat <= sub_beat + 16'd1;
                                end
                            end
                        end
                    end

                    default: ldr_state <= L_IDLE;
                endcase

                // ---------------------------------------------------------
                // Compute FSM (Engine 2)
                // ---------------------------------------------------------
                case (cmp_state)
                    C_IDLE: begin
                        if (bank_full[rd_bank] && (!bank_acc_mode[rd_bank] || !capture_pending)) begin
                            cmp_k_len      <= bank_k_len[rd_bank];
                            cmp_m_rows     <= bank_m_rows[rd_bank];
                            cmp_n_cols     <= bank_n_cols[rd_bank];
                            cmp_m_rows     <= bank_m_rows[rd_bank];
                            cmp_n_cols     <= bank_n_cols[rd_bank];
                            cmp_drain_en   <= bank_drain_en[rd_bank];
                            cmp_requant_en <= bank_requant_en[rd_bank];
                            cmp_mul        <= bank_mul[rd_bank];
                            cmp_shift      <= bank_shift[rd_bank];
                            cmp_rnd_mode   <= bank_rnd_mode[rd_bank];
                            a_rd_bank      <= bank_a_sel[rd_bank];
                            b_rd_bank      <= bank_b_sel[rd_bank];
                            cmp_cnt        <= 16'd0;
                            cmp_state      <= bank_acc_mode[rd_bank] ? C_PRIME : C_CLEAR;
                        end
                    end

                    C_CLEAR, C_PRIME: begin
                        cmp_cnt   <= 16'd0;
                        cmp_state <= (SRAM_LATENCY > 1) ? C_PRIME2 : C_COMPUTE;
                    end

                    C_PRIME2: begin
                        cmp_cnt   <= 16'd0;
                        cmp_state <= C_COMPUTE;
                    end

                    C_COMPUTE: begin
                        if (cmp_finishing) begin
                            rd_bank         <= ~rd_bank;
                            capture_pending <= cmp_drain_en;
                            if (cmp_drain_en) begin
                                cmp_state <= (!c_full[c_wr_bank]) ? C_CAPTURE : C_WAIT_C;
                            end else if (bank_full[~rd_bank]) begin
                                // Next tile already ready and no capture needed
                                cmp_k_len      <= bank_k_len[~rd_bank];
                                cmp_m_rows     <= bank_m_rows[~rd_bank];
                                cmp_n_cols     <= bank_n_cols[~rd_bank];
                                cmp_drain_en   <= bank_drain_en[~rd_bank];
                                cmp_requant_en <= bank_requant_en[~rd_bank];
                                cmp_mul        <= bank_mul[~rd_bank];
                                cmp_shift      <= bank_shift[~rd_bank];
                                cmp_rnd_mode   <= bank_rnd_mode[~rd_bank];
                                a_rd_bank      <= bank_a_sel[~rd_bank];
                                b_rd_bank      <= bank_b_sel[~rd_bank];
                                cmp_cnt        <= 16'd0;
                                cmp_state      <= bank_acc_mode[~rd_bank] ? C_PRIME : C_CLEAR;
                            end else begin
                                cmp_state <= C_IDLE;
                            end
                        end else begin
                            cmp_cnt <= cmp_cnt + 16'd1;
                        end
                    end

                    C_WAIT_C: begin
                        if (!c_full[c_wr_bank]) begin
                            cmp_state <= C_CAPTURE;
                        end
                    end

                    C_CAPTURE: begin
                        capture_pending               <= 1'b0;
                        c_full[c_wr_bank]             <= 1'b1;
                        c_bank_requant_en[c_wr_bank]  <= cmp_requant_en;
                        c_bank_mul[c_wr_bank]         <= cmp_mul;
                        c_bank_shift[c_wr_bank]       <= cmp_shift;
                        c_bank_rnd_mode[c_wr_bank]    <= cmp_rnd_mode;
                        c_wr_bank                     <= ~c_wr_bank;

                        if (bank_full[rd_bank]) begin
                            cmp_k_len      <= bank_k_len[rd_bank];
                            cmp_m_rows     <= bank_m_rows[rd_bank];
                            cmp_n_cols     <= bank_n_cols[rd_bank];
                            cmp_m_rows     <= bank_m_rows[rd_bank];
                            cmp_n_cols     <= bank_n_cols[rd_bank];
                            cmp_drain_en   <= bank_drain_en[rd_bank];
                            cmp_requant_en <= bank_requant_en[rd_bank];
                            cmp_mul        <= bank_mul[rd_bank];
                            cmp_shift      <= bank_shift[rd_bank];
                            cmp_rnd_mode   <= bank_rnd_mode[rd_bank];
                            a_rd_bank      <= bank_a_sel[rd_bank];
                            b_rd_bank      <= bank_b_sel[rd_bank];
                            cmp_cnt        <= 16'd0;
                            cmp_state      <= bank_acc_mode[rd_bank] ? C_PRIME : C_CLEAR;
                        end else begin
                            cmp_state <= C_IDLE;
                        end
                    end

                    default: cmp_state <= C_IDLE;
                endcase

                // ---------------------------------------------------------
                // Drain FSM (Engine 3, #1)
                // ---------------------------------------------------------
                case (drn_state)
                    D_IDLE: begin
                        if (c_full[c_drn_bank]) begin
                            drn_requant_en  <= c_bank_requant_en[c_drn_bank];
                            rq_mul_out      <= c_bank_mul[c_drn_bank];
                            rq_shift_out    <= c_bank_shift[c_drn_bank];
                            rq_rnd_mode_out <= c_bank_rnd_mode[c_drn_bank];
                            rq_rd_idx       <= 16'd0;
                            rq_wr_idx       <= 16'd0;
                            c_rd_idx        <= 16'd0;
                            drn_state       <= c_bank_requant_en[c_drn_bank] ? D_REQUANT : D_DRAIN;
                        end
                    end

                    D_REQUANT: begin
                        if ({16'd0, rq_rd_idx} < C_TOTAL_WORDS) begin
                            rq_rd_idx <= rq_rd_idx + 16'd1;
                        end
                        if (rq_out_valid) begin
                            if ({16'd0, rq_wr_idx} + 1 >= C_TOTAL_WORDS) begin
                                c_rd_idx  <= 16'd0;
                                drn_state <= D_DRAIN;
                            end else begin
                                rq_wr_idx <= rq_wr_idx + 16'd1;
                            end
                        end
                    end

                    D_DRAIN: begin
                        if (mem_wr_ready) begin
                            if ({16'd0, c_rd_idx} + {16'd0, drain_step} >= C_TOTAL_WORDS) begin
                                drn_state <= D_DRAIN_WAIT;
                            end else begin
                                c_rd_idx <= c_rd_idx + drain_step;
                            end
                        end
                    end

                    D_DRAIN_WAIT: begin
                        if (!wr_skid_busy) begin
                            c_full[c_drn_bank] <= 1'b0;
                            c_drn_bank         <= ~c_drn_bank;
                            drn_state          <= D_DONE;
                        end
                    end

                    D_DONE: begin
                        if (c_full[c_drn_bank]) begin
                            drn_requant_en  <= c_bank_requant_en[c_drn_bank];
                            rq_mul_out      <= c_bank_mul[c_drn_bank];
                            rq_shift_out    <= c_bank_shift[c_drn_bank];
                            rq_rnd_mode_out <= c_bank_rnd_mode[c_drn_bank];
                            rq_rd_idx       <= 16'd0;
                            rq_wr_idx       <= 16'd0;
                            c_rd_idx        <= 16'd0;
                            drn_state       <= c_bank_requant_en[c_drn_bank] ? D_REQUANT : D_DRAIN;
                        end else begin
                            drn_state <= D_IDLE;
                        end
                    end

                    default: drn_state <= D_IDLE;
                endcase
            end
        end
    end

`ifdef ASSERT_ON
    reg prev_done_chk;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            prev_done_chk <= 1'b0;
        end else begin
            prev_done_chk <= done;
            if (cmp_state == C_PRIME && capture_pending) begin
                $error("R4 violation: C_PRIME entered while capture_pending is high");
            end
            if (ldr_commit && bank_full[wr_bank]) begin
                $error("Bank overflow: ldr_commit when bank_full[wr_bank] is already 1");
            end
            if (buf_rd_en && a_wr_en && (a_wr_bank == a_rd_bank)) begin
                $error("Bank collision: Loader and Compute accessing same A bank");
            end
            if (buf_rd_en && b_wr_en && (b_wr_bank == b_rd_bank)) begin
                $error("Bank collision: Loader and Compute accessing same B bank");
            end
            if (c_capture_en && c_full[c_wr_bank]) begin
                $error("C-buffer overflow: c_capture_en when c_full[c_wr_bank] is already 1");
            end
            if (c_capture_en && (drn_state != D_IDLE) && (drn_state != D_DONE) && (c_wr_bank == c_drn_bank)) begin
                $error("C-buffer collision: c_capture_en target bank matches active drain bank");
            end
            if (prev_done_chk && done) begin
                $error("Protocol error: done is not a 1-cycle pulse");
            end
            if (done && !busy) begin
                $error("Protocol error: done asserted while busy is low");
            end
            if (mem_rd_req && mem_rd_valid && (&beat_idx) && !ldr_finishing_a && !ldr_finishing_b) begin
                $error("R6 error: mem_rd_idx wrapped");
            end
        end
    end
`endif

endmodule
