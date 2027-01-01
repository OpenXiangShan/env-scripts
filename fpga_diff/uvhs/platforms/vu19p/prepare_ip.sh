# VU19P (Hejian U2.2) platform IP preparation hooks sourced by compilation/prepare_ip.sh.

platform_generalbus_config() {
  local data_width=$1
  gbus_source=$UV_ROOT/platform/U2.2/Prototype/ips/uvw_gbus.3.1
  gbus_gen=$work_dir/ip-gen/generalbus_${data_width}
  gbus_generator_name=gen_generalbus_ip.py
  gbus_json_name=uvw_axi3_generalbus.json
  gbus_label=UVHS
}

platform_prepare_generalbus_json() {
  local src_json=$1
  local dst_json=$2
  local ip_loc=$3
  local data_width=$4
  patch_json "$src_json" "$dst_json" \
    "IP_LOCATION=$ip_loc" \
    "DATA_WIDTH=$data_width"
}

prepare_generalbd() {
  local vendor_gbd=$UV_ROOT/platform/U2.2/Prototype/ips/gbd/generalBD
  local vendor_dcp=$vendor_gbd/generalBD.dcp
  local vendor_stub=$vendor_gbd/output/generalBD_stub.v
  local prepare_ip_py=$UV_ROOT/etc/auxtools/prepare_ip/prepare_ip.py
  local gbd_gen=$work_dir/ip-gen/generalbd
  local gbd_release=$gbd_gen/generalBD

  require_file "$vendor_dcp"
  require_file "$prepare_ip_py"
  require_file "$vendor_gbd/script/generalBD.json"
  if [[ $force == 1 || ! -s $gbd_release/generalBD.dcp ||
        ! -s $gbd_release/generalBD_Stub.v ||
        ! -s $gbd_release/generalBD_Resource.txt ]] ||
      ! generalbd_stub_is_256 "$gbd_release/generalBD_Stub.v"; then
    rm -rf "$gbd_gen"
    mkdir -p "$gbd_gen/output"
    local vendor_resource=$vendor_gbd/output/generalBD_resource.v
    if [[ ! -s $vendor_stub || ! -s $vendor_resource ]]; then
      echo "INFO: regenerating GeneralBD synth stub and utilization report from vendor DCP"
      cat >"$gbd_gen/write_stub.tcl" <<'TCL'
set dcp [lindex $argv 0]
set stub [lindex $argv 1]
set resource [lindex $argv 2]
open_checkpoint $dcp
if {$stub ne ""} {
  file mkdir [file dirname $stub]
  write_verilog -force -mode synth_stub $stub
}
if {$resource ne ""} {
  file mkdir [file dirname $resource]
  report_utilization -file $resource
}
close_design
TCL
      local gen_stub=""
      local gen_resource=""
      if [[ ! -s $vendor_stub ]]; then
        gen_stub=$gbd_gen/output/generalBD_stub.v
      else
        cp -f "$vendor_stub" "$gbd_gen/output/generalBD_stub.v"
      fi
      if [[ ! -s $vendor_resource ]]; then
        gen_resource=$gbd_gen/output/generalBD_resource.v
      else
        cp -f "$vendor_resource" "$gbd_gen/output/generalBD_resource.v"
      fi
      "$UV_XILINX_VIVADO/bin/vivado" -mode batch -nojournal -nolog \
        -source "$gbd_gen/write_stub.tcl" \
        -tclargs "$vendor_dcp" "$gen_stub" "$gen_resource"
    else
      cp -f "$vendor_stub" "$gbd_gen/output/generalBD_stub.v"
      cp -f "$vendor_resource" "$gbd_gen/output/generalBD_resource.v"
    fi
    vendor_stub=$gbd_gen/output/generalBD_stub.v
    require_file "$vendor_stub"
    require_file "$gbd_gen/output/generalBD_resource.v"
    cp -f "$vendor_dcp" "$gbd_gen/output/generalBD.dcp"
    patch_json "$vendor_gbd/script/generalBD.json" "$gbd_gen/generalBD.json" \
      "RESOURCE_FILE=$gbd_gen/output/generalBD_resource.v" \
      "STUB_FILE=$gbd_gen/output/generalBD_stub.v" \
      "DCP_FILE=$gbd_gen/output/generalBD.dcp"
    (cd "$gbd_gen" && python3 "$prepare_ip_py" -j "$gbd_gen/generalBD.json" \
      -p U2 --gbd --nolib)
  fi
  stage_generalbd "$gbd_release/generalBD.dcp" "$gbd_release/generalBD_Stub.v" \
    "$gbd_release/generalBD_Resource.txt" UVHS
}

prepare_ddr() {
  local ddr_width=$1
  # Import the externally generated DDR DCP using its canonical work-tree names.
  local ddr_files=(
    rtl/soc/uvw_axi4_to_ddr4.dcp rtl/soc/uvw_axi4_to_ddr4_Stub.v
    script/uvw_axi4_to_ddr4_pblock.tcl script/custom_parts_ddr4_KSM26SES8_2666.csv
  )
  local rel base destination source_file candidate
  for rel in "${ddr_files[@]}"; do
    base=${rel##*/}
    destination=$work_dir/$rel
    source_file=
    for candidate in "$ddr_source/$rel" "$ddr_source/$base"; do
      [[ ! -f $candidate ]] || { source_file=$candidate; break; }
    done
    [[ -n $source_file ]] || source_file=$(find "$ddr_source" -type f -name "$base" -size +0c -print -quit)
    case "$rel" in
      rtl/soc/*) require_file "${source_file:-$ddr_source/$rel}" ;;
    esac
    [[ -z $source_file ]] || { mkdir -p "$(dirname "$destination")"; cp -f "$source_file" "$destination"; }
  done
  for rel in "${ddr_files[@]:0:3}"; do require_file "$work_dir/$rel"; done
  local ddr_stub=$work_dir/rtl/soc/uvw_axi4_to_ddr4_Stub.v
  if gzip -t "$ddr_stub" 2>/dev/null; then
    gzip -dc "$ddr_stub" >"$ddr_stub.decompressed"
    mv -f "$ddr_stub.decompressed" "$ddr_stub"
  fi
  local last_bit=$((ddr_width - 1))
  require_stub_port "$ddr_stub" \
    "input[[:space:]]+\[$last_bit:0\][[:space:]]*ddr4ip_dut_axi_wdata" \
    "DDR AXI write data width; expected $ddr_width bits"
  require_stub_port "$ddr_stub" \
    "output[[:space:]]+\[$last_bit:0\][[:space:]]*ddr4ip_dut_axi_rdata" \
    "DDR AXI read data width; expected $ddr_width bits"
  echo "INFO: verified UVHS DDR DCP AXI data width: $ddr_width"
  python3 "$script_dir/verify_ddr_ip.py" "$ddr_ecc" "$ddr_stub" \
    "$work_dir/rtl/soc/uvw_axi4_to_ddr4.dcp"

  local ddr_pblock=$work_dir/script/uvw_axi4_to_ddr4_pblock.tcl
  local carve_src=$script_dir/ddr_pblock_carve.tcl
  require_file "$carve_src"
  local carve_marker="# FPGA_DIFF_DDR_PBLOCK_CARVE"
  if ! grep -qF "$carve_marker" "$ddr_pblock"; then
    printf '\n' >>"$ddr_pblock"
    cat "$carve_src" >>"$ddr_pblock"
  fi
  grep -qF "$carve_marker" "$ddr_pblock" || {
    echo "ERROR: failed to append DDR pblock carve to $ddr_pblock" >&2
    exit 1
  }
}
