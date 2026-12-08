# 系统时钟（PIN_23，凌智 EP4CE10E22C8 核心板 CLK1）
#
# 板上晶振是 50 MHz，但这一版的目标是验证"能不能跑到 100 MHz"。
# 所以约束按 10 ns 写——约束的作用不只是检查，还是给 fitter 的优化目标：
# 写成 20 ns 时 fitter 只要 slack 为正就收工，报出来的 Fmax 只是
# "不紧约束下的落点"，不是主动优化结果（上一版 51/63/67 MHz 就是这个原因）。
#
# 实际跑 50 MHz 时把 -period 改回 20.000 即可，逻辑完全一样。
create_clock -name clk50 -period 10.000 [get_ports clk]

derive_clock_uncertainty

# clk_adc / clk_dac 是 clk 的组合直通输出脚，对端 ADC/DAC 只看时钟沿，
# 这里按"转发时钟"约束，避免 STA 把它们当成未约束的普通输出。
create_generated_clock -name clk_adc -source [get_ports clk] -divide_by 1 [get_ports clk_adc]
create_generated_clock -name clk_dac -source [get_ports clk] -divide_by 1 [get_ports clk_dac]
