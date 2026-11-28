`default_nettype none
`timescale 1ns / 1ps
// fusb302_model.v - TESTBENCH ONLY behavioral model of an onsemi FUSB302B
// plus the USB-C charger behind it.
//
// I2C side: slave at 0x22, auto-increment except at FIFOs (0x43), read-clear
// interrupt registers, Status0 VBUSOK / BC_LVL, Status1 RX_EMPTY, RX FIFO
// (token 0xE0, header, data, 4 CRC bytes), TX FIFO tokens. A packet written
// to the TX FIFO is "sent" when TXON (0xA1) arrives: I_TXSENT is set, unless
// fail_tx is set, in which case I_RETRYFAIL is set.
//
// Charger side: fake_source (the charger's policy) is driven through the
// src_* ports. Its events become packets in the RX FIFO, and the sink's
// Request / Sink_Capabilities packets are handed back to it.
//
// The model also checks the sink's packets (framing tokens, header revision,
// power role, MessageID sequence, TXCC on the right CC) and counts errors.

module fusb302_model #(
    parameter integer CLK_HZ = 1_000_000
)(
    input  wire        clk,
    input  wire        scl,               // bus lines (after pull-ups)
    input  wire        sda,
    output reg         sda_low,           // model pulls SDA low

    input  wire        cc1_active,        // 1: charger's Rp on CC1, 0: on CC2

    // charger policy (fake_source)
    output reg         src_rst,           // charger Hard Reset / restart
    output reg  [31:0] src_rdo,
    output reg         src_rdo_send,
    output reg         src_snk_caps,
    output reg  [31:0] src_snk_avs,
    input  wire        ev_caps,
    input  wire        ev_accept,
    input  wire        ev_reject,
    input  wire        ev_ps_rdy,
    input  wire        ev_get_sink_cap,
    input  wire [6:0]  caps_i15,          // 50 mA units
    input  wire [6:0]  caps_i20
);

    // ------------------------------------------------------------------
    // Visible state for the testbench
    // ------------------------------------------------------------------
    reg        vbus = 1'b1;              // VBUSOK
    reg        fail_tx = 1'b0;           // answer the next TX with I_RETRYFAIL
    reg        verbose = 1'b0;           // log every packet
    integer    errors = 0;
    integer    n_tx = 0, n_req = 0, n_snk = 0, n_acc = 0, n_ns = 0, n_hr_sent = 0;
    reg [4:0]  last_tx_type;
    reg [2:0]  last_tx_id;
    reg [31:0] last_rdo;
    integer    exp_id = 0;

    // ------------------------------------------------------------------
    // Registers and FIFOs
    // ------------------------------------------------------------------
    reg [7:0] regs [0:255];
    reg [7:0] rxq  [0:255];
    integer   rxh = 0, rxt = 0;
    reg [7:0] txq  [0:63];
    integer   txn = 0;
    reg [7:0] inta = 8'h00, intb = 8'h00;
    reg [2:0] src_id = 3'd0;

    task reg_defaults;
        integer k;
        begin
            for (k = 0; k < 256; k = k + 1) regs[k] = 8'h00;
            regs[8'h01] = 8'h91; regs[8'h02] = 8'h03; regs[8'h03] = 8'h20; regs[8'h04] = 8'h31;
            regs[8'h05] = 8'h60; regs[8'h06] = 8'h24; regs[8'h08] = 8'h02; regs[8'h09] = 8'h06;
            regs[8'h0B] = 8'h01; regs[8'h0D] = 8'h0F;
            rxh = 0; rxt = 0; txn = 0; inta = 0; intb = 0;
        end
    endtask

    initial begin
        reg_defaults;
        sda_low = 1'b0;
        src_rst = 1'b0; src_rdo_send = 1'b0; src_snk_caps = 1'b0;
        src_rdo = 0; src_snk_avs = 0;
    end

    wire meas_cc1 = regs[8'h02][2];
    wire meas_cc2 = regs[8'h02][3];
    wire [1:0] bc_lvl = (meas_cc1 &&  cc1_active) ? 2'b11 :      // 3 A Rp seen
                        (meas_cc2 && !cc1_active) ? 2'b11 : 2'b00;

    task rx_push; input [7:0] b; begin rxq[rxt[7:0]] = b; rxt = rxt + 1; end endtask

    // A packet from the charger: token, header, data objects, 4 CRC bytes
    task rx_packet;
        input [4:0]  mtype;
        input [2:0]  ndo;
        input [31:0] d0, d1, d2, d3, d4;
        reg   [15:0] h;
        reg   [31:0] dw;
        integer      k, b;
        begin
            // ext 0 | NDO | MessageID | power role 1 (source) | rev 10b | data role 1 (DFP) | type
            h = {1'b0, ndo, src_id, 1'b1, 2'b10, 1'b1, mtype};
            if (verbose) $display("%0t MODEL rx -> sink: type %02h ndo %0d id %0d", $time, mtype, ndo, src_id);
            src_id = src_id + 3'd1;
            rx_push(8'hE0);
            rx_push(h[7:0]);
            rx_push(h[15:8]);
            for (k = 0; k < ndo; k = k + 1) begin
                dw = (k == 0) ? d0 : (k == 1) ? d1 : (k == 2) ? d2 : (k == 3) ? d3 : d4;
                for (b = 0; b < 4; b = b + 1) rx_push(dw[8*b +: 8]);
            end
            for (b = 0; b < 4; b = b + 1) rx_push(8'hA5);
        end
    endtask

    // Source_Capabilities like the Apple 40 W Dynamic adapter:
    // 5 V 3 A, 9 V 3 A, 15 V 2.67 A, 20 V 2 A fixed, then SPR AVS (position 5)
    task rx_source_caps;
        reg [9:0] a15, a20;
        begin
            a15 = caps_i15 * 5;
            a20 = caps_i20 * 5;
            rx_packet(5'h01, 3'd5,
                      {12'h000, 10'd100, 10'd300},
                      {12'h000, 10'd180, 10'd300},
                      {12'h000, 10'd300, 10'd267},
                      {12'h000, 10'd400, 10'd200},
                      {2'b11, 2'b10, 8'h00, a15, a20});
        end
    endtask

    // Events from the charger policy become packets in the sink's RX FIFO
    always @(posedge clk) begin
        if (ev_caps)         rx_source_caps;
        if (ev_accept)       rx_packet(5'h03, 3'd0, 0, 0, 0, 0, 0);
        if (ev_reject)       rx_packet(5'h04, 3'd0, 0, 0, 0, 0, 0);
        if (ev_ps_rdy)       rx_packet(5'h06, 3'd0, 0, 0, 0, 0, 0);
        if (ev_get_sink_cap) rx_packet(5'h08, 3'd0, 0, 0, 0, 0, 0);
    end

    // One-cycle pulses towards the charger policy. Requests are toggles, so a
    // request made from any process at any time cannot be lost to a race.
    reg t_rdo = 0, t_snk = 0, t_rst = 0;
    reg a_rdo = 0, a_snk = 0, a_rst = 0;
    always @(posedge clk) begin
        src_rdo_send <= (t_rdo != a_rdo);  a_rdo <= t_rdo;
        src_snk_caps <= (t_snk != a_snk);  a_snk <= t_snk;
        src_rst      <= (t_rst != a_rst);  a_rst <= t_rst;
    end

    // VBUS: on for 5 ms after the Hard Reset, off for 30 ms, then back
    localparam integer HR_CYCLES  = CLK_HZ / 1000 * 35;
    localparam integer OFF_CYCLES = CLK_HZ / 1000 * 30;
    integer hr_cnt = 0;
    always @(posedge clk) begin
        if (hr_cnt > 0) begin
            hr_cnt = hr_cnt - 1;
            vbus   = !(hr_cnt > 0 && hr_cnt <= OFF_CYCLES);
        end
    end

    // Charger-side Hard Reset (sent by the sink, or started by the TB):
    // VBUS off for 30 ms, then back, policy restarts and re-sends caps.
    task charger_hard_reset;
        input from_sink;
        begin
            if (!from_sink) inta = inta | 8'h01;            // I_HARDRST
            rxh = rxt;                                       // drop pending RX
            src_id = 0;
            exp_id = 0;
            t_rst = ~t_rst;
            hr_cnt = HR_CYCLES;
        end
    endtask


    // The sink wrote TXON: check and deliver the packet in txq
    task tx_packet;
        reg [15:0] h;
        reg [31:0] d0, d1;
        integer    n;
        begin
            n_tx = n_tx + 1;
            n = txq[4] & 8'h1F;
            if (txq[0] != 8'h12 || txq[1] != 8'h12 || txq[2] != 8'h12 || txq[3] != 8'h13 ||
                (txq[4] & 8'hE0) != 8'h80 || txn != 5 + n + 4 ||
                txq[5+n] != 8'hFF || txq[6+n] != 8'h14 || txq[7+n] != 8'hFE || txq[8+n] != 8'hA1) begin
                errors = errors + 1;
                $display("MODEL FAIL: bad TX FIFO framing (n=%0d txn=%0d)", n, txn);
            end
            h  = {txq[6], txq[5]};
            d0 = {txq[10], txq[9],  txq[8],  txq[7]};
            d1 = {txq[14], txq[13], txq[12], txq[11]};
            if (h[7:6] != 2'b10 || h[8] != 1'b0 || h[5] != 1'b0 || n != 2 + 4 * h[14:12]) begin
                errors = errors + 1;
                $display("MODEL FAIL: bad header %04h", h);
            end
            if (regs[8'h03][2] != 1'b1 || regs[8'h03][1:0] != (cc1_active ? 2'b01 : 2'b10)) begin
                errors = errors + 1;
                $display("MODEL FAIL: Switches1=%02h (AUTO_CRC / TXCC wrong)", regs[8'h03]);
            end
            if (h[11:9] != exp_id[2:0]) begin
                errors = errors + 1;
                $display("MODEL FAIL: MessageID %0d, expected %0d", h[11:9], exp_id);
            end
            if (verbose) $display("%0t MODEL tx <- sink: hdr %04h d0 %08h d1 %08h", $time, h, d0, d1);
            last_tx_type = h[4:0];
            last_tx_id   = h[11:9];
            txn = 0;
            if (fail_tx) begin
                fail_tx = 1'b0;
                inta = inta | 8'h10;                          // I_RETRYFAIL
            end else begin
                inta = inta | 8'h04;                          // I_TXSENT
                exp_id = exp_id + 1;
                if (h[14:12] == 3'd1 && h[4:0] == 5'h02) begin  // Request
                    n_req = n_req + 1; last_rdo = d0; src_rdo = d0; t_rdo = ~t_rdo;
                end else if (h[14:12] == 3'd2 && h[4:0] == 5'h04) begin  // Sink_Capabilities
                    n_snk = n_snk + 1; src_snk_avs = d1; t_snk = ~t_snk;
                    if (d0 != 32'h1001912C || d1 != 32'hE004B12C) begin
                        errors = errors + 1;
                        $display("MODEL FAIL: Sink_Capabilities %08h %08h", d0, d1);
                    end
                end else if (h[14:12] == 3'd0 && h[4:0] == 5'h03) n_acc = n_acc + 1;
                else if (h[14:12] == 3'd0 && h[4:0] == 5'h10)  n_ns  = n_ns + 1;
            end
        end
    endtask

    // ------------------------------------------------------------------
    // Register access with side effects
    // ------------------------------------------------------------------
    function [7:0] status0; input dummy; begin status0 = {vbus, 5'b00000, bc_lvl}; end endfunction

    reg [7:0] ptr;

    task reg_write; input [7:0] a; input [7:0] v;
        begin
            case (a)
                8'h0C: begin
                    if (v[0]) reg_defaults;                   // SW_RES
                end
                8'h07: begin
                    if (v[2]) rxh = rxt;                       // RX_FLUSH
                    regs[a] = v & 8'hFB;
                end
                8'h06: begin
                    if (v[6]) txn = 0;                         // TX_FLUSH
                    regs[a] = v & 8'hBE;
                end
                8'h09: begin
                    regs[a] = v & 8'hBF;
                    if (v[6]) begin                            // SEND_HARD_RESET
                        n_hr_sent = n_hr_sent + 1;
                        inta = inta | 8'h08;                   // I_HARDSENT
                        charger_hard_reset(1'b1);
                    end
                end
                8'h43: begin
                    txq[txn] = v;
                    txn = txn + 1;
                    if (v == 8'hA1) tx_packet;
                end
                default: regs[a] = v;
            endcase
        end
    endtask

    task reg_read; input [7:0] a; output [7:0] v;
        begin
            case (a)
                8'h3E: begin v = inta; inta = 8'h00; end
                8'h3F: begin v = intb; intb = 8'h00; end
                8'h40: v = status0(1'b0);
                8'h41: v = {2'b00, (rxh == rxt), 1'b0, 1'b1, 3'b000};
                8'h43: begin
                    if (rxh != rxt) begin v = rxq[rxh[7:0]]; rxh = rxh + 1; end
                    else v = 8'h00;
                end
                default: v = regs[a];
            endcase
        end
    endtask

    // ------------------------------------------------------------------
    // I2C slave
    // ------------------------------------------------------------------
    localparam P_IDLE = 0, P_ADDR = 1, P_WR = 2, P_RD = 3;
    integer   phase = P_IDLE;
    integer   bitc  = 0;
    integer   nbyte = 0;
    reg [7:0] sr, rbyte;
    reg       rw, mack;

    always @(negedge sda) if (scl === 1'b1) begin           // START / repeated START
        phase = P_ADDR; bitc = -1; sda_low = 1'b0;      // the SCL fall after START is not a bit
    end
    always @(posedge sda) if (scl === 1'b1) begin           // STOP
        phase = P_IDLE; sda_low = 1'b0;
    end

    always @(posedge scl) if (phase != P_IDLE) begin
        if (bitc < 8) begin
            if (phase == P_ADDR || phase == P_WR) sr = {sr[6:0], sda};
        end else if (phase == P_RD) begin
            mack = !sda;                                     // master ACK?
        end
    end

    always @(negedge scl) if (phase != P_IDLE) begin
        if (bitc < 7) begin
            bitc = bitc + 1;
            if (phase == P_RD) sda_low = !rbyte[7 - bitc];
        end else if (bitc == 7) begin                        // 8 bits done: ACK slot
            bitc = 8;
            if (phase == P_ADDR) begin
                if (sr[7:1] == 7'h22) begin sda_low = 1'b1; rw = sr[0]; nbyte = 0; end
                else phase = P_IDLE;
            end else if (phase == P_WR) begin
                sda_low = 1'b1;
                if (nbyte == 0) ptr = sr;
                else begin
                    reg_write(ptr, sr);
                    if (ptr != 8'h43) ptr = ptr + 8'd1;
                end
                nbyte = nbyte + 1;
            end else begin
                sda_low = 1'b0;                              // let the master ACK
            end
        end else begin                                       // ACK slot done
            bitc = 0;
            if (phase == P_ADDR) phase = rw ? P_RD : P_WR;
            else if (phase == P_RD && !mack) phase = P_IDLE; // NACK: master is done
            if (phase == P_RD) begin
                reg_read(ptr, rbyte);
                if (ptr != 8'h43) ptr = ptr + 8'd1;
                sda_low = !rbyte[7];
            end else begin
                sda_low = 1'b0;
            end
        end
    end

endmodule
