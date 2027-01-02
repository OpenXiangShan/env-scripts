`timescale 1ns/1ps

// Minimal 64-bit AXI4 1-to-2 peripheral MMIO demultiplexer placed upstream of
// CFG_AXI_bridge_i on cpu2cfg (inter_soc_clk domain).
//
// Address decoding:
//   addr[30:16] == 15'h310b -> M1 (vUART0, 0x310b_0000..0x310b_FFFF)
//   All other addresses     -> M0 (CFG_AXI_bridge_i default path)
//
// Presents AWVALID and WVALID simultaneously to the decoded slave as soon as
// s_awvalid is asserted (preventing deadlock with AXI4 slaves that wait for
// WVALID before asserting AWREADY), tracking AW and W-last independently.
module uvhs_peri_demux #(
    parameter integer ADDR_WIDTH = 31,
    parameter integer DATA_WIDTH = 64,
    parameter integer ID_WIDTH   = 2
) (
    input  wire                    clk,
    input  wire                    rstn,

    // Slave port (from CPU peri / cpu2cfg)
    input  wire [ID_WIDTH-1:0]     s_awid,
    input  wire [ADDR_WIDTH-1:0]   s_awaddr,
    input  wire [7:0]              s_awlen,
    input  wire [2:0]              s_awsize,
    input  wire [1:0]              s_awburst,
    input  wire                    s_awlock,
    input  wire [3:0]              s_awcache,
    input  wire [2:0]              s_awprot,
    input  wire [3:0]              s_awqos,
    input  wire                    s_awvalid,
    output wire                    s_awready,
    input  wire [DATA_WIDTH-1:0]   s_wdata,
    input  wire [DATA_WIDTH/8-1:0] s_wstrb,
    input  wire                    s_wlast,
    input  wire                    s_wvalid,
    output wire                    s_wready,
    output wire [ID_WIDTH-1:0]     s_bid,
    output wire [1:0]              s_bresp,
    output wire                    s_bvalid,
    input  wire                    s_bready,
    input  wire [ID_WIDTH-1:0]     s_arid,
    input  wire [ADDR_WIDTH-1:0]   s_araddr,
    input  wire [7:0]              s_arlen,
    input  wire [2:0]              s_arsize,
    input  wire [1:0]              s_arburst,
    input  wire                    s_arlock,
    input  wire [3:0]              s_arcache,
    input  wire [2:0]              s_arprot,
    input  wire [3:0]              s_arqos,
    input  wire                    s_arvalid,
    output wire                    s_arready,
    output wire [ID_WIDTH-1:0]     s_rid,
    output wire [DATA_WIDTH-1:0]   s_rdata,
    output wire [1:0]              s_rresp,
    output wire                    s_rlast,
    output wire                    s_rvalid,
    input  wire                    s_rready,

    // M0: Default CFG_AXI_bridge_i
    output wire [ID_WIDTH-1:0]     m0_awid,
    output wire [ADDR_WIDTH-1:0]   m0_awaddr,
    output wire [7:0]              m0_awlen,
    output wire [2:0]              m0_awsize,
    output wire [1:0]              m0_awburst,
    output wire                    m0_awlock,
    output wire [3:0]              m0_awcache,
    output wire [2:0]              m0_awprot,
    output wire [3:0]              m0_awqos,
    output wire                    m0_awvalid,
    input  wire                    m0_awready,
    output wire [DATA_WIDTH-1:0]   m0_wdata,
    output wire [DATA_WIDTH/8-1:0] m0_wstrb,
    output wire                    m0_wlast,
    output wire                    m0_wvalid,
    input  wire                    m0_wready,
    input  wire [ID_WIDTH-1:0]     m0_bid,
    input  wire [1:0]              m0_bresp,
    input  wire                    m0_bvalid,
    output wire                    m0_bready,
    output wire [ID_WIDTH-1:0]     m0_arid,
    output wire [ADDR_WIDTH-1:0]   m0_araddr,
    output wire [7:0]              m0_arlen,
    output wire [2:0]              m0_arsize,
    output wire [1:0]              m0_arburst,
    output wire                    m0_arlock,
    output wire [3:0]              m0_arcache,
    output wire [2:0]              m0_arprot,
    output wire [3:0]              m0_arqos,
    output wire                    m0_arvalid,
    input  wire                    m0_arready,
    input  wire [ID_WIDTH-1:0]     m0_rid,
    input  wire [DATA_WIDTH-1:0]   m0_rdata,
    input  wire [1:0]              m0_rresp,
    input  wire                    m0_rlast,
    input  wire                    m0_rvalid,
    output wire                    m0_rready,

    // M1: vUART0 (0x310b_xxxx)
    output wire [ID_WIDTH-1:0]     m1_awid,
    output wire [15:0]             m1_awaddr,
    output wire [7:0]              m1_awlen,
    output wire [2:0]              m1_awsize,
    output wire [1:0]              m1_awburst,
    output wire                    m1_awvalid,
    input  wire                    m1_awready,
    output wire [DATA_WIDTH-1:0]   m1_wdata,
    output wire [DATA_WIDTH/8-1:0] m1_wstrb,
    output wire                    m1_wlast,
    output wire                    m1_wvalid,
    input  wire                    m1_wready,
    input  wire [ID_WIDTH-1:0]     m1_bid,
    input  wire [1:0]              m1_bresp,
    input  wire                    m1_bvalid,
    output wire                    m1_bready,
    output wire [ID_WIDTH-1:0]     m1_arid,
    output wire [15:0]             m1_araddr,
    output wire [7:0]              m1_arlen,
    output wire [2:0]              m1_arsize,
    output wire [1:0]              m1_arburst,
    output wire                    m1_arvalid,
    input  wire                    m1_arready,
    input  wire [ID_WIDTH-1:0]     m1_rid,
    input  wire [DATA_WIDTH-1:0]   m1_rdata,
    input  wire [1:0]              m1_rresp,
    input  wire                    m1_rlast,
    input  wire                    m1_rvalid,
    output wire                    m1_rready
);
  localparam [1:0] WR_IDLE   = 2'd0;
  localparam [1:0] WR_ACTIVE = 2'd1;
  localparam [1:0] WR_RESP   = 2'd2;

  localparam [0:0] RD_IDLE   = 1'b0;
  localparam [0:0] RD_DATA   = 1'b1;

  wire aw_is_vuart = (s_awaddr[30:16] == 15'h310b);
  wire ar_is_vuart = (s_araddr[30:16] == 15'h310b);

  // Write channel FSM
  reg [1:0] wr_state;
  reg       wr_sel;     // 0=M0 (CFG), 1=M1 (vUART0)
  reg       wr_aw_done;
  reg       wr_w_done;

  wire wr_tgt   = (wr_state == WR_IDLE) ? aw_is_vuart : wr_sel;
  wire wr_aw_en = (wr_state == WR_IDLE) || ((wr_state == WR_ACTIVE) && !wr_aw_done);
  wire wr_w_en  = ((wr_state == WR_IDLE) && s_awvalid) ||
                  ((wr_state == WR_ACTIVE) && !wr_w_done);

  assign s_awready = wr_aw_en && (wr_tgt ? m1_awready : m0_awready);
  assign s_wready  = wr_w_en  && (wr_tgt ? m1_wready  : m0_wready);
  assign s_bid     = wr_sel ? m1_bid    : m0_bid;
  assign s_bresp   = wr_sel ? m1_bresp  : m0_bresp;
  assign s_bvalid  = (wr_state == WR_RESP) && (wr_sel ? m1_bvalid : m0_bvalid);

  wire wr_aw_fire    = s_awvalid && s_awready;
  wire wr_w_fire     = s_wvalid  && s_wready;
  wire wr_wlast_fire = wr_w_fire && s_wlast;

  always @(posedge clk or negedge rstn) begin
    if (!rstn) begin
      wr_state   <= WR_IDLE;
      wr_sel     <= 1'b0;
      wr_aw_done <= 1'b0;
      wr_w_done  <= 1'b0;
    end else begin
      case (wr_state)
        WR_IDLE: begin
          if (wr_aw_fire || wr_w_fire) begin
            wr_sel <= aw_is_vuart;
            if (wr_aw_fire && wr_wlast_fire) begin
              wr_aw_done <= 1'b1;
              wr_w_done  <= 1'b1;
              wr_state   <= WR_RESP;
            end else begin
              wr_aw_done <= wr_aw_fire;
              wr_w_done  <= wr_wlast_fire;
              wr_state   <= WR_ACTIVE;
            end
          end
        end
        WR_ACTIVE: begin
          if ((wr_aw_done || wr_aw_fire) && (wr_w_done || wr_wlast_fire)) begin
            wr_aw_done <= 1'b1;
            wr_w_done  <= 1'b1;
            wr_state   <= WR_RESP;
          end else begin
            if (wr_aw_fire)    wr_aw_done <= 1'b1;
            if (wr_wlast_fire) wr_w_done  <= 1'b1;
          end
        end
        WR_RESP: begin
          if (s_bvalid && s_bready) begin
            wr_state   <= WR_IDLE;
            wr_aw_done <= 1'b0;
            wr_w_done  <= 1'b0;
          end
        end
        default: begin
          wr_state   <= WR_IDLE;
          wr_aw_done <= 1'b0;
          wr_w_done  <= 1'b0;
        end
      endcase
    end
  end

  assign m0_awid    = s_awid;
  assign m0_awaddr  = s_awaddr;
  assign m0_awlen   = s_awlen;
  assign m0_awsize  = s_awsize;
  assign m0_awburst = s_awburst;
  assign m0_awlock  = s_awlock;
  assign m0_awcache = s_awcache;
  assign m0_awprot  = s_awprot;
  assign m0_awqos   = s_awqos;
  assign m0_awvalid = wr_aw_en && !wr_tgt && s_awvalid;
  assign m0_wdata   = s_wdata;
  assign m0_wstrb   = s_wstrb;
  assign m0_wlast   = s_wlast;
  assign m0_wvalid  = wr_w_en && !wr_tgt && s_wvalid;
  assign m0_bready  = (wr_state == WR_RESP) && !wr_sel && s_bready;

  assign m1_awid    = s_awid;
  assign m1_awaddr  = s_awaddr[15:0];
  assign m1_awlen   = s_awlen;
  assign m1_awsize  = s_awsize;
  assign m1_awburst = s_awburst;
  assign m1_awvalid = wr_aw_en && wr_tgt && s_awvalid;
  assign m1_wdata   = s_wdata;
  assign m1_wstrb   = s_wstrb;
  assign m1_wlast   = s_wlast;
  assign m1_wvalid  = wr_w_en && wr_tgt && s_wvalid;
  assign m1_bready  = (wr_state == WR_RESP) && wr_sel && s_bready;

  // Read channel FSM
  reg rd_state;
  reg rd_sel; // 0=M0 (CFG), 1=M1 (vUART0)

  assign s_arready = (rd_state == RD_IDLE) && (ar_is_vuart ? m1_arready : m0_arready);
  assign s_rid     = rd_sel ? m1_rid   : m0_rid;
  assign s_rdata   = rd_sel ? m1_rdata : m0_rdata;
  assign s_rresp   = rd_sel ? m1_rresp : m0_rresp;
  assign s_rlast   = rd_sel ? m1_rlast : m0_rlast;
  assign s_rvalid  = (rd_state == RD_DATA) && (rd_sel ? m1_rvalid : m0_rvalid);

  always @(posedge clk or negedge rstn) begin
    if (!rstn) begin
      rd_state <= RD_IDLE;
      rd_sel   <= 1'b0;
    end else if (rd_state == RD_IDLE) begin
      if (s_arvalid && s_arready) begin
        rd_sel   <= ar_is_vuart;
        rd_state <= RD_DATA;
      end
    end else if (s_rvalid && s_rready && s_rlast) begin
      rd_state <= RD_IDLE;
    end
  end

  assign m0_arid    = s_arid;
  assign m0_araddr  = s_araddr;
  assign m0_arlen   = s_arlen;
  assign m0_arsize  = s_arsize;
  assign m0_arburst = s_arburst;
  assign m0_arlock  = s_arlock;
  assign m0_arcache = s_arcache;
  assign m0_arprot  = s_arprot;
  assign m0_arqos   = s_arqos;
  assign m0_arvalid = (rd_state == RD_IDLE) && !ar_is_vuart && s_arvalid;
  assign m0_rready  = (rd_state == RD_DATA) && !rd_sel && s_rready;

  assign m1_arid    = s_arid;
  assign m1_araddr  = s_araddr[15:0];
  assign m1_arlen   = s_arlen;
  assign m1_arsize  = s_arsize;
  assign m1_arburst = s_arburst;
  assign m1_arvalid = (rd_state == RD_IDLE) && ar_is_vuart && s_arvalid;
  assign m1_rready  = (rd_state == RD_DATA) && rd_sel && s_rready;
endmodule
