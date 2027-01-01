set rtl_dir [lindex $argv 0]
set out_dir [lindex $argv 1]
set ram_rtl [lindex $argv 2]
set part [expr {$argc > 3 && [lindex $argv 3] ne "" ? [lindex $argv 3] : "xcvp1902-vsva6865-2MP-e-S"}]

create_project -in_memory -part $part
set_property XPM_LIBRARIES {XPM_MEMORY} [current_project]
read_verilog $ram_rtl
read_verilog [file join $rtl_dir tick_cnt.v]
read_verilog [file join $rtl_dir sys_bram_ctrl.v]
read_verilog [file join $rtl_dir dut_bram_ctrl.v]
read_verilog [file join $rtl_dir generalBD.v]

synth_design -top generalBD -part $part -mode out_of_context -no_iobuf
file mkdir $out_dir
write_checkpoint -force [file join $out_dir generalBD.dcp]
write_verilog -force -mode synth_stub [file join $out_dir generalBD_stub.v]
report_utilization -file [file join $out_dir generalBD_resource.v]
exit
