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

module_has_port() {
  local file=$1
  local module_name=$2
  local port_name=$3
  [[ -f $file ]] || return 1
  awk -v mod="$module_name" -v port="$port_name" '
    !in_mod && $0 ~ "^[[:space:]]*module[[:space:]]+" mod "([[:space:]#(]|$)" { in_mod = 1 }
    in_mod && $0 ~ ("(^|[^A-Za-z0-9_])" port "([^A-Za-z0-9_]|$)") { found = 1; exit 0 }
    in_mod && $0 ~ /\);/ { exit 1 }
    END { exit(found ? 0 : 1) }
  ' "$file"
}

generate_vivado_filelist() {
  local core_dir=$1
  local output=$2
  local top_module=SimTop
  local tmp_dir
  local tmp_output
  shift 2

  [[ -d $core_dir ]] || rtl_flist_fail "CORE_DIR is not a directory: $core_dir"
  core_dir=$(realpath -e -- "$core_dir")
  output=$(realpath -m -- "$output")
  if [[ ${NO_DIFF:-0} == 1 ]]; then
    top_module=XSTop
  fi
  rtl_flist_parse_inputs "$PWD" "$@"

  tmp_dir=$(mktemp -d)
  trap 'rm -rf "$tmp_dir"' RETURN
  find "$core_dir" -path "$core_dir/rtl/verification" -prune -o \
    -type f \( -name '*.v' -o -name '*.sv' -o -name '*.vh' -o -name '*.svh' \) \
    -print | LC_ALL=C sort > "$tmp_dir/cpu_files"
  local top_file
  while IFS= read -r top_file; do
    if module_has_port "$top_file" "$top_module" io_soc_async_clock; then
      rtl_flist_fail "Vivado flow does not support async-SoC RTL with io_soc_async_clock in $top_file"
    fi
  done < <(grep -E "/${top_module}\.s?v$" "$tmp_dir/cpu_files" || true)
  : > "$tmp_dir/rtl_files"
  : > "$tmp_dir/rtl_include_dirs"
  if ((${#rtl_flist_files[@]})); then
    printf '%s\n' "${rtl_flist_files[@]}" > "$tmp_dir/rtl_files"
  fi
  if ((${#rtl_flist_include_dirs[@]})); then
    printf '%s\n' "${rtl_flist_include_dirs[@]}" > "$tmp_dir/rtl_include_dirs"
  fi

  tmp_output=$tmp_dir/cpu_files.tcl
  awk -v var=cpu_files -v detect_simtop_dma=1 -v top_module="$top_module" \
    -f "$fpga_diff_dir/core_flist.awk" \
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
  local found
  local tmp_dir
  local tmp_output
  local -a required_modules=()
  shift 4

  local hostif=${DIFFTEST_HOSTIF:-XDMA}
  [[ $hostif == XDMA || $hostif == GBUS ]] ||
    rtl_flist_fail "DIFFTEST_HOSTIF must be XDMA or GBUS: $hostif"
  local async_soc=${UVHS_ASYNC_SOC:-0}
  [[ $async_soc == 0 || $async_soc == 1 ]] ||
    rtl_flist_fail "UVHS_ASYNC_SOC must be 0 or 1: $async_soc"
  if [[ $async_soc == 1 ]]; then
    [[ $hostif == XDMA ]] ||
      rtl_flist_fail "UVHS_ASYNC_SOC=1 requires DIFFTEST_HOSTIF=XDMA: $hostif"
    [[ ${NO_DIFF:-0} != 1 ]] ||
      rtl_flist_fail "UVHS_ASYNC_SOC=1 does not support NO_DIFF=1"
    local tmclk_ratio=${UVHS_TMCLK_CPU_RATIO:-50}
    if ! [[ $tmclk_ratio =~ ^[1-9][0-9]*$ ]] ||
       ! (( ${#tmclk_ratio} < 10 || (${#tmclk_ratio} == 10 && 10#$tmclk_ratio <= 2147483647) )); then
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

  {
    printf '+define+SYNTHESIS\n+define+XIANGSHAN_FPGA\n+define+UVHS\n'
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
    tclsh "$script_dir/cpu_axi_defines.tcl" "$cpu"
    printf '+define+DDR4_16G_X8\n+define+DQ64\n+define+DDR4_2400\n'
    printf '+define+DQ=64\n+define+MICRON_DDR\n+define+DDR4_16Gbx8\n'
    printf '+define+DDR4\n+define+SRAM_SYN\n+define+DATA_VERSION=0\n'
    if [[ $cpu == nutshell ]]; then
      printf '+define+CPU_NUTSHELL\n'
    fi
    if [[ $cpu == kmh ]] &&
      grep -Eq '^[[:space:]]*(input|output)[[:space:]].*dma_awready' "$core_rtl_dir/SimTop.sv"; then
      printf '+define+CONFIG_SIMTOP_HAS_DMA\n'
    fi
    if [[ $async_soc == 1 ]]; then
      module_has_port "$core_rtl_dir/SimTop.sv" SimTop io_soc_async_clock ||
        rtl_flist_fail "UVHS_ASYNC_SOC=1 requires io_soc_async_clock in $core_rtl_dir/SimTop.sv"
      local wrapper_file="$fpga_diff_dir/src/rtl/$cpu/SimTop_wrapper.sv"
      [[ -f $wrapper_file ]] && module_has_port "$wrapper_file" SimTop_wrapper soc_async_clock ||
        rtl_flist_fail "UVHS_ASYNC_SOC=1 requires soc_async_clock in $wrapper_file (unsupported CPU=$cpu)"
      printf '+define+UVHS_ASYNC_SOC\n'
      printf '+define+UVHS_TMCLK_CPU_RATIO=%s\n' "$tmclk_ratio"
    elif [[ -f "$core_rtl_dir/SimTop.sv" ]] &&
      module_has_port "$core_rtl_dir/SimTop.sv" SimTop io_soc_async_clock; then
      rtl_flist_fail "UVHS_ASYNC_SOC=0 cannot use async-SoC RTL with io_soc_async_clock in $core_rtl_dir/SimTop.sv; set UVHS_ASYNC_SOC=1"
    fi

    printf '+incdir+%s\n' "$core_dir" "$core_rtl_dir"
    if [[ -d $core_generated_dir ]]; then
      printf '+incdir+%s\n' "$core_generated_dir"
    fi
    printf '+incdir+%s/src/rtl/common\n' "$fpga_diff_dir"
    if [[ $hostif == GBUS ]]; then
      printf '+incdir+%s/uvhs/common\n' "$fpga_diff_dir"
    fi

    find "$fpga_diff_dir/src/rtl/common" -type f \
      \( -name '*.v' -o -name '*.sv' -o -name '*.vh' -o -name '*.svh' \) \
      ! -name 'u0_xdma.v' -print | LC_ALL=C sort
    if [[ $hostif == GBUS && -d $fpga_diff_dir/uvhs/common ]]; then
      find "$fpga_diff_dir/uvhs/common" -type f \
        \( -name '*.v' -o -name '*.sv' -o -name '*.vh' -o -name '*.svh' \) \
        -print | LC_ALL=C sort
    fi
    if [[ -d $work_dir/rtl/stubs ]]; then
      find "$work_dir/rtl/stubs" -type f -name '*.v' -print | LC_ALL=C sort
    fi
    if [[ -d $fpga_diff_dir/src/rtl/$cpu ]]; then
      find "$fpga_diff_dir/src/rtl/$cpu" -type f \
        \( -name '*.v' -o -name '*.sv' -o -name '*.vh' -o -name '*.svh' \) \
        -print | LC_ALL=C sort
    fi
    find "$core_rtl_dir" -type f \
      \( -name '*.v' -o -name '*.sv' -o -name '*.vh' -o -name '*.svh' \) \
      -print | LC_ALL=C sort
    if ((${#rtl_flist_include_dirs[@]})); then
      printf '+incdir+%s\n' "${rtl_flist_include_dirs[@]}"
    fi
    if ((${#rtl_flist_files[@]})); then
      printf '%s\n' "${rtl_flist_files[@]}"
    fi
  } > "$tmp_output"

  mv -- "$tmp_output" "$output"
  case $cpu in
    kmh|nutshell) required_modules=(SimTop) ;;
    nanhu) required_modules=(XlnFpgaTop) ;;
  esac
  if [[ ${NO_DIFF:-0} != 1 ]]; then
    required_modules+=(cdc_rstn_sync)
  fi
  if [[ $async_soc == 1 ]]; then
    required_modules+=(clk_en_cdc rtc_clk_en_cdc)
  fi
  if [[ $hostif == GBUS ]]; then
    required_modules+=(
      uvhs_async_fifo
      uvhs_axilite_cdc_bridge
      uvhs_gbus_axi_to_axis
      uvhs_gbus_c2h_dma
      uvhs_gbus_host_wrapper
      uvhs_gbus_z16
      uvhs_generalbd_axilite_bridge
    )
  fi
  for module_name in "${required_modules[@]}"; do
    found=0
    while IFS= read -r source_file; do
      [[ $source_file != +* && -f $source_file ]] || continue
      if grep -Eq "^[[:space:]]*module[[:space:]]+$module_name([[:space:]#(]|$)" "$source_file"; then
        found=1
        break
      fi
    done < "$output"
    [[ $found == 1 ]] || rtl_flist_fail "required module not found: $module_name"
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
