# Each entry point declares its required options and optional defaults.
proc dfx_parse {required {defaults {}}} {
    global argv dfx
    if {[llength $argv] % 2 != 0} {error "Expected --key value pairs, got: $argv"}
    array set dfx {threads 8}
    array set dfx $defaults
    foreach {flag value} $argv {
        set key [string range $flag 2 end]
        if {![string match --* $flag] || ($key ni $required && ![info exists dfx($key)])} {
            error "Unknown DFX option: $flag"
        }
        if {$value eq ""} {error "Missing value for $flag"}
        switch -glob -- $key {
            extra-rtl {lappend dfx($key) [file normalize $value]}
            *-dir - *-dcp - out-prefix - filelist {set dfx($key) [file normalize $value]}
            default {set dfx($key) $value}
        }
    }
    foreach key $required {
        if {![info exists dfx($key)]} {error "Missing --$key"}
    }
    set_param general.maxThreads $dfx(threads)
    set_param tcl.collectionResultDisplayLimit 0
    if {[info exists dfx(out-dir)]} {
        file mkdir $dfx(out-dir)
        cd $dfx(out-dir)
    }
}

proc dfx_reset_outputs {out alias} {
    file delete -force $out/bitstream $out/bitstream.staging $out/$alias
}

proc dfx_read {path} {
    set f [open $path r]
    set text [read $f]
    close $f
    return [string trim $text]
}

# CPU time includes worker threads; VmHWM is the process high-water mark.
set dfx_ticks [exec getconf CLK_TCK]
proc dfx_cpu {} {
    set stat [dfx_read /proc/self/stat]
    return [expr {double([lindex $stat 13] + [lindex $stat 14]) / $::dfx_ticks}]
}

proc dfx_stage {label body} {
    set start [clock milliseconds]
    set cpu [dfx_cpu]
    uplevel 1 $body
    set wall [expr {([clock milliseconds] - $start) / 1000.0}]
    regexp {VmHWM:\s+(\d+) kB} [dfx_read /proc/self/status] -> peak
    puts [format {DFX_STAGE %s wall_s=%.3f cpu_s=%.2f peak_MiB=%.3f} \
        $label $wall [expr {[dfx_cpu] - $cpu}] [expr {$peak / 1024.0}]]
    flush stdout
}

proc dfx_ref_filter {ref} {
    return "REF_NAME == $ref || ORIG_REF_NAME == $ref || REF_NAME == ${ref}_bb || ORIG_REF_NAME == ${ref}_bb"
}

proc dfx_find_rp_cell {ref path} {
    if {$path ne ""} {
        set cells [get_cells -quiet $path]
    } else {
        set cells [get_cells -quiet -hier -filter [dfx_ref_filter $ref]]
        if {[llength $cells] != 1} {
            set cells [get_cells -quiet -hier -filter {HD.RECONFIGURABLE == 1}]
        }
    }
    if {[llength $cells] != 1} {error "Expected one RP for $ref $path, got: $cells"}
    return [get_property NAME $cells]
}

proc dfx_check_drc {report args} {
    report_drc {*}$args -file $report
    set bad [get_drc_violations -quiet -filter {SEVERITY == Error || SEVERITY == "Critical Warning"}]
    if {[llength $bad]} {error "DRC failed: $bad (see $report)"}
}

proc dfx_check_route {out} {
    report_route_status -file $out/route.rpt
    set text [dfx_read $out/route.rpt]
    if {![regexp {# of routable nets\.+\s*:\s*([\d,]+)} $text -> total] ||
        ![regexp {# of fully routed nets\.+\s*:\s*([\d,]+)} $text -> routed] ||
        ![regexp {# of nets with routing errors\.+\s*:\s*([\d,]+)} $text -> errors]} {
        error "Missing route counts (see $out/route.rpt)"
    }
    set total [string map {, ""} $total]
    set routed [string map {, ""} $routed]
    set errors [string map {, ""} $errors]
    if {$total == 0 || $routed != $total || $errors != 0} {
        error "Incomplete or invalid routing (see $out/route.rpt)"
    }
    puts "DFX_ROUTE routed=$routed unrouted=0 errors=0"
    report_timing_summary -max_paths 20 -file $out/timing.rpt
    if {[llength [get_timing_paths -delay_type min -max_paths 1 -slack_lesser_than 0]]} {
        error "Residual hold violations (see $out/timing.rpt)"
    }
}

# The child checkpoints already carry the static constraints and UVHS fixes.
proc dfx_implement {out {parent 0} {balanced 0}} {
    set_param route.enableGlobalHoldIter true
    set_param route.enableHFR 1
    dfx_stage opt {
        opt_design -retarget -propconst -sweep -bufg_opt -shift_register_opt \
            -muxf_remap -carry_remap -hier_fanout_limit 512
    }
    if {$parent} {
        uplevel #0 {
            source $FILE_DIR/after_opt.tcl
            uvPnR::fix_BUFG_insert_issue
            if {$en_HFN_fix} {
                uvPnR::fix_HFNs_issue 3 $threshold_HFN_REPL_preplace $filter_HFN_REPL_preplace
            }
            uvPnR::fix_BUFG_to_BUFGCTRL_issue
            runDlpStage
        }
    }
    if {$parent && $balanced} {
        dfx_stage place {
            place_design -directive Explore -net_delay_weight low \
                -subdirective {Floorplan.BalancedSLR.high}
        }
    } else {
        dfx_stage place {place_design -directive Explore -net_delay_weight low}
    }
    if {$parent && $::en_HFN_fix} {
        uvPnR::fix_HFNs_issue 4 $::threshold_HFN_REPL_postplace $::filter_HFN_REPL_postplace
    }
    dfx_stage phys_opt {phys_opt_design}
    if {$parent} {uplevel #0 {source $FILE_DIR/after_placed_phys.tcl}}
    dfx_stage route {route_design -directive Explore -timing_summary}
    if {[llength [get_timing_paths -delay_type min -max_paths 1 -slack_lesser_than 0]]} {
        dfx_stage hold_fix {
            phys_opt_design -hold_fix
            route_design -preserve
        }
    }
    dfx_check_route $out
}

proc dfx_write_v1_outputs {alias {publish 1}} {
    global dfx
    set out $dfx(out-dir)
    set bit $out/bitstream
    set stage $out/bitstream.staging
    file mkdir $stage
    dfx_stage checkpoint {
        write_checkpoint -force $stage/pnr_routed.dcp
        if {[catch {file link -hard $out/$alias $stage/pnr_routed.dcp}]} {
            file copy $stage/pnr_routed.dcp $out/$alias
        }
    }
    if {!$dfx(skip-bitstream)} {dfx_write_v1_image $out $stage}
    if {$publish} {file rename $stage $bit}
}

proc dfx_write_v1_image {out stage} {
    global dfx
    dfx_stage bit_drc {dfx_check_drc $out/bitstream_checks.rpt -ruledecks bitstream_checks}
    dfx_stage image {write_device_image -force -no_partial_pdifile -logic_location_file $stage/pnr.pdi}
    dfx_stage compress {exec gzip -f $stage/pnr.ll}
    dfx_stage rtdb {
        # Parent setup may have already loaded the UVHS runtime helpers.
        if {![llength [info commands ::preRuntimedb::dump_io]]} {
            set tbc_dirs [glob -nocomplain $::env(UV_ROOT)/lib/tcltk[info tclversion]*/lib/tbcload*]
            if {![llength $tbc_dirs]} {
                set tbc_dirs [lsort -decreasing [glob $::env(UV_ROOT)/lib/tcltk*/lib/tbcload*]]
            }
            lappend ::auto_path {*}$tbc_dirs
            package require tbcload
            set tbc $dfx(slot-dir)/pnr_tbc/pregenRtdb.tbc
            if {![file exists $tbc]} {set tbc $dfx(slot-dir)/../../Script/pnr_tbc/pregenRtdb.tbc}
            uplevel #0 [list source $tbc]
        }
        preRuntimedb::dump_io $stage/pnr_io.txt
        preRuntimedb::dump_coord $stage/pnr.loc
    }
    foreach name {pnr.pdi pnr.ll.gz pnr_io.txt pnr.loc} {
        if {![file size $stage/$name]} {error "Empty $stage/$name"}
    }
}

proc dfx_child_finalize {} {
    global dfx
    set out $dfx(out-dir)
    dfx_write_v1_outputs child_routed.dcp 0
    # Avoid keeping three full designs resident during verification.
    close_design
    if {$dfx(pr-verify) && [catch {
        dfx_stage verify {
            pr_verify -full_check $dfx(parent-dir)/parent_routed.dcp $out/child_routed.dcp
        }
    } err opts]} {
        file delete -force $out/bitstream.staging $out/child_routed.dcp
        return -options $opts $err
    }
    file rename $out/bitstream.staging $out/bitstream
}
