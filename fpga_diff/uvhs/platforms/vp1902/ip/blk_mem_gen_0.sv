// Versal (UVHS VP1902) replacement for blk_mem_gen_0 (32 KB AXI4 Boot ROM / Flash SRAM).
// Preserves the exact port interface expected by core_def_xdma.sv and the 6-word
// boot stub from src/tcl/common/blk_mem_gen_0.tcl (matching difftest flash.cpp).
module blk_mem_gen_0 (
    output wire        rsta_busy,
    output wire        rstb_busy,
    input  wire        s_aclk,
    input  wire        s_aresetn,
    input  wire [14:0] s_axi_awaddr,
    input  wire [7:0]  s_axi_awlen,
    input  wire        s_axi_awvalid,
    output wire        s_axi_awready,
    input  wire [31:0] s_axi_wdata,
    input  wire [3:0]  s_axi_wstrb,
    input  wire        s_axi_wlast,
    input  wire        s_axi_wvalid,
    output wire        s_axi_wready,
    output wire [1:0]  s_axi_bresp,
    output wire        s_axi_bvalid,
    input  wire        s_axi_bready,
    input  wire [14:0] s_axi_araddr,
    input  wire [7:0]  s_axi_arlen,
    input  wire        s_axi_arvalid,
    output wire        s_axi_arready,
    output wire [31:0] s_axi_rdata,
    output wire [1:0]  s_axi_rresp,
    output wire        s_axi_rlast,
    output wire        s_axi_rvalid,
    input  wire        s_axi_rready
);

  assign rsta_busy = 1'b0;
  assign rstb_busy = 1'b0;

  (* ram_style = "block" *) reg [31:0] mem [0:8191];
  integer init_idx;
  initial begin
    for (init_idx = 0; init_idx < 8192; init_idx = init_idx + 1) begin
      mem[init_idx] = 32'h00000000;
    end
    // Matches src/tcl/common/blk_mem_gen_0.tcl / difftest flash.cpp:
    //   csrrsi x0, mnstatus, 8   (0x74446073)
    //   addiw  t0, zero, 1       (0x0010029b)
    //   slli   t1, t0, 42        (0x02a29313)
    //   csrrc  x0, mstatus, t1   (0x30033073)
    //   slli   t0, t0, 31        (0x01f29293)
    //   jr     t0                (0x00028067) -> 0x80000000
    mem[0] = 32'h74446073;
    mem[1] = 32'h0010029b;
    mem[2] = 32'h02a29313;
    mem[3] = 32'h30033073;
    mem[4] = 32'h01f29293;
    mem[5] = 32'h00028067;
  end

  // AXI4 write channel (INCR burst, 32-bit word addressed)
  localparam [1:0] WR_IDLE = 2'd0;
  localparam [1:0] WR_DATA = 2'd1;
  localparam [1:0] WR_RESP = 2'd2;

  reg [1:0]  wr_state;
  reg [12:0] wr_addr;
  reg [7:0]  wr_rem;

  assign s_axi_awready = (wr_state == WR_IDLE);
  assign s_axi_wready  = (wr_state == WR_DATA);
  assign s_axi_bvalid  = (wr_state == WR_RESP);
  assign s_axi_bresp   = 2'b00;

  wire wr_en = (wr_state == WR_DATA) && s_axi_wvalid;

  always @(posedge s_aclk) begin
    if (!s_aresetn) begin
      wr_state <= WR_IDLE;
      wr_addr  <= 13'd0;
      wr_rem   <= 8'd0;
    end else begin
      case (wr_state)
        WR_IDLE: begin
          if (s_axi_awvalid) begin
            wr_addr  <= s_axi_awaddr[14:2];
            wr_rem   <= s_axi_awlen;
            wr_state <= WR_DATA;
          end
        end
        WR_DATA: begin
          if (s_axi_wvalid) begin
            wr_addr <= wr_addr + 13'd1;
            if (s_axi_wlast || wr_rem == 8'd0) begin
              wr_state <= WR_RESP;
            end else begin
              wr_rem <= wr_rem - 8'd1;
            end
          end
        end
        WR_RESP: begin
          if (s_axi_bready) begin
            wr_state <= WR_IDLE;
          end
        end
        default: wr_state <= WR_IDLE;
      endcase
    end
  end

  // AXI4 read channel (INCR burst, 32-bit word addressed, 1-cycle BRAM read)
  localparam [1:0] RD_IDLE  = 2'd0;
  localparam [1:0] RD_FETCH = 2'd1;
  localparam [1:0] RD_SEND  = 2'd2;

  reg [1:0]  rd_state;
  reg [12:0] rd_addr;
  reg [7:0]  rd_rem;
  reg [31:0] rd_data;

  assign s_axi_arready = (rd_state == RD_IDLE);
  assign s_axi_rvalid  = (rd_state == RD_SEND);
  assign s_axi_rdata   = rd_data;
  assign s_axi_rresp   = 2'b00;
  assign s_axi_rlast   = (rd_rem == 8'd0);

  wire rd_en = (rd_state == RD_FETCH);

  always @(posedge s_aclk) begin
    if (!s_aresetn) begin
      rd_state <= RD_IDLE;
      rd_addr  <= 13'd0;
      rd_rem   <= 8'd0;
    end else begin
      case (rd_state)
        RD_IDLE: begin
          if (s_axi_arvalid) begin
            rd_addr  <= s_axi_araddr[14:2];
            rd_rem   <= s_axi_arlen;
            rd_state <= RD_FETCH;
          end
        end
        RD_FETCH: begin
          rd_state <= RD_SEND;
        end
        RD_SEND: begin
          if (s_axi_rready) begin
            if (rd_rem == 8'd0) begin
              rd_state <= RD_IDLE;
            end else begin
              rd_addr  <= rd_addr + 13'd1;
              rd_rem   <= rd_rem - 8'd1;
              rd_state <= RD_FETCH;
            end
          end
        end
        default: rd_state <= RD_IDLE;
      endcase
    end
  end

  // Simple dual-port BRAM inference with byte write enables.
  always @(posedge s_aclk) begin
    if (wr_en) begin
      if (s_axi_wstrb[0]) mem[wr_addr][ 7: 0] <= s_axi_wdata[ 7: 0];
      if (s_axi_wstrb[1]) mem[wr_addr][15: 8] <= s_axi_wdata[15: 8];
      if (s_axi_wstrb[2]) mem[wr_addr][23:16] <= s_axi_wdata[23:16];
      if (s_axi_wstrb[3]) mem[wr_addr][31:24] <= s_axi_wdata[31:24];
    end
    if (rd_en) begin
      rd_data <= mem[rd_addr];
    end
  end

endmodule
