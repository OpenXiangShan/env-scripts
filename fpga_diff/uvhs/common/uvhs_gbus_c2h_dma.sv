`timescale 1ns/1ps

// GBS2 two-slot C2H streaming engine.
//
// In production builds (ZERO_MASK != 0), ParallelZ16 compresses incoming
// 768-byte (24-beat) DiffTest AXIS frames into 544-byte (17-beat) wire frames.
// Completed wire frames are appended to one of two 960-frame slots.  A slot is
// published when:
//   1. it reaches SLOT_FRAMES (full publish),
//   2. the producer is idle at a frame boundary for IDLE_CYCLES (idle publish),
//   3. the oldest frame in the filling slot has waited MAX_AGE_CYCLES (age
//      publish, preventing preposted read timeouts under low-rate trickle).
//
// The host reads each slot as a 522272-byte object (32-byte header + 960 x 544
// bytes) at APERTURE + (seq & 1) * SLOT_STRIDE_BYTES, then returns slots in
// strict sequence order by writing `seq` to 0x123c.  A read to an unpublished
// slot holds AR for at most TIMEOUT_CYCLES; on timeout the entire AXI3 burst
// answers with SLVERR (2'b10) and zero data without altering slot state.
`include "uvhs_gbus_c2h_window.svh"

module uvhs_gbus_c2h_dma #(
    parameter integer AXIS_DATA_WIDTH = 256,
    parameter integer FRAMES = `UVHS_C2H_FRAMES,
    parameter integer ZERO_MASK = 1,
    parameter integer BAR_STATUS_FEAT = 0,
    parameter integer SLOT_FRAMES = FRAMES / 2,
    parameter integer SLOT_STRIDE_BYTES = `UVHS_C2H_SLOT_STRIDE,
    parameter integer IDLE_CYCLES = 200000,
    parameter integer TIMEOUT_CYCLES = 10000000,
    parameter integer MAX_AGE_CYCLES = TIMEOUT_CYCLES / 2
) (
    input wire clk,
    input wire rstn,
    // Capture-domain reset from the DiffTest stream enable.  While low it stops
    // capture and resets slot state, while any AXI3 read burst already accepted
    // on the bus still terminates legally.
    input wire stream_rstn,

    input wire [AXIS_DATA_WIDTH-1:0] s_tdata,
    input wire [AXIS_DATA_WIDTH/8-1:0] s_tkeep,
    input wire s_tlast,
    input wire s_tvalid,
    output wire s_tready,

    input wire cfg_wr_en,
    input wire [15:0] cfg_wr_addr,
    input wire [31:0] cfg_wdata,
    input wire cfg_rd_en,
    input wire [15:0] cfg_rd_addr,
    output reg [31:0] cfg_rdata,
    output reg cfg_rdata_vld,

    input wire [7:0] s_arid,
    input wire [31:0] s_araddr,
    input wire [3:0] s_arlen,
    input wire [2:0] s_arsize,
    input wire [1:0] s_arburst,
    input wire s_arvalid,
    output wire s_arready,
    output wire [7:0] s_rid,
    output wire [AXIS_DATA_WIDTH-1:0] s_rdata,
    output wire [1:0] s_rresp,
    output wire s_rlast,
    output wire s_rvalid,
    input wire s_rready
);
  localparam [31:0] APERTURE = `UVHS_C2H_APERTURE;
  localparam [31:0] ID_MAGIC = `UVHS_C2H_ID;
  localparam [31:0] HEADER_MAGIC = `UVHS_C2H_SLOT_MAGIC;

  localparam integer FRAME_BEATS = `UVHS_C2H_FRAME_BEATS;
  localparam integer BEAT_BYTES = `UVHS_C2H_BEAT_BYTES;
  localparam integer FRAME_BYTES = FRAME_BEATS * BEAT_BYTES;
  localparam integer SLOT_BEATS = SLOT_STRIDE_BYTES / BEAT_BYTES;
  localparam integer RING_BYTES = 2 * SLOT_STRIDE_BYTES;
  localparam integer MEM_BEATS = 2 * SLOT_BEATS;
  localparam integer SLOT_AW = $clog2(SLOT_BEATS);
  localparam integer MEM_AW = $clog2(MEM_BEATS);
  localparam [MEM_AW-1:0] SLOT_BASE_MEM = SLOT_BEATS[MEM_AW-1:0];
  // Beat count of the header plus every valid frame of a full slot.
  localparam [31:0] PAYLOAD_BEATS = 1 + SLOT_FRAMES * FRAME_BEATS;
  localparam [4:0] LAST_BEAT = 5'(FRAME_BEATS - 1);
  localparam [15:0] LAST_FRAME = 16'(SLOT_FRAMES) - 16'd1;
  localparam [31:0] TIMEOUT_LIMIT = TIMEOUT_CYCLES;
  localparam [31:0] IDLE_LIMIT = IDLE_CYCLES;
  localparam [31:0] MAX_AGE_LIMIT = MAX_AGE_CYCLES;
  localparam [31:0] GEOMETRY_WORD = {16'(SLOT_FRAMES), 16'(FRAME_BYTES)};
  localparam [31:0] FEATURE_WORD = {
      27'b0,
      (BAR_STATUS_FEAT != 0) ? 1'b1 : 1'b0,
      (ZERO_MASK != 0) ? 1'b1 : 1'b0,
      3'b111
  };
  localparam [1:0] AXI_RESP_OKAY = 2'b00;
  localparam [1:0] AXI_RESP_SLVERR = 2'b10;

  initial begin
    if (AXIS_DATA_WIDTH != 256)
      $error("GBS2 streaming engine requires 256-bit stream data");
    if (SLOT_FRAMES < 1 || FRAMES != 2 * SLOT_FRAMES)
      $error("GBS2 requires FRAMES == 2*SLOT_FRAMES and at least one frame per slot");
    if (SLOT_STRIDE_BYTES % BEAT_BYTES != 0)
      $error("GBS2 slot stride must be a whole number of 32-byte beats");
    if ((SLOT_STRIDE_BYTES & (SLOT_STRIDE_BYTES - 1)) != 0)
      $error("GBS2 slot stride must be a power of two");
    if (SLOT_BEATS < PAYLOAD_BEATS)
      $error("GBS2 slot stride is smaller than its header plus frames");
    if (SLOT_STRIDE_BYTES > 32'h0010_0000)
      $error("GBS2 slot stride exceeds the 1 MiB aperture");
  end

  wire stream_on = rstn & stream_rstn;
  wire [AXIS_DATA_WIDTH-1:0] stream_data;
  wire [AXIS_DATA_WIDTH/8-1:0] stream_keep;
  wire stream_last, stream_valid, stream_ready, codec_error;
  if (ZERO_MASK != 0) begin : gen_codec
    ParallelZ16 U_ZERO_MASK (
      .clk(clk), .rstn(stream_on), .s_data(s_tdata), .s_keep(s_tkeep),
      .s_last(s_tlast), .s_valid(s_tvalid), .s_ready(s_tready),
      .m_data(stream_data), .m_last(stream_last), .m_valid(stream_valid),
      .m_ready(stream_ready), .input_error(codec_error)
    );
    assign stream_keep = '1;
  end else begin : gen_raw
    assign stream_data = s_tdata;
    assign stream_keep = s_tkeep;
    assign stream_last = s_tlast;
    assign stream_valid = s_tvalid;
    assign s_tready = stream_ready;
    assign codec_error = 1'b0;
  end

  // ------------------------------------------------------------ slot state
  reg [31:0] prod_seq;     // sequence being filled / next to publish
  reg [31:0] cons_seq;     // next sequence the host must return
  reg [15:0] fill_frames;  // completed frames in the current slot
  reg [4:0] fill_beat;     // next beat inside the current frame
  reg [1:0] slot_pub;
  reg [31:0] slot_seq [0:1];
  reg [15:0] slot_frames [0:1];
  reg enabled;
  reg frame_error;
  reg protocol_error;

  // ------------------------------------------------------------ read state
  reg read_active;
  reg [7:0] read_id;
  reg read_parity_q;
  reg [SLOT_AW-1:0] read_beat_q;
  reg [31:0] read_ceiling_q;  // first beat that is padding
  reg [AXIS_DATA_WIDTH-1:0] read_header_q;
  reg read_error;
  reg [4:0] read_remaining;   // beats after the current one
  reg abort_q;
  reg [AXIS_DATA_WIDTH-1:0] mem_data_q;

  // ---------------------------------------------------------- diagnostics
  reg [31:0] blocked_cycles;  // cycles an AR was blocked on slot readiness
  reg [31:0] wait_cycles;     // cycles an R beat waited for host rready
  reg [31:0] ar_count;
  reg [31:0] ctrl_count;
  reg [31:0] ctrl_data;
  reg [31:0] bad_seq;
  reg bad_seq_valid;
  reg [31:0] bad_count;

  // Bounded AR wait.  This state is intentionally not cleared by stream_rstn:
  // a read issued while the CPU stream is still in reset must still time out.
  reg [31:0] ar_wait_count;
  reg [31:0] hold_addr_q;
  reg [7:0] hold_id_q;
  reg [3:0] hold_len_q;
  reg hold_valid;

  // ------------------------------------------------------------- producer
  wire [31:0] pending = prod_seq - cons_seq;
  wire prod_parity = prod_seq[0];
  wire slot_published = slot_pub[prod_parity];
  wire read_holds_slot = read_active && (read_parity_q == prod_parity);
  // A published slot is never rewritten.  A slot whose return has just been
  // acknowledged also stays intact until any in-flight read on it finishes.
  wire slot_free = (fill_frames != 0) || (!slot_published && !read_holds_slot);
  assign stream_ready = stream_on && enabled && !frame_error && slot_free;

  wire take_beat = stream_valid && stream_ready;
  wire capture_last = (fill_beat == LAST_BEAT);
  wire frame_good = (&stream_keep) && (stream_last == capture_last);
  wire frame_done = take_beat && capture_last && frame_good;
  wire frame_drop = take_beat && !frame_good;
  wire full_publish = frame_done && (fill_frames == LAST_FRAME);

  reg [31:0] idle_count;
  reg [31:0] age_count;
  wire idle_publish = stream_on && enabled && !frame_error && (fill_frames != 0) &&
                      (fill_beat == 0) && !take_beat &&
                      (IDLE_LIMIT != 0) && (idle_count >= IDLE_LIMIT - 1);
  wire age_expired = (MAX_AGE_LIMIT != 0) && (age_count >= MAX_AGE_LIMIT - 1);
  wire age_publish_done = (fill_frames != 0) && frame_done && age_expired;
  wire age_publish_boundary = stream_on && enabled && !frame_error &&
                              (fill_frames != 0) && (fill_beat == 0) &&
                              !take_beat && age_expired;
  wire publish_with_new_frame = full_publish || age_publish_done;
  wire do_publish = publish_with_new_frame || idle_publish || age_publish_boundary;

  (* ram_style = "ultra" *) reg [AXIS_DATA_WIDTH-1:0] slot_mem [0:MEM_BEATS-1];
  // Slot base + one header beat is the first frame byte; reads use the exact
  // inverse mapping below.
  wire [31:0] wr_beat_index = (prod_parity ? SLOT_BEATS : 0) + 32'd1 +
                              ({16'b0, fill_frames} * FRAME_BEATS) + {27'b0, fill_beat};
  wire [MEM_AW-1:0] wr_index = wr_beat_index[MEM_AW-1:0];
  always @(posedge clk) begin
    if (take_beat)
      slot_mem[wr_index] <= stream_data;
  end

  // --------------------------------------------------------- read decode
  // req_slot_off is a byte offset; the memory is indexed in 32-byte beats, so
  // the low five bits are discarded (and must be zero for a legal burst).
  wire [31:0] req_offset = s_araddr - APERTURE;
  wire req_in_ring = (s_araddr >= APERTURE) && (req_offset < RING_BYTES);
  wire [31:0] req_slot_sel = req_offset / SLOT_STRIDE_BYTES;
  wire [31:0] req_slot_off = req_offset - req_slot_sel * SLOT_STRIDE_BYTES;
  wire [SLOT_AW-1:0] req_beat = req_slot_off[SLOT_AW+4:5];
  wire [4:0] req_beats = {1'b0, s_arlen} + 5'd1;
  wire [32:0] req_span = {28'b0, req_beats} << s_arsize;
  wire [32:0] req_end = {1'b0, s_araddr} + req_span;
  wire [32:0] req_slot_end = {1'b0, APERTURE} +
                             (({1'b0, req_slot_sel} + 33'd1) * SLOT_STRIDE_BYTES);
  wire req_in_slot = (req_slot_sel < 2) && (req_end <= req_slot_end);
  wire req_legal = req_in_ring && (s_arsize == 3'd5) && (s_arburst == 2'b01) &&
                   (req_slot_off[4:0] == 5'd0) && req_in_slot;
  wire req_needs_pub = req_legal && (32'(req_beat) < PAYLOAD_BEATS);

  // Gate req_pub with stream_on so a new AR on the exact cycle stream_rstn
  // drops cannot return OKAY with stale data before slot_pub clears.
  wire req_pub = stream_on && req_legal && slot_pub[req_slot_sel[0]] &&
                 (slot_frames[req_slot_sel[0]] != 0);
  wire req_immediate = !req_legal || !req_needs_pub;
  wire req_wait = req_legal && req_needs_pub && !req_pub;
  wire ar_changed = (hold_addr_q != s_araddr) || (hold_id_q != s_arid) ||
                    (hold_len_q != s_arlen);
  wire req_timeout = req_wait &&
                     ((TIMEOUT_LIMIT == 0) ||
                      (hold_valid && !ar_changed && (ar_wait_count >= TIMEOUT_LIMIT - 1)));
  wire read_accept = req_immediate || req_pub || req_timeout;
  // Padding-region reads while stream_on is low are rejected uniformly across
  // all beats instead of returning OKAY on beat 0 and SLVERR on later beats.
  wire req_force_error = !req_legal || (req_wait && req_timeout) ||
                         (!stream_on && !req_needs_pub);

  wire [15:0] req_slot_frames = req_slot_sel[0] ? slot_frames[1] : slot_frames[0];
  wire [31:0] req_ceiling = req_pub ? ({16'b0, req_slot_frames} * FRAME_BEATS + 32'd1)
                                    : 32'd0;
  wire [AXIS_DATA_WIDTH-1:0] req_header = {160'b0, 16'b0, req_slot_frames,
                                           slot_seq[req_slot_sel[0]], HEADER_MAGIC};

  wire ar_hold = s_arvalid && !s_arready && !read_active;
  wire ar_take = s_arvalid && s_arready;

  // ---------------------------------------------------------- read response
  wire r_fire = read_active && s_rready;
  wire [AXIS_DATA_WIDTH-1:0] read_data =
      read_error ? {AXIS_DATA_WIDTH{1'b0}} :
      (read_beat_q == 0) ? read_header_q :
      (32'(read_beat_q) < read_ceiling_q) ? mem_data_q :
      {AXIS_DATA_WIDTH{1'b0}};

  // Synchronous RAM with a combinational read enable/address.  The enable is
  // asserted in the cycle *before* the beat edge (AR handshake for the first
  // beat, R handshake for every following beat), so mem_data_q already holds
  // the next beat when RVALID rises.
  wire first_is_data = ar_take && !req_force_error && (req_beat != 0) &&
                       (32'(req_beat) < req_ceiling);
  wire next_is_data = !read_error && (read_remaining != 0) &&
                      (read_beat_q != {SLOT_AW{1'b1}}) &&
                      (32'(read_beat_q + 1'b1) < read_ceiling_q);
  wire ram_re = first_is_data || (r_fire && next_is_data);
  wire [MEM_AW-1:0] ram_addr = first_is_data
      ? ((req_slot_sel[0] ? SLOT_BASE_MEM : {MEM_AW{1'b0}}) + req_beat)
      : ((read_parity_q ? SLOT_BASE_MEM : {MEM_AW{1'b0}}) + read_beat_q + 1'b1);

  assign s_arready = rstn && !read_active && read_accept;
  assign s_rvalid = read_active;
  assign s_rid = read_id;
  assign s_rdata = read_data;
  assign s_rresp = read_error ? AXI_RESP_SLVERR : AXI_RESP_OKAY;
  assign s_rlast = read_active && (read_remaining == 0);

  always @(posedge clk) begin
    if (ram_re)
      mem_data_q <= slot_mem[ram_addr];
  end

  // -------------------------------------------------------------- registers
  wire control_wr = cfg_wr_en && (cfg_wr_addr == 16'h1204);
  wire feature_wr = cfg_wr_en && (cfg_wr_addr == 16'h1238);
  wire enable_req = control_wr && cfg_wdata[0] && stream_on;
  wire disable_req = control_wr && (cfg_wdata[3] || (cfg_wdata == 32'd0));
  wire clear_error = control_wr && cfg_wdata[2];
  wire consume_wr = cfg_wr_en && (cfg_wr_addr == 16'h123c) && stream_on;
  wire consume_ok = consume_wr && (pending != 0) && (cfg_wdata == cons_seq) &&
                    slot_pub[cons_seq[0]] && (slot_seq[cons_seq[0]] == cons_seq);

  always @(posedge clk or negedge rstn) begin
    if (!rstn) begin
      prod_seq <= 0;
      cons_seq <= 0;
      fill_frames <= 0;
      fill_beat <= 0;
      slot_pub <= 0;
      slot_seq[0] <= 0;
      slot_seq[1] <= 0;
      slot_frames[0] <= 0;
      slot_frames[1] <= 0;
      enabled <= 1'b0;
      frame_error <= 1'b0;
      protocol_error <= 1'b0;
      idle_count <= 0;
      age_count <= 0;
      ar_count <= 0;
      ctrl_count <= 0;
      ctrl_data <= 0;
      bad_seq <= 0;
      bad_seq_valid <= 1'b0;
      bad_count <= 0;
    end else if (!stream_on) begin
      // A CPU reset restarts the trace: drop every slot and sequence, require
      // a fresh ENABLE.  The AR timeout counters are deliberately not here.
      prod_seq <= 0;
      cons_seq <= 0;
      fill_frames <= 0;
      fill_beat <= 0;
      slot_pub <= 0;
      slot_seq[0] <= 0;
      slot_seq[1] <= 0;
      slot_frames[0] <= 0;
      slot_frames[1] <= 0;
      enabled <= 1'b0;
      frame_error <= 1'b0;
      protocol_error <= 1'b0;
      idle_count <= 0;
      age_count <= 0;
      ar_count <= 0;
      ctrl_count <= 0;
      ctrl_data <= 0;
      bad_seq <= 0;
      bad_seq_valid <= 1'b0;
      bad_count <= 0;
    end else begin
      if (enable_req)
        enabled <= 1'b1;
      if (disable_req)
        enabled <= 1'b0;
      if (clear_error) begin
        // Note: ParallelZ16's codec_error output stays latched until
        // stream_rstn drops, so codec framing errors require a stream reset.
        frame_error <= 1'b0;
        protocol_error <= 1'b0;
      end
      if (feature_wr)
        protocol_error <= 1'b1;

      if (take_beat) begin
        if (capture_last)
          fill_beat <= 0;
        else
          fill_beat <= fill_beat + 1'b1;
      end
      if (frame_done)
        fill_frames <= fill_frames + 1'b1;
      if (frame_drop || codec_error) begin
        frame_error <= 1'b1;
        fill_beat <= 0;
      end

      if (do_publish) begin
        slot_pub[prod_parity] <= 1'b1;
        slot_seq[prod_parity] <= prod_seq;
        slot_frames[prod_parity] <= publish_with_new_frame ? (fill_frames + 1'b1)
                                                           : fill_frames;
        prod_seq <= prod_seq + 1'b1;
        fill_frames <= 0;
        fill_beat <= 0;
        idle_count <= 0;
        age_count <= 0;
      end else begin
        if (frame_done) begin
          idle_count <= 0;
        end else if (enabled && !frame_error && !take_beat && (fill_beat == 0) &&
                     (fill_frames != 0)) begin
          if (idle_count != 32'hffff_ffff)
            idle_count <= idle_count + 1'b1;
        end
        if (enabled && !frame_error && (fill_frames != 0)) begin
          if (age_count != 32'hffff_ffff)
            age_count <= age_count + 1'b1;
        end else if (fill_frames == 0) begin
          age_count <= 0;
        end
      end

      if (consume_wr) begin
        ctrl_count <= ctrl_count + 1'b1;
        ctrl_data <= cfg_wdata;
        if (consume_ok) begin
          slot_pub[cons_seq[0]] <= 1'b0;
          cons_seq <= cons_seq + 1'b1;
        end else begin
          if (!bad_seq_valid) begin
            bad_seq_valid <= 1'b1;
            bad_seq <= cfg_wdata;
          end
          bad_count <= bad_count + 1'b1;
        end
      end

      if (ar_take) begin
        ar_count <= ar_count + 1'b1;
        if (!req_legal)
          protocol_error <= 1'b1;
      end
    end
  end

  // AR framing and read-side diagnostics are independent of stream_rstn.  A
  // read presented while the stream is in reset must time out and return a
  // complete SLVERR burst rather than waiting forever.
  always @(posedge clk or negedge rstn) begin
    if (!rstn) begin
      ar_wait_count <= 0;
      hold_addr_q <= 0;
      hold_id_q <= 0;
      hold_len_q <= 0;
      hold_valid <= 1'b0;
      blocked_cycles <= 0;
      wait_cycles <= 0;
    end else begin
      if (ar_hold) begin
        if (blocked_cycles != 32'hffff_ffff)
          blocked_cycles <= blocked_cycles + 1'b1;
        if (!hold_valid || ar_changed) begin
          ar_wait_count <= 1;
          hold_valid <= 1'b1;
          hold_addr_q <= s_araddr;
          hold_id_q <= s_arid;
          hold_len_q <= s_arlen;
        end else if (ar_wait_count != 32'hffff_ffff) begin
          ar_wait_count <= ar_wait_count + 1'b1;
        end
      end else if (ar_take || !s_arvalid) begin
        ar_wait_count <= 0;
        hold_valid <= 1'b0;
      end

      if (read_active && !s_rready) begin
        if (wait_cycles != 32'hffff_ffff)
          wait_cycles <= wait_cycles + 1'b1;
      end
    end
  end

  // Response state is clocked by fabric reset only.  A stream reset while a
  // burst is active marks the *next* beat SLVERR, but never changes the beat
  // currently held with RVALID && !RREADY.
  always @(posedge clk or negedge rstn) begin
    if (!rstn) begin
      read_active <= 1'b0;
      read_id <= 0;
      read_parity_q <= 1'b0;
      read_beat_q <= 0;
      read_ceiling_q <= 0;
      read_header_q <= 0;
      read_error <= 1'b0;
      read_remaining <= 0;
      abort_q <= 1'b0;
    end else begin
      if (!stream_on)
        abort_q <= 1'b1;

      if (ar_take) begin
        read_active <= 1'b1;
        read_id <= s_arid;
        read_parity_q <= req_slot_sel[0];
        read_beat_q <= req_beat;
        read_ceiling_q <= req_ceiling;
        read_header_q <= req_header;
        read_error <= req_force_error;
        read_remaining <= req_beats - 1'b1;
        abort_q <= !stream_on;
      end else if (read_active && s_rready) begin
        if (abort_q || !stream_on)
          read_error <= 1'b1;
        if (read_remaining == 0) begin
          read_active <= 1'b0;
        end else begin
          read_beat_q <= read_beat_q + 1'b1;
          read_remaining <= read_remaining - 1'b1;
        end
      end
    end
  end

  // ------------------------------------------------------------ config window
  wire [31:0] status_word = {
      1'b1,               // 31 present
      frame_error,        // 30
      protocol_error,     // 29
      21'b0,              // 28:8
      enabled,            // 7
      s_tvalid,           // 6
      (pending != 0),     // 5
      read_active,        // 4
      4'b0                // 3:0
  };

  always @(posedge clk) begin
    cfg_rdata_vld <= cfg_rd_en;
    case (cfg_rd_addr)
      16'h1200: cfg_rdata <= status_word;
      16'h1204: cfg_rdata <= {30'b0, enabled, 1'b0};
      16'h1208: cfg_rdata <= ID_MAGIC;
      16'h120c: cfg_rdata <= GEOMETRY_WORD;
      16'h1210: cfg_rdata <= APERTURE;
      16'h1214: cfg_rdata <= RING_BYTES;
      16'h1218: cfg_rdata <= slot_pub[0] ? slot_seq[0] : 32'hffff_ffff;
      16'h121c: cfg_rdata <= slot_pub[1] ? slot_seq[1] : 32'hffff_ffff;
      16'h1220: cfg_rdata <= ar_count;
      16'h1224: cfg_rdata <= ctrl_count;
      16'h1228: cfg_rdata <= ctrl_data;
      16'h122c: cfg_rdata <= bad_seq;
      16'h1230: cfg_rdata <= {31'b0, bad_seq_valid};
      16'h1234: cfg_rdata <= bad_count;
      16'h1238: cfg_rdata <= FEATURE_WORD;
      16'h123c: cfg_rdata <= pending;
      // Contiguous 4-word diagnostic snapshot: {status, pending, cons_seq, prod_seq}.
      16'h1248: cfg_rdata <= status_word;
      16'h124c: cfg_rdata <= pending;
      16'h1250: cfg_rdata <= cons_seq;
      16'h1254: cfg_rdata <= prod_seq;
      16'h1258: cfg_rdata <= blocked_cycles;
      16'h125c: cfg_rdata <= wait_cycles;
      default:  cfg_rdata <= 32'b0;
    endcase
  end
endmodule
