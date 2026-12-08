`timescale 1ns / 1ps

// 板级顶层：把 qcm_top 接到凌智 EP4CE10E22C8 核心板 + AD/DA 模块上。
//
// 时钟结构（2026-12 起）：
//   板载 50 MHz (PIN_23) --> pll_core
//        clk_sys = 100 MHz   逻辑主时钟（UART、帧、命令、DDS、鉴相、PI 全部在这）
//        clk_smp =  50 MHz   clk_adc / clk_dac，AD9226 上限 65 MSPS，留 1.3 倍余量
//   采样链路并不是"每拍都算一次"，而是靠 sample_ce 每 SAMPLE_DIV 拍放行一次，
//   所以 2000 点的积分窗、freq_tuning_word 的标定口径、kp/ki 的整定值全部与
//   50 MHz 单时钟的老设计逐位等价。100 MHz 只是把时序预算从 20 ns 收到 10 ns，
//   顺便给以后换 100 MSPS 的 ADC（AD9235-105 / AD9255-125）留好升级口：
//   到时候把 SAMPLE_DIV 改成 1、把 ADC 时钟接到 clk_sys 即可。
module board_top #(
    parameter int IN_MHZ   = 50,            // 板载晶振
    parameter int CLK_MULT = 20,            // clk_sys = IN_MHZ * CLK_MULT / CLK_DIV
    parameter int CLK_DIV  = 10,
    parameter int SMP_MULT = 20,            // clk_smp = IN_MHZ * SMP_MULT / SMP_DIV
    parameter int SMP_DIV  = 20,            // （20/20 就是等于晶振频率 50 MHz）
    parameter int BAUD     = 1_000_000
) (
    input  wire       clk,      // PIN_23  50 MHz 有源晶振
    input  wire       nrst,     // PIN_24  复位键，低有效
    input  wire       uart_rx,  // PIN_2   USART1_RX
    output wire       uart_tx,  // PIN_1   USART1_TX

    input  wire [11:0] adc_in12, // AD9226 D11..D0（offset binary）
    output wire [7:0] dac_out,  // AD9708 D7..D0

    output wire       clk_adc,  // PIN_143 送给 AD 的采样时钟
    output wire       clk_dac,  // PIN_72  送给 DA 的更新时钟
    output wire [2:0] led       // 三色 LED：{R,G,B}
);

    // ------------------------------------------------------------ 时钟
    // 只改上面四个倍频参数，下面几个派生量自动跟着走，避免"改了倍频忘了改
    // UART 分频 / 采样使能比例"这类对不上的问题。
    localparam int CLK_SYS_MHZ = IN_MHZ * CLK_MULT / CLK_DIV;
    localparam int CLK_SMP_MHZ = IN_MHZ * SMP_MULT / SMP_DIV;
    localparam int SAMPLE_DIV  = CLK_SYS_MHZ / CLK_SMP_MHZ;  // 必须整除
    localparam int CLK_HZ      = CLK_SYS_MHZ * 1000000;

    wire clk_sys;
    wire clk_smp;
    wire pll_locked;

    pll_core #(
        .IN_MHZ  (IN_MHZ),
        .MULT    (CLK_MULT),
        .DIV     (CLK_DIV),
        .SMP_MULT(SMP_MULT),
        .SMP_DIV (SMP_DIV)
    ) u_pll (
        .clk_in (clk),
        .clk_sys(clk_sys),
        .clk_smp(clk_smp),
        .locked (pll_locked)
    );

    // ------------------------------------------------------------ 复位
    // 异步置位（按键按下 或 PLL 未锁定），clk_sys 域内同步释放。
    // PLL 未锁定时把逻辑按住，避免上电瞬间跑到 100 MHz 之外的乱时钟上。
    wire arst = ~nrst | ~pll_locked;

    reg [1:0] rst_sync;
    always @(posedge clk_sys or posedge arst) begin
        if (arst) rst_sync <= 2'b11;
        else      rst_sync <= {rst_sync[0], 1'b0};
    end
    wire reset = rst_sync[1];

    // ------------------------------------------------------------ 采样使能
    localparam int CE_W = (SAMPLE_DIV > 1) ? $clog2(SAMPLE_DIV) : 1;

    reg [CE_W-1:0] ce_cnt;
    always @(posedge clk_sys or posedge arst) begin
        if (arst) ce_cnt <= '0;
        else if (ce_cnt == CE_W'(SAMPLE_DIV - 1)) ce_cnt <= '0;
        else ce_cnt <= ce_cnt + 1'b1;
    end

    wire ce_tick   = (ce_cnt == CE_W'(SAMPLE_DIV - 1));
    wire sample_ce = (SAMPLE_DIV == 1) ? 1'b1 : ce_tick;

    // ------------------------------------------------------------ 数据
    // AD9226 是 offset-binary，先翻最高位转补码，再打一拍进逻辑。
    //
    // 这一拍是必须的：不寄存时 adc_in12 直接连到 phase_detector 的 DSP 乘法器，
    // 引脚->DSP 输入端的布线 4.94 ns + 乘法器本身 3.93 ns + 引脚缓冲 0.86 ns，
    // 一共 9.8 ns；而 100 MHz 下从采样沿算起只有 9.73 ns 可用（见 sta_pll_b），
    // 差 2.9 ns。打一拍后路径拆成"引脚->FF（约 4.7 ns）"和"FF->DSP->i_product
    // （约 7 ns）"两段，两段都有 2 ns 以上余量。
    //
    // 代价：整条采样链多 1 个样点（20 ns）的固定延迟。纯延迟，鉴相零点由自标定
    // 吸收；对相位斜率的影响是 360°/fs 量级（1 kHz 只挪 0.0072°），可以忽略。
    wire signed [11:0] adc12_raw = adc_in12 ^ 12'h800;

    reg signed [11:0] adc12;
    always @(posedge clk_sys) adc12 <= adc12_raw;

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
        .clk             (clk_sys),
        .ce              (sample_ce),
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

    // AD/DA 的转换时钟来自 PLL 第二路，与 clk_sys 同相、边沿对齐。
    assign clk_adc = clk_smp;
    assign clk_dac = clk_smp;

    // led[0]=B(PIN_10) 锁定, led[1]=G(PIN_11) 忙, led[2]=R(PIN_7) 耗散模式
    assign led = {diss_enable, status_led[1], status_led[2]};

endmodule
