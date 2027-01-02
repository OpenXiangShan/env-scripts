# Finish a RapidWright-stitched UVHS slot with selective UHD/SLA probe unlock.
# Repeat --core <hierPath>[=<pblockRange>], --skip-bb <module> and --extra-tcl <file>.

set t0 [clock seconds]
proc pnr_stage {lbl} {
    global t0
    puts "RAPIDWRIGHT_PNR_STAGE $lbl wall=[expr {[clock seconds] - $t0}]s"
    flush stdout
}

set file_dir ""
set stitched_dcp ""
set run_dir ""
set top_mod ""
set current_fpga ""
set part "xcvu19p-fsva3824-2-e"
set core_insts {}
array set core_pblocks {}
set skip_bb_mods {}
set extra_tcls {}
set contain_routing 0
set holdfix_iters 3
set skip_bitstream 0
set threads 8

foreach {opt value} $argv {
    if {$value eq ""} { error "Missing value for $opt" }
    switch -- $opt {
        --file-dir        { set file_dir [file normalize $value] }
        --stitched-dcp    { set stitched_dcp [file normalize $value] }
        --run-dir         { set run_dir [file normalize $value] }
        --top             { set top_mod $value }
        --fpga            { set current_fpga $value }
        --part            { set part $value }
        --core {
            if {![regexp {^([^=]+)(?:=(.*))?$} $value -> inst rng]} {
                error "Invalid --core specification: $value"
            }
            lappend core_insts $inst
            set core_pblocks($inst) $rng
        }
        --skip-bb         { lappend skip_bb_mods $value }
        --extra-tcl       { lappend extra_tcls [file normalize $value] }
        --contain-routing { set contain_routing $value }
        --holdfix-iters   { set holdfix_iters $value }
        --skip-bitstream  { set skip_bitstream $value }
        --threads         { set threads $value }
        default           { error "finish_slot_pnr.tcl: unknown argument '$opt'" }
    }
}

if {$file_dir eq "" || $stitched_dcp eq "" || $run_dir eq "" || $top_mod eq "" || $current_fpga eq ""} {
    error "finish_slot_pnr.tcl requires --file-dir, --stitched-dcp, --run-dir, --top, and --fpga"
}
if {[llength $core_insts] == 0} {
    error "finish_slot_pnr.tcl: requires at least one --core <hierPath>[=<pblockRange>]"
}

set_param general.maxThreads $threads
set_param route.enableGlobalHoldIter true
set_param tcl.collectionResultDisplayLimit 0

file mkdir [file join $run_dir bitstream]
cd $run_dir

# 1. Load UVHS vendor/probe IPs from before_link.tcl, omitting populated core blackboxes.
set_part $part
set is_versal [string match -nocase "versal*" [get_property -quiet ARCHITECTURE [lindex [get_parts -quiet $part] 0]]]
set platform_name [expr {$is_versal ? "V1" : "U2.2"}]
set FILE_DIR $file_dir
set bl_path [file join $file_dir before_link.tcl]
if {![file isfile $bl_path]} {
    error "UVHS before_link.tcl not found: $bl_path"
}
set bl_fh [open $bl_path r]
set bl_lines [split [read $bl_fh] "\n"]
close $bl_fh
foreach line $bl_lines {
    set ln [string trim $line]
    if {$ln eq "" || [string match "#*" $ln]} continue
    if {[string match "set ::TOP_MOD*" $ln] || [string match "set DESIGN_FILE*" $ln]} continue
    set skip 0
    foreach mod $skip_bb_mods {
        if {[string match "*${mod}.*" $ln]} {
            puts "RAPIDWRIGHT_PNR_SKIP_BB_IP $ln"
            set skip 1
            break
        }
    }
    if {$skip} continue
    puts "RAPIDWRIGHT_PNR_LOAD_IP $ln"
    eval $ln
}

read_checkpoint $stitched_dcp
link_design -part $part -top $top_mod
pnr_stage link

set non_dbghub_bb [get_cells -hier -quiet -filter {IS_BLACKBOX && !(NAME =~ */dbg_hub)}]
if {[llength $non_dbghub_bb] != 0} {
    error "Unexpected blackboxes remain after link_design: $non_dbghub_bb"
}

proc core_lock_counts {inst} {
    set cells [get_cells -quiet -hier -filter "IS_PRIMITIVE && IS_LOC_FIXED && IS_BEL_FIXED && NAME =~ ${inst}/*"]
    set nets [get_nets -quiet -hier -filter "IS_ROUTE_FIXED && NAME =~ ${inst}/*"]
    return [list [llength $cells] [llength $nets]]
}

# Ensure every imported routed core signal net is marked fixed and record baselines.
array set base_fixed_cells {}
array set base_fixed_nets {}
foreach inst $core_insts {
    set imported [get_nets -hier -quiet -filter "NAME =~ ${inst}/* && TYPE == SIGNAL && ROUTE_STATUS == ROUTED && !IS_ROUTE_FIXED"]
    if {[llength $imported] > 0} {
        set_property IS_ROUTE_FIXED TRUE $imported
    }
    lassign [core_lock_counts $inst] base_fixed_cells($inst) base_fixed_nets($inst)
    puts "CORE_LOCK imported $inst fixed_cells=$base_fixed_cells($inst) fixed_nets=$base_fixed_nets($inst)"
    if {$base_fixed_cells($inst) == 0 || $base_fixed_nets($inst) == 0} {
        error "No locked core primitives or routed nets found under $inst"
    }
}

proc check_core_locks {lbl max_net_drop} {
    global core_insts base_fixed_cells base_fixed_nets
    foreach inst $core_insts {
        lassign [core_lock_counts $inst] fc fn
        puts "CORE_LOCK $lbl $inst fixed_cells=$fc/$base_fixed_cells($inst) fixed_nets=$fn/$base_fixed_nets($inst)"
        if {$fc < $base_fixed_cells($inst)} {
            error "Core placement locks dropped on $inst at $lbl: $fc < $base_fixed_cells($inst)"
        }
        if {$fn < [expr {$base_fixed_nets($inst) - $max_net_drop}]} {
            error "Core routing locks dropped beyond budget on $inst at $lbl: $fn < $base_fixed_nets($inst) - $max_net_drop"
        }
    }
}

# 2. Apply UVHS after_link (wires UHD/SLA probes via uv_conn_probe_ip.tcl), preOpt, and user hooks.
set compile_mode performance
foreach var {hw_ip_underclocked_ratio hw_ip_gty_lvds_underclocked_ratio hw_ip_h1_gty_underclocked_ratio} {
    set $var 2
}
foreach var {gt_pblock_extend enable_dlp_dlt dlp_ffvd_eco_flow en_dlp_flow en_dlp_consistency_check
             skip_load_dlp_cstr is_ffvd_precompile dlt_only_flow enable_dlt pblock_merge_mode} {
    set $var 0
}
set dlp_ffvd_one_pass_flow 1
set isConstraintPblockHard 1
set EMU_FV_MODE FVD_OFF
set TOP_MOD $top_mod
set curr_module pnr
set bitstream_dir bitstream

source [file join $file_dir after_link.tcl]
if {[file isfile [file join $file_dir user_pre_opt.tcl]]} {
    source [file join $file_dir user_pre_opt.tcl]
}
foreach hook $extra_tcls {
    if {![file isfile $hook]} {
        error "Extra Tcl hook not found: $hook"
    }
    source $hook
}
if {[llength [info procs ::UV_TIMER_NS::uvRestoreTimingSetting]]} {
    ::UV_TIMER_NS::uvRestoreTimingSetting
    puts "RAPIDWRIGHT_PNR_TIMING_RESTORED"
}

# Collect unique core-internal signal nets tapped by UVHS UHD/SLA probe injection.
set raw_probe_nets {}
if {[info exists ::uv_uhd_bbox::l_nets]} {
    set raw_probe_nets [lsort -unique $::uv_uhd_bbox::l_nets]
}
set core_probe_nets {}
foreach pn $raw_probe_nets {
    set nobj [get_nets -quiet $pn]
    if {[llength $nobj] == 0} {
        error "Probed net missing after after_link.tcl: $pn"
    }
    set top_n [get_nets -top_net_of_hierarchical_group -quiet $nobj]
    if {[llength $top_n]} { set nobj $top_n }
    if {[get_property -quiet TYPE $nobj] eq "SIGNAL"} {
        set nname [get_property NAME $nobj]
        foreach inst $core_insts {
            if {[string first "${inst}/" $nname] == 0} {
                lappend core_probe_nets $nname
                break
            }
        }
    }
}
set core_probe_nets [lsort -unique $core_probe_nets]
set pf [open probed_core_nets.txt w]
foreach nm $core_probe_nets { puts $pf $nm }
close $pf
puts "RAPIDWRIGHT_PNR_PROBED_SIGNAL_NETS count=[llength $core_probe_nets]"

# 3. Lock every core instance and its Pblock; selectively unlock ONLY tapped probe nets.
set pb_idx 0
foreach inst $core_insts {
    set obj [get_cells $inst]
    if {$core_pblocks($inst) ne ""} {
        set pb [create_pblock "core_box_${pb_idx}"]
        incr pb_idx
        foreach rng [split $core_pblocks($inst) ","] {
            resize_pblock $pb -add $rng
        }
        add_cells_to_pblock $pb $obj
        set_property IS_SOFT FALSE $pb
        set_property EXCLUDE_PLACEMENT TRUE $pb
        set_property CONTAIN_ROUTING [expr {$contain_routing ? "TRUE" : "FALSE"}] $pb
    }
    set_property DONT_TOUCH TRUE $obj
    set_property DONT_TOUCH TRUE [get_cells -hier -quiet -filter "IS_PRIMITIVE && IS_LOC_FIXED && NAME =~ ${inst}/*"]
    lock_design -level routing $obj
}

proc unlock_routes {nets} {
    set_property IS_ROUTE_FIXED FALSE $nets
    if {[catch {set_property FIXED_ROUTE {} $nets} reason]} {
        puts "WARNING: could not clear FIXED_ROUTE after unlocking: $reason"
    }
}

set probe_budget [llength $core_probe_nets]
if {$probe_budget > 0} {
    set pnet_objs [get_nets -quiet $core_probe_nets]
    unlock_routes $pnet_objs
    puts "RAPIDWRIGHT_PNR_PROBE_UNLOCK count=[llength $pnet_objs]"
}
check_core_locks locked $probe_budget
pnr_stage constrained

# 4. Optimize, place, and route the shell while keeping core placement/routing locked.
opt_design -retarget -propconst -sweep -bufg_opt -shift_register_opt -muxf_remap -carry_remap -hier_fanout_limit 512
pnr_stage opt
set postopt_bb [get_cells -hier -quiet -filter {IS_BLACKBOX}]
if {[llength $postopt_bb] != 0} {
    error "Blackboxes remain after opt_design: $postopt_bb"
}
check_core_locks postopt $probe_budget

if {[file isfile [file join $file_dir list_before_place.tcl]]} {
    source [file join $file_dir list_before_place.tcl]
}
pnr_stage preplace

if {$is_versal} {
    place_design -directive Explore -net_delay_weight low -subdirective {Floorplan.BalancedSLR.high}
} else {
    place_design -directive SSI_BalanceSLRs
}
pnr_stage place
if {[file isfile [file join $file_dir after_placed_phys.tcl]]} {
    source [file join $file_dir after_placed_phys.tcl]
}
check_core_locks postplace $probe_budget

if {[llength [get_timing_paths -delay_type min -max_paths 1 -slack_lesser_than 0]] > 0} {
    phys_opt_design -hold_fix
}
phys_opt_design -directive Explore
pnr_stage physopt
write_checkpoint -force shell_placed.dcp

if {[catch {route_design -directive AlternateCLBRouting -tns_cleanup} why]} {
    report_route_status -file failed_route.rpt
    error $why
}
pnr_stage route
check_core_locks postroute $probe_budget

# 5. Bounded selective hold-fix safety valve (avoids OOC recompilation on boundary skew).
set unlocked_all $core_probe_nets
set init_hfail [get_timing_paths -delay_type min -max_paths 200 -nworst 1 -slack_lesser_than 0 -sort_by slack]
puts "INITIAL_HOLD_CHECK failing_paths=[llength $init_hfail]"
if {[llength $init_hfail] > 0 && $holdfix_iters > 0} {
    report_timing -delay_type min -max_paths 50 -nworst 1 -slack_lesser_than 0 -sort_by slack -file hold_before_fix.rpt
    for {set iter 1} {$iter <= $holdfix_iters} {incr iter} {
        set fpaths [get_timing_paths -delay_type min -max_paths 200 -nworst 1 -slack_lesser_than 0 -sort_by slack]
        if {[llength $fpaths] == 0} break
        if {$iter == 1} {
            array unset seen
            set iter_nets {}
            foreach p $fpaths {
                set dp_out_pins [get_pins -quiet -of_objects $p -filter {DIRECTION == OUT && !IS_CLOCK}]
                foreach n [get_nets -quiet -of_objects $dp_out_pins -filter {TYPE == SIGNAL}] {
                    set nname [get_property NAME $n]
                    if {[info exists seen($nname)] || [llength [get_pips -quiet -of_objects $n]] == 0} continue
                    set seen($nname) 1
                    lappend iter_nets $n
                    lappend unlocked_all $nname
                }
            }
            if {[llength $iter_nets] == 0} break
            unlock_routes $iter_nets
            route_design -unroute -nets $iter_nets
            route_design -preserve
        } else {
            set fixed_any 0
            foreach p $fpaths {
                set sl [get_property SLACK $p]
                set ep [get_property ENDPOINT_PIN $p]
                set target_pin $ep
                set ep_net [get_nets -quiet -of_objects [get_pins $ep]]
                if {[llength [get_pips -quiet -of_objects $ep_net]] == 0} {
                    foreach cand [get_pins -quiet -of_objects $p -filter {DIRECTION == IN && !IS_CLOCK}] {
                        if {[llength [get_pips -quiet -of_objects [get_nets -quiet -of_objects $cand]]] > 0} {
                            set target_pin $cand
                            break
                        }
                    }
                }
                set target_net [get_nets -quiet -of_objects [get_pins $target_pin]]
                if {[llength $target_net] && [llength [get_pips -quiet -of_objects $target_net]] > 0} {
                    lappend unlocked_all [get_property NAME $target_net]
                    unlock_routes $target_net
                    route_design -unroute -pins [get_pins $target_pin]
                    set cur_dp [get_property DATAPATH_DELAY $p]
                    set need_ps [expr {int(ceil(($cur_dp - $sl + 0.120) * 1000.0))}]
                    route_design -pins [get_pins $target_pin] -min_delay $need_ps
                    incr fixed_any
                }
            }
            if {$fixed_any == 0} break
            route_design -preserve
        }
        pnr_stage "holdfix_iter${iter}"
    }
}
set unlocked_all [lsort -unique $unlocked_all]
if {[llength $unlocked_all] > 0} {
    set_property IS_ROUTE_FIXED TRUE [get_nets -quiet $unlocked_all]
}

set uf [open unlocked_nets.txt w]
foreach nm $unlocked_all { puts $uf $nm }
close $uf

# 6. Reports, checkpoint, bitstream, UVHS runtime DB dumps, and EDIF for PostRouteAudit.
check_core_locks final [llength $unlocked_all]
report_route_status -file route.rpt
report_timing_summary -max_paths 20 -file timing.rpt
report_bus_skew -file skew.rpt
report_utilization -packthru -file util.rpt

set sfail [get_timing_paths -delay_type max -max_paths 100 -nworst 1 -slack_lesser_than 0 -sort_by slack]
set hfail [get_timing_paths -delay_type min -max_paths 100 -nworst 1 -slack_lesser_than 0 -sort_by slack]
set worst_s [get_timing_paths -delay_type max -max_paths 1 -sort_by slack]
set worst_h [get_timing_paths -delay_type min -max_paths 1 -sort_by slack]
set wns [expr {[llength $worst_s] ? [get_property SLACK [lindex $worst_s 0]] : "N/A"}]
set whs [expr {[llength $worst_h] ? [get_property SLACK [lindex $worst_h 0]] : "N/A"}]
puts "RAPIDWRIGHT_PNR_TIMING fpga=$current_fpga WNS=$wns WHS=$whs setup_fail=[llength $sfail] hold_fail=[llength $hfail] probed=[llength $core_probe_nets] total_unlocked=[llength $unlocked_all]"

# Invalidate stale bitstream-derived outputs before saving the new routed checkpoint.
file delete -force bitstream/pnr.bit bitstream/pnr.bin bitstream/pnr.ll bitstream/pnr.loc bitstream/pnr_io.txt
file delete -force bitstream/pnr.pdi bitstream/pnr.ll.gz bitstream/pnr.bif \
    {*}[glob -nocomplain bitstream/pnr_*.rcdo bitstream/pnr_*.rnpi bitstream/pnr_*_sync_offsets.txt]

write_checkpoint -force bitstream/pnr_routed.dcp
write_edif -force bitstream/pnr_routed.edf
pnr_stage checkpoint

if {[llength $hfail] > 0} {
    report_timing -delay_type min -max_paths 50 -nworst 1 -slack_lesser_than 0 -sort_by slack -file hold_after_fix.rpt
    error "Residual hold violations remain on $current_fpga: count=[llength $hfail] WHS=$whs"
}

if {!$skip_bitstream} {
    if {$is_versal} {
        report_drc -ruledecks bitstream_checks -file drc.rpt
        write_device_image -force -logic_location_file bitstream/pnr.pdi
        if {![file isfile bitstream/pnr.ll]} {
            error "write_device_image did not produce bitstream/pnr.ll"
        }
        exec gzip -f bitstream/pnr.ll
        pnr_stage write_pdi
    } else {
        set_property CONFIG_MODE S_SELECTMAP [current_design]
        set_property BITSTREAM.GENERAL.FORCEALLGSCMC FALSE [current_design]
        set_property BITSTREAM.CONFIG.PERSIST YES [current_design]
        report_drc -ruledecks bitstream_checks -file drc.rpt
        write_bitstream -force -logic_location_file bitstream/pnr.bit -bin_file
        pnr_stage write_bit
    }

    set pregen_tbc [file join $file_dir vivado Script pnr_tbc pregenRtdb.tbc]
    if {[file isfile $pregen_tbc]} {
        if {![info exists ::env(UV_ROOT)] || $::env(UV_ROOT) eq ""} {
            error "UV_ROOT must be set to dump UVHS runtime coordinates via pregenRtdb.tbc"
        }
        set tbcload_dirs [glob -nocomplain [file join $::env(UV_ROOT) lib tcltk* lib tbcload*]]
        if {[llength $tbcload_dirs] == 0} {
            error "tbcload library not found under UV_ROOT=$::env(UV_ROOT)"
        }
        lappend ::auto_path [lindex $tbcload_dirs 0]
        package require tbcload
        source $pregen_tbc
        preRuntimedb::dump_io bitstream/pnr_io.txt
        preRuntimedb::dump_coord bitstream/pnr.loc
        pnr_stage dump_uvhs_rtdb
    }
}

puts "RAPIDWRIGHT_PNR_DONE fpga=$current_fpga wall=[expr {[clock seconds] - $t0}]s"
exit
