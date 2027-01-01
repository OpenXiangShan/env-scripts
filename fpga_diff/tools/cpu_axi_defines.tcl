set width_only 0
if {[lindex $argv 0] eq "--width"} {
  set width_only 1
  set argv [lrange $argv 1 end]
}
set cpu [lindex $argv 0]
set core_dir [lindex $argv 1]
if {[file isfile $core_dir]} {
  set cpu_fpga_top_file $core_dir
  set core_dir ""
}
source [file join [file dirname [info script]] .. src tcl common cpu_axi.tcl]
if {$width_only} {
  puts $cpu_axi_data_width
} else {
  foreach define $cpu_axi_defines { puts "+define+$define" }
}
