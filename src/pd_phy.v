`default_nettype none
`timescale 1ns/1ps
// pd_phy.v - USB PD physical layer (R3.2 chapter 5) on one CC line:
// pd_bmc_rx -> pd_rx_framer for receive, pd_tx_framer -> pd_bmc_tx for
// transmit. Packet-level interface; no protocol rules (GoodCRC, retries).
module pd_phy #(
    parameter integer CLK_HZ = 10_000_000
)(
    input  wire       clk,
    input  wire       rst,
    // CC line (daughterboard)
    input  wire       cc_rx,
    output wire       cc_tx,
    output wire       cc_tx_en,
    // transmit one packet
    input  wire       tx_start,        // pulse
    input  wire       tx_hard_reset,   // with tx_start: send Hard Reset signaling instead
    input  wire [3:0] tx_len,
    output wire [3:0] tx_idx,
    input  wire [7:0] tx_data,
    output wire       tx_done,         // pulse: line released
    // receive
    output wire       rx_valid,
    output wire [7:0] rx_data,
    output wire [5:0] rx_cnt,
    output wire       rx_end,
    output wire       rx_good,
    output wire       rx_hr,
    output wire       quiet            // inter-frame gap has passed
);
    wire bit_valid, bit_val, idle;
    wire tbit, tlast, tnext;

    pd_bmc_rx #(.CLK_HZ(CLK_HZ)) u_bmc_rx (
        .clk(clk), .rst(rst), .cc_rx(cc_rx), .mute(cc_tx_en),
        .bit_valid(bit_valid), .bit_val(bit_val), .idle(idle), .quiet(quiet)
    );

    pd_rx_framer u_rx (
        .clk(clk), .rst(rst), .bit_valid(bit_valid), .bit_val(bit_val), .idle(idle),
        .rx_valid(rx_valid), .rx_data(rx_data), .rx_cnt(rx_cnt),
        .rx_end(rx_end), .rx_good(rx_good), .rx_hr(rx_hr)
    );

    pd_tx_framer u_tx (
        .clk(clk), .rst(rst), .start(tx_start), .hard_reset(tx_hard_reset),
        .len(tx_len), .idx(tx_idx), .data(tx_data),
        .bit_next(tnext), .bit_val(tbit), .bit_last(tlast)
    );

    pd_bmc_tx #(.CLK_HZ(CLK_HZ)) u_bmc_tx (
        .clk(clk), .rst(rst), .start(tx_start), .bit_val(tbit), .bit_last(tlast),
        .cc_tx(cc_tx), .cc_tx_en(cc_tx_en), .bit_next(tnext), .done(tx_done)
    );
endmodule
