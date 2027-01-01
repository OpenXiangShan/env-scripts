/***************************************************************************************
 * Copyright (c) 2026-2027 Beijing Institute of Open Source Chip (BOSC)
 * Copyright (c) 2020-2027 Institute of Computing Technology, Chinese Academy of Sciences
 *
 * DiffTest is licensed under Mulan PSL v2.
 * You can use this software according to the terms and conditions of the Mulan PSL v2.
 * You may obtain a copy of Mulan PSL v2 at:
 *          http://license.coscl.org.cn/MulanPSL2
 *
 * THIS SOFTWARE IS PROVIDED ON AN "AS IS" BASIS, WITHOUT WARRANTIES OF ANY KIND,
 * EITHER EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO NON-INFRINGEMENT,
 * MERCHANTABILITY OR FIT FOR A PARTICULAR PURPOSE.
 *
 * See the Mulan PSL v2 for more details.
 ***************************************************************************************/

`ifndef AXI_MACROS_SVH
`define AXI_MACROS_SVH

// Pure preprocessor macros for repetitive AXI4 / AXI3 / AXI4-Lite / AXI-Stream
// wire declarations and port-map boilerplate.  Expands to plain wires/ports so
// synthesis (Vivado, UVHS uvsyn) and lint (Verilator) see identical RTL.

`define AXI4_WIRES(S, AW, DW, IW) \
  wire [(IW)-1:0]   S``_awid, S``_bid, S``_arid, S``_rid; \
  wire [(AW)-1:0]   S``_awaddr, S``_araddr; \
  wire [7:0]        S``_awlen, S``_arlen; \
  wire [2:0]        S``_awsize, S``_arsize, S``_awprot, S``_arprot; \
  wire [1:0]        S``_awburst, S``_arburst, S``_bresp, S``_rresp; \
  wire              S``_awlock, S``_arlock; \
  wire [3:0]        S``_awcache, S``_arcache, S``_awqos, S``_arqos; \
  wire              S``_awvalid, S``_awready; \
  wire [(DW)-1:0]   S``_wdata, S``_rdata; \
  wire [(DW)/8-1:0] S``_wstrb; \
  wire              S``_wlast, S``_wvalid, S``_wready; \
  wire              S``_bvalid, S``_bready; \
  wire              S``_arvalid, S``_arready; \
  wire              S``_rlast, S``_rvalid, S``_rready

`define AXI4_WIRES_TIEOFF_MASTER(S, AW, DW, IW) \
  `AXI4_WIRES(S, AW, DW, IW); \
  assign S``_awvalid = 1'b0; \
  assign S``_awid    = {(IW){1'b0}}; \
  assign S``_awaddr  = {(AW){1'b0}}; \
  assign S``_awlen   = 8'b0; \
  assign S``_awsize  = 3'b0; \
  assign S``_awburst = 2'b0; \
  assign S``_awlock  = 1'b0; \
  assign S``_awcache = 4'b0; \
  assign S``_awprot  = 3'b0; \
  assign S``_awqos   = 4'b0; \
  assign S``_wvalid  = 1'b0; \
  assign S``_wdata   = {(DW){1'b0}}; \
  assign S``_wstrb   = {((DW)/8){1'b0}}; \
  assign S``_wlast   = 1'b0; \
  assign S``_bready  = 1'b0; \
  assign S``_arvalid = 1'b0; \
  assign S``_arid    = {(IW){1'b0}}; \
  assign S``_araddr  = {(AW){1'b0}}; \
  assign S``_arlen   = 8'b0; \
  assign S``_arsize  = 3'b0; \
  assign S``_arburst = 2'b0; \
  assign S``_arlock  = 1'b0; \
  assign S``_arcache = 4'b0; \
  assign S``_arprot  = 3'b0; \
  assign S``_arqos   = 4'b0; \
  assign S``_rready  = 1'b0

`define AXI4_CONNECT_CUSTOM(P, S, AWID, AWADDR, BID, ARID, ARADDR, RID) \
  .P``_awid    (AWID), \
  .P``_awaddr  (AWADDR), \
  .P``_awlen   (S``_awlen), \
  .P``_awsize  (S``_awsize), \
  .P``_awburst (S``_awburst), \
  .P``_awlock  (S``_awlock), \
  .P``_awcache (S``_awcache), \
  .P``_awprot  (S``_awprot), \
  .P``_awqos   (S``_awqos), \
  .P``_awvalid (S``_awvalid), \
  .P``_awready (S``_awready), \
  .P``_wdata   (S``_wdata), \
  .P``_wstrb   (S``_wstrb), \
  .P``_wlast   (S``_wlast), \
  .P``_wvalid  (S``_wvalid), \
  .P``_wready  (S``_wready), \
  .P``_bid     (BID), \
  .P``_bresp   (S``_bresp), \
  .P``_bvalid  (S``_bvalid), \
  .P``_bready  (S``_bready), \
  .P``_arid    (ARID), \
  .P``_araddr  (ARADDR), \
  .P``_arlen   (S``_arlen), \
  .P``_arsize  (S``_arsize), \
  .P``_arburst (S``_arburst), \
  .P``_arlock  (S``_arlock), \
  .P``_arcache (S``_arcache), \
  .P``_arprot  (S``_arprot), \
  .P``_arqos   (S``_arqos), \
  .P``_arvalid (S``_arvalid), \
  .P``_arready (S``_arready), \
  .P``_rid     (RID), \
  .P``_rdata   (S``_rdata), \
  .P``_rresp   (S``_rresp), \
  .P``_rlast   (S``_rlast), \
  .P``_rvalid  (S``_rvalid), \
  .P``_rready  (S``_rready)

`define AXI4_CONNECT(P, S) \
  `AXI4_CONNECT_CUSTOM(P, S, S``_awid, S``_awaddr, S``_bid, S``_arid, S``_araddr, S``_rid)

`define AXI3_WIRES(S, AW, DW, IW) \
  wire [(IW)-1:0]   S``_awid, S``_wid, S``_bid, S``_arid, S``_rid; \
  wire [(AW)-1:0]   S``_awaddr, S``_araddr; \
  wire [3:0]        S``_awlen, S``_arlen; \
  wire [2:0]        S``_awsize, S``_arsize, S``_awprot, S``_arprot; \
  wire [1:0]        S``_awburst, S``_arburst, S``_awlock, S``_arlock, S``_bresp, S``_rresp; \
  wire [3:0]        S``_awcache, S``_arcache, S``_awqos, S``_arqos; \
  wire              S``_awvalid, S``_awready; \
  wire [(DW)-1:0]   S``_wdata, S``_rdata; \
  wire [(DW)/8-1:0] S``_wstrb; \
  wire              S``_wlast, S``_wvalid, S``_wready; \
  wire              S``_bvalid, S``_bready; \
  wire              S``_arvalid, S``_arready; \
  wire              S``_rlast, S``_rvalid, S``_rready

`define AXI3_CONNECT(P, S) \
  `AXI4_CONNECT(P, S), \
  .P``_wid     (S``_wid)

`define AXI4_NOID_WIRES(S, AW, DW) \
  wire [(AW)-1:0]   S``_awaddr, S``_araddr; \
  wire [7:0]        S``_awlen, S``_arlen; \
  wire              S``_awvalid, S``_awready; \
  wire [(DW)-1:0]   S``_wdata, S``_rdata; \
  wire [(DW)/8-1:0] S``_wstrb; \
  wire              S``_wlast, S``_wvalid, S``_wready; \
  wire [1:0]        S``_bresp, S``_rresp; \
  wire              S``_bvalid, S``_bready; \
  wire              S``_arvalid, S``_arready; \
  wire              S``_rlast, S``_rvalid, S``_rready

`define AXI4_NOID_CONNECT(P, S) \
  .P``_awaddr  (S``_awaddr), \
  .P``_awlen   (S``_awlen), \
  .P``_awvalid (S``_awvalid), \
  .P``_awready (S``_awready), \
  .P``_wdata   (S``_wdata), \
  .P``_wstrb   (S``_wstrb), \
  .P``_wlast   (S``_wlast), \
  .P``_wvalid  (S``_wvalid), \
  .P``_wready  (S``_wready), \
  .P``_bresp   (S``_bresp), \
  .P``_bvalid  (S``_bvalid), \
  .P``_bready  (S``_bready), \
  .P``_araddr  (S``_araddr), \
  .P``_arlen   (S``_arlen), \
  .P``_arvalid (S``_arvalid), \
  .P``_arready (S``_arready), \
  .P``_rdata   (S``_rdata), \
  .P``_rresp   (S``_rresp), \
  .P``_rlast   (S``_rlast), \
  .P``_rvalid  (S``_rvalid), \
  .P``_rready  (S``_rready)

`define AXILITE_WIRES(S, AW, DW) \
  wire [(AW)-1:0]   S``_awaddr, S``_araddr; \
  wire              S``_awvalid, S``_awready; \
  wire [(DW)-1:0]   S``_wdata, S``_rdata; \
  wire [(DW)/8-1:0] S``_wstrb; \
  wire              S``_wvalid, S``_wready; \
  wire [1:0]        S``_bresp, S``_rresp; \
  wire              S``_bvalid, S``_bready; \
  wire              S``_arvalid, S``_arready; \
  wire              S``_rvalid, S``_rready

`define AXILITE_CONNECT(P, S) \
  .P``_awaddr  (S``_awaddr), \
  .P``_awvalid (S``_awvalid), \
  .P``_awready (S``_awready), \
  .P``_wdata   (S``_wdata), \
  .P``_wstrb   (S``_wstrb), \
  .P``_wvalid  (S``_wvalid), \
  .P``_wready  (S``_wready), \
  .P``_bresp   (S``_bresp), \
  .P``_bvalid  (S``_bvalid), \
  .P``_bready  (S``_bready), \
  .P``_araddr  (S``_araddr), \
  .P``_arvalid (S``_arvalid), \
  .P``_arready (S``_arready), \
  .P``_rdata   (S``_rdata), \
  .P``_rresp   (S``_rresp), \
  .P``_rvalid  (S``_rvalid), \
  .P``_rready  (S``_rready)

`define AXIS_WIRES(S, DW) \
  wire              S``_tvalid, S``_tready, S``_tlast; \
  wire [(DW)-1:0]   S``_tdata; \
  wire [(DW)/8-1:0] S``_tkeep

`define AXIS_CONNECT(P, S) \
  .P``_tvalid  (S``_tvalid), \
  .P``_tready  (S``_tready), \
  .P``_tdata   (S``_tdata), \
  .P``_tkeep   (S``_tkeep), \
  .P``_tlast   (S``_tlast)

`endif
