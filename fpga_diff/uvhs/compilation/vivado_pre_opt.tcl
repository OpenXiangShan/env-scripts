################################################################################
# Vivado constraints that must be applied after the UVHS netlist is linked.
# Queries are scoped to shallow containers (core_def / clock cones) so large
# multi-million-LUT partitions avoid repeated full-netlist hierarchical scans.
################################################################################

proc fpga_diff_in_instance {inst body} {
    set code [catch {
        current_instance $inst
        uplevel 1 $body
    } result opts]
    current_instance
    if {$code == 1} {
        return -options $opts "scan of $inst failed: $result"
    }
    return -options $opts $result
}

# Keep Vivado handles as values: a register name such as ff_reg[0] is not
# a literal when passed back to get_cells as a pattern.
proc fpga_diff_collect_seq_dict {instances pattern} {
    set cells {}
    if {![llength $instances]} { return $cells }
    foreach cell [filter $instances {IS_PRIMITIVE && IS_SEQUENTIAL}] {
        dict set cells $cell $cell
    }
    foreach inst [filter $instances {!IS_PRIMITIVE}] {
        fpga_diff_in_instance $inst {
            foreach cell [get_cells -hier -quiet $pattern -filter {IS_SEQUENTIAL}] {
                dict set cells $cell $cell
            }
        }
    }
    return $cells
}

proc fpga_diff_match_dict {pool patterns} {
    set matches {}
    foreach pattern $patterns {
        set matches [dict merge $matches [dict filter $pool key $pattern]]
    }
    return $matches
}

set fpga_diff_refclk_ports {}
foreach pattern {
    pcie_ep_gt_ref_clk_p_pad_net_*
    pcie_ep_gt_ref_clk_n_pad_net_*
    pcie_ep_gt_ref_clk_p
    pcie_ep_gt_ref_clk_n
} {
    foreach port [get_ports -quiet $pattern] {
        if {[lsearch -exact $fpga_diff_refclk_ports $port] < 0} {
            lappend fpga_diff_refclk_ports $port
        }
    }
}
if {[llength $fpga_diff_refclk_ports]} {
    # The imported XDMA IP owns the IBUFDS_GTE4. Prevent Vivado from inserting
    # a fabric input/clock buffer in front of that primitive.
    set_property IO_BUFFER_TYPE NONE $fpga_diff_refclk_ports
    set_property CLOCK_BUFFER_TYPE NONE $fpga_diff_refclk_ports
    puts "INFO: kept XDMA GT refclk pads unbuffered: $fpga_diff_refclk_ports"
}

# Probe shallow containers without descending through the CPU hierarchy.
set fpga_diff_cores [get_cells -quiet {core_def */core_def */*/core_def */*/*/core_def}]
set fpga_diff_cones [get_cells -quiet {
    UV_REPLICATED_CLOCKCONE */UV_REPLICATED_CLOCKCONE
    */*/UV_REPLICATED_CLOCKCONE */*/*/UV_REPLICATED_CLOCKCONE
}]
set fpga_diff_xdma_pool {}
set fpga_diff_gbus_pool {}
set fpga_diff_ddr_pool {}
if {[llength $fpga_diff_cores]} {
    foreach core $fpga_diff_cores {
        set xdma [get_cells -quiet "$core/xdma_ep_i"]
        set gbus [get_cells -quiet [list "$core/gbus_rstn_sync_ff_reg*" \
            "$core/gbus_sys_rstn_sync_ff_reg*" "$core/U_GBUS_HOST/difftest_cfg_axilite_cdc"]]
        set ddr [get_cells -quiet "$core/U_UVHS_UVW_AXI4_TO_DDR4"]
        set fpga_diff_xdma_pool [dict merge $fpga_diff_xdma_pool \
            [fpga_diff_collect_seq_dict $xdma *reg*]]
        set fpga_diff_gbus_pool [dict merge $fpga_diff_gbus_pool \
            [fpga_diff_collect_seq_dict $gbus *reg*]]
        set fpga_diff_ddr_pool [dict merge $fpga_diff_ddr_pool \
            [fpga_diff_collect_seq_dict $ddr *ACTIVE_LOW_PR_OUT_DFF*]]
    }
} else {
    # Unusually deep core_def: share one sequential-cell scan across all CDCs.
    foreach cell [get_cells -hier -quiet {*reg* *ACTIVE_LOW_PR_OUT_DFF*} -filter {IS_SEQUENTIAL}] {
        dict set fpga_diff_xdma_pool $cell $cell
    }
    set fpga_diff_gbus_pool $fpga_diff_xdma_pool
    set fpga_diff_ddr_pool $fpga_diff_xdma_pool
}

set fpga_diff_cdc_cells {}
foreach {label pool_var patterns} {
    axi_clock_converter fpga_diff_xdma_pool {
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/inst/gen_clock_conv.gen_async_lite_conv*/clock_conv_lite_*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/inst/gen_clock_conv.gen_async_lite_conv*/clock_conv_lite_*/handshake/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*clock_conv_lite*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*handshake*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*cdc*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*sync*/*_reg*
    }
    axi_xpm_cdc fpga_diff_xdma_pool {
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/inst/*xpm_cdc*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/inst/*xpm_cdc*/inst/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*xpm_cdc*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*xpm_cdc*/inst/*_reg*
    }
    xdma_reset_and_link fpga_diff_xdma_pool {
        */core_def/xdma_ep_i/xdma_0/inst/*/*cdc*/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/*/*cdc*/inst/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/*/xpm_cdc*/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/*/xpm_cdc*/inst/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/*/arststages_ff_reg*
        */core_def/xdma_ep_i/xdma_0/inst/*/*user_rst*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/udma_wrapper/dma_top/user_rst*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/udma_wrapper/dma_top/*user_rst*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/*cdc*/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/*cdc*/inst/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/*sync*/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/*sync*/inst/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/*rst*sync*reg*
        */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/*reset*sync*reg*
    }
    gbus_axi_clock_converter fpga_diff_gbus_pool {
        */core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc/inst/gen_clock_conv.gen_async_lite_conv*/clock_conv_lite_*/*_reg*
        */core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc/inst/gen_clock_conv.gen_async_lite_conv*/clock_conv_lite_*/handshake/*_reg*
        */core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc/*clock_conv_lite*/*_reg*
        */core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc/*handshake*/*_reg*
        */core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc/*cdc*/*_reg*
        */core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc/*sync*/*_reg*
        */core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc/inst/*xpm_cdc*/*_reg*
        */core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc/*xpm_cdc*/*_reg*
    }
    gbus_reset_sync fpga_diff_gbus_pool {
        */core_def/gbus_rstn_sync_ff_reg*
        */core_def/gbus_sys_rstn_sync_ff_reg*
    }
} {
    set matches [fpga_diff_match_dict [set $pool_var] $patterns]
    set fpga_diff_cdc_cells [dict merge $fpga_diff_cdc_cells $matches]
    puts "INFO: CDC $label ASYNC_REG count=[dict size $matches]"
}
if {[dict size $fpga_diff_cdc_cells]} {
    set_property ASYNC_REG TRUE [dict values $fpga_diff_cdc_cells]
}
puts "INFO: CDC total ASYNC_REG count=[dict size $fpga_diff_cdc_cells]"

# UVHS emits replicated clock cones as primary clocks in each FPGA constraint
# file. Rebuild their source relationship after Vivado links the partition so
# CDC signoff still recognizes the original master clock.
foreach {fpga_diff_clock fpga_diff_master fpga_diff_gate} {
    SOC_GATED_CLK CPU_CLK_IN SOC_CLK_CTRL_UVin_bufgce_1
    REF_CLK       CPU_CLK_IN bufg_ref_clk
    RTC_GATED_CLK TMCLK      RTC_CLK_CTRL_UVin_bufgce_1
} {
    set fpga_diff_gate_input {}
    set fpga_diff_gate_output {}
    if {[llength $fpga_diff_cones]} {
        foreach cone $fpga_diff_cones {
            fpga_diff_in_instance $cone {
                lappend fpga_diff_gate_input {*}[get_pins -hier -quiet "*${fpga_diff_gate}/I"]
                lappend fpga_diff_gate_output {*}[get_pins -hier -quiet "*${fpga_diff_gate}/O"]
            }
        }
    } else {
        set fpga_diff_gate_input [get_pins -hierarchical -quiet -filter \
            "NAME =~ */UV_REPLICATED_CLOCKCONE/*${fpga_diff_gate}/I"]
        set fpga_diff_gate_output [get_pins -hierarchical -quiet -filter \
            "NAME =~ */UV_REPLICATED_CLOCKCONE/*${fpga_diff_gate}/O"]
    }
    if {![llength $fpga_diff_gate_input] && ![llength $fpga_diff_gate_output]} {
        continue
    }
    set fpga_diff_master_clock [get_clocks -quiet $fpga_diff_master]
    if {[llength $fpga_diff_master_clock] != 1 ||
        [llength $fpga_diff_gate_input] != 1 ||
        [llength $fpga_diff_gate_output] != 1} {
        error "required replicated clock path not found for $fpga_diff_clock"
    }
    create_generated_clock -add -name $fpga_diff_clock \
        -master_clock $fpga_diff_master_clock -source $fpga_diff_gate_input \
        -divide_by 1 $fpga_diff_gate_output
}

# Trace upstream from a clock-gating BUFGCE to its driving buffer or clock port
# site so it can be colocated in the same CLOCK_REGION.
proc fpga_diff_find_clock_source_region {gate_cell} {
    set cur_pin [get_pins -quiet "${gate_cell}/I"]
    for {set hop 0} {$hop < 6 && [llength $cur_pin] == 1} {incr hop} {
        set net [get_nets -quiet -segments -of_objects $cur_pin]
        if {![llength $net]} { break }
        set ports [get_ports -quiet -of_objects $net -filter {DIRECTION == IN}]
        if {[llength $ports] == 1} {
            set port [lindex $ports 0]
            if {[get_property PACKAGE_PIN $port] ne ""} {
                set site [get_sites -quiet -of_objects $port]
                if {[llength $site] == 1} {
                    return [get_property CLOCK_REGION $site]
                }
            }
            break
        }
        set drv_pins [get_pins -quiet -leaf -of_objects $net -filter {DIRECTION == OUT}]
        if {[llength $drv_pins] != 1} { break }
        set drv_cell [get_cells -quiet -of_objects [lindex $drv_pins 0]]
        if {[llength $drv_cell] != 1} { break }
        set cr [get_property CLOCK_REGION $drv_cell]
        if {$cr ne ""} { return $cr }
        set next_in [get_pins -quiet -of_objects $drv_cell -filter {DIRECTION == IN && IS_LEAF}]
        if {[llength $next_in] > 1} {
            set next_in [get_pins -quiet -of_objects $drv_cell -filter {REF_PIN_NAME == I}]
        }
        if {[llength $next_in] != 1} { break }
        set cur_pin $next_in
    }
    return ""
}

# Colocate unconstrained BUFGCE clock gates with their source CLOCK_REGION,
# and group parallel REF_CLK / SOC_GATED_CLK siblings into a CLOCK_DELAY_GROUP.
set fpga_diff_cpu_siblings [dict create]
foreach fpga_diff_gate_cell [get_cells -hierarchical -quiet \
    {SOC_CLK_CTRL_UVin_bufgce_1 bufg_ref_clk RTC_CLK_CTRL_UVin_bufgce_1} \
    -filter {REF_NAME =~ BUFG*}] {
    set fpga_diff_gate_name [file tail $fpga_diff_gate_cell]
    if {[get_property CLOCK_REGION $fpga_diff_gate_cell] eq "" &&
        [get_property LOC $fpga_diff_gate_cell] eq "" &&
        [get_property IS_LOC_FIXED $fpga_diff_gate_cell] != 1} {
        set fpga_diff_src_cr [fpga_diff_find_clock_source_region $fpga_diff_gate_cell]
        if {$fpga_diff_src_cr ne "" && [llength [get_clock_regions -quiet $fpga_diff_src_cr]] == 1} {
            set_property CLOCK_REGION $fpga_diff_src_cr $fpga_diff_gate_cell
            puts "INFO: colocated $fpga_diff_gate_cell in CLOCK_REGION $fpga_diff_src_cr"
        }
    }
    if {$fpga_diff_gate_name in {SOC_CLK_CTRL_UVin_bufgce_1 bufg_ref_clk}} {
        set fpga_diff_in_net [get_nets -quiet -segments -of_objects [get_pins -quiet "${fpga_diff_gate_cell}/I"]]
        set fpga_diff_drv_pins {}
        if {[llength $fpga_diff_in_net]} {
            set fpga_diff_drv_pins [get_pins -quiet -leaf -of_objects $fpga_diff_in_net -filter {DIRECTION == OUT}]
        }
        set fpga_diff_out_net [get_nets -quiet -of_objects [get_pins -quiet "${fpga_diff_gate_cell}/O"]]
        if {[llength $fpga_diff_drv_pins] == 1 && [llength $fpga_diff_out_net] == 1} {
            dict lappend fpga_diff_cpu_siblings [lindex $fpga_diff_drv_pins 0] [lindex $fpga_diff_out_net 0]
        }
    }
}
set fpga_diff_cdg_idx 0
dict for {fpga_diff_drv_key fpga_diff_out_nets} $fpga_diff_cpu_siblings {
    set fpga_diff_out_nets [lsort -unique $fpga_diff_out_nets]
    if {[llength $fpga_diff_out_nets] >= 2} {
        set fpga_diff_grp "fpga_diff_cpu_clk_grp_${fpga_diff_cdg_idx}"
        incr fpga_diff_cdg_idx
        set_property CLOCK_DELAY_GROUP $fpga_diff_grp $fpga_diff_out_nets
        puts "INFO: set CLOCK_DELAY_GROUP $fpga_diff_grp on $fpga_diff_out_nets"
    }
}

set fpga_diff_hostif XDMA
if {[info exists ::env(DIFFTEST_HOSTIF)] && $::env(DIFFTEST_HOSTIF) ne ""} {
    set fpga_diff_hostif [string toupper $::env(DIFFTEST_HOSTIF)]
}

set fpga_diff_no_diff 0
if {[info exists ::env(NO_DIFF)] && $::env(NO_DIFF) eq "1"} {
    set fpga_diff_no_diff 1
}

set fpga_diff_async_groups [list]
set fpga_diff_async_clock_names {TMCLK CPU_CLK_IN jtag_vclk pcie_ep_refclk}
set fpga_diff_has_gbus_clk [expr {[llength [get_clocks -quiet GBUS_HOST_CLK]] > 0}]
if {$fpga_diff_has_gbus_clk || $fpga_diff_hostif eq "GBUS" || $fpga_diff_no_diff == 1} {
    lappend fpga_diff_async_clock_names UART_CLK_IN
}
foreach fpga_diff_clock $fpga_diff_async_clock_names {
    set fpga_diff_clks [get_clocks -quiet -include_generated_clocks $fpga_diff_clock]
    if {[llength $fpga_diff_clks]} {
        lappend fpga_diff_async_groups -group $fpga_diff_clks
    }
}
# Keep ddr_ref_clk and GBus MMCM clocks (clk_out1_gbus_clk_wiz / GBUS_HOST_CLK)
# in one combined group so generated clocks never appear in two async groups.
set fpga_diff_ddr_gbus_clocks [lsort -unique [concat \
    [get_clocks -quiet -include_generated_clocks ddr_ref_clk] \
    [get_clocks -quiet -include_generated_clocks GBUS_HOST_CLK]]]
if {[llength $fpga_diff_ddr_gbus_clocks]} {
    lappend fpga_diff_async_groups -group $fpga_diff_ddr_gbus_clocks
}
if {[llength $fpga_diff_async_groups] >= 4} {
    set_clock_groups -asynchronous {*}$fpga_diff_async_groups
}

proc fpga_diff_min_clock_period {label cells} {
    set clks [get_clocks -quiet -of_objects \
        [get_pins -quiet -of_objects $cells -filter {IS_CLOCK}]]
    if {![llength $clks]} {
        error "no clock found on $label registers"
    }
    set min_period ""
    foreach clk_obj $clks {
        set period [get_property PERIOD $clk_obj]
        if {$min_period eq "" || $period < $min_period} {
            set min_period $period
        }
    }
    return $min_period
}

proc fpga_diff_constrain_gray_bus_skew {pool label dst_patterns expected_width} {
    set dst_cells [dict values [fpga_diff_match_dict $pool $dst_patterns]]
    if {[llength $dst_cells] != $expected_width} {
        error [format "expected %d Gray sync registers for %s, got %d" \
            $expected_width $label [llength $dst_cells]]
    }
    set d_pins [get_pins -quiet -of_objects $dst_cells -filter {REF_PIN_NAME == D}]
    set src_cells {}
    foreach cell [all_fanin -flat -startpoints_only -only_cells -trace_arcs all $d_pins] {
        if {[get_property IS_SEQUENTIAL $cell] && $cell ni $src_cells} {
            lappend src_cells $cell
        }
    }
    if {[llength $src_cells] != $expected_width} {
        error [format "expected %d Gray launch registers for %s, got %d" \
            $expected_width $label [llength $src_cells]]
    }
    set launch_period [fpga_diff_min_clock_period "$label launch" $src_cells]
    set capture_period [fpga_diff_min_clock_period "$label capture" $dst_cells]
    set skew_bound [expr {$launch_period < $capture_period ? $launch_period : $capture_period}]
    set_max_delay -datapath_only -from $src_cells -to $dst_cells $skew_bound
    set_bus_skew -from $src_cells -to $dst_cells $skew_bound
    puts [format "INFO: constrained %s Gray max delay and bus skew <= %.3f ns (src=%d dst=%d)" \
        $label $skew_bound [llength $src_cells] [llength $dst_cells]]
}

set fpga_diff_io_pool {}
if {[llength $fpga_diff_cores]} {
    foreach core $fpga_diff_cores {
        set io_sub [get_cells -quiet [list \
            "$core/U_UVHS_IO_SUBSYS" "$core/U_UVHS_IO_SUBSYS_UVin_*"]]
        set fpga_diff_io_pool [dict merge $fpga_diff_io_pool \
            [fpga_diff_collect_seq_dict $io_sub *gray_*sync1_reg*]]
    }
} else {
    foreach cell [get_cells -hier -quiet {*gray_*sync1_reg*} -filter {IS_SEQUENTIAL}] {
        dict set fpga_diff_io_pool $cell $cell
    }
}

set fpga_diff_owns_vuart_cdc [expr {
    [dict size [fpga_diff_match_dict $fpga_diff_io_pool {
        *core_def/U_UVHS_IO_SUBSYS/U_UVHS_VUART0/u_tx_afifo/*
        *core_def/U_UVHS_IO_SUBSYS/U_UVHS_VUART0/*u_tx_afifo*
        *core_def/U_UVHS_IO_SUBSYS_UVin_U_UVHS_VUART0/*u_tx_afifo*
    }]] > 0
}]
if {$fpga_diff_owns_vuart_cdc} {
    foreach {fifo_name expected_width} {
        u_tx_afifo 14
        u_rx_afifo 12
    } {
        foreach {dir dst_name} {
            {wgray->wgray_rsync1} wgray_rsync1
            {rgray->rgray_wsync1} rgray_wsync1
        } {
            fpga_diff_constrain_gray_bus_skew $fpga_diff_io_pool \
                "U_UVHS_VUART0/${fifo_name} ${dir}" [list \
                "*core_def/U_UVHS_IO_SUBSYS/U_UVHS_VUART0/${fifo_name}/${dst_name}_reg*" \
                "*core_def/U_UVHS_IO_SUBSYS/U_UVHS_VUART0/*${fifo_name}*${dst_name}_reg*" \
                "*core_def/U_UVHS_IO_SUBSYS_UVin_U_UVHS_VUART0/*${fifo_name}*${dst_name}_reg*"] \
                $expected_width
        }
    }
}

set fpga_diff_owns_virtio_dma_cdc [expr {
    [dict size [fpga_diff_match_dict $fpga_diff_io_pool {
        *core_def/U_UVHS_IO_SUBSYS/U_UVHS_GBUS_DMA_BRIDGE/u_aw_fifo/*
        *core_def/U_UVHS_IO_SUBSYS/U_UVHS_GBUS_DMA_BRIDGE/*u_aw_fifo*
        *core_def/U_UVHS_IO_SUBSYS_UVin_U_UVHS_GBUS_DMA_BRIDGE/*u_aw_fifo*
    }]] > 0
}]
if {$fpga_diff_owns_virtio_dma_cdc} {
    foreach fifo_name {u_aw_fifo u_w_fifo u_b_fifo u_ar_fifo u_r_fifo} {
        foreach {dir dst_name} {
            {wgray->wgray_rsync1} wgray_rsync1
            {rgray->rgray_wsync1} rgray_wsync1
        } {
            fpga_diff_constrain_gray_bus_skew $fpga_diff_io_pool \
                "U_UVHS_GBUS_DMA_BRIDGE/${fifo_name} ${dir}" [list \
                "*core_def/U_UVHS_IO_SUBSYS/U_UVHS_GBUS_DMA_BRIDGE/${fifo_name}/${dst_name}_reg*" \
                "*core_def/U_UVHS_IO_SUBSYS/U_UVHS_GBUS_DMA_BRIDGE/*${fifo_name}*${dst_name}_reg*" \
                "*core_def/U_UVHS_IO_SUBSYS_UVin_U_UVHS_GBUS_DMA_BRIDGE/*${fifo_name}*${dst_name}_reg*"] 6
        }
    }
}

# The XDMA IP creates a 1 MHz pre-PERST clock on this BUFG_GT. It is an
# independent primary clock imported with the XDMA DCP, so it is not included
# in the generated clocks rooted at the board PCIe reference clock above.
set fpga_diff_xdma_intclk_pins {}
if {[llength $fpga_diff_cores]} {
    foreach core $fpga_diff_cores {
        foreach pcie [get_cells -quiet "$core/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst"] {
            fpga_diff_in_instance $pcie {
                lappend fpga_diff_xdma_intclk_pins {*}[get_pins -hier -quiet -filter \
                    {NAME =~ */phy_clk_i/bufg_gt_intclk/O}]
            }
        }
    }
} else {
    set fpga_diff_xdma_intclk_pins [get_pins -hierarchical -quiet -filter {
        NAME =~ */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/phy_clk_i/bufg_gt_intclk/O
    }]
}
set fpga_diff_xdma_intclks [get_clocks -quiet -of_objects \
    $fpga_diff_xdma_intclk_pins]
set fpga_diff_pcie_refclks [get_clocks -quiet pcie_ep_refclk]
if {[llength $fpga_diff_xdma_intclks] && [llength $fpga_diff_pcie_refclks]} {
    set_clock_groups -asynchronous \
        -group $fpga_diff_xdma_intclks -group $fpga_diff_pcie_refclks
    puts "INFO: constrained XDMA pre-PERST clock-to-PCIe refclk CDC: \
        sources=[llength $fpga_diff_xdma_intclks] \
        destinations=[llength $fpga_diff_pcie_refclks]"
} else {
    puts "INFO: no XDMA pre-PERST clock-to-PCIe refclk CDC on this FPGA"
}

# The DDR reset controller is clocked by the MIG MMCM. When partitioning puts
# its peripheral_aresetn consumer on another FPGA, UVHS inserts a TDM input
# synchronizer clocked by the GT TX clock. The MIG clock is not a DUT clock, so
# the generated DUT-to-TDM exceptions do not cover this reset-only crossing.
set fpga_diff_ddr_reset_regs [dict values [fpga_diff_match_dict $fpga_diff_ddr_pool {
    */core_def/U_UVHS_UVW_AXI4_TO_DDR4/*/proc_sys_reset_0/U0/ACTIVE_LOW_PR_OUT_DFF*
}]]
if {[llength $fpga_diff_ddr_reset_regs]} {
    set fpga_diff_ddr_reset_q [get_pins -of_objects $fpga_diff_ddr_reset_regs \
        -filter {REF_PIN_NAME == Q}]
    set fpga_diff_ddr_reset_endpoints [all_fanout -flat -endpoints_only \
        -trace_arcs all -from $fpga_diff_ddr_reset_q]
    set fpga_diff_tdm_tx_sync_d_pins {}
    foreach fpga_diff_pin $fpga_diff_ddr_reset_endpoints {
        set pnm "$fpga_diff_pin"
        if {([string match "*/uvtdm_tx_ctrl_inst/sync_flop_0_reg*/D" $pnm] ||
             [string match "*/tx_data_*/uvtdm_parity_g/sync_flop_0_reg*/D" $pnm]) &&
            [get_property -quiet REF_PIN_NAME $fpga_diff_pin] eq "D" &&
            [string is true -strict [get_property -quiet ASYNC_REG [get_cells -quiet -of_objects $fpga_diff_pin]]]} {
            lappend fpga_diff_tdm_tx_sync_d_pins $fpga_diff_pin
        }
    }
    if {[llength $fpga_diff_tdm_tx_sync_d_pins]} {
        set_false_path -from $fpga_diff_ddr_reset_regs \
            -to $fpga_diff_tdm_tx_sync_d_pins
        puts "INFO: constrained DDR reset-to-TDM CDC: \
            sources=[llength $fpga_diff_ddr_reset_regs] \
            destinations=[llength $fpga_diff_tdm_tx_sync_d_pins]"
    } else {
        puts "INFO: no DDR reset-to-TDM CDC endpoints on this FPGA"
    }
} else {
    puts "INFO: no DDR reset-to-TDM CDC sources on this FPGA"
}
