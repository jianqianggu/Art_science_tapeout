`default_nettype none
`timescale 1ns / 1ps

/* Testbench: the chip, a behavioral FUSB302B (fusb302_model.v) on its I2C
   pins, and a charger policy (fake_source.v) behind the FUSB302B.
   cocotb (test.py) drives clk, rst_n, ena, ui_in and reads the outputs.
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
  localparam integer TB_CLK_HZ = 1_000_000;    // RTL: 1 MHz keeps the test fast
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
  reg cc1_active = 1'b1;   // plug orientation seen by the FUSB302B

  // Open-drain I2C with pull-ups: a pin is low when its output is enabled
  wire m_sda_low;
  wire scl = !(uio_oe[0] === 1'b1);
  wire sda = !((uio_oe[1] === 1'b1) || m_sda_low);
  wire [7:0] uio_in = {4'b0000, fault_n, 1'b1, sda, scl};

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

      .ui_in  (ui_in),    // Dedicated inputs
      .uo_out (uo_out),   // Dedicated outputs
      .uio_in (uio_in),   // IOs: Input path
      .uio_out(uio_out),  // IOs: Output path
      .uio_oe (uio_oe),   // IOs: Enable path (active high: 0=input, 1=output)
      .ena    (ena),      // enable - goes high when design is selected
      .clk    (clk),      // clock
      .rst_n  (rst_n)     // not reset
  );

  // ---------------- charger side ----------------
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

  fusb302_model #(.CLK_HZ(TB_CLK_HZ)) phy (
      .clk(clk), .scl(scl), .sda(sda), .sda_low(m_sda_low),
      .cc1_active(cc1_active),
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
