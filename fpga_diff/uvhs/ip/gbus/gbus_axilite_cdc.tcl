##################################################################
# AXI4-Lite asynchronous clock converter bridging GeneralBD
# (`gbus_host_clk`, 100 MHz) to `HostConfigBar` (`ref_clk_i`).
#
# Exported as a synthesis checkpoint and imported by the UVHS
# frontend as a blackbox, replacing the hand-written
# `uvhs_axilite_cdc_bridge` / `uvhs_async_fifo` RTL and manual
# Gray-pointer bus-skew constraints.
##################################################################

set list_projs [get_projects -quiet]
if { $list_projs eq "" } {
  create_project xs_v3 xs_v3 -part xcvu19p-fsva3824-2-e
  set_property target_language Verilog [current_project]
}

create_ip -name axi_clock_converter -vendor xilinx.com -library ip -module_name gbus_axilite_cdc

set_property -dict [list \
  CONFIG.PROTOCOL {AXI4LITE} \
  CONFIG.ADDR_WIDTH {32} \
  CONFIG.DATA_WIDTH {32} \
  CONFIG.ACLK_ASYNC {1} \
  CONFIG.SYNCHRONIZATION_STAGES {3} \
] [get_ips gbus_axilite_cdc]

puts "INFO: configured gbus_axilite_cdc (AXI4LITE 32b/32b async 3-stage)"
