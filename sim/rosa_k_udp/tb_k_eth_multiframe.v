`timescale 1ns/1ps

`ifndef REQUEST_FILE
`define REQUEST_FILE "request_frames.hex"
`endif
`ifndef EXPECTED_FILE
`define EXPECTED_FILE "expected_frames.hex"
`endif

module tb_k_eth_multiframe;
    parameter T = 64;
    parameter NFRAME = 32;
    parameter TX_PHASE_NS = 7;
    parameter KB = 2;
    parameter C = 4;
    localparam REQUEST_BYTES = NFRAME * T;
    localparam EXPECTED_BYTES = NFRAME * 2 * T;
    localparam REPLY_BYTES = 2 * T;
    localparam HEADER_BYTES = 50;

    reg rst;
    reg gclk;
    reg rxc;
    reg txc;
    reg rxdv;
    reg [3:0] rxd;
    wire [3:0] txd;
    wire txen;
    wire e_reset;
    wire [3:0] led;
    wire seg7_sclk, seg7_dio, seg7_rclk;

    rosa_k_eth_top #(.T(T), .KB(KB), .C(C), .HAS_SEG(0)) uut (
        .rst(rst),
        .FPGA_GCLK1(gclk),
        .E_RESET(e_reset),
        .E_RXC(rxc),
        .E_RXDV(rxdv),
        .E_RXD(rxd),
        .E_RXER(1'b0),
        .E_TXC(txc),
        .E_TXEN(txen),
        .E_TXD(txd),
        .led(led),
        .SEG7_SCLK(seg7_sclk),
        .SEG7_DIO(seg7_dio),
        .SEG7_RCLK(seg7_rclk)
    );

    initial gclk = 1'b0;
    always #10 gclk = ~gclk;
    initial rxc = 1'b0;
    always #20 rxc = ~rxc;
    initial txc = 1'b0;
    initial #(TX_PHASE_NS) forever #20 txc = ~txc;

    reg [7:0] request_mem [0:REQUEST_BYTES-1];
    reg [7:0] expected_mem [0:EXPECTED_BYTES-1];

    reg tbcrc_en;
    reg tbcrc_rst;
    wire [31:0] tbc;
    wire [31:0] tbcn;

    crc u_tbcrc (
        .Clk(rxc),
        .Reset(tbcrc_rst),
        .Enable(tbcrc_en),
        .Data(rxd),
        .Crc(tbc),
        .CrcNext(tbcn)
    );
    defparam u_tbcrc.Tp = 1;

    task send_byte;
        input [7:0] value;
        begin
            @(negedge rxc);
            rxdv = 1'b1;
            rxd = value[3:0];
            @(negedge rxc);
            rxd = value[7:4];
        end
    endtask

    integer send_index;
    reg [15:0] udp_len;
    reg [15:0] ip_len;
    reg [31:0] fcs;

    task send_frame;
        input integer frame_index;
        begin
            tbcrc_rst = 1'b1;
            tbcrc_en = 1'b0;
            for (send_index = 0; send_index < 7; send_index = send_index + 1)
                send_byte(8'h55);
            send_byte(8'hd5);
            @(posedge rxc);
            #1;
            tbcrc_rst = 1'b0;
            tbcrc_en = 1'b1;

            send_byte(8'h00); send_byte(8'h0a); send_byte(8'h35);
            send_byte(8'h01); send_byte(8'hfe); send_byte(8'hc0);
            send_byte(8'hd0); send_byte(8'h50); send_byte(8'h99);
            send_byte(8'h7c); send_byte(8'hea); send_byte(8'h87);
            send_byte(8'h08); send_byte(8'h00);

            ip_len = 16'd28 + T;
            send_byte(8'h45); send_byte(8'h00);
            send_byte(ip_len[15:8]); send_byte(ip_len[7:0]);
            send_byte(8'h00); send_byte(frame_index[7:0]);
            send_byte(8'h40); send_byte(8'h00);
            send_byte(8'h80); send_byte(8'h11);
            send_byte(8'h00); send_byte(8'h00);
            send_byte(8'hc0); send_byte(8'ha8); send_byte(8'h00); send_byte(8'h03);
            send_byte(8'hc0); send_byte(8'ha8); send_byte(8'h00); send_byte(8'h02);

            udp_len = 16'd8 + T;
            send_byte(8'h80); send_byte(8'h00);
            send_byte(8'h80); send_byte(8'h00);
            send_byte(udp_len[15:8]); send_byte(udp_len[7:0]);
            send_byte(8'h00); send_byte(8'h00);

            for (send_index = 0; send_index < T; send_index = send_index + 1)
                send_byte(request_mem[frame_index*T + send_index]);

            @(posedge rxc);
            #1;
            tbcrc_en = 1'b0;
            fcs = {
                ~tbc[28], ~tbc[29], ~tbc[30], ~tbc[31],
                ~tbc[24], ~tbc[25], ~tbc[26], ~tbc[27],
                ~tbc[20], ~tbc[21], ~tbc[22], ~tbc[23],
                ~tbc[16], ~tbc[17], ~tbc[18], ~tbc[19],
                ~tbc[12], ~tbc[13], ~tbc[14], ~tbc[15],
                ~tbc[8],  ~tbc[9],  ~tbc[10], ~tbc[11],
                ~tbc[4],  ~tbc[5],  ~tbc[6],  ~tbc[7],
                ~tbc[0],  ~tbc[1],  ~tbc[2],  ~tbc[3]
            };
            send_byte({fcs[27:24], fcs[31:28]});
            send_byte({fcs[19:16], fcs[23:20]});
            send_byte({fcs[11:8], fcs[15:12]});
            send_byte({fcs[3:0], fcs[7:4]});
            @(negedge rxc);
            rxdv = 1'b0;
            rxd = 4'h0;
        end
    endtask

    reg [7:0] capture [0:NFRAME*2048-1];
    integer capture_count;
    reg nibble_phase;
    reg [3:0] low_nibble;

    always @(posedge txc) begin
        if (txen) begin
            if (!nibble_phase) begin
                low_nibble <= txd;
                nibble_phase <= 1'b1;
            end else begin
                capture[capture_count] <= {txd, low_nibble};
                capture_count <= capture_count + 1;
                nibble_phase <= 1'b0;
            end
        end else begin
            nibble_phase <= 1'b0;
        end
    end

    integer frame;
    integer byte_index;
    integer frame_errors;
    integer total_errors;
    integer frame_capture_base;
    integer frame_capture_count;
    integer watchdog;

    initial begin
        $readmemh(`REQUEST_FILE, request_mem);
        $readmemh(`EXPECTED_FILE, expected_mem);

        rst = 1'b0;
        rxdv = 1'b0;
        rxd = 4'h0;
        tbcrc_en = 1'b0;
        tbcrc_rst = 1'b1;
        capture_count = 0;
        nibble_phase = 1'b0;
        total_errors = 0;

        repeat (10) @(negedge rxc);
        rst = 1'b1;
        repeat (10) @(negedge rxc);

        for (frame = 0; frame < NFRAME; frame = frame + 1) begin
            frame_capture_base = capture_count;
            send_frame(frame);

            watchdog = 0;
            while ((txen !== 1'b1) && watchdog < 200000) begin
                @(posedge txc);
                watchdog = watchdog + 1;
            end
            if (txen !== 1'b1) begin
                $display("[TIMEOUT] frame=%0d waiting for TX, est=%0d wr_ptr=%0d tok=%0d", frame, uut.est, uut.wr_ptr, uut.tok);
                $display("RESULT: FAILURES DETECTED");
                $finish;
            end

            watchdog = 0;
            while ((txen !== 1'b0) && watchdog < 400000) begin
                @(posedge txc);
                watchdog = watchdog + 1;
            end
            repeat (4) @(posedge txc);
            frame_capture_count = capture_count - frame_capture_base;

            frame_errors = 0;
            if (frame_capture_count != HEADER_BYTES + REPLY_BYTES + 4) begin
                $display("[LENGTH] frame=%0d captured=%0d expected=%0d", frame, frame_capture_count, HEADER_BYTES + REPLY_BYTES + 4);
                frame_errors = frame_errors + 1;
            end
            if (frame_capture_count >= HEADER_BYTES + REPLY_BYTES) begin
                for (byte_index = 0; byte_index < REPLY_BYTES; byte_index = byte_index + 1) begin
                    if (capture[frame_capture_base + HEADER_BYTES + byte_index] !== expected_mem[frame*REPLY_BYTES + byte_index]) begin
                        frame_errors = frame_errors + 1;
                        if (frame_errors <= 8)
                            $display("[FAIL] frame=%0d reply_byte=%0d got=%02x exp=%02x est=%0d wr_ptr=%0d tok=%0d",
                                     frame, byte_index, capture[frame_capture_base + HEADER_BYTES + byte_index],
                                     expected_mem[frame*REPLY_BYTES + byte_index], uut.est, uut.wr_ptr, uut.tok);
                    end
                end
            end
            total_errors = total_errors + frame_errors;
            $display("frame=%0d captured=%0d errors=%0d", frame, frame_capture_count, frame_errors);

            watchdog = 0;
            while (uut.est != 0 && watchdog < 10000) begin
                @(posedge rxc);
                watchdog = watchdog + 1;
            end
            repeat (12) @(negedge rxc);
        end

        $display("================================================");
        $display("KB=%0d C=%0d multi-frame regression: frames=%0d tokens/frame=%0d errors=%0d", KB, C, NFRAME, T, total_errors);
        if (total_errors == 0)
            $display("RESULT: ALL PASS");
        else
            $display("RESULT: FAILURES DETECTED");
        $display("================================================");
        $finish;
    end

    initial begin
        #2_000_000_000;
        $display("[GLOBAL TIMEOUT] est=%0d frame=%0d capture=%0d", uut.est, frame, capture_count);
        $display("RESULT: FAILURES DETECTED");
        $finish;
    end
endmodule
