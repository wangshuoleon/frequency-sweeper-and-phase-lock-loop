`timescale 1ns / 1ps

// 完整顶层：UART + 帧协议 + 命令引擎 + 扫频/PLL 核心 + DDS + 鉴相。
//
// 数据通路：
//   PC --UART--> frame_rx --> qcm_cmd --> 88-bit 指令 --> frequency_sweeper
//                                            |                 |
//                                            |                 +--> dds_freq --> DDS --> dac_out
//                                            |                                      |
//                                            |                                   q_dac_out
//                                            v                                      v
//                                        (寄存器)                            phase_detector <-- adc_in
//                                            ^                                      |
//                                            |                                 i/q (40 bit)
//                                            +----------- 遥测 FIFO <---------------+
//                                            |
//                                      frame_tx --> UART --> PC
//
// 环路闭合在 FPGA 内部（pll_controller），串口只负责配置和取数，
// 所以环路速率由晶体时间常数决定，不再被波特率卡住。
module qcm_top #(
    parameter int CLK_HZ    = 50_000_000,
    parameter int BAUD      = 1_000_000,
    parameter int DISS_CYCLES = 200
) (
    input  wire               clk,
    input  wire               ce,      // 采样使能：每 clk/ce 放行一次模拟侧链节
    input  wire               reset,

    // 串口
    input  wire               uart_rx,
    output wire               uart_tx,

    // 模拟边界
    input  wire signed [11:0] adc_in,
    output wire [7:0]         dac_out,
    output wire [7:0]         q_dac_out,

    // 观测（仿真/ILA 用）
    output wire [31:0]        dds_freq,
    output wire               frequency_update,
    output wire               data_valid,
    output wire signed [39:0] i_component,
    output wire signed [39:0] q_component,
    output wire               locked,
    output wire signed [31:0] pll_offset,
    output wire               diss_enable,
    output wire [31:0]        dds_phase,
    output wire [7:0]         status_led
);

    // ------------------------------------------------------------ 串口物理层
    wire [7:0] rx_data;
    wire       rx_valid;
    wire [7:0] tx_data;
    wire       tx_start;
    wire       tx_busy;

    uart_phy #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) u_uart (
        .clk(clk), .reset(reset),
        .rx(uart_rx), .tx(uart_tx),
        .rx_data(rx_data), .rx_valid(rx_valid),
        .tx_data(tx_data), .tx_start(tx_start), .tx_busy(tx_busy)
    );

    // ------------------------------------------------------------ 命令引擎
    wire        start_pulse, abort_pulse;
    wire [7:0]  mode;
    wire [31:0] init_freq, freq_step;
    wire [15:0] cycles_per_step, pll_updates;
    wire [15:0] kp, ki;
    wire [23:0] lock_thresh;
    wire [15:0] lock_count;
    wire signed [15:0] phase_cos, phase_sin;
    wire        stream_en;

    wire        core_busy, sweep_done, saturated;
    wire signed [23:0] err_mon;
    wire [31:0] dds_freq_used;
    wire [7:0]  cur_mode;

    // 遥测源
    wire        samp_valid;

    qcm_cmd u_cmd (
        .clk(clk), .reset(reset),
        .rx_data(rx_data), .rx_valid(rx_valid),
        .tx_data(tx_data), .tx_start(tx_start), .tx_busy(tx_busy),

        .start_pulse(start_pulse), .abort_pulse(abort_pulse),
        .mode(mode), .init_freq(init_freq), .freq_step(freq_step),
        .cycles_per_step(cycles_per_step), .pll_updates(pll_updates),
        .kp(kp), .ki(ki), .lock_thresh(lock_thresh), .lock_count(lock_count),
        .phase_cos(phase_cos), .phase_sin(phase_sin),
        .stream_en(stream_en),

        .core_busy(core_busy), .locked(locked), .sweep_done_i(sweep_done),
        .saturated(saturated), .freq_offset(pll_offset), .err_mon(err_mon),
        .dds_freq(dds_freq),

        .samp_valid(samp_valid), .samp_freq(dds_freq_used),
        .samp_i(i_component), .samp_q(q_component),
        .samp_err(err_mon),
        .samp_flags({diss_enable, 1'b0, cur_mode[0], core_busy, saturated, locked, 1'b0, 1'b0})
    );

    // ------------------------------------------------------------ 指令保持
    // 1 深度：START 之后把指令挂住，等 sweeper 取走
    reg [87:0] held_instr;
    reg        pending;
    wire       fifo_rd_en;

    always @(posedge clk or posedge reset) begin
        if (reset) begin
            held_instr <= 88'd0;
            pending    <= 1'b0;
        end else if (start_pulse) begin
            held_instr <= {mode, init_freq, cycles_per_step, freq_step};
            pending    <= 1'b1;
        end else if (fifo_rd_en) begin
            pending    <= 1'b0;
        end
    end

    // ABORT 直接把核心拍回 IDLE：sweeper 没有软复位口，用复位脉冲最省事，
    // 代价是会清掉本轮已采的统计——这对"停一下"这个语义是合理的。
    wire core_reset = reset | abort_pulse;

    // ------------------------------------------------------------ 核心
    wire        pll_enable;
    // 鉴相器参考（已经是补码，在 dds_sine_generator 里与 dac_out 同拍打好的）。
    // 这里必须显式声明位宽：只靠端口连接生成的隐式线网是 1 bit，会截掉高 7 位。
    wire [7:0]  ref_i;
    wire [7:0]  ref_q;
    wire        pll_locked;
    wire        core_locked;
    wire [15:0] pll_upd_used;

    assign locked = pll_locked;

    frequency_sweeper #(
        .DISSIPATION_MEASUREMENT_CYCLES(DISS_CYCLES)
    ) u_sweeper (
        .clk(clk), .ce(ce), .reset(core_reset),
        .fifo_data(held_instr), .fifo_empty(pending), .fifo_rd_en(fifo_rd_en),
        .dds_freq(dds_freq), .sweep_start(), .sweep_done(sweep_done),
        .frequency_update(frequency_update),
        .pll_offset(pll_offset), .pll_updates(pll_updates), .lock_status(pll_locked),
        .pll_enable(pll_enable), .core_busy(core_busy), .cur_mode(cur_mode),
        .dds_freq_used(dds_freq_used),
        .Dissipation_Measurement_enable(diss_enable)
    );

    dds_sine_generator u_dds (
        .clk(clk), .ce(ce), .reset(reset),
        .freq_tuning_word(dds_freq),
        .dac_data(dac_out), .q_dac_data(q_dac_out),
        .ref_i_out(ref_i), .ref_q_out(ref_q),
        .phase_accumulator_reset(),
        .phase_accumulator_out(dds_phase)
    );


    phase_detector u_pd (
        .clk(clk), .ce(ce), .reset(reset),
        .trigger(frequency_update),
        .signal(adc_in), .ref_sig(ref_i), .ref_sig_q(ref_q),
        .q_component(q_component), .i_component(i_component), .data_valid(data_valid)
    );

    pll_controller u_pll (
        .clk(clk), .reset(core_reset),
        .enable(pll_enable),
        .i_component(i_component), .q_component(q_component), .data_valid(data_valid),
        .kp(kp), .ki(ki), .lock_thresh(lock_thresh), .lock_count(lock_count),
        .phase_cos(phase_cos), .phase_sin(phase_sin),
        .freq_offset(pll_offset), .locked(pll_locked),
        .err_mon(err_mon), .saturated(saturated)
    );

    // 遥测只在核心运行、且上位机打开流时才记录。
    // pll_controller 现在是 7 拍延迟，locked/saturated/err_mon 比 data_valid
    // 晚 7 拍才更新，所以遥测的采样点也推 7 拍，保证 I/Q 和 flags 属于同一个窗。
    // （旧版这里只推 4 拍，flags 比 I/Q 早一个窗，属于遗留的 off-by-one。）
    reg [7:0] dv_telem;
    always @(posedge clk or posedge reset) begin
        if (reset) dv_telem <= 8'd0;
        else       dv_telem <= {dv_telem[6:0], data_valid};
    end

    assign samp_valid = dv_telem[7] && stream_en;

    assign status_led = {cur_mode[3:0], diss_enable, pll_locked, core_busy, 1'b1};

endmodule
