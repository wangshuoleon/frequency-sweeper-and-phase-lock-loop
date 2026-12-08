`timescale 1ns / 1ps

// 板级顶层：把 qcm_top 接到凌智 EP4CE10E22C8 核心板 + AD/DA 模块上。
//
// 与仿真顶层的差别只有三处：
//   1. 板上复位键 NRST_F 低有效，这里取反；
//   2. 板上 AD9280 是 8 位 offset-binary，设计内部要 12 位补码，左对齐补 4 个 0；
//   3. 观测口（dds_freq / i_component / ...）在板级不引出，悬空即可。
module board_top #(
    parameter int CLK_HZ = 50_000_000,
    parameter int BAUD   = 1_000_000
) (
    input  wire       clk,      // PIN_23  50 MHz 系统时钟
    input  wire       nrst,     // PIN_24  复位键，低有效
    input  wire       uart_rx,  // PIN_2   USART1_RX
    output wire       uart_tx,  // PIN_1   USART1_TX

    input  wire [11:0] adc_in12, // AD9226 D11..D0（offset binary）
    output wire [7:0] dac_out,  // AD9708 D7..D0

    output wire       clk_adc,  // PIN_99  送给 AD 的采样时钟
    output wire       clk_dac,  // PIN_72  送给 DA 的更新时钟
    output wire [2:0] led       // 三色 LED：{R,G,B}
);

    wire reset = ~nrst;

    // 12 位 offset-binary -> 二进制补码
    wire signed [11:0] adc12 = adc_in12 ^ 12'h800;

    wire [31:0]         dds_freq;
    wire                frequency_update, data_valid, locked, diss_enable;
    wire signed [39:0]  i_component, q_component;
    wire signed [31:0]  pll_offset;
    wire [31:0]         dds_phase;
    wire [7:0]          status_led;
    wire [7:0]          q_dac_unused;

    qcm_top #(
        .CLK_HZ(CLK_HZ),
        .BAUD  (BAUD)
    ) u_qcm (
        .clk             (clk),
        .reset           (reset),
        .uart_rx         (uart_rx),
        .uart_tx         (uart_tx),
        .adc_in          (adc12),
        .dac_out         (dac_out),
        .q_dac_out       (q_dac_unused),
        .dds_freq        (dds_freq),
        .frequency_update(frequency_update),
        .data_valid      (data_valid),
        .i_component     (i_component),
        .q_component     (q_component),
        .locked          (locked),
        .pll_offset      (pll_offset),
        .diss_enable     (diss_enable),
        .dds_phase       (dds_phase),
        .status_led      (status_led)
    );

    // AD/DA 模块的转换时钟由 FPGA 产生，这里都用系统时钟
    assign clk_adc = clk;
    assign clk_dac = clk;

    // led[0]=B(PIN_10) 锁定, led[1]=G(PIN_11) 忙, led[2]=R(PIN_7) 耗散模式
    assign led = {diss_enable, status_led[1], status_led[2]};

endmodule
