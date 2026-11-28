`default_nettype none
`timescale 1ns/1ps
// i2c_master.v
// Byte-level I2C master with open-drain outputs (drive low or release).
// One command at a time: START (also repeated start), STOP, WRITE byte,
// READ byte (+ ACK or NACK). A command is accepted when go=1 and busy=0.
// No clock stretching (the FUSB302B does not stretch).

module i2c_master #(
    parameter integer CLK_HZ = 10_000_000,
    parameter integer I2C_HZ = 400_000
)(
    input  wire       clk,
    input  wire       rst,
    input  wire       go,
    input  wire [1:0] cmd,          // 0 START, 1 STOP, 2 WRITE, 3 READ
    input  wire [7:0] din,          // WRITE data
    input  wire       ack_send,     // READ: 1 = ACK this byte, 0 = NACK (last byte)
    output reg        busy,
    output reg  [7:0] dout,         // READ data, valid when busy falls
    output reg        scl_low,      // 1 = pull SCL low
    output reg        sda_low,      // 1 = pull SDA low
    input  wire       sda_in
);

    localparam [1:0] C_START = 2'd0, C_STOP = 2'd1, C_WRITE = 2'd2, C_READ = 2'd3;

    // Each bit is 4 quarter periods
    localparam integer Q  = (CLK_HZ / (4 * I2C_HZ) > 1) ? (CLK_HZ / (4 * I2C_HZ)) : 1;
    localparam integer QW = (Q > 1) ? $clog2(Q) : 1;

    reg [QW-1:0] qc;
    reg [1:0]    ph;
    reg [3:0]    bitn;
    reg [1:0]    op;
    reg [7:0]    sh;
    reg          ack_r;
    reg [1:0]    sy;

    wire qt = (qc == Q - 1);

    always @(posedge clk) begin
        sy <= {sy[0], sda_in};
        if (rst) begin
            busy    <= 1'b0;
            scl_low <= 1'b0;
            sda_low <= 1'b0;
            qc      <= {QW{1'b0}};
            ph      <= 2'd0;
            bitn    <= 4'd0;
            dout    <= 8'd0;
        end else if (!busy) begin
            if (go) begin
                busy  <= 1'b1;
                op    <= cmd;
                sh    <= din;
                ack_r <= ack_send;
                bitn  <= 4'd0;
                ph    <= 2'd0;
                qc    <= {QW{1'b0}};
            end
        end else begin
            qc <= qt ? {QW{1'b0}} : qc + 1'b1;
            if (qt) begin
                ph <= ph + 2'd1;
                case (op)
                C_START: case (ph)                       // also a repeated start
                    2'd0:    sda_low <= 1'b0;            // release SDA
                    2'd1:    scl_low <= 1'b0;            // release SCL
                    2'd2:    sda_low <= 1'b1;            // SDA falls while SCL high
                    default: begin scl_low <= 1'b1; busy <= 1'b0; end
                endcase
                C_STOP: case (ph)
                    2'd0:    sda_low <= 1'b1;
                    2'd1:    scl_low <= 1'b0;
                    2'd2:    sda_low <= 1'b0;            // SDA rises while SCL high
                    default: busy <= 1'b0;
                endcase
                default: case (ph)                       // WRITE / READ: 8 bits + ACK bit
                    2'd0:    sda_low <= (op == C_WRITE) ? ((bitn < 4'd8) && !sh[7])
                                                        : ((bitn == 4'd8) && ack_r);
                    2'd1:    scl_low <= 1'b0;
                    2'd2:    ;
                    default: begin
                        // sample at the end of SCL high, so the 2-flop sync has settled
                        if (bitn < 4'd8) sh <= {sh[6:0], (op == C_READ) ? sy[1] : 1'b0};
                        scl_low <= 1'b1;
                        if (bitn == 4'd8) begin
                            busy <= 1'b0;
                            dout <= sh;
                        end else begin
                            bitn <= bitn + 4'd1;
                        end
                    end
                endcase
                endcase
            end
        end
    end

endmodule
