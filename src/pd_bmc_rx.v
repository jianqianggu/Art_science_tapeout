`default_nettype none
`timescale 1ns/1ps
// pd_bmc_rx.v - BMC receiver (USB PD R3.2 5.8): CC comparator -> bits.
// Measures the time between edges: shorter than 0.75 UI is a half bit (two of
// them make a 1), longer is a 0. Bit rate 270-330 kbit/s.
//   mute:   1 while we transmit (our own edges are ignored, gap timer restarts)
//   idle:   no edge for 2.5 UI (a packet without EOP is over)
//   quiet:  no edge for ~30 us (tInterFrameGap passed: OK to transmit)
module pd_bmc_rx #(
    parameter integer CLK_HZ = 10_000_000
)(
    input  wire clk,
    input  wire rst,
    input  wire cc_rx,          // comparator output, asynchronous
    input  wire mute,
    output wire bit_valid,      // pulse
    output wire bit_val,
    output wire idle,
    output wire quiet
);
    localparam integer HALF   = (CLK_HZ + 300_000) / 600_000;   // half UI in clocks
    localparam integer TH     = (3 * HALF) / 2;
    localparam integer IDLE_T = 5 * HALF;
    localparam integer GAP    = CLK_HZ / 33_333 + 1;
    localparam integer RW     = $clog2(GAP + 1);
    localparam [RW-1:0] GAP_R  = GAP;
    localparam [RW-1:0] IDLE_R = IDLE_T;

    reg [2:0]    rs;            // 2-flop sync + 1 for edge detection
    reg [RW-1:0] rq;            // clocks since the last edge, saturating
    reg          half;

    wire edge_i  = (rs[2] ^ rs[1]) && !mute;
    wire short_i = (rq < TH);

    assign bit_valid = edge_i && (!short_i || half);
    assign bit_val   = short_i;                 // second short interval -> 1
    assign idle      = (rq >= IDLE_R);
    assign quiet     = (rq == GAP_R);

    always @(posedge clk) begin
        rs <= {rs[1:0], cc_rx};
        if (rst) begin
            rq   <= {RW{1'b0}};
            half <= 1'b0;
        end else begin
            if (edge_i || mute)  rq <= {RW{1'b0}};
            else if (rq != GAP_R) rq <= rq + 1'b1;
            if (edge_i) half <= short_i && !half;
        end
    end
endmodule
