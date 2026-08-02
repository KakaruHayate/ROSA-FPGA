//============================================================================
// rosa_core_k.v - K-ary ROSA SAM core (generalized from rosa_core.v)
//============================================================================
// Online Suffix Automaton over an alphabet of K = 2^KB symbols.
//   KB=1 -> binary  {0,1}        (equivalent to rosa_core.v)
//   KB=2 -> 4-ary   {0..3}
//   KB=4 -> 16-ary  {0..15}      (matches 251018_rosa_4bit_run.py packing)
//   KB=8 -> 256-ary {0..255}     (functional simulation only on EP4CE10;
//                                  the dense transition table does not fit)
//
// The FSM is IDENTICAL to the 1-bit version. Only three things generalize:
//   1. ram_trans is K*AW bits wide instead of 2*AW; b_pt is a K-way mux
//   2. S_WR / S_RD1 write back via indexed part-select instead of if(x_bit)
//   3. sym_hist shifts KB bits per token instead of 1
//
// Outputs:
//   y_sym[KB-1:0] : matched successor symbol (valid when y_nomatch==0)
//   y_nomatch     : 1 when the Python reference would return -1
//   y_valid       : pulses 1 cycle when y_sym/y_nomatch are valid
//
// Note: 251018_rosa_4bit_run.py clamps -1 to 0 on the Python side
// (`max(0, x)`). This core reports the raw -1 via y_nomatch so the host
// can choose either semantic.
//============================================================================

module rosa_core_k #(
    parameter T  = 256,   // max sequence length
    parameter KB = 1      // bits per symbol; alphabet size K = 2^KB
)(
    input                   clk,
    input                   rst_n,
    input                   start,
    input      [KB-1:0]     x_sym,
    output reg [KB-1:0]     y_sym,
    output reg              y_nomatch,
    output reg              y_valid,
    output                  busy,
    output                  err_flag
);

    localparam K       = 1 << KB;
    localparam AW      = 9;
    localparam MAX_N   = 512;              // SAM bound 2T-1 <= 511 for T<=256
    localparam INVALID = {AW{1'b1}};       // 9'h1FF
    localparam TW      = T * KB;           // symbol-history width

    // FSM states (unchanged from rosa_core.v)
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
    reg [AW-1:0] g, z;
    reg [7:0]    i;
    reg [AW-1:0] cnt, d_g, d_p;
    reg [AW-1:0] r, p, q_reg, u_reg, v;
    reg          clone_on, has_cr;

    // RAM arrays
    reg [K*AW-1:0] ram_trans  [0:MAX_N-1];
    reg [AW-1:0]   ram_link   [0:MAX_N-1];
    reg [AW-1:0]   ram_depth  [0:MAX_N-1];
    reg [8:0]      ram_endpos [0:MAX_N-1];

    reg [AW-1:0] b_raddr;
    wire [K*AW-1:0] b_rdata_trans  = ram_trans[b_raddr];
    wire [AW-1:0]   b_rdata_link   = ram_link[b_raddr];
    wire [AW-1:0]   b_rdata_depth  = ram_depth[b_raddr];
    wire [8:0]      b_rdata_endpos = ram_endpos[b_raddr];

    reg [AW-1:0] a_waddr;
    reg we_trans, we_link, we_depth, we_endpos;
    reg [K*AW-1:0] a_wdata_trans;
    reg [AW-1:0]   a_wdata_link, a_wdata_depth;
    reg [8:0]      a_wdata_endpos;

    integer kk, jj;
    initial begin
        for (kk = 0; kk < MAX_N; kk = kk + 1) begin
            for (jj = 0; jj < K; jj = jj + 1)
                ram_trans[kk][jj*AW +: AW] = INVALID;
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

    //========================================================================
    // Symbol history: sym_hist[0 +: KB] = x[i], [KB +: KB] = x[i-1], ...
    // Single driver: reset on rst_n, shift on S_NEW. Never cleared per-token.
    //========================================================================
    reg [TW-1:0] sym_hist;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) sym_hist <= {TW{1'b0}};
        else if (state == S_NEW)
            sym_hist <= {sym_hist[TW-KB-1:0], x_sym};
    end

    //========================================================================
    // Transition lookup (K-way mux) and write-back (indexed part-select)
    //========================================================================
    wire [AW-1:0] b_pt = b_rdata_trans[x_sym*AW +: AW];

    reg [K*AW-1:0] trans_wr_r, trans_wr_u;
    always @(*) begin
        trans_wr_r = b_rdata_trans;
        trans_wr_r[x_sym*AW +: AW] = r;
        trans_wr_u = b_rdata_trans;
        trans_wr_u[x_sym*AW +: AW] = u_reg;
    end

    // all-INVALID pattern for fresh nodes (pure constant)
    wire [K*AW-1:0] trans_blank = {(K*AW){1'b1}};

    wire v_invalid = (v == INVALID);
    wire [AW-1:0] cnt_limit = {1'b0, i} + 9'd2;

    assign busy     = (state != S_IDLE);
    assign err_flag = (state == S_ER2);

    //========================================================================
    // Next state (identical to rosa_core.v)
    //========================================================================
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
            S_Q0:  nxt = S_Q1;
            S_Q1: begin
                if (b_rdata_depth > 0 && b_rdata_endpos[8])
                    nxt = S_QO;
                else if (v_invalid || cnt >= cnt_limit || b_rdata_depth == 0)
                    nxt = S_E0;
                else
                    nxt = S_QW;
            end
            S_QW:  nxt = S_Q1;
            S_QO:  nxt = S_E0;
            S_E0:  nxt = S_EW;
            S_EW: begin
                if (v_invalid || cnt >= cnt_limit)
                    nxt = S_DN;
                else
                    nxt = S_ER;
            end
            S_ER:  nxt = S_EW;
            S_DN:  nxt = start ? S_PRE : S_IDLE;
            S_ER2: nxt = start ? S_PRE : S_IDLE;
            default: nxt = S_IDLE;
        endcase
    end

    //========================================================================
    // Sequential logic
    //========================================================================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state     <= S_IDLE;
            g         <= 0;
            z         <= 1;
            i         <= 0;
            cnt       <= 0;
            d_g       <= 0;
            d_p       <= 0;
            r         <= 0;
            p         <= 0;
            q_reg     <= 0;
            u_reg     <= 0;
            v         <= 0;
            clone_on  <= 0;
            has_cr    <= 0;
            y_sym     <= {KB{1'b0}};
            y_nomatch <= 1'b1;
            y_valid   <= 1'b0;
            b_raddr   <= 0;
            a_waddr   <= 0;
            we_trans  <= 1'b0;
            we_link   <= 1'b0;
            we_depth  <= 1'b0;
            we_endpos <= 1'b0;
            a_wdata_trans  <= {(K*AW){1'b1}};
            a_wdata_link   <= INVALID;
            a_wdata_depth  <= {AW{1'b0}};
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
                        a_wdata_trans  <= trans_blank;
                        a_wdata_link   <= INVALID;
                        a_wdata_depth  <= {AW{1'b0}};
                        a_wdata_endpos <= 9'd0;
                    end
                end

                S_RDG: d_g <= b_rdata_depth;

                S_INIT: ;   // sym_hist has its own always block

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
                    a_wdata_trans  <= trans_blank;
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
                        a_wdata_trans <= trans_wr_r;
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
                    a_wdata_trans  <= trans_blank;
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
                        a_wdata_trans <= trans_wr_u;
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
                    y_sym     <= {KB{1'b0}};
                    y_nomatch <= 1'b1;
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
                    // y = x[e+1]; sym_hist[j*KB +: KB] = x[i-j]
                    // => x[e+1] = sym_hist[(i-e-1)*KB +: KB]
                    if ({1'b0, i} > {1'b0, b_rdata_endpos[7:0]}) begin
                        y_sym <= sym_hist[(i - b_rdata_endpos[7:0] - 8'd1)*KB +: KB];
                        y_nomatch <= 1'b0;
                    end else begin
                        y_sym <= {KB{1'b0}};
                        y_nomatch <= 1'b1;
                    end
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
                    y_sym     <= {KB{1'b0}};
                    y_nomatch <= 1'b1;
                    y_valid   <= 1'b1;
                    i <= i + 8'd1;
                end

                default: ;
            endcase
        end
    end

endmodule
