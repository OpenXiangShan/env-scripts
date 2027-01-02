################################################################################
# Keep the DUT DDR controller on the FPGA and connector of the user DDR card.
################################################################################

namespace eval uvhs::board {}

proc uvhs::board::partition {uvhs_ddr_cell} {
    if {$uvhs_ddr_cell eq ""} {
        error "expected one UVHS DUT DDR instance"
    }

    # Keep the XiangShan memory and configuration paths with the user DDR. Keep
    # the core and DiffTest host path with XDMA. UART pins remain on the
    # physical F1 daughter card.
    set single_fpga [uvhs::single_fpga]
    set uvhs_f0_cells [list $uvhs_ddr_cell]
    set cfg [uvhs::effective_config]
    set uvhs_no_diff [dict get $cfg no_diff]
    set uvhs_hostif [dict get $cfg hostif]
    set uvhs_use_gbus_host [dict get $cfg use_gbus_host]

    # The LLC wrapper name depends on the XiangShan configuration: external-LLC
    # builds instantiate chi_extllc_opt, while the default OpenLLC build uses
    # chi_openllc_opt. Keep the variable root separate from the shared memory
    # path so one partition script works for either netlist and rejects an
    # ambiguous one.
    set uvhs_memory_root_names {
        core_def/U_CPU_TOP/cpu/chi_extllc_opt
        core_def/U_CPU_TOP/cpu/chi_openllc_opt
    }
    if {$uvhs_use_gbus_host} {
        lappend uvhs_memory_root_names core_def/U_CPU_TOP/cpu/l3cacheOpt
    }
    # These blocks are shared memory-path siblings of either LLC root.
    set uvhs_memory_path_names {
        core_def/U_CPU_TOP/cpu/imsic_bus_tops
        core_def/U_CPU_TOP/cpu/widget
        core_def/U_CPU_TOP/cpu/fragmenter
        core_def/U_CPU_TOP/cpu/tl2axi4
        core_def/U_CPU_TOP/cpu/axi4yank
        core_def/U_CPU_TOP/cpu/axi4buf
    }
    set uvhs_nocmisc_path core_def/U_CPU_TOP/cpu/nocMisc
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
    set uvhs_config_path_names $uvhs::config_path_names
    set uvhs_host_path_names {
        core_def/U_CPU_TOP/cpu/core_with_l2
        core_def/U_CPU_TOP/cpu/time_sink
    }
    set uvhs_optional_host_path_names {}
    set uvhs_gbus_host_path_names {}
    if {!$uvhs_no_diff} {
        lappend uvhs_host_path_names \
            core_def/U_CPU_TOP/endpoint \
            core_def/U_CPU_TOP/difftest_cfg \
            core_def/U_CPU_TOP/difftest_host \
            core_def/U_CPU_TOP/difftest_memCtrl
        lappend uvhs_optional_host_path_names core_def/U_CPU_TOP/u_difftest_ctrl
        if {$uvhs_hostif eq "XDMA"} {
            lappend uvhs_host_path_names core_def/xdma_ep_i
        } elseif {$uvhs_hostif eq "GBUS"} {
            # Keep the protected GBus endpoints, AXI-stream H2C converter, and
            # dual-slot C2H engine together with the CPU host path on F2.
            # HostEndpoint and DifftestMemCtrl already cross into
            # difftest_pcie_clock (gbus_host_clk) internally.
            set uvhs_gbus_host_path_names {
                core_def/u_gbus_clk_wiz
                core_def/U_GBUS_HOST/U_GBUS_CONFIG_BRIDGE
                core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc
                core_def/U_GBUS_HOST/U_GBUS_GENERALBD
                core_def/U_GBUS_HOST/U_GBUS_GENERAL_BUS
                core_def/U_GBUS_HOST/U_GBUS_C2H_DMA
                core_def/U_GBUS_HOST/U_GBUS_H2C_AXIS
            }
            set uvhs_host_path_names \
                [concat $uvhs_host_path_names $uvhs_gbus_host_path_names]
        } else {
            error "unsupported DIFFTEST_HOSTIF: $uvhs_hostif"
        }
    }

    set uvhs_gbus_host_cells {}
    if {$uvhs_use_gbus_host} {
        # XDMA is not instantiated. Require the GBus host cells that stay on F2.
        set uvhs_missing_gbus_host_cells {}
        foreach uvhs_gbus_host_path_name $uvhs_gbus_host_path_names {
            set uvhs_gbus_host_path_cell \
                [get_cells -quiet $uvhs_gbus_host_path_name]
            if {[llength $uvhs_gbus_host_path_cell] != 1} {
                lappend uvhs_missing_gbus_host_cells \
                    $uvhs_gbus_host_path_name
            } else {
                lappend uvhs_gbus_host_cells \
                    [lindex $uvhs_gbus_host_path_cell 0]
            }
        }
        if {[llength $uvhs_missing_gbus_host_cells]} {
            error "missing required GBus F2 cells: $uvhs_missing_gbus_host_cells"
        }
    }

    set uvhs_xiangshan_cell [get_cells -quiet {core_def/U_CPU_TOP/cpu/core_with_l2}]
    if {[llength $uvhs_xiangshan_cell] == 1} {
        if {$single_fpga ne ""} {
            error "UVHS_SINGLE_FPGA requires a compact CPU, not XiangShan"
        }
        set uvhs_nocmisc_prefix ${uvhs_nocmisc_path}/
        set uvhs_nocmisc_direct_cells {}
        foreach uvhs_nocmisc_cell \
                [get_cells -quiet ${uvhs_nocmisc_prefix}* -filter !is_leaf] {
            set uvhs_nocmisc_relative [string range $uvhs_nocmisc_cell \
                [string length $uvhs_nocmisc_prefix] end]
            if {$uvhs_nocmisc_relative ne "" &&
                    [string first / $uvhs_nocmisc_relative] == -1} {
                lappend uvhs_nocmisc_direct_cells $uvhs_nocmisc_cell
            }
        }
        set uvhs_nocmisc_direct_cells \
            [lsort -unique $uvhs_nocmisc_direct_cells]
        if {![llength $uvhs_nocmisc_direct_cells]} {
            if {$uvhs_use_gbus_host} {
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

        if {$uvhs_use_gbus_host} {
            set uvhs_memory_root_cells [uvhs::existing_cells $uvhs_memory_root_names]
            if {[llength $uvhs_memory_root_cells] == 0} {
                puts "WARNING: no explicit XiangShan LLC wrapper found; skip LLC partition anchor"
            } elseif {[llength $uvhs_memory_root_cells] > 1} {
                error [format "ambiguous XiangShan LLC paths, got %d: %s" \
                    [llength $uvhs_memory_root_cells] $uvhs_memory_root_cells]
            }
            set uvhs_memory_path_cells [concat $uvhs_memory_root_cells \
                [uvhs::existing_cells $uvhs_memory_path_names]]
            set uvhs_config_path_cells [uvhs::existing_cells $uvhs_config_path_names]
            set uvhs_host_path_cells [uvhs::existing_cells $uvhs_host_path_names]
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
        set uvhs_memory_path_cells [concat $uvhs_memory_path_cells \
            $uvhs_nocmisc_f0_cells]
        set uvhs_host_path_cells [concat $uvhs_host_path_cells \
            [uvhs::existing_cells $uvhs_optional_host_path_names] \
            $uvhs_nocmisc_f2_cells]
        set uvhs_f0_cells [concat $uvhs_f0_cells $uvhs_memory_path_cells \
            $uvhs_config_path_cells]
        if {!$uvhs_use_gbus_host || [llength $uvhs_host_path_cells]} {
            create_fpga -name b0.f2 -cells $uvhs_host_path_cells
        }
        puts "INFO: selected XiangShan LLC path: $uvhs_memory_root_cells"
        puts "INFO: nocMisc direct children on b0.f0: $uvhs_nocmisc_f0_names"
        puts "INFO: nocMisc direct children on b0.f2: $uvhs_nocmisc_f2_names"
        puts "INFO: constrain XiangShan host path to b0.f2: $uvhs_host_path_cells"
        puts "INFO: keep the complete timer on b0.f0 and the RTC CDC path on b0.f2"
    } elseif {[llength $uvhs_xiangshan_cell]} {
        error "expected at most one XiangShan top cell, got [llength $uvhs_xiangshan_cell]"
    } else {
        puts "INFO: skip XiangShan partition constraints for this CPU"
        if {$single_fpga ne "" && $uvhs_use_gbus_host} {
            # UVHS_NO_FLASH_GBUS omits the Flash endpoint on this FPGA.
            set uvhs_config_path_names [lsearch -all -inline -not -exact \
                $uvhs_config_path_names core_def/U_UVHS_FLASH_GBUS]
        } else {
            set uvhs_flash_gbus_cell [get_cells -quiet {core_def/U_UVHS_FLASH_GBUS}]
            if {[llength $uvhs_flash_gbus_cell] != 1} {
                error "expected one UVHS Flash generalBus instance, got [llength $uvhs_flash_gbus_cell]"
            }
        }
        set uvhs_config_path_cells [uvhs::existing_cells $uvhs_config_path_names]
        set uvhs_f0_cells [concat $uvhs_f0_cells $uvhs_config_path_cells]
        if {$single_fpga ne ""} {
            set names {core_def/U_CPU_TOP core_def/xilnx_crg}
            if {!$uvhs_no_diff && $uvhs_hostif eq "XDMA"} {
                lappend names core_def/xdma_ep_i
            }
            foreach name $names {
                set cell [get_cells -quiet $name]
                if {[llength $cell] != 1} {
                    error "expected one single-FPGA cell: $name"
                }
                lappend uvhs_f0_cells [lindex $cell 0]
            }
            lappend uvhs_f0_cells {*}$uvhs_gbus_host_cells
        } elseif {$uvhs_use_gbus_host} {
            create_fpga -name b0.f2 -cells $uvhs_gbus_host_cells
            puts "INFO: constrain GBus host path to b0.f2: $uvhs_gbus_host_cells"
        }
    }

    set io_fpga b0.f0
    set uvhs_ddr_connector b0.F0_FMC0
    set flash_fpga f0
    if {$single_fpga ne ""} {
        set io_fpga $single_fpga
        set tag [string range $single_fpga 3 end]
        set uvhs_ddr_connector b0.[string toupper $tag]_FMC3
        set flash_fpga [expr {$uvhs_use_gbus_host ? "none" : $tag}]
    }
    # Keep the MMIO demux and the peripheral bridge on the same FPGA.
    if {[uvhs::env_or_default UVHS_VUART_ENABLE 0] ||
        [uvhs::env_or_default UVHS_VIRTIO_ENABLE 0]} {
        set io_cell [get_cells -quiet core_def/U_UVHS_IO_SUBSYS]
        if {[llength $io_cell] != 1} {
            error "expected one UVHS IO subsystem on $io_fpga"
        }
        lappend uvhs_f0_cells [lindex $io_cell 0]
        if {$single_fpga eq ""} {
            # Keep dev_clk reset flops with CFG_AXI_bridge_i/UART_ACLK.
            lappend uvhs_f0_cells {*}[uvhs::existing_cells {core_def/xilnx_crg}]
        }
    }
    create_fpga -name $io_fpga -cells $uvhs_f0_cells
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
    }
    if {[info exists uvhs_config_path_cells]} {
        puts "INFO: constrain configuration path to $io_fpga: $uvhs_config_path_cells"
    }

    if {[llength $uvhs_xiangshan_cell] == 1} {
        if {!$uvhs_no_diff} {
            set uvhs_clock_enable_net \
                [get_nets -quiet {core_def/difftest_clock_gate_enable}]
            if {[llength $uvhs_clock_enable_net] != 1} {
                if {$uvhs_use_gbus_host} {
                    puts "WARNING: DiffTest clock-enable net is unavailable; skip explicit route"
                } else {
                    error "expected one DiffTest clock-enable net, got [llength $uvhs_clock_enable_net]"
                }
            } else {
                assign_route -signals $uvhs_clock_enable_net -path {b0.f2 b0.f0}
                puts "INFO: constrain DiffTest clock enable to direct b0.f2-b0.f0 route"
            }
        } else {
            puts "INFO: skip DiffTest clock-enable route for NO_DIFF=1"
        }

        set uvhs_syscnt_path core_def/U_CPU_TOP/cpu/nocMisc/syscnt
        set uvhs_syscnt_time_nets [concat \
            [get_nets -quiet ${uvhs_syscnt_path}/time_0*] \
            [get_nets -quiet ${uvhs_syscnt_path}/time_en]]
        if {[llength $uvhs_syscnt_time_nets] != 65} {
            if {$uvhs_use_gbus_host} {
                puts "WARNING: syscnt time bus is unavailable/optimized (got [llength $uvhs_syscnt_time_nets]); skip explicit route"
            } else {
                error "expected 65 syscnt time nets, got [llength $uvhs_syscnt_time_nets]"
            }
        } else {
            assign_route -signals $uvhs_syscnt_time_nets -path {b0.f2 b0.f0}
            puts "INFO: constrain syscnt time bus to direct b0.f2-b0.f0 route"
        }
    }

    return $flash_fpga
}
