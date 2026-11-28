`default_nettype none
`timescale 1ns/1ps
// pd_ctrl.v
// Connects pd_phy (BMC on the CC wire) to avs_sink_fsm:
//   * attach: VBUS_DET high and exactly one CC comparator high (charger Rp)
//     for 20 ms; that CC is the active one (plug orientation). Detach when
//     VBUS_DET stays low for 2 ms.
//   * parses received packets as they stream in (Source_Capabilities: finds
//     the SPR AVS APDO) and turns good ones into events for the FSM,
//   * builds Request / Sink_Capabilities / Accept / Not_Supported messages,
//     keeps MessageIDCounter, filters repeated MessageIDs,
//   * Hard Reset in both directions, Soft_Reset -> Accept.

module pd_ctrl #(
    parameter integer CLK_HZ = 10_000_000
)(
    input  wire        clk,
    input  wire        rst,
    input  wire        tick_1ms,

    // Daughterboard
    input  wire        cc1_rx,            // comparator: CC1 above ~0.55 V
    input  wire        cc2_rx,
    input  wire        vbus_det,          // VBUS present
    output wire        cc_tx,             // BMC level to both drivers
    output wire        cc1_tx_en,
    output wire        cc2_tx_en,

    // To avs_sink_fsm
    output reg         attached,
    output reg         ev_caps,
    output reg         caps_has_avs,
    output reg  [3:0]  caps_avs_pos,
    output reg  [9:0]  caps_i15,          // 10 mA units (as in the APDO)
    output reg  [9:0]  caps_i20,
    output reg         ev_accept,
    output reg         ev_reject,
    output reg         ev_ps_rdy,
    output reg         ev_get_sink_cap,
    output reg         ev_hard_reset_rx,
    output reg         ev_error,

    // From avs_sink_fsm
    input  wire [31:0] rdo,
    input  wire        rdo_send,
    input  wire        hard_reset_send,
    input  wire        snk_caps_send,
    input  wire [31:0] snk_pdo_5v,
    input  wire [31:0] snk_pdo_avs
);

    // ------------------------------------------------------------------
    // Attach / orientation
    // ------------------------------------------------------------------
    reg [1:0] sv, s1, s2;
    reg [4:0] acnt;
    reg       cc2;

    always @(posedge clk) begin
        sv <= {sv[0], vbus_det};
        s1 <= {s1[0], cc1_rx};
        s2 <= {s2[0], cc2_rx};
    end

    // ------------------------------------------------------------------
    // PHY
    // ------------------------------------------------------------------
    reg        tx_req;
    wire [3:0] tx_idx;
    reg  [7:0] tx_data;
    wire       tx_ok, tx_fail, hr_sent, tx_busy;
    wire       rx_valid, rx_end, rx_good, rx_hr;
    wire [7:0] rx_data;
    wire [5:0] rx_cnt;
    wire       phy_tx, phy_en;

    localparam [1:0] K_ACC = 2'd0, K_REQ = 2'd1, K_SNK = 2'd2, K_NS = 2'd3;
    reg  [1:0] tx_kind;
    wire [3:0] tx_n   = (tx_kind == K_REQ) ? 4'd4 : (tx_kind == K_SNK) ? 4'd8 : 4'd0;

    pd_phy #(.CLK_HZ(CLK_HZ), .SOURCE(1'b0)) u_phy (
        .clk(clk), .rst(rst || !attached),
        .cc_rx(cc2 ? cc2_rx : cc1_rx), .cc_tx(phy_tx), .cc_tx_en(phy_en),
        .tx_req(tx_req), .tx_hr(hard_reset_send && attached),
        .tx_len(4'd2 + tx_n), .tx_idx(tx_idx), .tx_data(tx_data),
        .tx_ok(tx_ok), .tx_fail(tx_fail), .hr_sent(hr_sent), .tx_busy(tx_busy),
        .rx_valid(rx_valid), .rx_data(rx_data), .rx_cnt(rx_cnt),
        .rx_end(rx_end), .rx_good(rx_good), .rx_hr(rx_hr)
    );

    assign cc_tx     = phy_tx;
    assign cc1_tx_en = phy_en && attached && !cc2;
    assign cc2_tx_en = phy_en && attached &&  cc2;

    // ------------------------------------------------------------------
    // Message builder: header then data objects, byte tx_idx
    // ------------------------------------------------------------------
    reg  [2:0]  tx_id;
    wire [4:0]  tx_type = (tx_kind == K_ACC) ? 5'h03 : (tx_kind == K_REQ) ? 5'h02 :
                          (tx_kind == K_SNK) ? 5'h04 : 5'h10;
    // ext 0 | NDO | MessageID | power role 0 (sink) | rev 10b (3.0) | data role 0 (UFP) | type
    wire [15:0] tx_hdr  = {1'b0, 1'b0, tx_n[3:2], tx_id, 1'b0, 2'b10, 1'b0, tx_type};
    wire [3:0]  tk      = tx_idx - 4'd2;
    wire [31:0] tx_dw   = (tx_kind == K_REQ) ? rdo : tk[2] ? snk_pdo_avs : snk_pdo_5v;

    always @(*) begin
        if (tx_idx == 4'd0)      tx_data = tx_hdr[7:0];
        else if (tx_idx == 4'd1) tx_data = tx_hdr[15:8];
        else case (tk[1:0])
            2'd0:    tx_data = tx_dw[7:0];
            2'd1:    tx_data = tx_dw[15:8];
            2'd2:    tx_data = tx_dw[23:16];
            default: tx_data = tx_dw[31:24];
        endcase
    end

    // ------------------------------------------------------------------
    // Receive parse
    // ------------------------------------------------------------------
    reg [4:0] h_type;
    reg [2:0] h_id, h_ndo;
    reg       h_ext;
    reg [9:0] t_i15, t_i20;
    reg [2:0] t_pos;
    reg       found;
    reg [2:0] rx_id;
    reg       rx_v;
    reg       req_p, snk_p, acc_p, ns_p;

    wire       h_ctrl   = !h_ext && (h_ndo == 3'd0);
    wire       dup      = rx_v && (h_id == rx_id) && !(h_ctrl && h_type == 5'h0D);
    wire [5:0] dk       = rx_cnt - 6'd2;                 // data byte index
    wire       caps_msg = !h_ext && (h_type == 5'h01) && (h_ndo != 3'd0);

    // ------------------------------------------------------------------
    // Main
    // ------------------------------------------------------------------
    always @(posedge clk) begin
        ev_caps          <= 1'b0;
        ev_accept        <= 1'b0;
        ev_reject        <= 1'b0;
        ev_ps_rdy        <= 1'b0;
        ev_get_sink_cap  <= 1'b0;
        ev_hard_reset_rx <= 1'b0;
        ev_error         <= 1'b0;
        tx_req           <= 1'b0;

        if (rdo_send)      req_p <= 1'b1;
        if (snk_caps_send) snk_p <= 1'b1;

        if (rst) begin
            attached     <= 1'b0;
            acnt         <= 5'd0;
            cc2          <= 1'b0;
            caps_has_avs <= 1'b0;
            caps_avs_pos <= 4'd0;
            caps_i15     <= 10'd0;
            caps_i20     <= 10'd0;
            tx_kind      <= K_ACC;
            tx_id        <= 3'd0;
            {h_type, h_id, h_ndo, h_ext} <= 12'd0;
            t_i15        <= 10'd0;
            t_i20        <= 10'd0;
            t_pos        <= 3'd0;
            found        <= 1'b0;
            rx_id        <= 3'd0;
            rx_v         <= 1'b0;
            {req_p, snk_p, acc_p, ns_p} <= 4'b0000;
        end else if (!attached) begin
            // VBUS and exactly one CC with Rp, stable for 20 ms
            {req_p, snk_p, acc_p, ns_p} <= 4'b0000;
            tx_id <= 3'd0;
            rx_v  <= 1'b0;
            if (!(sv[1] && (s1[1] ^ s2[1]))) acnt <= 5'd0;
            else if (tick_1ms) begin
                acnt <= acnt + 5'd1;
                if (acnt == 5'd20) begin
                    attached <= 1'b1;
                    cc2      <= s2[1];
                    acnt     <= 5'd0;
                end
            end
        end else begin
            // ---------------- detach: VBUS low for 2 ms ----------------
            if (sv[1]) acnt <= 5'd0;
            else if (tick_1ms) begin
                acnt <= acnt + 5'd1;
                if (acnt == 5'd2) begin
                    attached <= 1'b0;
                    acnt     <= 5'd0;
                end
            end

            // ---------------- Hard Reset ----------------
            if (rx_hr || hr_sent) begin
                if (rx_hr) ev_hard_reset_rx <= 1'b1;
                tx_id <= 3'd0;
                rx_v  <= 1'b0;
                {req_p, snk_p, acc_p, ns_p} <= 4'b0000;
            end

            // ---------------- transmit ----------------
            if (tx_ok)   tx_id    <= tx_id + 3'd1;
            if (tx_fail) ev_error <= 1'b1;
            if (!tx_busy && !tx_req && !hard_reset_send && (acc_p || req_p || snk_p || ns_p)) begin
                if (acc_p)      begin tx_kind <= K_ACC; acc_p <= 1'b0; end
                else if (req_p) begin tx_kind <= K_REQ; req_p <= 1'b0; end
                else if (snk_p) begin tx_kind <= K_SNK; snk_p <= 1'b0; end
                else            begin tx_kind <= K_NS;  ns_p  <= 1'b0; end
                tx_req <= 1'b1;
            end

            // ---------------- receive: bytes as they arrive ----------------
            if (rx_valid) begin
                if (rx_cnt == 6'd0) h_type <= rx_data[4:0];
                if (rx_cnt == 6'd1) begin
                    h_ext <= rx_data[7];
                    h_ndo <= rx_data[6:4];
                    h_id  <= rx_data[3:1];
                    found <= 1'b0;
                end
                if (rx_cnt >= 6'd2 && dk < {1'b0, h_ndo, 2'b00} && !found) begin
                    case (dk[1:0])
                        2'd0: t_i20[7:0] <= rx_data;
                        2'd1: begin t_i20[9:8] <= rx_data[1:0]; t_i15[5:0] <= rx_data[7:2]; end
                        2'd2: t_i15[9:6] <= rx_data[3:0];
                        default:
                            // SPR AVS APDO: B31..30 = 11, B29..28 = 10; keep it
                            if (caps_msg && rx_data[7:4] == 4'hE) begin
                                t_pos <= dk[4:2];
                                found <= 1'b1;
                            end
                    endcase
                end
            end

            // ---------------- receive: complete good packet ----------------
            if (rx_end && rx_good && !(h_ctrl && h_type == 5'h01) && !dup) begin
                rx_id <= h_id;
                rx_v  <= 1'b1;
                if (h_ext) ns_p <= 1'b1;
                else if (!h_ctrl) begin
                    if (h_type == 5'h01) begin               // Source_Capabilities
                        caps_has_avs <= found;
                        if (found) begin
                            caps_i15     <= t_i15;
                            caps_i20     <= t_i20;
                            caps_avs_pos <= {1'b0, t_pos} + 4'd1;
                        end
                        ev_caps <= 1'b1;
                    end else ns_p <= 1'b1;
                end else begin
                    case (h_type)
                        5'h03: ev_accept       <= 1'b1;
                        5'h04,
                        5'h0C: ev_reject       <= 1'b1;      // Reject, Wait
                        5'h06: ev_ps_rdy       <= 1'b1;
                        5'h08: ev_get_sink_cap <= 1'b1;
                        5'h05: ;                             // Ping: ignore
                        5'h0D: begin                         // Soft_Reset: Accept, IDs to 0
                            acc_p <= 1'b1;
                            tx_id <= 3'd0;
                            rx_v  <= 1'b0;
                        end
                        default: ns_p <= 1'b1;
                    endcase
                end
            end
        end
    end

endmodule
