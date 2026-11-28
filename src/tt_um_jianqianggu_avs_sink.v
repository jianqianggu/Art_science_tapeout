`default_nettype none
`timescale 1ns/1ps
// tt_um_jianqianggu_avs_sink.v - Tiny Tapeout top: USB PD SPR AVS sink demo
//
// Three buttons: up (ui_in[0]), down (ui_in[1]) and reset (rst_n).
// After reset the built-in fake charger and the sink negotiate on their own:
//   5 V default -> AVS 10.0 V with Capability Mismatch (2.65 A offered)
//   -> charger re-advertises 3 A -> AVS 10.0 V @ 3.0 A.
// Up/down then move the AVS voltage in 0.5 V steps between 10.0 and 20.0 V.
//
// Display (one digit on uo_out): volts above 10, dp = ".5"
//   "0" = 10.0 V, "3." = 13.5 V, "F" = 20.0 V, "-" = 5 V, blank = 0 V
//
// uio_out[3:0] = sink state, [4] = load standby, [5] = 3 A contract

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

    reg [1:0] sy_up, sy_dn;
    reg       lv_up, lv_dn;
    reg       p_up,  p_dn;

    always @(posedge clk) begin
        sy_up <= {sy_up[0], ui_in[0]};
        sy_dn <= {sy_dn[0], ui_in[1]};
        p_up  <= 1'b0;
        p_dn  <= 1'b0;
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

    // ---------------- sink + built-in charger ----------------
    wire [31:0] rdo;
    wire        rdo_send, hr_send, standby;
    wire [7:0]  vbus;
    wire [6:0]  ilim;
    wire [3:0]  st;
    wire        ev_caps, ev_acc, ev_rej, ev_rdy, has_avs;
    wire [3:0]  avs_pos;
    wire [6:0]  i15, i20;
    wire        get_snk, snk_caps, snk_caps_ext;
    wire [31:0] snk_pdo_5v, snk_pdo_avs;
    wire [6:0]  snk_pdp;
    wire [7:0]  snk_modes;

    avs_sink_fsm u_sink (
        .clk(clk), .rst(rst), .tick_1ms(tick_1ms),
        .attached(1'b1),
        .ev_caps(ev_caps), .caps_has_avs(has_avs), .caps_avs_pos(avs_pos),
        .caps_i15(i15), .caps_i20(i20),
        .ev_accept(ev_acc), .ev_reject(ev_rej), .ev_ps_rdy(ev_rdy), .ev_error(1'b0),
        .ev_v_up(p_up), .ev_v_down(p_dn),
        .ev_get_sink_cap(get_snk), .ev_get_sink_cap_ext(1'b0),
        .snk_caps_send(snk_caps), .snk_caps_ext_send(snk_caps_ext),
        .snk_pdo_5v(snk_pdo_5v), .snk_pdo_avs(snk_pdo_avs),
        .snk_spr_pdp(snk_pdp), .snk_modes(snk_modes),
        .rdo(rdo), .rdo_send(rdo_send), .hard_reset_send(hr_send),
        .vbus_100mv(vbus), .ilim_50ma(ilim), .load_standby(standby), .state(st)
    );

    fake_source u_src (
        .clk(clk), .rst(rst), .tick_1ms(tick_1ms),
        .rdo(rdo), .rdo_send(rdo_send), .hard_reset(hr_send),
        .snk_caps(snk_caps), .snk_pdo_avs(snk_pdo_avs),
        .ev_caps(ev_caps), .ev_accept(ev_acc), .ev_reject(ev_rej), .ev_ps_rdy(ev_rdy),
        .ev_get_sink_cap(get_snk),
        .caps_has_avs(has_avs), .caps_avs_pos(avs_pos), .caps_i15(i15), .caps_i20(i20)
    );

    // ---------------- outputs ----------------
    wire [6:0] seg;
    wire       dp;
    vdisp_1digit u_disp (.vbus_100mv(vbus), .seg(seg), .dp(dp));

    assign uo_out  = {dp, seg};
    assign uio_out = {2'b00, (ilim >= 7'd60), standby, st};
    assign uio_oe  = 8'b0011_1111;

    wire _unused = &{ena, uio_in, ui_in[7:2], snk_caps_ext, snk_pdo_5v, snk_pdp, snk_modes, 1'b0};

endmodule
