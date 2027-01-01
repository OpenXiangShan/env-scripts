namespace eval uvhs::board {}

proc uvhs_vp1902_parse_targets {runtime_to} {
    set targets {}
    set seen {}
    foreach tok [split $runtime_to ", \t\r\n"] {
        set tok [string toupper [string trim $tok]]
        if {$tok eq ""} {
            continue
        }
        if {![regexp {^B[0-9]+\.F[0-9]+$} $tok]} {
            error "Invalid VP1902 runtime target FPGA '$tok' (expected B<board>.F<fpga>)"
        }
        if {[dict exists $seen $tok]} {
            error "Duplicate VP1902 runtime target FPGA '$tok' in '$runtime_to'"
        }
        dict set seen $tok 1
        lappend targets $tok
    }
    if {![llength $targets]} {
        error "UVHS_RUNTIME_TO must list at least one target FPGA for VP1902"
    }
    return $targets
}

proc uvhs_vp1902_check_targets_free {targets} {
    if {![llength $targets]} {
        error "UVHS_RUNTIME_TO target list is empty"
    }
    set fpgas_output [query -fpgas -all -tclobj]
    foreach target $targets {
        set matched 0
        foreach line [split $fpgas_output "\n"] {
            set fields [regexp -all -inline {\S+} $line]
            if {[llength $fields] >= 7 && [string toupper [lindex $fields 2]] eq $target} {
                set matched 1
                if {![regexp -nocase {\slink\s+down\s+false(?:\s|$)} $line]} {
                    error "Refusing to load_db: target FPGA $target appears occupied: $line"
                }
                break
            }
        }
        if {!$matched} {
            error "Target FPGA $target not found in query -fpgas -all"
        }
    }
    puts "INFO: verified VP1902 target FPGA(s) are free: $targets"
}

proc uvhs::board::initialize_board {db_path runtime_to} {
    set targets [uvhs_vp1902_parse_targets $runtime_to]
    uvhs_vp1902_check_targets_free $targets

    set resolved_flash_fpga ""
    set env_flash [expr {[info exists ::env(UVHS_FLASH_FPGA)] ? [string tolower [string trim $::env(UVHS_FLASH_FPGA)]] : ""}]
    if {$env_flash eq ""} {
        if {[llength $targets] == 1} {
            if {[regexp -nocase {\.(f[0-9]+)$} [lindex $targets 0] -> mapped_fpga]} {
                set resolved_flash_fpga [string tolower $mapped_fpga]
            }
        } else {
            set recorded ""
            set flash_file [file join $db_path fpga_diff_flash_fpga]
            if {[file isfile $flash_file]} {
                set fh [open $flash_file r]
                set recorded [string tolower [string trim [read $fh]]]
                close $fh
            }
            if {$recorded ne "f3" || $targets ne {B0.F2 B0.F3}} {
                error "Ambiguous multi-FPGA VP1902 flash mapping for targets '$targets' (compiled flash='$recorded'); set UVHS_FLASH_FPGA explicitly"
            }
            set resolved_flash_fpga $recorded
        }
    } else {
        if {![regexp {^f[0-9]+$} $env_flash]} {
            error "UVHS_FLASH_FPGA must be of the form f<N>, got '$env_flash'"
        }
        if {[lsearch -regexp $targets [format {\.%s$} [string toupper $env_flash]]] < 0} {
            error "UVHS_FLASH_FPGA '$env_flash' is not in VP1902 runtime targets '$targets'"
        }
        set resolved_flash_fpga $env_flash
    }

    set_option runtime.database.remapping_enable true
    load_db -db $db_path -to [join $targets ,]
    if {$resolved_flash_fpga ne ""} {
        set ::uvhs_runtime_flash_fpga $resolved_flash_fpga
    }

    query -connector
    config -connector

    # On a shared VP1902 box, only program global clocks bound to this design
    # (via binding.global.clock.list) and never call config -clock -default.
    if {[uvhs_clock_exists clk6_p]} {
        config -clock -name clk6_p -frequency 50000000
    }
    if {[uvhs_clock_exists clk7_p]} {
        set gbus_hz [uvhs_fixed_gbus_host_clk_hz $db_path]
        if {$gbus_hz <= 0} { set gbus_hz 100000000 }
        config -clock -name clk7_p -frequency $gbus_hz
    }

    if {[info exists ::env(UVHS_CPU_FREQ_HZ)] && [string trim $::env(UVHS_CPU_FREQ_HZ)] ne ""} {
        set signoff_cpu_frequency [uvhs_parse_integer "UVHS_CPU_FREQ_HZ" [string trim $::env(UVHS_CPU_FREQ_HZ)]]
        if {$signoff_cpu_frequency <= 0} {
            error "UVHS_CPU_FREQ_HZ must be positive, got '$signoff_cpu_frequency'"
        }
    } else {
        set signoff_cpu_frequency [uvhs_query_default_clock_frequency clk5_p]
    }
    return $signoff_cpu_frequency
}
