# Async-SoC post-bitstream reports are mandatory; timing violations are report-only.
# Check DUT synchronizers only on partitions with DUT registers (empty F1 exempt).
proc fpga_diff_require_report {path label} {
    if {[file isfile $path] && [file size $path] > 0} { return }
    error "post-bitstream $label report missing or empty: $path"
}

set fpga_diff_post_route_dir [expr {
    [info exists bitstream_dir] && $bitstream_dir ne "" ? $bitstream_dir : "bitstream"
}]
file mkdir $fpga_diff_post_route_dir

set fpga_diff_bus_skew_rpt [file join $fpga_diff_post_route_dir pnr_bus_skew.rpt]
set fpga_diff_clk_inter_rpt [file join $fpga_diff_post_route_dir pnr_clock_interaction.rpt]
set fpga_diff_reset_rec_rpt [file join $fpga_diff_post_route_dir pnr_reset_recovery.rpt]

report_bus_skew -warn_on_violation -delay_type min_max -max_paths 100 \
    -file $fpga_diff_bus_skew_rpt
fpga_diff_require_report $fpga_diff_bus_skew_rpt bus-skew
set fpga_diff_skew_fh [open $fpga_diff_bus_skew_rpt r]
set fpga_diff_skew_text [read $fpga_diff_skew_fh]
close $fpga_diff_skew_fh
if {[string match "*VIOLATED*" $fpga_diff_skew_text]} {
    puts "WARNING: post-bitstream bus-skew violations reported in $fpga_diff_bus_skew_rpt (report-only)"
} else {
    puts "INFO: wrote post-bitstream bus-skew report (clean): $fpga_diff_bus_skew_rpt"
}

report_clock_interaction -delay_type min_max -significant_digits 3 \
    -file $fpga_diff_clk_inter_rpt
fpga_diff_require_report $fpga_diff_clk_inter_rpt clock-interaction
puts "INFO: wrote post-bitstream clock-interaction report: $fpga_diff_clk_inter_rpt"

set fpga_diff_async_rst_pins [get_pins -hier -quiet -filter {REF_PIN_NAME == CLR || REF_PIN_NAME == PRE}]
if {[llength $fpga_diff_async_rst_pins] > 0} {
    report_timing -delay_type min_max -max_paths 20 -path_type summary \
        -to $fpga_diff_async_rst_pins -file $fpga_diff_reset_rec_rpt
    fpga_diff_require_report $fpga_diff_reset_rec_rpt {async reset recovery/removal}
    puts "INFO: wrote post-bitstream async reset recovery/removal report: $fpga_diff_reset_rec_rpt (pins=[llength $fpga_diff_async_rst_pins])"
}

set fpga_diff_dut_seq_cnt [llength [get_cells -hier -quiet -filter {IS_SEQUENTIAL && NAME =~ *core_def/U_CPU_TOP*}]]
set fpga_diff_dut_async_cnt [llength [get_cells -hier -quiet -filter {IS_SEQUENTIAL && ASYNC_REG == TRUE && NAME =~ *core_def/U_CPU_TOP*}]]
set fpga_diff_post_async_cnt [llength [get_cells -hier -quiet -filter {IS_SEQUENTIAL && ASYNC_REG == TRUE}]]
puts "INFO: final post-bitstream U_CPU_TOP seq count=$fpga_diff_dut_seq_cnt U_CPU_TOP ASYNC_REG count=$fpga_diff_dut_async_cnt total ASYNC_REG count=$fpga_diff_post_async_cnt"
if {$fpga_diff_dut_seq_cnt > 0 && $fpga_diff_dut_async_cnt == 0} {
    error "expected non-zero post-bitstream U_CPU_TOP ASYNC_REG sequential cell count on FPGA with $fpga_diff_dut_seq_cnt U_CPU_TOP sequential cells (total ASYNC_REG=$fpga_diff_post_async_cnt)"
}
