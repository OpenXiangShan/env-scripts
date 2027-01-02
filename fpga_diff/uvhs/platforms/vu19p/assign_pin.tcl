################################################################################
# Pin assignment for fpga_diff on the VU19P platform.
#
# CPU, PCIe, and low-speed debug I/O use b0.f2. UART0 uses the USB-UART on the
# flash daughter card at b0.F1_FMC0. The user-DDR controller uses b0.f0.
################################################################################

proc pin_name {top port} {
    if {$top eq "" || $top eq "none"} {
        return $port
    }
    return "${top}.${port}"
}

set top [uvhs::env_or_default UVHS_ASSIGN_PIN_TOP fpga_top_debug]
set hostif [string toupper [uvhs::env_or_default DIFFTEST_HOSTIF XDMA]]
set xdma_link_width [string toupper [string trim [uvhs::env_or_default XDMA_LINK_WIDTH X4]]]
if {$xdma_link_width ni {X4 X8}} {
    error "XDMA_LINK_WIDTH must be one of X4/X8, got '$xdma_link_width'"
}
set xdma_lane_count [expr {$xdma_link_width eq "X8" ? 8 : 4}]

set single_fpga [uvhs::single_fpga]
set use_xdma [expr {$hostif eq "XDMA" && [uvhs::env_or_default NO_DIFF 0] != 1}]
if {$single_fpga ne "" && $single_fpga ne "b0.f2" && $use_xdma} {
    error "XDMA PCIe pins exist only on b0.f2; use DIFFTEST_HOSTIF=GBUS for $single_fpga"
}

set apc16_indices {
    101 102 104 105 114 115 117 57
    81 82 84 85 94 95 97 98
    61 62 64 65 74 75 77 78
    118 58 54 55 44 45 41 42
}

# Verified single-ended GPIO pin indexes on UVHS U2 FMC connectors (used only on
# physically uncabled connectors for single-FPGA multi-user slots F0/F1/F3).
set fmc_gpio_indices {
    101 102 105 106 136 137 139 140
    177 178 180 181 224 225 254 255
    257 258 260 261 263 264 266 267
}

switch -- $single_fpga {
    b0.f0 { set gpio_connector b0.F0_FMC1 }
    b0.f1 { set gpio_connector b0.F1_FMC1 }
    b0.f3 { set gpio_connector b0.F3_FMC0 }
    default { set gpio_connector b0.F2_APC16 }
}
set gpio_indices [expr {$gpio_connector eq "b0.F2_APC16" ? $apc16_indices : $fmc_gpio_indices}]

proc apc16_pin {port slot} {
    global top gpio_connector gpio_indices
    assign_pin -port [pin_name $top $port] -connector $gpio_connector -index [lindex $gpio_indices $slot]
}

# Low-speed debug/control pins on a physically uncabled connector.
# rstn_sw* are exported as UVHS global resets and must not also be assign_pin'd.
apc16_pin led0 3
apc16_pin led2 4
if {$single_fpga ne ""} {
    apc16_pin led3 5
    apc16_pin uart0_sout 6
    apc16_pin uart0_sin 7
} else {
    # led3 is driven by the user-DDR calibration status on F0.
    assign_pin -port [pin_name $top led3] -connector b0.F0_FMC1 -index 311
    # UV_FMCH_FLASH drives USB_UART_RX at FMC[270] and receives USB_UART_TX at
    # FMC[311], so the FPGA RX/TX directions map to 270/311 respectively.
    set uvhs_uart0_connector b0.F1_FMC0
    set uvhs_uart0_tx_index 311
    set uvhs_uart0_rx_index 270
    puts "INFO: UART0 pins: TX ${uvhs_uart0_connector}\[$uvhs_uart0_tx_index\], RX ${uvhs_uart0_connector}\[$uvhs_uart0_rx_index\]"
    assign_pin -port [pin_name $top uart0_sout] -connector $uvhs_uart0_connector -index $uvhs_uart0_tx_index
    assign_pin -port [pin_name $top uart0_sin] -connector $uvhs_uart0_connector -index $uvhs_uart0_rx_index
}
apc16_pin uart1_sout 8
apc16_pin uart1_sin 9
apc16_pin uart2_sout 10
apc16_pin uart2_sin 11

apc16_pin JTAG_TCK 12
apc16_pin JTAG_TMS 13
apc16_pin JTAG_TDI 14
apc16_pin JTAG_TDO 15
apc16_pin JTAG_TRSTn 16

apc16_pin SD_CLK 17
apc16_pin SD_CMD 18
apc16_pin SD_DATA0 19
apc16_pin SD_DATA1 20
apc16_pin SD_DATA2 21
apc16_pin SD_DATA3 22
apc16_pin SD_DECT 23

# U2 global clocks are bound automatically via binding.global.clock.list in
# multi-user mode; keep explicit board pins only when binding list is unset.
set uvhs_gclk_list [string trim [uvhs::env_or_default UVHS_GCLK_LIST ""]]
if {$uvhs_gclk_list eq ""} {
    set uvhs_clk_fpga [expr {$single_fpga ne "" ? $single_fpga : "b0.f2"}]
    assign_pin -port [pin_name $top clk6_p] -fpga $uvhs_clk_fpga -pin CA39
    assign_pin -port [pin_name $top clk6_n] -fpga $uvhs_clk_fpga -pin CA40
    assign_pin -port [pin_name $top clk8_p] -fpga $uvhs_clk_fpga -pin G36
    assign_pin -port [pin_name $top clk8_n] -fpga $uvhs_clk_fpga -pin F36
    assign_pin -port [pin_name $top clk5_p] -fpga $uvhs_clk_fpga -pin AW17
    assign_pin -port [pin_name $top clk5_n] -fpga $uvhs_clk_fpga -pin AY17
} else {
    puts "INFO: defer global clock pin binding to UVHS_GCLK_LIST={$uvhs_gclk_list}"
}

# The physical XDMA PCIe ports exist only in XDMA DiffTest mode; GBus and
# NO_DIFF omit XS_XDMA_EP and do not declare them.
if {$use_xdma} {
assign_pin -port [pin_name $top pcie_ep_lnk_up] -connector b0.F2_APC16 -index 58

# XDMA endpoint signals. X4 uses the HGC7 lane group from the Hejian official
# XDMA EP example; bind HGC6 only when X8 is explicitly selected.
puts "INFO: assign XDMA PCIe pins for $xdma_link_width"
assign_pin -port [pin_name $top pcie_ep_gt_ref_clk_p] -connector b0.F2_HGC7 -index 29
assign_pin -port [pin_name $top pcie_ep_gt_ref_clk_n] -connector b0.F2_HGC7 -index 30
assign_pin -port [pin_name $top pcie_ep_perstn] -connector b0.F2_APC16 -index 118

set xdma_rx_connectors {b0.F2_HGC7 b0.F2_HGC7 b0.F2_HGC7 b0.F2_HGC7 b0.F2_HGC6 b0.F2_HGC6 b0.F2_HGC6 b0.F2_HGC6}
set xdma_tx_connectors {b0.F2_HGC7 b0.F2_HGC7 b0.F2_HGC7 b0.F2_HGC7 b0.F2_HGC6 b0.F2_HGC6 b0.F2_HGC6 b0.F2_HGC6}
set xdma_rxp_indices {16 13 4 1 16 13 4 1}
set xdma_rxn_indices {17 14 5 2 17 14 5 2}
set xdma_txp_indices {35 32 23 20 35 32 23 20}
set xdma_txn_indices {36 33 24 21 36 33 24 21}
for {set i 0} {$i < $xdma_lane_count} {incr i} {
    assign_pin -port [pin_name $top [format {pci_ep_rxp[%d]} $i]] -connector [lindex $xdma_rx_connectors $i] -index [lindex $xdma_rxp_indices $i]
    assign_pin -port [pin_name $top [format {pci_ep_rxn[%d]} $i]] -connector [lindex $xdma_rx_connectors $i] -index [lindex $xdma_rxn_indices $i]
    assign_pin -port [pin_name $top [format {pci_ep_txp[%d]} $i]] -connector [lindex $xdma_tx_connectors $i] -index [lindex $xdma_txp_indices $i]
    assign_pin -port [pin_name $top [format {pci_ep_txn[%d]} $i]] -connector [lindex $xdma_tx_connectors $i] -index [lindex $xdma_txn_indices $i]
}
} else {
    puts "INFO: skip physical XDMA PCIe pin assignments (hostif=$hostif, NO_DIFF=[uvhs::env_or_default NO_DIFF 0])"
}

# The vendor DDR DCP declares its PDDR4DME binding through UV_HW_IP metadata.
# UVHS owns those physical pins; assigning clk7 or DDR4_DIMM ports here would
# double-constrain the same daughter-card pads.
puts "INFO: vendor uvw_axi4_to_ddr4 IP owns the PDDR4DME DDR pin assignment"
