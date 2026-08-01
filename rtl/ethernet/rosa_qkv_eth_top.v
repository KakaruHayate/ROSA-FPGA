//============================================================================
// rosa_qkv_eth_top.v - QKV ROSA over UDP for AC620 (EP4CE10F17C8)
//============================================================================
// Frame protocol (UDP port 0x8000, FPGA=192.168.0.2, PC=192.168.0.3):
//   PC -> FPGA: 3*T bytes. Token k occupies bytes [3k, 3k+1, 3k+2]:
//                 q/k/v symbols packed channel-major in byte[C*KB-1:0]
//   FPGA -> PC: T bytes. Each channel uses KB+1 bits:
//                 {nomatch, y_sym[KB-1:0]} at channel*(KB+1).
//   Supported EP4CE10 configurations satisfy C*(KB+1) <= 8.
//
// Because request (3T) and reply (T) lengths differ, ipsend's length inputs
// are driven with constants instead of echoing the RX header.
//
// Clocking: everything except ipsend runs on E_RXC (25 MHz from PHY).
//   ipsend runs on E_TXC (25 MHz). CDC via level handshakes + 2FF sync.
//
// LEDs (active low on AC620):
//   led[0] heartbeat blink  (bitstream alive)
//   led[1] frame received   (stretched flash)
//   led[2] frame processed  (toggles per frame)
//   led[3] rosa error flag  (latched, should stay off)
//============================================================================

module rosa_qkv_eth_top #(
    parameter T = 256,
    parameter C = 2,
    parameter KB = 2,
    parameter HAS_SEG = 0      // set 1 once the 7-seg pins are assigned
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
    output [7:0] seg,          // 7-seg segments (tie off if HAS_SEG=0)
    output [5:0] seg_sel       // 7-seg digit select
);

    localparam RXBYTE  = 3 * T;         // request payload bytes
    localparam RXWORD  = RXBYTE / 4;    // 32-bit words in (192 for T=256)
    localparam NWORD   = T / 4;         // 32-bit words out (64 for T=256)

    //========================================================================
    // Ethernet RX (E_RXC domain)
    //========================================================================
    wire [31:0] rx_data_o;
    wire [47:0] rx_pc_mac;
    wire        rx_data_valid;
    wire        rx_finish;
    wire        tx_finish;
    wire [15:0] mydata_num, total_len;

    // Reply is T bytes (request was 3T), so ipsend cannot echo the RX header.
    //   UDP length = 8 (UDP hdr) + T
    //   IP  length = 20 (IP hdr) + 8 + T
    wire [15:0] tx_data_num  = 16'd8  + T;
    wire [15:0] tx_total_len = 16'd28 + T;

    assign E_RESET = 1'b1;

    //========================================================================
    // Reset synchronisers.
    //
    // `rst` comes straight from a mechanical key: asynchronous, bouncy, and
    // (per TimeQuest) feeding ~2800 unconstrained paths. Releasing it
    // asynchronously lets different flops leave reset on different cycles.
    // The 1-bit design tolerated that; QKV has a 30-state FSM plus a query
    // cursor that persists across tokens, so a single skewed release corrupts
    // a whole frame. Assert asynchronously, de-assert synchronously — one
    // synchroniser per clock domain.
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
    // RX buffers (E_RXC domain).
    //
    // The request interleaves q,k,v byte-wise (3 bytes per token). Two things
    // matter for inferring M9K instead of logic:
    //   * ONE combinational read port per buffer  -> separate q/k/v arrays
    //   * ONE write port per buffer per cycle     -> serialise the 4 bytes of
    //     each incoming word over 4 cycles instead of unrolling them
    // Unrolling the word into 4 simultaneous writes cost 23k LE; this version
    // writes one byte per cycle.
    //
    // MII delivers a 32-bit word every 8 E_RXC cycles, so a 4-cycle drain is
    // comfortably ahead of the stream.
    //========================================================================
    localparam TBYTE = T;               // bytes per stream

    reg [7:0] q_buf [0:TBYTE-1];
    reg [7:0] k_buf [0:TBYTE-1];
    reg [7:0] v_buf [0:TBYTE-1];

    reg [8:0]  wr_ptr;      // token index being filled
    reg [1:0]  wr_phase;    // 0=q, 1=k, 2=v
    reg        dov_d1, dov_d2;

    // byte-serialiser state
    reg [31:0] dm_word;     // word being drained
    reg [31:0] wfifo [0:3];   // 4-deep word FIFO (absorbs strobe jitter)
    reg [1:0]  wf_wr, wf_rd;
    reg [2:0]  wf_cnt;
    // combinational push/pop so the count update is unambiguous when both
    // happen in the same cycle
    wire wf_push = (est == E_IDLE) && dov_d1 && !dov_d2;
    wire wf_pop  = (dm_left == 3'd0) && (wf_cnt != 3'd0);
    reg        rx_pend;     // rx_finish seen, waiting for the drain to end
    reg [2:0]  dm_left;     // bytes remaining in dm_word (0..4)
    wire [7:0] dm_byte = dm_word[31:24];

    //========================================================================
    // TX buffer: NWORD x 32 (write in E_RXC, read in E_TXC)
    //========================================================================
    // Keep request detection and read data entirely in E_TXC. Sampling the
    // short read_udp_fifo pulse in E_RXC can miss one request and repeat the
    // previous 32-bit word in the response.
    reg [31:0] tx_buf [0:NWORD-1];
    reg [6:0]  rd_cnt;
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
    reg [23:0] word_acc;        // 3 result bytes accumulate, 4th completes word
    reg        rosa_clr;
    reg        rosa_start;
    reg        rosa_done;       // -> ipsend "rx_finish" trigger
    reg        frame_toggle;
    reg        err_latch;

    wire [C*KB-1:0] q_syms, k_syms, v_syms;
    wire [C*KB-1:0] y_syms;
    wire [C-1:0]    y_nomatch;
    wire            y_valid_all, rosa_busy;
    wire [C-1:0]    err_flags;

    // one read port per stream -> all three buffers infer as M9K
    wire [7:0] byte_q = q_buf[tok];
    wire [7:0] byte_k = k_buf[tok];
    wire [7:0] byte_v = v_buf[tok];

    assign q_syms = byte_q[C*KB-1:0];
    assign k_syms = byte_k[C*KB-1:0];
    assign v_syms = byte_v[C*KB-1:0];

    reg [7:0] res_byte;
    integer pack_ch;
    always @(*) begin
        res_byte = 8'd0;
        for (pack_ch = 0; pack_ch < C; pack_ch = pack_ch + 1) begin
            res_byte[pack_ch*(KB+1) +: KB] = y_syms[pack_ch*KB +: KB];
            res_byte[pack_ch*(KB+1) + KB] = y_nomatch[pack_ch];
        end
    end

    rosa_qkv_array_k #(.T(T), .C(C), .KB(KB)) u_rosa (
        .clk(E_RXC),
        .rst_n(rst_rx & ~rosa_clr),
        .start(rosa_start),
        .q_syms(q_syms),
        .k_syms(k_syms),
        .v_syms(v_syms),
        .y_syms(y_syms),
        .y_nomatch(y_nomatch),
        .y_valid_all(y_valid_all),
        .busy(rosa_busy),
        .err_flags(err_flags)
    );

    // tx_finish is a single 40ns E_TXC pulse — stretch it so the E_RXC domain
    // (engine sync and iprecieve re-arm) can never miss it.
    reg [3:0] txf_str_sr;
    always @(posedge E_TXC or negedge rst_tx) begin
        if (!rst_tx) txf_str_sr <= 4'd0;
        else         txf_str_sr <= {txf_str_sr[2:0], tx_finish};
    end
    wire tx_fin_str = tx_finish | (|txf_str_sr);

    // Convert the E_RXC completion level into one E_TXC event. Directly
    // feeding rosa_done to ipsend can retrigger a reply if ipsend returns to
    // idle before the level is cleared through the reverse CDC path.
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

    // Re-arm iprecieve after a reply, after dropping a corrupt frame, or while
    // reset is asserted. The legacy receiver has no reset port and otherwise
    // remains in idle forever if reset aborts processing before tx_finish.
    reg drop_pulse;
    reg crc_clr;               // engine consumed the CRC verdict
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
            word_acc   <= 24'd0;
            rosa_clr   <= 1'b0;
            rosa_start <= 1'b0;
            rosa_done  <= 1'b0;
            wr_ptr     <= 9'd0;
            wr_phase   <= 2'd0;
            dm_word    <= 32'd0;
            dm_left    <= 3'd0;
            wf_wr      <= 2'd0;
            wf_rd      <= 2'd0;
            wf_cnt     <= 3'd0;
            rx_pend    <= 1'b0;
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

            // RX de-interleave. iprecieve hands us a 32-bit word every ~8
            // E_RXC cycles; we retire one byte per cycle (single write port
            // per buffer, so all three infer as M9K).
            //
            // A 4-deep word FIFO absorbs any jitter in the data_o_valid
            // strobe. An ad-hoc single-word staging register is NOT enough:
            // a second word arriving while the stage is occupied is dropped
            // silently, which shifts the whole q/k/v de-interleave for the
            // rest of the frame (observed as ~0.1% corrupt frames on HW).
            if (wf_push) begin
                wfifo[wf_wr] <= rx_data_o;
                wf_wr <= wf_wr + 1'b1;
            end

            if (wf_pop) begin
                dm_word <= wfifo[wf_rd];
                dm_left <= 3'd4;
                wf_rd   <= wf_rd + 1'b1;
            end

            case ({wf_push, wf_pop})
                2'b10: wf_cnt <= wf_cnt + 1'b1;
                2'b01: wf_cnt <= wf_cnt - 1'b1;
                default: ;                      // both or neither: unchanged
            endcase

            if (dm_left != 0) begin
                if (wr_ptr < TBYTE) begin
                    case (wr_phase)
                        2'd0: q_buf[wr_ptr] <= dm_byte;
                        2'd1: k_buf[wr_ptr] <= dm_byte;
                        default: v_buf[wr_ptr] <= dm_byte;
                    endcase
                end
                if (wr_phase == 2'd2) begin
                    wr_phase <= 2'd0;
                    wr_ptr   <= wr_ptr + 1'b1;
                end else
                    wr_phase <= wr_phase + 1'b1;
                dm_word <= {dm_word[23:0], 8'h00};
                dm_left <= dm_left - 1'b1;
            end

            if (|err_flags) err_latch <= 1'b1;

            case (est)
                E_IDLE: begin
                    rosa_done  <= 1'b0;
                    drop_pulse <= 1'b0;
                    crc_clr    <= 1'b0;
                    // iprecieve raises rx_finish in the same cycle it emits the
                    // final word, so the byte serialiser may still be draining.
                    // Latch the event and only act once dm_left/stage are empty,
                    // otherwise the tail of the frame is thrown away.
                    if (rxf_rise) rx_pend <= 1'b1;
                    if ((rxf_rise || rx_pend) && dm_left == 0 && wf_cnt == 0) begin
                        rx_pend <= 1'b0;
                        crc_clr <= 1'b1;   // consume verdict either way
                        // Reset the write cursor on EVERY frame boundary, good
                        // or bad. The 3-byte stride means a frame can end with
                        // the phase mid-token; carrying that into the next
                        // frame would shift the whole q/k/v de-interleave.
                        wr_ptr   <= 9'd0;
                        wr_phase <= 2'd0;
                        if (crc_ok && crc_fresh &&
                            mydata_num == (16'd8 + 3*T) &&
                            total_len == (16'd28 + 3*T)) begin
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
                        if (tok[1:0] == 2'd3)
                            tx_buf[tok[7:2]] <= {word_acc, res_byte};
                        else
                            word_acc <= {word_acc[15:0], res_byte};

                        if (tok == T-1) begin
                            wr_ptr <= 9'd0;
                            wr_phase <= 2'd0;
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
            rd_cnt <= 7'd0;
        end else begin
            ruf_d1 <= read_udp_fifo;
            ruf_d2 <= ruf_d1;
            if (rosa_done_tx_pulse)
                rd_cnt <= 7'd0;
            else if (ruf_d1 && !ruf_d2 && !fifo_empty) begin
                fifo_r_data <= tx_buf[rd_cnt[5:0]];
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
        .rx_finish(rosa_done_tx_pulse), // one TX-domain event per completed frame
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
    // Status display (LEDs + 7-segment). Observation only: reads registered
    // status bits, drives no data-path signal, so Fmax is unaffected.
    //========================================================================
    reg  frame_done_p, frame_drop_p;
    always @(posedge E_RXC or negedge rst_rx) begin
        if (!rst_rx) begin
            frame_done_p <= 1'b0;
            frame_drop_p <= 1'b0;
        end else begin
            frame_done_p <= (est == E_DONE) && txf_d2;
            frame_drop_p <= (est == E_IDLE) && rxf_rise && !(crc_ok && crc_fresh);
        end
    end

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
        .seg        (seg),
        .seg_sel    (seg_sel)
    );

endmodule
