//============================================================================
// tb_rosa_core.v - Testbench for rosa_core (Icarus Verilog)
//============================================================================
// Tests 3 fixed sequences against Python gold values.
// Use: iverilog -g2012 -o tb_rosa_core.vvp tb_rosa_core.v rosa_core.v
//      vvp tb_rosa_core.vvp
//============================================================================

`timescale 1ns/1ps

module tb_rosa_core;
    localparam T = 8;

    reg         clk;
    reg         rst_n;
    reg         start;
    reg         x_bit;
    wire [1:0]  y_idx;
    wire        y_valid, busy, err_flag;

    rosa_core #(.T(T)) uut (
        .clk(clk), .rst_n(rst_n), .start(start), .x_bit(x_bit),
        .y_idx(y_idx), .y_valid(y_valid), .busy(busy), .err_flag(err_flag)
    );

    initial clk = 0;
    always #5 clk = ~clk;

    integer errors;
    integer total;
    integer k;

    // Gold from Python rosa() with LSB-first input (in_bits[0] fed first)
    // Packed: 00=-1, 01=0, 10=1, bit[15:14]=tok0 ... bit[1:0]=tok7
    localparam [15:0] EXP1 = 16'b0000101010100101;
    localparam [15:0] EXP2 = 16'b0001010101010101;
    localparam [15:0] EXP3 = 16'b0000011001100110;

    initial begin
        errors = 0;
        total = 0;

        $display("========================================");
        $display("  rosa_core Testbench  T=%0d", T);
        $display("========================================");

        rst_n = 0;
        start = 0;
        x_bit = 0;
        repeat(4) @(negedge clk);
        rst_n = 1;
        repeat(2) @(negedge clk);

        do_test(8'b10010110, EXP1, 1);

        rst_n = 0;
        repeat(3) @(negedge clk);
        rst_n = 1;
        repeat(2) @(negedge clk);
        do_test(8'b00000000, EXP2, 2);

        rst_n = 0;
        repeat(3) @(negedge clk);
        rst_n = 1;
        repeat(2) @(negedge clk);
        do_test(8'b01010101, EXP3, 3);

        $display("");
        $display("========================================");
        $display("Total checks: %0d", total);
        $display("Errors:       %0d", errors);
        if (errors == 0)
            $display("RESULT: ALL PASS");
        else
            $display("RESULT: FAILURES DETECTED");
        $display("========================================");
        $finish;
    end

    task do_test;
        input [T-1:0] in_bits;
        input [15:0] exp_packed;
        input test_id;
        integer k;
        integer timeout_ctr;
        reg [1:0] exp_val;
        reg [1:0] got;
        begin
            $display("");
            $display("--- Test %0d: input=%b", test_id, in_bits);

            @(negedge clk);
            while (busy) @(negedge clk);

            for (k = 0; k < T; k = k + 1) begin
                x_bit = in_bits[k];
                start = 1'b1;
                @(posedge clk);
                start = 1'b0;

                timeout_ctr = 0;
                while (!y_valid && !err_flag) begin
                    @(posedge clk);
                    timeout_ctr = timeout_ctr + 1;
                    if (timeout_ctr > 3000) begin
                        $display("  [TIMEOUT] tok %0d: state=%0d", k, uut.state);
                        $finish;
                    end
                end

                got = y_idx;
                exp_val = exp_packed[T*2-1 - k*2 -: 2];

                total = total + 1;
                if (got !== exp_val) begin
                    errors = errors + 1;
                    case (got)
                        2'b00: $write("  [FAIL] tok %0d: in=%0b got=-1 ", k, in_bits[k]);
                        2'b01: $write("  [FAIL] tok %0d: in=%0b got=0  ", k, in_bits[k]);
                        2'b10: $write("  [FAIL] tok %0d: in=%0b got=1  ", k, in_bits[k]);
                        default: $write("  [FAIL] tok %0d: in=%0b got=?? ", k, in_bits[k]);
                    endcase
                    case (exp_val)
                        2'b00: $display("exp=-1");
                        2'b01: $display("exp=0");
                        2'b10: $display("exp=1");
                        default: $display("exp=??");
                    endcase
                end else begin
                    case (got)
                        2'b00: $display("  [ OK ] tok %0d: in=%0b got=-1", k, in_bits[k]);
                        2'b01: $display("  [ OK ] tok %0d: in=%0b got=0 ", k, in_bits[k]);
                        2'b10: $display("  [ OK ] tok %0d: in=%0b got=1 ", k, in_bits[k]);
                        default: $display("  [ OK ] tok %0d: in=%0b got=??", k, in_bits[k]);
                    endcase
                end
            end

            x_bit = 0;
        end
    endtask

endmodule