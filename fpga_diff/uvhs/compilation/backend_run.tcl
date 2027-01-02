################################################################################
# UVHS backend flow for fpga_diff.
################################################################################

source [file join [file dirname [file normalize [info script]]] flow_common.tcl]
set_working_space hw.dat
set uvhs_cfg [uvhs::effective_config]
set uvhs_platform [dict get $uvhs_cfg platform]
set uvhs_no_diff [dict get $uvhs_cfg no_diff]
set uvhs_hostif [dict get $uvhs_cfg hostif]
set uvhs_use_gbus_host [dict get $uvhs_cfg use_gbus_host]

lassign [uvhs::validate_async_soc_env $uvhs_cfg 1] \
    fpga_diff_async_soc fpga_diff_cpu_clk_period fpga_diff_tmclk_ratio
set ::env(UVHS_ASYNC_SOC) $fpga_diff_async_soc
set ::env(UVHS_CPU_CLK_PERIOD) $fpga_diff_cpu_clk_period
set ::env(UVHS_TMCLK_CPU_RATIO) $fpga_diff_tmclk_ratio

uvhs::source_platform board.tcl
uvhs::source_platform partition.tcl

set_parallel_option -max_threads [uvhs::env_int UVHS_PNR_MAX_THREADS 8 1 32] \
    -max_processes [uvhs::env_int UVHS_PNR_MAX_PROCESSES 8 1 64] -label fpga
uvhs::env_int UVHS_PNR_BIT_THREADS 8 0 32
uvhs::env_bool UVHS_PNR_DUMP_PRE_WR_BIT 0
uvhs::env_bool UVHS_PNR_SKIP_UTIL 0
set pnr_gen_only [uvhs::env_bool UVHS_PNR_GEN_ONLY 0]
set pnr_explore [uvhs::env_bool UVHS_PNR_EXPLORE 1]
set pnr_incr [uvhs::env_or_default UVHS_PNR_INCR auto]
if {$pnr_incr ni {auto off}} {
    error "UVHS_PNR_INCR must be auto or off, got '$pnr_incr'"
}

set_option time.auto_clock_config true
set_option time.group_io_logic false
set_option time.clock_part_group_mode 2
set_option part.allow_timing_group_merge false
set_option clock.transform_clock.multi_iteration true
set_option clock.glitch.force_transform true
set_option clock.async_control.force_accept true
set_option time.enable_sign_off true
set_option time.incremental_sign_off true

uvhs::board::backend_setup

create_design -name test
read_netlist
link_design
set uvhs_ddr_cell [get_cells -quiet {core_def/U_UVHS_UVW_AXI4_TO_DDR4}]
if {[llength $uvhs_ddr_cell] != 1} {
    error "expected one UVHS DUT DDR instance, got [llength $uvhs_ddr_cell]"
}
set fpga_diff_flash_fpga [uvhs::board::partition [lindex $uvhs_ddr_cell 0]]
if {![info exists fpga_diff_flash_fpga] || $fpga_diff_flash_fpga ni {f0 f1 f2 f3}} {
    error "partition.tcl did not record fpga_diff_flash_fpga"
}
uvhs::write_stamp [file join hw.dat fpga_diff_flash_fpga] \
    "Flash generalBus FPGA" $fpga_diff_flash_fpga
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
} elseif {$uvhs_platform eq "VP1902"} {
    puts "INFO: VP1902 GBUS uses primary GBUS_HOST_CLK on clk7_p from timing.tcl"
} else {
    set gbus_clk_out [get_pins -quiet core_def/u_gbus_clk_wiz/clk_out1]
    if {[llength $gbus_clk_out] != 1} {
        error "required GBus clock wizard output not found"
    }
    create_clock -name GBUS_HOST_CLK -period $uvhs::gbus_host_clk_period_ns $gbus_clk_out
    puts "INFO: created GBUS_HOST_CLK ($uvhs::gbus_host_clk_period_ns ns / $uvhs::gbus_host_clk_hz Hz) on $gbus_clk_out"
}

if {$uvhs_platform ne "VP1902"} {
    set ddr_ui_clock_pin [get_pins -quiet \
        core_def/U_UVHS_UVW_AXI4_TO_DDR4/ddr4ip_ddr4_user_clk]
    if {[llength $ddr_ui_clock_pin] != 1} {
        error "required DDR user-interface clock pin not found"
    }
    create_clock -name DDR_UI_CLK -period 5.0 $ddr_ui_clock_pin
} else {
    puts "INFO: VP1902 axi2ddr_noc uses on-board NoC DDRMC; skip DDR_UI_CLK pin creation"
}

foreach {clock_name master_name cell_candidates} {
    SOC_GATED_CLK CPU_CLK_IN {
        core_def/U_CPU_TOP/u_difftest_ctrl/SOC_CLK_CTRL_UVin_bufgce_1
        core_def/U_CPU_TOP/u_difftest_ctrl_UVin_SOC_CLK_CTRL_UVin_bufgce_1
        core_def/U_CPU_TOP/SOC_CLK_CTRL_UVin_bufgce_1
    }
    REF_CLK CPU_CLK_IN {
        bufg_ref_clk
    }
    LLC_GATED_CLK LLC_CLK_IN {
        core_def/U_CPU_TOP/u_difftest_ctrl/LLC_CLK_CTRL_UVin_bufgce_1
        core_def/U_CPU_TOP/u_difftest_ctrl_UVin_LLC_CLK_CTRL_UVin_bufgce_1
        core_def/U_CPU_TOP/LLC_CLK_CTRL_UVin_bufgce_1
    }
    RTC_GATED_CLK TMCLK {
        core_def/U_CPU_TOP/u_difftest_ctrl/RTC_CLK_CTRL_UVin_bufgce_1
        core_def/U_CPU_TOP/u_difftest_ctrl_UVin_RTC_CLK_CTRL_UVin_bufgce_1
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

if {$fpga_diff_async_soc} {
    foreach name {LLC_GATED_CLK RTC_GATED_CLK} {
        set gated_clock [get_clocks -quiet $name]
        if {[llength $gated_clock] != 1} {
            error "expected exactly one $name in async-SoC mode, got: $gated_clock"
        }
        if {$name eq "RTC_GATED_CLK"} { config_clock -localize $gated_clock }
    }
    puts "INFO: configured RTC_GATED_CLK for clock localization across F0/F2"
}

proc uvhs_run_clock_step {step_cmd allow_gbus_recovery has_gbus_host_payload_pins} {
    if {!$allow_gbus_recovery} {
        uplevel 1 [list $step_cmd]
        return
    }
    # UVHS may terminate infer_clock/transform_clock on LAST_VALUE annotations
    # emitted by protected GENERALBD/GENERAL_BUS models even after their exact
    # payload pins have been ignored.  UVHS prints [TCK-104]/[TCK-123] to
    # stdout and returns TCL_ERROR with an empty Tcl error result, so allow
    # empty or explicit TCK-104/TCK-123/LAST_VALUE errors only when linked
    # GBus host payload pins exist; propagate all other errors.
    if {[catch {uplevel 1 [list $step_cmd]} step_err step_opts]} {
        if {$has_gbus_host_payload_pins &&
            ($step_err eq "" ||
             [regexp -nocase {TCK-(104|123)|LAST_VALUE} $step_err])} {
            puts "WARNING: UVHS protected GBus IP $step_cmd diagnostics retained; continuing after vendor-only error: $step_err"
        } else {
            return -options $step_opts $step_err
        }
    }
}

# The GBus protected IPs mark sysbus payload data bits with LAST_VALUE
# metadata.  Those ports are payload data, not clock inputs.  UVHS must be
# told to ignore this vendor annotation *before* infer_clock; applying the
# option after infer_clock is too late because TCK-104/TCK-123 abort inference.
set gbus_payload_pins {}
set has_gbus_host_payload_pins 0
if {$uvhs_use_gbus_host || $uvhs_platform eq "VP1902"} {
    # Do not pass the complete pattern list as one braced argument.  UVHS
    # treats that as a single pattern containing spaces and returns no pins,
    # leaving the protected-IP LAST_VALUE payload annotations active.  Query
    # each hierarchical bus separately and merge the resulting collections.
    # The UVHS object query does not expand bracketed bus wildcards after
    # linking (the exact indexed pin does exist).  Enumerate all bits and use
    # literal braced names, so config_clock receives the actual payload pins.
    set gbus_payload_buses {
        core_def/U_UVHS_FLASH_GBUS/sysbus_ghbd_i
        core_def/U_UVHS_FLASH_GBUS/sysbus_ghbd_o
        core_def/U_UVHS_UVW_AXI4_TO_DDR4/sysbus_ghbd_i
        core_def/U_UVHS_UVW_AXI4_TO_DDR4/sysbus_ghbd_o
    }
    set gbus_host_buses {
        core_def/U_GBUS_HOST/U_GBUS_GENERALBD/gbd_sysbus_i
        core_def/U_GBUS_HOST/U_GBUS_GENERALBD/gbd_sysbus_o
        core_def/U_GBUS_HOST/U_GBUS_GENERAL_BUS/sysbus_ghbd_i
        core_def/U_GBUS_HOST/U_GBUS_GENERAL_BUS/sysbus_ghbd_o
    }
    if {$uvhs_use_gbus_host} {
        lappend gbus_payload_buses {*}$gbus_host_buses
    }
    foreach gbus_payload_bus $gbus_payload_buses {
        set is_host_bus [expr {$gbus_payload_bus in $gbus_host_buses}]
        for {set gbus_payload_bit 0} {$gbus_payload_bit < 256} {incr gbus_payload_bit} {
            set matched_pin [get_pins -quiet [format {%s[%d]} $gbus_payload_bus $gbus_payload_bit]]
            if {[llength $matched_pin]} {
                lappend gbus_payload_pins {*}$matched_pin
                if {$is_host_bus} {
                    set has_gbus_host_payload_pins 1
                }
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
uvhs_run_clock_step infer_clock $uvhs_use_gbus_host $has_gbus_host_payload_pins
report_clock -inferred
fpga_diff_set_async_clock_groups
uvhs_run_clock_step transform_clock $uvhs_use_gbus_host $has_gbus_host_payload_pins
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
set pnr_strategy [string trim [uvhs::env_or_default UVHS_PNR_STRATEGY auto]]
if {$fpga_diff_async_soc} {
    set_option compile.stage.postBitstream [uvhs::path vivado_post_route.tcl]
}
if {$fpga_diff_async_soc && !$pnr_gen_only && $pnr_strategy in {auto ""}} {
    set_strategy -strategy {uv_placer_balance_slrs}
    # For 50 MHz on F2, omit -carry_remap to preserve vector ALU CARRY8 chains.
    create_strategy -name xs_xsv_balance_5iter -base uv_placer_balance_slrs -force \
        -opt_strategy " -retarget -propconst -sweep -bufg_opt -shift_register_opt -muxf_remap -merge_equivalent_drivers -hier_fanout_limit 512" \
        -place_strategy " -directive SSI_BalanceSLRs -timing_summary" \
        -post_place_phys_strategy Iteration \
        -post_place_phys_iteration " -directive AggressiveExplore; -slr_crossing_opt; -directive AggressiveFanoutOpt; -directive AlternateReplication; -directive Explore" \
        -route_strategy " -directive AlternateCLBRouting -tns_cleanup -timing_summary" \
        -post_route_phys_strategy " -directive Explore"
    set_strategy -strategy {xs_xsv_balance_5iter} -fpga {b0.f2}
    puts "INFO: assigned b0.f2 PnR strategy: xs_xsv_balance_5iter"
} else {
    # RapidWright signoff expects Strategy_uv_placer_balance_slrs by default.
    if {$pnr_gen_only && $pnr_strategy eq "auto"} { set pnr_strategy balanced }
    uvhs::apply_pnr_strategy $pnr_strategy
}
set_option compile.stage.preOpt \
    [uvhs::path vivado_pre_opt.tcl]

set pnr_args [list -parallel_option fpga]
set pnr_fpgas [regexp -all -inline {\S+} [uvhs::env_or_default UVHS_PNR_FPGAS ""]]
if {[llength $pnr_fpgas]} { lappend pnr_args -fpga $pnr_fpgas }
if {$pnr_explore} { lappend pnr_args -explore }
compile_fpga {*}$pnr_args -genScriptOnly
set shell_helper [uvhs::path shell_compat.sh]
if {![file isfile $shell_helper]} {
    error "UVHS shell compatibility helper not found: $shell_helper"
}
exec bash $shell_helper patch-pnr hw.dat/Compile/PnR >@stdout
if {$pnr_gen_only} {
    save_checkpoint UV_INCR_SO_DB -stage
    uvhs::write_clock_stamps build $fpga_diff_async_soc $fpga_diff_cpu_clk_period $fpga_diff_tmclk_ratio
    puts "INFO: saved UV_INCR_SO_DB for external PnR / RapidWright reuse signoff"
    puts "UVHS_PNR_GEN_SUCCESS"
    exit
}
compile_fpga {*}$pnr_args -runOnly

report_path -max_path 100
report_system_performance
commit_runtime_data
uvhs::write_clock_stamps build $fpga_diff_async_soc $fpga_diff_cpu_clk_period $fpga_diff_tmclk_ratio
puts "UVHS_BACKEND_SUCCESS"
exit
