# RapidWright core reuse for UVHS (VU19P)

Implement an out-of-context (OOC) core once and populate matching blackbox
sockets across FPGA slots or SLRs. The opt-in targets in `rapidwright.mk` use
upstream RapidWright and Vivado. Run these examples from `env-scripts/fpga_diff`
with absolute paths for the project (`$project`) and output root (`$out`).

## Tools and OOC core

Use Java 17+ in single-file mode. `uvhs_rapidwright_fetch` checks the pinned
v2026.2.0-beta JAR's size and SHA-256 in `RAPIDWRIGHT_HOME` (default
`~/.cache/rapidwright/v2026.2.0-beta`). Add `RAPIDWRIGHT_WITH_DATA=1` to fetch
and extract offline device data. Set `RAPIDWRIGHT_VIVADO` to override Vivado.

Supply a synthesized core and a hard Pblock. Use the constraints file for clocks,
hold guardbands (`set_clock_uncertainty -hold`) and boundary anchors
(`HD.PARTPIN_LOCS`, `HD.CLK_SRC`). Check the resulting sites and PIPs per SLR:

```bash
make uvhs_rapidwright_fetch
make uvhs_rapidwright_ooc RAPIDWRIGHT_OOC_IN_DCP="$synth" \
  RAPIDWRIGHT_OOC_OUT_DIR="$out/ooc" RAPIDWRIGHT_OOC_PBLOCKS="$range1" \
  RAPIDWRIGHT_OOC_CONSTRAINTS="$constraints"
export RAPIDWRIGHT_CORE_DCP="$out/ooc/core.dcp" RAPIDWRIGHT_CORE_EDF="$out/ooc/core.edf"
make uvhs_rapidwright_check_reloc
```

## Generate and populate each slot

Register the core blackbox and stop UVHS after generating the slot scripts and
saving `UV_INCR_SO_DB` (`UVHS_PNR_GEN_SUCCESS`). Use the slot's EDIF, top name
and full socket paths (`$lane0`, `$lane1`) to build `shell.dcp` and `shell.edf`.

```bash
UVHS_EXTRA_BLACKBOXES="CoreLane=./rtl/soc/CoreLane.dcp" UVHS_PNR_GEN_ONLY=1 \
  make uvhs CPU="$cpu" SUFFIX="$suffix"
export RAPIDWRIGHT_SHELL_TOP=MOD_b0_f2 RAPIDWRIGHT_SHELL_DIR="$out/canonical"
make uvhs_rapidwright_canonical RAPIDWRIGHT_SHELL_EDIF="$edif" \
  RAPIDWRIGHT_SOCKETS="$lane0 $lane1"
export RAPIDWRIGHT_STITCHED_DCP="$out/stitched.dcp"
export RAPIDWRIGHT_STITCH_MANIFEST="$out/stitched_manifest.tsv"
make uvhs_rapidwright_stitch RAPIDWRIGHT_INSTS="$lane0:SLR1 $lane1:SLR3"
```

`SAME` (default) preserves coordinates across slots. `SLRn` translates a
single-SLR core by the device's SLR pitch; `DROW=<int>` specifies a tile-row
offset. `RAPIDWRIGHT_INIT_PATCHES` accepts `hierCellPath=INIT` entries for LUT
constants such as hart IDs. Patches through shared ancestors are rejected.

## Route and audit each slot

Use the destination Pblock ranges for each instance. Vivado locks core placement
and routing, then releases only the internal signal nets tapped by UHD/SLA
(`::uv_uhd_bbox::l_nets`). A bounded hold fix can release additional routes;
all are re-locked before the final checkpoint. Residual hold violations block
bitstream generation. The audit requires exact BEL/site placement and, by
default, identical PIP counts and hashes on every unprobed internal net.

```bash
run="$out/B0.F2"
make uvhs_rapidwright_pnr RAPIDWRIGHT_SLOT_FILE_DIR="$project/hw.dat/Compile/PnR/B0/F2" \
  RAPIDWRIGHT_SLOT_RUN_DIR="$run" RAPIDWRIGHT_SLOT_FPGA=b0.f2 \
  RAPIDWRIGHT_SKIP_BB_MODS=CoreLane RAPIDWRIGHT_SLOT_CORES="$lane0=$range1 $lane1=$range3"
make uvhs_rapidwright_audit RAPIDWRIGHT_ROUTED_DCP="$run/bitstream/pnr_routed.dcp" \
  RAPIDWRIGHT_ROUTED_EDF="$run/bitstream/pnr_routed.edf" \
  RAPIDWRIGHT_PROBED_NETS="$run/probed_core_nets.txt"
```

## Full signoff

List each `BOARD.FPGA=run_dir` in `RAPIDWRIGHT_SIGNOFF_SLOTS`, separated by
spaces. Signoff stages an isolated `hw.dat`, extracts timing (`fast_sign_off=0`),
runs `tim_worker` and `genRtdb`, reopens `UV_INCR_SO_DB` to commit runtime data,
and verifies `load_db` and queries with offline `rt_shell`.

```bash
make uvhs_rapidwright_signoff RAPIDWRIGHT_SIGNOFF_PROJECT_DIR="$project" \
  RAPIDWRIGHT_SIGNOFF_WORK_DIR="$out/signoff" RAPIDWRIGHT_SIGNOFF_SLOTS="B0.F2=$run"
```
