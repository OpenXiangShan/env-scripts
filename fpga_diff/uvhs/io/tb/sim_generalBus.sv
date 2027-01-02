`timescale 1ns/1ps

// Minimal simulation/lint stub for vendor uvw_general_bus blackbox IP.
module uvw_general_bus (
    input  wire         dut_axi_aclk,
    input  wire         dut_axi_aclk_en,
    input  wire         dut_axi_aresetn,
    output wire [7:0]   dut_axi_awid,
    output wire [31:0]  dut_axi_awaddr,
    output wire [3:0]   dut_axi_awlen,
    output wire [2:0]   dut_axi_awsize,
    output wire [1:0]   dut_axi_awburst,
    output wire [1:0]   dut_axi_awlock,
    output wire [3:0]   dut_axi_awcache,
    output wire [2:0]   dut_axi_awprot,
    output wire [3:0]   dut_axi_awqos,
    output wire         dut_axi_awvalid,
    input  wire         dut_axi_awready,
    output wire [7:0]   dut_axi_wid,
`ifdef SIM_GBUS_256
    output wire [255:0] dut_axi_wdata,
    output wire [31:0]  dut_axi_wstrb,
`else
    output wire [63:0]  dut_axi_wdata,
    output wire [7:0]   dut_axi_wstrb,
`endif
    output wire         dut_axi_wlast,
    output wire         dut_axi_wvalid,
    input  wire         dut_axi_wready,
    input  wire [7:0]   dut_axi_bid,
    input  wire [1:0]   dut_axi_bresp,
    input  wire         dut_axi_bvalid,
    output wire         dut_axi_bready,
    output wire [7:0]   dut_axi_arid,
    output wire [31:0]  dut_axi_araddr,
    output wire [3:0]   dut_axi_arlen,
    output wire [2:0]   dut_axi_arsize,
    output wire [1:0]   dut_axi_arburst,
    output wire [1:0]   dut_axi_arlock,
    output wire [3:0]   dut_axi_arcache,
    output wire [2:0]   dut_axi_arprot,
    output wire [3:0]   dut_axi_arqos,
    output wire         dut_axi_arvalid,
    input  wire         dut_axi_arready,
    input  wire [7:0]   dut_axi_rid,
`ifdef SIM_GBUS_256
    input  wire [255:0] dut_axi_rdata,
`else
    input  wire [63:0]  dut_axi_rdata,
`endif
    input  wire [1:0]   dut_axi_rresp,
    input  wire         dut_axi_rlast,
    input  wire         dut_axi_rvalid,
    output wire         dut_axi_rready,
    output wire [255:0] sysbus_ghbd_o,
    input  wire [255:0] sysbus_ghbd_i
);
  assign dut_axi_awid    = 8'd0;
  assign dut_axi_awaddr  = 32'd0;
  assign dut_axi_awlen   = 4'd0;
  assign dut_axi_awsize  = 3'd0;
  assign dut_axi_awburst = 2'd0;
  assign dut_axi_awlock  = 2'd0;
  assign dut_axi_awcache = 4'd0;
  assign dut_axi_awprot  = 3'd0;
  assign dut_axi_awqos   = 4'd0;
  assign dut_axi_awvalid = 1'b0;
  assign dut_axi_wid     = 8'd0;
`ifdef SIM_GBUS_256
  assign dut_axi_wdata   = 256'd0;
  assign dut_axi_wstrb   = 32'd0;
`else
  assign dut_axi_wdata   = 64'd0;
  assign dut_axi_wstrb   = 8'd0;
`endif
  assign dut_axi_wlast   = 1'b0;
  assign dut_axi_wvalid  = 1'b0;
  assign dut_axi_bready  = 1'b1;
  assign dut_axi_arid    = 8'd0;
  assign dut_axi_araddr  = 32'd0;
  assign dut_axi_arlen   = 4'd0;
  assign dut_axi_arsize  = 3'd0;
  assign dut_axi_arburst = 2'd0;
  assign dut_axi_arlock  = 2'd0;
  assign dut_axi_arcache = 4'd0;
  assign dut_axi_arprot  = 3'd0;
  assign dut_axi_arqos   = 4'd0;
  assign dut_axi_arvalid = 1'b0;
  assign dut_axi_rready  = 1'b1;
  assign sysbus_ghbd_o   = 256'd0;
  wire _unused = &{1'b0, dut_axi_aclk, dut_axi_aclk_en, dut_axi_aresetn,
                   dut_axi_awready, dut_axi_wready, dut_axi_bid, dut_axi_bresp,
                   dut_axi_bvalid, dut_axi_arready, dut_axi_rid, dut_axi_rdata,
                   dut_axi_rresp, dut_axi_rlast, dut_axi_rvalid, sysbus_ghbd_i};
endmodule
