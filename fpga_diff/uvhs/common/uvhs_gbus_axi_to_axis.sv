`timescale 1ns/1ps

// AXI3 write-to-AXI-Stream converter with built-in legality guard for GBus H2C.
//
// H2CAXIs2Mem consumes contiguous full 32-byte beats sequentially and ignores
// AXI addresses, burst modes, narrow sizes, and byte strobes.  Accordingly,
// this module buffers one AXI3 write burst (up to 16 beats) and only forwards
// it to m_t* if the entire burst is legal:
//   - AXI3 INCR, AWSIZE=5 (32 B), 32-byte aligned, no 4 KiB page crossing
//   - inside [0, PORT_END) and disjoint from [C2H_APERTURE, C2H_APERTURE + C2H_RING_BYTES)
//   - every beat matches AWID, full WSTRB, and WLAST on beat AWLEN
// Any illegal burst is dropped atomically (zero AXIS beats emitted) and
// returns SLVERR on B without depending on downstream m_tready.
module uvhs_gbus_axi_to_axis #(
    parameter integer ID_WIDTH       = 8,
    parameter integer DATA_WIDTH     = 256,
    parameter [31:0]  C2H_APERTURE   = 32'h0fb0_0000,
    parameter [31:0]  C2H_RING_BYTES = 32'h0010_0000,
    parameter [32:0]  PORT_END       = 33'h0_1000_0000
) (
    input  wire                    clk,
    input  wire                    rstn,
    input  wire [ID_WIDTH-1:0]     s_awid,
    input  wire [31:0]             s_awaddr,
    input  wire [3:0]              s_awlen,
    input  wire [2:0]              s_awsize,
    input  wire [1:0]              s_awburst,
    input  wire                    s_awvalid,
    output wire                    s_awready,
    input  wire [ID_WIDTH-1:0]     s_wid,
    input  wire [DATA_WIDTH-1:0]   s_wdata,
    input  wire [DATA_WIDTH/8-1:0] s_wstrb,
    input  wire                    s_wlast,
    input  wire                    s_wvalid,
    output wire                    s_wready,
    output wire [ID_WIDTH-1:0]     s_bid,
    output wire [1:0]              s_bresp,
    output wire                    s_bvalid,
    input  wire                    s_bready,
    output wire                    m_tvalid,
    output wire [DATA_WIDTH-1:0]   m_tdata,
    output wire [DATA_WIDTH/8-1:0] m_tkeep,
    output wire                    m_tlast,
    input  wire                    m_tready
);
  localparam [1:0] AXI_RESP_OKAY   = 2'b00;
  localparam [1:0] AXI_RESP_SLVERR = 2'b10;

  localparam [32:0] APERTURE     = {1'b0, C2H_APERTURE};
  localparam [32:0] APERTURE_END = APERTURE + {1'b0, C2H_RING_BYTES};

  localparam [1:0] ST_IDLE = 2'd0;
  localparam [1:0] ST_RECV = 2'd1;
  localparam [1:0] ST_SEND = 2'd2;
  localparam [1:0] ST_RESP = 2'd3;

  reg [1:0]            state;
  reg [ID_WIDTH-1:0]   awid_q;
  reg [DATA_WIDTH-1:0] burst_mem [0:15];
  reg [3:0]            recv_idx;
  reg [3:0]            last_idx;
  reg [3:0]            send_idx;
  reg                  err_q;

  wire [32:0] first_byte     = {1'b0, s_awaddr};
  wire [32:0] burst_bytes    = ({29'd0, s_awlen} + 33'd1) << 5;
  wire [32:0] last_byte_excl = first_byte + burst_bytes;
  wire [20:0] last_page      = 21'((last_byte_excl - 33'd1) >> 12);
  wire crosses_4k            = (first_byte[32:12] != last_page);
  wire overlaps_c2h          = (first_byte < APERTURE_END) && (last_byte_excl > APERTURE);
  wire aw_legal = (s_awburst == 2'b01) && (s_awsize == 3'd5) &&
                  (s_awaddr[4:0] == 5'd0) && !crosses_4k &&
                  !overlaps_c2h && (last_byte_excl <= PORT_END);

  wire aw_fire      = s_awvalid && s_awready;
  wire w_fire       = s_wvalid && s_wready;
  wire m_fire       = m_tvalid && m_tready;
  wire b_fire       = s_bvalid && s_bready;
  wire is_last_beat = (recv_idx == last_idx);
  wire beat_bad     = (s_wid != awid_q) || (s_wlast != is_last_beat) ||
                      (s_wstrb != {DATA_WIDTH/8{1'b1}});

  always @(posedge clk) begin
    if (w_fire)
      burst_mem[recv_idx] <= s_wdata;
  end

  always @(posedge clk or negedge rstn) begin
    if (!rstn) begin
      state    <= ST_IDLE;
      awid_q   <= {ID_WIDTH{1'b0}};
      recv_idx <= 4'd0;
      last_idx <= 4'd0;
      send_idx <= 4'd0;
      err_q    <= 1'b0;
    end else begin
      case (state)
        ST_IDLE: begin
          if (aw_fire) begin
            awid_q   <= s_awid;
            recv_idx <= 4'd0;
            last_idx <= s_awlen;
            send_idx <= 4'd0;
            err_q    <= !aw_legal;
            state    <= ST_RECV;
          end
        end
        ST_RECV: begin
          if (w_fire) begin
            if (beat_bad)
              err_q <= 1'b1;
            if (is_last_beat)
              state <= (err_q || beat_bad) ? ST_RESP : ST_SEND;
            else
              recv_idx <= recv_idx + 4'd1;
          end
        end
        ST_SEND: begin
          if (m_fire) begin
            if (send_idx == last_idx)
              state <= ST_RESP;
            else
              send_idx <= send_idx + 4'd1;
          end
        end
        ST_RESP: begin
          if (b_fire)
            state <= ST_IDLE;
        end
        default: state <= ST_IDLE;
      endcase
    end
  end

  assign s_awready = rstn && (state == ST_IDLE);
  assign s_wready  = rstn && (state == ST_RECV);
  assign m_tvalid  = rstn && (state == ST_SEND);
  assign m_tdata   = burst_mem[send_idx];
  assign m_tkeep   = {DATA_WIDTH/8{1'b1}};
  assign m_tlast   = (send_idx == last_idx);
  assign s_bid     = awid_q;
  assign s_bresp   = err_q ? AXI_RESP_SLVERR : AXI_RESP_OKAY;
  assign s_bvalid  = rstn && (state == ST_RESP);
endmodule
