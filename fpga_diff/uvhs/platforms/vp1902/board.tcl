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

proc uvhs::board::ddr_import_args {} {
    return {}
}
