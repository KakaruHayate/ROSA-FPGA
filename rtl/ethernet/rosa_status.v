//============================================================================
// rosa_status.v - status display driver (LEDs + optional 7-segment)
//============================================================================
// Purely observational: takes already-registered status signals and drives
// display outputs. Sits outside the data path, so it cannot affect Fmax of
// the ROSA cores or the MII interface.
//
// Status code (4 bits) shown on the LEDs / left 7-seg digit:
//   0x0  IDLE       waiting for a frame
//   0x1  RX         frame arriving
//   0x2  BUSY       ROSA cores processing
//   0x3  TX         reply being sent
//   0xE  DROP       last frame failed CRC (sticky ~0.7 s)
//   0xF  ERR        core error flag latched (sticky until reset)
//
// The 7-segment shows: [status][.][frame counter, 3 hex digits]
// AC620 has a 6-digit multiplexed display; we use 4 digits and blank the rest.
// Set HAS_SEG=0 to omit the 7-segment logic entirely.
//============================================================================

module rosa_status #(
    parameter CLK_HZ  = 25_000_000,
    parameter HAS_SEG = 1
)(
    input        clk,
    input        rst_n,
    // status inputs (all synchronous to clk)
    input        rx_active,     // frame arriving
    input        proc_active,   // ROSA cores running
    input        tx_active,     // reply in flight
    input        frame_done,    // 1-cycle pulse per completed frame
    input        frame_drop,    // 1-cycle pulse per dropped (bad CRC) frame
    input        err_latch,     // sticky core error
    // outputs
    output [3:0] led,           // active low
    output [7:0] seg,           // segment data, active low (a..g,dp)
    output [5:0] seg_sel        // digit select, active low
);

    //========================================================================
    // Status code
    //========================================================================
    localparam ST_IDLE = 4'h0;
    localparam ST_RX   = 4'h1;
    localparam ST_BUSY = 4'h2;
    localparam ST_TX   = 4'h3;
    localparam ST_DROP = 4'hE;
    localparam ST_ERR  = 4'hF;

    // sticky drop indicator (~0.7 s at 25 MHz)
    reg [23:0] drop_hold;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) drop_hold <= 24'd0;
        else if (frame_drop) drop_hold <= {24{1'b1}};
        else if (drop_hold != 0) drop_hold <= drop_hold - 1'b1;
    end

    wire [3:0] status =
        err_latch          ? ST_ERR  :
        (drop_hold != 0)   ? ST_DROP :
        tx_active          ? ST_TX   :
        proc_active        ? ST_BUSY :
        rx_active          ? ST_RX   :
                             ST_IDLE;

    //========================================================================
    // Frame counter (wraps at 4096, shown as 3 hex digits)
    //========================================================================
    reg [11:0] frame_cnt;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) frame_cnt <= 12'd0;
        else if (frame_done) frame_cnt <= frame_cnt + 1'b1;
    end

    //========================================================================
    // LEDs (active low): heartbeat + 3 status bits
    //========================================================================
    reg [24:0] hb;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) hb <= 25'd0;
        else        hb <= hb + 1'b1;
    end

    // led[0] heartbeat, led[3:1] = low 3 bits of status
    assign led = ~{status[2:0], hb[24]};

    //========================================================================
    // 7-segment: 4 digits = [status][cnt hi][cnt mid][cnt lo]
    //========================================================================
    generate
    if (HAS_SEG) begin : g_seg
        // ~1 kHz per-digit refresh
        localparam integer DIV = CLK_HZ / 6000;
        reg [15:0] div_cnt;
        reg [2:0]  dsel;
        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                div_cnt <= 16'd0;
                dsel    <= 3'd0;
            end else if (div_cnt >= DIV[15:0]) begin
                div_cnt <= 16'd0;
                dsel    <= (dsel == 3'd5) ? 3'd0 : dsel + 1'b1;
            end else
                div_cnt <= div_cnt + 1'b1;
        end

        reg [3:0] nib;
        reg       blank;
        always @(*) begin
            blank = 1'b0;
            case (dsel)
                3'd0: nib = status;
                3'd1: nib = frame_cnt[11:8];
                3'd2: nib = frame_cnt[7:4];
                3'd3: nib = frame_cnt[3:0];
                default: begin nib = 4'h0; blank = 1'b1; end
            endcase
        end

        // common-anode style: segment low = lit  {dp,g,f,e,d,c,b,a}
        reg [7:0] seg_r;
        always @(*) begin
            case (nib)
                4'h0: seg_r = 8'b1100_0000;
                4'h1: seg_r = 8'b1111_1001;
                4'h2: seg_r = 8'b1010_0100;
                4'h3: seg_r = 8'b1011_0000;
                4'h4: seg_r = 8'b1001_1001;
                4'h5: seg_r = 8'b1001_0010;
                4'h6: seg_r = 8'b1000_0010;
                4'h7: seg_r = 8'b1111_1000;
                4'h8: seg_r = 8'b1000_0000;
                4'h9: seg_r = 8'b1001_0000;
                4'hA: seg_r = 8'b1000_1000;
                4'hB: seg_r = 8'b1000_0011;
                4'hC: seg_r = 8'b1100_0110;
                4'hD: seg_r = 8'b1010_0001;
                4'hE: seg_r = 8'b1000_0110;
                default: seg_r = 8'b1000_1110;   // F
            endcase
        end

        // decimal point after the status digit
        assign seg = blank ? 8'hFF
                           : (dsel == 3'd0 ? {1'b0, seg_r[6:0]} : seg_r);
        assign seg_sel = blank ? 6'b111111 : ~(6'b000001 << dsel);
    end else begin : g_noseg
        assign seg     = 8'hFF;
        assign seg_sel = 6'b111111;
    end
    endgenerate

endmodule
