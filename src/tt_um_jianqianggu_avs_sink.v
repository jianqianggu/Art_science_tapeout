`default_nettype none
`timescale 1ns/1ps
// tt_um_jianqianggu_avs_sink.v - Tiny Tapeout top: USB PD SPR AVS sink
//
// Turns a USB-C charger with SPR AVS (e.g. Apple 40 W Dynamic / 60 W max) into
// an adjustable 9.0-20.0 V, 3 A supply. A FUSB302B on the daughterboard does
// the USB PD PHY; this chip drives it over I2C and runs the sink policy:
//   5 V default -> AVS 9.0 V at 2.0 A with Capability Mismatch (2.65 A offered)
//   -> charger asks Get_Sink_Cap, re-offers 3 A -> AVS 9.0 V @ 3.0 A.
// Compact 1x1 build: voltage as a 0.5 V step index, currents as 3/2/1 A
// classes, 10 ms policy timers, Reject or timeout -> Hard Reset.
// UP / DOWN then move the voltage in 0.5 V steps. OUT_EN switches the
// daughterboard's eFuse on only in the 3 A contract, and keeps it off during the
// first 5 V -> AVS transition.
//
// Display (one digit on uo_out): volts above 10, dp = ".5"
//   "q" = 9.0 V, "0" = 10.0 V, "3." = 13.5 V, "9" = 19.0 V, "F" = 20.0 V, "-" = 5 V, blank = 0 V,
//   "E" = output fault (FAULT_N went low), cleared by unplugging or reset
//
// uio: [0] SCL, [1] SDA (open drain, 4.7k pull-ups on the daughterboard),
//      [2] INT_N (unused), [3] FAULT_N in, [4] OUT_EN, [5] FULL_3A,
//      [6] ATTACHED, [7] LOAD_STANDBY

module tt_um_jianqianggu_avs_sink #(
    parameter integer CLK_HZ = 10_000_000,
    parameter integer I2C_HZ = 400_000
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
    wire        rdo_send, hr_send, snk_caps, standby, full, req_cm;
    wire [4:0]  req_idx, v_idx;
    wire [1:0]  req_cur, mode, cur15, cur20;
    wire [3:0]  st;
    wire        attached, ev_caps, ev_acc, ev_rej, ev_rdy, ev_gsc, ev_hrx, ev_err, has_avs;
    wire [3:0]  avs_pos;
    wire        scl_low, sda_low;

    avs_sink_fsm u_sink (
        .clk(clk), .rst(rst), .tick_10ms(sample),
        .attached(attached),
        .ev_caps(ev_caps), .caps_has_avs(has_avs), .cur15(cur15), .cur20(cur20),
        .ev_accept(ev_acc), .ev_reject(ev_rej), .ev_ps_rdy(ev_rdy),
        .ev_get_sink_cap(ev_gsc), .ev_error(ev_err), .ev_hard_reset_rx(ev_hrx),
        .ev_v_up(p_up), .ev_v_down(p_dn),
        .rdo_send(rdo_send), .req_idx(req_idx), .req_cur(req_cur), .req_cm(req_cm),
        .snk_caps_send(snk_caps), .hard_reset_send(hr_send),
        .mode(mode), .v_idx(v_idx), .full(full), .load_standby(standby), .state(st)
    );

    fusb302_ctrl #(.CLK_HZ(CLK_HZ), .I2C_HZ(I2C_HZ)) u_phy (
        .clk(clk), .rst(rst), .tick_1ms(tick_1ms),
        .scl_low(scl_low), .sda_low(sda_low), .sda_in(uio_in[1]),
        .attached(attached),
        .ev_caps(ev_caps), .caps_has_avs(has_avs), .caps_avs_pos(avs_pos),
        .caps_cur15(cur15), .caps_cur20(cur20),
        .ev_accept(ev_acc), .ev_reject(ev_rej), .ev_ps_rdy(ev_rdy),
        .ev_get_sink_cap(ev_gsc), .ev_hard_reset_rx(ev_hrx), .ev_error(ev_err),
        .req_idx(req_idx), .req_cur(req_cur), .req_cm(req_cm),
        .rdo_send(rdo_send), .hard_reset_send(hr_send), .snk_caps_send(snk_caps)
    );

    // ---------------- output enable and fault ----------------
    reg  fault;
    wire out_en = attached && full && !standby && !fault;

    always @(posedge clk) begin
        if (rst || !attached)          fault <= 1'b0;
        else if (out_en && !sy_flt[1]) fault <= 1'b1;   // eFuse pulled FAULT_N low
    end

    // ---------------- pins ----------------
    wire [6:0] seg;
    wire       dp;
    vdisp_1digit u_disp (.mode(mode), .v_idx(v_idx), .fault(fault), .seg(seg), .dp(dp));

    assign uo_out  = {dp, seg};
    assign uio_out = {standby, attached, full, out_en, 4'b0000};
    assign uio_oe  = {4'b1111, 2'b00, sda_low, scl_low};   // SCL/SDA: drive low or release

    wire _unused = &{ena, uio_in[7:4], uio_in[2], uio_in[0], ui_in[7:2], st, 1'b0};

endmodule
