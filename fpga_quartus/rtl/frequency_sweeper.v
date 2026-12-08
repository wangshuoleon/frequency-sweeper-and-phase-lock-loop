module frequency_sweeper #(
   parameter DISSIPATION_MEASUREMENT_CYCLES = 16'd200 // Max cycles for dissipation measurement
)(
    input wire clk,                // 逻辑主时钟（100 MHz）
    input wire ce,                 // 采样使能：驻留窗按"采样点"计数，不是按 clk 计数
    input wire reset,              // Active-high reset
    // FIFO Interface
    input wire [87:0] fifo_data,   // Instruction from FIFO (expanded to 88 bits)
    input wire fifo_empty,         // 注意：这个端口的实际语义是 “数据就绪”
    output reg fifo_rd_en,         // FIFO read enable
    // DDS Control Interface
    output reg [31:0] dds_freq,    // Current frequency tuning word
    output reg sweep_start,        // Pulse to start sweep
    output reg sweep_done,         // Pulse when sweep completes
	 output reg frequency_update, // Pulse when new frequency is valid
    // PLL Interface
    input wire signed [31:0] pll_offset,  // 来自 pll_controller 的频率偏移
    input wire [15:0] pll_updates,        // PLL 模式下最多迭代多少个驻留
    input wire lock_status,               // pll_controller 的锁定指示
    output reg  pll_enable,               // 使能 pll_controller
    output reg  core_busy,                // 1 = 正在扫频/PLL/耗散
    output reg  [7:0] cur_mode,           // 当前模式，给状态寄存器用
    output reg  [31:0] dds_freq_used,     // 刚刚结束的那个窗口用的频率（打标签用）
    output reg Dissipation_Measurement_enable    //signal for mux the tx
);

    // Instruction registers (expanded)
    reg [31:0] init_freq;
    reg [15:0] cycles_per_step;
    reg [31:0] freq_step;
    reg [87:0] instr_buffer;


    // Sweep control
    reg [15:0] cycle_counter;
    reg [7:0] step_counter;        // 255 steps max (8-bit)
    reg [15:0] pll_step_counter;   // PLL 迭代计数
    reg [2:0] state;               // Expanded to 3 bits for extra states
    // Pipeline registers
    reg [2:0] decode_stage;        // decode state
    reg [2:0] load_cycles;       // load cycles for the instruction

    // State encoding
    localparam IDLE      = 3'b000;
    localparam LOAD      = 3'b001;
    localparam DECODE    = 3'b111;
    localparam SWEEP     = 3'b010;
    localparam PLL_LOCK  = 3'b011;
    localparam Dissipation_Measurement = 3'b100;

    // init_freq + pll_offset，带饱和，防止偏移把频率字推到 0 或回绕。
    // 用 33 bit 有符号求和：最高位一置位就是越界，再按偏移符号判是上溢还是下溢。
    wire signed [32:0] freq_sum = {1'b0, init_freq} + {{1{pll_offset[31]}}, pll_offset};
    wire [31:0] freq_clamped = freq_sum[32] ? (pll_offset[31] ? 32'd0 : 32'hFFFF_FFFF)
                                            : freq_sum[31:0];

    // State machine
    always @(posedge clk or posedge reset) begin
        if (reset) begin
            state <= IDLE;
            fifo_rd_en <= 0;
            sweep_start <= 0;
            sweep_done <= 0;
            dds_freq <= 0;
            pll_enable <= 0;
            core_busy <= 0;
            cur_mode <= 0;
            Dissipation_Measurement_enable <= 0;
        end else begin
            case (state)
                IDLE: begin
                    sweep_done <= 0;
                    core_busy <= 0;
                    pll_enable <= 0;
						  frequency_update <= 0; // No new frequency update during sweep
                    if (fifo_empty) begin
                        // hand shake with FIFO
                        fifo_rd_en <= 1;
                        state <= LOAD;
                        // reset the load counter
                        load_cycles <= 0;


                    end
                end


                LOAD: begin
                    fifo_rd_en <= 0;
                    // load the instruction
                    // this path could be set as multiple cycles in timing constraints
                    instr_buffer <= fifo_data;
                    // reset the decode stage to 0
                    decode_stage <= 0;
                    if (load_cycles < 4) begin
                        load_cycles <= load_cycles + 1;
                    end else begin
                        load_cycles <= 0;
                        state <= DECODE; // go to decode state after loading
                    end
                end

                DECODE: begin
                  case (decode_stage)
                        3'd0: begin
                        init_freq <= instr_buffer[79:48];
                        decode_stage <= 3'd1;
                    end
                        3'd1: begin
                        cycles_per_step <= instr_buffer[47:32];
                        decode_stage <= 3'd2;
                    end
                        3'd2: begin
                        freq_step <= instr_buffer[31:0];
                        decode_stage <= 3'd3;
                    end
                        3'd3: begin
                        // mode_select <= instr_buffer[87];
                        // 0 = Sweep, 1 = PLL
                        dds_freq <= init_freq;  // Initialize frequency
                        dds_freq_used <= init_freq;
                        cycle_counter <= 0;
                        step_counter <= 0;
                        pll_step_counter <= 0;
                        core_busy <= 1;
                        cur_mode <= instr_buffer[87:80];
						frequency_update <= 1; // Indicate new frequency is valid
                         // Instruction decoder mux
                        case (instr_buffer[87:80])
                                8'd0: begin
                                sweep_start <= 1;
                                state <= SWEEP;
                                end
                                8'd255: begin
                                pll_enable <= 1;
                                state <= PLL_LOCK;
                                end
                                8'd1: begin
                                state <= Dissipation_Measurement;
                                end
                                default: begin
                                core_busy <= 0;
                                state <= IDLE; // fallback
                                end
                        endcase
                        end

                    endcase

                 end


                SWEEP: begin
                    sweep_start <= 0;
                    if (cycle_counter < cycles_per_step) begin
                        if (ce) cycle_counter <= cycle_counter + 1;
									frequency_update <= 0; // No new frequency update during sweep
                    end else begin
                        cycle_counter <= 0;
                        if (step_counter < 8'd255) begin
                            step_counter <= step_counter + 1;
                            dds_freq <= dds_freq + freq_step;
                            dds_freq_used <= dds_freq;   // 刚结束的那窗用的频率
								 frequency_update <= 1; // New frequency is valid
                        end else begin
                            sweep_done <= 1;
                            state <= IDLE;
                        end
                    end
                end

                // ---------------------------------------------------- PLL
                // 每个驻留窗结束后，用 pll_controller 算出的偏移更新频率字。
                // 注意这里必须在 init_freq 上加偏移，而不是在 dds_freq 上累加：
                // 累加会把积分器的漂移变成二次项，环路自己就跑飞了。
                PLL_LOCK: begin
                    if (cycle_counter < cycles_per_step) begin
                        if (ce) cycle_counter <= cycle_counter + 1;
                        frequency_update <= 0;
                    end else begin
                        cycle_counter <= 0;
                        dds_freq <= freq_clamped;
                        dds_freq_used <= dds_freq;
                        frequency_update <= 1;

                        if (pll_step_counter >= pll_updates) begin
                            sweep_done <= 1;
                            core_busy <= 0;
                            pll_enable <= 0;
                            state <= IDLE;
                        end else begin
                            pll_step_counter <= pll_step_counter + 1;
                        end
                    end
                end

                Dissipation_Measurement: begin
                    // set a flag signal for dissipation measurement
                    Dissipation_Measurement_enable <= 1;

                    if (cycle_counter < DISSIPATION_MEASUREMENT_CYCLES) begin
                        if (ce) cycle_counter <= cycle_counter + 1;
                    end else begin
                        cycle_counter <= 0;
                        Dissipation_Measurement_enable <= 0; // Reset the flag
                        // FIX: 原版没有回到 IDLE，进入该状态后永远出不来，
                        // Dissipation_Measurement_enable 也会每拍重新拉高。
                        core_busy <= 0;
                        sweep_done <= 1;
                        state <= IDLE;
                    end
                end
            endcase
        end
    end
endmodule