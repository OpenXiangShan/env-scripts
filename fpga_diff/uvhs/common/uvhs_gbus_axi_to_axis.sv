`timescale 1ns/1ps

// Convert GeneralBus AXI3 writes into the existing DifftestMemCtrl AXI-stream
// H2C engine.  H2CAXIs2Mem ignores AXI addresses and byte strobes and writes
// full-width beats sequentially into physical DRAM from 0x80000000 using
// HOST_IO_H2C_SIZE_MB.  Each AXI3 burst (up to 16 beats) is buffered and
// validated atomically before emitting AXIS beats, so any burst containing a
// partial WSTRB beat (or >16 beats without WLAST) drops all beats without
// leaking partial prefixes to H2CAXIs2Mem and returns SLVERR (2'b10) on B even
// when downstream m_tready is permanently low.  On shared hardware sink reset
// (`sink_rstn` low), ST_SEND aborts immediately to SLVERR.  On software H2C
// abort (`flush` high while `sink_rstn` stays high), bursts in ST_IDLE/ST_RECV
// fail without asserting m_tvalid, while an already-presented beat in ST_SEND
// stays stable until m_tready handshakes (where H2CAXIs2Mem discards beats
// while disabled) and then drops remaining burst beats with SLVERR.  Reads
// outside the C2H aperture complete their full AXI3 burst with DECERR (2'b11)
// because H2C is write-only.
module uvhs_gbus_axi_to_axis #(
    parameter integer ID_WIDTH = 8,
    parameter integer DATA_WIDTH = 256
) (
    input wire clk,
    input wire rstn,
    input wire sink_rstn,
    input wire flush,
    input wire hold_send,

    input wire [ID_WIDTH-1:0] s_awid,
    input wire s_awvalid,
    output wire s_awready,
    input wire [DATA_WIDTH-1:0] s_wdata,
    input wire [DATA_WIDTH/8-1:0] s_wstrb,
    input wire s_wlast,
    input wire s_wvalid,
    output wire s_wready,
    output wire [ID_WIDTH-1:0] s_bid,
    output wire [1:0] s_bresp,
    output wire s_bvalid,
    input wire s_bready,

    input wire [ID_WIDTH-1:0] s_arid,
    input wire [3:0] s_arlen,
    input wire s_arvalid,
    output wire s_arready,
    output wire [ID_WIDTH-1:0] s_rid,
    output wire [DATA_WIDTH-1:0] s_rdata,
    output wire [1:0] s_rresp,
    output wire s_rlast,
    output wire s_rvalid,
    input wire s_rready,

    output wire m_tvalid,
    output wire [DATA_WIDTH-1:0] m_tdata,
    output wire [DATA_WIDTH/8-1:0] m_tkeep,
    output wire m_tlast,
    input wire m_tready
);
    localparam [2:0] ST_IDLE = 3'd0;
    localparam [2:0] ST_RECV = 3'd1;
    localparam [2:0] ST_WAIT_SEND = 3'd2;
    localparam [2:0] ST_SEND = 3'd3;
    localparam [2:0] ST_RESP = 3'd4;
    localparam [1:0] AXI_RESP_OKAY = 2'b00;
    localparam [1:0] AXI_RESP_SLVERR = 2'b10;
    localparam [1:0] AXI_RESP_DECERR = 2'b11;

    reg [2:0] state;
    reg [ID_WIDTH-1:0] awid_q;
    (* ram_style = "distributed" *) reg [DATA_WIDTH-1:0] burst_mem [0:15];
    reg [4:0] recv_cnt;
    reg [3:0] last_idx;
    reg [3:0] send_idx;
    reg strb_err_q;
    reg abort_send_q;
    reg [ID_WIDTH-1:0] arid_q;
    reg rvalid_q;
    reg [3:0] read_remaining;

    wire aw_fire = s_awvalid & s_awready;
    wire w_fire = s_wvalid & s_wready;
    wire m_fire = m_tvalid & m_tready;
    wire b_fire = s_bvalid & s_bready;
    wire ar_fire = s_arvalid & s_arready;
    wire r_fire = s_rvalid & s_rready;
    wire beat_strb_bad = (s_wstrb != {DATA_WIDTH/8{1'b1}});
    wire beat_overflow = (recv_cnt == 5'd16);

    always @(posedge clk) begin
        if (w_fire && !beat_overflow)
            burst_mem[recv_cnt[3:0]] <= s_wdata;
    end

    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            state <= ST_IDLE;
            awid_q <= {ID_WIDTH{1'b0}};
            recv_cnt <= 5'd0;
            last_idx <= 4'd0;
            send_idx <= 4'd0;
            strb_err_q <= 1'b0;
            abort_send_q <= 1'b0;
        end else begin
            case (state)
                ST_IDLE: begin
                    if (aw_fire) begin
                        awid_q <= s_awid;
                        recv_cnt <= 5'd0;
                        last_idx <= 4'd0;
                        send_idx <= 4'd0;
                        strb_err_q <= !sink_rstn || flush;
                        abort_send_q <= 1'b0;
                        state <= ST_RECV;
                    end
                end
                ST_RECV: begin
                    if (!sink_rstn || flush)
                        strb_err_q <= 1'b1;
                    if (w_fire) begin
                        if (beat_strb_bad || beat_overflow || !sink_rstn || flush)
                            strb_err_q <= 1'b1;
                        if (s_wlast) begin
                            if (strb_err_q || beat_strb_bad || beat_overflow || !sink_rstn || flush) begin
                                state <= ST_RESP;
                            end else begin
                                last_idx <= recv_cnt[3:0];
                                send_idx <= 4'd0;
                                abort_send_q <= 1'b0;
                                state <= hold_send ? ST_WAIT_SEND : ST_SEND;
                            end
                        end else if (recv_cnt == 5'd15) begin
                            // Exceeding AXI3 16-beat max without WLAST fails
                            // the burst cleanly once WLAST arrives.
                            strb_err_q <= 1'b1;
                            recv_cnt <= 5'd16;
                        end else if (!beat_overflow) begin
                            recv_cnt <= recv_cnt + 5'd1;
                        end
                    end
                end
                ST_WAIT_SEND: begin
                    // Defer presenting TVALID for a post-flush burst until the
                    // flush BAR write's B response confirms H2CAXIs2Mem finished
                    // its abort CDC handshake, so a new burst can never be eaten.
                    if (!sink_rstn || flush) begin
                        strb_err_q <= 1'b1;
                        state <= ST_RESP;
                    end else if (!hold_send) begin
                        state <= ST_SEND;
                    end
                end
                ST_SEND: begin
                    if (!sink_rstn) begin
                        // Shared hardware reset of the H2C sink aborts immediately.
                        strb_err_q <= 1'b1;
                        abort_send_q <= 1'b0;
                        state <= ST_RESP;
                    end else if (m_fire) begin
                        if (abort_send_q || flush) begin
                            strb_err_q <= 1'b1;
                            abort_send_q <= 1'b0;
                            state <= ST_RESP;
                        end else if (send_idx == last_idx) begin
                            state <= ST_RESP;
                        end else begin
                            send_idx <= send_idx + 4'd1;
                        end
                    end else if (flush) begin
                        // Keep the already-presented AXIS beat stable until
                        // m_tready handshakes (H2CAXIs2Mem discards when
                        // disabled), then drop remaining beats with SLVERR.
                        strb_err_q <= 1'b1;
                        abort_send_q <= 1'b1;
                    end
                end
                ST_RESP: begin
                    if (b_fire)
                        state <= ST_IDLE;
                end
                default: state <= ST_IDLE;
            endcase
        end
    end

    assign s_awready = (state == ST_IDLE);
    assign s_wready = (state == ST_RECV);
    // Only shared hardware sink reset (sink_rstn low) may deassert m_tvalid
    // without a handshake; software flush keeps an already-presented beat
    // stable until m_tready accepts it.
    assign m_tvalid = (state == ST_SEND) && sink_rstn;
    assign m_tdata = burst_mem[send_idx];
    assign m_tkeep = {DATA_WIDTH/8{1'b1}};
    assign m_tlast = (send_idx == last_idx);
    assign s_bid = awid_q;
    assign s_bresp = strb_err_q ? AXI_RESP_SLVERR : AXI_RESP_OKAY;
    assign s_bvalid = (state == ST_RESP);

    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            rvalid_q <= 1'b0;
            arid_q <= {ID_WIDTH{1'b0}};
            read_remaining <= 4'b0;
        end else begin
            if (ar_fire) begin
                rvalid_q <= 1'b1;
                arid_q <= s_arid;
                read_remaining <= s_arlen;
            end else if (r_fire) begin
                if (s_rlast)
                    rvalid_q <= 1'b0;
                else
                    read_remaining <= read_remaining - 1'b1;
            end
        end
    end

    assign s_arready = ~rvalid_q;
    assign s_rvalid = rvalid_q;
    assign s_rid = arid_q;
    assign s_rdata = {DATA_WIDTH{1'b0}};
    assign s_rresp = AXI_RESP_DECERR;
    assign s_rlast = (read_remaining == 4'd0);
endmodule
