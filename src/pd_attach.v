`default_nettype none
`timescale 1ns/1ps
// pd_attach.v - USB Type-C sink attach / detach and plug orientation.
// Attached when VBUS_DET is high and exactly one CC comparator sees the
// charger's Rp, both stable for 20 ms (tCCDebounce is 100-200 ms; 20 ms is
// enough for a demo). That CC line is the active one (cc2 = 1: CC2).
// Detached when VBUS_DET stays low for 2 ms.
module pd_attach (
    input  wire clk,
    input  wire rst,
    input  wire tick_1ms,
    input  wire vbus_det,          // asynchronous
    input  wire cc1_rx,
    input  wire cc2_rx,
    output reg  attached,
    output reg  cc2
);
    reg [1:0] sv, s1, s2;
    reg [4:0] cnt;

    always @(posedge clk) begin
        sv <= {sv[0], vbus_det};
        s1 <= {s1[0], cc1_rx};
        s2 <= {s2[0], cc2_rx};
        if (rst) begin
            attached <= 1'b0;
            cc2      <= 1'b0;
            cnt      <= 5'd0;
        end else if (!attached) begin
            if (!(sv[1] && (s1[1] ^ s2[1]))) cnt <= 5'd0;
            else if (tick_1ms) begin
                cnt <= cnt + 5'd1;
                if (cnt == 5'd20) begin
                    attached <= 1'b1;
                    cc2      <= s2[1];
                    cnt      <= 5'd0;
                end
            end
        end else begin
            if (sv[1]) cnt <= 5'd0;
            else if (tick_1ms) begin
                cnt <= cnt + 5'd1;
                if (cnt == 5'd2) begin
                    attached <= 1'b0;
                    cnt      <= 5'd0;
                end
            end
        end
    end
endmodule
