`default_nettype none
`timescale 1ns / 1ps
// fusb302_model.v - TESTBENCH ONLY behavioral model of an onsemi FUSB302B
// plus the EPR USB-C charger behind it.
//
// I2C side: slave at 0x22, auto-increment except at FIFOs (0x43), read-clear
// interrupt registers, Status0 VBUSOK / BC_LVL, Status1 RX_EMPTY, RX FIFO
// (token 0xE0, header, data, 4 CRC bytes), TX FIFO tokens. A packet written
// to the TX FIFO is "sent" when TXON (0xA1) arrives: I_TXSENT is set, unless
// fail_tx is set, in which case I_RETRYFAIL is set.
//
// Charger side: a 140 W EPR charger like the Apple 140 W adapter:
//   SPR caps: 5 V 3 A (EPR Mode capable), 9 V 3 A, 15 V 3 A, 20 V 5 A,
//   EPR caps: those + 28 V 5 A fixed (position 8) + EPR AVS 15-28 V 140 W (9),
//   sent as 2 chunks (36 bytes); chunk 1 only after the sink's Chunk Request.
// It answers Request / EPR_Mode / EPR_Request / EPR_KeepAlive, checks them
// against the PD R3.2 rules, and Hard Resets if the sink stays silent for
// more than tSourceEPRKeepAlive (875 ms) in EPR Mode.
// Test knobs: epr_fail (EPR_Mode Enter Failed: cable not EPR capable),
// add36 (an extra 36 V fixed PDO, so the EPR AVS APDO moves to position 10),
// avs_pdo (the EPR AVS APDO).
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

    input  wire        cc1_active         // 1: charger's Rp on CC1, 0: on CC2
);

    // ------------------------------------------------------------------
    // Visible state for the testbench
    // ------------------------------------------------------------------
    reg        vbus = 1'b1;              // VBUSOK
    reg        fail_tx = 1'b0;           // answer the next TX with I_RETRYFAIL
    reg        verbose = 1'b0;           // log every packet
    reg        epr_fail = 1'b0;          // refuse EPR Mode (Enter Failed, cable)
    reg        add36 = 1'b0;             // also offer 36 V fixed
    reg [31:0] avs_pdo = 32'hD230968C;   // EPR AVS 15-28 V, 140 W
    integer    errors = 0;
    integer    n_tx = 0, n_req = 0, n_ereq = 0, n_snk = 0, n_acc = 0, n_ns = 0;
    integer    n_hr_sent = 0, n_enter = 0, n_crq = 0, n_ka = 0, n_ka_timeout = 0;
    reg [4:0]  last_tx_type;
    reg [2:0]  last_tx_id;
    reg [31:0] last_rdo;
    reg        epr_mode = 1'b0;          // charger is in EPR Mode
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
    end

    wire meas_cc1 = regs[8'h02][2];
    wire meas_cc2 = regs[8'h02][3];
    wire [1:0] bc_lvl = (meas_cc1 &&  cc1_active) ? 2'b11 :      // 3 A Rp seen
                        (meas_cc2 && !cc1_active) ? 2'b11 : 2'b00;

    task rx_push; input [7:0] b; begin rxq[rxt[7:0]] = b; rxt = rxt + 1; end endtask

    task rx_header;
        input        ext;
        input [4:0]  mtype;
        input [2:0]  ndo;
        reg   [15:0] h;
        begin
            // ext | NDO | MessageID | power role 1 (source) | rev 10b | data role 1 (DFP) | type
            h = {ext, ndo, src_id, 1'b1, 2'b10, 1'b1, mtype};
            if (verbose) $display("%0t MODEL rx -> sink: %s type %02h ndo %0d id %0d",
                                  $time, ext ? "ext" : "   ", mtype, ndo, src_id);
            src_id = src_id + 3'd1;
            rx_push(8'hE0);
            rx_push(h[7:0]);
            rx_push(h[15:8]);
        end
    endtask

    task rx_crc; integer b; begin for (b = 0; b < 4; b = b + 1) rx_push(8'hA5); end endtask

    // A control or data packet from the charger
    task rx_packet;
        input [4:0]  mtype;
        input [2:0]  ndo;
        input [31:0] d0, d1, d2, d3, d4;
        reg   [31:0] dw;
        integer      k, b;
        begin
            rx_header(1'b0, mtype, ndo);
            for (k = 0; k < ndo; k = k + 1) begin
                dw = (k == 0) ? d0 : (k == 1) ? d1 : (k == 2) ? d2 : (k == 3) ? d3 : d4;
                for (b = 0; b < 4; b = b + 1) rx_push(dw[8*b +: 8]);
            end
            rx_crc;
        end
    endtask

    // ------------------------------------------------------------------
    // Charger policy
    // ------------------------------------------------------------------
    localparam [31:0] P5 = 32'h0081912C, P9 = 32'h0002D12C, P15 = 32'h0004B12C,
                      P20 = 32'h000641F4, P28 = 32'h0008C1F4, P36 = 32'h000B4185;

    task rx_source_caps;
        rx_packet(5'h01, 3'd4, P5, P9, P15, P20, 0);
    endtask

    // EPR_Source_Capabilities as bytes: 7 SPR slots, then 28 V (36 V), EPR AVS
    reg [7:0] ecap [0:63];
    integer   ecap_len;
    reg [3:0] avs_pos;
    task build_epr_caps;
        integer k, b, n;
        reg [31:0] w;
        begin
            n = add36 ? 10 : 9;
            avs_pos = n;
            for (k = 0; k < n; k = k + 1) begin
                case (k)
                    0: w = P5;  1: w = P9;  2: w = P15;  3: w = P20;
                    7: w = P28;
                    8: w = add36 ? P36 : avs_pdo;
                    9: w = avs_pdo;
                    default: w = 32'h0;
                endcase
                for (b = 0; b < 4; b = b + 1) ecap[4 * k + b] = w[8*b +: 8];
            end
            ecap_len = 4 * n;
        end
    endtask

    // One chunk of EPR_Source_Capabilities (26 bytes per chunk)
    task rx_epr_caps_chunk;
        input integer c;
        integer k, n, ndo;
        reg [15:0] xh;
        begin
            n   = ecap_len - 26 * c;
            if (n > 26) n = 26;
            ndo = (2 + n + 3) / 4;
            xh  = {1'b1, c[3:0], 1'b0, 1'b0, ecap_len[8:0]};   // Chunked, chunk c, size
            rx_header(1'b1, 5'h11, ndo[2:0]);
            rx_push(xh[7:0]);
            rx_push(xh[15:8]);
            for (k = 0; k < 4 * ndo - 2; k = k + 1)
                rx_push((k < n) ? ecap[26 * c + k] : 8'h00);
            rx_crc;
        end
    endtask

    // Actions, one pending at a time, run act_ms after they are scheduled
    localparam A_NONE = 0, A_CAPS = 1, A_ACCEPT = 2, A_PS_RDY = 3, A_REJECT = 4,
               A_EPR_ACK = 5, A_EPR_DONE = 6, A_ECAPS = 7;
    integer act = A_CAPS, act_ms = 150;
    integer ps_ms = 40;
    integer ka_ms = 0;              // ms since the sink's last message, in EPR Mode
    reg     spr_epr_rdo = 1'b0;     // SPR contract has the EPR capable bit
    reg     contract = 1'b0;

    task schedule; input integer a; input integer ms; begin act = a; act_ms = ms; end endtask

    integer tcnt = 0;
    always @(posedge clk) begin
        tcnt = tcnt + 1;
        if (tcnt >= CLK_HZ / 1000) begin              // 1 ms
            tcnt = 0;
            if (epr_mode && vbus) begin
                ka_ms = ka_ms + 1;
                if (ka_ms > 875) begin
                    n_ka_timeout = n_ka_timeout + 1;
                    $display("%0t MODEL: no message from the sink for %0d ms in EPR Mode -> Hard Reset", $time, ka_ms);
                    charger_hard_reset(1'b0);
                end
            end
            if (act != A_NONE) begin
                if (act_ms > 0) act_ms = act_ms - 1;
                else begin
                    case (act)
                        A_CAPS: begin
                            rx_source_caps;
                            schedule(contract ? A_NONE : A_CAPS, 150);   // repeat until a Request
                        end
                        A_ACCEPT: begin
                            rx_packet(5'h03, 3'd0, 0, 0, 0, 0, 0);
                            schedule(A_PS_RDY, ps_ms);
                        end
                        A_PS_RDY: begin
                            rx_packet(5'h06, 3'd0, 0, 0, 0, 0, 0);
                            contract = 1'b1;
                            ka_ms = 0;
                            schedule(A_NONE, 0);
                        end
                        A_REJECT: begin
                            rx_packet(5'h04, 3'd0, 0, 0, 0, 0, 0);
                            schedule(A_NONE, 0);
                        end
                        A_EPR_ACK: begin
                            rx_packet(5'h0A, 3'd1, 32'h02000000, 0, 0, 0, 0);
                            schedule(A_EPR_DONE, 30);
                        end
                        A_EPR_DONE: begin
                            if (epr_fail) begin
                                rx_packet(5'h0A, 3'd1, 32'h04010000, 0, 0, 0, 0);   // Failed: cable
                                schedule(A_NONE, 0);
                            end else begin
                                rx_packet(5'h0A, 3'd1, 32'h03000000, 0, 0, 0, 0);   // Succeeded
                                epr_mode = 1'b1;
                                ka_ms = 0;
                                schedule(A_ECAPS, 10);
                            end
                        end
                        A_ECAPS: begin
                            build_epr_caps;
                            rx_epr_caps_chunk(0);
                            schedule(A_NONE, 0);
                        end
                        default: schedule(A_NONE, 0);
                    endcase
                end
            end
        end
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
    // VBUS off for 30 ms, then back; the policy restarts and re-sends caps.
    task charger_hard_reset;
        input from_sink;
        begin
            if (!from_sink) inta = inta | 8'h01;            // I_HARDRST
            rxh = rxt;                                       // drop pending RX
            src_id = 0;
            exp_id = 0;
            epr_mode = 1'b0;
            contract = 1'b0;
            spr_epr_rdo = 1'b0;
            hr_cnt = HR_CYCLES;
            schedule(A_CAPS, 185);
        end
    endtask

    function integer min5a;            // EPR AVS current limit at v25 (25 mV units), 50 mA units
        input [11:0] v25;
        integer i;
        begin
            i = (avs_pdo[7:0] * 1000 * 20) / (v25 * 25);   // PDP / V
            min5a = (i > 100) ? 100 : i;
        end
    endfunction

    // The sink's packet, after the framing checks: what the charger does with it
    task charger_rx;
        input [15:0] h;
        input [31:0] d0, d1;
        reg   [2:0]  nd;
        begin
            nd = h[14:12];
            ka_ms = 0;
            if (h[15]) begin                                             // extended
                if (h[4:0] == 5'h11 && nd == 3'd1 && d0[15:0] == 16'h8C00) begin   // Chunk Request 1
                    n_crq = n_crq + 1;
                    rx_epr_caps_chunk(1);
                end else if (h[4:0] == 5'h10 && nd == 3'd1 && d0 == 32'h00038002) begin   // EPR_KeepAlive
                    n_ka = n_ka + 1;
                    if (!epr_mode) begin errors = errors + 1; $display("MODEL FAIL: EPR_KeepAlive outside EPR Mode"); end
                    rx_header(1'b1, 5'h10, 3'd1);                                // EPR_KeepAlive_Ack
                    rx_push(8'h02); rx_push(8'h80); rx_push(8'h04); rx_push(8'h00);
                    rx_crc;
                end else begin
                    errors = errors + 1;
                    $display("MODEL FAIL: unexpected extended message %04h %08h", h, d0);
                end
            end else if (nd == 3'd1 && h[4:0] == 5'h02) begin            // Request
                n_req = n_req + 1; last_rdo = d0;
                if (epr_mode) begin errors = errors + 1; $display("MODEL FAIL: SPR Request in EPR Mode"); end
                if (d0[31:28] != 4'd1 || d0[19:10] > 10'd300 || d0[9:0] > 10'd300) begin
                    $display("MODEL: invalid Request %08h -> Reject", d0);
                    schedule(A_REJECT, 2);
                end else begin
                    spr_epr_rdo = d0[22];
                    schedule(A_ACCEPT, 2);
                end
            end else if (nd == 3'd1 && h[4:0] == 5'h0A) begin            // EPR_Mode
                n_enter = n_enter + 1;
                if (d0 != 32'h018C0000 || !contract || !spr_epr_rdo || epr_mode) begin
                    errors = errors + 1;
                    $display("MODEL FAIL: EPR_Mode %08h (contract %b, EPR RDO %b)", d0, contract, spr_epr_rdo);
                end
                schedule(A_EPR_ACK, 5);
            end else if (nd == 3'd2 && h[4:0] == 5'h09) begin            // EPR_Request
                n_ereq = n_ereq + 1; last_rdo = d0;
                if (!epr_mode || d0[31:28] != avs_pos || d1 != avs_pdo || !d0[22] ||
                    d0[20:9] < 12'd600 || d0[20:9] > 12'd1120 || d0[10:9] != 2'b00 ||
                    d0[6:0] > min5a(d0[20:9])) begin
                    errors = errors + 1;
                    $display("MODEL FAIL: EPR_Request %08h %08h (EPR Mode %b) -> Reject", d0, d1, epr_mode);
                    schedule(A_REJECT, 2);
                end else
                    schedule(A_ACCEPT, 2);
            end else if (nd == 3'd1 && h[4:0] == 5'h04) begin            // Sink_Capabilities
                n_snk = n_snk + 1;
                if (d0 != 32'h1001912C) begin
                    errors = errors + 1;
                    $display("MODEL FAIL: Sink_Capabilities %08h", d0);
                end
            end else if (nd == 3'd0 && h[4:0] == 5'h03) n_acc = n_acc + 1;
            else if (nd == 3'd0 && h[4:0] == 5'h10)     n_ns  = n_ns + 1;
            else begin
                errors = errors + 1;
                $display("MODEL FAIL: unexpected message %04h", h);
            end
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
                charger_rx(h, d0, d1);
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
