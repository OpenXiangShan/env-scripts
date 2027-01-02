namespace eval uvhs::board {}

proc uvhs::board::part {} {
    return "xcvp1902-vsva6865-2MP-e-S"
}

proc uvhs::board::export_list {origin_dir out_dir no_diff hostif} {
    set ip_dir [file join $origin_dir uvhs platforms vp1902 ip]
    set exports [list \
        [list rtl blk_mem_gen_0 [file join $ip_dir blk_mem_gen_0.sv] [file join $out_dir rtl soc blk_mem_gen_0.dcp]] \
        [list bd  AXI_bridge    [file join $ip_dir AXI_bridge.tcl]   [file join $out_dir rtl soc AXI_bridge.dcp]] \
    ]
    if {$no_diff} {
        puts "INFO: NO_DIFF=1: skip gbus_axilite_cdc export"
    } elseif {$hostif eq "GBUS"} {
        lappend exports [list bd gbus_axilite_cdc \
            [file join $ip_dir gbus_axilite_cdc.tcl] \
            [file join $out_dir rtl soc gbus_axilite_cdc.dcp]]
        puts "INFO: VP1902 GBUS drives gbus_host_clk from dedicated global clock clk7_p; skip gbus_clk_wiz export"
    } else {
        error "UVHS_PLATFORM=VP1902 does not support DIFFTEST_HOSTIF=$hostif; use DIFFTEST_HOSTIF=GBUS or NO_DIFF=1"
    }
    return $exports
}

proc uvhs::board::keep_fpgas {} {
    set keep [uvhs::parse_keep_fpgas b0.f3]
    if {[llength $keep] != 1 && [lsort $keep] ne {b0.f2 b0.f3}} {
        error "VP1902 supports a single FPGA or dual-FPGA b0.f2+b0.f3 with APCP cables; got: $keep"
    }
    return $keep
}

proc uvhs::board::apply_global_clocks {} {
    set vp1902_global_clocks [string trim [uvhs::env_or_default UVHS_VP1902_GLOBAL_CLOCKS "14 15 16 17"]]
    if {$vp1902_global_clocks ne ""} {
        set_option binding.global.clock.list $vp1902_global_clocks
        puts "INFO: UVHS VP1902 binding.global.clock.list = {$vp1902_global_clocks}"
    }
}

proc uvhs::board::frontend_setup {} {
    create_system_design -name VP1902_X4 -platform V1
    uvhs::board::apply_global_clocks
    uvhs::source_platform assemble.tcl
    puts "INFO: UVHS VP1902 pin assignment uses global clock/reset bindings and on-board NoC DDR"
}

proc uvhs::board::backend_setup {} {
    uvhs::board::apply_global_clocks
    open_system_design
    puts "INFO: UVHS VP1902 pin assignment uses global clock/reset bindings and on-board NoC DDR"
}

proc uvhs::board::ddr_import_args {} {
    return {}
}

proc uvhs::board::light_pnr_strategy {} {
    return uv_high_fanout_explore
}
