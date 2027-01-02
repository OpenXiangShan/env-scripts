# Convert UVHS EDIF to a RapidWright shell and verify every --socket blackbox.

set edif_path ""
set part "xcvu19p-fsva3824-2-e"
set top_mod ""
set out_dir ""
set sockets {}
set discover_module ""
set threads 8

foreach {opt value} $argv {
    if {$value eq ""} { error "Missing value for $opt" }
    switch -- $opt {
        --edif    { set edif_path [file normalize $value] }
        --part    { set part $value }
        --top     { set top_mod $value }
        --out-dir { set out_dir [file normalize $value] }
        --socket  { lappend sockets $value }
        --discover-module { set discover_module $value }
        --threads { set threads $value }
        default   { error "canonical_shell.tcl: unknown argument '$opt'" }
    }
}

if {$edif_path eq "" || $top_mod eq "" || $out_dir eq ""} {
    error "canonical_shell.tcl requires --edif, --top, and --out-dir"
}
if {([llength $sockets] == 0) == ($discover_module eq "")} {
    error "specify either --socket or --discover-module"
}
if {![file isfile $edif_path]} {
    error "Input EDIF not found: $edif_path"
}

set_param general.maxThreads $threads
set_param tcl.collectionResultDisplayLimit 0
file mkdir $out_dir

set_part $part
set unpacked_edf $edif_path
if {[string match *.gz $edif_path]} {
    set unpacked_edf [file join $out_dir "${top_mod}.edf"]
    exec gzip -dc $edif_path > $unpacked_edf
}

read_edif $unpacked_edf
link_design -part $part -top $top_mod

puts "CANONICAL_BB count=[llength [get_cells -hier -quiet -filter {IS_BLACKBOX}]]"

if {$discover_module ne ""} {
    set sockets [lsort [get_cells -hier -quiet -filter "IS_BLACKBOX && REF_NAME == $discover_module"]]
    set fd [open [file join $out_dir sockets.txt] w]
    foreach sock $sockets { puts $fd $sock }
    close $fd
    if {[llength $sockets] == 0} {
        puts "CANONICAL_SHELL_OK sockets=0 pins=0"
        exit 0
    }
}

set expected_pins -1
foreach sock $sockets {
    set c [get_cells -quiet $sock]
    if {[llength $c] != 1} {
        error "Socket instance missing in $top_mod: $sock"
    }
    set np [llength [get_pins -of_objects $c]]
    set is_bb [get_property IS_BLACKBOX $c]
    puts "CANONICAL_SOCKET inst=$sock pins=$np is_bb=$is_bb"
    if {!$is_bb} { error "Socket instance is not a blackbox: $sock" }
    if {$expected_pins < 0} {
        set expected_pins $np
    } elseif {$np != $expected_pins} {
        error "Socket pin count mismatch on $sock: got $np, expected $expected_pins"
    }
}

write_checkpoint -force [file join $out_dir shell.dcp]
write_edif -force [file join $out_dir shell.edf]
puts "CANONICAL_SHELL_OK sockets=[llength $sockets] pins=$expected_pins"
exit
