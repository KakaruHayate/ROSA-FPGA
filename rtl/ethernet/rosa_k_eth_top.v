//============================================================================
// rosa_k_eth_top.v - K-ary ROSA over UDP for AC620 (EP4CE10F17C8)
//============================================================================
// Frame protocol (UDP port 0x8000, FPGA=192.168.0.2, PC=192.168.0.3):
//   PC -> FPGA: T bytes, byte k = C symbols of KB bits each (LSB = channel 0)
//   FPGA -> PC: 2*T bytes, little-endian 16-bit word per token holding
//               C fields of (KB+1) bits: {nomatch, y_sym}, channel 0 low.
//               KB=2 has five outcomes per channel (no-match plus 0..3), so
//               a 2-bit field cannot encode it; hence 2 bytes per token.
//   Request and reply lengths differ, so ipsend gets constant length inputs.
//
// Clocking: everything except ipsend runs on E_RXC (25 MHz from PHY).
//   ipsend runs on E_TXC (25 MHz). CDC handled like the verified reference
//   (level handshakes + double-register edge detect).
//
// LEDs (active low on AC620):
//   led[0] heartbeat blink  (bitstream alive)
//   led[1] frame received   (stretched flash)
//   led[2] frame processed  (toggles per frame)
//   led[3] rosa error flag  (latched, should stay off)
//============================================================================

module rosa_k_eth_top #(
    parameter T  = 256,
    parameter KB = 2,
    parameter C  = 4,
    parameter HAS_SEG = 1      // 1 = enable 7-segment display via 74HC595
)(
    input        rst,          // KEY, active low
    input        FPGA_GCLK1,   // 50 MHz (unused, kept for pinout)
    output       E_RESET,
    // MII
    input        E_RXC,
    input        E_RXDV,
    input  [3:0] E_RXD,
    input        E_RXER,
    input        E_TXC,
    output       E_TXEN,
    output [3:0] E_TXD,
    // status
    output [3:0] led,
    output       SEG7_SCLK,    // 74HC595 shift clock
    output       SEG7_DIO,     // 74HC595 serial data
    output       SEG7_RCLK     // 74HC595 latch clock
);

    localparam RXWORD = T / 4;      // request words in  (1 byte/token)
    localparam NWORD  = T / 2;      // reply words out   (2 bytes/token)

    //========================================================================
    // Ethernet RX (E_RXC domain)
    //========================================================================
    wire [31:0] rx_data_o;
    wire [47:0] rx_pc_mac;
    wire        rx_data_valid;
    wire        rx_finish;
    wire        tx_finish;
    wire [15:0] mydata_num, total_len;

    // Reply is 2 bytes/token (request is 1), so ipsend cannot echo the RX
    // header lengths.  UDP length = 8 + 2T ; IP length = 20 + 8 + 2T
    wire [15:0] tx_data_num  = 16'd8  + 2*T;
    wire [15:0] tx_total_len = 16'd28 + 2*T;

    assign E_RESET = 1'b1;

    //========================================================================
    // Reset synchronisers (assert async, de-assert sync, one per domain).
    // Without these an async release skews across flops; on the QKV build
    // that produced ~0.1%% corrupt frames that no amount of RX-path fixing
    // could remove. Same treatment here.
    //========================================================================
    reg [2:0] rst_sync_rx, rst_sync_tx;
    always @(posedge E_RXC or negedge rst) begin
        if (!rst) rst_sync_rx <= 3'b000;
        else      rst_sync_rx <= {rst_sync_rx[1:0], 1'b1};
    end
    always @(posedge E_TXC or negedge rst) begin
        if (!rst) rst_sync_tx <= 3'b000;
        else      rst_sync_tx <= {rst_sync_tx[1:0], 1'b1};
    end
    wire rst_rx = rst_sync_rx[2];
    wire rst_tx = rst_sync_tx[2];

    // Register MII RX inputs at the pins (IOB FFs) — the raw pin-to-logic
    // path was marginal and caused ~1.6% frame corruption in soak testing.
    reg [3:0] rxd_r;
    reg       rxdv_r, rxer_r;
    always @(posedge E_RXC) begin
        rxd_r  <= E_RXD;
        rxdv_r <= E_RXDV;
        rxer_r <= E_RXER;
    end

    iprecieve u_rx (
        .clk(E_RXC),
        .datain(rxd_r),
        .rxdv(rxdv_r),
        .rxer(rxer_r),
        .state(),
        .board_mac(), .pc_mac(rx_pc_mac),
        .IP_Prtcl(),
        .IP_layer(),
        .pc_IP(), .board_IP(),
        .UDP_layer(),
        .mydata_num(mydata_num),
        .total_len(total_len),
        .data_o(rx_data_o),
        .valid_ip_P(),
        .tx_finish(rx_rearm),          // ipsend done OR bad-frame drop
        .rx_finish(rx_finish),
        .data_o_valid(rx_data_valid)
    );

    //========================================================================
    // RX CRC32 check (E_RXC domain)
    // Mirrors ipsend's TX mapping: FCS nibble n emitted as
    //   {~crc[28-4j], ~crc[29-4j], ~crc[30-4j], ~crc[31-4j]}  bit-reversed.
    // We run crc.v over the frame nibbles EXCLUDING the trailing 4-byte FCS
    // (8-nibble delay line) and compare against the received FCS.
    //========================================================================
    reg        crc_run;        // after SFD until rxdv falls
    reg [2:0]  pre_cnt;        // count preamble 0x5 nibbles
    reg [31:0] dly;            // 8-nibble delay line, oldest at [31:28]
    reg [3:0]  dly_cnt;
    wire [31:0] rxc_crc, rxc_next;
    reg [31:0] fcs_sr;         // last 8 received nibbles, newest at [3:0]
    reg        crc_ok;
    reg        crc_fresh;      // verdict belongs to the frame just ended
    reg        rxdv_d;

    // combinational enable: active once 8 nibbles are buffered, so the CRC
    // consumes nibble k exactly at stream cycle k+8 — the last data nibble
    // is consumed on the final frame cycle (FCS excluded by the delay).
    wire rxcrc_en = crc_run && rxdv_r && (dly_cnt == 4'd8);

    crc u_rxcrc (
        .Clk(E_RXC),
        .Reset(~crc_run),
        .Enable(rxcrc_en),
        .Data(dly[31:28]),
        .Crc(rxc_crc),
        .CrcNext(rxc_next)
    );
    defparam u_rxcrc.Tp = 1;

    // expected FCS from computed CRC (same inversion/bit-reversal as ipsend)
    wire [31:0] fcs_exp = {
        ~rxc_crc[28], ~rxc_crc[29], ~rxc_crc[30], ~rxc_crc[31],
        ~rxc_crc[24], ~rxc_crc[25], ~rxc_crc[26], ~rxc_crc[27],
        ~rxc_crc[20], ~rxc_crc[21], ~rxc_crc[22], ~rxc_crc[23],
        ~rxc_crc[16], ~rxc_crc[17], ~rxc_crc[18], ~rxc_crc[19],
        ~rxc_crc[12], ~rxc_crc[13], ~rxc_crc[14], ~rxc_crc[15],
        ~rxc_crc[8],  ~rxc_crc[9],  ~rxc_crc[10], ~rxc_crc[11],
        ~rxc_crc[4],  ~rxc_crc[5],  ~rxc_crc[6],  ~rxc_crc[7],
        ~rxc_crc[0],  ~rxc_crc[1],  ~rxc_crc[2],  ~rxc_crc[3] };

    always @(posedge E_RXC or negedge rst_rx) begin
        if (!rst_rx) begin
            crc_run  <= 1'b0;
            pre_cnt  <= 3'd0;
            dly      <= 32'd0;
            dly_cnt  <= 4'd0;
            fcs_sr   <= 32'd0;
            crc_ok   <= 1'b0;
            crc_fresh <= 1'b0;
            rxdv_d   <= 1'b0;
        end else begin
            rxdv_d <= rxdv_r;
            if (crc_clr) crc_fresh <= 1'b0;    // engine consumed the verdict
            if (rxdv_r) begin
                if (!crc_run) begin
                    // hunt SFD: nibbles ...5,5,5,d then data starts
                    if (rxd_r == 4'h5) begin
                        if (pre_cnt < 3'd7) pre_cnt <= pre_cnt + 1'b1;
                    end else if (rxd_r == 4'hd && pre_cnt >= 3'd4) begin
                        crc_run <= 1'b1;
                        dly_cnt <= 4'd0;
                    end else
                        pre_cnt <= 3'd0;
                end else begin
                    dly <= {dly[27:0], rxd_r};
                    fcs_sr <= {fcs_sr[27:0], rxd_r};
                    if (dly_cnt < 4'd8) dly_cnt <= dly_cnt + 1'b1;
                end
            end else begin
                pre_cnt <= 3'd0;
                if (rxdv_d && crc_run) begin
                    crc_ok <= (fcs_sr == fcs_exp);
                    crc_fresh <= 1'b1;      // verdict for the frame just ended
                    crc_run <= 1'b0;
                end
            end
        end
    end

    //========================================================================
    // RX buffer: RXWORD x 32 (E_RXC domain)
    //========================================================================
    reg [31:0] rx_buf [0:RXWORD-1];
    reg [6:0]  wr_ptr;
    reg        dov_d1, dov_d2;

    //========================================================================
    // TX buffer: NWORD x 32 (write in E_RXC, read in E_TXC)
    //========================================================================
    // The array is intentionally a dual-clock RAM. The TX request must be
    // consumed in E_TXC itself; sampling read_udp_fifo in E_RXC can miss a
    // pulse and repeat the previous 32-bit word in the outgoing payload.
    reg [31:0] tx_buf [0:NWORD-1];
    reg [8:0]  rd_cnt;      // counts 0..NWORD inclusive (NWORD=T/2)
    reg [31:0] fifo_r_data;
    // empty asserts one read AFTER the last word: ipsend checks empty at the
    // p==7 of word N-1 while word N is already prefetched — without the +1
    // the final word would be dropped (jump to CRC early).
    wire       fifo_empty = (rd_cnt > NWORD);

    //========================================================================
    // rosa engine (E_RXC domain)
    //========================================================================
    localparam E_IDLE = 3'd0;
    localparam E_CLR  = 3'd1;   // soft-reset rosa cores (new sequence)
    localparam E_TOK  = 3'd2;   // issue token
    localparam E_WAIT = 3'd3;   // wait all channels
    localparam E_DONE = 3'd4;   // handshake with ipsend

    reg [2:0]  est;
    reg [7:0]  tok;
    reg [2:0]  clr_cnt;
    reg [15:0] word_acc;        // first 16-bit result; second completes a word
    reg        rosa_clr;
    reg        rosa_start;
    reg        rosa_done;       // -> ipsend "rx_finish" trigger
    reg        frame_toggle;
    reg        err_latch;

    wire [C*KB-1:0]     x_syms;
    wire [C*(KB+1)-1:0] y_flat;
    wire                y_valid_all, rosa_busy;
    wire [C-1:0]        err_flags;

    // current input byte: token k lives in rx_buf[k>>2], byte (k&3)
    // first-received byte sits at [31:24]
    wire [31:0] cur_word = rx_buf[tok[7:2]];
    wire [7:0]  cur_byte = (tok[1:0]==2'd0) ? cur_word[31:24] :
                           (tok[1:0]==2'd1) ? cur_word[23:16] :
                           (tok[1:0]==2'd2) ? cur_word[15:8]  :
                                              cur_word[7:0];
    // C symbols of KB bits, channel 0 in the low bits
    assign x_syms = cur_byte[C*KB-1:0];

    // Reply packing: {nomatch, y_sym} is KB+1 bits per channel, so C=4/KB=2
    // needs 12 bits — more than one byte. A 2-bit-per-channel scheme cannot
    // work either: KB=2 has 5 distinct outcomes (no-match plus symbols 0..3).
    // So the reply uses 2 bytes per token, little-endian:
    //     bits [C*(KB+1)-1:0] = per-channel {nomatch, y_sym}, channel 0 low
    wire [15:0] res_word = {{(16 - C*(KB+1)){1'b0}}, y_flat};

    rosa_array_k #(.T(T), .KB(KB), .C(C)) u_rosa (
        .clk(E_RXC),
        .rst_n(rst_rx & ~rosa_clr),
        .start(rosa_start),
        .x_syms(x_syms),
        .y_flat(y_flat),
        .y_valid_all(y_valid_all),
        .busy(rosa_busy),
        .err_flags(err_flags)
    );

    // tx_finish is a single 40ns E_TXC pulse — stretch it so the E_RXC domain
    // (engine sync and iprecieve re-arm) can never miss it.
    reg [3:0] txf_str_sr;
    always @(posedge E_TXC or negedge rst_tx) begin
        if (!rst_tx) txf_str_sr <= 4'd0;
        else      txf_str_sr <= {txf_str_sr[2:0], tx_finish};
    end
    wire tx_fin_str = tx_finish | (|txf_str_sr);

    // Convert the RX-domain completion level into exactly one E_TXC pulse.
    // Feeding rosa_done directly into ipsend is unsafe: ipsend can return to
    // idle while the synchronized completion level is still high and start a
    // duplicate reply. The duplicate tail then overlaps the next transaction.
    reg rosa_done_t1, rosa_done_t2, rosa_done_t2d;
    always @(posedge E_TXC or negedge rst_tx) begin
        if (!rst_tx) begin
            rosa_done_t1  <= 1'b0;
            rosa_done_t2  <= 1'b0;
            rosa_done_t2d <= 1'b0;
        end else begin
            rosa_done_t1  <= rosa_done;
            rosa_done_t2  <= rosa_done_t1;
            rosa_done_t2d <= rosa_done_t2;
        end
    end
    wire rosa_done_tx_pulse = rosa_done_t2 & ~rosa_done_t2d;

    // re-arm iprecieve after a reply OR after dropping a corrupt frame
    reg drop_pulse;
    reg crc_clr;               // engine consumed the CRC verdict
    // Re-arm immediately while reset is asserted. iprecieve has no reset port;
    // without this, a reset during processing can leave it in idle forever.
    wire rx_rearm = tx_fin_str | drop_pulse | ~rst_rx;

    // stretched tx_finish sync into E_RXC
    reg txf_d1, txf_d2;
    always @(posedge E_RXC) begin
        txf_d1 <= tx_fin_str;
        txf_d2 <= txf_d1;
    end

    // rx_finish is generated in this domain already
    reg rxf_d1;
    wire rxf_rise = rx_finish & ~rxf_d1;

    always @(posedge E_RXC or negedge rst_rx) begin
        if (!rst_rx) begin
            est        <= E_IDLE;
            tok        <= 8'd0;
            clr_cnt    <= 3'd0;
            word_acc   <= 16'd0;
            rosa_clr   <= 1'b0;
            rosa_start <= 1'b0;
            rosa_done  <= 1'b0;
            wr_ptr     <= 7'd0;
            dov_d1     <= 1'b0;
            dov_d2     <= 1'b0;
            rxf_d1     <= 1'b0;
            drop_pulse <= 1'b0;
            crc_clr    <= 1'b0;
            frame_toggle <= 1'b0;
            err_latch  <= 1'b0;
        end else begin
            rosa_start <= 1'b0;
            rxf_d1     <= rx_finish;
            dov_d1     <= rx_data_valid;
            dov_d2     <= dov_d1;

            // RX buffer write (word strobe = rising edge of data_o_valid)
            if (est == E_IDLE && dov_d1 && !dov_d2 && wr_ptr < RXWORD) begin
                rx_buf[wr_ptr] <= rx_data_o;
                wr_ptr <= wr_ptr + 1'b1;
            end

            if (|err_flags) err_latch <= 1'b1;

            case (est)
                E_IDLE: begin
                    rosa_done  <= 1'b0;
                    drop_pulse <= 1'b0;
                    crc_clr    <= 1'b0;
                    if (rxf_rise) begin
                        crc_clr <= 1'b1;   // consume verdict either way
                        // Reset the write cursor on EVERY frame boundary, good
                        // or bad — leaving it advanced after a good frame lets
                        // the next frame start mid-buffer.
                        wr_ptr <= 7'd0;
                        if (crc_ok && crc_fresh &&
                            mydata_num == (16'd8 + T) &&
                            total_len == (16'd28 + T)) begin
                            rosa_clr <= 1'b1;
                            clr_cnt  <= 3'd0;
                            est      <= E_CLR;
                        end else begin
                            drop_pulse <= 1'b1;   // corrupt frame: discard + re-arm
                        end
                    end
                end

                E_CLR: begin
                    clr_cnt <= clr_cnt + 1'b1;
                    if (clr_cnt == 3'd4) begin
                        rosa_clr <= 1'b0;
                        tok      <= 8'd0;
                        est      <= E_TOK;
                    end
                end

                E_TOK: begin
                    if (!rosa_busy) begin
                        rosa_start <= 1'b1;
                        est        <= E_WAIT;
                    end
                end

                E_WAIT: begin
                    if (y_valid_all) begin
                        if (tok[0])
                            tx_buf[{1'b0, tok[7:1]}] <= {word_acc, res_word};
                        else
                            word_acc <= res_word;

                        if (tok == T-1) begin
                            wr_ptr <= 7'd0;
                            frame_toggle <= ~frame_toggle;
                            est    <= E_DONE;
                        end else begin
                            tok <= tok + 1'b1;
                            est <= E_TOK;
                        end
                    end
                end

                E_DONE: begin
                    rosa_done <= 1'b1;          // triggers ipsend
                    if (txf_d2) begin           // reply sent
                        rosa_done <= 1'b0;
                        est <= E_IDLE;
                    end
                end

                default: est <= E_IDLE;
            endcase
        end
    end

    //========================================================================
    // TX buffer read (E_TXC domain)
    //========================================================================
    wire read_udp_fifo;
    reg  ruf_d1, ruf_d2;

    always @(negedge E_TXC or negedge rst_tx) begin
        if (!rst_tx) begin
            ruf_d1 <= 1'b0;
            ruf_d2 <= 1'b0;
            fifo_r_data <= 32'd0;
            rd_cnt <= 9'd0;
        end else begin
            ruf_d1 <= read_udp_fifo;
            ruf_d2 <= ruf_d1;
            // The completion event is a one-shot pulse in this domain. Rewind
            // the RAM pointer when a new reply is launched, then service each
            // ipsend read request without crossing into E_RXC.
            if (rosa_done_tx_pulse)
                rd_cnt <= 9'd0;
            else if (ruf_d1 && !ruf_d2 && !fifo_empty) begin
                fifo_r_data <= tx_buf[rd_cnt[6:0]];
                rd_cnt <= rd_cnt + 1'b1;
            end
        end
    end

    //========================================================================
    // Ethernet TX (E_TXC domain)
    //========================================================================
    wire [31:0] crc_val;
    wire [31:0] crcnext;
    wire crc_reset, crc_enable;
    wire [3:0] tx_data_out;

    assign E_TXD = tx_data_out;

    ipsend u_tx (
        .clk(E_TXC),
        .fifo_empty(fifo_empty),
        .clr(1'b1),
        .crc(crc_val),
        .crcnext(crcnext[31:28]),
        .datain(fifo_r_data),
        .dest_mac(rx_pc_mac),
        .tx_finish(tx_finish),
        .rx_finish(rosa_done_tx_pulse), // one TX-domain pulse per completed frame
        .crcen(crc_enable),
        .read_udp_fifo(read_udp_fifo),
        .txen(E_TXEN),
        .txer(),
        .crcre(crc_reset),
        .crc_valid(),
        .dataout(tx_data_out),
        .mydata_num(tx_data_num),
        .total_len(tx_total_len),
        .stat()
    );

    crc u_crc (
        .Clk(E_TXC),
        .Reset(crc_reset),
        .Enable(crc_enable),
        .Data(tx_data_out),
        .Crc(crc_val),
        .CrcNext(crcnext)
    );
    defparam u_crc.Tp = 1;

    //========================================================================
    // Status display (LEDs + optional 7-segment). Observation only: reads
    // registered status bits, drives no data-path signal.
    //========================================================================
    reg frame_done_p, frame_drop_p;
    always @(posedge E_RXC or negedge rst_rx) begin
        if (!rst_rx) begin
            frame_done_p <= 1'b0;
            frame_drop_p <= 1'b0;
        end else begin
            frame_done_p <= (est == E_DONE) && txf_d2;
            frame_drop_p <= (est == E_IDLE) && rxf_rise && !(crc_ok && crc_fresh);
        end
    end

    //========================================================================
    // 7-segment display via 74HC595 (E_RXC domain)
    //========================================================================
    wire [7:0] seg_w;
    wire [5:0] seg_sel_w;

    rosa_status #(.CLK_HZ(25_000_000), .HAS_SEG(HAS_SEG)) u_status (
        .clk        (E_RXC),
        .rst_n      (rst_rx),
        .rx_active  (rxdv_r),
        .proc_active((est == E_CLR) || (est == E_TOK) || (est == E_WAIT)),
        .tx_active  (est == E_DONE),
        .frame_done (frame_done_p),
        .frame_drop (frame_drop_p),
        .err_latch  (err_latch),
        .led        (led),
        .seg        (seg_w),
        .seg_sel    (seg_sel_w)
    );

    generate
    if (HAS_SEG) begin : g_seg
        // 6-digit expand to 8-bit sel (high 2 blank)
        wire [7:0] sel8 = {2'b11, seg_sel_w};
        hc595_driver u_hc595 (
            .clk(E_RXC),
            .rst_n(rst_rx),
            .en(1'b1),
            .seg_data(seg_w),
            .sel_data(sel8),
            .SEG7_SCLK(SEG7_SCLK),
            .SEG7_DIO(SEG7_DIO),
            .SEG7_RCLK(SEG7_RCLK)
        );
    end else begin : g_noseg
        assign SEG7_SCLK = 1'b0;
        assign SEG7_DIO  = 1'b0;
        assign SEG7_RCLK = 1'b0;
    end
    endgenerate

endmodule
