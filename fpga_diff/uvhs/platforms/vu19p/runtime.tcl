namespace eval uvhs::board {}

proc uvhs::board::initialize_board {db_path runtime_to} {
    load_db -db $db_path

    config -connector
    query -connector -type fmc
    query -voltage

    # A release database can lack sign-off defaults. In that case the replay
    # clock values already stored in the database remain active.
    if {[catch {query -clock -default} clock_error]} {
        puts "WARN: retaining database replay clocks: $clock_error"
    } else {
        config -clock -default
    }
    # Keep clk5_p at the system sign-off frequency committed in this runtime DB.
    # It varies with the partition and PnR result, so it must not be hard-coded.
    config -clock -name clk6_p -frequency 50000000
    return [uvhs_query_default_clock_frequency clk5_p]
}
