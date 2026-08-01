`timescale 1ns/1ps

module tb_qkv_eth_multiframe;
    parameter T = 256;
    parameter NFRAME = 16;
    parameter TX_PHASE_NS = 7;
    parameter KB = 2;
    parameter C = 2;
    localparam REQUEST_BYTES = NFRAME * 3 * T;
    localparam EXPECTED_BYTES = NFRAME * T;
    localparam HEADER_BYTES = 50;
    localparam FRAME_BYTES = HEADER_BYTES + T + 4;

    reg rst, gclk, rxc, txc, rxdv;
    reg [3:0] rxd;
    wire [3:0] txd;
    wire txen, e_reset;
    wire [3:0] led;
    wire [7:0] seg;
    wire [5:0] seg_sel;

    rosa_qkv_eth_top #(.T(T), .C(C), .KB(KB)) uut (
        .rst(rst), .FPGA_GCLK1(gclk), .E_RESET(e_reset),
        .E_RXC(rxc), .E_RXDV(rxdv), .E_RXD(rxd), .E_RXER(1'b0),
        .E_TXC(txc), .E_TXEN(txen), .E_TXD(txd),
        .led(led), .seg(seg), .seg_sel(seg_sel)
    );

    initial gclk = 0;
    always #10 gclk = ~gclk;
    initial rxc = 0;
    always #20 rxc = ~rxc;
    initial txc = 0;
    initial #(TX_PHASE_NS) forever #20 txc = ~txc;

    reg [7:0] request_mem [0:REQUEST_BYTES-1];
    reg [7:0] expected_mem [0:EXPECTED_BYTES-1];

    reg tbcrc_en, tbcrc_rst;
    wire [31:0] tbc, tbcn;
    crc u_tbcrc (
        .Clk(rxc), .Reset(tbcrc_rst), .Enable(tbcrc_en),
        .Data(rxd), .Crc(tbc), .CrcNext(tbcn)
    );
    defparam u_tbcrc.Tp = 1;

    task send_byte;
        input [7:0] value;
        begin
            @(negedge rxc); rxdv = 1'b1; rxd = value[3:0];
            @(negedge rxc); rxd = value[7:4];
        end
    endtask

    integer send_index;
    reg [15:0] udp_len, ip_len;
    reg [31:0] fcs;

    task send_frame;
        input integer frame_index;
        begin
            tbcrc_rst = 1; tbcrc_en = 0;
            for (send_index = 0; send_index < 7; send_index = send_index + 1)
                send_byte(8'h55);
            send_byte(8'hd5);
            @(posedge rxc); #1; tbcrc_rst = 0; tbcrc_en = 1;

            send_byte(8'h00); send_byte(8'h0a); send_byte(8'h35);
            send_byte(8'h01); send_byte(8'hfe); send_byte(8'hc0);
            // Locally administered source MAC: 02:00:00:00:00:01
            send_byte(8'h02); send_byte(8'h00); send_byte(8'h00);
            send_byte(8'h00); send_byte(8'h00); send_byte(8'h01);
            send_byte(8'h08); send_byte(8'h00);

            ip_len = 16'd28 + 3*T;
            send_byte(8'h45); send_byte(8'h00);
            send_byte(ip_len[15:8]); send_byte(ip_len[7:0]);
            send_byte(8'h00); send_byte(frame_index[7:0]);
            send_byte(8'h40); send_byte(8'h00);
            send_byte(8'h80); send_byte(8'h11); send_byte(8'h00); send_byte(8'h00);
            send_byte(8'hc0); send_byte(8'ha8); send_byte(8'h00); send_byte(8'h03);
            send_byte(8'hc0); send_byte(8'ha8); send_byte(8'h00); send_byte(8'h02);

            udp_len = 16'd8 + 3*T;
            send_byte(8'h80); send_byte(8'h00);
            send_byte(8'h80); send_byte(8'h00);
            send_byte(udp_len[15:8]); send_byte(udp_len[7:0]);
            send_byte(8'h00); send_byte(8'h00);

            for (send_index = 0; send_index < 3*T; send_index = send_index + 1)
                send_byte(request_mem[frame_index*3*T + send_index]);

            @(posedge rxc); #1; tbcrc_en = 0;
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
            @(negedge rxc); rxdv = 0; rxd = 0;
        end
    endtask

    reg [7:0] capture [0:NFRAME*1024-1];
    integer capture_count;
    reg nibble_phase;
    reg [3:0] low_nibble;

    always @(posedge txc) begin
        if (txen) begin
            if (!nibble_phase) begin
                low_nibble <= txd;
                nibble_phase <= 1;
            end else begin
                capture[capture_count] <= {txd, low_nibble};
                capture_count <= capture_count + 1;
                nibble_phase <= 0;
            end
        end else nibble_phase <= 0;
    end

    integer frame, byte_index, frame_base, frame_count;
    integer frame_errors, total_errors, watchdog;
    reg [7:0] got_code, exp_code;

    initial begin
        $readmemh("qkv_request_frames.hex", request_mem);
        $readmemh("qkv_expected_frames.hex", expected_mem);
        rst = 0; rxdv = 0; rxd = 0;
        tbcrc_en = 0; tbcrc_rst = 1;
        capture_count = 0; nibble_phase = 0; total_errors = 0;
        repeat (10) @(negedge rxc); rst = 1; repeat (10) @(negedge rxc);

        for (frame = 0; frame < NFRAME; frame = frame + 1) begin
            frame_base = capture_count;
            send_frame(frame);
            watchdog = 0;
            while ((txen !== 1'b1) && watchdog < 500000) begin
                @(posedge txc); watchdog = watchdog + 1;
            end
            if (txen !== 1'b1) begin
                $display("[TIMEOUT] frame=%0d est=%0d", frame, uut.est);
                $finish;
            end
            watchdog = 0;
            while ((txen !== 1'b0) && watchdog < 500000) begin
                @(posedge txc); watchdog = watchdog + 1;
            end
            repeat (4) @(posedge txc);
            frame_count = capture_count - frame_base;
            frame_errors = 0;
            if (frame_count != FRAME_BYTES) begin
                $display("[LENGTH] frame=%0d got=%0d exp=%0d", frame, frame_count, FRAME_BYTES);
                frame_errors = frame_errors + 1;
            end
            if (frame_count >= 20) begin
                // Reply destination MAC must equal request source MAC.
                if ({capture[frame_base+8],  capture[frame_base+9],
                     capture[frame_base+10], capture[frame_base+11],
                     capture[frame_base+12], capture[frame_base+13]} !==
                    48'h020000000001) begin
                    $display("[MAC] frame=%0d learned destination mismatch", frame);
                    frame_errors = frame_errors + 1;
                end
            end
            if (frame_count >= HEADER_BYTES + T) begin
                for (byte_index = 0; byte_index < T; byte_index = byte_index + 1) begin
                    got_code = capture[frame_base + HEADER_BYTES + byte_index];
                    exp_code = expected_mem[frame*T + byte_index];
                    if (got_code !== exp_code) begin
                        frame_errors = frame_errors + 1;
                        if (frame_errors <= 8)
                            $display("[FAIL] frame=%0d token=%0d got=%02x exp=%02x", frame, byte_index, got_code, exp_code);
                    end
                end
            end
            total_errors = total_errors + frame_errors;
            $display("frame=%0d captured=%0d errors=%0d", frame, frame_count, frame_errors);
            watchdog = 0;
            while (uut.est != 0 && watchdog < 10000) begin
                @(posedge rxc); watchdog = watchdog + 1;
            end
            repeat (12) @(negedge rxc);
        end
        $display("================================================");
        $display("QKV multi-frame: frames=%0d tokens=%0d phase=%0d errors=%0d", NFRAME, T, TX_PHASE_NS, total_errors);
        if (total_errors == 0) $display("RESULT: ALL PASS");
        else $display("RESULT: FAILURES DETECTED");
        $display("================================================");
        $finish;
    end

    initial begin
        #4_000_000_000;
        $display("[GLOBAL TIMEOUT] frame=%0d est=%0d", frame, uut.est);
        $finish;
    end
endmodule
