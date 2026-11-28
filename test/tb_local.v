`default_nettype none
`timescale 1ns / 1ps
// tb_local.v - drives tb.v without cocotb (plain Icarus run), RTL only.
//   cd test && iverilog -g2012 -o sim_local -s tb_local -s tb tb_local.v tb.v pd_source_bmc.v \
//       fake_source.v ../src/*.v && vvp sim_local
module tb_local;

    localparam integer MS = 3000;          // tb.v RTL clock is 3 MHz

    initial begin
        tb.clk = 1'b0;
        forever #166.667 tb.clk = ~tb.clk;
    end

    integer errors = 0;

    task wait_ms; input integer n; begin repeat (n * MS) @(posedge tb.clk); end endtask

    function [15:0] show;
        input [7:0] u;
        reg [7:0] c;
        begin
            case (u[6:0])
                7'b0111111: c = "0";  7'b0000110: c = "1";  7'b1011011: c = "2";
                7'b1001111: c = "3";  7'b1100110: c = "4";  7'b1101101: c = "5";
                7'b1111101: c = "6";  7'b0000111: c = "7";  7'b1111111: c = "8";
                7'b1101111: c = "9";  7'b1110001: c = "F";  7'b1000000: c = "-";
                7'b1111001: c = "E";  7'b0000000: c = " ";
                default:    c = "?";
            endcase
            show = {c, u[7] ? "." : " "};
        end
    endfunction

    // full = uio_out[4] FULL_3A, out_en = uio_out[3]
    task check;
        input [8*40-1:0] what;
        input [15:0]     disp;
        input            full;
        input            out_en;
        reg              f;
        begin
            f = tb.uio_out[4];
            if (show(tb.uo_out) !== disp || f !== full || tb.uio_out[3] !== out_en) begin
                errors = errors + 1;
                $display("FAIL %0s: display '%s' full=%b out_en=%b (want '%s' %b %b)",
                         what, show(tb.uo_out), f, tb.uio_out[3], disp, full, out_en);
            end else
                $display("ok   %0s: display '%s' full=%b out_en=%b", what, show(tb.uo_out), full, out_en);
        end
    endtask

    task expect_int;
        input [8*40-1:0] what;
        input integer    got;
        input integer    want;
        begin
            if (got !== want) begin
                errors = errors + 1;
                $display("FAIL %0s: %0d (want %0d)", what, got, want);
            end else
                $display("ok   %0s: %0d", what, got);
        end
    endtask

    task press;
        input integer b;
        begin
            tb.ui_in[b] = 1'b1; wait_ms(40);
            tb.ui_in[b] = 1'b0; wait_ms(40);
            wait_ms(80);
        end
    endtask

    integer k, n0;

    initial begin
        tb.ena = 1'b1;
        tb.ui_in = 8'd0;
        tb.rst_n = 1'b0;
        repeat (10) @(posedge tb.clk);
        tb.rst_n = 1'b1;

        // ---- attach: VBUS + Rp on CC1 for 20 ms ----
        wait_ms(30);
        if (tb.uio_out[5] !== 1'b1) begin errors = errors + 1; $display("FAIL not attached after 30 ms"); end
        else $display("ok   attached (CC1)");
        check("5 V default contract", "- ", 1'b0, 1'b0);

        // ---- caps at ~150 ms -> 10 V 2.65 A CM=1 -> Get_Sink_Cap -> 3 A ----
        wait_ms(170);
        check("10.0 V, 2.65 A, CM=1", "0 ", 1'b0, 1'b0);
        expect_int("first Request", tb.src.last_rdo, 32'h54032035);
        wait_ms(400);
        check("charger re-offered 3 A", "0 ", 1'b1, 1'b1);
        expect_int("Requests sent", tb.src.n_req, 2);
        expect_int("Sink_Capabilities sent", tb.src.n_snk, 1);
        expect_int("3 A Request", tb.src.last_rdo, 32'h5003203C);

        // ---- buttons ----
        press(0);
        check("up -> 10.5 V", "0.", 1'b1, 1'b1);
        expect_int("10.5 V Request", tb.src.last_rdo, 32'h5003483C);
        for (k = 0; k < 21; k = k + 1) press(0);
        check("up x21 -> 20.0 V", "F ", 1'b1, 1'b1);
        press(1);
        check("down -> 19.5 V", "9.", 1'b1, 1'b1);

        // ---- eFuse fault ----
        tb.fault_n = 1'b0; wait_ms(2); tb.fault_n = 1'b1; wait_ms(2);
        check("FAULT_N low -> E, output off", "E ", 1'b1, 1'b0);

        // ---- charger sends a VDM and a Soft_Reset ----
        n0 = tb.src.n_ns;
        tb.src.q_push(5'h0F, 3'd1, 32'hFF00_8001);
        wait_ms(10);
        expect_int("VDM answered Not_Supported", tb.src.n_ns, n0 + 1);
        n0 = tb.src.n_acc;
        tb.src.exp_id = 0;                         // sink restarts MessageID after Soft_Reset
        tb.src.q_push(5'h0D, 3'd0, 32'd0);
        wait_ms(10);
        expect_int("Soft_Reset answered Accept", tb.src.n_acc, n0 + 1);
        expect_int("Accept MessageID", tb.src.last_tx_id, 0);

        // ---- unplug: fault clears; replug: charger idle -> sink Hard Reset ----
        tb.src.vbus = 1'b0; wait_ms(50);
        check("unplugged", "  ", 1'b0, 1'b0);
        tb.src.exp_id = 0;
        tb.src.vbus = 1'b1;
        wait_ms(1500);
        expect_int("sink Hard Reset after no caps", tb.src.n_hr_rx, 1);
        check("renegotiated after replug", "0 ", 1'b1, 1'b1);

        // ---- the charger ignores a Request (no GoodCRC) -> retries -> Hard Reset ----
        tb.src.drop_gc = 1'b1;
        press(0);
        wait_ms(1000);
        check("lost message retried -> 10.5 V", "0.", 1'b1, 1'b1);

        // ---- charger-initiated Hard Reset ----
        press(0); press(0);
        check("at 11.5 V", "1.", 1'b1, 1'b1);
        tb.src.tb_hard_reset;
        wait_ms(900);
        check("recovered after charger Hard Reset", "0 ", 1'b1, 1'b1);

        // ---- other plug orientation ----
        tb.src.vbus = 1'b0; wait_ms(20);
        tb.cc1_active = 1'b0;
        tb.src.charger_hard_reset;
        wait_ms(1200);
        check("CC2 orientation", "0 ", 1'b1, 1'b1);

        $display("max chip GoodCRC turnaround: %0.1f us (limit 195)", tb.src.max_gc_us);
        expect_int("charger model errors", tb.src.errors, 0);
        if (errors == 0) $display("\nPASS: all checks passed");
        else             $display("\nFAILED: %0d check(s)", errors);
        $finish;
    end

endmodule
