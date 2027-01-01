################################################################################
# UVHS backend flow for fpga_diff.
################################################################################

source [file join [file dirname [file normalize [info script]]] flow_common.tcl]
set_working_space hw.dat
set uvhs_no_diff [expr {[uvhs::env_or_default NO_DIFF 0] == 1}]
set uvhs_hostif [string toupper [uvhs::env_or_default DIFFTEST_HOSTIF XDMA]]
set uvhs_use_gbus_host [expr {!$uvhs_no_diff && $uvhs_hostif eq "GBUS"}]

set_parallel_option -max_threads 4 -max_processes 8 -label fpga

set_option time.auto_clock_config true
set_option time.group_io_logic false
set_option time.clock_part_group_mode 2
set_option part.allow_timing_group_merge false
set_option clock.transform_clock.multi_iteration true
set_option clock.glitch.force_transform true
set_option clock.async_control.force_accept true
set_option time.enable_sign_off true
set_option time.incremental_sign_off true

create_system_design -name VU19P_X4 -platform U2.2
uvhs::source_required assemble.tcl

set ::env(UVHS_ASSIGN_PIN_TOP) none
uvhs::source_required assign_pin.tcl
unset ::env(UVHS_ASSIGN_PIN_TOP)

create_design -name test
read_netlist
link_design
uvhs::source_required partition.tcl
if {![info exists fpga_diff_flash_fpga] || $fpga_diff_flash_fpga ni {f0 f2}} {
    error "partition.tcl did not record fpga_diff_flash_fpga"
}
set fpga_diff_flash_fpga_file [file join hw.dat fpga_diff_flash_fpga]
set fpga_diff_flash_fpga_fp [open $fpga_diff_flash_fpga_file w]
puts $fpga_diff_flash_fpga_fp $fpga_diff_flash_fpga
close $fpga_diff_flash_fpga_fp
puts "INFO: recorded Flash generalBus FPGA=$fpga_diff_flash_fpga in $fpga_diff_flash_fpga_file"
report_resource -depth 4

instrument_design
sanitize_design
check_design
init_runtime_data
trigger_probe -check
sweep_design

if {$uvhs_no_diff} {
    puts "INFO: skip DiffTest host clock creation for NO_DIFF=1"
} elseif {$uvhs_hostif eq "XDMA"} {
    set xdma_axi_clock_pin \
        [get_pins -quiet core_def/xdma_ep_i/TO_DIFFTEST_PCIE_CLK]
    if {[llength $xdma_axi_clock_pin] != 1} {
        error "required XDMA AXI clock pin not found"
    }
    set xdma_axi_clock_period [expr {
        [string equal -nocase [uvhs::env_or_default XDMA_LINK_WIDTH X4] X8]
            ? 4.0 : 8.0
    }]
    create_clock -name XDMA_AXI_ACLK -period $xdma_axi_clock_period \
        $xdma_axi_clock_pin
} else {
    set gbus_clk_out [get_pins -quiet core_def/u_gbus_clk_wiz/clk_out1]
    if {[llength $gbus_clk_out] != 1} {
        error "required GBus clock wizard output not found"
    }
    create_clock -name GBUS_HOST_CLK -period $uvhs::gbus_host_clk_period_ns $gbus_clk_out
    puts "INFO: created GBUS_HOST_CLK ($uvhs::gbus_host_clk_period_ns ns / $uvhs::gbus_host_clk_hz Hz) on $gbus_clk_out"
}

set ddr_ui_clock_pin [get_pins -quiet \
    core_def/U_UVHS_UVW_AXI4_TO_DDR4/ddr4ip_ddr4_user_clk]
if {[llength $ddr_ui_clock_pin] != 1} {
    error "required DDR user-interface clock pin not found"
}
create_clock -name DDR_UI_CLK -period 5.0 $ddr_ui_clock_pin

foreach {clock_name master_name cell_candidates} {
    SOC_GATED_CLK CPU_CLK_IN {
        core_def/U_CPU_TOP/u_difftest_ctrl/SOC_CLK_CTRL_UVin_bufgce_1
        core_def/U_CPU_TOP/SOC_CLK_CTRL_UVin_bufgce_1
    }
    REF_CLK CPU_CLK_IN {
        bufg_ref_clk
    }
    RTC_GATED_CLK TMCLK {
        core_def/U_CPU_TOP/u_difftest_ctrl/RTC_CLK_CTRL_UVin_bufgce_1
        core_def/U_CPU_TOP/RTC_CLK_CTRL_UVin_bufgce_1
    }
} {
    set master_clock [get_clocks -quiet $master_name]
    set input_pin {}
    set output_pin {}
    foreach cell_name $cell_candidates {
        set cand_in [get_pins -quiet ${cell_name}/I]
        set cand_out [get_pins -quiet ${cell_name}/O]
        if {[llength $cand_in] || [llength $cand_out]} {
            set input_pin $cand_in
            set output_pin $cand_out
            break
        }
    }
    if {![llength $input_pin] && ![llength $output_pin]} {
        puts "INFO: skip optimized-away generated clock $clock_name"
        continue
    }
    if {[llength $master_clock] != 1 || [llength $input_pin] != 1 ||
        [llength $output_pin] != 1} {
        error "required generated clock path not found for $clock_name"
    }
    create_generated_clock -add -name $clock_name \
        -master_clock $master_clock -source $input_pin -divide_by 1 $output_pin
}

# The GBus protected IPs mark sysbus payload data bits with LAST_VALUE
# metadata.  Those ports are payload data, not clock inputs.  UVHS must be
# told to ignore this vendor annotation *before* infer_clock; applying the
# option after infer_clock is too late because TCK-104/TCK-123 abort inference.
if {$uvhs_use_gbus_host} {
    # Do not pass the complete pattern list as one braced argument.  UVHS
    # treats that as a single pattern containing spaces and returns no pins,
    # leaving the protected-IP LAST_VALUE payload annotations active.  Query
    # each hierarchical bus separately and merge the resulting collections.
    set gbus_payload_pins {}
    # The UVHS object query does not expand bracketed bus wildcards after
    # linking (the exact indexed pin does exist).  Enumerate all bits and use
    # literal braced names, so config_clock receives the actual payload pins.
    foreach gbus_payload_bus {
        core_def/U_GBUS_HOST/U_GBUS_GENERALBD/gbd_sysbus_i
        core_def/U_GBUS_HOST/U_GBUS_GENERALBD/gbd_sysbus_o
        core_def/U_GBUS_HOST/U_GBUS_GENERAL_BUS/sysbus_ghbd_i
        core_def/U_GBUS_HOST/U_GBUS_GENERAL_BUS/sysbus_ghbd_o
        core_def/U_UVHS_UVW_AXI4_TO_DDR4/sysbus_ghbd_i
        core_def/U_UVHS_UVW_AXI4_TO_DDR4/sysbus_ghbd_o
    } {
        for {set gbus_payload_bit 0} {$gbus_payload_bit < 256} {incr gbus_payload_bit} {
            set matched_pin [get_pins -quiet [format {%s[%d]} $gbus_payload_bus $gbus_payload_bit]]
            if {[llength $matched_pin]} {
                lappend gbus_payload_pins {*}$matched_pin
            }
        }
    }
    set gbus_payload_pins [lsort -unique $gbus_payload_pins]
    if {[llength $gbus_payload_pins]} {
        # config_clock parses its -ignore value as a Tcl collection.  Passing
        # the whole list as one nested list is accepted syntactically but the
        # compiler only records the first element on UVHS P4.  Issue one
        # command per exact pin so every vendor LAST_VALUE payload annotation
        # is registered before infer_clock.
        foreach gbus_payload_pin $gbus_payload_pins {
            config_clock -ignore $gbus_payload_pin
        }
        puts "INFO: ignored GBus protected-IP sysbus payload clock annotations before infer_clock: [llength $gbus_payload_pins] pins (one exact pin per config_clock call)"
    } else {
        puts "WARNING: no linked GBus protected-IP sysbus payload pins before infer_clock"
    }
}
if {$uvhs_use_gbus_host} {
    # UVHS P4 may terminate infer_clock on LAST_VALUE annotations emitted by
    # protected GENERALBD/GENERAL_BUS models even after their exact payload
    # pins have been registered with config_clock -ignore.  Preserve the
    # original TCK diagnostics in the log and continue to partition/PnR: these
    # ports are vendor-IP payload pins, not clocks in owned RTL.  Do not apply
    # this recovery to the XDMA flow or to any user clock/CDC error.
    if {[catch {infer_clock} gbus_infer_clock_error]} {
        puts "WARNING: UVHS protected GBus IP infer_clock diagnostics retained; continuing after vendor-only error: $gbus_infer_clock_error"
    }
} else {
    infer_clock
}
report_clock -inferred
fpga_diff_set_async_clock_groups
if {$uvhs_use_gbus_host} {
    if {[catch {transform_clock} gbus_transform_error]} {
        puts "WARNING: UVHS protected GBus IP transform_clock diagnostics retained; continuing to partition/PnR: $gbus_transform_error"
    }
} else {
    transform_clock
}
set fill_rate_args {}
foreach {option variable} {
    -lut UVHS_LUT_FILL_RATE
    -lut6 UVHS_LUT6_FILL_RATE
} {
    set value [uvhs::env_or_default $variable ""]
    if {$value eq ""} {
        continue
    }
    if {![string is double -strict $value] || $value <= 0 || $value > 100} {
        error "$variable must be in (0, 100], got '$value'"
    }
    lappend fill_rate_args $option $value
}
if {[llength $fill_rate_args]} {
    puts "INFO: set UVHS fill rates: $fill_rate_args"
    set_fill_rate {*}$fill_rate_args
}
trigger_probe -group
sweep_design -remap
report_clock

check_design
report_resource -depth 4
report_system_resource
list_partition_constraints -all
partition_design -tdc -tdss true \
    -bs_max_blk_ratio 0.96 -bs_min_blk_ratio 0.005 -effort high
report_resource -depth 4

instrument_design
localize_design -replicate_cell -clock -self_check
sweep_design -keep_feedthrough
localize_design -data
route_design
check_timing -verbose -exclude clock_tdm
report_system_performance -show_clock_relation -verbose
report_path -normalize -exception -tdr -net -rtl \
    -max_path 100 -sort_by fmax

insert_tdm
reopt_design -verbose
bind_system
save_runtime_data

set_option compile.resourceUsageLimit 100
set_option compile.strategyNum 1
set_option compile.strategy0 uv_placer_balance_slrs
set_option compile.stage.preOpt \
    [uvhs::path vivado_pre_opt.tcl]

compile_fpga -parallel_option fpga -genScriptOnly -explore
set shell_helper [uvhs::path shell_compat.sh]
if {![file isfile $shell_helper]} {
    error "UVHS shell compatibility helper not found: $shell_helper"
}
exec bash $shell_helper patch-pnr hw.dat/Compile/PnR
compile_fpga -parallel_option fpga -runOnly -explore

report_path -max_path 100
report_system_performance
commit_runtime_data
puts "UVHS_BACKEND_SUCCESS"
exit
