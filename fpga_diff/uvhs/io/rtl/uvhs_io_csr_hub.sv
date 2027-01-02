`timescale 1ns/1ps

// UVHS IO GeneralBD CSR Hub.
//
// Two integration modes via USE_EXT_GBD:
//   - USE_EXT_GBD = 0 (XDMA mode): instantiates U2.2 generalBD (U_UVHS_IO_GENERALBD)
//     attached to U_UVHS_FLASH_GBUS.sysbus_ghbd_{o,i}.
//   - USE_EXT_GBD = 1 (GBUS mode): attaches directly to U_GBUS_HOST's existing
//     U_GBUS_GENERALBD passthrough (ext_gbd_*) so DiffTest and IO devices share
//     instance 0 on the same FPGA with zero extra generalBus/generalBD IP.
//
// Address Map (universal across XDMA and GBUS):
//   0x4000..0x40FF : Virtual UART 0 (vuart0_*)
//   0x4F00..0x4F0C : Discovery Window (IO_MAGIC, IO_CAPS, IO_HEARTBEAT, IO_SCRATCH)
module uvhs_io_csr_hub #(
    parameter integer USE_EXT_GBD = 0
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
    input  wire         vuart0_rdata_vld
);
  localparam [31:0] IO_MAGIC_VAL = 32'h5556_494F; // "UVIO"
  // {reserved=0, vuart_ch_cnt=1, version=1, feat_mask=0x01 (vUART0)}
  localparam [31:0] IO_CAPS_VAL  = 32'h0001_0101;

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

  assign vuart0_wr_en   = gbd_wr_en && (gbd_wr_addr[15:8] == 8'h40);
  assign vuart0_wr_addr = gbd_wr_addr[7:0];
  assign vuart0_wdata   = gbd_wdata;

  // 64-entry in-order read serializer guarantees 1-to-1 ordered responses
  // under back-to-back generalBD o_rd_en bursts.
  reg [15:0] rdq_addr [0:63];
  reg [6:0]  rdq_wptr, rdq_rptr;
  wire       rdq_empty = (rdq_wptr == rdq_rptr);
  wire       rdq_full  = (rdq_wptr[6] != rdq_rptr[6]) && (rdq_wptr[5:0] == rdq_rptr[5:0]);
  wire [15:0] rdq_head = rdq_addr[rdq_rptr[5:0]];

  reg        rd_pending;
  reg        vuart0_rd_en_r;
  reg [7:0]  vuart0_rd_addr_r;

  assign vuart0_rd_en   = vuart0_rd_en_r;
  assign vuart0_rd_addr = vuart0_rd_addr_r;

  wire head_is_disc = (rdq_head[15:4] == 12'h4F0);

  always @(posedge gbus_clk or negedge gbus_rstn) begin
    if (!gbus_rstn) begin
      io_heartbeat     <= 32'd0;
      io_scratch       <= 32'd0;
      rdq_wptr         <= 7'd0;
      rdq_rptr         <= 7'd0;
      rd_pending       <= 1'b0;
      vuart0_rd_en_r   <= 1'b0;
      vuart0_rd_addr_r <= 8'd0;
      gbd_rdata        <= 32'd0;
      gbd_rdata_vld    <= 1'b0;
    end else begin
      io_heartbeat   <= io_heartbeat + 32'd1;
      vuart0_rd_en_r <= 1'b0;
      gbd_rdata_vld  <= 1'b0;

      if (is_scratch_wr) begin
        io_scratch <= gbd_wdata;
      end

      if (gbd_rd_en && !rdq_full) begin
        rdq_addr[rdq_wptr[5:0]] <= gbd_rd_addr;
        rdq_wptr                <= rdq_wptr + 7'd1;
      end

      if (rd_pending) begin
        if (vuart0_rdata_vld) begin
          gbd_rdata     <= vuart0_rdata;
          gbd_rdata_vld <= 1'b1;
          rd_pending    <= 1'b0;
        end
      end else if (!rdq_empty) begin
        rdq_rptr <= rdq_rptr + 7'd1;
        if (rdq_head[15:8] == 8'h40) begin
          vuart0_rd_en_r   <= 1'b1;
          vuart0_rd_addr_r <= rdq_head[7:0];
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
