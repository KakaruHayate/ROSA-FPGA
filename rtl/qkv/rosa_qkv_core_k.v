//============================================================================
// rosa_qkv_core_k.v - K-ary QKV ROSA core (K = 2^KB)
//============================================================================
// Reference: samx_qkv_slow() from RWKV-v8 251024_rosaQKV_run.py
//
// Unlike 1-bit ROSA, this maintains THREE streams and a PERSISTENT query
// cursor (w,h) that survives across tokens:
//
//   for i,(q,k) in enumerate(zip(qqq,kkk)):
//       p,x = w,h                                     # resume cursor
//       while p!=-1 and q not in t[p]:                # QW loop
//           x = min(x, m[p]); p = f[p]
//       p,x = (t[p][q], x+1) if p!=-1 else (0,0)
//       v = p
//       while f[v]!=-1 and m[f[v]]>=x: v=f[v]         # CLIMB-A
//       while v!=-1 and (m[v]<=0 or r[v]<0): v=f[v]   # CLIMB-B
//       y[i] = vvv[r[v]+1] if v!=-1 else -1
//       w,h = p,x                                     # save cursor
//       ... standard SAM insert driven by k ...
//       ... endpos update ...
//
// NOTE ordering: QUERY happens BEFORE insert (opposite of 1-bit rosa()).
//
// Memory: 4 arrays, 512 nodes.
//   ram_trans  : K*AW bits, one AW-bit destination per symbol
//   ram_link   : AW bits    suffix link f[]
//   ram_maxlen : AW bits    m[]   (up to T, needs 9 bits for T=256)
//   ram_endpos : 9 bits     {valid, r[7:0]}
//
// Outputs:
//   y_sym     : matched V symbol (valid when y_nomatch==0)
//   y_nomatch : 1 when the reference would return -1 (host may clamp to 0)
//============================================================================

module rosa_qkv_core_k #(
    parameter T  = 256,
    parameter KB = 1
)(
    input                  clk,
    input                  rst_n,
    input                  start,
    input      [KB-1:0]    q_sym,
    input      [KB-1:0]    k_sym,
    input      [KB-1:0]    v_sym,
    output reg [KB-1:0]    y_sym,
    output reg             y_nomatch,
    output reg             y_valid,
    output                 busy,
    output                 err_flag
);

    localparam K       = 1 << KB;
    localparam AW      = 9;
    localparam MAX_N   = 512;
    localparam INVALID = {AW{1'b1}};
    localparam VW      = T * KB;

    // FSM states
    localparam S_IDLE  = 6'd0;
    // QUERY phase
    localparam S_Q_PRE = 6'd1;   // b_raddr <= w  (resume cursor); clear root
    localparam S_Q_WT  = 6'd31;  // settle cycle: root write lands, re-read w
    localparam S_QW0   = 6'd2;   // evaluate t[p][q]; clamp x
    localparam S_QW1   = 6'd3;   // p <= f[p], b_raddr <= f[p]
    localparam S_QF    = 6'd4;   // found: p<=t[p][q], x<=x+1
    localparam S_QR    = 6'd5;   // p==-1: p<=0, x<=0
    localparam S_CA0   = 6'd6;   // climb-A: read f[v]
    localparam S_CA1   = 6'd7;   // climb-A: read m[f[v]], decide
    localparam S_CA2   = 6'd8;   // climb-A: v <= f[v]
    localparam S_CAX   = 6'd30;  // climb-A done: restore b_raddr <= v
    localparam S_CB0   = 6'd9;   // climb-B: read m[v], r[v]
    localparam S_CB1   = 6'd10;  // climb-B: v <= f[v]
    localparam S_QOUT  = 6'd11;  // y <= v_hist[i - r[v] - 1]
    // INSERT phase (driven by k)
    localparam S_PRE   = 6'd12;  // b_raddr <= g; clear root at i==0
    localparam S_RDG   = 6'd13;  // m_g <= m[g]
    localparam S_NEW   = 6'd14;  // j=u++, write node j
    localparam S_CHK   = 6'd15;
    localparam S_WR    = 6'd16;
    localparam S_FND   = 6'd17;
    localparam S_DIV   = 6'd18;
    localparam S_CL0   = 6'd19;
    localparam S_CL1   = 6'd20;
    localparam S_RD0   = 6'd21;
    localparam S_RD1   = 6'd22;
    localparam S_LK0   = 6'd23;  // f[j]
    localparam S_LK1   = 6'd24;  // f[d]=b if clone; g<=j
    // ENDPOS
    localparam S_E0    = 6'd25;
    localparam S_EW    = 6'd26;
    localparam S_ER    = 6'd27;
    localparam S_DN    = 6'd28;
    localparam S_ER2   = 6'd29;

    reg [5:0] state, nxt;

    // SAM registers
    reg [AW-1:0] g, u;          // last state, next free node
    reg [7:0]    i;             // token index
    reg [AW-1:0] cnt;
    reg [AW-1:0] m_g, m_p;      // maxlen[g], maxlen[p]
    reg [AW-1:0] j_reg, p, d_reg, b_reg, v;
    reg          clone_on;

    // Persistent query cursor
    reg [AW-1:0] w_cur;         // node
    reg [AW-1:0] h_cur;         // matched length
    reg [AW-1:0] x_len;         // working copy of h during the walk
    reg [AW-1:0] climb_prev;    // f[v] candidate during climb-A
    reg          q_found;
    reg [8:0]    rv_lat;        // latched {valid, r[v]} at climb-B hit
    reg          rv_ok;         // climb-B landed on a usable node

    // RAM arrays
    reg [K*AW-1:0] ram_trans  [0:MAX_N-1];
    reg [AW-1:0]   ram_link   [0:MAX_N-1];
    reg [AW-1:0]   ram_maxlen [0:MAX_N-1];
    reg [8:0]      ram_endpos [0:MAX_N-1];

    reg [AW-1:0] b_raddr;
    wire [K*AW-1:0] b_trans  = ram_trans[b_raddr];
    wire [AW-1:0]   b_link   = ram_link[b_raddr];
    wire [AW-1:0]   b_maxlen = ram_maxlen[b_raddr];
    wire [8:0]      b_endpos = ram_endpos[b_raddr];

    reg [AW-1:0] a_waddr;
    reg we_trans, we_link, we_maxlen, we_endpos;
    reg [K*AW-1:0] a_wtrans;
    reg [AW-1:0]   a_wlink, a_wmaxlen;
    reg [8:0]      a_wendpos;

    integer kk;
    initial begin
        for (kk = 0; kk < MAX_N; kk = kk + 1) begin
            ram_trans[kk]  = {(K*AW){1'b1}};
            ram_link[kk]   = INVALID;
            ram_maxlen[kk] = {AW{1'b0}};
            ram_endpos[kk] = 9'd0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
        end else begin
            if (we_trans)  ram_trans[a_waddr]  <= a_wtrans;
            if (we_link)   ram_link[a_waddr]   <= a_wlink;
            if (we_maxlen) ram_maxlen[a_waddr] <= a_wmaxlen;
            if (we_endpos) ram_endpos[a_waddr] <= a_wendpos;
        end
    end

    //========================================================================
    // V-stream history. Slice n*KB stores the symbol n tokens in the past.
    //========================================================================
    reg [VW-1:0] v_hist;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) v_hist <= {VW{1'b0}};
        else if (state == S_NEW)
            v_hist <= {v_hist[VW-KB-1:0], v_sym};
    end

    //========================================================================
    // K-way transition lookup and indexed write-back.
    //========================================================================
    wire [AW-1:0] t_pq = b_trans[q_sym*AW +: AW];
    wire [AW-1:0] t_pk = b_trans[k_sym*AW +: AW];

    reg [K*AW-1:0] wtrans_j, wtrans_b;
    always @(*) begin
        wtrans_j = b_trans;
        wtrans_b = b_trans;
        wtrans_j[k_sym*AW +: AW] = j_reg;
        wtrans_b[k_sym*AW +: AW] = b_reg;
    end

    wire v_invalid = (v == INVALID);
    wire p_invalid = (p == INVALID);
    wire [AW-1:0] cnt_limit = {1'b0, i} + 9'd2;

    assign busy     = (state != S_IDLE);
    assign err_flag = (state == S_ER2);

    //========================================================================
    // Next state
    //========================================================================
    always @(*) begin
        nxt = state;
        case (state)
            S_IDLE:  if (start) nxt = S_Q_PRE;
            S_Q_PRE: nxt = S_Q_WT;
            S_Q_WT:  nxt = S_QW0;

            // while p!=-1 and q not in t[p]: x=min(x,m[p]); p=f[p]
            S_QW0: begin
                if (p_invalid)      nxt = S_QR;
                else if (t_pq != INVALID) nxt = S_QF;
                else                nxt = S_QW1;
            end
            S_QW1: nxt = S_QW0;
            S_QF:  nxt = S_CA0;
            S_QR:  nxt = S_CA0;

            // while f[v]!=-1 and m[f[v]]>=x: v=f[v]
            S_CA0: nxt = S_CA1;
            S_CA1: begin
                if (climb_prev != INVALID && b_maxlen >= x_len) nxt = S_CA2;
                else nxt = S_CAX;
            end
            S_CA2: nxt = S_CA0;
            S_CAX: nxt = S_CB0;

            // while v!=-1 and (m[v]<=0 or r[v]<0): v=f[v]
            S_CB0: begin
                if (v_invalid)                        nxt = S_QOUT;
                else if (b_maxlen == 0 || !b_endpos[8]) nxt = S_CB1;
                else                                  nxt = S_QOUT;
            end
            S_CB1: nxt = S_CB0;
            S_QOUT: nxt = S_PRE;

            // ---- INSERT (driven by k) ----
            S_PRE: nxt = S_RDG;
            S_RDG: nxt = S_NEW;
            S_NEW: nxt = S_CHK;
            S_CHK: begin
                if (p_invalid)            nxt = S_LK0;
                else if (t_pk == INVALID) nxt = S_WR;
                else                      nxt = S_FND;
            end
            S_WR:  nxt = S_CHK;
            S_FND: nxt = S_DIV;
            S_DIV: begin
                if (m_p + 1 == b_maxlen) nxt = S_LK0;
                else                     nxt = S_CL0;
            end
            S_CL0: nxt = S_CL1;
            S_CL1: nxt = S_RD0;
            S_RD0: begin
                if (p_invalid || cnt >= cnt_limit) nxt = S_LK0;
                else nxt = S_RD1;
            end
            S_RD1: begin
                if (t_pk == d_reg) nxt = S_RD0;
                else               nxt = S_LK0;
            end
            S_LK0: nxt = S_LK1;
            S_LK1: nxt = S_E0;

            // ---- ENDPOS ----
            S_E0: nxt = S_EW;
            S_EW: begin
                if (v_invalid || cnt >= cnt_limit) nxt = S_DN;
                else nxt = S_ER;
            end
            S_ER: nxt = S_EW;

            S_DN:  nxt = start ? S_Q_PRE : S_IDLE;
            S_ER2: nxt = start ? S_Q_PRE : S_IDLE;
            default: nxt = S_IDLE;
        endcase
    end

    //========================================================================
    // Sequential
    //========================================================================
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state     <= S_IDLE;
            g         <= 0;
            u         <= 1;
            i         <= 0;
            cnt       <= 0;
            m_g       <= 0;
            m_p       <= 0;
            j_reg     <= 0;
            p         <= 0;
            d_reg     <= 0;
            b_reg     <= 0;
            v         <= 0;
            clone_on  <= 0;
            w_cur     <= 0;      // persistent cursor: node 0
            h_cur     <= 0;      // persistent cursor: length 0
            x_len     <= 0;
            climb_prev<= 0;
            q_found   <= 0;
            rv_lat    <= 9'd0;
            rv_ok     <= 1'b0;
            y_sym     <= {KB{1'b0}};
            y_nomatch <= 1'b1;
            y_valid   <= 1'b0;
            b_raddr   <= 0;
            a_waddr   <= 0;
            we_trans  <= 1'b0;
            we_link   <= 1'b0;
            we_maxlen <= 1'b0;
            we_endpos <= 1'b0;
            a_wtrans  <= {(K*AW){1'b1}};
            a_wlink   <= INVALID;
            a_wmaxlen <= {AW{1'b0}};
            a_wendpos <= 9'd0;
        end else begin
            state     <= nxt;
            y_valid   <= 1'b0;
            we_trans  <= 1'b0;
            we_link   <= 1'b0;
            we_maxlen <= 1'b0;
            we_endpos <= 1'b0;
            cnt       <= cnt;

            case (state)
                //============ QUERY ============
                S_Q_PRE: begin
                    p       <= w_cur;      // resume persistent cursor
                    x_len   <= h_cur;
                    b_raddr <= w_cur;
                    cnt     <= 0;
                    // First token of a sequence: wipe the root BEFORE the
                    // query walks it. RAM survives rst_n, so without this the
                    // query would traverse the previous sequence's automaton.
                    if (i == 0) begin
                        we_trans  <= 1'b1;
                        we_link   <= 1'b1;
                        we_maxlen <= 1'b1;
                        we_endpos <= 1'b1;
                        a_waddr   <= {AW{1'b0}};
                        a_wtrans  <= {(K*AW){1'b1}};
                        a_wlink   <= INVALID;
                        a_wmaxlen <= {AW{1'b0}};
                        a_wendpos <= 9'd0;
                    end
                end

                S_QW0: begin
                    // if not found and p valid: clamp x, step to f[p]
                    if (!p_invalid && t_pq == INVALID) begin
                        if (x_len > b_maxlen) x_len <= b_maxlen;
                    end
                end

                S_QW1: begin
                    p       <= b_link;
                    b_raddr <= b_link;
                    cnt     <= cnt + 1'b1;
                end

                S_QF: begin
                    // p,x = (t[p][q], x+1)
                    p       <= t_pq;
                    x_len   <= x_len + 1'b1;
                    v       <= t_pq;
                    b_raddr <= t_pq;
                    cnt     <= 0;
                end

                S_QR: begin
                    // p,x = (0,0)
                    p       <= {AW{1'b0}};
                    x_len   <= {AW{1'b0}};
                    v       <= {AW{1'b0}};
                    b_raddr <= {AW{1'b0}};
                    cnt     <= 0;
                end

                // climb-A: read f[v] then m[f[v]]
                S_CA0: begin
                    climb_prev <= b_link;      // f[v]
                    b_raddr    <= b_link;      // fetch m[f[v]]
                end

                S_CA1: begin
                    cnt <= cnt + 1'b1;
                    if (cnt >= cnt_limit) begin
                        // safety: fall through to climb-B
                    end
                end

                S_CA2: begin
                    v       <= climb_prev;
                    b_raddr <= climb_prev;
                end

                // climb-A finished: b_raddr is left pointing at f[v], so pull
                // it back to v before climb-B inspects m[v] / r[v].
                S_CAX: begin
                    b_raddr <= v;
                end

                // climb-B: b_raddr already points at v
                S_CB0: begin
                    cnt <= cnt + 1'b1;
                    // latch the verdict for this node while its data is on the
                    // read port; S_QOUT then uses the latched copy.
                    if (!v_invalid && b_maxlen > 0 && b_endpos[8]) begin
                        rv_lat <= b_endpos;
                        rv_ok  <= 1'b1;
                    end else begin
                        rv_ok  <= 1'b0;
                    end
                end

                S_CB1: begin
                    v       <= b_link;
                    b_raddr <= b_link;
                end

                S_QOUT: begin
                    // y = vvv[r[v]+1].  Let n = i - r - 1  (>=0 always, since
                    // r <= i-1 for any node reachable here).
                    //   n == 0 : vvv[r+1] == vvv[i] == the CURRENT v_sym
                    //            (v_hist has not shifted it in yet)
                    //   n >  0 : v_hist[0]=v[i-1] ... v_hist[n-1]=v[i-n]
                    if (rv_ok && {1'b0, i} > {1'b0, rv_lat[7:0]}) begin
                        if ({1'b0, i} == {1'b0, rv_lat[7:0]} + 9'd1)
                            y_sym <= v_sym;                            // n==0
                        else
                            y_sym <= v_hist[(i - rv_lat[7:0] - 8'd2)*KB +: KB]; // n>0
                        y_nomatch <= 1'b0;
                    end else begin
                        y_sym     <= {KB{1'b0}};
                        y_nomatch <= 1'b1;
                    end
                    // save persistent cursor
                    w_cur <= p;
                    h_cur <= x_len;
                end

                // Settle cycle: the root clear issued in S_Q_PRE commits at
                // this edge; re-issue the read so S_QW0 sees fresh data.
                S_Q_WT: begin
                    b_raddr <= w_cur;
                end

                //============ INSERT (k) ============
                S_PRE: begin
                    b_raddr <= g;
                end

                S_RDG: m_g <= b_maxlen;

                S_NEW: begin
                    j_reg <= u;
                    u     <= u + 1'b1;
                    we_trans  <= 1'b1;
                    we_link   <= 1'b1;
                    we_maxlen <= 1'b1;
                    we_endpos <= 1'b1;
                    a_waddr   <= u;
                    a_wtrans  <= {(K*AW){1'b1}};
                    a_wlink   <= INVALID;
                    a_wmaxlen <= m_g + 1'b1;
                    a_wendpos <= 9'd0;
                    p       <= g;
                    cnt     <= 0;
                    b_raddr <= g;
                    clone_on <= 1'b0;
                end

                S_CHK: begin
                    cnt <= cnt + 1'b1;
                    if (t_pk != INVALID) begin
                        d_reg   <= t_pk;
                        m_p     <= b_maxlen;
                        b_raddr <= t_pk;
                    end
                end

                S_WR: begin
                    if (!p_invalid) begin
                        we_trans <= 1'b1;
                        a_waddr  <= p;
                        a_wtrans <= wtrans_j;
                    end
                    p       <= b_link;
                    b_raddr <= b_link;
                end

                S_FND: ;   // b_maxlen now = m[d]; decision made in nxt

                S_CL0: begin
                    b_reg <= u;
                    u     <= u + 1'b1;
                    clone_on <= 1'b1;
                    we_trans  <= 1'b1;
                    we_link   <= 1'b1;
                    we_maxlen <= 1'b1;
                    we_endpos <= 1'b1;
                    a_waddr   <= u;
                    a_wmaxlen <= m_p + 1'b1;     // m[b] = m[p]+1
                    a_wlink   <= b_link;         // f[b] = f[d]
                    a_wendpos <= b_endpos;       // r[b] = r[d]
                    a_wtrans  <= {(K*AW){1'b1}};
                    b_raddr   <= d_reg;
                end

                S_CL1: begin
                    we_trans <= 1'b1;
                    a_waddr  <= b_reg;
                    a_wtrans <= b_trans;         // t[b] = t[d].copy()
                    cnt      <= 0;
                    b_raddr  <= p;
                end

                S_RD0: cnt <= cnt + 1'b1;

                S_RD1: begin
                    if (!p_invalid && t_pk == d_reg) begin
                        we_trans <= 1'b1;
                        a_waddr  <= p;
                        a_wtrans <= wtrans_b;
                        p        <= b_link;
                        b_raddr  <= b_link;
                    end
                end

                S_LK0: begin
                    // f[j] = 0 (p==-1) | d (no clone) | b (clone)
                    we_link <= 1'b1;
                    a_waddr <= j_reg;
                    if (clone_on)         a_wlink <= b_reg;
                    else if (p_invalid)   a_wlink <= {AW{1'b0}};
                    else                  a_wlink <= d_reg;
                end

                S_LK1: begin
                    if (clone_on) begin
                        we_link <= 1'b1;
                        a_waddr <= d_reg;
                        a_wlink <= b_reg;        // f[d] = b
                    end
                    g <= j_reg;
                end

                //============ ENDPOS ============
                S_E0: begin
                    v       <= j_reg;
                    cnt     <= 0;
                    b_raddr <= j_reg;
                end

                S_EW: begin
                    if (!v_invalid && cnt < cnt_limit) begin
                        if (!b_endpos[8] || b_endpos[7:0] < i) begin
                            we_endpos <= 1'b1;
                            a_waddr   <= v;
                            a_wendpos <= {1'b1, i};
                        end
                    end
                    v   <= b_link;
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
