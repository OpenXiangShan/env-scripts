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
    LLC_GATED_CLK LLC_CLK_IN LLC_CLK_CTRL_UVin_bufgce_1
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
    {SOC_CLK_CTRL_UVin_bufgce_1 bufg_ref_clk LLC_CLK_CTRL_UVin_bufgce_1 RTC_CLK_CTRL_UVin_bufgce_1} \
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
set fpga_diff_has_llc_clk [expr {[llength [get_clocks -quiet LLC_CLK_IN]] > 0}]
if {$fpga_diff_has_llc_clk} {
    lappend fpga_diff_async_clock_names LLC_CLK_IN
}
set fpga_diff_has_gbus_clk [expr {[llength [get_clocks -quiet GBUS_HOST_CLK]] > 0}]
if {$fpga_diff_has_llc_clk || $fpga_diff_has_gbus_clk || $fpga_diff_hostif eq "GBUS" || $fpga_diff_no_diff == 1} {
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

# DiffTest / async-SoC ASYNC_REG and bus-skew constraints.
proc fpga_diff_pool_cells {pool patterns} {
    return [dict values [fpga_diff_match_dict $pool $patterns]]
}

proc fpga_diff_mark_exact_sync {pool patterns count label} {
    set regs [fpga_diff_pool_cells $pool $patterns]
    if {[llength $regs] != $count} {
        error "expected $count $label FFs on F2, got [llength $regs]"
    }
    set_property ASYNC_REG TRUE $regs
}

proc fpga_diff_data_startpoints {cells} {
    set pins [get_pins -quiet -of_objects $cells -filter {REF_PIN_NAME == D}]
    return [all_fanin -flat -startpoints_only -only_cells -trace_arcs all $pins]
}

proc fpga_diff_cell_clocks {cells} {
    return [get_clocks -quiet -of_objects [get_pins -quiet -of_objects $cells -filter {IS_CLOCK}]]
}

proc fpga_diff_filter_cells_by_clocks {cells allowed_clks} {
    set out {}
    foreach cell $cells {
        if {![get_property IS_SEQUENTIAL $cell] || $cell in $out} { continue }
        foreach clk [fpga_diff_cell_clocks $cell] {
            if {$clk in $allowed_clks} {
                lappend out $cell
                break
            }
        }
    }
    return $out
}

proc fpga_diff_min_clock_period {label cells} {
    set clks [fpga_diff_cell_clocks $cells]
    if {![llength $clks]} { error "no clock found on $label registers" }
    set periods {}
    foreach clk $clks { lappend periods [get_property PERIOD $clk] }
    return [lindex [lsort -real $periods] 0]
}

proc fpga_diff_constrain_gray_bus_skew {label dst_cells expected_gray_width} {
    set width [llength $dst_cells]
    if {$expected_gray_width == 0} {
        # Only the first required CHI txreq_flit widx may infer the queue depth.
        if {$width < 3 || $width > 16} { error "invalid inferred CHI Gray width $width for $label" }
        puts "INFO: inferred CHI Gray width=$width from $label"
    } elseif {$width != $expected_gray_width} {
        error "expected $expected_gray_width Gray sync registers for $label, got $width"
    }
    set src_cells {}
    foreach cell [fpga_diff_data_startpoints $dst_cells] {
        if {[get_property IS_SEQUENTIAL $cell] && $cell ni $src_cells} {
            lappend src_cells $cell
        }
    }
    if {[llength $src_cells] != $width} {
        error "expected $width Gray launch registers for $label, got [llength $src_cells]"
    }
    set launch [fpga_diff_min_clock_period "$label launch" $src_cells]
    set capture [fpga_diff_min_clock_period "$label capture" $dst_cells]
    set bound [expr {min($launch, $capture)}]
    set_bus_skew -from $src_cells -to $dst_cells $bound
    puts "INFO: constrained $label Gray bus skew <= $bound ns (width=$width)"
    return [list $src_cells $width $capture]
}

proc fpga_diff_constrain_async_clock_fifo {label pool root width} {
    set wptr_dst [fpga_diff_pool_cells $pool "$root/wrPtrGraySync_0_reg*"]
    lassign [fpga_diff_constrain_gray_bus_skew "$label wrPtrGray" $wptr_dst $width] wptr_src _ period
    fpga_diff_constrain_gray_bus_skew "$label rdPtrGray" \
        [fpga_diff_pool_cells $pool "$root/rdPtrGraySync_0_reg*"] $width

    set mem [fpga_diff_pool_cells $pool [list "$root/mem_ext/*" "$root/memBanks_*_ext/*" "$root/mem_reg*"]]
    set mem_src [fpga_diff_filter_cells_by_clocks $mem [fpga_diff_cell_clocks $wptr_src]]
    if {![llength $mem_src]} {
        error "no source-domain storage cells found for $label payload bus skew"
    }
    set pins [get_pins -quiet -of_objects $mem_src -filter {DIRECTION == OUT}]
    set payload_dst [fpga_diff_filter_cells_by_clocks \
        [all_fanout -flat -endpoints_only -only_cells -from $pins] [fpga_diff_cell_clocks $wptr_dst]]
    if {![llength $payload_dst]} {
        error "no destination-domain payload capture registers found for $label"
    }
    set_bus_skew -from [concat $wptr_src $mem_src] -to [concat $wptr_dst $payload_dst] $period
    puts "INFO: constrained $label payload skew <= $period ns (mem=[llength $mem_src] dst=[llength $payload_dst])"
}

proc fpga_diff_constrain_rocket_async_queue {label pool src dst expected_gray_width {has_payload 1}} {
    set widx_dst [fpga_diff_pool_cells $pool "$dst/*widx_widx_gray*output_chain*sync_2_reg*"]
    set ridx_dst [fpga_diff_pool_cells $pool "$src/*ridx_ridx_gray*output_chain*sync_2_reg*"]
    # Only skip a credit queue if both pointers are absent from the netlist.
    if {!$has_payload && ![llength $widx_dst] && ![llength $ridx_dst]} {
        return $expected_gray_width
    }
    lassign [fpga_diff_constrain_gray_bus_skew "$label widx_gray" $widx_dst $expected_gray_width] \
        widx_src width period
    fpga_diff_constrain_gray_bus_skew "$label ridx_gray" $ridx_dst $width
    if {!$has_payload} { return $width }

    set cdc_dst [fpga_diff_pool_cells $pool "$dst/*io_deq_bits_deq_bits_reg*cdc_reg*"]
    if {![llength $cdc_dst]} {
        error "missing AsyncQueue payload capture registers (cdc_reg) for $label"
    }
    set mem_src [fpga_diff_filter_cells_by_clocks \
        [fpga_diff_data_startpoints $cdc_dst] [fpga_diff_cell_clocks $widx_src]]
    if {![llength $mem_src]} {
        error "no source-domain mem launch registers found driving $label cdc_reg"
    }
    set_bus_skew -from [concat $widx_src $mem_src] -to [concat $widx_dst $cdc_dst] $period
    puts "INFO: constrained $label payload skew <= $period ns (mem=[llength $mem_src] cdc=[llength $cdc_dst])"
    return $width
}

# Reuse the shallow core roots without descending through core_with_l2.
set fpga_diff_cpu_tops {}
if {[llength $fpga_diff_cores]} {
    foreach core $fpga_diff_cores { lappend fpga_diff_cpu_tops "$core/U_CPU_TOP" }
} else {
    set fpga_diff_cpu_tops [get_cells -quiet {
        core_def/U_CPU_TOP */core_def/U_CPU_TOP */*/core_def/U_CPU_TOP */*/*/core_def/U_CPU_TOP
    }]
}

set _fpga_diff_async_container_pats {}
set fpga_diff_core_probe_pats {}
foreach ct $fpga_diff_cpu_tops {
    foreach child {
        u_difftest_ctrl inter_llc_rstn_sync difftest_cfg difftest_host
        difftest_memCtrl difftest_commandCDC difftest_statusCDC
    } {
        lappend _fpga_diff_async_container_pats "$ct/$child" "$ct/${child}_UVin_*"
    }
    foreach child {difftest_memResetSync_* difftest_cfgResetActive* difftest_memInitEpoch* difftest_memH2CEpoch*} {
        lappend _fpga_diff_async_container_pats "$ct/$child"
    }
    if {!$fpga_diff_has_llc_clk} { continue }
    foreach cpu_pfx [list "$ct/cpu/" "${ct}/cpu_UVin_"] {
        lappend fpga_diff_core_probe_pats "${cpu_pfx}core_with_l2*"
        foreach child {
            downstreamCHI_chi_async_* clint_time_source* time_sink* imsic_bus_tops*
            nocMisc/timer* nocMisc/syscnt* nocMisc_UVin_timer* nocMisc_UVin_syscnt*
            core_int_cdc_* core_imsic_cdc_* soc_hart_reset_cdc_* soc_beu_cdc_*
            msi_async_bridge_* teemsi_async_bridge_* msiSrcResetOpt_msi_src_reset_sync_*
            msi_src_reset_sync_* core_reset_sync_* resetGen*
        } {
            lappend _fpga_diff_async_container_pats "${cpu_pfx}${child}"
        }
    }
}
# Normalize hierarchy only in the keys; keep the linked Vivado cells as values.
set cdc_pool {}
if {[llength $_fpga_diff_async_container_pats]} {
    dict for {nm cell} [fpga_diff_collect_seq_dict [get_cells -quiet $_fpga_diff_async_container_pats] *] {
        dict set cdc_pool [string map {"_UVin_" "/"} $nm] $cell
    }
}
set ctop "*core_def/U_CPU_TOP"
set cpu_pfx "$ctop/cpu"
set fpga_diff_async_soc_cdc_cells {}
foreach {label patterns} {
    difftest_mem_cdc {
        difftest_commandCDC/ackSync_*_reg* difftest_commandCDC/reqSync_*_reg*
        difftest_statusCDC/ackSync_*_reg*  difftest_statusCDC/reqSync_*_reg*
        difftest_memCtrl/*hostResetSync*_reg* difftest_memCtrl/*enableSync*_reg*
        difftest_memCtrl/*PtrGraySync_*_reg* difftest_host/*PtrGraySync_*_reg*
        difftest_memResetSync_*_reg*
    }
    rocket_async_sync {cpu/*output_chain*sync_[012]_reg*}
    clk_en_cdc {
        u_difftest_ctrl/u_difftest_ref_rstn_sync/*_reg*
        u_difftest_ctrl/difftest_sys_rstn_sync/*_reg*
        u_difftest_ctrl/difftest_cpu_rstn_sync/*_reg*
        u_difftest_ctrl/llc_gate_enable_sync/*sync*_reg*
        u_difftest_ctrl/rtc_gate_enable_sync/*sync*_reg*
        inter_llc_rstn_sync/*_reg*
    }
} {
    set pats {}
    foreach pat $patterns { lappend pats "$ctop/$pat" }
    set matched [fpga_diff_match_dict $cdc_pool $pats]
    set fpga_diff_async_soc_cdc_cells [dict merge $fpga_diff_async_soc_cdc_cells $matched]
    puts "INFO: DiffTest/async-SoC CDC $label ASYNC_REG count=[dict size $matched]"
}
if {[dict size $fpga_diff_async_soc_cdc_cells]} {
    set_property ASYNC_REG TRUE [dict values $fpga_diff_async_soc_cdc_cells]
}
puts "INFO: DiffTest/async-SoC CDC total ASYNC_REG count=[dict size $fpga_diff_async_soc_cdc_cells]"

# set_bus_skew remains enforced alongside asynchronous clock groups.
if {$fpga_diff_has_llc_clk} {
    set chi_pfx "$cpu_pfx/downstreamCHI_chi_async"
    set timer_pfx "$cpu_pfx/nocMisc"
    set fpga_diff_owns_core_tile [expr {
        ([llength $fpga_diff_core_probe_pats] && [llength [get_cells -quiet $fpga_diff_core_probe_pats]]) ||
        [llength [dict keys $cdc_pool "${chi_pfx}_source_*/*"]] > 0
    }]
    foreach {owner patterns} [list \
        cfg [list "$ctop/difftest_cfg/*" "$ctop/difftest_commandCDC/*"] \
        h2c "$ctop/difftest_memCtrl/h2c/*" \
        c2h "$ctop/difftest_host/diff2axis/fifo/*" \
        timer [list "$timer_pfx/timer_time_source/*" "$timer_pfx/timer_time_sink/*" \
                    "$timer_pfx/timer/*" "$timer_pfx/syscnt/*"]] {
        set owns($owner) [expr {[dict size [fpga_diff_match_dict $cdc_pool $patterns]] > 0}]
    }
    puts "INFO: async-SoC CDC ownership: core=$fpga_diff_owns_core_tile cfg=$owns(cfg) h2c=$owns(h2c) c2h=$owns(c2h) timer=$owns(timer)"
    if {$fpga_diff_owns_core_tile} {
        foreach req {cfg h2c c2h} {
            if {!$owns($req)} { error "missing expected async-SoC $req CDC cells on core FPGA" }
        }
    }

    if {$owns(cfg)} {
        # StableUIntCDC bundled data and its request toggle.
        foreach {inst dst_clk} {difftest_commandCDC LLC_CLK_IN difftest_statusCDC CPU_CLK_IN} {
            foreach reg {sourceValue request destValue reqSync_0} {
                set endpoint($reg) [fpga_diff_pool_cells $cdc_pool "$ctop/$inst/${reg}_reg*"]
                if {![llength $endpoint($reg)]} { error "missing StableUIntCDC $reg for $inst" }
            }
            set period [get_property PERIOD [get_clocks $dst_clk]]
            set_bus_skew -from [concat $endpoint(sourceValue) $endpoint(request)] \
                -to [concat $endpoint(destValue) $endpoint(reqSync_0)] $period
            puts "INFO: constrained $inst bus skew <= $period ns"
        }
    }
    foreach {owner fifo width} {h2c difftest_memCtrl/h2c/fifo 6 c2h difftest_host/diff2axis/fifo 5} {
        if {$owns($owner)} { fpga_diff_constrain_async_clock_fifo $fifo $cdc_pool "$ctop/$fifo" $width }
    }

    set msi_reset_pats [list "$cpu_pfx/msiSrcResetOpt_msi_src_reset_sync_*/*" "$cpu_pfx/msi_src_reset_sync_*/*"]
    set core_reset_pat "$cpu_pfx/core_reset_sync_*/*"
    if {$fpga_diff_owns_core_tile} {
        foreach side {src dst} {
            set reg "${side}_cred_gray_sync_0"
            fpga_diff_constrain_gray_bus_skew "rtc_gate_enable_sync $reg" \
                [fpga_diff_pool_cells $cdc_pool "$ctop/u_difftest_ctrl/rtc_gate_enable_sync/${reg}_reg*"] 4
        }

        set tiles(source) {}
        set tiles(sink) {}
        foreach nm [dict keys $cdc_pool "${chi_pfx}_*/*"] {
            if {[regexp {/downstreamCHI_chi_async_(source|sink)_([0-9]+)/} $nm -> side idx] &&
                $idx ni $tiles($side)} {
                lappend tiles($side) $idx
            }
        }
        foreach side {source sink} { set tiles($side) [lsort -integer $tiles($side)] }
        if {![llength $tiles(source)] || $tiles(source) ne $tiles(sink)} {
            error "mismatched or missing CHI async bridge tiles on F2 (sources={$tiles(source)} sinks={$tiles(sink)})"
        }
        # Infer once from the first tile's required txreq_flit; credits flow in reverse.
        set chi_width 0
        foreach idx $tiles(source) {
            set tx "${chi_pfx}_source_$idx"
            set rx "${chi_pfx}_sink_$idx"
            foreach {channels src dst} [list {txreq txrsp txdat} $tx $rx {rxrsp rxdat rxsnp} $rx $tx] {
                foreach channel $channels {
                    set chi_width [fpga_diff_constrain_rocket_async_queue "chi_async_$idx/${channel}_flit" \
                        $cdc_pool "$src/*asyncQSource_${channel}_flit" "$dst/*asyncQSink_${channel}_flit" $chi_width]
                    fpga_diff_constrain_rocket_async_queue "chi_async_$idx/${channel}_lcrdv" $cdc_pool \
                        "$dst/*asyncQBitSource_${channel}_lcrdv" "$src/*asyncQBitSink_${channel}_lcrdv" $chi_width 0
                }
            }
        }

        # MSI and TEE-MSI are independently optional. Either requires reset syncs.
        set tile_count [llength $tiles(source)]
        set toggle_count [expr {6 * $tile_count}]
        set has_msi 0
        foreach bridge {msi_async_bridge_* teemsi_async_bridge_*} {
            if {![llength [dict keys $cdc_pool "$cpu_pfx/$bridge/*"]]} { continue }
            set has_msi 1
            set pats {}
            foreach tag {req0Sync0 req0Sync1 req1Sync0 req1Sync1 ackSync0 ackSync1} {
                lappend pats "$cpu_pfx/$bridge/${tag}_reg*"
            }
            fpga_diff_mark_exact_sync $cdc_pool $pats $toggle_count "$bridge toggle-sync"
            puts "INFO: marked $toggle_count $bridge toggle-sync FFs ASYNC_REG on F2"
        }
        set reset_count [expr {3 * $tile_count}]
        if {$has_msi} {
            fpga_diff_mark_exact_sync $cdc_pool $msi_reset_pats $reset_count "MSI source reset sync"
        }
        set regs [fpga_diff_pool_cells $cdc_pool [list $core_reset_pat "$cpu_pfx/resetGen*/*"]]
        if {($has_msi || [llength [dict keys $cdc_pool $core_reset_pat]]) &&
            [llength $regs] < $reset_count} {
            error "expected >= $reset_count core ResetGen FFs on F2, got [llength $regs]"
        }
        if {[llength $regs]} { set_property ASYNC_REG TRUE $regs }
        puts "INFO: F2 CHI tiles=$tiles(source) Gray width=$chi_width MSI=$has_msi core reset FFs=[llength $regs]"
        fpga_diff_constrain_rocket_async_queue cpu/clint_time $cdc_pool \
            "$cpu_pfx/clint_time_source" "$cpu_pfx/time_sink" 4
    } else {
        set leaked [fpga_diff_pool_cells $cdc_pool [list \
            "$cpu_pfx/msi_async_bridge_*/*" "$cpu_pfx/teemsi_async_bridge_*/*" \
            {*}$msi_reset_pats $core_reset_pat "$ctop/difftest_cfgResetActive*" \
            "$ctop/difftest_memInitEpoch*" "$ctop/difftest_memH2CEpoch*"]]
        if {[llength $leaked]} {
            error "unexpected [llength $leaked] F2-only MSI/reset/host-glue sequential cells leaked onto non-core FPGA"
        }
        set imsic_ack_sync [fpga_diff_pool_cells $cdc_pool "$cpu_pfx/imsic_bus_tops*/*output_chain*sync_\[012\]_reg*"]
        if {[llength $imsic_ack_sync]} {
            puts "INFO: marked [llength $imsic_ack_sync] V2 IMSIC return-ACK sync FFs ASYNC_REG on non-core FPGA"
        }
    }
    if {$owns(timer)} {
        fpga_diff_constrain_rocket_async_queue nocMisc/timer_time $cdc_pool \
            "$timer_pfx/timer_time_source" "$timer_pfx/timer_time_sink" 4
    }
}
