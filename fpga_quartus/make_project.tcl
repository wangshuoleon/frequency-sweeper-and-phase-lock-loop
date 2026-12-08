# make_project.tcl —— 在 quartus_sh 的 Tcl console 里从零建工程
# 用法：quartus_sh -t make_project.tcl
#
# 引脚来源：
#   CLK1 / NRST_F / USART1 / LED  —— 《EP4CE10E22 开发指南 V1.0》表 1.3.2.1
#   ADC / DAC / 转换时钟          —— 原 pll_frequency_sweeper.qsf（AD/DA 模块）

package require ::quartus::project

set proj qcm_board

project_new $proj -revision $proj -overwrite

set_global_assignment -name FAMILY "Cyclone IV E"
set_global_assignment -name DEVICE EP4CE10E22C8
set_global_assignment -name TOP_LEVEL_ENTITY board_top
set_global_assignment -name PROJECT_OUTPUT_DIRECTORY output_files
set_global_assignment -name SDC_FILE qcm_board.sdc
set_global_assignment -name NUM_PARALLEL_PROCESSORS 2

# 物理综合：让 fitter 在布局之后再做一遍组合逻辑重综合/寄存器复制。
# 插了 PLL 之后 Fmax 从 103.8 掉到 101.6（纯布局扰动，不是逻辑变慢），
# 打开这两项把余量找回来。注意不要开 REGISTER_RETIMING —— 它会改变流水级数，
# qcm_top 里那套"7 拍延迟"对不上就全乱了。
set_global_assignment -name PHYSICAL_SYNTHESIS_COMBO_LOGIC ON
set_global_assignment -name PHYSICAL_SYNTHESIS_REGISTER_DUPLICATION ON

# ---------------------------------------------------------------- 源文件
# 全部按 SystemVerilog 解析：几个 .v 里用了 parameter int / $clog2
#
# 时钟倍频比不在这里改：改 rtl/board_top.sv 的 CLK_MULT / CLK_DIV
# （clk_sys = 50MHz * CLK_MULT / CLK_DIV），CLK_HZ 与 SAMPLE_DIV 由它自动推出。
#   100 MHz(默认): CLK_MULT=20 CLK_DIV=10
#    75 MHz       : CLK_MULT=15 CLK_DIV=10
#    50 MHz       : CLK_MULT=10 CLK_DIV=10
set srcs [list \
    rtl/board_top.sv          \
    rtl/pll_core.v            \
    rtl/qcm_top.sv            \
    rtl/frequency_sweeper.v   \
    rtl/dds_sine_generator.sv \
    rtl/phase_detector.v      \
    rtl/pll_controller.v      \
    rtl/qcm_cmd.v             \
    rtl/frame_rx.v            \
    rtl/frame_tx.v            \
    rtl/crc16.v               \
    rtl/uart_phy.v            \
]
foreach f $srcs {
    set_global_assignment -name SYSTEMVERILOG_FILE $f
}

# ---------------------------------------------------------------- 引脚
proc pin {name loc} {
    set_location_assignment $loc -to $name
    set_instance_assignment -name IO_STANDARD "3.3-V LVTTL" -to $name
}

pin clk      PIN_23
pin nrst     PIN_24
pin uart_rx  PIN_2
pin uart_tx  PIN_1

# AD9226：D11..D0（《EP4CE10E22 开发指南》图 19.6.2.1）
pin adc_in12[11] PIN_126
pin adc_in12[10] PIN_129
pin adc_in12[9]  PIN_128
pin adc_in12[8]  PIN_133
pin adc_in12[7]  PIN_132
pin adc_in12[6]  PIN_136
pin adc_in12[5]  PIN_135
pin adc_in12[4]  PIN_138
pin adc_in12[3]  PIN_137
pin adc_in12[2]  PIN_142
pin adc_in12[1]  PIN_141
pin adc_in12[0]  PIN_144

# AD9708：D7..D0
pin dac_out[7] PIN_55
pin dac_out[6] PIN_54
pin dac_out[5] PIN_53
pin dac_out[4] PIN_52
pin dac_out[3] PIN_51
pin dac_out[2] PIN_50
pin dac_out[1] PIN_49
pin dac_out[0] PIN_46

pin clk_adc PIN_143
pin clk_dac PIN_72

pin led[0]  PIN_10
pin led[1]  PIN_11
pin led[2]  PIN_7

export_assignments
project_close
puts "== project $proj created =="
