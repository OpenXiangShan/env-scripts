# VP1902 partitioned incremental PnR

## Automatic VP1902 reuse (`UVHS_DFX`)

From `fpga_diff`, preview the decision after project preparation, then build
a full V1 image. DFX rebuilds one reconfigurable partition (RP) offline.

```bash
make uvhs_dfx_plan UVHS_PLATFORM=VP1902 DIFFTEST_HOSTIF=GBUS CPU=nutshell CORE_DIR="$base"
make uvhs UVHS_PLATFORM=VP1902 DIFFTEST_HOSTIF=GBUS CPU=nutshell CORE_DIR="$base"
make uvhs UVHS_PLATFORM=VP1902 DIFFTEST_HOSTIF=GBUS CPU=nutshell CORE_DIR="$next"
```

- `UVHS_DFX=auto` (default) selects `NutShell` for `nutshell` or `BoomTile`
  for `boom`. It requires one kept FPGA and one reachable RP instance
  without parameter overrides or arrays. Ineligible designs continue through
  RapidWright selection or the standard UVHS flow.
- `UVHS_DFX=on` requires eligibility and conflicts with `UVHS_RAPIDWRIGHT=on`
  and `UVHS_PNR_GEN_ONLY=1`. Source-level RP interface changes produce a new
  shell key and rebuild the parent. For an existing cached key, a post-synthesis
  port mismatch fails the build instead of rebuilding the parent.
- `UVHS_DFX=off` bypasses DFX. VU19P, generation-only builds and explicit
  RapidWright builds keep their existing flows.

On a miss, UVHS implements and signs off the parent. `DFX_CACHE_DIR`
(default `~/.cache/fpga_diff/vp1902-dfx`) stores the routed checkpoints,
Abstract Shell, port signature and pre-PnR `hw.dat`. Private RP edits reuse
the shell; changes to static RTL, the RP interface, probes or build settings
invalidate it. On a hit, UVHS routes the replacement in the Abstract Shell,
reassembles the image and runs signoff. In `auto`, a port mismatch rebuilds
the parent with the replacement already synthesized.

For a submodule such as KMH `Frontend` or `L2Top`, supply a validated
clock-region rectangle for that design and disable probes inside the RP:

```bash
make uvhs UVHS_PLATFORM=VP1902 DIFFTEST_HOSTIF=GBUS CPU=kmh CORE_DIR="$base" \
  UVHS_DFX=on DFX_RP_MOD=Frontend DFX_SLR=1 DFX_PBLOCK_RANGE="$range" UVHS_PROBE_TCL=
```

`DFX_MODULE_FILE` (relative to `CORE_DIR`) and `DFX_RP_CELL` can specify
the source and full cell path. Both must match the detected instance.

## Manual implementation

Choose a single instance with a fixed port signature across reconfigurable
modules (RMs). Keep `FpgaTop`, `u_difftest_ctrl` and its BUFGCEs, CIPS,
NoC/DDRMC, GBus and UHD in static logic. Probes must not tap internal RP
nets. Size the RP clock-region rectangle for both RMs on `DFX_SLR` (default
1). Set `DFX_RP_CELL` to the full instance path if the module is not unique.

The parent implements the static design and the first RM together. Export
both shells once, then choose a child path:

- **A (`uvhs_dfx_abs`)**: route the new RM inside the Abstract Shell, then
  strictly insert its cell checkpoint into the locked static design. The
  assembled design must be fully routed without another routing pass.
- **B (`uvhs_dfx_locked`)**: implement the new RM directly against the
  routing-locked static design.

### Example: one B0.F3 slot

From `fpga_diff`, set `base` and `next` to absolute release build directories.
Use a fresh output root. The stub copy replaces only `rtl/<module>.sv`
(override with `DFX_MODULE_FILE` relative to the release) to satisfy UVHS
`ELB-139`. OOC reads `rtl/*.sv` and `rtl/*.v`; for ordered sources, supply
`DFX_FILELIST` with one path per line relative to `DFX_RTL_DIR`. Append
additional sources with `DFX_EXTRA_RTL`.

```bash
export CPU=nutshell SUFFIX=dfx UVHS_PLATFORM=VP1902 DIFFTEST_HOSTIF=GBUS
export DFX_ROOT="$PWD/dfx-run" DFX_RP_MOD=NutShell
export DFX_PBLOCK_RANGE=CLOCKREGION_S1X2Y1:CLOCKREGION_S1X5Y2
make uvhs_dfx_stub uvhs_dfx_ooc CORE_DIR="$base" DFX_OUT_PREFIX="$DFX_ROOT/base"
make uvhs CORE_DIR="$DFX_ROOT/stub" UVHS_PNR_GEN_ONLY=1 \
  UVHS_PNR_STRATEGY=uv_high_fanout_explore \
  UVHS_EXTRA_BLACKBOXES="$DFX_RP_MOD=$DFX_ROOT/base_synth.dcp"
make -j1 uvhs_dfx_parent uvhs_dfx_export DFX_RM_DCP="$DFX_ROOT/base_synth.dcp"
make uvhs_dfx_ooc CORE_DIR="$next" DFX_OUT_PREFIX="$DFX_ROOT/next"
cmp "$DFX_ROOT/base.ports" "$DFX_ROOT/next.ports" || exit 1
make uvhs_dfx_abs DFX_RM_DCP="$DFX_ROOT/next_synth.dcp"
make uvhs_dfx_signoff
```

For Path B, substitute `uvhs_dfx_locked` and pass
`DFX_SIGNOFF_SLOTS="B0.F3=$DFX_ROOT/locked"` to signoff. Both paths run
`pr_verify -full_check` against the parent. `DFX_PR_VERIFY=0` skips that
check; `DFX_SKIP_BITSTREAM=1` produces checkpoints only. Full signoff uses
`fast_sign_off=0` and checks the staged database offline. Look for
`SIGNOFF_ALL_PASS` and `$DFX_ROOT/signoff/system/hw.dat`.
