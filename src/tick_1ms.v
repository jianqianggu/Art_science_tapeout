`default_nettype none
`timescale 1ns/1ps
// tick_1ms.v - one-clock pulse every millisecond (shared timebase).
module tick_1ms #(
    parameter integer CLK_HZ = 10_000_000
)(
    input  wire clk,
    input  wire rst,
    output wire tick
);
    localparam integer TPM = (CLK_HZ >= 2000) ? (CLK_HZ / 1000) : 1;
    localparam integer PW  = (TPM > 1) ? $clog2(TPM) : 1;

    reg [PW-1:0] pre;
    assign tick = (TPM == 1) ? 1'b1 : (pre == TPM - 1);

    always @(posedge clk) begin
        if (rst || tick) pre <= {PW{1'b0}};
        else             pre <= pre + 1'b1;
    end
endmodule
