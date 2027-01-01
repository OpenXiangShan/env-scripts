# VP1902 (Hejian V1) platform IP preparation hooks sourced by compilation/prepare_ip.sh.

VP1902_PART="xcvp1902-vsva6865-2MP-e-S"

platform_generalbus_config() {
  local data_width=$1
  gbus_source=$UV_ROOT/platform/V1/Prototype/ips/gbus
  gbus_gen=$work_dir/ip-gen/generalbus_vp1902_${data_width}
  gbus_generator_name=gen_general_bus_ip.py
  gbus_json_name=uvw_general_bus.json
  gbus_label="VP1902 UVHS"
}

platform_prepare_generalbus_json() {
  local src_json=$1
  local dst_json=$2
  local ip_loc=$3
  local data_width=$4
  patch_json "$src_json" "$dst_json" \
    "PLATFORM_PART=$VP1902_PART" \
    "IP_LOCATION=$ip_loc" \
    "PRJ_LOCATION=./" \
    "AXI_VER=3" \
    "NUM_PORT=1" \
    "ADDR_WIDTH=28" \
    "ID_WIDTH=8" \
    "DATA_WIDTH=$data_width"
}

platform_verify_generalbus_stub() {
  local stub=$1
  require_stub_port "$stub" \
    'output[[:space:]]+\[31:0\][[:space:]]*dut_axi_awaddr' \
    'VP1902 generalBus AXI address width; expected 32 bits'
  require_stub_port "$stub" \
    'output[[:space:]]+\[3:0\][[:space:]]*dut_axi_awlen' \
    'VP1902 generalBus AXI3 len width; expected 4 bits'
}

platform_verify_generalbd_stub() {
  local stub=$1
  require_stub_port "$stub" \
    'output[[:space:]]+o_wr_en' \
    'VP1902 GeneralBD handshake interface (o_wr_en)'
  grep -Fq 'targetPlatform:<V1>' "$stub" || {
    echo "ERROR: VP1902 GeneralBD stub missing targetPlatform:<V1>" >&2
    exit 1
  }
}

prepare_generalbd() {
  # Synthesize the handshake generalBD RTL for VP1902 using xpm_memory_tdpram
  # and wrap it with V1 targetPlatform metadata so uvhs_gbus_host_wrapper.sv
  # and fpga-gbus-relay stay identical across VU19P and VP1902.
  local u2_gbd=$UV_ROOT/platform/U2.2/Prototype/ips/gbd/generalBD
  local vp1902_prepare_ip_py=$UV_ROOT/platform/V1/Prototype/ips/gbd/prepare_ip.py
  local gbd_gen=$work_dir/ip-gen/generalbd_vp1902
  local gbd_release=$gbd_gen/generalBD
  local ram_rtl=$platform_dir/ip/dual_port_ram.v
  local synth_tcl=$platform_dir/ip/synth_gbd.tcl

  require_file "$u2_gbd/rtl/generalBD.v"
  require_file "$u2_gbd/rtl/sys_bram_ctrl.v"
  require_file "$u2_gbd/rtl/dut_bram_ctrl.v"
  require_file "$u2_gbd/rtl/tick_cnt.v"
  require_file "$u2_gbd/script/generalBD.json"
  require_file "$vp1902_prepare_ip_py"
  require_file "$ram_rtl"
  require_file "$synth_tcl"

  if [[ $force == 1 || ! -s $gbd_release/generalBD.dcp ||
        ! -s $gbd_release/generalBD_stub.vp ||
        ! -s $gbd_release/generalBD_Resource.txt ]] ||
      ! generalbd_stub_is_256 "$gbd_release/generalBD_stub.vp"; then
    rm -rf "$gbd_gen"
    mkdir -p "$gbd_gen/output"
    "$UV_XILINX_VIVADO/bin/vivado" -mode batch -nojournal -nolog \
      -source "$synth_tcl" \
      -tclargs "$u2_gbd/rtl" "$gbd_gen/output" "$ram_rtl" "$VP1902_PART"
    require_file "$gbd_gen/output/generalBD.dcp"
    require_file "$gbd_gen/output/generalBD_stub.v"
    require_file "$gbd_gen/output/generalBD_resource.v"
    patch_json "$u2_gbd/script/generalBD.json" "$gbd_gen/generalBD.json" \
      "PLATFORM_PART=$VP1902_PART" \
      "RESOURCE_FILE=$gbd_gen/output/generalBD_resource.v" \
      "STUB_FILE=$gbd_gen/output/generalBD_stub.v" \
      "DCP_FILE=$gbd_gen/output/generalBD.dcp"
    (cd "$gbd_gen" && python3 "$vp1902_prepare_ip_py" -j "$gbd_gen/generalBD.json" \
      -p V1 --gbd --nolib)
  fi
  stage_generalbd "$gbd_release/generalBD.dcp" "$gbd_release/generalBD_stub.vp" \
    "$gbd_release/generalBD_Resource.txt" "VP1902"
}

prepare_ddr() {
  local ddr_width=$1
  local ddr_vp1902_source=$UV_ROOT/platform/V1/Prototype/ips/memory/axi2ddr/axi2ddr_noc
  local ddr_gen=$work_dir/ip-gen/ddr_vp1902_${ddr_width}
  local ddr_release=$ddr_gen/uvw_axi4_to_ddr4
  local last_bit=$((ddr_width - 1))

  require_file "$ddr_vp1902_source/gen_ddr4_ip.py"
  require_file "$ddr_vp1902_source/uvw_axi4_to_ddr4.json"
  if [[ $force == 1 || ! -s $ddr_release/uvw_axi4_to_ddr4.dcp ||
        ! -s $ddr_release/uvw_axi4_to_ddr4_Stub.v ]] ||
      ! grep -Eq "input[[:space:]]+\[$last_bit:0\][[:space:]]*ddr4ip_dut_axi_wdata" \
          "$ddr_release/uvw_axi4_to_ddr4_Stub.v"; then
    rm -rf "$ddr_gen"
    mkdir -p "$ddr_gen"
    cp -a "$ddr_vp1902_source" "$ddr_gen/ip-src"
    # Vendor VP1902 uvw_axi4_to_ddr4.v unconditionally defines AXI4_*_WIDTH which
    # overrides Vivado -verilog_define; guard them with `ifndef in our copy.
    python3 - "$ddr_gen/ip-src/src/rtl/ddr/uvw_axi4_to_ddr4.v" \
              "$ddr_gen/ip-src/gen_ddr4_ip.py" <<'PY'
import pathlib, re, sys
rtl = pathlib.Path(sys.argv[1])
text = rtl.read_text()
for macro in ("AXI4_ID_WIDTH", "AXI4_ADDR_WIDTH", "AXI4_DATA_WIDTH"):
    text, n = re.subn(
        rf"^`define\s+{macro}\s+(\d+)\r?$",
        rf"`ifndef {macro}\n`define {macro} \1\n`endif",
        text,
        count=1,
        flags=re.M,
    )
    if n != 1:
        raise RuntimeError(f"failed to guard `{macro} in {rtl}")
rtl.write_text(text)

gen_py = pathlib.Path(sys.argv[2])
gtext = gen_py.read_text()
old_shebang = '#f_runme.write("#!/bin/tcsh\\n");'
new_shebang = 'f_runme.write("#!/usr/bin/env bash\\n");'
if gtext.count(old_shebang) != 1:
    raise RuntimeError(f"expected one tcsh shebang line in {gen_py}, got {gtext.count(old_shebang)}")
gen_py.write_text(gtext.replace(old_shebang, new_shebang, 1))
PY
    local json=$ddr_gen/uvw_axi4_to_ddr4.json
    patch_json "$ddr_vp1902_source/uvw_axi4_to_ddr4.json" "$json" \
      "PLATFORM_PART=$VP1902_PART" \
      "IP_LOCATION=$ddr_gen/ip-src" \
      "ADDR_WIDTH=34" \
      "DATA_WIDTH=$ddr_width" \
      "ID_WIDTH=14" \
      "WR_OUTSTANDING=4" \
      "RD_OUTSTANDING=4"
    (cd "$ddr_gen" && PATH="$UV_XILINX_VIVADO/bin:$PATH" \
      python3 "$ddr_gen/ip-src/gen_ddr4_ip.py" -j "$json")
  fi
  require_file "$ddr_release/uvw_axi4_to_ddr4.dcp"
  require_file "$ddr_release/uvw_axi4_to_ddr4_Stub.v"
  require_stub_port "$ddr_release/uvw_axi4_to_ddr4_Stub.v" \
    "input[[:space:]]+\[$last_bit:0\][[:space:]]*ddr4ip_dut_axi_wdata" \
    "VP1902 DDR AXI write data width; expected $ddr_width bits"
  require_stub_port "$ddr_release/uvw_axi4_to_ddr4_Stub.v" \
    "output[[:space:]]+\[$last_bit:0\][[:space:]]*ddr4ip_dut_axi_rdata" \
    "VP1902 DDR AXI read data width; expected $ddr_width bits"
  require_stub_port "$ddr_release/uvw_axi4_to_ddr4_Stub.v" \
    'input[[:space:]]+\[33:0\][[:space:]]*ddr4ip_dut_axi_awaddr' \
    'VP1902 DDR AXI address width; expected 34 bits'
  require_stub_port "$ddr_release/uvw_axi4_to_ddr4_Stub.v" \
    'input[[:space:]]+\[13:0\][[:space:]]*ddr4ip_dut_axi_awid' \
    'VP1902 DDR AXI ID width; expected 14 bits'
  require_stub_port "$ddr_release/uvw_axi4_to_ddr4_Stub.v" \
    'input[[:space:]]+\[1023:0\][[:space:]]*sysbus_gsbd_i' \
    'VP1902 DDR NoC sysbus_gsbd width; expected 1024 bits'
  mkdir -p "$work_dir/rtl/soc"
  cp -f "$ddr_release/uvw_axi4_to_ddr4.dcp" "$work_dir/rtl/soc/uvw_axi4_to_ddr4.dcp"
  cp -f "$ddr_release/uvw_axi4_to_ddr4_Stub.v" "$work_dir/rtl/soc/uvw_axi4_to_ddr4_Stub.v"
  echo "INFO: VP1902 axi2ddr_noc uses fixed on-board NoC DDRMC; DDR_ECC=$ddr_ecc is hardware-managed"
  echo "INFO: prepared ${ddr_width}-bit VP1902 axi2ddr_noc DDR DCP"
}
