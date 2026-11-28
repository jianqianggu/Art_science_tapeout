`default_nettype none
`timescale 1ns/1ps
// pd_phy.v
// USB PD physical + protocol layer on the CC wire (USB PD R3.2 chapter 5/6),
// for an external comparator (cc_rx) and a 1.2 V tri-state driver (cc_tx, cc_tx_en).
//
//   * BMC receive: edge-interval decoder (half bit < 0.75 UI <= full bit)
//   * ordered sets: SOP (Sync-1 x3, Sync-2) and Hard Reset (RST-1 x3, RST-2)
//   * 4b5b decode/encode, symbols sent bit 0 first
//   * CRC-32 (poly 04C11DB7 reflected, init FFFFFFFF, complemented, residual
//     C704DD7B = DEBB20E3 in the reflected register), shared by RX and TX
//   * BMC transmit: 64-bit preamble starting low, trailing edge, hold low
//     before releasing the line (5.8.1)
//   * GoodCRC: sent automatically for every good packet that is not a GoodCRC,
//     after the inter-frame gap and well inside tTransmit (195 us)
//   * messages: wait tReceive (~1 ms) for the GoodCRC with our MessageID,
//     nRetryCount = 2 retries, then tx_fail
//   * Hard Reset signaling, sent and received
//
// Byte interface: the message builder presents byte tx_idx on tx_data
// (header first, then data objects); received bytes (including the 4 CRC
// bytes) come out on rx_valid / rx_data / rx_cnt, followed by rx_end + rx_good.

module pd_phy #(
    parameter integer CLK_HZ = 10_000_000,
    parameter         SOURCE = 1'b0          // role bits in our GoodCRC header
)(
    input  wire       clk,
    input  wire       rst,

    input  wire       cc_rx,                 // comparator output of the active CC
    output reg        cc_tx,                 // BMC level to the driver
    output reg        cc_tx_en,              // driver enable

    input  wire       tx_req,                // pulse: send the message (tx_len bytes)
    input  wire       tx_hr,                 // pulse: send Hard Reset signaling
    input  wire [3:0] tx_len,                // header + data bytes (2..10)
    output wire [3:0] tx_idx,                // byte the builder must present
    input  wire [7:0] tx_data,
    output reg        tx_ok,                 // pulse: GoodCRC received for it
    output reg        tx_fail,               // pulse: no GoodCRC after retries
    output reg        hr_sent,               // pulse: Hard Reset signaling sent
    output wire       tx_busy,               // a message is in flight

    output reg        rx_valid,              // pulse: rx_data is byte rx_cnt
    output reg  [7:0] rx_data,
    output reg  [5:0] rx_cnt,
    output reg        rx_end,                // pulse: packet ended
    output reg        rx_good,               //   ...with valid symbols and CRC
    output reg        rx_hr                  // pulse: Hard Reset received
);

    // ------------------------------------------------------------------
    // Timing (in clocks)
    // ------------------------------------------------------------------
    localparam integer HALF   = (CLK_HZ + 300_000) / 600_000;   // half UI, ~300 kbit/s
    localparam integer TH     = (3 * HALF) / 2;                 // half bit if shorter
    localparam integer IDLE_T = 5 * HALF;                       // no edge for 2.5 UI
    localparam integer GAP    = CLK_HZ / 33_333 + 1;            // ~30 us inter-frame gap
    localparam integer RCV    = CLK_HZ / 1000;                  // tReceive ~1.0 ms
    localparam integer RW     = $clog2(GAP + 1);
    localparam integer TW     = $clog2(RCV + 1);
    localparam integer HW     = $clog2(2 * HALF + 1);
    localparam [RW-1:0] GAP_R  = GAP;
    localparam [RW-1:0] IDLE_R = IDLE_T;
    localparam [TW-1:0] RCV_R  = RCV;

    localparam [4:0] K_SYNC1 = 5'h18, K_SYNC2 = 5'h11, K_RST1 = 5'h07,
                     K_RST2  = 5'h19, K_EOP   = 5'h0D;
    localparam [31:0] RESIDUE = 32'hDEBB20E3;

    // 4b5b (Table 5.1), symbol bit 0 is sent first
    function [4:0] enc;
        input [3:0] n;
        case (n)
            4'h0: enc = 5'h1E; 4'h1: enc = 5'h09; 4'h2: enc = 5'h14; 4'h3: enc = 5'h15;
            4'h4: enc = 5'h0A; 4'h5: enc = 5'h0B; 4'h6: enc = 5'h0E; 4'h7: enc = 5'h0F;
            4'h8: enc = 5'h12; 4'h9: enc = 5'h13; 4'hA: enc = 5'h16; 4'hB: enc = 5'h17;
            4'hC: enc = 5'h1A; 4'hD: enc = 5'h1B; 4'hE: enc = 5'h1C; default: enc = 5'h1D;
        endcase
    endfunction

    function [4:0] dec;                      // {valid, nibble}
        input [4:0] s;
        case (s)
            5'h1E: dec = 5'h10; 5'h09: dec = 5'h11; 5'h14: dec = 5'h12; 5'h15: dec = 5'h13;
            5'h0A: dec = 5'h14; 5'h0B: dec = 5'h15; 5'h0E: dec = 5'h16; 5'h0F: dec = 5'h17;
            5'h12: dec = 5'h18; 5'h13: dec = 5'h19; 5'h16: dec = 5'h1A; 5'h17: dec = 5'h1B;
            5'h1A: dec = 5'h1C; 5'h1B: dec = 5'h1D; 5'h1C: dec = 5'h1E; 5'h1D: dec = 5'h1F;
            default: dec = 5'h00;
        endcase
    endfunction

    // CRC-32 over one nibble, bit 0 first (reflected form of 04C11DB7)
    function [31:0] crc4;
        input [31:0] c;
        input [3:0]  d;
        integer k;
        reg [31:0] x;
        begin
            x = c;
            for (k = 0; k < 4; k = k + 1)
                x = (x >> 1) ^ ((x[0] ^ d[k]) ? 32'hEDB88320 : 32'h0);
            crc4 = x;
        end
    endfunction

    // Ordered set: K-code 1 is sent first and so sits in s[4:0]
    function os3of4;
        input [19:0] s;
        input [4:0]  k1, k2, k3, k4;
        reg [2:0] n;
        begin
            n = (s[4:0] == k1) + (s[9:5] == k2) + (s[14:10] == k3) + (s[19:15] == k4);
            os3of4 = (n >= 3'd3);
        end
    endfunction

    reg [31:0] crc;

    // ------------------------------------------------------------------
    // Receiver
    // ------------------------------------------------------------------
    reg [2:0]    rs;                         // sync, then one more for edges
    reg [RW-1:0] rq;                         // clocks since the last edge (saturates)
    reg          half;
    reg [19:0]   sr;
    reg          in_pkt;
    reg [2:0]    sb;                         // bits of the current symbol
    reg          nib_hi;
    reg [3:0]    nlo;
    reg [5:0]    bc;                         // bytes received
    reg [4:0]    h_type;
    reg [2:0]    h_id, h_ndo;
    reg          h_ext;

    wire r_edge  = (rs[2] ^ rs[1]) && !cc_tx_en;
    wire r_short = (rq < TH);
    wire bit_v   = r_edge && (!r_short || half);
    wire bit_d   = r_short;                  // second half edge -> 1, full bit -> 0
    wire [19:0] sr_n = {bit_d, sr[19:1]};
    wire [4:0]  sym  = sr_n[19:15];
    wire [4:0]  dsym = dec(sym);
    wire        line_quiet = (rq == GAP_R) && !in_pkt;

    // ------------------------------------------------------------------
    // Transmitter state
    // ------------------------------------------------------------------
    localparam [2:0] T_IDLE = 3'd0, T_GAP = 3'd1, T_START = 3'd2, T_BITS = 3'd3,
                     T_TAILH = 3'd4, T_TAILL = 3'd5, T_WAITG = 3'd6;
    localparam [1:0] G_PRE = 2'd0, G_SOP = 2'd1, G_DATA = 2'd2, G_EOP = 2'd3;

    reg [2:0]    tst;
    reg [1:0]    seg;
    reg [5:0]    pi;                         // preamble bit
    reg [4:0]    si;                         // symbol / nibble index
    reg [2:0]    bi;                         // bit in symbol
    reg          hph;                        // 0: first half of the bit
    reg [HW-1:0] hc;
    reg          m_hr, m_gc;                 // sending Hard Reset / GoodCRC
    reg [3:0]    len;
    reg          msg_p, msg_out;             // message requested / in flight
    reg          hr_p;
    reg          gc_p;
    reg [2:0]    gc_id, sent_id;
    reg [1:0]    rc;                         // retries used
    reg [TW-1:0] tw;                         // GoodCRC wait timer

    assign tx_busy = msg_p || msg_out;

    // Current byte and bit
    wire [3:0]  tb   = si[4:1];
    assign tx_idx = tb;
    wire [15:0] gc_hdr  = {1'b0, 3'd0, gc_id, SOURCE, 2'b10, SOURCE, 5'h01};
    wire [7:0]  data_b  = m_gc ? (tb[0] ? gc_hdr[15:8] : gc_hdr[7:0]) : tx_data;
    wire [3:0]  ck      = tb - len;          // CRC byte 0..3
    wire [31:0] crc_out = ~crc;
    wire [7:0]  crc_b   = (ck[1:0] == 2'd0) ? crc_out[7:0]   : (ck[1:0] == 2'd1) ? crc_out[15:8] :
                          (ck[1:0] == 2'd2) ? crc_out[23:16] : crc_out[31:24];
    wire        in_data = (tb < len);
    wire [7:0]  cur_b   = in_data ? data_b : crc_b;
    wire [3:0]  cur_n   = si[0] ? cur_b[7:4] : cur_b[3:0];
    wire [4:0]  tsym    = (seg == G_SOP)  ? ((si < 5'd3) ? (m_hr ? K_RST1 : K_SYNC1)
                                                         : (m_hr ? K_RST2 : K_SYNC2)) :
                          (seg == G_DATA) ? enc(cur_n) : K_EOP;
    wire        cur_bit = (seg == G_PRE) ? pi[0] : tsym[bi];
    wire [4:0]  last_si = {len, 1'b0} + 5'd7;          // 2 * (len + 4) - 1
    wire        last_bit = (bi == 3'd4) &&
                           ((seg == G_EOP) || (m_hr && seg == G_SOP && si == 5'd3));
    wire        hc_end  = (hc == HALF - 1);

    // ------------------------------------------------------------------
    // Main
    // ------------------------------------------------------------------
    always @(posedge clk) begin
        rs       <= {rs[1:0], cc_rx};
        rx_valid <= 1'b0;
        rx_end   <= 1'b0;
        rx_hr    <= 1'b0;
        tx_ok    <= 1'b0;
        tx_fail  <= 1'b0;
        hr_sent  <= 1'b0;

        if (tx_req) msg_p <= 1'b1;
        if (tx_hr)  hr_p  <= 1'b1;

        if (rst) begin
            rq       <= {RW{1'b0}};
            half     <= 1'b0;
            sr       <= 20'd0;
            in_pkt   <= 1'b0;
            sb       <= 3'd0;
            nib_hi   <= 1'b0;
            nlo      <= 4'd0;
            bc       <= 6'd0;
            rx_cnt   <= 6'd0;
            rx_data  <= 8'd0;
            rx_good  <= 1'b0;
            {h_type, h_id, h_ndo, h_ext} <= 12'd0;
            crc      <= 32'hFFFFFFFF;
            tst      <= T_IDLE;
            seg      <= G_PRE;
            {pi, si, bi, hph} <= 15'd0;
            hc       <= {HW{1'b0}};
            {m_hr, m_gc} <= 2'b00;
            len      <= 4'd2;
            {msg_p, msg_out, hr_p, gc_p} <= 4'b0000;
            gc_id    <= 3'd0;
            sent_id  <= 3'd0;
            rc       <= 2'd0;
            tw       <= {TW{1'b0}};
            cc_tx    <= 1'b0;
            cc_tx_en <= 1'b0;
        end else begin
            // ================= receive =================
            if (r_edge || cc_tx_en)          rq <= {RW{1'b0}};
            else if (rq != GAP_R)      rq <= rq + 1'b1;

            if (r_edge) half <= r_short && !half;

            if (bit_v) begin
                sr <= sr_n;
                if (!in_pkt) begin
                    if (os3of4(sr_n, K_SYNC1, K_SYNC1, K_SYNC1, K_SYNC2)) begin
                        in_pkt <= 1'b1;
                        sb     <= 3'd0;
                        nib_hi <= 1'b0;
                        bc     <= 6'd0;
                        crc    <= 32'hFFFFFFFF;
                    end else if (os3of4(sr_n, K_RST1, K_RST1, K_RST1, K_RST2)) begin
                        rx_hr  <= 1'b1;
                        sr     <= 20'd0;
                    end
                end else if (sb != 3'd4) begin
                    sb <= sb + 3'd1;
                end else begin                               // a whole symbol
                    sb <= 3'd0;
                    if (sym == K_EOP) begin
                        in_pkt  <= 1'b0;
                        rx_end  <= 1'b1;
                        rx_good <= (crc == RESIDUE) && !nib_hi && (bc >= 6'd6);
                        if ((crc == RESIDUE) && !nib_hi && (bc >= 6'd6)) begin
                            if (!h_ext && h_ndo == 3'd0 && h_type == 5'h01) begin
                                // GoodCRC: completes our message if the ID matches
                                if (msg_out && tst == T_WAITG && h_id == sent_id) begin
                                    msg_out <= 1'b0;
                                    tx_ok   <= 1'b1;
                                    tst     <= T_IDLE;
                                end
                            end else begin
                                gc_p  <= 1'b1;               // acknowledge it
                                gc_id <= h_id;
                            end
                        end
                    end else if (dsym[4]) begin
                        crc <= crc4(crc, dsym[3:0]);
                        if (!nib_hi) begin
                            nlo    <= dsym[3:0];
                            nib_hi <= 1'b1;
                        end else begin
                            nib_hi   <= 1'b0;
                            rx_valid <= 1'b1;
                            rx_data  <= {dsym[3:0], nlo};
                            rx_cnt   <= bc;
                            bc       <= bc + 6'd1;
                            if (bc == 6'd0) h_type <= {dsym[0], nlo};
                            if (bc == 6'd1) begin
                                h_ext <= dsym[3];
                                h_ndo <= dsym[2:0];
                                h_id  <= nlo[3:1];
                            end
                        end
                    end else begin                           // bad symbol: drop
                        in_pkt  <= 1'b0;
                        rx_end  <= 1'b1;
                        rx_good <= 1'b0;
                    end
                end
            end else if (in_pkt && rq == IDLE_R) begin   // line went idle
                in_pkt  <= 1'b0;
                rx_end  <= 1'b1;
                rx_good <= 1'b0;
            end

            // ================= transmit =================
            case (tst)
            T_IDLE, T_WAITG: begin
                if (tst == T_WAITG) begin
                    tw <= tw + 1'b1;
                    if (tw == RCV_R) begin             // no GoodCRC in tReceive
                        if (rc != 2'd2) begin
                            rc  <= rc + 2'd1;
                            tst <= T_GAP;
                        end else begin
                            msg_out <= 1'b0;
                            tx_fail <= 1'b1;
                            tst     <= T_IDLE;
                        end
                    end
                end
                if (hr_p) begin
                    hr_p <= 1'b0; msg_p <= 1'b0; msg_out <= 1'b0; gc_p <= 1'b0;
                    m_hr <= 1'b1; m_gc <= 1'b0;
                    tst  <= T_START;
                end else if (gc_p && line_quiet) begin
                    gc_p <= 1'b0;
                    m_hr <= 1'b0; m_gc <= 1'b1; len <= 4'd2;
                    tst  <= T_START;
                end else if (tst == T_IDLE && msg_p) begin
                    msg_p <= 1'b0; msg_out <= 1'b1; rc <= 2'd0;
                    tst   <= T_GAP;
                end
            end

            T_GAP: begin                                     // wait for a quiet line
                if (hr_p) tst <= T_IDLE;
                else if (line_quiet && !gc_p) begin
                    m_hr <= 1'b0; m_gc <= 1'b0; len <= tx_len;
                    tst  <= T_START;
                end else if (gc_p) begin                     // GoodCRC first, then retry this
                    tst     <= T_IDLE;
                    msg_p   <= 1'b1;
                    msg_out <= 1'b0;
                end
            end

            T_START: begin                                   // drive low for half a bit
                cc_tx_en <= 1'b1;
                cc_tx    <= 1'b0;
                crc      <= 32'hFFFFFFFF;
                seg      <= G_PRE;
                {pi, si, bi} <= 14'd0;
                hc       <= hc_end ? {HW{1'b0}} : hc + 1'b1;
                if (cc_tx_en && hc_end) begin
                    cc_tx <= 1'b1;                           // first bit's leading edge
                    hph   <= 1'b0;
                    tst   <= T_BITS;
                end
            end

            T_BITS: begin
                hc <= hc_end ? {HW{1'b0}} : hc + 1'b1;
                if (hc_end) begin
                    if (!hph) begin                          // middle of the bit
                        if (cur_bit) cc_tx <= ~cc_tx;
                        hph <= 1'b1;
                        // CRC over data nibbles, once per symbol
                        if (seg == G_DATA && bi == 3'd0 && in_data) crc <= crc4(crc, cur_n);
                        if (seg == G_DATA && bi == 3'd0 && si == 5'd2 && !m_gc) sent_id <= cur_n[3:1];
                    end else begin                           // end of the bit
                        cc_tx <= ~cc_tx;                     // next bit's edge, or the trailing edge
                        hph   <= 1'b0;
                        if (last_bit) begin
                            tst <= cc_tx ? T_TAILL : T_TAILH;  // level after the trailing edge
                        end else begin
                            case (seg)
                                G_PRE:  if (pi == 6'd63) seg <= G_SOP; else pi <= pi + 6'd1;
                                G_SOP:  if (bi == 3'd4) begin
                                            bi <= 3'd0;
                                            if (si == 5'd3) begin seg <= G_DATA; si <= 5'd0; end
                                            else si <= si + 5'd1;
                                        end else bi <= bi + 3'd1;
                                G_DATA: if (bi == 3'd4) begin
                                            bi <= 3'd0;
                                            if (si == last_si) seg <= G_EOP; else si <= si + 5'd1;
                                        end else bi <= bi + 3'd1;
                                default: bi <= bi + 3'd1;    // EOP
                            endcase
                        end
                    end
                end
            end

            T_TAILH: begin                                   // ended high: hold 1 UI
                hc <= hc + 1'b1;
                if (hc == 2 * HALF - 1) begin
                    hc    <= {HW{1'b0}};
                    cc_tx <= 1'b0;
                    tst   <= T_TAILL;
                end
            end

            default: begin                                   // T_TAILL: hold low, release
                hc <= hc + 1'b1;
                if (hc == HALF - 1) begin
                    hc       <= {HW{1'b0}};
                    cc_tx_en <= 1'b0;
                    if (m_hr) begin
                        hr_sent <= 1'b1;
                        m_hr    <= 1'b0;
                        tst     <= T_IDLE;
                    end else if (m_gc) begin
                        m_gc <= 1'b0;
                        tst  <= msg_out ? T_WAITG : T_IDLE;  // keep waiting for ours
                    end else begin
                        tw  <= {TW{1'b0}};
                        tst <= T_WAITG;
                    end
                end
            end
            endcase
        end
    end

endmodule
