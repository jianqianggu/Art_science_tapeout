`default_nettype none
`timescale 1ns / 1ps
// pd_source_bmc.v - TESTBENCH ONLY. A USB PD charger on the CC wire, written
// independently of src/pd_phy.v so that encoding mistakes are not shared:
//   * transmits real-time BMC (UI_NS per bit) with preamble, SOP, 4b5b,
//     byte-wise CRC-32 (standard 0xEDB88320 table-less loop), EOP,
//   * receives the chip's frames by timing its edges ($realtime) and decodes
//     them after the chip releases the line,
//   * answers the chip's messages with GoodCRC, waits for the chip's GoodCRC
//     on its own messages (tReceive 1.1 ms, 2 retries),
//   * checks the chip: header fields, MessageID sequence, GoodCRC within
//     tTransmit (195 us), driver enabled only on the active CC, no collisions.
// The charger's policy is fake_source.v, connected through the src_* / ev_* ports.

module pd_source_bmc #(
    parameter real UI_NS = 3333.0
)(
    input  wire        clk,
    // chip side
    input  wire        cc_tx,
    input  wire        cc1_tx_en,
    input  wire        cc2_tx_en,
    output wire        cc1_rx,
    output wire        cc2_rx,
    output wire        vbus_det,
    input  wire        cc1_active,
    // charger policy (fake_source)
    output reg         src_rst,
    output reg  [31:0] src_rdo,
    output reg         src_rdo_send,
    output reg         src_snk_caps,
    output reg  [31:0] src_snk_avs,
    input  wire        ev_caps,
    input  wire        ev_accept,
    input  wire        ev_reject,
    input  wire        ev_ps_rdy,
    input  wire        ev_get_sink_cap,
    input  wire [6:0]  caps_i15,           // 50 mA units
    input  wire [6:0]  caps_i20
);

    // ------------------------------------------------------------------
    // Visible state
    // ------------------------------------------------------------------
    reg        vbus    = 1'b1;
    reg        verbose = 1'b0;
    reg        drop_gc = 1'b0;            // ignore the chip's next message (no GoodCRC)
    integer    errors = 0;
    integer    n_req = 0, n_snk = 0, n_acc = 0, n_ns = 0, n_hr_rx = 0, n_gc_rx = 0;
    reg [31:0] last_rdo = 0;
    reg [2:0]  last_tx_id = 0;
    integer    exp_id = 0;
    real       max_gc_us = 0.0;

    // ------------------------------------------------------------------
    // CC line
    // ------------------------------------------------------------------
    reg  s_en = 1'b0, s_v = 1'b0;
    wire chip_on = cc1_active ? cc1_tx_en : cc2_tx_en;
    wire line    = chip_on ? cc_tx : s_en ? s_v : 1'b1;    // idle: Rp pulls it high
    assign cc1_rx   = cc1_active ? line : 1'b0;
    assign cc2_rx   = cc1_active ? 1'b0 : line;
    assign vbus_det = vbus;

    always @(posedge clk) begin
        if ((cc1_active ? cc2_tx_en : cc1_tx_en) === 1'b1) begin
            errors = errors + 1;
            $display("%0t SRC FAIL: chip drives the inactive CC line", $time);
        end
    end
    always @(posedge chip_on) if (s_en) begin
        errors = errors + 1;
        $display("%0t SRC FAIL: collision, chip started driving while the charger was", $time);
    end

    // ------------------------------------------------------------------
    // Encoding helpers
    // ------------------------------------------------------------------
    function [4:0] enc;
        input [3:0] n;
        reg [4:0] t [0:15];
        begin
            t[0] = 5'b11110; t[1] = 5'b01001; t[2] = 5'b10100; t[3] = 5'b10101;
            t[4] = 5'b01010; t[5] = 5'b01011; t[6] = 5'b01110; t[7] = 5'b01111;
            t[8] = 5'b10010; t[9] = 5'b10011; t[10] = 5'b10110; t[11] = 5'b10111;
            t[12] = 5'b11010; t[13] = 5'b11011; t[14] = 5'b11100; t[15] = 5'b11101;
            enc = t[n];
        end
    endfunction

    function integer decn;                 // nibble, or -1
        input [4:0] s;
        integer k;
        begin
            decn = -1;
            for (k = 0; k < 16; k = k + 1) if (enc(k) == s) decn = k;
        end
    endfunction

    reg [7:0] cbuf [0:63];
    function [31:0] crc32;                 // standard CRC-32 of cbuf[0..n-1]
        input integer n;
        integer i, b;
        reg [31:0] c;
        begin
            c = 32'hFFFFFFFF;
            for (i = 0; i < n; i = i + 1) begin
                c = c ^ cbuf[i];
                for (b = 0; b < 8; b = b + 1) c = c[0] ? (c >> 1) ^ 32'hEDB88320 : (c >> 1);
            end
            crc32 = ~c;
        end
    endfunction

    // Self-check of the CRC routine: "123456789" -> CBF43926
    initial begin
        cbuf[0] = "1"; cbuf[1] = "2"; cbuf[2] = "3"; cbuf[3] = "4"; cbuf[4] = "5";
        cbuf[5] = "6"; cbuf[6] = "7"; cbuf[7] = "8"; cbuf[8] = "9";
        if (crc32(9) != 32'hCBF43926) begin
            errors = errors + 1;
            $display("SRC FAIL: CRC-32 self-check %08h", crc32(9));
        end
    end

    // ------------------------------------------------------------------
    // Transmit a frame (s_en / s_v with real delays)
    // ------------------------------------------------------------------
    reg     tbits [0:1023];
    integer tn;
    reg     tx_busy = 1'b0;
    real    t_rx_end = 0.0;                // when the chip's last frame ended

    task tb_push_sym; input [4:0] s; integer k; begin for (k = 0; k < 5; k = k + 1) begin tbits[tn] = s[k]; tn = tn + 1; end end endtask

    task bmc_send;
        integer k;
        begin
            tx_busy = 1'b1;
            s_v = 1'b0; s_en = 1'b1;
            #(UI_NS / 2.0);
            for (k = 0; k < tn; k = k + 1) begin
                s_v = ~s_v;                                   // start-of-bit edge
                #(UI_NS / 2.0);
                if (tbits[k]) s_v = ~s_v;
                #(UI_NS / 2.0);
            end
            s_v = ~s_v;                                       // trailing edge
            if (s_v) begin #(UI_NS); s_v = 1'b0; end
            #(1500.0);                                        // tHoldLowBMC
            s_en = 1'b0;
            tx_busy = 1'b0;
        end
    endtask

    // Packet: header + ndo words in cbuf[0..], computed CRC appended
    task send_packet;
        input [15:0] h;
        input [2:0]  ndo;
        input [31:0] d0, d1, d2, d3, d4;
        integer n, k;
        reg [31:0] dw, c;
        begin
            cbuf[0] = h[7:0]; cbuf[1] = h[15:8];
            n = 2;
            for (k = 0; k < ndo; k = k + 1) begin
                dw = (k == 0) ? d0 : (k == 1) ? d1 : (k == 2) ? d2 : (k == 3) ? d3 : d4;
                cbuf[n] = dw[7:0]; cbuf[n+1] = dw[15:8]; cbuf[n+2] = dw[23:16]; cbuf[n+3] = dw[31:24];
                n = n + 4;
            end
            c = crc32(n);
            cbuf[n] = c[7:0]; cbuf[n+1] = c[15:8]; cbuf[n+2] = c[23:16]; cbuf[n+3] = c[31:24];
            n = n + 4;
            tn = 0;
            for (k = 0; k < 64; k = k + 1) begin tbits[tn] = k[0]; tn = tn + 1; end    // preamble
            tb_push_sym(5'b11000); tb_push_sym(5'b11000); tb_push_sym(5'b11000); tb_push_sym(5'b10001);
            for (k = 0; k < n; k = k + 1) begin
                tb_push_sym(enc(cbuf[k][3:0]));
                tb_push_sym(enc(cbuf[k][7:4]));
            end
            tb_push_sym(5'b01101);                                                 // EOP
            if (verbose) $display("%0t SRC tx: hdr %04h ndo %0d", $time, h, ndo);
            bmc_send;
        end
    endtask

    task send_hard_reset;
        integer k;
        begin
            tn = 0;
            for (k = 0; k < 64; k = k + 1) begin tbits[tn] = k[0]; tn = tn + 1; end
            tb_push_sym(5'b00111); tb_push_sym(5'b00111); tb_push_sym(5'b00111); tb_push_sym(5'b11001);
            bmc_send;
        end
    endtask

    // ------------------------------------------------------------------
    // Receive the chip's frames: record edges while it drives
    // ------------------------------------------------------------------
    real    et [0:2047];
    integer en = 0;
    real    t_chip_start;

    always @(posedge chip_on) begin
        en = 0;
        t_chip_start = $realtime;
    end
    always @(cc_tx) if (chip_on) begin
        if (en < 2048) begin et[en] = $realtime; en = en + 1; end
    end

    reg     rbits [0:1023];
    integer rn;
    reg     got_gc = 1'b0;
    reg [2:0] got_gc_id;
    reg     gc_due = 1'b0;
    reg [2:0] gc_id_due;

    // Toggle requests to the clocked policy (race free)
    reg t_rdo = 0, t_snk = 0, t_rst = 0, a_rdo = 0, a_snk = 0, a_rst = 0;
    always @(posedge clk) begin
        src_rdo_send <= (t_rdo != a_rdo); a_rdo <= t_rdo;
        src_snk_caps <= (t_snk != a_snk); a_snk <= t_snk;
        src_rst      <= (t_rst != a_rst); a_rst <= t_rst;
    end
    initial begin src_rdo_send = 0; src_snk_caps = 0; src_rst = 0; src_rdo = 0; src_snk_avs = 0; end

    integer src_id = 0;
    integer mq_n = 0;

    // VBUS: off 5..35 ms after a Hard Reset
    task vbus_cycle;
        begin
            fork : vb
                begin #(5_000_000); vbus = 1'b0; #(30_000_000); vbus = 1'b1; end
            join_none
        end
    endtask

    task charger_hard_reset;               // charger-side restart (policy + VBUS)
        begin
            mq_n = 0; src_id = 0; exp_id = 0;
            t_rst = ~t_rst;
            vbus_cycle;
        end
    endtask

    task tb_hard_reset;                     // the TB makes the charger send Hard Reset
        begin
            wait (!tx_busy && !chip_on);
            send_hard_reset;
            charger_hard_reset;
        end
    endtask

    always @(negedge chip_on) begin : decode
        integer i, k, n, start, s, nb, sym;
        real    d, ui;
        reg     pend;
        reg [19:0] w;
        reg [15:0] h;
        reg [31:0] c, d0, d1;
        integer nib, lo;
        t_rx_end = $realtime;
        if (verbose) $display("%0t SRC rx frame: %0d edges", $time, en);
        ui = UI_NS;
        // edges -> bits
        rn = 0; pend = 1'b0;
        for (i = 1; i < en; i = i + 1) begin
            d = et[i] - et[i-1];
            if (d < 0.75 * ui) begin
                if (pend) begin rbits[rn] = 1'b1; rn = rn + 1; pend = 1'b0; end
                else pend = 1'b1;
            end else begin
                rbits[rn] = 1'b0; rn = rn + 1; pend = 1'b0;
            end
        end
        // find SOP or Hard Reset
        start = -1; w = 0;
        for (i = 0; i < rn && start < 0; i = i + 1) begin
            w = {rbits[i], w[19:1]};
            if (i >= 19 && w == {5'b10001, 5'b11000, 5'b11000, 5'b11000}) start = i + 1;
            if (i >= 19 && w == {5'b11001, 5'b00111, 5'b00111, 5'b00111}) begin
                n_hr_rx = n_hr_rx + 1;
                if (verbose) $display("%0t SRC rx: Hard Reset from chip", $time);
                charger_hard_reset;
                start = -2;
            end
        end
        if (start == -1) begin
            errors = errors + 1;
            $display("%0t SRC FAIL: no SOP in chip frame (%0d bits)", $time, rn);
        end else if (start >= 0) begin
            // symbols -> bytes until EOP
            nb = 0; lo = -1; s = start;
            while (s + 5 <= rn) begin
                sym = {rbits[s+4], rbits[s+3], rbits[s+2], rbits[s+1], rbits[s]};
                s = s + 5;
                if (sym == 5'b01101) s = rn + 100;           // EOP
                else begin
                    nib = decn(sym);
                    if (nib < 0) begin
                        errors = errors + 1;
                        $display("%0t SRC FAIL: bad 4b5b symbol %b", $time, sym[4:0]);
                        s = rn + 200;
                    end else if (lo < 0) lo = nib;
                    else begin cbuf[nb] = {nib[3:0], lo[3:0]}; nb = nb + 1; lo = -1; end
                end
            end
            if (s != rn + 100 || nb < 6) begin
                errors = errors + 1;
                $display("%0t SRC FAIL: frame without EOP or too short (%0d bytes)", $time, nb);
            end else begin
                c = crc32(nb - 4);
                if (c != {cbuf[nb-1], cbuf[nb-2], cbuf[nb-3], cbuf[nb-4]}) begin
                    errors = errors + 1;
                    $display("%0t SRC FAIL: CRC %08h, frame has %02h%02h%02h%02h", $time, c,
                             cbuf[nb-1], cbuf[nb-2], cbuf[nb-3], cbuf[nb-4]);
                end else begin
                    h  = {cbuf[1], cbuf[0]};
                    d0 = {cbuf[5], cbuf[4], cbuf[3], cbuf[2]};
                    d1 = {cbuf[9], cbuf[8], cbuf[7], cbuf[6]};
                    if (verbose) $display("%0t SRC rx: hdr %04h d0 %08h", $time, h, d0);
                    if (h[7:6] != 2'b10 || h[8] || h[5] || nb != 6 + 4 * h[14:12]) begin
                        errors = errors + 1;
                        $display("%0t SRC FAIL: chip header %04h", $time, h);
                    end
                    if (h[14:12] == 0 && h[4:0] == 5'h01) begin   // GoodCRC from the chip
                        n_gc_rx = n_gc_rx + 1;
                        got_gc = 1'b1; got_gc_id = h[11:9];
                        d = ($realtime - t_chip_start) / 1000.0;
                    end else if (drop_gc) begin
                        drop_gc = 1'b0;                          // pretend it was lost
                    end else begin
                        if (h[11:9] != exp_id[2:0]) begin
                            errors = errors + 1;
                            $display("%0t SRC FAIL: chip MessageID %0d, expected %0d", $time, h[11:9], exp_id);
                        end
                        // repeated (retried) message: acknowledge again, act once
                        if (h[11:9] == exp_id[2:0]) begin
                            exp_id = exp_id + 1;
                            last_tx_id = h[11:9];
                            if (h[14:12] == 1 && h[4:0] == 5'h02) begin
                                n_req = n_req + 1; last_rdo = d0; src_rdo = d0; t_rdo = ~t_rdo;
                            end else if (h[14:12] == 2 && h[4:0] == 5'h04) begin
                                n_snk = n_snk + 1; src_snk_avs = d1; t_snk = ~t_snk;
                                if (d0 != 32'h1001912C || d1 != 32'hE004B12C) begin
                                    errors = errors + 1;
                                    $display("%0t SRC FAIL: Sink_Capabilities %08h %08h", $time, d0, d1);
                                end
                            end else if (h[14:12] == 0 && h[4:0] == 5'h03) n_acc = n_acc + 1;
                            else if (h[14:12] == 0 && h[4:0] == 5'h10)  n_ns  = n_ns + 1;
                        end
                        gc_due = 1'b1; gc_id_due = h[11:9];
                    end
                end
            end
        end
    end

    // ------------------------------------------------------------------
    // Message queue from the policy and from the TB
    // ------------------------------------------------------------------
    reg [4:0]  mq_t [0:15];
    reg [2:0]  mq_k [0:15];
    reg [31:0] mq_d [0:15];

    task q_push; input [4:0] t; input [2:0] k; input [31:0] d;
        begin mq_t[mq_n] = t; mq_k[mq_n] = k; mq_d[mq_n] = d; mq_n = mq_n + 1; end
    endtask

    always @(posedge clk) begin
        if (ev_caps)         q_push(5'h01, 3'd5, 32'd0);
        if (ev_accept)       q_push(5'h03, 3'd0, 32'd0);
        if (ev_reject)       q_push(5'h04, 3'd0, 32'd0);
        if (ev_ps_rdy)       q_push(5'h06, 3'd0, 32'd0);
        if (ev_get_sink_cap) q_push(5'h08, 3'd0, 32'd0);
    end

    // ------------------------------------------------------------------
    // Transmit process: GoodCRC replies first, then queued messages
    // ------------------------------------------------------------------
    initial begin : txp
        integer r, k;
        reg [15:0] h;
        reg [9:0]  a15, a20;
        reg        ok;
        real       w;
        forever begin
            @(posedge clk);
            if (gc_due && !chip_on) begin
                gc_due = 1'b0;
                #(40_000);                                     // > tInterFrameGap, < tTransmit
                // GoodCRC: power role 1 (source), data role 1 (DFP), rev 10b
                send_packet({1'b0, 3'd0, gc_id_due, 1'b1, 2'b10, 1'b1, 5'h01}, 3'd0, 0, 0, 0, 0, 0);
            end else if (mq_n > 0 && !chip_on && !gc_due) begin
                ok = 1'b0;
                for (r = 0; r < 3 && !ok; r = r + 1) begin
                    if (r == 0) #(30_000);
                    wait (!chip_on);
                    h = {1'b0, mq_k[0], src_id[2:0], 1'b1, 2'b10, 1'b1, mq_t[0]};
                    a15 = caps_i15 * 5; a20 = caps_i20 * 5;
                    got_gc = 1'b0;
                    if (mq_t[0] == 5'h01 && mq_k[0] == 3'd5)
                        send_packet(h, 3'd5, {12'h000, 10'd100, 10'd300}, {12'h000, 10'd180, 10'd300},
                                    {12'h000, 10'd300, 10'd267}, {12'h000, 10'd400, 10'd200},
                                    {2'b11, 2'b10, 8'h00, a15, a20});
                    else
                        send_packet(h, mq_k[0], mq_d[0], 0, 0, 0, 0);
                    // wait for the chip's GoodCRC: frame must start within tTransmit
                    w = $realtime;
                    wait (chip_on || ($realtime - w > 300_000.0));
                    if (chip_on) begin
                        if (($realtime - w) / 1000.0 > max_gc_us) max_gc_us = ($realtime - w) / 1000.0;
                        wait (!chip_on);
                        #(1);
                    end
                    ok = got_gc && (got_gc_id == src_id[2:0]);
                    if (!ok) #(800_000);                       // rest of tReceive
                end
                if (!ok) begin
                    errors = errors + 1;
                    $display("%0t SRC FAIL: no GoodCRC from chip for type %02h", $time, mq_t[0]);
                end
                src_id = src_id + 1;
                for (k = 1; k < mq_n; k = k + 1) begin mq_t[k-1] = mq_t[k]; mq_k[k-1] = mq_k[k]; mq_d[k-1] = mq_d[k]; end
                mq_n = mq_n - 1;
            end
        end
    end

endmodule
