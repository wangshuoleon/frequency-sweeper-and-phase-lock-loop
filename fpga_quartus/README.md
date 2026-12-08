# fpga_quartus —— Cyclone IV E 版 QCM 控制器

老版本（Xilinx Artix-7 / Vivado 2018.3）仍在仓库根目录，这里是从零重建的
Cyclone IV E 工程。两部分并存，老文件一个没动。

## 硬件

- 器件：EP4CE10E22C8（Cyclone IV E，144-QFP，10,320 LE，46 个 9-bit 乘法器元素，2 个 PLL）
- 板子：凌智 EP4CE10E22 核心板 + AD/DA 模块
- ADC：AD9226，12 位，**手册最大 65 MSPS**（最小时钟周期 15.38 ns）
- DAC：AD9708，8 位（模块上若换 AD9764 则 14 位，引脚见开发指南图 19.6.2.1）
- 时钟：50 MHz 晶振（PIN_23）→ 片内 PLL

## 时钟结构

```
PIN_23 50 MHz ──► altpll (M=20 / N=1，VCO 1000 MHz)
                   ├─ clk[0] = 100 MHz   clk_sys  （UART / 帧 / 命令 / DDS / 鉴相 / PI）
                   └─ clk[1] =  50 MHz   clk_smp  （clk_adc / clk_dac，AD9226 上限 65 MSPS）
```

逻辑跑 100 MHz，采样链靠 `sample_ce` 每 2 拍放行一次，所以 DDS 更新率、鉴相积分
窗、`init_freq` 频率字口径、kp/ki 全部与 50 MHz 单时钟版**逐位等价**——上位机
一行都不用改。

倍频比在 `rtl/board_top.sv` 的参数里改，`CLK_HZ` / `SAMPLE_DIV` 会自动推出来：

| 目标 clk_sys | CLK_MULT | CLK_DIV |
|---|---|---|
| 100 MHz（默认） | 20 | 10 |
| 75 MHz | 15 | 10 |
| 50 MHz | 10 | 10 |

**注意**：50→100 MHz 不能写 M=2/N=1，Cyclone IV E 的 VCO 必须 600–1300 MHz，
那样只有 100 MHz 会报 VCO out of range。这里是把 VCO 推到 1000 MHz 再后分频
（C0=10 → 100 MHz，C1=20 → 50 MHz），细节见 `rtl/pll_core.v` 头部注释。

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

`altpll` 是用 `defparam` 直接实例化的，Quartus 会把它当 mega-function 自动生成，
**不需要 `.qip` / `.ip` 文件**——工程从 Tcl 一条命令就能完整复现。

## 约束

`qcm_board.sdc` 是**输入 20 ns / 逻辑 10 ns**：

- `create_clock -period 20.000 [get_ports clk]` 必须写 20 ns，这是 PIN_23 上真实的
  晶振频率。写成 10 ns 等于谎报输入，`derive_pll_clocks` 会按 10 ns 参考去推
  VCO，报出来的频率没有意义。
- 100 MHz 由 `derive_pll_clocks` 从 PLL 反推，自动按 10 ns 检查。
- `adc_in12` / `dac_out` 有 `set_input_delay` / `set_output_delay`（按 AD9226 的
  tOD），**板级走线延迟目前按 0 记**，量出来要补进去。

## 当前状态

见 `SYNTH_REPORT.md`：**101.6 MHz，寄存器→寄存器 0 违例（最差 +0.157 ns）**；
LE 4,813（47 %），寄存器 3,117，乘法器 20/46，PLL 1/2。

有一条 I/O 路径违例（`dac_data → dac_out`，−1.745 ns），是 `clk_dac` 从普通 IO
脚出、比内部时钟早约 3.9 ns 造成的板级问题，RTL 修不了——见报告第四节。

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
qcm_board.sdc        20 ns 输入 + 派生 PLL 时钟 + ADC/DAC 端口约束
sine_rom.hex         256 项正弦表，128 + floor(127*sin(2*pi*i/256))
report_timing.tcl    时序汇总（Fmax / setup / hold / UCP）
detail.tcl           最差一条路径全展开
SYNTH_REPORT.md      综合报告（时钟方案、流水、改动、未决项）
rtl/                 12 个源文件
```
