`timescale 1ns / 1ps

// CRC-16/CCITT-FALSE：poly 0x1021，init 0xFFFF，不反转，无 xorout。
// 选它是因为查表不需要、逐位实现只要一个 8 次循环，而且和
// Python 的 binascii.crc_hqx(data, 0xFFFF) 完全一致——上位机不用自己写。
module crc16 (
    input  wire        clk,
    input  wire        reset,
    input  wire        init,      // 拉高一拍，把 CRC 置为 0xFFFF
    input  wire        step,      // 拉高一拍，吞掉一个字节
    input  wire [7:0]  din,
    output reg  [15:0] crc
);

    function automatic [15:0] crc_byte(input [15:0] c, input [7:0] d);
        integer i;
        reg [15:0] t;
        begin
            t = c ^ {d, 8'h00};
            for (i = 0; i < 8; i = i + 1)
                t = t[15] ? ((t << 1) ^ 16'h1021) : (t << 1);
            crc_byte = t;
        end
    endfunction

    always @(posedge clk or posedge reset) begin
        if (reset)    crc <= 16'hFFFF;
        else if (init) crc <= 16'hFFFF;
        else if (step) crc <= crc_byte(crc, din);
    end

endmodule
