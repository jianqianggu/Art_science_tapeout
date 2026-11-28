`default_nettype none
`timescale 1ns/1ps
// ui_buttons.v - UP / DOWN buttons: synchronized, sampled every 10 ms (which
// debounces them), one pulse per press.
module ui_buttons (
    input  wire clk,
    input  wire rst,
    input  wire tick_1ms,
    input  wire up_in,             // asynchronous, active high
    input  wire down_in,
    output reg  up_press,          // one-clock pulses
    output reg  down_press
);
    reg [3:0] smp;
    reg [1:0] sy_up, sy_dn;
    reg       lv_up, lv_dn;

    wire sample = tick_1ms && (smp == 4'd9);

    always @(posedge clk) begin
        sy_up      <= {sy_up[0], up_in};
        sy_dn      <= {sy_dn[0], down_in};
        up_press   <= 1'b0;
        down_press <= 1'b0;
        if (rst) begin
            smp   <= 4'd0;
            lv_up <= 1'b0;
            lv_dn <= 1'b0;
        end else begin
            if (tick_1ms) smp <= (smp == 4'd9) ? 4'd0 : smp + 4'd1;
            if (sample) begin
                lv_up      <= sy_up[1];
                lv_dn      <= sy_dn[1];
                up_press   <= sy_up[1] & ~lv_up;
                down_press <= sy_dn[1] & ~lv_dn;
            end
        end
    end
endmodule
