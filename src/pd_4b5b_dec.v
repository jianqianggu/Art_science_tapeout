`default_nettype none
`timescale 1ns/1ps
// pd_4b5b_dec.v - 4b5b data decoder (USB PD R3.2 Table 5.1).
// valid = 0 for K-codes and error symbols.
module pd_4b5b_dec (
    input  wire [4:0] s,
    output reg        valid,
    output reg  [3:0] d
);
    always @(*) begin
        valid = 1'b1;
        case (s)
            5'b11110: d = 4'h0;  5'b01001: d = 4'h1;  5'b10100: d = 4'h2;  5'b10101: d = 4'h3;
            5'b01010: d = 4'h4;  5'b01011: d = 4'h5;  5'b01110: d = 4'h6;  5'b01111: d = 4'h7;
            5'b10010: d = 4'h8;  5'b10011: d = 4'h9;  5'b10110: d = 4'hA;  5'b10111: d = 4'hB;
            5'b11010: d = 4'hC;  5'b11011: d = 4'hD;  5'b11100: d = 4'hE;  5'b11101: d = 4'hF;
            default:  begin d = 4'h0; valid = 1'b0; end
        endcase
    end
endmodule
