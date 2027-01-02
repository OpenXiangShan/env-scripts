source [file join [file dirname [info script]] dfx_common.tcl]
dfx_parse {slot-dir rm-dcp rp-mod pblock-range out-dir part} {slr 1 rp-cell {} skip-bitstream 0}
set out $dfx(out-dir)
dfx_reset_outputs $out parent_routed.dcp
file delete -force $out/rp_cell.txt
if {![file isfile $dfx(rm-dcp)]} {error "Missing RM checkpoint: $dfx(rm-dcp)"}

# UVHS derives FILE_DIR from pwd. Keep its setup, but stop before vendor PnR.
cd $dfx(slot-dir)
file mkdir bitstream
set strategy [dfx_read strategy.tcl]
set cut [string first "\nsource compile.tcl\n" "$strategy\n"]
if {$cut < 0} {error "Missing compile.tcl boundary in strategy.tcl"}
set f [open $out/setup.tcl w]
puts $f [string range $strategy 0 $cut]
close $f
source $out/setup.tcl
set bitstream_dir $out/bitstream.staging
file mkdir $bitstream_dir
if {$current_strategy ni {uv_high_fanout_explore uv_placer_balance_slrs} || $xilinx_arch ne $dfx(part)} {
    error "Unexpected strategy or part: $current_strategy $xilinx_arch"
}
set balanced [expr {$current_strategy eq "uv_placer_balance_slrs"}]
uvPnR::setupDryRun
set_part $xilinx_arch
set_param general.maxThreads $dfx(threads)
uvPnRInDesignCheck::setup 3
uvPnR::setup_fix_HFNs_issue
set_strategy
uvPnR::apply_emulation_param

# UVHS may stage the RM by module name or by the original DCP basename.
set skip [list $dfx(rp-mod).dcp [file tail $dfx(rm-dcp)]]
set f [open $out/before_link_static.tcl w]
foreach line [split [dfx_read $FILE_DIR/before_link.tcl] \n] {
    if {[regexp {^\s*read_checkpoint\s} $line] &&
        [regexp {[^/\s{}"]+\.dcp\M} $line name] && $name in $skip} {
        puts "DFX_SKIP $line"
        continue
    }
    puts $f $line
}
close $f
dfx_stage link {
    source $out/before_link_static.tcl
    exec gzip -dc $DESIGN_FILE > $out/$::TOP_MOD.edf
    read_edif $out/$::TOP_MOD.edf
    link_design -part $dfx(part) -top $::TOP_MOD
}
set rp [dfx_find_rp_cell $dfx(rp-mod) $dfx(rp-cell)]
if {![get_property IS_BLACKBOX [get_cells $rp]]} {error "Expected an empty RP at $rp"}
set_property HD.RECONFIGURABLE true [get_cells $rp]
dfx_stage populate {
    read_checkpoint -cell $rp $dfx(rm-dcp)
    foreach cell [get_cells -hier -quiet -filter "IS_BLACKBOX && ([dfx_ref_filter $dfx(rp-mod)])"] {
        set other [get_property NAME $cell]
        if {$other ne $rp} {read_checkpoint -cell $other $dfx(rm-dcp)}
    }
}
set bb [get_cells -hier -quiet -filter {IS_BLACKBOX && NAME != dbg_hub && NAME !~ */dbg_hub}]
if {[llength $bb]} {error "Unresolved blackboxes: $bb"}

dfx_stage constraints {
    source $FILE_DIR/after_link.tcl
    set banks [get_pblocks -quiet pblock_bank*]
    if {$isConstraintPblockHard && [llength $banks]} {set_property IS_SOFT 0 $banks}
    uvPnR::fix_v24_hang_issue
    if {[file isfile $FILE_DIR/before_opt.tcl]} {source $FILE_DIR/before_opt.tcl}
    configSlrMuxing
    if {$en_HFN_fix} {
        uvPnR::fix_HFNs_issue 2 $threshold_HFN_iBUFG_preopt $filter_HFN_iBUFG_preopt $filter_HFN_DRV_PIN_iBUFG_preopt
    }
    source $FILE_DIR/user_pre_opt.tcl
    ::UV_TIMER_NS::uvRestoreTimingSetting
    if {[info exists ::uv_uhd_bbox::l_nets]} {
        foreach net $::uv_uhd_bbox::l_nets {
            if {[string first "$rp/" $net] == 0} {error "UHD probe inside RP: $net"}
        }
    }
}

# Enumerate actual clock regions, not sites: the Versal SLR grid is ragged.
cd $out
set slr $dfx(slr)
set range $dfx(pblock-range)
set pattern [format {^CLOCKREGION_S%dX(\d+)Y(\d+):CLOCKREGION_S%dX(\d+)Y(\d+)$} $slr $slr]
if {![regexp $pattern $range -> rx0 ry0 rx1 ry1]} {
    error "Expected a clock-region rectangle on SLR$slr, got $range"
}
set x0 [expr {$rx0 < $rx1 ? $rx0 : $rx1}]
set x1 [expr {$rx0 > $rx1 ? $rx0 : $rx1}]
set y0 [expr {$ry0 < $ry1 ? $ry0 : $ry1}]
set y1 [expr {$ry0 > $ry1 ? $ry0 : $ry1}]
set keep {}
set carved 0
foreach cr [get_clock_regions S${slr}X*] {
    regexp {X(\d+)Y(\d+)$} $cr -> x y
    if {$x >= $x0 && $x <= $x1 && $y >= $y0 && $y <= $y1} {
        incr carved
    } else {
        lappend keep "CLOCKREGION_${cr}:CLOCKREGION_${cr}"
    }
}
if {!$carved || ![llength $keep]} {error "Invalid SLR$slr partition: $range"}
set static_pb [get_pblocks uv_pblock_slr_${slr}]
set original [get_property GRID_RANGES $static_pb]
if {$original ni [list SLR$slr SLR${slr}:SLR${slr}]} {error "Expected a whole SLR Pblock, got $original"}
if {$rp in [get_cells -quiet -of_objects $static_pb]} {
    remove_cells_from_pblock $static_pb [get_cells $rp]
}
resize_pblock $static_pb -remove $original
resize_pblock $static_pb -add $keep
set pb [create_pblock pblock_rp]
resize_pblock $pb -add $range
set_property SNAPPING_MODE ON $pb
add_cells_to_pblock $pb [get_cells $rp]
puts "DFX_RP cell=$rp range=$range regions=$carved static=[llength $keep]"

set checks [get_drc_checks HDPR*]
if {![llength $checks]} {error "Missing HDPR rules"}
dfx_stage hdpr {dfx_check_drc $out/hdpr_preopt.rpt -checks $checks}
uvPnRInDesignCheck::input_chk
dfx_implement $out 1 $balanced
report_dfx_summary -file $out/dfx.rpt -force
dfx_write_v1_outputs parent_routed.dcp
set f [open $out/rp_cell.txt w]
puts $f $rp
close $f
