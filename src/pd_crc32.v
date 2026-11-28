`default_nettype none
`timescale 1ns/1ps
// pd_crc32.v - USB PD CRC-32 (R3.2 5.6.2): polynomial 04C11DB7, init
// FFFFFFFF, bits taken LSB first (so the register shifts right with the
// reflected polynomial EDB88320). Same as the common CRC-32 ("123456789" ->
// CBF43926 after complementing).
//   init: load FFFFFFFF.   en: absorb one nibble d (bit 0 first).
//   crc_out: the complemented register = the 4 CRC bytes to transmit, LSB first.
//   ok: the register holds the residual DEBB20E3 (C704DD7B in spec bit order),
//       i.e. data followed by its CRC was received intact.
module pd_crc32 (
    input  wire        clk,
    input  wire        init,
    input  wire        en,
    input  wire [3:0]  d,
    output wire [31:0] crc_out,
    output wire        ok
);
    reg [31:0] c;

    function [31:0] step4;
        input [31:0] x;
        input [3:0]  b;
        integer k;
        reg [31:0] y;
        begin
            y = x;
            for (k = 0; k < 4; k = k + 1)
                y = (y >> 1) ^ ((y[0] ^ b[k]) ? 32'hEDB88320 : 32'h0);
            step4 = y;
        end
    endfunction

    always @(posedge clk) begin
        if (init)    c <= 32'hFFFFFFFF;
        else if (en) c <= step4(c, d);
    end

    assign crc_out = ~c;
    assign ok      = (c == 32'hDEBB20E3);
endmodule
