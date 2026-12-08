`timescale 1ns / 1ps

// 数字锁相环（PI 型），把 DDS 的频率锁到晶体的串联谐振点上。
//
// 相位误差怎么来的：
//   鉴相器给出一个驻留窗内的 I/Q 累加值。谐振点附近 I = A·cos(phi)、
//   Q = A·sin(phi)，所以
//
//       e = Q·sign(I) / (|I| + |Q|)  ∈ [-1, 1]，单调，零点在 phi = 0
//
//   分母用 |I|+|Q| 而不是 sqrt(I²+Q²)：前者只要一个加法器，而且
//   在 [-90°, 90°] 内仍然单调。除以它相当于把幅度归一化，环路增益
//   不随晶体 Q 值、驱动电平、跨阻增益变化——这是能在 FPGA 里跑的前提，
//   否则换个晶体就得重调整定。
//
// 符号约定（这一条最容易接反）：
//   相位随频率单调上升——低于谐振为负、高于谐振为正（扫频数据实测
//   -66.6° → +48.1°）。所以"相位为正"要用"降频"去纠正，PI 的输出
//   必须取负。err_mon 仍然输出真实相位符号，方便上位机看方向。
//
// ============================================================================
// 归一化怎么做的（这一版的重写重点）
// ============================================================================
//
// 老做法：比较 k 与 20，然后 mux 在两路移位之间选——一路右移 (k-20)，
// 一路左移 (20-k)。实测这一级 9 ns：一个 8 位减法算移位量、双向选择、
// 30 位桶形移位、再取负，全压在一拍里。
//
// 新做法：把"双向移位"化成一个单向算术右移。
//   令 X = num·2^20（就是把 num 放在 50 位字的 [49:20]，低 20 位补零），
//   令 sh = 40 - k，则
//
//       X >>> sh = num·2^20·2^-(40-k) = num·2^(k-20)
//
//   正好就是要的东西，而且 sh ∈ [11, 40] 恒为正——不需要再判断方向。
//   代价只是 X 宽到 50 位，但移位量恒定为正，省掉了一个 8 位减法、
//   一个方向 mux 和一整套反向移位器。
//
//   sh 的 40 位移位再拆两级（先移 sh[3:0]∈[0,15]，再移 16·sh[5:4]），
//   每级 4 个/2 个 mux 层，都比 10 ns 富余得多。
//
// ============================================================================
// 流水线（第三版，8 个组合级 / 7 组流水寄存器）
// ============================================================================
//
//   C0: 截断 + 取绝对值 + denom + 优先编码求 k + 40-k ；两个旋转乘法   并行
//   C1: (q_rot - i_rot) >>> 15
//   C2: X >>> sh[3:0]
//   C3: >>> 16·sh[5:4]  ，取 [23:0]
//   C4: 乘 sign(I) 得 e_phase；取负得 e_ctrl（两者并行，不是串联）
//   C5: e*kp、e*ki 两个乘法 ；|e| 比阈值
//   C6: integ + i_inc（32 位）+ 限幅
//   C7: p + i_next（32 位）+ 限幅，写输出
//
// 延迟 7 拍（data_valid 之后第 7 个上升沿输出更新）。一个驻留窗 2000 拍，
// 对环路相位裕度没有可测影响。qcm_top 的 dv_telem 同步延迟 8 拍（见那边的注释）。
//
// 位宽为什么收窄（能到 10 ns 的关键，不是流水线本身）：
//   1) I/Q 从 40 位截到 28 位（丢低 12 位）。累加器满幅 ≈ 2^29，真正有
//      信息量的只有 29-12 ≈ 17 位，其余全是累加余量。丢 12 位后 LSB = 2^12，
//      相对满幅 2^-17 = 7.6e-6，折成相位 4.4e-4 度，在 ADC 噪底之下。
//      收益：28x16 = 2 块 DSP（不必 3 块级联），加法树浅一层。
//   2) PI 算术从 64 位收到 32 位。e_ctrl 最大 2^23、kp/ki 最大 2^15，
//      乘积 >>>8 后最大 2^30，32 位有符号（±2^31）装得下；积分器本来
//      就钳在 ±2^28，也只要 30 位。原来声明 64 位纯属偷懒，白吃进位链。
//
// 定点约定：
//   e       : Q20，2^20 = 1 rad
//   kp / ki : Q8，输出增量 = e*kp>>8（频率字 LSB）
//   积分器  : 32 位，条件钳在 ±2^OFFSET_LIMIT，和输出限幅一致
module pll_controller #(
    parameter int ACC_W = 40,          // 上游 I/Q 的原始位宽
    parameter int IQ_W  = 28,          // 参与运算的截断位宽
    parameter int NUM_W = 30,
    parameter int OFF_W = 32,          // PI 算术位宽
    parameter int OFFSET_LIMIT = 28    // ±2^28 LSB ≈ ±3.1 MHz @ 50 MHz/2^32
) (
    input  wire                 clk,
    input  wire                 reset,
    input  wire                 enable,        // 只在 PLL_LOCK 状态拉高

    input  wire signed [ACC_W-1:0] i_component,
    input  wire signed [ACC_W-1:0] q_component,
    input  wire                 data_valid,    // 一个驻留窗结束

    input  wire [15:0]          kp,            // Q8
    input  wire [15:0]          ki,            // Q8
    input  wire [23:0]          lock_thresh,   // Q20，|e| 小于它算“准”
    input  wire [15:0]          lock_count,    // 连续多少次算锁定
    // 相位目标：先把 I/Q 转一个角度再算误差，零点就落在 phi = phase_target。
    // 用旋转而不是"给 e 减一个常数"，是因为 e 被 |I|+|Q| 归一化过，
    // 归一化因子随幅度变化，减常数会让零点随幅度漂移；旋转不会。
    input  wire signed [15:0]   phase_cos,     // Q15，默认 +32767
    input  wire signed [15:0]   phase_sin,     // Q15，默认 0

    output reg  signed [31:0]   freq_offset,   // 加到 init_freq 上
    output reg                  locked,
    output reg  signed [23:0]   err_mon,       // Q12，给上位机看（真实相位符号）
    output reg                  saturated
);

    localparam int TRUNC = ACC_W - IQ_W;

    localparam signed [OFF_W-1:0] LIM = {{(OFF_W-29){1'b0}}, 1'b1, {28{1'b0}}};

    // ======================================================== C0：截断 + 乘法
    // 截掉低 (ACC_W - IQ_W) 位，保留符号位，所以直接取高位段。
    wire signed [IQ_W-1:0] i_t = i_component[ACC_W-1 -: IQ_W];
    wire signed [IQ_W-1:0] q_t = q_component[ACC_W-1 -: IQ_W];

    wire [IQ_W-1:0] i_mag = i_t[IQ_W-1] ? (~i_t + 1'b1) : i_t;
    wire [IQ_W-1:0] q_mag = q_t[IQ_W-1] ? (~q_t + 1'b1) : q_t;
    wire [IQ_W:0]   denom = {1'b0, i_mag} + {1'b0, q_mag};

    // phase_cos / phase_sin 是准静态配置（上位机写寄存器才变，且只在空闲时写），
    // 所以在本地再寄存一拍毫无副作用，却能把"跨模块走线 + DSP + 加法树"拆成两段。
    reg signed [15:0] pcos_r, psin_r;
    always @(posedge clk or posedge reset) begin
        if (reset) begin pcos_r <= 16'sd32767; psin_r <= 16'sd0; end
        else       begin pcos_r <= phase_cos;  psin_r <= phase_sin; end
    end

    //   Q·cos(t) - I·sin(t) = A·sin(phi - t)
    wire signed [IQ_W+15:0] q_rot_c = q_t * pcos_r;      // 28b x 16b
    wire signed [IQ_W+15:0] i_rot_c = i_t * psin_r;

    reg signed [IQ_W+15:0] q_rot_s1, i_rot_s1;
    reg [IQ_W:0] denom_s1;               // 分母也寄存，把优先编码挪出 C0
    reg          i_neg_s1;
    reg [15:0]   kp_s1, ki_s1;

    // ======================================================== C1：旋转合成 + 求 k
    // 取绝对值（两级）→ 求分母（两级加法）→ 29 位优先编码（4 级）串起来
    // 约 9.7 ns，把 k 的计算推到这一拍，和 n_rot 并行，两边都不长。
    reg [5:0] k_s2;
    integer   b;
    always @* begin
        k_s2 = 6'd0;
        for (b = 0; b <= IQ_W; b = b + 1)
            if (denom_s1[b]) k_s2 = b[5:0];
    end

    // 归一化移位量：sh = 40 - k，恒正（k∈[0,28] → sh∈[12,40]）
    wire [5:0] sh_c = 6'd40 - k_s2;

    wire signed [IQ_W+16:0] n_rot_c = ({q_rot_s1[IQ_W+15], q_rot_s1} -
                                       {i_rot_s1[IQ_W+15], i_rot_s1}) >>> 15;
    reg signed [NUM_W-1:0] num_s2;
    reg [5:0]  sh_s2;
    reg        i_neg_s2;
    reg [15:0] kp_s2, ki_s2;

    // ======================================================== C2：低位段移位
    // X = num·2^20（50 位有符号，符号位天然在 [49]）
    wire signed [NUM_W+19:0] x_c = {num_s2, 20'b0};
    wire signed [NUM_W+19:0] ea_c = x_c >>> sh_s2[3:0];

    reg signed [NUM_W+19:0] ea_s3;
    reg [1:0]  shhi_s3;
    reg        i_neg_s3;
    reg [15:0] kp_s3, ki_s3;

    // ======================================================== C3：高位段移位
    wire signed [NUM_W+19:0] eb_c = ea_s3 >>> {shhi_s3, 4'b0};

    reg signed [23:0] e_norm_s4;      // 取 [23:0]，|e| ≤ 2^20.5，装得下
    reg        i_neg_s4;
    reg [15:0] kp_s4, ki_s4;

    // ======================================================== C4：符号还原
    // 注意这两个是**并行**的，不能写成 e_ctrl = -e_phase（那会串一个 24 位取负）：
    //   e_phase = sign(I) ? -e_norm : e_norm      —— 真实相位，单调，给上位机/锁定检测
    //   e_ctrl  = sign(I) ?  e_norm : -e_norm     —— 环路用，相位为正要降频
    // 两者只差一个符号，所以是同一个 mux 的两个方向。
    wire signed [23:0] e_phase_c = i_neg_s4 ? -e_norm_s4 : e_norm_s4;
    wire signed [23:0] e_ctrl_c  = i_neg_s4 ?  e_norm_s4 : -e_norm_s4;

    reg signed [23:0] e_ctrl_s5, e_phase_s5;
    reg [15:0]        kp_s5, ki_s5;

    // ======================================================== C5：PI 的两个乘法
    wire signed [15:0] kp_s5s = kp_s5;
    wire signed [15:0] ki_s5s = ki_s5;

    // 24x16 = 40 位，>>>8 之后最大 2^30，收进 32 位有符号绰绰有余
    wire signed [OFF_W-1:0] p_c     = (e_ctrl_s5 * kp_s5s) >>> 8;
    wire signed [OFF_W-1:0] i_inc_c = (e_ctrl_s5 * ki_s5s) >>> 8;

    // 锁定检测：幅值要从 e_phase 取绝对值。直接把有符号值拿去和阈值比会踩坑：
    // 负数按无符号比较会变成天文数字，锁定永远进不去。
    wire [23:0] e_abs   = e_phase_s5[23] ? (~e_phase_s5 + 1'b1) : e_phase_s5;
    wire [24:0] e_abs_w = {1'b0, e_abs};
    wire [24:0] thr_w   = {1'b0, lock_thresh};
    wire e_small_c = (e_abs_w <= thr_w);

    reg signed [OFF_W-1:0] p_s6, i_inc_s6;
    reg                    e_small_s6;
    reg signed [23:0]      e_phase_s6;

    // ======================================================== C6：积分
    reg  signed [OFF_W-1:0] integ;
    wire signed [OFF_W-1:0] i_next = integ + i_inc_s6;

    // 条件钳位抗饱和：积分器自己先钳住，输出再钳一次。
    // 如果只钳输出不钳积分，一旦积分器越过限幅，任何输入都拉不回来，
    // 环路就永久卡在饱和角上（这一条在 MATLAB 里复现过）。
    wire signed [OFF_W-1:0] i_next_c = (i_next > LIM)  ?  LIM :
                                       (i_next < -LIM) ? -LIM : i_next;

    reg signed [OFF_W-1:0] i_next_s7, p_s7;
    reg                    e_small_s7;
    reg signed [23:0]      e_phase_s7;

    // ======================================================== C7：输出
    wire signed [OFF_W-1:0] offset_raw = p_s7 + i_next_s7;
    wire signed [OFF_W-1:0] offset_c   = (offset_raw > LIM)  ?  LIM :
                                         (offset_raw < -LIM) ? -LIM : offset_raw;

    // 延迟 7 拍。dv_p[6] 在第 7 个沿之后为 1，正好对应输出级的前一拍。
    reg [6:0] dv_p;
    always @(posedge clk or posedge reset) begin
        if (reset) dv_p <= 7'd0;
        else       dv_p <= {dv_p[5:0], data_valid};
    end

    // ======================================================== 流水寄存
    reg [15:0] good_cnt;

    always @(posedge clk or posedge reset) begin
        if (reset) begin
            q_rot_s1 <= {IQ_W+16{1'b0}}; i_rot_s1 <= {IQ_W+16{1'b0}};
            denom_s1 <= {(IQ_W+1){1'b0}}; i_neg_s1 <= 1'b0; kp_s1 <= 16'd0; ki_s1 <= 16'd0;
            num_s2 <= {NUM_W{1'b0}}; sh_s2 <= 6'd40; i_neg_s2 <= 1'b0;
            kp_s2 <= 16'd0; ki_s2 <= 16'd0;
            ea_s3 <= {NUM_W+20{1'b0}}; shhi_s3 <= 2'd0; i_neg_s3 <= 1'b0;
            kp_s3 <= 16'd0; ki_s3 <= 16'd0;
            e_norm_s4 <= 24'sd0; i_neg_s4 <= 1'b0; kp_s4 <= 16'd0; ki_s4 <= 16'd0;
            e_ctrl_s5 <= 24'sd0; e_phase_s5 <= 24'sd0; kp_s5 <= 16'd0; ki_s5 <= 16'd0;
            p_s6 <= {OFF_W{1'b0}}; i_inc_s6 <= {OFF_W{1'b0}};
            e_small_s6 <= 1'b0; e_phase_s6 <= 24'sd0;
            i_next_s7 <= {OFF_W{1'b0}}; p_s7 <= {OFF_W{1'b0}};
            e_small_s7 <= 1'b0; e_phase_s7 <= 24'sd0;
            integ       <= {OFF_W{1'b0}};
            freq_offset <= 32'sd0;
            locked      <= 1'b0;
            err_mon     <= 24'sd0;
            saturated   <= 1'b0;
            good_cnt    <= 16'd0;
        end else if (!enable) begin
            // 退出 PLL 时清零，下次进来从 init_freq 重新开始
            q_rot_s1 <= {IQ_W+16{1'b0}}; i_rot_s1 <= {IQ_W+16{1'b0}};
            denom_s1 <= {(IQ_W+1){1'b0}}; i_neg_s1 <= 1'b0; kp_s1 <= 16'd0; ki_s1 <= 16'd0;
            num_s2 <= {NUM_W{1'b0}}; sh_s2 <= 6'd40; i_neg_s2 <= 1'b0;
            kp_s2 <= 16'd0; ki_s2 <= 16'd0;
            ea_s3 <= {NUM_W+20{1'b0}}; shhi_s3 <= 2'd0; i_neg_s3 <= 1'b0;
            kp_s3 <= 16'd0; ki_s3 <= 16'd0;
            e_norm_s4 <= 24'sd0; i_neg_s4 <= 1'b0; kp_s4 <= 16'd0; ki_s4 <= 16'd0;
            e_ctrl_s5 <= 24'sd0; e_phase_s5 <= 24'sd0; kp_s5 <= 16'd0; ki_s5 <= 16'd0;
            p_s6 <= {OFF_W{1'b0}}; i_inc_s6 <= {OFF_W{1'b0}};
            e_small_s6 <= 1'b0; e_phase_s6 <= 24'sd0;
            i_next_s7 <= {OFF_W{1'b0}}; p_s7 <= {OFF_W{1'b0}};
            e_small_s7 <= 1'b0; e_phase_s7 <= 24'sd0;
            integ       <= {OFF_W{1'b0}};
            freq_offset <= 32'sd0;
            locked      <= 1'b0;
            err_mon     <= 24'sd0;
            saturated   <= 1'b0;
            good_cnt    <= 16'd0;
        end else begin
            // ---- C0 → s1
            q_rot_s1  <= q_rot_c;
            i_rot_s1  <= i_rot_c;
            denom_s1  <= denom;
            i_neg_s1  <= i_t[IQ_W-1];
            kp_s1     <= kp;
            ki_s1     <= ki;

            // ---- C1 → s2
            num_s2    <= n_rot_c[NUM_W-1:0];
            sh_s2     <= sh_c;
            i_neg_s2  <= i_neg_s1;
            kp_s2     <= kp_s1;
            ki_s2     <= ki_s1;

            // ---- C2 → s3
            ea_s3     <= ea_c;
            shhi_s3   <= sh_s2[5:4];
            i_neg_s3  <= i_neg_s2;
            kp_s3     <= kp_s2;
            ki_s3     <= ki_s2;

            // ---- C3 → s4
            e_norm_s4 <= eb_c[23:0];
            i_neg_s4  <= i_neg_s3;
            kp_s4     <= kp_s3;
            ki_s4     <= ki_s3;

            // ---- C4 → s5
            e_ctrl_s5  <= e_ctrl_c;
            e_phase_s5 <= e_phase_c;
            kp_s5      <= kp_s4;
            ki_s5      <= ki_s4;

            // ---- C5 → s6
            p_s6       <= p_c;
            i_inc_s6   <= i_inc_c;
            e_small_s6 <= e_small_c;
            e_phase_s6 <= e_phase_s5;

            // ---- C6 → s7
            // 积分器是状态，必须按 dv_p[5] 门控：不门控会每拍累加同一个
            // i_inc，两窗之间（2000 拍）就把它加到天上去了。
            // 其余三个只是流水载体，无条件打拍无妨。
            if (dv_p[5]) integ <= i_next_c;
            i_next_s7  <= i_next_c;
            p_s7       <= p_s6;
            e_small_s7 <= e_small_s6;
            e_phase_s7 <= e_phase_s6;

            // ---- C7 → 输出
            if (dv_p[6]) begin
                err_mon     <= e_phase_s7 >>> 8;      // Q20 -> Q12
                saturated   <= (offset_raw != offset_c);
                freq_offset <= offset_c[31:0];

                if (e_small_s7) begin
                    if (good_cnt >= lock_count) locked <= 1'b1;
                    else                        good_cnt <= good_cnt + 16'd1;
                end else begin
                    good_cnt <= 16'd0;
                    locked   <= 1'b0;
                end
            end
        end
    end

endmodule

