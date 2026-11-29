`default_nettype none
`timescale 1ns/1ps
// vdisp_1digit.v - contract voltage on ONE 7-segment digit.
//   AVS: digit = volts above 10 (step index / 2), dp = ".5" (index bit 0)
//        10.0 V -> "0"   13.5 V -> "3."   20.0 V -> "F" (full)
//   5 V default -> "-",  no power -> blank,  output fault -> "E"
// Segment order {g,f,e,d,c,b,a}, active high (Tiny Tapeout demo board:
// uo_out[6:0] = a..g, uo_out[7] = dp).
module vdisp_1digit (
    input  wire [1:0] mode,            // 0 no power, 1 5 V default, 2 AVS
    input  wire [4:0] v_idx,           // 0 = 10.0 V ... 20 = 20.0 V
    input  wire       fault,
    output reg  [6:0] seg,
    output wire       dp
);
    always @(*) begin
        if (fault)               seg = 7'b1111001;   // E
        else if (mode == 2'd0)   seg = 7'b0000000;   // blank
        else if (mode == 2'd1)   seg = 7'b1000000;   // -
        else case (v_idx[4:1])
            4'd0: seg = 7'b0111111;  4'd1: seg = 7'b0000110;  4'd2: seg = 7'b1011011;
            4'd3: seg = 7'b1001111;  4'd4: seg = 7'b1100110;  4'd5: seg = 7'b1101101;
            4'd6: seg = 7'b1111101;  4'd7: seg = 7'b0000111;  4'd8: seg = 7'b1111111;
            4'd9: seg = 7'b1101111;  default: seg = 7'b1110001;   // F = 20.0 V
        endcase
    end
    assign dp = !fault && (mode == 2'd2) && v_idx[0];
endmodule
