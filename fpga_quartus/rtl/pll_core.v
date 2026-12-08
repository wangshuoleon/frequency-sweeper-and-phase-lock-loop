`timescale 1ns / 1ps

// 板载 50 MHz 晶振 -> 两路时钟
//   clk_sys : 逻辑主时钟，默认 100 MHz（= IN_MHZ * MULT / DIV）
//   clk_smp : 采样时钟，送 AD9226 / AD9708，默认 50 MHz（= IN_MHZ * SMP_MULT / SMP_DIV）
//
// 为什么两路都要从 PLL 出来、且相位都取 0：
//   1. clk_smp 是 clk_sys 的 1/2 分频、边沿对齐，ADC 在 clk_smp 上升沿后 tOD 才换数据，
//      FPGA 在紧接着的 clk_sys 上升沿（+10 ns）抓，数据已经稳了一个完整窗口。
//      —— 如果 clk_smp 改用寄存器分频，边沿会被 Tco 拖后 ~3 ns，抓拍点就只剩 ~0.5 ns 余量。
//   2. 两路同相，DAC 抓 dac_data 的行为与原来 clk_adc=clk 时完全一致（固定延迟 1 个样点），
//      不会因为相位改变而挪动鉴相的参考零点。
//
// Cyclone IV E 的 VCO 必须落在 600~1300 MHz，所以 50->100 MHz 不能写成 M=2/N=1
// （那样 VCO 只有 100 MHz，Quartus 会报 VCO out of range）。
// 这里按 M=20 / N=1 把 VCO 推到 1000 MHz，再各自用后分频器分到 100 / 50 MHz。
//
// 改频率时只动参数，别动结构：
//   100 MHz : MULT=20 DIV=10 SMP_MULT=20 SMP_DIV=20
//    75 MHz : MULT=15 DIV=10 SMP_MULT=20 SMP_DIV=20
//    50 MHz : MULT=10 DIV=10 SMP_MULT=20 SMP_DIV=20   (clk_sys 与 clk_smp 同频同相)
//   125 MHz : MULT=25 DIV=10 SMP_MULT=25 SMP_DIV=25
// 注意 clk_sys 是 clk_smp 的整数倍；采样侧的 SAMPLE_DIV 要跟着改，见 board_top。
module pll_core #(
    parameter int IN_MHZ   = 50,
    parameter int MULT     = 20,
    parameter int DIV      = 10,
    parameter int SMP_MULT = 20,
    parameter int SMP_DIV  = 20
) (
    input  wire clk_in,   // 板载晶振，50 MHz
    output wire clk_sys,  // 逻辑主时钟
    output wire clk_smp,  // AD/DA 采样时钟
    output wire locked
);

    wire [5:0] clk_bus;
    wire       lkd;

    altpll u_altpll (
        .inclk  ({1'b0, clk_in}),
        .clk    (clk_bus),
        .locked (lkd)
    );

    defparam u_altpll.intended_device_family = "Cyclone IV E";
    defparam u_altpll.lpm_type               = "altpll";
    defparam u_altpll.operation_mode         = "NORMAL";
    defparam u_altpll.pll_type               = "AUTO";
    defparam u_altpll.bandwidth_type         = "AUTO";
    defparam u_altpll.compensate_clock       = "CLK0";

    // 输入频率以 ps 为单位（50 MHz -> 20000 ps）
    defparam u_altpll.inclk0_input_frequency = 1000000 / IN_MHZ;

    defparam u_altpll.clk0_divide_by    = DIV;
    defparam u_altpll.clk0_multiply_by  = MULT;
    defparam u_altpll.clk0_duty_cycle   = 50;
    defparam u_altpll.clk0_phase_shift  = "0";

    defparam u_altpll.clk1_divide_by    = SMP_DIV;
    defparam u_altpll.clk1_multiply_by  = SMP_MULT;
    defparam u_altpll.clk1_duty_cycle   = 50;
    defparam u_altpll.clk1_phase_shift  = "0";

    defparam u_altpll.port_clk0   = "PORT_USED";
    defparam u_altpll.port_clk1   = "PORT_USED";
    defparam u_altpll.port_locked = "PORT_USED";
    defparam u_altpll.port_inclk0 = "PORT_USED";

    assign clk_sys = clk_bus[0];
    assign clk_smp = clk_bus[1];
    assign locked  = lkd;

endmodule
