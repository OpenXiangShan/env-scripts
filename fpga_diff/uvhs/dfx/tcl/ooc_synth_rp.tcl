set script_dir [file normalize [file dirname [info script]]]
source $script_dir/dfx_common.tcl
dfx_parse {rtl-dir top out-prefix part} {filelist {} extra-rtl {}}
set rtl $dfx(rtl-dir)
set prefix $dfx(out-prefix)
file mkdir [file dirname $prefix]
cd [file dirname $prefix]

if {$dfx(filelist) ne ""} {
    set files {}
    foreach line [split [dfx_read $dfx(filelist)] \n] {
        set name [string trim $line]
        if {$name eq "" || [string match #* $name] || [string match //* $name]} continue
        lappend files [file join $rtl $name]
    }
} else {
    set files [lsort [glob -nocomplain -directory $rtl *.sv *.v]]
    if {![llength $files]} {error "No .sv or .v sources found in $rtl"}
}
set cpu_fpga_top_file $rtl/FpgaTop.sv
source $script_dir/../../../src/tcl/common/cpu_axi.tcl
set host_define [expr {[info exists ::env(NO_DIFF)] && $::env(NO_DIFF) ? "NO_DIFF" : "DIFFTEST_HOST_GBUS"}]
read_verilog -sv [concat $files $dfx(extra-rtl)]
dfx_stage synth {
    synth_design -mode out_of_context -flatten_hierarchy rebuilt -top $dfx(top) -part $dfx(part) \
        -verilog_define SYNTHESIS -verilog_define XIANGSHAN_FPGA -verilog_define UVHS \
        -verilog_define UVHS_VP1902 -verilog_define $host_define -verilog_define SRAM_SYN \
        -verilog_define CPU_AXI_DATA_WIDTH=$cpu_axi_data_width \
        -include_dirs [list $rtl $rtl/../generated-src [file dirname $rtl]]
}
set bad [get_cells -quiet -hier -filter {
    IS_BLACKBOX || REF_NAME =~ IBUF* || REF_NAME =~ OBUF* || REF_NAME =~ IOBUF* ||
    REF_NAME =~ BUFG* || REF_NAME =~ PS9* || REF_NAME =~ *CIPS*
}]
if {[llength $bad]} {error "Static primitives or unresolved blackboxes in RP: $bad"}

set signature {}
foreach port [get_ports *] {
    lappend signature "[get_property DIRECTION $port] [get_property NAME $port]"
}
set f [open ${prefix}.ports w]
puts $f [join [lsort $signature] \n]
close $f
report_utilization -file ${prefix}_util.rpt
write_checkpoint -force ${prefix}_synth.dcp
