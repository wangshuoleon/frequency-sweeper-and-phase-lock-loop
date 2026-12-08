`timescale 1ns / 1ps

// 混合信号仿真的数字顶层。
//
// 与原始工程的区别：
//   1. 用 88-bit 指令口替代 UART + FIFO，避免 115200 baud 拖慢模拟环路；
//   2. DDS 的 offset-binary 输出在送鉴相器前翻 MSB，转成二进制补码
//      （原工程直接把 0..255 送进 $signed()，等效于把波形整体折了一下）；
//   3. 把 adc_in 暴露出来，由 cocotb 里的晶体模型逐拍驱动。
module sim_top #(
    parameter int DISSIPATION_MEASUREMENT_CYCLES = 200
) (
    input  logic               clk,
    input  logic               reset,

    // 指令口：{mode[8], init_freq[32], cycles_per_step[16], freq_step[32]}
    input  logic               instr_valid,
    input  logic [87:0]        instr_data,

    // 模拟边界：12-bit 二进制补码
    input  logic signed [11:0] adc_in,

    // 观测
    output logic [31:0]        dds_freq,
    output logic               frequency_update,
    output logic               sweep_start,
    output logic               sweep_done,
    output logic [39:0]        i_component,
    output logic [39:0]        q_component,
    output logic               data_valid,
    output logic               diss_enable,
    output logic [7:0]         dac_data,
    output logic [7:0]         q_dac_data,
    output logic [31:0]        dds_phase
);

    // frequency_sweeper 的 fifo_empty 端口实际语义是 data_ready（原 tb 里接的是 fifo_full）
    logic [87:0] held_instr;
    logic        pending;
    logic        fifo_rd_en;

    always_ff @(posedge clk or posedge reset) begin
        if (reset) begin
            held_instr <= '0;
            pending    <= 1'b0;
        end else if (instr_valid && !pending) begin
            held_instr <= instr_data;
            pending    <= 1'b1;
        end else if (fifo_rd_en) begin
            pending    <= 1'b0;
        end
    end

    frequency_sweeper #(
        .DISSIPATION_MEASUREMENT_CYCLES(DISSIPATION_MEASUREMENT_CYCLES)
    ) sweeper (
        .clk            (clk),
        .reset          (reset),
        .fifo_data      (held_instr),
        .fifo_empty     (pending),
        .fifo_rd_en     (fifo_rd_en),
        .dds_freq       (dds_freq),
        .sweep_start    (sweep_start),
        .sweep_done     (sweep_done),
        .frequency_update(frequency_update),
        .pll_offset(32'sd0),
        .pll_updates(16'd0),
        .lock_status(1'b0),
        .pll_enable(),
        .core_busy(),
        .cur_mode(),
        .dds_freq_used(),
        .Dissipation_Measurement_enable(diss_enable)
    );

    dds_sine_generator dds (
        .clk                    (clk),
        .reset                  (reset),
        .freq_tuning_word       (dds_freq),
        .dac_data               (dac_data),
        .q_dac_data             (q_dac_data),
        .phase_accumulator_reset(),
        .phase_accumulator_out  (dds_phase)
    );

    // offset-binary -> 二进制补码
    wire [7:0] ref_i = dac_data   ^ 8'h80;
    wire [7:0] ref_q = q_dac_data ^ 8'h80;

    phase_detector pd (
        .clk        (clk),
        .reset      (reset),
        .trigger    (frequency_update),
        .signal     (adc_in),
        .ref_sig    (ref_i),
        .ref_sig_q  (ref_q),
        .q_component(q_component),
        .i_component(i_component),
        .data_valid (data_valid)
    );

endmodule
