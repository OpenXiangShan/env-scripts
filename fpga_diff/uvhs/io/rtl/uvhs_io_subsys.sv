`timescale 1ns/1ps

// UVHS Virtual IO Subsystem Wrapper.
//
// Encapsulates CPU peripheral MMIO routing (uvhs_peri_demux), GeneralBD CSR
// arbitration (uvhs_io_csr_hub), optional NS16550A vUART0 (uvhs_vuart_16550),
// and optional VirtIO-MMIO v2 proxy + coherent GBus DMA bridge
// (uvhs_virtio_mmio_gbus + U_UVHS_VIRTIO_GBUS + uvhs_gbus_dma_bridge) behind
// a single thin instantiation in core_def_xdma.sv.
`ifdef UVHS_VUART_ENABLE
`define UVHS_SUBSYS_VUART_EN 1
`elsif UVHS_VIRTIO_ENABLE
`else
// Standalone subsys compilation without feature defines defaults to vUART0.
`define UVHS_SUBSYS_VUART_EN 1
`endif

module uvhs_io_subsys #(
    parameter integer USE_EXT_GBD        = 0,
    parameter integer ADDR_WIDTH         = 31,
    parameter integer DATA_WIDTH         = 64,
    parameter integer ID_WIDTH           = 2,
    parameter integer SYNC_CPU_RSTN_GBUS = 1,
    parameter integer ENABLE_VUART       = 1,
    parameter integer ENABLE_VIRTIO      = 0
`ifdef UVHS_VIRTIO_ENABLE
    ,
    parameter integer DMA_DATA_WIDTH     = 64,
    parameter integer DMA_ADDR_WIDTH     = 32,
    parameter integer DMA_ID_WIDTH       = 8
`endif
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
`ifdef UVHS_VIRTIO_ENABLE
    ,
    // VirtIO slot interrupts [5:0] (cpu_clk domain)
    output wire [5:0]              virtio_irq,

    // Coherent AXI4 DMA master port to U_CPU_TOP.dma_core_* (cpu_clk domain)
    output wire [DMA_ID_WIDTH-1:0]     m_dma_awid,
    output wire [DMA_ADDR_WIDTH-1:0]   m_dma_awaddr,
    output wire [7:0]                  m_dma_awlen,
    output wire [2:0]                  m_dma_awsize,
    output wire [1:0]                  m_dma_awburst,
    output wire                        m_dma_awlock,
    output wire [3:0]                  m_dma_awcache,
    output wire [2:0]                  m_dma_awprot,
    output wire [3:0]                  m_dma_awqos,
    output wire                        m_dma_awvalid,
    input  wire                        m_dma_awready,
    output wire [DMA_DATA_WIDTH-1:0]   m_dma_wdata,
    output wire [DMA_DATA_WIDTH/8-1:0] m_dma_wstrb,
    output wire                        m_dma_wlast,
    output wire                        m_dma_wvalid,
    input  wire                        m_dma_wready,
    input  wire [DMA_ID_WIDTH-1:0]     m_dma_bid,
    input  wire [1:0]                  m_dma_bresp,
    input  wire                        m_dma_bvalid,
    output wire                        m_dma_bready,
    output wire [DMA_ID_WIDTH-1:0]     m_dma_arid,
    output wire [DMA_ADDR_WIDTH-1:0]   m_dma_araddr,
    output wire [7:0]                  m_dma_arlen,
    output wire [2:0]                  m_dma_arsize,
    output wire [1:0]                  m_dma_arburst,
    output wire                        m_dma_arlock,
    output wire [3:0]                  m_dma_arcache,
    output wire [2:0]                  m_dma_arprot,
    output wire [3:0]                  m_dma_arqos,
    output wire                        m_dma_arvalid,
    input  wire                        m_dma_arready,
    input  wire [DMA_ID_WIDTH-1:0]     m_dma_rid,
    input  wire [DMA_DATA_WIDTH-1:0]   m_dma_rdata,
    input  wire [1:0]                  m_dma_rresp,
    input  wire                        m_dma_rlast,
    input  wire                        m_dma_rvalid,
    output wire                        m_dma_rready
`endif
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

  wire [ID_WIDTH-1:0]     virtio_awid, virtio_bid, virtio_arid, virtio_rid;
  wire [15:0]             virtio_awaddr, virtio_araddr;
  wire [7:0]              virtio_awlen, virtio_arlen;
  wire [DATA_WIDTH/8-1:0] virtio_wstrb;
  wire [2:0]              virtio_awsize, virtio_arsize;
  wire [1:0]              virtio_awburst, virtio_arburst, virtio_bresp, virtio_rresp;
  wire [DATA_WIDTH-1:0]   virtio_wdata, virtio_rdata;
  wire                    virtio_awvalid, virtio_awready, virtio_wlast, virtio_wvalid, virtio_wready;
  wire                    virtio_bvalid, virtio_bready, virtio_arvalid, virtio_arready;
  wire                    virtio_rlast, virtio_rvalid, virtio_rready;

  wire        virtio_csr_wr_en, virtio_csr_rd_en, virtio_csr_rdata_vld;
  wire [7:0]  virtio_csr_wr_addr, virtio_csr_rd_addr;
  wire [31:0] virtio_csr_wdata, virtio_csr_rdata;

  uvhs_io_csr_hub #(
      .USE_EXT_GBD   (USE_EXT_GBD),
      .ENABLE_VUART  (ENABLE_VUART),
      .ENABLE_VIRTIO (ENABLE_VIRTIO)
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
      .vuart0_rdata_vld  (vuart0_csr_rdata_vld),
      .virtio_wr_en      (virtio_csr_wr_en),
      .virtio_wr_addr    (virtio_csr_wr_addr),
      .virtio_wdata      (virtio_csr_wdata),
      .virtio_rd_en      (virtio_csr_rd_en),
      .virtio_rd_addr    (virtio_csr_rd_addr),
      .virtio_rdata      (virtio_csr_rdata),
      .virtio_rdata_vld  (virtio_csr_rdata_vld)
  );

  uvhs_peri_demux #(
      .ADDR_WIDTH    (ADDR_WIDTH),
      .DATA_WIDTH    (DATA_WIDTH),
      .ID_WIDTH      (ID_WIDTH),
      .ENABLE_VUART  (ENABLE_VUART),
      .ENABLE_VIRTIO (ENABLE_VIRTIO)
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
      .m1_rready  (vuart0_rready),
      .m2_awid    (virtio_awid),
      .m2_awaddr  (virtio_awaddr),
      .m2_awlen   (virtio_awlen),
      .m2_awsize  (virtio_awsize),
      .m2_awburst (virtio_awburst),
      .m2_awvalid (virtio_awvalid),
      .m2_awready (virtio_awready),
      .m2_wdata   (virtio_wdata),
      .m2_wstrb   (virtio_wstrb),
      .m2_wlast   (virtio_wlast),
      .m2_wvalid  (virtio_wvalid),
      .m2_wready  (virtio_wready),
      .m2_bid     (virtio_bid),
      .m2_bresp   (virtio_bresp),
      .m2_bvalid  (virtio_bvalid),
      .m2_bready  (virtio_bready),
      .m2_arid    (virtio_arid),
      .m2_araddr  (virtio_araddr),
      .m2_arlen   (virtio_arlen),
      .m2_arsize  (virtio_arsize),
      .m2_arburst (virtio_arburst),
      .m2_arvalid (virtio_arvalid),
      .m2_arready (virtio_arready),
      .m2_rid     (virtio_rid),
      .m2_rdata   (virtio_rdata),
      .m2_rresp   (virtio_rresp),
      .m2_rlast   (virtio_rlast),
      .m2_rvalid  (virtio_rvalid),
      .m2_rready  (virtio_rready)
  );

`ifdef UVHS_SUBSYS_VUART_EN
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
`else
  assign vuart0_awready       = 1'b1;
  assign vuart0_wready        = 1'b1;
  assign vuart0_bid           = {ID_WIDTH{1'b0}};
  assign vuart0_bresp         = 2'b00;
  assign vuart0_bvalid        = 1'b0;
  assign vuart0_arready       = 1'b1;
  assign vuart0_rid           = {ID_WIDTH{1'b0}};
  assign vuart0_rdata         = {DATA_WIDTH{1'b0}};
  assign vuart0_rresp         = 2'b00;
  assign vuart0_rlast         = 1'b0;
  assign vuart0_rvalid        = 1'b0;
  assign vuart0_irq           = 1'b0;
  assign vuart0_csr_rdata     = 32'd0;
  assign vuart0_csr_rdata_vld = 1'b0;
  wire _unused_vuart0 = &{1'b0, vuart0_awid, vuart0_awaddr, vuart0_awlen, vuart0_awsize,
                          vuart0_awburst, vuart0_awvalid, vuart0_wdata, vuart0_wstrb,
                          vuart0_wlast, vuart0_wvalid, vuart0_bready, vuart0_arid,
                          vuart0_araddr, vuart0_arlen, vuart0_arsize, vuart0_arburst,
                          vuart0_arvalid, vuart0_rready, vuart0_csr_wr_en, vuart0_csr_wr_addr,
                          vuart0_csr_wdata, vuart0_csr_rd_en, vuart0_csr_rd_addr};
`endif

`ifdef UVHS_VIRTIO_ENABLE
  wire                      vio_swrite_req_valid, vio_swrite_req_ready;
  wire [31:0]               vio_swrite_req_addr;
  wire [DMA_ADDR_WIDTH-1:0] vio_swrite_req_addr_ext;
  wire [63:0]               vio_swrite_req_data;
  wire [7:0]                vio_swrite_req_strb;
  wire                      vio_swrite_rsp_valid;
  wire [1:0]                vio_swrite_rsp_bresp;
  wire                      vio_dma_quiescent;
  wire                      vio_dma_cpu_epoch_ok;
  wire [7:0]                vio_dma_win_hi;
  wire [7:0]                vio_irq_all;

  assign virtio_irq = vio_irq_all[5:0];

  uvhs_virtio_mmio_gbus #(
      .ADDR_WIDTH     (ADDR_WIDTH),
      .DATA_WIDTH     (DATA_WIDTH),
      .ID_WIDTH       (ID_WIDTH),
      .NUM_SLOTS      (6),
      .DMA_BASE       (32'h0000_0000),
      .DMA_ADDR_WIDTH (DMA_ADDR_WIDTH)
  ) U_UVHS_VIRTIO_MMIO (
      .cpu_clk              (cpu_clk),
      .cpu_rstn             (cpu_rstn),
      .s_axi_awid           (virtio_awid),
      .s_axi_awaddr         ({{(ADDR_WIDTH-16){1'b0}}, virtio_awaddr}),
      .s_axi_awlen          (virtio_awlen),
      .s_axi_awsize         (virtio_awsize),
      .s_axi_awburst        (virtio_awburst),
      .s_axi_awlock         (1'b0),
      .s_axi_awcache        (4'd0),
      .s_axi_awprot         (3'd0),
      .s_axi_awqos          (4'd0),
      .s_axi_awvalid        (virtio_awvalid),
      .s_axi_awready        (virtio_awready),
      .s_axi_wdata          (virtio_wdata),
      .s_axi_wstrb          (virtio_wstrb),
      .s_axi_wlast          (virtio_wlast),
      .s_axi_wvalid         (virtio_wvalid),
      .s_axi_wready         (virtio_wready),
      .s_axi_bid            (virtio_bid),
      .s_axi_bresp          (virtio_bresp),
      .s_axi_bvalid         (virtio_bvalid),
      .s_axi_bready         (virtio_bready),
      .s_axi_arid           (virtio_arid),
      .s_axi_araddr         ({{(ADDR_WIDTH-16){1'b0}}, virtio_araddr}),
      .s_axi_arlen          (virtio_arlen),
      .s_axi_arsize         (virtio_arsize),
      .s_axi_arburst        (virtio_arburst),
      .s_axi_arlock         (1'b0),
      .s_axi_arcache        (4'd0),
      .s_axi_arprot         (3'd0),
      .s_axi_arqos          (4'd0),
      .s_axi_arvalid        (virtio_arvalid),
      .s_axi_arready        (virtio_arready),
      .s_axi_rid            (virtio_rid),
      .s_axi_rdata          (virtio_rdata),
      .s_axi_rresp          (virtio_rresp),
      .s_axi_rlast          (virtio_rlast),
      .s_axi_rvalid         (virtio_rvalid),
      .s_axi_rready         (virtio_rready),
      .virtio_irq           (vio_irq_all),
      .gbus_clk             (gbus_clk),
      .gbus_rstn            (gbus_rstn),
      .cpu_rstn_gbus        (cpu_rstn_gbus_sync),
      .csr_wr_en            (virtio_csr_wr_en),
      .csr_wr_addr          (virtio_csr_wr_addr),
      .csr_wdata            (virtio_csr_wdata),
      .csr_rd_en            (virtio_csr_rd_en),
      .csr_rd_addr          (virtio_csr_rd_addr),
      .csr_rdata            (virtio_csr_rdata),
      .csr_rdata_vld        (virtio_csr_rdata_vld),
      .swrite_req_valid     (vio_swrite_req_valid),
      .swrite_req_addr      (vio_swrite_req_addr),
      .swrite_req_wdata     (vio_swrite_req_data),
      .swrite_req_wstrb     (vio_swrite_req_strb),
      .swrite_req_ready     (vio_swrite_req_ready),
      .swrite_resp_valid    (vio_swrite_rsp_valid),
      .swrite_resp_bresp    (vio_swrite_rsp_bresp),
      .dma_bridge_quiescent (vio_dma_quiescent),
      .dma_cpu_epoch_ok     (vio_dma_cpu_epoch_ok),
      .dma_win_hi           (vio_dma_win_hi)
  );

  wire [DMA_ID_WIDTH-1:0]     vg_awid, vg_wid, vg_bid, vg_arid, vg_rid;
  wire [31:0]                 vg_awaddr, vg_araddr;
  wire [DMA_ADDR_WIDTH-1:0]   vg_awaddr_ext, vg_araddr_ext;
  // Note: VirtIO DMA (32-bit VIO_SWRITE_ADDR and host 4-bit VIO_DMA_WIN cap)
  // currently targets <4 GiB guest wire addresses (e.g. <=2 GiB DRAM at
  // 0x8000_0000 on BOOM/KMH), so upper address bits [DMA_ADDR_WIDTH-1:32] are
  // zero-extended on 36-bit KMH coherent ports.
  generate
    if (DMA_ADDR_WIDTH > 32) begin : gen_dma_addr_ext
      assign vg_awaddr_ext           = {{(DMA_ADDR_WIDTH-32){1'b0}}, vg_awaddr};
      assign vg_araddr_ext           = {{(DMA_ADDR_WIDTH-32){1'b0}}, vg_araddr};
      assign vio_swrite_req_addr_ext = {{(DMA_ADDR_WIDTH-32){1'b0}}, vio_swrite_req_addr};
    end else begin : gen_dma_addr_direct
      assign vg_awaddr_ext           = vg_awaddr[DMA_ADDR_WIDTH-1:0];
      assign vg_araddr_ext           = vg_araddr[DMA_ADDR_WIDTH-1:0];
      assign vio_swrite_req_addr_ext = vio_swrite_req_addr[DMA_ADDR_WIDTH-1:0];
    end
  endgenerate
  wire [3:0]                  vg_awlen, vg_arlen;
  wire [2:0]                  vg_awsize, vg_arsize, vg_awprot, vg_arprot;
  wire [1:0]                  vg_awburst, vg_arburst, vg_awlock, vg_arlock, vg_bresp, vg_rresp;
  wire [3:0]                  vg_awcache, vg_arcache, vg_awqos, vg_arqos;
  wire [DMA_DATA_WIDTH-1:0]   vg_wdata, vg_rdata;
  wire [DMA_DATA_WIDTH/8-1:0] vg_wstrb;
  wire                        vg_awvalid, vg_awready, vg_wlast, vg_wvalid, vg_wready;
  wire                        vg_bvalid, vg_bready, vg_arvalid, vg_arready;
  wire                        vg_rlast, vg_rvalid, vg_rready;
  wire [255:0]                vg_sysbus_o;

  uvw_general_bus U_UVHS_VIRTIO_GBUS (
      .dut_axi_aclk    (gbus_clk),
      .dut_axi_aclk_en (1'b1),
      .dut_axi_aresetn (gbus_rstn),
      .dut_axi_awid    (vg_awid),
      .dut_axi_awaddr  (vg_awaddr),
      .dut_axi_awlen   (vg_awlen),
      .dut_axi_awsize  (vg_awsize),
      .dut_axi_awburst (vg_awburst),
      .dut_axi_awlock  (vg_awlock),
      .dut_axi_awcache (vg_awcache),
      .dut_axi_awprot  (vg_awprot),
      .dut_axi_awqos   (vg_awqos),
      .dut_axi_awvalid (vg_awvalid),
      .dut_axi_awready (vg_awready),
      .dut_axi_wid     (vg_wid),
      .dut_axi_wdata   (vg_wdata),
      .dut_axi_wstrb   (vg_wstrb),
      .dut_axi_wlast   (vg_wlast),
      .dut_axi_wvalid  (vg_wvalid),
      .dut_axi_wready  (vg_wready),
      .dut_axi_bid     (vg_bid),
      .dut_axi_bresp   (vg_bresp),
      .dut_axi_bvalid  (vg_bvalid),
      .dut_axi_bready  (vg_bready),
      .dut_axi_arid    (vg_arid),
      .dut_axi_araddr  (vg_araddr),
      .dut_axi_arlen   (vg_arlen),
      .dut_axi_arsize  (vg_arsize),
      .dut_axi_arburst (vg_arburst),
      .dut_axi_arlock  (vg_arlock),
      .dut_axi_arcache (vg_arcache),
      .dut_axi_arprot  (vg_arprot),
      .dut_axi_arqos   (vg_arqos),
      .dut_axi_arvalid (vg_arvalid),
      .dut_axi_arready (vg_arready),
      .dut_axi_rid     (vg_rid),
      .dut_axi_rdata   (vg_rdata),
      .dut_axi_rresp   (vg_rresp),
      .dut_axi_rlast   (vg_rlast),
      .dut_axi_rvalid  (vg_rvalid),
      .dut_axi_rready  (vg_rready),
      .sysbus_ghbd_i   (256'd0),
      .sysbus_ghbd_o   (vg_sysbus_o)
  );

  uvhs_gbus_dma_bridge #(
      .ID_WIDTH    (DMA_ID_WIDTH),
      .ADDR_WIDTH  (DMA_ADDR_WIDTH),
      .DATA_WIDTH  (DMA_DATA_WIDTH),
      .USE_DMA_WIN (1)
  ) U_UVHS_GBUS_DMA_BRIDGE (
      .s_clk             (gbus_clk),
      .s_rstn            (gbus_rstn),
      .m_clk             (cpu_clk),
      .m_rstn            (cpu_rstn),
      .cpu_rstn_s        (cpu_rstn_gbus_sync),
      .cpu_epoch_ok      (vio_dma_cpu_epoch_ok),
      .dma_win_hi        (vio_dma_win_hi),
      .s_axi_awid        (vg_awid),
      .s_axi_awaddr      (vg_awaddr_ext),
      .s_axi_awlen       (vg_awlen),
      .s_axi_awsize      (vg_awsize),
      .s_axi_awburst     (vg_awburst),
      .s_axi_awlock      (vg_awlock),
      .s_axi_awcache     (vg_awcache),
      .s_axi_awprot      (vg_awprot),
      .s_axi_awqos       (vg_awqos),
      .s_axi_awvalid     (vg_awvalid),
      .s_axi_awready     (vg_awready),
      .s_axi_wid         (vg_wid),
      .s_axi_wdata       (vg_wdata),
      .s_axi_wstrb       (vg_wstrb),
      .s_axi_wlast       (vg_wlast),
      .s_axi_wvalid      (vg_wvalid),
      .s_axi_wready      (vg_wready),
      .s_axi_bid         (vg_bid),
      .s_axi_bresp       (vg_bresp),
      .s_axi_bvalid      (vg_bvalid),
      .s_axi_bready      (vg_bready),
      .s_axi_arid        (vg_arid),
      .s_axi_araddr      (vg_araddr_ext),
      .s_axi_arlen       (vg_arlen),
      .s_axi_arsize      (vg_arsize),
      .s_axi_arburst     (vg_arburst),
      .s_axi_arlock      (vg_arlock),
      .s_axi_arcache     (vg_arcache),
      .s_axi_arprot      (vg_arprot),
      .s_axi_arqos       (vg_arqos),
      .s_axi_arvalid     (vg_arvalid),
      .s_axi_arready     (vg_arready),
      .s_axi_rid         (vg_rid),
      .s_axi_rdata       (vg_rdata),
      .s_axi_rresp       (vg_rresp),
      .s_axi_rlast       (vg_rlast),
      .s_axi_rvalid      (vg_rvalid),
      .s_axi_rready      (vg_rready),
      .swrite_req_valid  (vio_swrite_req_valid),
      .swrite_req_addr   (vio_swrite_req_addr_ext),
      .swrite_req_wdata  (vio_swrite_req_data),
      .swrite_req_wstrb  (vio_swrite_req_strb),
      .swrite_req_ready  (vio_swrite_req_ready),
      .swrite_resp_valid (vio_swrite_rsp_valid),
      .swrite_resp_bresp (vio_swrite_rsp_bresp),
      .dma_quiescent     (vio_dma_quiescent),
      .m_axi_awid        (m_dma_awid),
      .m_axi_awaddr      (m_dma_awaddr),
      .m_axi_awlen       (m_dma_awlen),
      .m_axi_awsize      (m_dma_awsize),
      .m_axi_awburst     (m_dma_awburst),
      .m_axi_awlock      (m_dma_awlock),
      .m_axi_awcache     (m_dma_awcache),
      .m_axi_awprot      (m_dma_awprot),
      .m_axi_awqos       (m_dma_awqos),
      .m_axi_awvalid     (m_dma_awvalid),
      .m_axi_awready     (m_dma_awready),
      .m_axi_wdata       (m_dma_wdata),
      .m_axi_wstrb       (m_dma_wstrb),
      .m_axi_wlast       (m_dma_wlast),
      .m_axi_wvalid      (m_dma_wvalid),
      .m_axi_wready      (m_dma_wready),
      .m_axi_bid         (m_dma_bid),
      .m_axi_bresp       (m_dma_bresp),
      .m_axi_bvalid      (m_dma_bvalid),
      .m_axi_bready      (m_dma_bready),
      .m_axi_arid        (m_dma_arid),
      .m_axi_araddr      (m_dma_araddr),
      .m_axi_arlen       (m_dma_arlen),
      .m_axi_arsize      (m_dma_arsize),
      .m_axi_arburst     (m_dma_arburst),
      .m_axi_arlock      (m_dma_arlock),
      .m_axi_arcache     (m_dma_arcache),
      .m_axi_arprot      (m_dma_arprot),
      .m_axi_arqos       (m_dma_arqos),
      .m_axi_arvalid     (m_dma_arvalid),
      .m_axi_arready     (m_dma_arready),
      .m_axi_rid         (m_dma_rid),
      .m_axi_rdata       (m_dma_rdata),
      .m_axi_rresp       (m_dma_rresp),
      .m_axi_rlast       (m_dma_rlast),
      .m_axi_rvalid      (m_dma_rvalid),
      .m_axi_rready      (m_dma_rready)
  );
  wire _unused_vio_irq = &{1'b0, vio_irq_all[7:6], vg_sysbus_o};
`else
  assign virtio_awready       = 1'b1;
  assign virtio_wready        = 1'b1;
  assign virtio_bid           = {ID_WIDTH{1'b0}};
  assign virtio_bresp         = 2'b00;
  assign virtio_bvalid        = 1'b0;
  assign virtio_arready       = 1'b1;
  assign virtio_rid           = {ID_WIDTH{1'b0}};
  assign virtio_rdata         = {DATA_WIDTH{1'b0}};
  assign virtio_rresp         = 2'b00;
  assign virtio_rlast         = 1'b0;
  assign virtio_rvalid        = 1'b0;
  assign virtio_csr_rdata     = 32'd0;
  assign virtio_csr_rdata_vld = 1'b0;
  wire _unused_virtio = &{1'b0, virtio_awid, virtio_awaddr, virtio_awlen, virtio_awsize,
                          virtio_awburst, virtio_awvalid, virtio_wdata, virtio_wstrb,
                          virtio_wlast, virtio_wvalid, virtio_bready, virtio_arid,
                          virtio_araddr, virtio_arlen, virtio_arsize, virtio_arburst,
                          virtio_arvalid, virtio_rready, virtio_csr_wr_en, virtio_csr_wr_addr,
                          virtio_csr_wdata, virtio_csr_rd_en, virtio_csr_rd_addr};
`endif
endmodule
`ifdef UVHS_SUBSYS_VUART_EN
`undef UVHS_SUBSYS_VUART_EN
`endif
