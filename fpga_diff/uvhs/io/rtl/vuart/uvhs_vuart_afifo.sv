`timescale 1ns/1ps

// Dual-clock Gray-pointer BRAM FIFO with exact occupancy/free counts for
// UVHS virtual UART CDC (inter_soc_clk <-> ref_clk_i).
// Synthesizable in Vivado and UVHS uvsyn (infers block RAM, no XPM dependency).
module uvhs_vuart_afifo #(
    parameter integer WIDTH      = 8,
    parameter integer ADDR_WIDTH = 13
) (
    input  wire              s_clk,
    input  wire              s_rstn,
    input  wire [WIDTH-1:0]  s_data,
    input  wire              s_valid,
    output wire              s_ready,
    output wire              s_empty,
    output wire [15:0]       s_free,

    input  wire              m_clk,
    input  wire              m_rstn,
    output wire [WIDTH-1:0]  m_data,
    output wire              m_valid,
    input  wire              m_ready,
    output wire [15:0]       m_count
);
  localparam integer PTR_WIDTH = ADDR_WIDTH + 1;
  localparam integer DEPTH     = 1 << ADDR_WIDTH;

  function automatic [PTR_WIDTH-1:0] bin2gray(input [PTR_WIDTH-1:0] b);
    bin2gray = (b >> 1) ^ b;
  endfunction

  function automatic [PTR_WIDTH-1:0] gray2bin(input [PTR_WIDTH-1:0] g);
    integer idx;
    begin
      gray2bin[PTR_WIDTH-1] = g[PTR_WIDTH-1];
      for (idx = PTR_WIDTH - 2; idx >= 0; idx = idx - 1) begin
        gray2bin[idx] = gray2bin[idx + 1] ^ g[idx];
      end
    end
  endfunction

  (* ram_style = "block" *) reg [WIDTH-1:0] mem [0:DEPTH-1];

  // Write domain registers (s_clk)
  reg [PTR_WIDTH-1:0] wbin;
  reg [PTR_WIDTH-1:0] wgray;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [PTR_WIDTH-1:0] rgray_wsync1;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [PTR_WIDTH-1:0] rgray_wsync2;

  // Read domain registers (m_clk)
  reg [PTR_WIDTH-1:0] rbin;
  reg [PTR_WIDTH-1:0] rgray;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [PTR_WIDTH-1:0] wgray_rsync1;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [PTR_WIDTH-1:0] wgray_rsync2;
  reg [WIDTH-1:0]     out_data;
  reg                 out_valid;

  // Write-side status
  wire [PTR_WIDTH-1:0] full_compare = {
      ~rgray_wsync2[PTR_WIDTH-1:PTR_WIDTH-2],
      rgray_wsync2[PTR_WIDTH-3:0]
  };
  wire full = (wgray == full_compare);
  wire [PTR_WIDTH-1:0] rbin_wsync = gray2bin(rgray_wsync2);
  wire [PTR_WIDTH-1:0] used_wsync = wbin - rbin_wsync;
  wire [15:0]          used_w16   = {{(16-PTR_WIDTH){1'b0}}, used_wsync};
  wire [15:0]          depth_u16  = DEPTH[15:0];

  assign s_ready = !full;
  assign s_empty = (wgray == rgray_wsync2);
  assign s_free  = (used_w16 >= depth_u16) ? 16'd0 : (depth_u16 - used_w16);

  wire [PTR_WIDTH-1:0] wbin_next  = wbin + {{(PTR_WIDTH-1){1'b0}}, 1'b1};
  wire [PTR_WIDTH-1:0] wgray_next = bin2gray(wbin_next);

  always @(posedge s_clk) begin
    if (s_valid && s_ready) begin
      mem[wbin[ADDR_WIDTH-1:0]] <= s_data;
    end
  end

  always @(posedge s_clk or negedge s_rstn) begin
    if (!s_rstn) begin
      wbin         <= {PTR_WIDTH{1'b0}};
      wgray        <= {PTR_WIDTH{1'b0}};
      rgray_wsync1 <= {PTR_WIDTH{1'b0}};
      rgray_wsync2 <= {PTR_WIDTH{1'b0}};
    end else begin
      rgray_wsync1 <= rgray;
      rgray_wsync2 <= rgray_wsync1;
      if (s_valid && s_ready) begin
        wbin  <= wbin_next;
        wgray <= wgray_next;
      end
    end
  end

  // Read-side status & FWFT output stage
  wire                 fifo_not_empty = (rgray != wgray_rsync2);
  wire [PTR_WIDTH-1:0] rbin_next      = rbin + {{(PTR_WIDTH-1){1'b0}}, 1'b1};
  wire [PTR_WIDTH-1:0] rgray_next     = bin2gray(rbin_next);
  wire [PTR_WIDTH-1:0] wbin_rsync     = gray2bin(wgray_rsync2);
  wire [PTR_WIDTH-1:0] fifo_entries   = wbin_rsync - rbin;
  wire [15:0]          total_entries  = {{(16-PTR_WIDTH){1'b0}}, fifo_entries} + {15'b0, out_valid};

  assign m_data  = out_data;
  assign m_valid = out_valid;
  // Report exact unsaturated occupancy (0..DEPTH+1 including FWFT output stage)
  // so internal snapshot clears drain every entry; callers clamp STATUS fields.
  assign m_count = total_entries;

  always @(posedge m_clk) begin
    if (!out_valid || m_ready) begin
      if (fifo_not_empty) begin
        out_data <= mem[rbin[ADDR_WIDTH-1:0]];
      end
    end
  end

  always @(posedge m_clk or negedge m_rstn) begin
    if (!m_rstn) begin
      rbin         <= {PTR_WIDTH{1'b0}};
      rgray        <= {PTR_WIDTH{1'b0}};
      wgray_rsync1 <= {PTR_WIDTH{1'b0}};
      wgray_rsync2 <= {PTR_WIDTH{1'b0}};
      out_valid    <= 1'b0;
    end else begin
      wgray_rsync1 <= wgray;
      wgray_rsync2 <= wgray_rsync1;
      if (!out_valid || m_ready) begin
        if (fifo_not_empty) begin
          rbin      <= rbin_next;
          rgray     <= rgray_next;
          out_valid <= 1'b1;
        end else begin
          out_valid <= 1'b0;
        end
      end
    end
  end
endmodule
