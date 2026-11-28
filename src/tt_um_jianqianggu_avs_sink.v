`default_nettype none
`timescale 1ns/1ps
// tt_um_jianqianggu_avs_sink.v - Tiny Tapeout top: USB PD SPR AVS sink
//
// Turns a USB-C charger with SPR AVS (e.g. Apple 40 W Dynamic / 60 W max) into
// an adjustable 10.0-20.0 V, 3 A supply. The whole USB PD stack is on chip
// (BMC, 4b5b, CRC-32, GoodCRC, retries, Hard Reset); the daughterboard only
// has a comparator per CC line and a 1.2 V tri-state driver. Sink policy:
//   5 V default -> AVS 10.0 V with Capability Mismatch (2.65 A offered)
//   -> charger asks Get_Sink_Cap, re-offers 3 A -> AVS 10.0 V @ 3.0 A.
// UP / DOWN then move the voltage in 0.5 V steps. OUT_EN switches the
// daughterboard's eFuse on only in the 3 A contract and not during steps.
//
// Display (one digit on uo_out): volts above 10, dp = ".5"
//   "0" = 10.0 V, "3." = 13.5 V, "F" = 20.0 V, "-" = 5 V, blank = 0 V,
//   "E" = output fault (FAULT_N went low), cleared by unplugging or reset
//
// uio: [0] CC1_RX in, [1] CC2_RX in (comparators, high above ~0.55 V),
//      [2] VBUS_DET in, [3] FAULT_N in, [4] CC_TX out (BMC level),
//      [5] CC1_TX_EN out, [6] CC2_TX_EN out, [7] OUT_EN out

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

    // ---------------- shared 1 ms tick ----------------
    localparam integer TPM = (CLK_HZ >= 2000) ? (CLK_HZ / 1000) : 1;
    localparam integer PW  = (TPM > 1) ? $clog2(TPM) : 1;

    reg  [PW-1:0] pre;
    wire          tick_1ms = (TPM == 1) ? 1'b1 : (pre == TPM - 1);

    always @(posedge clk) begin
        if (rst || tick_1ms) pre <= {PW{1'b0}};
        else                 pre <= pre + 1'b1;
    end

    // ---------------- buttons: sample every 10 ms ----------------
    reg  [3:0] smp_cnt;
    wire       sample = tick_1ms && (smp_cnt == 4'd9);

    always @(posedge clk) begin
        if (rst)           smp_cnt <= 4'd0;
        else if (tick_1ms) smp_cnt <= (smp_cnt == 4'd9) ? 4'd0 : smp_cnt + 4'd1;
    end

    reg [1:0] sy_up, sy_dn, sy_flt;
    reg       lv_up, lv_dn;
    reg       p_up,  p_dn;

    always @(posedge clk) begin
        sy_up  <= {sy_up[0],  ui_in[0]};
        sy_dn  <= {sy_dn[0],  ui_in[1]};
        sy_flt <= {sy_flt[0], uio_in[3]};
        p_up   <= 1'b0;
        p_dn   <= 1'b0;
        if (rst) begin
            lv_up <= 1'b0;
            lv_dn <= 1'b0;
        end else if (sample) begin
            lv_up <= sy_up[1];
            lv_dn <= sy_dn[1];
            p_up  <= sy_up[1] & ~lv_up;          // press = rising edge
            p_dn  <= sy_dn[1] & ~lv_dn;
        end
    end

    // ---------------- sink policy + FUSB302B driver ----------------
    wire [31:0] rdo, snk_pdo_5v, snk_pdo_avs;
    wire        rdo_send, hr_send, snk_caps, standby;
    wire [7:0]  vbus;
    wire [6:0]  ilim;
    wire [3:0]  st;
    wire        attached, ev_caps, ev_acc, ev_rej, ev_rdy, ev_gsc, ev_hrx, ev_err, has_avs;
    wire [3:0]  avs_pos;
    wire [9:0]  i15, i20;
    wire        cc_tx, cc1_tx_en, cc2_tx_en;

    avs_sink_fsm u_sink (
        .clk(clk), .rst(rst), .tick_1ms(tick_1ms),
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

    pd_ctrl #(.CLK_HZ(CLK_HZ)) u_pd (
        .clk(clk), .rst(rst), .tick_1ms(tick_1ms),
        .cc1_rx(uio_in[0]), .cc2_rx(uio_in[1]), .vbus_det(uio_in[2]),
        .cc_tx(cc_tx), .cc1_tx_en(cc1_tx_en), .cc2_tx_en(cc2_tx_en),
        .attached(attached),
        .ev_caps(ev_caps), .caps_has_avs(has_avs), .caps_avs_pos(avs_pos),
        .caps_i15(i15), .caps_i20(i20),
        .ev_accept(ev_acc), .ev_reject(ev_rej), .ev_ps_rdy(ev_rdy),
        .ev_get_sink_cap(ev_gsc), .ev_hard_reset_rx(ev_hrx), .ev_error(ev_err),
        .rdo(rdo), .rdo_send(rdo_send), .hard_reset_send(hr_send),
        .snk_caps_send(snk_caps), .snk_pdo_5v(snk_pdo_5v), .snk_pdo_avs(snk_pdo_avs)
    );

    // ---------------- output enable and fault ----------------
    localparam [3:0] ST_AVS_60W = 4'd6;

    reg  fault;
    wire out_en = attached && (st == ST_AVS_60W) && !standby && !fault;

    always @(posedge clk) begin
        if (rst || !attached)          fault <= 1'b0;
        else if (out_en && !sy_flt[1]) fault <= 1'b1;   // eFuse pulled FAULT_N low
    end

    // ---------------- pins ----------------
    wire [6:0] seg;
    wire       dp;
    vdisp_1digit u_disp (.vbus_100mv(vbus), .fault(fault), .seg(seg), .dp(dp));

    assign uo_out  = {dp, seg};
    assign uio_out = {out_en, cc2_tx_en, cc1_tx_en, cc_tx, 4'b0000};
    assign uio_oe  = 8'b1111_0000;

    wire _unused = &{ena, uio_in[7:4], ui_in[7:2], ilim, 1'b0};

endmodule
