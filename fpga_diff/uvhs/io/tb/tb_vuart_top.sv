`timescale 1ns/1ps

// Simulation harness exercising:
//   1. Production uvhs_io_subsys (USE_EXT_GBD=0, XDMA mode) + dummy M0 CFG slave
//   2. Shared-GBD vUART0 (uvhs_io_csr_hub[USE_EXT_GBD=1] + uvhs_vuart_16550)
module tb_vuart_top (
    input  wire        cpu_clk,
    input  wire        cpu_rstn,
    input  wire        gbus_clk,
    input  wire        gbus_rstn,
    input  wire        cpu_rstn_gbus,

    // Main system CPU AXI4 master -> uvhs_io_subsys
    input  wire [1:0]  cpu_awid,
    input  wire [30:0] cpu_awaddr,
    input  wire [7:0]  cpu_awlen,
    input  wire [2:0]  cpu_awsize,
    input  wire [1:0]  cpu_awburst,
    input  wire        cpu_awvalid,
    output wire        cpu_awready,
    input  wire [63:0] cpu_wdata,
    input  wire [7:0]  cpu_wstrb,
    input  wire        cpu_wlast,
    input  wire        cpu_wvalid,
    output wire        cpu_wready,
    output wire [1:0]  cpu_bid,
    output wire [1:0]  cpu_bresp,
    output wire        cpu_bvalid,
    input  wire        cpu_bready,
    input  wire [1:0]  cpu_arid,
    input  wire [30:0] cpu_araddr,
    input  wire [7:0]  cpu_arlen,
    input  wire [2:0]  cpu_arsize,
    input  wire [1:0]  cpu_arburst,
    input  wire        cpu_arvalid,
    output wire        cpu_arready,
    output wire [1:0]  cpu_rid,
    output wire [63:0] cpu_rdata,
    output wire [1:0]  cpu_rresp,
    output wire        cpu_rlast,
    output wire        cpu_rvalid,
    input  wire        cpu_rready,

    // Main system GeneralBD sysbus interface (USE_EXT_GBD=0)
    input  wire        gbd_wen,
    input  wire        gbd_ren,
    input  wire [15:0] gbd_addr,
    input  wire [31:0] gbd_wdata,
    output wire        gbd_wr_vld,
    output wire        gbd_rd_vld,
    output wire [31:0] gbd_rdata,

    input  wire        m0_wait_wvalid_for_awready,
    input  wire        m0_accept_w_before_aw,
    output wire        vuart0_irq,
    output reg  [31:0] m0_cfg_wr_cnt,
    output reg  [31:0] m0_cfg_last_addr,
    output reg  [63:0] m0_cfg_last_wdata,

    // Shared-GBD vUART0 (USE_EXT_GBD=1) direct back-to-back burst unit
    input  wire        ext_gbd_wr_en,
    input  wire [15:0] ext_gbd_wr_addr,
    input  wire [31:0] ext_gbd_wdata,
    input  wire        ext_gbd_rd_en,
    input  wire [15:0] ext_gbd_rd_addr,
    output wire [31:0] ext_gbd_rdata,
    output wire        ext_gbd_rdata_vld,
    input  wire [1:0]  dir_awid,
    input  wire [15:0] dir_awaddr,
    input  wire [7:0]  dir_awlen,
    input  wire [2:0]  dir_awsize,
    input  wire [1:0]  dir_awburst,
    input  wire        dir_awvalid,
    output wire        dir_awready,
    input  wire [63:0] dir_wdata,
    input  wire [7:0]  dir_wstrb,
    input  wire        dir_wlast,
    input  wire        dir_wvalid,
    output wire        dir_wready,
    output wire [1:0]  dir_bid,
    output wire [1:0]  dir_bresp,
    output wire        dir_bvalid,
    input  wire        dir_bready,
    input  wire [1:0]  dir_arid,
    input  wire [15:0] dir_araddr,
    input  wire [7:0]  dir_arlen,
    input  wire [2:0]  dir_arsize,
    input  wire [1:0]  dir_arburst,
    input  wire        dir_arvalid,
    output wire        dir_arready,
    output wire [1:0]  dir_rid,
    output wire [63:0] dir_rdata,
    output wire [1:0]  dir_rresp,
    output wire        dir_rlast,
    output wire        dir_rvalid,
    input  wire        dir_rready
);
  // 1. Production uvhs_io_subsys (XDMA mode: USE_EXT_GBD=0)
  wire [255:0] sysbus_to_gbd = {204'd0, gbd_wdata, gbd_addr, gbd_ren, gbd_wen, ~gbus_rstn, gbus_clk};
  wire [255:0] sysbus_from_gbd;
  assign gbd_rdata  = sysbus_from_gbd[38:7];
  assign gbd_wr_vld = sysbus_from_gbd[39];
  assign gbd_rd_vld = sysbus_from_gbd[40];

  wire [1:0]  m0_awid, m0_bid, m0_arid, m0_rid;
  wire [30:0] m0_awaddr, m0_araddr;
  wire [7:0]  m0_awlen, m0_arlen, m0_wstrb;
  wire [2:0]  m0_awsize, m0_arsize;
  wire [1:0]  m0_awburst, m0_arburst, m0_bresp, m0_rresp;
  wire [63:0] m0_wdata, m0_rdata;
  wire        m0_awvalid, m0_awready, m0_wlast, m0_wvalid, m0_wready;
  wire        m0_bvalid, m0_bready, m0_arvalid, m0_arready;
  wire        m0_rlast, m0_rvalid, m0_rready;

  uvhs_io_subsys #(
      .USE_EXT_GBD        (0),
      .SYNC_CPU_RSTN_GBUS (1)
  ) u_subsys (
      .cpu_clk           (cpu_clk),
      .cpu_rstn          (cpu_rstn),
      .gbus_clk          (gbus_clk),
      .gbus_rstn         (gbus_rstn),
      .cpu_rstn_gbus_in  (cpu_rstn_gbus),
      .gbd_sysbus_i      (sysbus_to_gbd),
      .gbd_sysbus_o      (sysbus_from_gbd),
      .ext_gbd_wr_en     (1'b0),
      .ext_gbd_wr_addr   (16'd0),
      .ext_gbd_wdata     (32'd0),
      .ext_gbd_rd_en     (1'b0),
      .ext_gbd_rd_addr   (16'd0),
      .ext_gbd_rdata     (),
      .ext_gbd_rdata_vld (),
      .s_awid            (cpu_awid),
      .s_awaddr          (cpu_awaddr),
      .s_awlen           (cpu_awlen),
      .s_awsize          (cpu_awsize),
      .s_awburst         (cpu_awburst),
      .s_awlock          (1'b0),
      .s_awcache         (4'b0),
      .s_awprot          (3'b0),
      .s_awqos           (4'b0),
      .s_awvalid         (cpu_awvalid),
      .s_awready         (cpu_awready),
      .s_wdata           (cpu_wdata),
      .s_wstrb           (cpu_wstrb),
      .s_wlast           (cpu_wlast),
      .s_wvalid          (cpu_wvalid),
      .s_wready          (cpu_wready),
      .s_bid             (cpu_bid),
      .s_bresp           (cpu_bresp),
      .s_bvalid          (cpu_bvalid),
      .s_bready          (cpu_bready),
      .s_arid            (cpu_arid),
      .s_araddr          (cpu_araddr),
      .s_arlen           (cpu_arlen),
      .s_arsize          (cpu_arsize),
      .s_arburst         (cpu_arburst),
      .s_arlock          (1'b0),
      .s_arcache         (4'b0),
      .s_arprot          (3'b0),
      .s_arqos           (4'b0),
      .s_arvalid         (cpu_arvalid),
      .s_arready         (cpu_arready),
      .s_rid             (cpu_rid),
      .s_rdata           (cpu_rdata),
      .s_rresp           (cpu_rresp),
      .s_rlast           (cpu_rlast),
      .s_rvalid          (cpu_rvalid),
      .s_rready          (cpu_rready),
      .cfg_awid          (m0_awid),
      .cfg_awaddr        (m0_awaddr),
      .cfg_awlen         (m0_awlen),
      .cfg_awsize        (m0_awsize),
      .cfg_awburst       (m0_awburst),
      .cfg_awlock        (),
      .cfg_awcache       (),
      .cfg_awprot        (),
      .cfg_awqos         (),
      .cfg_awvalid       (m0_awvalid),
      .cfg_awready       (m0_awready),
      .cfg_wdata         (m0_wdata),
      .cfg_wstrb         (m0_wstrb),
      .cfg_wlast         (m0_wlast),
      .cfg_wvalid        (m0_wvalid),
      .cfg_wready        (m0_wready),
      .cfg_bid           (m0_bid),
      .cfg_bresp         (m0_bresp),
      .cfg_bvalid        (m0_bvalid),
      .cfg_bready        (m0_bready),
      .cfg_arid          (m0_arid),
      .cfg_araddr        (m0_araddr),
      .cfg_arlen         (m0_arlen),
      .cfg_arsize        (m0_arsize),
      .cfg_arburst       (m0_arburst),
      .cfg_arlock        (),
      .cfg_arcache       (),
      .cfg_arprot        (),
      .cfg_arqos         (),
      .cfg_arvalid       (m0_arvalid),
      .cfg_arready       (m0_arready),
      .cfg_rid           (m0_rid),
      .cfg_rdata         (m0_rdata),
      .cfg_rresp         (m0_rresp),
      .cfg_rlast         (m0_rlast),
      .cfg_rvalid        (m0_rvalid),
      .cfg_rready        (m0_rready),
      .vuart0_irq        (vuart0_irq)
  );

  // Dummy M0 CFG slave supporting W-before-AW and AWREADY-waits-for-WVALID regression
  reg        m0_aw_seen, m0_w_seen;
  reg [1:0]  m0_wid_r;
  reg        m0_bvalid_r, m0_rvalid_r;
  reg [1:0]  m0_rid_r;
  reg [63:0] m0_rdata_r;

  assign m0_awready = !m0_aw_seen && !m0_bvalid_r &&
                      (m0_accept_w_before_aw ? m0_w_seen :
                       (!m0_wait_wvalid_for_awready || m0_wvalid));
  assign m0_wready  = !m0_w_seen && !m0_bvalid_r &&
                      (m0_accept_w_before_aw || m0_aw_seen || (m0_awvalid && m0_awready));
  assign m0_bid     = m0_wid_r;
  assign m0_bresp   = 2'b00;
  assign m0_bvalid  = m0_bvalid_r;
  assign m0_arready = !m0_rvalid_r;
  assign m0_rid     = m0_rid_r;
  assign m0_rdata   = m0_rdata_r;
  assign m0_rresp   = 2'b00;
  assign m0_rlast   = 1'b1;
  assign m0_rvalid  = m0_rvalid_r;

  always @(posedge cpu_clk or negedge cpu_rstn) begin
    if (!cpu_rstn) begin
      m0_aw_seen        <= 1'b0;
      m0_w_seen         <= 1'b0;
      m0_wid_r          <= 2'd0;
      m0_bvalid_r       <= 1'b0;
      m0_rvalid_r       <= 1'b0;
      m0_rid_r          <= 2'd0;
      m0_rdata_r        <= 64'd0;
      m0_cfg_wr_cnt     <= 32'd0;
      m0_cfg_last_addr  <= 32'd0;
      m0_cfg_last_wdata <= 64'd0;
    end else begin
      if (m0_bvalid_r && m0_bready) m0_bvalid_r <= 1'b0;
      if (m0_awvalid && m0_awready) begin
        m0_aw_seen       <= 1'b1;
        m0_wid_r         <= m0_awid;
        m0_cfg_last_addr <= {1'b0, m0_awaddr};
      end
      if (m0_wvalid && m0_wready && m0_wlast) begin
        m0_w_seen         <= 1'b1;
        m0_cfg_last_wdata <= m0_wdata;
        m0_cfg_wr_cnt     <= m0_cfg_wr_cnt + 32'd1;
      end
      if ((m0_aw_seen || (m0_awvalid && m0_awready)) &&
          (m0_w_seen  || (m0_wvalid && m0_wready && m0_wlast))) begin
        m0_aw_seen  <= 1'b0;
        m0_w_seen   <= 1'b0;
        m0_bvalid_r <= 1'b1;
      end
      if (m0_rvalid_r && m0_rready) m0_rvalid_r <= 1'b0;
      if (m0_arvalid && m0_arready) begin
        m0_rvalid_r <= 1'b1;
        m0_rid_r    <= m0_arid;
        m0_rdata_r  <= {32'hCAFE_0000, 1'b0, m0_araddr};
      end
    end
  end

  // 2. Shared-GBD vUART0 (GBUS mode: USE_EXT_GBD=1)
  wire        d_csr_wr_en, d_csr_rd_en, d_csr_rdata_vld;
  wire [7:0]  d_csr_wr_addr, d_csr_rd_addr;
  wire [31:0] d_csr_wdata, d_csr_rdata;

  uvhs_io_csr_hub #(
      .USE_EXT_GBD (1)
  ) u_ext_hub (
      .gbus_clk          (gbus_clk),
      .gbus_rstn         (gbus_rstn),
      .gbd_sysbus_i      (256'd0),
      .gbd_sysbus_o      (),
      .ext_gbd_wr_en     (ext_gbd_wr_en),
      .ext_gbd_wr_addr   (ext_gbd_wr_addr),
      .ext_gbd_wdata     (ext_gbd_wdata),
      .ext_gbd_rd_en     (ext_gbd_rd_en),
      .ext_gbd_rd_addr   (ext_gbd_rd_addr),
      .ext_gbd_rdata     (ext_gbd_rdata),
      .ext_gbd_rdata_vld (ext_gbd_rdata_vld),
      .vuart0_wr_en      (d_csr_wr_en),
      .vuart0_wr_addr    (d_csr_wr_addr),
      .vuart0_wdata      (d_csr_wdata),
      .vuart0_rd_en      (d_csr_rd_en),
      .vuart0_rd_addr    (d_csr_rd_addr),
      .vuart0_rdata      (d_csr_rdata),
      .vuart0_rdata_vld  (d_csr_rdata_vld),
      .virtio_wr_en      (),
      .virtio_wr_addr    (),
      .virtio_wdata      (),
      .virtio_rd_en      (),
      .virtio_rd_addr    (),
      .virtio_rdata      (32'd0),
      .virtio_rdata_vld  (1'b0)
  );

  uvhs_vuart_16550 #(.ID_WIDTH(2)) u_vuart_ext (
      .cpu_clk       (cpu_clk),
      .cpu_rstn      (cpu_rstn),
      .s_awid        (dir_awid),
      .s_awaddr      (dir_awaddr),
      .s_awlen       (dir_awlen),
      .s_awsize      (dir_awsize),
      .s_awburst     (dir_awburst),
      .s_awvalid     (dir_awvalid),
      .s_awready     (dir_awready),
      .s_wdata       (dir_wdata),
      .s_wstrb       (dir_wstrb),
      .s_wlast       (dir_wlast),
      .s_wvalid      (dir_wvalid),
      .s_wready      (dir_wready),
      .s_bid         (dir_bid),
      .s_bresp       (dir_bresp),
      .s_bvalid      (dir_bvalid),
      .s_bready      (dir_bready),
      .s_arid        (dir_arid),
      .s_araddr      (dir_araddr),
      .s_arlen       (dir_arlen),
      .s_arsize      (dir_arsize),
      .s_arburst     (dir_arburst),
      .s_arvalid     (dir_arvalid),
      .s_arready     (dir_arready),
      .s_rid         (dir_rid),
      .s_rdata       (dir_rdata),
      .s_rresp       (dir_rresp),
      .s_rlast       (dir_rlast),
      .s_rvalid      (dir_rvalid),
      .s_rready      (dir_rready),
      .irq_out       (),
      .gbus_clk      (gbus_clk),
      .gbus_rstn     (gbus_rstn),
      .cpu_rstn_gbus (cpu_rstn_gbus),
      .csr_wr_en     (d_csr_wr_en),
      .csr_wr_addr   (d_csr_wr_addr),
      .csr_wdata     (d_csr_wdata),
      .csr_rd_en     (d_csr_rd_en),
      .csr_rd_addr   (d_csr_rd_addr),
      .csr_rdata     (d_csr_rdata),
      .csr_rdata_vld (d_csr_rdata_vld)
  );
endmodule
