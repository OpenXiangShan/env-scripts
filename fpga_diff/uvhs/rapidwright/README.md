# RapidWright core reuse for UVHS

Implement an out-of-context (OOC) core once and populate matching blackbox
sockets across FPGA slots or SLRs. The targets in `rapidwright.mk` use
upstream RapidWright and Vivado. Run these examples from `env-scripts/fpga_diff`
with absolute paths for the project (`$project`) and output root (`$out`).

## Automatic multi-core reuse

```bash
make uvhs_rapidwright_fetch
make uvhs_rapidwright_plan CPU=boom CORE_DIR="$core_dir"
make uvhs CPU=boom CORE_DIR="$core_dir"
```

- **Modes (`UVHS_RAPIDWRIGHT ?= auto`)**: `auto` detects repeated homogeneous
  cores, reuses or builds one cached OOC DCP under `RAPIDWRIGHT_OOC_CACHE_DIR`
  (default `~/.cache/fpga_diff/rapidwright-ooc`), runs per-slot PnR/audit and
  `fast_sign_off=0` signoff, and publishes `hw.dat`. When RTL is ineligible,
  Java 17+/JAR/Vivado is missing, conflicting PnR/blackbox knobs are set, or
  disjoint placement does not fit, `auto` falls back cleanly to the standard
  UVHS flow (never auto-downloading the JAR). `on` makes these fatal; `off` or
  `UVHS_PNR_GEN_ONLY=1` runs the standard Make flow directly.
- **Overrides**: `RAPIDWRIGHT_CORE_MODULE` selects a non-preset core module;
  `RAPIDWRIGHT_AUTO_CONFIG` points to a JSON file (`core_module`,
  `core_filelist`, `ooc_pblocks`, `ooc_constraints`, `ooc_contain_routing`,
  `ooc_allow_internal_bufg`, `ooc_hold_uncertainty`, `reserved_crs`,
  `init_patches`, with paths relative to the JSON). Matching Make variables
  override JSON fields; `RAPIDWRIGHT_INIT_PATCHES` appends to `init_patches`.

## VP1902 (UVHS-2)

The examples below default to VU19P (`U2`). For VP1902, run `export UVHS_PLATFORM=VP1902`
before the workflow to select `xcvp1902-vsva6865-2MP-e-S` and `V1` signoff.
Pass `DIFFTEST_HOSTIF=GBUS` to `make uvhs` (VP1902 rejects XDMA) and use your
target VP1902 slot (default `B0.F3` / `MOD_b0_f3`) in place of `B0.F2` / `MOD_b0_f2`.
Use `SAME` across FPGA slots or `DROW=±120*k` within one SLR. The mirrored 2×2
layout prevents pure translation across SLRs. Check each candidate band with
`uvhs_rapidwright_check_reloc` and use only offsets with zero bad sites and PIPs.
If a −120 row shift fits, replace the VU19P stitch command with:

```bash
make uvhs_rapidwright_stitch RAPIDWRIGHT_INSTS="$lane0:SAME $lane1:DROW=-120"
```

Use the reported SLR-prefixed Pblock ranges for `RAPIDWRIGHT_SLOT_CORES`.
Versal OOC disables dummy PS9 insertion; PnR writes `pnr.pdi` and `pnr.ll.gz`.
V1 uses `uv_shell` for `tim_worker` and `rdb_gen`, then `uvhs2_shell` for reopen
and offline queries. UHD/SLA probe unlocking is not hardware-verified on VP1902.

## Tools and OOC core

Use Java 17+ in single-file mode. `uvhs_rapidwright_fetch` checks the pinned
v2026.2.0-beta JAR's size and SHA-256 in `RAPIDWRIGHT_HOME` (default
`~/.cache/rapidwright/v2026.2.0-beta`). Add `RAPIDWRIGHT_WITH_DATA=1` to fetch
and extract offline device data. Set `RAPIDWRIGHT_VIVADO` to override Vivado.

Supply a synthesized core and a hard Pblock. Use the constraints file for clocks,
hold guardbands (`set_clock_uncertainty -hold`) and boundary anchors
(`HD.PARTPIN_LOCS`, `HD.CLK_SRC`). Check the resulting sites and PIPs:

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

`SAME` (default) preserves coordinates across slots. On VU19P, `SLRn` translates
a single-SLR core by the device's SLR pitch; `DROW=<int>` specifies a tile-row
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
and verifies `load_db` and queries offline (`rt_shell` on U2).

```bash
make uvhs_rapidwright_signoff RAPIDWRIGHT_SIGNOFF_PROJECT_DIR="$project" \
  RAPIDWRIGHT_SIGNOFF_WORK_DIR="$out/signoff" RAPIDWRIGHT_SIGNOFF_SLOTS="B0.F2=$run"
```
