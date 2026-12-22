// Two-stage active-low asynchronous-assert, synchronous-deassert reset
// synchronizer for FPGA clock-enable CDC modules.
module cdc_rstn_sync (
    input  wire clk,
    input  wire async_rstn,
    output wire sync_rstn
);
    (* ASYNC_REG = "TRUE" *) reg rstn_sync_0;
    (* ASYNC_REG = "TRUE" *) reg rstn_sync_1;

    always @(posedge clk or negedge async_rstn) begin
        if (!async_rstn) begin
            rstn_sync_0 <= 1'b0;
            rstn_sync_1 <= 1'b0;
        end else begin
            rstn_sync_0 <= 1'b1;
            rstn_sync_1 <= rstn_sync_0;
        end
    end

    assign sync_rstn = rstn_sync_1;
endmodule
