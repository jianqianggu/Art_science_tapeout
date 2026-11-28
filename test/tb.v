`default_nettype none
`timescale 1ns / 1ps

/* Testbench: the chip on the CC wire with a USB PD charger model
   (pd_source_bmc.v, independent BMC/CRC implementation) whose policy is
   fake_source.v. cocotb (test.py) drives clk, rst_n, ena, ui_in.
*/
module tb ();

  // Dump the signals to a FST file. You can view it with gtkwave or surfer.
  initial begin
    $dumpfile("tb.fst");
    $dumpvars(0, tb);
    #1;
  end

`ifdef GL_TEST
  localparam integer TB_CLK_HZ = 10_000_000;   // netlist is built for 10 MHz
`else
  localparam integer TB_CLK_HZ = 3_000_000;    // RTL: 10 clocks per 3.33 us bit
`endif

  // Wire up the inputs and outputs:
  reg clk;
  reg rst_n;
  reg ena;
  reg [7:0] ui_in;
  wire [7:0] uo_out;
  wire [7:0] uio_out;
  wire [7:0] uio_oe;

  reg fault_n    = 1'b1;   // eFuse FAULT_N (pulled up on the daughterboard)
  reg cc1_active = 1'b1;   // plug orientation

  // ui:  [0] UP, [1] DOWN, [2] CC1_RX, [3] CC2_RX, [4] VBUS_DET, [5] FAULT_N
  // uio: [0] CC_TX, [1] CC1_TX_EN, [2] CC2_TX_EN, [3] OUT_EN, [4] FULL_3A,
  //      [5] ATTACHED, [6] LOAD_STANDBY, [7] FAULT (all outputs)
  wire cc1_rx, cc2_rx, vbus_det;
  wire [1:0] buttons = ui_in[1:0];          // cocotb / tb_local drive UP, DOWN via ui_in
  wire [7:0] ui_pins = {2'b00, fault_n, vbus_det, cc2_rx, cc1_rx, buttons};
  wire [7:0] uio_in = 8'h00;

`ifdef GL_TEST
  wire VPWR = 1'b1;
  wire VGND = 1'b0;
`endif

`ifdef GL_TEST
  tt_um_jianqianggu_avs_sink user_project (
`else
  tt_um_jianqianggu_avs_sink #(.CLK_HZ(TB_CLK_HZ)) user_project (
`endif

      // Include power ports for the Gate Level test:
`ifdef GL_TEST
      .VPWR(VPWR),
      .VGND(VGND),
`endif

      .ui_in  (ui_pins),  // Dedicated inputs
      .uo_out (uo_out),   // Dedicated outputs
      .uio_in (uio_in),   // IOs: Input path
      .uio_out(uio_out),  // IOs: Output path
      .uio_oe (uio_oe),   // IOs: Enable path (active high: 0=input, 1=output)
      .ena    (ena),      // enable - goes high when design is selected
      .clk    (clk),      // clock
      .rst_n  (rst_n)     // not reset
  );

  // ---------------- charger ----------------
  reg [31:0] tcnt = 0;
  wire tick_1ms = (tcnt == TB_CLK_HZ / 1000 - 1);
  always @(posedge clk) tcnt <= tick_1ms ? 0 : tcnt + 1;

  reg charger_init = 1'b1;
  initial #(2000) charger_init = 1'b0;

  wire        src_rst, src_rdo_send, src_snk;
  wire [31:0] src_rdo, src_snk_avs;
  wire        c_caps, c_acc, c_rej, c_rdy, c_gsc, c_has;
  wire [3:0]  c_pos;
  wire [6:0]  c_i15, c_i20;

  pd_source_bmc src (
      .clk(clk),
      .cc_tx(uio_out[0] === 1'b1), .cc1_tx_en(uio_out[1] === 1'b1), .cc2_tx_en(uio_out[2] === 1'b1),
      .cc1_rx(cc1_rx), .cc2_rx(cc2_rx), .vbus_det(vbus_det), .cc1_active(cc1_active),
      .src_rst(src_rst), .src_rdo(src_rdo), .src_rdo_send(src_rdo_send),
      .src_snk_caps(src_snk), .src_snk_avs(src_snk_avs),
      .ev_caps(c_caps), .ev_accept(c_acc), .ev_reject(c_rej), .ev_ps_rdy(c_rdy),
      .ev_get_sink_cap(c_gsc), .caps_i15(c_i15), .caps_i20(c_i20)
  );

  fake_source charger (
      .clk(clk), .rst(charger_init || src_rst), .tick_1ms(tick_1ms),
      .rdo(src_rdo), .rdo_send(src_rdo_send), .hard_reset(1'b0),
      .snk_caps(src_snk), .snk_pdo_avs(src_snk_avs),
      .ev_caps(c_caps), .ev_accept(c_acc), .ev_reject(c_rej), .ev_ps_rdy(c_rdy),
      .ev_get_sink_cap(c_gsc),
      .caps_has_avs(c_has), .caps_avs_pos(c_pos), .caps_i15(c_i15), .caps_i20(c_i20)
  );

endmodule
