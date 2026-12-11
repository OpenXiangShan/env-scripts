`timescale 1ns/1ps

// AXI4-Lite clock crossing built from uvhs_async_fifo.  AW/W assemble on the
// slave clock, then one write and one read outstanding cross the FIFOs.
module uvhs_axilite_cdc_bridge #(
    parameter integer ADDR_WIDTH = 32,
    parameter integer DATA_WIDTH = 32,
    // Optional m_clk holdoff after a HOST_IO_CFG_RESET (addr 0, wdata[0]=1)
    // write completes B, keeping subsequent requests out of SimTop's 10-cycle
    // synchronous cfgReset window on XDMAConfigBar.
    parameter integer CFG_RESET_HOLDOFF = 0
) (
    input  wire                      s_clk,
    input  wire                      s_resetn,
    input  wire [ADDR_WIDTH-1:0]     s_awaddr,
    input  wire [2:0]                s_awprot,
    input  wire                      s_awvalid,
    output wire                      s_awready,
    input  wire [DATA_WIDTH-1:0]     s_wdata,
    input  wire [DATA_WIDTH/8-1:0]   s_wstrb,
    input  wire                      s_wvalid,
    output wire                      s_wready,
    output wire [1:0]                s_bresp,
    output wire                      s_bvalid,
    input  wire                      s_bready,
    input  wire [ADDR_WIDTH-1:0]     s_araddr,
    input  wire [2:0]                s_arprot,
    input  wire                      s_arvalid,
    output wire                      s_arready,
    output wire [DATA_WIDTH-1:0]     s_rdata,
    output wire [1:0]                s_rresp,
    output wire                      s_rvalid,
    input  wire                      s_rready,

    input  wire                      m_clk,
    input  wire                      m_resetn,
    output wire [ADDR_WIDTH-1:0]     m_awaddr,
    output wire [2:0]                m_awprot,
    output wire                      m_awvalid,
    input  wire                      m_awready,
    output wire [DATA_WIDTH-1:0]     m_wdata,
    output wire [DATA_WIDTH/8-1:0]   m_wstrb,
    output wire                      m_wvalid,
    input  wire                      m_wready,
    input  wire [1:0]                m_bresp,
    input  wire                      m_bvalid,
    output wire                      m_bready,
    output wire [ADDR_WIDTH-1:0]     m_araddr,
    output wire [2:0]                m_arprot,
    output wire                      m_arvalid,
    input  wire                      m_arready,
    input  wire [DATA_WIDTH-1:0]     m_rdata,
    input  wire [1:0]                m_rresp,
    input  wire                      m_rvalid,
    output wire                      m_rready
);

    localparam integer STRB_WIDTH = DATA_WIDTH / 8;
    localparam integer WRITE_REQ_WIDTH = ADDR_WIDTH + 3 + DATA_WIDTH + STRB_WIDTH;
    localparam integer READ_REQ_WIDTH = ADDR_WIDTH + 3;
    localparam integer READ_RESP_WIDTH = DATA_WIDTH + 2;
    localparam [1:0] AXI_RESP_SLVERR = 2'b10;

    // Cross-domain reset coordination:
    // Asserting either s_resetn (rstn_sw4) or m_resetn (sys_rstn/rstn_sw6)
    // alone must clear both ends of all four async FIFOs so stale pointers
    // never replay completed BAR writes or reads.  Each synchronizer uses only
    // a single primary async reset pin (no combinational reset gating).
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *)
    reg m_rstn_in_s1, m_rstn_in_s2, m_rstn_in_s3;
    always @(posedge s_clk or negedge m_resetn) begin
      if (!m_resetn) begin
        m_rstn_in_s1 <= 1'b0;
        m_rstn_in_s2 <= 1'b0;
        m_rstn_in_s3 <= 1'b0;
      end else begin
        m_rstn_in_s1 <= 1'b1;
        m_rstn_in_s2 <= m_rstn_in_s1;
        m_rstn_in_s3 <= m_rstn_in_s2;
      end
    end

    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *)
    reg s_rstn_in_m1, s_rstn_in_m2, s_rstn_in_m3;
    always @(posedge m_clk or negedge s_resetn) begin
      if (!s_resetn) begin
        s_rstn_in_m1 <= 1'b0;
        s_rstn_in_m2 <= 1'b0;
        s_rstn_in_m3 <= 1'b0;
      end else begin
        s_rstn_in_m1 <= 1'b1;
        s_rstn_in_m2 <= s_rstn_in_m1;
        s_rstn_in_m3 <= s_rstn_in_m2;
      end
    end

    // Peer-clear acknowledgements: each domain keeps its FIFO pointers cleared
    // until the peer domain has actually clocked through its clear state and
    // zeroed its own pointers.
    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *)
    reg m_peer_cleared1, m_peer_cleared2;
    always @(posedge m_clk or negedge m_resetn) begin
      if (!m_resetn) begin
        m_peer_cleared1 <= 1'b0;
        m_peer_cleared2 <= 1'b0;
      end else begin
        m_peer_cleared1 <= m_rstn_in_s3;
        m_peer_cleared2 <= m_peer_cleared1;
      end
    end

    (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *)
    reg s_peer_cleared1, s_peer_cleared2;
    always @(posedge s_clk or negedge s_resetn) begin
      if (!s_resetn) begin
        s_peer_cleared1 <= 1'b0;
        s_peer_cleared2 <= 1'b0;
      end else begin
        s_peer_cleared1 <= s_rstn_in_m3;
        s_peer_cleared2 <= s_peer_cleared1;
      end
    end

    wire s_fifo_clr = !m_rstn_in_s3 || !s_peer_cleared2;
    wire m_fifo_clr = !s_rstn_in_m3 || !m_peer_cleared2;

    wire s_write_req_ready;
    wire s_read_req_ready;
    wire m_write_resp_ready;
    wire m_read_resp_ready;
    wire [WRITE_REQ_WIDTH-1:0] m_write_req;
    wire m_write_req_valid;
    wire [READ_REQ_WIDTH-1:0] m_read_req;
    wire m_read_req_valid;
    wire [1:0] s_bresp_fifo;
    wire s_bvalid_fifo;
    wire [READ_RESP_WIDTH-1:0] s_read_resp;
    wire s_rvalid_fifo;

    reg [ADDR_WIDTH-1:0] s_awaddr_q;
    reg [2:0]            s_awprot_q;
    reg                  s_aw_hold;
    reg [DATA_WIDTH-1:0] s_wdata_q;
    reg [STRB_WIDTH-1:0] s_wstrb_q;
    reg                  s_w_hold;
    reg                  s_write_busy;
    reg                  s_bvalid_q;
    reg [1:0]            s_bresp_q;
    reg                  s_read_busy;
    reg                  s_rvalid_q;
    reg [DATA_WIDTH-1:0] s_rdata_q;
    reg [1:0]            s_rresp_q;

    wire s_ready_for_new = s_resetn && !s_fifo_clr;
    wire s_write_req_valid = s_ready_for_new && s_aw_hold && s_w_hold;
    wire [WRITE_REQ_WIDTH-1:0] s_write_req = {
        s_awaddr_q, s_awprot_q, s_wdata_q, s_wstrb_q
    };
    wire s_write_push = s_write_req_valid && s_write_req_ready;
    wire s_read_push = s_arvalid && s_arready;

    assign s_awready = s_ready_for_new && !s_write_busy && !s_aw_hold;
    assign s_wready  = s_ready_for_new && !s_write_busy && !s_w_hold;
    assign s_arready = s_ready_for_new && !s_read_busy && s_read_req_ready;

    // Registered slave-side responses preserve already-presented BVALID/RVALID
    // and payload across m_resetn assertions even when s_bready/s_rready is low.
    assign s_bvalid = s_bvalid_q;
    assign s_bresp  = s_bresp_q;
    assign s_rvalid = s_rvalid_q;
    assign s_rdata  = s_rdata_q;
    assign s_rresp  = s_rresp_q;

    wire s_bready_fifo = !s_bvalid_q && !s_fifo_clr;
    wire s_rready_fifo = !s_rvalid_q && !s_fifo_clr;

    always @(posedge s_clk or negedge s_resetn) begin
      if (!s_resetn) begin
        s_awaddr_q <= {ADDR_WIDTH{1'b0}};
        s_awprot_q <= 3'b0;
        s_aw_hold <= 1'b0;
        s_wdata_q <= {DATA_WIDTH{1'b0}};
        s_wstrb_q <= {STRB_WIDTH{1'b0}};
        s_w_hold <= 1'b0;
        s_write_busy <= 1'b0;
        s_bvalid_q <= 1'b0;
        s_bresp_q <= 2'b00;
        s_read_busy <= 1'b0;
        s_rvalid_q <= 1'b0;
        s_rdata_q <= {DATA_WIDTH{1'b0}};
        s_rresp_q <= 2'b00;
      end else begin
        if (s_bvalid_q) begin
          if (s_bready) begin
            s_bvalid_q <= 1'b0;
            s_write_busy <= 1'b0;
          end
        end else if (s_fifo_clr) begin
          // Complete any already-accepted slave write that has not yet
          // presented a response with SLVERR when m_resetn drops while
          // s_resetn stays high so GeneralBD never hangs.
          if (s_write_busy) begin
            s_bvalid_q <= 1'b1;
            s_bresp_q <= AXI_RESP_SLVERR;
          end else if (s_aw_hold && s_w_hold) begin
            s_aw_hold <= 1'b0;
            s_w_hold <= 1'b0;
            s_write_busy <= 1'b1;
            s_bvalid_q <= 1'b1;
            s_bresp_q <= AXI_RESP_SLVERR;
          end
        end else if (s_bvalid_fifo) begin
          s_bvalid_q <= 1'b1;
          s_bresp_q <= s_bresp_fifo;
        end

        if (s_rvalid_q) begin
          if (s_rready) begin
            s_rvalid_q <= 1'b0;
            s_read_busy <= 1'b0;
          end
        end else if (s_fifo_clr) begin
          if (s_read_busy) begin
            s_rvalid_q <= 1'b1;
            s_rdata_q <= {DATA_WIDTH{1'b0}};
            s_rresp_q <= AXI_RESP_SLVERR;
          end
        end else if (s_rvalid_fifo) begin
          s_rvalid_q <= 1'b1;
          {s_rdata_q, s_rresp_q} <= s_read_resp;
        end

        if (s_awvalid && s_awready) begin
          s_awaddr_q <= s_awaddr;
          s_awprot_q <= s_awprot;
          s_aw_hold <= 1'b1;
        end
        if (s_wvalid && s_wready) begin
          s_wdata_q <= s_wdata;
          s_wstrb_q <= s_wstrb;
          s_w_hold <= 1'b1;
        end
        if (s_write_push) begin
          s_aw_hold <= 1'b0;
          s_w_hold <= 1'b0;
          s_write_busy <= 1'b1;
        end
        if (s_read_push)
          s_read_busy <= 1'b1;
      end
    end

    reg                  m_write_busy;
    reg                  m_write_discard;
    reg                  m_awvalid_q;
    reg                  m_wvalid_q;
    reg [ADDR_WIDTH-1:0] m_awaddr_q;
    reg [2:0]            m_awprot_q;
    reg [DATA_WIDTH-1:0] m_wdata_q;
    reg [STRB_WIDTH-1:0] m_wstrb_q;
    reg                  m_read_busy;
    reg                  m_read_discard;
    reg                  m_arvalid_q;
    reg                  m_wait_r;
    reg [ADDR_WIDTH-1:0] m_araddr_q;
    reg [2:0]            m_arprot_q;
    reg                  m_cfg_reset_pending;
    reg [4:0]            m_cfg_reset_hold;

    wire [ADDR_WIDTH-1:0] m_req_awaddr = m_write_req[WRITE_REQ_WIDTH-1 -: ADDR_WIDTH];
    wire m_req_wdata0 = m_write_req[STRB_WIDTH];
    wire m_req_wstrb0 = m_write_req[0];
    wire m_pop_is_cfg_reset = (CFG_RESET_HOLDOFF > 0) &&
        (m_req_awaddr[ADDR_WIDTH-1:2] == {(ADDR_WIDTH-2){1'b0}}) && m_req_wdata0 && m_req_wstrb0;
    wire m_cfg_reset_block = m_cfg_reset_pending || (m_cfg_reset_hold != 5'd0);

    wire m_write_idle = !m_write_busy && !m_cfg_reset_block;
    wire m_write_pop = !m_fifo_clr && m_write_req_valid && m_write_idle;
    wire m_read_idle = !m_read_busy && !m_cfg_reset_block && !(m_write_pop && m_pop_is_cfg_reset);
    wire m_read_pop = !m_fifo_clr && m_read_req_valid && m_read_idle;
    wire m_write_issued = m_write_busy && !m_awvalid_q && !m_wvalid_q;
    wire m_write_resp_take = m_write_issued && m_bvalid && m_bready;
    wire m_write_resp_push = m_write_resp_take && !m_write_discard && !m_fifo_clr;
    wire m_read_resp_take = m_wait_r && m_rvalid && m_rready;
    wire m_read_resp_push = m_read_resp_take && !m_read_discard && !m_fifo_clr;

    assign m_awaddr = m_awaddr_q;
    assign m_awprot = m_awprot_q;
    assign m_awvalid = m_awvalid_q;
    assign m_wdata = m_wdata_q;
    assign m_wstrb = m_wstrb_q;
    assign m_wvalid = m_wvalid_q;
    assign m_bready = m_write_issued && (m_write_discard || m_fifo_clr || m_write_resp_ready);
    assign m_araddr = m_araddr_q;
    assign m_arprot = m_arprot_q;
    assign m_arvalid = m_arvalid_q;
    assign m_rready = m_wait_r && (m_read_discard || m_fifo_clr || m_read_resp_ready);

    always @(posedge m_clk or negedge m_resetn) begin
      if (!m_resetn) begin
        m_write_busy <= 1'b0;
        m_write_discard <= 1'b0;
        m_awvalid_q <= 1'b0;
        m_wvalid_q <= 1'b0;
        m_awaddr_q <= {ADDR_WIDTH{1'b0}};
        m_awprot_q <= 3'b0;
        m_wdata_q <= {DATA_WIDTH{1'b0}};
        m_wstrb_q <= {STRB_WIDTH{1'b0}};
        m_read_busy <= 1'b0;
        m_read_discard <= 1'b0;
        m_arvalid_q <= 1'b0;
        m_wait_r <= 1'b0;
        m_araddr_q <= {ADDR_WIDTH{1'b0}};
        m_arprot_q <= 3'b0;
        m_cfg_reset_pending <= 1'b0;
        m_cfg_reset_hold <= 5'd0;
      end else begin
        if (m_cfg_reset_hold != 5'd0)
          m_cfg_reset_hold <= m_cfg_reset_hold - 5'd1;

        if (m_write_pop) begin
          {m_awaddr_q, m_awprot_q, m_wdata_q, m_wstrb_q} <= m_write_req;
          m_awvalid_q <= 1'b1;
          m_wvalid_q <= 1'b1;
          m_write_busy <= 1'b1;
          m_write_discard <= 1'b0;
          if (m_pop_is_cfg_reset)
            m_cfg_reset_pending <= 1'b1;
        end else begin
          if (m_awvalid_q && m_awready)
            m_awvalid_q <= 1'b0;
          if (m_wvalid_q && m_wready)
            m_wvalid_q <= 1'b0;
          if (m_write_resp_take) begin
            m_write_busy <= 1'b0;
            m_write_discard <= 1'b0;
            if (m_cfg_reset_pending) begin
              m_cfg_reset_pending <= 1'b0;
              m_cfg_reset_hold <= CFG_RESET_HOLDOFF[4:0];
            end
          end else if (m_fifo_clr && m_write_busy) begin
            // Drain any already-issued master AXI-Lite transaction cleanly and
            // drop its stale response when s_resetn asserts while m_resetn stays high.
            m_write_discard <= 1'b1;
          end
        end

        if (m_read_pop) begin
          {m_araddr_q, m_arprot_q} <= m_read_req;
          m_arvalid_q <= 1'b1;
          m_read_busy <= 1'b1;
          m_read_discard <= 1'b0;
        end else begin
          if (m_arvalid_q && m_arready) begin
            m_arvalid_q <= 1'b0;
            m_wait_r <= 1'b1;
          end
          if (m_read_resp_take) begin
            m_wait_r <= 1'b0;
            m_read_busy <= 1'b0;
            m_read_discard <= 1'b0;
          end else if (m_fifo_clr && m_read_busy) begin
            m_read_discard <= 1'b1;
          end
        end
      end
    end

    uvhs_async_fifo #(.WIDTH(WRITE_REQ_WIDTH), .ADDR_WIDTH(2)) u_write_req (
        .s_clk(s_clk), .s_rstn(s_resetn), .s_clr(s_fifo_clr),
        .s_data(s_write_req), .s_valid(s_write_req_valid),
        .s_ready(s_write_req_ready), .s_has_data(),
        .m_clk(m_clk), .m_rstn(m_resetn), .m_clr(m_fifo_clr),
        .m_data(m_write_req), .m_valid(m_write_req_valid),
        .m_ready(!m_fifo_clr && m_write_idle), .m_has_data()
    );
    uvhs_async_fifo #(.WIDTH(2), .ADDR_WIDTH(2)) u_write_resp (
        .s_clk(m_clk), .s_rstn(m_resetn), .s_clr(m_fifo_clr),
        .s_data(m_bresp), .s_valid(m_write_resp_push),
        .s_ready(m_write_resp_ready), .s_has_data(),
        .m_clk(s_clk), .m_rstn(s_resetn), .m_clr(s_fifo_clr),
        .m_data(s_bresp_fifo), .m_valid(s_bvalid_fifo),
        .m_ready(s_bready_fifo), .m_has_data()
    );
    uvhs_async_fifo #(.WIDTH(READ_REQ_WIDTH), .ADDR_WIDTH(2)) u_read_req (
        .s_clk(s_clk), .s_rstn(s_resetn), .s_clr(s_fifo_clr),
        .s_data({s_araddr, s_arprot}), .s_valid(s_read_push),
        .s_ready(s_read_req_ready), .s_has_data(),
        .m_clk(m_clk), .m_rstn(m_resetn), .m_clr(m_fifo_clr),
        .m_data(m_read_req), .m_valid(m_read_req_valid),
        .m_ready(!m_fifo_clr && m_read_idle), .m_has_data()
    );
    uvhs_async_fifo #(.WIDTH(READ_RESP_WIDTH), .ADDR_WIDTH(2)) u_read_resp (
        .s_clk(m_clk), .s_rstn(m_resetn), .s_clr(m_fifo_clr),
        .m_data(s_read_resp), .m_valid(s_rvalid_fifo),
        .m_ready(s_rready_fifo), .m_has_data(),
        .s_data({m_rdata, m_rresp}), .s_valid(m_read_resp_push),
        .s_ready(m_read_resp_ready), .s_has_data(),
        .m_clk(s_clk), .m_rstn(s_resetn), .m_clr(s_fifo_clr)
    );
endmodule
