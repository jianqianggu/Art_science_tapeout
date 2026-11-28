`default_nettype none
`timescale 1ns/1ps
// pd_rx_framer.v - receive framing (USB PD R3.2 5.4-5.6): bits -> bytes.
// Finds SOP (Sync-1 x3, Sync-2) or Hard Reset (RST-1 x3, RST-2), accepting
// 3 of 4 K-codes; then collects 5-bit symbols (bit 0 first), 4b5b-decodes
// them into bytes (low nibble first) and checks CRC-32 at EOP.
// SOP' / SOP'' packets are not detected, so they are ignored.
//   rx_valid/rx_data/rx_cnt: every byte, including the 4 CRC bytes
//   rx_end + rx_good: packet over; good = EOP seen, CRC residual OK, >= 6 bytes
//   rx_hr: Hard Reset signaling received
module pd_rx_framer (
    input  wire       clk,
    input  wire       rst,
    input  wire       bit_valid,
    input  wire       bit_val,
    input  wire       idle,
    output reg        rx_valid,
    output reg  [7:0] rx_data,
    output reg  [5:0] rx_cnt,
    output reg        rx_end,
    output reg        rx_good,
    output reg        rx_hr
);
    localparam [4:0] K_SYNC1 = 5'h18, K_SYNC2 = 5'h11, K_RST1 = 5'h07,
                     K_RST2  = 5'h19, K_EOP   = 5'h0D;

    function os3of4;
        input [19:0] w;
        input [4:0]  k1, k2, k3, k4;
        reg [2:0] n;
        begin
            n = (w[4:0] == k1) + (w[9:5] == k2) + (w[14:10] == k3) + (w[19:15] == k4);
            os3of4 = (n >= 3'd3);
        end
    endfunction

    reg [19:0] sr;
    reg        in_pkt;
    reg [2:0]  sb;              // bits of the current symbol so far
    reg        nib_hi;
    reg [3:0]  nlo;
    reg [5:0]  bc;              // bytes so far

    wire [19:0] sr_n = {bit_val, sr[19:1]};
    wire [4:0]  sym  = sr_n[19:15];
    wire        dv;
    wire [3:0]  dn;

    pd_4b5b_dec u_dec (.s(sym), .valid(dv), .d(dn));

    reg  crc_init, crc_en;
    wire crc_ok;
    wire [31:0] crc_unused;
    pd_crc32 u_crc (.clk(clk), .init(crc_init), .en(crc_en), .d(dn),
                    .crc_out(crc_unused), .ok(crc_ok));

    wire sym_done = bit_valid && in_pkt && (sb == 3'd4);

    always @(*) begin
        crc_init = bit_valid && !in_pkt;            // reset while hunting for SOP
        crc_en   = sym_done && (sym != K_EOP) && dv;
    end

    always @(posedge clk) begin
        rx_valid <= 1'b0;
        rx_end   <= 1'b0;
        rx_hr    <= 1'b0;
        if (rst) begin
            sr      <= 20'd0;
            in_pkt  <= 1'b0;
            sb      <= 3'd0;
            nib_hi  <= 1'b0;
            nlo     <= 4'd0;
            bc      <= 6'd0;
            rx_data <= 8'd0;
            rx_cnt  <= 6'd0;
            rx_good <= 1'b0;
        end else if (bit_valid) begin
            sr <= sr_n;
            if (!in_pkt) begin
                if (os3of4(sr_n, K_SYNC1, K_SYNC1, K_SYNC1, K_SYNC2)) begin
                    in_pkt <= 1'b1;
                    sb     <= 3'd0;
                    nib_hi <= 1'b0;
                    bc     <= 6'd0;
                end else if (os3of4(sr_n, K_RST1, K_RST1, K_RST1, K_RST2)) begin
                    rx_hr <= 1'b1;
                    sr    <= 20'd0;
                end
            end else if (sb != 3'd4) begin
                sb <= sb + 3'd1;
            end else begin                              // a whole symbol
                sb <= 3'd0;
                if (sym == K_EOP) begin
                    in_pkt  <= 1'b0;
                    rx_end  <= 1'b1;
                    rx_good <= crc_ok && !nib_hi && (bc >= 6'd6);
                end else if (dv) begin
                    if (!nib_hi) begin
                        nlo    <= dn;
                        nib_hi <= 1'b1;
                    end else begin
                        nib_hi   <= 1'b0;
                        rx_valid <= 1'b1;
                        rx_data  <= {dn, nlo};
                        rx_cnt   <= bc;
                        bc       <= bc + 6'd1;
                    end
                end else begin                          // bad symbol: drop the packet
                    in_pkt  <= 1'b0;
                    rx_end  <= 1'b1;
                    rx_good <= 1'b0;
                end
            end
        end else if (in_pkt && idle) begin              // line went idle mid-packet
            in_pkt  <= 1'b0;
            rx_end  <= 1'b1;
            rx_good <= 1'b0;
        end
    end
endmodule
