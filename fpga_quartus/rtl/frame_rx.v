`timescale 1ns / 1ps

// 帧解析：AA 55 | LEN | TYPE | SEQ | PAYLOAD[LEN] | CRC16
//
// CRC 覆盖 LEN..PAYLOAD。伪帧头（payload 里出现 AA 55）由 CRC 兜住：
// 校验失败只丢这一帧，回 HUNT 重新找同步头，不锁死。
module frame_rx #(
    parameter int MAXPAY = 60
) (
    input  wire       clk,
    input  wire       reset,

    input  wire [7:0] rx_data,
    input  wire       rx_valid,

    output reg        frame_valid,
    output reg  [7:0] frame_type,
    output reg  [7:0] frame_seq,
    output reg  [7:0] frame_len,
    output reg        crc_err,

    // 载荷写出（写入上位机看不到的 rx_mem）
    output reg        byte_we,
    output reg  [5:0] byte_addr,
    output reg  [7:0] byte_data
);

    localparam [3:0]
        HUNT = 4'd0, SYNC = 4'd1, LEN = 4'd2, TYPE = 4'd3,
        SEQ  = 4'd4, PAY  = 4'd5, CRC0 = 4'd6, CRC1 = 4'd7;

    reg [3:0]  st;
    reg [7:0]  len_r;
    reg [5:0]  pcnt;
    reg [15:0] crc_rx;

    wire [15:0] crc_next;
    crc16 u_crc (
        .clk(clk), .reset(reset),
        .init(st == HUNT),
        .step(rx_valid && (st == LEN || st == TYPE || st == SEQ || st == PAY)),
        .din(rx_data), .crc(crc_next)
    );

    always @(posedge clk or posedge reset) begin
        if (reset) begin
            st          <= HUNT;
            frame_valid <= 1'b0;
            frame_type  <= 8'd0;
            frame_seq   <= 8'd0;
            frame_len   <= 8'd0;
            crc_err     <= 1'b0;
            byte_we     <= 1'b0;
            byte_addr   <= 6'd0;
            byte_data   <= 8'd0;
            len_r       <= 8'd0;
            pcnt        <= 6'd0;
            crc_rx      <= 16'd0;
        end else begin
            frame_valid <= 1'b0;
            crc_err     <= 1'b0;
            byte_we     <= 1'b0;

            if (rx_valid) begin
                case (st)
                    HUNT: if (rx_data == 8'hAA) st <= SYNC;

                    SYNC: st <= (rx_data == 8'h55) ? LEN : HUNT;

                    LEN: begin
                        if (rx_data > MAXPAY) begin
                            st <= HUNT;
                        end else begin
                            len_r <= rx_data;
                            pcnt  <= 6'd0;
                            // 注意：LEN 之后必须走 TYPE/SEQ，即使 payload 为空。
                            // 早期版本在这里直接跳 CRC0，导致零长度帧（PING/ABORT）
                            // 把 TYPE、SEQ 两个字节当成 CRC 吃掉了。
                            st <= TYPE;
                        end
                    end

                    TYPE: begin
                        frame_type <= rx_data;
                        st <= SEQ;
                    end

                    SEQ: begin
                        frame_seq <= rx_data;
                        st <= (len_r == 8'd0) ? CRC0 : PAY;
                    end

                    PAY: begin
                        byte_we   <= 1'b1;
                        byte_addr <= pcnt;
                        byte_data <= rx_data;
                        if (pcnt + 6'd1 >= len_r[5:0]) begin
                            st <= CRC0;
                        end else begin
                            pcnt <= pcnt + 6'd1;
                        end
                    end

                    CRC0: begin
                        crc_rx[7:0] <= rx_data;
                        st <= CRC1;
                    end

                    CRC1: begin
                        if ({rx_data, crc_rx[7:0]} == crc_next) begin
                            frame_valid <= 1'b1;
                            frame_len   <= len_r;
                        end else begin
                            crc_err <= 1'b1;
                        end
                        st <= HUNT;
                    end

                    default: st <= HUNT;
                endcase
            end
        end
    end

endmodule