`define pi 3.14159265358979323846  // Define of  pi

module dds_sine_generator (
    input wire clk,               // 逻辑主时钟（100 MHz）
    input wire ce,                // 采样使能（每 2 拍一次 => 50 MHz 更新率）
    input wire reset,             // Active-high reset
    input wire [31:0] freq_tuning_word, // Frequency control (32-bit precision)
    output reg [7:0] dac_data,     // 8-bit output to DAC
    output reg [7:0] q_dac_data,   // 8-bit output that Quadrature to the dac_data
    // 已取补码的参考（和 dac_data 同拍、同深度）。给鉴相器专用。
    // 原来这个 ^8'h80 是在 qcm_top 里组合做的，等于在 ROM 输出后面
    // 再串一个 LUT 才进 DSP，实测这条 12.5 ns 成了全设计瓶颈。
    // 把它挪到 dac_data 寄存器的同一拍（并行打一拍），延迟不变、语义不变。
    output reg [7:0] ref_i_out,
    output reg [7:0] ref_q_out,
    output reg phase_accumulator_reset,  // reset signal for phase detector
    output wire [31:0] phase_accumulator_out // 供混合信号仿真对齐模拟侧相位
);

// Phase accumulator (32-bit for fine frequency resolution)
reg [31:0] phase_accumulator;
assign phase_accumulator_out = phase_accumulator;

// ROM for 8-bit sine wave (256 entries, 8-bit output)
reg [7:0] sine_rom [0:255];

// previous freq_tuning_word
reg [31:0] pre_freq_tuning_word;

// 综合版：Quartus 不能综合 $sin/$floor，改用 $readmemh 从 sine_rom.hex 初始化。
// sine_rom.hex 由同一公式 128 + floor(127*sin(2*pi*i/256)) 生成，与仿真逐字节一致。
initial begin
    $readmemh("sine_rom.hex", sine_rom);
end


// this block generate the hase_accumulator_reset signal
always @(posedge clk) begin
    if (reset) begin
     pre_freq_tuning_word<=0;
     phase_accumulator_reset<=0;
    end else begin
     pre_freq_tuning_word<=freq_tuning_word;
     if (pre_freq_tuning_word==freq_tuning_word) begin
        phase_accumulator_reset<=0;
     end else begin
        phase_accumulator_reset<=1;
     end
    end
end


// Phase accumulation and ROM lookup
always @(posedge clk or posedge reset) begin
    if (reset) begin
        phase_accumulator <= 0;
        dac_data <= 0;
        q_dac_data<=0;
        ref_i_out<=8'h80;
        ref_q_out<=8'h80;
    end else begin
        // Update phase accumulator (wraps automatically)
        // 只在采样使能拍推进：DDS 的实际更新率仍是 50 MHz，freq_tuning_word 的
        // 标定口径（fword = f * 2^32 / 50MHz）不变，上位机不用改。
        // dac_data / ref_* 仍然每拍重锁同一地址的值，8 位 ROM 后不加使能 mux。
        if (ce) phase_accumulator <= phase_accumulator + freq_tuning_word;

        // Use top 8 bits of accumulator for ROM address
        dac_data <= sine_rom[phase_accumulator[31:24]];
        q_dac_data<=sine_rom[phase_accumulator[31:24]-8'd64];

        // offset-binary -> 二进制补码，和上面两路同拍打一拍。
        // 这样鉴相器直接吃寄存器输出，ROM 和 DSP 之间不再夹一个 LUT。
        ref_i_out <= sine_rom[phase_accumulator[31:24]] ^ 8'h80;
        ref_q_out <= sine_rom[phase_accumulator[31:24]-8'd64] ^ 8'h80;
    end
end

endmodule