# Infer CPU AXI data width from generated FpgaTop.sv (`mem_wdata`), falling back
# to CPU-name defaults only when FpgaTop.sv is unavailable (e.g. runtime-only).
set cpu_axi_data_width ""
set _fpga_top_candidates [list]
if {[info exists cpu_fpga_top_file] && $cpu_fpga_top_file ne ""} {
  lappend _fpga_top_candidates $cpu_fpga_top_file
}
if {[info exists core_dir] && $core_dir ne ""} {
  lappend _fpga_top_candidates \
    [file join $core_dir rtl FpgaTop.sv] \
    [file join $core_dir FpgaTop.sv]
}
foreach _cand $_fpga_top_candidates {
  if {[file isfile $_cand]} {
    set _fh [open $_cand r]
    set _text [read $_fh]
    close $_fh
    if {[regexp {\[([0-9]+):0\][ \t]+mem_wdata\y} $_text -> _msb]} {
      set cpu_axi_data_width [expr {$_msb + 1}]
      break
    }
  }
}
unset -nocomplain _fpga_top_candidates _cand _fh _text _msb

if {$cpu_axi_data_width eq ""} {
  set cpu_axi_data_width 256
  if {[info exists cpu] && $cpu in {nutshell boom}} {
    set cpu_axi_data_width 64
  }
}
set cpu_axi_defines [list CPU_AXI_DATA_WIDTH=$cpu_axi_data_width]
