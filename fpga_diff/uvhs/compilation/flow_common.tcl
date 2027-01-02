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

    proc env_int {name default min max} {
        set value [env_or_default $name $default]
        if {![string is integer -strict $value] || $value < $min || $value > $max} {
            error "$name must be an integer in $min..$max, got '$value'"
        }
        return $value
    }

    proc env_bool {name default} {
        set value [env_or_default $name $default]
        if {$value ni {0 1}} { error "$name must be 0 or 1, got '$value'" }
        return $value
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
        set no_diff [env_bool NO_DIFF 0]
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

    proc resolve_pnr_strategy {name} {
        switch -- $name {
            "" - balanced { return uv_placer_balance_slrs }
            light { return [board::light_pnr_strategy] }
            default { return $name }
        }
    }

    proc parse_phys_resource_usage {rpt_path} {
        set usage {}
        if {![file isfile $rpt_path]} { return $usage }
        set fp [open $rpt_path r]
        set slot ""
        while {[gets $fp line] >= 0} {
            if {[regexp -nocase {^#\s*Partition:.*Fpga:\s*(b\d+)[/.]?(f\d+)} $line -> b f]} {
                set slot [string tolower "$b.$f"]
                set headers {}
            } elseif {$slot ne "" && [regexp {^\s*REG\s+LUT\s+} $line]} {
                set headers [regexp -all -inline {\S+} $line]
            } elseif {$slot ne "" && [llength $headers] && [regexp {^\s*Used\s+} $line]} {
                # Each match includes the whole token and its numeric capture.
                set pcts [regexp -all -inline {\(([0-9]+(?:\.[0-9]+)?)%\)} $line]
                if {[llength $pcts] == 2 * [llength $headers]} {
                    foreach key $headers {_ pct} $pcts {
                        scan $pct %f value
                        dict set usage $slot $key $value
                    }
                }
                set slot ""
            }
        }
        close $fp
        return $usage
    }

    proc apply_pnr_strategy {req} {
        if {$req eq "auto"} {
            set limits {LUT 25.0 REG 25.0 BRAM 35.0 URAM 35.0 LUT6 15.0}
            set usage [parse_phys_resource_usage hw.dat/Compile/Partition/phys_resource.rpt]
            set targets [board::keep_fpgas]
            set light {}
            foreach slot $targets {
                set eligible 1
                dict for {key limit} $limits {
                    if {![dict exists $usage $slot $key] || [dict get $usage $slot $key] >= $limit} {
                        set eligible 0
                        break
                    }
                }
                if {$eligible} { lappend light $slot }
            }
            puts "INFO: UVHS auto strategy: light slots={$light}, targets={$targets}"
            # Missing or incomplete slots inherit balanced. Only use a global
            # light strategy when every target has a complete, low-usage row.
            if {[llength $light] && [llength $light] < [llength $targets]} {
                set_strategy -strategy [list [resolve_pnr_strategy balanced]]
                foreach slot $light {
                    set_strategy -strategy [list [resolve_pnr_strategy light]] -fpga [list $slot]
                }
                return
            }
            set req [expr {[llength $light] ? "light" : "balanced"}]
        }
        set_option compile.strategyNum 1
        set_option compile.strategy0 [resolve_pnr_strategy $req]
    }

    proc single_fpga {} {
        set fpga [string tolower [string trim [env_or_default UVHS_SINGLE_FPGA ""]]]
        if {$fpga ne "" && [platform_slug] ne "vu19p"} {
            error "UVHS_SINGLE_FPGA is supported only on VU19P"
        }
        if {$fpga ne "" && $fpga ni {b0.f0 b0.f1 b0.f2 b0.f3}} {
            error "UVHS_SINGLE_FPGA must be one of {b0.f0 b0.f1 b0.f2 b0.f3}, got '$fpga'"
        }
        return $fpga
    }

    proc apply_gclk_list {} {
        set gclk_list [string trim [env_or_default UVHS_GCLK_LIST ""]]
        if {$gclk_list ne "" && [platform_slug] eq "vu19p"} {
            uplevel #0 [list set_option binding.global.clock.list $gclk_list]
            puts "INFO: set UVHS multi-user global clock indexes: {$gclk_list}"
        }
    }
}
