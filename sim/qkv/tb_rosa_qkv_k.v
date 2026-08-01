`timescale 1ns/1ps

module tb_rosa_qkv_k;
    parameter T = 256;
    parameter NSEQ = 100;
    parameter KB = 1;
    localparam NBYTE = T * NSEQ * 4;

    reg clk, rst_n, start;
    reg [KB-1:0] q_sym, k_sym, v_sym;
    wire [KB-1:0] y_sym;
    wire y_nomatch, y_valid, busy, err_flag;

    rosa_qkv_core_k #(.T(T), .KB(KB)) uut (
        .clk(clk), .rst_n(rst_n), .start(start),
        .q_sym(q_sym), .k_sym(k_sym), .v_sym(v_sym),
        .y_sym(y_sym), .y_nomatch(y_nomatch), .y_valid(y_valid),
        .busy(busy), .err_flag(err_flag)
    );

    initial clk = 0;
    always #5 clk = ~clk;

    reg [7:0] vectors [0:NBYTE-1];
    integer seq_idx, token, base, cycles, errors, checks;
    reg [7:0] expected;

    initial begin
        $readmemh("vectors_qkv_k.hex", vectors);
        rst_n = 0;
        start = 0;
        q_sym = 0;
        k_sym = 0;
        v_sym = 0;
        errors = 0;
        checks = 0;
        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);

        for (seq_idx = 0; seq_idx < NSEQ; seq_idx = seq_idx + 1) begin
            if (seq_idx != 0) begin
                rst_n = 0;
                repeat (3) @(negedge clk);
                rst_n = 1;
                repeat (2) @(negedge clk);
            end
            for (token = 0; token < T; token = token + 1) begin
                base = (seq_idx*T + token) * 4;
                q_sym = vectors[base][KB-1:0];
                k_sym = vectors[base+1][KB-1:0];
                v_sym = vectors[base+2][KB-1:0];
                expected = vectors[base+3];
                start = 1;
                @(posedge clk);
                start = 0;
                cycles = 0;
                while (!y_valid && !err_flag) begin
                    @(posedge clk);
                    cycles = cycles + 1;
                    if (cycles > 6000) begin
                        $display("[TIMEOUT] KB=%0d seq=%0d token=%0d state=%0d", KB, seq_idx, token, uut.state);
                        $finish;
                    end
                end
                checks = checks + 1;
                if (y_nomatch !== expected[7] || (!expected[7] && y_sym !== expected[KB-1:0])) begin
                    errors = errors + 1;
                    if (errors <= 20)
                        $display("[FAIL] KB=%0d seq=%0d token=%0d q=%0h k=%0h v=%0h got=(%0b,%0h) exp=(%0b,%0h)",
                                 KB, seq_idx, token, q_sym, k_sym, v_sym,
                                 y_nomatch, y_sym, expected[7], expected[KB-1:0]);
                end
            end
        end

        $display("================================================");
        $display("K-ary QKV: KB=%0d sequences=%0d tokens=%0d errors=%0d", KB, NSEQ, checks, errors);
        if (errors == 0) $display("RESULT: ALL PASS");
        else $display("RESULT: FAILURES DETECTED");
        $display("================================================");
        $finish;
    end
endmodule
