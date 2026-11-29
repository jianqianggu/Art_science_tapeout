`default_nettype none
`timescale 1ns/1ps
// vdisp_1digit.v - contract voltage on ONE 7-segment digit.
//   EPR AVS, step index 0 = 15.0 V ... 26 = 28.0 V: volts above 15 as a hex
//   digit, dp = ".5" (index bit 0):
//     15.0 V -> "0"   15.5 V -> "0."   24.0 V -> "9"
//     25.0 V -> "A"   26.0 V -> "b"    27.0 V -> "C"   28.0 V -> "d"
//   5 V -> "-",  no power -> blank,  output fault -> "E"
// Segment order {g,f,e,d,c,b,a}, active high (Tiny Tapeout demo board:
// uo_out[6:0] = a..g, uo_out[7] = dp).
module vdisp_1digit (
    input  wire [1:0] mode,            // 0 no power, 1 5 V, 2 EPR AVS
    input  wire [4:0] v_idx,           // 0 = 15.0 V ... 26 = 28.0 V
    input  wire       fault,
    output reg  [6:0] seg,
    output wire       dp
);
    always @(*) begin
        if (fault)               seg = 7'b1111001;   // E
        else if (mode == 2'd0)   seg = 7'b0000000;   // blank
        else if (mode == 2'd1)   seg = 7'b1000000;   // -
        else case (v_idx[4:1])                       // whole volts - 15
            4'd0:  seg = 7'b0111111;  // 0  15 V
            4'd1:  seg = 7'b0000110;  // 1
            4'd2:  seg = 7'b1011011;  // 2
            4'd3:  seg = 7'b1001111;  // 3
            4'd4:  seg = 7'b1100110;  // 4
            4'd5:  seg = 7'b1101101;  // 5  20 V
            4'd6:  seg = 7'b1111101;  // 6
            4'd7:  seg = 7'b0000111;  // 7
            4'd8:  seg = 7'b1111111;  // 8
            4'd9:  seg = 7'b1101111;  // 9  24 V
            4'd10: seg = 7'b1110111;  // A  25 V
            4'd11: seg = 7'b1111100;  // b  26 V
            4'd12: seg = 7'b0111001;  // C  27 V
            default: seg = 7'b1011110;  // d  28 V
        endcase
    end
    assign dp = !fault && (mode == 2'd2) && v_idx[0];
endmodule
