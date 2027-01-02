# Implement a RapidWright OOC core in a hard Pblock; repeat --pblock and --constraints.

set t0 [clock seconds]
proc ooc_stage {lbl} {
    global t0
    puts "OOC_STAGE $lbl wall=[expr {[clock seconds] - $t0}]s"
    flush stdout
}

set in_dcp ""
set filelist ""
set top ""
set part ""
set hold_uncertainty 0
set out_dir ""
set pblock_ranges {}
set constraint_files {}
set contain_routing 1
set allow_internal_bufg 0
set threads 8

foreach {opt value} $argv {
    if {$value eq ""} { error "Missing value for $opt" }
    switch -- $opt {
        --in-dcp              { set in_dcp [file normalize $value] }
        --filelist            { set filelist [file normalize $value] }
        --top                 { set top $value }
        --part                { set part $value }
        --hold-uncertainty    { set hold_uncertainty $value }
        --out-dir             { set out_dir [file normalize $value] }
        --pblock              { lappend pblock_ranges $value }
        --constraints         { lappend constraint_files [file normalize $value] }
        --contain-routing     { set contain_routing $value }
        --allow-internal-bufg { set allow_internal_bufg $value }
        --threads             { set threads $value }
        default               { error "ooc_core.tcl: unknown argument '$opt'" }
    }
}

if {$out_dir eq "" || [llength $pblock_ranges] == 0} {
    error "ooc_core.tcl requires --out-dir and at least one --pblock"
}
if {$in_dcp eq "" ? ($filelist eq "" || $top eq "" || $part eq "")
                  : ($filelist ne "" || $top ne "" || $part ne "")} {
    error "specify either --in-dcp or --filelist with --top and --part"
}
if {![string is double -strict $hold_uncertainty] || !($hold_uncertainty >= 0 && $hold_uncertainty < Inf)} {
    error "--hold-uncertainty must be a non-negative finite number"
}

set_param general.maxThreads $threads
set_param tcl.collectionResultDisplayLimit 0

file mkdir $out_dir
cd $out_dir

if {$in_dcp ne ""} {
    open_checkpoint $in_dcp
    ooc_stage open_checkpoint
} else {
    set_part $part
    set synth_args {}
    set inc_dirs {}
    set base [file dirname $filelist]
    set fd [open $filelist r]
    while {[gets $fd line] >= 0} {
        set line [string trim $line]
        if {$line eq "" || [string match #* $line] || [string match //* $line]} { continue }
        if {[regexp {^\+define\+(.+)$} $line -> spec]} {
            lappend synth_args -verilog_define $spec
        } elseif {[regexp {^\+incdir\+(.+)$} $line -> dir]} {
            lappend inc_dirs [file join $base $dir]
        } else {
            set src [file join $base $line]
            if {![file isfile $src]} { error "OOC source not found: $src" }
            switch -- [file extension $src] {
                .sv        { read_verilog -sv $src }
                .v         { read_verilog $src }
                .svh - .vh { read_verilog -sv $src; set_property is_global_include true [get_files $src] }
                default    { error "Unsupported OOC source: $src" }
            }
        }
    }
    close $fd
    if {[llength $inc_dirs] > 0} {
        lappend synth_args -include_dirs $inc_dirs
    }
    synth_design -mode out_of_context -no_iobuf -top $top -part $part {*}$synth_args
    ooc_stage synth_design
}
set is_versal [string match -nocase "versal*" [get_property -quiet ARCHITECTURE [get_property -quiet PART [current_design]]]]

set bad_filter {REF_NAME =~ *IBUF* || REF_NAME =~ *OBUF* || IS_BLACKBOX}
if {!$allow_internal_bufg} {
    append bad_filter { || REF_NAME =~ BUFG*}
}
if {$is_versal} {
    # Vivado 2024.2 otherwise inserts dummy PS9 cells during OOC implementation.
    set_param project.enablePSWizardInsertion 0
    append bad_filter { || REF_NAME =~ PS9* || REF_NAME =~ *ps_wizard*}
}
set bad_cells [get_cells -hier -quiet -filter $bad_filter]
if {[llength $bad_cells] > 0} {
    error "OOC boundary check failed (unexpected IO/BUFG/PS/blackbox cells): [lrange $bad_cells 0 9]"
}

set pb [create_pblock core_box]
foreach rng $pblock_ranges {
    resize_pblock $pb -add $rng
}
add_cells_to_pblock $pb -top
set_property IS_SOFT FALSE $pb
set_property EXCLUDE_PLACEMENT TRUE $pb
set_property CONTAIN_ROUTING [expr {$contain_routing ? "TRUE" : "FALSE"}] $pb

foreach cf $constraint_files {
    if {![file isfile $cf]} {
        error "OOC constraints file not found: $cf"
    }
    puts "INFO: sourcing OOC constraints $cf"
    if {[string match *.xdc $cf]} {
        read_xdc $cf
    } else {
        source $cf
    }
}

if {$hold_uncertainty > 0 && [llength [get_clocks -quiet]] > 0} {
    set_clock_uncertainty -hold $hold_uncertainty [get_clocks]
}

report_utilization -file pre_util.rpt
puts "OOC_BOUNDARY ports=[llength [get_ports]] pblock=[get_property GRID_RANGES $pb] contain_routing=$contain_routing"

foreach stage_cmd {opt_design place_design route_design} {
    set ts [clock seconds]
    puts "START $stage_cmd wall=[expr {$ts - $t0}]s"
    $stage_cmd
    puts "DONE $stage_cmd dur=[expr {[clock seconds] - $ts}]s"
}

report_route_status -file route.rpt
report_utilization -file util.rpt
report_timing -delay_type min -max_paths 20 -nworst 1 -sort_by slack -file hold_ooc.rpt
report_timing_summary -max_paths 20 -file timing.rpt

write_checkpoint -force core.dcp
write_edif -force core.edf
puts "OOC_DONE wall=[expr {[clock seconds] - $t0}]s"
exit
