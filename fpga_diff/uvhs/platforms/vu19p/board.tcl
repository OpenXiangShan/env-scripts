namespace eval uvhs::board {}

proc uvhs::board::part {} {
    return "xcvu19p-fsva3824-2-e"
}

proc uvhs::board::export_list {origin_dir out_dir no_diff hostif} {
    set tcl_dir [file join $origin_dir src tcl common]
    set gbus_tcl_dir [file join $origin_dir uvhs ip gbus]
    set exports [list \
        [list xci blk_mem_gen_0 [file join $tcl_dir blk_mem_gen_0.tcl] [file join $out_dir rtl soc blk_mem_gen_0.dcp]] \
        [list bd  AXI_bridge    [file join $tcl_dir AXI_bridge.tcl]    [file join $out_dir rtl soc AXI_bridge.dcp]] \
    ]
    if {$no_diff} {
        puts "INFO: NO_DIFF=1; skipping XDMA and GBus DiffTest host IP export"
    } elseif {$hostif eq "XDMA"} {
        lappend exports [list bd xdma_ep [file join $tcl_dir xdma_ep.tcl] \
            [file join $out_dir rtl device pcie xdma_ep.dcp]]
    } else {
        lappend exports [list xci gbus_clk_wiz \
            [file join $gbus_tcl_dir gbus_clk_wiz.tcl] \
            [file join $out_dir rtl soc gbus_clk_wiz.dcp]]
        lappend exports [list xci gbus_axilite_cdc \
            [file join $gbus_tcl_dir gbus_axilite_cdc.tcl] \
            [file join $out_dir rtl soc gbus_axilite_cdc.dcp]]
        puts "INFO: skip xdma_ep export for DiffTest host interface $hostif"
    }
    return $exports
}

proc uvhs::board::frontend_setup {} {
    create_system_design -name VU19P_X4 -platform U2.2
    uvhs::source_platform assemble.tcl
    uvhs::source_platform assign_pin.tcl
}

proc uvhs::board::backend_setup {} {
    create_system_design -name VU19P_X4 -platform U2.2
    uvhs::source_platform assemble.tcl

    set ::env(UVHS_ASSIGN_PIN_TOP) none
    set rc [catch {uvhs::source_platform assign_pin.tcl} err opts]
    unset -nocomplain ::env(UVHS_ASSIGN_PIN_TOP)
    if {$rc != 0} {
        return -options $opts $err
    }
}

proc uvhs::board::ddr_import_args {} {
    return {-script_file {prePlace ./script/uvw_axi4_to_ddr4_pblock.tcl}}
}

proc uvhs::board::keep_fpgas {} {
    return [uvhs::parse_keep_fpgas b0.f2 b0.f2]
}

proc uvhs::board::light_pnr_strategy {} {
    return Performance_WLBlockPlacementFanoutOpt
}
