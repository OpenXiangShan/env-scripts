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

set fpga_diff_async_llc [expr {[uvhs::env_or_default UVHS_KMH_ASYNC_LLC 0] eq "1"}]
set fpga_diff_cpu_period_default [expr {$fpga_diff_async_llc ? 20 : 40}]
set fpga_diff_cpu_period [uvhs::env_or_default UVHS_CPU_CLK_PERIOD $fpga_diff_cpu_period_default]
if {![string is double -strict $fpga_diff_cpu_period] || $fpga_diff_cpu_period <= 0} {
    error "UVHS_CPU_CLK_PERIOD must be a positive number (ns), got $fpga_diff_cpu_period"
}
set fpga_diff_tmclk_ratio [uvhs::env_or_default UVHS_TMCLK_CPU_RATIO 50]
if {![regexp {^[1-9][0-9]*$} $fpga_diff_tmclk_ratio] || $fpga_diff_tmclk_ratio > 2147483647} {
    error "UVHS_TMCLK_CPU_RATIO must be an integer in \[1, 2147483647\], got $fpga_diff_tmclk_ratio"
}
set fpga_diff_tmclk_period [expr {$fpga_diff_cpu_period * $fpga_diff_tmclk_ratio}]
if {$fpga_diff_tmclk_period > 1000} {
    set fpga_diff_tmclk_period 1000
}

create_clock -name TMCLK -period $fpga_diff_tmclk_period [get_ports [fpga_diff_top_port clk8_p]]
create_clock -name ddr_ref_clk -period 12.5 [get_ports [fpga_diff_top_port clk7_p]]
create_clock -name CPU_CLK_IN -period $fpga_diff_cpu_period [get_ports [fpga_diff_top_port clk5_p]]
if {$fpga_diff_async_llc} {
    create_clock -name LLC_CLK_IN -period 100 [get_ports [fpga_diff_top_port llc_clk_p]]
}
create_clock -name UART_CLK_IN -period 20 [get_ports [fpga_diff_top_port clk6_p]]
create_clock -name jtag_vclk -period 83.333 [get_ports [fpga_diff_top_port JTAG_TCK]]
# GBus builds do not define XS_XDMA_EP, so this port does not exist. UVHS
# protects every port a constraint names and aborts elaboration when it is
# missing, so the clock has to be omitted rather than queried.
if {[string toupper [uvhs::env_or_default DIFFTEST_HOSTIF XDMA]] eq "XDMA"} {
    create_clock -name pcie_ep_refclk -period 10 [get_ports [fpga_diff_top_port pcie_ep_gt_ref_clk_p]]
}

proc fpga_diff_set_async_clock_groups {} {
    set groups [list]
    set async_clocks {TMCLK CPU_CLK_IN UART_CLK_IN jtag_vclk}
    if {[llength [get_clocks -quiet LLC_CLK_IN]]} {
        lappend async_clocks LLC_CLK_IN
    }
    foreach clock $async_clocks {
        set clks [get_clocks -quiet -include_generated_clocks $clock]
        if {[llength $clks]} {
            lappend groups -group $clks
        }
    }
    if {[string toupper [uvhs::env_or_default DIFFTEST_HOSTIF XDMA]] eq "GBUS"} {
        set ddr_gbus_clocks [lsort -unique [concat \
            [get_clocks -quiet -include_generated_clocks ddr_ref_clk] \
            [get_clocks -quiet -include_generated_clocks GBUS_HOST_CLK]]]
        if {[llength $ddr_gbus_clocks]} {
            lappend groups -group $ddr_gbus_clocks
        }
    } else {
        set ddr_clocks [get_clocks -quiet -include_generated_clocks ddr_ref_clk]
        if {[llength $ddr_clocks]} {
            lappend groups -group $ddr_clocks
        }
        set pcie_clocks [concat \
            [get_clocks -quiet -include_generated_clocks pcie_ep_refclk] \
            [get_clocks -quiet XDMA_AXI_ACLK]]
        if {[llength $pcie_clocks]} {
            lappend groups -group [lsort -unique $pcie_clocks]
        }
    }
    if {[llength $groups] >= 4} {
        set_clock_groups -asynchronous {*}$groups
    }
}
