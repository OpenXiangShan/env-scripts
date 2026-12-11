`timescale 1ns/1ps

// Converts the local bus emitted by the UVHS generalBD IP into the existing
// DiffTest AXI-Lite config BAR.  The local bus has no ready signal, so posted
// writes followed immediately by a readback (or back-to-back posted writes)
// are queued in arrival order and issued one-by-one onto AXI-Lite.
// Capacity contract: 1 active AXI-Lite transaction + Q_DEPTH (8) queued
// commands (at most 9 outstanding commands before a readback or drain).
module uvhs_generalbd_axilite_bridge (
    input wire clk,
    input wire rstn,
    input wire gbd_wr_en,
    input wire [15:0] gbd_wr_addr,
    input wire [31:0] gbd_wdata,
    input wire gbd_rd_en,
    input wire [15:0] gbd_rd_addr,
    output reg [31:0] gbd_rdata,
    output reg gbd_rdata_vld,
    output reg [31:0] axil_awaddr,
    output reg axil_awvalid,
    input wire axil_awready,
    output reg [31:0] axil_wdata,
    output reg [3:0] axil_wstrb,
    output reg axil_wvalid,
    input wire axil_wready,
    input wire [1:0] axil_bresp,
    input wire axil_bvalid,
    output reg axil_bready,
    output reg [31:0] axil_araddr,
    output reg axil_arvalid,
    input wire axil_arready,
    input wire [31:0] axil_rdata,
    input wire [1:0] axil_rresp,
    input wire axil_rvalid,
    output reg axil_rready,
    input wire bar_err_wr_clr,
    input wire bar_err_rd_clr,
    output reg bar_wr_err,
    output reg bar_rd_err,
    input wire gbd_wr_is_flush,
    output wire flush_wr_pending
);
    localparam S_IDLE = 3'd0, S_AW_W = 3'd1, S_B = 3'd2,
               S_AR = 3'd3, S_R = 3'd4;
    localparam integer Q_AW = 3;
    localparam integer Q_DEPTH = 1 << Q_AW;

    reg [2:0] state;
    reg aw_done, w_done;
    reg [15:0] pending_addr;
    reg [31:0] pending_data;
    reg        pending_is_flush;

    reg        q_wr    [0:Q_DEPTH-1];
    reg        q_flush [0:Q_DEPTH-1];
    reg [15:0] q_addr  [0:Q_DEPTH-1];
    reg [31:0] q_data  [0:Q_DEPTH-1];
    reg [Q_AW-1:0] q_wptr, q_rptr;
    reg [Q_AW:0]   q_count;
    reg [Q_AW:0]   flush_cnt;

    wire in_valid = gbd_wr_en || gbd_rd_en;
    wire in_is_wr = gbd_wr_en;
    wire in_is_flush = gbd_wr_en && gbd_wr_is_flush;
    wire [15:0] in_addr = gbd_wr_en ? gbd_wr_addr : gbd_rd_addr;
    wire [31:0] in_data = gbd_wdata;
    wire tx_done = ((state == S_B) && axil_bvalid) ||
                   ((state == S_R) && axil_rvalid);
    wire can_launch = (state == S_IDLE) || tx_done;
    wire flush_enq = in_is_flush && (can_launch || (q_count < Q_DEPTH[Q_AW:0]));
    wire flush_deq = (state == S_B) && axil_bvalid && pending_is_flush;
    assign flush_wr_pending = (flush_cnt != {(Q_AW+1){1'b0}});

    wire b_resp_err = (state == S_B) && axil_bvalid && (axil_bresp != 2'b00);
    wire r_resp_err = (state == S_R) && axil_rvalid && (axil_rresp != 2'b00);

    integer i;
    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            state <= S_IDLE;
            aw_done <= 1'b0;
            w_done <= 1'b0;
            pending_addr <= 16'b0;
            pending_data <= 32'b0;
            pending_is_flush <= 1'b0;
            gbd_rdata <= 32'b0;
            gbd_rdata_vld <= 1'b0;
            bar_wr_err <= 1'b0;
            bar_rd_err <= 1'b0;
            q_wptr <= {Q_AW{1'b0}};
            q_rptr <= {Q_AW{1'b0}};
            q_count <= {(Q_AW+1){1'b0}};
            flush_cnt <= {(Q_AW+1){1'b0}};
            for (i = 0; i < Q_DEPTH; i = i + 1) begin
                q_wr[i] <= 1'b0;
                q_flush[i] <= 1'b0;
                q_addr[i] <= 16'b0;
                q_data[i] <= 32'b0;
            end
        end else begin
            gbd_rdata_vld <= 1'b0;
            flush_cnt <= flush_cnt + {{Q_AW{1'b0}}, flush_enq} - {{Q_AW{1'b0}}, flush_deq};
            if (b_resp_err)
                bar_wr_err <= 1'b1;
            else if (bar_err_wr_clr)
                bar_wr_err <= 1'b0;
            if (r_resp_err)
                bar_rd_err <= 1'b1;
            else if (bar_err_rd_clr)
                bar_rd_err <= 1'b0;
            if ((state == S_R) && axil_rvalid) begin
                gbd_rdata <= axil_rdata;
                gbd_rdata_vld <= 1'b1;
            end

            if (can_launch) begin
                if (q_count != {(Q_AW+1){1'b0}}) begin
                    pending_addr <= q_addr[q_rptr];
                    pending_data <= q_data[q_rptr];
                    pending_is_flush <= q_flush[q_rptr];
                    aw_done <= 1'b0;
                    w_done <= 1'b0;
                    state <= q_wr[q_rptr] ? S_AW_W : S_AR;
                    q_rptr <= q_rptr + {{(Q_AW-1){1'b0}}, 1'b1};
                    if (in_valid) begin
                        q_wr[q_wptr] <= in_is_wr;
                        q_flush[q_wptr] <= in_is_flush;
                        q_addr[q_wptr] <= in_addr;
                        q_data[q_wptr] <= in_data;
                        q_wptr <= q_wptr + {{(Q_AW-1){1'b0}}, 1'b1};
                    end else begin
                        q_count <= q_count - {{Q_AW{1'b0}}, 1'b1};
                    end
                end else if (in_valid) begin
                    pending_addr <= in_addr;
                    pending_data <= in_data;
                    pending_is_flush <= in_is_flush;
                    aw_done <= 1'b0;
                    w_done <= 1'b0;
                    state <= in_is_wr ? S_AW_W : S_AR;
                end else begin
                    pending_is_flush <= 1'b0;
                    state <= S_IDLE;
                end
            end else begin
                case (state)
                    S_AW_W: begin
                        if (axil_awvalid && axil_awready) aw_done <= 1'b1;
                        if (axil_wvalid && axil_wready) w_done <= 1'b1;
                        if ((aw_done || (axil_awvalid && axil_awready)) &&
                            (w_done || (axil_wvalid && axil_wready)))
                            state <= S_B;
                    end
                    S_AR: if (axil_arvalid && axil_arready) state <= S_R;
                    S_B, S_R: ;
                    default: state <= S_IDLE;
                endcase

                if (in_valid && (q_count < Q_DEPTH[Q_AW:0])) begin
                    q_wr[q_wptr] <= in_is_wr;
                    q_flush[q_wptr] <= in_is_flush;
                    q_addr[q_wptr] <= in_addr;
                    q_data[q_wptr] <= in_data;
                    q_wptr <= q_wptr + {{(Q_AW-1){1'b0}}, 1'b1};
                    q_count <= q_count + {{Q_AW{1'b0}}, 1'b1};
                end
`ifndef SYNTHESIS
                else if (in_valid && (q_count == Q_DEPTH[Q_AW:0])) begin
                    $error("uvhs_generalbd_axilite_bridge command queue overflow (>%0d queued)", Q_DEPTH);
                end
`endif
            end
        end
    end

    always @(*) begin
        axil_awaddr = {16'b0, pending_addr};
        axil_awvalid = (state == S_AW_W) && !aw_done;
        axil_wdata = pending_data;
        axil_wstrb = 4'hf;
        axil_wvalid = (state == S_AW_W) && !w_done;
        axil_bready = (state == S_B);
        axil_araddr = {16'b0, pending_addr};
        axil_arvalid = (state == S_AR);
        axil_rready = (state == S_R);
    end
endmodule
