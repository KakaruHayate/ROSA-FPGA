//============================================================================
// hc595_driver.v - 74HC595 三线串行移位驱动 (AC620 两片级联)
//============================================================================
// AC620 使用两片 74HC595 级联，每帧 16 位串行数据：
//   高位优先：先发送 data[15]（第一片 QH 输出），最后 data[0]。
//   第一片 74HC595 输出段选 HEX_[A:G,DP]（共阳极，低电平点亮）。
//   第二片 74HC595 输出位选 HEX_SEL[0:7]（共阳极，低电平点亮）。
//
// 接口时序：
//   1. SEG7_SCLK 上升沿将 SEG7_DIO 移入移位寄存器。
//   2. 16 位全部移入后，SEG7_RCLK 上升沿将数据锁存到存储寄存器。
//
// 输入：seg_data[7:0] = {dp,g,f,e,d,c,b,a} 低电平点亮
//       sel_data[7:0] = {digit7..digit0} 低电平点亮
// 输出：三线串行 SEG7_SCLK / SEG7_DIO / SEG7_RCLK
//============================================================================

module hc595_driver (
    input        clk,
    input        rst_n,
    input        en,
    input  [7:0] seg_data,
    input  [7:0] sel_data,
    output       SEG7_SCLK,
    output       SEG7_DIO,
    output       SEG7_RCLK
);

    wire [15:0] frame = {seg_data, sel_data};

    localparam S_IDLE  = 2'd0;
    localparam S_SHIFT = 2'd1;
    localparam S_LATCH = 2'd2;

    reg [1:0] state;
    reg [4:0] bit_cnt;
    reg [15:0] sr;
    reg sclk, rclk, dio;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state   <= S_IDLE;
            bit_cnt <= 5'd0;
            sr      <= 16'd0;
            sclk    <= 1'b0;
            rclk    <= 1'b0;
            dio     <= 1'b0;
        end else begin
            case (state)
                S_IDLE: begin
                    sclk <= 1'b0;
                    rclk <= 1'b0;
                    dio  <= 1'b0;
                    if (en) begin
                        sr     <= frame;
                        bit_cnt <= 5'd0;
                        state   <= S_SHIFT;
                    end
                end

                S_SHIFT: begin
                    if (!sclk) begin
                        // 低半周期：设置 DIO 为当前最高位
                        dio  <= sr[15];
                        sclk <= 1'b1;
                    end else begin
                        // 高半周期：上升沿采样，移位
                        sclk <= 1'b0;
                        sr   <= {sr[14:0], 1'b0};
                        if (bit_cnt == 5'd15) begin
                            state <= S_LATCH;
                        end else begin
                            bit_cnt <= bit_cnt + 1'b1;
                        end
                    end
                end

                S_LATCH: begin
                    sclk <= 1'b0;
                    rclk <= 1'b1;   // 上升沿锁存
                    dio  <= 1'b0;
                    state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

    assign SEG7_SCLK = sclk;
    assign SEG7_DIO  = dio;
    assign SEG7_RCLK = rclk;

endmodule