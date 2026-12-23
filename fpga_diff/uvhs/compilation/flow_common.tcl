namespace eval uvhs {
    variable script_dir [file dirname [file normalize [info script]]]

    proc path {name} {
        variable script_dir
        return [file join $script_dir $name]
    }

    proc env_or_default {name default} {
        if {[info exists ::env($name)] && $::env($name) ne ""} {
            return $::env($name)
        }
        return $default
    }

    proc source_required {name} {
        set file [path $name]
        if {![file exists $file]} {
            error "required UVHS flow file not found: $file"
        }
        puts "INFO: source $file"
        uplevel #0 [list source $file]
    }

    proc validate_flag {label value} {
        if {$value ni {0 1}} {
            error "$label must be 0 or 1, got '$value'"
        }
        return $value
    }

    proc validate_positive_int32 {label value} {
        if {![regexp {^[1-9][0-9]*$} $value] || $value > 2147483647} {
            error "$label must be an integer in \[1, 2147483647\], got '$value'"
        }
        return $value
    }

    proc write_stamp {path label value} {
        set fp [open $path w]
        puts $fp $value
        close $fp
        puts "INFO: recorded $label=$value in $path"
    }

    proc resolve_frontend_stamp {path env_name validator {env_override ""}} {
        if {![file isfile $path]} {
            error "missing frontend metadata stamp $path; rerun uvhs_frontend"
        }
        set fp [open $path r]
        set frontend_val [string trim [read $fp]]
        close $fp
        $validator "recorded frontend $env_name" $frontend_val
        if {$env_override ne ""} {
            $validator $env_name $env_override
            if {$env_override ne $frontend_val} {
                error [format \
                    "backend %s=%s does not match frontend value %s recorded in %s" \
                    $env_name $env_override $frontend_val $path]
            }
        }
        set ::env($env_name) $frontend_val
        puts "INFO: using frontend/backend $env_name=$frontend_val (from $path)"
        return $frontend_val
    }
}
