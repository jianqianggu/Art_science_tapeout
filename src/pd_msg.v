`default_nettype none
`timescale 1ns/1ps
// pd_msg.v - USB PD message layer for a sink (R3.2 6.2-6.4), between
// pd_link (bytes) and avs_sink_fsm (events).
//   * parses received messages as they stream in; in Source_Capabilities it
//     keeps the first SPR AVS APDO (position and 9-15 V / 15-20 V currents)
//   * turns good messages into events; filters repeated MessageIDs; answers
//     Soft_Reset with Accept and anything unsupported with Not_Supported
//   * builds Request / Sink_Capabilities / Accept / Not_Supported, keeps the
//     MessageIDCounter (reset by Hard Reset, Soft_Reset and detach)
module pd_msg (
    input  wire        clk,
    input  wire        rst,
    input  wire        attached,

    // pd_link
    output reg         tx_req,
    output wire [3:0]  tx_len,
    input  wire [3:0]  tx_idx,
    output reg  [7:0]  tx_data,
    input  wire        tx_ok,
    input  wire        tx_fail,
    input  wire        hr_sent,
    input  wire        tx_busy,
    input  wire        rx_valid,
    input  wire [7:0]  rx_data,
    input  wire [5:0]  rx_cnt,
    input  wire        rx_end,
    input  wire        rx_good,
    input  wire        rx_hr,

    // avs_sink_fsm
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
    input  wire [31:0] rdo,
    input  wire        rdo_send,
    input  wire        hard_reset_send,
    input  wire        snk_caps_send,
    input  wire [31:0] snk_pdo_5v,
    input  wire [31:0] snk_pdo_avs
);
    // ------------------------------------------------------------------
    // Message builder: header then data objects, byte tx_idx
    // ------------------------------------------------------------------
    localparam [1:0] K_ACC = 2'd0, K_REQ = 2'd1, K_SNK = 2'd2, K_NS = 2'd3;
    reg  [1:0]  tx_kind;
    reg  [2:0]  tx_id;
    wire [3:0]  tx_n    = (tx_kind == K_REQ) ? 4'd4 : (tx_kind == K_SNK) ? 4'd8 : 4'd0;
    wire [4:0]  tx_type = (tx_kind == K_ACC) ? 5'h03 : (tx_kind == K_REQ) ? 5'h02 :
                          (tx_kind == K_SNK) ? 5'h04 : 5'h10;
    // ext 0 | NDO | MessageID | power role 0 (sink) | rev 10b (3.0) | data role 0 (UFP) | type
    wire [15:0] tx_hdr  = {1'b0, 1'b0, tx_n[3:2], tx_id, 1'b0, 2'b10, 1'b0, tx_type};
    wire [3:0]  tk      = tx_idx - 4'd2;
    wire [31:0] tx_dw   = (tx_kind == K_REQ) ? rdo : tk[2] ? snk_pdo_avs : snk_pdo_5v;

    assign tx_len = 4'd2 + tx_n;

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
    // Receive parse state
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

        if (rst || !attached) begin
            {req_p, snk_p, acc_p, ns_p} <= 4'b0000;
            tx_id <= 3'd0;
            rx_v  <= 1'b0;
            if (rst) begin
                caps_has_avs <= 1'b0;
                caps_avs_pos <= 4'd0;
                caps_i15     <= 10'd0;
                caps_i20     <= 10'd0;
                tx_kind      <= K_ACC;
                {h_type, h_id, h_ndo, h_ext} <= 12'd0;
                t_i15        <= 10'd0;
                t_i20        <= 10'd0;
                t_pos        <= 3'd0;
                found        <= 1'b0;
                rx_id        <= 3'd0;
            end
        end else begin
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

            // ---------------- receive: complete good message ----------------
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
