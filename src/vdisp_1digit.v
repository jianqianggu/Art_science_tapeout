`default_nettype none
`timescale 1ns/1ps
// vdisp_1digit.v
// Shows a 10.0 - 20.0 V contract voltage (0.5 V steps) on ONE 7-segment digit.
//
//   digit = volts above 10:  10.0 V -> "0"   13.5 V -> "3."   20.0 V -> "F" (full)
//   decimal point lit              = ".5"
//   below 10 V (5 V default)       -> "-"
//   0 V (hard reset / detached)    -> blank
//   output fault (eFuse tripped)   -> "E"
//
// Purely combinational. Segment order is {g,f,e,d,c,b,a}, active high
// (matches the Tiny Tapeout demo board: uo_out[6:0] = a..g, uo_out[7] = dp).

module vdisp_1digit #(
    parameter ACTIVE_LOW = 1'b0
)(
    input  wire [7:0] vbus_100mv,
    input  wire       fault,
    output wire [6:0] seg,
    output wire       dp
);

    wire [7:0] r = vbus_100mv - 8'd100;        // 0..100 when in range

    reg [3:0] d;
    always @(*) begin
        if      (r >= 8'd100) d = 4'd10;
        else if (r >= 8'd90)  d = 4'd9;
        else if (r >= 8'd80)  d = 4'd8;
        else if (r >= 8'd70)  d = 4'd7;
        else if (r >= 8'd60)  d = 4'd6;
        else if (r >= 8'd50)  d = 4'd5;
        else if (r >= 8'd40)  d = 4'd4;
        else if (r >= 8'd30)  d = 4'd3;
        else if (r >= 8'd20)  d = 4'd2;
        else if (r >= 8'd10)  d = 4'd1;
        else                  d = 4'd0;
    end

    wire [7:0] rem  = r - {d, 3'b000} - {3'b000, d, 1'b0};   // r - 10*d
    wire       half = (rem != 8'd0);

    reg [6:0] p;
    always @(*) begin
        case (d)
            4'd0:  p = 7'b0111111;
            4'd1:  p = 7'b0000110;
            4'd2:  p = 7'b1011011;
            4'd3:  p = 7'b1001111;
            4'd4:  p = 7'b1100110;
            4'd5:  p = 7'b1101101;
            4'd6:  p = 7'b1111101;
            4'd7:  p = 7'b0000111;
            4'd8:  p = 7'b1111111;
            4'd9:  p = 7'b1101111;
            default: p = 7'b1110001;                // "F" = 20.0 V (full)
        endcase
    end

    wire       zero  = (vbus_100mv == 8'd0);
    wire       below = (vbus_100mv < 8'd100);
    wire [6:0] pat   = fault ? 7'b1111001 :            // "E"
                       zero  ? 7'b0000000 : below ? 7'b1000000 : p;
    wire       dot   = !fault && !below && half;

    assign seg = pat ^ {7{ACTIVE_LOW}};
    assign dp  = dot ^ ACTIVE_LOW;

endmodule
