`default_nettype none
`timescale 1ns/1ps
// avs_sink_fsm.v - USB PD R3.2 SPR AVS sink policy (compact, 1x1 version).
//
// Unlocks the full 3 A SPR AVS range of a "40 W dynamic" Managed Capability
// charger (e.g. Apple A3365): request with Capability Mismatch set while the
// offer is below 3 A, answer Get_Sink_Cap, re-request once 3 A is offered
// (R3.2 6.4.2.3). UP / DOWN move the voltage in 0.5 V steps, 9.0 - 20.0 V
// (the whole SPR AVS range). It starts at 9.0 V.
//
// Compact encoding:
//   voltage: 5-bit step index, 0 = 9.0 V ... 22 = 20.0 V (0.5 V per step)
//   current: class per AVS range, 3 = offer >= 3 A, 2 = >= 2 A, 1 = less;
//            we request 3.0 A, 2.0 A or 1.0 A to match (never more than offered)
//   timers:  10 ms ticks
// Reject or any timeout -> Hard Reset (start over). No AVS -> hold 5 V, Hard
// Reset after 30 s. SPR AVS has no keep-alive, so the 3 A state needs no timer.
//
// state: 0 unattached, 1 wait caps, 2 evaluate, 3 wait Accept, 4 wait PS_RDY,
//        5 AVS below 3 A (waiting for the 3 A offer), 6 AVS at 3 A,
//        7 hard reset, 8 no AVS

module avs_sink_fsm #(
    parameter integer T_WAIT_CAPS  = 62,    // x 10 ms: tTypeCSinkWaitCap 620 ms
    parameter integer T_SENDER     = 3,     // 20-30 ms: tSenderResponse
    parameter integer T_PS_TRANS   = 80,    // 800 ms: > tAvsSrcTransLarge (700 ms)
    parameter integer T_HARD_RESET = 100,   // 1 s VBUS off / recover
    parameter integer T_NO_AVS     = 3000,  // 30 s on 5 V without AVS, then Hard Reset
    parameter [4:0]   IDX_START    = 5'd0,  // 9.0 V
    parameter [4:0]   IDX_MAX      = 5'd22  // 20.0 V
)(
    input  wire       clk,
    input  wire       rst,
    input  wire       tick_10ms,

    // from the PD message layer
    input  wire       attached,
    input  wire       ev_caps,          // Source_Capabilities received
    input  wire       caps_has_avs,     // ...with an SPR AVS APDO
    input  wire [1:0] cur15,            // ...current class, 9-15 V range
    input  wire [1:0] cur20,            // ...current class, 15-20 V range
    input  wire       ev_accept,
    input  wire       ev_reject,        // Reject or Wait
    input  wire       ev_ps_rdy,
    input  wire       ev_get_sink_cap,
    input  wire       ev_error,         // message not acknowledged
    input  wire       ev_hard_reset_rx,
    input  wire       ev_v_up,
    input  wire       ev_v_down,

    // to the PD message layer
    output reg        rdo_send,         // pulse: send Request(req_idx, req_cur, req_cm)
    output reg  [4:0] req_idx,
    output reg  [1:0] req_cur,
    output reg        req_cm,
    output reg        snk_caps_send,    // pulse: send Sink_Capabilities
    output reg        hard_reset_send,  // pulse: send Hard Reset

    // contract
    output reg  [1:0] mode,             // 0 no power, 1 5 V default, 2 AVS
    output reg  [4:0] v_idx,            // AVS voltage step of the contract (0 = 9.0 V)
    output reg        full,             // contract at 3 A
    output reg        load_standby,     // hold the load off: voltage changing
    output reg  [3:0] state
);
    localparam [3:0] ST_UNATTACHED = 4'd0, ST_WAIT_CAPS = 4'd1, ST_EVAL = 4'd2,
                     ST_WAIT_ACCEPT = 4'd3, ST_WAIT_PS_RDY = 4'd4, ST_AVS_LOW = 4'd5,
                     ST_AVS_FULL = 4'd6, ST_HARD_RESET = 4'd7, ST_NO_AVS = 4'd8;
    localparam [1:0] M_OFF = 2'd0, M_5V = 2'd1, M_AVS = 2'd2;

    reg [11:0] tmr;
    reg        tmr_run;
    reg [4:0]  goal;
    wire       tmr_expired = tmr_run && (tmr == 12'd0);

    // Current class at the goal voltage. 15.0 V (step 12) may use either range.
    wire [1:0] cls = (goal < 5'd12) ? cur15 :
                     (goal > 5'd12) ? cur20 : ((cur15 > cur20) ? cur15 : cur20);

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
            full            <= 1'b0;
            load_standby    <= 1'b1;
            goal            <= IDX_START;
            start_timer(T_HARD_RESET);
            state           <= ST_HARD_RESET;
        end
    endtask

    always @(posedge clk) begin
        rdo_send        <= 1'b0;
        hard_reset_send <= 1'b0;
        snk_caps_send   <= ev_get_sink_cap && attached && (state != ST_HARD_RESET);
        if (tmr_run && tick_10ms && tmr != 12'd0) tmr <= tmr - 12'd1;

        if (rst || !attached) begin
            state        <= ST_UNATTACHED;
            mode         <= M_OFF;
            v_idx        <= IDX_START;
            full         <= 1'b0;
            load_standby <= 1'b1;
            tmr_run      <= 1'b0;
            goal         <= IDX_START;
            if (rst) begin
                tmr     <= 12'd0;
                req_idx <= IDX_START;
                req_cur <= 2'd1;
                req_cm  <= 1'b0;
            end
        end else if (ev_hard_reset_rx && state != ST_UNATTACHED) begin
            go_hard_reset(1'b0);
        end else if ((ev_error || ev_reject) && state != ST_UNATTACHED && state != ST_HARD_RESET) begin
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
                if (ev_caps)          state <= ST_EVAL;
                else if (tmr_expired) go_hard_reset(1'b1);

            ST_EVAL:
                if (!caps_has_avs) begin
                    start_timer(T_NO_AVS);
                    state <= ST_NO_AVS;
                end else begin
                    req_idx  <= goal;
                    req_cur  <= cls;
                    req_cm   <= (cls != 2'd3);        // ask for 3 A if not offered
                    rdo_send <= 1'b1;
                    if (cls != 2'd3) full <= 1'b0;   // shed the load before asking for less
                    start_timer(T_SENDER);
                    state    <= ST_WAIT_ACCEPT;
                end

            ST_WAIT_ACCEPT:
                if (ev_accept) begin
                    load_standby <= (mode != M_AVS);  // entering AVS is a large step
                    start_timer(T_PS_TRANS);
                    state        <= ST_WAIT_PS_RDY;
                end else if (tmr_expired) go_hard_reset(1'b1);

            ST_WAIT_PS_RDY:
                if (ev_ps_rdy) begin
                    mode         <= M_AVS;
                    v_idx        <= req_idx;
                    full         <= (req_cur == 2'd3);
                    load_standby <= 1'b0;
                    tmr_run      <= 1'b0;
                    state        <= req_cm ? ST_AVS_LOW : ST_AVS_FULL;
                end else if (tmr_expired) go_hard_reset(1'b1);

            ST_AVS_LOW, ST_AVS_FULL:
                if (ev_caps) state <= ST_EVAL;           // 3 A offered, or derated
                else if (ev_v_up && goal != IDX_MAX) begin
                    goal  <= goal + 5'd1;
                    state <= ST_EVAL;
                end else if (ev_v_down && goal != 5'd0) begin
                    goal  <= goal - 5'd1;
                    state <= ST_EVAL;
                end

            ST_NO_AVS:
                if (ev_caps)          state <= ST_EVAL;
                else if (tmr_expired) go_hard_reset(1'b1);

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
