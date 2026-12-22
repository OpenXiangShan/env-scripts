# FPGA_DIFF_DDR_PBLOCK_CARVE
# Appended by uvhs/compilation/prepare_ip.sh to the DDR prePlace script shipped
# with the vendor checkpoint.
#
# When the user DDR shares b0.f2 with the system-bus Aurora fabric (single-FPGA
# non-KMH GBus topology), DDR_BA0_loc overlaps pblock_uvw_sbus_0 and Vivado
# pushes DDR logic into a single column, breaking its internal reset timing.
# Carve the DDR clock-region rows out of pblock_uvw_sbus_0; this is a no-op
# when the two pblocks do not overlap (e.g., DDR on b0.f0).
if {[llength [get_pblocks -quiet DDR_BA0_loc]] == 1 &&
    [llength [get_pblocks -quiet pblock_uvw_sbus_0]] == 1} {
    set uvhs_ddr_range [get_property GRID_RANGES [get_pblocks DDR_BA0_loc]]
    if {[regexp {CLOCKREGION_X(\d+)Y(\d+):CLOCKREGION_X(\d+)Y(\d+)} $uvhs_ddr_range -> \
            uvhs_ddr_x0 uvhs_ddr_y0 uvhs_ddr_x1 uvhs_ddr_y1]} {
        set uvhs_ddr_rows "CLOCKREGION_X${uvhs_ddr_x0}Y${uvhs_ddr_y0}:CLOCKREGION_X${uvhs_ddr_x1}Y${uvhs_ddr_y1}"
        resize_pblock [get_pblocks pblock_uvw_sbus_0] -remove $uvhs_ddr_rows
        puts "INFO: carved $uvhs_ddr_rows out of pblock_uvw_sbus_0 (now [get_property GRID_RANGES [get_pblocks pblock_uvw_sbus_0]])"
        unset uvhs_ddr_x0 uvhs_ddr_y0 uvhs_ddr_x1 uvhs_ddr_y1 uvhs_ddr_rows
    } else {
        puts "WARNING: unexpected DDR pblock range '$uvhs_ddr_range'; system-bus pblock left unchanged"
    }
    unset uvhs_ddr_range
} else {
    puts "INFO: DDR and system-bus pblocks do not both exist; no carve needed"
}
