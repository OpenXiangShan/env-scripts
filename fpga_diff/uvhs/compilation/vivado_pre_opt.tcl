################################################################################
# Vivado constraints that must be applied after the UVHS netlist is linked.
################################################################################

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

proc fpga_diff_mark_async_regs {label patterns} {
    set cells {}
    foreach pattern $patterns {
        foreach cell [get_cells -hier -quiet \
            -filter "IS_SEQUENTIAL && NAME =~ $pattern"] {
            if {[lsearch -exact $cells $cell] < 0} {
                lappend cells $cell
            }
        }
    }
    if {[llength $cells]} {
        set_property ASYNC_REG TRUE $cells
    }
    puts "INFO: XDMA CDC $label ASYNC_REG count=[llength $cells]"
    return $cells
}

set fpga_diff_xdma_cdc_cells {}
foreach {label patterns} {
    axi_clock_converter {
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/inst/gen_clock_conv.gen_async_lite_conv*/clock_conv_lite_*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/inst/gen_clock_conv.gen_async_lite_conv*/clock_conv_lite_*/handshake/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*clock_conv_lite*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*handshake*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*cdc*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*sync*/*_reg*
    }
    axi_xpm_cdc {
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/inst/*xpm_cdc*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/inst/*xpm_cdc*/inst/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*xpm_cdc*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*xpm_cdc*/inst/*_reg*
    }
    xdma_reset_and_link {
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
} {
    foreach cell [fpga_diff_mark_async_regs $label $patterns] {
        if {[lsearch -exact $fpga_diff_xdma_cdc_cells $cell] < 0} {
            lappend fpga_diff_xdma_cdc_cells $cell
        }
    }
}
puts "INFO: XDMA CDC total ASYNC_REG count=[llength $fpga_diff_xdma_cdc_cells]"

proc fpga_diff_bufgce_variants {gate_names} {
    set variants {}
    foreach gate_name $gate_names {
        lappend variants "${gate_name}_UVin_bufgce_1" "${gate_name}/bufgce_1"
    }
    return $variants
}

proc fpga_diff_bufgce_pin_filter {scope_prefix gate_variants pin_name} {
    set clauses {}
    foreach gate $gate_variants {
        lappend clauses "NAME =~ ${scope_prefix}${gate}/${pin_name}"
    }
    return [join $clauses " || "]
}

set fpga_diff_soc_gate_variants [fpga_diff_bufgce_variants {SOC_CLK_CTRL}]
set fpga_diff_rtc_gate_variants [fpga_diff_bufgce_variants {RTC_CLK_CTRL}]
set fpga_diff_delayer_gate_variants \
    [fpga_diff_bufgce_variants {delayerClock_delayerClockGate delayerClockGate}]

# UVHS emits replicated clock cones as primary clocks in each FPGA constraint
# file. Rebuild their source relationship after Vivado links the partition so
# CDC signoff still recognizes the original master clock.
foreach {fpga_diff_clock fpga_diff_master fpga_diff_gates} [list \
    SOC_GATED_CLK     CPU_CLK_IN $fpga_diff_soc_gate_variants \
    DELAYER_GATED_CLK CPU_CLK_IN $fpga_diff_delayer_gate_variants \
    RTC_GATED_CLK     TMCLK      $fpga_diff_rtc_gate_variants \
] {
    set fpga_diff_gate_input {}
    set fpga_diff_gate_output {}
    foreach fpga_diff_gate $fpga_diff_gates {
        set cand_in [get_pins -hierarchical -quiet -filter \
            "NAME =~ */UV_REPLICATED_CLOCKCONE/${fpga_diff_gate}/I"]
        set cand_out [get_pins -hierarchical -quiet -filter \
            "NAME =~ */UV_REPLICATED_CLOCKCONE/${fpga_diff_gate}/O"]
        if {[llength $cand_in] || [llength $cand_out]} {
            set fpga_diff_gate_input $cand_in
            set fpga_diff_gate_output $cand_out
            break
        }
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

# Match clock tree insertion delay between sibling CPU-domain BUFGCE gates
# (SOC_GATED_CLK and DELAYER_GATED_CLK) whenever delayerClockGate is present on
# this FPGA, reducing inter-tree hold skew while keeping CPU_CLK_IN outside the
# group.
set fpga_diff_delayer_gate_pin [get_pins -hierarchical -quiet -filter \
    [fpga_diff_bufgce_pin_filter "*/endpoint/" $fpga_diff_delayer_gate_variants O]]
set fpga_diff_any_delayer_gate [get_cells -hierarchical -quiet -filter {
    NAME =~ */endpoint/*delayerClockGate*
}]
if {[llength $fpga_diff_any_delayer_gate] > 0 && ![llength $fpga_diff_delayer_gate_pin]} {
    error "found delayer clock gate cell(s) ($fpga_diff_any_delayer_gate) without matching BUFGCE output pin"
}
if {[llength $fpga_diff_delayer_gate_pin] > 0} {
    set fpga_diff_soc_gate_pin [get_pins -hierarchical -quiet -filter \
        [fpga_diff_bufgce_pin_filter "*/core_def/" $fpga_diff_soc_gate_variants O]]
    set fpga_diff_cpu_gate_outputs [concat $fpga_diff_soc_gate_pin $fpga_diff_delayer_gate_pin]
    set fpga_diff_cpu_gate_nets [get_nets -quiet -of_objects $fpga_diff_cpu_gate_outputs]
    if {[llength $fpga_diff_cpu_gate_nets] != 2} {
        error "expected 2 parallel CPU BUFGCE nets for CLOCK_DELAY_GROUP, got [llength $fpga_diff_cpu_gate_nets]: $fpga_diff_cpu_gate_nets"
    }
    set_property CLOCK_DELAY_GROUP XS_GATE_MATCH $fpga_diff_cpu_gate_nets
    puts "INFO: set CLOCK_DELAY_GROUP XS_GATE_MATCH on sibling CPU BUFGCE nets: $fpga_diff_cpu_gate_nets"
}

set fpga_diff_hostif XDMA
if {[info exists ::env(DIFFTEST_HOSTIF)] && $::env(DIFFTEST_HOSTIF) ne ""} {
    set fpga_diff_hostif $::env(DIFFTEST_HOSTIF)
}

set fpga_diff_async_groups [list]
set fpga_diff_async_clock_names {TMCLK ddr_ref_clk CPU_CLK_IN jtag_vclk}
if {[string toupper $fpga_diff_hostif] eq "GBUS"} {
    lappend fpga_diff_async_clock_names UART_CLK_IN
} else {
    lappend fpga_diff_async_clock_names pcie_ep_refclk
}
foreach fpga_diff_clock $fpga_diff_async_clock_names {
    set fpga_diff_clks [get_clocks -quiet -include_generated_clocks $fpga_diff_clock]
    if {[llength $fpga_diff_clks]} {
        lappend fpga_diff_async_groups -group $fpga_diff_clks
    }
}
if {[llength $fpga_diff_async_groups] >= 4} {
    set_clock_groups -asynchronous {*}$fpga_diff_async_groups
}

# The XDMA IP creates a 1 MHz pre-PERST clock on this BUFG_GT. It is an
# independent primary clock imported with the XDMA DCP, so it is not included
# in the generated clocks rooted at the board PCIe reference clock above.
set fpga_diff_xdma_intclk_pins [get_pins -hierarchical -quiet -filter {
    NAME =~ */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/phy_clk_i/bufg_gt_intclk/O
}]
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
set fpga_diff_ddr_reset_regs [get_cells -hier -quiet -filter {
    IS_SEQUENTIAL &&
    NAME =~ */core_def/U_UVHS_UVW_AXI4_TO_DDR4/*/proc_sys_reset_0/U0/ACTIVE_LOW_PR_OUT_DFF*
}]
if {[llength $fpga_diff_ddr_reset_regs]} {
    set fpga_diff_tdm_tx_sync_candidates [get_pins -hier -quiet -filter {
        REF_PIN_NAME == D &&
        NAME =~ */uvtdm_tx_ctrl_inst/sync_flop_0_reg*/D
    }]
    set fpga_diff_tdm_tx_sync_d_pins {}
    if {[llength $fpga_diff_tdm_tx_sync_candidates]} {
        set fpga_diff_ddr_reset_endpoints \
            [all_fanout -flat -endpoints_only -from $fpga_diff_ddr_reset_regs]
        foreach fpga_diff_pin $fpga_diff_tdm_tx_sync_candidates {
            if {[lsearch -exact $fpga_diff_ddr_reset_endpoints $fpga_diff_pin] >= 0} {
                lappend fpga_diff_tdm_tx_sync_d_pins $fpga_diff_pin
            }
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
