`timescale 1ns/1ps

// Zero-mask halfword (Z16) compressor for the GBus C2H DiffTest stream.
//
// Each incoming 256-bit AXIS beat is split into 16 x 16-bit halfwords and
// encoded as a 16-bit non-zero bitmap followed by only the non-zero halfwords.
// Encoded 16-bit words are packed continuously across input beats into fixed
// 17-beat (544-byte) output frames:
//   beat 0     : {224'b0, version=8'd2, 7'b0, frame_words[8:0], seq[7:0]}
//   beats 1..16: up to 256 packed 16-bit words (little-endian), zero-padded
//
// Partial frames flush automatically after IDLE_CYCLES idle cycles so low-rate
// or tail DiffTest traffic is never stranded.  Input frames must be 24 beats
// (768 bytes) with full tkeep; framing errors latch input_error until reset.
module uvhs_gbus_z16 #(
    parameter integer IDLE_CYCLES = 200000
) (
    input  wire         clk,
    input  wire         rstn,
    input  wire [255:0] s_data,
    input  wire [31:0]  s_keep,
    input  wire         s_last,
    input  wire         s_valid,
    output wire         s_ready,
    output wire [255:0] m_data,
    output wire         m_last,
    output wire         m_valid,
    input  wire         m_ready,
    output wire         input_error
);
  localparam [17:0] IDLE_LAST = 18'(IDLE_CYCLES - 1);

  reg [255:0] shift;
  reg [15:0]  mask;
  reg         left;
  reg         emit_mask;
  reg [4:0]   in_beat;
  reg         error;

  reg [255:0] payload [0:15];
  reg [255:0] line;
  reg [7:0]   words;
  reg [8:0]   frame_words;
  reg         sending;
  reg [4:0]   out_beat;
  reg [7:0]   seq;
  reg [17:0]  idle;

  // Compact the 16 halfwords of `shift` according to `mask` in parallel.
  reg [3:0]   rank [0:15];
  reg [4:0]   nz_count;
  reg [255:0] packed_data;
  integer i, j;
  always @(*) begin
    nz_count = 5'd0;
    for (i = 0; i < 16; i = i + 1) begin
      rank[i]  = nz_count[3:0];
      nz_count = nz_count + {4'd0, mask[i]};
    end
    packed_data = 256'd0;
    for (j = 0; j < 16; j = j + 1) begin
      for (i = j; i < 16; i = i + 1) begin
        if (mask[i] && (rank[i] == j[3:0]))
          packed_data[j*16 +: 16] = shift[i*16 +: 16];
      end
    end
  end

  wire [4:0]   add_words  = emit_mask ? 5'd1 : nz_count;
  wire [8:0]   total      = {1'b0, words} + {4'd0, add_words};
  wire [255:0] src_data   = emit_mask ? {240'd0, mask} : packed_data;
  wire [511:0] shifted    = {256'd0, src_data} << {words[3:0], 4'd0};

  wire s_ready_w  = rstn && !error && !sending && !emit_mask && !left;
  wire m_valid_w  = rstn && sending && !error;
  wire m_last_w   = m_valid_w && (out_beat == 5'd16);
  wire s_fire     = s_valid && s_ready_w;
  wire m_fire     = m_valid_w && m_ready;
  wire m_done     = m_fire && m_last_w;

  wire scanning   = !sending && (emit_mask || left);
  wire idle_wait  = !sending && !emit_mask && !left && (words != 8'd0) && !s_valid;
  wire idle_flush = idle_wait && (idle == IDLE_LAST);
  wire store_line = scanning && (total[8:4] != {1'b0, words[7:4]});

  wire [4:0] used_lines = 5'((frame_words + 9'd15) >> 4);

  integer k;
  always @(posedge clk) begin
    if (s_fire) begin
      shift <= s_data;
      for (k = 0; k < 16; k = k + 1)
        mask[k] <= |s_data[k*16 +: 16];
    end else if (scanning && !emit_mask) begin
      shift <= 256'd0;
      mask  <= 16'd0;
    end

    if (store_line || (idle_flush && (words[3:0] != 4'd0)))
      payload[words[7:4]] <= (store_line ? shifted[255:0] : 256'd0) | line;

    if (!rstn) begin
      left        <= 1'b0;
      emit_mask   <= 1'b0;
      in_beat     <= 5'd0;
      error       <= 1'b0;
      line        <= 256'd0;
      words       <= 8'd0;
      frame_words <= 9'd0;
      sending     <= 1'b0;
      out_beat    <= 5'd0;
      seq         <= 8'd0;
      idle        <= 18'd0;
    end else begin
      if (s_fire) begin
        left      <= 1'b1;
        emit_mask <= 1'b1;
        in_beat   <= (in_beat == 5'd23) ? 5'd0 : (in_beat + 5'd1);
        if ((s_last != (in_beat == 5'd23)) || (s_keep != 32'hffff_ffff))
          error <= 1'b1;
      end else if (scanning) begin
        if (emit_mask)
          emit_mask <= 1'b0;
        else
          left <= 1'b0;

        line  <= store_line ? shifted[511:256] : (shifted[255:0] | line);
        words <= total[7:0];
        if (total[8]) begin
          frame_words <= 9'd256;
          sending     <= 1'b1;
        end
      end else if (idle_flush) begin
        line        <= 256'd0;
        words       <= 8'd0;
        frame_words <= {1'b0, words};
        sending     <= 1'b1;
      end

      if (m_fire)
        out_beat <= m_last_w ? 5'd0 : (out_beat + 5'd1);
      if (m_done) begin
        sending <= 1'b0;
        seq     <= seq + 8'd1;
      end

      idle <= (idle_wait && !idle_flush) ? (idle + 18'd1) : 18'd0;
    end
  end

  assign s_ready = s_ready_w;
  assign m_valid = m_valid_w;
  assign m_last  = m_last_w;
  assign m_data  = (out_beat == 5'd0)
      ? {224'd0, 8'd2, 7'd0, frame_words, seq}
      : ((out_beat <= used_lines) ? payload[out_beat[3:0] - 4'd1] : 256'd0);
  assign input_error = error;
endmodule
