`default_nettype none
`timescale 1ns/1ps
// fusb302_ctrl.v
// Drives an onsemi FUSB302B (I2C address 0x22) as a USB PD sink PHY and turns
// its FIFOs into the event interface of avs_sink_fsm.
//
// The FUSB302B does BMC, 4b5b, CRC32, GoodCRC (AUTO_CRC) and retries
// (AUTO_RETRY). This block:
//   * resets and powers it up, waits for VBUS (Status0.VBUSOK),
//   * measures CC1 / CC2 (BC_LVL) to find the plug orientation, enables the
//     transmitter on the active CC,
//   * polls Interrupta..Status1 (0x3E-0x41) in one burst read,
//   * reads each received packet from the RX FIFO and parses it as it streams
//     in, no packet buffer: Source_Capabilities (EPR Mode capable bit),
//     EPR_Mode (action), chunked EPR_Source_Capabilities (asks for chunk 1,
//     keeps the first EPR AVS APDO for the EPR_Request copy),
//   * writes Request / EPR_Request / EPR_Mode / Chunk Request / EPR_KeepAlive /
//     Sink_Capabilities / Accept / Not_Supported packets into the TX FIFO with
//     SOP, PACKSYM, JAM_CRC, EOP, TXOFF, TXON tokens,
//   * sends Hard Reset (Control3.SEND_HARD_RESET) and handles received ones.
// Register and token values are from the FUSB302B datasheet (Tables 15-41).

module fusb302_ctrl #(
    parameter integer CLK_HZ = 10_000_000,
    parameter integer I2C_HZ = 400_000
)(
    input  wire        clk,
    input  wire        rst,
    input  wire        tick_1ms,

    // I2C, open drain
    output wire        scl_low,
    output wire        sda_low,
    input  wire        sda_in,

    // To avs_sink_fsm
    output reg         attached,
    output wire        ev_caps,           // SPR Source_Capabilities
    output reg         caps_epr,          // ...5 V PDO B23 "EPR Mode capable"
    output wire        ev_ecaps,          // EPR_Source_Capabilities (complete)
    output reg         caps_has_avs,      // ...with an EPR AVS APDO
    output wire        avs_5a,            // ...its PDP is >= 140 W: request 5 A
    output wire        ev_epr_ok,         // EPR_Mode Enter Succeeded
    output wire        ev_epr_fail,       // EPR_Mode Enter Failed or Exit
    output wire        ev_accept,
    output wire        ev_reject,
    output wire        ev_ps_rdy,
    output wire        ev_get_sink_cap,
    output wire        ev_hard_reset_rx,
    output wire        ev_error,

    // From avs_sink_fsm
    input  wire        epr,               // in EPR Mode: rdo_send sends EPR_Request
    input  wire [4:0]  req_idx,           // EPR_Request voltage step (0 = 15.0 V, 0.5 V steps)
    input  wire        rdo_send,
    input  wire        enter_send,
    input  wire        ka_send,
    input  wire        hard_reset_send,
    input  wire        snk_caps_send
);

    // Fixed data objects
    localparam [31:0] SNK_PDO_5V = 32'h1001912C;  // Sink_Capabilities: 5 V 3 A, Higher Capability
    localparam [31:0] RDO_5V     = 32'h10419064;  // Request: position 1, EPR capable, 1 A
    localparam [31:0] EPRMDO_ENT = 32'h018C0000;  // EPR_Mode: Enter, sink PDP 140 W
    localparam [31:0] CHUNK_REQ  = 32'h00008C00;  // ext header: Chunked, chunk 1, Request Chunk, + 2 pad
    localparam [31:0] KEEPALIVE  = 32'h00038002;  // ext header: Chunked, size 2; ECDB EPR_KeepAlive

    // ------------------------------------------------------------------
    // I2C master
    // ------------------------------------------------------------------
    localparam [1:0] C_START = 2'd0, C_STOP = 2'd1, C_WRITE = 2'd2, C_READ = 2'd3;

    reg        i_go;
    reg  [1:0] i_cmd;
    reg  [7:0] i_din;
    reg        i_ack;
    wire       i_busy;
    wire [7:0] i_dout;

    i2c_master #(.CLK_HZ(CLK_HZ), .I2C_HZ(I2C_HZ)) u_i2c (
        .clk(clk), .rst(rst),
        .go(i_go), .cmd(i_cmd), .din(i_din), .ack_send(i_ack),
        .busy(i_busy), .dout(i_dout),
        .scl_low(scl_low), .sda_low(sda_low), .sda_in(sda_in)
    );

    // ------------------------------------------------------------------
    // Driver states. Each state (except IDLE) is one I2C transaction whose
    // register, value and length come from the table below.
    // ------------------------------------------------------------------
    localparam [4:0] D_SWRES = 5'd0,   // W Reset   = SW_RES
                     D_PWR   = 5'd1,   // W Power   = 0x0F (all blocks on)
                     D_CTL3  = 5'd2,   // W Control3= AUTO_RETRY, 3 retries
                     D_WAITV = 5'd3,   // R Status0 until VBUSOK
                     D_M1W   = 5'd4,   // W Switches0 = PDWN1|PDWN2|MEAS_CC1
                     D_M1R   = 5'd5,   // R Status0 -> BC_LVL on CC1
                     D_M2W   = 5'd6,   // W Switches0 = PDWN1|PDWN2|MEAS_CC2
                     D_M2R   = 5'd7,   // R Status0 -> BC_LVL on CC2
                     D_CFG0  = 5'd8,   // W Switches0 = measure the active CC
                     D_CFG1  = 5'd9,   // W Switches1 = SPECREV 2.0, AUTO_CRC, TXCCx
                     D_CFG2  = 5'd10,  // W Control1  = RX_FLUSH
                     D_CFG3  = 5'd11,  // W Control0  = TX_FLUSH (keep INT_MASK, HOST_CUR)
                     D_PDRST = 5'd12,  // W Reset     = PD_RESET
                     D_IDLE  = 5'd13,  // pick: hard reset / transmit / poll
                     D_HRST  = 5'd14,  // W Control3  = SEND_HARD_RESET
                     D_TX    = 5'd15,  // W FIFOs     = one packet
                     D_POLL  = 5'd16,  // R 0x3E..0x41 (Interrupta, Interruptb, Status0, Status1)
                     D_FIFO  = 5'd17;  // R FIFOs     = one packet

    reg [4:0] d_st;
    reg       cc2;           // 1 = CC2 is the active CC line
    reg [1:0] bc1;           // BC_LVL measured on CC1
    reg [1:0] bc_last;
    reg       vbus_last;
    reg       f_hr, f_txs, f_hs, f_rf, rx_empty;
    reg [1:0] wcnt;          // ms since the last transaction (for settle waits)

    // TX
    localparam [2:0] K_ACC = 3'd0, K_NS = 3'd1, K_REQ = 3'd2, K_SNK = 3'd3,
                     K_ENT = 3'd4, K_CRQ = 3'd5, K_KA = 3'd6, K_EREQ = 3'd7;
    reg [2:0] tx_kind;
    reg [2:0] tx_id;         // MessageIDCounter
    reg       tx_busy;       // waiting for I_TXSENT / I_RETRYFAIL / I_HARDSENT
    reg       req_p, snk_p, acc_p, ns_p, hr_p, ent_p, crq_p, ka_p;

    // RX parse
    reg       sop_ok;
    reg [4:0] h_type;
    reg [2:0] h_id, h_ndo;
    reg       h_ext;
    reg [2:0] act;           // EPR_Mode action / ECDB type (low 3 bits)
    reg       x_big;         // extended: Data Size > 26 (more than one chunk)
    reg       x_c1;          // extended: Chunk Number 1
    reg [27:0] apdo;         // EPR AVS APDO B27..0 (B31..28 = 1101b)
    reg [3:0] apdo_pos;      // its object position (8 or more)
    reg       found;

    assign avs_5a   = (apdo[7:0] >= 8'd140);

    // ------------------------------------------------------------------
    // Transaction descriptor for the current driver state
    // ------------------------------------------------------------------
    wire [3:0] tx_n   = (tx_kind == K_EREQ) ? 4'd8 : (tx_kind[2:1] == 2'b00) ? 4'd0 : 4'd4;
    wire       x_read = (d_st == D_WAITV) || (d_st == D_M1R) || (d_st == D_M2R) ||
                        (d_st == D_POLL)  || (d_st == D_FIFO);
    wire       x_fifo = (d_st == D_FIFO);

    reg [7:0] x_reg, x_val;
    reg [5:0] x_len;
    always @(*) begin
        x_val = 8'h00;
        x_len = 6'd1;
        case (d_st)
            D_SWRES: begin x_reg = 8'h0C; x_val = 8'h01; end
            D_PWR:   begin x_reg = 8'h0B; x_val = 8'h0F; end
            D_CTL3:  begin x_reg = 8'h09; x_val = 8'h07; end
            D_M1W:   begin x_reg = 8'h02; x_val = 8'h07; end
            D_M2W:   begin x_reg = 8'h02; x_val = 8'h0B; end
            D_CFG0:  begin x_reg = 8'h02; x_val = cc2 ? 8'h0B : 8'h07; end
            D_CFG1:  begin x_reg = 8'h03; x_val = cc2 ? 8'h26 : 8'h25; end
            D_CFG2:  begin x_reg = 8'h07; x_val = 8'h04; end
            D_CFG3:  begin x_reg = 8'h06; x_val = 8'h64; end
            D_PDRST: begin x_reg = 8'h0C; x_val = 8'h02; end
            D_HRST:  begin x_reg = 8'h09; x_val = 8'h47; end
            D_TX:    begin x_reg = 8'h43; x_len = 6'd11 + {2'b00, tx_n}; end
            D_POLL:  begin x_reg = 8'h3E; x_len = 6'd4; end
            D_FIFO:  x_reg = 8'h43;
            default: x_reg = 8'h40;                  // WAITV, M1R, M2R: Status0
        endcase
    end

    // Settle time before a read: 1 ms between VBUS polls, 2 ms after switching MEAS_CCx
    wire x_wait_ok = (d_st == D_WAITV) ? (wcnt >= 2'd1) :
                     ((d_st == D_M1R) || (d_st == D_M2R)) ? (wcnt >= 2'd2) : 1'b1;

    // ------------------------------------------------------------------
    // TX packet bytes: SOP1 x3, SOP2, PACKSYM|len, header, data, JAM_CRC,
    // EOP, TXOFF, TXON
    // ------------------------------------------------------------------
    reg  [4:0]  tx_type;
    always @(*)
        case (tx_kind)
            K_ACC:   tx_type = 5'h03;   // Accept
            K_NS:    tx_type = 5'h10;   // Not_Supported
            K_REQ:   tx_type = 5'h02;   // Request
            K_SNK:   tx_type = 5'h04;   // Sink_Capabilities
            K_ENT:   tx_type = 5'h0A;   // EPR_Mode
            K_CRQ:   tx_type = 5'h11;   // EPR_Source_Capabilities (Chunk Request), extended
            K_KA:    tx_type = 5'h10;   // Extended_Control, extended
            default: tx_type = 5'h09;   // EPR_Request
        endcase
    wire        tx_ext  = (tx_kind == K_CRQ) || (tx_kind == K_KA);
    // Header: ext | NDO | MessageID | power role 0 (sink) | rev 10b (3.x) | data role 0 (UFP) | type
    wire [15:0] tx_hdr  = {tx_ext, 1'b0, tx_n[3:2], tx_id, 1'b0, 2'b10, 1'b0, tx_type};

    reg  [5:0] bidx;
    wire [5:0] tk = bidx - 6'd7;                     // index after the header
    // EPR AVS RDO (Table 6.26): position, EPR capable (B22), voltage in 25 mV
    // units = 600 + 20 x step (15.0 V + 0.5 V x step), current in 50 mA units
    // 100 (5 A) or 60 (3 A). The second object is a copy of the APDO.
    wire [11:0] v25    = 12'd600 + {3'd0, req_idx, 4'd0} + {5'd0, req_idx, 2'd0};
    wire [6:0]  cur50  = avs_5a ? 7'd100 : 7'd60;
    wire [31:0] erdo   = {apdo_pos, 5'd0, 1'b1, 1'b0, v25, 2'b00, cur50};   // 4+5+1+1+12+2+7
    reg  [31:0] tx_dw;
    always @(*)
        case (tx_kind)
            K_REQ:   tx_dw = RDO_5V;
            K_SNK:   tx_dw = SNK_PDO_5V;
            K_ENT:   tx_dw = EPRMDO_ENT;
            K_CRQ:   tx_dw = CHUNK_REQ;
            K_KA:    tx_dw = KEEPALIVE;
            default: tx_dw = tk[2] ? {4'hD, apdo} : erdo;
        endcase
    reg  [7:0] tx_byte;
    always @(*) begin
        if (bidx < 6'd3)       tx_byte = 8'h12;                       // SOP1
        else if (bidx == 6'd3) tx_byte = 8'h13;                       // SOP2
        else if (bidx == 6'd4) tx_byte = 8'h82 + {4'b0000, tx_n};     // PACKSYM | (2 + N)
        else if (bidx == 6'd5) tx_byte = tx_hdr[7:0];
        else if (bidx == 6'd6) tx_byte = tx_hdr[15:8];
        else if (tk < {2'b00, tx_n}) begin
            case (tk[1:0])
                2'd0: tx_byte = tx_dw[7:0];
                2'd1: tx_byte = tx_dw[15:8];
                2'd2: tx_byte = tx_dw[23:16];
                default: tx_byte = tx_dw[31:24];
            endcase
        end else begin
            case (tk[1:0] - tx_n[1:0])                // tx_n is a multiple of 4
                2'd0: tx_byte = 8'hFF;                // JAM_CRC
                2'd1: tx_byte = 8'h14;                // EOP
                2'd2: tx_byte = 8'hFE;                // TXOFF
                default: tx_byte = 8'hA1;             // TXON: start sending
            endcase
        end
    end

    // ------------------------------------------------------------------
    // Transaction engine: START, addr+W, reg, then either data bytes + STOP,
    // or repeated START, addr+R, read bytes (ACK all but the last) + STOP.
    // ------------------------------------------------------------------
    localparam [3:0] E_IDLE = 4'd0, E_S = 4'd1, E_AW = 4'd2, E_RG = 4'd3, E_WD = 4'd4,
                     E_RS = 4'd5, E_AR = 4'd6, E_RD = 4'd7, E_FIN = 4'd8;
    reg [3:0] e_st;
    reg       rd_wait;       // E_RD: a byte is in i_dout

    wire [2:0] ndo_now  = (bidx == 6'd2) ? i_dout[6:4] : h_ndo;
    wire [5:0] last_idx = x_fifo ? (6'd6 + {1'b0, ndo_now, 2'b00}) : (x_len - 6'd1);
    wire [5:0] next_idx = rd_wait ? (bidx + 6'd1) : 6'd0;
    wire       rd_last  = rd_wait && (bidx == last_idx);

    always @(*) begin
        i_go  = 1'b0;
        i_cmd = C_WRITE;
        i_din = 8'h00;
        i_ack = 1'b1;
        case (e_st)
            E_S, E_RS: begin i_go = 1'b1; i_cmd = C_START; end
            E_AW:      begin i_go = 1'b1; i_din = 8'h44; end            // 0x22 << 1 | W
            E_AR:      begin i_go = 1'b1; i_din = 8'h45; end            // 0x22 << 1 | R
            E_RG:      begin i_go = 1'b1; i_din = x_reg; end
            E_WD: begin
                i_go = 1'b1;
                if (bidx == x_len) i_cmd = C_STOP;
                else               i_din = x_fifo ? 8'h00 : ((d_st == D_TX) ? tx_byte : x_val);
            end
            E_RD: begin
                i_go = 1'b1;
                if (rd_last) i_cmd = C_STOP;
                else begin
                    i_cmd = C_READ;
                    i_ack = (next_idx != last_idx);
                end
            end
            default: ;
        endcase
    end

    wire i_take = i_go && !i_busy;                   // the master accepts this edge
    wire x_done = (e_st == E_FIN) && !i_busy;
    wire rx_byte = (e_st == E_RD) && i_take && rd_wait;   // i_dout holds byte bidx

    // ------------------------------------------------------------------
    // Parse helpers
    // ------------------------------------------------------------------
    wire       h_ctrl = !h_ext && (h_ndo == 3'd0);
    wire [5:0] dk     = bidx - 6'd3;                 // data byte index (ext: 0-1 = ext header)
    // chunk 1 of EPR_Source_Capabilities: data byte dk is byte dk + 24 of the
    // message, so object position = dk / 4 + 7 and dk[1:0] is the byte in it
    wire       ecaps1 = h_ext && (h_type == 5'h11) && x_c1;

    // ------------------------------------------------------------------
    // Events: one-cycle decodes of the packet that has just been read
    // ------------------------------------------------------------------
    wire poll_end = (d_st == D_POLL) && x_done && vbus_last;
    wire rx_end   = (d_st == D_FIFO) && x_done && sop_ok && !(h_ctrl && h_type == 5'h01);  // not GoodCRC
    wire rx_data  = rx_end && !h_ext && !h_ctrl;
    wire rx_ctl   = rx_end && h_ctrl;
    wire chunk0   = !x_c1 && x_big;                  // EPR caps chunk 0 of 2: ask for chunk 1

    assign ev_hard_reset_rx = poll_end && f_hr;
    assign ev_error         = poll_end && !f_hr && !f_hs && f_rf;
    assign ev_caps          = rx_data && (h_type == 5'h01);                  // Source_Capabilities
    assign ev_epr_ok        = rx_data && (h_type == 5'h0A) && (act == 3'd3); // EPR_Mode Enter Succeeded
    assign ev_epr_fail      = rx_data && (h_type == 5'h0A) && act[2];        // Enter Failed, Exit
    assign ev_ecaps         = rx_end && h_ext && (h_type == 5'h11) && !chunk0;
    assign ev_accept        = rx_ctl && (h_type == 5'h03);
    assign ev_reject        = rx_ctl && (h_type == 5'h04 || h_type == 5'h0C || h_type == 5'h10);  // Reject, Wait, Not_Supported
    assign ev_ps_rdy        = rx_ctl && (h_type == 5'h06);
    assign ev_get_sink_cap  = rx_ctl && (h_type == 5'h08);

    // ------------------------------------------------------------------
    // Main
    // ------------------------------------------------------------------
    always @(posedge clk) begin

        if (rdo_send)        req_p <= 1'b1;
        if (snk_caps_send)   snk_p <= 1'b1;
        if (hard_reset_send) hr_p  <= 1'b1;
        if (enter_send)      ent_p <= 1'b1;
        if (ka_send)         ka_p  <= 1'b1;

        if (tick_1ms && wcnt != 2'd3) wcnt <= wcnt + 2'd1;

        if (rst) begin
            d_st         <= D_SWRES;
            e_st         <= E_IDLE;
            attached     <= 1'b0;
            caps_epr     <= 1'b0;
            caps_has_avs <= 1'b0;
            cc2          <= 1'b0;
            bc1          <= 2'd0;
            bc_last      <= 2'd0;
            vbus_last    <= 1'b0;
            rx_empty     <= 1'b1;
            {f_hr, f_txs, f_hs, f_rf} <= 4'b0;
            wcnt         <= 2'd0;
            tx_kind      <= K_ACC;
            tx_id        <= 3'd0;
            tx_busy      <= 1'b0;
            {req_p, snk_p, acc_p, ns_p, hr_p, ent_p, crq_p, ka_p} <= 8'b0;
            bidx         <= 6'd0;
            rd_wait      <= 1'b0;
            sop_ok       <= 1'b0;
            h_type       <= 5'd0;
            h_id         <= 3'd0;
            h_ndo        <= 3'd0;
            h_ext        <= 1'b0;
            act          <= 3'd0;
            x_big        <= 1'b0;
            x_c1         <= 1'b0;
            apdo         <= 28'd0;
            apdo_pos     <= 4'd0;
            found        <= 1'b0;
        end else begin
            // ---------------- transaction engine ----------------
            case (e_st)
                E_S:  if (i_take) e_st <= E_AW;
                E_AW: if (i_take) e_st <= E_RG;
                E_RG: if (i_take) begin e_st <= x_read ? E_RS : E_WD; bidx <= 6'd0; end
                E_WD: if (i_take) begin
                          if (bidx == x_len) e_st <= E_FIN;
                          else               bidx <= bidx + 6'd1;
                      end
                E_RS: if (i_take) e_st <= E_AR;
                E_AR: if (i_take) begin e_st <= E_RD; rd_wait <= 1'b0; bidx <= 6'd0; end
                E_RD: if (i_take) begin
                          if (rd_last)      e_st <= E_FIN;
                          else if (rd_wait) bidx <= bidx + 6'd1;
                          rd_wait <= 1'b1;
                      end
                E_FIN: if (!i_busy) e_st <= E_IDLE;
                default: ;
            endcase

            // ---------------- bytes as they arrive ----------------
            if (rx_byte) begin
                case (d_st)
                    D_POLL: begin
                        if (bidx == 6'd0) {f_rf, f_hs, f_txs, f_hr} <= {i_dout[4], i_dout[3], i_dout[2], i_dout[0]};
                        if (bidx == 6'd2) vbus_last <= i_dout[7];
                        if (bidx == 6'd3) rx_empty  <= i_dout[5];
                    end
                    D_FIFO: begin
                        if (bidx == 6'd0) sop_ok <= (i_dout[7:5] == 3'b111);
                        if (bidx == 6'd1) h_type <= i_dout[4:0];
                        if (bidx == 6'd2) begin
                            h_ext <= i_dout[7];
                            h_ndo <= i_dout[6:4];
                            h_id  <= i_dout[3:1];
                            found <= 1'b0;
                            x_c1  <= 1'b0;
                        end
                        if (bidx >= 6'd3) begin
                            // Source_Capabilities: 5 V PDO byte 2, B23 = EPR Mode capable
                            if (!h_ext && h_type == 5'h01 && dk == 6'd2) caps_epr <= i_dout[7];
                            // EPR_Mode action (byte 3) / ECDB type (ext byte 2)
                            if (dk == (h_ext ? 6'd2 : 6'd3)) act <= i_dout[2:0];
                            if (h_ext && dk == 6'd0) x_big <= (i_dout > 8'd26);
                            if (h_ext && dk == 6'd1) begin
                                x_c1 <= (i_dout[6:3] == 4'd1);
                                if (i_dout[0]) x_big <= 1'b1;
                            end
                            // EPR AVS APDO: B31..28 = 1101b; keep the first one
                            if (ecaps1 && dk >= 6'd4 && !found) begin
                                case (dk[1:0])
                                    2'd0: apdo[7:0]   <= i_dout;
                                    2'd1: apdo[15:8]  <= i_dout;
                                    2'd2: apdo[23:16] <= i_dout;
                                    default: begin
                                        apdo[27:24] <= i_dout[3:0];
                                        if (i_dout[7:4] == 4'hD) begin
                                            found    <= 1'b1;
                                            apdo_pos <= {1'b0, dk[4:2]} + 4'd7;
                                        end
                                    end
                                endcase
                            end
                        end
                    end
                    default: begin                   // Status0 reads
                        vbus_last <= i_dout[7];
                        bc_last   <= i_dout[1:0];
                    end
                endcase
            end

            // ---------------- driver ----------------
            if (d_st == D_IDLE) begin
                if (hr_p) begin
                    hr_p <= 1'b0;
                    d_st <= D_HRST;
                end else if (!tx_busy && (acc_p || crq_p || req_p || ent_p || ka_p || snk_p || ns_p)) begin
                    if (acc_p)      begin tx_kind <= K_ACC; acc_p <= 1'b0; end
                    else if (crq_p) begin tx_kind <= K_CRQ; crq_p <= 1'b0; end
                    else if (req_p) begin tx_kind <= epr ? K_EREQ : K_REQ; req_p <= 1'b0; end
                    else if (ent_p) begin tx_kind <= K_ENT; ent_p <= 1'b0; end
                    else if (ka_p)  begin tx_kind <= K_KA;  ka_p  <= 1'b0; end
                    else if (snk_p) begin tx_kind <= K_SNK; snk_p <= 1'b0; end
                    else            begin tx_kind <= K_NS;  ns_p  <= 1'b0; end
                    d_st <= D_TX;
                end else begin
                    d_st <= D_POLL;
                end
            end else if (e_st == E_IDLE && x_wait_ok) begin
                e_st <= E_S;                         // start this state's transaction
            end else if (x_done) begin
                wcnt <= 2'd0;
                case (d_st)
                    D_SWRES: d_st <= D_PWR;
                    D_PWR:   d_st <= D_CTL3;
                    D_CTL3:  d_st <= D_WAITV;
                    D_WAITV: d_st <= vbus_last ? D_M1W : D_WAITV;
                    D_M1W:   d_st <= D_M1R;
                    D_M1R:   begin bc1 <= bc_last; d_st <= D_M2W; end
                    D_M2W:   d_st <= D_M2R;
                    D_M2R: begin
                        if (bc1 == 2'd0 && bc_last == 2'd0) d_st <= D_WAITV;   // no Rp seen yet
                        else begin
                            cc2  <= (bc_last > bc1);
                            d_st <= D_CFG0;
                        end
                    end
                    D_CFG0:  d_st <= D_CFG1;
                    D_CFG1:  d_st <= D_CFG2;
                    D_CFG2:  d_st <= D_CFG3;
                    D_CFG3:  d_st <= D_PDRST;
                    D_PDRST: begin attached <= 1'b1; d_st <= D_IDLE; end
                    D_HRST:  begin tx_busy <= 1'b1; d_st <= D_IDLE; end
                    D_TX:    begin tx_busy <= 1'b1; d_st <= D_IDLE; end

                    D_POLL: begin
                        if (!vbus_last || f_hr || f_hs) begin   // detached, or Hard Reset received / sent
                            if (!vbus_last) begin
                                attached <= 1'b0;
                                d_st     <= D_WAITV;
                            end else
                                d_st     <= D_PDRST;
                            tx_id    <= 3'd0;               // counters restart
                            tx_busy  <= 1'b0;
                            {req_p, snk_p, acc_p, ns_p, hr_p, ent_p, crq_p, ka_p} <= 8'b0;
                        end else begin
                            if (f_txs) begin tx_busy <= 1'b0; tx_id <= tx_id + 3'd1; end
                            if (f_rf)  tx_busy <= 1'b0;
                            d_st <= rx_empty ? D_IDLE : D_FIFO;
                        end
                    end

                    D_FIFO: begin                            // events: see the decodes above
                        d_st <= D_IDLE;
                        if (rx_end) begin
                            if (h_ext) begin
                                if (h_type == 5'h11) begin           // EPR_Source_Capabilities
                                    if (chunk0) crq_p <= 1'b1;
                                    else        caps_has_avs <= found;
                                end else if (!(h_type == 5'h10 && act == 3'd4))
                                    ns_p <= 1'b1;                    // not EPR_KeepAlive_Ack
                            end else if (!h_ctrl) begin
                                if (h_type != 5'h01 && h_type != 5'h0A) ns_p <= 1'b1;
                            end else begin
                                case (h_type)
                                    5'h03, 5'h04, 5'h0C, 5'h10,
                                    5'h06, 5'h08, 5'h05: ;           // events, Ping
                                    5'h0D: begin                     // Soft_Reset: Accept, ID to 0
                                        acc_p <= 1'b1;
                                        tx_id <= 3'd0;
                                    end
                                    default: ns_p <= 1'b1;
                                endcase
                            end
                        end
                    end
                    default: d_st <= D_IDLE;
                endcase
            end
        end
    end

endmodule
