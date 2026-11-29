`default_nettype none
`timescale 1ns/1ps
// vdisp_1digit.v - contract voltage on ONE 7-segment digit.
//   AVS, step index 0 = 9.0 V ... 22 = 20.0 V, dp = ".5" (index bit 0):
//     9.0 V -> "q"    9.5 V -> "q."   (q: the 9 shape WITHOUT the bottom bar)
//     10.0 V -> "0"   13.5 V -> "3."  19.0 V -> "9" (normal 9, WITH the bottom bar)
//     20.0 V -> "F" (full)
//   5 V default -> "-",  no power -> blank,  output fault -> "E"
// Segment order {g,f,e,d,c,b,a}, active high (Tiny Tapeout demo board:
// uo_out[6:0] = a..g, uo_out[7] = dp).
module vdisp_1digit (
    input  wire [1:0] mode,            // 0 no power, 1 5 V default, 2 AVS
    input  wire [4:0] v_idx,           // 0 = 9.0 V ... 22 = 20.0 V
    input  wire       fault,
    output reg  [6:0] seg,
    output wire       dp
);
    always @(*) begin
        if (fault)               seg = 7'b1111001;   // E
        else if (mode == 2'd0)   seg = 7'b0000000;   // blank
        else if (mode == 2'd1)   seg = 7'b1000000;   // -
        else case (v_idx[4:1])                       // whole volts - 9
            4'd0:  seg = 7'b1100111;  // q  9 V  (a b c f g, no bottom bar)
            4'd1:  seg = 7'b0111111;  // 0  10 V
            4'd2:  seg = 7'b0000110;  // 1
            4'd3:  seg = 7'b1011011;  // 2
            4'd4:  seg = 7'b1001111;  // 3
            4'd5:  seg = 7'b1100110;  // 4
            4'd6:  seg = 7'b1101101;  // 5
            4'd7:  seg = 7'b1111101;  // 6
            4'd8:  seg = 7'b0000111;  // 7
            4'd9:  seg = 7'b1111111;  // 8
            4'd10: seg = 7'b1101111;  // 9  19 V (a b c d f g)
            default: seg = 7'b1110001;  // F  20 V
        endcase
    end
    assign dp = !fault && (mode == 2'd2) && v_idx[0];
endmodule
