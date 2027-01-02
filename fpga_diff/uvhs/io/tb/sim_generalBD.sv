`timescale 1ns/1ps

// Simulation-only behavioral model of UVHS U2.2 generalBD blackbox IP.
// Uses the exact gbd_sysbus_i / gbd_sysbus_o bit mapping from vendor sys_bram_ctrl.v
// so Verilator tests exercise the unmodified production uvhs_io_csr_hub.sv.
module generalBD (
    input  wire         i_clk,
    input  wire         i_rstn,
    input  wire         i_clk_en,

    output reg          o_wr_en,
    output reg  [15:0]  o_wr_addr,
    output reg  [31:0]  o_wdata,
    output reg          o_rd_en,
    output reg  [15:0]  o_rd_addr,
    input  wire [31:0]  i_rdata,
    input  wire         i_rdata_vld,

    input  wire [255:0] gbd_sysbus_i,
    output wire [255:0] gbd_sysbus_o
);
  // Match sys_bram_ctrl.v bit assignments:
  //   gbd_sysbus_i[0]     = s_clk (driven synchronously to i_clk in TB)
  //   gbd_sysbus_i[1]     = s_rst
  //   gbd_sysbus_i[2]     = s_wen
  //   gbd_sysbus_i[3]     = s_ren
  //   gbd_sysbus_i[19:4]  = s_addr
  //   gbd_sysbus_i[51:20] = s_wdata
  //   gbd_sysbus_o[38:7]  = s_rd_data
  //   gbd_sysbus_o[39]    = s_wr_vld
  //   gbd_sysbus_o[40]    = s_rd_vld
  //   gbd_sysbus_o[41]    = 1'b1
  wire        s_wen   = gbd_sysbus_i[2];
  wire        s_ren   = gbd_sysbus_i[3];
  wire [15:0] s_addr  = gbd_sysbus_i[19:4];
  wire [31:0] s_wdata = gbd_sysbus_i[51:20];

  reg        s_wr_vld;
  reg        s_rd_vld;
  reg [31:0] s_rd_data;

  assign gbd_sysbus_o = {214'd0, 1'b1, s_rd_vld, s_wr_vld, s_rd_data, 7'd0};

  always @(posedge i_clk or negedge i_rstn) begin
    if (!i_rstn) begin
      o_wr_en   <= 1'b0;
      o_wr_addr <= 16'd0;
      o_wdata   <= 32'd0;
      o_rd_en   <= 1'b0;
      o_rd_addr <= 16'd0;
      s_wr_vld  <= 1'b0;
      s_rd_vld  <= 1'b0;
      s_rd_data <= 32'd0;
    end else if (i_clk_en) begin
      o_wr_en  <= s_wen;
      o_wr_addr <= s_addr;
      o_wdata  <= s_wdata;
      s_wr_vld <= s_wen;

      o_rd_en   <= s_ren;
      o_rd_addr <= s_addr;

      s_rd_vld  <= i_rdata_vld;
      if (i_rdata_vld) begin
        s_rd_data <= i_rdata;
      end
    end
  end

  wire _unused = &{1'b0, gbd_sysbus_i[255:52], gbd_sysbus_i[1:0]};
endmodule
