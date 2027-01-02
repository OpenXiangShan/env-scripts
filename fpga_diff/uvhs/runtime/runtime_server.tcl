# Download a completed UVHS database and retain its owning runtime session.

set ::uvhs_runtime_script_dir [file dirname [file normalize [info script]]]
set ::uvhs_runtime_flash_fpga ""

proc uvhs_temp_dir {} {
    set path [file join $::uvhs_runtime_work_dir tmp]
    file mkdir $path
    return $path
}

proc uvhs_prepare_uhd_root {} {
    set path [file join $::uvhs_runtime_work_dir UHD]
    set writable_path $path
    if {![catch {file lstat $path attributes}] &&
        $attributes(type) eq "link"} {
        set writable_path [file readlink $path]
        if {[file pathtype $writable_path] ne "absolute"} {
            set writable_path [file join [file dirname $path] $writable_path]
        }
    }
    file mkdir $writable_path
    file attributes $writable_path -permissions 00777
    return $path
}

proc uvhs_parse_integer {name value} {
    if {![string is wideinteger -strict $value]} {
        error "$name is not an integer: $value"
    }
    return [expr {$value + 0}]
}

proc uvhs_read_binary {path} {
    set input [open $path rb]
    fconfigure $input -translation binary -encoding binary
    set data [read $input]
    close $input
    return $data
}

proc uvhs_write_binary {path data} {
    set output [open $path wb]
    fconfigure $output -translation binary -encoding binary
    puts -nonewline $output $data
    close $output
}

proc uvhs_write_atomic {path data} {
    file mkdir [file dirname $path]
    set temp_file "${path}.tmp.[pid]"
    uvhs_write_binary $temp_file $data
    file rename -force $temp_file $path
}

proc uvhs_hold_soc_for_download {} {
    foreach reset_name {rstn_sw6 rstn_sw5 rstn_sw4} {
        reset -name $reset_name -value 0
    }
    query -reset
}

proc uvhs_release_soc_after_download {} {
    foreach reset_name {rstn_sw6 rstn_sw5 rstn_sw4} {
        reset -name $reset_name -value 0
    }
    after 1000
    foreach reset_name {rstn_sw6 rstn_sw4} {
        reset -name $reset_name -value 1
    }
    after 1000
    reset -name rstn_sw5 -value 1
    after 1000
    query -reset
}

proc uvhs_halt_soc {} {
    reset -name rstn_sw5 -value 0
    query -reset
}

proc uvhs_reset_cpu {} {
    reset -name rstn_sw5 -value 0
    after 500
    reset -name rstn_sw5 -value 1
    after 500
    query -reset
}

proc uvhs_hold_cpu_for_memory {} {
    reset -name rstn_sw5 -value 0
    after 100
}

proc uvhs_release_cpu_after_memory {} {
    reset -name rstn_sw5 -value 1
    after 500
    query -reset
}

proc uvhs_find_gbus_endpoint {{flash_instance_override ""}} {
    set ip_info [query -ipinfo -tclobj]
    set flash_fpga [expr {[info exists ::env(UVHS_FLASH_FPGA)] ? [string tolower [string trim $::env(UVHS_FLASH_FPGA)]] : ""}]
    if {$flash_fpga eq "" && [info exists ::uvhs_runtime_flash_fpga] && $::uvhs_runtime_flash_fpga ne ""} {
        set flash_fpga [string tolower [string trim $::uvhs_runtime_flash_fpga]]
    }
    if {$flash_fpga eq "" && [info exists ::uvhs_db_path] && $::uvhs_db_path ne ""} {
        set flash_fpga_file [file join $::uvhs_db_path fpga_diff_flash_fpga]
        if {[file isfile $flash_fpga_file]} {
            set fh [open $flash_fpga_file r]
            set flash_fpga [string tolower [string trim [read $fh]]]
            close $fh
        }
    }
    if {$flash_fpga ne "" && ![regexp {^f[0-9]+$} $flash_fpga]} {
        error "UVHS_FLASH_FPGA must be of the form f<N>, got '$flash_fpga'"
    }
    set flash_instance [string trim $flash_instance_override]
    if {$flash_instance eq "" && [info exists ::env(UVHS_FLASH_INSTANCE)]} {
        set flash_instance [string trim $::env(UVHS_FLASH_INSTANCE)]
    }
    if {$flash_instance ne "" && ![regexp {^[0-9]+$} $flash_instance]} {
        error "UVHS_FLASH_INSTANCE must be a non-negative integer, got '$flash_instance'"
    }
    set all_endpoints {}
    set endpoints {}
    foreach line [split $ip_info "\n"] {
        if {[regexp -nocase {^\s*\S+\s+\S+\s+B([0-9]+)\.F([0-9]+)\s+[0-9]+\s+\S+\s+gbus\s+([0-9]+)} \
            $line -> board_index fpga_index instance]} {
            set ep [list $board_index f$fpga_index $instance]
            lappend all_endpoints $ep
            if {($flash_fpga eq "" || $flash_fpga eq "f$fpga_index") &&
                ($flash_instance eq "" || $flash_instance eq $instance)} {
                lappend endpoints $ep
            }
        }
    }
    set all_endpoints [lsort -unique $all_endpoints]
    set endpoints [lsort -unique $endpoints]
    if {[llength $endpoints] != 1} {
        error [format \
            "expected one generalBus endpoint (fpga='%s', instance='%s'; set UVHS_FLASH_FPGA and/or UVHS_FLASH_INSTANCE to disambiguate), matched %d: %s (all: %s)" \
            $flash_fpga $flash_instance [llength $endpoints] $endpoints $all_endpoints]
    }
    return [lindex $endpoints 0]
}

proc uvhs_write_flash_gbus {input_file base capacity {flash_instance_override ""}} {
    if {![file isfile $input_file]} {
        error "flash image not found: $input_file"
    }

    lassign [uvhs_find_gbus_endpoint $flash_instance_override] board fpga instance
    # The generated generalBus DCP has one internal AXI port and one channel.
    # The port shown by query -ipinfo is its system-bus slot, not this port ID.
    set port 0
    set channel 0
    set base [uvhs_parse_integer "flash base" $base]
    set capacity [uvhs_parse_integer "flash capacity" $capacity]
    set payload [uvhs_read_binary $input_file]
    set payload_size [string length $payload]
    if {$payload_size == 0} {
        error "flash image is empty: $input_file"
    }
    if {$payload_size > $capacity} {
        error "flash image is $payload_size bytes, capacity is $capacity bytes"
    }

    # Pad to 32 bytes so 256-bit GBus (and 64-bit XDMA) GeneralBus DMA transfers full beats.
    set transfer_size [expr {($payload_size + 31) & ~31}]
    if {$transfer_size > $capacity} {
        error "32-byte-aligned flash transfer exceeds capacity: $transfer_size > $capacity"
    }
    append payload [string repeat "\x00" [expr {$transfer_size - $payload_size}]]

    set temp_dir [uvhs_temp_dir]
    set write_file [file join $temp_dir [format "flash-write-%d.bin" [pid]]]
    set read_file [file join $temp_dir [format "flash-read-%d.bin" [pid]]]
    uvhs_write_binary $write_file $payload
    file delete -force $read_file

    puts [format \
        "INFO: generalBus B%d.%s instance %d flash write 0x%llx, %d bytes" \
        $board $fpga $instance $base $transfer_size]
    set status [catch {
        gbus_dma_write -board $board -fpga $fpga -instance $instance -port $port \
            -addr $base -size $transfer_size -channel $channel -file $write_file
        gbus_dma_read -board $board -fpga $fpga -instance $instance -port $port \
            -addr $base -size $transfer_size -channel $channel -file $read_file
        set readback [uvhs_read_binary $read_file]
        if {![string equal $payload $readback]} {
            error "generalBus flash readback mismatch"
        }
    } message options]
    file delete -force $write_file $read_file
    if {$status != 0} {
        return -options $options $message
    }
    puts "INFO: generalBus flash full readback passed: $input_file"
}

proc uvhs_write_ddr_pairs {input_file rtl_path data_width} {
    if {![file isfile $input_file]} {
        error "DDR workload not found: $input_file"
    }
    if {![string is integer -strict $data_width] || $data_width ni {64 256}} {
        error "unsupported DDR AXI data width: $data_width"
    }

    set beat_bytes [expr {$data_width / 8}]
    set beat_chars [expr {$data_width / 4}]
    set input [open $input_file r]
    set segment 0
    set line_number 0

    while {[gets $input address_text] >= 0} {
        incr line_number
        if {[gets $input data_text] < 0} {
            close $input
            error "missing data line after line $line_number"
        }
        incr line_number
        set address_text [string trim $address_text]
        set data_text [string trim $data_text]
        if {![regexp {^[0-9a-fA-F]+$} $address_text]} {
            close $input
            error "invalid DDR address on line [expr {$line_number - 1}]: $address_text"
        }
        if {![regexp {^[0-9a-fA-F]+$} $data_text]} {
            close $input
            error "invalid DDR data on line $line_number"
        }
        if {[expr {[string length $data_text] % $beat_chars}] != 0} {
            close $input
            error "DDR data on line $line_number is not aligned to $data_width bits"
        }
        if {[scan $address_text %llx byte_address] != 1 ||
            [expr {$byte_address % $beat_bytes}] != 0} {
            close $input
            error "DDR address is not aligned to $beat_bytes bytes: $address_text"
        }

        set beat_count [expr {[string length $data_text] / $beat_chars}]
        set start_word [expr {$byte_address / $beat_bytes}]
        set end_word [expr {$start_word + $beat_count - 1}]
        set temp_file [file join [uvhs_temp_dir] \
            [format "ddr-%d-%d.hex" [pid] $segment]]
        incr segment

        set output [open $temp_file w]
        for {set beat 0} {$beat < $beat_count} {incr beat} {
            set first [expr {[string length $data_text] - ($beat + 1) * $beat_chars}]
            puts $output [string range $data_text $first \
                [expr {$first + $beat_chars - 1}]]
        }
        close $output

        puts [format "INFO: DDR backdoor write %s words 0x%llx..0x%llx" \
            $beat_count $start_word $end_word]
        set status [catch {
            writemem -rtl $rtl_path -start $start_word -end $end_word \
                -file $temp_file -hex
        } message options]
        file delete -force $temp_file
        if {$status != 0} {
            close $input
            return -options $options $message
        }
    }
    close $input
    puts "INFO: DDR backdoor write completed: $input_file"
}

proc uvhs_read_stamp {db_path name} {
    if {$db_path eq "" && [info exists ::uvhs_db_path]} { set db_path $::uvhs_db_path }
    set path [file join $db_path $name]
    if {$db_path eq "" || ![file isfile $path]} { return "" }
    set fh [open $path r]
    set value [string trim [read $fh]]
    close $fh
    if {$value eq ""} { error "empty clock metadata: $path" }
    return $value
}

proc uvhs_fixed_gbus_host_clk_hz {{db_path ""}} {
    set val [uvhs_read_stamp $db_path fpga_diff_gbus_host_clk_hz]
    if {$val eq ""} { return 0 }
    if {![regexp {^[1-9][0-9]*$} $val]} {
        error "invalid GBUS host clock metadata in fpga_diff_gbus_host_clk_hz: '$val'"
    }
    return $val
}

proc uvhs_query_clock_frequency {clock} {
    set frequencies {}
    foreach line [split [query -clock -tclobj] "\n"] {
        set fields [regexp -all -inline {\S+} $line]
        if {[llength $fields] >= 6 && [lindex $fields 4] eq $clock &&
            [string is double -strict [lindex $fields 3]]} {
            lappend frequencies [expr {
                round(double([lindex $fields 3]) * 1000000.0)
            }]
        }
    }
    set frequencies [lsort -integer -unique $frequencies]
    if {[llength $frequencies] != 1} {
        error "expected one frequency for capture clock $clock, got $frequencies"
    }
    return [lindex $frequencies 0]
}

proc uvhs_query_default_clock_frequency {clock} {
    set frequencies {}
    foreach line [split [query -clock -default -tclobj] "\n"] {
        set fields [regexp -all -inline {\S+} $line]
        if {[llength $fields] >= 6 && [lindex $fields 4] eq $clock &&
            [string is double -strict [lindex $fields 3]]} {
            lappend frequencies [expr {
                round(double([lindex $fields 3]) * 1000000.0)
            }]
        }
    }
    set frequencies [lsort -integer -unique $frequencies]
    if {[llength $frequencies] != 1} {
        error "expected one default frequency for clock $clock, got $frequencies"
    }
    return [lindex $frequencies 0]
}

proc uvhs_resolve_clock_frequency {clock use_defaults} {
    if {$use_defaults && ![catch {uvhs_query_default_clock_frequency $clock} frequency]} {
        return $frequency
    }
    return [uvhs_query_clock_frequency $clock]
}

set ::uvhs_min_clock_frequency 100000
set ::uvhs_max_tmclk_ratio 2147483647

proc uvhs_query_clock_frequencies {} {
    set freqs {}
    foreach line [split [query -clock -tclobj] "\n"] {
        set fields [regexp -all -inline {\S+} $line]
        if {[llength $fields] >= 6 &&
            [string is double -strict [lindex $fields 3]]} {
            set clock [lindex $fields 4]
            set hz [expr {round(double([lindex $fields 3]) * 1000000.0)}]
            if {[dict exists $freqs $clock] && [dict get $freqs $clock] != $hz} {
                error "expected one frequency for clock $clock, got [dict get $freqs $clock] and $hz"
            }
            dict set freqs $clock $hz
        }
    }
    return $freqs
}

proc uvhs_parent_clock_frequency {parent_clock {clock_freqs ""} {db_path ""}} {
    if {$parent_clock eq "gbus_host_clk"} {
        set fixed_hz [uvhs_fixed_gbus_host_clk_hz $db_path]
        if {$fixed_hz <= 0} {
            error "missing GBUS host clock metadata (fpga_diff_gbus_host_clk_hz) for parent clock '$parent_clock'"
        }
        return $fixed_hz
    }
    if {$clock_freqs ne "" && [dict exists $clock_freqs $parent_clock]} {
        return [dict get $clock_freqs $parent_clock]
    }
    return [uvhs_query_clock_frequency $parent_clock]
}

proc uvhs_capture_parent_clock {capture_clock global_clocks {db_path ""}} {
    set capture_clock [string trim $capture_clock]
    if {$capture_clock eq ""} {
        return ""
    }
    set fixed_gbus_hz [uvhs_fixed_gbus_host_clk_hz $db_path]
    set is_vp1902 [expr {[info exists ::env(UVHS_PLATFORM)] &&
        [string toupper [string trim $::env(UVHS_PLATFORM)]] eq "VP1902"}]
    if {$is_vp1902 && $capture_clock eq "clk7_p" && $fixed_gbus_hz > 0} {
        return "gbus_host_clk"
    }
    if {$capture_clock in $global_clocks} {
        return $capture_clock
    }
    set is_async_soc [uvhs_is_async_soc_db $db_path $global_clocks]
    # Split hierarchical paths (including UVHS _UVin_ flattened segments) into
    # complete identifiers so substrings like cqetmclk never alias tmclk.
    set normalized [string map {"_UVin_" "/"} $capture_clock]
    set raw_tokens [regexp -all -inline {[^./]+} $normalized]
    foreach token [lreverse $raw_tokens] {
        regsub {\[[0-9]+\]$} $token "" token
        regsub {^(SOC|LLC|RTC)_CLK_CTRL_rep[0-9]+$} $token {\1_CLK_CTRL} token
        set parent ""
        switch -exact -- $token {
            clk5_p - SOC_CLK_CTRL - inter_soc_clk - difftest_ref_clk -
            difftest_ref_clk_i - cpu_clk_src_i - dbg_clk_buf - bufg_ref_clk {
                set parent clk5_p
            }
            llc_clk_p - LLC_CLK_CTRL - inter_llc_clk - llc_clk_buf {
                set parent llc_clk_p
            }
            clk8_p - RTC_CLK_CTRL - inter_rtc_clk - tmclk - tmclk_buf {
                set parent clk8_p
            }
            clk6_p - cqetmclk - cqetmclk_buf - dev_clk_i - uart_sclk {
                set parent clk6_p
            }
            clk7_p {
                if {$is_vp1902 && $fixed_gbus_hz > 0} {
                    return "gbus_host_clk"
                }
                set parent clk7_p
            }
            GBUS_HOST_CLK - u_gbus_clk_wiz - clk_out1_gbus_clk_wiz {
                return "gbus_host_clk"
            }
            gbus_host_clk {
                if {$fixed_gbus_hz > 0} {
                    return "gbus_host_clk"
                }
                set parent clk6_p
            }
            difftest_pcie_clock {
                if {$fixed_gbus_hz > 0} {
                    return "gbus_host_clk"
                }
            }
            ref_clk_i - axi_bus_clk - sys_clk_i {
                set parent [expr {$is_async_soc ? "llc_clk_p" : "clk5_p"}]
            }
        }
        if {$parent ne ""} {
            return [expr {$parent in $global_clocks ? $parent : ""}]
        }
    }
    return ""
}

proc uvhs_gated_clock_frequency {gated_clock {clock_freqs ""} {db_path ""}} {
    if {$clock_freqs eq ""} { set clock_freqs [uvhs_query_clock_frequencies] }
    set parent_clock [uvhs_capture_parent_clock $gated_clock [dict keys $clock_freqs] $db_path]
    if {$parent_clock eq ""} {
        error "unresolved parent clock for gated capture clock '$gated_clock'"
    }
    return [uvhs_parent_clock_frequency $parent_clock $clock_freqs $db_path]
}

proc uvhs_query_clock_names {{default_only 0}} {
    set names {}
    if {$default_only} {
        set output [query -clock -default -tclobj]
    } else {
        set output [query -clock -tclobj]
    }
    foreach line [split $output "\n"] {
        set fields [regexp -all -inline {\S+} $line]
        if {[llength $fields] >= 6 &&
            [string is double -strict [lindex $fields 3]]} {
            lappend names [lindex $fields 4]
        }
    }
    return [lsort -unique $names]
}

proc uvhs_clock_exists {clock} {
    set parsed_any 0
    set last_error ""
    foreach default_only {1 0} {
        if {[catch {uvhs_query_clock_names $default_only} names]} {
            set last_error $names
            continue
        }
        if {[llength $names] > 0} {
            set parsed_any 1
            if {[lsearch -exact $names $clock] >= 0} {
                return 1
            }
        }
    }
    if {!$parsed_any} {
        if {$last_error ne ""} {
            error "failed to query UVHS clock table while checking $clock: $last_error"
        }
        error "UVHS clock table query returned no parseable clocks while checking $clock"
    }
    return 0
}

proc uvhs_query_enabled_capture_stations {} {
    set stations {}
    set cur {}
    foreach line [split [query -capture -tclobj] "\n"] {
        set trimmed [string trim $line]
        if {$trimmed eq "" || [regexp {^-+$} $trimmed] ||
            [regexp {^(?:\[[0-9]{2}:[0-9]{2}:[0-9]{2}\]|INFO:|WARN:|WARNING:|ERROR:|Command:|Table\s+)} $trimmed]} {
            if {[llength $cur]} { lappend stations $cur; set cur {} }
            continue
        }
        if {[regexp -nocase {^B[0-9]+\.F[0-9]+(?:[[:space:]]|$)} $trimmed]} {
            if {[llength $cur]} { lappend stations $cur; set cur {} }
            set fields [regexp -all -inline {\S+} $trimmed]
            if {[llength $fields] < 6 ||
                ![regexp -nocase {^B[0-9]+\.F[0-9]+$} [lindex $fields 0]] ||
                ![regexp -nocase {^(B[0-9]+)\.(F[0-9]+)$} [lindex $fields 1] -> board fpga_id] ||
                ![string is integer -strict [lindex $fields 2]] ||
                ![string is integer -strict [lindex $fields end]]} {
                error "unsupported UVHS capture table row: $trimmed"
            }
            set en [string tolower [lindex $fields 3]]
            if {$en in {no false 0 disable disabled} && [llength $fields] in {6 7}} {
                continue
            }
            if {$en ni {yes true 1 enable enabled} || [llength $fields] != 7} {
                error "unsupported UVHS capture table row: $trimmed"
            }
            set cur [list [string toupper "$board.$fpga_id"] [lindex $fields 5] [lindex $fields 6]]
        } elseif {[llength $cur]} {
            # UVHS wraps long Clock column values onto continuation lines while
            # keeping the Signals count on the first line.
            set cont [regexp -all -inline {\S+} $trimmed]
            if {[llength $cont] == 1} {
                lset cur 1 "[lindex $cur 1][lindex $cont 0]"
            } else {
                lappend stations $cur
                set cur {}
            }
        }
    }
    if {[llength $cur]} { lappend stations $cur }
    return $stations
}

proc uvhs_query_gated_clocks {{global_clocks ""}} {
    if {$global_clocks eq ""} { set global_clocks [uvhs_query_clock_names] }
    set gated_clocks {}
    foreach station [uvhs_query_enabled_capture_stations] {
        lassign $station _ clock _
        if {$clock ne "" && $clock ni $global_clocks} {
            lappend gated_clocks $clock
        }
    }
    return [lsort -unique $gated_clocks]
}

proc uvhs_parse_tmclk_ratio {name raw} {
    if {![regexp {^[1-9][0-9]*$} $raw] || $raw > $::uvhs_max_tmclk_ratio} {
        error [format {%s must be an integer in [1, %d]: %s} \
            $name $::uvhs_max_tmclk_ratio $raw]
    }
    return [expr {$raw + 0}]
}

proc uvhs_is_async_soc_db {db_path clock_names} {
    if {$db_path eq "" && [info exists ::uvhs_is_async_soc]} { return $::uvhs_is_async_soc }
    set has_llc [expr {"llc_clk_p" in $clock_names}]
    set raw [uvhs_read_stamp $db_path fpga_diff_async_soc]
    if {$raw eq ""} {
        if {!$has_llc && ([uvhs_read_stamp $db_path fpga_diff_cpu_clk_period] ne "" ||
                          [uvhs_read_stamp $db_path fpga_diff_tmclk_ratio] ne "")} {
            error "inconsistent metadata in $db_path: fpga_diff_async_soc missing alongside clock stamps"
        }
        return $has_llc
    }
    if {$raw ni {0 1}} { error "recorded build UVHS_ASYNC_SOC must be 0 or 1: '$raw'" }
    if {[llength $clock_names] && $raw != $has_llc} {
        error "inconsistent async-SoC metadata in $db_path: fpga_diff_async_soc=$raw, llc_clk_p=$has_llc"
    }
    return $raw
}

proc uvhs_resolve_tmclk_ratio {db_path is_async_soc} {
    set ratio [uvhs_read_stamp $db_path fpga_diff_tmclk_ratio]
    if {$ratio ne ""} {
        set ratio [uvhs_parse_tmclk_ratio "recorded build TMCLK-to-CPU clock ratio" $ratio]
    } elseif {$is_async_soc} {
        error "async-SoC database $db_path is missing fpga_diff_tmclk_ratio; rerun uvhs_backend"
    } else {
        set ratio 50
    }
    if {[info exists ::env(UVHS_TMCLK_CPU_RATIO)] && [string trim $::env(UVHS_TMCLK_CPU_RATIO)] ne ""} {
        set override [uvhs_parse_tmclk_ratio UVHS_TMCLK_CPU_RATIO [string trim $::env(UVHS_TMCLK_CPU_RATIO)]]
        if {$is_async_soc && $override != $ratio} {
            error "runtime UVHS_TMCLK_CPU_RATIO=$override does not match async-SoC build ratio $ratio in $db_path"
        }
        return $override
    }
    return $ratio
}

proc uvhs_plan_async_cpu_tmclk_pair {cpu ratio {tmclk_cap ""}} {
    # Round the credit clock up to 1 kHz, the effective ceiling down. Only
    # throttle the CPU if that ceiling prevents a safe TMCLK setting.
    set floor $::uvhs_min_clock_frequency
    set limit $::uvhs_signoff_tmclk_frequency
    set ceiling [expr {$tmclk_cap eq "" ? $limit : min($limit, $tmclk_cap)}]
    if {$cpu < $floor || $ceiling < $floor} {
        error "clk5_p=$cpu Hz or clk8_p ceiling=$ceiling Hz below UVHS minimum $floor Hz"
    }
    set needed [expr {($cpu + $ratio - 1) / $ratio}]
    if {$tmclk_cap eq "" && $needed > $limit + 1000} {
        error "derived clk8_p $needed Hz (clk5_p=$cpu Hz, ratio=$ratio) exceeds sign-off limit $limit Hz"
    }
    set rounded [expr {(($needed + 999) / 1000) * 1000}]
    set tmclk [expr {min(($ceiling / 1000) * 1000, max($floor, $rounded))}]
    return [list [expr {min($cpu, $tmclk * $ratio)}] $tmclk]
}

proc uvhs_assert_async_cpu_tmclk_pair {freqs ratio {tmclk_cap ""}} {
    set cpu [dict get $freqs clk5_p]
    set tmclk [dict get $freqs clk8_p]
    if {$tmclk > $::uvhs_signoff_tmclk_frequency} {
        error "committed clk8_p=$tmclk Hz exceeds sign-off limit $::uvhs_signoff_tmclk_frequency Hz"
    }
    if {$tmclk_cap ne "" && $tmclk > $tmclk_cap + 1000} {
        error "committed clk8_p=$tmclk Hz exceeds capture cap $tmclk_cap Hz"
    }
    if {$tmclk * $ratio < $cpu} {
        error "committed clk5_p=$cpu Hz exceeds clk8_p=$tmclk Hz times ratio=$ratio"
    }
    puts "INFO: verified committed async-SoC clock pair clk5_p=$cpu Hz, clk8_p=$tmclk Hz (ratio=$ratio)"
}

proc uvhs_verify_async_cpu_tmclk_pair {ratio requested_tmclk} {
    set freqs [uvhs_query_clock_frequencies]
    set cpu [dict get $freqs clk5_p]
    set tmclk [dict get $freqs clk8_p]
    if {$tmclk * $ratio < $cpu} {
        # Cold init only: repair coarse PLL quantization once, then read back.
        set needed [expr {($cpu + $ratio - 1) / $ratio}]
        set bumped_tmclk [expr {(($needed + 999) / 1000) * 1000}]
        if {$bumped_tmclk <= $::uvhs_signoff_tmclk_frequency && $bumped_tmclk > $requested_tmclk} {
            puts "INFO: retrying clk8_p at $bumped_tmclk Hz"
            config -clock -name clk8_p -frequency $bumped_tmclk
        } else {
            set lowered_cpu [expr {$tmclk * $ratio}]
            if {$lowered_cpu < $::uvhs_min_clock_frequency} {
                error "cannot lower clk5_p to $lowered_cpu Hz below UVHS minimum"
            }
            puts "INFO: lowering clk5_p to $lowered_cpu Hz"
            config -clock -name clk5_p -frequency $lowered_cpu
        }
        config -clock -commit
        set freqs [uvhs_query_clock_frequencies]
    }
    uvhs_assert_async_cpu_tmclk_pair $freqs $ratio
}

proc uvhs_commit_ila_clocks {targets {stage ""}} {
    dict for {clock target} $targets {
        if {$stage ne ""} { puts "INFO: setting $clock to $target Hz (stage $stage)" }
        config -clock -name $clock -frequency $target
    }
    config -clock -commit
    return [uvhs_query_clock_frequencies]
}

proc uvhs_apply_live_async_clocks {target_clocks freqs ratio {tmclk_cap ""} {force_reapply 0}} {
    foreach clock {clk5_p llc_clk_p clk8_p} {
        if {![dict exists $freqs $clock]} { error "$clock missing from query -clock in async-SoC mode" }
    }
    # First lower CPU or raise TMCLK. Defer changes that consume the resulting
    # headroom until the hardware has confirmed the first commit.
    set stage(1) {}
    set stage(2) {}
    dict for {clock target} $target_clocks {
        set current [dict get $freqs $clock]
        if {!$force_reapply && $target == $current} { continue }
        set i [expr {($clock eq "clk5_p" && $target > $current) ||
                     ($clock eq "clk8_p" && $target < $current) ? 2 : 1}]
        dict set stage($i) $clock $target
    }
    if {![dict size $stage(1)] && ![dict size $stage(2)]} {
        uvhs_assert_async_cpu_tmclk_pair $freqs $ratio $tmclk_cap
    }
    foreach i {1 2} {
        if {![dict size $stage($i)]} { continue }
        if {$i == 2} {
            set next [dict merge $freqs $stage(2)]
            set max_cpu [expr {max([dict get $freqs clk5_p], [dict get $next clk5_p])}]
            if {[dict get $next clk8_p] * $ratio < $max_cpu} {
                error "refusing stage 2: clk8_p=[dict get $next clk8_p] Hz cannot support clk5_p=$max_cpu Hz at $ratio:1"
            }
        }
        set freqs [uvhs_commit_ila_clocks $stage($i) $i]
        set cap [expr {$i == 2 || [dict exists $stage(1) clk8_p] ? $tmclk_cap : ""}]
        uvhs_assert_async_cpu_tmclk_pair $freqs $ratio $cap
    }
    return $freqs
}

proc uvhs_configure_tmclk_from_cpu {cpu_frequency ratio} {
    set tmclk_frequency [expr {round(double($cpu_frequency) / $ratio)}]
    if {$tmclk_frequency <= 0} {
        error "derived TMCLK frequency is invalid: $tmclk_frequency"
    }

    puts [format \
        "INFO: setting clk8_p to %d Hz from clk5_p %d Hz at %d:1" \
        $tmclk_frequency $cpu_frequency $ratio]
    config -clock -name clk8_p -frequency $tmclk_frequency
}

proc uvhs_capture_station_parent_counts {global_clocks} {
    set fpga_parent_counts {}
    foreach station [uvhs_query_enabled_capture_stations] {
        lassign $station fpga station_clock _
        set parent_clock [uvhs_capture_parent_clock $station_clock $global_clocks]
        if {$parent_clock eq ""} {
            error [format \
                "unresolved parent clock for enabled UHD capture station on %s: '%s'" \
                $fpga $station_clock]
        }
        set inner [expr {
            [dict exists $fpga_parent_counts $fpga] ?
                [dict get $fpga_parent_counts $fpga] : {}
        }]
        dict incr inner $parent_clock
        dict set fpga_parent_counts $fpga $inner
    }
    if {[dict size $fpga_parent_counts] == 0} {
        error "no enabled UHD capture stations found"
    }
    return $fpga_parent_counts
}

proc uvhs_restore_ila_clock {} {
    if {![info exists ::uvhs_ila_original_clocks]} {
        return
    }
    set saved_clocks $::uvhs_ila_original_clocks
    if {[info exists ::uvhs_ila_adjusted_clock] && $::uvhs_ila_adjusted_clock &&
        [dict size $saved_clocks] > 0} {
        puts "INFO: restoring ILA clocks: $saved_clocks"
        if {$::uvhs_is_async_soc} {
            # Force re-staging every saved clock so restore overwrites any
            # uncommitted staged values left behind by a failed earlier stage.
            set actual_freqs [uvhs_apply_live_async_clocks $saved_clocks \
                [uvhs_query_clock_frequencies] $::uvhs_tmclk_ratio "" 1]
        } else {
            set actual_freqs [uvhs_commit_ila_clocks $saved_clocks]
        }
        dict for {clock expected_freq} $saved_clocks {
            set actual_freq [dict get $actual_freqs $clock]
            if {abs($actual_freq - $expected_freq) > 1} {
                error [format \
                    "incomplete ILA clock restore for %s: expected %d Hz, read back %d Hz" \
                    $clock $expected_freq $actual_freq]
            }
        }
        query -clock
    }
    unset -nocomplain ::uvhs_ila_clock ::uvhs_ila_original_clocks ::uvhs_ila_adjusted_clock
}

proc uvhs_prepare_ila_clock {clock} {
    uvhs_restore_ila_clock
    set result_freqs [uvhs_query_clock_frequencies]
    set clock_names [dict keys $result_freqs]
    if {$clock ni $clock_names} {
        error "unknown capture clock '$clock'; available clocks: $clock_names"
    }
    # Keep fixed capture parents out of the global clock table used by trigger.
    set cur_freqs $result_freqs
    set fpga_parent_counts [uvhs_capture_station_parent_counts $clock_names]
    dict for {fpga inner} $fpga_parent_counts {
        dict for {parent _} $inner {
            if {![dict exists $cur_freqs $parent]} {
                dict set cur_freqs $parent [uvhs_parent_clock_frequency $parent $cur_freqs]
            }
        }
    }

    # UVHS allows 102.336 Gbit/s per FPGA. Keep ten percent headroom and sum
    # 512 * freq across every enabled station's actual parent clock per FPGA.
    set bandwidth_limit 102336000000
    set bandwidth_budget [expr {($bandwidth_limit * 9) / 10}]
    set min_pll $::uvhs_min_clock_frequency
    set throttleable_clocks {clk5_p llc_clk_p clk8_p}
    if {$clock ne "clk6_p" && $clock ni $throttleable_clocks} {
        lappend throttleable_clocks $clock
    }

    set target_freqs $cur_freqs
    dict for {fpga inner} $fpga_parent_counts {
        set pinned {}
        while {1} {
            set fixed_bps 0
            set var_bps 0
            set var_parents {}
            dict for {parent cnt} $inner {
                set p_freq [dict get $target_freqs $parent]
                set p_bps [expr {512 * $cnt * $p_freq}]
                if {$parent in $throttleable_clocks &&
                    $parent ni $pinned && $p_freq > $min_pll} {
                    incr var_bps $p_bps
                    lappend var_parents $parent
                } else {
                    incr fixed_bps $p_bps
                }
            }
            if {($fixed_bps + $var_bps) <= $bandwidth_budget} {
                break
            }
            if {$fixed_bps >= $bandwidth_budget || $var_bps <= 0} {
                error [format \
                    "UHD capture bandwidth on %s exceeds budget (%d bit/s fixed >= %d bit/s)" \
                    $fpga $fixed_bps $bandwidth_budget]
            }
            set avail_bps [expr {$bandwidth_budget - $fixed_bps}]
            set hit_floor 0
            foreach parent $var_parents {
                set p_freq [dict get $target_freqs $parent]
                set scaled [expr {($p_freq * $avail_bps) / $var_bps}]
                if {$scaled < $min_pll} {
                    dict set target_freqs $parent $min_pll
                    lappend pinned $parent
                    set hit_floor 1
                } elseif {$scaled < $p_freq} {
                    dict set target_freqs $parent $scaled
                }
            }
            if {!$hit_floor} {
                break
            }
        }
    }

    # Couple clk5_p and clk8_p across all FPGAs after per-FPGA bandwidth
    # caps are computed so throttling on one FPGA never breaks the CPU:TMCLK
    # ratio or drops either clock below the UVHS PLL floor.
    set async_tmclk_cap ""
    if {"clk5_p" in $clock_names && "clk8_p" in $clock_names} {
        set cpu_cap [dict get $target_freqs clk5_p]
        set tmclk_cap [dict get $target_freqs clk8_p]
        set tmclk_changed [expr {$tmclk_cap != [dict get $cur_freqs clk8_p]}]
        if {$cpu_cap != [dict get $cur_freqs clk5_p] || $tmclk_changed} {
            set ratio $::uvhs_tmclk_ratio
            if {$::uvhs_is_async_soc} {
                if {$tmclk_changed} { set async_tmclk_cap $tmclk_cap }
                lassign [uvhs_plan_async_cpu_tmclk_pair $cpu_cap $ratio $async_tmclk_cap] final_cpu final_tmclk
            } else {
                set derived_tmclk [expr {($cpu_cap + ($ratio / 2)) / $ratio}]
                if {$derived_tmclk <= $tmclk_cap} {
                    set final_cpu $cpu_cap
                    set final_tmclk $derived_tmclk
                } else {
                    set final_tmclk $tmclk_cap
                    set lowered_cpu [expr {$final_tmclk * $ratio}]
                    set final_cpu [expr {$lowered_cpu < $cpu_cap ? $lowered_cpu : $cpu_cap}]
                }
                if {$final_cpu < $min_pll || $final_tmclk < $min_pll} {
                    error [format \
                        "paired UHD throttling falls below UVHS %d Hz PLL minimum (clk5_p=%d Hz, clk8_p=%d Hz, ratio=%d)" \
                        $min_pll $final_cpu $final_tmclk $ratio]
                }
            }
            dict set target_freqs clk5_p $final_cpu
            dict set target_freqs clk8_p $final_tmclk
        }
    }

    set changed_targets {}
    set saved_originals {}
    dict for {cname t_freq} $target_freqs {
        set c_freq [dict get $cur_freqs $cname]
        if {$t_freq != $c_freq} {
            dict set changed_targets $cname $t_freq
            dict set saved_originals $cname $c_freq
        }
    }
    if {([dict exists $changed_targets clk5_p] || [dict exists $changed_targets clk8_p]) &&
        "clk5_p" in $clock_names && "clk8_p" in $clock_names} {
        dict set saved_originals clk5_p [dict get $cur_freqs clk5_p]
        dict set saved_originals clk8_p [dict get $cur_freqs clk8_p]
    }

    set ::uvhs_ila_clock $clock
    set ::uvhs_ila_original_clocks $saved_originals
    set ::uvhs_ila_adjusted_clock [expr {[dict size $changed_targets] > 0}]

    puts "INFO: UHD capture stations per FPGA/parent: $fpga_parent_counts"
    if {$::uvhs_ila_adjusted_clock} {
        puts "INFO: UHD capture clock throttling plan: $changed_targets"
        if {$::uvhs_is_async_soc} {
            set result_freqs [uvhs_apply_live_async_clocks $changed_targets $cur_freqs \
                $::uvhs_tmclk_ratio $async_tmclk_cap]
        } else {
            set result_freqs [uvhs_commit_ila_clocks $changed_targets]
        }
        dict for {fpga inner} $fpga_parent_counts {
            set actual_bps 0
            dict for {parent cnt} $inner {
                set actual_freq [uvhs_parent_clock_frequency $parent $result_freqs]
                incr actual_bps [expr {512 * $cnt * $actual_freq}]
            }
            if {$actual_bps > $bandwidth_limit} {
                error [format \
                    "committed UHD capture bandwidth on %s (%d bit/s) exceeds %d bit/s hardware limit" \
                    $fpga $actual_bps $bandwidth_limit]
            }
        }
        query -clock
    }
    return $result_freqs
}

proc uvhs_ila_arm {trigger_file position clock} {
    if {![file isfile $trigger_file]} {
        error "trigger condition file not found: $trigger_file"
    }
    set position [uvhs_parse_integer "capture position" $position]
    if {$position < 0 || $position > 100} {
        error "capture position must be between 0 and 100: $position"
    }
    if {$clock eq ""} {
        error "capture clock is empty"
    }

    unset -nocomplain ::uvhs_ila_position
    trigger -clear
    query -trigger
    trigger -ini_check $trigger_file
    set status [catch {
        set clock_freqs [uvhs_prepare_ila_clock $clock]
        set gated_clocks [uvhs_query_gated_clocks [dict keys $clock_freqs]]
        puts "INFO: gated capture clocks from query -capture: $gated_clocks"
        foreach gated_clock $gated_clocks {
            set gated_frequency [uvhs_gated_clock_frequency $gated_clock $clock_freqs]
            trigger -set -gatedclk $gated_clock \
                -frequency $gated_frequency -polarity H
        }
        trigger -set -condition $trigger_file -position $position
        capture -enable
        trigger -enable
    } message options]
    if {$status != 0} {
        if {[catch {uvhs_restore_ila_clock} restore_message]} {
            append message "\nfailed to restore capture clock: $restore_message"
        }
        return -options $options $message
    }
    set ::uvhs_ila_position $position
    puts "INFO: UVHS waveform capture armed at position $position"
}

proc uvhs_ila_upload {output_name timeout depth clock} {
    if {![info exists ::uvhs_ila_position]} {
        error "UVHS waveform capture is not armed; run ila_arm first"
    }
    if {![regexp {^[A-Za-z0-9_.-]+$} $output_name]} {
        error "capture output name contains unsupported characters: $output_name"
    }
    set timeout [uvhs_parse_integer "capture timeout" $timeout]
    set depth [uvhs_parse_integer "capture depth" $depth]
    if {$timeout <= 0 || $depth <= 0} {
        error "capture timeout and depth must be positive"
    }
    if {$clock eq ""} {
        error "capture clock is empty"
    }
    if {[info exists ::uvhs_ila_clock] && $clock ne $::uvhs_ila_clock} {
        error "upload clock $clock does not match armed clock $::uvhs_ila_clock"
    }

    set status [catch {
        set trigger_status [trigger -status -wait 1 -timeout $timeout -tclobj]
        puts "INFO: UVHS trigger status: $trigger_status"
        if {![regexp -nocase {Waveform Data Ready\s+true} $trigger_status]} {
            error "UVHS waveform data is not ready"
        }

        set output_dir [file join [uvhs_prepare_uhd_root] $output_name]
        file delete -force $output_dir
        set upload_options [list -depth $depth \
            -position $::uvhs_ila_position -clock $clock -out $output_name]
        upload_uhd {*}$upload_options
        wavegen -bindir [file join UHD $output_name]

        set usdb [file join $output_dir UvData.usdb]
        if {![file exists $usdb] || [file size $usdb] == 0} {
            error "UVHS waveform database was not generated: $usdb"
        }
        puts "INFO: UVHS waveform database generated: $usdb"
    } message options]
    set restore_status [catch {uvhs_restore_ila_clock} restore_message restore_options]
    if {$status != 0} {
        return -options $options $message
    }
    if {$restore_status != 0} {
        return -options $restore_options $restore_message
    }
}

proc uvhs_ila_clear {} {
    set status [catch {trigger -clear} message options]
    set restore_status [catch {uvhs_restore_ila_clock} restore_message restore_options]
    unset -nocomplain ::uvhs_ila_position
    if {$status != 0} {
        return -options $options $message
    }
    if {$restore_status != 0} {
        return -options $restore_options $restore_message
    }
    puts "INFO: UVHS trigger conditions and capture are disabled"
}

proc uvhs_execute_command {args} {
    if {[llength $args] == 0} {
        error "missing UVHS runtime command"
    }
    set command [lindex $args 0]
    puts "INFO: executing UVHS runtime command: $command"
    switch -- $command {
        halt_soc {
            if {[llength $args] != 1} { error "halt_soc expects no arguments" }
            uvhs_halt_soc
        }
        reset_cpu {
            if {[llength $args] != 1} { error "reset_cpu expects no arguments" }
            uvhs_reset_cpu
        }
        write_ddr {
            if {[llength $args] != 4} { error "write_ddr expects 3 arguments" }
            uvhs_hold_cpu_for_memory
            uvhs_write_ddr_pairs {*}[lrange $args 1 3]
        }
        write_flash {
            if {[llength $args] != 4 && [llength $args] != 5} {
                error "write_flash expects 3 or 4 arguments"
            }
            uvhs_hold_cpu_for_memory
            uvhs_write_flash_gbus {*}[lrange $args 1 end]
            uvhs_release_cpu_after_memory
        }
        ila_arm {
            if {[llength $args] != 4} { error "ila_arm expects 3 arguments" }
            uvhs_ila_arm {*}[lrange $args 1 4]
        }
        ila_upload {
            if {[llength $args] != 5} { error "ila_upload expects 4 arguments" }
            uvhs_ila_upload {*}[lrange $args 1 4]
        }
        ila_clear {
            if {[llength $args] != 1} { error "ila_clear expects no arguments" }
            uvhs_ila_clear
        }
        stop {
            if {[llength $args] != 1} { error "stop expects no arguments" }
            set ::uvhs_keepalive 1
        }
        default {
            error "unknown UVHS runtime command: $command"
        }
    }
    puts "INFO: completed UVHS runtime command: $command"
}

proc uvhs_signal_runtime_ready {} {
    uvhs_write_atomic $::uvhs_ready_file "[pid]\n"
    puts "INFO: UVHS runtime command service is ready"
}

proc uvhs_clear_runtime_ready {} {
    file delete -force $::uvhs_ready_file
}

proc uvhs_write_command_result {result_file status message} {
    if {$result_file eq ""} {
        return
    }
    uvhs_write_atomic $result_file "$status\n$message"
}

proc uvhs_poll_command_file {} {
    set command_file $::uvhs_command_file
    if {[file exists $command_file]} {
        set running_file "${command_file}.running"
        set uvhs_result_file ""
        set command_status [catch {
            file rename -force $command_file $running_file
            puts "INFO: sourcing UVHS runtime command: $running_file"
            source $running_file
        } command_message]
        if {$command_status != 0} {
            set command_message "UVHS runtime command failed: $command_message"
        }
        catch {file delete -force $running_file}
        uvhs_write_command_result $uvhs_result_file $command_status $command_message
        if {$command_status != 0} {
            puts stderr "ERROR: $command_message"
        }
    }
    after 500 uvhs_poll_command_file
}

proc uvhs_serve_runtime_commands {} {
    foreach variable {
        UVHS_COMMAND_FILE UVHS_RUNTIME_READY_FILE UVHS_RUNTIME_WORK_DIR
    } {
        if {![info exists ::env($variable)] || $::env($variable) eq ""} {
            error "$variable is not set"
        }
    }
    set ::uvhs_command_file $::env(UVHS_COMMAND_FILE)
    set ::uvhs_ready_file $::env(UVHS_RUNTIME_READY_FILE)
    set ::uvhs_runtime_work_dir $::env(UVHS_RUNTIME_WORK_DIR)
    set ::uvhs_keepalive 0
    uvhs_signal_runtime_ready
    uvhs_poll_command_file
    vwait ::uvhs_keepalive
    uvhs_clear_runtime_ready
}

proc uvhs_initialize_runtime {} {
    query -user
    query -fpgas -all
    query -version

    set platform [string toupper [expr {[info exists ::env(UVHS_PLATFORM)] && $::env(UVHS_PLATFORM) ne "" ? $::env(UVHS_PLATFORM) : "VU19P"}]]
    switch -- $platform {
        VU19P { set platform_slug vu19p }
        VP1902 { set platform_slug vp1902 }
        default { error "unsupported UVHS platform: $platform" }
    }
    set runtime_to [expr {[info exists ::env(UVHS_RUNTIME_TO)] ? [string trim $::env(UVHS_RUNTIME_TO)] : ""}]
    set platform_runtime [file join [file dirname $::uvhs_runtime_script_dir] platforms $platform_slug runtime.tcl]
    if {![file isfile $platform_runtime]} {
        error "required UVHS platform runtime file not found: $platform_runtime"
    }
    source $platform_runtime

    if {[info exists ::env(UVHS_DB_PATH)] && $::env(UVHS_DB_PATH) ne ""} {
        set db_path $::env(UVHS_DB_PATH)
    } else {
        set db_path [file normalize [file join [pwd] .. hw.dat]]
    }
    puts "INFO: loading runtime database $db_path (platform=$platform to=$runtime_to)"
    set ::uvhs_db_path $db_path
    set ::uvhs_runtime_flash_fpga ""
    set ::uvhs_has_default_clocks 1

    set signoff_cpu_frequency [uvhs::board::initialize_board $db_path $runtime_to]
    set init_clock_names [uvhs_query_clock_names]
    set ::uvhs_is_async_soc [uvhs_is_async_soc_db $db_path $init_clock_names]
    set has_tmclk [expr {"clk8_p" in $init_clock_names || [uvhs_clock_exists clk8_p]}]
    if {$has_tmclk} {
        set ::uvhs_tmclk_ratio [uvhs_resolve_tmclk_ratio $db_path $::uvhs_is_async_soc]
    } elseif {$::uvhs_is_async_soc} {
        error "clk8_p is required in async-SoC mode"
    }
    if {$::uvhs_is_async_soc} {
        set signoff_llc_frequency [uvhs_resolve_clock_frequency llc_clk_p $::uvhs_has_default_clocks]
        puts "INFO: setting llc_clk_p to $signoff_llc_frequency Hz"
        config -clock -name llc_clk_p -frequency $signoff_llc_frequency
        set ::uvhs_signoff_tmclk_frequency [uvhs_resolve_clock_frequency clk8_p $::uvhs_has_default_clocks]
        lassign [uvhs_plan_async_cpu_tmclk_pair $signoff_cpu_frequency $::uvhs_tmclk_ratio] cpu tmclk
        config -clock -name clk5_p -frequency $cpu
        puts "INFO: setting clk8_p to $tmclk Hz from clk5_p $cpu Hz at $::uvhs_tmclk_ratio:1"
        config -clock -name clk8_p -frequency $tmclk
        config -clock -commit
        uvhs_verify_async_cpu_tmclk_pair $::uvhs_tmclk_ratio $tmclk
    } else {
        config -clock -name clk5_p -frequency $signoff_cpu_frequency
        if {$has_tmclk} {
            uvhs_configure_tmclk_from_cpu $signoff_cpu_frequency $::uvhs_tmclk_ratio
        } else {
            puts "INFO: clk8_p is not present in this runtime DB; skipping TMCLK scaling"
        }
        config -clock -commit
    }
    query -clock

    uvhs_hold_soc_for_download
    download
    query -ipinfo
    initialize
    after 1000
    uvhs_release_soc_after_download
    query -fpgas -all
}

uvhs_initialize_runtime
uvhs_serve_runtime_commands
