# QCM 控制器 Quartus 综合报告

- 器件：EP4CE10E22C8（Cyclone IV E，144-QFP，10,320 LE，46 个 9-bit 乘法器元素）
- 工具：Quartus Prime Lite 23.1std.0 Build 991
- 工程：`D:\GameDownload\pll_qcm_quartus\qcm_board.qpf`
- 顶层：`board_top` → `qcm_top`
- 当前配置：12 位 ADC（AD9226 引脚）、全流水版、SDC 按 **10 ns（100 MHz）** 约束

## 一、结果：104.76 MHz，0 违例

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
| **+ 系数本地寄存（当前）** | **10 ns** | **104.76 MHz** | **+0.454 ns** | **0 条** |

hold 最差 **+0.451 ns**，无违例。

**中间那三行是这一轮最重要的教训**：同一份 RTL，把 SDC 从 20 ns 改成 10 ns，Fmax 从 67.49 直接跳到 94.11。原因不是 RTL 变快了，而是 **20 ns 约束下 fitter 只要 slack 为正就收工**，报出来的 Fmax 只是"不紧约束下的落点"。之前 51→63→67 的爬升有一半是假的，真正的优化必须先把约束压到目标周期。

## 二、资源

| 资源 | 组合版（12 bit） | 四级流水 | **当前八级流水** |
|---|---|---|---|
| Logic elements | 6,320（61 %） | 6,516（63 %） | **4,807（47 %）** |
| Combinational | 5,182 | 5,334 | 3,789 |
| Registers | 2,485 | 2,803 | 3,100 |
| Embedded Multiplier 9-bit | 24 / 46 | 24 / 46 | **20 / 46** |
| Memory bits | 6,144 | 6,144 | 2,048 |
| Pins | 29 | 29 | 29 |

有意思的是**流水更深、LE 反而少了 1.7k**：I/Q 从 40 位收到 28 位、PI 算术从 64 位收到 32 位，把大量进位链和宽 mux 直接删掉了。乘法器也从 12 块 18×18 降到 10 块。

## 三、八级流水怎么切的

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

延迟 7 拍（`dv_p[6]` 触发输出）。一个驻留窗 2000 拍，7 拍对环路相位裕度没有可测影响。`qcm_top` 的 `dv_telem` 同步延迟 8 拍，保证遥测的 flags 与 I/Q 属于同一个窗。

## 四、这一轮的五个结构性改动

### 1. 归一化：双向桶形移位 → 单向算术右移

老写法是 `k≥20 ? num>>>（k−20) : num<<<(20−k)`，一拍里塞了 8 位减法、方向选择和 30 位桶形移位，实测 9 ns。改成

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

## 五、现在卡在哪

临界路径（+0.454 ns）：`frame_tx|pre_lim[0] → LessThan2（8 位比较链）→ cur 六选一 → byte_r[7]`。

再想往上，最省事的一条是把 `frame_tx` 的"用 idx 比较边界"换成**寄存好的分区分状态**（header / payload / crc_lo / crc_hi 四态 + 载荷剩余计数），`cur` 就只依赖寄存器，不用每字节跑一次 8 位比较。预计还能再拿 2–3 ns。

其次是 C0 的 28×16 旋转乘法本身（3.9 ns DSP + 2.1 ns 外部加法树），要真压下去只能把 I/Q 收到 18 位走单块 DSP——但那样 LSB 落到 \(2^{22}\)，已经在噪底 \(2^{12}\) 之上，量化噪声会压过信号，不划算。

## 六、必须说清楚的三件事

### 1. 104 MHz 是 FPGA 侧的能力上限，不是工作点

AD9226 手册最大 **65 MSPS**，最小时钟周期 **15.38 ns**。把系统时钟开到 100 MHz 就是让 ADC 以 100 MSPS 工作，超出规格 1.54 倍。所以：

- 用现在这块 AD9226，实际时钟上限 **65 MHz**（对应本设计 104.76 MHz 有 1.6 倍余量）；
- 真要跑 100 MHz，ADC 得换（AD9235-105 / AD9255-125 之类），或者把 ADC 时钟单独降频、用使能信号抽采。

这条正好对应"再高 adc 本身时序不行"的判断，具体数字是 65 MSPS。

还有一处**尚未分析**的地方：STA 报 `Design is not fully constrained`，14 个未约束输入端口、3,294 条输入端口路径——也就是 `adc_in12[11:0]` 从管脚到鉴相器首级寄存器这一段根本没进时序报告。现在报的 104.76 MHz 是**寄存器到寄存器**的能力。真要把系统跑到 65 MHz 以上，必须先按 AD9226 的 tOD 加板级走线补 `set_input_delay`，那段才是 ADC 接口真正能不能接住的地方（`clk_adc` 由 FPGA 送出、ADC 数据再回 FPGA，一个周期内要走完"输出→板级→输入寄存器"的整圈）。

### 2. 这一版只做了静态时序，没有做功能仿真

`frame_tx`（加了 FETCH 状态）、`qcm_cmd`（READ 通路加了两个状态、`tx_mem` 改写指针）、`dds_sine_generator`（多了两路输出）都还没跑 cocotb。这三处都是协议/时序相关，改动后**必须**重跑：

- `sim/tb_proto.py`（8/8）：`qcm_cmd` 状态机改了，READ 响应每字多 2 拍、每字节多 1 拍；
- `sim/tb_pll.py`（2/2）：`pll_controller` 改成 7 拍延迟，自标定值和收敛轨迹会微调；
- `sim/tb_sweep.py`：DDS 多了两路输出，`dac_data` 语义没变。

这台笔记本没有 WSL/venv，跑不了 Verilator。要验必须切回 DESKTOP 机、把 `rtl/` 重传过去。

### 3. SDC 现在是 10 ns

`qcm_board.sdc` 里 `create_clock -period 10.000`。板上晶振是 50 MHz，要实际跑 50 MHz 就把 `-period` 改回 `20.000`；量产/定版前建议保留 10 ns 约束（让 fitter 始终按最严的目标布线，实际跑低频时留出的余量更大）。

## 七、复现命令

```powershell
cd D:\GameDownload\pll_qcm_quartus
& 'D:\GameDownload\quartus\bin64\quartus_sh.exe' --flow compile qcm_board
& 'D:\GameDownload\quartus\bin64\quartus_sta.exe' -t report_timing.tcl
& 'D:\GameDownload\quartus\bin64\quartus_sta.exe' -t detail.tcl
```

日志：`build_100m_e.log`（综合/适配）、`sta_100m_e.log`（时序汇总）、`detail_100m_e.log`（全路径展开）。
