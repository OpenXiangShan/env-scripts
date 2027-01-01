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

set fpga_diff_cfg [uvhs::effective_config]
set fpga_diff_platform [dict get $fpga_diff_cfg platform]
set fpga_diff_hostif [dict get $fpga_diff_cfg hostif]
set fpga_diff_no_diff [dict get $fpga_diff_cfg no_diff]
set fpga_diff_use_gbus_host [dict get $fpga_diff_cfg use_gbus_host]

lassign [uvhs::validate_async_soc_env $fpga_diff_cfg] \
    fpga_diff_async_soc fpga_diff_cpu_period fpga_diff_tmclk_ratio
set fpga_diff_tmclk_period [expr {min(1000, $fpga_diff_cpu_period * $fpga_diff_tmclk_ratio)}]

create_clock -name TMCLK -period $fpga_diff_tmclk_period [get_ports [fpga_diff_top_port clk8_p]]
if {$fpga_diff_platform eq "VP1902"} {
    if {$fpga_diff_use_gbus_host} {
        create_clock -name GBUS_HOST_CLK -period $uvhs::gbus_host_clk_period_ns [get_ports [fpga_diff_top_port clk7_p]]
    }
} else {
    create_clock -name ddr_ref_clk -period 12.5 [get_ports [fpga_diff_top_port clk7_p]]
}
create_clock -name CPU_CLK_IN -period $fpga_diff_cpu_period [get_ports [fpga_diff_top_port clk5_p]]
if {$fpga_diff_async_soc} {
    create_clock -name LLC_CLK_IN -period 100 [get_ports [fpga_diff_top_port llc_clk_p]]
}
create_clock -name UART_CLK_IN -period 20 [get_ports [fpga_diff_top_port clk6_p]]
if {$fpga_diff_platform ne "VP1902"} {
    create_clock -name jtag_vclk -period 83.333 [get_ports [fpga_diff_top_port JTAG_TCK]]
}
# GBus and NO_DIFF builds do not define XS_XDMA_EP, so this port does not
# exist. UVHS protects every port a constraint names and aborts elaboration
# when it is missing, so the clock has to be omitted rather than queried.
if {!$fpga_diff_no_diff && $fpga_diff_hostif eq "XDMA"} {
    create_clock -name pcie_ep_refclk -period 10 [get_ports [fpga_diff_top_port pcie_ep_gt_ref_clk_p]]
}

proc fpga_diff_set_async_clock_groups {} {
    set groups [list]
    foreach clock {TMCLK CPU_CLK_IN UART_CLK_IN jtag_vclk LLC_CLK_IN} {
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
