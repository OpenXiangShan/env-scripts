################################################################################
# Assemble VP1902_X4 FPGA set from UVHS_KEEP_FPGAS (default: b0.f3).
#
# Supports single-FPGA builds (e.g. b0.f3 or b0.f2) and dual-FPGA b0.f2+b0.f3
# builds using the physical VP1902 b0.f2 <-> b0.f3 APCP interconnect cables.
################################################################################

set uvhs_known_fpgas {b0.f0 b0.f1 b0.f2 b0.f3}
set uvhs_keep_fpgas [uvhs::board::keep_fpgas]

config_hw -create_board_instance 1
foreach uvhs_fpga $uvhs_known_fpgas {
    if {[lsearch -exact $uvhs_keep_fpgas $uvhs_fpga] < 0} {
        puts "INFO: UVHS VP1902 assemble: unplug $uvhs_fpga (keep $uvhs_keep_fpgas)"
        config_hw -unplug_fpga $uvhs_fpga
    }
}

if {[lsearch -exact $uvhs_keep_fpgas b0.f2] >= 0 &&
    [lsearch -exact $uvhs_keep_fpgas b0.f3] >= 0} {
    puts "INFO: UVHS VP1902 assemble: connect physical b0.f2 <-> b0.f3 APCP cables"
    foreach {pair cable} {
        {b0.F2_APCP0  b0.F3_APCP0}  UV_IOCPD_500
        {b0.F2_APCP1  b0.F3_APCP1}  UV_IOCPD_500
        {b0.F2_APCP2  b0.F3_APCP2}  UV_IOCPD_500
        {b0.F2_APCP3  b0.F3_APCP3}  UV_IOCPD_500
        {b0.F2_APCP4  b0.F3_APCP4}  UV_IOCPD_500
        {b0.F2_APCP5  b0.F3_APCP5}  UV_IOCPD_500
        {b0.F2_APCP18 b0.F3_APCP15} UV_IOCPD_1000
        {b0.F2_APCP19 b0.F3_APCP16} UV_IOCPD_1000
        {b0.F2_APCP20 b0.F3_APCP17} UV_IOCPD_1000
        {b0.F2_APCP26 b0.F3_APCP26} UV_IOCPD_500
        {b0.F2_APCP27 b0.F3_APCP30} UV_IOCPD_500
        {b0.F2_APCP28 b0.F3_APCP31} UV_IOCPD_500
        {b0.F2_APCP29 b0.F3_APCP32} UV_IOCPD_500
    } {
        config_hw -connect_fpga $pair -cable $cable
    }
}

config_hw -assemble
config_hw -report
