################################################################################
# Shared UVHS timing constraints for fpga_diff.
# UVHS records constraints before RTL elaboration, so protected ports need the
# elaborated top-level scope.
################################################################################

set fpga_diff_top fpga_top_debug
proc fpga_diff_top_port {name} {
    set scoped_name "${::fpga_diff_top}.${name}"
    if {[llength [get_ports -quiet $scoped_name]] == 1} {
        return $scoped_name
    }
    return $name
}

create_clock -name TMCLK -period 1000 [get_ports [fpga_diff_top_port clk8_p]]
create_clock -name ddr_ref_clk -period 12.5 [get_ports [fpga_diff_top_port clk7_p]]
create_clock -name CPU_CLK_IN -period 40 [get_ports [fpga_diff_top_port clk5_p]]
create_clock -name UART_CLK_IN -period 20 [get_ports [fpga_diff_top_port clk6_p]]
create_clock -name jtag_vclk -period 83.333 [get_ports [fpga_diff_top_port JTAG_TCK]]
# GBus and NO_DIFF builds do not define XS_XDMA_EP, so this port does not
# exist. UVHS protects every port a constraint names and aborts elaboration
# when it is missing, so the clock has to be omitted rather than queried.
if {[uvhs::env_or_default NO_DIFF 0] != 1 &&
    [string toupper [uvhs::env_or_default DIFFTEST_HOSTIF XDMA]] eq "XDMA"} {
    create_clock -name pcie_ep_refclk -period 10 [get_ports [fpga_diff_top_port pcie_ep_gt_ref_clk_p]]
}

proc fpga_diff_set_async_clock_groups {} {
    set groups [list]
    foreach clock {TMCLK CPU_CLK_IN UART_CLK_IN jtag_vclk} {
        set clks [get_clocks -quiet -include_generated_clocks $clock]
        if {[llength $clks]} {
            lappend groups -group $clks
        }
    }
    # Keep ddr_ref_clk and GBus MMCM clocks in one combined group (GBUS_HOST_CLK
    # is absent on XDMA builds; PCIe clocks are absent on GBus builds).
    set ddr_gbus_clocks [lsort -unique [concat \
        [get_clocks -quiet -include_generated_clocks ddr_ref_clk] \
        [get_clocks -quiet -include_generated_clocks GBUS_HOST_CLK]]]
    if {[llength $ddr_gbus_clocks]} {
        lappend groups -group $ddr_gbus_clocks
    }
    set pcie_clocks [lsort -unique [concat \
        [get_clocks -quiet -include_generated_clocks pcie_ep_refclk] \
        [get_clocks -quiet XDMA_AXI_ACLK]]]
    if {[llength $pcie_clocks]} {
        lappend groups -group $pcie_clocks
    }
    if {[llength $groups] >= 4} {
        set_clock_groups -asynchronous {*}$groups
    }
}
