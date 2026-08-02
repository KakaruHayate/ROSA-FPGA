//============================================================================
// tb_rosa_k.v - Random regression for rosa_core_k against Python gold
//============================================================================
// Reads vectors_k.hex produced by gen_gold_k.py.
//   KB<=3: 1 byte/token  = {x_sym[3:0], nomatch<<3 | y_sym[2:0]}
//   KB==4: 2 bytes/token = [x_sym][nomatch<<7 | y_sym]
//   KB==8: 3 bytes/token = [x_sym][y_sym][nomatch]
// DUT is reset between sequences.
//
// Override via: iverilog -Ptb_rosa_k.KB=2 -Ptb_rosa_k.TLEN=256 ...
//============================================================================
`timescale 1ns/1ps

module tb_rosa_k;
    parameter KB   = 1;
    parameter TLEN = 256;
    parameter NSEQ = 100;

    localparam WIDE  = (KB > 3);
    localparam BPT   = (KB == 8) ? 3 : (WIDE ? 2 : 1);
    localparam NBYTE = TLEN * NSEQ * BPT;

    reg clk, rst_n, start;
    reg [KB-1:0] x_sym;
    wire [KB-1:0] y_sym;
    wire y_nomatch, y_valid, busy, err_flag;

    rosa_core_k #(.T(TLEN), .KB(KB)) uut (
        .clk(clk), .rst_n(rst_n), .start(start), .x_sym(x_sym),
        .y_sym(y_sym), .y_nomatch(y_nomatch), .y_valid(y_valid),
        .busy(busy), .err_flag(err_flag)
    );

    initial clk = 0;
    always #5 clk = ~clk;

    reg [7:0] vec [0:NBYTE-1];

    integer s, k, c, errors, total, base;
    reg [KB-1:0] exp_y, got_y;
    reg exp_nm, got_nm;
    reg [7:0] b0, b1, b2;

    initial begin
        $readmemh("vectors_k.hex", vec);

        errors = 0; total = 0;
        rst_n = 0; start = 0; x_sym = 0;
        repeat(4) @(negedge clk);
        rst_n = 1;
        repeat(2) @(negedge clk);

        for (s = 0; s < NSEQ; s = s + 1) begin
            if (s > 0) begin
                rst_n = 0;
                repeat(3) @(negedge clk);
                rst_n = 1;
                repeat(2) @(negedge clk);
            end

            for (k = 0; k < TLEN; k = k + 1) begin
                base = (s*TLEN + k) * BPT;
                if (KB == 8) begin
                    b0 = vec[base];
                    b1 = vec[base+1];
                    b2 = vec[base+2];
                    x_sym  = b0;
                    exp_y  = b1;
                    exp_nm = b2[0];
                end else if (WIDE) begin
                    b0 = vec[base];
                    b1 = vec[base+1];
                    x_sym  = b0[KB-1:0];
                    exp_nm = b1[7];
                    exp_y  = b1[KB-1:0];
                end else begin
                    b0 = vec[base];
                    x_sym  = b0[4 +: 4];
                    exp_nm = b0[3];
                    exp_y  = b0[KB-1:0];
                end

                start = 1'b1;
                @(posedge clk);
                start = 1'b0;

                c = 0;
                while (!y_valid && !err_flag) begin
                    @(posedge clk);
                    c = c + 1;
                    if (c > 5000) begin
                        $display("[TIMEOUT] seq=%0d tok=%0d state=%0d", s, k, uut.state);
                        $finish;
                    end
                end

                got_y  = y_sym;
                got_nm = y_nomatch;
                total = total + 1;

                if ((got_nm !== exp_nm) || (!exp_nm && got_y !== exp_y)) begin
                    errors = errors + 1;
                    if (errors <= 20)
                        $display("[FAIL] seq=%0d tok=%0d x=%0d got=(nm=%0b,y=%0d) exp=(nm=%0b,y=%0d)",
                                 s, k, x_sym, got_nm, got_y, exp_nm, exp_y);
                end
            end

            if ((s + 1) % 20 == 0)
                $display("  ... %0d/%0d sequences, errors=%0d", s+1, NSEQ, errors);
        end

        $display("========================================");
        $display("KB=%0d  T=%0d  seqs=%0d", KB, TLEN, NSEQ);
        $display("Checks: %0d, errors: %0d", total, errors);
        if (errors == 0) $display("RESULT: ALL PASS");
        else             $display("RESULT: FAILURES DETECTED");
        $display("========================================");
        $finish;
    end

endmodule
