//============================================================================
// rosa_array.v - C parallel rosa_core channels
//============================================================================
// Each channel is an independent SAM. One start pulse feeds all channels
// their per-channel bit; y_valid_all pulses when every channel finished.
//============================================================================

module rosa_array #(
    parameter T = 256,
    parameter C = 4
)(
    input              clk,
    input              rst_n,
    input              start,
    input  [C-1:0]     x_bits,
    output [2*C-1:0]   y_idx_flat,
    output reg         y_valid_all,
    output             busy,
    output [C-1:0]     err_flags
);

    wire [C-1:0] core_busy;
    wire [C-1:0] core_valid;
    wire [1:0]   core_y [0:C-1];
    reg  [C-1:0] done;
    reg  [1:0]   y_lat [0:C-1];

    genvar ch;
    generate
        for (ch = 0; ch < C; ch = ch + 1) begin : g_core
            rosa_core #(.T(T)) u_core (
                .clk     (clk),
                .rst_n   (rst_n),
                .start   (start),
                .x_bit   (x_bits[ch]),
                .y_idx   (core_y[ch]),
                .y_valid (core_valid[ch]),
                .busy    (core_busy[ch]),
                .err_flag(err_flags[ch])
            );
            assign y_idx_flat[2*ch+1:2*ch] = y_lat[ch];
        end
    endgenerate

    assign busy = |core_busy;

    integer k;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            done <= {C{1'b0}};
            y_valid_all <= 1'b0;
            for (k = 0; k < C; k = k + 1)
                y_lat[k] <= 2'b00;
        end else begin
            y_valid_all <= 1'b0;
            if (start)
                done <= {C{1'b0}};
            else begin
                for (k = 0; k < C; k = k + 1) begin
                    if (core_valid[k]) begin
                        done[k] <= 1'b1;
                        y_lat[k] <= core_y[k];
                    end
                end
                if (&(done | core_valid) && (|core_valid))
                    y_valid_all <= 1'b1;
            end
        end
    end

endmodule