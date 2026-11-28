`default_nettype none
`timescale 1ns/1ps
// fake_source.v
// Tiny model of a "40 W dynamic, 60 W max" SPR AVS charger, so the demo runs
// with no charger attached. It behaves like a Managed Capability Port:
//   * advertises the 40 W set (AVS 9-15 V 2.65 A, 15-20 V 2.0 A) and repeats
//     Source_Capabilities until it gets a Request,
//   * answers each Request with Accept and then PS_RDY, or Reject if invalid,
//   * if the Request has Capability Mismatch set, sends Get_Sink_Cap and, if
//     the sink's AVS APDO asks for 3 A at 15-20 V, re-advertises the 60 W set
//     (3.0 A / 3.0 A) shortly afterwards (spec: within 2 s, 6.4.2.3),
//   * drops back to the 40 W set on Hard Reset.
// Currents are in 50 mA units, voltages in 100 mV units.

module fake_source #(
    parameter integer T_CAPS_MS    = 150,  // Source_Capabilities repeat period
    parameter integer T_ACCEPT_MS  = 2,    // Request -> Accept / Reject
    parameter integer T_PS_RDY_MS  = 40,   // Accept -> PS_RDY (spec allows up to 700 ms)
    parameter integer T_ASK_MS     = 20,   // mismatch PS_RDY -> Get_Sink_Cap
    parameter integer T_SNK_RESP_MS = 30,  // tSenderResponse for the sink's answer
    parameter integer T_UPGRADE_MS = 200   // sink caps OK -> 60 W caps
)(
    input  wire        clk,
    input  wire        rst,
    input  wire        tick_1ms,

    input  wire [31:0] rdo,
    input  wire        rdo_send,
    input  wire        hard_reset,
    input  wire        snk_caps,        // pulse: sink sent Sink_Capabilities
    input  wire [31:0] snk_pdo_avs,     //   ...its SPR AVS APDO

    output reg         ev_caps,
    output reg         ev_accept,
    output reg         ev_reject,
    output reg         ev_ps_rdy,
    output reg         ev_get_sink_cap,
    output wire        caps_has_avs,
    output wire [3:0]  caps_avs_pos,
    output wire [6:0]  caps_i15,
    output wire [6:0]  caps_i20
);

    localparam [2:0] SRC_SEND_CAPS = 3'd0,
                     SRC_IDLE      = 3'd1,
                     SRC_ACCEPT    = 3'd2,
                     SRC_REJECT    = 3'd3,
                     SRC_TRANS     = 3'd4,
                     SRC_UPGRADE   = 3'd5,
                     SRC_ASK_SNK   = 3'd6,
                     SRC_WAIT_SNK  = 3'd7;

    localparam integer M1 = (T_CAPS_MS > T_ACCEPT_MS) ? T_CAPS_MS : T_ACCEPT_MS;
    localparam integer M2 = (M1 > T_PS_RDY_MS)        ? M1 : T_PS_RDY_MS;
    localparam integer M3 = (M2 > T_UPGRADE_MS)       ? M2 : T_UPGRADE_MS;
    localparam integer M4 = (M3 > T_ASK_MS)           ? M3 : T_ASK_MS;
    localparam integer TM = (M4 > T_SNK_RESP_MS)      ? M4 : T_SNK_RESP_MS;
    localparam integer TW = $clog2(TM + 1);

    reg [2:0]    st;
    reg [TW-1:0] t;
    reg          upgraded;
    reg          pend_upg;

    // Position 5: 5 V, 9 V, 15 V, 20 V fixed PDOs, then the SPR AVS APDO
    assign caps_has_avs = 1'b1;
    assign caps_avs_pos = 4'd5;
    assign caps_i15     = upgraded ? 7'd60 : 7'd53;
    assign caps_i20     = upgraded ? 7'd60 : 7'd40;

    // Check the incoming AVS RDO against what is on offer
    wire [9:0] rq_v   = rdo[20:11];          // 100 mV units (25 mV field >> 2)
    wire [6:0] rq_i   = rdo[6:0];
    wire [6:0] lim    = (rq_v < 10'd150) ? caps_i15 :
                        (rq_v == 10'd150) ? ((caps_i15 > caps_i20) ? caps_i15 : caps_i20) :
                        caps_i20;
    wire       rq_ok  = (rdo[31:28] == caps_avs_pos) && (rdo[10:9] == 2'b00) &&
                        (rq_v >= 10'd90) && (rq_v <= 10'd200) && (rq_i <= lim);

    always @(posedge clk) begin
        ev_caps   <= 1'b0;
        ev_accept <= 1'b0;
        ev_reject <= 1'b0;
        ev_ps_rdy <= 1'b0;
        ev_get_sink_cap <= 1'b0;
        if (tick_1ms && t != {TW{1'b0}}) t <= t - 1'b1;

        if (rst || hard_reset) begin
            st       <= SRC_SEND_CAPS;
            t        <= T_CAPS_MS;
            upgraded <= 1'b0;
            pend_upg <= 1'b0;
        end else if (rdo_send && st != SRC_ACCEPT && st != SRC_REJECT && st != SRC_TRANS) begin
            pend_upg <= rdo[26] & ~upgraded;
            st       <= rq_ok ? SRC_ACCEPT : SRC_REJECT;
            t        <= T_ACCEPT_MS;
        end else if (st == SRC_WAIT_SNK && snk_caps) begin
            // Upgrade only if the sink says it needs 3 A at 15-20 V (SPR AVS APDO)
            if (snk_pdo_avs[31:28] == 4'hE && snk_pdo_avs[9:0] >= 10'd300) begin
                st <= SRC_UPGRADE;
                t  <= T_UPGRADE_MS;
            end else begin
                pend_upg <= 1'b0;
                st       <= SRC_IDLE;
            end
        end else if (t == {TW{1'b0}}) begin
            case (st)
            SRC_SEND_CAPS: begin                 // repeat until a Request arrives
                ev_caps <= 1'b1;
                t       <= T_CAPS_MS;
            end
            SRC_ACCEPT: begin
                ev_accept <= 1'b1;
                st        <= SRC_TRANS;
                t         <= T_PS_RDY_MS;
            end
            SRC_REJECT: begin
                ev_reject <= 1'b1;
                st        <= SRC_IDLE;
            end
            SRC_TRANS: begin
                ev_ps_rdy <= 1'b1;
                st        <= pend_upg ? SRC_ASK_SNK : SRC_IDLE;
                t         <= T_ASK_MS;
            end
            SRC_ASK_SNK: begin                   // what does the sink really need?
                ev_get_sink_cap <= 1'b1;
                st              <= SRC_WAIT_SNK;
                t               <= T_SNK_RESP_MS;
            end
            SRC_WAIT_SNK: begin                  // no answer: keep the 40 W set
                pend_upg <= 1'b0;
                st       <= SRC_IDLE;
            end
            SRC_UPGRADE: begin                   // answer the Capability Mismatch
                upgraded  <= 1'b1;
                pend_upg  <= 1'b0;
                ev_caps   <= 1'b1;
                st        <= SRC_IDLE;
            end
            default: ;                           // SRC_IDLE: wait for a Request
            endcase
        end
    end

endmodule
