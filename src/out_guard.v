`default_nettype none
`timescale 1ns/1ps
// out_guard.v - output switch control for the daughterboard eFuse.
// OUT_EN only in the full (3 A) AVS contract and not while the voltage is
// changing. A low FAULT_N while the output is on latches a fault (output off)
// until the charger is unplugged or the chip is reset.
module out_guard (
    input  wire clk,
    input  wire rst,
    input  wire attached,
    input  wire contract_full,     // sink FSM in the 3 A AVS state
    input  wire load_standby,      // sink FSM: voltage step in progress
    input  wire fault_n,           // eFuse fault, asynchronous, active low
    output wire out_en,
    output reg  fault
);
    reg [1:0] sy;

    assign out_en = attached && contract_full && !load_standby && !fault;

    always @(posedge clk) begin
        sy <= {sy[0], fault_n};
        if (rst || !attached)    fault <= 1'b0;
        else if (out_en && !sy[1]) fault <= 1'b1;
    end
endmodule
