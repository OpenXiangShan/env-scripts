`timescale 1ns/1ps

// UVHS Virtual UART (NS16550A CPU AXI4 Slave + U2.2 GeneralBD CSR Slave).
//
// Features:
// - NS16550A register map (reg-shift=2, reg-io-width=4) over 64-bit AXI4 with
//   explicit addr[2] lane steering and {rdata, rdata} replication.
// - Returns IIR[7:6]=2'b11 when FCR[0]=1 (Linux 8250 16550A detection),
//   clears THRE IRQ on IIR read or THR write, and supports MCR[4] loopback.
// - LSR.TEMT tracks THRE (!ctrl_enable || force_tx_ready || tx_s_ready) by
//   design so Linux 8250_early.c (which polls LSR & (THRE|TEMT) == 0x60 on
//   every character) streams early-boot logs into the 8 KiB TX FIFO without
//   stalling before the host attaches, while still backpressuring when full.
// - 8 KiB TX async BRAM FIFO + 2 KiB RX async BRAM FIFO crossing
//   cpu_clk (inter_soc_clk, may be DiffTest clock-gated) <-> gbus_clk (ref_clk_i).
// - Combined async FIFO reset (afifo_rstn_async = gbus_rstn & cpu_rstn & cpu_rstn_gbus)
//   synchronized into BOTH clock domains so independent gbus_rstn or cpu_rstn
//   pulses never leave one side of the Gray pointers un-reset.
// - Exact FIFO clear boundaries:
//   * CPU FCR[2] TX clear uses acknowledged CDC handshake blocking post-clear
//     THR writes until pre-clear TX FIFO contents are fully drained.
//   * Host CTRL[2] TX clear snapshots tx_m_count and drains only pre-clear bytes.
//   * Host CTRL[3] RX clear uses acknowledged CDC handshake holding post-clear
//     RX_PUSH_PACKED bytes safely in rx_stage until CPU drains pre-clear RX bytes.
//   * CPU FCR[1] RX clear snapshots rx_m_count and drains only pre-clear bytes.
// - gbus_clk-domain hw_loopback FIFO stays operational even while CPU is held
//   in reset or clock-gated.
// - Single-outstanding-read CSR slave contract (upstream uvhs_io_csr_hub
//   serializes back-to-back GeneralBD o_rd_en bursts 1-at-a-time); atomic
//   0..3 byte TX_POP_PACKED FSM guarantees 1-to-1 ordered csr_rdata_vld pulses.
module uvhs_vuart_16550 #(
    parameter integer ID_WIDTH  = 2,
    parameter integer TX_ADDR_W = 13,  // 8192 bytes
    parameter integer RX_ADDR_W = 11   // 2048 bytes
) (
    // CPU clock domain (inter_soc_clk, may be clock-gated)
    input  wire                cpu_clk,
    input  wire                cpu_rstn,

    // 64-bit AXI4 slave
    input  wire [ID_WIDTH-1:0] s_awid,
    input  wire [15:0]         s_awaddr,
    input  wire [7:0]          s_awlen,
    input  wire [2:0]          s_awsize,
    input  wire [1:0]          s_awburst,
    input  wire                s_awvalid,
    output wire                s_awready,
    input  wire [63:0]         s_wdata,
    input  wire [7:0]          s_wstrb,
    input  wire                s_wlast,
    input  wire                s_wvalid,
    output wire                s_wready,
    output reg  [ID_WIDTH-1:0] s_bid,
    output wire [1:0]          s_bresp,
    output reg                 s_bvalid,
    input  wire                s_bready,
    input  wire [ID_WIDTH-1:0] s_arid,
    input  wire [15:0]         s_araddr,
    input  wire [7:0]          s_arlen,
    input  wire [2:0]          s_arsize,
    input  wire [1:0]          s_arburst,
    input  wire                s_arvalid,
    output wire                s_arready,
    output reg  [ID_WIDTH-1:0] s_rid,
    output reg  [63:0]         s_rdata,
    output wire [1:0]          s_rresp,
    output reg                 s_rlast,
    output reg                 s_rvalid,
    input  wire                s_rready,

    // Level-sensitive active-high UART interrupt (cpu_clk domain)
    output wire                irq_out,

    // Always-running GBus / GeneralBD CSR clock domain (ref_clk_i)
    input  wire                gbus_clk,
    input  wire                gbus_rstn,
    input  wire                cpu_rstn_gbus,

    // Local CSR bus (8-bit channel offset 0x00..0xFF)
    input  wire                csr_wr_en,
    input  wire [7:0]          csr_wr_addr,
    input  wire [31:0]         csr_wdata,
    input  wire                csr_rd_en,
    input  wire [7:0]          csr_rd_addr,
    output reg  [31:0]         csr_rdata,
    output reg                 csr_rdata_vld
);
  localparam [7:0] REG_CTRL           = 8'h00;
  localparam [7:0] REG_STATUS         = 8'h04;
  localparam [7:0] REG_TX_POP_PACKED  = 8'h08;
  localparam [7:0] REG_RX_PUSH_PACKED = 8'h0C;
  localparam [7:0] REG_TX_DROP_CNT    = 8'h10;
  localparam [7:0] REG_TX_TOTAL_CNT   = 8'h14;
  localparam [7:0] REG_RX_TOTAL_CNT   = 8'h18;
  localparam [7:0] REG_RX_DROP_CNT    = 8'h1C;
  localparam [7:0] REG_UART_DIAG      = 8'h20;
  localparam [7:0] REG_BURST_BASE     = 8'h40;

  localparam integer LB_DEPTH  = 1 << RX_ADDR_W; // 2048 bytes for hw_loopback
  localparam integer LB_ADDR_W = RX_ADDR_W;
  localparam integer LB_PTR_W  = RX_ADDR_W + 1;

  function automatic [31:0] bin2gray32(input [31:0] b);
    bin2gray32 = (b >> 1) ^ b;
  endfunction

  function automatic [31:0] gray2bin32(input [31:0] g);
    integer idx;
    begin
      gray2bin32[31] = g[31];
      for (idx = 30; idx >= 0; idx = idx - 1) begin
        gray2bin32[idx] = gray2bin32[idx + 1] ^ g[idx];
      end
    end
  endfunction

  // ===========================================================================
  // Combined async FIFO reset synchronized to BOTH cpu_clk and gbus_clk
  // Prevents one-sided Gray pointer reset on independent gbus_rstn or cpu_rstn.
  // ===========================================================================
  wire afifo_rstn_async = gbus_rstn & cpu_rstn & cpu_rstn_gbus;

  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg afifo_cpu_rstn_s0, afifo_cpu_rstn_s1, afifo_cpu_rstn_s2;
  always @(posedge cpu_clk or negedge afifo_rstn_async) begin
    if (!afifo_rstn_async) {afifo_cpu_rstn_s2, afifo_cpu_rstn_s1, afifo_cpu_rstn_s0} <= 3'b000;
    else                   {afifo_cpu_rstn_s2, afifo_cpu_rstn_s1, afifo_cpu_rstn_s0} <= {afifo_cpu_rstn_s1, afifo_cpu_rstn_s0, 1'b1};
  end
  wire afifo_cpu_rstn = afifo_cpu_rstn_s2;
  reg  afifo_cpu_ready;
  always @(posedge cpu_clk or negedge afifo_cpu_rstn) begin
    if (!afifo_cpu_rstn) afifo_cpu_ready <= 1'b0;
    else                 afifo_cpu_ready <= 1'b1;
  end

  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg afifo_gbus_rstn_s0, afifo_gbus_rstn_s1, afifo_gbus_rstn_s2;
  always @(posedge gbus_clk or negedge afifo_rstn_async) begin
    if (!afifo_rstn_async) {afifo_gbus_rstn_s2, afifo_gbus_rstn_s1, afifo_gbus_rstn_s0} <= 3'b000;
    else                   {afifo_gbus_rstn_s2, afifo_gbus_rstn_s1, afifo_gbus_rstn_s0} <= {afifo_gbus_rstn_s1, afifo_gbus_rstn_s0, 1'b1};
  end
  wire afifo_gbus_rstn = afifo_gbus_rstn_s2;
  reg  afifo_gbus_ready;
  always @(posedge gbus_clk or negedge afifo_gbus_rstn) begin
    if (!afifo_gbus_rstn) afifo_gbus_ready <= 1'b0;
    else                  afifo_gbus_ready <= 1'b1;
  end

  // ===========================================================================
  // Control & CDC synchronization wires
  // ===========================================================================
  // GBus-side control registers (reset only on gbus_rstn)
  reg ctrl_enable;
  reg ctrl_force_tx_ready;
  reg ctrl_hw_loopback;

  // Sync CTRL bits from gbus_clk -> cpu_clk
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [1:0] ctrl_en_csync;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [1:0] ctrl_ftr_csync;
  always @(posedge cpu_clk or negedge cpu_rstn) begin
    if (!cpu_rstn) begin
      ctrl_en_csync  <= 2'b11;
      ctrl_ftr_csync <= 2'b00;
    end else begin
      ctrl_en_csync  <= {ctrl_en_csync[0], ctrl_enable};
      ctrl_ftr_csync <= {ctrl_ftr_csync[0], ctrl_force_tx_ready};
    end
  end
  wire ctrl_enable_cpu         = ctrl_en_csync[1];
  wire ctrl_force_tx_ready_cpu = ctrl_ftr_csync[1];

  // Acknowledged clear-FIFO CDC toggle handshakes (both ends reset on afifo_*_rstn)
  // 1) CPU FCR[2] TX clear: cpu_clk req -> gbus_clk drain -> gbus_clk ack -> cpu_clk
  reg fcr_tx_clr_req_tgl;
  reg fcr_tx_clr_ack_tgl;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [1:0] fcr_tx_clr_req_gsync;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [1:0] fcr_tx_clr_ack_csync;
  wire fcr_tx_clr_busy_cpu = (fcr_tx_clr_req_tgl != fcr_tx_clr_ack_csync[1]);

  // 2) Host CTRL[3] RX clear: gbus_clk req -> cpu_clk drain -> cpu_clk ack -> gbus_clk
  reg gbus_rx_clr_req_tgl;
  reg gbus_rx_clr_ack_tgl;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [1:0] gbus_rx_clr_req_csync;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [1:0] gbus_rx_clr_ack_gsync;
  wire gbus_rx_clr_busy_gbus = (gbus_rx_clr_req_tgl != gbus_rx_clr_ack_gsync[1]);

  // 3) CPU FCR[1] RX clear (covers accepted rx_stage entries + full 2049 FIFO):
  //    cpu_clk req -> gbus_clk flush & freeze rx_stage (seen) -> cpu_clk drain & ack -> gbus_clk unfreeze
  reg fcr_rx_clr_req_tgl;
  reg fcr_rx_clr_seen_tgl;
  reg fcr_rx_clr_ack_tgl;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [1:0] fcr_rx_clr_req_gsync;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [1:0] fcr_rx_clr_seen_csync;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [1:0] fcr_rx_clr_ack_gsync;
  wire fcr_rx_clr_busy_cpu = (fcr_rx_clr_req_tgl != fcr_rx_clr_ack_tgl);
  wire fcr_rx_clr_edge     = (fcr_rx_clr_req_gsync[1] != fcr_rx_clr_seen_tgl);
  wire fcr_rx_clr_hold_gbus = (fcr_rx_clr_seen_tgl != fcr_rx_clr_ack_gsync[1]);

  // TX async FIFO wires (cpu_clk -> gbus_clk)
  wire [7:0]  tx_s_data;
  wire        tx_s_valid;
  wire        tx_s_ready;
  wire        tx_s_empty;
  wire [15:0] tx_s_free_unused;
  wire [7:0]  tx_m_data;
  wire        tx_m_valid;
  wire        tx_m_ready;
  wire [15:0] tx_m_count;

  uvhs_vuart_afifo #(
      .WIDTH      (8),
      .ADDR_WIDTH (TX_ADDR_W)
  ) u_tx_afifo (
      .s_clk   (cpu_clk),
      .s_rstn  (afifo_cpu_rstn),
      .s_data  (tx_s_data),
      .s_valid (tx_s_valid),
      .s_ready (tx_s_ready),
      .s_empty (tx_s_empty),
      .s_free  (tx_s_free_unused),
      .m_clk   (gbus_clk),
      .m_rstn  (afifo_gbus_rstn),
      .m_data  (tx_m_data),
      .m_valid (tx_m_valid),
      .m_ready (tx_m_ready),
      .m_count (tx_m_count)
  );

  // RX async FIFO wires (gbus_clk -> cpu_clk)
  wire [7:0]  rx_s_data;
  wire        rx_s_valid;
  wire        rx_s_ready;
  wire        rx_s_empty_unused;
  wire [15:0] rx_s_free;
  wire [7:0]  rx_m_data;
  wire        rx_m_valid;
  wire        rx_m_ready;
  wire [15:0] rx_m_count;

  uvhs_vuart_afifo #(
      .WIDTH      (8),
      .ADDR_WIDTH (RX_ADDR_W)
  ) u_rx_afifo (
      .s_clk   (gbus_clk),
      .s_rstn  (afifo_gbus_rstn),
      .s_data  (rx_s_data),
      .s_valid (rx_s_valid),
      .s_ready (rx_s_ready),
      .s_empty (rx_s_empty_unused),
      .s_free  (rx_s_free),
      .m_clk   (cpu_clk),
      .m_rstn  (afifo_cpu_rstn),
      .m_data  (rx_m_data),
      .m_valid (rx_m_valid),
      .m_ready (rx_m_ready),
      .m_count (rx_m_count)
  );

  // ===========================================================================
  // CPU clock domain: NS16550A registers, AXI4 slave, counters
  // ===========================================================================
  reg [7:0]  reg_lcr;
  reg [7:0]  reg_dll;
  reg [7:0]  reg_dlm;
  reg [7:0]  reg_ier;
  reg [7:0]  reg_mcr;
  reg [7:0]  reg_scr;
  reg        reg_fcr_fifo_en;

  reg [31:0] tx_total_cpu;
  reg [31:0] tx_total_gray_cpu;
  reg [31:0] tx_drop_cpu;
  reg [31:0] tx_drop_gray_cpu;

  // CPU-side MCR[4] loopback small FIFO (16 bytes)
  reg [7:0]  cpu_lb_mem [0:15];
  reg [4:0]  cpu_lb_wptr, cpu_lb_rptr;
  wire       cpu_lb_empty = (cpu_lb_wptr == cpu_lb_rptr);
  wire       cpu_lb_full  = (cpu_lb_wptr[4] != cpu_lb_rptr[4]) &&
                            (cpu_lb_wptr[3:0] == cpu_lb_rptr[3:0]);

  wire       mcr_loop = reg_mcr[4];
  wire       dlab     = reg_lcr[7];

  // RX FIFO flush state on cpu_clk:
  // - gbus_rx_draining: host CTRL[3] acknowledged drain (blocks post-clear host
  //   bytes in rx_stage until ack toggles back after 4 consecutive empty cycles)
  // - fcr_rx_draining: CPU FCR[1] 3-phase acknowledged drain (waits for gbus_clk
  //   to flush & freeze rx_stage, then drains u_rx_afifo to 0 for 4 cycles)
  reg [2:0]  gbus_rx_clr_settle;
  reg [2:0]  fcr_rx_clr_settle;
  wire       rx_gbus_clr_req_diff = (gbus_rx_clr_req_csync[1] != gbus_rx_clr_ack_tgl);
  wire       rx_gbus_draining     = afifo_cpu_ready && rx_gbus_clr_req_diff;
  wire       rx_fcr_draining      = afifo_cpu_ready && fcr_rx_clr_busy_cpu &&
                                    (fcr_rx_clr_seen_csync[1] == fcr_rx_clr_req_tgl);
  wire       rx_cpu_flushing      = rx_gbus_draining || rx_fcr_draining;

  // Effective TX readiness on cpu_clk (holds off new pushes during afifo reset or FCR[2] clear)
  wire       tx_push_allowed = afifo_cpu_ready && !fcr_tx_clr_busy_cpu;
  wire       tx_ready_eff    = tx_push_allowed && tx_s_ready;

  wire       rx_avail_cpu = afifo_cpu_ready && !rx_cpu_flushing && !fcr_rx_clr_busy_cpu && rx_m_valid;
  wire       lsr_dr       = ctrl_enable_cpu && (mcr_loop ? !cpu_lb_empty : rx_avail_cpu);
  wire       lsr_thre     = mcr_loop ? !cpu_lb_full :
                            (!ctrl_enable_cpu ||
                             (tx_push_allowed && (ctrl_force_tx_ready_cpu || tx_s_ready)));
  // Intentional Linux 8250_early.c compatibility: earlycon polls (THRE|TEMT)==0x60
  // per character, so TEMT tracks THRE whenever TX FIFO can accept bytes.
  wire       lsr_temt     = mcr_loop ? cpu_lb_empty : lsr_thre;
  wire [7:0] lsr_val      = {1'b0, lsr_temt, lsr_thre, 4'b0000, lsr_dr};
  wire [7:0] msr_val      = mcr_loop ? {reg_mcr[3], reg_mcr[2], reg_mcr[0], reg_mcr[1], 4'b0000} : 8'hB0;

  // Interrupt generation (NS16550A)
  reg        thre_irq_pending;
  reg        tx_s_ready_d;
  reg        tx_s_empty_d;
  reg        thre_rearm_armed;
  reg [5:0]  thre_rearm_cnt;

  wire       rx_irq   = reg_ier[0] && lsr_dr;
  wire       thre_irq = reg_ier[1] && thre_irq_pending;
  wire [3:0] iir_id   = rx_irq   ? 4'b0100 :
                        thre_irq ? 4'b0010 : 4'b0001;
  wire [7:0] iir_val  = {reg_fcr_fifo_en ? 2'b11 : 2'b00, 2'b00, iir_id};

  assign irq_out = ctrl_enable_cpu && (rx_irq || thre_irq);

  // AXI4 write/read state machines
  reg                  wr_active;
  reg                  wr_saw_fcr_rx_clr;
  reg                  wr_wait_fcr_rx_seen;
  reg  [ID_WIDTH-1:0]  wr_id;
  reg  [15:0]          wr_addr;
  reg  [2:0]           wr_size;
  reg  [1:0]           wr_burst;

  reg                  rd_active;
  reg  [ID_WIDTH-1:0]  rd_id;
  reg  [15:0]          rd_addr;
  reg  [7:0]           rd_len_rem;
  reg  [2:0]           rd_size;
  reg  [1:0]           rd_burst;

  wire [15:0] wr_addr_step = (wr_burst == 2'b01) ? (16'd1 << wr_size) : 16'd0;
  wire [15:0] rd_addr_step = (rd_burst == 2'b01) ? (16'd1 << rd_size) : 16'd0;

  // Lane steering for 64-bit AXI4
  wire        axi_wr_lane_hi = wr_addr[2];
  wire [31:0] axi_wdata_32   = axi_wr_lane_hi ? s_wdata[63:32] : s_wdata[31:0];
  wire [3:0]  axi_wstrb_4    = axi_wr_lane_hi ? s_wstrb[7:4]   : s_wstrb[3:0];
  wire [2:0]  axi_wr_reg     = wr_addr[4:2];

  // Stall CPU writes when:
  // - THR write while FCR[2] TX clear is awaiting GBus flush ack OR TX FIFO full & force_tx_ready=0,
  // - Repeated FCR[1] RX clear while previous FCR[1] clear is still draining, OR
  // - Repeated FCR[2] TX clear while previous FCR[2] clear is still draining.
  wire axi_is_thr_wr     = wr_active && s_wvalid && axi_wstrb_4[0] &&
                           (axi_wr_reg == 3'd0) && !dlab && !mcr_loop && ctrl_enable_cpu;
  wire axi_is_fcr_rx_clr = wr_active && s_wvalid && axi_wstrb_4[0] &&
                           (axi_wr_reg == 3'd2) && axi_wdata_32[1];
  wire axi_is_fcr_tx_clr = wr_active && s_wvalid && axi_wstrb_4[0] &&
                           (axi_wr_reg == 3'd2) && axi_wdata_32[2];
  wire axi_wr_stall      = (axi_is_thr_wr &&
                            (!tx_push_allowed || (!tx_s_ready && !ctrl_force_tx_ready_cpu))) ||
                           (axi_is_fcr_rx_clr && (!afifo_cpu_ready || fcr_rx_clr_busy_cpu)) ||
                           (axi_is_fcr_tx_clr && (!afifo_cpu_ready || fcr_tx_clr_busy_cpu));

  assign s_awready = !wr_active && !s_bvalid && !wr_wait_fcr_rx_seen;
  assign s_wready  = wr_active && !axi_wr_stall;
  assign s_bresp   = 2'b00;

  assign s_arready = !rd_active && !s_rvalid;
  assign s_rresp   = 2'b00;

  wire axi_wr_fire  = wr_active && s_wvalid && s_wready && axi_wstrb_4[0];
  wire thr_push_axi = axi_wr_fire && (axi_wr_reg == 3'd0) && !dlab && !mcr_loop && ctrl_enable_cpu;

  assign tx_s_valid = thr_push_axi && tx_ready_eff;
  assign tx_s_data  = axi_wdata_32[7:0];

  // Read beat fire (register read happens when producing the beat into s_rdata)
  wire rd_issue = rd_active && (!s_rvalid || s_rready);
  wire [2:0] axi_rd_reg = rd_addr[4:2];

  wire rbr_pop_axi = rd_issue && (axi_rd_reg == 3'd0) && !dlab && ctrl_enable_cpu;
  assign rx_m_ready = rx_cpu_flushing ? rx_m_valid :
                      (afifo_cpu_ready && !fcr_rx_clr_busy_cpu && rbr_pop_axi && !mcr_loop && rx_m_valid);

  reg [7:0] rd_byte_comb;
  always @(*) begin
    case (axi_rd_reg)
      3'd0: begin
        if (dlab)
          rd_byte_comb = reg_dll;
        else if (!ctrl_enable_cpu)
          rd_byte_comb = 8'h00;
        else if (mcr_loop)
          rd_byte_comb = cpu_lb_empty ? 8'h00 : cpu_lb_mem[cpu_lb_rptr[3:0]];
        else
          rd_byte_comb = rx_avail_cpu ? rx_m_data : 8'h00;
      end
      3'd1:    rd_byte_comb = dlab ? reg_dlm : reg_ier;
      3'd2:    rd_byte_comb = iir_val;
      3'd3:    rd_byte_comb = reg_lcr;
      3'd4:    rd_byte_comb = reg_mcr;
      3'd5:    rd_byte_comb = lsr_val;
      3'd6:    rd_byte_comb = msr_val;
      default: rd_byte_comb = reg_scr;
    endcase
  end

  // CPU-side FIFO CDC handshake & counters (reset on combined afifo_cpu_rstn)
  always @(posedge cpu_clk or negedge afifo_cpu_rstn) begin
    if (!afifo_cpu_rstn) begin
      fcr_tx_clr_req_tgl    <= 1'b0;
      fcr_tx_clr_ack_csync  <= 2'b00;
      gbus_rx_clr_req_csync <= 2'b00;
      gbus_rx_clr_ack_tgl   <= 1'b0;
      gbus_rx_clr_settle    <= 3'd0;
      fcr_rx_clr_req_tgl    <= 1'b0;
      fcr_rx_clr_seen_csync <= 2'b00;
      fcr_rx_clr_ack_tgl    <= 1'b0;
      fcr_rx_clr_settle     <= 3'd0;
      tx_total_cpu          <= 32'd0;
      tx_total_gray_cpu     <= 32'd0;
      tx_drop_cpu           <= 32'd0;
      tx_drop_gray_cpu      <= 32'd0;
    end else begin
      fcr_tx_clr_ack_csync  <= {fcr_tx_clr_ack_csync[0], fcr_tx_clr_ack_tgl};
      gbus_rx_clr_req_csync <= {gbus_rx_clr_req_csync[0], gbus_rx_clr_req_tgl};
      fcr_rx_clr_seen_csync <= {fcr_rx_clr_seen_csync[0], fcr_rx_clr_seen_tgl};

      // Host CTRL[3] acknowledged RX FIFO drain (write side frozen in rx_stage).
      // Require 4 consecutive cpu_clk cycles with rx_m_count==0 (resetting on
      // any late-arriving wgray byte) before toggling ack.
      if (rx_gbus_clr_req_diff) begin
        if (rx_m_count != 16'd0) begin
          gbus_rx_clr_settle <= 3'd0;
        end else if (gbus_rx_clr_settle < 3'd4) begin
          gbus_rx_clr_settle <= gbus_rx_clr_settle + 3'd1;
        end else begin
          gbus_rx_clr_ack_tgl <= gbus_rx_clr_req_csync[1];
          gbus_rx_clr_settle  <= 3'd0;
        end
      end else begin
        gbus_rx_clr_settle <= 3'd0;
      end

      // CPU FCR[1] 3-phase acknowledged RX clear (covers accepted rx_stage + full 2049 FIFO).
      // Guarded by afifo_cpu_ready so no clear request is generated during reset release.
      if (axi_wr_fire && afifo_cpu_ready && (axi_wr_reg == 3'd2) && axi_wdata_32[1] && !fcr_rx_clr_busy_cpu) begin
        fcr_rx_clr_req_tgl <= ~fcr_rx_clr_req_tgl;
        fcr_rx_clr_settle  <= 3'd0;
      end else if (rx_fcr_draining) begin
        if (rx_m_count != 16'd0) begin
          fcr_rx_clr_settle <= 3'd0;
        end else if (fcr_rx_clr_settle < 3'd4) begin
          fcr_rx_clr_settle <= fcr_rx_clr_settle + 3'd1;
        end else begin
          fcr_rx_clr_ack_tgl <= fcr_rx_clr_req_tgl;
          fcr_rx_clr_settle  <= 3'd0;
        end
      end else begin
        fcr_rx_clr_settle <= 3'd0;
      end

      // CPU FCR[2] acknowledged TX FIFO clear request
      if (axi_wr_fire && afifo_cpu_ready && (axi_wr_reg == 3'd2) && axi_wdata_32[2] && !fcr_tx_clr_busy_cpu) begin
        fcr_tx_clr_req_tgl <= ~fcr_tx_clr_req_tgl;
      end

      // TX counters
      if (thr_push_axi) begin
        if (tx_ready_eff) begin
          tx_total_cpu      <= tx_total_cpu + 32'd1;
          tx_total_gray_cpu <= bin2gray32(tx_total_cpu + 32'd1);
        end else begin
          tx_drop_cpu       <= tx_drop_cpu + 32'd1;
          tx_drop_gray_cpu  <= bin2gray32(tx_drop_cpu + 32'd1);
        end
      end
    end
  end

  // CPU-side NS16550A registers & AXI4 slave FSM (reset only on cpu_rstn)
  always @(posedge cpu_clk or negedge cpu_rstn) begin
    if (!cpu_rstn) begin
      reg_lcr          <= 8'h03;
      reg_dll          <= 8'h01;
      reg_dlm          <= 8'h00;
      reg_ier          <= 8'h00;
      reg_mcr          <= 8'h00;
      reg_scr          <= 8'h00;
      reg_fcr_fifo_en  <= 1'b0;
      cpu_lb_wptr      <= 5'd0;
      cpu_lb_rptr      <= 5'd0;
      thre_irq_pending <= 1'b0;
      tx_s_ready_d     <= 1'b1;
      tx_s_empty_d     <= 1'b1;
      thre_rearm_armed <= 1'b0;
      thre_rearm_cnt   <= 6'd0;
      wr_active           <= 1'b0;
      wr_saw_fcr_rx_clr   <= 1'b0;
      wr_wait_fcr_rx_seen <= 1'b0;
      wr_id               <= {ID_WIDTH{1'b0}};
      wr_addr          <= 16'd0;
      wr_size          <= 3'd0;
      wr_burst         <= 2'd0;
      s_bid            <= {ID_WIDTH{1'b0}};
      s_bvalid         <= 1'b0;
      rd_active        <= 1'b0;
      rd_id            <= {ID_WIDTH{1'b0}};
      rd_addr          <= 16'd0;
      rd_len_rem       <= 8'd0;
      rd_size          <= 3'd0;
      rd_burst         <= 2'd0;
      s_rid            <= {ID_WIDTH{1'b0}};
      s_rdata          <= 64'd0;
      s_rlast          <= 1'b0;
      s_rvalid         <= 1'b0;
    end else begin
      tx_s_ready_d <= tx_ready_eff;
      tx_s_empty_d <= tx_s_empty;

      // Default THRE IRQ edge / re-arm triggers (may be overridden by IER/IIR/THR below)
      if ((tx_ready_eff && !tx_s_ready_d) || (tx_s_empty && !tx_s_empty_d)) begin
        if (reg_ier[1]) begin
          thre_irq_pending <= 1'b1;
          thre_rearm_armed <= 1'b0;
        end
      end else if (thre_rearm_armed) begin
        if (thre_rearm_cnt == 6'd63) begin
          if (reg_ier[1] && lsr_thre) begin
            thre_irq_pending <= 1'b1;
            thre_rearm_armed <= 1'b0;
          end
        end else begin
          thre_rearm_cnt <= thre_rearm_cnt + 6'd1;
        end
      end

      // AXI4 Write channel handling
      if (s_bvalid && s_bready) begin
        s_bvalid <= 1'b0;
      end

      // Complete held FCR[1] write response once gbus_clk has observed & flushed
      // pre-clear rx_stage (or immediately if afifo is held in reset).
      if (wr_wait_fcr_rx_seen &&
          (!afifo_cpu_ready || (fcr_rx_clr_seen_csync[1] == fcr_rx_clr_req_tgl))) begin
        wr_wait_fcr_rx_seen <= 1'b0;
        s_bvalid            <= 1'b1;
        s_bid               <= wr_id;
      end

      if (s_awvalid && s_awready) begin
        wr_active         <= 1'b1;
        wr_saw_fcr_rx_clr <= 1'b0;
        wr_id             <= s_awid;
        wr_addr           <= s_awaddr;
        wr_size           <= s_awsize;
        wr_burst          <= s_awburst;
      end

      if (wr_active && s_wvalid && s_wready) begin
        if (axi_wstrb_4[0]) begin
          case (axi_wr_reg)
            3'd0: begin
              if (dlab) begin
                reg_dll <= axi_wdata_32[7:0];
              end else if (ctrl_enable_cpu) begin
                thre_irq_pending <= 1'b0;
                thre_rearm_armed <= reg_ier[1];
                thre_rearm_cnt   <= 6'd0;
                if (mcr_loop && !cpu_lb_full) begin
                  cpu_lb_mem[cpu_lb_wptr[3:0]] <= axi_wdata_32[7:0];
                  cpu_lb_wptr                  <= cpu_lb_wptr + 5'd1;
                end
              end
            end
            3'd1: begin
              if (dlab) begin
                reg_dlm <= axi_wdata_32[7:0];
              end else begin
                reg_ier <= {4'b0000, axi_wdata_32[3:0]};
                if (axi_wdata_32[1]) begin
                  if (lsr_thre) begin
                    thre_irq_pending <= 1'b1;
                    thre_rearm_armed <= 1'b0;
                  end
                end else begin
                  thre_irq_pending <= 1'b0;
                  thre_rearm_armed <= 1'b0;
                end
              end
            end
            3'd2: begin
              // FCR
              reg_fcr_fifo_en <= axi_wdata_32[0];
              if (axi_wdata_32[1] || axi_wdata_32[2]) begin
                cpu_lb_wptr <= 5'd0;
                cpu_lb_rptr <= 5'd0;
              end
            end
            3'd3: reg_lcr <= axi_wdata_32[7:0];
            3'd4: reg_mcr <= {3'b000, axi_wdata_32[4:0]};
            3'd7: reg_scr <= axi_wdata_32[7:0];
            default: ;
          endcase
        end

        if (s_wlast) begin
          wr_active         <= 1'b0;
          wr_saw_fcr_rx_clr <= 1'b0;
          if ((wr_saw_fcr_rx_clr ||
               (axi_wstrb_4[0] && (axi_wr_reg == 3'd2) && axi_wdata_32[1])) &&
              afifo_cpu_ready) begin
            wr_wait_fcr_rx_seen <= 1'b1;
          end else begin
            s_bvalid <= 1'b1;
            s_bid    <= wr_id;
          end
        end else begin
          if (axi_wstrb_4[0] && (axi_wr_reg == 3'd2) && axi_wdata_32[1] && afifo_cpu_ready) begin
            wr_saw_fcr_rx_clr <= 1'b1;
          end
          wr_addr <= wr_addr + wr_addr_step;
        end
      end

      // AXI4 Read channel handling
      if (s_rvalid && s_rready && !rd_active) begin
        s_rvalid <= 1'b0;
      end

      if (s_arvalid && s_arready) begin
        rd_active  <= 1'b1;
        rd_id      <= s_arid;
        rd_addr    <= s_araddr;
        rd_len_rem <= s_arlen;
        rd_size    <= s_arsize;
        rd_burst   <= s_arburst;
      end

      if (rd_issue) begin
        s_rvalid <= 1'b1;
        s_rid    <= rd_id;
        s_rdata  <= {24'd0, rd_byte_comb, 24'd0, rd_byte_comb};
        s_rlast  <= (rd_len_rem == 8'd0);

        if (rbr_pop_axi && mcr_loop && !cpu_lb_empty) begin
          cpu_lb_rptr <= cpu_lb_rptr + 5'd1;
        end
        if ((axi_rd_reg == 3'd2) && !rx_irq && thre_irq) begin
          thre_irq_pending <= 1'b0;
        end

        if (rd_len_rem == 8'd0) begin
          rd_active <= 1'b0;
        end else begin
          rd_len_rem <= rd_len_rem - 8'd1;
          rd_addr    <= rd_addr + rd_addr_step;
        end
      end
    end
  end

  // ===========================================================================
  // GBus clock domain (ref_clk_i): CDC stats, hw_loopback FIFO, RX staging,
  // acknowledged/snapshot clear boundaries, 64-entry read queue, TX_POP_PACKED
  // ===========================================================================
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [31:0] tx_total_gsync1, tx_total_gsync2;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [31:0] tx_drop_gsync1,  tx_drop_gsync2;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [24:0] diag_gsync1,     diag_gsync2;

  reg [2:0]  fcr_tx_clr_settle;
  reg [1:0]  tx_snap_arm;
  reg [15:0] tx_snap_flush_rem;
  reg [31:0] tx_drop_base;

  wire fcr_tx_clr_req_diff = (fcr_tx_clr_req_gsync[1] != fcr_tx_clr_ack_tgl);
  wire tx_fcr_draining     = afifo_gbus_ready && fcr_tx_clr_req_diff;
  wire tx_snap_arming      = afifo_gbus_ready && (tx_snap_arm != 2'd0);
  wire tx_snap_draining    = afifo_gbus_ready && (tx_snap_flush_rem != 16'd0);
  wire tx_gbus_flushing    = tx_fcr_draining || tx_snap_draining;

  wire [31:0] tx_total_gbus    = gray2bin32(tx_total_gsync2);
  wire [31:0] tx_drop_raw_gbus = gray2bin32(tx_drop_gsync2);
  wire [31:0] tx_drop_cnt_gbus = tx_drop_raw_gbus - tx_drop_base;

  reg  [31:0] rx_total_cnt;
  reg  [31:0] rx_drop_cnt;

  // CSR write decode
  wire wr_is_ctrl    = csr_wr_en && (csr_wr_addr == REG_CTRL);
  wire wr_is_rx_push = csr_wr_en && ((csr_wr_addr == REG_RX_PUSH_PACKED) ||
                                     ((csr_wr_addr >= REG_BURST_BASE) && (csr_wr_addr[1:0] == 2'b00)));
  wire wr_is_tx_drop = csr_wr_en && (csr_wr_addr == REG_TX_DROP_CNT);
  wire wr_is_rx_drop = csr_wr_en && (csr_wr_addr == REG_RX_DROP_CNT);

  wire host_tx_clr_pulse = wr_is_ctrl && csr_wdata[2];
  wire host_rx_clr_pulse = wr_is_ctrl && csr_wdata[3];

  // CDC stats & clear handshake registers reset on combined afifo_gbus_rstn
  always @(posedge gbus_clk or negedge afifo_gbus_rstn) begin
    if (!afifo_gbus_rstn) begin
      tx_total_gsync1       <= 32'd0;
      tx_total_gsync2       <= 32'd0;
      tx_drop_gsync1        <= 32'd0;
      tx_drop_gsync2        <= 32'd0;
      diag_gsync1           <= 25'd0;
      diag_gsync2           <= 25'd0;
      tx_drop_base          <= 32'd0;
      fcr_tx_clr_req_gsync  <= 2'b00;
      fcr_tx_clr_ack_tgl    <= 1'b0;
      fcr_tx_clr_settle     <= 3'd0;
      tx_snap_arm           <= 2'd0;
      tx_snap_flush_rem     <= 16'd0;
      gbus_rx_clr_req_tgl   <= 1'b0;
      gbus_rx_clr_ack_gsync <= 2'b00;
      fcr_rx_clr_req_gsync  <= 2'b00;
      fcr_rx_clr_seen_tgl   <= 1'b0;
      fcr_rx_clr_ack_gsync  <= 2'b00;
    end else begin
      tx_total_gsync1       <= tx_total_gray_cpu;
      tx_total_gsync2       <= tx_total_gsync1;
      tx_drop_gsync1        <= tx_drop_gray_cpu;
      tx_drop_gsync2        <= tx_drop_gsync1;
      diag_gsync1           <= {irq_out, lsr_val, reg_ier, reg_lcr};
      diag_gsync2           <= diag_gsync1;
      fcr_tx_clr_req_gsync  <= {fcr_tx_clr_req_gsync[0], fcr_tx_clr_req_tgl};
      gbus_rx_clr_ack_gsync <= {gbus_rx_clr_ack_gsync[0], gbus_rx_clr_ack_tgl};
      fcr_rx_clr_req_gsync  <= {fcr_rx_clr_req_gsync[0], fcr_rx_clr_req_tgl};
      fcr_rx_clr_ack_gsync  <= {fcr_rx_clr_ack_gsync[0], fcr_rx_clr_ack_tgl};

      if (fcr_rx_clr_edge) begin
        fcr_rx_clr_seen_tgl <= fcr_rx_clr_req_gsync[1];
      end

      if (wr_is_tx_drop && (csr_wdata != 32'd0)) begin
        tx_drop_base <= tx_drop_raw_gbus;
      end

      // CPU FCR[2] acknowledged TX FIFO drain (write side frozen on cpu_clk).
      // Require 4 consecutive gbus_clk cycles with tx_m_count==0 (resetting on
      // any late-arriving wgray byte) before toggling ack.
      if (fcr_tx_clr_req_diff) begin
        tx_snap_arm       <= 2'd0;
        tx_snap_flush_rem <= 16'd0;
        if (tx_m_count != 16'd0) begin
          fcr_tx_clr_settle <= 3'd0;
        end else if (fcr_tx_clr_settle < 3'd4) begin
          fcr_tx_clr_settle <= fcr_tx_clr_settle + 3'd1;
        end else begin
          fcr_tx_clr_ack_tgl <= fcr_tx_clr_req_gsync[1];
          fcr_tx_clr_settle  <= 3'd0;
        end
      end else begin
        fcr_tx_clr_settle <= 3'd0;
        // Host CTRL[2] wgray-settled snapshot-count TX drain (non-loopback)
        if (host_tx_clr_pulse && !ctrl_hw_loopback) begin
          tx_snap_arm       <= 2'd1;
          tx_snap_flush_rem <= 16'd0;
        end else if (tx_snap_arm == 2'd1) begin
          tx_snap_arm <= 2'd2;
        end else if (tx_snap_arm == 2'd2) begin
          tx_snap_arm       <= 2'd0;
          tx_snap_flush_rem <= tx_m_count;
        end else if (tx_snap_draining && tx_m_valid) begin
          tx_snap_flush_rem <= tx_snap_flush_rem - 16'd1;
        end
      end

      // Host CTRL[3] acknowledged RX FIFO clear request (non-loopback)
      if (host_rx_clr_pulse && !ctrl_hw_loopback && !gbus_rx_clr_busy_gbus) begin
        gbus_rx_clr_req_tgl <= ~gbus_rx_clr_req_tgl;
      end
    end
  end

  // Dedicated gbus_clk-domain hw_loopback BRAM FIFO
  // Preserved across CPU reset/clock-gating for board bring-up diagnostics.
  (* ram_style = "block" *) reg [7:0] lb_mem [0:LB_DEPTH-1];
  reg [LB_PTR_W-1:0] lb_wptr, lb_rptr;
  reg [7:0]          lb_out_data;
  reg                lb_out_valid;

  wire [LB_PTR_W-1:0] lb_used_ram  = lb_wptr - lb_rptr;
  wire                lb_ram_ne    = (lb_wptr != lb_rptr);
  wire                lb_full      = (lb_used_ram >= LB_DEPTH[LB_PTR_W-1:0]);
  wire [15:0]         lb_count_raw = {{(16-LB_PTR_W){1'b0}}, lb_used_ram} + {15'b0, lb_out_valid};
  wire [15:0]         lb_count     = (lb_count_raw > LB_DEPTH[15:0]) ? LB_DEPTH[15:0] : lb_count_raw;
  wire [15:0]         lb_free      = (lb_used_ram >= LB_DEPTH[LB_PTR_W-1:0]) ?
                                     16'd0 : (LB_DEPTH[15:0] - {{(16-LB_PTR_W){1'b0}}, lb_used_ram});

  wire       lb_push_valid;
  wire [7:0] lb_push_data;
  wire       lb_pop_ready;
  wire       lb_clear = host_tx_clr_pulse || host_rx_clr_pulse;

  always @(posedge gbus_clk) begin
    if (lb_push_valid && !lb_full) begin
      lb_mem[lb_wptr[LB_ADDR_W-1:0]] <= lb_push_data;
    end
    if (!lb_clear && (!lb_out_valid || lb_pop_ready) && lb_ram_ne) begin
      lb_out_data <= lb_mem[lb_rptr[LB_ADDR_W-1:0]];
    end
  end

  always @(posedge gbus_clk or negedge gbus_rstn) begin
    if (!gbus_rstn) begin
      lb_wptr      <= {LB_PTR_W{1'b0}};
      lb_rptr      <= {LB_PTR_W{1'b0}};
      lb_out_valid <= 1'b0;
    end else if (lb_clear) begin
      lb_wptr      <= {LB_PTR_W{1'b0}};
      lb_rptr      <= {LB_PTR_W{1'b0}};
      lb_out_valid <= 1'b0;
    end else begin
      if (lb_push_valid && !lb_full) begin
        lb_wptr <= lb_wptr + {{(LB_PTR_W-1){1'b0}}, 1'b1};
      end
      if (!lb_out_valid || lb_pop_ready) begin
        if (lb_ram_ne) begin
          lb_rptr      <= lb_rptr + {{(LB_PTR_W-1){1'b0}}, 1'b1};
          lb_out_valid <= 1'b1;
        end else begin
          lb_out_valid <= 1'b0;
        end
      end
    end
  end

  // RX_PUSH_PACKED 64-entry staging queue (handles back-to-back burst writes AND
  // safely buffers post-clear RX bytes while waiting for CTRL[3] CPU flush ack!)
  reg [25:0] rx_stage_mem [0:63]; // {nbytes[1:0], b2[7:0], b1[7:0], b0[7:0]}
  reg [6:0]  rx_stage_wptr, rx_stage_rptr;
  reg [1:0]  rx_stage_byte_idx;
  reg [15:0] rx_stage_pending_bytes;

  wire        rx_stage_empty    = (rx_stage_wptr == rx_stage_rptr);
  wire        rx_stage_full     = (rx_stage_wptr[6] != rx_stage_rptr[6]) &&
                                  (rx_stage_wptr[5:0] == rx_stage_rptr[5:0]);
  wire [6:0]  rx_stage_used_ent = rx_stage_wptr - rx_stage_rptr;
  wire [6:0]  rx_stage_free_ent = 7'd64 - rx_stage_used_ent;
  wire [25:0] rx_stage_head     = rx_stage_mem[rx_stage_rptr[5:0]];
  wire [1:0]  rx_stage_head_n   = rx_stage_head[25:24];
  wire [7:0]  rx_stage_cur_byte = (rx_stage_byte_idx == 2'd0) ? rx_stage_head[7:0]  :
                                  (rx_stage_byte_idx == 2'd1) ? rx_stage_head[15:8] :
                                                                rx_stage_head[23:16];

  // Hold drain into u_rx_afifo on host_rx_clr_pulse / fcr_rx_clr_edge AND while
  // either CTRL[3] or FCR[1] RX clear is awaiting CPU ack so no pre-clear byte leaks.
  wire rx_stage_drain_frozen = host_rx_clr_pulse || gbus_rx_clr_busy_gbus ||
                               fcr_rx_clr_edge || fcr_rx_clr_hold_gbus;
  wire rx_stage_dst_ready  = !host_rx_clr_pulse &&
                             (ctrl_hw_loopback ? !lb_full :
                              (afifo_gbus_ready && !rx_stage_drain_frozen && rx_s_ready));
  wire rx_stage_drain_fire = !rx_stage_empty && rx_stage_dst_ready;

  assign lb_push_valid = ctrl_hw_loopback && rx_stage_drain_fire;
  assign lb_push_data  = rx_stage_cur_byte;
  assign rx_s_valid    = !ctrl_hw_loopback && rx_stage_drain_fire;
  assign rx_s_data     = rx_stage_cur_byte;

  // Report conservative guaranteed RX credits:
  // - Whenever rx_stage drain is frozen OR rx_stage still holds queued backlog
  //   (including immediately after unfreezing!), cap STATUS.rx_free to
  //   min(rx_norm_avail, rx_stage_free_ent) so a subsequent packed burst can NEVER
  //   overflow rx_stage despite positive advertised byte credits.
  // - When rx_stage is empty and unfrozen, report full RX FIFO availability (0..2048).
  wire [15:0] rx_norm_free    = ctrl_hw_loopback ? lb_free :
                                (afifo_gbus_ready ? rx_s_free : 16'd0);
  wire [15:0] rx_norm_avail   = (rx_norm_free > rx_stage_pending_bytes) ?
                                (rx_norm_free - rx_stage_pending_bytes) : 16'd0;
  wire [15:0] rx_stage_cap16  = {9'd0, rx_stage_free_ent};
  wire [15:0] rx_capped_avail = (rx_norm_avail < rx_stage_cap16) ? rx_norm_avail : rx_stage_cap16;
  wire        rx_stage_has_q  = (rx_stage_used_ent != 7'd0);
  wire [15:0] status_rx_free  = ctrl_hw_loopback ?
                                (rx_stage_full ? 16'd0 : (rx_stage_has_q ? rx_capped_avail : rx_norm_avail)) :
                                (!afifo_gbus_ready || rx_stage_full) ? 16'd0 :
                                rx_stage_drain_frozen ? rx_stage_cap16 :
                                rx_stage_has_q ? rx_capped_avail :
                                rx_norm_avail;

  localparam [15:0] TX_DEPTH_U16 = 16'd1 << TX_ADDR_W;
  wire [15:0] tx_vis_count    = (tx_m_count > tx_snap_flush_rem) ? (tx_m_count - tx_snap_flush_rem) : 16'd0;
  wire [15:0] status_tx_count = ctrl_hw_loopback ? lb_count :
                                (!afifo_gbus_ready || tx_fcr_draining || tx_snap_arming) ? 16'd0 :
                                (tx_vis_count > TX_DEPTH_U16) ? TX_DEPTH_U16 : tx_vis_count;

  wire [1:0] push_nbytes = csr_wdata[25:24];
  wire       push_accept = wr_is_rx_push && (push_nbytes != 2'd0) &&
                           (ctrl_hw_loopback || afifo_gbus_ready) &&
                           ((!ctrl_hw_loopback && fcr_rx_clr_edge) ? 1'b1 :
                            (!rx_stage_full &&
                             (rx_stage_drain_frozen ? ({9'd0, rx_stage_free_ent} >= 16'd1) :
                                                      (rx_norm_avail >= {14'd0, push_nbytes}))));
  wire       push_drop   = wr_is_rx_push && (push_nbytes != 2'd0) && !push_accept;

  // ---------------------------------------------------------------------------
  // Single-outstanding-read CSR Response & Atomic TX_POP_PACKED FSM
  // (Upstream uvhs_io_csr_hub serializes GeneralBD bursts 1-at-a-time.)
  // ---------------------------------------------------------------------------
  localparam [2:0] R_IDLE     = 3'd0;
  localparam [2:0] R_POP_B0   = 3'd1;
  localparam [2:0] R_POP_B1   = 3'd2;
  localparam [2:0] R_POP_B2   = 3'd3;
  localparam [2:0] R_POP_DONE = 3'd4;

  reg [2:0] rd_fsm;
  reg [7:0] pop_b0, pop_b1, pop_b2;

  wire       src_valid = ctrl_hw_loopback ? lb_out_valid : (afifo_gbus_ready && tx_m_valid);
  wire [7:0] src_data  = ctrl_hw_loopback ? lb_out_data  : tx_m_data;

  // Wait if flushing/arming TX clear or (in hw_loopback) draining staged RX bytes
  wire pop_wait_ready = (!ctrl_hw_loopback && (tx_gbus_flushing || tx_snap_arming)) ||
                        (ctrl_hw_loopback && (rx_stage_pending_bytes != 16'd0));

  wire pop_take_byte = !pop_wait_ready && src_valid &&
                       ((rd_fsm == R_POP_B0) || (rd_fsm == R_POP_B1) || (rd_fsm == R_POP_B2));

  assign tx_m_ready   = tx_gbus_flushing ? tx_m_valid : (!ctrl_hw_loopback && pop_take_byte);
  assign lb_pop_ready = ctrl_hw_loopback && pop_take_byte;

  wire rd_is_tx_pop = (csr_rd_addr == REG_TX_POP_PACKED) ||
                      ((csr_rd_addr >= REG_BURST_BASE) && (csr_rd_addr[1:0] == 2'b00));

  always @(posedge gbus_clk or negedge gbus_rstn) begin
    if (!gbus_rstn) begin
      ctrl_enable            <= 1'b1;
      ctrl_force_tx_ready    <= 1'b0;
      ctrl_hw_loopback       <= 1'b0;
      rx_total_cnt           <= 32'd0;
      rx_drop_cnt            <= 32'd0;
      rx_stage_wptr          <= 7'd0;
      rx_stage_rptr          <= 7'd0;
      rx_stage_byte_idx      <= 2'd0;
      rx_stage_pending_bytes <= 16'd0;
      rd_fsm                 <= R_IDLE;
      pop_b0                 <= 8'd0;
      pop_b1                 <= 8'd0;
      pop_b2                 <= 8'd0;
      csr_rdata              <= 32'd0;
      csr_rdata_vld          <= 1'b0;
    end else begin
      csr_rdata_vld <= 1'b0;

      // Preserve rx_stage when hw_loopback=1 even during CPU reset;
      // flush pre-clear rx_stage on CPU reset (non-loopback), host CTRL[3], or CPU FCR[1].
      // On FCR[1] edge, discard all pre-clear staged entries while retaining any
      // brand-new RX_PUSH_PACKED arriving on that exact cycle as entry 0.
      if ((!afifo_gbus_ready && !ctrl_hw_loopback) || host_rx_clr_pulse) begin
        rx_stage_wptr          <= 7'd0;
        rx_stage_rptr          <= 7'd0;
        rx_stage_byte_idx      <= 2'd0;
        rx_stage_pending_bytes <= 16'd0;
      end else if (!ctrl_hw_loopback && fcr_rx_clr_edge) begin
        rx_stage_rptr          <= 7'd0;
        rx_stage_byte_idx      <= 2'd0;
        if (push_accept) begin
          rx_stage_mem[0]        <= csr_wdata[25:0];
          rx_stage_wptr          <= 7'd1;
          rx_stage_pending_bytes <= {14'd0, push_nbytes};
        end else begin
          rx_stage_wptr          <= 7'd0;
          rx_stage_pending_bytes <= 16'd0;
        end
      end else begin
        if (push_accept) begin
          rx_stage_mem[rx_stage_wptr[5:0]] <= csr_wdata[25:0];
          rx_stage_wptr                    <= rx_stage_wptr + 7'd1;
        end
        if (rx_stage_drain_fire) begin
          if (({1'b0, rx_stage_byte_idx} + 3'd1) >= {1'b0, rx_stage_head_n}) begin
            rx_stage_rptr     <= rx_stage_rptr + 7'd1;
            rx_stage_byte_idx <= 2'd0;
          end else begin
            rx_stage_byte_idx <= rx_stage_byte_idx + 2'd1;
          end
        end
        case ({push_accept, rx_stage_drain_fire})
          2'b10: rx_stage_pending_bytes <= rx_stage_pending_bytes + {14'd0, push_nbytes};
          2'b01: rx_stage_pending_bytes <= rx_stage_pending_bytes - 16'd1;
          2'b11: rx_stage_pending_bytes <= rx_stage_pending_bytes + {14'd0, push_nbytes} - 16'd1;
          default: ;
        endcase
      end

      // Control & W1C register writes
      if (wr_is_ctrl) begin
        ctrl_enable         <= csr_wdata[0];
        ctrl_force_tx_ready <= csr_wdata[1];
        ctrl_hw_loopback    <= csr_wdata[4];
      end
      if (push_accept) begin
        rx_total_cnt <= rx_total_cnt + {30'd0, push_nbytes};
      end
      if (wr_is_rx_drop && (csr_wdata != 32'd0)) begin
        rx_drop_cnt <= push_drop ? {30'd0, push_nbytes} : 32'd0;
      end else if (push_drop) begin
        rx_drop_cnt <= rx_drop_cnt + {30'd0, push_nbytes};
      end

      // Process serialized CSR reads (one outstanding read at a time)
      case (rd_fsm)
        R_IDLE: begin
          if (csr_rd_en) begin
            if (rd_is_tx_pop) begin
              rd_fsm <= R_POP_B0;
            end else begin
              csr_rdata_vld <= 1'b1;
              case (csr_rd_addr)
                REG_CTRL:         csr_rdata <= {27'd0, ctrl_hw_loopback, 2'b00, ctrl_force_tx_ready, ctrl_enable};
                REG_STATUS:       csr_rdata <= {status_rx_free, status_tx_count};
                REG_TX_DROP_CNT:  csr_rdata <= tx_drop_cnt_gbus;
                REG_TX_TOTAL_CNT: csr_rdata <= tx_total_gbus;
                REG_RX_TOTAL_CNT: csr_rdata <= rx_total_cnt;
                REG_RX_DROP_CNT:  csr_rdata <= rx_drop_cnt;
                REG_UART_DIAG:    csr_rdata <= {7'd0, diag_gsync2};
                default:          csr_rdata <= 32'd0;
              endcase
            end
          end
        end

        R_POP_B0: begin
          if (!pop_wait_ready) begin
            if (src_valid) begin
              pop_b0 <= src_data;
              rd_fsm <= R_POP_B1;
            end else begin
              csr_rdata     <= 32'd0;
              csr_rdata_vld <= 1'b1;
              rd_fsm        <= R_IDLE;
            end
          end
        end

        R_POP_B1: begin
          if (!pop_wait_ready && src_valid) begin
            pop_b1 <= src_data;
            rd_fsm <= R_POP_B2;
          end else begin
            csr_rdata     <= {1'b0, 5'd0, 2'd1, 8'd0, 8'd0, pop_b0};
            csr_rdata_vld <= 1'b1;
            rd_fsm        <= R_IDLE;
          end
        end

        R_POP_B2: begin
          if (!pop_wait_ready && src_valid) begin
            pop_b2 <= src_data;
            rd_fsm <= R_POP_DONE;
          end else begin
            csr_rdata     <= {1'b0, 5'd0, 2'd2, 8'd0, pop_b1, pop_b0};
            csr_rdata_vld <= 1'b1;
            rd_fsm        <= R_IDLE;
          end
        end

        R_POP_DONE: begin
          csr_rdata     <= {(!pop_wait_ready && src_valid), 5'd0, 2'd3, pop_b2, pop_b1, pop_b0};
          csr_rdata_vld <= 1'b1;
          rd_fsm        <= R_IDLE;
        end

        default: rd_fsm <= R_IDLE;
      endcase
    end
  end

  wire _unused_ok = &{1'b0, tx_s_free_unused, rx_s_empty_unused,
                      s_awlen, s_awaddr[15:5], s_awaddr[1:0], s_araddr[15:5], s_araddr[1:0],
                      axi_wdata_32[31:8], axi_wstrb_4[3:1]};
endmodule
