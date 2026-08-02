//============================================================================
// rosa_array_k.v - C parallel rosa_core_k channels (K-ary alphabet)
//============================================================================
// Symbols are KB bits wide. Results are packed KB+1 bits per channel:
//   {nomatch, y_sym[KB-1:0]}
// so the host can distinguish "no match" from a matched symbol 0.
//============================================================================

module rosa_array_k #(
    parameter T  = 256,
    parameter KB = 1,
    parameter C  = 4
)(
    input                  clk,
    input                  rst_n,
    input                  start,
    input  [C*KB-1:0]      x_syms,
    output [C*(KB+1)-1:0]  y_flat,     // per channel: {nomatch, y_sym}
    output reg             y_valid_all,
    output                 busy,
    output [C-1:0]         err_flags
);

    wire [C-1:0] core_busy;
    wire [C-1:0] core_valid;
    wire [C-1:0] core_nm;
    wire [KB-1:0] core_y [0:C-1];

    reg  [C-1:0]  done;
    reg  [KB:0]   y_lat [0:C-1];       // {nomatch, sym}

    genvar ch;
    generate
        for (ch = 0; ch < C; ch = ch + 1) begin : g_core
            rosa_core_k #(.T(T), .KB(KB)) u_core (
                .clk       (clk),
                .rst_n     (rst_n),
                .start     (start),
                .x_sym     (x_syms[ch*KB +: KB]),
                .y_sym     (core_y[ch]),
                .y_nomatch (core_nm[ch]),
                .y_valid   (core_valid[ch]),
                .busy      (core_busy[ch]),
                .err_flag  (err_flags[ch])
            );
            assign y_flat[ch*(KB+1) +: (KB+1)] = y_lat[ch];
        end
    endgenerate

    assign busy = |core_busy;

    integer k;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            done <= {C{1'b0}};
            y_valid_all <= 1'b0;
            for (k = 0; k < C; k = k + 1)
                y_lat[k] <= {(KB+1){1'b0}};
        end else begin
            y_valid_all <= 1'b0;
            if (start)
                done <= {C{1'b0}};
            else begin
                for (k = 0; k < C; k = k + 1) begin
                    if (core_valid[k]) begin
                        done[k] <= 1'b1;
                        y_lat[k] <= {core_nm[k], core_y[k]};
                    end
                end
                if (&(done | core_valid) && (|core_valid))
                    y_valid_all <= 1'b1;
            end
        end
    end

endmodule
