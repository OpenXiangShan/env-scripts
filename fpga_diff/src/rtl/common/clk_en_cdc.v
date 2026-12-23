// Closed-loop pulse-preserving clock-enable synchronizer across asynchronous
// clock domains (for example, a faster core/DiffTest clock to a slower LLC or
// RTC clock).
//
// Any isolated high pulse on src_en (including a single src_clk cycle) is held
// high on src_en_hold until dst_clk observes dst_en == 1 and acknowledges back,
// guaranteeing eventual destination enable (forward progress) under heavy
// backpressure. Multiple pulses arriving during a single in-flight pause/resume
// handshake are coalesced via src_resume_pending rather than counted 1-for-1.
// Sustained src_en == 0 cleanly pauses dst_en == 0 once the prior high phase is
// acknowledged. Active-low sys_rstn asynchronously presets both domains (with
// local 2-FF synchronized reset release per clock domain) so gated clocks
// remain running during system reset and release without async-reset races.
module clk_en_cdc (
    input  wire src_clk,
    input  wire dst_clk,
    input  wire sys_rstn,
    input  wire src_en,
    output wire dst_en
);
    localparam [1:0] S_RUN            = 2'd0;
    localparam [1:0] S_PAUSE_WAIT_LOW = 2'd1;
    localparam [1:0] S_PAUSED         = 2'd2;
    localparam [1:0] S_RUN_WAIT_HIGH  = 2'd3;

    wire      src_rstn;
    wire      dst_rstn;
    reg [1:0] src_state;
    reg       src_en_hold;
    reg       src_resume_pending;
    (* ASYNC_REG = "TRUE" *) reg [1:0] ack_sync;
    (* ASYNC_REG = "TRUE" *) reg [1:0] en_sync;

    cdc_rstn_sync u_src_rstn_sync (
        .clk        (src_clk),
        .async_rstn (sys_rstn),
        .sync_rstn  (src_rstn)
    );

    cdc_rstn_sync u_dst_rstn_sync (
        .clk        (dst_clk),
        .async_rstn (sys_rstn),
        .sync_rstn  (dst_rstn)
    );

    always @(posedge dst_clk or negedge dst_rstn) begin
        if (!dst_rstn) begin
            en_sync <= 2'b11;
        end else begin
            en_sync <= {en_sync[0], src_en_hold};
        end
    end

    assign dst_en = en_sync[1];

    always @(posedge src_clk or negedge src_rstn) begin
        if (!src_rstn) begin
            ack_sync <= 2'b11;
        end else begin
            ack_sync <= {ack_sync[0], dst_en};
        end
    end

    wire ack = ack_sync[1];

    always @(posedge src_clk or negedge src_rstn) begin
        if (!src_rstn) begin
            src_state          <= S_RUN;
            src_en_hold        <= 1'b1;
            src_resume_pending <= 1'b0;
        end else begin
            case (src_state)
                S_RUN: begin
                    src_resume_pending <= 1'b0;
                    if (!src_en) begin
                        src_en_hold <= 1'b0;
                        src_state   <= S_PAUSE_WAIT_LOW;
                    end else begin
                        src_en_hold <= 1'b1;
                    end
                end

                S_PAUSE_WAIT_LOW: begin
                    src_en_hold <= 1'b0;
                    if (src_en) begin
                        src_resume_pending <= 1'b1;
                    end
                    if (!ack) begin
                        if (src_en || src_resume_pending) begin
                            src_en_hold        <= 1'b1;
                            src_resume_pending <= 1'b0;
                            src_state          <= S_RUN_WAIT_HIGH;
                        end else begin
                            src_state <= S_PAUSED;
                        end
                    end
                end

                S_PAUSED: begin
                    src_resume_pending <= 1'b0;
                    if (src_en) begin
                        src_en_hold <= 1'b1;
                        src_state   <= S_RUN_WAIT_HIGH;
                    end else begin
                        src_en_hold <= 1'b0;
                    end
                end

                S_RUN_WAIT_HIGH: begin
                    src_en_hold        <= 1'b1;
                    src_resume_pending <= 1'b0;
                    if (ack) begin
                        if (!src_en) begin
                            src_en_hold <= 1'b0;
                            src_state   <= S_PAUSE_WAIT_LOW;
                        end else begin
                            src_state <= S_RUN;
                        end
                    end
                end
            endcase
        end
    end
endmodule
