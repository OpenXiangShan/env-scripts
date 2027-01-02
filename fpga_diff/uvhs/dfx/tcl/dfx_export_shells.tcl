source [file join [file dirname [info script]] dfx_common.tcl]
dfx_parse {parent-dir out-dir mode}
set out $dfx(out-dir)
set rp [dfx_read $dfx(parent-dir)/rp_cell.txt]
dfx_stage open {open_checkpoint $dfx(parent-dir)/parent_routed.dcp}
switch -- $dfx(mode) {
    static {
        dfx_stage lock {
            update_design -cell $rp -black_box
            lock_design -level routing
            write_checkpoint -force $out/static_routed.dcp
        }
    }
    abstract {
        dfx_stage abstract {write_abstract_shell -cell $rp -force $out/abs_shell.dcp}
    }
    default {error "Expected --mode static or abstract"}
}
