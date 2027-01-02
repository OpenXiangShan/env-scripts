`timescale 1ns/1ps

// Simulation only: one outstanding transfer per AXI-Lite channel. The
// serializer bench uses different clock rates; a wire bypass can lose beats.
module sim_axil_channel #(parameter int WIDTH = 1) (
    input  wire in_clk, in_rstn, in_valid,
    output wire in_ready,
    input  wire [WIDTH-1:0] in_data,
    input  wire out_clk, out_rstn,
    output wire out_valid,
    input  wire out_ready,
    output reg  [WIDTH-1:0] out_data
);
  reg req, ack;
  assign in_ready = req == ack;
  assign out_valid = req != ack;
  always @(posedge in_clk or negedge in_rstn) begin
    if (!in_rstn) req <= 0;
    else if (in_valid && in_ready) begin
      out_data <= in_data;
      req <= ~req;
    end
  end
  always @(posedge out_clk or negedge out_rstn) begin
    if (!out_rstn) ack <= 0;
    else if (out_valid && out_ready) ack <= req;
  end
endmodule

module gbus_axilite_cdc (
    input  wire        s_axi_aclk, s_axi_aresetn,
    input  wire [31:0] s_axi_awaddr, s_axi_wdata, s_axi_araddr,
    input  wire [2:0]  s_axi_awprot, s_axi_arprot,
    input  wire [3:0]  s_axi_wstrb,
    input  wire        s_axi_awvalid, s_axi_wvalid, s_axi_bready, s_axi_arvalid, s_axi_rready,
    output wire        s_axi_awready, s_axi_wready, s_axi_bvalid, s_axi_arready, s_axi_rvalid,
    output wire [1:0]  s_axi_bresp, s_axi_rresp,
    output wire [31:0] s_axi_rdata,

    input  wire        m_axi_aclk, m_axi_aresetn,
    output wire [31:0] m_axi_awaddr, m_axi_wdata, m_axi_araddr,
    output wire [2:0]  m_axi_awprot, m_axi_arprot,
    output wire [3:0]  m_axi_wstrb,
    output wire        m_axi_awvalid, m_axi_wvalid, m_axi_bready, m_axi_arvalid, m_axi_rready,
    input  wire        m_axi_awready, m_axi_wready, m_axi_bvalid, m_axi_arready, m_axi_rvalid,
    input  wire [1:0]  m_axi_bresp, m_axi_rresp,
    input  wire [31:0] m_axi_rdata
);
  sim_axil_channel #(35) aw (
      s_axi_aclk, s_axi_aresetn, s_axi_awvalid, s_axi_awready, {s_axi_awprot, s_axi_awaddr},
      m_axi_aclk, m_axi_aresetn, m_axi_awvalid, m_axi_awready, {m_axi_awprot, m_axi_awaddr});
  sim_axil_channel #(36) w (
      s_axi_aclk, s_axi_aresetn, s_axi_wvalid, s_axi_wready, {s_axi_wstrb, s_axi_wdata},
      m_axi_aclk, m_axi_aresetn, m_axi_wvalid, m_axi_wready, {m_axi_wstrb, m_axi_wdata});
  sim_axil_channel #(2) b (
      m_axi_aclk, m_axi_aresetn, m_axi_bvalid, m_axi_bready, m_axi_bresp,
      s_axi_aclk, s_axi_aresetn, s_axi_bvalid, s_axi_bready, s_axi_bresp);
  sim_axil_channel #(35) ar (
      s_axi_aclk, s_axi_aresetn, s_axi_arvalid, s_axi_arready, {s_axi_arprot, s_axi_araddr},
      m_axi_aclk, m_axi_aresetn, m_axi_arvalid, m_axi_arready, {m_axi_arprot, m_axi_araddr});
  sim_axil_channel #(34) r (
      m_axi_aclk, m_axi_aresetn, m_axi_rvalid, m_axi_rready, {m_axi_rresp, m_axi_rdata},
      s_axi_aclk, s_axi_aresetn, s_axi_rvalid, s_axi_rready, {s_axi_rresp, s_axi_rdata});
endmodule
