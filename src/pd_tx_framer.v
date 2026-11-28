`default_nettype none
`timescale 1ns/1ps
// pd_tx_framer.v - transmit framing (USB PD R3.2 5.4-5.6): packet -> bits.
// Bit sequence: 64-bit preamble (0,1,0,1...), then either
//   SOP (Sync-1 x3, Sync-2), len bytes (header + data), 4 CRC-32 bytes, EOP
//   or Hard Reset (RST-1 x3, RST-2) when hard_reset is set at start.
// Bytes are 4b5b-encoded low nibble first, symbols bit 0 first. The packet
// bytes are read from the builder through idx / data.
module pd_tx_framer (
    input  wire       clk,
    input  wire       rst,
    input  wire       start,           // pulse, with hard_reset and len valid
    input  wire       hard_reset,
    input  wire [3:0] len,             // header + data bytes (2..11)
    output wire [3:0] idx,             // byte wanted on data
    input  wire [7:0] data,
    input  wire       bit_next,        // from pd_bmc_tx: advance one bit
    output wire       bit_val,
    output wire       bit_last
);
    localparam [4:0] K_SYNC1 = 5'h18, K_SYNC2 = 5'h11, K_RST1 = 5'h07,
                     K_RST2  = 5'h19, K_EOP   = 5'h0D;
    localparam [1:0] G_PRE = 2'd0, G_SOP = 2'd1, G_DATA = 2'd2, G_EOP = 2'd3;

    reg [1:0] seg;
    reg [5:0] pi;                       // preamble bit
    reg [4:0] si;                       // symbol (nibble) index
    reg [2:0] bi;                       // bit within the symbol
    reg       m_hr;
    reg [3:0] len_r;

    wire [3:0]  tb      = si[4:1];      // byte index
    wire        in_data = (tb < len_r);
    wire [3:0]  ck      = tb - len_r;   // CRC byte 0..3
    wire [31:0] crc_out;
    wire [7:0]  crc_b   = (ck[1:0] == 2'd0) ? crc_out[7:0]   : (ck[1:0] == 2'd1) ? crc_out[15:8] :
                          (ck[1:0] == 2'd2) ? crc_out[23:16] : crc_out[31:24];
    wire [7:0]  cur_b   = in_data ? data : crc_b;
    wire [3:0]  cur_n   = si[0] ? cur_b[7:4] : cur_b[3:0];
    wire [4:0]  enc_s;

    pd_4b5b_enc u_enc (.d(cur_n), .s(enc_s));

    wire crc_ok_unused;
    pd_crc32 u_crc (.clk(clk), .init(start), .en(bit_next && seg == G_DATA && bi == 3'd4 && in_data),
                    .d(cur_n), .crc_out(crc_out), .ok(crc_ok_unused));

    wire [4:0] sym = (seg == G_SOP)  ? ((si < 5'd3) ? (m_hr ? K_RST1 : K_SYNC1)
                                                    : (m_hr ? K_RST2 : K_SYNC2)) :
                     (seg == G_DATA) ? enc_s : K_EOP;
    wire [4:0] last_si = {len_r, 1'b0} + 5'd7;           // 2 * (len + 4) - 1

    assign idx      = tb;
    assign bit_val  = (seg == G_PRE) ? pi[0] : sym[bi];
    assign bit_last = (bi == 3'd4) && ((seg == G_EOP) || (m_hr && seg == G_SOP && si == 5'd3));

    always @(posedge clk) begin
        if (rst) begin
            seg   <= G_PRE;
            pi    <= 6'd0;
            si    <= 5'd0;
            bi    <= 3'd0;
            m_hr  <= 1'b0;
            len_r <= 4'd2;
        end else if (start) begin
            seg   <= G_PRE;
            pi    <= 6'd0;
            si    <= 5'd0;
            bi    <= 3'd0;
            m_hr  <= hard_reset;
            len_r <= len;
        end else if (bit_next) begin
            case (seg)
                G_PRE:  if (pi == 6'd63) seg <= G_SOP; else pi <= pi + 6'd1;
                G_SOP:  if (bi == 3'd4) begin
                            bi <= 3'd0;
                            if (si == 5'd3) begin seg <= G_DATA; si <= 5'd0; end
                            else si <= si + 5'd1;
                        end else bi <= bi + 3'd1;
                G_DATA: if (bi == 3'd4) begin
                            bi <= 3'd0;
                            if (si == last_si) seg <= G_EOP; else si <= si + 5'd1;
                        end else bi <= bi + 3'd1;
                default: bi <= bi + 3'd1;                // EOP
            endcase
        end
    end
endmodule
