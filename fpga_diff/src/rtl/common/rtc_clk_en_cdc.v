// Counted credit-based clock-enable CDC from the core/DiffTest clock domain
// (src_clk) to the slower RTC clock domain (dst_clk, e.g. tmclk).
//
// Both src_en and bypass must be synchronous to src_clk; sys_rstn is an
// active-low asynchronous system reset synchronized locally into both domains.
//
// Every RATIO active src_clk cycles (src_en == 1 && !bypass) earns one RTC
// tick credit, transferred across clock domains via a 4-bit Gray-coded credit
// counter (capacity 15 in-flight ticks). Each credit produces exactly one
// single-cycle dst_en pulse on dst_clk, passing exactly one gated RTC clock
// rising edge through DifftestClockGate (BUFGCE). Continuous running paces
// gated RTC edges at an average rate of f_src / RATIO (with idle dst_clk
// cycles whenever f_dst > f_src / RATIO, e.g. under PLL floor clamping or
// upward quantization), an isolated RATIO-cycle burst emits exactly one gated
// RTC edge, and sustained pause stops cleanly with zero accumulated drift.
// When bypass is asserted (CPU reset), counting freezes without clearing the
// sub-tick divider remainder, src_bypass_reg crosses glitch-free to dst_clk
// to force dst_en high, and neither credit counter resets, preventing any
// bypass-pulse desynchronization or lost remainder.
module rtc_clk_en_cdc #(
    parameter integer RATIO = 50
) (
    input  wire src_clk,
    input  wire dst_clk,
    input  wire sys_rstn,
    input  wire src_en,
    input  wire bypass,
    output wire dst_en
);
    localparam integer EFF_RATIO = (RATIO > 1) ? RATIO : 1;
    localparam integer CNT_W     = (EFF_RATIO > 1) ? $clog2(EFF_RATIO) : 1;
    localparam integer CRED_W    = 4;
    localparam [CRED_W-1:0] CRED_MAX_INFLIGHT = 4'd15;

    function [CRED_W-1:0] bin2gray;
        input [CRED_W-1:0] b;
        begin
            bin2gray = b ^ (b >> 1);
        end
    endfunction

    function [CRED_W-1:0] gray2bin;
        input [CRED_W-1:0] g;
        begin
            gray2bin[3] = g[3];
            gray2bin[2] = g[3] ^ g[2];
            gray2bin[1] = g[3] ^ g[2] ^ g[1];
            gray2bin[0] = g[3] ^ g[2] ^ g[1] ^ g[0];
        end
    endfunction

    (* ASYNC_REG = "TRUE" *) reg src_rstn_sync_0;
    (* ASYNC_REG = "TRUE" *) reg src_rstn_sync_1;
    (* ASYNC_REG = "TRUE" *) reg dst_rstn_sync_0;
    (* ASYNC_REG = "TRUE" *) reg dst_rstn_sync_1;

    always @(posedge src_clk or negedge sys_rstn) begin
        if (!sys_rstn) begin
            src_rstn_sync_0 <= 1'b0;
            src_rstn_sync_1 <= 1'b0;
        end else begin
            src_rstn_sync_0 <= 1'b1;
            src_rstn_sync_1 <= src_rstn_sync_0;
        end
    end

    always @(posedge dst_clk or negedge sys_rstn) begin
        if (!sys_rstn) begin
            dst_rstn_sync_0 <= 1'b0;
            dst_rstn_sync_1 <= 1'b0;
        end else begin
            dst_rstn_sync_0 <= 1'b1;
            dst_rstn_sync_1 <= dst_rstn_sync_0;
        end
    end

    wire src_rstn = src_rstn_sync_1;
    wire dst_rstn = dst_rstn_sync_1;

    wire earn_tick;
    generate
        if (EFF_RATIO > 1) begin : gen_div
            localparam integer     CNT_ONE_INT = 1;
            localparam integer     CNT_MAX_INT = EFF_RATIO - 1;
            localparam [CNT_W-1:0] CNT_ZERO    = {CNT_W{1'b0}};
            localparam [CNT_W-1:0] CNT_ONE     = CNT_ONE_INT[CNT_W-1:0];
            localparam [CNT_W-1:0] CNT_MAX     = CNT_MAX_INT[CNT_W-1:0];
            reg [CNT_W-1:0] run_cnt;

            always @(posedge src_clk or negedge src_rstn) begin
                if (!src_rstn) begin
                    run_cnt <= CNT_ZERO;
                end else if (!bypass && src_en) begin
                    if (run_cnt == CNT_MAX) begin
                        run_cnt <= CNT_ZERO;
                    end else begin
                        run_cnt <= run_cnt + CNT_ONE;
                    end
                end
            end

            assign earn_tick = !bypass && src_en && (run_cnt == CNT_MAX);
        end else begin : gen_pass
            assign earn_tick = !bypass && src_en;
        end
    endgenerate

    reg [CRED_W-1:0] src_cred_bin;
    (* keep = "true" *) reg [CRED_W-1:0] src_cred_gray;
    reg [CRED_W-1:0] dst_cred_bin;
    (* keep = "true" *) reg [CRED_W-1:0] dst_cred_gray;
    reg              src_bypass_reg;

    (* ASYNC_REG = "TRUE" *) reg [CRED_W-1:0] dst_cred_gray_sync_0;
    (* ASYNC_REG = "TRUE" *) reg [CRED_W-1:0] dst_cred_gray_sync_1;
    (* ASYNC_REG = "TRUE" *) reg [CRED_W-1:0] src_cred_gray_sync_0;
    (* ASYNC_REG = "TRUE" *) reg [CRED_W-1:0] src_cred_gray_sync_1;
    (* ASYNC_REG = "TRUE" *) reg bypass_sync_0;
    (* ASYNC_REG = "TRUE" *) reg bypass_sync_1;
    reg dst_en_reg;

    always @(posedge src_clk or negedge src_rstn) begin
        if (!src_rstn) begin
            dst_cred_gray_sync_0 <= {CRED_W{1'b0}};
            dst_cred_gray_sync_1 <= {CRED_W{1'b0}};
            src_bypass_reg       <= 1'b1;
        end else begin
            dst_cred_gray_sync_0 <= dst_cred_gray;
            dst_cred_gray_sync_1 <= dst_cred_gray_sync_0;
            src_bypass_reg       <= bypass;
        end
    end

    wire [CRED_W-1:0] dst_cred_bin_sync = gray2bin(dst_cred_gray_sync_1);
    wire [CRED_W-1:0] cred_in_flight    = src_cred_bin - dst_cred_bin_sync;
    wire [CRED_W-1:0] src_cred_bin_next = src_cred_bin + 4'd1;

    always @(posedge src_clk or negedge src_rstn) begin
        if (!src_rstn) begin
            src_cred_bin  <= {CRED_W{1'b0}};
            src_cred_gray <= {CRED_W{1'b0}};
        end else if (earn_tick && (cred_in_flight != CRED_MAX_INFLIGHT)) begin
            src_cred_bin  <= src_cred_bin_next;
            src_cred_gray <= bin2gray(src_cred_bin_next);
        end
    end

    always @(posedge dst_clk or negedge dst_rstn) begin
        if (!dst_rstn) begin
            src_cred_gray_sync_0 <= {CRED_W{1'b0}};
            src_cred_gray_sync_1 <= {CRED_W{1'b0}};
            bypass_sync_0        <= 1'b1;
            bypass_sync_1        <= 1'b1;
        end else begin
            src_cred_gray_sync_0 <= src_cred_gray;
            src_cred_gray_sync_1 <= src_cred_gray_sync_0;
            bypass_sync_0        <= src_bypass_reg;
            bypass_sync_1        <= bypass_sync_0;
        end
    end

    wire cred_avail = (src_cred_gray_sync_1 != dst_cred_gray);
    wire [CRED_W-1:0] dst_cred_bin_next = dst_cred_bin + 4'd1;

    always @(posedge dst_clk or negedge dst_rstn) begin
        if (!dst_rstn) begin
            dst_cred_bin  <= {CRED_W{1'b0}};
            dst_cred_gray <= {CRED_W{1'b0}};
            dst_en_reg    <= 1'b1;
        end else begin
            if (cred_avail) begin
                dst_cred_bin  <= dst_cred_bin_next;
                dst_cred_gray <= bin2gray(dst_cred_bin_next);
            end
            dst_en_reg <= bypass_sync_1 || cred_avail;
        end
    end

    assign dst_en = dst_en_reg;
endmodule
