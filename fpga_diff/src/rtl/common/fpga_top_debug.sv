`timescale 1ns/1ps

`include "sys_define.vh"
`ifndef CONFIG_RANK_WIDTH
`define CONFIG_RANK_WIDTH 1
`endif

`ifndef XDMA_PCIE_LANES
`define XDMA_PCIE_LANES 4
`endif

`ifndef FPGA_CORE_CLK_DIV
`define FPGA_CORE_CLK_DIV 4
`endif

module fpga_top_debug (
   input                 clk8_p, // 1MHz clock
   input                 clk6_p, // system 200MHz (Vivado) / UART 50MHz (UVHS)
   input                 clk5_p, // debug 50MHz (Vivado) / CPU clock (UVHS)
   input                 rstn_sw6,
   input                 rstn_sw5,
   input                 rstn_sw4
`ifdef UVHS_VP1902
`ifdef DIFFTEST_HOST_GBUS
   ,
   input                 clk7_p  // 100MHz VP1902 GBus host clock
`endif
`else // VU19P & Vivado
   ,
   input                 clk8_n,
   input                 clk7_p, // DDR 80MHz
   input                 clk7_n,
   input                 clk6_n,
   input                 clk5_n,
`ifdef UVHS
`ifdef UVHS_ASYNC_SOC
   input                 llc_clk_p, // UVHS asynchronous SoC/LLC clock
   input                 llc_clk_n,
`endif
`endif
   output                led0,
   output                led2,
   output                led3,
`ifdef XS_UART
   output                uart0_sout,
   input                 uart0_sin,
   output                uart1_sout,
   input                 uart1_sin,
   output                uart2_sout,
   input                 uart2_sin,
`endif
`ifndef UVHS
`ifdef XS_XDMA_EP
   input                 refclk_p,  // pcie 100MHz
   input                 refclk_n,
   output                PERST_N,
   input                 refclk2_p, // pcie 100MHz
   input                 refclk2_n,
   output                PERST2_N,
`endif
`endif
`ifdef XS_XDMA_EP
   input  [`XDMA_PCIE_LANES-1:0] pci_ep_rxn,
   input  [`XDMA_PCIE_LANES-1:0] pci_ep_rxp,
   output [`XDMA_PCIE_LANES-1:0] pci_ep_txn,
   output [`XDMA_PCIE_LANES-1:0] pci_ep_txp,
   input                 pcie_ep_gt_ref_clk_n,
   input                 pcie_ep_gt_ref_clk_p,
   output                pcie_ep_lnk_up,
   input                 pcie_ep_perstn,
`endif
`ifndef UVHS
   output [`CONFIG_RANK_WIDTH-1:0] DDR0_CK_T,
   output [`CONFIG_RANK_WIDTH-1:0] DDR0_CK_C,
   output [`CONFIG_RANK_WIDTH-1:0] DDR0_CKE,
   output [`CONFIG_RANK_WIDTH-1:0] DDR0_CS_N,
   output [`CONFIG_RANK_WIDTH-1:0] DDR0_ODT,
   output                DDR0_ACT_N,
   output [1:0]          DDR0_BG,
   output [1:0]          DDR0_BA,
   output [16:0]         DDR0_A,
   output                DDR0_RESET_N,
   inout  [7:0]          DDR0_DM,
   inout  [63:0]         DDR0_DQ,
   inout  [7:0]          DDR0_DQS_T,
   inout  [7:0]          DDR0_DQS_C,
`endif
   input                 JTAG_TCK,
   input                 JTAG_TMS,
   input                 JTAG_TDI,
   output                JTAG_TDO,
   input                 JTAG_TRSTn,

   output                SD_CLK,
   inout                 SD_CMD,
   inout                 SD_DATA0,
   inout                 SD_DATA1,
   inout                 SD_DATA2,
   inout                 SD_DATA3,
   input                 SD_DECT
`endif // UVHS_VP1902
);
`ifdef UVHS_VP1902
`ifndef DIFFTEST_HOST_GBUS
wire clk7_p = 1'b0;
`endif
wire clk7_n = 1'b0;
wire led3;
`ifdef XS_UART
wire uart0_sout;
wire uart0_sin = 1'b1;
`endif
`endif

wire cpu_clk_src_i;
wire ref_clk_i;
wire dev_clk_i;
wire sys_rstn_to_core;
wire cpu_rstn_to_core;
wire ddr_rstn_to_core;

wire tmclk_buf;
wire cqetmclk_buf;
wire dbg_clk_buf;

`ifdef UVHS
assign tmclk_buf        = clk8_p;
assign cqetmclk_buf     = clk6_p;
assign dbg_clk_buf      = clk5_p;
assign cpu_clk_src_i    = dbg_clk_buf;
`ifdef UVHS_ASYNC_SOC
wire llc_clk_buf        = llc_clk_p;
wire difftest_ref_clk_i;
assign ref_clk_i        = llc_clk_buf;
// Match SOC_CLK_CTRL with a parallel BUFGCE on difftest_ref_clk_i under clk5_p.
(* DONT_TOUCH = "true" *) BUFGCE bufg_ref_clk (
   .O  (difftest_ref_clk_i),
   .I  (cpu_clk_src_i),
   .CE (1'b1)
);
`else
`ifdef NO_DIFF
assign ref_clk_i        = cpu_clk_src_i;
`else
// Match SOC_CLK_CTRL with a parallel BUFGCE on ref_clk_i under clk5_p.
(* DONT_TOUCH = "true" *) BUFGCE bufg_ref_clk (
   .O  (ref_clk_i),
   .I  (cpu_clk_src_i),
   .CE (1'b1)
);
`endif
`endif
assign dev_clk_i        = cqetmclk_buf;
assign sys_rstn_to_core = rstn_sw6;
assign cpu_rstn_to_core = rstn_sw5;
assign ddr_rstn_to_core = rstn_sw4;
`else
wire vio_sw6;
wire vio_sw5;
wire vio_sw4;
wire sys_rstn;
wire cpu_setn_buf;
(*mark_debug = "true"*) wire cpu_setn_rflag;
(*mark_debug = "true"*) reg  cpu_rstn;

IBUF sys_rstn_ibuf (.O(sys_rstn), .I(rstn_sw6));
IBUF cpu_rstn_ibuf (.O(cpu_setn_buf), .I(rstn_sw5));

`ifdef XS_XDMA_EP
OBUF pcie_rstn_obuf  (.O(PERST_N),  .I(vio_sw6));
OBUF pcie2_rstn_obuf (.O(PERST2_N), .I(vio_sw6));
`endif

button_debounce #(
   .CLK_FREQ_MHZ (200 / `FPGA_CORE_CLK_DIV)
) u_cpu_rstn (
   .clk          (ref_clk_i),
   .rstn         (sys_rstn && vio_sw6),
   .button_i     (cpu_setn_buf && vio_sw5),
   .button_rflag (cpu_setn_rflag)
);

always @(posedge ref_clk_i) begin
   if ((sys_rstn == 1'b0) || (vio_sw6 == 1'b0))
      cpu_rstn <= 1'b0;
   else if (cpu_setn_rflag)
      cpu_rstn <= 1'b1;
   else
      cpu_rstn <= cpu_rstn;
end

assign sys_rstn_to_core = sys_rstn && vio_sw6;
assign cpu_rstn_to_core = cpu_rstn;
assign ddr_rstn_to_core = rstn_sw4 && vio_sw4;

wire tmclk;
IBUFGDS ibufgds_tmclk_1MHz (
   .I  (clk8_p),
   .IB (clk8_n),
   .O  (tmclk)
);
BUFG bufg_tmclk (
   .I  (tmclk),
   .O  (tmclk_buf)
);

wire cqetmclk;
IBUFGDS ibufgds_tmclk_200MHz (
   .I  (clk6_p),
   .IB (clk6_n),
   .O  (cqetmclk)
);
BUFG bufg_cqetmclk (
   .I  (cqetmclk),
   .O  (cqetmclk_buf)
);

wire dbg_clk;
IBUFGDS ibufgds_dbgclk_50MHz (
   .I  (clk5_p),
   .IB (clk5_n),
   .O  (dbg_clk)
);
BUFG bufg_dbgclk (
   .I  (dbg_clk),
   .O  (dbg_clk_buf)
);

`ifdef XS_XDMA_EP
wire pcie_sysclk_gt;
wire pcie_sysclk;
wire pcie2_sysclk_gt;
wire pcie2_sysclk;

IBUFDS_GTE4 refclk_ibuf (
   .O     (pcie_sysclk_gt),
   .ODIV2 (pcie_sysclk),
   .I     (refclk_p),
   .CEB   (1'b0),
   .IB    (refclk_n)
);
IBUFDS_GTE4 refclk2_ibuf (
   .O     (pcie2_sysclk_gt),
   .ODIV2 (pcie2_sysclk),
   .I     (refclk2_p),
   .CEB   (1'b0),
   .IB    (refclk2_n)
);
`endif

// Divide the 200MHz board clock; Vivado derives its clock constraint.
BUFGCE_DIV #(
   .BUFGCE_DIVIDE (`FPGA_CORE_CLK_DIV)
) bufg_core_clk (
   .I   (cqetmclk),
   .O   (cpu_clk_src_i),
   .CE  (1'b1),
   .CLR (1'b0)
);

// Buffer every always-running consumer beside the CPU backpressure gate.
(* DONT_TOUCH = "true" *) BUFG bufg_ref_clk (
   .I (cpu_clk_src_i),
   .O (ref_clk_i)
);

assign dev_clk_i = dbg_clk_buf;

vio_0 u_vio (
   .clk        (dbg_clk_buf),
   .probe_out0 (vio_sw6),
   .probe_out1 (vio_sw5),
   .probe_out2 (vio_sw4)
);
`endif

`ifndef UVHS_VP1902 // VU19P & Vivado
// Unused board-level indicators and legacy SD / secondary UART pins
assign led0 = 1'b0;
assign led2 = 1'b0;
`ifdef XS_UART
assign uart1_sout = 1'b0;
assign uart2_sout = 1'b0;
`endif
assign SD_CLK   = 1'b0;
assign SD_CMD   = 1'bz;
assign SD_DATA0 = 1'bz;
assign SD_DATA1 = 1'bz;
assign SD_DATA2 = 1'bz;
assign SD_DATA3 = 1'bz;
`endif // !UVHS_VP1902

// JTAG
`ifndef UVHS // Vivado
wire io_systemjtag_jtag_TDO_data;
wire io_systemjtag_jtag_TDO_driven;
assign JTAG_TDO = io_systemjtag_jtag_TDO_driven ? io_systemjtag_jtag_TDO_data : 1'bz;
`else // UVHS
`ifndef UVHS_VP1902 // VU19P
assign JTAG_TDO = 1'bz;
`endif
`endif

core_def core_def (
   .ddr_clk_p                    (clk7_p),
   .ddr_clk_n                    (clk7_n),
   .tmclk                        (tmclk_buf),
   .init_calib_complete          (led3),
   .cpu_clk_src_i                (cpu_clk_src_i),
   .ref_clk_i                    (ref_clk_i),
`ifdef UVHS
`ifdef UVHS_ASYNC_SOC
   .difftest_ref_clk_i           (difftest_ref_clk_i),
`endif
`endif
   .dev_clk_i                    (dev_clk_i),
   .sys_rstn                     (sys_rstn_to_core),
   .cpu_rstn                     (cpu_rstn_to_core),
   .rstn_sw4                     (ddr_rstn_to_core)
`ifdef XS_XDMA_EP
   ,
   .pci_ep_rxn                   (pci_ep_rxn),
   .pci_ep_rxp                   (pci_ep_rxp),
   .pci_ep_txn                   (pci_ep_txn),
   .pci_ep_txp                   (pci_ep_txp),
   .pcie_ep_gt_ref_clk_n         (pcie_ep_gt_ref_clk_n),
   .pcie_ep_gt_ref_clk_p         (pcie_ep_gt_ref_clk_p),
   .pcie_ep_lnk_up               (pcie_ep_lnk_up),
   .pcie_ep_perstn               (pcie_ep_perstn)
`endif
`ifdef XS_UART
   ,
   .uart0_sout                   (uart0_sout),
   .uart0_sin                    (uart0_sin)
`endif
`ifndef UVHS
   ,
   .io_systemjtag_jtag_TCK       (JTAG_TCK),
   .io_systemjtag_jtag_TMS       (JTAG_TMS),
   .io_systemjtag_jtag_TDI       (JTAG_TDI),
   .io_systemjtag_jtag_TDO_data  (io_systemjtag_jtag_TDO_data),
   // JTAG resets with `sys_rstn_out` inside FpgaTop; keep physical JTAG_TRSTn pad constrained.
   .io_systemjtag_jtag_TDO_driven(io_systemjtag_jtag_TDO_driven),
   .DDR_CK_T                     (DDR0_CK_T),
   .DDR_CK_C                     (DDR0_CK_C),
   .DDR_CKE                      (DDR0_CKE),
   .DDR_CS_N                     (DDR0_CS_N),
   .DDR_ODT                      (DDR0_ODT),
   .DDR_ACT_N                    (DDR0_ACT_N),
   .DDR_BG                       (DDR0_BG),
   .DDR_BA                       (DDR0_BA),
   .DDR_A                        (DDR0_A),
   .DDR_RESET_N                  (DDR0_RESET_N),
   .DDR_DM_N                     (DDR0_DM),
   .DDR_DQ                       (DDR0_DQ),
   .DDR_DQS_T                    (DDR0_DQS_T),
   .DDR_DQS_C                    (DDR0_DQS_C)
`endif
);

endmodule
