`timescale 1ns / 1ps

// 组帧发送：AA 55 | LEN | TYPE | SEQ | PAYLOAD[LEN] | CRC16
//
// 和 frame_rx 对称。载荷从外部的 tx_mem 组合读出（`mem_addr`/`mem_data`），
// 这样多种响应可以复用同一块缓冲区。
//
// ---- 为什么要多一个 FETCH 状态（2026-12 为 100 MHz 而改）----
// 原来 IDLE 之后直接进 PREP，一拍里同时干三件事：
//   ① idx 与 (5+len) 求比较（两个 8 位加法/比较）
//   ② 六选一挑出当前字节（还要跨到 tx_mem 的 60 项 ROM 去读）
//   ③ 用挑出来的字节做 CRC 的 8 次移位异或
// 实测这一条 14.5 ns，全设计被它封在 60 MHz，而 pll_controller 那边
// 早就富余了。现在拆成：
//   FETCH：算边界 + 挑字节 → 打进 byte_r，同时把 crc_step 也打一拍
//   PREP ：用 byte_r 驱动 UART，同时 CRC 吞掉 byte_r
// 每字节多花 1 拍，而 1 Mbaud 一个字节要 100 拍，代价为零。
//
// 边界值 pre_lim 每帧只算一次（在 IDLE 里），不再每字节算两遍。
module frame_tx #(
    parameter int MAXPAY = 60
) (
    input  wire       clk,
    input  wire       reset,

    input  wire       start,
    input  wire [7:0] tx_type,
    input  wire [7:0] tx_seq,
    input  wire [7:0] tx_len,

    output wire [5:0] mem_addr,
    input  wire [7:0] mem_data,

    output reg  [7:0] u_tx_data,
    output reg        u_tx_start,
    input  wire       u_tx_busy,
    output reg        busy
);

    localparam [2:0] IDLE      = 3'd0,
                     FETCH     = 3'd1,
                     PREP      = 3'd2,
                     WAIT_BUSY = 3'd3,
                     WAIT_IDLE = 3'd4;

    reg [2:0]  st;
    reg [7:0]  idx;
    reg [7:0]  len_r;
    reg [7:0]  type_r, seq_r;
    reg [15:0] crc_tx;

    // 帧尾下标：5 + len_r。每帧算一次，供下面三处比较共用。
    // 用 9 位防溢出（len 最大 60）。
    reg  [8:0] pre_lim;

    // 当前字节已经寄存好，CRC 只用它，不再经过长 mux
    reg  [7:0] byte_r;
    reg        crc_step_r;

    wire [15:0] crc_out;
    wire [8:0]  idx9 = {1'b0, idx};

    wire is_fix = (idx < 8'd5);
    wire is_pay = (idx >= 8'd5) && (idx9 < pre_lim);

    wire [7:0] mem_idx = is_pay ? (idx - 8'd5) : 8'd0;
    assign mem_addr = mem_idx[5:0];

    // 挑字节：固定头 5 个 + 载荷 + CRC 两字节。
    // 用 mem_addr 让综合器把载荷那一路直接接到 ROM 输出，
    // 而不是绕一圈又回来做 60 项的 mux。
    wire [7:0] cur =
        !is_fix ? (is_pay ? mem_data :
                    ((idx9 == pre_lim) ? crc_out[7:0] : crc_out[15:8]))
                : ((idx == 8'd0) ? 8'hAA :
                   (idx == 8'd1) ? 8'h55 :
                   (idx == 8'd2) ? len_r :
                   (idx == 8'd3) ? type_r :
                                   seq_r);

    // 这个字节要不要进 CRC：LEN、TYPE、SEQ、PAYLOAD 都进，AA 55 不进
    wire crc_step_c = (idx >= 8'd2) && (idx9 < pre_lim);

    crc16 u_crc (
        .clk(clk), .reset(reset),
        .init(st == IDLE && start),
        .step(crc_step_r), .din(byte_r), .crc(crc_out)
    );

    always @(posedge clk or posedge reset) begin
        if (reset) begin
            st         <= IDLE;
            idx        <= 8'd0;
            len_r      <= 8'd0;
            type_r     <= 8'd0;
            seq_r      <= 8'd0;
            pre_lim    <= 9'd0;
            byte_r     <= 8'd0;
            crc_step_r <= 1'b0;
            u_tx_data  <= 8'd0;
            u_tx_start <= 1'b0;
            busy       <= 1'b0;
            crc_tx     <= 16'd0;
        end else begin
            // 默认
            crc_step_r <= 1'b0;
            u_tx_start <= 1'b0;

            case (st)
                IDLE: begin
                    busy <= 1'b0;
                    if (start) begin
                        len_r   <= tx_len;
                        type_r  <= tx_type;
                        seq_r   <= tx_seq;
                        pre_lim <= {1'b0, tx_len} + 9'd5;
                        idx     <= 8'd0;
                        busy    <= 1'b1;
                        st      <= FETCH;
                    end
                end

                // 只干两件事：挑字节、打 CRC 步进脉冲。都进寄存器。
                FETCH: begin
                    byte_r     <= cur;
                    crc_step_r <= crc_step_c;
                    st         <= PREP;
                end

                PREP: begin
                    u_tx_data  <= byte_r;
                    u_tx_start <= 1'b1;
                    st         <= WAIT_BUSY;
                end

                WAIT_BUSY: begin
                    if (u_tx_busy) st <= WAIT_IDLE;
                end

                WAIT_IDLE: begin
                    if (!u_tx_busy) begin
                        if (idx9 == pre_lim + 9'd1) begin   // 发完 CRC 高字节
                            st <= IDLE;
                        end else begin
                            idx <= idx + 8'd1;
                            st  <= FETCH;
                        end
                    end
                end

                default: st <= IDLE;
            endcase
        end
    end

endmodule
