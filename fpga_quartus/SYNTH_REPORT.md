# QCM 控制器 Quartus 综合报告

- 器件：EP4CE10E22C8（Cyclone IV E，144-QFP，10,320 LE，46 个 9-bit 乘法器元素，2 个 PLL）
- 工具：Quartus Prime Lite 23.1std.0 Build 991
- 工程：`D:\GameDownload\pll_qcm_quartus\qcm_board.qpf`
- 顶层：`board_top` → `qcm_top`
- 当前配置：**50 MHz 晶振 → PLL → clk_sys 100 MHz / clk_smp 50 MHz**，12 位 ADC（AD9226 引脚），八级流水

## 一、当前定版：插了 PLL 之后，101.6 MHz，内部 0 违例

| 项 | 结果 |
|---|---|
| 时钟结构 | 50 MHz 输入 → altpll（M=20/N=1，VCO 1000 MHz）→ clk[0] 100 MHz、clk[1] 50 MHz |
| Restricted Fmax | **101.6 MHz**（clk[0] 域） |
| 最差 setup（寄存器→寄存器） | **+0.157 ns**，0 违例 |
| 最差 hold | +0.451 ns，0 违例 |
| 最差 setup（含 I/O 路径） | −1.745 ns（`dac_data → dac_out[0]`，见 1.3，**属板级问题**） |
| 资源 | LE 4,813（47 %）、寄存器 3,117、组合 3,784、DSP 20 / 46、memory 2,048、pins 29、**PLL 1 / 2** |

和"直接 10 ns 约束"那一版的 104.76 MHz 相比掉了 3 MHz。逐项排查过：不是逻辑变慢，是**布局扰动**——插 PLL 加了 12 个 IO 寄存器、时钟网络从一条全局网改成 PLL 驱动，fitter 的重排让一批路径各有 ±0.2 ns 的位移。试过打开 `PHYSICAL_SYNTHESIS_COMBO_LOGIC` + `REGISTER_DUPLICATION`，结果一模一样（101.6 / +0.157），说明 fitter 已经收敛到同一个解。

## 二、时钟方案：为什么是"双时钟 + 采样使能"

### 2.1 PLL 参数

`rtl/pll_core.v` 里用 `defparam` 直接实例化 `altpll`（Quartus 把它当 mega-function 自动生成，不需要 `.qip`/`.ip` 文件，`make_project.tcl` 一条命令就能复现）。

**这里有个坑**：50 → 100 MHz 不能写成 `clk0_multiply_by=2 / clk0_divide_by=1`。Cyclone IV E 的 VCO 必须落在 600–1300 MHz，2/1 会让 VCO 只有 100 MHz，Quartus 直接报 VCO out of range。正确写法是把 VCO 推到 1000 MHz，再靠后分频器分下去：

```
inclk = 50 MHz     M = 20, N = 1   → VCO = 1000 MHz
clk0  = VCO / C0   C0 = 10         → 100 MHz   (逻辑主时钟)
clk1  = VCO / C1   C1 = 20         →  50 MHz   (clk_adc / clk_dac)
```

改倍频只动 `board_top` 的 `CLK_MULT` / `CLK_DIV` 两个参数：

| 目标 clk_sys | CLK_MULT | CLK_DIV | 备注 |
|---|---|---|---|
| 100 MHz（当前） | 20 | 10 | VCO 1000 MHz |
| 75 MHz | 15 | 10 | VCO 750 MHz |
| 50 MHz | 10 | 10 | clk_sys 与 clk_smp 同频同相 |
| 125 MHz | 25 | 10 | 另一个 VCO 档 |

`CLK_HZ`（UART 分频用）和 `SAMPLE_DIV`（采样使能比例）都由 `IN_MHZ / CLK_MULT / CLK_DIV / SMP_MULT / SMP_DIV` **自动推出来**，不需要手改——这是为了避免"改了倍频忘了改波特率"那类事故。

### 2.2 为什么不是"全部 100 MHz、ADC 也 100 MSPS"

AD9226 手册上限 65 MSPS。所以 clk_smp 必须停在 50 MHz，而逻辑要跑 100 MHz，两者之间必须有个节拍器。

这里有个容易踩的坑：**如果整个信号链都跟着 100 MHz 跑，DDS 相位每拍推进一次，而 ADC 一个采样周期有 2 拍 —— 相位积分会重复算两次，环路增益直接翻倍，`init_freq`（频率字）的标定口径也跟着变**。之前所有 kp/ki、2000 点积分窗、`fword = f·2^32/50MHz` 的换算全部作废。

所以做法是：**采样链挂一个 `sample_ce`，每 2 拍放行一次**。

| 模块 | 改法 | 效果 |
|---|---|---|
| `dds_sine_generator` | 只给相位累加器加 `if (ce)` | 更新率仍是 50 MHz，fword 口径不变 |
| `phase_detector` | 只给两个累加器加 `if (ce)` | 一个窗口累加次数 = `cycles_per_step`，与 50 MHz 逐次相同 |
| `frequency_sweeper` | 只给 `cycle_counter` 的 `+1` 加 `if (ce)` | 驻留窗按采样点数，不按 clk 数 |

三处都没碰数据路径和状态机，**行为与 50 MHz 单时钟版逐位等价**：`init_freq` 还是那个频率字，kp=120/ki=72 不用重算，2000 点还是 40 µs。上位机一行代码都不用改。

代价是这三个模块的寄存器多了一个时钟使能（Cyclone IV 的 LAB 有专用 CE 脚，基本不花额外逻辑，但从 `104.76 → 101.6` 的位移里有它一份）。

**以后换 100 MSPS 的 ADC（AD9235-105 / AD9255-125）**：把 `SAMPLE_DIV` 变成 1、`clk_adc` 接到 clk[0] 即可，逻辑本身不用动；但那时 `init_freq` 会变成 100 MHz 口径（同一个 Hz 要 2 倍频率字），这一点要跟着改上位机。

## 三、ADC 输入路径：这一版真正的坑（−2.916 → 通过）

把端口约束补齐之后（`set_input_delay` 按 AD9226 的 tOD 6.5 ns），`adc_in12 → i_product` 那条路径报 **−2.916 ns**。拆开看：

| 段 | 耗时 |
|---|---|
| ADC 在 clk_adc 沿后输出数据（tOD） | 6.5 ns |
| 引脚缓冲 | 0.86 ns |
| **引脚 → DSP 乘法器输入端布线** | **4.94 ns** |
| DSP 12×8 乘法器本身 | 3.93 ns |
| **合计** | **9.8 ns**（可用 9.73 ns） |

问题不在乘法器，在**那 4.94 ns 的布线**：`adc_in12` 直接连到 DSP 的数据口，fitter 把 DSP 放哪就得从哪拉线，引脚到 DSP 之间没有任何寄存器可以切断。

修法：在 `board_top` 里先把 `adc_in12 ^ 12'h800` 打一拍再进逻辑。路径被拆成

- 引脚 → FF：约 4.7 ns（余量 5 ns）
- FF → DSP → `i_product`：约 7 ns（余量 3 ns）

代价是整条采样链多 **1 个样点（20 ns）的固定延迟**。纯延迟：鉴相零点整体平移一个采样周期，`phase_cos/phase_sin` 重跑一次自标定就吸收掉了；对相位斜率的影响是 \(360^\circ/f_s\) 量级（1 kHz 只挪 0.0072°），可以忽略。**但这条意味着拿旧板子跑之前必须重做一次自标定，不能直接烧旧系数。**

## 四、DAC 输出路径：−1.745 ns，这是板级问题，RTL 修不了

`dac_data → dac_out[0]` 报 −1.745 ns。追下去是这么回事：

- PLL 的 clk[1] 送到 **普通 IO 引脚**时走的是非专用布线，TimeQuest 算出来的引脚沿在 **16.12 ns**，而 clk[0] 经全局时钟网到寄存器的沿在 **9.69 ns** —— **clk_dac 出脚比内部时钟早约 3.9 ns**。
- `dac_data` 在内部沿后 0.93 ns 翻转，到引脚是 17.89 ns。
- DAC 在 16.12 ns 锁存，此刻看到的是**上一拍**的值：setup 有 8.2 ns，**hold 只剩 1.77 − 1.5 = 0.27 ns**。

也就是说这个 −1.745 是"同沿模型"下的假违例（真实行为是固定延迟一个样点），但**0.27 ns 的 hold 余量是真的**，它来自时钟出脚提前 3.9 ns，RTL 改不了。编译日志里也有对应警告：

```
Warning (15064): PLL output port clk[1] feeds output pin "clk_adc~output"
                 via non-dedicated routing -- jitter performance depends on ...
```

**重画板子时的两条解法（任选其一）**：

1. `clk_dac` 改到 **PLL 专用输出脚**（PLL1_OUT / PLL2_OUT），路径与全局时钟匹配，那 3.9 ns 的提前量就没了；
2. 用 PLL 的 **c2** 单独给 DAC 出 50 MHz 并加相位（`clk2_phase_shift = "90"` 即 20 ns 周期的 1/4 = 5 ns），把锁存沿挪到数据中间。

`clk_adc` 那边提前 3.9 ns 反而是好事（数据来得更早，给输入寄存器更多建立时间），所以两路分开处理是合理的。

## 五、第一次 100 MHz 尝试（直接 10 ns 约束，无 PLL，作历史对照）

| 阶段 | 约束 | Restricted Fmax | 最差 setup slack | 违例路径 |
|---|---|---|---|---|
| 组合版（8 位 ADC） | 20 ns | 20.08 MHz | −29.802 ns | 10 条 |
| 组合版（12 位 ADC） | 20 ns | 20.63 MHz | −28.464 ns | 10 条 |
| 四级流水 | 20 ns | 51.49 MHz | +0.577 ns | 0 条 |
| 五级（拆末级） | 20 ns | 60.62 MHz | +3.504 ns | 0 条 |
| + `frame_tx` 加 FETCH 级 | 20 ns | 63.00 MHz | +4.126 ns | 0 条 |
| + `pll_controller` 改八级 | 20 ns | 62.93 MHz | +4.109 ns | 0 条 |
| + READ 通路拆三级 | 20 ns | 67.49 MHz | +5.182 ns | 0 条 |
| **同一网表，约束改 10 ns** | **10 ns** | **94.11 MHz** | **−0.626 ns** | 10 条 |
| + `k` 计算挪到 C1 | 10 ns | 91.34 MHz | −0.948 ns | 10 条 |
| + `tx_mem` 写指针 | 10 ns | 99.18 MHz | −0.083 ns | 10 条 |
| + ROM 补码提前一拍 | 10 ns | 102.18 MHz | +0.213 ns | 0 条 |
| + 系数本地寄存 | 10 ns | 104.76 MHz | +0.454 ns | 0 条 |
| **+ PLL + 采样使能 + ADC 入口寄存（当前）** | **10 ns** | **101.6 MHz** | **+0.157 ns** | **0 条（内部）** |

**中间那三行是这一轮最重要的教训**：同一份 RTL，把 SDC 从 20 ns 改成 10 ns，Fmax 从 67.49 直接跳到 94.11。原因不是 RTL 变快了，而是 **20 ns 约束下 fitter 只要 slack 为正就收工**，报出来的 Fmax 只是"不紧约束下的落点"。之前 51→63→67 的爬升有一半是假的，真正的优化必须先把约束压到目标周期。

## 六、资源

| 资源 | 组合版（12 bit） | 四级流水 | 八级流水 | **当前（PLL 版）** |
|---|---|---|---|---|
| Logic elements | 6,320（61 %） | 6,516（63 %） | 4,807（47 %） | **4,813（47 %）** |
| Combinational | 5,182 | 5,334 | 3,789 | 3,784 |
| Registers | 2,485 | 2,803 | 3,100 | 3,117 |
| Embedded Multiplier 9-bit | 24 / 46 | 24 / 46 | 20 / 46 | **20 / 46** |
| Memory bits | 6,144 | 6,144 | 2,048 | 2,048 |
| Pins | 29 | 29 | 29 | 29 |
| PLL | — | — | — | **1 / 2** |

插 PLL + ADC 入口寄存只多了 6 个 LE、17 个寄存器，资源基本没动。

## 七、八级流水怎么切的

```
C0: I/Q 截 28 位→取绝对值→denom（加法）  ；两个 28×16 旋转乘法      并行
C1: (q_rot − i_rot) >>> 15  ；denom 的 29 位优先编码求 k ；sh = 40−k  并行
C2: X >>> sh[3:0]           （X = num·2^20）
C3: >>> 16·sh[5:4]，取 [23:0]
C4: 乘 sign(I) 得 e_phase ；取负得 e_ctrl（两者并行）
C5: e×kp 、 e×ki 两个 24×16 乘法 ；|e| 比阈值
C6: integ + i_inc（32 位）+ 限幅
C7: p + i_next（32 位）+ 限幅，写输出
```

延迟 7 拍（`dv_p[6]` 触发输出）。一个驻留窗 2000 拍，7 拍对环路相位裕度没有可测影响。`qcm_top` 的 `dv_telem` 同步延迟 8 拍，保证遥测的 flags 与 I/Q 属于同一个窗。**注意这些"拍"的约定全部按 clk 周期计**，插了 PLL 之后一拍从 20 ns 变成 10 ns，但采样链有 `sample_ce` 托着，所以 7 拍 / 8 拍的相对关系没变。

## 八、六个结构性改动（历史，仍然有效）

### 1. 归一化：双向桶形移位 → 单向算术右移

老写法是 `k≥20 ? num>>>(k−20) : num<<<(20−k)`，一拍里塞了 8 位减法、方向选择和 30 位桶形移位，实测 9 ns。改成

\[
X = \text{num}\cdot 2^{20},\quad sh = 40-k,\quad X \ggg sh = \text{num}\cdot 2^{k-20}
\]

`sh ∈ [11,40]` 恒正，方向判断和反向移位器整个消失；40 位移位再拆两级（先移 `sh[3:0]`，再移 `16·sh[5:4]`）。

### 2. PI 算术 64 → 32 位

`e_ctrl` 最大 \(2^{23}\)、`kp/ki` 最大 \(2^{15}\)，乘积 `>>>8` 后最大 \(2^{30}\)，32 位有符号装得下；积分器本来钳在 \(\pm2^{28}\)，30 位就够。原来声明 64 位纯属偷懒，多出的进位链白吃时序（C6 那条 48 位加法逐位 73 ps，一段就 3.5 ns）。

### 3. I/Q 40 → 28 位

累加器满幅 \(\approx 2^{29}\)，真正有信息量的只有 \(29-12\approx17\) 位。丢低 12 位后 LSB = \(2^{12}\)，相对满幅 \(2^{-17}=7.6\times10^{-6}\)，折成相位 \(4.4\times10^{-4}\) 度——在 ADC 噪底之下。收益是乘法从 3 块 DSP 级联降到 2 块，加法树浅一层。

### 4. `frame_tx` 加 FETCH 级

原来 IDLE 之后直接 PREP，一拍里同时干三件事：算 `5+len` 两个 8 位比较、六选一挑字节（还要跨到 60 项 ROM）、用挑出的字节做 CRC 的 8 次移位异或。实测 14.5 ns，把全设计封在 60 MHz。现在边界值 `pre_lim` 每帧只算一次，字节和 `crc_step` 一起打进 `byte_r`，CRC 下一拍再吃。每字节多 1 拍，1 Mbaud 一个字节要 100 拍，代价为零。

### 5. `qcm_cmd` 的 READ 通路拆三级；`tx_mem` 改单字节写指针

`rd_j → rd_addr + rd_j → 18 选 1 的 32 位寄存器 mux → 取字节 → 写 tx_mem` 全在一拍，15.5 ns。现在分成 C_RDI（只算地址）/ C_RDL（只做 mux）/ C_RD（拆字节），并且 `tx_mem` 一拍只写一个字节、地址用自增指针 `wr_ptr`——原来 `i_cnt+0..+3` 是四条地址各带一个加法器再进 60 项译码，光这一条就 13.4 ns。

### 6. DDS 的 `^8'h80` 提前一拍

`sine_rom → LUT(^0x80) → DSP` 的 ROM 访问 + LUT 串了 3.2 ns。现在 DDS 内部多输出一路已经取好补码的 `ref_i_out/ref_q_out`，和 `dac_data` 同拍、同深度。**延迟不变、语义不变**，只是把 LUT 从"ROM 到 DSP"之间挪到了"ROM 到它自己的寄存器"。

## 九、现在卡在哪

寄存器到寄存器的最差那条（+0.157 ns）还是老面孔：

```
frame_tx|pre_lim[2] → LessThan（9 位比较链）→ cur 六选一 → byte_r[1]
```

后面九条全在 +0.186 … +0.299 之间，**整条分布已经挤在 100 MHz 边上**，没有单点瓶颈可以打。想往上只有两条路：

1. **`frame_tx` 换"分区分状态"**：把"用 idx 比边界"改成寄存好的 region code（HDR0/HDR1/LEN/TYPE/SEQ/PAY/CRCLO/CRCHI）+ 载荷剩余计数，顺带把 `mem_addr` 也寄存一拍。`cur` 就只依赖寄存器，8 位比较链整个消失。预计能拿 2–3 ns，Fmax 上到 105 左右。
2. **给 `frame_tx` 正确的多周期约束**：它一个字节有 100 拍预算（1 Mbaud），而 FETCH 只用 1 拍。把 FETCH 拉成 4 拍 + `set_multicycle_path -setup -end 4`，是完全合法的做法，比继续加流水便宜得多。

这两条都还没做——**当前 101.6 MHz 已经过了 100 MHz 的目标**，再压属于余量工程，不急。

另注：C0 的 28×16 旋转乘法（3.9 ns DSP + 2.1 ns 外部加法树）已经接近 DSP 的物理极限；要再压只能把 I/Q 收到 18 位走单块 DSP，但那样 LSB 落到 \(2^{22}\)，已经在噪底 \(2^{12}\) 之上，量化噪声会压过信号，不划算。

## 十、必须说清楚的五件事

### 1. 101.6 MHz 是 FPGA 侧的能力上限，不是工作点

AD9226 手册最大 **65 MSPS**，最小时钟周期 **15.38 ns**。所以现在是 **FPGA 跑 100 MHz、ADC 只跑 50 MSPS** 的异步结构：

- 用现在这块 AD9226，采样率上限 65 MSPS（本设计的逻辑有 1.6 倍余量）；
- 真要 100 MSPS 采样，ADC 得换（AD9235-105 / AD9255-125 之类），那时把 `SAMPLE_DIV` 改 1、`clk_adc` 接 clk[0]。

### 2. ADC 输入路径现在**已经进约束了**

上一版报的 `Design is not fully constrained`（14 个输入端口 / 3,294 条路径）指的就是 `adc_in12` 这一段。这一版 SDC 里补了：

```tcl
set_input_delay -clock $adc_clk -max 6.5 [get_ports adc_in12*]   # tOD
set_input_delay -clock $adc_clk -min 2.0 [get_ports adc_in12*]
```

并且因为补了约束才暴露出那 −2.916 ns，才有第三节的入口寄存。**6.5 ns 里的板级走线延迟目前按 0 记**，等板子回来用示波器量出实际值，要把 6.5 加上去。

### 3. DAC 的 0.27 ns hold 余量是真实的板级问题

见第四节。当前配置能跑（DAC 固定延迟一个样点），但重画板子必须处理时钟出脚提前 3.9 ns 这件事。

### 4. 这一版只做了静态时序，没有做功能仿真

这次新动的地方：`pll_core.v`（新增）、`board_top.sv`（时钟/复位/采样使能/ADC 入口寄存，整体重写）、`qcm_top.sv`（多一个 `ce` 端口）、`frequency_sweeper.v` / `phase_detector.v` / `dds_sine_generator.sv`（各加一个 `ce`）。

静态时序过了不代表功能对。必须重跑的（这台笔记本没有 WSL/venv，要切回 DESKTOP 机、把 `rtl/` 重传）：

- `sim/tb_proto.py`（8/8）：`qcm_cmd` 状态机改过，READ 响应每字多 2 拍、每字节多 1 拍；
- `sim/tb_pll.py`（2/2）：`pll_controller` 7 拍延迟 + 采样使能，自标定值和收敛轨迹会微调；
- `sim/tb_sweep.py`：DDS 多了两路输出，`dac_data` 语义没变；
- **新增一条**：`board_top` 的 PLL/复位/`sample_ce` 没有 testbench 覆盖，`ce` 路径只能靠上板验（或者先补一个 `pll_core` 的行为模型 + tb）。

### 5. SDC 现在是 20 ns 输入 / 10 ns 逻辑

`qcm_board.sdc` 里 `create_clock -name clk50 -period 20.000 [get_ports clk]` —— 这是**真实**的晶振频率，不能再写成 10 ns（那样 `derive_pll_clocks` 会按 10 ns 参考去推 VCO，报出来的频率没有意义）。100 MHz 由 `derive_pll_clocks` 从 PLL 反推，自动按 10 ns 检查。

## 十一、复现命令

```powershell
cd D:\GameDownload\pll_qcm_quartus
& 'D:\GameDownload\quartus\bin64\quartus_sh.exe' -t make_project.tcl
& 'D:\GameDownload\quartus\bin64\quartus_sh.exe' --flow compile qcm_board
& 'D:\GameDownload\quartus\bin64\quartus_sta.exe' -t report_timing.tcl
& 'D:\GameDownload\quartus\bin64\quartus_sta.exe' -t detail.tcl
```

日志：`build_pll_c.log`（综合/适配）、`sta_pll_d.log`（时序汇总，101.6 MHz / +0.157）、`detail2.log`（ADC 输入 / DAC 输出的全路径展开）。上一轮无 PLL 的记录仍保留在 `build_100m_e.log` / `sta_100m_e.log`。
