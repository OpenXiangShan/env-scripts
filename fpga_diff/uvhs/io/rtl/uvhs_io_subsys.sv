`timescale 1ns/1ps

// UVHS IO Subsystem wrapper.
//
// Encapsulates the peripheral MMIO demultiplexer (U_UVHS_PERI_DEMUX), GeneralBD
// CSR hub (U_UVHS_IO_CSR), and virtual UART0 (U_UVHS_VUART0) behind a thin
// top-level boundary so core_def_xdma.sv needs only a single conditional
// instantiation and future IO peripherals can attach cleanly inside uvhs/io/.
module uvhs_io_subsys #(
    parameter integer USE_EXT_GBD        = 0,
    parameter integer ADDR_WIDTH         = 31,
    parameter integer DATA_WIDTH         = 64,
    parameter integer ID_WIDTH           = 2,
    parameter integer SYNC_CPU_RSTN_GBUS = 1
) (
    // CPU / peripheral bus clock domain (inter_soc_clk, may be clock-gated)
    input  wire                    cpu_clk,
    input  wire                    cpu_rstn,

    // Always-running GBus / GeneralBD clock domain (ref_clk_i or gbus_host_clk)
    input  wire                    gbus_clk,
    input  wire                    gbus_rstn,
    input  wire                    cpu_rstn_gbus_in,

    // GeneralBD sysbus (USE_EXT_GBD == 0, XDMA mode)
    input  wire [255:0]            gbd_sysbus_i,
    output wire [255:0]            gbd_sysbus_o,

    // Shared GeneralBD passthrough (USE_EXT_GBD == 1, GBus mode)
    input  wire                    ext_gbd_wr_en,
    input  wire [15:0]             ext_gbd_wr_addr,
    input  wire [31:0]             ext_gbd_wdata,
    input  wire                    ext_gbd_rd_en,
    input  wire [15:0]             ext_gbd_rd_addr,
    output wire [31:0]             ext_gbd_rdata,
    output wire                    ext_gbd_rdata_vld,

    // Upstream CPU peripheral AXI4 port (from U_CPU_TOP)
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

    // Downstream default peripheral AXI4 port (to CFG_AXI_bridge_i)
    output wire [ID_WIDTH-1:0]     cfg_awid,
    output wire [ADDR_WIDTH-1:0]   cfg_awaddr,
    output wire [7:0]              cfg_awlen,
    output wire [2:0]              cfg_awsize,
    output wire [1:0]              cfg_awburst,
    output wire                    cfg_awlock,
    output wire [3:0]              cfg_awcache,
    output wire [2:0]              cfg_awprot,
    output wire [3:0]              cfg_awqos,
    output wire                    cfg_awvalid,
    input  wire                    cfg_awready,
    output wire [DATA_WIDTH-1:0]   cfg_wdata,
    output wire [DATA_WIDTH/8-1:0] cfg_wstrb,
    output wire                    cfg_wlast,
    output wire                    cfg_wvalid,
    input  wire                    cfg_wready,
    input  wire [ID_WIDTH-1:0]     cfg_bid,
    input  wire [1:0]              cfg_bresp,
    input  wire                    cfg_bvalid,
    output wire                    cfg_bready,
    output wire [ID_WIDTH-1:0]     cfg_arid,
    output wire [ADDR_WIDTH-1:0]   cfg_araddr,
    output wire [7:0]              cfg_arlen,
    output wire [2:0]              cfg_arsize,
    output wire [1:0]              cfg_arburst,
    output wire                    cfg_arlock,
    output wire [3:0]              cfg_arcache,
    output wire [2:0]              cfg_arprot,
    output wire [3:0]              cfg_arqos,
    output wire                    cfg_arvalid,
    input  wire                    cfg_arready,
    input  wire [ID_WIDTH-1:0]     cfg_rid,
    input  wire [DATA_WIDTH-1:0]   cfg_rdata,
    input  wire [1:0]              cfg_rresp,
    input  wire                    cfg_rlast,
    input  wire                    cfg_rvalid,
    output wire                    cfg_rready,

    // Virtual UART0 interrupt (cpu_clk domain)
    output wire                    vuart0_irq
);
  wire cpu_rstn_gbus_sync;
  generate
    if (SYNC_CPU_RSTN_GBUS != 0) begin : gen_cpu_rstn_sync
      (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg cpu_rstn_s0, cpu_rstn_s1, cpu_rstn_s2;
      always @(posedge gbus_clk or negedge cpu_rstn_gbus_in) begin
        if (!cpu_rstn_gbus_in) {cpu_rstn_s2, cpu_rstn_s1, cpu_rstn_s0} <= 3'b000;
        else                   {cpu_rstn_s2, cpu_rstn_s1, cpu_rstn_s0} <= {cpu_rstn_s1, cpu_rstn_s0, 1'b1};
      end
      assign cpu_rstn_gbus_sync = cpu_rstn_s2;
    end else begin : gen_cpu_rstn_pass
      assign cpu_rstn_gbus_sync = cpu_rstn_gbus_in;
    end
  endgenerate

  wire [ID_WIDTH-1:0]     vuart0_awid, vuart0_bid, vuart0_arid, vuart0_rid;
  wire [15:0]             vuart0_awaddr, vuart0_araddr;
  wire [7:0]              vuart0_awlen, vuart0_arlen;
  wire [DATA_WIDTH/8-1:0] vuart0_wstrb;
  wire [2:0]              vuart0_awsize, vuart0_arsize;
  wire [1:0]              vuart0_awburst, vuart0_arburst, vuart0_bresp, vuart0_rresp;
  wire [DATA_WIDTH-1:0]   vuart0_wdata, vuart0_rdata;
  wire                    vuart0_awvalid, vuart0_awready, vuart0_wlast, vuart0_wvalid, vuart0_wready;
  wire                    vuart0_bvalid, vuart0_bready, vuart0_arvalid, vuart0_arready;
  wire                    vuart0_rlast, vuart0_rvalid, vuart0_rready;

  wire        vuart0_csr_wr_en, vuart0_csr_rd_en, vuart0_csr_rdata_vld;
  wire [7:0]  vuart0_csr_wr_addr, vuart0_csr_rd_addr;
  wire [31:0] vuart0_csr_wdata, vuart0_csr_rdata;

  uvhs_io_csr_hub #(
      .USE_EXT_GBD (USE_EXT_GBD)
  ) U_UVHS_IO_CSR (
      .gbus_clk          (gbus_clk),
      .gbus_rstn         (gbus_rstn),
      .gbd_sysbus_i      (gbd_sysbus_i),
      .gbd_sysbus_o      (gbd_sysbus_o),
      .ext_gbd_wr_en     (ext_gbd_wr_en),
      .ext_gbd_wr_addr   (ext_gbd_wr_addr),
      .ext_gbd_wdata     (ext_gbd_wdata),
      .ext_gbd_rd_en     (ext_gbd_rd_en),
      .ext_gbd_rd_addr   (ext_gbd_rd_addr),
      .ext_gbd_rdata     (ext_gbd_rdata),
      .ext_gbd_rdata_vld (ext_gbd_rdata_vld),
      .vuart0_wr_en      (vuart0_csr_wr_en),
      .vuart0_wr_addr    (vuart0_csr_wr_addr),
      .vuart0_wdata      (vuart0_csr_wdata),
      .vuart0_rd_en      (vuart0_csr_rd_en),
      .vuart0_rd_addr    (vuart0_csr_rd_addr),
      .vuart0_rdata      (vuart0_csr_rdata),
      .vuart0_rdata_vld  (vuart0_csr_rdata_vld)
  );

  uvhs_peri_demux #(
      .ADDR_WIDTH (ADDR_WIDTH),
      .DATA_WIDTH (DATA_WIDTH),
      .ID_WIDTH   (ID_WIDTH)
  ) U_UVHS_PERI_DEMUX (
      .clk        (cpu_clk),
      .rstn       (cpu_rstn),
      .s_awid     (s_awid),
      .s_awaddr   (s_awaddr),
      .s_awlen    (s_awlen),
      .s_awsize   (s_awsize),
      .s_awburst  (s_awburst),
      .s_awlock   (s_awlock),
      .s_awcache  (s_awcache),
      .s_awprot   (s_awprot),
      .s_awqos    (s_awqos),
      .s_awvalid  (s_awvalid),
      .s_awready  (s_awready),
      .s_wdata    (s_wdata),
      .s_wstrb    (s_wstrb),
      .s_wlast    (s_wlast),
      .s_wvalid   (s_wvalid),
      .s_wready   (s_wready),
      .s_bid      (s_bid),
      .s_bresp    (s_bresp),
      .s_bvalid   (s_bvalid),
      .s_bready   (s_bready),
      .s_arid     (s_arid),
      .s_araddr   (s_araddr),
      .s_arlen    (s_arlen),
      .s_arsize   (s_arsize),
      .s_arburst  (s_arburst),
      .s_arlock   (s_arlock),
      .s_arcache  (s_arcache),
      .s_arprot   (s_arprot),
      .s_arqos    (s_arqos),
      .s_arvalid  (s_arvalid),
      .s_arready  (s_arready),
      .s_rid      (s_rid),
      .s_rdata    (s_rdata),
      .s_rresp    (s_rresp),
      .s_rlast    (s_rlast),
      .s_rvalid   (s_rvalid),
      .s_rready   (s_rready),
      .m0_awid    (cfg_awid),
      .m0_awaddr  (cfg_awaddr),
      .m0_awlen   (cfg_awlen),
      .m0_awsize  (cfg_awsize),
      .m0_awburst (cfg_awburst),
      .m0_awlock  (cfg_awlock),
      .m0_awcache (cfg_awcache),
      .m0_awprot  (cfg_awprot),
      .m0_awqos   (cfg_awqos),
      .m0_awvalid (cfg_awvalid),
      .m0_awready (cfg_awready),
      .m0_wdata   (cfg_wdata),
      .m0_wstrb   (cfg_wstrb),
      .m0_wlast   (cfg_wlast),
      .m0_wvalid  (cfg_wvalid),
      .m0_wready  (cfg_wready),
      .m0_bid     (cfg_bid),
      .m0_bresp   (cfg_bresp),
      .m0_bvalid  (cfg_bvalid),
      .m0_bready  (cfg_bready),
      .m0_arid    (cfg_arid),
      .m0_araddr  (cfg_araddr),
      .m0_arlen   (cfg_arlen),
      .m0_arsize  (cfg_arsize),
      .m0_arburst (cfg_arburst),
      .m0_arlock  (cfg_arlock),
      .m0_arcache (cfg_arcache),
      .m0_arprot  (cfg_arprot),
      .m0_arqos   (cfg_arqos),
      .m0_arvalid (cfg_arvalid),
      .m0_arready (cfg_arready),
      .m0_rid     (cfg_rid),
      .m0_rdata   (cfg_rdata),
      .m0_rresp   (cfg_rresp),
      .m0_rlast   (cfg_rlast),
      .m0_rvalid  (cfg_rvalid),
      .m0_rready  (cfg_rready),
      .m1_awid    (vuart0_awid),
      .m1_awaddr  (vuart0_awaddr),
      .m1_awlen   (vuart0_awlen),
      .m1_awsize  (vuart0_awsize),
      .m1_awburst (vuart0_awburst),
      .m1_awvalid (vuart0_awvalid),
      .m1_awready (vuart0_awready),
      .m1_wdata   (vuart0_wdata),
      .m1_wstrb   (vuart0_wstrb),
      .m1_wlast   (vuart0_wlast),
      .m1_wvalid  (vuart0_wvalid),
      .m1_wready  (vuart0_wready),
      .m1_bid     (vuart0_bid),
      .m1_bresp   (vuart0_bresp),
      .m1_bvalid  (vuart0_bvalid),
      .m1_bready  (vuart0_bready),
      .m1_arid    (vuart0_arid),
      .m1_araddr  (vuart0_araddr),
      .m1_arlen   (vuart0_arlen),
      .m1_arsize  (vuart0_arsize),
      .m1_arburst (vuart0_arburst),
      .m1_arvalid (vuart0_arvalid),
      .m1_arready (vuart0_arready),
      .m1_rid     (vuart0_rid),
      .m1_rdata   (vuart0_rdata),
      .m1_rresp   (vuart0_rresp),
      .m1_rlast   (vuart0_rlast),
      .m1_rvalid  (vuart0_rvalid),
      .m1_rready  (vuart0_rready)
  );

  uvhs_vuart_16550 #(
      .ID_WIDTH (ID_WIDTH)
  ) U_UVHS_VUART0 (
      .cpu_clk       (cpu_clk),
      .cpu_rstn      (cpu_rstn),
      .s_awid        (vuart0_awid),
      .s_awaddr      (vuart0_awaddr),
      .s_awlen       (vuart0_awlen),
      .s_awsize      (vuart0_awsize),
      .s_awburst     (vuart0_awburst),
      .s_awvalid     (vuart0_awvalid),
      .s_awready     (vuart0_awready),
      .s_wdata       (vuart0_wdata),
      .s_wstrb       (vuart0_wstrb),
      .s_wlast       (vuart0_wlast),
      .s_wvalid      (vuart0_wvalid),
      .s_wready      (vuart0_wready),
      .s_bid         (vuart0_bid),
      .s_bresp       (vuart0_bresp),
      .s_bvalid      (vuart0_bvalid),
      .s_bready      (vuart0_bready),
      .s_arid        (vuart0_arid),
      .s_araddr      (vuart0_araddr),
      .s_arlen       (vuart0_arlen),
      .s_arsize      (vuart0_arsize),
      .s_arburst     (vuart0_arburst),
      .s_arvalid     (vuart0_arvalid),
      .s_arready     (vuart0_arready),
      .s_rid         (vuart0_rid),
      .s_rdata       (vuart0_rdata),
      .s_rresp       (vuart0_rresp),
      .s_rlast       (vuart0_rlast),
      .s_rvalid      (vuart0_rvalid),
      .s_rready      (vuart0_rready),
      .irq_out       (vuart0_irq),
      .gbus_clk      (gbus_clk),
      .gbus_rstn     (gbus_rstn),
      .cpu_rstn_gbus (cpu_rstn_gbus_sync),
      .csr_wr_en     (vuart0_csr_wr_en),
      .csr_wr_addr   (vuart0_csr_wr_addr),
      .csr_wdata     (vuart0_csr_wdata),
      .csr_rd_en     (vuart0_csr_rd_en),
      .csr_rd_addr   (vuart0_csr_rd_addr),
      .csr_rdata     (vuart0_csr_rdata),
      .csr_rdata_vld (vuart0_csr_rdata_vld)
  );
endmodule
