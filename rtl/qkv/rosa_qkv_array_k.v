`timescale 1ns/1ps

module rosa_qkv_array_k #(
    parameter T  = 256,
    parameter C  = 1,
    parameter KB = 1
)(
    input                       clk,
    input                       rst_n,
    input                       start,
    input      [C*KB-1:0]       q_syms,
    input      [C*KB-1:0]       k_syms,
    input      [C*KB-1:0]       v_syms,
    output     [C*KB-1:0]       y_syms,
    output     [C-1:0]          y_nomatch,
    output reg                  y_valid_all,
    output                      busy,
    output     [C-1:0]          err_flags
);
    wire [C-1:0] y_valid;
    wire [C-1:0] busy_each;
    wire [C*KB-1:0] core_y_syms;
    wire [C-1:0] core_nomatch;
    reg  [C-1:0] done;
    reg  [C*KB-1:0] y_latched;
    reg  [C-1:0] nomatch_latched;

    genvar channel;
    generate
        for (channel = 0; channel < C; channel = channel + 1) begin : g_core
            rosa_qkv_core_k #(.T(T), .KB(KB)) u_core (
                .clk(clk),
                .rst_n(rst_n),
                .start(start),
                .q_sym(q_syms[channel*KB +: KB]),
                .k_sym(k_syms[channel*KB +: KB]),
                .v_sym(v_syms[channel*KB +: KB]),
                .y_sym(core_y_syms[channel*KB +: KB]),
                .y_nomatch(core_nomatch[channel]),
                .y_valid(y_valid[channel]),
                .busy(busy_each[channel]),
                .err_flag(err_flags[channel])
            );
        end
    endgenerate

    assign y_syms = y_latched;
    assign y_nomatch = nomatch_latched;
    assign busy = |busy_each;

    integer index;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            done <= {C{1'b0}};
            y_latched <= {(C*KB){1'b0}};
            nomatch_latched <= {C{1'b1}};
            y_valid_all <= 1'b0;
        end else begin
            y_valid_all <= 1'b0;
            if (start) begin
                done <= {C{1'b0}};
            end else begin
                for (index = 0; index < C; index = index + 1) begin
                    if (y_valid[index]) begin
                        done[index] <= 1'b1;
                        y_latched[index*KB +: KB] <= core_y_syms[index*KB +: KB];
                        nomatch_latched[index] <= core_nomatch[index];
                    end
                end
                if (&(done | y_valid) && (|y_valid))
                    y_valid_all <= 1'b1;
            end
        end
    end
endmodule
