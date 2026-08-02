`timescale 1ns/1ps

`ifndef REQUEST_FILE
`define REQUEST_FILE "request_frames.hex"
`endif
`ifndef EXPECTED_FILE
`define EXPECTED_FILE "expected_frames.hex"
`endif

module tb_k_eth_abnormal;
    parameter T = 64;
    parameter KB = 2;
    parameter C = 4;
    localparam HEADER_BYTES = 50;
    localparam REPLY_BYTES = 2*T;
    localparam FRAME_BYTES = HEADER_BYTES + REPLY_BYTES + 4;

    reg rst, gclk, rxc, txc, rxdv;
    reg [3:0] rxd;
    wire [3:0] txd;
    wire txen, e_reset;
    wire [3:0] led;
    wire seg7_sclk, seg7_dio, seg7_rclk;

    rosa_k_eth_top #(.T(T), .KB(KB), .C(C), .HAS_SEG(0)) uut (
        .rst(rst), .FPGA_GCLK1(gclk), .E_RESET(e_reset),
        .E_RXC(rxc), .E_RXDV(rxdv), .E_RXD(rxd), .E_RXER(1'b0),
        .E_TXC(txc), .E_TXEN(txen), .E_TXD(txd), .led(led),
        .SEG7_SCLK(seg7_sclk), .SEG7_DIO(seg7_dio), .SEG7_RCLK(seg7_rclk)
    );

    initial gclk = 0; always #10 gclk = ~gclk;
    initial rxc = 0; always #20 rxc = ~rxc;
    initial txc = 0; initial #7 forever #20 txc = ~txc;

    reg [7:0] request_mem [0:4*T-1];
    reg [7:0] expected_mem [0:8*T-1];
    reg tbcrc_en, tbcrc_rst;
    wire [31:0] tbc, tbcn;
    crc u_tbcrc (.Clk(rxc), .Reset(tbcrc_rst), .Enable(tbcrc_en),
                 .Data(rxd), .Crc(tbc), .CrcNext(tbcn));
    defparam u_tbcrc.Tp = 1;

    task send_byte;
        input [7:0] value;
        begin
            @(negedge rxc); rxdv = 1; rxd = value[3:0];
            @(negedge rxc); rxd = value[7:4];
        end
    endtask

    integer send_index;
    reg [15:0] udp_len, ip_len;
    reg [31:0] fcs;
    task send_frame;
        input integer frame_index;
        input integer payload_bytes;
        input integer declared_bytes;
        input integer corrupt_fcs;
        begin
            tbcrc_rst = 1; tbcrc_en = 0;
            for (send_index = 0; send_index < 7; send_index = send_index + 1)
                send_byte(8'h55);
            send_byte(8'hd5);
            @(posedge rxc); #1; tbcrc_rst = 0; tbcrc_en = 1;
            send_byte(8'h00); send_byte(8'h0a); send_byte(8'h35);
            send_byte(8'h01); send_byte(8'hfe); send_byte(8'hc0);
            send_byte(8'hd0); send_byte(8'h50); send_byte(8'h99);
            send_byte(8'h7c); send_byte(8'hea); send_byte(8'h87);
            send_byte(8'h08); send_byte(8'h00);
            ip_len = 16'd28 + declared_bytes;
            send_byte(8'h45); send_byte(8'h00);
            send_byte(ip_len[15:8]); send_byte(ip_len[7:0]);
            send_byte(8'h00); send_byte(frame_index[7:0]);
            send_byte(8'h40); send_byte(8'h00); send_byte(8'h80); send_byte(8'h11);
            send_byte(8'h00); send_byte(8'h00);
            send_byte(8'hc0); send_byte(8'ha8); send_byte(8'h00); send_byte(8'h03);
            send_byte(8'hc0); send_byte(8'ha8); send_byte(8'h00); send_byte(8'h02);
            udp_len = 16'd8 + declared_bytes;
            send_byte(8'h80); send_byte(8'h00); send_byte(8'h80); send_byte(8'h00);
            send_byte(udp_len[15:8]); send_byte(udp_len[7:0]);
            send_byte(8'h00); send_byte(8'h00);
            for (send_index = 0; send_index < payload_bytes; send_index = send_index + 1)
                send_byte(request_mem[frame_index*T + send_index]);
            @(posedge rxc); #1; tbcrc_en = 0;
            fcs = {~tbc[28],~tbc[29],~tbc[30],~tbc[31],
                   ~tbc[24],~tbc[25],~tbc[26],~tbc[27],
                   ~tbc[20],~tbc[21],~tbc[22],~tbc[23],
                   ~tbc[16],~tbc[17],~tbc[18],~tbc[19],
                   ~tbc[12],~tbc[13],~tbc[14],~tbc[15],
                   ~tbc[8],~tbc[9],~tbc[10],~tbc[11],
                   ~tbc[4],~tbc[5],~tbc[6],~tbc[7],
                   ~tbc[0],~tbc[1],~tbc[2],~tbc[3]};
            if (corrupt_fcs) fcs = fcs ^ 32'h00000001;
            send_byte({fcs[27:24],fcs[31:28]});
            send_byte({fcs[19:16],fcs[23:20]});
            send_byte({fcs[11:8],fcs[15:12]});
            send_byte({fcs[3:0],fcs[7:4]});
            @(negedge rxc); rxdv = 0; rxd = 0;
        end
    endtask

    reg [7:0] capture [0:4095];
    integer capture_count;
    reg nibble_phase;
    reg [3:0] low_nibble;
    always @(posedge txc) begin
        if (txen) begin
            if (!nibble_phase) begin low_nibble <= txd; nibble_phase <= 1; end
            else begin capture[capture_count] <= {txd,low_nibble}; capture_count <= capture_count+1; nibble_phase <= 0; end
        end else nibble_phase <= 0;
    end

    integer errors, watchdog, base, byte_index;
    task expect_no_reply;
        input integer cycles;
        integer before_count;
        begin
            before_count = capture_count;
            repeat (cycles) @(posedge txc);
            if (capture_count != before_count || txen === 1'b1) begin
                $display("[FAIL] unexpected reply"); errors = errors + 1;
            end
        end
    endtask

    task expect_reply;
        input integer frame_index;
        begin
            base = capture_count;
            watchdog = 0;
            while ((txen !== 1'b1) && watchdog < 500000) begin @(posedge txc); watchdog=watchdog+1; end
            while ((txen === 1'b1) && watchdog < 510000) begin @(posedge txc); watchdog=watchdog+1; end
            repeat (4) @(posedge txc);
            if (watchdog >= 510000) begin
                $display("[FAIL] reply timeout frame=%0d", frame_index); errors=errors+1;
            end else if (capture_count-base != FRAME_BYTES) begin
                $display("[FAIL] reply length=%0d expected=%0d", capture_count-base, FRAME_BYTES); errors=errors+1;
            end else begin
                for (byte_index=0; byte_index<REPLY_BYTES; byte_index=byte_index+1)
                    if (capture[base+HEADER_BYTES+byte_index] !== expected_mem[frame_index*REPLY_BYTES+byte_index]) begin
                        if (errors < 8) $display("[FAIL] frame=%0d byte=%0d got=%02x exp=%02x", frame_index,byte_index,capture[base+HEADER_BYTES+byte_index],expected_mem[frame_index*REPLY_BYTES+byte_index]);
                        errors=errors+1;
                    end
            end
            watchdog=0;
            while (uut.est != 0 && watchdog < 10000) begin @(posedge rxc); watchdog=watchdog+1; end
            repeat (12) @(negedge rxc);
        end
    endtask

    initial begin
        $readmemh(`REQUEST_FILE, request_mem);
        $readmemh(`EXPECTED_FILE, expected_mem);
        rst=0; rxdv=0; rxd=0; tbcrc_en=0; tbcrc_rst=1;
        capture_count=0; nibble_phase=0; errors=0;
        repeat(10) @(negedge rxc); rst=1; repeat(10) @(negedge rxc);

        $display("case1 bad CRC drop");
        send_frame(0,T,T,1); expect_no_reply(2000);
        $display("case2 recovery after bad CRC");
        send_frame(1,T,T,0); expect_reply(1);
        $display("case3 short declared frame drop");
        send_frame(2,T-4,T-4,0); expect_no_reply(2000);
        $display("case4 recovery after short frame");
        send_frame(2,T,T,0); expect_reply(2);
        $display("case5 duplicate valid frame");
        send_frame(3,T,T,0); expect_reply(3);
        send_frame(3,T,T,0); expect_reply(3);
        $display("case6 reset during processing and recovery");
        send_frame(0,T,T,0);
        wait(uut.est==3); repeat(20) @(negedge rxc); rst=0; repeat(5) @(negedge rxc); rst=1;
        repeat(20) @(negedge rxc); capture_count=0; nibble_phase=0;
        send_frame(1,T,T,0); expect_reply(1);

        $display("KB=%0d C=%0d abnormal regression errors=%0d",KB,C,errors);
        if (errors==0) $display("RESULT: ALL PASS"); else $display("RESULT: FAILURES DETECTED");
        $finish;
    end

    initial begin
        #6_000_000_000;
        $display("[GLOBAL TIMEOUT]");
        $display("RESULT: FAILURES DETECTED");
        $finish;
    end
endmodule
