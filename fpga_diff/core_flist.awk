BEGIN{
    if (var == "") var = "cpu_files"
    printf "set %s [list \\\n", var
}
{
    printf " [file normalize \"%s\" ]\\\n", $0
}
END{
    printf "]\n"
}
