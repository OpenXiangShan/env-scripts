##################################################################
# Versal (UVHS VP1902) Block Design replacement for
# `gbus_axilite_cdc` (AXI4-Lite 32b/32b async clock converter).
# Versal omits standalone `axi_clock_converter`; a 1x1 2-clock
# SmartConnect provides the exact same port interface and native
# XPM CDC clock crossing.
##################################################################

set design_name gbus_axilite_cdc
create_bd_design $design_name
current_bd_design $design_name

set s_axi [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 s_axi]
set_property -dict [list \
  CONFIG.ADDR_WIDTH {32} \
  CONFIG.ARUSER_WIDTH {0} \
  CONFIG.AWUSER_WIDTH {0} \
  CONFIG.BUSER_WIDTH {0} \
  CONFIG.DATA_WIDTH {32} \
  CONFIG.FREQ_HZ {100000000} \
  CONFIG.HAS_BRESP {1} \
  CONFIG.HAS_BURST {0} \
  CONFIG.HAS_CACHE {0} \
  CONFIG.HAS_LOCK {0} \
  CONFIG.HAS_PROT {1} \
  CONFIG.HAS_QOS {0} \
  CONFIG.HAS_REGION {0} \
  CONFIG.HAS_RRESP {1} \
  CONFIG.HAS_WSTRB {1} \
  CONFIG.ID_WIDTH {0} \
  CONFIG.MAX_BURST_LENGTH {1} \
  CONFIG.NUM_READ_OUTSTANDING {1} \
  CONFIG.NUM_READ_THREADS {1} \
  CONFIG.NUM_WRITE_OUTSTANDING {1} \
  CONFIG.NUM_WRITE_THREADS {1} \
  CONFIG.PROTOCOL {AXI4LITE} \
  CONFIG.READ_WRITE_MODE {READ_WRITE} \
  CONFIG.RUSER_WIDTH {0} \
  CONFIG.SUPPORTS_NARROW_BURST {0} \
  CONFIG.WUSER_WIDTH {0} \
] $s_axi

set m_axi [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 m_axi]
set_property -dict [list \
  CONFIG.ADDR_WIDTH {32} \
  CONFIG.DATA_WIDTH {32} \
  CONFIG.FREQ_HZ {25000000} \
  CONFIG.HAS_BURST {0} \
  CONFIG.HAS_CACHE {0} \
  CONFIG.HAS_LOCK {0} \
  CONFIG.HAS_PROT {1} \
  CONFIG.HAS_QOS {0} \
  CONFIG.HAS_REGION {0} \
  CONFIG.PROTOCOL {AXI4LITE} \
] $m_axi

set s_axi_aclk [create_bd_port -dir I -type clk -freq_hz 100000000 s_axi_aclk]
set_property -dict [list CONFIG.ASSOCIATED_BUSIF {s_axi} CONFIG.ASSOCIATED_RESET {s_axi_aresetn}] $s_axi_aclk
set s_axi_aresetn [create_bd_port -dir I -type rst s_axi_aresetn]
set_property CONFIG.POLARITY {ACTIVE_LOW} $s_axi_aresetn

set m_axi_aclk [create_bd_port -dir I -type clk -freq_hz 25000000 m_axi_aclk]
set_property -dict [list CONFIG.ASSOCIATED_BUSIF {m_axi} CONFIG.ASSOCIATED_RESET {m_axi_aresetn}] $m_axi_aclk
set m_axi_aresetn [create_bd_port -dir I -type rst m_axi_aresetn]
set_property CONFIG.POLARITY {ACTIVE_LOW} $m_axi_aresetn

set rst_and [create_bd_cell -type ip -vlnv xilinx.com:ip:util_vector_logic rst_and]
set_property -dict [list CONFIG.C_OPERATION {and} CONFIG.C_SIZE {1}] $rst_and

set smartconnect_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect smartconnect_0]
set_property -dict [list \
  CONFIG.NUM_CLKS {2} \
  CONFIG.NUM_MI {1} \
  CONFIG.NUM_SI {1} \
] $smartconnect_0

connect_bd_intf_net [get_bd_intf_ports s_axi] [get_bd_intf_pins smartconnect_0/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins smartconnect_0/M00_AXI] [get_bd_intf_ports m_axi]
connect_bd_net [get_bd_ports s_axi_aclk] [get_bd_pins smartconnect_0/aclk]
connect_bd_net [get_bd_ports m_axi_aclk] [get_bd_pins smartconnect_0/aclk1]
connect_bd_net [get_bd_ports s_axi_aresetn] [get_bd_pins rst_and/Op1]
connect_bd_net [get_bd_ports m_axi_aresetn] [get_bd_pins rst_and/Op2]
connect_bd_net [get_bd_pins rst_and/Res] [get_bd_pins smartconnect_0/aresetn]

assign_bd_address -offset 0x00000000 -range 0x000100000000 -target_address_space [get_bd_addr_spaces s_axi] [get_bd_addr_segs m_axi/Reg] -force

validate_bd_design
save_bd_design
