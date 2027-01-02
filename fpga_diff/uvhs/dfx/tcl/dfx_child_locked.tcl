source [file join [file dirname [info script]] dfx_common.tcl]
dfx_parse {parent-dir shell-dir slot-dir rm-dcp out-dir} {pr-verify 1 skip-bitstream 0}
dfx_reset_outputs $dfx(out-dir) child_routed.dcp
set rp [dfx_read $dfx(parent-dir)/rp_cell.txt]
dfx_stage open {open_checkpoint $dfx(shell-dir)/static_routed.dcp}
dfx_stage populate {read_checkpoint -cell $rp $dfx(rm-dcp)}
dfx_implement $dfx(out-dir)
dfx_child_finalize
