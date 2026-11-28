`default_nettype none
`timescale 1ns/1ps
// pd_bmc_tx.v - BMC transmitter (USB PD R3.2 5.8.1): bits -> CC waveform.
// A transition at the start of every bit, a second one mid-bit for a 1.
// Starts by driving low for half a bit (the receiver may lose this first
// edge), ends with a trailing edge; if that leaves the line high it stays
// high for 1 UI, then drives low for tHoldLowBMC (>= 1 us) and releases.
//   start:    begin a frame (bit_val/bit_last describe the current bit)
//   bit_next: pulse when the current bit is done; the source advances
//   done:     pulse when the line has been released
// Slew-rate limiting (tRise/tFall >= 300 ns) is done on the daughterboard.
module pd_bmc_tx #(
    parameter integer CLK_HZ = 10_000_000
)(
    input  wire clk,
    input  wire rst,
    input  wire start,
    input  wire bit_val,
    input  wire bit_last,
    output reg  cc_tx,
    output reg  cc_tx_en,
    output reg  bit_next,
    output reg  done
);
    localparam integer HALF = (CLK_HZ + 300_000) / 600_000;
    localparam integer HW   = $clog2(2 * HALF + 1);

    localparam [2:0] S_IDLE = 3'd0, S_LEAD = 3'd1, S_BITS = 3'd2,
                     S_TAILH = 3'd3, S_TAILL = 3'd4;

    reg [2:0]    st;
    reg [HW-1:0] hc;
    reg          hph;                      // 1 = second half of the bit

    wire half_end = (hc == HALF - 1);

    always @(posedge clk) begin
        bit_next <= 1'b0;
        done     <= 1'b0;
        if (rst) begin
            st       <= S_IDLE;
            hc       <= {HW{1'b0}};
            hph      <= 1'b0;
            cc_tx    <= 1'b0;
            cc_tx_en <= 1'b0;
        end else begin
            case (st)
            S_IDLE: if (start) begin
                cc_tx_en <= 1'b1;
                cc_tx    <= 1'b0;
                hc       <= {HW{1'b0}};
                st       <= S_LEAD;
            end
            S_LEAD: begin
                hc <= half_end ? {HW{1'b0}} : hc + 1'b1;
                if (half_end) begin
                    cc_tx <= 1'b1;             // first bit's leading edge
                    hph   <= 1'b0;
                    st    <= S_BITS;
                end
            end
            S_BITS: begin
                hc <= half_end ? {HW{1'b0}} : hc + 1'b1;
                if (half_end) begin
                    if (!hph) begin            // mid-bit
                        if (bit_val) cc_tx <= ~cc_tx;
                        hph <= 1'b1;
                    end else begin             // end of bit: next bit's edge or the trailing edge
                        cc_tx <= ~cc_tx;
                        hph   <= 1'b0;
                        if (bit_last) st <= cc_tx ? S_TAILL : S_TAILH;
                        else          bit_next <= 1'b1;
                    end
                end
            end
            S_TAILH: begin                     // ended high: hold 1 UI, then low
                hc <= hc + 1'b1;
                if (hc == 2 * HALF - 1) begin
                    hc    <= {HW{1'b0}};
                    cc_tx <= 1'b0;
                    st    <= S_TAILL;
                end
            end
            default: begin                     // S_TAILL: hold low, then release
                hc <= hc + 1'b1;
                if (hc == HALF - 1) begin
                    hc       <= {HW{1'b0}};
                    cc_tx_en <= 1'b0;
                    done     <= 1'b1;
                    st       <= S_IDLE;
                end
            end
            endcase
        end
    end
endmodule
