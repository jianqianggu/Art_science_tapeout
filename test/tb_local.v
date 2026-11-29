`default_nettype none
`timescale 1ns / 1ps
// tb_local.v - drives tb.v without cocotb (plain Icarus run), RTL only.
//   cd test && iverilog -g2012 -o sim_local -s tb_local -s tb tb_local.v tb.v fusb302_model.v ../src/*.v
//   vvp sim_local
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
                7'b1101111: c = "9";  7'b1110111: c = "A";  7'b1111100: c = "b";
                7'b0111001: c = "C";  7'b1011110: c = "d";  7'b1000000: c = "-";
                7'b1111001: c = "E";  7'b0000000: c = " ";
                default:    c = "?";
            endcase
            show = {c, u[7] ? "." : " "};
        end
    endfunction

    // uio_out: [4] OUT_EN, [5] FULL_5A, [6] ATTACHED, [7] LOAD_STANDBY
    task check;
        input [8*44-1:0] what;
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
        input [8*44-1:0] what;
        input integer    got;
        input integer    want;
        begin
            if (got !== want) begin
                errors = errors + 1;
                $display("FAIL %0s: %0h (want %0h)", what, got, want);
            end else
                $display("ok   %0s: %0h", what, got);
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

    // unplug for 50 ms, plug back into a freshly started charger
    task replug;
        begin
            tb.phy.vbus = 1'b0; wait_ms(50);
            tb.phy.vbus = 1'b1;
            tb.phy.charger_hard_reset(1'b1);
        end
    endtask

    integer k, n0, n1;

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
        check("5 V before any contract", "- ", 1'b0, 1'b0);

        // ---- SPR 5 V -> EPR Mode -> EPR caps (2 chunks) -> 15.0 V 5 A ----
        wait_ms(185);
        check("SPR 5 V contract, entering EPR", "- ", 1'b0, 1'b0);
        expect_int("SPR Request 5 V, EPR capable", tb.phy.last_rdo, 32'h10419064);
        wait_ms(200);
        check("EPR AVS 15.0 V 5 A", "0 ", 1'b1, 1'b1);
        expect_int("EPR_Mode Enter sent", tb.phy.n_enter, 1);
        expect_int("Chunk Requests sent", tb.phy.n_crq, 1);
        expect_int("EPR_Request 15.0 V 5 A", tb.phy.last_rdo, 32'h9044B064);

        // ---- keep-alive while idle ----
        n0 = tb.phy.n_ka;
        wait_ms(2000);
        if (tb.phy.n_ka - n0 < 5) begin errors = errors + 1; $display("FAIL only %0d EPR_KeepAlive in 2 s", tb.phy.n_ka - n0); end
        else $display("ok   %0d EPR_KeepAlive in 2 s", tb.phy.n_ka - n0);
        expect_int("charger keep-alive timeouts", tb.phy.n_ka_timeout, 0);
        check("still at 15.0 V", "0 ", 1'b1, 1'b1);

        // ---- buttons ----
        press(0);
        check("up -> 15.5 V", "0.", 1'b1, 1'b1);
        expect_int("15.5 V EPR_Request", tb.phy.last_rdo, 32'h9044D864);
        press(1); press(1);
        check("down x2 -> 15.0 V (floor)", "0 ", 1'b1, 1'b1);
        for (k = 0; k < 20; k = k + 1) press(0);
        check("up x20 -> 25.0 V", "A ", 1'b1, 1'b1);
        expect_int("25.0 V EPR_Request", tb.phy.last_rdo, 32'h9047D064);
        for (k = 0; k < 8; k = k + 1) press(0);
        check("up x8 -> 28.0 V (ceiling)", "d ", 1'b1, 1'b1);
        expect_int("28.0 V EPR_Request", tb.phy.last_rdo, 32'h9048C064);
        press(1);
        check("down -> 27.5 V", "C.", 1'b1, 1'b1);
        expect_int("charger keep-alive timeouts", tb.phy.n_ka_timeout, 0);

        // ---- eFuse fault ----
        tb.fault_n = 1'b0; wait_ms(2); tb.fault_n = 1'b1; wait_ms(2);
        check("FAULT_N low -> E, output off", "E ", 1'b1, 1'b0);

        // ---- charger sends a VDM, EPR_Get_Sink_Cap, Get_Sink_Cap, a GoodCRC ----
        n0 = tb.phy.n_ns;
        tb.phy.rx_packet(5'h0F, 3'd1, 32'hFF00_8001, 0, 0, 0, 0);
        wait_ms(5);
        expect_int("VDM answered Not_Supported", tb.phy.n_ns, n0 + 1);
        tb.phy.rx_header(1'b1, 5'h10, 3'd1);                      // Extended_Control
        tb.phy.rx_push(8'h02); tb.phy.rx_push(8'h80); tb.phy.rx_push(8'h02); tb.phy.rx_push(8'h00);
        tb.phy.rx_crc;
        wait_ms(5);
        expect_int("EPR_Get_Sink_Cap answered Not_Supported", tb.phy.n_ns, n0 + 2);
        n1 = tb.phy.n_snk;
        tb.phy.rx_packet(5'h08, 3'd0, 0, 0, 0, 0, 0);
        wait_ms(5);
        expect_int("Get_Sink_Cap answered", tb.phy.n_snk, n1 + 1);
        tb.phy.rx_packet(5'h01, 3'd0, 0, 0, 0, 0, 0);
        wait_ms(5);
        expect_int("GoodCRC ignored", tb.phy.n_ns, n0 + 2);

        // ---- unplug: fault clears; replug, charger idle -> sink Hard Reset ----
        tb.phy.vbus = 1'b0; wait_ms(50);
        check("unplugged", "  ", 1'b0, 1'b0);
        n0 = tb.phy.n_hr_sent;
        tb.phy.vbus = 1'b1;
        wait_ms(1500);
        expect_int("sink Hard Reset after no caps", tb.phy.n_hr_sent, n0 + 1);
        check("renegotiated after replug", "0 ", 1'b1, 1'b1);

        // ---- an EPR_Request the charger never acknowledges -> Hard Reset ----
        tb.phy.fail_tx = 1'b1;
        press(0);
        wait_ms(900);
        expect_int("Hard Reset after RETRYFAIL", tb.phy.n_hr_sent, n0 + 2);
        check("recovered after RETRYFAIL", "0 ", 1'b1, 1'b1);

        // ---- charger-initiated Hard Reset ----
        press(0); press(0);
        check("at 16.0 V", "1 ", 1'b1, 1'b1);
        tb.phy.charger_hard_reset(1'b0);
        wait_ms(900);
        check("recovered after charger Hard Reset", "0 ", 1'b1, 1'b1);

        // ---- cable not EPR capable: Enter Failed -> stay on 5 V ----
        tb.phy.epr_fail = 1'b1;
        n0 = tb.phy.n_ereq;
        n1 = tb.phy.n_enter;
        replug;
        wait_ms(1500);
        check("EPR refused -> 5 V only", "- ", 1'b0, 1'b0);
        expect_int("no EPR_Request", tb.phy.n_ereq, n0);
        expect_int("EPR_Mode tried once", tb.phy.n_enter, n1 + 1);
        tb.phy.epr_fail = 1'b0;

        // ---- 36 V fixed too: EPR AVS at position 10; 100 W -> 3 A ----
        tb.phy.add36   = 1'b1;
        tb.phy.avs_pdo = 32'hD2309664;      // EPR AVS 15-28 V, 100 W
        replug;
        wait_ms(600);
        check("100 W EPR AVS, 15.0 V 3 A", "0 ", 1'b0, 1'b1);
        expect_int("EPR_Request position 10, 3 A", tb.phy.last_rdo, 32'hA044B03C);
        tb.phy.add36   = 1'b0;
        tb.phy.avs_pdo = 32'hD230968C;

        // ---- other plug orientation ----
        tb.phy.vbus = 1'b0; wait_ms(20);
        tb.cc1_active = 1'b0;
        tb.phy.vbus = 1'b1;
        tb.phy.charger_hard_reset(1'b1);
        wait_ms(600);
        check("CC2 orientation", "0 ", 1'b1, 1'b1);

        expect_int("charger keep-alive timeouts", tb.phy.n_ka_timeout, 0);
        expect_int("model protocol errors", tb.phy.errors, 0);
        if (errors == 0) $display("\nPASS: all checks passed");
        else             $display("\nFAILED: %0d check(s)", errors);
        $finish;
    end

endmodule
