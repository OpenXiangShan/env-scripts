################################################################
# Versal (UVHS VP1902) Block Design for AXI_bridge.
# Uses SmartConnect + emb_mem_gen instead of UltraScale+ axi_interconnect /
# blk_mem_gen while preserving the external port interface and address map
# of src/tcl/common/AXI_bridge.tcl (always UVHS flow with UVHS_FLASH_AXI).
################################################################

variable design_name
set design_name AXI_bridge

create_bd_design $design_name
current_bd_design $design_name

proc create_root_design { parentCell } {
  if { $parentCell eq "" } {
     set parentCell [get_bd_cells /]
  }
  set parentObj [get_bd_cells $parentCell]
  set oldCurInst [current_bd_instance .]
  current_bd_instance $parentObj

  set uvhs_flash_no_diff [expr {[info exists ::env(NO_DIFF)] && $::env(NO_DIFF) eq "1"}]
  set uvhs_flash_hostif "XDMA"
  if {[info exists ::env(DIFFTEST_HOSTIF)] && $::env(DIFFTEST_HOSTIF) ne ""} {
    set uvhs_flash_hostif [string toupper $::env(DIFFTEST_HOSTIF)]
  }
  set uvhs_flash_data_width [expr {!$uvhs_flash_no_diff && $uvhs_flash_hostif eq "GBUS" ? 256 : 64}]

  # Create interface ports
  set common_axi_slave_props [ list \
   CONFIG.ARUSER_WIDTH {0} \
   CONFIG.AWUSER_WIDTH {0} \
   CONFIG.BUSER_WIDTH {0} \
   CONFIG.FREQ_HZ {25000000} \
   CONFIG.HAS_BRESP {1} \
   CONFIG.HAS_BURST {1} \
   CONFIG.HAS_CACHE {1} \
   CONFIG.HAS_LOCK {1} \
   CONFIG.HAS_PROT {1} \
   CONFIG.HAS_QOS {1} \
   CONFIG.HAS_REGION {0} \
   CONFIG.HAS_RRESP {1} \
   CONFIG.HAS_WSTRB {1} \
   CONFIG.NUM_READ_OUTSTANDING {2} \
   CONFIG.NUM_READ_THREADS {1} \
   CONFIG.NUM_WRITE_OUTSTANDING {2} \
   CONFIG.NUM_WRITE_THREADS {1} \
   CONFIG.READ_WRITE_MODE {READ_WRITE} \
   CONFIG.RUSER_BITS_PER_BYTE {0} \
   CONFIG.RUSER_WIDTH {0} \
   CONFIG.SUPPORTS_NARROW_BURST {1} \
   CONFIG.WUSER_BITS_PER_BYTE {0} \
   CONFIG.WUSER_WIDTH {0} \
  ]

  set S00_AXI [ create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 S00_AXI ]
  set_property -dict [ concat $common_axi_slave_props [ list \
   CONFIG.ADDR_WIDTH {31} \
   CONFIG.DATA_WIDTH {64} \
   CONFIG.ID_WIDTH {2} \
   CONFIG.MAX_BURST_LENGTH {256} \
   CONFIG.PROTOCOL {AXI4} \
   ] ] $S00_AXI

  set UVHS_FLASH_AXI [ create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 UVHS_FLASH_AXI ]
  set_property -dict [ concat $common_axi_slave_props [ list \
   CONFIG.ADDR_WIDTH {32} \
   CONFIG.DATA_WIDTH $uvhs_flash_data_width \
   CONFIG.ID_WIDTH {8} \
   CONFIG.MAX_BURST_LENGTH {16} \
   CONFIG.PROTOCOL {AXI3} \
   ] ] $UVHS_FLASH_AXI

  set SYS_CFG_APB [ create_bd_intf_port -mode Master -vlnv xilinx.com:interface:apb_rtl:1.0 SYS_CFG_APB ]
  set UART_0 [ create_bd_intf_port -mode Master -vlnv xilinx.com:interface:uart_rtl:1.0 UART_0 ]

  set rom_axi [ create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 rom_axi ]
  set_property -dict [ list \
   CONFIG.ADDR_WIDTH {32} \
   CONFIG.DATA_WIDTH {32} \
   CONFIG.FREQ_HZ {25000000} \
   CONFIG.HAS_BURST {1} \
   CONFIG.HAS_CACHE {1} \
   CONFIG.HAS_LOCK {1} \
   CONFIG.HAS_PROT {1} \
   CONFIG.HAS_QOS {1} \
   CONFIG.HAS_REGION {0} \
   CONFIG.NUM_READ_OUTSTANDING {2} \
   CONFIG.NUM_WRITE_OUTSTANDING {2} \
   CONFIG.PROTOCOL {AXI4} \
   ] $rom_axi

  # Create ports
  set ACLK [ create_bd_port -dir I -type clk -freq_hz 25000000 ACLK ]
  set_property -dict [ list \
   CONFIG.ASSOCIATED_BUSIF {rom_axi:UVHS_FLASH_AXI} \
   CONFIG.ASSOCIATED_RESET {ARESETN} \
  ] $ACLK
  set ARESETN [ create_bd_port -dir I -type rst ARESETN ]
  set_property CONFIG.POLARITY {ACTIVE_LOW} $ARESETN

  set SYS_INTER_CLK [ create_bd_port -dir I -type clk -freq_hz 25000000 SYS_INTER_CLK ]
  set_property -dict [ list \
   CONFIG.ASSOCIATED_BUSIF {S00_AXI} \
   CONFIG.ASSOCIATED_RESET {SYS_INTER_ARESETN} \
  ] $SYS_INTER_CLK
  set SYS_INTER_ARESETN [ create_bd_port -dir I -type rst SYS_INTER_ARESETN ]
  set_property CONFIG.POLARITY {ACTIVE_LOW} $SYS_INTER_ARESETN

  set UART_ACLK [ create_bd_port -dir I -type clk -freq_hz 50000000 UART_ACLK ]
  set UART_ARESETN [ create_bd_port -dir I -type rst UART_ARESETN ]
  set_property CONFIG.ASSOCIATED_RESET {UART_ARESETN} $UART_ACLK
  set_property CONFIG.POLARITY {ACTIVE_LOW} $UART_ARESETN
  set uart0_intc [ create_bd_port -dir O -type intr uart0_intc ]

  # Create instances
  set axi_apb_bridge_0 [ create_bd_cell -type ip -vlnv xilinx.com:ip:axi_apb_bridge:3.0 axi_apb_bridge_0 ]
  set_property -dict [ list \
   CONFIG.C_APB_NUM_SLAVES {1} \
   CONFIG.C_M_APB_PROTOCOL {apb3} \
 ] $axi_apb_bridge_0

  set smartconnect_0 [ create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 smartconnect_0 ]
  set_property -dict [ list \
   CONFIG.NUM_CLKS {3} \
   CONFIG.NUM_MI {4} \
   CONFIG.NUM_SI {2} \
   CONFIG.HAS_ARESETN {1} \
 ] $smartconnect_0

  # Isolate CPU-side S00_AXI reset (SYS_INTER_ARESETN) so halt_soc/reset_cpu
  # does not reset UVHS_FLASH_AXI or rom_axi.
  set smartconnect_s00 [ create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 smartconnect_s00 ]
  set_property -dict [ list \
   CONFIG.NUM_CLKS {1} \
   CONFIG.NUM_MI {1} \
   CONFIG.NUM_SI {1} \
   CONFIG.HAS_ARESETN {1} \
 ] $smartconnect_s00

  set extllc_bram_ctrl [ create_bd_cell -type ip -vlnv xilinx.com:ip:axi_bram_ctrl:4.1 extllc_bram_ctrl ]
  set_property -dict [ list \
   CONFIG.DATA_WIDTH {64} \
   CONFIG.ECC_TYPE {0} \
   CONFIG.SINGLE_PORT_BRAM {1} \
 ] $extllc_bram_ctrl

  set extllc_bram [ create_bd_cell -type ip -vlnv xilinx.com:ip:emb_mem_gen:1.0 extllc_bram ]
  set_property -dict [ list \
   CONFIG.MEMORY_TYPE {Single_Port_RAM} \
   CONFIG.USE_MEMORY_BLOCK {Memory_Controller} \
 ] $extllc_bram

  set axi_uart16550_0 [ create_bd_cell -type ip -vlnv xilinx.com:ip:axi_uart16550:2.0 axi_uart16550_0 ]

  set xlconstant_0 [ create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 xlconstant_0 ]
  set_property -dict [ list \
   CONFIG.CONST_VAL {0} \
 ] $xlconstant_0

  # Interface connections
  connect_bd_intf_net -intf_net S00_AXI_0_1 [get_bd_intf_ports S00_AXI] [get_bd_intf_pins smartconnect_s00/S00_AXI]
  connect_bd_intf_net -intf_net smartconnect_s00_M00 [get_bd_intf_pins smartconnect_s00/M00_AXI] [get_bd_intf_pins smartconnect_0/S00_AXI]
  connect_bd_intf_net -intf_net axi_apb_bridge_0_APB_M [get_bd_intf_ports SYS_CFG_APB] [get_bd_intf_pins axi_apb_bridge_0/APB_M]
  connect_bd_intf_net -intf_net smartconnect_0_M00_AXI [get_bd_intf_pins axi_apb_bridge_0/AXI4_LITE] [get_bd_intf_pins smartconnect_0/M00_AXI]
  connect_bd_intf_net -intf_net smartconnect_0_M01_AXI [get_bd_intf_pins smartconnect_0/M01_AXI] [get_bd_intf_pins axi_uart16550_0/S_AXI]
  connect_bd_intf_net -intf_net smartconnect_0_M02_AXI [get_bd_intf_ports rom_axi] [get_bd_intf_pins smartconnect_0/M02_AXI]
  connect_bd_intf_net -intf_net smartconnect_0_M03_AXI [get_bd_intf_pins smartconnect_0/M03_AXI] [get_bd_intf_pins extllc_bram_ctrl/S_AXI]
  connect_bd_intf_net -intf_net extllc_bram_ctrl_BRAM_PORTA [get_bd_intf_pins extllc_bram_ctrl/BRAM_PORTA] [get_bd_intf_pins extllc_bram/BRAM_PORTA]
  connect_bd_intf_net -intf_net UVHS_FLASH_AXI_0_1 [get_bd_intf_ports UVHS_FLASH_AXI] [get_bd_intf_pins smartconnect_0/S01_AXI]
  connect_bd_intf_net -intf_net axi_uart16550_0_UART [get_bd_intf_ports UART_0] [get_bd_intf_pins axi_uart16550_0/UART]

  # Clock and reset connections
  connect_bd_net -net ACLK_0_1 [get_bd_ports ACLK] \
    [get_bd_pins smartconnect_0/aclk] \
    [get_bd_pins axi_apb_bridge_0/s_axi_aclk] \
    [get_bd_pins extllc_bram_ctrl/s_axi_aclk]
  connect_bd_net -net ARESETN_0_1 [get_bd_ports ARESETN] \
    [get_bd_pins smartconnect_0/aresetn] \
    [get_bd_pins axi_apb_bridge_0/s_axi_aresetn] \
    [get_bd_pins extllc_bram_ctrl/s_axi_aresetn]
  connect_bd_net -net SYS_INTER_CLK_1 [get_bd_ports SYS_INTER_CLK] \
    [get_bd_pins smartconnect_s00/aclk] \
    [get_bd_pins smartconnect_0/aclk1]
  connect_bd_net -net SYS_INTER_ARESETN_1 [get_bd_ports SYS_INTER_ARESETN] \
    [get_bd_pins smartconnect_s00/aresetn]
  connect_bd_net -net UART_ACLK_1 [get_bd_ports UART_ACLK] \
    [get_bd_pins smartconnect_0/aclk2] \
    [get_bd_pins axi_uart16550_0/s_axi_aclk]
  connect_bd_net -net UART_ARESETN_1 [get_bd_ports UART_ARESETN] \
    [get_bd_pins axi_uart16550_0/s_axi_aresetn]
  connect_bd_net -net axi_uart16550_0_ip2intc_irpt [get_bd_ports uart0_intc] \
    [get_bd_pins axi_uart16550_0/ip2intc_irpt]
  connect_bd_net -net xlconstant_0_dout [get_bd_pins axi_uart16550_0/freeze] \
    [get_bd_pins xlconstant_0/dout]

  # Address map (identical to src/tcl/common/AXI_bridge.tcl)
  assign_bd_address -offset 0x31200000 -range 0x00010000 -target_address_space [get_bd_addr_spaces S00_AXI] [get_bd_addr_segs SYS_CFG_APB/Reg] -force
  assign_bd_address -offset 0x310B0000 -range 0x00010000 -target_address_space [get_bd_addr_spaces S00_AXI] [get_bd_addr_segs axi_uart16550_0/S_AXI/Reg] -force
  assign_bd_address -offset 0x10000000 -range 0x10000000 -target_address_space [get_bd_addr_spaces S00_AXI] [get_bd_addr_segs rom_axi/Reg] -force
  assign_bd_address -offset 0x37F00000 -range 0x00008000 -target_address_space [get_bd_addr_spaces S00_AXI] [get_bd_addr_segs extllc_bram_ctrl/S_AXI/Mem0] -force
  assign_bd_address -offset 0x00000000 -range 0x00100000 -target_address_space [get_bd_addr_spaces UVHS_FLASH_AXI] [get_bd_addr_segs rom_axi/Reg] -force
  exclude_bd_addr_seg -target_address_space [get_bd_addr_spaces UVHS_FLASH_AXI] [get_bd_addr_segs SYS_CFG_APB/Reg]
  exclude_bd_addr_seg -target_address_space [get_bd_addr_spaces UVHS_FLASH_AXI] [get_bd_addr_segs axi_uart16550_0/S_AXI/Reg]
  exclude_bd_addr_seg -target_address_space [get_bd_addr_spaces UVHS_FLASH_AXI] [get_bd_addr_segs extllc_bram_ctrl/S_AXI/Mem0]

  current_bd_instance $oldCurInst
  save_bd_design
}

create_root_design ""
