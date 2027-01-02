`include "axi_macros.svh"
`ifndef NO_DIFF
`include "DifftestMacros.svh"
`endif

`ifdef UVHS_VUART_ENABLE
`define UVHS_GBUS_EXT_GBD
`elsif UVHS_VIRTIO_ENABLE
`define UVHS_GBUS_EXT_GBD
`endif

// GBus DiffTest host wrapper (dual-slot URAM C2H + AXI3-to-AXIS H2C).
//
// Instantiated by core_def when DIFFTEST_HOST_GBUS is defined; XDMA and GBus
// remain compile-time exclusive.  GeneralBus AXI3 port 0 is split cleanly by
// direction: writes go to H2C (uvhs_gbus_axi_to_axis) and reads go to C2H
// (uvhs_gbus_c2h_dma).
//
// Clock domains:
//   - FpgaTop's HostEndpoint (C2H) and DifftestMemCtrl (H2C) already cross
//     internally between the CPU/ref clock and difftest_pcie_clock, which
//     core_def drives with gbus_host_clk.
//   - HostConfigBar runs on ref_clk (ref_clk_i), so GeneralBD AXI-Lite
//     crosses gbus_host_clk <-> ref_clk via Vivado IP `gbus_axilite_cdc`.
module uvhs_gbus_host_wrapper (
    input  wire        ref_clk,
    input  wire        ref_rstn,
    // Always-running GBus host clock (gbus_clk_wiz / clk7_p) and its reset.
    input  wire        gbus_host_clk,
    input  wire        host_rstn,
    // C2H to-host stream enable from DifftestFpgaCtrl (gbus_host_clk domain; low resets capture).
    input  wire        to_host_en,

    // DiffTest C2H stream from FpgaTop HostEndpoint (gbus_host_clk domain).
    input  wire        difftest_to_host_axis_tvalid,
    input  wire [`CONFIG_DIFFTEST_HOST_AXIS_WIDTH-1:0] difftest_to_host_axis_tdata,
    input  wire [`CONFIG_DIFFTEST_HOST_AXIS_BYTES-1:0] difftest_to_host_axis_tkeep,
    input  wire        difftest_to_host_axis_tlast,
    output wire        difftest_to_host_axis_tready,

    // DiffTest H2C stream into FpgaTop DifftestMemCtrl (gbus_host_clk domain).
    input  wire        difftest_from_host_axis_tready,
    output wire        difftest_from_host_axis_tvalid,
    output wire [`CONFIG_DIFFTEST_HOST_AXIS_WIDTH-1:0] difftest_from_host_axis_tdata,
    output wire [`CONFIG_DIFFTEST_HOST_AXIS_BYTES-1:0] difftest_from_host_axis_tkeep,
    output wire        difftest_from_host_axis_tlast,

`ifdef UVHS_GBUS_EXT_GBD
    // Shared GeneralBD: discovery/vUART at 0x4xxx and optional VirtIO at 0x5xxx.
    output wire        ext_gbd_wr_en,
    output wire [15:0] ext_gbd_wr_addr,
    output wire [31:0] ext_gbd_wdata,
    output wire        ext_gbd_rd_en,
    output wire [15:0] ext_gbd_rd_addr,
    input  wire [31:0] ext_gbd_rdata,
    input  wire        ext_gbd_rdata_vld,
`endif

    // DiffTest configuration AXI-Lite into FpgaTop HostConfigBar (ref_clk domain).
    output wire [31:0] difftest_cfg_axilite_awaddr,
    output wire        difftest_cfg_axilite_awvalid,
    input  wire        difftest_cfg_axilite_awready,
    output wire [31:0] difftest_cfg_axilite_wdata,
    output wire [3:0]  difftest_cfg_axilite_wstrb,
    output wire        difftest_cfg_axilite_wvalid,
    input  wire        difftest_cfg_axilite_wready,
    input  wire [1:0]  difftest_cfg_axilite_bresp,
    input  wire        difftest_cfg_axilite_bvalid,
    output wire        difftest_cfg_axilite_bready,
    output wire [31:0] difftest_cfg_axilite_araddr,
    output wire        difftest_cfg_axilite_arvalid,
    input  wire        difftest_cfg_axilite_arready,
    input  wire [31:0] difftest_cfg_axilite_rdata,
    input  wire [1:0]  difftest_cfg_axilite_rresp,
    input  wire        difftest_cfg_axilite_rvalid,
    output wire        difftest_cfg_axilite_rready
);
  localparam [31:0] C2H_APERTURE      = 32'h0fb0_0000;
  localparam [31:0] C2H_SLOT_STRIDE   = 32'h0008_0000;
  localparam [31:0] C2H_RING_BYTES    = 32'h0010_0000;

  // Host-clock AXI-Lite emitted by the GeneralBD register bridge.
  `AXILITE_WIRES(gbus_axilite, 32, 32);
  wire [2:0] gbus_axilite_awprot;
  wire [2:0] gbus_axilite_arprot;

  wire        gbus_cfg_wr_en;
  wire [15:0] gbus_cfg_wr_addr;
  wire [31:0] gbus_cfg_wdata;
  wire        gbus_cfg_rd_en;
  wire [15:0] gbus_cfg_rd_addr;
  wire [31:0] gbus_cfg_rdata;
  wire        gbus_cfg_rdata_vld;
  wire        gbus_cfg_wr_in_window  = (gbus_cfg_wr_addr >= 16'h1000);
  wire [15:0] gbus_cfg_local_wr_addr = gbus_cfg_wr_addr - 16'h1000;
  wire [31:0] gbus_c2h_cfg_rdata;
  wire        gbus_c2h_cfg_rdata_vld;
  wire [31:0] gbus_axil_cfg_rdata;
  wire        gbus_axil_cfg_rdata_vld;

  // GeneralBus AXI3 port-0 master signals (writes -> H2C, reads -> C2H).
  wire [7:0]   gbus_axi_awid, gbus_axi_wid, gbus_axi_bid;
  wire [31:0]  gbus_axi_awaddr, gbus_axi_wstrb;
  wire [3:0]   gbus_axi_awlen;
  wire [2:0]   gbus_axi_awsize;
  wire [1:0]   gbus_axi_awburst, gbus_axi_bresp;
  wire         gbus_axi_awvalid, gbus_axi_awready;
  wire [255:0] gbus_axi_wdata;
  wire         gbus_axi_wlast, gbus_axi_wvalid, gbus_axi_wready;
  wire         gbus_axi_bvalid, gbus_axi_bready;

  wire [7:0]   gbus_axi_arid, gbus_axi_rid;
  wire [31:0]  gbus_axi_araddr;
  wire [3:0]   gbus_axi_arlen;
  wire [2:0]   gbus_axi_arsize;
  wire [1:0]   gbus_axi_arburst, gbus_axi_rresp;
  wire         gbus_axi_arvalid, gbus_axi_arready;
  wire [255:0] gbus_axi_rdata;
  wire         gbus_axi_rlast, gbus_axi_rvalid, gbus_axi_rready;

  wire [255:0] gbus_sysbus_to_generalbus;
  wire [255:0] gbus_sysbus_to_generalbd;

  // GeneralBD local address decode (window starts at 0x1000):
  //   0x0000..0x003c -> HostConfigBar (16 registers)
  //   0x1200..0x1254 -> C2H dual-slot engine
  wire gbus_c2h_cfg_wr_en = gbus_cfg_wr_en && gbus_cfg_wr_in_window &&
      ((gbus_cfg_local_wr_addr == 16'h1204) ||
       (gbus_cfg_local_wr_addr == 16'h123c));
  wire gbus_axil_cfg_wr_en = gbus_cfg_wr_en && gbus_cfg_wr_in_window &&
      (gbus_cfg_local_wr_addr[1:0] == 2'b00) &&
      (gbus_cfg_local_wr_addr <= 16'h003c);

`ifdef UVHS_GBUS_EXT_GBD
  assign ext_gbd_wr_en   = gbus_cfg_wr_en && (gbus_cfg_wr_addr[15:12] == 4'h4
`ifdef UVHS_VIRTIO_ENABLE
                                           || gbus_cfg_wr_addr[15:12] == 4'h5
`endif
                                           );
  assign ext_gbd_wr_addr = gbus_cfg_wr_addr;
  assign ext_gbd_wdata   = gbus_cfg_wdata;

  // Strict 64-entry in-order read serializer across HostConfigBar (CDC), C2H,
  // and virtual IO so concurrent host clients never reorder responses.
  localparam [1:0] RD_TGT_AXIL = 2'd0;
  localparam [1:0] RD_TGT_C2H  = 2'd1;
  localparam [1:0] RD_TGT_EXT  = 2'd2;

  reg [15:0] gbd_rdq_addr [0:63];
  reg [6:0]  gbd_rdq_wptr, gbd_rdq_rptr;
  wire       gbd_rdq_empty = (gbd_rdq_wptr == gbd_rdq_rptr);
  wire       gbd_rdq_full  = (gbd_rdq_wptr[6] != gbd_rdq_rptr[6]) &&
                             (gbd_rdq_wptr[5:0] == gbd_rdq_rptr[5:0]);
  wire [15:0] gbd_rdq_head       = gbd_rdq_addr[gbd_rdq_rptr[5:0]];
  wire        gbd_rdq_in_win     = (gbd_rdq_head >= 16'h1000);
  wire [15:0] gbd_rdq_local_head = gbd_rdq_head - 16'h1000;

  reg        gbd_rd_pending;
  reg [1:0]  gbd_rd_tgt;
  reg        gbus_axil_cfg_rd_en;
  reg        gbus_c2h_cfg_rd_en;
  reg        ext_gbd_rd_en_r;
  reg [15:0] gbd_rd_addr_r;
  reg [15:0] gbus_cfg_local_rd_addr;
  reg [31:0] gbus_cfg_rdata_r;
  reg        gbus_cfg_rdata_vld_r;

  assign gbus_cfg_rdata     = gbus_cfg_rdata_r;
  assign gbus_cfg_rdata_vld = gbus_cfg_rdata_vld_r;
  assign ext_gbd_rd_en      = ext_gbd_rd_en_r;
  assign ext_gbd_rd_addr    = gbd_rd_addr_r;

  wire gbd_sel_rsp_vld  = (gbd_rd_tgt == RD_TGT_AXIL) ? gbus_axil_cfg_rdata_vld :
                          (gbd_rd_tgt == RD_TGT_C2H)  ? gbus_c2h_cfg_rdata_vld  :
                                                        ext_gbd_rdata_vld;
  wire [31:0] gbd_sel_rsp_data = (gbd_rd_tgt == RD_TGT_AXIL) ? gbus_axil_cfg_rdata :
                                 (gbd_rd_tgt == RD_TGT_C2H)  ? gbus_c2h_cfg_rdata  :
                                                               ext_gbd_rdata;

  always @(posedge gbus_host_clk or negedge host_rstn) begin
    if (!host_rstn) begin
      gbd_rdq_wptr           <= 7'd0;
      gbd_rdq_rptr           <= 7'd0;
      gbd_rd_pending         <= 1'b0;
      gbd_rd_tgt             <= RD_TGT_AXIL;
      gbus_axil_cfg_rd_en    <= 1'b0;
      gbus_c2h_cfg_rd_en     <= 1'b0;
      ext_gbd_rd_en_r        <= 1'b0;
      gbd_rd_addr_r          <= 16'd0;
      gbus_cfg_local_rd_addr <= 16'd0;
      gbus_cfg_rdata_r       <= 32'd0;
      gbus_cfg_rdata_vld_r   <= 1'b0;
    end else begin
      gbus_axil_cfg_rd_en    <= 1'b0;
      gbus_c2h_cfg_rd_en     <= 1'b0;
      ext_gbd_rd_en_r        <= 1'b0;
      gbus_cfg_rdata_vld_r   <= 1'b0;

      if (gbus_cfg_rd_en && !gbd_rdq_full) begin
        gbd_rdq_addr[gbd_rdq_wptr[5:0]] <= gbus_cfg_rd_addr;
        gbd_rdq_wptr                    <= gbd_rdq_wptr + 7'd1;
      end

      if (gbd_rd_pending) begin
        if (gbd_sel_rsp_vld) begin
          gbus_cfg_rdata_r     <= gbd_sel_rsp_data;
          gbus_cfg_rdata_vld_r <= 1'b1;
          gbd_rd_pending       <= 1'b0;
        end
      end else if (!gbd_rdq_empty) begin
        gbd_rdq_rptr           <= gbd_rdq_rptr + 7'd1;
        gbd_rd_addr_r          <= gbd_rdq_head;
        gbus_cfg_local_rd_addr <= gbd_rdq_local_head;
        if (gbd_rdq_head[15:12] == 4'h4
`ifdef UVHS_VIRTIO_ENABLE
            || gbd_rdq_head[15:12] == 4'h5
`endif
           ) begin
          ext_gbd_rd_en_r      <= 1'b1;
          gbd_rd_tgt           <= RD_TGT_EXT;
          gbd_rd_pending       <= 1'b1;
        end else if (gbd_rdq_in_win && (gbd_rdq_local_head[1:0] == 2'b00) &&
                     (gbd_rdq_local_head >= 16'h1200) && (gbd_rdq_local_head <= 16'h1254)) begin
          gbus_c2h_cfg_rd_en   <= 1'b1;
          gbd_rd_tgt           <= RD_TGT_C2H;
          gbd_rd_pending       <= 1'b1;
        end else if (gbd_rdq_in_win && (gbd_rdq_local_head[1:0] == 2'b00) &&
                     (gbd_rdq_local_head <= 16'h003c)) begin
          gbus_axil_cfg_rd_en  <= 1'b1;
          gbd_rd_tgt           <= RD_TGT_AXIL;
          gbd_rd_pending       <= 1'b1;
        end else begin
          gbus_cfg_rdata_r     <= 32'd0;
          gbus_cfg_rdata_vld_r <= 1'b1;
        end
      end
    end
  end
`else
  wire        gbus_cfg_rd_in_window  = (gbus_cfg_rd_addr >= 16'h1000);
  wire [15:0] gbus_cfg_local_rd_addr = gbus_cfg_rd_addr - 16'h1000;
  wire gbus_c2h_cfg_rd_en = gbus_cfg_rd_en && gbus_cfg_rd_in_window &&
      (gbus_cfg_local_rd_addr[1:0] == 2'b00) &&
      (gbus_cfg_local_rd_addr >= 16'h1200) &&
      (gbus_cfg_local_rd_addr <= 16'h1254);
  wire gbus_axil_cfg_rd_en = gbus_cfg_rd_en && gbus_cfg_rd_in_window &&
      (gbus_cfg_local_rd_addr[1:0] == 2'b00) &&
      (gbus_cfg_local_rd_addr <= 16'h003c);
`endif

  uvhs_gbus_c2h_dma #(
      .AXIS_DATA_WIDTH   (`CONFIG_DIFFTEST_HOST_AXIS_WIDTH),
      .APERTURE          (C2H_APERTURE),
      .SLOT_STRIDE_BYTES (C2H_SLOT_STRIDE)
  ) U_GBUS_C2H_DMA (
      .clk           (gbus_host_clk),
      .rstn          (host_rstn),
      .stream_rstn   (to_host_en),
      `AXIS_CONNECT(s, difftest_to_host_axis),
      .cfg_wr_en     (gbus_c2h_cfg_wr_en),
      .cfg_wr_addr   (gbus_cfg_local_wr_addr),
      .cfg_wdata     (gbus_cfg_wdata),
      .cfg_rd_en     (gbus_c2h_cfg_rd_en),
      .cfg_rd_addr   (gbus_cfg_local_rd_addr),
      .cfg_rdata     (gbus_c2h_cfg_rdata),
      .cfg_rdata_vld (gbus_c2h_cfg_rdata_vld),
      .s_arid        (gbus_axi_arid),
      .s_araddr      (gbus_axi_araddr),
      .s_arlen       (gbus_axi_arlen),
      .s_arsize      (gbus_axi_arsize),
      .s_arburst     (gbus_axi_arburst),
      .s_arvalid     (gbus_axi_arvalid),
      .s_arready     (gbus_axi_arready),
      .s_rid         (gbus_axi_rid),
      .s_rdata       (gbus_axi_rdata),
      .s_rresp       (gbus_axi_rresp),
      .s_rlast       (gbus_axi_rlast),
      .s_rvalid      (gbus_axi_rvalid),
      .s_rready      (gbus_axi_rready)
  );

  uvhs_gbus_axi_to_axis #(
      .ID_WIDTH       (8),
      .DATA_WIDTH     (`CONFIG_DIFFTEST_HOST_AXIS_WIDTH),
      .C2H_APERTURE   (C2H_APERTURE),
      .C2H_RING_BYTES (C2H_RING_BYTES)
  ) U_GBUS_H2C_AXIS (
      .clk       (gbus_host_clk),
      .rstn      (host_rstn),
      .s_awid    (gbus_axi_awid),
      .s_awaddr  (gbus_axi_awaddr),
      .s_awlen   (gbus_axi_awlen),
      .s_awsize  (gbus_axi_awsize),
      .s_awburst (gbus_axi_awburst),
      .s_awvalid (gbus_axi_awvalid),
      .s_awready (gbus_axi_awready),
      .s_wid     (gbus_axi_wid),
      .s_wdata   (gbus_axi_wdata),
      .s_wstrb   (gbus_axi_wstrb),
      .s_wlast   (gbus_axi_wlast),
      .s_wvalid  (gbus_axi_wvalid),
      .s_wready  (gbus_axi_wready),
      .s_bid     (gbus_axi_bid),
      .s_bresp   (gbus_axi_bresp),
      .s_bvalid  (gbus_axi_bvalid),
      .s_bready  (gbus_axi_bready),
      `AXIS_CONNECT(m, difftest_from_host_axis)
  );

  uvhs_generalbd_axilite_bridge U_GBUS_CONFIG_BRIDGE (
      .clk           (gbus_host_clk),
      .rstn          (host_rstn),
      .gbd_wr_en     (gbus_axil_cfg_wr_en),
      .gbd_wr_addr   (gbus_cfg_local_wr_addr),
      .gbd_wdata     (gbus_cfg_wdata),
      .gbd_rd_en     (gbus_axil_cfg_rd_en),
      .gbd_rd_addr   (gbus_cfg_local_rd_addr),
      .gbd_rdata     (gbus_axil_cfg_rdata),
      .gbd_rdata_vld (gbus_axil_cfg_rdata_vld),
      `AXILITE_CONNECT(axil, gbus_axilite)
  );
  assign gbus_axilite_awprot = 3'b0;
  assign gbus_axilite_arprot = 3'b0;
`ifndef UVHS_GBUS_EXT_GBD
  assign gbus_cfg_rdata     = gbus_axil_cfg_rdata_vld ? gbus_axil_cfg_rdata : gbus_c2h_cfg_rdata;
  assign gbus_cfg_rdata_vld = gbus_axil_cfg_rdata_vld | gbus_c2h_cfg_rdata_vld;
`endif

  generalBD U_GBUS_GENERALBD (
      .i_clk        (gbus_host_clk),
      .i_rstn       (host_rstn),
      .i_clk_en     (1'b1),
      .o_wr_en      (gbus_cfg_wr_en),
      .o_wr_addr    (gbus_cfg_wr_addr),
      .o_wdata      (gbus_cfg_wdata),
      .o_rd_en      (gbus_cfg_rd_en),
      .o_rd_addr    (gbus_cfg_rd_addr),
      .i_rdata      (gbus_cfg_rdata),
      .i_rdata_vld  (gbus_cfg_rdata_vld),
      .gbd_sysbus_i (gbus_sysbus_to_generalbd),
      .gbd_sysbus_o (gbus_sysbus_to_generalbus)
  );

  uvw_general_bus U_GBUS_GENERAL_BUS (
      .dut_axi_aclk    (gbus_host_clk),
      .dut_axi_aclk_en (1'b1),
      .dut_axi_aresetn (host_rstn),
      .dut_axi_awid    (gbus_axi_awid),
      .dut_axi_awaddr  (gbus_axi_awaddr),
      .dut_axi_awlen   (gbus_axi_awlen),
      .dut_axi_awsize  (gbus_axi_awsize),
      .dut_axi_awburst (gbus_axi_awburst),
      .dut_axi_awlock  (),
      .dut_axi_awcache (),
      .dut_axi_awprot  (),
      .dut_axi_awqos   (),
      .dut_axi_awvalid (gbus_axi_awvalid),
      .dut_axi_awready (gbus_axi_awready),
      .dut_axi_wid     (gbus_axi_wid),
      .dut_axi_wdata   (gbus_axi_wdata),
      .dut_axi_wstrb   (gbus_axi_wstrb),
      .dut_axi_wlast   (gbus_axi_wlast),
      .dut_axi_wvalid  (gbus_axi_wvalid),
      .dut_axi_wready  (gbus_axi_wready),
      .dut_axi_bid     (gbus_axi_bid),
      .dut_axi_bresp   (gbus_axi_bresp),
      .dut_axi_bvalid  (gbus_axi_bvalid),
      .dut_axi_bready  (gbus_axi_bready),
      .dut_axi_arid    (gbus_axi_arid),
      .dut_axi_araddr  (gbus_axi_araddr),
      .dut_axi_arlen   (gbus_axi_arlen),
      .dut_axi_arsize  (gbus_axi_arsize),
      .dut_axi_arburst (gbus_axi_arburst),
      .dut_axi_arlock  (),
      .dut_axi_arcache (),
      .dut_axi_arprot  (),
      .dut_axi_arqos   (),
      .dut_axi_arvalid (gbus_axi_arvalid),
      .dut_axi_arready (gbus_axi_arready),
      .dut_axi_rid     (gbus_axi_rid),
      .dut_axi_rdata   (gbus_axi_rdata),
      .dut_axi_rresp   (gbus_axi_rresp),
      .dut_axi_rlast   (gbus_axi_rlast),
      .dut_axi_rvalid  (gbus_axi_rvalid),
      .dut_axi_rready  (gbus_axi_rready),
      .sysbus_ghbd_o   (gbus_sysbus_to_generalbd),
      .sysbus_ghbd_i   (gbus_sysbus_to_generalbus)
  );

  // GeneralBD AXI-Lite runs on gbus_host_clk (host_rstn); HostConfigBar runs on
  // ref_clk (ref_rstn).  Keep instance name `difftest_cfg_axilite_cdc` for
  // UVHS partition.tcl / vivado_pre_opt.tcl matching.
  gbus_axilite_cdc difftest_cfg_axilite_cdc (
      .s_axi_aclk    (gbus_host_clk),
      .s_axi_aresetn (host_rstn),
      `AXILITE_CONNECT(s_axi, gbus_axilite),
      .s_axi_awprot  (gbus_axilite_awprot),
      .s_axi_arprot  (gbus_axilite_arprot),

      .m_axi_aclk    (ref_clk),
      .m_axi_aresetn (ref_rstn),
      `AXILITE_CONNECT(m_axi, difftest_cfg_axilite),
      .m_axi_awprot  (),
      .m_axi_arprot  ()
  );
endmodule

`ifdef UVHS_GBUS_EXT_GBD
`undef UVHS_GBUS_EXT_GBD
`endif
