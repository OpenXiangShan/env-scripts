`timescale 1ns/1ps

// Coherent GBus AXI3-to-AXI4 Dual-Clock DMA Bridge.
//
// Connects U_UVHS_VIRTIO_GBUS (AXI3 master on ref_clk_i / io_gbus_rstn) AND
// the atomic single-beat byte-masked 64-bit write sideband (VIO_SWRITE_*,
// 0x5030..0x503C) to U_CPU_TOP.dma_core_* (coherent AXI4 slave on
// inter_soc_clk / inter_soc_sync_rstn):
// - Preserves full 8-bit AWID/ARID/BID/RID and supports pipelined same-ID and
//   out-of-order distinct-ID completions via 16-entry compacting scorecards.
// - Arbitrates atomic single-beat 64-bit byte-masked coherent writes (swrite_*)
//   with ZERO combinational input-to-output paths on s_axi_* (AXI §A3.1.1).
// - Master-side (m_clk) registered AXI4 output stages + graceful drain FSM:
//   when s_rstn asserts independently while m_rstn stays high, m_clk NEVER
//   withdraws a stalled VALID and NEVER orphans an accepted AW! It holds all
//   stalled AW/W/AR VALIDs until handshake, completes any accepted AW burst
//   with zero-strobe (wstrb=0) W beats, absorbs all outstanding B/R responses,
//   and ONLY THEN pulses its synchronized FIFO reset before re-enabling s_clk!
// - Slave-side (s_clk) registered AXI3 B and R output stages guarantee strict
//   VALID/payload stability even if CPU reset asserts while BREADY/RREADY == 0.
module uvhs_gbus_dma_bridge #(
    parameter integer ADDR_WIDTH      = 32,
    parameter integer DATA_WIDTH      = 64,
    parameter integer ID_WIDTH        = 8,
    parameter integer FIFO_ADDR_WIDTH = 5,
    parameter integer USE_DMA_WIN     = 1
) (
    // Slave AXI3 port: U_UVHS_VIRTIO_GBUS (ref_clk_i, io_gbus_rstn)
    input  wire                    s_clk,
    input  wire                    s_rstn,
    input  wire                    cpu_rstn_s,

    input  wire [ID_WIDTH-1:0]     s_axi_awid,
    input  wire [ADDR_WIDTH-1:0]   s_axi_awaddr,
    input  wire [3:0]              s_axi_awlen,
    input  wire [2:0]              s_axi_awsize,
    input  wire [1:0]              s_axi_awburst,
    input  wire [1:0]              s_axi_awlock,
    input  wire [3:0]              s_axi_awcache,
    input  wire [2:0]              s_axi_awprot,
    input  wire [3:0]              s_axi_awqos,
    input  wire                    s_axi_awvalid,
    output wire                    s_axi_awready,

    input  wire [ID_WIDTH-1:0]     s_axi_wid,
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
    input  wire [3:0]              s_axi_arlen,
    input  wire [2:0]              s_axi_arsize,
    input  wire [1:0]              s_axi_arburst,
    input  wire [1:0]              s_axi_arlock,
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

    // Sideband atomic single-beat 64-bit byte-masked coherent write (s_clk domain)
    input  wire                    swrite_req_valid,
    output wire                    swrite_req_ready,
    input  wire [ADDR_WIDTH-1:0]   swrite_req_addr,
    input  wire [63:0]             swrite_req_wdata,
    input  wire [7:0]              swrite_req_wstrb,
    output reg                     swrite_resp_valid,
    output reg  [1:0]              swrite_resp_bresp,
    // High only when downstream master-side drain/reset has completed and no
    // DMA reads, writes, or SWRITE transactions remain in flight (or CPU is in reset).
    output wire                    dma_quiescent,
    // High only when host has armed the current CPU epoch (cleared by any CPU
    // reset, preserved across independent gbus_rstn). When low after CPU reset
    // recovery, new DMA requests abort immediately with SLVERR without reaching m_axi_*.
    input  wire                    cpu_epoch_ok,
    // 256 MiB upper-address window (CSR 0x5040 VIO_DMA_WIN[7:0]) prepended onto
    // 28-bit uvw_general_bus M00 offsets when USE_DMA_WIN != 0.
    input  wire [7:0]              dma_win_hi,

    // Master AXI4 port: U_CPU_TOP.dma_core_* (inter_soc_clk, inter_soc_sync_rstn)
    input  wire                    m_clk,
    input  wire                    m_rstn,

    output wire [ID_WIDTH-1:0]     m_axi_awid,
    output wire [ADDR_WIDTH-1:0]   m_axi_awaddr,
    output wire [7:0]              m_axi_awlen,
    output wire [2:0]              m_axi_awsize,
    output wire [1:0]              m_axi_awburst,
    output wire                    m_axi_awlock,
    output wire [3:0]              m_axi_awcache,
    output wire [2:0]              m_axi_awprot,
    output wire [3:0]              m_axi_awqos,
    output wire                    m_axi_awvalid,
    input  wire                    m_axi_awready,

    output wire [DATA_WIDTH-1:0]   m_axi_wdata,
    output wire [DATA_WIDTH/8-1:0] m_axi_wstrb,
    output wire                    m_axi_wlast,
    output wire                    m_axi_wvalid,
    input  wire                    m_axi_wready,

    input  wire [ID_WIDTH-1:0]     m_axi_bid,
    input  wire [1:0]              m_axi_bresp,
    input  wire                    m_axi_bvalid,
    output wire                    m_axi_bready,

    output wire [ID_WIDTH-1:0]     m_axi_arid,
    output wire [ADDR_WIDTH-1:0]   m_axi_araddr,
    output wire [7:0]              m_axi_arlen,
    output wire [2:0]              m_axi_arsize,
    output wire [1:0]              m_axi_arburst,
    output wire                    m_axi_arlock,
    output wire [3:0]              m_axi_arcache,
    output wire [2:0]              m_axi_arprot,
    output wire [3:0]              m_axi_arqos,
    output wire                    m_axi_arvalid,
    input  wire                    m_axi_arready,

    input  wire [ID_WIDTH-1:0]     m_axi_rid,
    input  wire [DATA_WIDTH-1:0]   m_axi_rdata,
    input  wire [1:0]              m_axi_rresp,
    input  wire                    m_axi_rlast,
    input  wire                    m_axi_rvalid,
    output wire                    m_axi_rready
);
  localparam integer STRB_WIDTH = DATA_WIDTH / 8;
  localparam integer AX_WIDTH   = ID_WIDTH + ADDR_WIDTH + 4 + 3 + 2 + 1 + 4 + 3 + 4;
  localparam integer W_WIDTH    = DATA_WIDTH + STRB_WIDTH + 1;
  localparam integer B_WIDTH    = ID_WIDTH + 2;
  localparam integer R_WIDTH    = ID_WIDTH + DATA_WIDTH + 2 + 1;
  localparam integer MAX_OUT    = 16;
  localparam integer CNT_W      = 5; // 0..16
  localparam integer IDX_W      = 4; // 0..15
  localparam [ID_WIDTH-1:0] SWRITE_ID = {ID_WIDTH{1'b1}};

  // =========================================================================
  // 4-State Gray-Coded Coordinated Reset Handshake between s_clk and m_clk:
  //   s_run_reg (s_clk)         -> s_run_m1/m2 (m_clk) [resets to 1 on !m_rstn]
  //   m_phase_reg[1:0] (m_clk)  -> m_phase_s1/s2/s3 (s_clk) [resets to 2'b11 on !s_rstn]
  //
  // Master Gray phase cycle (every normal transition changes 1 bit):
  //   M_RESET   (2'b00, fifo_m_rstn=0): waits >=4 cycles & s_run_m2==0 -> M_WAIT_S1
  //   M_WAIT_S1 (2'b01, fifo_m_rstn=0): waits s_run_m2==1              -> M_RUN
  //   M_RUN     (2'b11, fifo_m_rstn=1): if s_run_m2==0                 -> M_DRAIN
  //   M_DRAIN   (2'b10, fifo_m_rstn=1): drains AXI4 AW/W/AR/B/R        -> M_RESET
  //
  // Slave phase machine:
  //   S_WAIT_M_ACK (s_run=0, fifo_s_rstn=0): waits 2 consecutive samples of
  //     m_phase==M_WAIT_S1 (2'b01) & cpu_rstn_s & all_drained -> S_WAIT_M_RUN
  //   S_WAIT_M_RUN (s_run=1, fifo_s_rstn=0): waits m_phase==M_RUN (2'b11) &
  //     cpu_rstn_s -> S_RUN (drops back to S_WAIT_M_ACK if !cpu_rstn_s or M_RESET)
  //   S_RUN        (s_run=1, fifo_s_rstn=1): drops to S_WAIT_M_ACK if !cpu_rstn_s
  //     or m_phase != M_RUN
  //
  // Because m_phase_s1/s2/s3 reset to 2'b11 (NOT 2'b01) on !s_rstn and
  // s_run_m1/m2 reset to 1'b1 (NOT 1'b0) on !m_rstn, NEITHER side can ever
  // self-acknowledge its own reset even when the remote clock is paused!
  // =========================================================================
  localparam [1:0] M_RESET   = 2'b00;
  localparam [1:0] M_WAIT_S1 = 2'b01;
  localparam [1:0] M_RUN     = 2'b11;
  localparam [1:0] M_DRAIN   = 2'b10;

  localparam [1:0] S_WAIT_M_ACK = 2'd0;
  localparam [1:0] S_WAIT_M_RUN = 2'd1;
  localparam [1:0] S_RUN        = 2'd2;

  reg [1:0] s_state;
  reg       s_run_reg;

  reg [1:0] m_phase_reg;     // Gray-coded master FSM state exported across CDC
  reg       m_fifo_rstn_reg; // Drives ONLY async FIFO m_clk-side rstn pins (0 SYNCASYNCNET)

  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg s_run_m1, s_run_m2;
  always @(posedge m_clk or negedge m_rstn) begin
    if (!m_rstn) begin
      s_run_m1 <= 1'b1;
      s_run_m2 <= 1'b1;
    end else begin
      s_run_m1 <= s_run_reg;
      s_run_m2 <= s_run_m1;
    end
  end

  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [1:0] m_phase_s1, m_phase_s2;
  reg [1:0] m_phase_s3;
  always @(posedge s_clk or negedge s_rstn) begin
    if (!s_rstn) begin
      m_phase_s1 <= M_RUN;
      m_phase_s2 <= M_RUN;
      m_phase_s3 <= M_RUN;
    end else begin
      m_phase_s1 <= m_phase_reg;
      m_phase_s2 <= m_phase_s1;
      m_phase_s3 <= m_phase_s2;
    end
  end

  wire m_ack_stable = (m_phase_s2 == M_WAIT_S1) && (m_phase_s3 == M_WAIT_S1);
  wire m_run_stable = (m_phase_s2 == M_RUN)     && (m_phase_s3 == M_RUN);
  wire link_up      = (s_state == S_RUN) && cpu_rstn_s && (m_phase_s2 == M_RUN);

  // Compacting oldest-first queues on s_clk (index 0 is always oldest).
  reg                abort_mode;
  reg                epoch_armed_s;    // Stays 0 until cpu_epoch_ok==1 AND all abort-mode txns drain!
  reg                fifo_s_rstn_reg;  // Drives ONLY async FIFO s_clk-side rstn pins
  reg                fifo_s_ready_reg; // Parallel status copy (zero SYNCASYNCNET)
  reg                w_burst_active;
  reg                swrite_inflight;

  // Write queue: entries 0 .. wr_cnt-1.
  reg [CNT_W-1:0]    wr_cnt;
  reg [ID_WIDTH-1:0] wr_id    [0:MAX_OUT-1];
  reg [MAX_OUT-1:0]  wr_wdone;

  // Read queue: entries 0 .. rd_cnt-1.
  reg [CNT_W-1:0]    rd_cnt;
  reg [ID_WIDTH-1:0] rd_id    [0:MAX_OUT-1];
  reg [3:0]          rd_beats [0:MAX_OUT-1];

  // Registered AXI3 B and R output stages for response stability across abort
  reg                  s_b_valid_r;
  reg [ID_WIDTH-1:0]   s_b_id_r;
  reg [1:0]            s_b_resp_r;

  reg                  s_r_valid_r;
  reg [ID_WIDTH-1:0]   s_r_id_r;
  reg [DATA_WIDTH-1:0] s_r_data_r;
  reg [1:0]            s_r_resp_r;
  reg                  s_r_last_r;

  wire wr_has_free  = (wr_cnt < MAX_OUT[CNT_W-1:0]);
  wire rd_has_free  = (rd_cnt < MAX_OUT[CNT_W-1:0]);
  wire wr_head_done = (wr_cnt != {CNT_W{1'b0}}) && wr_wdone[0];
  wire rd_has_any   = (rd_cnt != {CNT_W{1'b0}});
  wire all_drained  = (wr_cnt == {CNT_W{1'b0}}) && (rd_cnt == {CNT_W{1'b0}}) &&
                      !w_burst_active && !swrite_inflight &&
                      !s_b_valid_r && !s_r_valid_r;

  // Downstream quiescence indicator for VIO_SWRITE_CTRL.busy:
  // If CPU is running (cpu_rstn_s==1), guarantee that any coordinated reset
  // drain (M_DRAIN -> M_RESET -> M_WAIT_S1 -> M_RUN) has completed AND zero
  // DMA reads, writes, or SWRITE transactions remain in flight (all_drained)!
  assign dma_quiescent = (!cpu_rstn_s) ||
                         (link_up && fifo_s_ready_reg && all_drained && (epoch_armed_s || !cpu_epoch_ok));

  wire fifo_s_rstn = fifo_s_rstn_reg;
  wire fifo_m_rstn = m_fifo_rstn_reg;

  // Async FIFO interface wires
  wire [AX_WIDTH-1:0] aw_s_data, aw_m_data;
  wire                aw_s_valid, aw_s_ready, aw_m_valid, aw_m_ready;
  wire [W_WIDTH-1:0]  w_s_data, w_m_data;
  wire                w_s_valid, w_s_ready, w_m_valid, w_m_ready;
  wire [B_WIDTH-1:0]  b_s_data, b_m_data;
  wire                b_s_valid, b_s_ready, b_m_valid, b_m_ready;
  wire [AX_WIDTH-1:0] ar_s_data, ar_m_data;
  wire                ar_s_valid, ar_s_ready, ar_m_valid, ar_m_ready;
  wire [R_WIDTH-1:0]  r_s_data, r_m_data;
  wire                r_s_valid, r_s_ready, r_m_valid, r_m_ready;

  wire [ID_WIDTH-1:0]   b_fifo_id   = b_m_data[B_WIDTH-1:2];
  wire [1:0]            b_fifo_resp = b_m_data[1:0];

  wire [ID_WIDTH-1:0]   r_fifo_id   = r_m_data[R_WIDTH-1 : DATA_WIDTH+3];
  wire [DATA_WIDTH-1:0] r_fifo_data = r_m_data[DATA_WIDTH+2 : 3];
  wire [1:0]            r_fifo_resp = r_m_data[2:1];
  wire                  r_fifo_last = r_m_data[0];

  // Oldest-first lookup for normal-mode B / R completions & SWRITE_ID conflict check
  integer i;
  reg             b_match_found;
  reg [IDX_W-1:0] b_match_idx;
  reg             r_match_found;
  reg [IDX_W-1:0] r_match_idx;
  reg             wr_has_swrite_id;

  always @(*) begin
    b_match_found    = 1'b0; b_match_idx = {IDX_W{1'b0}};
    r_match_found    = 1'b0; r_match_idx = {IDX_W{1'b0}};
    wr_has_swrite_id = 1'b0;
    for (i = MAX_OUT - 1; i >= 0; i = i - 1) begin
      if (i[CNT_W-1:0] < wr_cnt) begin
        if (wr_id[i] == SWRITE_ID)
          wr_has_swrite_id = 1'b1;
        if (wr_wdone[i] && (wr_id[i] == b_fifo_id)) begin
          b_match_found = 1'b1;
          b_match_idx   = i[IDX_W-1:0];
        end
      end
      if ((i[CNT_W-1:0] < rd_cnt) && (rd_id[i] == r_fifo_id)) begin
        r_match_found = 1'b1;
        r_match_idx   = i[IDX_W-1:0];
      end
    end
  end

  // Normal vs abort-mode control on s_clk:
  // - cpu_epoch_blocked: CPU is held in reset OR cpu_epoch_ok==0 -> accept &
  //   immediately SLVERR-abort new requests without touching async FIFOs.
  // - Once cpu_epoch_ok==1, cpu_epoch_blocked drops to 0 (backpressuring NEW
  //   AW/AR/SWRITE), while epoch_armed_s stays 0 (keeping in_abort==1) until
  //   EVERY transaction accepted under the blocked epoch (including any AR/AW
  //   accepted on the rearm edge!) finishes its W beats & synthetic SLVERR B/R!
  wire cpu_epoch_blocked = (!cpu_rstn_s) || (link_up && fifo_s_ready_reg && !cpu_epoch_ok);
  wire in_abort          = abort_mode || !link_up || !fifo_s_ready_reg || !epoch_armed_s;

  // Wide lane-aligned payload for 64-bit swrite on either 64-bit or 256-bit bus
  wire [DATA_WIDTH-1:0] swrite_wdata_wide;
  wire [STRB_WIDTH-1:0] swrite_wstrb_wide;
  generate
    if (DATA_WIDTH == 64) begin : gen_swrite_64
      assign swrite_wdata_wide = swrite_req_wdata;
      assign swrite_wstrb_wide = swrite_req_wstrb;
    end else begin : gen_swrite_wide
      reg [DATA_WIDTH-1:0] sw_d_shifted;
      reg [STRB_WIDTH-1:0] sw_s_shifted;
      always @(*) begin
        sw_d_shifted = {DATA_WIDTH{1'b0}};
        sw_s_shifted = {STRB_WIDTH{1'b0}};
        case (swrite_req_addr[4:3])
          2'd0: begin sw_d_shifted[63:0]    = swrite_req_wdata; sw_s_shifted[7:0]   = swrite_req_wstrb; end
          2'd1: begin sw_d_shifted[127:64]  = swrite_req_wdata; sw_s_shifted[15:8]  = swrite_req_wstrb; end
          2'd2: begin sw_d_shifted[191:128] = swrite_req_wdata; sw_s_shifted[23:16] = swrite_req_wstrb; end
          default: begin sw_d_shifted[255:192] = swrite_req_wdata; sw_s_shifted[31:24] = swrite_req_wstrb; end
        endcase
      end
      assign swrite_wdata_wide = sw_d_shifted;
      assign swrite_wstrb_wide = sw_s_shifted;
    end
  endgenerate

  wire [ADDR_WIDTH-1:0] s_awaddr_mapped =
      (USE_DMA_WIN != 0) ? {dma_win_hi[ADDR_WIDTH-29:0], s_axi_awaddr[27:0]} : s_axi_awaddr;
  wire [ADDR_WIDTH-1:0] s_araddr_mapped =
      (USE_DMA_WIN != 0) ? {dma_win_hi[ADDR_WIDTH-29:0], s_axi_araddr[27:0]} : s_axi_araddr;

  wire [AX_WIDTH-1:0] swrite_aw_payload = {
      SWRITE_ID, {swrite_req_addr[ADDR_WIDTH-1:3], 3'b000},
      4'd0, 3'd3, 2'b01, 1'b0, 4'b0011, 3'b000, 4'b0000
  };
  wire [AX_WIDTH-1:0] s_axi_aw_payload = {
      s_axi_awid, s_awaddr_mapped, s_axi_awlen, s_axi_awsize, s_axi_awburst,
      s_axi_awlock[0], s_axi_awcache, s_axi_awprot, s_axi_awqos
  };

  // Arbitrate swrite cleanly ahead of new s_axi AW bursts (zero combinational
  // dependency from any s_axi_* input to s_axi_awready — AXI §A3.1.1!).
  wire swrite_want       = (!in_abort) && swrite_req_valid && !swrite_inflight &&
                           !w_burst_active && !wr_has_swrite_id;
  wire swrite_fire_norm  = swrite_want && aw_s_ready && w_s_ready;
  wire swrite_fire_abort = in_abort && swrite_req_valid && !swrite_inflight && cpu_epoch_blocked;
  assign swrite_req_ready = swrite_fire_norm || swrite_fire_abort;

  // Block s_axi_awready purely on registered !swrite_inflight (never on s_axi_awid!)
  assign s_axi_awready = in_abort
      ? (!w_burst_active && wr_has_free && cpu_epoch_blocked)
      : (!w_burst_active && wr_has_free && !swrite_want && !swrite_inflight && aw_s_ready);
  assign aw_s_valid    = swrite_fire_norm ||
                         ((!in_abort) && s_axi_awvalid && !w_burst_active &&
                          wr_has_free && !swrite_want && !swrite_inflight);
  assign aw_s_data     = swrite_fire_norm ? swrite_aw_payload : s_axi_aw_payload;

  assign s_axi_wready  = in_abort ? w_burst_active
                                  : (w_burst_active && w_s_ready);
  assign w_s_valid     = swrite_fire_norm ||
                         ((!in_abort) && s_axi_wvalid && w_burst_active);
  assign w_s_data      = swrite_fire_norm ? {swrite_wdata_wide, swrite_wstrb_wide, 1'b1}
                                          : {s_axi_wdata, s_axi_wstrb, s_axi_wlast};

  // Registered B output stage
  wire b_out_free  = (!s_b_valid_r) || s_axi_bready;
  wire b_is_swrite = (!in_abort) && b_m_valid && swrite_inflight && (b_fifo_id == SWRITE_ID);
  wire b_load_norm = (!in_abort) && b_m_valid && !b_is_swrite && b_out_free;
  wire b_load_abrt = in_abort && wr_head_done && b_out_free;
  assign b_m_ready = (!in_abort) && (b_is_swrite || b_out_free);

  assign s_axi_bvalid = s_b_valid_r;
  assign s_axi_bid    = s_b_id_r;
  assign s_axi_bresp  = s_b_resp_r;

  assign s_axi_arready = in_abort ? (rd_has_free && cpu_epoch_blocked)
                                  : (rd_has_free && ar_s_ready);
  assign ar_s_valid    = (!in_abort) && s_axi_arvalid && rd_has_free;
  assign ar_s_data     = {
      s_axi_arid, s_araddr_mapped, s_axi_arlen, s_axi_arsize, s_axi_arburst,
      s_axi_arlock[0], s_axi_arcache, s_axi_arprot, s_axi_arqos
  };

  // Registered R output stage
  wire r_out_free  = (!s_r_valid_r) || s_axi_rready;
  wire r_load_norm = (!in_abort) && r_m_valid && r_out_free;
  wire r_load_abrt = in_abort && rd_has_any && r_out_free;
  assign r_m_ready = (!in_abort) && r_out_free;

  assign s_axi_rvalid = s_r_valid_r;
  assign s_axi_rid    = s_r_id_r;
  assign s_axi_rdata  = s_r_data_r;
  assign s_axi_rresp  = s_r_resp_r;
  assign s_axi_rlast  = s_r_last_r;

  wire s_aw_fire = s_axi_awvalid && s_axi_awready;
  wire s_w_fire  = s_axi_wvalid  && s_axi_wready;
  wire s_ar_fire = s_axi_arvalid && s_axi_arready;

  // Retire write/read scorecard entries when loaded into registered B/R stage
  wire             wr_pop     = (b_load_abrt) || (b_load_norm && b_match_found);
  wire [IDX_W-1:0] wr_pop_idx = b_load_abrt ? {IDX_W{1'b0}} : b_match_idx;

  wire             rd_hit     = (r_load_abrt) || (r_load_norm && r_match_found);
  wire [IDX_W-1:0] rd_hit_idx = r_load_abrt ? {IDX_W{1'b0}} : r_match_idx;
  wire             rd_pop     = rd_hit && (r_load_abrt ? (rd_beats[0] == 4'd0) : r_fifo_last);

  // Next-state compacting queue combinational helper
  reg [CNT_W-1:0]    n_wr_cnt;
  reg [ID_WIDTH-1:0] n_wr_id    [0:MAX_OUT-1];
  reg [MAX_OUT-1:0]  n_wr_wdone;
  reg                n_w_burst_active;

  reg [CNT_W-1:0]    n_rd_cnt;
  reg [ID_WIDTH-1:0] n_rd_id    [0:MAX_OUT-1];
  reg [3:0]          n_rd_beats [0:MAX_OUT-1];

  always @(*) begin
    n_wr_cnt         = wr_cnt;
    n_wr_wdone       = wr_wdone;
    n_w_burst_active = w_burst_active;
    for (i = 0; i < MAX_OUT; i = i + 1) begin
      n_wr_id[i] = wr_id[i];
    end

    if (s_w_fire && s_axi_wlast && (wr_cnt != {CNT_W{1'b0}})) begin
      n_wr_wdone[wr_cnt[IDX_W-1:0] - 4'd1] = 1'b1;
      n_w_burst_active                     = 1'b0;
    end

    if (wr_pop) begin
      for (i = 0; i < MAX_OUT - 1; i = i + 1) begin
        if (i[IDX_W-1:0] >= wr_pop_idx) begin
          n_wr_id[i]    = n_wr_id[i + 1];
          n_wr_wdone[i] = n_wr_wdone[i + 1];
        end
      end
      n_wr_id[MAX_OUT - 1]    = {ID_WIDTH{1'b0}};
      n_wr_wdone[MAX_OUT - 1] = 1'b0;
      n_wr_cnt                = n_wr_cnt - 5'd1;
    end

    if (s_aw_fire) begin
      n_wr_id[n_wr_cnt[IDX_W-1:0]]    = s_axi_awid;
      n_wr_wdone[n_wr_cnt[IDX_W-1:0]] = 1'b0;
      n_wr_cnt                        = n_wr_cnt + 5'd1;
      n_w_burst_active                = 1'b1;
    end

    n_rd_cnt = rd_cnt;
    for (i = 0; i < MAX_OUT; i = i + 1) begin
      n_rd_id[i]    = rd_id[i];
      n_rd_beats[i] = rd_beats[i];
    end

    if (rd_pop) begin
      for (i = 0; i < MAX_OUT - 1; i = i + 1) begin
        if (i[IDX_W-1:0] >= rd_hit_idx) begin
          n_rd_id[i]    = n_rd_id[i + 1];
          n_rd_beats[i] = n_rd_beats[i + 1];
        end
      end
      n_rd_id[MAX_OUT - 1]    = {ID_WIDTH{1'b0}};
      n_rd_beats[MAX_OUT - 1] = 4'd0;
      n_rd_cnt                = n_rd_cnt - 5'd1;
    end else if (rd_hit) begin
      if (n_rd_beats[rd_hit_idx] != 4'd0)
        n_rd_beats[rd_hit_idx] = n_rd_beats[rd_hit_idx] - 4'd1;
    end

    if (s_ar_fire) begin
      n_rd_id[n_rd_cnt[IDX_W-1:0]]    = s_axi_arid;
      n_rd_beats[n_rd_cnt[IDX_W-1:0]] = s_axi_arlen;
      n_rd_cnt                        = n_rd_cnt + 5'd1;
    end
  end

  wire next_b_valid = b_load_abrt || b_load_norm || (s_b_valid_r && !s_axi_bready);
  wire next_r_valid = r_load_abrt || r_load_norm || (s_r_valid_r && !s_axi_rready);
  wire next_all_drained = (n_wr_cnt == {CNT_W{1'b0}}) && (n_rd_cnt == {CNT_W{1'b0}}) &&
                          !n_w_burst_active && !swrite_inflight &&
                          !next_b_valid && !next_r_valid;

  always @(posedge s_clk or negedge s_rstn) begin
    if (!s_rstn) begin
      s_state           <= S_WAIT_M_ACK;
      s_run_reg         <= 1'b0;
      abort_mode        <= 1'b1;
      epoch_armed_s     <= 1'b0;
      fifo_s_rstn_reg   <= 1'b0;
      fifo_s_ready_reg  <= 1'b0;
      w_burst_active    <= 1'b0;
      swrite_inflight   <= 1'b0;
      swrite_resp_valid <= 1'b0;
      swrite_resp_bresp <= 2'b00;
      s_b_valid_r       <= 1'b0;
      s_b_id_r          <= {ID_WIDTH{1'b0}};
      s_b_resp_r        <= 2'b00;
      s_r_valid_r       <= 1'b0;
      s_r_id_r          <= {ID_WIDTH{1'b0}};
      s_r_data_r        <= {DATA_WIDTH{1'b0}};
      s_r_resp_r        <= 2'b00;
      s_r_last_r        <= 1'b0;
      wr_cnt            <= {CNT_W{1'b0}};
      wr_wdone          <= {MAX_OUT{1'b0}};
      rd_cnt            <= {CNT_W{1'b0}};
      for (i = 0; i < MAX_OUT; i = i + 1) begin
        wr_id[i]    <= {ID_WIDTH{1'b0}};
        rd_id[i]    <= {ID_WIDTH{1'b0}};
        rd_beats[i] <= 4'd0;
      end
    end else begin
      swrite_resp_valid <= 1'b0;

      // Coordinated 4-state Gray reset handshake on s_clk
      case (s_state)
        S_WAIT_M_ACK: begin
          s_run_reg        <= 1'b0;
          abort_mode       <= 1'b1;
          fifo_s_rstn_reg  <= 1'b0;
          fifo_s_ready_reg <= 1'b0;
          if (cpu_rstn_s && all_drained && m_ack_stable) begin
            s_run_reg <= 1'b1;
            s_state   <= S_WAIT_M_RUN;
          end
        end

        S_WAIT_M_RUN: begin
          abort_mode       <= 1'b1;
          fifo_s_rstn_reg  <= 1'b0;
          fifo_s_ready_reg <= 1'b0;
          if (!cpu_rstn_s || (m_phase_s2 == M_RESET) || (m_phase_s2 == M_DRAIN)) begin
            s_run_reg <= 1'b0;
            s_state   <= S_WAIT_M_ACK;
          end else if (all_drained && m_run_stable) begin
            s_run_reg        <= 1'b1;
            abort_mode       <= 1'b0;
            fifo_s_rstn_reg  <= 1'b1;
            fifo_s_ready_reg <= 1'b1;
            s_state          <= S_RUN;
          end else begin
            s_run_reg <= 1'b1;
          end
        end

        S_RUN: begin
          if (!cpu_rstn_s || (m_phase_s2 != M_RUN)) begin
            s_run_reg        <= 1'b0;
            abort_mode       <= 1'b1;
            fifo_s_rstn_reg  <= 1'b0;
            fifo_s_ready_reg <= 1'b0;
            s_state          <= S_WAIT_M_ACK;
          end else begin
            s_run_reg        <= 1'b1;
            abort_mode       <= 1'b0;
            fifo_s_rstn_reg  <= 1'b1;
            fifo_s_ready_reg <= 1'b1;
          end
        end

        default: begin
          s_run_reg        <= 1'b0;
          abort_mode       <= 1'b1;
          fifo_s_rstn_reg  <= 1'b0;
          fifo_s_ready_reg <= 1'b0;
          s_state          <= S_WAIT_M_ACK;
        end
      endcase

      // Retain abort responsibility across cpu_epoch_ok rising edge until all
      // transactions accepted under the blocked epoch have drained completely!
      if (!cpu_epoch_ok || !link_up || !fifo_s_ready_reg) begin
        epoch_armed_s <= 1'b0;
      end else if (next_all_drained) begin
        epoch_armed_s <= 1'b1;
      end

      // Sideband swrite tracking & response pulse
      if (swrite_fire_norm) begin
        swrite_inflight <= 1'b1;
      end else if (swrite_fire_abort) begin
        swrite_resp_valid <= 1'b1;
        swrite_resp_bresp <= 2'b10; // SLVERR
      end else if (swrite_inflight) begin
        if (in_abort) begin
          swrite_inflight   <= 1'b0;
          swrite_resp_valid <= 1'b1;
          swrite_resp_bresp <= 2'b10; // SLVERR on CPU reset
        end else if (b_is_swrite) begin
          swrite_inflight   <= 1'b0;
          swrite_resp_valid <= 1'b1;
          swrite_resp_bresp <= b_fifo_resp;
        end
      end

      // Registered B output stage (holds VALID/payload strictly stable until BREADY)
      if (b_load_abrt) begin
        s_b_valid_r <= 1'b1;
        s_b_id_r    <= wr_id[0];
        s_b_resp_r  <= 2'b10; // SLVERR
      end else if (b_load_norm) begin
        s_b_valid_r <= 1'b1;
        s_b_id_r    <= b_fifo_id;
        s_b_resp_r  <= b_fifo_resp;
      end else if (s_b_valid_r && s_axi_bready) begin
        s_b_valid_r <= 1'b0;
      end

      // Registered R output stage (holds VALID/payload strictly stable until RREADY)
      if (r_load_abrt) begin
        s_r_valid_r <= 1'b1;
        s_r_id_r    <= rd_id[0];
        s_r_data_r  <= {DATA_WIDTH{1'b0}};
        s_r_resp_r  <= 2'b10; // SLVERR
        s_r_last_r  <= (rd_beats[0] == 4'd0);
      end else if (r_load_norm) begin
        s_r_valid_r <= 1'b1;
        s_r_id_r    <= r_fifo_id;
        s_r_data_r  <= r_fifo_data;
        s_r_resp_r  <= r_fifo_resp;
        s_r_last_r  <= r_fifo_last;
      end else if (s_r_valid_r && s_axi_rready) begin
        s_r_valid_r <= 1'b0;
      end

      wr_cnt         <= n_wr_cnt;
      wr_wdone       <= n_wr_wdone;
      w_burst_active <= n_w_burst_active;
      for (i = 0; i < MAX_OUT; i = i + 1) begin
        wr_id[i] <= n_wr_id[i];
      end

      rd_cnt <= n_rd_cnt;
      for (i = 0; i < MAX_OUT; i = i + 1) begin
        rd_id[i]    <= n_rd_id[i];
        rd_beats[i] <= n_rd_beats[i];
      end
    end
  end

  // =========================================================================
  // Master-side (m_clk) Registered AXI4 Output Stage & Graceful Drain FSM
  //
  // AXI4 §A3.3 compliance (W-before-AW freedom):
  //   When AW is pulled from u_aw_fifo into m_aw_v_r, m_w_to_load is
  //   immediately loaded with (aw_m_len + 1), allowing u_w_fifo beats to load
  //   into m_w_v_r and present m_axi_wvalid completely independently of
  //   m_axi_awready (even when a downstream slave waits for WVALID && WLAST
  //   before asserting AWREADY, e.g. RocketChip AXI4ToTL).
  // =========================================================================
  reg [2:0]          m_rst_cnt;
  reg [4:0]          m_w_to_load;    // Remaining W beats of current burst not yet loaded into m_w_v_r
  reg [4:0]          m_wr_b_pending; // Accepted AW bursts awaiting B response
  reg [4:0]          m_rd_r_pending; // Accepted AR bursts awaiting RLAST response

  reg                m_aw_v_r;
  reg [AX_WIDTH-1:0] m_aw_d_r;
  reg                m_w_v_r;
  reg [W_WIDTH-1:0]  m_w_d_r;
  reg                m_ar_v_r;
  reg [AX_WIDTH-1:0] m_ar_d_r;

  wire m_in_run   = (m_phase_reg == M_RUN);
  wire m_in_drain = (m_phase_reg == M_DRAIN);

  wire m_aw_fire = m_aw_v_r && m_axi_awready;
  wire m_w_fire  = m_w_v_r  && m_axi_wready;
  wire m_b_fire  = m_axi_bvalid && m_axi_bready;
  wire m_ar_fire = m_ar_v_r && m_axi_arready;
  wire m_r_fire  = m_axi_rvalid && m_axi_rready;
  wire m_r_last_fire = m_r_fire && m_axi_rlast;

  // AX_WIDTH bit layout from LSB: qos[3:0], prot[6:4], cache[10:7], lock[11],
  // burst[13:12], size[16:14], len[20:17], addr, id
  localparam integer AW_LEN_LSB = 4 + 3 + 4 + 1 + 2 + 3;
  wire [3:0] aw_m_len_wire = aw_m_data[AW_LEN_LSB +: 4];

  wire [3:0] m_aw_len_cur;
  assign {
      m_axi_awid, m_axi_awaddr, m_aw_len_cur, m_axi_awsize, m_axi_awburst,
      m_axi_awlock, m_axi_awcache, m_axi_awprot, m_axi_awqos
  } = m_aw_d_r;
  assign m_axi_awlen   = {4'b0000, m_aw_len_cur};
  assign m_axi_awvalid = m_aw_v_r;

  assign {m_axi_wdata, m_axi_wstrb, m_axi_wlast} = m_w_d_r;
  assign m_axi_wvalid = m_w_v_r;

  wire [3:0] m_ar_len_cur;
  assign {
      m_axi_arid, m_axi_araddr, m_ar_len_cur, m_axi_arsize, m_axi_arburst,
      m_axi_arlock, m_axi_arcache, m_axi_arprot, m_axi_arqos
  } = m_ar_d_r;
  assign m_axi_arlen   = {4'b0000, m_ar_len_cur};
  assign m_axi_arvalid = m_ar_v_r;

  // In M_RUN, push B/R into return FIFOs; in M_DRAIN, sink & discard them directly!
  assign b_s_valid    = m_in_run && m_axi_bvalid;
  assign m_axi_bready = m_in_run ? b_s_ready : m_in_drain;
  assign r_s_valid    = m_in_run && m_axi_rvalid;
  assign m_axi_rready = m_in_run ? r_s_ready : m_in_drain;

  wire [4:0] next_m_wr_b = m_wr_b_pending
                           + (m_aw_fire ? 5'd1 : 5'd0)
                           - (m_b_fire  ? 5'd1 : 5'd0);
  wire [4:0] next_m_rd_r = m_rd_r_pending
                           + (m_ar_fire     ? 5'd1 : 5'd0)
                           - (m_r_last_fire ? 5'd1 : 5'd0);

  // Pull from async FIFOs ONLY in M_RUN when s_run_m2 is high
  wire m_accept_new = m_in_run && s_run_m2;
  // Reserve one burst at a time: load next AW only once previous burst's AW AND
  // all W beats have completed (and B scorecard has room).
  assign aw_m_ready = m_accept_new && !m_aw_v_r && (m_w_to_load == 5'd0) && !m_w_v_r &&
                      (m_wr_b_pending < MAX_OUT[4:0]);
  // Pull W beat independently of m_axi_awready as soon as m_w_to_load > 0!
  assign w_m_ready  = m_accept_new && (!m_w_v_r || m_axi_wready) && (m_w_to_load != 5'd0);
  assign ar_m_ready = m_accept_new && (!m_ar_v_r || m_axi_arready) &&
                      (next_m_rd_r < MAX_OUT[4:0]);

  wire m_drain_w_load   = m_in_drain && (!m_w_v_r || m_w_fire) && (m_w_to_load != 5'd0);
  wire m_next_aw_v      = m_aw_v_r && !m_axi_awready;
  wire m_next_ar_v      = m_ar_v_r && !m_axi_arready;
  wire m_next_w_v       = (m_w_v_r && !m_axi_wready) || m_drain_w_load;
  wire [4:0] m_next_w_rem = m_drain_w_load ? (m_w_to_load - 5'd1) : m_w_to_load;
  wire m_drained_now    = !m_next_aw_v && !m_next_w_v && !m_next_ar_v &&
                          (m_next_w_rem == 5'd0) &&
                          (next_m_wr_b  == 5'd0) &&
                          (next_m_rd_r  == 5'd0);

  always @(posedge m_clk or negedge m_rstn) begin
    if (!m_rstn) begin
      m_phase_reg     <= M_RESET;
      m_rst_cnt       <= 3'd0;
      m_fifo_rstn_reg <= 1'b0;
      m_w_to_load     <= 5'd0;
      m_wr_b_pending  <= 5'd0;
      m_rd_r_pending  <= 5'd0;
      m_aw_v_r        <= 1'b0;
      m_aw_d_r        <= {AX_WIDTH{1'b0}};
      m_w_v_r         <= 1'b0;
      m_w_d_r         <= {W_WIDTH{1'b0}};
      m_ar_v_r        <= 1'b0;
      m_ar_d_r        <= {AX_WIDTH{1'b0}};
    end else begin
      m_wr_b_pending <= next_m_wr_b;
      m_rd_r_pending <= next_m_rd_r;

      case (m_phase_reg)
        M_RESET: begin
          m_fifo_rstn_reg <= 1'b0;
          if (m_rst_cnt < 3'd3) begin
            m_rst_cnt <= m_rst_cnt + 3'd1;
          end else if (!s_run_m2) begin
            // Genuine remote s_run==0 confirmed -> advance 1-bit Gray to M_WAIT_S1
            m_phase_reg <= M_WAIT_S1;
          end
        end

        M_WAIT_S1: begin
          m_fifo_rstn_reg <= 1'b0;
          if (s_run_m2) begin
            // Remote saw M_WAIT_S1 and raised s_run==1 -> advance 1-bit Gray to M_RUN
            m_fifo_rstn_reg <= 1'b1;
            m_phase_reg     <= M_RUN;
          end
        end

        M_RUN: begin
          m_fifo_rstn_reg <= 1'b1;

          // AW output register & burst W beat reservation
          if (aw_m_valid && aw_m_ready) begin
            m_aw_v_r    <= 1'b1;
            m_aw_d_r    <= aw_m_data;
            m_w_to_load <= {1'b0, aw_m_len_wire} + 5'd1;
          end else if (m_aw_fire) begin
            m_aw_v_r <= 1'b0;
          end

          // W output register (loaded independently of m_axi_awready!)
          if (w_m_valid && w_m_ready) begin
            m_w_v_r     <= 1'b1;
            m_w_d_r     <= w_m_data;
            m_w_to_load <= m_w_to_load - 5'd1;
          end else if (m_w_fire) begin
            m_w_v_r <= 1'b0;
          end

          // AR output register
          if (ar_m_valid && ar_m_ready) begin
            m_ar_v_r <= 1'b1;
            m_ar_d_r <= ar_m_data;
          end else if (m_ar_fire) begin
            m_ar_v_r <= 1'b0;
          end

          if (!s_run_m2) begin
            // Independent GBus reset detected -> advance 1-bit Gray to M_DRAIN
            m_phase_reg <= M_DRAIN;
          end
        end

        M_DRAIN: begin
          m_fifo_rstn_reg <= 1'b1;

          // Hold stalled AW/AR VALID 100% stable until handshake (AXI §A3.2.1)
          if (m_aw_fire) m_aw_v_r <= 1'b0;
          if (m_ar_fire) m_ar_v_r <= 1'b0;

          // Hold stalled W VALID 100% stable; once free, emit zero-strobe dummy
          // W beats for every remaining beat of the reserved burst (even if AW
          // is still waiting on a W-before-AW slave!).
          if (m_drain_w_load) begin
            m_w_v_r     <= 1'b1;
            m_w_d_r     <= {{DATA_WIDTH{1'b0}}, {STRB_WIDTH{1'b0}}, (m_w_to_load == 5'd1)};
            m_w_to_load <= m_w_to_load - 5'd1;
          end else if (m_w_fire) begin
            m_w_v_r <= 1'b0;
          end

          if (m_drained_now) begin
            // All master AXI4 transactions drained -> 1-bit Gray to M_RESET
            m_fifo_rstn_reg <= 1'b0;
            m_rst_cnt       <= 3'd0;
            m_phase_reg     <= M_RESET;
          end
        end

        default: m_phase_reg <= M_RESET;
      endcase
    end
  end

  // =========================================================================
  // 5 Dual-Clock Async FIFOs (ref_clk_i <-> inter_soc_clk)
  // =========================================================================
  wire aw_s_has, aw_m_has, w_s_has, w_m_has, b_s_has, b_m_has;
  wire ar_s_has, ar_m_has, r_s_has, r_m_has;

  uvhs_async_fifo #(
      .WIDTH      (AX_WIDTH),
      .ADDR_WIDTH (FIFO_ADDR_WIDTH)
  ) u_aw_fifo (
      .s_clk      (s_clk),
      .s_rstn     (fifo_s_rstn),
      .s_data     (aw_s_data),
      .s_valid    (aw_s_valid),
      .s_ready    (aw_s_ready),
      .s_has_data (aw_s_has),
      .m_clk      (m_clk),
      .m_rstn     (fifo_m_rstn),
      .m_data     (aw_m_data),
      .m_valid    (aw_m_valid),
      .m_ready    (aw_m_ready),
      .m_has_data (aw_m_has)
  );

  uvhs_async_fifo #(
      .WIDTH      (W_WIDTH),
      .ADDR_WIDTH (FIFO_ADDR_WIDTH)
  ) u_w_fifo (
      .s_clk      (s_clk),
      .s_rstn     (fifo_s_rstn),
      .s_data     (w_s_data),
      .s_valid    (w_s_valid),
      .s_ready    (w_s_ready),
      .s_has_data (w_s_has),
      .m_clk      (m_clk),
      .m_rstn     (fifo_m_rstn),
      .m_data     (w_m_data),
      .m_valid    (w_m_valid),
      .m_ready    (w_m_ready),
      .m_has_data (w_m_has)
  );

  assign b_s_data = {m_axi_bid, m_axi_bresp};
  uvhs_async_fifo #(
      .WIDTH      (B_WIDTH),
      .ADDR_WIDTH (FIFO_ADDR_WIDTH)
  ) u_b_fifo (
      .s_clk      (m_clk),
      .s_rstn     (fifo_m_rstn),
      .s_data     (b_s_data),
      .s_valid    (b_s_valid),
      .s_ready    (b_s_ready),
      .s_has_data (b_s_has),
      .m_clk      (s_clk),
      .m_rstn     (fifo_s_rstn),
      .m_data     (b_m_data),
      .m_valid    (b_m_valid),
      .m_ready    (b_m_ready),
      .m_has_data (b_m_has)
  );

  uvhs_async_fifo #(
      .WIDTH      (AX_WIDTH),
      .ADDR_WIDTH (FIFO_ADDR_WIDTH)
  ) u_ar_fifo (
      .s_clk      (s_clk),
      .s_rstn     (fifo_s_rstn),
      .s_data     (ar_s_data),
      .s_valid    (ar_s_valid),
      .s_ready    (ar_s_ready),
      .s_has_data (ar_s_has),
      .m_clk      (m_clk),
      .m_rstn     (fifo_m_rstn),
      .m_data     (ar_m_data),
      .m_valid    (ar_m_valid),
      .m_ready    (ar_m_ready),
      .m_has_data (ar_m_has)
  );

  assign r_s_data = {m_axi_rid, m_axi_rdata, m_axi_rresp, m_axi_rlast};
  uvhs_async_fifo #(
      .WIDTH      (R_WIDTH),
      .ADDR_WIDTH (FIFO_ADDR_WIDTH)
  ) u_r_fifo (
      .s_clk      (m_clk),
      .s_rstn     (fifo_m_rstn),
      .s_data     (r_s_data),
      .s_valid    (r_s_valid),
      .s_ready    (r_s_ready),
      .s_has_data (r_s_has),
      .m_clk      (s_clk),
      .m_rstn     (fifo_s_rstn),
      .m_data     (r_m_data),
      .m_valid    (r_m_valid),
      .m_ready    (r_m_ready),
      .m_has_data (r_m_has)
  );

  wire _unused_axi3 = &{
      1'b0, s_axi_wid, s_axi_awlock[1], s_axi_arlock[1],
      s_axi_awaddr[ADDR_WIDTH-1:28], s_axi_araddr[ADDR_WIDTH-1:28], dma_win_hi,
      swrite_req_addr[2:0],
      aw_s_has, aw_m_has, w_s_has, w_m_has, b_s_has, b_m_has,
      ar_s_has, ar_m_has, r_s_has, r_m_has
  };
endmodule
