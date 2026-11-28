`default_nettype none
`timescale 1ns/1ps
// pd_link.v - USB PD protocol layer rules (R3.2 chapter 6) on top of pd_phy:
//   * answers every good packet that is not a GoodCRC with a GoodCRC carrying
//     its MessageID, after the inter-frame gap (well inside tTransmit 195 us)
//   * sends a message, waits tReceive (~1 ms) for the GoodCRC with our
//     MessageID, retries nRetryCount = 2 times, then reports tx_fail
//   * waits for a quiet line (tInterFrameGap) before transmitting
//   * Hard Reset signaling has priority over everything
// Received bytes pass straight through to the message layer.
module pd_link #(
    parameter integer CLK_HZ = 10_000_000,
    parameter         SOURCE = 1'b0      // port power / data role in our GoodCRC
)(
    input  wire       clk,
    input  wire       rst,
    // message layer
    input  wire       tx_req,           // pulse: send the message in tx_len / tx_data
    input  wire       tx_hr,            // pulse: send Hard Reset signaling
    input  wire [3:0] tx_len,
    output wire [3:0] tx_idx,
    input  wire [7:0] tx_data,
    output reg        tx_ok,            // pulse: acknowledged
    output reg        tx_fail,          // pulse: not acknowledged after retries
    output reg        hr_sent,          // pulse
    output wire       tx_busy,
    // pd_phy
    output reg        phy_tx_start,
    output wire       phy_tx_hard_reset,
    output wire [3:0] phy_tx_len,
    input  wire [3:0] phy_tx_idx,
    output wire [7:0] phy_tx_data,
    input  wire       phy_tx_done,
    input  wire       rx_valid,
    input  wire [7:0] rx_data,
    input  wire [5:0] rx_cnt,
    input  wire       rx_end,
    input  wire       rx_good,
    input  wire       quiet
);
    localparam integer RCV   = CLK_HZ / 1000;            // tReceive ~1.0 ms
    localparam integer TW    = $clog2(RCV + 1);
    localparam [TW-1:0] RCV_R = RCV;

    localparam [1:0] L_IDLE = 2'd0, L_GAP = 2'd1, L_SEND = 2'd2, L_WAITG = 2'd3;

    reg [1:0]    lst;
    reg          snd_gc, snd_hr;        // what is on the wire in L_SEND
    reg          msg_p, msg_out, hr_p, gc_p;
    reg [2:0]    gc_id, sent_id;
    reg [1:0]    rc;                    // retries used
    reg [TW-1:0] tw;
    reg [4:0]    h_type;
    reg [2:0]    h_id, h_ndo;
    reg          h_ext;

    wire [15:0] gc_hdr = {1'b0, 3'd0, gc_id, SOURCE, 2'b10, SOURCE, 5'h01};
    wire        is_gc  = !h_ext && h_ndo == 3'd0 && h_type == 5'h01;

    assign tx_busy           = msg_p || msg_out;
    assign tx_idx            = phy_tx_idx;
    assign phy_tx_hard_reset = snd_hr;
    assign phy_tx_len        = snd_gc ? 4'd2 : tx_len;
    assign phy_tx_data       = snd_gc ? (phy_tx_idx[0] ? gc_hdr[15:8] : gc_hdr[7:0]) : tx_data;

    always @(posedge clk) begin
        tx_ok        <= 1'b0;
        tx_fail      <= 1'b0;
        hr_sent      <= 1'b0;
        phy_tx_start <= 1'b0;
        if (tx_req) msg_p <= 1'b1;
        if (tx_hr)  hr_p  <= 1'b1;

        if (rst) begin
            lst     <= L_IDLE;
            {snd_gc, snd_hr, msg_p, msg_out, hr_p, gc_p} <= 6'd0;
            gc_id   <= 3'd0;
            sent_id <= 3'd0;
            rc      <= 2'd0;
            tw      <= {TW{1'b0}};
            {h_type, h_id, h_ndo, h_ext} <= 12'd0;
        end else begin
            // ---- header of the packet being received ----
            if (rx_valid && rx_cnt == 6'd0) h_type <= rx_data[4:0];
            if (rx_valid && rx_cnt == 6'd1) begin
                h_ext <= rx_data[7];
                h_ndo <= rx_data[6:4];
                h_id  <= rx_data[3:1];
            end
            if (rx_end && rx_good) begin
                if (is_gc) begin
                    if (msg_out && lst == L_WAITG && h_id == sent_id) begin
                        msg_out <= 1'b0;
                        tx_ok   <= 1'b1;
                        lst     <= L_IDLE;
                    end
                end else begin
                    gc_p  <= 1'b1;
                    gc_id <= h_id;
                end
            end

            // ---- MessageID of the message we are sending (header byte 1) ----
            if (lst == L_SEND && !snd_gc && !snd_hr && phy_tx_idx == 4'd1) sent_id <= tx_data[3:1];

            // ---- transmit ----
            case (lst)
            L_IDLE, L_WAITG: begin
                if (lst == L_WAITG) begin
                    tw <= tw + 1'b1;
                    if (tw == RCV_R) begin
                        if (rc != 2'd2) begin
                            rc  <= rc + 2'd1;
                            lst <= L_GAP;
                        end else begin
                            msg_out <= 1'b0;
                            tx_fail <= 1'b1;
                            lst     <= L_IDLE;
                        end
                    end
                end
                if (hr_p) begin
                    {hr_p, msg_p, msg_out, gc_p} <= 4'b0000;
                    snd_hr       <= 1'b1;
                    snd_gc       <= 1'b0;
                    phy_tx_start <= 1'b1;
                    lst          <= L_SEND;
                end else if (gc_p && quiet) begin
                    gc_p         <= 1'b0;
                    snd_gc       <= 1'b1;
                    snd_hr       <= 1'b0;
                    phy_tx_start <= 1'b1;
                    lst          <= L_SEND;
                end else if (lst == L_IDLE && msg_p) begin
                    msg_p   <= 1'b0;
                    msg_out <= 1'b1;
                    rc      <= 2'd0;
                    lst     <= L_GAP;
                end
            end
            L_GAP: begin                                  // wait for a quiet line
                if (hr_p) lst <= L_IDLE;
                else if (gc_p) begin                      // a GoodCRC goes first
                    msg_p   <= 1'b1;
                    msg_out <= 1'b0;
                    lst     <= L_IDLE;
                end else if (quiet) begin
                    snd_gc       <= 1'b0;
                    snd_hr       <= 1'b0;
                    phy_tx_start <= 1'b1;
                    lst          <= L_SEND;
                end
            end
            default: begin                                // L_SEND
                if (phy_tx_done) begin
                    if (snd_hr) begin
                        snd_hr  <= 1'b0;
                        hr_sent <= 1'b1;
                        lst     <= L_IDLE;
                    end else if (snd_gc) begin
                        snd_gc <= 1'b0;
                        lst    <= msg_out ? L_WAITG : L_IDLE;   // keep waiting for ours
                    end else begin
                        tw  <= {TW{1'b0}};
                        lst <= L_WAITG;
                    end
                end
            end
            endcase
        end
    end
endmodule
