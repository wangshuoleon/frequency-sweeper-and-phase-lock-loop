`timescale 1ns / 1ps

// 命令引擎：寄存器映射 + 遥测 FIFO。
//
// 命令只有六条，够用且好实现：
//   0x01 WRITE  payload = ADDR(1) + DATA(4k)          -> ACK
//   0x02 READ   payload = ADDR(1) + N(1)              -> 0x82 + 4N 字节
//   0x03 START  payload = MODE(1)                     -> ACK
//   0x04 ABORT                                         -> ACK
//   0x05 PING                                          -> 0x85 + uptime(4)
//   0x06 DRAIN  payload = N(1)，1..3 条记录            -> 0x86 + 16N 字节
//
// 为什么遥测单独开一条 DRAIN，而不是让 FPGA 主动往外喷：
// UART 没有流控，主动喷一定会在上位机忙的时候溢出。改成“FPGA 先攒、
// 上位机按需取”，采集和传输就彻底解耦——环路更新率由晶体决定，
// 不再被波特率绑住。这是把 PI 放进 FPGA 之后必须配套改的一件事。
module qcm_cmd #(
    parameter int MAXPAY = 60
) (
    input  wire        clk,
    input  wire        reset,

    // UART 侧
    input  wire [7:0]  rx_data,
    input  wire        rx_valid,
    output wire [7:0]  tx_data,
    output wire        tx_start,
    input  wire        tx_busy,

    // 控制核心
    output reg         start_pulse,
    output reg         abort_pulse,
    output reg  [7:0]  mode,
    output reg  [31:0] init_freq,
    output reg  [31:0] freq_step,
    output reg  [15:0] cycles_per_step,
    output reg  [15:0] pll_updates,
    output reg  [15:0] kp,
    output reg  [15:0] ki,
    output reg  [23:0] lock_thresh,
    output reg  [15:0] lock_count,
    output reg signed [15:0] phase_cos,   // Q15，相位目标余弦
    output reg signed [15:0] phase_sin,   // Q15，相位目标正弦
    output reg         stream_en,

    // 核心状态
    input  wire        core_busy,
    input  wire        locked,
    input  wire        sweep_done_i,
    input  wire        saturated,
    input  wire signed [31:0] freq_offset,
    input  wire signed [23:0] err_mon,
    input  wire [31:0] dds_freq,

    // 遥测源
    input  wire        samp_valid,
    input  wire [31:0] samp_freq,
    input  wire signed [39:0] samp_i,
    input  wire signed [39:0] samp_q,
    input  wire signed [23:0] samp_err,
    input  wire [7:0]  samp_flags
);

    // ------------------------------------------------------------ 缓冲
    reg [7:0] rx_mem [0:MAXPAY-1];
    reg [7:0] tx_mem [0:MAXPAY-1];

    // ------------------------------------------------------------ 收帧
    wire        frame_valid;
    wire [7:0]  frame_type, frame_seq, frame_len;
    wire        crc_err;
    wire        byte_we;
    wire [5:0]  byte_addr;
    wire [7:0]  byte_data;

    frame_rx u_rx (
        .clk(clk), .reset(reset),
        .rx_data(rx_data), .rx_valid(rx_valid),
        .frame_valid(frame_valid), .frame_type(frame_type),
        .frame_seq(frame_seq), .frame_len(frame_len), .crc_err(crc_err),
        .byte_we(byte_we), .byte_addr(byte_addr), .byte_data(byte_data)
    );

    always @(posedge clk) begin
        if (byte_we) rx_mem[byte_addr] <= byte_data;
    end

    // ------------------------------------------------------------ 发帧
    reg        tx_go;
    reg [7:0]  tx_type_r, tx_len_r, tx_seq_r;
    wire       tx_busy_f;
    wire [5:0] tx_mem_addr;
    wire [7:0] tx_mem_data = tx_mem[tx_mem_addr];

    frame_tx u_tx (
        .clk(clk), .reset(reset),
        .start(tx_go), .tx_type(tx_type_r), .tx_seq(tx_seq_r), .tx_len(tx_len_r),
        .mem_addr(tx_mem_addr), .mem_data(tx_mem_data),
        .u_tx_data(tx_data), .u_tx_start(tx_start), .u_tx_busy(tx_busy),
        .busy(tx_busy_f)
    );

    // ------------------------------------------------------------ 遥测 FIFO
    localparam int TF_DEPTH = 256;
    reg  [7:0]  tf [0:TF_DEPTH-1];
    reg  [7:0]  tf_wp, tf_rp;
    reg  [8:0]  tf_cnt;
    reg  [15:0] drop_cnt;
    reg         tf_push;   // 本拍写入一个字节
    reg         tf_pop;    // 本拍取走一个字节

    wire tf_full  = (tf_cnt == TF_DEPTH);

    reg        pushing;
    reg [3:0]  push_i;
    reg [31:0] r_freq;
    reg signed [39:0] r_i, r_q;
    reg signed [23:0] r_err;
    reg [7:0]  r_flags, r_seq;

    wire [7:0] rec_byte =
        (push_i == 4'd0)  ? r_freq[7:0]   :
        (push_i == 4'd1)  ? r_freq[15:8]  :
        (push_i == 4'd2)  ? r_freq[23:16] :
        (push_i == 4'd3)  ? r_freq[31:24] :
        (push_i == 4'd4)  ? r_i[15:8]     :
        (push_i == 4'd5)  ? r_i[23:16]    :
        (push_i == 4'd6)  ? r_i[31:24]    :
        (push_i == 4'd7)  ? r_i[39:32]    :
        (push_i == 4'd8)  ? r_q[15:8]     :
        (push_i == 4'd9)  ? r_q[23:16]    :
        (push_i == 4'd10) ? r_q[31:24]    :
        (push_i == 4'd11) ? r_q[39:32]    :
        (push_i == 4'd12) ? r_err[7:0]    :
        (push_i == 4'd13) ? r_err[15:8]   :
        (push_i == 4'd14) ? r_flags       :
                            r_seq;

    always @(posedge clk or posedge reset) begin
        if (reset) begin
            pushing  <= 1'b0;
            push_i   <= 4'd0;
            tf_wp    <= 8'd0;
            drop_cnt <= 16'd0;
            tf_push  <= 1'b0;
            r_freq   <= 32'd0;
            r_i      <= 40'sd0;
            r_q      <= 40'sd0;
            r_err    <= 24'sd0;
            r_flags  <= 8'd0;
            r_seq    <= 8'd0;
        end else if (!pushing) begin
        tf_push <= 1'b0;
            if (samp_valid && stream_en) begin
                r_freq  <= samp_freq;
                r_i     <= samp_i;
                r_q     <= samp_q;
                r_err   <= samp_err;
                r_flags <= samp_flags;
                r_seq   <= r_seq + 8'd1;
                pushing <= 1'b1;
                push_i  <= 4'd0;
            end
        end else begin
            tf_push <= 1'b0;
            if (!tf_full) begin
                tf[tf_wp] <= rec_byte;
                tf_wp     <= tf_wp + 8'd1;
                tf_push   <= 1'b1;
                if (push_i == 4'd15) pushing <= 1'b0;
                else                 push_i  <= push_i + 4'd1;
            end else begin
                // 内存不够就整条丢弃并计数——宁可丢整条，也不要半条
                pushing  <= 1'b0;
                drop_cnt <= drop_cnt + 16'd1;
            end
        end
    end

    // FIFO 计数只在这一个 always 块里加减，避免多驱动（综合器不接受两处赋值）
    always @(posedge clk or posedge reset) begin
        if (reset) begin
            tf_cnt <= 9'd0;
        end else if (tf_push && tf_pop) begin
            tf_cnt <= tf_cnt;
        end else if (tf_push) begin
            tf_cnt <= tf_cnt + 9'd1;
        end else if (tf_pop) begin
            tf_cnt <= tf_cnt - 9'd1;
        end
    end

    // ------------------------------------------------------------ 状态
    reg        sweep_latch;
    reg [31:0] uptime;

    always @(posedge clk or posedge reset) begin
        if (reset) begin
            uptime      <= 32'd0;
            sweep_latch <= 1'b0;
        end else begin
            uptime <= uptime + 32'd1;
            if (start_pulse)       sweep_latch <= 1'b0;
            else if (sweep_done_i) sweep_latch <= 1'b1;
        end
    end

    wire [31:0] status = {
        27'd0,
        saturated,
        (tf_cnt > 9'd200),
        sweep_latch,
        locked,
        core_busy
    };

    // ------------------------------------------------------------ 寄存器
    reg [31:0] r_init, r_step, r_cyc, r_upd;
    reg [31:0] r_kp, r_ki, r_thr, r_lcnt, r_cos, r_sin;

    // 注意：rd_reg_idx / rd_val 必须声明在 rd_addr、rd_j 之后（见文件下方），
    // 否则 Verilator 会把前向引用当成隐式 1 bit 线网，读出来永远是 0 号寄存器。
    function automatic [31:0] reg_read(input [4:0] a);
        case (a)
            5'h10: reg_read = {16'd0, phase_cos};
            5'h11: reg_read = {16'd0, phase_sin};
            4'h0: reg_read = 32'h5143_4D01;              // 'QCM' + v1
            4'h1: reg_read = {29'd0, stream_en, abort_pulse, 1'b0};
            4'h2: reg_read = status;
            4'h3: reg_read = {24'd0, mode};
            4'h4: reg_read = r_init;
            4'h5: reg_read = r_step;
            4'h6: reg_read = r_cyc;
            4'h7: reg_read = r_upd;
            4'h8: reg_read = r_kp;
            4'h9: reg_read = r_ki;
            4'hA: reg_read = r_thr;
            4'hB: reg_read = r_lcnt;
            4'hC: reg_read = {23'd0, tf_cnt};
            4'hD: reg_read = {16'd0, drop_cnt};
            4'hE: reg_read = freq_offset;
            4'hF: reg_read = err_mon;
            default: reg_read = 32'd0;
        endcase
    endfunction

    // ------------------------------------------------------------ 命令 FSM
    // C_RD 拆成三级（2026-12，为 100 MHz）：
    //   原来一拍里干  rd_j → 地址加法 → 18 选 1 的 32 位寄存器 mux → 取字节 → 写 tx_mem，
    //   实测 15.5 ns，成了全设计瓶颈。现在：
    //     C_RDI : 只算地址（rd_addr + rd_j）→ rd_idx_r
    //     C_RDL : 只做 mux → rd_word
    //     C_RD  : 只用 rd_word 拆 4 个字节写 tx_mem
    //   每个字多 2 拍，而一帧 READ 响应在 1 Mbaud 下要两千多拍，代价为零。
    localparam [2:0]
        C_IDLE = 3'd0, C_DEC = 3'd1, C_WR = 3'd2, C_RD = 3'd3,
        C_DR = 3'd4, C_TXW = 3'd5, C_RDI = 3'd6, C_RDL = 3'd7;

    reg [2:0]  cs;
    reg [7:0]  cmd_type, cmd_len;
    reg [7:0]  i_cnt;
    reg [4:0]  w_addr, rd_addr;
    reg [1:0]  w_nb;
    reg [31:0] w_word;
    reg [7:0]  rd_n, rd_j, dr_n, dr_j;
    reg [4:0]  rd_idx_r;              // 已寄存的读索引
    reg [31:0] rd_word;               // 已寄存的读出字
    reg [7:0]  wr_ptr;                // READ 响应的字节写指针（自增，不做算术）
    reg [1:0]  byte_sel;              // rd_word 里取第几个字节
    reg [7:0]  resp_type, resp_len;
    reg        err_flag;
    reg [7:0]  err_code;

    // 正在拼的那个字：低 3 字节已存，第 4 字节（最高字节）用当前字节。
    // 拼接顺序别搞反——{rx_mem[i_cnt], w_word[23:0]} 才是
    // {b3, b2, b1, b0}；写成 {w_word[23:0], rx_mem[i_cnt]} 会整体循环移位一个字节。
    wire [31:0] w_word_next = {rx_mem[i_cnt], w_word[23:0]};

    // 读地址组合逻辑：必须写在这里，不能写在 reg 声明之前
    // rd_idx_c 由寄存器算出来（只一个 5 位加法），打进 rd_idx_r 后再选寄存器，
    // 这样"加法"和"18 选 1 大 mux"分在两拍，不再串成 15 ns。
    wire [4:0]  rd_idx_c = rd_addr + rd_j[4:0];
    wire [31:0] rd_val;

    always @(posedge clk or posedge reset) begin
        if (reset) begin
            cs <= C_IDLE;
            tx_go <= 1'b0;
            start_pulse <= 1'b0;
            abort_pulse <= 1'b0;
            mode <= 8'd0;
            stream_en <= 1'b0;
            r_init <= 32'd0; r_step <= 32'd0;
            r_cyc <= 32'd20000; r_upd <= 32'd2000;
            r_kp <= 32'd240; r_ki <= 32'd144;
            r_thr <= 32'd32768; r_lcnt <= 32'd8;
            init_freq <= 32'd0; freq_step <= 32'd0;
            cycles_per_step <= 16'd20000; pll_updates <= 16'd2000;
            kp <= 16'd240; ki <= 16'd144;
            lock_thresh <= 24'd32768; lock_count <= 16'd8;
            r_cos <= 32'd32767; r_sin <= 32'd0;
            phase_cos <= 16'sd32767; phase_sin <= 16'sd0;
            cmd_type <= 8'd0; cmd_len <= 8'd0;
            i_cnt <= 8'd0; w_addr <= 4'd0; w_nb <= 2'd0;
            w_word <= 32'd0; rd_addr <= 4'd0;
            rd_n <= 8'd0; rd_j <= 8'd0; dr_n <= 8'd0; dr_j <= 8'd0;
            rd_idx_r <= 5'd0; rd_word <= 32'd0;
            wr_ptr <= 8'd0; byte_sel <= 2'd0;
            resp_type <= 8'h81; resp_len <= 8'd0;
            err_flag <= 1'b0; err_code <= 8'd0;
            tx_type_r <= 8'h81; tx_len_r <= 8'd0; tx_seq_r <= 8'd0;
            tf_rp <= 8'd0;
            tf_pop <= 1'b0;
        end else begin
            tx_go       <= 1'b0;
            start_pulse <= 1'b0;
            abort_pulse <= 1'b0;
            tf_pop      <= 1'b0;

            case (cs)
                C_IDLE: begin
                    if (frame_valid) begin
                        cmd_type <= frame_type;
                        cmd_len  <= frame_len;
                        cs       <= C_DEC;
                    end
                end

                C_DEC: begin
                    err_flag  <= 1'b0;
                    resp_type <= 8'h81;
                    resp_len  <= 8'd0;
                    case (cmd_type)
                        8'h01: begin              // WRITE
                            if (cmd_len < 8'd5 || ((cmd_len - 8'd1) % 4) != 0) begin
                                err_flag <= 1'b1; err_code <= 8'h01; cs <= C_TXW;
                            end else begin
                                w_addr <= rx_mem[0][4:0];
                                i_cnt  <= 8'd1;
                                w_nb   <= 2'd0;
                                w_word <= 32'd0;
                                cs     <= C_WR;
                            end
                        end
                        8'h02: begin              // READ
                            if (cmd_len != 8'd2 || rx_mem[1] == 8'd0 || rx_mem[1] > 8'd15) begin
                                err_flag <= 1'b1; err_code <= 8'h02; cs <= C_TXW;
                            end else begin
                                rd_addr <= rx_mem[0][4:0];
                                rd_n    <= rx_mem[1];
                                rd_j    <= 8'd0;
                                i_cnt   <= 8'd0;
                                wr_ptr  <= 8'd0;
                                byte_sel<= 2'd0;
                                cs      <= C_RDI;
                            end
                        end
                        8'h03: begin              // START
                            mode    <= (cmd_len >= 8'd1) ? rx_mem[0] : mode;
                            start_pulse <= 1'b1;
                            cs      <= C_TXW;
                        end
                        8'h04: begin              // ABORT
                            abort_pulse <= 1'b1;
                            cs          <= C_TXW;
                        end
                        8'h05: begin              // PING
                            tx_mem[0] <= uptime[7:0];
                            tx_mem[1] <= uptime[15:8];
                            tx_mem[2] <= uptime[23:16];
                            tx_mem[3] <= uptime[31:24];
                            resp_type <= 8'h85; resp_len <= 8'd4;
                            cs        <= C_TXW;
                        end
                        8'h06: begin              // DRAIN
                            dr_n <= (rx_mem[0] == 8'd0)  ? 8'd1 :
                                    (rx_mem[0] >  8'd3)  ? 8'd3 : rx_mem[0];
                            dr_j <= 8'd0;
                            cs   <= C_DR;
                        end
                        default: begin
                            err_flag <= 1'b1; err_code <= 8'h7F; cs <= C_TXW;
                        end
                    endcase
                end

                // 逐字节拼装：第 4 个字节到位的同一拍把整个字写进寄存器
                C_WR: begin
                    if (w_nb != 2'd3) begin
                        w_word[w_nb*8 +: 8] <= rx_mem[i_cnt];
                        w_nb  <= w_nb + 2'd1;
                        i_cnt <= i_cnt + 8'd1;
                    end else begin
                        w_nb <= 2'd0;
                        case (w_addr)
                            4'h1: begin
                                stream_en <= w_word_next[2];
                                if (w_word_next[0]) abort_pulse <= 1'b1;
                            end
                            4'h3: mode <= w_word_next[7:0];
                            4'h4: begin r_init <= w_word_next; init_freq <= w_word_next; end
                            4'h5: begin r_step <= w_word_next; freq_step <= w_word_next; end
                            4'h6: begin r_cyc  <= w_word_next; cycles_per_step <= w_word_next[15:0]; end
                            4'h7: begin r_upd  <= w_word_next; pll_updates <= w_word_next[15:0]; end
                            4'h8: begin r_kp   <= w_word_next; kp <= w_word_next[15:0]; end
                            4'h9: begin r_ki   <= w_word_next; ki <= w_word_next[15:0]; end
                            4'hA: begin r_thr  <= w_word_next; lock_thresh <= w_word_next[23:0]; end
                            4'hB: begin r_lcnt <= w_word_next; lock_count <= w_word_next[15:0]; end
                            5'h10: begin r_cos <= w_word_next; phase_cos <= w_word_next[15:0]; end
                            5'h11: begin r_sin <= w_word_next; phase_sin <= w_word_next[15:0]; end
                            default: ;
                        endcase
                        w_addr <= w_addr + 4'd1;
                        i_cnt  <= i_cnt + 8'd1;
                        if (i_cnt + 8'd1 >= cmd_len) cs <= C_TXW;
                    end
                end

                // 逐字读：先算地址
                C_RDI: begin
                    rd_idx_r <= rd_idx_c;
                    cs       <= C_RDL;
                end

                // 再选寄存器
                C_RDL: begin
                    rd_word <= rd_val;
                    cs      <= C_RD;
                end

                // 最后拆字节写发送缓冲。
                // 一拍只写一个字节，地址就是自增指针 wr_ptr——不要再算
                // i_cnt+0..+3 这种"四条地址各带一个加法器"的写法：
                // 那个加法和 60 项译码串起来实测 13.4 ns。
                C_RD: begin
                    tx_mem[wr_ptr] <= rd_word[{byte_sel, 3'b000} +: 8];
                    wr_ptr    <= wr_ptr + 8'd1;
                    byte_sel  <= byte_sel + 2'd1;
                    if (byte_sel == 2'd3) begin
                        rd_j <= rd_j + 8'd1;
                        if (rd_j + 8'd1 >= rd_n) begin
                            resp_type <= 8'h82;
                            resp_len  <= {rd_n[5:0], 2'b00};
                            cs        <= C_TXW;
                        end else begin
                            cs        <= C_RDI;
                        end
                    end
                end

                // 从遥测 FIFO 取整条记录
                C_DR: begin
                    if (tf_cnt != 9'd0) begin
                        tx_mem[dr_j] <= tf[tf_rp];
                        tf_rp  <= tf_rp + 8'd1;
                        tf_pop <= 1'b1;
                        dr_j   <= dr_j + 8'd1;
                        if (dr_j + 8'd1 >= {dr_n[3:0], 4'b0000}) begin
                            resp_type <= 8'h86;
                            resp_len  <= {dr_n[3:0], 4'b0000};
                            cs        <= C_TXW;
                        end
                    end else begin
                        resp_type <= 8'h86;
                        resp_len  <= dr_j;
                        cs        <= C_TXW;
                    end
                end

                // 等发送器空闲后发一帧
                C_TXW: begin
                    if (!tx_busy_f) begin
                        if (err_flag) begin
                            tx_mem[0] <= err_code;
                            tx_type_r <= 8'h80;
                            tx_len_r  <= 8'd1;
                        end else begin
                            tx_type_r <= resp_type;
                            tx_len_r  <= resp_len;
                        end
                        tx_seq_r <= cmd_type;
                        tx_go    <= 1'b1;
                        cs       <= C_IDLE;
                        err_flag <= 1'b0;
                    end
                end

                default: cs <= C_IDLE;
            endcase
        end
    end

    assign rd_val = reg_read(rd_idx_r);

endmodule