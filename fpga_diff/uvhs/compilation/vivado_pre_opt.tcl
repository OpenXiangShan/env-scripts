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

set fpga_diff_async_llc_cdc_cells {}
foreach {label patterns} {
    difftest_mem_cdc {
        */U_CPU_TOP/u_XSTop/difftest_commandCDC/ackSync_*_reg*
        */U_CPU_TOP/u_XSTop/difftest_commandCDC/reqSync_*_reg*
        */U_CPU_TOP/u_XSTop/difftest_statusCDC/ackSync_*_reg*
        */U_CPU_TOP/u_XSTop/difftest_statusCDC/reqSync_*_reg*
        */U_CPU_TOP/u_XSTop/difftest_memReset*_reg*
        */U_CPU_TOP/u_XSTop/difftest_memCtrl/*pcieReset*_reg*
        */U_CPU_TOP/u_XSTop/difftest_memCtrl/*enableSync*_reg*
        */U_CPU_TOP/u_XSTop/difftest_memCtrl/*PtrGraySync_*_reg*
        */U_CPU_TOP/u_XSTop/difftest_host/*PtrGraySync_*_reg*
    }
    rocket_async_sync {
        */U_CPU_TOP/u_XSTop/soc/*output_chain*sync_0_reg*
        */U_CPU_TOP/u_XSTop/soc/*output_chain*sync_1_reg*
        */U_CPU_TOP/u_XSTop/soc/*output_chain*sync_2_reg*
    }
    clk_en_cdc {
        */core_def/difftest_sys_rstn_sync/*_reg*
        */core_def/difftest_sys_rstn_sync_UVin_*_reg*
        */core_def/difftest_cpu_rstn_sync/*_reg*
        */core_def/difftest_cpu_rstn_sync_UVin_*_reg*
        */core_def/gbus_rstn_sync_ff_reg*
        */core_def/gbus_sys_rstn_sync_ff_reg*
        */core_def/llc_gate_enable_sync/*sync*_reg*
        */core_def/llc_gate_enable_sync_UVin_*sync*_reg*
        */core_def/rtc_gate_enable_sync/*sync*_reg*
        */core_def/rtc_gate_enable_sync_UVin_*sync*_reg*
    }
} {
    foreach cell [fpga_diff_mark_async_regs $label $patterns] {
        if {[lsearch -exact $fpga_diff_async_llc_cdc_cells $cell] < 0} {
            lappend fpga_diff_async_llc_cdc_cells $cell
        }
    }
}
puts "INFO: DiffTest/async-LLC CDC total ASYNC_REG count=[llength $fpga_diff_async_llc_cdc_cells]"

# UVHS emits replicated clock cones as primary clocks in each FPGA constraint
# file. Rebuild their source relationship after Vivado links the partition so
# CDC signoff still recognizes the original master clock.
foreach {fpga_diff_clock fpga_diff_master fpga_diff_gates} {
    SOC_GATED_CLK     CPU_CLK_IN {SOC_CLK_CTRL_UVin_bufgce_1 SOC_CLK_CTRL/bufgce_1}
    DELAYER_GATED_CLK CPU_CLK_IN {
        delayerClock_delayerClockGate_UVin_bufgce_1
        delayerClock_delayerClockGate/bufgce_1
        delayerClockGate_UVin_bufgce_1
        delayerClockGate/bufgce_1
    }
    LLC_GATED_CLK     LLC_CLK_IN {LLC_CLK_CTRL_UVin_bufgce_1 LLC_CLK_CTRL/bufgce_1}
    RTC_GATED_CLK     TMCLK      {RTC_CLK_CTRL_UVin_bufgce_1 RTC_CLK_CTRL/bufgce_1}
} {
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

set fpga_diff_hostif XDMA
if {[info exists ::env(DIFFTEST_HOSTIF)] && $::env(DIFFTEST_HOSTIF) ne ""} {
    set fpga_diff_hostif $::env(DIFFTEST_HOSTIF)
}

set fpga_diff_async_groups [list]
set fpga_diff_async_clock_names {TMCLK CPU_CLK_IN jtag_vclk}
set fpga_diff_has_llc_clk [expr {[llength [get_clocks -quiet LLC_CLK_IN]] > 0}]
set fpga_diff_has_gbus_clk [expr {[llength [get_clocks -quiet GBUS_HOST_CLK]] > 0}]
if {$fpga_diff_has_llc_clk} {
    lappend fpga_diff_async_clock_names LLC_CLK_IN
}
if {$fpga_diff_has_llc_clk || $fpga_diff_has_gbus_clk || [string toupper $fpga_diff_hostif] eq "GBUS"} {
    lappend fpga_diff_async_clock_names UART_CLK_IN
}
if {[string toupper $fpga_diff_hostif] ne "GBUS"} {
    lappend fpga_diff_async_clock_names pcie_ep_refclk
}
foreach fpga_diff_clock $fpga_diff_async_clock_names {
    set fpga_diff_group_clocks [get_clocks -quiet -include_generated_clocks $fpga_diff_clock]
    if {[llength $fpga_diff_group_clocks]} {
        lappend fpga_diff_async_groups -group $fpga_diff_group_clocks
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

# Constrain intra-FPGA CDC bus skews across the async-LLC partitions.
# In Vivado, set_bus_skew remains enforced alongside set_clock_groups
# -asynchronous, whereas set_max_delay -datapath_only is overridden.
# Detect ownership per functional block so moving non-H2C difftest_memCtrl to
# F0 enforces fail-closed constraints strictly on the FPGA owning each block.
set fpga_diff_owns_core_tile [expr {
    [llength [get_cells -hier -quiet -filter {
        IS_SEQUENTIAL &&
        (NAME =~ */U_CPU_TOP/u_XSTop/soc/core_with_l2*/* ||
         NAME =~ */U_CPU_TOP/u_XSTop/soc/core_with_l2*_UVin_* ||
         NAME =~ */U_CPU_TOP/u_XSTop/soc/downstreamCHI_chi_async_source_*/* ||
         NAME =~ */U_CPU_TOP/u_XSTop/soc/downstreamCHI_chi_async_source_*_UVin_*)
    }]] > 0
}]
set fpga_diff_owns_difftest_cfg [expr {
    [llength [get_cells -hier -quiet -filter {
        IS_SEQUENTIAL &&
        (NAME =~ */U_CPU_TOP/u_XSTop/difftest_cfg/* ||
         NAME =~ */U_CPU_TOP/u_XSTop/difftest_cfg_UVin_* ||
         NAME =~ */U_CPU_TOP/u_XSTop/difftest_commandCDC/* ||
         NAME =~ */U_CPU_TOP/u_XSTop/difftest_commandCDC_UVin_*)
    }]] > 0
}]
set fpga_diff_owns_h2c_fifo [expr {
    [llength [get_cells -hier -quiet -filter {
        IS_SEQUENTIAL &&
        (NAME =~ */U_CPU_TOP/u_XSTop/difftest_memCtrl/h2c/* ||
         NAME =~ */U_CPU_TOP/u_XSTop/difftest_memCtrl/h2c_UVin_* ||
         NAME =~ */U_CPU_TOP/u_XSTop/difftest_memCtrl/*h2c*fifo*)
    }]] > 0
}]
set fpga_diff_owns_c2h_fifo [expr {
    [llength [get_cells -hier -quiet -filter {
        IS_SEQUENTIAL &&
        (NAME =~ */U_CPU_TOP/u_XSTop/difftest_host/diff2axis/fifo/* ||
         NAME =~ */U_CPU_TOP/u_XSTop/difftest_host/*diff2axis*fifo*)
    }]] > 0
}]
set fpga_diff_owns_timer_async [expr {
    [llength [get_cells -hier -quiet -filter {
        IS_SEQUENTIAL &&
        (NAME =~ */U_CPU_TOP/u_XSTop/soc/nocMisc/timer/* ||
         NAME =~ */U_CPU_TOP/u_XSTop/soc/nocMisc/syscnt/* ||
         NAME =~ */U_CPU_TOP/u_XSTop/soc/nocMisc/syscnt_UVin_*)
    }]] > 0
}]
puts [format "INFO: async-LLC CDC ownership on this FPGA: core=%d cfg=%d h2c=%d c2h=%d timer=%d" \
    $fpga_diff_owns_core_tile $fpga_diff_owns_difftest_cfg \
    $fpga_diff_owns_h2c_fifo $fpga_diff_owns_c2h_fifo $fpga_diff_owns_timer_async]
proc fpga_diff_collect_seq_cells {patterns} {
    set cells {}
    foreach pat $patterns {
        foreach cell [get_cells -hier -quiet -filter "IS_SEQUENTIAL && NAME =~ $pat"] {
            if {$cell ni $cells} {
                lappend cells $cell
            }
        }
    }
    return $cells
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

proc fpga_diff_constrain_gray_bus_skew {label dst_patterns expected_width} {
    set dst_cells [fpga_diff_collect_seq_cells $dst_patterns]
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
    set_bus_skew -from $src_cells -to $dst_cells $skew_bound
    puts [format "INFO: constrained %s Gray bus skew <= %.3f ns (src=%d dst=%d)" \
        $label $skew_bound [llength $src_cells] [llength $dst_cells]]
    return [list $src_cells $dst_cells]
}

# Constrain an intra-FPGA DiffTest AsyncClockFIFO (both Gray pointer directions
# plus async-read Mem storage launch relative to wrPtrGray and destination capture).
proc fpga_diff_constrain_async_clock_fifo {label fifo_roots expected_gray_width} {
    set wptr_pats {}
    set rptr_pats {}
    set mem_pats {}
    foreach root $fifo_roots {
        lappend wptr_pats "${root}wrPtrGraySync_0_reg*"
        lappend rptr_pats "${root}rdPtrGraySync_0_reg*"
        lappend mem_pats \
            "${root}mem_ext/*" "${root}mem_ext_UVin_*" \
            "${root}memBanks_*_ext/*" "${root}memBanks_*_ext_UVin_*" \
            "${root}mem_reg*"
    }
    lassign [fpga_diff_constrain_gray_bus_skew \
        "${label} wrPtrGray->wrPtrGraySync_0" $wptr_pats $expected_gray_width] wptr_src wptr_dst
    fpga_diff_constrain_gray_bus_skew \
        "${label} rdPtrGray->rdPtrGraySync_0" $rptr_pats $expected_gray_width

    set src_clks [get_clocks -quiet -of_objects \
        [get_pins -quiet -of_objects $wptr_src -filter {IS_CLOCK}]]
    set dst_clks [get_clocks -quiet -of_objects \
        [get_pins -quiet -of_objects $wptr_dst -filter {IS_CLOCK}]]
    set dst_period [fpga_diff_min_clock_period "$label payload capture" $wptr_dst]

    set mem_src {}
    foreach cell [fpga_diff_collect_seq_cells $mem_pats] {
        foreach clk_obj [get_clocks -quiet -of_objects \
                [get_pins -quiet -of_objects $cell -filter {IS_CLOCK}]] {
            if {$clk_obj in $src_clks} {
                lappend mem_src $cell
                break
            }
        }
    }
    if {![llength $mem_src]} {
        error "no source-domain storage cells found for $label payload bus skew"
    }
    set mem_out_pins [get_pins -quiet -of_objects $mem_src -filter {DIRECTION == OUT}]
    set payload_dst {}
    foreach cell [all_fanout -flat -endpoints_only -only_cells -from $mem_out_pins] {
        if {![get_property IS_SEQUENTIAL $cell] || $cell in $payload_dst} {
            continue
        }
        foreach clk_obj [get_clocks -quiet -of_objects \
                [get_pins -quiet -of_objects $cell -filter {IS_CLOCK}]] {
            if {$clk_obj in $dst_clks} {
                lappend payload_dst $cell
                break
            }
        }
    }
    if {![llength $payload_dst]} {
        error "no destination-domain payload capture registers found for $label"
    }
    set_bus_skew -from [concat $wptr_src $mem_src] -to [concat $wptr_dst $payload_dst] $dst_period
    puts [format "INFO: constrained %s payload bus skew <= %.3f ns (wptr=%d mem=%d dst=%d)" \
        $label $dst_period [llength $wptr_src] [llength $mem_src] [llength $payload_dst]]
}

# Constrain an intra-FPGA Rocket AsyncQueue pair (both Gray pointer directions
# and, for data-carrying queues, payload launch relative to widx_gray).
proc fpga_diff_constrain_rocket_async_queue {label src_roots dst_roots expected_gray_width has_payload {required 1}} {
    set widx_pats {}
    foreach root $dst_roots { lappend widx_pats "${root}*widx_widx_gray*output_chain*sync_2_reg*" }
    set ridx_pats {}
    foreach root $src_roots { lappend ridx_pats "${root}*ridx_ridx_gray*output_chain*sync_2_reg*" }
    if {!$required &&
        ![llength [fpga_diff_collect_seq_cells $widx_pats]] &&
        ![llength [fpga_diff_collect_seq_cells $ridx_pats]]} {
        puts "INFO: skipping pruned optional AsyncQueue $label"
        return
    }
    lassign [fpga_diff_constrain_gray_bus_skew \
        "${label} widx_gray->widx_widx_gray" $widx_pats $expected_gray_width] widx_src widx_dst
    fpga_diff_constrain_gray_bus_skew \
        "${label} ridx_gray->ridx_ridx_gray" $ridx_pats $expected_gray_width
    if {!$has_payload} {
        return
    }
    set cdc_pats {}
    foreach root $dst_roots { lappend cdc_pats "${root}*io_deq_bits_deq_bits_reg*cdc_reg*" }
    set cdc_dst [fpga_diff_collect_seq_cells $cdc_pats]
    if {![llength $cdc_dst]} {
        error "missing AsyncQueue payload capture registers (cdc_reg) for $label"
    }
    set src_clks [get_clocks -quiet -of_objects \
        [get_pins -quiet -of_objects $widx_src -filter {IS_CLOCK}]]
    set dst_period [fpga_diff_min_clock_period "$label payload capture" $widx_dst]
    set cdc_d_pins [get_pins -quiet -of_objects $cdc_dst -filter {REF_PIN_NAME == D}]
    set mem_src {}
    foreach cell [all_fanin -flat -startpoints_only -only_cells -trace_arcs all $cdc_d_pins] {
        if {![get_property IS_SEQUENTIAL $cell] || $cell in $mem_src} {
            continue
        }
        foreach clk_obj [get_clocks -quiet -of_objects \
                [get_pins -quiet -of_objects $cell -filter {IS_CLOCK}]] {
            if {$clk_obj in $src_clks} {
                lappend mem_src $cell
                break
            }
        }
    }
    if {![llength $mem_src]} {
        error "no source-domain mem launch registers found driving $label cdc_reg"
    }
    set_bus_skew -from [concat $widx_src $mem_src] -to [concat $widx_dst $cdc_dst] $dst_period
    puts [format "INFO: constrained %s payload bus skew <= %.3f ns (widx=%d mem=%d cdc=%d)" \
        $label $dst_period [llength $widx_src] [llength $mem_src] [llength $cdc_dst]]
}

# Match clock tree insertion delay between sibling CPU-domain BUFGCE gates
# (SOC_GATED_CLK and DELAYER_GATED_CLK) on the core FPGA to reduce inter-tree
# hold skew while keeping the upstream parent clock CPU_CLK_IN outside the group.
if {$fpga_diff_owns_core_tile} {
    set fpga_diff_delayer_gate_pin [get_pins -hierarchical -quiet -filter {
        NAME =~ */endpoint/delayerClock_delayerClockGate_UVin_bufgce_1/O ||
        NAME =~ */endpoint/delayerClock_delayerClockGate/bufgce_1/O ||
        NAME =~ */endpoint/delayerClockGate_UVin_bufgce_1/O ||
        NAME =~ */endpoint/delayerClockGate/bufgce_1/O
    }]
    set fpga_diff_any_delayer_gate [get_cells -hierarchical -quiet -filter {
        NAME =~ */endpoint/*delayerClockGate*
    }]
    if {[llength $fpga_diff_any_delayer_gate] > 0 && ![llength $fpga_diff_delayer_gate_pin]} {
        error "found delayer clock gate cell(s) on core tile ($fpga_diff_any_delayer_gate) without matching BUFGCE output pin"
    }
    if {[llength $fpga_diff_delayer_gate_pin] > 0} {
        set fpga_diff_soc_gate_pin [get_pins -hierarchical -quiet -filter {
            NAME =~ */core_def/SOC_CLK_CTRL_UVin_bufgce_1/O ||
            NAME =~ */core_def/SOC_CLK_CTRL/bufgce_1/O
        }]
        set fpga_diff_cpu_gate_outputs [concat $fpga_diff_soc_gate_pin $fpga_diff_delayer_gate_pin]
        set fpga_diff_cpu_gate_nets [get_nets -quiet -of_objects $fpga_diff_cpu_gate_outputs]
        if {[llength $fpga_diff_cpu_gate_nets] != 2} {
            error "expected 2 parallel CPU BUFGCE nets for CLOCK_DELAY_GROUP on core tile, got [llength $fpga_diff_cpu_gate_nets]: $fpga_diff_cpu_gate_nets"
        }
        set_property CLOCK_DELAY_GROUP XS_GATE_MATCH $fpga_diff_cpu_gate_nets
        puts "INFO: set CLOCK_DELAY_GROUP XS_GATE_MATCH on sibling CPU BUFGCE nets: $fpga_diff_cpu_gate_nets"
    }
}
if {$fpga_diff_has_llc_clk} {
    if {$fpga_diff_owns_difftest_cfg} {
        # StableUIntCDC bundled-data skew relative to its request toggle.
        foreach {inst dst_clk} {
            difftest_commandCDC LLC_CLK_IN
            difftest_statusCDC  CPU_CLK_IN
        } {
            set pfx "*/U_CPU_TOP/u_XSTop/${inst}"
            set s_val [fpga_diff_collect_seq_cells [list "${pfx}/sourceValue_reg*" "${pfx}_UVin_sourceValue_reg*"]]
            set s_req [fpga_diff_collect_seq_cells [list "${pfx}/request_reg*" "${pfx}_UVin_request_reg*"]]
            set d_val [fpga_diff_collect_seq_cells [list "${pfx}/destValue_reg*" "${pfx}_UVin_destValue_reg*"]]
            set d_req [fpga_diff_collect_seq_cells [list "${pfx}/reqSync_0_reg*" "${pfx}_UVin_reqSync_0_reg*"]]
            if {![llength $s_val] || ![llength $s_req] || ![llength $d_val] || ![llength $d_req]} {
                error "missing StableUIntCDC endpoints for $inst"
            }
            set period [get_property PERIOD [get_clocks $dst_clk]]
            set_bus_skew -from [concat $s_val $s_req] -to [concat $d_val $d_req] $period
            puts [format "INFO: constrained %s bus skew <= %.3f ns" $inst $period]
        }
    } else {
        puts "INFO: skipping StableUIntCDC bus-skew constraints on this partition"
    }

    if {$fpga_diff_owns_h2c_fifo} {
        # 6-bit Gray pointers and async-read payload of Host-to-LLC H2C AsyncClockFIFO.
        fpga_diff_constrain_async_clock_fifo "difftest_memCtrl/h2c/fifo" [list \
            "*/U_CPU_TOP/u_XSTop/difftest_memCtrl/*h2c*fifo/" \
            "*/U_CPU_TOP/u_XSTop/difftest_memCtrl/*h2c*fifo_UVin_"] 6
    } else {
        puts "INFO: skipping H2C AsyncClockFIFO bus-skew constraints on this partition"
    }

    if {$fpga_diff_owns_c2h_fifo} {
        # 5-bit Gray pointers and async-read payload of CPU-to-Host C2H AsyncClockFIFO.
        fpga_diff_constrain_async_clock_fifo "difftest_host/diff2axis/fifo" [list \
            "*/U_CPU_TOP/u_XSTop/difftest_host/*diff2axis*fifo/" \
            "*/U_CPU_TOP/u_XSTop/difftest_host/*diff2axis*fifo_UVin_"] 5
    } else {
        puts "INFO: skipping C2H AsyncClockFIFO bus-skew constraints on this partition"
    }

    if {$fpga_diff_owns_core_tile} {
        # 4-bit Gray credit pointers of rtc_clk_en_cdc.
        foreach {label dst_name} {
            {rtc_gate_enable_sync src_cred_gray->src_cred_gray_sync_0} src_cred_gray_sync_0
            {rtc_gate_enable_sync dst_cred_gray->dst_cred_gray_sync_0} dst_cred_gray_sync_0
        } {
            fpga_diff_constrain_gray_bus_skew $label [list \
                "*/core_def/rtc_gate_enable_sync/${dst_name}_reg*" \
                "*/core_def/rtc_gate_enable_sync_UVin_${dst_name}_reg*"] 4
        }

        # Every CHI AsyncBridge queue colocated on F2 (Gray pointers + flit payloads).
        foreach side {source sink} {
            set tiles($side) {}
            foreach cell [fpga_diff_collect_seq_cells [list \
                "*/U_CPU_TOP/u_XSTop/soc/downstreamCHI_chi_async_${side}_*/*" \
                "*/U_CPU_TOP/u_XSTop/soc/downstreamCHI_chi_async_${side}_*_UVin_*"]] {
                if {[regexp "/downstreamCHI_chi_async_${side}_(\[0-9\]+)(?:/|_UVin_)" $cell -> idx] &&
                    $idx ni $tiles($side)} {
                    lappend tiles($side) $idx
                }
            }
            set tiles($side) [lsort -integer $tiles($side)]
        }
        if {![llength $tiles(source)] || $tiles(source) ne $tiles(sink)} {
            error "mismatched or missing CHI async bridge tiles on F2 (sources={$tiles(source)} sinks={$tiles(sink)})"
        }
        foreach tile_idx $tiles(source) {
            set chi_src_pfx "*/U_CPU_TOP/u_XSTop/soc/downstreamCHI_chi_async_source_${tile_idx}"
            set chi_snk_pfx "*/U_CPU_TOP/u_XSTop/soc/downstreamCHI_chi_async_sink_${tile_idx}"
            foreach {q_name src_side src_tag dst_side dst_tag has_payload is_req} {
                txreq_flit  src asyncQSource_txreq_flit     snk asyncQSink_txreq_flit     1 1
                txrsp_flit  src asyncQSource_txrsp_flit     snk asyncQSink_txrsp_flit     1 1
                txdat_flit  src asyncQSource_txdat_flit     snk asyncQSink_txdat_flit     1 1
                rxrsp_flit  snk asyncQSource_rxrsp_flit     src asyncQSink_rxrsp_flit     1 1
                rxdat_flit  snk asyncQSource_rxdat_flit     src asyncQSink_rxdat_flit     1 1
                rxsnp_flit  snk asyncQSource_rxsnp_flit     src asyncQSink_rxsnp_flit     1 1
                rxrsp_lcrdv src asyncQBitSource_rxrsp_lcrdv snk asyncQBitSink_rxrsp_lcrdv 0 0
                rxdat_lcrdv src asyncQBitSource_rxdat_lcrdv snk asyncQBitSink_rxdat_lcrdv 0 0
                rxsnp_lcrdv src asyncQBitSource_rxsnp_lcrdv snk asyncQBitSink_rxsnp_lcrdv 0 0
                txreq_lcrdv snk asyncQBitSource_txreq_lcrdv src asyncQBitSink_txreq_lcrdv 0 0
                txrsp_lcrdv snk asyncQBitSource_txrsp_lcrdv src asyncQBitSink_txrsp_lcrdv 0 0
                txdat_lcrdv snk asyncQBitSource_txdat_lcrdv src asyncQBitSink_txdat_lcrdv 0 0
            } {
                set sb [expr {$src_side eq "src" ? $chi_src_pfx : $chi_snk_pfx}]
                set db [expr {$dst_side eq "src" ? $chi_src_pfx : $chi_snk_pfx}]
                fpga_diff_constrain_rocket_async_queue "chi_async_${tile_idx}/${q_name}" \
                    [list "${sb}/*${src_tag}/" "${sb}/*${src_tag}_UVin_" "${sb}_UVin_*${src_tag}_UVin_"] \
                    [list "${db}/*${dst_tag}/" "${db}/*${dst_tag}_UVin_" "${db}_UVin_*${dst_tag}_UVin_"] \
                    4 $has_payload $is_req
            }
        }

        # Colocated LLC->core CLINT time AsyncQueue on F2.
        fpga_diff_constrain_rocket_async_queue "soc/clint_time" \
            [list "*/U_CPU_TOP/u_XSTop/soc/clint_time_source/" "*/U_CPU_TOP/u_XSTop/soc/clint_time_source_UVin_"] \
            [list "*/U_CPU_TOP/u_XSTop/soc/time_sink/" "*/U_CPU_TOP/u_XSTop/soc/time_sink_UVin_"] \
            4 1 1
    } else {
        puts "INFO: skipping F2 RTC/CHI/CLINT bus-skew constraints on this partition"
    }

    if {$fpga_diff_owns_timer_async} {
        # Colocated RTC->LLC TIMER AsyncQueue on F0.
        fpga_diff_constrain_rocket_async_queue "nocMisc/timer_time" \
            [list "*/U_CPU_TOP/u_XSTop/soc/nocMisc/timer_time_source/" "*/U_CPU_TOP/u_XSTop/soc/nocMisc/timer_time_source_UVin_"] \
            [list "*/U_CPU_TOP/u_XSTop/soc/nocMisc/timer_time_sink/" "*/U_CPU_TOP/u_XSTop/soc/nocMisc/timer_time_sink_UVin_"] \
            4 1 1
    } else {
        puts "INFO: skipping F0 TIMER bus-skew constraints on this partition"
    }
} else {
    puts "INFO: skipping async-LLC bus-skew constraints in synchronous build"
}

if {[string toupper $fpga_diff_hostif] eq "GBUS"} {
    set fpga_diff_owns_gbus_axilite_cdc [expr {
        [llength [get_cells -hier -quiet -filter {
            IS_SEQUENTIAL &&
            (NAME =~ */core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc/* ||
             NAME =~ */core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc_UVin_* ||
             NAME =~ */core_def/U_GBUS_HOST_UVin_difftest_cfg_axilite_cdc*)
        }]] > 0
    }]
    if {$fpga_diff_owns_gbus_axilite_cdc} {
        foreach fifo_name {u_write_req u_write_resp u_read_req u_read_resp} {
            foreach {dir dst_name} {
                {wgray->wgray_rsync1} wgray_rsync1
                {rgray->rgray_wsync1} rgray_wsync1
            } {
                fpga_diff_constrain_gray_bus_skew \
                    "U_GBUS_HOST/difftest_cfg_axilite_cdc/${fifo_name} ${dir}" [list \
                    "*/core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc/${fifo_name}/${dst_name}_reg*" \
                    "*/core_def/U_GBUS_HOST/*difftest_cfg_axilite_cdc*${fifo_name}*${dst_name}_reg*"] 3
            }
        }
    } else {
        puts "INFO: skipping GBus AXI-Lite CDC Gray bus-skew constraints on this partition"
    }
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
