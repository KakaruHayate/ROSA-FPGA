//============================================================================
// rosa_core.v - Single-channel ROSA SAM core
//============================================================================
// Online Suffix Automaton for binary alphabet {0,1}.
// Reference: rosa() from RWKV-v8 (251014_rosa_1bit_layer.py)
//
// Memory: 4 dual-port arrays (9-bit address, up to 512 nodes, T <= 256)
//   Port B = continuous read via combinational assign
//   Port A = write on posedge, per-field write enables
//   ram_trans  : 18-bit = {trans1[8:0], trans0[8:0]}
//   ram_link   :  9-bit = suffix link (0=root, 511=null)
//   ram_depth  :  9-bit = maxlen
//   ram_endpos :  9-bit = {valid[1], e_val[7:0]}  (endpos = position, 0..255)
//
// Per-field write enables prevent stale-data corruption from shared a_wdata
// registers: S_WR/CL1/RD1 write trans only; S_LK0/LK1 write link only;
// S_EW writes endpos only; S_NEW/CL0 write all 4 (new node creation).
//
// Protocol:
//   clk          : rising-edge clock
//   rst_n        : asynchronous reset (active low)
//   start        : pulse high for 1 cycle to process one token
//   x_bit        : current token value (0 or 1), valid with start
//   y_idx[1:0]   : result, valid when y_valid pulses
//                  2'b00 = -1 (no match), 2'b01 = 0, 2'b10 = 1
//   y_valid      : pulses 1 cycle when y_idx is valid
//   busy         : high while processing a token
//   err_flag     : high on internal error (counter overflow)
//
// Timing: wait busy=0 before asserting start for the next token.
//============================================================================

module rosa_core #(
    parameter T = 256
)(
    input                 clk,
    input                 rst_n,
    input                 start,
    input                 x_bit,
    output      reg [1:0] y_idx,
    output      reg       y_valid,
    output                busy,
    output                err_flag
);

    localparam AW      = 9;
    localparam MAX_N   = 512;
    localparam INVALID = 9'h1FF;

    localparam Y_MINUS1 = 2'b00;
    localparam Y_0      = 2'b01;
    localparam Y_1      = 2'b10;

    // FSM states
    localparam S_IDLE = 5'd0;
    localparam S_PRE  = 5'd1;
    localparam S_RDG  = 5'd2;
    localparam S_INIT = 5'd3;
    localparam S_NEW  = 5'd4;
    localparam S_CHK  = 5'd5;
    localparam S_WR   = 5'd6;
    localparam S_FND  = 5'd7;
    localparam S_DIV  = 5'd8;
    localparam S_CL0  = 5'd9;
    localparam S_CL1  = 5'd10;
    localparam S_RD0  = 5'd11;
    localparam S_RD1  = 5'd12;
    localparam S_LK0  = 5'd13;
    localparam S_LK1  = 5'd14;
    localparam S_Q0   = 5'd15;
    localparam S_Q1   = 5'd16;
    localparam S_QW   = 5'd17;
    localparam S_QO   = 5'd18;
    localparam S_E0   = 5'd19;
    localparam S_EW   = 5'd20;
    localparam S_ER   = 5'd21;
    localparam S_DN   = 5'd22;
    localparam S_ER2  = 5'd23;

    reg [4:0] state, nxt;

    // SAM registers
    reg [AW-1:0] g;        // last state
    reg [AW-1:0] z;        // next free node
    reg [7:0]    i;        // token index
    reg [AW-1:0] cnt;      // backtrack counter
    reg [AW-1:0] d_g;      // depth of g (from RAM)
    reg [AW-1:0] r, p, q_reg, u_reg, v;
    reg          clone_on;
    reg          has_cr;
    reg [AW-1:0] d_p;      // depth of p (saved at CHK)

    // RAM arrays
    reg [2*AW-1:0] ram_trans  [0:MAX_N-1];
    reg [AW-1:0]   ram_link   [0:MAX_N-1];
    reg [AW-1:0]   ram_depth  [0:MAX_N-1];
    reg [8:0]      ram_endpos [0:MAX_N-1];

    reg [AW-1:0] b_raddr;
    wire [2*AW-1:0] b_rdata_trans  = ram_trans[b_raddr];
    wire [AW-1:0]   b_rdata_link   = ram_link[b_raddr];
    wire [AW-1:0]   b_rdata_depth  = ram_depth[b_raddr];
    wire [8:0]      b_rdata_endpos = ram_endpos[b_raddr];

    reg [AW-1:0] a_waddr;
    reg we_trans, we_link, we_depth, we_endpos;
    reg [2*AW-1:0] a_wdata_trans;
    reg [AW-1:0]   a_wdata_link, a_wdata_depth;
    reg [8:0]      a_wdata_endpos;

    integer kk;
    initial begin
        for (kk = 0; kk < MAX_N; kk = kk + 1) begin
            ram_trans[kk]  = {INVALID, INVALID};
            ram_link[kk]   = INVALID;
            ram_depth[kk]  = {AW{1'b0}};
            ram_endpos[kk] = 9'd0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
        end else begin
            if (we_trans)  ram_trans[a_waddr]  <= a_wdata_trans;
            if (we_link)   ram_link[a_waddr]   <= a_wdata_link;
            if (we_depth)  ram_depth[a_waddr]  <= a_wdata_depth;
            if (we_endpos) ram_endpos[a_waddr] <= a_wdata_endpos;
        end
    end

    // Bit history
    reg [T-1:0] bit_hist;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) bit_hist <= {T{1'b0}};
        else if (state == S_NEW)
            bit_hist <= {bit_hist[T-2:0], x_bit};
    end

    // Helpers
    wire [AW-1:0] b_pt = x_bit ? b_rdata_trans[2*AW-1:AW] : b_rdata_trans[AW-1:0];
    wire v_invalid = (v == INVALID);
    wire [AW-1:0] cnt_limit = {1'b0, i} + 9'd2;

    assign busy    = (state != S_IDLE);
    assign err_flag = (state == S_ER2);

    // Next state (combinational)
    always @(*) begin
        nxt = state;
        case (state)
            S_IDLE: if (start) nxt = S_PRE;
            S_PRE:  nxt = S_RDG;
            S_RDG:  nxt = S_INIT;
            S_INIT: nxt = S_NEW;
            S_NEW:  nxt = S_CHK;
            S_CHK: begin
                if (p == INVALID)
                    nxt = S_LK0;
                else if (b_pt == INVALID)
                    nxt = S_WR;
                else
                    nxt = S_FND;
            end
            S_WR:   nxt = S_CHK;
            S_FND:  nxt = S_DIV;
            S_DIV: begin
                if (d_p + 1 == b_rdata_depth)
                    nxt = S_LK0;
                else
                    nxt = S_CL0;
            end
            S_CL0: nxt = S_CL1;
            S_CL1: nxt = S_RD0;
            S_RD0: begin
                if (p == INVALID || cnt >= cnt_limit)
                    nxt = S_LK0;
                else
                    nxt = S_RD1;
            end
            S_RD1: begin
                if (b_pt == q_reg)
                    nxt = S_RD0;
                else
                    nxt = S_LK0;
            end
            S_LK0: nxt = S_LK1;
            S_LK1: nxt = S_Q0;
            S_Q0:   nxt = S_Q1;
            S_Q1: begin
                if (b_rdata_depth > 0 && b_rdata_endpos[8])
                    nxt = S_QO;
                else if (v_invalid || cnt >= cnt_limit || b_rdata_depth == 0)
                    nxt = S_E0;
                else
                    nxt = S_QW;
            end
            S_QW:   nxt = S_Q1;
            S_QO:   nxt = S_E0;
            S_E0:   nxt = S_EW;
            S_EW: begin
                if (v_invalid || cnt >= cnt_limit)
                    nxt = S_DN;
                else
                    nxt = S_ER;
            end
            S_ER:   nxt = S_EW;
            S_DN:   nxt = start ? S_PRE : S_IDLE;
            S_ER2:  nxt = start ? S_PRE : S_IDLE;
            default: nxt = S_IDLE;
        endcase
    end

    // Sequential logic
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state     <= S_IDLE;
            g         <= 0;
            z         <= 1;
            i         <= 0;
            cnt       <= 0;
            d_g       <= 0;
            r         <= 0;
            p         <= 0;
            q_reg     <= 0;
            u_reg     <= 0;
            v         <= 0;
            d_p       <= 0;
            clone_on  <= 0;
            has_cr    <= 0;
            y_idx     <= Y_MINUS1;
            y_valid   <= 1'b0;
            b_raddr   <= 0;
            a_waddr   <= 0;
            we_trans  <= 1'b0;
            we_link   <= 1'b0;
            we_depth  <= 1'b0;
            we_endpos <= 1'b0;
            a_wdata_trans <= {INVALID, INVALID};
            a_wdata_link  <= INVALID;
            a_wdata_depth <= {AW{1'b0}};
            a_wdata_endpos <= 9'd0;
        end else begin
            state     <= nxt;
            y_valid   <= 1'b0;
            we_trans  <= 1'b0;
            we_link   <= 1'b0;
            we_depth  <= 1'b0;
            we_endpos <= 1'b0;
            cnt       <= cnt;

            case (state)
                S_PRE: begin
                    b_raddr <= g;
                    if (i == 0) begin
                        we_trans  <= 1'b1;
                        we_link   <= 1'b1;
                        we_depth  <= 1'b1;
                        we_endpos <= 1'b1;
                        a_waddr <= {AW{1'b0}};
                        a_wdata_trans  <= {INVALID, INVALID};
                        a_wdata_link   <= INVALID;
                        a_wdata_depth  <= {AW{1'b0}};
                        a_wdata_endpos <= 9'd0;
                    end
                end
                S_RDG: d_g <= b_rdata_depth;
                S_INIT: ;  // bit_hist has its own always block
                S_NEW: begin
                    r <= z;
                    z <= z + 1'b1;
                    we_trans  <= 1'b1;
                    we_depth  <= 1'b1;
                    we_link   <= 1'b1;
                    we_endpos <= 1'b1;
                    a_waddr <= z;
                    a_wdata_depth  <= d_g + 1'b1;
                    a_wdata_link   <= INVALID;
                    a_wdata_endpos <= 9'd0;
                    a_wdata_trans  <= {INVALID, INVALID};
                    p <= g;
                    cnt <= 0;
                    b_raddr <= g;
                    clone_on <= 1'b0;
                    has_cr <= 1'b0;
                end
                S_CHK: begin
                    cnt <= cnt + 1'b1;
                    if (b_pt != INVALID) begin
                        q_reg <= b_pt;
                        d_p <= b_rdata_depth;
                        b_raddr <= b_pt;
                    end
                end
                S_WR: begin
                    if (p != INVALID) begin
                        we_trans <= 1'b1;
                        a_waddr <= p;
                        if (x_bit)
                            a_wdata_trans <= {r, b_rdata_trans[AW-1:0]};
                        else
                            a_wdata_trans <= {b_rdata_trans[2*AW-1:AW], r};
                    end
                    p <= b_rdata_link;
                    b_raddr <= b_rdata_link;
                end
                S_FND: begin
                    if (d_p + 1 == b_rdata_depth)
                        has_cr <= 1'b1;
                end
                S_CL0: begin
                    u_reg <= z;
                    z <= z + 1'b1;
                    clone_on <= 1'b1;
                    we_trans  <= 1'b1;
                    we_depth  <= 1'b1;
                    we_link   <= 1'b1;
                    we_endpos <= 1'b1;
                    a_waddr <= z;
                    a_wdata_depth  <= d_p + 1'b1;
                    a_wdata_link   <= b_rdata_link;
                    a_wdata_endpos <= b_rdata_endpos;
                    a_wdata_trans  <= {INVALID, INVALID};
                    b_raddr <= q_reg;
                end
                S_CL1: begin
                    we_trans <= 1'b1;
                    a_waddr <= u_reg;
                    a_wdata_trans <= b_rdata_trans;
                    cnt <= 0;
                    b_raddr <= p;
                end
                S_RD0: cnt <= cnt + 1'b1;
                S_RD1: begin
                    if (p != INVALID && b_pt == q_reg) begin
                        we_trans <= 1'b1;
                        a_waddr <= p;
                        if (x_bit)
                            a_wdata_trans <= {u_reg, b_rdata_trans[AW-1:0]};
                        else
                            a_wdata_trans <= {b_rdata_trans[2*AW-1:AW], u_reg};
                        p <= b_rdata_link;
                        b_raddr <= b_rdata_link;
                    end
                end
                S_LK0: begin
                    if (clone_on && !has_cr) begin
                        we_link <= 1'b1;
                        a_waddr <= r;
                        a_wdata_link <= u_reg;
                    end else if (!clone_on && has_cr) begin
                        we_link <= 1'b1;
                        a_waddr <= r;
                        a_wdata_link <= q_reg;
                    end else if (!has_cr) begin
                        we_link <= 1'b1;
                        a_waddr <= r;
                        a_wdata_link <= {AW{1'b0}};
                    end
                end
                S_LK1: begin
                    if (clone_on && !has_cr) begin
                        we_link <= 1'b1;
                        a_waddr <= q_reg;
                        a_wdata_link <= u_reg;
                        has_cr <= 1'b1;
                    end
                    g <= r;
                end
                S_Q0: begin
                    y_idx <= Y_MINUS1;
                    v <= g;
                    cnt <= 0;
                    b_raddr <= g;
                end
                S_Q1: ;
                S_QW: begin
                    v <= b_rdata_link;
                    cnt <= cnt + 1'b1;
                    b_raddr <= b_rdata_link;
                end
                S_QO: begin
                    if ({1'b0, i} > {1'b0, b_rdata_endpos[7:0]})
                        y_idx <= bit_hist[i - b_rdata_endpos[7:0] - 8'd1] ? Y_1 : Y_0;
                    else
                        y_idx <= Y_MINUS1;
                end
                S_E0: begin
                    v <= g;
                    cnt <= 0;
                    b_raddr <= g;
                end
                S_EW: begin
                    if (v != INVALID && cnt < cnt_limit) begin
                        if (!b_rdata_endpos[8] || b_rdata_endpos[7:0] < i) begin
                            we_endpos <= 1'b1;
                            a_waddr <= v;
                            a_wdata_endpos <= {1'b1, i};
                        end
                    end
                    v <= b_rdata_link;
                    cnt <= cnt + 1'b1;
                end
                S_ER: b_raddr <= v;
                S_DN: begin
                    y_valid <= 1'b1;
                    i <= i + 8'd1;
                end
                S_ER2: begin
                    y_idx <= Y_MINUS1;
                    y_valid <= 1'b1;
                    i <= i + 8'd1;
                end
                default: ;
            endcase
        end
    end

endmodule