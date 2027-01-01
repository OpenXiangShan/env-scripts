namespace eval uvhs {
    variable script_dir [file dirname [file normalize [info script]]]
    variable uvhs_dir [file dirname $script_dir]
    variable gbus_host_clk_hz 100000000
    variable gbus_host_clk_period_ns 10.0
    variable config_path_names {
        core_def/CFG_AXI_bridge_i
        core_def/U_UVHS_FLASH_GBUS
        core_def/U_SYS_CFG
        core_def/u_rom
    }

    proc path {name} {
        variable script_dir
        return [file join $script_dir $name]
    }

    proc env_or_default {name default} {
        if {[info exists ::env($name)] && $::env($name) ne ""} {
            return $::env($name)
        }
        return $default
    }

    proc platform_slug {{platform ""}} {
        if {$platform eq ""} {
            set platform [env_or_default UVHS_PLATFORM VU19P]
        }
        switch -- [string toupper $platform] {
            VU19P { return vu19p }
            VP1902 { return vp1902 }
            default { error "unsupported UVHS platform: $platform" }
        }
    }

    proc source_platform {name {platform ""}} {
        variable uvhs_dir
        set file [file join $uvhs_dir platforms [platform_slug $platform] $name]
        if {![file exists $file]} {
            error "required UVHS platform file not found: $file"
        }
        puts "INFO: source $file"
        uplevel #0 [list source $file]
    }

    proc effective_config {} {
        set platform [string toupper [env_or_default UVHS_PLATFORM VU19P]]
        platform_slug $platform
        set raw_no_diff [env_or_default NO_DIFF 0]
        if {$raw_no_diff ni {0 1}} {
            error "NO_DIFF must be 0 or 1, got '$raw_no_diff'"
        }
        set no_diff [expr {$raw_no_diff == 1}]
        set hostif [string toupper [env_or_default DIFFTEST_HOSTIF XDMA]]
        if {$hostif ni {XDMA GBUS}} {
            error "unsupported DIFFTEST_HOSTIF: $hostif"
        }
        if {$platform eq "VP1902" && !$no_diff && $hostif eq "XDMA"} {
            error "UVHS_PLATFORM=VP1902 does not support DIFFTEST_HOSTIF=XDMA; use DIFFTEST_HOSTIF=GBUS or NO_DIFF=1"
        }
        set use_gbus_host [expr {!$no_diff && $hostif eq "GBUS"}]
        return [dict create \
            platform $platform \
            no_diff $no_diff \
            hostif $hostif \
            use_gbus_host $use_gbus_host]
    }

    proc parse_keep_fpgas {default {required_fpga ""}} {
        set known {b0.f0 b0.f1 b0.f2 b0.f3}
        set keep {}
        foreach fpga [split [env_or_default UVHS_KEEP_FPGAS $default]] {
            set fpga [string tolower [string trim $fpga]]
            if {$fpga eq ""} {
                continue
            }
            if {[lsearch -exact $known $fpga] < 0} {
                error "UVHS_KEEP_FPGAS contains unknown FPGA '$fpga'"
            }
            if {[lsearch -exact $keep $fpga] < 0} {
                lappend keep $fpga
            }
        }
        if {![llength $keep]} {
            error "UVHS_KEEP_FPGAS must list at least one FPGA"
        }
        if {$required_fpga ne ""} {
            set req [string tolower [string trim $required_fpga]]
            if {[lsearch -exact $known $req] < 0} {
                error "required FPGA '$required_fpga' is unknown"
            }
            if {[lsearch -exact $keep $req] < 0} {
                lappend keep $req
            }
        }
        return $keep
    }

    proc existing_cells {names} {
        set cells {}
        foreach name $names {
            set matches [get_cells -quiet $name]
            if {[llength $matches] == 1} {
                lappend cells [lindex $matches 0]
            } elseif {[llength $matches] > 1} {
                puts "WARNING: candidate cell $name matched multiple cells; skip ambiguous match"
            } else {
                puts "WARNING: candidate cell not present after optimization: $name"
            }
        }
        return $cells
    }
}
