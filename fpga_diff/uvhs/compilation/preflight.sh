#!/usr/bin/env bash
set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }
require_files() {
  local file
  for file; do [[ -f $file ]] || die "file not found: $file"; done
}
require_exec() {
  local file
  for file; do [[ -f $file && -x $file ]] || die "executable not found: $file"; done
}
split_list() {
  local -n result=$1
  local fields item
  IFS=$' \t,' read -ra fields <<< "$2"
  result=()
  for item in "${fields[@]}"; do
    [[ -n $item ]] || continue
    result+=("$item")
  done
}

mode=${UVHS_PREFLIGHT_MODE-compile}
case $mode in
  compile) default_gb=20 ;;
  runtime) default_gb=5 ;;
  *) die 'UVHS_PREFLIGHT_MODE must be compile or runtime' ;;
esac
platform=${UVHS_PLATFORM-VU19P}
hostif=${DIFFTEST_HOSTIF-XDMA}
no_diff=${NO_DIFF-0}
case $platform in
  VU19P) shell_bin=uv_shell; device=U2.2; keep=${UVHS_KEEP_FPGAS-'b0.f0 b0.f1 b0.f2'} ;;
  VP1902) shell_bin=uvhs2_shell; device=V1; keep=${UVHS_KEEP_FPGAS-b0.f3} ;;
  *) die 'UVHS_PLATFORM must be VU19P or VP1902' ;;
esac
[[ $no_diff == 0 || $no_diff == 1 ]] || die 'NO_DIFF must be 0 or 1'
[[ $hostif == XDMA || $hostif == GBUS ]] || die 'DIFFTEST_HOSTIF must be XDMA or GBUS'
if [[ $platform == VP1902 && $no_diff == 0 && $hostif == XDMA ]]; then
  die 'VP1902 does not support XDMA; use DIFFTEST_HOSTIF=GBUS or NO_DIFF=1'
fi
async_soc=${UVHS_ASYNC_SOC-0}
tmclk_ratio=${UVHS_TMCLK_CPU_RATIO-50}
[[ $async_soc == 0 || $async_soc == 1 ]] || die "UVHS_ASYNC_SOC must be 0 or 1: $async_soc"
if ! [[ $tmclk_ratio =~ ^[1-9][0-9]{0,9}$ ]] || (( 10#$tmclk_ratio > 2147483647 )); then
  die "UVHS_TMCLK_CPU_RATIO must be an integer in [1, 2147483647], got $tmclk_ratio"
fi
if [[ $async_soc == 1 && ( $platform != VU19P || $hostif != XDMA || $no_diff == 1 ) ]]; then
  die 'UVHS_ASYNC_SOC=1 requires UVHS_PLATFORM=VU19P, DIFFTEST_HOSTIF=XDMA, and NO_DIFF=0'
fi
if [[ $async_soc == 1 && ${UVHS_RAPIDWRIGHT-auto} == on ]]; then
  die 'UVHS_ASYNC_SOC=1 does not support UVHS_RAPIDWRIGHT=on; use UVHS_RAPIDWRIGHT=off or auto'
fi
[[ ${UVHS_SHELL_BIN-$shell_bin} == "$shell_bin" ]] || die "UVHS_SHELL_BIN must be $shell_bin for $platform"

root=$(cd "$(dirname "$0")/../.." && pwd)
board=$root/uvhs/platforms/${platform,,}
tools=(bash python3 gzip ldconfig)
if [[ $mode == compile ]]; then
  tools+=(sha256sum tclsh)
fi
for tool in "${tools[@]}"; do
  PATH="$PATH:/sbin:/usr/sbin" command -v "$tool" >/dev/null || die "command not found: $tool"
done
[[ -d ${UV_ROOT:-} ]] || die 'UV_ROOT must name a directory'
[[ -d $UV_ROOT/platform/$device ]] || die "directory not found: $UV_ROOT/platform/$device"
require_exec "$UV_ROOT/bin/$shell_bin" "$UV_ROOT/bin/uv_shell_exec" "$root/uvhs/runtime/uv_shell_exec_compat.sh"
require_files "$board/runtime.tcl"
[[ -n ${UV_LICENSE:-} && $UV_LICENSE != *: && $UV_LICENSE != *$'\n'* ]] || die 'empty UV_LICENSE or license entry'
IFS=: read -ra licenses <<< "$UV_LICENSE"
for license in "${licenses[@]}"; do
  [[ $license =~ ^[0-9]+@[^@[:space:]/]+$ || ( -f $license && -s $license ) ]] || die 'invalid UV_LICENSE entry'
done

if [[ $platform == VP1902 ]]; then
  split_list fpgas "${keep,,}"
  if [[ ! ${fpgas[*]} =~ ^b[0-9]+\.f[0-9]+$ &&
        ${fpgas[*]} != 'b0.f2 b0.f3' && ${fpgas[*]} != 'b0.f3 b0.f2' ]]; then
    die 'UVHS_KEEP_FPGAS must be one VP1902 FPGA or b0.f2 and b0.f3'
  fi
  split_list clocks "${UVHS_VP1902_GLOBAL_CLOCKS-14 15 16 17}"
  declare -A used=()
  for clock in "${clocks[@]}"; do
    [[ $clock =~ ^[0-9]{1,2}$ ]] && (( 10#$clock <= 31 )) || die "invalid UVHS_VP1902_GLOBAL_CLOCKS entry: $clock"
    clock=$((10#$clock))
    [[ ! ${used[$clock]+set} ]] || die "duplicate global clock: $clock"
    used[$clock]=1
  done
  min_clocks=4
  [[ $no_diff == 0 ]] || min_clocks=3
  (( ${#used[@]} >= min_clocks )) || die 'too few UVHS_VP1902_GLOBAL_CLOCKS'
fi

if [[ $mode == compile ]]; then
  : "${CPU:?CPU is not set}" "${UV_XILINX_VIVADO:?UV_XILINX_VIVADO is not set}"
  [[ -d ${CORE_DIR:-} ]] || die 'CORE_DIR must name a directory'
  compile=$root/uvhs/compilation
  require_exec "$UV_XILINX_VIVADO/bin/vivado" "$root/tools/update_core_flist.sh" \
    "$compile"/{shell_compat,patched_vivado_compat,prepare_ip}.sh
  require_files "$compile"/{anchor_manager.py,patch_pnr_knobs.py,vivado_pre_opt.tcl} \
    "$board"/{board.tcl,assemble.tcl,partition.tcl,prepare_ip.sh}
  if [[ $platform == VU19P ]]; then
    [[ -d ${UVHS_TEMPLATE_DIR:-}/script && -n ${UVHS_TEMPLATE_DIR:-} ]] || die 'missing UVHS_TEMPLATE_DIR/script'
    [[ -d ${UVHS_UVW_AXI4_TO_DDR4_SRC:-} ]] || die 'UVHS_UVW_AXI4_TO_DDR4_SRC must name a directory'
    require_files "$board/assign_pin.tcl" "$UVHS_TEMPLATE_DIR"/{Makefile,script/1B_4F_HGC_assemble.tcl}
  elif [[ $no_diff == 0 ]]; then
    require_files "$UV_ROOT/platform/U2.2/Prototype/ips/gbd/generalBD/rtl/generalBD.v" \
      "$UV_ROOT/platform/V1/Prototype/ips/gbd/prepare_ip.py"
  fi
  if [[ ${UVHS_PNR_GEN_ONLY:-0} != 1 && -n ${UVHS_PNR_INCR_DCP:-} ]]; then
    [[ -s $UVHS_PNR_INCR_DCP ]] || die "missing or empty incremental DCP: $UVHS_PNR_INCR_DCP"
  fi
  [[ -z ${UVHS_PROBE_TCL:-} ]] || require_files "$UVHS_PROBE_TCL"
fi

min_gb=${UVHS_PREFLIGHT_MIN_FREE_GB:-$default_gb}
[[ $min_gb =~ ^[0-9]+$ ]] || die 'UVHS_PREFLIGHT_MIN_FREE_GB must be a non-negative integer'
if (( 10#$min_gb > 0 )); then
  command -v df >/dev/null || die 'command not found: df'
  for dir in "${UVHS_STAGE_DIR:-}" "${FPGA_BIT_ARTIFACT_DIR:-}" "${UVHS_WORK_DIR:-}"; do
    [[ -n $dir ]] || continue
    while [[ ! -d $dir ]]; do
      parent=$(dirname -- "$dir")
      [[ $parent != "$dir" ]] || break
      dir=$parent
    done
    free_kb=$(df -Pk "$dir" | awk 'NR == 2 {print $4}')
    [[ $free_kb =~ ^[0-9]+$ ]] && (( free_kb / 1048576 >= 10#$min_gb )) || \
      die "need $min_gb GiB free at $dir (available: $(( ${free_kb:-0} / 1048576 )) GiB)"
  done
fi

query_slots() {
  local args=(-rt_shell -workdir)
  if [[ $shell_bin == uvhs2_shell ]]; then
    args=(-t runtime -device V1 -work)
  fi

  local runner=(bash -s --)
  if [[ -n ${FPGA_RUNTIME:-} ]]; then
    command -v ssh >/dev/null || die 'command not found: ssh'
    runner=(ssh -o BatchMode=yes -o ConnectTimeout=10 "$FPGA_RUNTIME" bash -s --)
  fi
  # Keep paths on stdin: ssh joins command arguments with spaces.
  {
    printf 'export UV_ROOT=%q UV_LICENSE=%q\n' "$UV_ROOT" "$UV_LICENSE"
    cat <<'BASH'
set -euo pipefail
shell_bin=$1
shift
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir work
printf 'query -fpgas -all\nexit 0\n' > query.tcl
"$UV_ROOT/bin/$shell_bin" "$@" "$PWD/work" -script "$PWD/query.tcl" </dev/null
BASH
  } | "${runner[@]}" "$shell_bin" "${args[@]}"
}

check_runtime=${UVHS_PREFLIGHT_CHECK_RUNTIME-0}
[[ $check_runtime == 0 || $check_runtime == 1 ]] || die 'UVHS_PREFLIGHT_CHECK_RUNTIME must be 0 or 1'
if [[ $check_runtime == 1 ]]; then
  split_list slots "${UVHS_RUNTIME_TO:-$keep}"
  (( ${#slots[@]} )) || die 'empty runtime target list'
  declare -A seen_slots=()
  for slot in "${slots[@]}"; do
    norm=${slot,,}
    [[ $norm =~ ^b[0-9]+\.f[0-9]+$ ]] || die "invalid runtime target FPGA: $slot"
    [[ ! ${seen_slots[$norm]+set} ]] || die "duplicate runtime target FPGA: $slot"
    seen_slots[$norm]=1
  done
  report=$(query_slots)
  for slot in "${slots[@]}"; do
    row=$(awk -v id="${slot,,}" 'tolower($3) == id {print tolower($0); exit}' <<< "$report")
    [[ -n $row ]] || die "target FPGA $slot not found in query -fpgas -all"
    [[ $row =~ [[:space:]]link[[:space:]]+down[[:space:]]+false([[:space:]]|$) ]] || die "target FPGA $slot appears occupied: $row"
  done
fi
echo "INFO: UVHS $platform $mode preflight passed"
