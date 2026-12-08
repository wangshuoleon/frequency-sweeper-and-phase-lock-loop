# fpga_quartus —— Cyclone IV E 版 QCM 控制器

老版本（Xilinx Artix-7 / Vivado 2018.3）仍在仓库根目录，这里是从零重建的
Cyclone IV E 工程。两部分并存，老文件一个没动。

## 硬件

- 器件：EP4CE10E22C8（Cyclone IV E，144-QFP，10,320 LE，46 个 9-bit 乘法器元素）
- 板子：凌智 EP4CE10E22 核心板 + AD/DA 模块
- ADC：AD9226，12 位，**手册最大 65 MSPS**（最小时钟周期 15.38 ns）
- DAC：AD9708，8 位（模块上若换 AD9764 则 14 位，引脚见开发指南图 19.6.2.1）
- 时钟：50 MHz 晶振（PIN_23）

## 构建

```powershell
# 1) 建工程（会 overwrite 掉现有 qcm_board.qsf）
& 'D:\GameDownload\quartus\bin64\quartus_sh.exe' -t make_project.tcl

# 2) 综合 + 适配
& 'D:\GameDownload\quartus\bin64\quartus_sh.exe' --flow compile qcm_board

# 3) 时序
& 'D:\GameDownload\quartus\bin64\quartus_sta.exe' -t report_timing.tcl   # 汇总
& 'D:\GameDownload\quartus\bin64\quartus_sta.exe' -t detail.tcl         # 全路径展开
```

`make_project.tcl` 里所有源文件都按 `SYSTEMVERILOG_FILE` 解析——几个 `.v` 里
用了 `parameter int` 和 `$clog2`，按 Verilog-2001 会报错。

## 约束

`qcm_board.sdc` 现在写的是 **10 ns（100 MHz）**。这是刻意的：约束不只是检查，
还是给 fitter 的优化目标。写 20 ns 时 fitter 只要 slack 为正就收工，报出来的
Fmax 只是不紧约束下的落点。实际跑 50 MHz 时把 `-period` 改回 `20.000`，
逻辑完全一样。

## 当前状态

见 `SYNTH_REPORT.md`：10 ns 约束下 **104.76 MHz，最差 setup slack +0.454 ns，
0 条违例**；LE 4,807（47%），寄存器 3,100，乘法器 20/46。

## 引脚（开发指南表 1.3.2.1 / 图 19.6.2.1）

| 信号 | 引脚 | 说明 |
|---|---|---|
| clk | PIN_23 | CLK1，50 MHz |
| nrst | PIN_24 | NRST_F，低有效 |
| uart_tx / uart_rx | PIN_1 / PIN_2 | USART1 |
| adc_in12[11:0] | PIN_126/129/128/133/132/136/135/138/137/142/141/144 | AD9226 D11..D0 |
| clk_adc | PIN_143 | 送 ADC 的采样时钟 |
| dac_out[7:0] | PIN_55/54/53/52/51/50/49/46 | AD9708 D7..D0 |
| clk_dac | PIN_72 | 送 DAC 的更新时钟 |
| led[2:0] | PIN_7/11/10 | R/G/B |

**未决**：DAC 现在还是 AD9708 的 8 位引脚。如果手上那块模块是 AD9764（14 位，
`dac_data[13:0]` = PIN_73–100、`dac_clk` = PIN_101），引脚和位宽都要改。

## 目录

```
make_project.tcl     建工程 + 全部引脚
qcm_board.qpf/.qsf   Quartus 工程（由 make_project.tcl 生成，可重建）
qcm_board.sdc        10 ns 约束 + 派生时钟
sine_rom.hex         256 项正弦表，128 + floor(127*sin(2*pi*i/256))
report_timing.tcl    时序汇总（Fmax / setup / hold / UCP）
detail.tcl           最差一条路径全展开
rtl/                 11 个源文件
```
