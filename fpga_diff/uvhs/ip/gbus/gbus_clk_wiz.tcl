##################################################################
# Dedicated 100 MHz GBus host clock derived from the 80 MHz DDR refclk (clk7_p).
#
# clk7_p carries no DUT timing paths so UVHS keeps its period at 12.5 ns,
# avoiding the PDRC-179 VCO-range failure seen when referencing clk6_p after
# UVHS relaxes clk6_p for cross-FPGA reset paths.
#
# Exported as a synthesis checkpoint and imported by the UVHS frontend as a
# blackbox so backend_run.tcl can constrain clk_out1 explicitly as 100 MHz.
##################################################################

set list_projs [get_projects -quiet]
if { $list_projs eq "" } {
  create_project xs_v3 xs_v3 -part xcvu19p-fsva3824-2-e
  set_property target_language Verilog [current_project]
}

create_ip -name clk_wiz -vendor xilinx.com -library ip -module_name gbus_clk_wiz

set_property -dict [list \
  CONFIG.PRIMITIVE {MMCM} \
  CONFIG.PRIM_IN_FREQ {80.000} \
  CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {100.000} \
  CONFIG.CLK_OUT1_PORT {clk_out1} \
  CONFIG.USE_RESET {true} \
  CONFIG.RESET_TYPE {ACTIVE_LOW} \
  CONFIG.RESET_PORT {resetn} \
  CONFIG.USE_LOCKED {true} \
  CONFIG.PRIM_SOURCE {Single_ended_clock_capable_pin} \
] [get_ips gbus_clk_wiz]

puts "INFO: configured gbus_clk_wiz 80.000 MHz to 100.000 MHz"
