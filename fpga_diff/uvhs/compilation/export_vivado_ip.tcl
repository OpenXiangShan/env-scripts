################################################################################
# Export Vivado IP/BD checkpoints for UVHS blackbox import.
################################################################################

source [file join [file dirname [file normalize [info script]]] flow_common.tcl]

set origin_dir "."
set out_dir "./uvhs_ip"
set force 0
set jobs 8
set core_dir ""
set hostif "XDMA"
set platform "VU19P"
set no_diff [expr {[info exists ::env(NO_DIFF)] && $::env(NO_DIFF) eq "1" ? 1 : 0}]

proc print_help {} {
    puts "Usage:"
    puts "  vivado -mode batch -source uvhs/compilation/export_vivado_ip.tcl -tclargs \\"
    puts "    --origin_dir <fpga_diff> --out_dir <uvhs_work_dir> \[--core_dir <dir>\] \[--hostif XDMA|GBUS\] \[--platform VU19P|VP1902\] \[--no_diff 0|1\] \[--force\] \[--jobs N\]"
    exit 0
}

for {set i 0} {$i < $::argc} {incr i} {
    set option [lindex $::argv $i]
    switch -- $option {
        "--origin_dir"     { incr i; set origin_dir [lindex $::argv $i] }
        "--out_dir"        { incr i; set out_dir [lindex $::argv $i] }
        "--core_dir"       { incr i; set core_dir [lindex $::argv $i] }
        "--hostif"         { incr i; set hostif [string toupper [lindex $::argv $i]] }
        "--platform"       { incr i; set platform [string toupper [lindex $::argv $i]] }
        "--no_diff"        { incr i; set no_diff [lindex $::argv $i] }
        "--force"          { set force 1 }
        "--jobs"           { incr i; set jobs [lindex $::argv $i] }
        "--help"           { print_help }
        default {
            puts "ERROR: unknown option $option"
            print_help
        }
    }
}
if {$hostif ni {XDMA GBUS}} {
    error "unsupported DiffTest host interface: $hostif"
}
if {$no_diff ni {0 1}} {
    error "unsupported --no_diff value: $no_diff"
}
if {$platform ni {VU19P VP1902}} {
    error "unsupported UVHS platform: $platform"
}
if {$platform eq "VP1902" && $no_diff == 0 && $hostif eq "XDMA"} {
    error "UVHS_PLATFORM=VP1902 does not support DIFFTEST_HOSTIF=XDMA; use DIFFTEST_HOSTIF=GBUS or NO_DIFF=1"
}
set axi_bridge_hostif [expr {$no_diff == 1 ? "XDMA" : $hostif}]
uvhs::source_platform board.tcl $platform
set fpga_part [uvhs::board::part]

set origin_dir [file normalize $origin_dir]
set out_dir [file normalize $out_dir]
if {$core_dir ne ""} {
    set core_dir [file normalize $core_dir]
}
set export_project_dir [file join $out_dir vivado_ip_export]
set export_project [file join $export_project_dir vivado_ip_export.xpr]

set ::vivado_version [version -short]
set ::core_dir $core_dir
set ::env(UVHS_FLOW) 1
set ::env(DIFFTEST_HOSTIF) $axi_bridge_hostif
set ::env(NO_DIFF) $no_diff

if {$force && [file exists $export_project_dir]} {
    file delete -force $export_project_dir
}

file mkdir $out_dir
file mkdir [file join $out_dir rtl soc]
file mkdir [file join $out_dir rtl device pcie]
file mkdir $export_project_dir

if {[file exists $export_project]} {
    open_project $export_project
    set current_part [get_property PART [current_project]]
    if {$current_part ne $fpga_part} {
        error "existing export project part '$current_part' does not match requested '$fpga_part'; rerun with UVHS_EXPORT_IP_FORCE=1"
    }
} else {
    create_project vivado_ip_export $export_project_dir -part $fpga_part
    set_property target_language Verilog [current_project]
    set_property simulator_language Mixed [current_project]
}

proc add_core_generated_headers {core_dir} {
    if {$core_dir eq "" || ![file isdirectory $core_dir]} {
        return
    }

    set header_candidates [list \
        [file join $core_dir generated-src DifftestMacros.svh] \
        [file join $core_dir rtl DifftestMacros.svh] \
    ]
    foreach hdr $header_candidates {
        if {![file exists $hdr]} {
            continue
        }
        set hdr [file normalize $hdr]
        if {[llength [get_files -quiet $hdr]] == 0} {
            add_files -norecurse $hdr
        }
        set hdr_file [get_files -quiet $hdr]
        if {[llength $hdr_file] > 0} {
            set_property file_type {Verilog Header} $hdr_file
        }
        puts "INFO: added core generated header $hdr"
        return
    }
    puts "WARNING: DifftestMacros.svh not found under core_dir $core_dir"
}

add_core_generated_headers $core_dir

proc source_ip_tcl {script} {
    if {![file exists $script]} {
        error "missing IP script $script"
    }
    puts "INFO: source $script"
    uplevel #0 [list source $script]
}

proc run_synthesis {run_name jobs} {
    set run [get_runs -quiet $run_name]
    if {[llength $run] == 0} {
        error "run $run_name not found"
    }

    reset_run $run
    clear_auto_incremental_imports $run_name
    launch_runs $run -jobs $jobs
    wait_on_run $run

    set status [get_property STATUS $run]
    puts "INFO: $run_name status: $status"
    if {![string match "*Complete*" $status] && ![string match "*cached IP results*" $status]} {
        error "$run_name did not complete: $status"
    }
    return $run
}

proc is_valid_dcp_file {path} {
    if {![file isfile $path] || [file size $path] < 4} { return 0 }
    set fd [open $path rb]
    binary scan [read $fd 4] H* magic
    close $fd
    return [expr {$magic eq "504b0304"}]
}

proc is_valid_stub_file {path} {
    return [expr {[file isfile $path] && [file size $path] > 0}]
}

proc reuse_cached_ip {force dcp stub} {
    if {$force} { return 0 }
    if {[is_valid_dcp_file $dcp] && [is_valid_stub_file $stub]} {
        puts "INFO: reuse existing $dcp"
        return 1
    }
    if {[file exists $dcp] || [file exists $stub]} {
        puts "WARNING: regenerating invalid or incomplete cached IP: $dcp $stub"
        file delete -force $dcp $stub
    }
    return 0
}

proc run_and_copy_dcp {run_name out_file stub jobs force} {
    if {[reuse_cached_ip $force $out_file $stub]} { return }

    set run [run_synthesis $run_name $jobs]

    set run_dir [get_property DIRECTORY $run]
    set dcps [glob -nocomplain [file join $run_dir *.dcp]]
    if {[llength $dcps] == 0} {
        error "no DCP generated in $run_dir"
    }

    file mkdir [file dirname $out_file]
    file copy -force [lindex $dcps 0] $out_file
    puts "INFO: exported $out_file"
}

proc run_and_write_opened_dcp {run_name out_file jobs} {
    run_synthesis $run_name $jobs

    catch {close_design}
    open_run $run_name
    file mkdir [file dirname $out_file]
    write_checkpoint -force $out_file
    puts "INFO: exported stitched checkpoint $out_file"
}

proc copy_generated_stub {kind name} {
    global export_project_dir out_dir

    if {$kind eq "xci"} {
        set candidates [concat \
            [glob -nocomplain [file join $export_project_dir *.srcs sources_1 ip $name ${name}_stub.v]] \
            [glob -nocomplain [file join $export_project_dir *.gen sources_1 ip $name ${name}_stub.v]]]
    } else {
        set candidates [glob -nocomplain [file join $export_project_dir *.gen sources_1 bd $name ${name}_bmstub.v]]
    }
    if {[llength $candidates] != 1} {
        error "cannot find generated $kind stub for $name"
    }

    set stub [file join $out_dir rtl stubs ${name}.v]
    file mkdir [file dirname $stub]
    file copy -force [lindex $candidates 0] $stub
    puts "INFO: exported generated stub $stub"
}

proc clear_auto_incremental_imports {run_name} {
    global export_project_dir

    set run [get_runs -quiet $run_name]
    if {[llength $run] > 0} {
        set props [list_property $run]
        foreach {prop value} {
            AUTO_INCREMENTAL_CHECKPOINT 0
            INCREMENTAL_CHECKPOINT {}
            STEPS.SYNTH_DESIGN.ARGS.INCREMENTAL_MODE off
        } {
            if {[lsearch -exact $props $prop] >= 0} {
                set rc [catch {set_property $prop $value $run} err]
                if {$rc == 0} {
                    puts "INFO: cleared auto-incremental property $prop on run $run_name"
                } else {
                    puts "WARNING: failed to clear auto-incremental property $prop on run $run_name: $err"
                }
            }
        }
    }

    foreach imports_dir [glob -nocomplain [file join $export_project_dir *.srcs utils_1 imports $run_name]] {
        file delete -force $imports_dir
        puts "INFO: removed stale auto-incremental checkpoint imports for $run_name: $imports_dir"
    }
}

proc verify_checkpoint {label dcp stub} {
    if {![is_valid_dcp_file $dcp]} { error "$label exported invalid checkpoint: $dcp" }
    if {![is_valid_stub_file $stub]} { error "$label exported missing or empty stub: $stub" }
    open_checkpoint $dcp
    set cell_count [llength [get_cells -hier -quiet]]
    if {$cell_count == 0} {
        close_design
        error "$label synthesized to an empty design"
    }
    set blackbox_cells [get_cells -hier -quiet -filter {IS_BLACKBOX == 1}]
    set blackbox_names [list]
    if {[llength $blackbox_cells] > 0} {
        set blackbox_names [get_property NAME $blackbox_cells]
    }
    close_design
    set unexpected_blackboxes [list]
    foreach blackbox $blackbox_names {
        if {$blackbox eq "dbg_hub"} {
            puts "INFO: $label keeps Vivado debug hub blackbox $blackbox"
        } else {
            lappend unexpected_blackboxes $blackbox
        }
    }
    if {[llength $unexpected_blackboxes] > 0} {
        error "$label still has blackbox cells after checkpoint export: $unexpected_blackboxes"
    }
}

proc launch_run_list {run_list jobs} {
    if {[llength $run_list] == 0} {
        return
    }

    foreach run $run_list {
        reset_run $run
    }
    launch_runs $run_list -jobs $jobs
    foreach run $run_list {
        wait_on_run $run
    }

    foreach run $run_list {
        set status [get_property STATUS $run]
        puts "INFO: $run status: $status"
        if {![string match "*Complete*" $status] && ![string match "*cached IP results*" $status]} {
            error "IP run $run did not complete: $status"
        }
    }
}

proc create_and_launch_bd_ip_runs {bd jobs} {
    catch {create_ip_run $bd}
    set bd_name [file rootname [file tail $bd]]
    set run_list [get_runs -quiet ${bd_name}_*_synth_1]
    launch_run_list $run_list $jobs
    return $run_list
}

proc export_xci_ip {name script out_file jobs force} {
    if {[llength [get_ips -quiet $name]] == 0} {
        source_ip_tcl $script
    }

    set ip [get_ips -quiet $name]
    if {[llength $ip] == 0} {
        error "IP $name was not created by $script"
    }

    set ip_file [get_property IP_FILE $ip]
    if {$ip_file ne ""} {
        set ip_file_obj [get_files -quiet $ip_file]
        if {[llength $ip_file_obj] > 0} {
            set_property GENERATE_SYNTH_CHECKPOINT true $ip_file_obj
        }
    }
    generate_target all $ip
    catch {create_ip_run $ip}
    set stub [file join $::out_dir rtl stubs ${name}.v]
    run_and_copy_dcp ${name}_synth_1 $out_file $stub $jobs $force
    copy_generated_stub xci $name
    verify_checkpoint "IP $name" $out_file $stub
}

proc export_bd_ip {name script out_file jobs force} {
    global out_dir

    set stub [file join $out_dir rtl stubs ${name}.v]
    if {[reuse_cached_ip $force $out_file $stub]} { return }

    if {[llength [get_files -quiet ${name}.bd]] == 0} {
        source_ip_tcl $script
    }

    set bd [get_files -quiet ${name}.bd]
    if {[llength $bd] == 0} {
        error "BD $name was not created by $script"
    }

    open_bd_design $bd
    current_bd_design $name
    validate_bd_design
    save_bd_design
    generate_target all $bd
    catch {make_wrapper -files $bd -top}
    copy_generated_stub bd $name

    # Build child IP OOC runs first, then synthesize the BD top as one
    # checkpoint.  This keeps the exported artifact as a single DCP while
    # letting Vivado handle encrypted or packaged IP internals through their
    # generated runs instead of compiling raw shared sources.
    create_and_launch_bd_ip_runs $bd $jobs
    set_property top $name [current_fileset]
    update_compile_order -fileset sources_1
    run_and_write_opened_dcp synth_1 $out_file $jobs
    verify_checkpoint "BD $name" $out_file $stub
}

proc export_rtl_ip {name rtl_file out_file force} {
    global out_dir fpga_part

    set stub [file join $out_dir rtl stubs ${name}.v]
    if {[reuse_cached_ip $force $out_file $stub]} { return }
    if {![file exists $rtl_file]} {
        error "missing RTL source for $name: $rtl_file"
    }

    catch {close_design}
    file mkdir [file dirname $out_file]
    file mkdir [file dirname $stub]
    read_verilog -sv $rtl_file
    synth_design -top $name -part $fpga_part -mode out_of_context -no_iobuf
    write_checkpoint -force $out_file
    write_verilog -force -mode synth_stub $stub
    close_design
    catch {remove_files [get_files -quiet $rtl_file]}
    puts "INFO: exported RTL OOC checkpoint $out_file and stub $stub"
    verify_checkpoint "RTL $name" $out_file $stub
}

set exports [uvhs::board::export_list $origin_dir $out_dir $no_diff $hostif]

set failed_exports [list]
foreach item $exports {
    lassign $item kind name script out_file
    puts "INFO: exporting $kind $name"
    set rc [catch {
        if {$kind eq "xci"} {
            export_xci_ip $name $script $out_file $jobs $force
        } elseif {$kind eq "rtl"} {
            export_rtl_ip $name $script $out_file $force
        } else {
            export_bd_ip $name $script $out_file $jobs $force
        }
    } err opts]
    if {$rc != 0} {
        catch {close_design}
        lappend failed_exports $name
        puts "ERROR: failed to export $name"
        puts "ERROR: $err"
    }
}

if {[llength $failed_exports] > 0} {
    error "Vivado IP/BD DCP export failed for: $failed_exports"
}

close_project
puts "INFO: Vivado IP export finished."
