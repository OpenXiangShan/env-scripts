#!/usr/bin/env bash
set -euo pipefail

check_only=0
if [[ ${1:-} == --check-stamp ]]; then
  check_only=1
  shift
fi
[[ $# == 8 ]] || {
  echo "Usage: $0 [--check-stamp] ORIGIN_DIR WORK_DIR CORE_DIR JOBS FORCE DDR_SOURCE DDR_WIDTH DDR_ECC" >&2
  exit 64
}
: "${UV_ROOT:?UV_ROOT is not set}"
: "${UV_XILINX_VIVADO:?UV_XILINX_VIVADO is not set}"

origin_dir=$1
work_dir=$2
core_dir=$3
jobs=$4
force=$5
ddr_source=$6
ddr_width=$7
ddr_ecc=$8

platform=${UVHS_PLATFORM:-VU19P}
hostif=${DIFFTEST_HOSTIF:-XDMA}
no_diff=${NO_DIFF:-0}
vuart_en=${UVHS_VUART_ENABLE:-0}
[[ $vuart_en =~ ^[01]$ ]] || { echo "ERROR: UVHS_VUART_ENABLE must be 0 or 1" >&2; exit 64; }
virtio_en=${UVHS_VIRTIO_ENABLE:-0}
[[ $virtio_en =~ ^[01]$ ]] || { echo "ERROR: UVHS_VIRTIO_ENABLE must be 0 or 1" >&2; exit 64; }
case "$platform" in
  VU19P) platform_slug=vu19p ;;
  VP1902) platform_slug=vp1902 ;;
  *) echo "ERROR: UVHS_PLATFORM must be VU19P or VP1902, got '$platform'" >&2; exit 64 ;;
esac
case "$hostif" in
  XDMA|GBUS) ;;
  *) echo "ERROR: DIFFTEST_HOSTIF must be XDMA or GBUS, got '$hostif'" >&2; exit 64 ;;
esac
case "$no_diff" in
  0|1) ;;
  *) echo "ERROR: NO_DIFF must be 0 or 1, got '$no_diff'" >&2; exit 64 ;;
esac
if [[ $platform == VP1902 && $no_diff == 0 && $hostif == XDMA ]]; then
  echo "ERROR: UVHS_PLATFORM=VP1902 does not support DIFFTEST_HOSTIF=XDMA; use DIFFTEST_HOSTIF=GBUS or NO_DIFF=1" >&2
  exit 64
fi
case "$ddr_ecc" in
  0|1) ;;
  *) echo "ERROR: DDR_ECC must be 0 or 1" >&2; exit 64 ;;
esac
[[ $ddr_width == 64 || $ddr_width == 256 ]] || {
  echo "ERROR: unsupported UVHS DDR AXI width: $ddr_width" >&2
  exit 1
}

use_gbus_host=0
flash_axi_width=64
xdma_config=none
if [[ $no_diff == 0 && $hostif == GBUS ]]; then
  use_gbus_host=1
  flash_axi_width=256
elif [[ $no_diff == 0 && $hostif == XDMA ]]; then
  xdma_link_width=${XDMA_LINK_WIDTH:-X4}
  xdma_link_width=${xdma_link_width^^}
  case "$xdma_link_width" in
    X4|X8) ;;
    *) echo "ERROR: XDMA_LINK_WIDTH must be X4 or X8, got '$xdma_link_width'" >&2; exit 64 ;;
  esac
  xdma_enable_pf0_bar1=${XDMA_ENABLE_PF0_BAR1:-1}
  xdma_axilite_master_scale=${XDMA_AXILITE_MASTER_SCALE:-Kilobytes}
  xdma_axilite_master_size=${XDMA_AXILITE_MASTER_SIZE:-512}
  xdma_config="${xdma_link_width}:${xdma_enable_pf0_bar1}:${xdma_axilite_master_scale}:${xdma_axilite_master_size}"
fi

# Flash and VirtIO instantiate the same GeneralBus IP; DMA has no width converter.
if [[ $virtio_en == 1 && $flash_axi_width != "$ddr_width" ]]; then
  echo "ERROR: VirtIO requires matching GeneralBus ($flash_axi_width) and CPU AXI ($ddr_width) widths" >&2
  exit 1
fi

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
platform_dir=$script_dir/../platforms/$platform_slug
platform_script=$platform_dir/prepare_ip.sh

require_file() {
  [[ -s $1 ]] || {
    echo "ERROR: required UVHS IP file is missing or empty: $1" >&2
    exit 1
  }
}

require_stub_port() {
  local stub=$1
  local pattern=$2
  local description=$3
  grep -Eq "$pattern" "$stub" || {
    echo "ERROR: generated IP stub has the wrong $description: $stub" >&2
    exit 1
  }
}

patch_json() {
  local src=$1 dst=$2
  shift 2
  python3 - "$src" "$dst" "$@" <<'PY'
import json, pathlib, sys
src, dst = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
data = json.loads(src.read_text())
for item in sys.argv[3:]:
    key, val = item.split("=", 1)
    data[key] = val
dst.write_text(json.dumps(data, indent=2) + "\n")
PY
}

generalbus_stub_has_width() {
  local width=$1 stub=$2
  local last=$((width - 1))
  grep -Eq "output[[:space:]]+\[$last:0\][[:space:]]*dut_axi_wdata" "$stub" &&
    grep -Eq "input[[:space:]]+\[$last:0\][[:space:]]*dut_axi_rdata" "$stub"
}

generalbd_stub_is_256() {
  grep -Eq 'input[[:space:]]+\[255:0\][[:space:]]*gbd_sysbus_i' "$1"
}

sanitize_generalbus_generator() {
  local generator=$1
  sed -i '/os[.]popen.*f_dcp_in.*f_dcp_out/c\    shutil.copy2(f_dcp_in, f_dcp_out)' \
    "$generator"
  sed -i 's|#!/bin/tcsh -f|#!/usr/bin/env bash|; s|#!/bin/tcsh|#!/usr/bin/env bash|' \
    "$generator"
  grep -Fq 'shutil.copy2(f_dcp_in, f_dcp_out)' "$generator"
  grep -Fq '#!/usr/bin/env bash' "$generator"
}

stage_generalbus() {
  local gbus_release=$1
  local data_width=$2
  local label=$3
  rm -rf "$work_dir/rtl/soc/uvw_general_bus"
  mkdir -p "$work_dir/rtl/soc" "$work_dir/rtl/stubs"
  cp -a "$gbus_release" "$work_dir/rtl/soc/uvw_general_bus"
  cp -f "$gbus_release/uvw_general_bus_Stub.v" "$work_dir/rtl/stubs/uvw_general_bus.v"
  echo "INFO: prepared ${data_width}-bit ${label} generalBus DCP"
}

stage_generalbd() {
  local gbd_dcp=$1
  local gbd_stub=$2
  local gbd_resource=$3
  local label=$4
  require_file "$gbd_dcp"
  require_file "$gbd_stub"
  require_file "$gbd_resource"
  require_stub_port "$gbd_stub" \
    'input[[:space:]]+\[255:0\][[:space:]]*gbd_sysbus_i' \
    "${label} GeneralBD sysbus width; expected 256 bits"
  if declare -F platform_verify_generalbd_stub >/dev/null; then
    platform_verify_generalbd_stub "$gbd_stub"
  fi
  mkdir -p "$work_dir/rtl/soc" "$work_dir/rtl/stubs"
  cp -f "$gbd_dcp" "$work_dir/rtl/soc/generalBD.dcp"
  cp -f "$gbd_stub" "$work_dir/rtl/stubs/generalBD.v"
  echo "INFO: prepared ${label} GeneralBD DCP"
}

generate_generalbus() {
  local data_width=$1
  local gbus_source=""
  local gbus_gen=""
  local gbus_generator_name=""
  local gbus_json_name=""
  local gbus_label=""
  platform_generalbus_config "$data_width"
  local gbus_release=$gbus_gen/uvw_general_bus

  require_file "$gbus_source/$gbus_generator_name"
  require_file "$gbus_source/$gbus_json_name"
  if [[ $force == 1 || ! -s $gbus_release/uvw_general_bus.dcp ||
        ! -s $gbus_release/uvw_general_bus_Stub.v ]] ||
      ! generalbus_stub_has_width "$data_width" "$gbus_release/uvw_general_bus_Stub.v"; then
    rm -rf "$gbus_gen"
    mkdir -p "$gbus_gen"
    cp -a "$gbus_source" "$gbus_gen/ip-src"
    local generator=$gbus_gen/ip-src/$gbus_generator_name
    sanitize_generalbus_generator "$generator"
    local json=$gbus_gen/$gbus_json_name
    platform_prepare_generalbus_json "$gbus_source/$gbus_json_name" "$json" \
      "$gbus_gen/ip-src" "$data_width"
    (cd "$gbus_gen" && PATH="$UV_XILINX_VIVADO/bin:$PATH" \
      python3 "$generator" -j "$json")
  fi
  require_file "$gbus_release/uvw_general_bus.dcp"
  require_file "$gbus_release/uvw_general_bus_Stub.v"
  generalbus_stub_has_width "$data_width" "$gbus_release/uvw_general_bus_Stub.v"
  if declare -F platform_verify_generalbus_stub >/dev/null; then
    platform_verify_generalbus_stub "$gbus_release/uvw_general_bus_Stub.v"
  fi
  stage_generalbus "$gbus_release" "$data_width" "$gbus_label"
}

require_file "$platform_script"
# shellcheck source=/dev/null
source "$platform_script"

config_stamp_file=$work_dir/.uvhs_ip_config
expected_stamp=$(printf 'platform=%s\nhostif=%s\nno_diff=%s\nxdma_config=%s\nflash_axi_width=%s\nddr_width=%s\nddr_ecc=%s\n' \
  "$platform" "$hostif" "$no_diff" "$xdma_config" "$flash_axi_width" "$ddr_width" "$ddr_ecc")
# Preserve existing mainline stamps when the optional endpoint is off.
if [[ $vuart_en == 1 ]]; then
  expected_stamp+=$'\nvuart=1'
fi
if [[ $virtio_en == 1 ]]; then
  expected_stamp+=$'\nvirtio=1'
fi
if [[ $check_only == 1 && $force == 1 ]]; then
  exit 0
elif [[ $force == 1 ]]; then
  rm -f "$config_stamp_file" \
    "$work_dir/rtl/stubs"/*.v \
    "$work_dir/rtl/soc/blk_mem_gen_0.dcp" \
    "$work_dir/rtl/soc/AXI_bridge.dcp" \
    "$work_dir/rtl/soc/gbus_clk_wiz.dcp" \
    "$work_dir/rtl/soc/gbus_axilite_cdc.dcp" \
    "$work_dir/rtl/soc/generalBD.dcp" \
    "$work_dir/rtl/soc/uvw_axi4_to_ddr4.dcp" \
    "$work_dir/rtl/soc/uvw_axi4_to_ddr4_Stub.v" \
    "$work_dir/rtl/device/pcie/xdma_ep.dcp"
  rm -rf "$work_dir/rtl/soc/uvw_general_bus"
elif [[ -f $config_stamp_file ]]; then
  actual_stamp=$(cat "$config_stamp_file")
  if [[ $actual_stamp != "$expected_stamp" ]]; then
    echo "ERROR: existing IP config stamp ($config_stamp_file) does not match requested configuration; rerun with UVHS_EXPORT_IP_FORCE=1" >&2
    exit 1
  fi
else
  shopt -s nullglob
  existing_dcps=("$work_dir/rtl/soc"/*.dcp "$work_dir/rtl/device/pcie"/*.dcp)
  shopt -u nullglob
  if ((${#existing_dcps[@]} > 0)); then
    echo "ERROR: existing IP DCPs found without matching $config_stamp_file; rerun with UVHS_EXPORT_IP_FORCE=1" >&2
    exit 1
  fi
fi
if [[ $check_only == 1 ]]; then
  exit 0
fi

# Export the Vivado IP owned by this repository.
vivado=$UV_XILINX_VIVADO/bin/vivado
vivado_args=(
  --origin_dir "$origin_dir" --out_dir "$work_dir"
  --core_dir "$core_dir" --jobs "$jobs"
  --hostif "$hostif"
  --platform "$platform"
  --no_diff "$no_diff"
)
[[ $force != 1 ]] || vivado_args+=(--force)
export VIVADO_HOME=$UV_XILINX_VIVADO XILINX_VIVADO=$UV_XILINX_VIVADO
"$vivado" -mode batch -source "$script_dir/export_vivado_ip.tcl" \
  -tclargs "${vivado_args[@]}"

if [[ $no_diff == 1 ]]; then
  # NO_DIFF omits both XDMA and GBus DiffTest hosts; only the 64-bit
  # generalBus is needed for the UVHS Flash/BootROM loader.
  rm -f "$work_dir/rtl/stubs/xdma_ep.v" \
        "$work_dir/rtl/stubs/generalBD.v" \
        "$work_dir/rtl/stubs/gbus_clk_wiz.v" \
        "$work_dir/rtl/stubs/gbus_axilite_cdc.v"
fi
generate_generalbus "$flash_axi_width"
if [[ $use_gbus_host == 1 || $vuart_en == 1 || $virtio_en == 1 ]]; then
  prepare_generalbd
fi
flash_last_bit=$((flash_axi_width - 1))
require_stub_port "$work_dir/rtl/stubs/AXI_bridge.v" \
  "input[[:space:]]+\[$flash_last_bit:0\][[:space:]]*UVHS_FLASH_AXI_wdata" \
  "AXI_bridge UVHS_FLASH_AXI write data width; expected $flash_axi_width bits (rerun with UVHS_EXPORT_IP_FORCE=1 if switching host interface)"
require_stub_port "$work_dir/rtl/stubs/AXI_bridge.v" \
  "output[[:space:]]+\[$flash_last_bit:0\][[:space:]]*UVHS_FLASH_AXI_rdata" \
  "AXI_bridge UVHS_FLASH_AXI read data width; expected $flash_axi_width bits (rerun with UVHS_EXPORT_IP_FORCE=1 if switching host interface)"

prepare_ddr "$ddr_width"

stamp_tmp="${config_stamp_file}.tmp.$$"
printf '%s\n' "$expected_stamp" >"$stamp_tmp"
mv -f "$stamp_tmp" "$config_stamp_file"
