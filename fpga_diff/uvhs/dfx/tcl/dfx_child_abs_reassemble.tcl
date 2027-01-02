source [file join [file dirname [info script]] dfx_common.tcl]
dfx_parse {parent-dir shell-dir slot-dir out-dir} {pr-verify 1 skip-bitstream 0}
dfx_reset_outputs $dfx(out-dir) child_routed.dcp
set rp [dfx_read $dfx(parent-dir)/rp_cell.txt]
dfx_stage open {open_checkpoint $dfx(shell-dir)/static_routed.dcp}
dfx_stage reassemble {read_checkpoint -cell $rp -strict $dfx(out-dir)/rp/rm_routed.dcp}
dfx_check_route $dfx(out-dir)
dfx_child_finalize
