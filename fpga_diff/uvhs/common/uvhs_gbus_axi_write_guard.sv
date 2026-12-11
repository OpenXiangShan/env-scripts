`timescale 1ns/1ps

// One-outstanding AXI3 write guard for the GBus port-0 H2C path.
// H2CAXIs2Mem consumes a stream of contiguous full 32-byte beats and ignores
// AXI addresses, burst modes, narrow sizes, and byte strobes.  Accordingly,
// this guard only forwards AXI3 INCR full-width (AWSIZE=5, 32-byte aligned)
// bursts that stay within a single 4 KiB page, stay inside the 256 MiB port-0
// window, and do not overlap the read-only 1 MiB C2H slot aperture
// [UVHS_C2H_APERTURE, UVHS_C2H_APERTURE + UVHS_C2H_RING_BYTES).  Any other
// write (including FIXED/WRAP, narrow/oversize, unaligned, 4 KiB crossing,
// aperture/out-of-range, or partial WSTRB) returns SLVERR (2'b10).
`include "uvhs_gbus_c2h_window.svh"

module uvhs_gbus_axi_write_guard (
  input wire clk,
  input wire rstn,
  input wire flush,
  input wire [7:0] s_awid,
  input wire [31:0] s_awaddr,
  input wire [3:0] s_awlen,
  input wire [2:0] s_awsize,
  input wire [1:0] s_awburst,
  input wire [1:0] s_awlock,
  input wire [3:0] s_awcache,
  input wire [2:0] s_awprot,
  input wire [3:0] s_awqos,
  input wire s_awvalid,
  output wire s_awready,
  input wire [7:0] s_wid,
  input wire [255:0] s_wdata,
  input wire [31:0] s_wstrb,
  input wire s_wlast,
  input wire s_wvalid,
  output wire s_wready,
  output wire [7:0] s_bid,
  output wire [1:0] s_bresp,
  output wire s_bvalid,
  input wire s_bready,
  output wire [7:0] d_awid,
  output wire [31:0] d_awaddr,
  output wire [3:0] d_awlen,
  output wire [2:0] d_awsize,
  output wire [1:0] d_awburst,
  output wire [1:0] d_awlock,
  output wire [3:0] d_awcache,
  output wire [2:0] d_awprot,
  output wire [3:0] d_awqos,
  output wire d_awvalid,
  input wire d_awready,
  output wire [7:0] d_wid,
  output wire [255:0] d_wdata,
  output wire [31:0] d_wstrb,
  output wire d_wlast,
  output wire d_wvalid,
  input wire d_wready,
  input wire [7:0] d_bid,
  input wire [1:0] d_bresp,
  input wire d_bvalid,
  output wire d_bready
);
  localparam [32:0] APERTURE = {1'b0, `UVHS_C2H_APERTURE};
  localparam [32:0] APERTURE_END = APERTURE + {1'b0, `UVHS_C2H_RING_BYTES};
  localparam [32:0] PORT_END = 33'h0_10000000;
  localparam [1:0] AXI_RESP_SLVERR = 2'b10;

  reg active, reject_q, aw_sent, data_done, data_error;
  reg [7:0] id_q;
  reg [31:0] addr_q;
  reg [3:0] len_q, cache_q, qos_q;
  reg [2:0] size_q, prot_q;
  reg [1:0] burst_q, lock_q;
  reg [4:0] beats_left;

  wire [32:0] first_byte = {1'b0, s_awaddr};
  wire [32:0] burst_bytes = ({29'b0, s_awlen} + 33'd1) << 5;
  wire [32:0] last_byte_exclusive = first_byte + burst_bytes;
  wire [32:0] last_byte = last_byte_exclusive - 33'd1;
  wire crosses_4k = (first_byte[32:12] != last_byte[32:12]);
  wire overlaps_aperture = (first_byte < APERTURE_END) &&
                           (last_byte_exclusive > APERTURE);
  wire write_legal = (s_awburst == 2'b01) && (s_awsize == 3'd5) &&
      (s_awaddr[4:0] == 5'd0) && !crosses_4k &&
      !overlaps_aperture && (last_byte_exclusive <= PORT_END);
  wire aw_take = s_awvalid && s_awready;
  wire w_take = s_wvalid && s_wready;

  assign s_awready = rstn && !active;
  assign d_awvalid = rstn && active && !reject_q && !aw_sent;
  assign d_awid = id_q;
  assign d_awaddr = addr_q;
  assign d_awlen = len_q;
  assign d_awsize = size_q;
  assign d_awburst = burst_q;
  assign d_awlock = lock_q;
  assign d_awcache = cache_q;
  assign d_awprot = prot_q;
  assign d_awqos = qos_q;

  wire beat_proto_bad = (s_wid != id_q) || (s_wlast != (beats_left == 5'd1));
  assign s_wready = rstn && active && !data_done &&
                    (reject_q || (aw_sent && d_wready));
  assign d_wvalid = rstn && active && !reject_q && aw_sent && !data_done && s_wvalid;
  assign d_wid = id_q;
  assign d_wdata = s_wdata;
  // Zero d_wstrb on WID/WLAST protocol violations so uvhs_gbus_axi_to_axis
  // drops the entire burst atomically without forwarding any beats to
  // H2CAXIs2Mem and returns SLVERR on B.
  assign d_wstrb = (data_error || beat_proto_bad) ? 32'd0 : s_wstrb;
  assign d_wlast = (beats_left == 5'd1);
  assign s_bid = id_q;
  assign s_bvalid = rstn && active && data_done && (reject_q || d_bvalid);
  assign s_bresp = (reject_q || data_error || (d_bid != id_q)) ? AXI_RESP_SLVERR : d_bresp;
  assign d_bready = rstn && active && !reject_q && data_done && s_bready;

  always @(posedge clk or negedge rstn) begin
    if (!rstn) begin
      active <= 1'b0;
      reject_q <= 1'b0;
      aw_sent <= 1'b0;
      data_done <= 1'b0;
      data_error <= 1'b0;
      id_q <= 0;
      addr_q <= 0;
      len_q <= 0;
      size_q <= 0;
      burst_q <= 0;
      lock_q <= 0;
      cache_q <= 0;
      prot_q <= 0;
      qos_q <= 0;
      beats_left <= 0;
    end else begin
      if (aw_take) begin
        active <= 1'b1;
        reject_q <= !write_legal || flush;
        aw_sent <= 1'b0;
        data_done <= 1'b0;
        data_error <= 1'b0;
        id_q <= s_awid;
        addr_q <= s_awaddr;
        len_q <= s_awlen;
        size_q <= s_awsize;
        burst_q <= s_awburst;
        lock_q <= s_awlock;
        cache_q <= s_awcache;
        prot_q <= s_awprot;
        qos_q <= s_awqos;
        beats_left <= {1'b0, s_awlen} + 5'd1;
      end else if (active && !data_done && flush) begin
        // Fail an already-accepted burst without retracting d_awvalid or
        // mutating s_bresp after s_bvalid; zeroed d_wstrb drops it cleanly.
        data_error <= 1'b1;
      end
      if (d_awvalid && d_awready) aw_sent <= 1'b1;
      if (w_take) begin
        if (beat_proto_bad || (s_wstrb != 32'hffff_ffff))
          data_error <= 1'b1;
        if (beats_left == 5'd1) data_done <= 1'b1;
        else beats_left <= beats_left - 1'b1;
      end
      if (s_bvalid && s_bready) active <= 1'b0;
    end
  end
endmodule
