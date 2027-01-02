`timescale 1ns/1ps

// Minimal UVHS Virtual IO GBus CSR Hub.
//
// Two integration modes via USE_EXT_GBD:
//   - USE_EXT_GBD = 0 (XDMA mode): instantiates U2.2 generalBD (U_UVHS_IO_GENERALBD)
//     attached to U_UVHS_FLASH_GBUS.sysbus_ghbd_{o,i}.
//   - USE_EXT_GBD = 1 (GBUS mode): attaches directly to U_GBUS_HOST's existing
//     U_GBUS_GENERALBD passthrough (ext_gbd_*) so DiffTest and virtual IO share
//     instance 0 on the same FPGA with zero extra generalBD IP.
//
// Address Map (universal across XDMA and GBUS):
//   0x4000..0x40FF : Virtual UART 0 (vuart0_*, when ENABLE_VUART != 0)
//   0x4F00..0x4F0C : Discovery Window (IO_MAGIC, IO_CAPS, IO_HEARTBEAT, IO_SCRATCH)
//   0x5000..0x50FF : VirtIO-MMIO v2 CSR proxy (virtio_*, when ENABLE_VIRTIO != 0)
module uvhs_io_csr_hub #(
    parameter integer USE_EXT_GBD   = 0,
    parameter integer ENABLE_VUART  = 1,
    parameter integer ENABLE_VIRTIO = 0
) (
    input  wire         gbus_clk,
    input  wire         gbus_rstn,

    // Used when USE_EXT_GBD == 0 (XDMA mode)
    input  wire [255:0] gbd_sysbus_i,
    output wire [255:0] gbd_sysbus_o,

    // Used when USE_EXT_GBD == 1 (shared U_GBUS_GENERALBD in GBUS mode)
    input  wire         ext_gbd_wr_en,
    input  wire [15:0]  ext_gbd_wr_addr,
    input  wire [31:0]  ext_gbd_wdata,
    input  wire         ext_gbd_rd_en,
    input  wire [15:0]  ext_gbd_rd_addr,
    output wire [31:0]  ext_gbd_rdata,
    output wire         ext_gbd_rdata_vld,

    // vUART0 CSR slave interface (0x4000..0x40FF)
    output wire         vuart0_wr_en,
    output wire [7:0]   vuart0_wr_addr,
    output wire [31:0]  vuart0_wdata,
    output wire         vuart0_rd_en,
    output wire [7:0]   vuart0_rd_addr,
    input  wire [31:0]  vuart0_rdata,
    input  wire         vuart0_rdata_vld,

    // VirtIO CSR slave interface (0x5000..0x50FF)
    output wire         virtio_wr_en,
    output wire [7:0]   virtio_wr_addr,
    output wire [31:0]  virtio_wdata,
    output wire         virtio_rd_en,
    output wire [7:0]   virtio_rd_addr,
    input  wire [31:0]  virtio_rdata,
    input  wire         virtio_rdata_vld
);
  localparam [31:0] IO_MAGIC_VAL = 32'h5556_494F; // "UVIO"
  // {virtio_slots[7:0], vuart_ch_cnt[7:0], version=1, feat_mask[7:0]}
  // feat_mask: bit0=vUART0, bit2=VirtIO
  localparam [31:0] IO_CAPS_VAL  = {
      (ENABLE_VIRTIO != 0) ? 8'd6 : 8'd0,
      (ENABLE_VUART  != 0) ? 8'd1 : 8'd0,
      8'd1,
      5'd0, (ENABLE_VIRTIO != 0) ? 1'b1 : 1'b0, 1'b0, (ENABLE_VUART != 0) ? 1'b1 : 1'b0
  };

  wire        gbd_wr_en;
  wire [15:0] gbd_wr_addr;
  wire [31:0] gbd_wdata;
  wire        gbd_rd_en;
  wire [15:0] gbd_rd_addr;
  reg  [31:0] gbd_rdata;
  reg         gbd_rdata_vld;

  generate
    if (USE_EXT_GBD == 0) begin : gen_local_gbd
      generalBD U_UVHS_IO_GENERALBD (
          .i_clk        (gbus_clk),
          .i_rstn       (gbus_rstn),
          .i_clk_en     (1'b1),
          .o_wr_en      (gbd_wr_en),
          .o_wr_addr    (gbd_wr_addr),
          .o_wdata      (gbd_wdata),
          .o_rd_en      (gbd_rd_en),
          .o_rd_addr    (gbd_rd_addr),
          .i_rdata      (gbd_rdata),
          .i_rdata_vld  (gbd_rdata_vld),
          .gbd_sysbus_i (gbd_sysbus_i),
          .gbd_sysbus_o (gbd_sysbus_o)
      );
      assign ext_gbd_rdata     = 32'd0;
      assign ext_gbd_rdata_vld = 1'b0;
      wire _unused_ext = &{1'b0, ext_gbd_wr_en, ext_gbd_wr_addr, ext_gbd_wdata,
                           ext_gbd_rd_en, ext_gbd_rd_addr};
    end else begin : gen_ext_gbd
      assign gbd_wr_en         = ext_gbd_wr_en;
      assign gbd_wr_addr       = ext_gbd_wr_addr;
      assign gbd_wdata         = ext_gbd_wdata;
      assign gbd_rd_en         = ext_gbd_rd_en;
      assign gbd_rd_addr       = ext_gbd_rd_addr;
      assign ext_gbd_rdata     = gbd_rdata;
      assign ext_gbd_rdata_vld = gbd_rdata_vld;
      assign gbd_sysbus_o      = 256'd0;
      wire _unused_sys = &{1'b0, gbd_sysbus_i};
    end
  endgenerate

  reg [31:0] io_heartbeat;
  reg [31:0] io_scratch;

  wire is_scratch_wr = gbd_wr_en && (gbd_wr_addr == 16'h4F0C);

  assign vuart0_wr_en   = (ENABLE_VUART  != 0) && gbd_wr_en && (gbd_wr_addr[15:8] == 8'h40);
  assign vuart0_wr_addr = gbd_wr_addr[7:0];
  assign vuart0_wdata   = gbd_wdata;

  assign virtio_wr_en   = (ENABLE_VIRTIO != 0) && gbd_wr_en && (gbd_wr_addr[15:8] == 8'h50);
  assign virtio_wr_addr = gbd_wr_addr[7:0];
  assign virtio_wdata   = gbd_wdata;

  // 64-entry in-order read serializer guarantees 1-to-1 ordered responses
  // under back-to-back generalBD o_rd_en bursts.
  reg [15:0] rdq_addr [0:63];
  reg [6:0]  rdq_wptr, rdq_rptr;
  wire       rdq_empty = (rdq_wptr == rdq_rptr);
  wire       rdq_full  = (rdq_wptr[6] != rdq_rptr[6]) && (rdq_wptr[5:0] == rdq_rptr[5:0]);
  wire [15:0] rdq_head = rdq_addr[rdq_rptr[5:0]];

  reg        rd_pending;
  reg        rd_tgt_virtio; // 0=vuart0, 1=virtio
  reg        vuart0_rd_en_r;
  reg [7:0]  vuart0_rd_addr_r;
  reg        virtio_rd_en_r;
  reg [7:0]  virtio_rd_addr_r;

  assign vuart0_rd_en   = vuart0_rd_en_r;
  assign vuart0_rd_addr = vuart0_rd_addr_r;
  assign virtio_rd_en   = virtio_rd_en_r;
  assign virtio_rd_addr = virtio_rd_addr_r;

  wire head_is_disc   = (rdq_head[15:4] == 12'h4F0);
  wire sel_rsp_vld    = rd_tgt_virtio ? virtio_rdata_vld : vuart0_rdata_vld;
  wire [31:0] sel_rsp_data = rd_tgt_virtio ? virtio_rdata : vuart0_rdata;

  always @(posedge gbus_clk or negedge gbus_rstn) begin
    if (!gbus_rstn) begin
      io_heartbeat     <= 32'd0;
      io_scratch       <= 32'd0;
      rdq_wptr         <= 7'd0;
      rdq_rptr         <= 7'd0;
      rd_pending       <= 1'b0;
      rd_tgt_virtio    <= 1'b0;
      vuart0_rd_en_r   <= 1'b0;
      vuart0_rd_addr_r <= 8'd0;
      virtio_rd_en_r   <= 1'b0;
      virtio_rd_addr_r <= 8'd0;
      gbd_rdata        <= 32'd0;
      gbd_rdata_vld    <= 1'b0;
    end else begin
      io_heartbeat   <= io_heartbeat + 32'd1;
      vuart0_rd_en_r <= 1'b0;
      virtio_rd_en_r <= 1'b0;
      gbd_rdata_vld  <= 1'b0;

      if (is_scratch_wr) begin
        io_scratch <= gbd_wdata;
      end

      if (gbd_rd_en && !rdq_full) begin
        rdq_addr[rdq_wptr[5:0]] <= gbd_rd_addr;
        rdq_wptr                <= rdq_wptr + 7'd1;
      end

      if (rd_pending) begin
        if (sel_rsp_vld) begin
          gbd_rdata     <= sel_rsp_data;
          gbd_rdata_vld <= 1'b1;
          rd_pending    <= 1'b0;
        end
      end else if (!rdq_empty) begin
        rdq_rptr <= rdq_rptr + 7'd1;
        if ((ENABLE_VUART != 0) && (rdq_head[15:8] == 8'h40)) begin
          vuart0_rd_en_r   <= 1'b1;
          vuart0_rd_addr_r <= rdq_head[7:0];
          rd_tgt_virtio    <= 1'b0;
          rd_pending       <= 1'b1;
        end else if ((ENABLE_VIRTIO != 0) && (rdq_head[15:8] == 8'h50)) begin
          virtio_rd_en_r   <= 1'b1;
          virtio_rd_addr_r <= rdq_head[7:0];
          rd_tgt_virtio    <= 1'b1;
          rd_pending       <= 1'b1;
        end else begin
          gbd_rdata_vld <= 1'b1;
          if (head_is_disc) begin
            case (rdq_head[3:0])
              4'h0:    gbd_rdata <= IO_MAGIC_VAL;
              4'h4:    gbd_rdata <= IO_CAPS_VAL;
              4'h8:    gbd_rdata <= io_heartbeat;
              4'hC:    gbd_rdata <= io_scratch;
              default: gbd_rdata <= 32'd0;
            endcase
          end else begin
            gbd_rdata <= 32'd0;
          end
        end
      end
    end
  end
endmodule
