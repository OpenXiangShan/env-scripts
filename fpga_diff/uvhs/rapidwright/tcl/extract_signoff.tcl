# Run in the staged Vivado strategy directory with setup.tcl and fast_sign_off=0.
set threads [expr {[llength $argv] ? [lindex $argv 0] : 8}]
set_param general.maxThreads $threads
set_param tcl.collectionResultDisplayLimit 0

source setup.tcl
open_checkpoint bitstream/pnr_routed.dcp
puts "EXTRACT_OPEN_DCP [current_design] [get_property NAME [current_design]]"

source [file join $FILE_DIR timing_settings.tcl]
if {$::UV_TIMER_NS::fast_sign_off != 0} {
    error "Expected fast_sign_off=0 in timing_signoff.tcl, got $::UV_TIMER_NS::fast_sign_off"
}
if {[catch {::UV_TIMER_NS::Main} msg]} {
    puts "EXTRACT_ERROR: $msg\n$::errorInfo"
    exit 1
}

report_timing_summary -max_paths 20 -file restored_timing_summary.rpt
report_bus_skew -file restored_bus_skew.rpt
set sfail [get_timing_paths -delay_type max -max_paths 50 -nworst 1 -slack_lesser_than 0 -sort_by slack]
set hfail [get_timing_paths -delay_type min -max_paths 50 -nworst 1 -slack_lesser_than 0 -sort_by slack]
puts "RESTORED_AUDIT setup_fail=[llength $sfail] hold_fail=[llength $hfail]"
if {[llength $sfail] > 0} {
    report_timing -delay_type max -max_paths 20 -nworst 1 -slack_lesser_than 0 -sort_by slack -file restored_setup_fail.rpt
}
if {[llength $hfail] > 0} {
    report_timing -delay_type min -max_paths 20 -nworst 1 -slack_lesser_than 0 -sort_by slack -file restored_hold_fail.rpt
    error "Restored signoff timing has [llength $hfail] hold violation(s)"
}
puts "EXTRACT_SIGNOFF_OK"
exit
