`timescale 1ns/1ps

// Stub uvw_general_bus exposing sysbus_ghbd_{o,i} directly to tb_gbus_serializer.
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
    output wire [255:0] dut_axi_wdata,
    output wire [31:0]  dut_axi_wstrb,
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
    input  wire [255:0] dut_axi_rdata,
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
  assign dut_axi_wdata   = 256'd0;
  assign dut_axi_wstrb   = 32'd0;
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

  // Testbench drives/observes generalBD sysbus via hierarchical wires below.
  reg [255:0] tb_sysbus_drv;
  assign sysbus_ghbd_o = tb_sysbus_drv;
  wire [255:0] _unused_obs = sysbus_ghbd_i;
endmodule

// Wrapper-level Verilator testbench exercising uvhs_gbus_host_wrapper's 3-target
// read serializer across HostConfigBar CDC (0x1000..0x103c), C2H DMA (0x2200..0x2254),
// and the IO hub (vUART at 0x4000, mock VirtIO CSR at 0x5000).
module tb_gbus_serializer (
    input  wire        sys_clk,
    input  wire        sys_rstn,
    input  wire        gbus_clk,
    input  wire        gbus_rstn,
    input  wire        cpu_clk,
    input  wire        cpu_rstn,

    // GeneralBD host bus stimulus
    input  wire        gbd_wen,
    input  wire        gbd_ren,
    input  wire [15:0] gbd_addr,
    input  wire [31:0] gbd_wdata,
    output wire        gbd_rd_vld,
    output wire [31:0] gbd_rdata,

    // Configurable delay (cycles) for HostConfigBar AXI-Lite read responses
    input  wire [7:0]  bar_read_delay,

    // Simple CPU AXI4 write port into vUART0 THR to pre-load TX bytes
    input  wire [15:0] cpu_awaddr,
    input  wire        cpu_awvalid,
    output wire        cpu_awready,
    input  wire [63:0] cpu_wdata,
    input  wire [7:0]  cpu_wstrb,
    input  wire        cpu_wvalid,
    output wire        cpu_wready,
    output wire        cpu_bvalid,
    input  wire        cpu_bready
);
  wire [31:0] axil_awaddr, axil_wdata, axil_araddr;
  wire [3:0]  axil_wstrb;
  wire        axil_awvalid, axil_wvalid, axil_bready, axil_arvalid, axil_rready;
  reg         axil_bvalid, axil_rvalid;
  reg  [31:0] axil_rdata;

  wire        ext_wr_en, ext_rd_en, ext_rdata_vld;
  wire [15:0] ext_wr_addr, ext_rd_addr;
  wire [31:0] ext_wdata, ext_rdata;

  uvhs_gbus_host_wrapper u_dut (
      .ref_clk                          (sys_clk),
      .ref_rstn                         (sys_rstn),
      .gbus_host_clk                    (gbus_clk),
      .host_rstn                         (gbus_rstn),
      .to_host_en                       (1'b0),
      .difftest_to_host_axis_tvalid     (1'b0),
      .difftest_to_host_axis_tdata      (256'd0),
      .difftest_to_host_axis_tkeep      (32'd0),
      .difftest_to_host_axis_tlast      (1'b0),
      .difftest_to_host_axis_tready     (),
      .difftest_from_host_axis_tready   (1'b1),
      .difftest_from_host_axis_tvalid   (),
      .difftest_from_host_axis_tdata    (),
      .difftest_from_host_axis_tkeep    (),
      .difftest_from_host_axis_tlast    (),
      .difftest_cfg_axilite_awaddr      (axil_awaddr),
      .difftest_cfg_axilite_awvalid     (axil_awvalid),
      .difftest_cfg_axilite_awready     (1'b1),
      .difftest_cfg_axilite_wdata       (axil_wdata),
      .difftest_cfg_axilite_wstrb       (axil_wstrb),
      .difftest_cfg_axilite_wvalid      (axil_wvalid),
      .difftest_cfg_axilite_wready      (1'b1),
      .difftest_cfg_axilite_bresp       (2'b00),
      .difftest_cfg_axilite_bvalid      (axil_bvalid),
      .difftest_cfg_axilite_bready      (axil_bready),
      .difftest_cfg_axilite_araddr      (axil_araddr),
      .difftest_cfg_axilite_arvalid     (axil_arvalid),
      .difftest_cfg_axilite_arready     (!bar_rd_busy),
      .difftest_cfg_axilite_rdata       (axil_rdata),
      .difftest_cfg_axilite_rresp       (2'b00),
      .difftest_cfg_axilite_rvalid      (axil_rvalid),
      .difftest_cfg_axilite_rready      (axil_rready),
      .ext_gbd_wr_en                    (ext_wr_en),
      .ext_gbd_wr_addr                  (ext_wr_addr),
      .ext_gbd_wdata                    (ext_wdata),
      .ext_gbd_rd_en                    (ext_rd_en),
      .ext_gbd_rd_addr                  (ext_rd_addr),
      .ext_gbd_rdata                    (ext_rdata),
      .ext_gbd_rdata_vld                (ext_rdata_vld)
  );

  // Hook GeneralBD sysbus stimulus into u_dut.U_GBUS_GENERAL_BUS
  always @(*) begin
    u_dut.U_GBUS_GENERAL_BUS.tb_sysbus_drv =
        {204'd0, gbd_wdata, gbd_addr, gbd_ren, gbd_wen, ~gbus_rstn, gbus_clk};
  end
  assign gbd_rd_vld = u_dut.gbus_sysbus_to_generalbus[40];
  assign gbd_rdata  = u_dut.gbus_sysbus_to_generalbus[38:7];

  // Delayed HostConfigBar AXI-Lite slave: returns 0xCAFE_0000 | araddr[15:0]
  reg        bar_rd_busy;
  reg [7:0]  bar_rd_cnt;
  reg [15:0] bar_rd_addr_r;
  always @(posedge sys_clk or negedge sys_rstn) begin
    if (!sys_rstn) begin
      axil_bvalid   <= 1'b0;
      axil_rvalid   <= 1'b0;
      axil_rdata    <= 32'd0;
      bar_rd_busy   <= 1'b0;
      bar_rd_cnt    <= 8'd0;
      bar_rd_addr_r <= 16'd0;
    end else begin
      if (axil_awvalid && axil_wvalid) axil_bvalid <= 1'b1;
      else if (axil_bvalid && axil_bready) axil_bvalid <= 1'b0;

      if (axil_rvalid && axil_rready) begin
        axil_rvalid <= 1'b0;
        bar_rd_busy <= 1'b0;
      end else if (bar_rd_busy && !axil_rvalid) begin
        if (bar_rd_cnt == 8'd0) begin
          axil_rvalid <= 1'b1;
          axil_rdata  <= {16'hCAFE, bar_rd_addr_r};
        end else begin
          bar_rd_cnt <= bar_rd_cnt - 8'd1;
        end
      end else if (axil_arvalid && !bar_rd_busy) begin
        bar_rd_busy   <= 1'b1;
        bar_rd_addr_r <= axil_araddr[15:0];
        bar_rd_cnt    <= bar_read_delay;
      end
    end
  end

  wire        vuart0_wr_en, vuart0_rd_en, vuart0_rdata_vld;
  wire [7:0]  vuart0_wr_addr, vuart0_rd_addr;
  wire [31:0] vuart0_wdata, vuart0_rdata;

  // Loop back one CSR to exercise both directions of the wrapper decode.
  wire        vio_wr_en, vio_rd_en;
  wire [7:0]  vio_wr_addr, vio_rd_addr;
  wire [31:0] vio_wdata;
  reg  [31:0] vio_data;
  always @(posedge gbus_clk) begin
    if (vio_wr_en && vio_wr_addr == 0) vio_data <= vio_wdata;
  end

  uvhs_io_csr_hub #(
      .USE_EXT_GBD   (1),
      .ENABLE_VIRTIO (1)
  ) u_hub (
      .gbus_clk         (gbus_clk),
      .gbus_rstn        (gbus_rstn),
      .gbd_sysbus_i     (256'd0),
      .gbd_sysbus_o     (),
      .ext_gbd_wr_en    (ext_wr_en),
      .ext_gbd_wr_addr  (ext_wr_addr),
      .ext_gbd_wdata    (ext_wdata),
      .ext_gbd_rd_en    (ext_rd_en),
      .ext_gbd_rd_addr  (ext_rd_addr),
      .ext_gbd_rdata    (ext_rdata),
      .ext_gbd_rdata_vld(ext_rdata_vld),
      .vuart0_wr_en     (vuart0_wr_en),
      .vuart0_wr_addr   (vuart0_wr_addr),
      .vuart0_wdata     (vuart0_wdata),
      .vuart0_rd_en     (vuart0_rd_en),
      .vuart0_rd_addr   (vuart0_rd_addr),
      .vuart0_rdata     (vuart0_rdata),
      .vuart0_rdata_vld (vuart0_rdata_vld),
      .virtio_wr_en     (vio_wr_en),
      .virtio_wr_addr   (vio_wr_addr),
      .virtio_wdata     (vio_wdata),
      .virtio_rd_en     (vio_rd_en),
      .virtio_rd_addr   (vio_rd_addr),
      .virtio_rdata     (vio_rd_addr == 0 ? vio_data : 32'd0),
      .virtio_rdata_vld (vio_rd_en)
  );

  uvhs_vuart_16550 #(
      .ID_WIDTH (2)
  ) u_vuart0 (
      .cpu_clk       (cpu_clk),
      .cpu_rstn      (cpu_rstn),
      .s_awid        (2'd0),
      .s_awaddr      (cpu_awaddr),
      .s_awlen       (8'd0),
      .s_awsize      (3'd2),
      .s_awburst     (2'd1),
      .s_awvalid     (cpu_awvalid),
      .s_awready     (cpu_awready),
      .s_wdata       (cpu_wdata),
      .s_wstrb       (cpu_wstrb),
      .s_wlast       (1'b1),
      .s_wvalid      (cpu_wvalid),
      .s_wready      (cpu_wready),
      .s_bid         (),
      .s_bresp       (),
      .s_bvalid      (cpu_bvalid),
      .s_bready      (cpu_bready),
      .s_arid        (2'd0),
      .s_araddr      (16'd0),
      .s_arlen       (8'd0),
      .s_arsize      (3'd2),
      .s_arburst     (2'd1),
      .s_arvalid     (1'b0),
      .s_arready     (),
      .s_rid         (),
      .s_rdata       (),
      .s_rresp       (),
      .s_rlast       (),
      .s_rvalid      (),
      .s_rready      (1'b1),
      .irq_out       (),
      .gbus_clk      (gbus_clk),
      .gbus_rstn     (gbus_rstn),
      .cpu_rstn_gbus (cpu_rstn),
      .csr_wr_en     (vuart0_wr_en),
      .csr_wr_addr   (vuart0_wr_addr),
      .csr_wdata     (vuart0_wdata),
      .csr_rd_en     (vuart0_rd_en),
      .csr_rd_addr   (vuart0_rd_addr),
      .csr_rdata     (vuart0_rdata),
      .csr_rdata_vld (vuart0_rdata_vld)
  );
endmodule
