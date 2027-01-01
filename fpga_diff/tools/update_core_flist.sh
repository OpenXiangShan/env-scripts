#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage:
  update_core_flist.sh vivado CORE_DIR OUTPUT [--] [RTL_INCLUDE ...]
  update_core_flist.sh uvhs CORE_DIR WORK_DIR CPU OUTPUT [--] [RTL_INCLUDE ...]
EOF
  exit 2
}

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
fpga_diff_dir=$(cd -- "$script_dir/.." && pwd)
source "$script_dir/rtl_filelist_lib.sh"

# Keep RTL_INCLUDE separate for emission, but search it after the core RTL.
collect_rtl_files() {
  local root=$1 exclude=$2 output=$3
  find "$root" -path "$exclude" -prune -o \
    -type f \( -name '*.v' -o -name '*.sv' -o -name '*.vh' -o -name '*.svh' \) \
    -print | LC_ALL=C sort > "$output"
  cp "$output" "$output.all"
  if ((${#rtl_flist_files[@]})); then
    printf '%s\n' "${rtl_flist_files[@]}" >> "$output.all"
  fi
}

module_has_port() {
  local file=$1 module_name=$2 port_name=$3
  [[ -f $file ]] || return 1
  awk -v mod="$module_name" -v port="$port_name" '
    !in_mod && $0 ~ "^[[:space:]]*module[[:space:]]+" mod "([[:space:]#(]|$)" { in_mod = 1 }
    in_mod && $0 ~ ("(^|[^A-Za-z0-9_])" port "([^A-Za-z0-9_]|$)") { found = 1; exit 0 }
    in_mod && $0 ~ /\);/ { exit 1 }
    END { exit(found ? 0 : 1) }
  ' "$file"
}

find_module_in_filelist() {
  local module_name=$1 list_file=$2 source_file
  while IFS= read -r source_file; do
    [[ $source_file != +* && -f $source_file ]] || continue
    if grep -Eq "^[[:space:]]*module[[:space:]]+$module_name([[:space:]#(]|$)" "$source_file"; then
      printf '%s\n' "$source_file"
      return 0
    fi
  done < "$list_file"
  return 1
}

find_difftest_vsrc() {
  local core_dir=$1
  local subdir=$2
  local filename=$3
  local candidate
  for candidate in \
    "$core_dir/../difftest/src/test/vsrc/$subdir/$filename" \
    "$fpga_diff_dir/../../difftest/src/test/vsrc/$subdir/$filename"; do
    if [[ -f $candidate ]]; then
      realpath -e -- "$candidate"
      return 0
    fi
  done
  return 1
}

generate_vivado_filelist() {
  local core_dir=$1
  local output=$2
  local no_diff=${NO_DIFF:-0}
  local fallback_file
  local tmp_dir
  local tmp_output
  shift 2

  [[ -d $core_dir ]] || rtl_flist_fail "CORE_DIR is not a directory: $core_dir"
  core_dir=$(realpath -e -- "$core_dir")
  output=$(realpath -m -- "$output")
  rtl_flist_parse_inputs "$PWD" "$@"

  tmp_dir=$(mktemp -d)
  trap 'rm -rf "$tmp_dir"' RETURN
  collect_rtl_files "$core_dir" "$core_dir/rtl/verification" "$tmp_dir/cpu_files"
  local top_file
  if top_file=$(find_module_in_filelist FpgaTop "$tmp_dir/cpu_files.all") &&
     module_has_port "$top_file" FpgaTop soc_async_clk_in; then
    rtl_flist_fail "Vivado flow does not support async-SoC FpgaTop with soc_async_clk_in in $top_file"
  fi

  # Supply DifftestClockGate.v when DiffTest is enabled if not already copied
  # into build/rtl (DifftestRstSync.v is auto-emitted inline by FpgaTop).
  if [[ $no_diff != 1 ]] && ! grep -Eq '/DifftestClockGate\.v$' "$tmp_dir/cpu_files"; then
    if fallback_file=$(find_difftest_vsrc "$core_dir" common DifftestClockGate.v); then
      printf '%s\n' "$fallback_file" >> "$tmp_dir/cpu_files"
    fi
  fi

  : > "$tmp_dir/rtl_files"
  : > "$tmp_dir/rtl_include_dirs"
  if ((${#rtl_flist_files[@]})); then
    printf '%s\n' "${rtl_flist_files[@]}" > "$tmp_dir/rtl_files"
  fi
  if ((${#rtl_flist_include_dirs[@]})); then
    printf '%s\n' "${rtl_flist_include_dirs[@]}" > "$tmp_dir/rtl_include_dirs"
  fi

  tmp_output=$tmp_dir/cpu_files.tcl
  awk -v var=cpu_files -f "$fpga_diff_dir/core_flist.awk" \
    "$tmp_dir/cpu_files" > "$tmp_output"
  awk -v var=rtl_include_files -f "$fpga_diff_dir/core_flist.awk" \
    "$tmp_dir/rtl_files" >> "$tmp_output"
  awk -v var=rtl_include_dirs -f "$fpga_diff_dir/core_flist.awk" \
    "$tmp_dir/rtl_include_dirs" >> "$tmp_output"
  mkdir -p "$(dirname -- "$output")"
  mv -- "$tmp_output" "$output"
  echo "INFO: generated $output with ${#rtl_flist_files[@]} external RTL files"
}

generate_uvhs_filelist() {
  local core_dir=$1
  local work_dir=$2
  local cpu=$3
  local output=$4
  local core_rtl_dir
  local core_generated_dir
  local module_name
  local source_file
  local fallback_file
  local tmp_dir
  local tmp_output
  local -a required_modules=()
  local -a common_files=(
    RST_SYNC.v
    axi_macros.svh
    core_def_xdma.sv
    fpga_top_debug.sv
    sys_define.vh
    syscfg.v
    syscfg_define.v
    xilnx_crg.v
  )
  shift 4

  local hostif=${DIFFTEST_HOSTIF:-XDMA}
  [[ $hostif == XDMA || $hostif == GBUS ]] ||
    rtl_flist_fail "DIFFTEST_HOSTIF must be XDMA or GBUS: $hostif"
  local platform=${UVHS_PLATFORM:-VU19P}
  [[ $platform == VU19P || $platform == VP1902 ]] ||
    rtl_flist_fail "UVHS_PLATFORM must be VU19P or VP1902: $platform"
  local no_diff=${NO_DIFF:-0}
  [[ $no_diff == 0 || $no_diff == 1 ]] ||
    rtl_flist_fail "NO_DIFF must be 0 or 1: $no_diff"
  if [[ $platform == VP1902 && $no_diff == 0 && $hostif == XDMA ]]; then
    rtl_flist_fail "UVHS_PLATFORM=VP1902 does not support DIFFTEST_HOSTIF=XDMA; use DIFFTEST_HOSTIF=GBUS or NO_DIFF=1"
  fi
  local async_soc=${UVHS_ASYNC_SOC:-0}
  [[ $async_soc == 0 || $async_soc == 1 ]] ||
    rtl_flist_fail "UVHS_ASYNC_SOC must be 0 or 1: $async_soc"
  local tmclk_ratio=${UVHS_TMCLK_CPU_RATIO:-50}
  if [[ $async_soc == 1 ]]; then
    [[ $platform == VU19P ]] ||
      rtl_flist_fail "UVHS_ASYNC_SOC=1 requires UVHS_PLATFORM=VU19P: $platform"
    [[ $hostif == XDMA ]] ||
      rtl_flist_fail "UVHS_ASYNC_SOC=1 requires DIFFTEST_HOSTIF=XDMA: $hostif"
    [[ $no_diff != 1 ]] ||
      rtl_flist_fail "UVHS_ASYNC_SOC=1 does not support NO_DIFF=1"
    if ! [[ $tmclk_ratio =~ ^[1-9][0-9]{0,9}$ ]] || (( 10#$tmclk_ratio > 2147483647 )); then
      rtl_flist_fail "UVHS_TMCLK_CPU_RATIO must be an integer in [1, 2147483647]: $tmclk_ratio"
    fi
  fi

  core_dir=$(realpath -e -- "$core_dir")
  work_dir=$(realpath -e -- "$work_dir")
  core_rtl_dir=$core_dir/rtl
  core_generated_dir=$core_dir/generated-src
  [[ -d $core_rtl_dir ]] || rtl_flist_fail "FPGA release RTL not found: $core_rtl_dir"
  rtl_flist_parse_inputs "$PWD" "$@"

  mkdir -p "$(dirname -- "$output")"
  tmp_dir=$(mktemp -d)
  trap 'rm -rf "$tmp_dir"' RETURN
  tmp_output=$tmp_dir/filelist.f
  collect_rtl_files "$core_rtl_dir" "$core_rtl_dir/verification" "$tmp_dir/cpu_files"
  local fpga_top_file=$core_rtl_dir/FpgaTop.sv
  if [[ ! -f $fpga_top_file ]] || ! grep -Eq '^[[:space:]]*module[[:space:]]+FpgaTop([[:space:]#(]|$)' "$fpga_top_file"; then
    fpga_top_file=$(find_module_in_filelist FpgaTop "$tmp_dir/cpu_files.all" || true)
  fi

  {
    printf '+define+SYNTHESIS\n+define+XIANGSHAN_FPGA\n+define+UVHS\n'
    if [[ $platform == VP1902 ]]; then
      printf '+define+UVHS_VP1902\n'
    fi
    if [[ $no_diff == 1 ]]; then
      printf '+define+NO_DIFF\n'
    else
      host_define=${DIFFTEST_HOST_DEFINE:-}
      if [[ -z $host_define ]]; then
        if [[ $hostif == GBUS ]]; then
          host_define=DIFFTEST_HOST_GBUS
        else
          host_define=DIFFTEST_HOST_XDMA
        fi
      fi
      if [[ $hostif == GBUS && $host_define != DIFFTEST_HOST_GBUS ]] ||
         [[ $hostif == XDMA && $host_define != DIFFTEST_HOST_XDMA ]]; then
        rtl_flist_fail "DIFFTEST_HOST_DEFINE=$host_define does not match DIFFTEST_HOSTIF=$hostif"
      fi
      printf '+define+%s\n' "$host_define"
    fi
    tclsh "$script_dir/cpu_axi_defines.tcl" "$cpu" "$core_rtl_dir/FpgaTop.sv"
    if module_has_port "$fpga_top_file" FpgaTop soc_async_clk_in; then
      [[ $async_soc == 1 ]] ||
        rtl_flist_fail "UVHS_ASYNC_SOC=0 cannot use async-SoC FpgaTop with soc_async_clk_in in $fpga_top_file; set UVHS_ASYNC_SOC=1"
      printf '+define+UVHS_ASYNC_SOC\n+define+DIFFTEST_RTC_CLK_RATIO=%s\n' "$tmclk_ratio"
    elif [[ $async_soc == 1 ]]; then
      rtl_flist_fail "UVHS_ASYNC_SOC=1 requires soc_async_clk_in in FpgaTop (${fpga_top_file:-$core_rtl_dir/FpgaTop.sv})"
    fi
    printf '+define+DDR4_16G_X8\n+define+DQ64\n+define+DDR4_2400\n'
    printf '+define+DQ=64\n+define+MICRON_DDR\n+define+DDR4_16Gbx8\n'
    printf '+define+DDR4\n+define+SRAM_SYN\n+define+DATA_VERSION=0\n'

    printf '+incdir+%s\n' "$core_dir" "$core_rtl_dir"
    if [[ -d $core_generated_dir ]]; then
      printf '+incdir+%s\n' "$core_generated_dir"
    fi
    printf '+incdir+%s/src/rtl/common\n' "$fpga_diff_dir"
    if [[ $no_diff == 0 && $hostif == GBUS ]]; then
      printf '+incdir+%s/uvhs/common\n' "$fpga_diff_dir"
    fi

    # Explicit common RTL list (never sweeps untracked/experimental files)
    for source_file in "${common_files[@]}"; do
      printf '%s/src/rtl/common/%s\n' "$fpga_diff_dir" "$source_file"
    done

    if [[ $no_diff == 0 && ! -f $core_rtl_dir/DifftestClockGate.v ]]; then
      if fallback_file=$(find_difftest_vsrc "$core_dir" common DifftestClockGate.v); then
        printf '%s\n' "$fallback_file"
      fi
    fi

    if [[ $no_diff == 0 && $hostif == GBUS && -d $fpga_diff_dir/uvhs/common ]]; then
      find "$fpga_diff_dir/uvhs/common" -type f \
        \( -name '*.v' -o -name '*.sv' -o -name '*.vh' -o -name '*.svh' \) \
        -print | LC_ALL=C sort
    fi

    if [[ -d $work_dir/rtl/stubs ]]; then
      find "$work_dir/rtl/stubs" -type f -name '*.v' -print | LC_ALL=C sort
    fi

    cat "$tmp_dir/cpu_files"
    if ((${#rtl_flist_include_dirs[@]})); then
      printf '+incdir+%s\n' "${rtl_flist_include_dirs[@]}"
    fi
    if ((${#rtl_flist_files[@]})); then
      printf '%s\n' "${rtl_flist_files[@]}"
    fi
  } > "$tmp_output"

  mv -- "$tmp_output" "$output"

  required_modules=(FpgaTop DifftestRstSync)
  if [[ $no_diff == 0 ]]; then
    required_modules+=(DifftestFpgaCtrl)
  fi
  if [[ $async_soc == 1 ]]; then
    required_modules+=(DifftestAsyncRstSync DifftestClkEnCDC DifftestRtcClkEnCDC)
  fi
  if [[ $no_diff == 0 && $hostif == GBUS ]]; then
    required_modules+=(
      gbus_axilite_cdc
      uvhs_gbus_axi_to_axis
      uvhs_gbus_c2h_dma
      uvhs_gbus_host_wrapper
      uvhs_gbus_z16
      uvhs_generalbd_axilite_bridge
    )
  fi
  for module_name in "${required_modules[@]}"; do
    find_module_in_filelist "$module_name" "$output" >/dev/null ||
      rtl_flist_fail "required module not found: $module_name"
    echo "INFO: found required module: $module_name"
  done
  echo "INFO: generated UVHS file list $output"
}

mode=${1:-}
[[ -n $mode ]] || usage
shift
case $mode in
  vivado)
    [[ $# -ge 2 ]] || usage
    core_dir=$1
    output=$2
    shift 2
    [[ ${1:-} != -- ]] || shift
    generate_vivado_filelist "$core_dir" "$output" "$@"
    ;;
  uvhs)
    [[ $# -ge 4 ]] || usage
    core_dir=$1
    work_dir=$2
    cpu=$3
    output=$4
    shift 4
    [[ ${1:-} != -- ]] || shift
    generate_uvhs_filelist "$core_dir" "$work_dir" "$cpu" "$output" "$@"
    ;;
  *) usage ;;
esac
