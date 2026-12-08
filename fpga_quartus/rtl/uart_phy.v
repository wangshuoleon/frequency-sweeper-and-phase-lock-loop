`timescale 1ns / 1ps

// 8N1 UART，收发一体。
//
// 接收按位中点采样：检测到起始位下降沿后等半个位周期，再逐位采样，
// 这样对时钟偏差的容忍度是 ±半个位宽，而不是 ±四分之一个。
module uart_phy #(
    parameter int CLK_HZ = 50_000_000,
    parameter int BAUD   = 1_000_000
) (
    input  wire       clk,
    input  wire       reset,

    input  wire       rx,
    output reg  [7:0] rx_data,
    output reg        rx_valid,

    input  wire [7:0] tx_data,
    input  wire       tx_start,
    output reg        tx_busy,
    output wire       tx
);

    localparam int DIV = CLK_HZ / BAUD;
    localparam int HALF = DIV / 2;
    localparam int CW = $clog2(DIV + 1);

    // ------------------------------------------------------------- 接收
    reg [1:0]  rxd;           // 两级同步，防亚稳态
    reg [CW-1:0] rx_cnt;
    reg [3:0]  rx_bit;
    reg        rx_busy;

    wire rx_fall = rxd[1] & ~rxd[0];

    always @(posedge clk or posedge reset) begin
        if (reset) begin
            rxd      <= 2'b11;
            rx_cnt   <= '0;
            rx_bit   <= 4'd0;
            rx_busy  <= 1'b0;
            rx_data  <= 8'd0;
            rx_valid <= 1'b0;
        end else begin
            rxd      <= {rxd[0], rx};
            rx_valid <= 1'b0;

            if (!rx_busy) begin
                if (rx_fall) begin
                    rx_busy <= 1'b1;
                    rx_cnt  <= CW'(HALF - 1);
                    rx_bit  <= 4'd0;
                end
            end else if (rx_cnt == '0) begin
                rx_cnt <= CW'(DIV - 1);
                if (rx_bit == 4'd0) begin
                    // 起始位中点，确认确实是低电平（滤掉毛刺）
                    if (rxd[1]) begin
                        rx_busy <= 1'b0;
                    end else begin
                        rx_bit <= 4'd1;
                    end
                end else if (rx_bit <= 4'd8) begin
                    rx_data[rx_bit-1] <= rxd[1];
                    rx_bit <= rx_bit + 4'd1;
                end else begin
                    rx_busy  <= 1'b0;
                    rx_valid <= 1'b1;
                end
            end else begin
                rx_cnt <= rx_cnt - 1'b1;
            end
        end
    end

    // ------------------------------------------------------------- 发送
    reg [CW-1:0] tx_cnt;
    reg [3:0]    tx_bit;
    reg [9:0]    tx_sr;

    assign tx = tx_sr[0];

    always @(posedge clk or posedge reset) begin
        if (reset) begin
            tx_busy <= 1'b0;
            tx_cnt  <= '0;
            tx_bit  <= 4'd0;
            tx_sr   <= 10'h3FF;   // 空闲为高
        end else if (!tx_busy) begin
            if (tx_start) begin
                tx_sr   <= {1'b1, tx_data, 1'b0};  // 停止位 + 数据 + 起始位
                tx_busy <= 1'b1;
                tx_cnt  <= CW'(DIV - 1);
                tx_bit  <= 4'd0;
            end
        end else if (tx_cnt == '0) begin
            tx_cnt <= CW'(DIV - 1);
            if (tx_bit == 4'd9) begin
                tx_busy <= 1'b0;
            end else begin
                tx_sr  <= {1'b1, tx_sr[9:1]};
                tx_bit <= tx_bit + 4'd1;
            end
        end else begin
            tx_cnt <= tx_cnt - 1'b1;
        end
    end

endmodule
