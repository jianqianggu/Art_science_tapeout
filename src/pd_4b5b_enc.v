`default_nettype none
`timescale 1ns/1ps
// pd_4b5b_enc.v - 4b5b data encoder (USB PD R3.2 Table 5.1).
// Symbol bit 0 is sent first on the wire. K-codes are not encoded here;
// they are constants in the framers.
module pd_4b5b_enc (
    input  wire [3:0] d,
    output reg  [4:0] s
);
    always @(*) begin
        case (d)
            4'h0: s = 5'b11110;  4'h1: s = 5'b01001;  4'h2: s = 5'b10100;  4'h3: s = 5'b10101;
            4'h4: s = 5'b01010;  4'h5: s = 5'b01011;  4'h6: s = 5'b01110;  4'h7: s = 5'b01111;
            4'h8: s = 5'b10010;  4'h9: s = 5'b10011;  4'hA: s = 5'b10110;  4'hB: s = 5'b10111;
            4'hC: s = 5'b11010;  4'hD: s = 5'b11011;  4'hE: s = 5'b11100;  default: s = 5'b11101;
        endcase
    end
endmodule
