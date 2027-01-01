// Minimal FPGA board clock/reset distribution for core_def.
// Synchronizes active-low system reset into the AXI bus clock (sys_clk) and
// UART device clock (dev_clk).
module xilnx_crg (
    input  wire sys_clk,
    input  wire dev_clk,
    input  wire sys_rstn,

    output wire axi_bus_clk,
    output wire axi_bclk_sync_rstn,
    output wire uart_sclk,
    output wire uart_sclk_sync_rstn
);

  assign axi_bus_clk = sys_clk;
  assign uart_sclk   = dev_clk;

  RST_SYNC #(
      .SYNC_STAGES     (3),
      .PIPELINE_STAGES (1),
      .INIT            (1'b0)
  ) sysclk_rstn (
      .clk      (sys_clk),
      .async_in (sys_rstn),
      .sync_out (axi_bclk_sync_rstn)
  );

  RST_SYNC #(
      .SYNC_STAGES     (3),
      .PIPELINE_STAGES (1),
      .INIT            (1'b0)
  ) devclk_rstn (
      .clk      (dev_clk),
      .async_in (sys_rstn),
      .sync_out (uart_sclk_sync_rstn)
  );

endmodule
