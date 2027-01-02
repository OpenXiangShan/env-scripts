################################################################################
# UVHS frontend flow for fpga_diff.
################################################################################

source [file join [file dirname [file normalize [info script]]] flow_common.tcl]

proc uvhs::import_blackbox {module dcp args} {
    if {![file exists $dcp] || [file size $dcp] == 0} {
        error "required blackbox DCP missing or empty for $module: $dcp"
    }

    puts "INFO: set_blackbox $module $dcp"
    uplevel #0 [concat [list set_blackbox -module $module -source_file $dcp] $args]
}

proc uvhs::import_ip {module dcp stub args} {
    foreach {kind file} [list DCP $dcp stub $stub] {
        if {![file exists $file] || [file size $file] == 0} {
            error "required $module $kind missing or empty: $file"
        }
    }

    puts "INFO: set_ip $module $dcp"
    uplevel #0 [concat [list set_ip -module $module -source_file $dcp] $args]
    puts "INFO: read_verilog $stub"
    read_verilog $stub
}

proc uvhs::append_option_once {file line} {
    set data ""
    if {[file exists $file]} {
        set input [open $file r]
        set data [read $input]
        close $input
        foreach existing [split $data "\n"] {
            if {[string trim $existing] eq $line} {
                return
            }
        }
    }

    set output [open $file a]
    if {$data ne "" && ![string match *\n $data]} {
        puts $output ""
    }
    puts $output $line
    close $output
}

# UVHS runtime writemem discovers backdoor instances from these database files;
# the installed release does not expose an equivalent frontend Tcl command.
proc uvhs::register_runtime_memory {working_space inst_path} {
    if {$inst_path eq "" || $inst_path eq "none"} {
        return
    }
    set option_dir [file join $working_space DB Options]
    file mkdir $option_dir
    set option "add_rtl_inst -inst_name $inst_path"
    append_option_once [file join $option_dir option.add_rtl_inst.txt] $option
    append_option_once [file join $option_dir option.txt] $option
    puts "INFO: registered UVHS runtime memory instance $inst_path"
}

proc uvhs::start_frontend_shell_compat {} {
    set helper [uvhs::path shell_compat.sh]
    if {![file isfile $helper]} {
        error "UVHS shell compatibility helper not found: $helper"
    }
    set module_makefile [file join [pwd] hw.dat Synthesis Uvsyn Script module.makefile]
    # Do not let the background compatibility helper keep the frontend output
    # pipe open after uv_shell exits.
    set module_log [file join [pwd] uvhs_module_shell_compat.log]
    exec bash $helper wait-module $module_makefile > $module_log < /dev/null 2>@1 &
    puts "INFO: started UVHS frontend shell compatibility helper"
}

create_working_space -force hw.dat
set_option syn.computeFeCheckSum true

set uvhs_cfg [uvhs::effective_config]
set uvhs_platform [dict get $uvhs_cfg platform]
set uvhs_no_diff [dict get $uvhs_cfg no_diff]
set uvhs_hostif [dict get $uvhs_cfg hostif]
set uvhs_use_gbus_host [dict get $uvhs_cfg use_gbus_host]
set uvhs_virtio [uvhs::env_or_default UVHS_VIRTIO_ENABLE 0]
set uvhs_io_en [expr {[uvhs::env_or_default UVHS_VUART_ENABLE 0] || $uvhs_virtio}]
set uvhs_need_generalbd [expr {$uvhs_use_gbus_host || $uvhs_io_en}]
uvhs::source_platform board.tcl

set_parallel_option -max_threads [uvhs::env_int UVHS_FRONTEND_MAX_THREADS 4 1 32] \
    -max_processes [uvhs::env_int UVHS_FRONTEND_MAX_PROCESSES 16 1 64] -label frontend
set_parallel_option -max_threads 16 -label runtime
if {$uvhs_need_generalbd || $uvhs_platform eq "VP1902"} {
    # Protected-IP and VP1902 liberty-gen worker makefiles use bash-only redirection
    # (`>& exec.log`) and invoke `patched_vivado` (bash syntax with `#!/bin/sh`).
    set ::env(SHELL) /bin/bash
    if {[info exists ::env(UVHS_COMPAT_BIN)] && [file executable [file join $::env(UVHS_COMPAT_BIN) make]]} {
        set ::env(MAKE) [file join $::env(UVHS_COMPAT_BIN) make]
    } else {
        set ::env(MAKE) /usr/bin/make
    }
    set ::env(BASH_ENV) ""
}

set_option global.log.label MEMORY
set_option syn.checkMultiDriver false
set_option syn.multipleDriverConflict WOR
set_option syn.engine uvsyn
if {[uvhs::single_fpga] ne "" || $uvhs_io_en} {
    set uvhs_never_inline_modules {xilnx_crg}
    if {$uvhs_io_en} {
        lappend uvhs_never_inline_modules uvhs_io_subsys uvhs_io_csr_hub
    }
    if {$uvhs_virtio} {
        lappend uvhs_never_inline_modules uvhs_gbus_dma_bridge
    }
    set_option syn.inline.neverModules $uvhs_never_inline_modules
}
set_option time.auto_clock_config true
set_option clock.transform_clock.multi_iteration true
set_option clock.glitch.force_transform true
set_option clock.async_control.force_accept true
set_option time.enable_sign_off true
set_option time.incremental_sign_off true
set_option signal.uhd.sampling_clock.allow_local_clock true

uvhs::apply_gclk_list
set design_top fpga_top_debug
set ddr_inst_path ${design_top}.core_def.U_UVHS_UVW_AXI4_TO_DDR4
uvhs::board::frontend_setup
set probe_script [uvhs::env_or_default UVHS_PROBE_TCL ""]
if {$probe_script ne ""} {
    set probe_script [file normalize $probe_script]
    if {![file isfile $probe_script]} {
        error "UVHS probe script not found: $probe_script"
    }
    puts "INFO: source UVHS probe script $probe_script"
    source $probe_script
}
set_constraint_files [uvhs::path timing.tcl]
foreach reset_port {rstn_sw6 rstn_sw5 rstn_sw4} {
    create_reset -port ${design_top}.${reset_port} -active 0
}

uvhs::import_blackbox blk_mem_gen_0 ./rtl/soc/blk_mem_gen_0.dcp
uvhs::import_blackbox AXI_bridge ./rtl/soc/AXI_bridge.dcp
if {$uvhs_no_diff} {
    puts "INFO: skip DiffTest host blackbox imports for NO_DIFF=1"
} elseif {$uvhs_hostif eq "XDMA"} {
    uvhs::import_blackbox xdma_ep ./rtl/device/pcie/xdma_ep.dcp
}
if {$uvhs_need_generalbd} {
    # GeneralBD must be registered as a UVHS general-bus endpoint. Use the
    # vendor's set_blackbox -generalbd form while retaining clock-enable
    # metadata.
    uvhs::import_blackbox generalBD ./rtl/soc/generalBD.dcp \
        -clock_enable_pairs {i_clk i_clk_en 1} -generalbd
}
if {$uvhs_use_gbus_host} {
    if {$uvhs_platform ne "VP1902"} {
        uvhs::import_blackbox gbus_clk_wiz ./rtl/soc/gbus_clk_wiz.dcp
    } else {
        puts "INFO: VP1902 GBUS uses direct global clock clk7_p; skip gbus_clk_wiz import"
    }
    uvhs::import_blackbox gbus_axilite_cdc ./rtl/soc/gbus_axilite_cdc.dcp
    puts "INFO: skip xdma_ep blackbox import for DiffTest host interface $uvhs_hostif"
}
uvhs::import_blackbox uvw_general_bus \
    ./rtl/soc/uvw_general_bus/uvw_general_bus.dcp \
    -clock_enable_pairs {dut_axi_aclk dut_axi_aclk_en 1}
uvhs::import_ip uvw_axi4_to_ddr4 ./rtl/soc/uvw_axi4_to_ddr4.dcp \
    ./rtl/soc/uvw_axi4_to_ddr4_Stub.v \
    -clock_enable_pairs {ddr4ip_dut_axi_aclk ddr4ip_dut_axi_aclk_en 1} \
    {*}[uvhs::board::ddr_import_args]

foreach bb_spec [split [string trim [uvhs::env_or_default UVHS_EXTRA_BLACKBOXES ""]]] {
    if {$bb_spec eq ""} continue
    set eq_idx [string first "=" $bb_spec]
    if {$eq_idx <= 0 || $eq_idx >= [expr {[string length $bb_spec] - 1}]} {
        error "invalid UVHS_EXTRA_BLACKBOXES entry (expected module=dcp_path): $bb_spec"
    }
    set bb_mod [string range $bb_spec 0 [expr {$eq_idx - 1}]]
    set bb_dcp [string range $bb_spec [expr {$eq_idx + 1}] end]
    uvhs::import_blackbox $bb_mod $bb_dcp
}

set filelist ./rtl/filelist.f
if {![file exists $filelist]} {
    error "required UVHS RTL file list not found: $filelist"
}
read_verilog -f $filelist -mfcu
elaborate_design $design_top
uvhs::start_frontend_shell_compat
synthesize_design -parallel_option frontend
save_working_space
uvhs::register_runtime_memory hw.dat $ddr_inst_path
if {$uvhs_use_gbus_host} {
    set fpga_diff_gbus_clk_file [file join hw.dat fpga_diff_gbus_host_clk_hz]
    set fpga_diff_gbus_clk_fp [open $fpga_diff_gbus_clk_file w]
    puts $fpga_diff_gbus_clk_fp $uvhs::gbus_host_clk_hz
    close $fpga_diff_gbus_clk_fp
    puts "INFO: recorded frontend GBUS_HOST_CLK=$uvhs::gbus_host_clk_hz Hz in $fpga_diff_gbus_clk_file"
}
puts "UVHS_FRONTEND_SUCCESS"
exit
