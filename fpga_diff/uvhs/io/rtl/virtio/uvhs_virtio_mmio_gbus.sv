`timescale 1ns/1ps

// VirtIO-MMIO v2 GBus CSR Proxy.
//
// Bridges 64-bit AXI4 MMIO accesses from CPU (cpu_clk = inter_soc_clk, may be
// clock-gated by DiffTest) across a 2-FF toggle CDC handshake to an always-on
// generalBD CSR window (gbus_clk = ref_clk_i, gbus_rstn = io_gbus_rstn).
//
// Key guarantees:
// - 64-bit AXI4 lane steering (addr[2] selects lower/upper 32-bit lane on
//   <=32-bit accesses; reads replicate {rdata32, rdata32}).
// - Sequential 32-bit splitting for 64-bit (size==3) and multi-beat AXI4 bursts.
// - Zero-strobe write suppression for BOTH 32-bit and 64-bit writes so empty
//   writes never trigger register side effects (e.g. Status=0 reset).
// - Slot count bounded by NUM_SLOTS (default 6, matching BOOM PLIC IRQs [63:58]);
//   out-of-range slots return 0 immediately and IRQ_SET masks [7:NUM_SLOTS].
// - Separate gbus_rstn (sys_rstn & rstn_sw4) vs cpu_rstn_gbus (cpu_rstn_io
//   synced to ref_clk_i): CPU reset auto-clears req_pending, irq_level, and
//   CDC toggle state while keeping host CSRs responsive.
// - AXI liveness under soft_reset / enable=0 / timeout: if soft_reset=1 or
//   enable=0 or watchdog timeout fires while a CPU MMIO transaction is active,
//   the GBus side STILL toggles completion back (rdata=0, OKAY) so the CPU AXI
//   bus can never be stranded.
// - Immutable RDATA capture on valid VIO_RESP_COMMIT with strict req_seq check.
// - Atomic single-beat byte-masked 64-bit coherent write CSRs (0x5030..0x503C)
//   eliminating host 32-byte RMW races on unaligned/sub-32B DMA writes:
//     0x30 VIO_SWRITE_ADDR    (RW): 8-byte-aligned 32-bit GPA ({addr[31:3], 3'b0})
//     0x34 VIO_SWRITE_DATA_LO (RW): wdata[31:0]
//     0x38 VIO_SWRITE_DATA_HI (RW): wdata[63:32]
//     0x3C VIO_SWRITE_CTRL    (RW): write {16'b0, req_seq[3:0], 3'b0, go, wstrb[7:0]} to launch;
//                                   read  {16'b0, done_seq[3:0], bresp[1:0], busy, done, wstrb[7:0]}
module uvhs_virtio_mmio_gbus #(
    parameter integer ADDR_WIDTH     = 31,
    parameter integer DATA_WIDTH     = 64,
    parameter integer ID_WIDTH       = 2,
    parameter integer NUM_SLOTS      = 6,
    parameter [31:0]  TIMEOUT_CYCLES = 32'd25000000,
    parameter [31:0]  DMA_BASE        = 32'h0000_0000,
    parameter integer DMA_ADDR_WIDTH  = 32,
    parameter [7:0]   DMA_WIN_DEFAULT = 8'h08
) (
    // CPU domain (inter_soc_clk, inter_soc_sync_rstn)
    input  wire                    cpu_clk,
    input  wire                    cpu_rstn,

    input  wire [ID_WIDTH-1:0]     s_axi_awid,
    input  wire [ADDR_WIDTH-1:0]   s_axi_awaddr,
    input  wire [7:0]              s_axi_awlen,
    input  wire [2:0]              s_axi_awsize,
    input  wire [1:0]              s_axi_awburst,
    input  wire                    s_axi_awlock,
    input  wire [3:0]              s_axi_awcache,
    input  wire [2:0]              s_axi_awprot,
    input  wire [3:0]              s_axi_awqos,
    input  wire                    s_axi_awvalid,
    output wire                    s_axi_awready,
    input  wire [DATA_WIDTH-1:0]   s_axi_wdata,
    input  wire [DATA_WIDTH/8-1:0] s_axi_wstrb,
    input  wire                    s_axi_wlast,
    input  wire                    s_axi_wvalid,
    output wire                    s_axi_wready,
    output wire [ID_WIDTH-1:0]     s_axi_bid,
    output wire [1:0]              s_axi_bresp,
    output wire                    s_axi_bvalid,
    input  wire                    s_axi_bready,
    input  wire [ID_WIDTH-1:0]     s_axi_arid,
    input  wire [ADDR_WIDTH-1:0]   s_axi_araddr,
    input  wire [7:0]              s_axi_arlen,
    input  wire [2:0]              s_axi_arsize,
    input  wire [1:0]              s_axi_arburst,
    input  wire                    s_axi_arlock,
    input  wire [3:0]              s_axi_arcache,
    input  wire [2:0]              s_axi_arprot,
    input  wire [3:0]              s_axi_arqos,
    input  wire                    s_axi_arvalid,
    output wire                    s_axi_arready,
    output wire [ID_WIDTH-1:0]     s_axi_rid,
    output wire [DATA_WIDTH-1:0]   s_axi_rdata,
    output wire [1:0]              s_axi_rresp,
    output wire                    s_axi_rlast,
    output wire                    s_axi_rvalid,
    input  wire                    s_axi_rready,

    output wire [7:0]              virtio_irq,

    // GBus host control domain (ref_clk_i, io_gbus_rstn)
    input  wire                    gbus_clk,
    input  wire                    gbus_rstn,
    input  wire                    cpu_rstn_gbus,

    input  wire                    csr_wr_en,
    input  wire [7:0]              csr_wr_addr,
    input  wire [31:0]             csr_wdata,
    input  wire                    csr_rd_en,
    input  wire [7:0]              csr_rd_addr,
    output reg  [31:0]             csr_rdata,
    output reg                     csr_rdata_vld,

    // Sideband single-beat coherent 64-bit byte-masked write -> uvhs_gbus_dma_bridge
    output wire                    swrite_req_valid,
    input  wire                    swrite_req_ready,
    output wire [31:0]             swrite_req_addr,
    output wire [63:0]             swrite_req_wdata,
    output wire [7:0]              swrite_req_wstrb,
    input  wire                    swrite_resp_valid,
    input  wire [1:0]              swrite_resp_bresp,
    input  wire                    dma_bridge_quiescent,
    // High only when CPU is out of reset AND host has armed the current CPU
    // epoch (preserved across independent gbus_rstn, cleared immediately by
    // any CPU reset so stale pre-reset DMA cannot enter a new CPU epoch).
    output wire                    dma_cpu_epoch_ok,
    // 256 MiB bank selector (CSR 0x5040 VIO_DMA_WIN[7:0], default 0x08 ->
    // 0x8000_0000..0x8FFF_FFFF) prepended onto 28-bit uvw_general_bus M00
    // offsets inside uvhs_gbus_dma_bridge.
    output wire [7:0]              dma_win_hi
);
  localparam [7:0] SLOT_IRQ_MASK = (NUM_SLOTS >= 8) ? 8'hFF
                                                    : ((8'h01 << NUM_SLOTS) - 8'h01);

  // =========================================================================
  // Cross-domain 4-state Gray reset-coordinated 4-phase level-valid / level-ack CDC:
  // - Idle invariant: cpu_req_vld == 0 in C_IDLE -> zero idle replay.
  // - Mutual Gray reset handshake (g_phase[1:0] <-> cpu_run_reg):
  //     g_phase cycles 1-bit Gray: G_RST_WAIT_CPU0(00) -> G_RST_WAIT_CPU1(10)
  //       -> G_ONLINE(11) -> G_OFFLINE(01) -> G_RST_WAIT_CPU0(00).
  //     cpu_run_g1/g2 reset to 1'b1 on !gbus_rstn / !cpu_rstn_gbus, and
  //     g_phase_s1/s2/s3 reset to 2'b11 on !cpu_rstn, so NEITHER domain can
  //     self-acknowledge reset or return online behind a clock-gated peer!
  // - Explicit host resynchronization barrier (host_resync_req on VIO_STATUS[6],
  //   cleared only by VIO_CTRL.resync_ack=1 when g_phase==G_ONLINE && cpu_rstn_gbus):
  //   unconditionally rejects any stale pre-reset VIO_RESP_COMMIT across arbitrary
  //   CPU/GBus reset sequences, paired with a full 16-bit req_seq (1..65535) that
  //   advances ONLY on host-serviced G_PENDING captures (never on slot-6 reads).
  // - gbus_resp_rdata is NOT asynchronously cleared by !gbus_rstn, so an
  //   already-synchronized ack_lvl_s2==1 on cpu_clk always captures exact data.
  // =========================================================================
  localparam [1:0] G_RST_WAIT_CPU0 = 2'b00;
  localparam [1:0] G_RST_WAIT_CPU1 = 2'b10;
  localparam [1:0] G_ONLINE        = 2'b11;
  localparam [1:0] G_OFFLINE       = 2'b01;

  localparam [1:0] CL_WAIT_G_ACK   = 2'd0;
  localparam [1:0] CL_WAIT_G_RUN   = 2'd1;
  localparam [1:0] CL_RUN          = 2'd2;

  reg        cpu_run_reg;
  reg        cpu_epoch_armed; // Cleared ONLY by !cpu_rstn (preserved across !gbus_rstn!)
  reg        cpu_req_vld;
  reg        cpu_req_is_write;
  reg [15:0] cpu_req_addr;   // {slot[3:0], reg_offset[11:2], 2'b00}
  reg [3:0]  cpu_req_wstrb;
  reg [31:0] cpu_req_wdata;

  reg [1:0]  g_phase;
  reg        gbus_ack_lvl;
  reg        host_arm_req;    // Pulses high on resync_ack to arm cpu_epoch_armed
  reg [31:0] gbus_resp_rdata;
  reg [7:0]  gbus_irq_level;

  // =========================================================================
  // CPU-domain (inter_soc_clk) AXI4 slave FSM + 64-bit lane steering/splitting
  // =========================================================================
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg       ack_lvl_s1, ack_lvl_s2;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg       host_arm_s1, host_arm_s2;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [1:0] g_phase_s1, g_phase_s2;
  reg [1:0] g_phase_s3;

  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [7:0] irq_s1, irq_s2;
  assign virtio_irq = irq_s2;

  reg [1:0] c_link_state;
  wire g_ack_stable  = (g_phase_s2 == G_RST_WAIT_CPU1) && (g_phase_s3 == G_RST_WAIT_CPU1);
  wire g_run_stable  = (g_phase_s2 == G_ONLINE)        && (g_phase_s3 == G_ONLINE);
  wire c_link_online = (c_link_state == CL_RUN)        && (g_phase_s2 == G_ONLINE);

  localparam [3:0] C_IDLE        = 4'd0;
  localparam [3:0] C_WR_ACCEPT_W = 4'd1;
  localparam [3:0] C_SUB_PREP    = 4'd2;
  localparam [3:0] C_SUB_LAUNCH  = 4'd3;
  localparam [3:0] C_SUB_WAIT    = 4'd4;
  localparam [3:0] C_WR_RESP     = 4'd5;
  localparam [3:0] C_RD_RESP     = 4'd6;

  reg [3:0]          c_state;
  reg                c_aw_ready_r;
  reg                c_ar_ready_r;
  reg                c_last_was_wr;
  reg                c_is_write;
  reg [ID_WIDTH-1:0] c_id;
  reg [15:0]         c_addr;
  reg [7:0]          c_init_len;
  reg [7:0]          c_beats_rem;
  reg [2:0]          c_size;
  reg [1:0]          c_burst;
  reg [63:0]         c_wdata;
  reg [7:0]          c_wstrb;
  reg [63:0]         c_rdata;
  reg [1:0]          c_resp;
  reg                c_sub_idx;      // 0 = first (or only) 32-bit half, 1 = upper half of 64-bit beat
  reg                c_sub_is_64;    // 1 when c_size == 3'd3 (8-byte beat)

  // Strictly registered AXI4 §A3.1.1 READY outputs (zero combinational input->output paths)
  assign s_axi_awready = c_aw_ready_r;
  assign s_axi_arready = c_ar_ready_r;
  assign s_axi_wready  = (c_state == C_WR_ACCEPT_W);

  assign s_axi_bvalid  = (c_state == C_WR_RESP);
  assign s_axi_bid     = c_id;
  assign s_axi_bresp   = c_resp;

  assign s_axi_rvalid  = (c_state == C_RD_RESP);
  assign s_axi_rid     = c_id;
  assign s_axi_rdata   = c_rdata;
  assign s_axi_rresp   = c_resp;
  assign s_axi_rlast   = (c_beats_rem == 8'd0);

  // AXI4 §A3.4.1 burst validation & next-beat address generation (FIXED / INCR / WRAP;
  // RESERVED 2'b11, invalid WRAP length/alignment, or size > 3 return SLVERR cleanly).
  wire        aw_wrap_len_ok = (s_axi_awlen == 8'd1) || (s_axi_awlen == 8'd3) ||
                               (s_axi_awlen == 8'd7) || (s_axi_awlen == 8'd15);
  wire        ar_wrap_len_ok = (s_axi_arlen == 8'd1) || (s_axi_arlen == 8'd3) ||
                               (s_axi_arlen == 8'd7) || (s_axi_arlen == 8'd15);
  wire [15:0] aw_size_mask   = (16'd1 << s_axi_awsize) - 16'd1;
  wire [15:0] ar_size_mask   = (16'd1 << s_axi_arsize) - 16'd1;
  wire        aw_burst_err   = (s_axi_awsize > 3'd3) || (s_axi_awburst == 2'b11) ||
                               ((s_axi_awburst == 2'b10) &&
                                (!aw_wrap_len_ok || ((s_axi_awaddr[15:0] & aw_size_mask) != 16'd0)));
  wire        ar_burst_err   = (s_axi_arsize > 3'd3) || (s_axi_arburst == 2'b11) ||
                               ((s_axi_arburst == 2'b10) &&
                                (!ar_wrap_len_ok || ((s_axi_araddr[15:0] & ar_size_mask) != 16'd0)));

  wire [15:0] c_size_step    = (16'd1 << c_size);
  wire [15:0] c_size_mask    = c_size_step - 16'd1;
  wire [15:0] c_aligned_addr = c_addr & ~c_size_mask;
  wire [15:0] c_incr_addr    = c_aligned_addr + c_size_step;
  wire [15:0] c_wrap_mask    = ({8'd0, c_init_len} << c_size) | c_size_mask;
  wire [15:0] c_wrap_addr    = (c_addr & ~c_wrap_mask) | (c_incr_addr & c_wrap_mask);
  wire [15:0] next_beat_addr = (c_burst == 2'b01) ? c_incr_addr :
                               (c_burst == 2'b10) ? c_wrap_addr : c_addr;

  // Helper wires for current 32-bit sub-request in C_SUB_PREP
  wire        use_hi_lane = c_sub_is_64 ? c_sub_idx : c_addr[2];
  wire [15:0] sub_addr    = c_sub_is_64 ? {c_addr[15:3], c_sub_idx, 2'b00}
                                        : {c_addr[15:2], 2'b00};
  wire [3:0]  sub_wstrb   = use_hi_lane ? c_wstrb[7:4]   : c_wstrb[3:0];
  wire [31:0] sub_wdata   = use_hi_lane ? c_wdata[63:32] : c_wdata[31:0];

  always @(posedge cpu_clk or negedge cpu_rstn) begin
    if (!cpu_rstn) begin
      ack_lvl_s1       <= 1'b0;
      ack_lvl_s2       <= 1'b0;
      host_arm_s1      <= 1'b0;
      host_arm_s2      <= 1'b0;
      g_phase_s1       <= G_ONLINE; // Cannot self-acknowledge reset while gbus_clk is paused
      g_phase_s2       <= G_ONLINE;
      g_phase_s3       <= G_ONLINE;
      irq_s1           <= 8'd0;
      irq_s2           <= 8'd0;
      c_link_state     <= CL_WAIT_G_ACK;
      cpu_run_reg      <= 1'b0;
      cpu_epoch_armed  <= 1'b0;
      cpu_req_vld      <= 1'b0;
      cpu_req_is_write <= 1'b0;
      cpu_req_addr     <= 16'd0;
      cpu_req_wstrb    <= 4'd0;
      cpu_req_wdata    <= 32'd0;
      c_state          <= C_IDLE;
      c_aw_ready_r     <= 1'b0;
      c_ar_ready_r     <= 1'b0;
      c_last_was_wr    <= 1'b0;
      c_is_write       <= 1'b0;
      c_id             <= {ID_WIDTH{1'b0}};
      c_addr           <= 16'd0;
      c_init_len       <= 8'd0;
      c_beats_rem      <= 8'd0;
      c_size           <= 3'd0;
      c_burst          <= 2'd0;
      c_wdata          <= 64'd0;
      c_wstrb          <= 8'd0;
      c_rdata          <= 64'd0;
      c_resp           <= 2'b00;
      c_sub_idx        <= 1'b0;
      c_sub_is_64      <= 1'b0;
    end else begin
      ack_lvl_s1  <= gbus_ack_lvl;
      ack_lvl_s2  <= ack_lvl_s1;
      host_arm_s1 <= host_arm_req;
      host_arm_s2 <= host_arm_s1;
      g_phase_s1  <= g_phase;
      g_phase_s2  <= g_phase_s1;
      g_phase_s3  <= g_phase_s2;
      irq_s1      <= gbus_irq_level;
      irq_s2      <= irq_s1;

      if (host_arm_s2 && (c_link_state == CL_RUN)) begin
        cpu_epoch_armed <= 1'b1;
      end

      // Mutual 4-state Gray reset handshake (CPU side)
      case (c_link_state)
        CL_WAIT_G_ACK: begin
          cpu_run_reg <= 1'b0;
          if (g_ack_stable) begin
            cpu_run_reg  <= 1'b1;
            c_link_state <= CL_WAIT_G_RUN;
          end
        end
        CL_WAIT_G_RUN: begin
          if ((g_phase_s2 == G_RST_WAIT_CPU0) || (g_phase_s2 == G_OFFLINE)) begin
            cpu_run_reg  <= 1'b0;
            c_link_state <= CL_WAIT_G_ACK;
          end else if (g_run_stable) begin
            cpu_run_reg  <= 1'b1;
            c_link_state <= CL_RUN;
          end else begin
            cpu_run_reg  <= 1'b1;
          end
        end
        CL_RUN: begin
          if (g_phase_s2 != G_ONLINE) begin
            cpu_run_reg  <= 1'b0;
            c_link_state <= CL_WAIT_G_ACK;
          end else begin
            cpu_run_reg  <= 1'b1;
          end
        end
        default: begin
          cpu_run_reg  <= 1'b0;
          c_link_state <= CL_WAIT_G_ACK;
        end
      endcase

      case (c_state)
        C_IDLE: begin
          cpu_req_vld <= 1'b0;
          if (c_aw_ready_r && s_axi_awvalid) begin
            c_aw_ready_r  <= 1'b0;
            c_ar_ready_r  <= 1'b0;
            c_last_was_wr <= 1'b1;
            c_is_write    <= 1'b1;
            c_id          <= s_axi_awid;
            c_addr        <= s_axi_awaddr[15:0];
            c_init_len    <= s_axi_awlen;
            c_beats_rem   <= s_axi_awlen;
            c_size        <= s_axi_awsize;
            c_burst       <= s_axi_awburst;
            c_resp        <= aw_burst_err ? 2'b10 : 2'b00;
            c_sub_is_64   <= (s_axi_awsize >= 3'd3);
            c_sub_idx     <= 1'b0;
            c_state       <= C_WR_ACCEPT_W;
          end else if (c_ar_ready_r && s_axi_arvalid) begin
            c_aw_ready_r  <= 1'b0;
            c_ar_ready_r  <= 1'b0;
            c_last_was_wr <= 1'b0;
            c_is_write    <= 1'b0;
            c_id          <= s_axi_arid;
            c_addr        <= s_axi_araddr[15:0];
            c_init_len    <= s_axi_arlen;
            c_beats_rem   <= s_axi_arlen;
            c_size        <= s_axi_arsize;
            c_burst       <= s_axi_arburst;
            c_resp        <= ar_burst_err ? 2'b10 : 2'b00;
            c_sub_is_64   <= (s_axi_arsize >= 3'd3);
            c_sub_idx     <= 1'b0;
            c_rdata       <= 64'd0;
            c_state       <= C_SUB_PREP;
          end else if (!c_aw_ready_r && !c_ar_ready_r) begin
            if (s_axi_awvalid && (!s_axi_arvalid || !c_last_was_wr)) begin
              c_aw_ready_r <= 1'b1;
            end else if (s_axi_arvalid) begin
              c_ar_ready_r <= 1'b1;
            end
          end
        end

        C_WR_ACCEPT_W: begin
          if (s_axi_wvalid) begin
            c_wdata   <= s_axi_wdata;
            c_wstrb   <= s_axi_wstrb;
            c_sub_idx <= 1'b0;
            c_state   <= C_SUB_PREP;
          end
        end

        C_SUB_PREP: begin
          // If an earlier beat/half of this AXI burst already failed due to
          // independent gbus_rstn (c_resp != OKAY), drain remaining AXI beats
          // cleanly with SLVERR without launching further GBus subrequests.
          if (c_resp != 2'b00) begin
            if (c_is_write) begin
              if (c_beats_rem == 8'd0) begin
                c_state <= C_WR_RESP;
              end else begin
                c_beats_rem <= c_beats_rem - 8'd1;
                c_addr      <= next_beat_addr;
                c_state     <= C_WR_ACCEPT_W;
              end
            end else begin
              c_rdata <= 64'd0;
              c_state <= C_RD_RESP;
            end
          end else if (c_is_write && (sub_wstrb == 4'b0000)) begin
            // Suppress ANY 32-bit (or 64-bit half) write whose 4-bit strobe is
            // completely zero so empty writes never trigger register side effects.
            if (c_sub_is_64 && !c_sub_idx) begin
              c_sub_idx <= 1'b1;
              c_state   <= C_SUB_PREP;
            end else begin
              if (c_beats_rem == 8'd0) begin
                c_state <= C_WR_RESP;
              end else begin
                c_beats_rem <= c_beats_rem - 8'd1;
                c_addr      <= next_beat_addr;
                c_state     <= C_WR_ACCEPT_W;
              end
            end
          end else if (!ack_lvl_s2 && c_link_online) begin
            // Wait until previous 4-phase cycle finished dropping gbus_ack_lvl
            // AND coordinated Gray reset link is online, register stable CDC
            // payload FIRST, then raise cpu_req_vld on C_SUB_LAUNCH.
            cpu_req_is_write <= c_is_write;
            cpu_req_addr     <= sub_addr;
            cpu_req_wstrb    <= c_is_write ? sub_wstrb : 4'b0000;
            cpu_req_wdata    <= c_is_write ? sub_wdata : 32'd0;
            c_state          <= C_SUB_LAUNCH;
          end
        end

        C_SUB_LAUNCH: begin
          if (!c_link_online) begin
            // GBus reset asserted before cpu_req_vld went high -> abort cleanly
            c_resp  <= 2'b10; // SLVERR
            c_rdata <= 64'd0;
            c_state <= C_SUB_PREP;
          end else begin
            cpu_req_vld <= 1'b1;
            c_state     <= C_SUB_WAIT;
          end
        end

        C_SUB_WAIT: begin
          if (ack_lvl_s2) begin
            // Priority over !c_link_online: gbus_resp_rdata is NOT cleared by
            // !gbus_rstn, so an already-synchronized ack always reads exact data!
            cpu_req_vld <= 1'b0;
            if (!c_is_write) begin
              if (c_sub_is_64) begin
                if (!c_sub_idx)
                  c_rdata[31:0]  <= gbus_resp_rdata;
                else
                  c_rdata[63:32] <= gbus_resp_rdata;
              end else begin
                c_rdata <= {gbus_resp_rdata, gbus_resp_rdata};
              end
            end

            if (c_sub_is_64 && !c_sub_idx) begin
              c_sub_idx <= 1'b1;
              c_state   <= C_SUB_PREP;
            end else if (c_is_write) begin
              if (c_beats_rem == 8'd0) begin
                c_state <= C_WR_RESP;
              end else begin
                c_beats_rem <= c_beats_rem - 8'd1;
                c_addr      <= next_beat_addr;
                c_state     <= C_WR_ACCEPT_W;
              end
            end else begin
              c_state <= C_RD_RESP;
            end
          end else if (!c_link_online) begin
            // Independent GBus reset interrupted this request before CPU saw ack:
            // drop cpu_req_vld (and cpu_run_reg via CL_WAIT_G_ACK), completing
            // the AXI transaction cleanly with SLVERR. Because GBus stays in
            // G_RST_WAIT_CPU0 until cpu_run_g2==0, GBus can NEVER capture A!
            cpu_req_vld <= 1'b0;
            c_resp      <= 2'b10; // SLVERR
            c_rdata     <= 64'd0;
            if (c_is_write) begin
              if (c_beats_rem == 8'd0) begin
                c_state <= C_WR_RESP;
              end else begin
                c_beats_rem <= c_beats_rem - 8'd1;
                c_addr      <= next_beat_addr;
                c_state     <= C_WR_ACCEPT_W;
              end
            end else begin
              c_state <= C_RD_RESP;
            end
          end
        end

        C_WR_RESP: begin
          if (s_axi_bready) begin
            c_state <= C_IDLE;
          end
        end

        C_RD_RESP: begin
          if (s_axi_rready) begin
            if (c_beats_rem == 8'd0) begin
              c_state <= C_IDLE;
            end else begin
              c_beats_rem <= c_beats_rem - 8'd1;
              c_addr      <= next_beat_addr;
              c_sub_idx   <= 1'b0;
              c_rdata     <= 64'd0;
              c_state     <= C_SUB_PREP;
            end
          end
        end

        default: c_state <= C_IDLE;
      endcase
    end
  end

  // =========================================================================
  // GBus host control domain (ref_clk_i, io_gbus_rstn)
  // =========================================================================
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg req_vld_s1, req_vld_s2;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg cpu_run_g1, cpu_run_g2;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg cpu_armed_g1, cpu_armed_g2;

  assign dma_cpu_epoch_ok = cpu_rstn_gbus && cpu_armed_g2 && !host_resync_req;

  localparam [7:0] DMA_WIN_MASK = (DMA_ADDR_WIDTH >= 36) ? 8'hFF
                                : ((8'd1 << (DMA_ADDR_WIDTH - 28)) - 8'd1);

  localparam [2:0] G_RST_WAIT_CPU0_ST = 3'd0;
  localparam [2:0] G_RST_WAIT_CPU1_ST = 3'd1;
  localparam [2:0] G_IDLE             = 3'd2;
  localparam [2:0] G_PENDING          = 3'd3;
  localparam [2:0] G_ACK_PREP         = 3'd4;
  localparam [2:0] G_WAIT_DROP        = 3'd5;
  localparam [2:0] G_OFFLINE_ST       = 3'd6;

  reg [2:0]  g_state;
  reg [1:0]  g_rst_cnt;
  reg        host_resync_req;
  reg        cpu_rstn_prev;
  reg [15:0] last_commit_seq;
  reg        last_commit_ok;
  wire       req_pending = (g_state == G_PENDING);
  reg        req_is_write;
  reg [15:0] req_addr;
  reg [3:0]  req_wstrb;
  reg [31:0] req_wdata;
  reg [15:0] req_seq;

  reg [31:0] resp_rdata_reg;

  reg        ctrl_enable;
  reg        ctrl_timeout_en;
  reg [31:0] timeout_cnt;
  reg [31:0] stats_req;
  reg [31:0] stats_timeout;

  // Atomic single-beat byte-masked 64-bit coherent write CSR state (0x5030..0x503C)
  localparam [1:0] SW_IDLE      = 2'd0;
  localparam [1:0] SW_REQ       = 2'd1;
  localparam [1:0] SW_WAIT_RESP = 2'd2;

  reg [1:0]  sw_state;
  reg [31:0] swrite_addr_reg;
  reg [31:0] swrite_data_lo_reg;
  reg [31:0] swrite_data_hi_reg;
  reg        swrite_addr_valid;
  reg        swrite_lo_valid;
  reg        swrite_hi_valid;
  reg [7:0]  swrite_wstrb_reg;
  reg [3:0]  swrite_req_seq_reg;
  reg [3:0]  swrite_done_seq_reg;
  reg        swrite_done_reg;
  reg [1:0]  swrite_bresp_reg;
  reg [7:0]  dma_win_hi_reg;

  assign dma_win_hi = dma_win_hi_reg;

  // Report BUSY=1 whenever local SWRITE FSM is active OR downstream DMA bridge
  // has not yet confirmed quiescence (e.g., draining after independent gbus_rstn
  // or with any outstanding bulk DMA read/write).
  wire swrite_local_busy = (sw_state != SW_IDLE);
  wire swrite_busy       = swrite_local_busy || !dma_bridge_quiescent;
  assign swrite_req_valid = (sw_state == SW_REQ);
  assign swrite_req_addr  = {swrite_addr_reg[31:3], 3'b000};
  assign swrite_req_wdata = {swrite_data_hi_reg, swrite_data_lo_reg};
  assign swrite_req_wstrb = swrite_wstrb_reg;

  wire swrite_need_lo   = (csr_wdata[3:0] != 4'b0000);
  wire swrite_need_hi   = (csr_wdata[7:4] != 4'b0000);
  wire swrite_staged_ok = swrite_addr_valid &&
                          (!swrite_need_lo || swrite_lo_valid) &&
                          (!swrite_need_hi || swrite_hi_valid);

  // Preserve accepted-commit confirmation across independent !gbus_rstn pulses
  // (just like gbus_resp_rdata) so post-COMMIT GBus reset never loses a
  // QueueNotify even under prolonged CPU clock gating, while pre-COMMIT GBus
  // reset (cleared on G_PENDING entry and rejected 0x10 write) and ANY CPU
  // reset (!cpu_rstn_gbus) strictly suppress commit_confirm_now!
  wire commit_confirm_now = last_commit_ok && cpu_rstn_gbus && cpu_armed_g2;
  wire commit_cpu_alive   = cpu_armed_g2 && cpu_rstn_gbus;
  wire commit_link_online = (g_phase == G_ONLINE) && cpu_rstn_gbus && cpu_run_g2;
  wire commit_cpu_in_rst  = !cpu_rstn_gbus;

  wire req_slot_valid   = ({28'd0, cpu_req_addr[15:12]} < NUM_SLOTS[31:0]);
  wire wr_ctrl          = csr_wr_en && (csr_wr_addr == 8'h20);
  wire soft_reset_pulse = wr_ctrl && csr_wdata[2];
  wire resync_ack_pulse = wr_ctrl && csr_wdata[3];
  wire rearm_cpu_pulse  = wr_ctrl && csr_wdata[4];
  wire disable_now      = wr_ctrl && !csr_wdata[0];
  wire valid_commit     = csr_wr_en && (csr_wr_addr == 8'h10) &&
                          req_pending && csr_wdata[0] &&
                          !host_resync_req && cpu_rstn_gbus &&
                          (g_phase == G_ONLINE) && cpu_run_g2 &&
                          (csr_wdata[31:16] == req_seq);
  wire timeout_hit      = req_pending && ctrl_timeout_en &&
                          (timeout_cnt >= TIMEOUT_CYCLES);

  // Preserve committed gbus_resp_rdata across independent !gbus_rstn pulses so
  // an already-synchronized ack_lvl_s2==1 on cpu_clk always reads exact data!
  wire gbus_resp_cap_idle = (g_state == G_IDLE) && req_vld_s2 &&
                            !(ctrl_enable && !disable_now && !soft_reset_pulse && req_slot_valid);
  wire gbus_resp_cap_pend = (g_state == G_PENDING) &&
                            (soft_reset_pulse || disable_now || valid_commit || timeout_hit);
  wire gbus_resp_we       = (g_phase == G_ONLINE) && cpu_run_g2 && cpu_rstn_gbus &&
                            (gbus_resp_cap_idle || gbus_resp_cap_pend);
  wire [31:0] gbus_resp_next = (g_state == G_PENDING && valid_commit && !soft_reset_pulse && !disable_now)
                               ? resp_rdata_reg : 32'd0;

  always @(posedge gbus_clk) begin
    if (gbus_resp_we) begin
      gbus_resp_rdata <= gbus_resp_next;
    end
  end

  // Non-!gbus_rstn-async-reset transaction sequence & commit confirmation latch:
  // - req_seq stays monotonic across independent !gbus_rstn pulses (cleared only
  //   on !cpu_rstn_gbus or soft_reset_pulse) so a prior accepted seq can never
  //   alias a post-reset request even if a COMMIT write is lost during reset.
  // - last_commit_ok/seq is updated ONLY on 0x5010 writes and cleared on
  //   !cpu_rstn_gbus or soft_reset_pulse (NEVER cleared on enter_g_pending, so
  //   a concurrent guest MMIO immediately following QueueNotify never clobbers
  //   the host's 0x5010 confirmation readback!).
  wire enter_g_pending = (g_state == G_IDLE) && (g_phase == G_ONLINE) && cpu_run_g2 &&
                         req_vld_s2 && ctrl_enable && !disable_now && !soft_reset_pulse &&
                         req_slot_valid;
  always @(posedge gbus_clk) begin
    if (!cpu_rstn_gbus || soft_reset_pulse) begin
      req_seq         <= 16'd0;
      last_commit_ok  <= 1'b0;
      last_commit_seq <= 16'd0;
    end else begin
      if (enter_g_pending) begin
        req_seq <= (req_seq == 16'hFFFF) ? 16'd1 : (req_seq + 16'd1);
      end
      if (csr_wr_en && (csr_wr_addr == 8'h10)) begin
        if ((g_state == G_PENDING) && valid_commit && !disable_now) begin
          last_commit_ok  <= 1'b1;
          last_commit_seq <= req_seq;
        end else begin
          last_commit_ok  <= 1'b0;
          last_commit_seq <= 16'd0;
        end
      end
    end
  end

  always @(posedge gbus_clk or negedge gbus_rstn) begin
    if (!gbus_rstn) begin
      req_vld_s1          <= 1'b1; // Must genuinely sample cpu_req_vld==0 after reset!
      req_vld_s2          <= 1'b1;
      cpu_run_g1          <= 1'b1; // Must genuinely sample cpu_run_reg==0 after reset!
      cpu_run_g2          <= 1'b1;
      cpu_armed_g1        <= 1'b0; // Must genuinely sample cpu_epoch_armed==1 after reset!
      cpu_armed_g2        <= 1'b0;
      g_phase             <= G_RST_WAIT_CPU0;
      g_state             <= G_RST_WAIT_CPU0_ST;
      g_rst_cnt           <= 2'd0;
      host_resync_req     <= 1'b1; // Require explicit host resync_ack after reset
      host_arm_req        <= 1'b0;
      cpu_rstn_prev       <= 1'b0;
      req_is_write        <= 1'b0;
      req_addr            <= 16'd0;
      req_wstrb           <= 4'd0;
      req_wdata           <= 32'd0;
      resp_rdata_reg      <= 32'd0;
      gbus_ack_lvl        <= 1'b0;
      gbus_irq_level      <= 8'd0;
      ctrl_enable         <= 1'b1;
      ctrl_timeout_en     <= 1'b0;
      timeout_cnt         <= 32'd0;
      stats_req           <= 32'd0;
      stats_timeout       <= 32'd0;
      sw_state            <= SW_IDLE;
      swrite_addr_reg     <= 32'd0;
      swrite_data_lo_reg  <= 32'd0;
      swrite_data_hi_reg  <= 32'd0;
      swrite_addr_valid   <= 1'b0;
      swrite_lo_valid     <= 1'b0;
      swrite_hi_valid     <= 1'b0;
      swrite_wstrb_reg    <= 8'd0;
      swrite_req_seq_reg  <= 4'd0;
      swrite_done_seq_reg <= 4'd0;
      swrite_done_reg     <= 1'b0;
      swrite_bresp_reg    <= 2'd0;
      dma_win_hi_reg      <= DMA_WIN_DEFAULT;
      csr_rdata           <= 32'd0;
      csr_rdata_vld       <= 1'b0;
    end else begin
      csr_rdata_vld <= 1'b0;

      // Sideband single-beat coherent write FSM (always active under gbus_rstn)
      case (sw_state)
        SW_IDLE: begin
          if (soft_reset_pulse) begin
            swrite_done_reg     <= 1'b0;
            swrite_bresp_reg    <= 2'b00;
            swrite_done_seq_reg <= 4'd0;
            swrite_addr_valid   <= 1'b0;
            swrite_lo_valid     <= 1'b0;
            swrite_hi_valid     <= 1'b0;
          end else if (!swrite_busy && csr_wr_en && (csr_wr_addr == 8'h3C)) begin
            swrite_wstrb_reg   <= csr_wdata[7:0];
            swrite_req_seq_reg <= csr_wdata[15:12];
            if (csr_wdata[8]) begin
              if (csr_wdata[7:0] == 8'h00) begin
                // Zero-strobe no-op completes immediately with OKAY
                swrite_done_reg     <= 1'b1;
                swrite_bresp_reg    <= 2'b00;
                swrite_done_seq_reg <= csr_wdata[15:12];
              end else if (!cpu_rstn_gbus || !cpu_armed_g2 || host_resync_req || !swrite_staged_ok) begin
                // Reject nonzero-strobe GO whenever CPU reset is active (even
                // for a single cycle), CPU epoch is un-rearmed, host resync is
                // pending, or required staging registers were not programmed.
                swrite_done_reg     <= 1'b1;
                swrite_bresp_reg    <= 2'b10; // SLVERR
                swrite_done_seq_reg <= csr_wdata[15:12];
              end else begin
                swrite_done_reg  <= 1'b0;
                swrite_bresp_reg <= 2'b00;
                sw_state         <= SW_REQ;
              end
            end
          end
        end
        SW_REQ: begin
          if (swrite_req_ready) begin
            sw_state <= SW_WAIT_RESP;
          end else if (!cpu_rstn_gbus || !cpu_armed_g2 || soft_reset_pulse) begin
            swrite_done_reg     <= 1'b1;
            swrite_bresp_reg    <= 2'b10; // SLVERR on CPU reset / cancelled launch
            swrite_done_seq_reg <= swrite_req_seq_reg;
            sw_state            <= SW_IDLE;
          end
        end
        SW_WAIT_RESP: begin
          if (swrite_resp_valid) begin
            swrite_done_reg     <= 1'b1;
            swrite_bresp_reg    <= swrite_resp_bresp;
            swrite_done_seq_reg <= swrite_req_seq_reg;
            sw_state            <= SW_IDLE;
          end
        end
        default: sw_state <= SW_IDLE;
      endcase

      if (soft_reset_pulse) begin
        swrite_addr_valid <= 1'b0;
        swrite_lo_valid   <= 1'b0;
        swrite_hi_valid   <= 1'b0;
      end

      // Host CSR writes that stay active even during CPU reset
      if (csr_wr_en) begin
        case (csr_wr_addr)
          8'h0C: resp_rdata_reg <= csr_wdata;
          8'h14: if (cpu_rstn_gbus && cpu_armed_g2) gbus_irq_level <= gbus_irq_level | (csr_wdata[7:0] & SLOT_IRQ_MASK);
          8'h18: gbus_irq_level <= gbus_irq_level & ~csr_wdata[7:0];
          8'h20: begin
            ctrl_enable     <= csr_wdata[0];
            ctrl_timeout_en <= csr_wdata[1];
          end
          8'h30: begin
            if (!swrite_busy) begin
              swrite_addr_reg   <= {csr_wdata[31:3], 3'b000};
              swrite_addr_valid <= 1'b1;
            end else begin
              // Blocked programming write must invalidate stale staging so a
              // later GO can never silently target the old address.
              swrite_addr_valid <= 1'b0;
            end
          end
          8'h34: begin
            if (!swrite_busy) begin
              swrite_data_lo_reg <= csr_wdata;
              swrite_lo_valid    <= 1'b1;
            end else begin
              swrite_lo_valid    <= 1'b0;
            end
          end
          8'h38: begin
            if (!swrite_busy) begin
              swrite_data_hi_reg <= csr_wdata;
              swrite_hi_valid    <= 1'b1;
            end else begin
              swrite_hi_valid    <= 1'b0;
            end
          end
          8'h40: dma_win_hi_reg <= csr_wdata[7:0] & DMA_WIN_MASK;
          default: ;
        endcase
      end

      if (!cpu_rstn_gbus) begin
        // CPU is held in reset: arm explicit host resync barrier, invalidate
        // SWRITE staging and commit confirmation across the CPU reset boundary,
        // and clear any retained pre-reset SWRITE completion on the falling edge
        // (without overwriting a coincident rejected GO/SW_REQ SLVERR response).
        host_resync_req   <= 1'b1;
        host_arm_req      <= 1'b0;
        swrite_addr_valid <= 1'b0;
        swrite_lo_valid   <= 1'b0;
        swrite_hi_valid   <= 1'b0;
        if (cpu_rstn_prev &&
            !(sw_state == SW_IDLE && !swrite_busy && csr_wr_en && (csr_wr_addr == 8'h3C) && csr_wdata[8]) &&
            !(sw_state == SW_REQ && !swrite_req_ready)) begin
          swrite_done_reg     <= 1'b0;
          swrite_done_seq_reg <= 4'd0;
          swrite_bresp_reg    <= 2'b00;
        end
        cpu_rstn_prev  <= 1'b0;
        req_vld_s1     <= 1'b1;
        req_vld_s2     <= 1'b1;
        cpu_run_g1     <= 1'b1;
        cpu_run_g2     <= 1'b1;
        cpu_armed_g1   <= 1'b0;
        cpu_armed_g2   <= 1'b0;
        g_phase        <= G_RST_WAIT_CPU0;
        g_state        <= G_RST_WAIT_CPU0_ST;
        g_rst_cnt      <= 2'd0;
        gbus_ack_lvl   <= 1'b0;
        gbus_irq_level <= 8'd0;
        timeout_cnt    <= 32'd0;
      end else begin
        cpu_rstn_prev <= 1'b1;
        req_vld_s1    <= cpu_req_vld;
        req_vld_s2    <= req_vld_s1;
        cpu_run_g1    <= cpu_run_reg;
        cpu_run_g2    <= cpu_run_g1;
        cpu_armed_g1  <= cpu_epoch_armed;
        cpu_armed_g2  <= cpu_armed_g1;

        if ((g_phase == G_ONLINE) && cpu_run_g2) begin
          if (host_arm_req && cpu_armed_g2) begin
            // CPU-domain epoch latch confirmed armed -> release resync barrier!
            host_arm_req    <= 1'b0;
            host_resync_req <= 1'b0;
          end else if (resync_ack_pulse) begin
            if (cpu_armed_g2) begin
              // Independent GBus-only reset (CPU stayed armed) -> release immediately
              host_resync_req <= 1'b0;
            end else if (rearm_cpu_pulse) begin
              // CPU reset occurred -> arm cpu_epoch_armed across CDC only when explicitly authorized
              host_arm_req <= 1'b1;
            end
          end
        end else begin
          host_arm_req <= 1'b0;
        end

        if (soft_reset_pulse) begin
          gbus_irq_level  <= 8'd0;
          stats_req       <= 32'd0;
          stats_timeout   <= 32'd0;
          resp_rdata_reg  <= 32'd0;
          timeout_cnt     <= 32'd0;
        end

        case (g_state)
          G_RST_WAIT_CPU0_ST: begin
            // Hold g_phase=G_RST_WAIT_CPU0(00) until CPU explicitly drops
            // cpu_run_reg==0 and cpu_req_vld==0 (prevents reset-skew replay).
            g_phase      <= G_RST_WAIT_CPU0;
            gbus_ack_lvl <= 1'b0;
            if (g_rst_cnt < 2'd3) begin
              g_rst_cnt <= g_rst_cnt + 2'd1;
            end else if (!cpu_run_g2 && !req_vld_s2) begin
              g_phase <= G_RST_WAIT_CPU1; // 1-bit Gray 00 -> 10
              g_state <= G_RST_WAIT_CPU1_ST;
            end
          end

          G_RST_WAIT_CPU1_ST: begin
            g_phase      <= G_RST_WAIT_CPU1;
            gbus_ack_lvl <= 1'b0;
            if (cpu_run_g2) begin
              g_phase <= G_ONLINE; // 1-bit Gray 10 -> 11
              g_state <= G_IDLE;
            end
          end

          G_IDLE: begin
            g_phase      <= G_ONLINE;
            gbus_ack_lvl <= 1'b0;
            if (!cpu_run_g2) begin
              g_phase <= G_OFFLINE; // 1-bit Gray 11 -> 01
              g_state <= G_OFFLINE_ST;
            end else if (req_vld_s2) begin
              req_is_write <= cpu_req_is_write;
              req_addr     <= cpu_req_addr;
              req_wstrb    <= cpu_req_wstrb;
              req_wdata    <= cpu_req_wdata;
              timeout_cnt  <= 32'd0;
              if (ctrl_enable && !disable_now && !soft_reset_pulse && req_slot_valid) begin
                g_state <= G_PENDING;
              end else begin
                // Disabled, soft_reset, or out-of-range slot: return 0 cleanly
                // without advancing host req_seq.
                g_state <= G_ACK_PREP;
              end
            end
          end

          G_PENDING: begin
            if (!cpu_run_g2) begin
              timeout_cnt  <= 32'd0;
              gbus_ack_lvl <= 1'b0;
              g_phase      <= G_OFFLINE; // 1-bit Gray 11 -> 01
              g_state      <= G_OFFLINE_ST;
            end else if (soft_reset_pulse || disable_now) begin
              timeout_cnt <= 32'd0;
              g_state     <= G_ACK_PREP;
            end else if (valid_commit) begin
              stats_req   <= stats_req + 32'd1;
              timeout_cnt <= 32'd0;
              g_state     <= G_ACK_PREP;
            end else if (timeout_hit) begin
              stats_timeout <= stats_timeout + 32'd1;
              timeout_cnt   <= 32'd0;
              g_state       <= G_ACK_PREP;
            end else if (ctrl_timeout_en) begin
              timeout_cnt <= timeout_cnt + 32'd1;
            end else begin
              timeout_cnt <= 32'd0;
            end
          end

          G_ACK_PREP: begin
            if (!cpu_run_g2) begin
              gbus_ack_lvl <= 1'b0;
              g_phase      <= G_OFFLINE; // 1-bit Gray 11 -> 01
              g_state      <= G_OFFLINE_ST;
            end else begin
              // 1-cycle setup after capturing gbus_resp_rdata before raising gbus_ack_lvl
              gbus_ack_lvl <= 1'b1;
              g_state      <= G_WAIT_DROP;
            end
          end

          G_WAIT_DROP: begin
            if (!cpu_run_g2) begin
              gbus_ack_lvl <= 1'b0;
              g_phase      <= G_OFFLINE; // 1-bit Gray 11 -> 01
              g_state      <= G_OFFLINE_ST;
            end else if (!req_vld_s2) begin
              gbus_ack_lvl <= 1'b0;
              g_state      <= G_IDLE;
            end
          end

          G_OFFLINE_ST: begin
            g_phase      <= G_OFFLINE;
            gbus_ack_lvl <= 1'b0;
            if (!req_vld_s2) begin
              g_phase   <= G_RST_WAIT_CPU0; // 1-bit Gray 01 -> 00
              g_rst_cnt <= 2'd0;
              g_state   <= G_RST_WAIT_CPU0_ST;
            end
          end

          default: begin
            g_phase      <= G_RST_WAIT_CPU0;
            gbus_ack_lvl <= 1'b0;
            g_rst_cnt    <= 2'd0;
            g_state      <= G_RST_WAIT_CPU0_ST;
          end
        endcase
      end

      // Host CSR reads (1-cycle registered response)
      if (csr_rd_en) begin
        csr_rdata_vld <= 1'b1;
        case (csr_rd_addr)
          8'h00:   csr_rdata <= {req_seq, gbus_irq_level, commit_cpu_alive, host_resync_req, req_addr[15:12], req_is_write, req_pending};
          8'h04:   csr_rdata <= {12'd0, req_wstrb, req_addr};
          8'h08:   csr_rdata <= req_wdata;
          8'h0C:   csr_rdata <= resp_rdata_reg;
          8'h10:   csr_rdata <= {(commit_confirm_now ? last_commit_seq : 16'd0),
                                 11'd0, host_resync_req, commit_cpu_in_rst, commit_link_online,
                                 commit_cpu_alive, commit_confirm_now};
          8'h14:   csr_rdata <= 32'd0;
          8'h18:   csr_rdata <= 32'd0;
          8'h1C:   csr_rdata <= {24'd0, gbus_irq_level};
          8'h20:   csr_rdata <= {29'd0, 1'b0, ctrl_timeout_en, ctrl_enable};
          8'h24:   csr_rdata <= stats_req;
          8'h28:   csr_rdata <= stats_timeout;
          8'h2C:   csr_rdata <= DMA_BASE;
          8'h30:   csr_rdata <= swrite_addr_reg;
          8'h34:   csr_rdata <= swrite_data_lo_reg;
          8'h38:   csr_rdata <= swrite_data_hi_reg;
          8'h3C:   csr_rdata <= {16'd0, swrite_done_seq_reg, swrite_bresp_reg, swrite_busy, swrite_done_reg, swrite_wstrb_reg};
          8'h40:   csr_rdata <= {1'b1, 23'd0, dma_win_hi_reg};
          default: csr_rdata <= 32'd0;
        endcase
      end
    end
  end

  wire _unused_axi = &{
      1'b0,
      s_axi_awaddr[ADDR_WIDTH-1:16], s_axi_awlock, s_axi_awcache, s_axi_awprot, s_axi_awqos,
      s_axi_wlast,
      s_axi_araddr[ADDR_WIDTH-1:16], s_axi_arlock, s_axi_arcache, s_axi_arprot, s_axi_arqos
  };
endmodule
