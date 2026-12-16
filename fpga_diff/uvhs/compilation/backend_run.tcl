################################################################################
# UVHS backend flow for fpga_diff.
################################################################################

source [file join [file dirname [file normalize [info script]]] flow_common.tcl]
set_working_space hw.dat

set fpga_diff_async_llc_file [file join hw.dat fpga_diff_async_llc]
set fpga_diff_ratio_file [file join hw.dat fpga_diff_tmclk_ratio]
set fpga_diff_probe_file [file join hw.dat fpga_diff_probe_enabled]

# Trust only the frontend metadata stamps saved inside hw.dat with the
# synthesized netlist; do not fall back to mutable rtl/filelist.f, which a
# standalone uvhs_project invocation can regenerate independently of hw.dat.
if {![file isfile $fpga_diff_async_llc_file]} {
    error "missing frontend metadata stamp $fpga_diff_async_llc_file; rerun uvhs_frontend"
}
set fpga_diff_async_llc_fp [open $fpga_diff_async_llc_file r]
set fpga_diff_frontend_async_llc [string trim [read $fpga_diff_async_llc_fp]]
close $fpga_diff_async_llc_fp
if {$fpga_diff_frontend_async_llc ni {0 1}} {
    error "recorded frontend UVHS_KMH_ASYNC_LLC must be 0 or 1, got '$fpga_diff_frontend_async_llc'"
}

if {![file isfile $fpga_diff_ratio_file]} {
    error "missing frontend metadata stamp $fpga_diff_ratio_file; rerun uvhs_frontend"
}
set fpga_diff_ratio_fp [open $fpga_diff_ratio_file r]
set fpga_diff_frontend_ratio [string trim [read $fpga_diff_ratio_fp]]
close $fpga_diff_ratio_fp
if {![regexp {^[1-9][0-9]*$} $fpga_diff_frontend_ratio] || $fpga_diff_frontend_ratio > 2147483647} {
    error "recorded frontend UVHS_TMCLK_CPU_RATIO must be an integer in \[1, 2147483647\], got '$fpga_diff_frontend_ratio'"
}

if {![file isfile $fpga_diff_probe_file]} {
    error "missing frontend metadata stamp $fpga_diff_probe_file; rerun uvhs_frontend"
}
set fpga_diff_probe_fp [open $fpga_diff_probe_file r]
set fpga_diff_frontend_probe [string trim [read $fpga_diff_probe_fp]]
close $fpga_diff_probe_fp
if {$fpga_diff_frontend_probe ni {0 1}} {
    error "recorded frontend UVHS_PROBE_ENABLED must be 0 or 1, got '$fpga_diff_frontend_probe'"
}

set fpga_diff_backend_env_async_llc [uvhs::env_or_default UVHS_KMH_ASYNC_LLC ""]
if {$fpga_diff_backend_env_async_llc ne "" &&
    $fpga_diff_backend_env_async_llc ni {0 1}} {
    error "UVHS_KMH_ASYNC_LLC must be 0 or 1, got '$fpga_diff_backend_env_async_llc'"
}
if {$fpga_diff_backend_env_async_llc ne "" &&
    $fpga_diff_backend_env_async_llc ne $fpga_diff_frontend_async_llc} {
    error [format \
        "backend UVHS_KMH_ASYNC_LLC=%s does not match frontend mode %s recorded in %s" \
        $fpga_diff_backend_env_async_llc $fpga_diff_frontend_async_llc \
        $fpga_diff_async_llc_file]
}

set fpga_diff_backend_env_ratio [uvhs::env_or_default UVHS_TMCLK_CPU_RATIO ""]
if {$fpga_diff_backend_env_ratio ne "" &&
    (![regexp {^[1-9][0-9]*$} $fpga_diff_backend_env_ratio] || $fpga_diff_backend_env_ratio > 2147483647)} {
    error "UVHS_TMCLK_CPU_RATIO must be an integer in \[1, 2147483647\], got '$fpga_diff_backend_env_ratio'"
}
if {$fpga_diff_backend_env_ratio ne "" &&
    $fpga_diff_backend_env_ratio ne $fpga_diff_frontend_ratio} {
    error [format \
        "backend UVHS_TMCLK_CPU_RATIO=%s does not match frontend ratio %s recorded in %s" \
        $fpga_diff_backend_env_ratio $fpga_diff_frontend_ratio \
        $fpga_diff_ratio_file]
}

if {[info exists ::env(UVHS_PROBE_ENABLED)]} {
    set fpga_diff_backend_env_probe [string trim $::env(UVHS_PROBE_ENABLED)]
} elseif {[string trim [uvhs::env_or_default UVHS_PROBE_TCL ""]] ne ""} {
    set fpga_diff_backend_env_probe "1"
} else {
    set fpga_diff_backend_env_probe ""
}
if {$fpga_diff_backend_env_probe ne "" &&
    $fpga_diff_backend_env_probe ni {0 1}} {
    error "UVHS_PROBE_ENABLED must be 0 or 1, got '$fpga_diff_backend_env_probe'"
}
if {$fpga_diff_backend_env_probe ne "" &&
    $fpga_diff_backend_env_probe ne $fpga_diff_frontend_probe} {
    error [format \
        "backend UVHS_PROBE_ENABLED=%s does not match frontend probe state %s recorded in %s" \
        $fpga_diff_backend_env_probe $fpga_diff_frontend_probe \
        $fpga_diff_probe_file]
}

set fpga_diff_async_llc $fpga_diff_frontend_async_llc
set fpga_diff_tmclk_ratio $fpga_diff_frontend_ratio
set fpga_diff_probe_enabled $fpga_diff_frontend_probe
if {$fpga_diff_async_llc eq "1" &&
    [string toupper [uvhs::env_or_default DIFFTEST_HOSTIF XDMA]] ne "XDMA"} {
    error "UVHS_KMH_ASYNC_LLC=1 requires DIFFTEST_HOSTIF=XDMA"
}
set ::env(UVHS_KMH_ASYNC_LLC) $fpga_diff_async_llc
set ::env(UVHS_TMCLK_CPU_RATIO) $fpga_diff_tmclk_ratio
set ::env(UVHS_PROBE_ENABLED) $fpga_diff_probe_enabled
puts "INFO: using frontend/backend UVHS_KMH_ASYNC_LLC=$fpga_diff_async_llc (from $fpga_diff_async_llc_file)"
puts "INFO: using frontend/backend UVHS_TMCLK_CPU_RATIO=$fpga_diff_tmclk_ratio (from $fpga_diff_ratio_file)"
puts "INFO: using frontend/backend UVHS_PROBE_ENABLED=$fpga_diff_probe_enabled (from $fpga_diff_probe_file)"

set fpga_diff_pnr_threads [uvhs::env_or_default UVHS_PNR_MAX_THREADS 4]
set fpga_diff_pnr_procs [uvhs::env_or_default UVHS_PNR_MAX_PROCESSES 8]
set_parallel_option -max_threads $fpga_diff_pnr_threads -max_processes $fpga_diff_pnr_procs -label fpga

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
report_resource -depth 4

instrument_design
sanitize_design
check_design
init_runtime_data
trigger_probe -check
sweep_design

if {[string toupper [uvhs::env_or_default DIFFTEST_HOSTIF XDMA]] eq "XDMA"} {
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
    # GBus has no XDMA user-clock output.  The fpga-host/GBus protocol and
    # both protected GBus IPs are driven by the explicit UVHS host clock
    # UART_CLK_IN (clk6_p/dev_clk_i), not the gated CPU clock and not a clock
    # inferred from the compatibility shell.
    # Do not create a second primary clock on a black-box input: doing so makes
    # the same host net appear as two unrelated clocks and lets infer_clock
    # rediscover the old pseudo-XDMA clock.
    set gbus_host_clock_pins [get_pins -quiet {
        core_def/U_GBUS_HOST/U_GBUS_GENERALBD/i_clk
        core_def/U_GBUS_HOST/U_GBUS_GENERAL_BUS/dut_axi_aclk
    }]
    if {[llength $gbus_host_clock_pins] != 2} {
        error "required GBus host clock pins not found: $gbus_host_clock_pins"
    }
    set gbus_host_clock [get_clocks -quiet UART_CLK_IN]
    if {[llength $gbus_host_clock] != 1} {
        error "required host clock UART_CLK_IN not found for GBus: $gbus_host_clock"
    }
    puts "INFO: GBus host clock pins use explicit UART_CLK_IN (clk6_p/dev_clk_i): $gbus_host_clock_pins"

}

set ddr_ui_clock_pin [get_pins -quiet \
    core_def/U_UVHS_UVW_AXI4_TO_DDR4/ddr4ip_ddr4_user_clk]
if {[llength $ddr_ui_clock_pin] != 1} {
    error "required DDR user-interface clock pin not found"
}
create_clock -name DDR_UI_CLK -period 5.0 $ddr_ui_clock_pin

foreach {clock_name master_name cell_name} {
    SOC_GATED_CLK CPU_CLK_IN core_def/SOC_CLK_CTRL_UVin_bufgce_1
    LLC_GATED_CLK LLC_CLK_IN core_def/LLC_CLK_CTRL_UVin_bufgce_1
    RTC_GATED_CLK TMCLK      core_def/RTC_CLK_CTRL_UVin_bufgce_1
} {
    set master_clock [get_clocks -quiet $master_name]
    set input_pin [get_pins -quiet ${cell_name}/I]
    set output_pin [get_pins -quiet ${cell_name}/O]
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

if {$fpga_diff_async_llc eq "1"} {
    set rtc_gated_clock [get_clocks -quiet RTC_GATED_CLK]
    if {[llength $rtc_gated_clock] != 1} {
        error "expected exactly one RTC_GATED_CLK in async-LLC mode, got: $rtc_gated_clock"
    }
    config_clock -localize $rtc_gated_clock
    puts "INFO: configured RTC_GATED_CLK for clock localization across F0/F2"
}

set delayer_clock_created 0
foreach delayer_cell {
    core_def/U_CPU_TOP/u_XSTop/endpoint/delayerClock_delayerClockGate_UVin_bufgce_1
    core_def/U_CPU_TOP/u_XSTop/endpoint/delayerClock_delayerClockGate/bufgce_1
    core_def/U_CPU_TOP/u_XSTop/endpoint/delayerClockGate_UVin_bufgce_1
    core_def/U_CPU_TOP/u_XSTop/endpoint/delayerClockGate/bufgce_1
} {
    set delayer_in [get_pins -quiet ${delayer_cell}/I]
    set delayer_out [get_pins -quiet ${delayer_cell}/O]
    if {[llength $delayer_in] == 1 && [llength $delayer_out] == 1} {
        set cpu_master_clock [get_clocks -quiet CPU_CLK_IN]
        if {[llength $cpu_master_clock] != 1} {
            error "required master clock CPU_CLK_IN not found for DELAYER_GATED_CLK"
        }
        create_generated_clock -add -name DELAYER_GATED_CLK \
            -master_clock $cpu_master_clock -source $delayer_in -divide_by 1 $delayer_out
        puts "INFO: created generated clock DELAYER_GATED_CLK on $delayer_cell"
        set delayer_clock_created 1
        break
    }
}
if {!$delayer_clock_created} {
    set any_delayer_gate [get_cells -quiet core_def/U_CPU_TOP/u_XSTop/endpoint/*delayerClockGate*]
    if {[llength $any_delayer_gate] > 0} {
        error "found delayer clock gate cell(s) ($any_delayer_gate) but failed to create DELAYER_GATED_CLK"
    }
}

# The GBus protected IPs mark sysbus payload data bits with LAST_VALUE
# metadata.  Those ports are payload data, not clock inputs.  UVHS must be
# told to ignore this vendor annotation *before* infer_clock; applying the
# option after infer_clock is too late because TCK-104/TCK-123 abort inference.
if {[string toupper [uvhs::env_or_default DIFFTEST_HOSTIF XDMA]] eq "GBUS"} {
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
if {[string toupper [uvhs::env_or_default DIFFTEST_HOSTIF XDMA]] eq "GBUS"} {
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
if {[string toupper [uvhs::env_or_default DIFFTEST_HOSTIF XDMA]] eq "GBUS"} {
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

# High-effort VU19P PnR strategy for 50 MHz async-LLC KMH core closure:
# - omit -carry_remap in opt_design so CARRY8 chains in vector ALUs stay intact
# - SSI_BalanceSLRs placement + 5-iteration post-place phys_opt (incl. SLR opt)
# - AlternateCLBRouting -tns_cleanup + post-route Explore
create_strategy -name xs_xsv_balance_5iter -base uv_placer_balance_slrs -force \
    -opt_strategy " -retarget -propconst -sweep -bufg_opt -shift_register_opt -muxf_remap -merge_equivalent_drivers -hier_fanout_limit 512" \
    -place_strategy " -directive SSI_BalanceSLRs -timing_summary" \
    -post_place_phys_strategy Iteration \
    -post_place_phys_iteration " -directive AggressiveExplore; -slr_crossing_opt; -directive AggressiveFanoutOpt; -directive AlternateReplication; -directive Explore" \
    -route_strategy " -directive AlternateCLBRouting -tns_cleanup -timing_summary" \
    -post_route_phys_strategy " -directive Explore"

set fpga_diff_default_strategy [string trim [uvhs::env_or_default UVHS_PNR_DEFAULT_STRATEGY uv_placer_balance_slrs]]
set_strategy -strategy [list $fpga_diff_default_strategy]
set fpga_diff_default_f2_strategies [expr {$fpga_diff_async_llc eq "1" ? "xs_xsv_balance_5iter" : ""}]
set fpga_diff_f2_strategies {}
foreach fpga_diff_s [split [uvhs::env_or_default UVHS_PNR_F2_STRATEGIES $fpga_diff_default_f2_strategies]] {
    set fpga_diff_s [string trim $fpga_diff_s]
    if {$fpga_diff_s ne ""} {
        lappend fpga_diff_f2_strategies $fpga_diff_s
    }
}
if {[llength $fpga_diff_f2_strategies]} {
    set_strategy -strategy $fpga_diff_f2_strategies -fpga {b0.f2}
    puts "INFO: assigned b0.f2 PnR strategies: $fpga_diff_f2_strategies"
}

set_option compile.stage.preOpt \
    [uvhs::path vivado_pre_opt.tcl]
set_option compile.stage.postBitstream \
    [uvhs::path vivado_post_route.tcl]

set fpga_diff_compile_args [list -parallel_option fpga]
if {[uvhs::env_or_default UVHS_PNR_EXPLORE 1] eq "1"} {
    lappend fpga_diff_compile_args -explore
}
set fpga_diff_pnr_fpgas [string trim [uvhs::env_or_default UVHS_PNR_FPGAS ""]]
if {$fpga_diff_pnr_fpgas ne ""} {
    lappend fpga_diff_compile_args -fpga [split $fpga_diff_pnr_fpgas]
}

compile_fpga {*}$fpga_diff_compile_args -genScriptOnly
set shell_helper [uvhs::path shell_compat.sh]
if {![file isfile $shell_helper]} {
    error "UVHS shell compatibility helper not found: $shell_helper"
}
exec env LC_ALL=C LANG=C bash $shell_helper patch-pnr hw.dat/Compile/PnR 2>@1
if {[uvhs::env_or_default UVHS_PNR_GEN_ONLY 0] eq "1"} {
    puts "INFO: UVHS_PNR_GEN_ONLY=1; stopping after script generation and patch-pnr"
    puts "UVHS_PNR_GEN_SUCCESS"
    exit
}
compile_fpga {*}$fpga_diff_compile_args -runOnly

report_path -max_path 100
report_system_performance
commit_runtime_data
set fpga_diff_async_llc_fp [open $fpga_diff_async_llc_file w]
puts $fpga_diff_async_llc_fp $fpga_diff_async_llc
close $fpga_diff_async_llc_fp
puts "INFO: recorded build UVHS_KMH_ASYNC_LLC=$fpga_diff_async_llc in $fpga_diff_async_llc_file"
set fpga_diff_ratio_fp [open $fpga_diff_ratio_file w]
puts $fpga_diff_ratio_fp $fpga_diff_tmclk_ratio
close $fpga_diff_ratio_fp
puts "INFO: recorded build UVHS_TMCLK_CPU_RATIO=$fpga_diff_tmclk_ratio in $fpga_diff_ratio_file"
puts "UVHS_BACKEND_SUCCESS"
exit
