`default_nettype none
`timescale 1ns / 1ps

/* Testbench: the chip, and a behavioral FUSB302B with a 140 W EPR charger
   behind it (fusb302_model.v) on its I2C pins.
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

  // ---------------- FUSB302B + EPR charger ----------------
  fusb302_model #(.CLK_HZ(TB_CLK_HZ)) phy (
      .clk(clk), .scl(scl), .sda(sda), .sda_low(m_sda_low),
      .cc1_active(cc1_active)
  );

endmodule
