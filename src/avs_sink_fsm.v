`default_nettype none
`timescale 1ns/1ps
// avs_sink_fsm.v - USB PD R3.2 EPR AVS sink policy (compact, 1x1 version).
//
// For chargers whose adjustable range is EPR AVS only (e.g. Apple 140 W:
// EPR AVS 15-28 V). Sequence (R3.2 6.4.10, 8.3.3.26):
//   SPR Source_Capabilities -> Request fixed 5 V with "EPR capable" set
//   -> Accept, PS_RDY (SPR explicit contract)
//   -> if the 5 V PDO says "EPR Mode capable": EPR_Mode (Enter)
//   -> EPR_Mode (Enter Acknowledged), EPR_Mode (Enter Succeeded) within tEnterEPR
//   -> EPR_Source_Capabilities (chunked, the driver fetches chunk 1)
//   -> EPR_Request at the goal voltage -> Accept, PS_RDY  (EPR AVS contract)
//   -> EPR_KeepAlive every 300 ms while idle (tSinkEPRKeepAlive 250-500 ms)
// UP / DOWN move the voltage in 0.5 V steps, 15.0 - 28.0 V. It starts at
// 15.0 V. Every EPR AVS APDO covers 15-28 V at least (R3.2 Table 10.15:
// 15-28, 15-36 or 15-48 V), so no range check is needed.
//
// Compact encoding:
//   voltage: 5-bit step index, 0 = 15.0 V ... 26 = 28.0 V (0.5 V per step)
//   current: the driver requests 5 A if the APDO PDP is >= 140 W, else 3 A
//   timers:  10 ms ticks
// Reject or any timeout -> Hard Reset (start over). If EPR entry fails, or
// the EPR capabilities have no EPR AVS APDO, the sink stays on the 5 V SPR
// contract until it is unplugged (epr_skip), instead of looping.
//
// state: 0 unattached, 1 wait caps, 2 evaluate, 3 wait Accept, 4 wait PS_RDY,
//        5 EPR AVS contract, 6 wait EPR entry, 7 hard reset, 8 5 V only (ONLY_5V)

module avs_sink_fsm #(
    parameter integer T_WAIT_CAPS  = 62,    // x 10 ms: tTypeCSinkWaitCap 620 ms
    parameter integer T_SENDER     = 3,     // 20-30 ms: tSenderResponse
    parameter integer T_PS_TRANS   = 80,    // 800 ms: > tAvsSrcTransLarge (700 ms)
    parameter integer T_HARD_RESET = 100,   // 1 s VBUS off / recover
    parameter integer T_ENTER_EPR  = 50,    // 500 ms: tEnterEPR
    parameter integer T_KEEPALIVE  = 30,    // 300 ms: tSinkEPRKeepAlive 250-500 ms
    parameter [4:0]   IDX_START    = 5'd0,  // 15.0 V
    parameter [4:0]   IDX_MAX      = 5'd26  // 28.0 V
)(
    input  wire       clk,
    input  wire       rst,
    input  wire       tick_10ms,

    // from the PD message layer
    input  wire       attached,
    input  wire       ev_caps,          // SPR Source_Capabilities received
    input  wire       caps_epr,         // ...5 V PDO has "EPR Mode capable"
    input  wire       ev_ecaps,         // EPR_Source_Capabilities received (both chunks)
    input  wire       caps_has_avs,     // ...with an EPR AVS APDO
    input  wire       ev_epr_ok,        // EPR_Mode Enter Succeeded
    input  wire       ev_epr_fail,      // EPR_Mode Enter Failed or Exit
    input  wire       ev_accept,
    input  wire       ev_reject,        // Reject, Wait or Not_Supported
    input  wire       ev_ps_rdy,
    input  wire       ev_get_sink_cap,
    input  wire       ev_error,         // message not acknowledged
    input  wire       ev_hard_reset_rx,
    input  wire       ev_v_up,
    input  wire       ev_v_down,

    // to the PD message layer
    output reg        rdo_send,         // pulse: Request 5 V (epr = 0) or EPR_Request(req_idx)
    output reg        epr,              // in EPR Mode
    output wire [4:0] req_idx,          // = goal (it only changes in the EPR AVS contract)
    output reg        enter_send,       // pulse: send EPR_Mode (Enter)
    output reg        ka_send,          // pulse: send EPR_KeepAlive
    output reg        snk_caps_send,    // pulse: send Sink_Capabilities
    output reg        hard_reset_send,  // pulse: send Hard Reset

    // contract
    output reg  [1:0] mode,             // 0 no power, 1 5 V, 2 EPR AVS
    output wire [4:0] v_idx,            // AVS voltage step (0 = 15.0 V), shown in mode 2
    output reg        load_standby,     // hold the load off: voltage changing
    output reg  [3:0] state
);
    localparam [3:0] ST_UNATTACHED = 4'd0, ST_WAIT_CAPS = 4'd1, ST_EVAL = 4'd2,
                     ST_WAIT_ACCEPT = 4'd3, ST_WAIT_PS_RDY = 4'd4, ST_EPR_READY = 4'd5,
                     ST_WAIT_EPR = 4'd6, ST_HARD_RESET = 4'd7, ST_ONLY_5V = 4'd8;
    localparam [1:0] M_OFF = 2'd0, M_5V = 2'd1, M_AVS = 2'd2;

    reg [6:0]  tmr;          // longest wait is 100 ticks
    reg        tmr_run;
    reg [4:0]  goal;
    assign req_idx = goal;
    assign v_idx   = goal;
    reg        epr_skip;        // EPR did not work on this attach: stay on 5 V
    wire       tmr_expired = tmr_run && (tmr == 7'd0);

    task start_timer;
        input integer t;
        begin
            tmr     <= t;
            tmr_run <= 1'b1;
        end
    endtask

    task go_hard_reset;
        input send;
        begin
            hard_reset_send <= send;
            mode            <= M_OFF;
            epr             <= 1'b0;
            load_standby    <= 1'b1;
            goal            <= IDX_START;
            start_timer(T_HARD_RESET);
            state           <= ST_HARD_RESET;
        end
    endtask

    always @(posedge clk) begin
        rdo_send        <= 1'b0;
        enter_send      <= 1'b0;
        ka_send         <= 1'b0;
        hard_reset_send <= 1'b0;
        snk_caps_send   <= ev_get_sink_cap && attached && (state != ST_HARD_RESET);
        if (tmr_run && tick_10ms && tmr != 7'd0) tmr <= tmr - 7'd1;

        if (rst || !attached) begin
            state        <= ST_UNATTACHED;
            mode         <= M_OFF;
            epr          <= 1'b0;
            epr_skip     <= 1'b0;
            load_standby <= 1'b1;
            tmr_run      <= 1'b0;
            goal         <= IDX_START;
            if (rst) tmr <= 7'd0;
        end else if (ev_hard_reset_rx && state != ST_UNATTACHED) begin
            go_hard_reset(1'b0);
        end else if ((ev_error || ev_reject) && state != ST_UNATTACHED && state != ST_HARD_RESET) begin
            if (state == ST_WAIT_EPR) epr_skip <= 1'b1;   // EPR_Mode refused
            go_hard_reset(1'b1);
        end else begin
            case (state)
            ST_UNATTACHED: begin
                mode         <= M_5V;
                load_standby <= 1'b0;
                start_timer(T_WAIT_CAPS);
                state        <= ST_WAIT_CAPS;
            end

            ST_WAIT_CAPS:
                if (epr ? ev_ecaps : ev_caps) state <= ST_EVAL;
                else if (tmr_expired)          go_hard_reset(1'b1);

            ST_EVAL:
                if (epr && !caps_has_avs) begin      // EPR but no EPR AVS: give up on EPR
                    epr_skip <= 1'b1;
                    go_hard_reset(1'b1);
                end else begin
                    rdo_send <= 1'b1;
                    start_timer(T_SENDER);
                    state    <= ST_WAIT_ACCEPT;
                end

            ST_WAIT_ACCEPT:
                if (ev_accept) begin
                    load_standby <= epr && (mode != M_AVS);   // 5 V -> 15 V is a large step
                    start_timer(T_PS_TRANS);
                    state        <= ST_WAIT_PS_RDY;
                end else if (tmr_expired) go_hard_reset(1'b1);

            ST_WAIT_PS_RDY:
                if (ev_ps_rdy) begin
                    load_standby <= 1'b0;
                    if (epr) begin
                        mode  <= M_AVS;
                        start_timer(T_KEEPALIVE);
                        state <= ST_EPR_READY;
                    end else if (caps_epr && !epr_skip) begin
                        enter_send <= 1'b1;
                        start_timer(T_ENTER_EPR);
                        state      <= ST_WAIT_EPR;
                    end else begin
                        tmr_run <= 1'b0;
                        state   <= ST_ONLY_5V;
                    end
                end else if (tmr_expired) go_hard_reset(1'b1);

            ST_WAIT_EPR:                              // Enter Acknowledged is ignored
                if (ev_epr_ok) begin
                    epr   <= 1'b1;
                    start_timer(T_WAIT_CAPS);
                    state <= ST_WAIT_CAPS;
                end else if (ev_epr_fail) begin       // e.g. cable not EPR capable
                    epr_skip <= 1'b1;
                    tmr_run  <= 1'b0;
                    state    <= ST_ONLY_5V;
                end else if (tmr_expired) begin
                    epr_skip <= 1'b1;
                    go_hard_reset(1'b1);
                end

            ST_EPR_READY:
                if (ev_caps || ev_epr_fail) go_hard_reset(1'b1);   // left EPR Mode
                else if (ev_ecaps) state <= ST_EVAL;              // new EPR capabilities
                else if (ev_v_up && goal != IDX_MAX) begin
                    goal  <= goal + 5'd1;
                    state <= ST_EVAL;
                end else if (ev_v_down && goal != 5'd0) begin
                    goal  <= goal - 5'd1;
                    state <= ST_EVAL;
                end else if (tmr_expired) begin
                    ka_send <= 1'b1;
                    start_timer(T_KEEPALIVE);
                end

            ST_ONLY_5V:
                if (ev_caps) state <= ST_EVAL;       // re-request 5 V

            ST_HARD_RESET:
                if (tmr_expired) begin
                    mode         <= M_5V;
                    load_standby <= 1'b0;
                    start_timer(T_WAIT_CAPS);
                    state        <= ST_WAIT_CAPS;
                end

            default: state <= ST_UNATTACHED;
            endcase
        end
    end
endmodule
