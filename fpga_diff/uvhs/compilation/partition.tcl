################################################################################
# Keep the DUT DDR controller on the FPGA and connector of the user DDR card.
################################################################################

set uvhs_ddr_cell \
    [get_cells -quiet {core_def/U_UVHS_UVW_AXI4_TO_DDR4}]
if {[llength $uvhs_ddr_cell] != 1} {
    error "expected one UVHS DUT DDR instance, got [llength $uvhs_ddr_cell]"
}

# Keep the XiangShan memory and configuration paths with the user DDR on b0.f0,
# and the core + DiffTest host path on b0.f2. Non-KMH DUTs (e.g. NutShell,
# BOOM, NanHu) fit on a single FPGA and default to placing CPU, host, config,
# and user DDR all on b0.f2 (b0.F2_FMC3) unless UHD probes are enabled (which
# claims F2_FMC3). UART pins remain on the physical F1 daughter card.
set uvhs_xiangshan_cell [get_cells -quiet {core_def/U_CPU_TOP/u_XSTop}]
set uvhs_probe_enabled [expr {[uvhs::env_or_default UVHS_PROBE_ENABLED 0] eq "1"}]
set uvhs_ddr_on_f2 [expr {[llength $uvhs_xiangshan_cell] == 0 && !$uvhs_probe_enabled}]
set uvhs_f0_cells [expr {$uvhs_ddr_on_f2 ? {} : $uvhs_ddr_cell}]
set uvhs_hostif [string toupper [uvhs::env_or_default DIFFTEST_HOSTIF XDMA]]
# The LLC wrapper name depends on the XiangShan configuration: external-LLC
# builds instantiate chi_extllc_opt, while the default OpenLLC build uses
# chi_openllc_opt. Keep the variable root separate from the shared memory path
# so one partition script works for either netlist and rejects an ambiguous one.
set uvhs_memory_root_names {
    core_def/U_CPU_TOP/u_XSTop/soc/chi_extllc_opt
    core_def/U_CPU_TOP/u_XSTop/soc/chi_openllc_opt
}
if {$uvhs_hostif eq "GBUS"} {
    lappend uvhs_memory_root_names core_def/U_CPU_TOP/u_XSTop/soc/l3cacheOpt
}
# These blocks are shared memory-path siblings of either LLC root.
set uvhs_memory_path_names {
    core_def/U_CPU_TOP/u_XSTop/soc/imsic_bus_tops
    core_def/U_CPU_TOP/u_XSTop/soc/widget
    core_def/U_CPU_TOP/u_XSTop/soc/fragmenter
    core_def/U_CPU_TOP/u_XSTop/soc/tl2axi4
    core_def/U_CPU_TOP/u_XSTop/soc/axi4yank
    core_def/U_CPU_TOP/u_XSTop/soc/axi4buf
}
proc uvhs_existing_cells {names} {
    set cells {}
    foreach name $names {
        set matches [get_cells -quiet $name]
        if {[llength $matches] == 1} {
            lappend cells [lindex $matches 0]
        } elseif {[llength $matches] > 1} {
            puts "WARNING: candidate cell $name matched multiple cells; skip ambiguous match"
        } else {
            puts "WARNING: candidate cell not present after optimization: $name"
        }
    }
    return $cells
}
proc uvhs_direct_child_cells {prefix {pattern *} {extra_args {}}} {
    set cells {}
    foreach cand [get_cells -quiet "${prefix}${pattern}" {*}$extra_args] {
        set rel [string range $cand [string length $prefix] end]
        if {$rel ne "" && [string first / $rel] == -1} {
            lappend cells $cand
        }
    }
    return [lsort -unique $cells]
}
set uvhs_nocmisc_path core_def/U_CPU_TOP/u_XSTop/soc/nocMisc
set uvhs_nocmisc_f0_anchors {
    xbar_1
    xbar_2
    llc_to_peripheral_buffer_0
    llc_to_peripheral_buffer_1
    plic
    aplic
    timer
    debugModule
}
# Keep new nocMisc hierarchy with the memory path unless it belongs to the
# timer CDC source retained with the CPU partition.
set uvhs_nocmisc_f2_children {
    syscnt
    time_source
}
set uvhs_async_llc [expr {[uvhs::env_or_default UVHS_ASYNC_SOC 0] eq "1"}]
if {$uvhs_async_llc} {
    # Keep syscnt and its RTC->LLC timer AsyncQueue with the slow SoC xbar on
    # F0; XSTop's LLC->core clint_time_source/time_sink AsyncQueue stays
    # colocated with the tiles on F2.
    lappend uvhs_nocmisc_f0_anchors syscnt timer_time_source timer_time_sink
    set uvhs_nocmisc_f2_children {}
}
set uvhs_config_path_names {
    core_def/CFG_AXI_bridge_i
    core_def/U_UVHS_FLASH_GBUS
    core_def/U_SYS_CFG
    core_def/u_rom
}
set uvhs_host_path_names {
    core_def/U_CPU_TOP/u_XSTop/soc/core_with_l2
    core_def/U_CPU_TOP/u_XSTop/endpoint
    core_def/U_CPU_TOP/u_XSTop/difftest_cfg
    core_def/U_CPU_TOP/u_XSTop/difftest_host
    core_def/U_CPU_TOP/u_XSTop/soc/time_sink
}
set uvhs_async_memctrl_on_f0 [expr {
    $uvhs_async_llc &&
    [uvhs::env_or_default UVHS_ASYNC_MEMCTRL_ON_F0 1] eq "1"
}]
if {$uvhs_async_llc} {
    lappend uvhs_host_path_names \
        core_def/U_CPU_TOP/u_XSTop/soc/clint_time_source
    if {$uvhs_async_memctrl_on_f0} {
        lappend uvhs_host_path_names \
            core_def/U_CPU_TOP/u_XSTop/difftest_memCtrl/h2c
    } else {
        lappend uvhs_host_path_names \
            core_def/U_CPU_TOP/u_XSTop/difftest_memCtrl
    }
} else {
    lappend uvhs_host_path_names \
        core_def/U_CPU_TOP/u_XSTop/difftest_memCtrl
}
if {$uvhs_hostif eq "XDMA"} {
    lappend uvhs_host_path_names core_def/xdma_ep_i
} elseif {$uvhs_hostif eq "GBUS"} {
    # Keep the protected GBus endpoints, AXI-stream H2C converter, and
    # dual-slot C2H engine together with the CPU host path on F2.
    # HostEndpoint and DifftestMemCtrl already cross into difftest_pcie_clock
    # (gbus_host_clk) internally.
    set uvhs_gbus_host_path_names {\
        core_def/U_GBUS_HOST/U_GBUS_CONFIG_BRIDGE \
        core_def/U_GBUS_HOST/U_GBUS_GENERALBD \
        core_def/U_GBUS_HOST/U_GBUS_GENERAL_BUS \
        core_def/U_GBUS_HOST/U_GBUS_C2H_DMA \
        core_def/U_GBUS_HOST/U_GBUS_H2C_AXIS}
    set uvhs_host_path_names \
        [concat $uvhs_host_path_names $uvhs_gbus_host_path_names]
} else {
    error "unsupported DIFFTEST_HOSTIF: $uvhs_hostif"
}
if {[llength $uvhs_xiangshan_cell] == 1} {
    set uvhs_nocmisc_prefix ${uvhs_nocmisc_path}/
    set uvhs_nocmisc_direct_cells \
        [uvhs_direct_child_cells $uvhs_nocmisc_prefix * {-filter !is_leaf}]
    if {![llength $uvhs_nocmisc_direct_cells]} {
        if {$uvhs_hostif eq "GBUS"} {
            puts "WARNING: no direct nocMisc children found; skip nocMisc sub-partition"
            set uvhs_nocmisc_direct_cells {}
        } else {
            error "no direct child cells found below $uvhs_nocmisc_path"
        }
    }

    set uvhs_nocmisc_f0_cells {}
    set uvhs_nocmisc_f2_cells {}
    set uvhs_nocmisc_f0_names {}
    set uvhs_nocmisc_f2_names {}
    set uvhs_nocmisc_direct_names {}
    foreach uvhs_nocmisc_cell $uvhs_nocmisc_direct_cells {
        set uvhs_nocmisc_name [file tail $uvhs_nocmisc_cell]
        lappend uvhs_nocmisc_direct_names $uvhs_nocmisc_name
        if {$uvhs_nocmisc_name in $uvhs_nocmisc_f2_children} {
            lappend uvhs_nocmisc_f2_cells $uvhs_nocmisc_cell
            lappend uvhs_nocmisc_f2_names $uvhs_nocmisc_name
        } else {
            lappend uvhs_nocmisc_f0_cells $uvhs_nocmisc_cell
            lappend uvhs_nocmisc_f0_names $uvhs_nocmisc_name
        }
    }
    if {[llength $uvhs_nocmisc_direct_cells]} {
        foreach uvhs_nocmisc_name [concat $uvhs_nocmisc_f0_anchors \
                $uvhs_nocmisc_f2_children] {
            if {$uvhs_nocmisc_name ni $uvhs_nocmisc_direct_names} {
                error "missing required nocMisc child: $uvhs_nocmisc_name"
            }
        }
    }
    if {[llength $uvhs_nocmisc_direct_cells] !=
            [expr {[llength $uvhs_nocmisc_f0_cells] +
                [llength $uvhs_nocmisc_f2_cells]}]} {
        error "incomplete nocMisc direct-child partition"
    }

    if {$uvhs_hostif eq "GBUS"} {
        set uvhs_memory_root_cells [uvhs_existing_cells $uvhs_memory_root_names]
        if {[llength $uvhs_memory_root_cells] == 0} {
            puts "WARNING: no explicit XiangShan LLC wrapper found; skip LLC partition anchor"
        } elseif {[llength $uvhs_memory_root_cells] > 1} {
            error [format "ambiguous XiangShan LLC paths, got %d: %s" \
                [llength $uvhs_memory_root_cells] $uvhs_memory_root_cells]
        }
        set uvhs_memory_path_cells [concat $uvhs_memory_root_cells \
            [uvhs_existing_cells $uvhs_memory_path_names]]
        set uvhs_config_path_cells [uvhs_existing_cells $uvhs_config_path_names]
        set uvhs_host_path_cells [uvhs_existing_cells $uvhs_host_path_names]
    } else {
        set uvhs_memory_root_cells [get_cells -quiet $uvhs_memory_root_names]
        if {[llength $uvhs_memory_root_cells] != 1} {
            error [format "expected exactly one XiangShan LLC path, got %d: %s" \
                [llength $uvhs_memory_root_cells] $uvhs_memory_root_cells]
        }
        set uvhs_memory_path_cells [concat $uvhs_memory_root_cells \
            [get_cells -quiet $uvhs_memory_path_names]]
        if {[llength $uvhs_memory_path_cells] != \
                [expr {[llength $uvhs_memory_path_names] + 1}]} {
            error [format "incomplete XiangShan memory path: expected %d cells, got %d" \
                [expr {[llength $uvhs_memory_path_names] + 1}] \
                [llength $uvhs_memory_path_cells]]
        }
        set uvhs_config_path_cells [get_cells -quiet $uvhs_config_path_names]
        if {[llength $uvhs_config_path_cells] != [llength $uvhs_config_path_names]} {
            error [format "incomplete XiangShan configuration path: expected %d cells, got %d" \
                [llength $uvhs_config_path_names] \
                [llength $uvhs_config_path_cells]]
        }
        set uvhs_host_path_cells [get_cells -quiet $uvhs_host_path_names]
        if {[llength $uvhs_host_path_cells] != [llength $uvhs_host_path_names]} {
            error [format "incomplete XiangShan host path: expected %d cells, got %d" \
                [llength $uvhs_host_path_names] \
                [llength $uvhs_host_path_cells]]
        }
    }
    if {$uvhs_async_llc} {
        set uvhs_soc_prefix core_def/U_CPU_TOP/u_XSTop/soc/
        set uvhs_tile_counts {}
        foreach {uvhs_group_key uvhs_group_pattern uvhs_group_target} {
            cores   core_with_l2*                   host
            imsics  imsic_bus_tops*                 memory
            sources downstreamCHI_chi_async_source_* host
            sinks   downstreamCHI_chi_async_sink_*   host
        } {
            set uvhs_group_cells \
                [uvhs_direct_child_cells $uvhs_soc_prefix $uvhs_group_pattern {-filter !is_leaf}]
            if {![llength $uvhs_group_cells]} {
                error "expected at least one cell matching ${uvhs_soc_prefix}${uvhs_group_pattern}"
            }
            dict set uvhs_tile_counts $uvhs_group_key [llength $uvhs_group_cells]
            foreach uvhs_cand $uvhs_group_cells {
                if {$uvhs_group_target eq "host"} {
                    if {[lsearch -exact $uvhs_host_path_cells $uvhs_cand] < 0} {
                        lappend uvhs_host_path_cells $uvhs_cand
                    }
                } else {
                    if {[lsearch -exact $uvhs_memory_path_cells $uvhs_cand] < 0} {
                        lappend uvhs_memory_path_cells $uvhs_cand
                    }
                }
            }
        }
        set uvhs_core_count [dict get $uvhs_tile_counts cores]
        foreach uvhs_group_key {imsics sources sinks} {
            set uvhs_count [dict get $uvhs_tile_counts $uvhs_group_key]
            if {$uvhs_count != $uvhs_core_count} {
                error "mismatched async-LLC tile counts: cores=$uvhs_core_count $uvhs_group_key=$uvhs_count"
            }
        }
        foreach uvhs_cdc_inst {difftest_sys_rstn_sync difftest_cpu_rstn_sync llc_gate_enable_sync rtc_gate_enable_sync} {
            set uvhs_cdc_cells [get_cells -quiet core_def/${uvhs_cdc_inst}]
            if {![llength $uvhs_cdc_cells]} {
                set uvhs_cdc_cells [get_cells -quiet core_def/${uvhs_cdc_inst}_UVin_*_reg*]
            }
            if {![llength $uvhs_cdc_cells]} {
                error "expected ${uvhs_cdc_inst} cells on b0.f2"
            }
            set uvhs_host_path_cells [concat $uvhs_host_path_cells $uvhs_cdc_cells]
        }
        foreach uvhs_stable_cdc {difftest_commandCDC difftest_statusCDC} {
            set uvhs_stable_cells [get_cells -quiet core_def/U_CPU_TOP/u_XSTop/${uvhs_stable_cdc}]
            if {![llength $uvhs_stable_cells]} {
                set uvhs_stable_cells [get_cells -quiet core_def/U_CPU_TOP/u_XSTop/${uvhs_stable_cdc}_UVin_*]
            }
            if {![llength $uvhs_stable_cells]} {
                error "expected ${uvhs_stable_cdc} cells on b0.f2"
            }
            set uvhs_host_path_cells [concat $uvhs_host_path_cells $uvhs_stable_cells]
        }
        unset uvhs_stable_cdc uvhs_stable_cells
        set uvhs_core_int_cdc_cells [concat \
            [uvhs_direct_child_cells $uvhs_soc_prefix core_int_cdc_*] \
            [get_cells -quiet ${uvhs_soc_prefix}core_int_cdc_*_UVin_*]]
        if {![llength $uvhs_core_int_cdc_cells]} {
            error "expected core_int_cdc_* interrupt synchronizer cells on b0.f2"
        }
        set uvhs_host_path_cells [concat $uvhs_host_path_cells $uvhs_core_int_cdc_cells]
        unset uvhs_core_int_cdc_cells

        # Anchor the whole slow SoC hierarchy, including direct logic between
        # its children, so the partitioner cannot route local paths via F2.
        set uvhs_nocmisc_root [get_cells -quiet $uvhs_nocmisc_path]
        if {[llength $uvhs_nocmisc_root] != 1} {
            error "expected one nocMisc root, got [llength $uvhs_nocmisc_root]"
        }
        lappend uvhs_memory_path_cells [lindex $uvhs_nocmisc_root 0]
        foreach domain {sysclk devclk} {
            set uvhs_reset_cells [get_cells -quiet core_def/xilnx_crg/${domain}_rstn]
            if {[llength $uvhs_reset_cells] != 1} {
                set uvhs_reset_cells [get_cells -quiet \
                    core_def/xilnx_crg_UVin_${domain}_rstn_UVin_*_reg*]
                if {[llength $uvhs_reset_cells] != 4} {
                    error "expected ${domain}_rstn cell or four flattened reset synchronizer registers, got [llength $uvhs_reset_cells]"
                }
            }
            set uvhs_config_path_cells [concat $uvhs_config_path_cells $uvhs_reset_cells]
        }
        set uvhs_sync_cells [get_cells -quiet core_def/inter_llc_rstn_sync]
        if {[llength $uvhs_sync_cells] != 1} {
            set uvhs_sync_cells [get_cells -quiet core_def/inter_llc_rstn_sync_UVin_*_reg*]
            if {[llength $uvhs_sync_cells] != 4} {
                error "expected inter_llc_rstn_sync cell or 4 registers, got [llength $uvhs_sync_cells]"
            }
        }
        set uvhs_config_path_cells [concat $uvhs_config_path_cells $uvhs_sync_cells]
        if {$uvhs_async_memctrl_on_f0} {
            # Move difftest_memCtrl LLC-domain logic (everything except h2c) to
            # b0.f0 so the 256-bit LLC->memCtrl->DDR4 AXI path stays local to F0,
            # while difftest_memCtrl/h2c stays on F2 with the high-speed host clock.
            set uvhs_memctrl_f0_cells {}
            foreach uvhs_mc_cell \
                    [uvhs_direct_child_cells core_def/U_CPU_TOP/u_XSTop/difftest_memCtrl/] {
                if {[file tail $uvhs_mc_cell] ne "h2c"} {
                    lappend uvhs_memctrl_f0_cells $uvhs_mc_cell
                }
            }
            if {![llength $uvhs_memctrl_f0_cells]} {
                error "expected non-h2c direct cells below difftest_memCtrl for b0.f0 placement"
            }
            set uvhs_memory_path_cells [concat $uvhs_memory_path_cells $uvhs_memctrl_f0_cells]
            puts "INFO: moved [llength $uvhs_memctrl_f0_cells] non-h2c difftest_memCtrl cells to b0.f0 (keeping difftest_memCtrl/h2c on b0.f2)"
            unset uvhs_memctrl_f0_cells uvhs_mc_cell
        }
        unset domain uvhs_reset_cells uvhs_soc_prefix uvhs_tile_counts \
            uvhs_group_key uvhs_group_pattern uvhs_group_target uvhs_group_cells \
            uvhs_cand uvhs_core_count uvhs_count uvhs_cdc_inst \
            uvhs_cdc_cells uvhs_sync_cells
    } else {
        set uvhs_memory_path_cells [concat $uvhs_memory_path_cells \
            $uvhs_nocmisc_f0_cells]
    }
    set uvhs_ref_rstn_cells [get_cells -quiet core_def/u_difftest_ref_rstn_sync]
    if {![llength $uvhs_ref_rstn_cells]} {
        set uvhs_ref_rstn_cells [get_cells -quiet core_def/u_difftest_ref_rstn_sync_UVin_*_reg*]
    }
    if {[llength $uvhs_ref_rstn_cells]} {
        set uvhs_host_path_cells [concat $uvhs_host_path_cells $uvhs_ref_rstn_cells]
    } elseif {$uvhs_async_llc} {
        error "expected u_difftest_ref_rstn_sync cells on b0.f2"
    }
    unset uvhs_ref_rstn_cells
    if {$uvhs_hostif eq "GBUS"} {
        # XDMA is not instantiated.  Require the GBus host cells that stay on F2.
        set uvhs_missing_gbus_host_cells {}
        foreach uvhs_gbus_host_path_name $uvhs_gbus_host_path_names {
            set uvhs_gbus_host_path_cell \
                [get_cells -quiet $uvhs_gbus_host_path_name]
            if {[llength $uvhs_gbus_host_path_cell] != 1} {
                lappend uvhs_missing_gbus_host_cells \
                    $uvhs_gbus_host_path_name
            }
        }
        if {[llength $uvhs_missing_gbus_host_cells]} {
            error "missing required GBus F2 cells: $uvhs_missing_gbus_host_cells"
        }
    }
    set uvhs_host_path_cells [concat $uvhs_host_path_cells \
        $uvhs_nocmisc_f2_cells]
    set uvhs_f0_cells [concat $uvhs_f0_cells $uvhs_memory_path_cells \
        $uvhs_config_path_cells]
    if {$uvhs_hostif ne "GBUS" || [llength $uvhs_host_path_cells]} {
        create_fpga -name b0.f2 -cells $uvhs_host_path_cells
    }
    puts "INFO: selected XiangShan LLC path: $uvhs_memory_root_cells"
    puts "INFO: nocMisc direct children on b0.f0: $uvhs_nocmisc_f0_names"
    puts "INFO: nocMisc direct children on b0.f2: $uvhs_nocmisc_f2_names"
    puts "INFO: constrain XiangShan host path to b0.f2: $uvhs_host_path_cells"
    if {$uvhs_async_llc} {
        puts "INFO: keep the timer and RTC->LLC CDC queue on b0.f0 and LLC->core CLINT CDC queue on b0.f2"
    } else {
        puts "INFO: keep the complete timer on b0.f0 and the RTC CDC path on b0.f2"
    }
} elseif {[llength $uvhs_xiangshan_cell]} {
    error "expected at most one XiangShan top cell, got [llength $uvhs_xiangshan_cell]"
} else {
    set uvhs_non_kmh_req_names [list core_def/U_CPU_TOP]
    if {$uvhs_hostif eq "GBUS"} {
        set uvhs_non_kmh_req_names [concat $uvhs_non_kmh_req_names $uvhs_gbus_host_path_names]
    } else {
        lappend uvhs_non_kmh_req_names core_def/xdma_ep_i
    }
    if {$uvhs_ddr_on_f2} {
        lappend uvhs_non_kmh_req_names core_def/U_UVHS_UVW_AXI4_TO_DDR4
    }
    set uvhs_non_kmh_f2_cells {}
    set uvhs_non_kmh_missing {}
    foreach uvhs_name $uvhs_non_kmh_req_names {
        set uvhs_matches [get_cells -quiet $uvhs_name]
        if {[llength $uvhs_matches] != 1} {
            lappend uvhs_non_kmh_missing $uvhs_name
        } else {
            lappend uvhs_non_kmh_f2_cells [lindex $uvhs_matches 0]
        }
    }
    if {[llength $uvhs_non_kmh_missing]} {
        error "missing required non-KMH F2 cells: $uvhs_non_kmh_missing"
    }
    set uvhs_non_kmh_cfg_cells [uvhs_existing_cells $uvhs_config_path_names]
    if {$uvhs_ddr_on_f2} {
        # Anchor the entire core_def hierarchy to b0.f2 so top-level glue
        # (data_bridge_i, xilnx_crg, mode_ctrl, clock gates, reset syncs)
        # cannot spill onto b0.f0/b0.f1, which stay kept only for board-fixed
        # UART0 (F1_FMC0) and LED3 (F0_FMC1) connector pins.
        set uvhs_core_def_root [get_cells -quiet {core_def}]
        if {[llength $uvhs_core_def_root] != 1} {
            error "expected one core_def root cell, got [llength $uvhs_core_def_root]"
        }
        create_fpga -name b0.f2 -cells $uvhs_core_def_root
        puts "INFO: single-FPGA non-KMH partition on b0.f2 (DDR on b0.F2_FMC3): $uvhs_core_def_root (verified $uvhs_non_kmh_f2_cells $uvhs_non_kmh_cfg_cells)"
    } else {
        set uvhs_f0_cells [concat $uvhs_f0_cells $uvhs_non_kmh_cfg_cells]
        create_fpga -name b0.f2 -cells $uvhs_non_kmh_f2_cells
        puts "INFO: non-KMH partition with probe enabled (CPU+host on b0.f2, DDR on b0.F0_FMC0): $uvhs_non_kmh_f2_cells"
    }
}
if {[llength $uvhs_f0_cells] > 0} {
    create_fpga -name b0.f0 -cells $uvhs_f0_cells
} else {
    puts "INFO: no DUT cells on b0.f0; leaving it empty"
}
set uvhs_ddr_connector [expr {$uvhs_ddr_on_f2 ? "b0.F2_FMC3" : "b0.F0_FMC0"}]
set_property -name connector -value $uvhs_ddr_connector \
    -objects $uvhs_ddr_cell
set uvhs_bound_ddr_connector \
    [get_property -name connector -objects $uvhs_ddr_cell]
if {$uvhs_bound_ddr_connector ne $uvhs_ddr_connector} {
    error "failed to constrain UVHS DUT DDR to $uvhs_ddr_connector"
}
puts "INFO: constrain UVHS DUT DDR to $uvhs_bound_ddr_connector"
if {[info exists uvhs_memory_path_cells]} {
    puts "INFO: constrain XiangShan memory path to b0.f0: $uvhs_memory_path_cells"
    puts "INFO: constrain XiangShan configuration path to b0.f0: $uvhs_config_path_cells"
}
if {[llength $uvhs_xiangshan_cell] == 1} {
    if {$uvhs_async_llc} {
        set uvhs_llc_clock_enable_net \
            [get_nets -quiet {core_def/llc_clock_gate_enable}]
        if {[llength $uvhs_llc_clock_enable_net] != 1} {
            set uvhs_llc_clock_enable_pin [get_pins -quiet \
                {core_def/U_UVHS_UVW_AXI4_TO_DDR4/ddr4ip_dut_axi_aclk_en}]
            if {[llength $uvhs_llc_clock_enable_pin] == 1} {
                set uvhs_llc_clock_enable_net \
                    [get_nets -quiet -of_objects $uvhs_llc_clock_enable_pin]
            }
        }
        if {[llength $uvhs_llc_clock_enable_net] != 1} {
            error "expected one LLC clock-enable net, got [llength $uvhs_llc_clock_enable_net]"
        }
        assign_route -signals $uvhs_llc_clock_enable_net -path {b0.f2 b0.f0}
        puts "INFO: constrain LLC clock enable to direct b0.f2-b0.f0 route"
    } else {
        set uvhs_clock_enable_net \
            [get_nets -quiet {core_def/difftest_clock_gate_enable}]
        if {[llength $uvhs_clock_enable_net] != 1} {
            if {$uvhs_hostif eq "GBUS"} {
                puts "WARNING: DiffTest clock-enable net is unavailable; skip explicit route"
            } else {
                error "expected one DiffTest clock-enable net, got [llength $uvhs_clock_enable_net]"
            }
        } else {
            assign_route -signals $uvhs_clock_enable_net -path {b0.f2 b0.f0}
            puts "INFO: constrain DiffTest clock enable to direct b0.f2-b0.f0 route"
        }

        set uvhs_syscnt_path core_def/U_CPU_TOP/u_XSTop/soc/nocMisc/syscnt
        set uvhs_syscnt_time_nets [concat \
            [get_nets -quiet ${uvhs_syscnt_path}/time_0*] \
            [get_nets -quiet ${uvhs_syscnt_path}/time_en]]
        if {[llength $uvhs_syscnt_time_nets] != 65} {
            if {$uvhs_hostif eq "GBUS"} {
                puts "WARNING: syscnt time bus is unavailable/optimized (got [llength $uvhs_syscnt_time_nets]); skip explicit route"
            } else {
                error "expected 65 syscnt time nets, got [llength $uvhs_syscnt_time_nets]"
            }
        } else {
            assign_route -signals $uvhs_syscnt_time_nets -path {b0.f2 b0.f0}
            puts "INFO: constrain syscnt time bus to direct b0.f2-b0.f0 route"
        }
    }
}
unset -nocomplain uvhs_ddr_cell uvhs_ddr_connector uvhs_ddr_on_f2 \
    uvhs_probe_enabled uvhs_bound_ddr_connector uvhs_f0_cells \
    uvhs_memory_root_names uvhs_memory_root_cells \
    uvhs_memory_path_names uvhs_memory_path_cells \
    uvhs_config_path_names uvhs_config_path_cells \
    uvhs_host_path_names uvhs_host_path_cells \
    uvhs_gbus_host_path_names uvhs_gbus_host_path_name \
    uvhs_gbus_host_path_cell uvhs_gbus_host_cells uvhs_missing_gbus_host_cells \
    uvhs_non_kmh_req_names uvhs_non_kmh_f2_cells uvhs_non_kmh_missing \
    uvhs_non_kmh_cfg_cells uvhs_core_def_root uvhs_name uvhs_matches uvhs_hostif \
    uvhs_nocmisc_path uvhs_nocmisc_prefix uvhs_nocmisc_f0_anchors \
    uvhs_nocmisc_f2_children uvhs_nocmisc_direct_cells \
    uvhs_nocmisc_direct_names uvhs_nocmisc_f0_cells uvhs_nocmisc_f0_names \
    uvhs_nocmisc_f2_cells uvhs_nocmisc_f2_names uvhs_nocmisc_cell \
    uvhs_nocmisc_relative uvhs_nocmisc_name \
    uvhs_xiangshan_cell uvhs_clock_enable_net uvhs_syscnt_path \
    uvhs_syscnt_time_nets uvhs_async_llc uvhs_async_memctrl_on_f0 uvhs_nocmisc_root \
    uvhs_llc_clock_enable_net uvhs_llc_clock_enable_pin
