source [file join [file dirname [info script]] dfx_common.tcl]
dfx_parse {parent-dir shell-dir rm-dcp out-dir}
file delete -force $dfx(out-dir)/rm_routed.dcp
set rp [dfx_read $dfx(parent-dir)/rp_cell.txt]
dfx_stage open {open_checkpoint $dfx(shell-dir)/abs_shell.dcp}
dfx_stage populate {read_checkpoint -cell $rp $dfx(rm-dcp)}
dfx_implement $dfx(out-dir)
dfx_stage checkpoint {write_checkpoint -cell $rp -force $dfx(out-dir)/rm_routed.dcp}
