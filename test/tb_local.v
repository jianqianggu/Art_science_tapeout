`default_nettype none
`timescale 1ns / 1ps
// tb_local.v - drives tb.v without cocotb (plain Icarus run), RTL only.
//   cd test && iverilog -g2012 -o sim_local -I ../src tb_local.v tb.v fusb302_model.v fake_source.v \
//       ../src/tt_um_jianqianggu_avs_sink.v ../src/avs_sink_fsm.v ../src/fusb302_ctrl.v \
//       ../src/i2c_master.v ../src/vdisp_1digit.v && vvp sim_local
module tb_local;

    localparam integer MS = 1000;          // tb.v RTL clock is 1 MHz

    initial begin
        tb.clk = 1'b0;
        forever #500 tb.clk = ~tb.clk;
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
                7'b1101111: c = "9";  7'b1100111: c = "q";  7'b1110001: c = "F";  7'b1000000: c = "-";
                7'b1111001: c = "E";  7'b0000000: c = " ";
                default:    c = "?";
            endcase
            show = {c, u[7] ? "." : " "};
        end
    endfunction

    // uio_out: [4] OUT_EN, [5] FULL_3A, [6] ATTACHED, [7] LOAD_STANDBY
    task check;
        input [8*40-1:0] what;
        input [15:0]     disp;
        input            full;
        input            out_en;
        begin
            if (show(tb.uo_out) !== disp || tb.uio_out[5] !== full || tb.uio_out[4] !== out_en) begin
                errors = errors + 1;
                $display("FAIL %0s: display '%s' full=%b out_en=%b (want '%s' %b %b)",
                         what, show(tb.uo_out), tb.uio_out[5], tb.uio_out[4], disp, full, out_en);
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

        // ---- attach: reset FUSB302B, find CC1, configure ----
        wait_ms(15);
        if (tb.uio_out[6] !== 1'b1) begin errors = errors + 1; $display("FAIL not attached after 15 ms"); end
        else $display("ok   attached (CC1)");
        check("5 V default contract", "- ", 1'b0, 1'b0);

        // ---- caps at ~150 ms -> 10 V 2.65 A CM=1 -> Get_Sink_Cap -> 3 A ----
        wait_ms(185);
        check("9.0 V, 2.0 A, CM=1", "q ", 1'b0, 1'b0);
        expect_int("first Request", tb.phy.last_rdo, 32'h5402D028);
        wait_ms(400);
        check("charger re-offered 3 A", "q ", 1'b1, 1'b1);
        expect_int("Requests sent", tb.phy.n_req, 2);
        expect_int("Sink_Capabilities sent", tb.phy.n_snk, 1);
        expect_int("3 A Request", tb.phy.last_rdo, 32'h5002D03C);

        // ---- buttons ----
        press(0);
        check("up -> 9.5 V", "q.", 1'b1, 1'b1);
        expect_int("9.5 V Request", tb.phy.last_rdo, 32'h5002F83C);
        press(0);
        check("up -> 10.0 V", "0 ", 1'b1, 1'b1);
        expect_int("10.0 V Request", tb.phy.last_rdo, 32'h5003203C);
        for (k = 0; k < 21; k = k + 1) press(0);
        check("up x21 -> 20.0 V", "F ", 1'b1, 1'b1);
        press(1);
        check("down -> 19.5 V", "9.", 1'b1, 1'b1);
        press(1);
        check("down -> 19.0 V", "9 ", 1'b1, 1'b1);

        // ---- eFuse fault ----
        tb.fault_n = 1'b0; wait_ms(2); tb.fault_n = 1'b1; wait_ms(2);
        check("FAULT_N low -> E, output off", "E ", 1'b1, 1'b0);

        // ---- charger sends a VDM, a GoodCRC and a Soft_Reset ----
        n0 = tb.phy.n_ns;
        tb.phy.rx_packet(5'h0F, 3'd1, 32'hFF00_8001, 0, 0, 0, 0);
        wait_ms(5);
        expect_int("VDM answered Not_Supported", tb.phy.n_ns, n0 + 1);
        tb.phy.rx_packet(5'h01, 3'd0, 0, 0, 0, 0, 0);
        wait_ms(5);
        expect_int("GoodCRC ignored", tb.phy.n_ns, n0 + 1);
        n0 = tb.phy.n_acc;
        tb.phy.exp_id = 0;
        tb.phy.rx_packet(5'h0D, 3'd0, 0, 0, 0, 0, 0);
        wait_ms(5);
        expect_int("Soft_Reset answered Accept", tb.phy.n_acc, n0 + 1);
        expect_int("Accept MessageID", tb.phy.last_tx_id, 0);

        // ---- unplug: fault clears; replug: charger idle -> sink Hard Reset ----
        tb.phy.vbus = 1'b0; wait_ms(50);
        check("unplugged", "  ", 1'b0, 1'b0);
        tb.phy.vbus = 1'b1;
        wait_ms(1500);
        expect_int("sink Hard Reset after no caps", tb.phy.n_hr_sent, 1);
        check("renegotiated after replug", "q ", 1'b1, 1'b1);

        // ---- a Request the charger never acknowledges -> Hard Reset ----
        tb.phy.fail_tx = 1'b1;
        press(0);
        wait_ms(900);
        expect_int("Hard Reset after RETRYFAIL", tb.phy.n_hr_sent, 2);
        check("recovered after RETRYFAIL", "q ", 1'b1, 1'b1);

        // ---- charger-initiated Hard Reset ----
        press(0); press(0);
        check("at 10.0 V", "0 ", 1'b1, 1'b1);
        tb.phy.charger_hard_reset(1'b0);
        wait_ms(900);
        check("recovered after charger Hard Reset", "q ", 1'b1, 1'b1);

        // ---- other plug orientation ----
        tb.phy.vbus = 1'b0; wait_ms(20);
        tb.cc1_active = 1'b0;
        tb.phy.charger_hard_reset(1'b1);
        wait_ms(1200);
        check("CC2 orientation", "q ", 1'b1, 1'b1);

        expect_int("model protocol errors", tb.phy.errors, 0);
        if (errors == 0) $display("\nPASS: all checks passed");
        else             $display("\nFAILED: %0d check(s)", errors);
        $finish;
    end

endmodule
