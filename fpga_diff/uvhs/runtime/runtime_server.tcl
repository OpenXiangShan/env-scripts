# Download a completed UVHS database and retain its owning runtime session.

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

proc uvhs_find_gbus_endpoint {} {
    set ip_info [query -ipinfo -tclobj]
    set flash_fpga [expr {[info exists ::env(UVHS_FLASH_FPGA)] ? [string tolower [string trim $::env(UVHS_FLASH_FPGA)]] : ""}]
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
    set flash_instance [expr {[info exists ::env(UVHS_FLASH_INSTANCE)] ? [string trim $::env(UVHS_FLASH_INSTANCE)] : ""}]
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

proc uvhs_write_flash_gbus {input_file base capacity} {
    if {![file isfile $input_file]} {
        error "flash image not found: $input_file"
    }

    lassign [uvhs_find_gbus_endpoint] board fpga instance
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

    # F0 GeneralBus DMA transfers full 256-bit (32-byte) beats.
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

proc uvhs_fixed_gbus_host_clk_hz {{db_path ""}} {
    if {$db_path eq "" && [info exists ::uvhs_db_path]} {
        set db_path $::uvhs_db_path
    }
    if {$db_path eq ""} {
        return 0
    }
    set stamp_file [file join $db_path fpga_diff_gbus_host_clk_hz]
    if {[file isfile $stamp_file]} {
        set fh [open $stamp_file r]
        set val [string trim [read $fh]]
        close $fh
        if {![regexp {^[1-9][0-9]*$} $val]} {
            error "invalid GBUS host clock metadata in $stamp_file: '$val'"
        }
        return $val
    }
    set fmax_log [file join $db_path Compile Timing fmax_post_implementation.log]
    if {[file isfile $fmax_log]} {
        set fh [open $fmax_log r]
        set body [read $fh]
        close $fh
        if {[string first "GBUS_HOST_CLK" $body] >= 0 || [string first "gbus_clk_wiz" $body] >= 0} {
            return 100000000
        }
    }
    return 0
}

proc uvhs_parent_clock_frequency {parent_clock {cur_freqs ""} {db_path ""}} {
    if {$parent_clock eq "gbus_host_clk"} {
        set fixed_hz [uvhs_fixed_gbus_host_clk_hz $db_path]
        return [expr {$fixed_hz > 0 ? $fixed_hz : 100000000}]
    }
    if {$cur_freqs ne "" && [dict exists $cur_freqs $parent_clock]} {
        return [dict get $cur_freqs $parent_clock]
    }
    return [uvhs_query_clock_frequency $parent_clock]
}

proc uvhs_capture_parent_clock {capture_clock global_clocks {is_async_llc ""} {db_path ""}} {
    set capture_clock [string trim $capture_clock]
    if {$capture_clock eq ""} {
        return ""
    }
    if {$capture_clock in $global_clocks} {
        return $capture_clock
    }
    if {$db_path eq "" && [info exists ::uvhs_db_path]} {
        set db_path $::uvhs_db_path
    }
    if {$is_async_llc eq ""} {
        set is_async_llc [uvhs_is_async_llc_db $db_path $global_clocks]
    }
    set fixed_gbus_hz [uvhs_fixed_gbus_host_clk_hz $db_path]
    # Split hierarchical paths (including UVHS _UVin_ flattened segments) into
    # complete identifiers so substrings like cqetmclk never alias tmclk.
    set normalized [string map {"_UVin_" "/"} $capture_clock]
    set raw_tokens [regexp -all -inline {[^./]+} $normalized]
    set in_gbus_host [expr {[lsearch -exact $raw_tokens "U_GBUS_HOST"] >= 0}]
    set in_gbus_clk_wiz [expr {[lsearch -exact $raw_tokens "u_gbus_clk_wiz"] >= 0}]
    for {set i [expr {[llength $raw_tokens] - 1}]} {$i >= 0} {incr i -1} {
        set token [lindex $raw_tokens $i]
        regsub {\[[0-9]+\]$} $token "" token
        set parent ""
        switch -exact -- $token {
            clk5_p - SOC_CLK_CTRL - inter_soc_clk - difftest_ref_clk -
            cpu_clk_src_i - dbg_clk_buf {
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
            gbus_host_clk {
                if {$fixed_gbus_hz > 0} {
                    return "gbus_host_clk"
                }
                set parent clk6_p
            }
            GBUS_HOST_CLK - u_gbus_clk_wiz - clk_out1_gbus_clk_wiz {
                return "gbus_host_clk"
            }
            clk_out1 {
                if {$in_gbus_clk_wiz} {
                    return "gbus_host_clk"
                }
            }
            sys_clk_i {
                # U_GBUS_HOST.sys_clk_i is wired to difftest_ref_clk (clk5_p in
                # async-LLC builds), whereas generic sys_clk_i aliases the LLC/bus clock.
                if {$in_gbus_host} {
                    set parent clk5_p
                } else {
                    set parent [expr {$is_async_llc ? "llc_clk_p" : "clk5_p"}]
                }
            }
            ref_clk_i - axi_bus_clk {
                set parent [expr {$is_async_llc ? "llc_clk_p" : "clk5_p"}]
            }
            default {
                if {[regexp {^(SOC|LLC|RTC)_CLK_CTRL_rep[0-9]+$} $token -> kind]} {
                    switch -exact -- $kind {
                        SOC { set parent clk5_p }
                        LLC { set parent llc_clk_p }
                        RTC { set parent clk8_p }
                    }
                }
            }
        }
        if {$parent ne ""} {
            return [expr {$parent in $global_clocks ? $parent : ""}]
        }
    }
    return ""
}

proc uvhs_gated_clock_frequency {gated_clock} {
    set global_clocks [uvhs_query_clock_names]
    set parent_clock [uvhs_capture_parent_clock $gated_clock $global_clocks]
    if {$parent_clock eq ""} {
        error "unresolved parent clock for gated capture clock '$gated_clock'"
    }
    return [uvhs_parent_clock_frequency $parent_clock]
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
    set has_row 0
    set cur_fpga ""
    set cur_enabled 0
    set cur_clock ""
    set cur_signals ""
    foreach line [split [query -capture -tclobj] "\n"] {
        set trimmed [string trim $line]
        if {$trimmed eq "" || [regexp {^-+$} $trimmed]} {
            if {$has_row && $cur_enabled} {
                lappend stations [list $cur_fpga $cur_clock $cur_signals]
            }
            set has_row 0
            continue
        }
        if {[regexp -nocase {^B[0-9]+(?:\.[Ff][0-9]+|[[:space:]]+F[0-9]+)[[:space:]]+} $trimmed]} {
            if {$has_row && $cur_enabled} {
                lappend stations [list $cur_fpga $cur_clock $cur_signals]
            }
            set has_row 0
            set fields [regexp -all -inline {\S+} $trimmed]
            if {[llength $fields] < 5} {
                continue
            }
            set port_idx 2
            set enable_idx 3
            set clock_start 5
            set enabled_values {yes true 1 enable enabled}
            if {[regexp -nocase {^(B[0-9]+)\.(F[0-9]+)$} \
                    [lindex $fields 0] -> board fpga_id]} {
                set fpga [format "%s.%s" [string toupper $board] [string toupper $fpga_id]]
                if {[regexp -nocase {^(B[0-9]+)\.(F[0-9]+)$} \
                        [lindex $fields 1] -> board1 fpga1]} {
                    # Current UVHS tables print Original and Current Board ID
                    # (both B<n>.F<n>) in columns 0 and 1.
                    set fpga [format "%s.%s" [string toupper $board1] [string toupper $fpga1]]
                } elseif {[string is integer -strict [lindex $fields 1]]} {
                    # Compact single-FPGA-column format: B<n>.F<n> <port> <enable> ...
                    set port_idx 1
                    set enable_idx 2
                    set clock_start 4
                } else {
                    continue
                }
            } elseif {[regexp -nocase {^B[0-9]+$} [lindex $fields 0]] &&
                      [regexp -nocase {^F[0-9]+$} [lindex $fields 1]]} {
                set fpga [format "%s.%s" [string toupper [lindex $fields 0]] \
                    [string toupper [lindex $fields 1]]]
                set enabled_values {no false 0}
            } else {
                continue
            }
            if {[llength $fields] <= $enable_idx ||
                ![string is integer -strict [lindex $fields $port_idx]]} {
                continue
            }
            set has_row 1
            set cur_fpga $fpga
            set cur_enabled [expr {[string tolower [lindex $fields $enable_idx]] in $enabled_values}]
            set cur_clock ""
            set cur_signals ""
            if {[llength $fields] >= ($clock_start + 2) && [string is integer -strict [lindex $fields end]]} {
                set cur_signals [lindex $fields end]
                set cur_clock [join [lrange $fields $clock_start end-1] ""]
            } elseif {[llength $fields] >= ($clock_start + 1)} {
                set cur_clock [join [lrange $fields $clock_start end] ""]
            }
        } elseif {$has_row} {
            # UVHS wraps long Clock column values onto continuation lines while
            # keeping the Signals count on the first line.
            if {[regexp {^(?:\[[0-9]{2}:[0-9]{2}:[0-9]{2}\]|INFO:|WARN:|WARNING:|ERROR:|Command:|Table\s+)} $trimmed]} {
                if {$cur_enabled} {
                    lappend stations [list $cur_fpga $cur_clock $cur_signals]
                }
                set has_row 0
                continue
            }
            set cont_fields [regexp -all -inline {\S+} $trimmed]
            if {$cur_signals ne ""} {
                append cur_clock [join $cont_fields ""]
            } elseif {[string is integer -strict [lindex $cont_fields end]]} {
                set cur_signals [lindex $cont_fields end]
                append cur_clock [join [lrange $cont_fields 0 end-1] ""]
            } else {
                append cur_clock [join $cont_fields ""]
            }
        }
    }
    if {$has_row && $cur_enabled} {
        lappend stations [list $cur_fpga $cur_clock $cur_signals]
    }
    return $stations
}

proc uvhs_query_gated_clocks {} {
    set global_clocks [uvhs_query_clock_names]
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

proc uvhs_is_async_llc_db {db_path clock_names} {
    if {$db_path ne ""} {
        set stamp_file [file join $db_path fpga_diff_async_llc]
        if {[file isfile $stamp_file]} {
            set fp [open $stamp_file r]
            set raw [string trim [read $fp]]
            close $fp
            if {$raw ni {0 1}} {
                error "recorded build UVHS_KMH_ASYNC_LLC must be 0 or 1: '$raw'"
            }
            return [expr {$raw eq "1"}]
        }
    }
    if {[info exists ::uvhs_is_async_llc] &&
        (![info exists ::uvhs_db_path] || $db_path eq "" || $db_path eq $::uvhs_db_path)} {
        return $::uvhs_is_async_llc
    }
    return [expr {"llc_clk_p" in $clock_names}]
}

proc uvhs_resolve_tmclk_ratio {db_path {clock_names ""}} {
    if {$clock_names eq ""} {
        set clock_names [uvhs_query_clock_names]
    }
    set is_async_llc [uvhs_is_async_llc_db $db_path $clock_names]
    set build_ratio ""
    if {$db_path ne ""} {
        set ratio_file [file join $db_path fpga_diff_tmclk_ratio]
        if {[file isfile $ratio_file]} {
            set fp [open $ratio_file r]
            set raw [string trim [read $fp]]
            close $fp
            set build_ratio [uvhs_parse_tmclk_ratio "recorded build TMCLK-to-CPU clock ratio" $raw]
        }
    }
    set env_ratio ""
    if {[info exists ::env(UVHS_TMCLK_CPU_RATIO)] &&
        [string trim $::env(UVHS_TMCLK_CPU_RATIO)] ne ""} {
        set env_ratio [uvhs_parse_tmclk_ratio "TMCLK-to-CPU clock ratio" \
            [string trim $::env(UVHS_TMCLK_CPU_RATIO)]]
    }
    if {$build_ratio ne "" && $env_ratio ne "" && $env_ratio != $build_ratio} {
        error [format \
            "runtime UVHS_TMCLK_CPU_RATIO=%d does not match build ratio %d recorded in %s" \
            $env_ratio $build_ratio [file join $db_path fpga_diff_tmclk_ratio]]
    }
    if {$build_ratio ne ""} {
        return $build_ratio
    }
    if {$is_async_llc} {
        if {$env_ratio ne ""} {
            puts [format \
                "WARN: async-LLC database %s is missing fpga_diff_tmclk_ratio; using explicit UVHS_TMCLK_CPU_RATIO=%d" \
                $db_path $env_ratio]
            return $env_ratio
        }
        error [format \
            "async-LLC database %s is missing fpga_diff_tmclk_ratio; set UVHS_TMCLK_CPU_RATIO explicitly or rerun uvhs_backend" \
            $db_path]
    }
    return [expr {$env_ratio ne "" ? $env_ratio : 50}]
}

proc uvhs_signoff_tmclk_frequency {use_defaults} {
    if {[info exists ::uvhs_signoff_tmclk_frequency] &&
        $::uvhs_signoff_tmclk_frequency ne ""} {
        return $::uvhs_signoff_tmclk_frequency
    }
    return [uvhs_resolve_clock_frequency clk8_p $use_defaults]
}

proc uvhs_plan_cpu_tmclk_pair {cpu_frequency db_path use_defaults {tmclk_cap ""}} {
    # Plan clk5_p / clk8_p within the UVHS 100 kHz PLL minimum and sign-off /
    # ILA ceilings. Synchronous builds use nearest-Hz division and reject
    # ratios below 100 kHz; async-LLC builds round up to 1 kHz (clamped to
    # >= 100 kHz) so f_tmclk >= f_cpu / ratio for rtc_clk_en_cdc.
    set clock_names [uvhs_query_clock_names]
    set ratio [uvhs_resolve_tmclk_ratio $db_path $clock_names]
    set is_async_llc [uvhs_is_async_llc_db $db_path $clock_names]
    set min_pll $::uvhs_min_clock_frequency

    if {$cpu_frequency eq ""} {
        set cpu_frequency [uvhs_query_clock_frequency clk5_p]
    }
    if {$cpu_frequency < $min_pll} {
        error [format "planned clk5_p %d Hz is below UVHS minimum %d Hz" \
            $cpu_frequency $min_pll]
    }

    set signoff_tmclk [uvhs_signoff_tmclk_frequency $use_defaults]
    set max_tmclk [expr {
        $tmclk_cap ne "" && $tmclk_cap < $signoff_tmclk ? $tmclk_cap : $signoff_tmclk
    }]
    if {$max_tmclk < $min_pll} {
        error [format "effective clk8_p ceiling %d Hz is below UVHS minimum %d Hz" \
            $max_tmclk $min_pll]
    }

    if {!$is_async_llc} {
        if {$cpu_frequency < ($min_pll * $ratio)} {
            error [format \
                "synchronous %d:1 TMCLK ratio requires clk5_p >= %d Hz to meet UVHS %d Hz minimum (got clk5_p=%d Hz)" \
                $ratio [expr {$min_pll * $ratio}] $min_pll $cpu_frequency]
        }
        set target_tmclk [expr {($cpu_frequency + ($ratio / 2)) / $ratio}]
        if {$tmclk_cap eq "" && $target_tmclk > $signoff_tmclk} {
            error [format \
                "derived clk8_p %d Hz (clk5_p=%d Hz, ratio=%d) exceeds sign-off limit %d Hz" \
                $target_tmclk $cpu_frequency $ratio $signoff_tmclk]
        }
        if {$target_tmclk <= $max_tmclk} {
            set tmclk_frequency $target_tmclk
        } else {
            set tmclk_frequency $max_tmclk
            set lowered_cpu [expr {$tmclk_frequency * $ratio}]
            if {$lowered_cpu < $cpu_frequency} {
                puts [format \
                    "INFO: lowering clk5_p from %d Hz to %d Hz to preserve %d:1 ratio under clk8_p cap %d Hz" \
                    $cpu_frequency $lowered_cpu $ratio $tmclk_frequency]
                set cpu_frequency $lowered_cpu
            }
        }
    } else {
        set min_tmclk [expr {($cpu_frequency + $ratio - 1) / $ratio}]
        if {$tmclk_cap eq "" && $min_tmclk > ($signoff_tmclk + 1000)} {
            error [format \
                "derived clk8_p %d Hz (clk5_p=%d Hz, ratio=%d) exceeds sign-off limit %d Hz" \
                $min_tmclk $cpu_frequency $ratio $signoff_tmclk]
        }
        set safe_tmclk [expr {(($min_tmclk + 999) / 1000) * 1000}]
        if {$safe_tmclk < $min_pll} {
            puts [format \
                "INFO: clamping async-LLC clk8_p parent from %d Hz to UVHS %d Hz minimum (rtc_clk_en_cdc paces inter_rtc_clk at %d:1)" \
                $safe_tmclk $min_pll $ratio]
            set safe_tmclk $min_pll
        }
        if {$safe_tmclk <= $max_tmclk} {
            set tmclk_frequency $safe_tmclk
        } else {
            set tmclk_frequency [expr {($max_tmclk / 1000) * 1000}]
            if {$tmclk_frequency < $min_pll} {
                error [format "aligned clk8_p ceiling %d Hz is below UVHS minimum %d Hz" \
                    $tmclk_frequency $min_pll]
            }
            set lowered_cpu [expr {$tmclk_frequency * $ratio}]
            if {$lowered_cpu < $cpu_frequency} {
                puts [format \
                    "INFO: lowering clk5_p from %d Hz to %d Hz to preserve f_tmclk >= f_cpu/%d under clk8_p cap %d Hz" \
                    $cpu_frequency $lowered_cpu $ratio $tmclk_frequency]
                set cpu_frequency $lowered_cpu
            }
        }
    }

    if {$cpu_frequency < $min_pll || $tmclk_frequency < $min_pll ||
        ($is_async_llc && $tmclk_frequency * $ratio < $cpu_frequency)} {
        error [format \
            "planned clock pair violates constraints (clk5_p=%d Hz, clk8_p=%d Hz, ratio=%d, min=%d Hz)" \
            $cpu_frequency $tmclk_frequency $ratio $min_pll]
    }
    return [list $cpu_frequency $tmclk_frequency $ratio]
}

proc uvhs_assert_cpu_tmclk_pair {{db_path ""} {use_defaults 1} {tmclk_cap ""} {check_sync_ratio 1}} {
    set clock_names [uvhs_query_clock_names]
    set is_async_llc [uvhs_is_async_llc_db $db_path $clock_names]
    set ratio [uvhs_resolve_tmclk_ratio $db_path $clock_names]
    set signoff_tmclk [uvhs_signoff_tmclk_frequency $use_defaults]
    set actual_cpu [uvhs_query_clock_frequency clk5_p]
    set actual_tmclk [uvhs_query_clock_frequency clk8_p]
    if {$actual_tmclk > $signoff_tmclk} {
        error [format \
            "committed clk8_p=%d Hz exceeds sign-off limit %d Hz (clk5_p=%d Hz, ratio=%d)" \
            $actual_tmclk $signoff_tmclk $actual_cpu $ratio]
    }
    if {$tmclk_cap ne "" && $actual_tmclk > ($tmclk_cap + 1000)} {
        error [format \
            "committed clk8_p=%d Hz exceeds capture cap %d Hz (clk5_p=%d Hz, ratio=%d)" \
            $actual_tmclk $tmclk_cap $actual_cpu $ratio]
    }
    if {$is_async_llc && $actual_tmclk * $ratio < $actual_cpu} {
        error [format \
            "committed clock pair violates f_tmclk >= f_cpu/%d (clk5_p=%d Hz, clk8_p=%d Hz)" \
            $ratio $actual_cpu $actual_tmclk]
    }
    if {!$is_async_llc && $check_sync_ratio} {
        set expected_tmclk [expr {($actual_cpu + ($ratio / 2)) / $ratio}]
        set sync_tol [expr {$expected_tmclk / 200}]
        if {$sync_tol < 1000} {
            set sync_tol 1000
        }
        if {abs($actual_tmclk - $expected_tmclk) > $sync_tol} {
            error [format \
                "committed synchronous clock pair deviates from %d:1 ratio beyond +/-%d Hz (clk5_p=%d Hz, expected clk8_p=%d Hz, actual clk8_p=%d Hz)" \
                $ratio $sync_tol $actual_cpu $expected_tmclk $actual_tmclk]
        }
    }
    puts [format \
        "INFO: verified committed clock pair clk5_p=%d Hz, clk8_p=%d Hz (ratio=%d)" \
        $actual_cpu $actual_tmclk $ratio]
}

proc uvhs_verify_cpu_tmclk_pair {{db_path ""} {use_defaults 1} {requested_tmclk ""} {tmclk_cap ""}} {
    set clock_names [uvhs_query_clock_names]
    set is_async_llc [uvhs_is_async_llc_db $db_path $clock_names]
    set ratio [uvhs_resolve_tmclk_ratio $db_path $clock_names]
    set signoff_tmclk [uvhs_signoff_tmclk_frequency $use_defaults]
    set max_tmclk [expr {
        $tmclk_cap ne "" && $tmclk_cap < $signoff_tmclk ? $tmclk_cap : $signoff_tmclk
    }]
    set actual_cpu [uvhs_query_clock_frequency clk5_p]
    set actual_tmclk [uvhs_query_clock_frequency clk8_p]
    if {$is_async_llc && $actual_tmclk * $ratio < $actual_cpu} {
        # Fallback if hardware quantizes coarser than 1 kHz during cold init:
        # raise clk8_p within ceiling if not already tried, else lower clk5_p.
        set needed_tmclk [expr {($actual_cpu + $ratio - 1) / $ratio}]
        set bumped_tmclk [expr {(($needed_tmclk + 999) / 1000) * 1000}]
        if {$bumped_tmclk <= $actual_tmclk} {
            set bumped_tmclk [expr {$actual_tmclk + 1000}]
        }
        if {$bumped_tmclk <= $max_tmclk &&
            ($requested_tmclk eq "" || $bumped_tmclk > $requested_tmclk)} {
            puts [format "INFO: committed clk8_p=%d Hz < ceil(%d/%d); retrying clk8_p=%d Hz" \
                $actual_tmclk $actual_cpu $ratio $bumped_tmclk]
            config -clock -name clk8_p -frequency $bumped_tmclk
            config -clock -commit
        } else {
            set lowered_cpu [expr {$actual_tmclk * $ratio}]
            if {$lowered_cpu < $::uvhs_min_clock_frequency} {
                error [format \
                    "committed clock pair violates f_tmclk >= f_cpu/%d (clk5_p=%d Hz, clk8_p=%d Hz)" \
                    $ratio $actual_cpu $actual_tmclk]
            }
            puts [format "INFO: committed clk8_p=%d Hz < ceil(%d/%d) at cap %d Hz; lowering clk5_p to %d Hz" \
                $actual_tmclk $actual_cpu $ratio $max_tmclk $lowered_cpu]
            config -clock -name clk5_p -frequency $lowered_cpu
            config -clock -commit
        }
    }
    uvhs_assert_cpu_tmclk_pair $db_path $use_defaults $tmclk_cap 1
}

proc uvhs_apply_live_clocks {target_clocks db_path use_defaults {tmclk_cap ""} {force_reapply 0}} {
    # Apply live CPU/TMCLK changes in two monotonic commits so f_tmclk >=
    # f_cpu / ratio holds at every intermediate instant: lower clk5_p before
    # lowering clk8_p, and raise clk8_p before raising clk5_p.
    set clock_names [uvhs_query_clock_names]
    set is_async_llc [uvhs_is_async_llc_db $db_path $clock_names]
    if {$is_async_llc && "llc_clk_p" ni $clock_names} {
        error "llc_clk_p missing from query -clock in async-LLC mode"
    }
    set has_tmclk [expr {"clk8_p" in $clock_names}]
    if {$is_async_llc && !$has_tmclk} {
        error "clk8_p missing from query -clock in async-LLC mode"
    }
    set cur_cpu [uvhs_query_clock_frequency clk5_p]
    set cur_tmclk [expr {$has_tmclk ? [uvhs_query_clock_frequency clk8_p] : 0}]
    set ratio [expr {$has_tmclk ? [uvhs_resolve_tmclk_ratio $db_path $clock_names] : 50}]

    set stage1 {}
    set stage2 {}
    dict for {cname target_freq} $target_clocks {
        set cur_freq [uvhs_query_clock_frequency $cname]
        if {!$force_reapply && $target_freq == $cur_freq} {
            continue
        }
        if {$cname eq "clk8_p"} {
            if {$target_freq >= $cur_tmclk} {
                dict set stage1 clk8_p $target_freq
            } else {
                dict set stage2 clk8_p $target_freq
            }
        } elseif {$cname eq "clk5_p"} {
            if {$target_freq <= $cur_cpu} {
                dict set stage1 clk5_p $target_freq
            } else {
                dict set stage2 clk5_p $target_freq
            }
        } else {
            dict set stage1 $cname $target_freq
        }
    }

    if {[dict size $stage1] > 0} {
        dict for {cname freq} $stage1 {
            puts "INFO: setting $cname to $freq Hz (stage 1)"
            config -clock -name $cname -frequency $freq
        }
        config -clock -commit
        if {$has_tmclk} {
            set stage1_cap [expr {[dict exists $stage1 clk8_p] ? $tmclk_cap : ""}]
            set stage1_check_sync [expr {[dict size $stage2] == 0}]
            uvhs_assert_cpu_tmclk_pair $db_path $use_defaults $stage1_cap $stage1_check_sync
        }
    }

    if {[dict size $stage2] > 0} {
        if {$is_async_llc} {
            uvhs_query_clock_frequency llc_clk_p
            set actual_cpu [uvhs_query_clock_frequency clk5_p]
            set actual_tmclk [uvhs_query_clock_frequency clk8_p]
            set next_cpu [expr {[dict exists $stage2 clk5_p] ? [dict get $stage2 clk5_p] : $actual_cpu}]
            set next_tmclk [expr {[dict exists $stage2 clk8_p] ? [dict get $stage2 clk8_p] : $actual_tmclk}]
            if {$next_tmclk * $ratio < $actual_cpu || $next_tmclk * $ratio < $next_cpu} {
                error [format \
                    "refusing stage 2 (clk5_p=%d Hz, clk8_p=%d Hz, measured clk5_p=%d Hz): violates f_tmclk >= f_cpu/%d" \
                    $next_cpu $next_tmclk $actual_cpu $ratio]
            }
        }
        dict for {cname freq} $stage2 {
            puts "INFO: setting $cname to $freq Hz (stage 2)"
            config -clock -name $cname -frequency $freq
        }
        config -clock -commit
        if {$has_tmclk} {
            uvhs_assert_cpu_tmclk_pair $db_path $use_defaults $tmclk_cap 1
        }
    } elseif {[dict size $stage1] == 0 && $has_tmclk} {
        uvhs_assert_cpu_tmclk_pair $db_path $use_defaults $tmclk_cap 1
    }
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
        set db_path [expr {[info exists ::uvhs_db_path] ? $::uvhs_db_path : ""}]
        set use_defaults [expr {
            [info exists ::uvhs_has_default_clocks] ? $::uvhs_has_default_clocks : 1
        }]
        dict for {clock frequency} $saved_clocks {
            puts "INFO: restoring $clock to $frequency Hz"
        }
        # Force re-staging every saved clock so restore overwrites any
        # uncommitted staged values left behind by a failed earlier stage.
        uvhs_apply_live_clocks $saved_clocks $db_path $use_defaults "" 1
        dict for {clock expected_freq} $saved_clocks {
            set actual_freq [uvhs_query_clock_frequency $clock]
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
    set clock_names [uvhs_query_clock_names]
    if {$clock ni $clock_names} {
        error "unknown capture clock '$clock'; available clocks: $clock_names"
    }
    set cur_freqs {}
    foreach cname $clock_names {
        dict set cur_freqs $cname [uvhs_query_clock_frequency $cname]
    }
    set fpga_parent_counts [uvhs_capture_station_parent_counts $clock_names]
    dict for {fpga inner} $fpga_parent_counts {
        dict for {parent _} $inner {
            if {![dict exists $cur_freqs $parent]} {
                dict set cur_freqs $parent [uvhs_parent_clock_frequency $parent]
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

    set db_path [expr {[info exists ::uvhs_db_path] ? $::uvhs_db_path : ""}]
    set use_defaults [expr {
        [info exists ::uvhs_has_default_clocks] ? $::uvhs_has_default_clocks : 1
    }]
    set has_tmclk [dict exists $cur_freqs clk8_p]
    set tmclk_cap ""
    set cpu_changed [expr {[dict get $target_freqs clk5_p] != [dict get $cur_freqs clk5_p]}]
    set tmclk_changed [expr {$has_tmclk && [dict get $target_freqs clk8_p] != [dict get $cur_freqs clk8_p]}]
    if {$has_tmclk && ($cpu_changed || $tmclk_changed)} {
        if {$tmclk_changed} {
            set tmclk_cap [dict get $target_freqs clk8_p]
        }
        lassign [uvhs_plan_cpu_tmclk_pair \
            [dict get $target_freqs clk5_p] $db_path $use_defaults $tmclk_cap] \
            planned_cpu planned_tmclk _
        dict set target_freqs clk5_p $planned_cpu
        dict set target_freqs clk8_p $planned_tmclk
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
    if {$has_tmclk && ([dict exists $changed_targets clk5_p] || [dict exists $changed_targets clk8_p])} {
        dict set saved_originals clk5_p [dict get $cur_freqs clk5_p]
        dict set saved_originals clk8_p [dict get $cur_freqs clk8_p]
    }

    set ::uvhs_ila_clock $clock
    set ::uvhs_ila_original_clocks $saved_originals
    set ::uvhs_ila_adjusted_clock [expr {[dict size $changed_targets] > 0}]

    puts "INFO: UHD capture stations per FPGA/parent: $fpga_parent_counts"
    if {$::uvhs_ila_adjusted_clock} {
        puts "INFO: UHD capture clock throttling plan: $changed_targets"
        uvhs_apply_live_clocks $changed_targets $db_path $use_defaults $tmclk_cap
        dict for {fpga inner} $fpga_parent_counts {
            set actual_bps 0
            dict for {parent cnt} $inner {
                set actual_freq [uvhs_parent_clock_frequency $parent]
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
    return [uvhs_query_clock_frequency $clock]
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
        set capture_frequency [uvhs_prepare_ila_clock $clock]
        set gated_clocks [uvhs_query_gated_clocks]
        puts "INFO: gated capture clocks from query -capture: $gated_clocks"
        foreach gated_clock $gated_clocks {
            set gated_frequency [uvhs_gated_clock_frequency $gated_clock]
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
            if {[llength $args] != 4} { error "write_flash expects 3 arguments" }
            uvhs_hold_cpu_for_memory
            uvhs_write_flash_gbus {*}[lrange $args 1 3]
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

    if {[info exists ::env(UVHS_DB_PATH)] && $::env(UVHS_DB_PATH) ne ""} {
        set db_path $::env(UVHS_DB_PATH)
    } else {
        set db_path [file normalize [file join [pwd] .. hw.dat]]
    }
    puts "INFO: loading runtime database $db_path"
    set ::uvhs_db_path $db_path
    load_db -db $db_path

    config -connector
    query -connector -type fmc
    query -voltage

    # A release database can lack sign-off defaults. In that case the replay
    # clock values already stored in the database remain active.
    set has_default_clocks 1
    if {[catch {query -clock -default} clock_error]} {
        set has_default_clocks 0
        puts "WARN: retaining database replay clocks: $clock_error"
    } else {
        config -clock -default
    }
    set ::uvhs_has_default_clocks $has_default_clocks
    # Keep clk5_p (and llc_clk_p when present) at the system sign-off
    # frequencies committed in this runtime DB (or replay values when defaults
    # are unavailable), and retain the DB's async-LLC mode for the session.
    set init_clock_names [uvhs_query_clock_names]
    set ::uvhs_is_async_llc [uvhs_is_async_llc_db $db_path $init_clock_names]
    config -clock -name clk6_p -frequency 50000000
    set signoff_cpu_frequency [uvhs_resolve_clock_frequency clk5_p $has_default_clocks]
    if {$::uvhs_is_async_llc} {
        set signoff_llc_frequency [uvhs_resolve_clock_frequency llc_clk_p $has_default_clocks]
        puts [format "INFO: setting llc_clk_p to %d Hz" $signoff_llc_frequency]
        config -clock -name llc_clk_p -frequency $signoff_llc_frequency
    }
    if {[uvhs_clock_exists clk8_p]} {
        set ::uvhs_signoff_tmclk_frequency \
            [uvhs_resolve_clock_frequency clk8_p $has_default_clocks]
        lassign [uvhs_plan_cpu_tmclk_pair $signoff_cpu_frequency $db_path $has_default_clocks] \
            init_cpu_frequency init_tmclk_frequency init_ratio
        config -clock -name clk5_p -frequency $init_cpu_frequency
        puts [format "INFO: setting clk8_p to %d Hz from clk5_p %d Hz at %d:1" \
            $init_tmclk_frequency $init_cpu_frequency $init_ratio]
        config -clock -name clk8_p -frequency $init_tmclk_frequency
        config -clock -commit
        uvhs_verify_cpu_tmclk_pair $db_path $has_default_clocks $init_tmclk_frequency
    } elseif {$::uvhs_is_async_llc} {
        error "clk8_p is required in async-LLC mode"
    } else {
        puts "INFO: clk8_p is not present in this runtime DB; skipping TMCLK scaling"
        config -clock -name clk5_p -frequency $signoff_cpu_frequency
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
