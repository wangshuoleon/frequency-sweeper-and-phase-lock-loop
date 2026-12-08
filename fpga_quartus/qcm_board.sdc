# 时序约束 —— 50 MHz 晶振进、PLL 倍频后的双时钟结构
#
# 关键一点：create_clock 必须写 20.000 ns，这是 PIN_23 上真实的晶振频率。
# 100 MHz 是 PLL 倍频出来的，不能写成 [get_ports clk] 10 ns —— 那等于谎报输入，
# derive_pll_clocks 会按 10 ns 参考去推 VCO，报出来的频率没有意义。
#
# 约束链：clk50(20ns) --> PLL --> clk[0]=100 MHz 逻辑主时钟
#                             --> clk[1]= 50 MHz AD/DA 采样时钟
create_clock -name clk50 -period 20.000 [get_ports clk]
derive_pll_clocks
derive_clock_uncertainty

# ---------------------------------------------------------------- 外部器件时序
# clk_adc 由 PLL 第二路（clk[1]，50 MHz）直接送脚；AD9226 在它的上升沿后 tOD
# 才换数据，FPGA 在紧接着的 clk[0]（+10 ns）上升沿抓。
#
# AD9226（12 位 65 MSPS）数据手册：tOD max 6.5 ns / min 2.0 ns
# 板级延迟（clk_adc 从 PIN_143 到 ADC 时钟脚 + 数据回 FPGA 引脚）两块板都还没
# 实测，这里先按 0 记。等板子回来用示波器量出实际值，把下面的 6.5 加上去。
#
# 注意：以前这条路径根本没进时序报告（report_ucp 里那 484 条端口路径就是它），
# 所以"104 MHz 通过"并不代表 ADC 输入也通过了。加了这段之后才算真的约束住。
set adc_clk [get_clocks {u_pll|u_altpll|auto_generated|pll1|clk\[1\]}]
set_input_delay  -clock $adc_clk -max 6.5 [get_ports adc_in12*]
set_input_delay  -clock $adc_clk -min 2.0 [get_ports adc_in12*]

# AD9708（8 位）：dac_data 由 clk[0] 寄存器驱动，DAC 用 clk[1] 采样。
# 因为两路同相，DAC 实际锁到的是"上一拍"的值 —— 这是设计里固有的 1 个样点延迟，
# 对正弦没有影响（鉴相零点由自标定吸收）。这里只约束数据在 DAC 采样沿前后的稳定窗。
set_output_delay -clock $adc_clk -max 1.5 [get_ports dac_out*]
set_output_delay -clock $adc_clk -min -1.5 [get_ports dac_out*]

# ---------------------------------------------------------------- 异步 / 低速口
# nrst 走异步复位（已做 clk_sys 域同步释放），uart_rx 在 uart_phy 里有 rxd[1:0] 两级同步
set_false_path -from [get_ports {nrst uart_rx}]
# LED / UART 发送 / 两路时钟输出脚：人眼和 1 Mbaud 级别，不做时序分析
set_false_path -to [get_ports {led* uart_tx clk_adc clk_dac}]
