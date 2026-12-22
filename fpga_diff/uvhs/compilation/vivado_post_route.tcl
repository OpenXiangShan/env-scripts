################################################################################
# Post-bitstream CDC signoff reports (bus skew & clock interaction) for fpga_diff.
################################################################################

set fpga_diff_post_route_dir [expr {[info exists bitstream_dir] && $bitstream_dir ne "" ? $bitstream_dir : "bitstream"}]
file mkdir $fpga_diff_post_route_dir

set fpga_diff_bus_skew_rpt [file join $fpga_diff_post_route_dir pnr_bus_skew.rpt]
set fpga_diff_clk_inter_rpt [file join $fpga_diff_post_route_dir pnr_clock_interaction.rpt]

if {[catch {
    report_bus_skew -warn_on_violation -delay_type min_max -max_paths 100 \
        -file $fpga_diff_bus_skew_rpt
    puts "INFO: wrote post-bitstream bus-skew report: $fpga_diff_bus_skew_rpt"
} fpga_diff_bs_err]} {
    puts "WARNING: report_bus_skew failed: $fpga_diff_bs_err"
}

if {[catch {
    report_clock_interaction -delay_type min_max -significant_digits 3 \
        -file $fpga_diff_clk_inter_rpt
    puts "INFO: wrote post-bitstream clock-interaction report: $fpga_diff_clk_inter_rpt"
} fpga_diff_ci_err]} {
    puts "WARNING: report_clock_interaction failed: $fpga_diff_ci_err"
}

set fpga_diff_post_async_cnt [llength [get_cells -hier -quiet -filter {IS_SEQUENTIAL && ASYNC_REG == TRUE}]]
puts "INFO: final post-bitstream ASYNC_REG sequential cell count=$fpga_diff_post_async_cnt"
