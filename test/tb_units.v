`default_nettype none
`timescale 1ns / 1ps
// tb_units.v - unit tests for the PHY building blocks (plain Icarus run):
//   pd_crc32     "123456789" -> CBF43926, and the residual after data + CRC
//   pd_4b5b_*    encode -> decode round trip for all 16 nibbles, K-codes rejected
//   pd_bmc_tx -> pd_bmc_rx   200 random bits loop back unchanged
//   cd test && iverilog -g2012 -o sim_units -s tb_units tb_units.v ../src/pd_crc32.v \
//       ../src/pd_4b5b_enc.v ../src/pd_4b5b_dec.v ../src/pd_bmc_tx.v ../src/pd_bmc_rx.v && vvp sim_units
module tb_units;

    localparam integer CLK_HZ = 3_000_000;
    reg clk = 1'b0;
    always #166.667 clk = ~clk;

    integer errors = 0;

    // ---------------- CRC-32 ----------------
    reg         c_init = 1'b0, c_en = 1'b0;
    reg  [3:0]  c_d = 4'd0;
    wire [31:0] c_out;
    wire        c_ok;
    pd_crc32 u_crc (.clk(clk), .init(c_init), .en(c_en), .d(c_d), .crc_out(c_out), .ok(c_ok));

    task crc_byte; input [7:0] b;
        begin
            @(negedge clk) begin c_en = 1'b1; c_d = b[3:0]; end
            @(negedge clk) c_d = b[7:4];
            @(negedge clk) c_en = 1'b0;
        end
    endtask

    // ---------------- 4b5b ----------------
    reg  [3:0] e_d;
    wire [4:0] e_s;
    wire       d_v;
    wire [3:0] d_d;
    reg  [4:0] k_s;
    wire       k_v;
    wire [3:0] k_d;
    pd_4b5b_enc u_enc (.d(e_d), .s(e_s));
    pd_4b5b_dec u_dec (.s(e_s), .valid(d_v), .d(d_d));
    pd_4b5b_dec u_kdec (.s(k_s), .valid(k_v), .d(k_d));

    // ---------------- BMC loopback ----------------
    reg         t_start = 1'b0;
    reg         b_rst = 1'b1;
    reg  [255:0] pattern;
    integer     n_tx = 0, n_rx = 0, rx_err = 0;
    wire        t_next, t_done, cc_tx, cc_en;
    wire        b_valid, b_val, b_idle, b_quiet;
    wire        t_last = (n_tx == 199);
    pd_bmc_tx #(.CLK_HZ(CLK_HZ)) u_tx (
        .clk(clk), .rst(b_rst), .start(t_start), .bit_val(pattern[n_tx]), .bit_last(t_last),
        .cc_tx(cc_tx), .cc_tx_en(cc_en), .bit_next(t_next), .done(t_done));
    // the receiver listens to the line (high when nobody drives it)
    pd_bmc_rx #(.CLK_HZ(CLK_HZ)) u_rx (
        .clk(clk), .rst(b_rst), .cc_rx(cc_en ? cc_tx : 1'b1), .mute(1'b0),
        .bit_valid(b_valid), .bit_val(b_val), .idle(b_idle), .quiet(b_quiet));
    always @(posedge clk) if (t_next) n_tx = n_tx + 1;
    // Record what comes back. The line leaving idle adds a stray leading bit
    // (the real framer skips it while hunting for SOP), so the check below
    // looks for the pattern at a small offset.
    reg rxb [0:511];
    always @(posedge clk) if (b_valid && cc_en) begin
        if (n_rx < 512) rxb[n_rx] = b_val;
        n_rx = n_rx + 1;
    end
    integer off, best, bad, j;

    integer k;
    initial begin
        // CRC-32 test vector
        @(negedge clk) c_init = 1'b1;
        @(negedge clk) c_init = 1'b0;
        crc_byte("1"); crc_byte("2"); crc_byte("3"); crc_byte("4"); crc_byte("5");
        crc_byte("6"); crc_byte("7"); crc_byte("8"); crc_byte("9");
        if (c_out !== 32'hCBF43926) begin errors = errors + 1; $display("FAIL crc32 %08h", c_out); end
        else $display("ok   crc32(\"123456789\") = %08h", c_out);
        // append the CRC (LSB first): the register must show the residual
        crc_byte(8'h26); crc_byte(8'h39); crc_byte(8'hF4); crc_byte(8'hCB);
        if (!c_ok) begin errors = errors + 1; $display("FAIL crc32 residual"); end
        else $display("ok   crc32 residual after data + CRC");

        // 4b5b round trip and K-codes
        for (k = 0; k < 16; k = k + 1) begin
            e_d = k; #1;
            if (!d_v || d_d !== k[3:0]) begin errors = errors + 1; $display("FAIL 4b5b %h", k); end
        end
        $display("ok   4b5b round trip, 16 nibbles");
        k_s = 5'h18; #1; if (k_v) begin errors = errors + 1; $display("FAIL Sync-1 decoded as data"); end
        k_s = 5'h0D; #1; if (k_v) begin errors = errors + 1; $display("FAIL EOP decoded as data"); end
        $display("ok   K-codes are not data");

        // BMC loopback
        for (k = 0; k < 8; k = k + 1) pattern[32*k +: 32] = $random;
        pattern[0] = 1'b0;                     // like the preamble's first bit
        repeat (3) @(negedge clk);
        b_rst = 1'b0;
        @(negedge clk) t_start = 1'b1;
        @(negedge clk) t_start = 1'b0;
        fork : w
            begin wait (t_done); disable w; end
            begin repeat (20000) @(posedge clk); $display("FAIL BMC loopback timed out"); errors = errors + 1; disable w; end
        join
        repeat (20) @(posedge clk);
        best = 999;
        for (off = 0; off < 4; off = off + 1) begin
            bad = 0;
            for (j = 1; j < 200; j = j + 1) if (rxb[j + off] !== pattern[j]) bad = bad + 1;
            if (bad < best) best = bad;
        end
        if (best != 0) begin
            errors = errors + 1;
            $display("FAIL BMC loopback: %0d bits back, %0d wrong at best alignment", n_rx, best);
        end else $display("ok   BMC loopback: 199 bits back unchanged (%0d with lead-in)", n_rx);

        if (errors == 0) $display("\nPASS: unit tests");
        else             $display("\nFAILED: %0d unit test(s)", errors);
        $finish;
    end

endmodule
