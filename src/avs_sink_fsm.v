`default_nettype none
`timescale 1ns/1ps
// avs_sink_fsm.v
// USB PD R3.2 SPR AVS sink policy state machine (demo / simulation level).
//
// Goal: unlock the full 9-20 V @ 3 A SPR AVS range of a "40 W dynamic"
// Managed Capability charger (e.g. Apple A3365) by sending an AVS Request with
// the Capability Mismatch bit set, then re-requesting once the Source
// re-advertises 3 A (USB PD R3.2 V1.1, section 6.4.2.3).
//
// This module is the POLICY layer only. PD messages are abstracted into event
// pulses (ev_*) and an RDO output word. There is no CC/BMC PHY, CRC, GoodCRC or
// MessageID handling here.
//
// Diagram state  ->  RTL state
//   Unattached            ST_UNATTACHED
//   Wait source caps      ST_WAIT_CAPS
//   Evaluate caps         ST_EVAL_CAPS
//   Request with mismatch ST_WAIT_ACCEPT  (req_cm = 1)
//   Request full power    ST_WAIT_ACCEPT  (req_cm = 0)
//   AVS transition        ST_WAIT_PS_RDY
//   AVS 40 W              ST_AVS_40W      (contract below wanted current, upgrade pending)
//   AVS 60 W              ST_AVS_60W      (contract at wanted current)
//   Hard reset            ST_HARD_RESET
//   (no AVS offered)      ST_NO_AVS       (5 V, Hard Reset after T_RETRY_MS)
//
// Units: voltage in 100 mV (100 = 10.0 V), current in 50 mA (60 = 3.0 A).
//
// Sized for small silicon (Tiny Tapeout): the 1 ms tick comes from outside so
// it can be shared, the caps_* inputs are level signals holding the latest
// Source_Capabilities (not latched here), and the RDO is built combinationally.

module avs_sink_fsm #(
    parameter integer T_WAIT_CAPS_MS   = 620,    // tTypeCSinkWaitCap (max)
    parameter integer T_SENDER_RESP_MS = 30,     // tSenderResponse (typ)
    parameter integer T_PS_TRANS_MS    = 800,    // must exceed tAvsSrcTransLarge (700 ms)
    parameter integer T_MISMATCH_MS    = 2500,   // tCapabilitiesMismatchResponse (2 s) + margin
    parameter integer T_RETRY_MS       = 30000,  // policy: wait this long before asking again
    parameter integer T_HARD_RESET_MS  = 1000,   // VBUS off + recover window after Hard Reset
    parameter [7:0]   V_TARGET         = 8'd100, // 10.0 V after reset
    parameter [7:0]   V_MIN            = 8'd100, // 10.0 V (display range; SPR AVS allows 9.0 V)
    parameter [7:0]   V_MAX            = 8'd200, // 20.0 V (SPR AVS ceiling, PDP > 45 W)
    parameter [7:0]   V_STEP           = 8'd5,   // 0.5 V per up/down (<= vAvsSmallStep)
    parameter [6:0]   I_WANT           = 7'd60,  // 3.0 A wanted
    parameter         USB_COMM         = 1'b0,   // RDO bit 25
    parameter         NO_USB_SUSPEND   = 1'b0    // RDO bit 24
)(
    input  wire        clk,
    input  wire        rst,            // synchronous, active high
    input  wire        tick_1ms,       // 1-cycle pulse every millisecond

    // Abstracted Type-C / PD inputs
    input  wire        attached,       // level: Rd attach + VBUS present
    input  wire        ev_caps,        // pulse: Source_Capabilities received
    input  wire        caps_has_avs,   // level: latest caps contain an SPR AVS APDO
    input  wire [3:0]  caps_avs_pos,   // level: its object position (1-based)
    input  wire [6:0]  caps_i15,       // level: 9-15 V max current, 50 mA units
    input  wire [6:0]  caps_i20,       // level: 15-20 V max current, 50 mA units
    input  wire        ev_accept,      // pulse: Accept
    input  wire        ev_reject,      // pulse: Reject or Wait
    input  wire        ev_ps_rdy,      // pulse: PS_RDY
    input  wire        ev_error,       // pulse: protocol error -> Hard Reset
    input  wire        ev_v_up,        // pulse: application wants +V_STEP
    input  wire        ev_v_down,      // pulse: application wants -V_STEP
    input  wire        ev_get_sink_cap,     // pulse: Get_Sink_Cap received
    input  wire        ev_get_sink_cap_ext, // pulse: Get_Sink_Cap_Extended received

    // What the sink reports about itself (constants, for the message layer)
    output reg         snk_caps_send,       // 1-cycle pulse: send Sink_Capabilities
    output reg         snk_caps_ext_send,   // 1-cycle pulse: send Sink_Capabilities_Extended
    output wire [31:0] snk_pdo_5v,          // Sink_Capabilities PDO 1: Fixed 5 V
    output wire [31:0] snk_pdo_avs,         // Sink_Capabilities PDO 2: SPR AVS APDO
    output wire [6:0]  snk_spr_pdp,         // SKEDB SPR Sink Operational / Maximum PDP (W)
    output wire [7:0]  snk_modes,           // SKEDB Sink Modes

    // Outputs
    output wire [31:0] rdo,            // AVS Request Data Object (valid with rdo_send)
    output reg         rdo_send,       // 1-cycle pulse: send Request(rdo)
    output reg         hard_reset_send,// 1-cycle pulse: send Hard Reset signaling
    output reg  [7:0]  vbus_100mv,     // voltage of the current contract
    output reg  [6:0]  ilim_50ma,      // max current the load may draw NOW
    output reg         load_standby,   // 1: hold load at iSnkStdby
    output reg  [3:0]  state
);

    localparam [3:0] ST_UNATTACHED  = 4'd0,
                     ST_WAIT_CAPS   = 4'd1,
                     ST_EVAL_CAPS   = 4'd2,
                     ST_WAIT_ACCEPT = 4'd3,
                     ST_WAIT_PS_RDY = 4'd4,
                     ST_AVS_40W     = 4'd5,
                     ST_AVS_60W     = 4'd6,
                     ST_HARD_RESET  = 4'd7,
                     ST_NO_AVS      = 4'd8;

    localparam [7:0] V_5V      = 8'd50;
    localparam [6:0] I_DEFAULT = 7'd10;   // 0.5 A USB default before a contract

    // ------------------------------------------------------------------
    // Sink capabilities (answered to Get_Sink_Cap / Get_Sink_Cap_Extended)
    // A charger answering a Capability Mismatch decides what to re-offer
    // from these (6.4.2.3), so they must say 3 A in both AVS ranges.
    // ------------------------------------------------------------------
    localparam [9:0] I_WANT_10MA = I_WANT * 5;

    // Fixed 5 V sink PDO (Table 6.17): Higher Capability (B28) set because we
    // need more than vSafe5V; 5 V = 100 x 50 mV; 3 A = 300 x 10 mA
    assign snk_pdo_5v  = {2'b00, 1'b0, 1'b1, 1'b0, USB_COMM, 1'b0, 2'b00, 3'b000,
                          10'd100, 10'd300};
    // SPR AVS sink APDO (Table 6.21): 9-15 V and 15-20 V both at I_WANT
    assign snk_pdo_avs = {2'b11, 2'b10, 8'd0, I_WANT_10MA, I_WANT_10MA};
    // SKEDB: SPR Operational = Maximum PDP = 20 V x I_WANT. With I_WANT in
    // 50 mA units, 20 V x 50 mA = 1 W, so the value in watts is I_WANT (60 W).
    assign snk_spr_pdp = I_WANT;
    assign snk_modes   = 8'b0010_0010;                  // bit 5 AVS, bit 1 VBUS powered

    // ------------------------------------------------------------------
    // Millisecond down-counter, just wide enough for the longest timeout
    // ------------------------------------------------------------------
    localparam integer M1   = (T_WAIT_CAPS_MS > T_SENDER_RESP_MS) ? T_WAIT_CAPS_MS : T_SENDER_RESP_MS;
    localparam integer M2   = (M1 > T_PS_TRANS_MS)   ? M1 : T_PS_TRANS_MS;
    localparam integer M3   = (M2 > T_MISMATCH_MS)   ? M2 : T_MISMATCH_MS;
    localparam integer M4   = (M3 > T_RETRY_MS)      ? M3 : T_RETRY_MS;
    localparam integer TMAX = (M4 > T_HARD_RESET_MS) ? M4 : T_HARD_RESET_MS;
    localparam integer TW   = $clog2(TMAX + 1);

    reg [TW-1:0] tmr;
    reg          tmr_run;
    wire         tmr_expired = tmr_run && (tmr == {TW{1'b0}});

    // Max AVS current at voltage v (Table 10.2 note 5: at exactly 15.0 V the
    // Sink may use the 20 V current, so take the larger one there).
    function [6:0] avs_limit;
        input [7:0] v;
        input [6:0] i15;
        input [6:0] i20;
        begin
            if (v < 8'd150)       avs_limit = i15;
            else if (v == 8'd150) avs_limit = (i15 > i20) ? i15 : i20;
            else                  avs_limit = i20;
        end
    endfunction

    // ------------------------------------------------------------------
    // Request bookkeeping
    // ------------------------------------------------------------------
    reg [7:0] v_goal;        // voltage the application wants
    reg [7:0] req_v;
    reg [6:0] req_i;
    reg       req_cm;
    reg [6:0] old_ilim;      // restored if the request is rejected
    reg [3:0] stable_state;  // where to return on Reject
    reg       upg_retry;     // AVS_40W: 0 = waiting for new caps, 1 = back-off

    wire [6:0] goal_lim  = avs_limit(v_goal, caps_i15, caps_i20);
    wire [6:0] goal_i    = (goal_lim < I_WANT) ? goal_lim : I_WANT;
    wire       goal_cm   = (goal_lim < I_WANT);
    wire [7:0] v_up_sat  = (v_goal + V_STEP > V_MAX) ? V_MAX : v_goal + V_STEP;
    wire [7:0] v_dn_sat  = (v_goal < V_MIN + V_STEP) ? V_MIN : v_goal - V_STEP;
    wire [7:0] dv        = (req_v > vbus_100mv) ? (req_v - vbus_100mv)
                                                : (vbus_100mv - req_v);
    wire       large_step = (dv > 8'd10) || (vbus_100mv < V_MIN);  // > vAvsSmallStep or entering AVS

    // AVS RDO, Table 6.26:
    // [31:28] obj pos | [26] cap mismatch | [25] USB comm | [24] no USB suspend
    // [20:9] voltage, 25 mV units, 2 LSBs zero | [6:0] current, 50 mA units
    assign rdo = {caps_avs_pos, 1'b0, req_cm, USB_COMM, NO_USB_SUSPEND, 3'b000,
                  {2'b00, req_v, 2'b00}, 2'b00, req_i};

    task start_timer;
        input integer ms;
        begin
            tmr     <= ms;
            tmr_run <= 1'b1;
        end
    endtask

    task go_hard_reset;
        begin
            hard_reset_send <= 1'b1;
            vbus_100mv      <= 8'd0;
            ilim_50ma       <= 7'd0;
            load_standby    <= 1'b1;
            stable_state    <= ST_NO_AVS;
            start_timer(T_HARD_RESET_MS);
            state           <= ST_HARD_RESET;
        end
    endtask

    task send_request;
        input [7:0] v;
        input [6:0] i;
        input       cm;
        begin
            req_v    <= v;
            req_i    <= i;
            req_cm   <= cm;
            rdo_send <= 1'b1;
            old_ilim <= ilim_50ma;
            if (i < ilim_50ma) ilim_50ma <= i;   // shed load BEFORE asking for less
            start_timer(T_SENDER_RESP_MS);
            state    <= ST_WAIT_ACCEPT;
        end
    endtask

    // ------------------------------------------------------------------
    // Answer Get_Sink_Cap / Get_Sink_Cap_Extended in any attached state
    // (except during Hard Reset). Runs beside the main state machine and
    // does not change the contract.
    // ------------------------------------------------------------------
    always @(posedge clk) begin
        if (rst || !attached) begin
            snk_caps_send     <= 1'b0;
            snk_caps_ext_send <= 1'b0;
        end else begin
            snk_caps_send     <= ev_get_sink_cap     && (state != ST_HARD_RESET);
            snk_caps_ext_send <= ev_get_sink_cap_ext && (state != ST_HARD_RESET);
        end
    end

    // ------------------------------------------------------------------
    // Main state machine
    // ------------------------------------------------------------------
    always @(posedge clk) begin
        rdo_send        <= 1'b0;
        hard_reset_send <= 1'b0;
        if (tmr_run && tick_1ms && tmr != {TW{1'b0}}) tmr <= tmr - 1'b1;

        if (rst) begin
            state        <= ST_UNATTACHED;
            stable_state <= ST_NO_AVS;
            vbus_100mv   <= 8'd0;
            ilim_50ma    <= 7'd0;
            load_standby <= 1'b1;
            tmr          <= {TW{1'b0}};
            tmr_run      <= 1'b0;
            v_goal       <= V_TARGET;
            req_v        <= 8'd0;
            req_i        <= 7'd0;
            req_cm       <= 1'b0;
            old_ilim     <= 7'd0;
            upg_retry    <= 1'b0;
        end else if (!attached) begin
            // Detach from any state
            state        <= ST_UNATTACHED;
            stable_state <= ST_NO_AVS;
            vbus_100mv   <= 8'd0;
            ilim_50ma    <= 7'd0;
            load_standby <= 1'b1;
            tmr_run      <= 1'b0;
            v_goal       <= V_TARGET;
        end else if (ev_error && state != ST_UNATTACHED && state != ST_HARD_RESET) begin
            go_hard_reset;
        end else begin
            case (state)
            ST_UNATTACHED: begin
                vbus_100mv   <= V_5V;
                ilim_50ma    <= I_DEFAULT;
                load_standby <= 1'b0;
                start_timer(T_WAIT_CAPS_MS);
                state        <= ST_WAIT_CAPS;
            end

            ST_WAIT_CAPS: begin
                if (ev_caps)          state <= ST_EVAL_CAPS;
                else if (tmr_expired) go_hard_reset;
            end

            ST_EVAL_CAPS: begin
                tmr_run <= 1'b0;
                if (!caps_has_avs) begin
                    // No AVS: hold 5 V, then Hard Reset after T_RETRY_MS so the
                    // charger re-advertises (reuses the shared timer)
                    start_timer(T_RETRY_MS);
                    stable_state <= ST_NO_AVS;
                    state        <= ST_NO_AVS;
                end else begin
                    // Ask for what we want; set CM if the offer is short of it.
                    send_request(v_goal, goal_i, goal_cm);
                end
            end

            ST_WAIT_ACCEPT: begin
                if (ev_accept) begin
                    load_standby <= large_step;
                    start_timer(T_PS_TRANS_MS);
                    state        <= ST_WAIT_PS_RDY;
                end else if (ev_reject) begin
                    // Old contract stays in force
                    ilim_50ma <= old_ilim;
                    v_goal    <= (vbus_100mv >= V_MIN) ? vbus_100mv : V_TARGET;
                    if (stable_state == ST_NO_AVS) start_timer(T_RETRY_MS);  // still 5 V: reset later
                    else                           tmr_run <= 1'b0;
                    state     <= stable_state;
                end else if (tmr_expired) begin
                    go_hard_reset;
                end
            end

            ST_WAIT_PS_RDY: begin
                if (ev_ps_rdy) begin
                    vbus_100mv   <= req_v;
                    ilim_50ma    <= req_i;
                    load_standby <= 1'b0;
                    if (req_cm) begin
                        // Source must send new caps within 2 s (6.4.2.3)
                        upg_retry    <= 1'b0;
                        start_timer(T_MISMATCH_MS);
                        stable_state <= ST_AVS_40W;
                        state        <= ST_AVS_40W;
                    end else begin
                        tmr_run      <= 1'b0;   // SPR AVS has no keep-alive
                        stable_state <= ST_AVS_60W;
                        state        <= ST_AVS_60W;
                    end
                end else if (tmr_expired) begin
                    go_hard_reset;
                end
            end

            ST_AVS_40W, ST_AVS_60W: begin
                if (ev_caps) begin
                    // Upgrade (3 A offered) or derate (2 A offered): re-request
                    // at the current goal voltage with the new limit.
                    state <= ST_EVAL_CAPS;
                end else if (ev_v_up && v_up_sat != v_goal) begin
                    v_goal <= v_up_sat;
                    state  <= ST_EVAL_CAPS;
                end else if (ev_v_down && v_dn_sat != v_goal) begin
                    v_goal <= v_dn_sat;
                    state  <= ST_EVAL_CAPS;
                end else if (state == ST_AVS_40W && tmr_expired) begin
                    if (!upg_retry) begin
                        upg_retry <= 1'b1;      // no new caps: back off
                        start_timer(T_RETRY_MS);
                    end else begin
                        state <= ST_EVAL_CAPS;  // ask again (CM = 1)
                    end
                end
            end

            ST_NO_AVS: begin
                // Hold the 5 V default contract; re-evaluate on new caps,
                // otherwise Hard Reset when the shared timer runs out
                if (ev_caps)          state <= ST_EVAL_CAPS;
                else if (tmr_expired) go_hard_reset;
            end

            ST_HARD_RESET: begin
                if (tmr_expired) begin
                    vbus_100mv   <= V_5V;
                    ilim_50ma    <= I_DEFAULT;
                    load_standby <= 1'b0;
                    v_goal       <= V_TARGET;
                    start_timer(T_WAIT_CAPS_MS);
                    state        <= ST_WAIT_CAPS;
                end
            end

            default: state <= ST_UNATTACHED;
            endcase
        end
    end

endmodule
