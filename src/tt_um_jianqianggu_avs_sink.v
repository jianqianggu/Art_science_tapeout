`default_nettype none
`timescale 1ns/1ps
// tt_um_jianqianggu_avs_sink.v - Tiny Tapeout top: USB PD SPR AVS sink
//
// Turns a USB-C charger with SPR AVS (e.g. Apple 40 W Dynamic / 60 W max) into
// an adjustable 10.0-20.0 V, 3 A supply. The whole USB PD stack is on chip;
// the daughterboard only has a comparator per CC line, a 1.2 V tri-state
// driver, VBUS detection and an eFuse. Sink policy:
//   5 V default -> AVS 10.0 V with Capability Mismatch (2.65 A offered)
//   -> charger asks Get_Sink_Cap, re-offers 3 A -> AVS 10.0 V @ 3.0 A.
// UP / DOWN then move the voltage in 0.5 V steps.
//
// Module map (each block is its own file with a documented interface):
//   tick_1ms      1 ms timebase
//   ui_buttons    UP / DOWN press pulses
//   pd_attach     Type-C attach / detach, plug orientation
//   pd_phy        PHY layer: pd_bmc_rx, pd_rx_framer, pd_tx_framer, pd_bmc_tx
//                 (with pd_4b5b_enc / pd_4b5b_dec / pd_crc32)
//   pd_link       protocol rules: GoodCRC, retries, inter-frame gap, Hard Reset
//   pd_msg        message build / parse, MessageID, AVS APDO search
//   avs_sink_fsm  sink policy
//   out_guard     eFuse enable and fault latch
//   vdisp_1digit  voltage on one 7-segment digit
//
// Display (uo_out): volts above 10, dp = ".5": "0" = 10.0 V, "3." = 13.5 V,
//   "F" = 20.0 V, "-" = 5 V, blank = 0 V, "E" = output fault
// ui:  [0] UP, [1] DOWN, [2] CC1_RX, [3] CC2_RX (comparators, high above
//      ~0.55 V), [4] VBUS_DET, [5] FAULT_N
// uio: all outputs: [0] CC_TX (BMC level), [1] CC1_TX_EN, [2] CC2_TX_EN,
//      [3] OUT_EN, [4] FULL_3A, [5] ATTACHED, [6] LOAD_STANDBY, [7] FAULT

module tt_um_jianqianggu_avs_sink #(
    parameter integer CLK_HZ = 10_000_000
)(
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);

    wire rst = ~rst_n;

    // ---------------- timebase and buttons ----------------
    wire tick;
    tick_1ms #(.CLK_HZ(CLK_HZ)) u_tick (.clk(clk), .rst(rst), .tick(tick));

    wire p_up, p_dn;
    ui_buttons u_btn (
        .clk(clk), .rst(rst), .tick_1ms(tick),
        .up_in(ui_in[0]), .down_in(ui_in[1]),
        .up_press(p_up), .down_press(p_dn)
    );

    // ---------------- Type-C attach ----------------
    wire attached, cc2;
    pd_attach u_attach (
        .clk(clk), .rst(rst), .tick_1ms(tick),
        .vbus_det(ui_in[4]), .cc1_rx(ui_in[2]), .cc2_rx(ui_in[3]),
        .attached(attached), .cc2(cc2)
    );
    wire pd_rst = rst || !attached;

    // ---------------- USB PD stack ----------------
    wire       cc_tx, cc_tx_en;
    wire       phy_start, phy_hr, phy_done;
    wire [3:0] phy_len, phy_idx;
    wire [7:0] phy_data;
    wire       rx_valid, rx_end, rx_good, rx_hr, quiet;
    wire [7:0] rx_data;
    wire [5:0] rx_cnt;

    pd_phy #(.CLK_HZ(CLK_HZ)) u_phy (
        .clk(clk), .rst(pd_rst),
        .cc_rx(cc2 ? ui_in[3] : ui_in[2]), .cc_tx(cc_tx), .cc_tx_en(cc_tx_en),
        .tx_start(phy_start), .tx_hard_reset(phy_hr), .tx_len(phy_len),
        .tx_idx(phy_idx), .tx_data(phy_data), .tx_done(phy_done),
        .rx_valid(rx_valid), .rx_data(rx_data), .rx_cnt(rx_cnt),
        .rx_end(rx_end), .rx_good(rx_good), .rx_hr(rx_hr), .quiet(quiet)
    );

    wire       msg_req, msg_ok, msg_fail, hr_sent, msg_busy;
    wire [3:0] msg_len, msg_idx;
    wire [7:0] msg_data;
    wire       hr_send;

    pd_link #(.CLK_HZ(CLK_HZ), .SOURCE(1'b0)) u_link (
        .clk(clk), .rst(pd_rst),
        .tx_req(msg_req), .tx_hr(hr_send && attached), .tx_len(msg_len),
        .tx_idx(msg_idx), .tx_data(msg_data),
        .tx_ok(msg_ok), .tx_fail(msg_fail), .hr_sent(hr_sent), .tx_busy(msg_busy),
        .phy_tx_start(phy_start), .phy_tx_hard_reset(phy_hr), .phy_tx_len(phy_len),
        .phy_tx_idx(phy_idx), .phy_tx_data(phy_data), .phy_tx_done(phy_done),
        .rx_valid(rx_valid), .rx_data(rx_data), .rx_cnt(rx_cnt),
        .rx_end(rx_end), .rx_good(rx_good), .quiet(quiet)
    );

    wire        ev_caps, ev_acc, ev_rej, ev_rdy, ev_gsc, ev_hrx, ev_err, has_avs;
    wire [3:0]  avs_pos;
    wire [9:0]  i15, i20;
    wire [31:0] rdo, snk_pdo_5v, snk_pdo_avs;
    wire        rdo_send, snk_caps;

    pd_msg u_msg (
        .clk(clk), .rst(rst), .attached(attached),
        .tx_req(msg_req), .tx_len(msg_len), .tx_idx(msg_idx), .tx_data(msg_data),
        .tx_ok(msg_ok), .tx_fail(msg_fail), .hr_sent(hr_sent), .tx_busy(msg_busy),
        .rx_valid(rx_valid), .rx_data(rx_data), .rx_cnt(rx_cnt),
        .rx_end(rx_end), .rx_good(rx_good), .rx_hr(rx_hr),
        .ev_caps(ev_caps), .caps_has_avs(has_avs), .caps_avs_pos(avs_pos),
        .caps_i15(i15), .caps_i20(i20),
        .ev_accept(ev_acc), .ev_reject(ev_rej), .ev_ps_rdy(ev_rdy),
        .ev_get_sink_cap(ev_gsc), .ev_hard_reset_rx(ev_hrx), .ev_error(ev_err),
        .rdo(rdo), .rdo_send(rdo_send), .hard_reset_send(hr_send),
        .snk_caps_send(snk_caps), .snk_pdo_5v(snk_pdo_5v), .snk_pdo_avs(snk_pdo_avs)
    );

    // ---------------- sink policy ----------------
    wire [7:0] vbus;
    wire [6:0] ilim;
    wire [3:0] st;
    wire       standby;

    avs_sink_fsm u_sink (
        .clk(clk), .rst(rst), .tick_1ms(tick),
        .attached(attached),
        .ev_caps(ev_caps), .caps_has_avs(has_avs), .caps_avs_pos(avs_pos),
        .caps_i15(i15), .caps_i20(i20),
        .ev_accept(ev_acc), .ev_reject(ev_rej), .ev_ps_rdy(ev_rdy),
        .ev_error(ev_err), .ev_hard_reset_rx(ev_hrx),
        .ev_v_up(p_up), .ev_v_down(p_dn),
        .ev_get_sink_cap(ev_gsc),
        .snk_caps_send(snk_caps), .snk_pdo_5v(snk_pdo_5v), .snk_pdo_avs(snk_pdo_avs),
        .rdo(rdo), .rdo_send(rdo_send), .hard_reset_send(hr_send),
        .vbus_100mv(vbus), .ilim_50ma(ilim), .load_standby(standby), .state(st)
    );

    // ---------------- output switch and display ----------------
    localparam [3:0] ST_AVS_60W = 4'd6;

    wire out_en, fault;
    out_guard u_out (
        .clk(clk), .rst(rst), .attached(attached),
        .contract_full(st == ST_AVS_60W), .load_standby(standby),
        .fault_n(ui_in[5]), .out_en(out_en), .fault(fault)
    );

    wire [6:0] seg;
    wire       dp;
    vdisp_1digit u_disp (.vbus_100mv(vbus), .fault(fault), .seg(seg), .dp(dp));

    // ---------------- pins ----------------
    assign uo_out  = {dp, seg};
    assign uio_out = {fault, standby, attached, (ilim >= 7'd60), out_en,
                      cc_tx_en && cc2, cc_tx_en && !cc2, cc_tx};
    assign uio_oe  = 8'b1111_1111;

    wire _unused = &{ena, uio_in, ui_in[7:6], 1'b0};

endmodule
