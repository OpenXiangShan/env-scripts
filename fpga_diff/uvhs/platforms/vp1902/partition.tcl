################################################################################
# VP1902 partition constraints for on-board axi2ddr_noc NoC DDRMC.
################################################################################

namespace eval uvhs::board {}

proc uvhs::board::partition {uvhs_ddr_cell} {
    if {$uvhs_ddr_cell eq ""} {
        error "expected one UVHS DUT DDR instance"
    }

    set keep_fpgas [uvhs::board::keep_fpgas]
    if {[llength $keep_fpgas] == 1} {
        set target [lindex $keep_fpgas 0]
        create_fpga -name $target -cells [get_cells .] -update
        if {![regexp {\.(f[0-9]+)$} $target -> flash_fpga]} {
            error "unexpected VP1902 target FPGA name: $target"
        }
        puts "INFO: UVHS VP1902 single-FPGA partition: all cells placed on $target (flash FPGA=$flash_fpga)"
        return $flash_fpga
    }

    # Dual-FPGA VP1902 builds are fixed to mem=b0.f3 and host=b0.f2.
    set mem_cells [concat [list $uvhs_ddr_cell] \
        [uvhs::existing_cells $uvhs::config_path_names]]
    create_fpga -name b0.f3 -cells $mem_cells
    set host_cells [get_cells -quiet core_def/U_GBUS_HOST]
    set use_gbus_host [dict get [uvhs::effective_config] use_gbus_host]
    if {[llength $host_cells]} {
        create_fpga -name b0.f2 -cells $host_cells
    } elseif {$use_gbus_host} {
        error "missing required VP1902 GBus host cell: core_def/U_GBUS_HOST"
    }
    puts "INFO: UVHS VP1902 dual-FPGA partition: mem=b0.f3 host=b0.f2 (flash FPGA=f3)"
    return f3
}
