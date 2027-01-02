# UVHS FPGA-Diff Flow

This directory contains the UVHS build and runtime flow for FPGA-Diff. UVHS
commands use the `uvhs_*` prefix and do not replace the existing Vivado, PCIe,
or JTAG commands.

## Optional GBus host interface

XDMA remains the default DiffTest host interface (and Vivado stays XDMA-only).
`DIFFTEST_HOSTIF=GBUS` is an additive UVHS compile-time option (`DIFFTEST_HOST_GBUS`
vs `DIFFTEST_HOST_XDMA`) that instantiates `uvhs/common/uvhs_gbus_host_wrapper.sv`
as `core_def/U_GBUS_HOST` on `b0.f2` on VU19P (single-FPGA VP1902 defaults to
`b0.f3`), leaving `FpgaTop` and the physical DDR path unchanged.

See [GBUS.md](GBUS.md) for the GBus architecture, build/run commands, register
map, and troubleshooting.

## Optional Async-SoC Mode (VU19P)

`UVHS_ASYNC_SOC=1` requires VU19P, XDMA, and `NO_DIFF=0`. It separates the
core/DiffTest domain (`clk5_p`, default `UVHS_CPU_CLK_PERIOD=20` ns / 50 MHz
on `b0.f2`) from SoC/LLC/DDR/peripherals (`llc_clk_p`, 10 MHz on `b0.f0`).
`FpgaTop` exposes `soc_async_clk_{in,out,en}` and `soc_async_rstn_out`;
`difftest` emits `DifftestAsyncRstSync`, `DifftestClkEnCDC`, and
`DifftestRtcClkEnCDC` inline.

- `update_core_flist.sh` checks `soc_async_clk_in` on `FpgaTop` (including
  `RTL_INCLUDE`) and emits `+define+DIFFTEST_RTC_CLK_RATIO=<UVHS_TMCLK_CPU_RATIO>`.
- `vivado_pre_opt.tcl` infers CHI `AsyncQueue` Gray width from the first linked
  `txreq_flit` queue (4 bits on KMH V2, 5 on V3) and checks both pointer
  directions across all CHI queues and tiles.
- `platforms/vu19p/partition.tcl` keeps `u_difftest_ctrl`, `difftest_cfg`,
  `difftest_commandCDC`/`difftest_statusCDC`, `difftest_memResetSync`,
  `difftest_cfgResetActive`, `difftest_memCtrl/h2c`, CHI async bridges, and
  optional V3 MSI/TEE-MSI/reset syncs on `b0.f2`, while placing non-H2C
  `difftest_memCtrl`, `inter_llc_rstn_sync`, `nocMisc`, and DDR on `b0.f0`.
- `make uvhs UVHS_ASYNC_SOC=1` skips RapidWright auto-reuse and rejects
  `UVHS_RAPIDWRIGHT=on`. The standard UVHS flow uses `xs_xsv_balance_5iter`
  on `b0.f2` for full PnR and `balanced` for `UVHS_PNR_GEN_ONLY=1` when
  `UVHS_PNR_STRATEGY=auto`. Explicit strategies take precedence.
- In both paths, `backend_run.tcl` records mode, CPU period, and TMCLK ratio in
  `hw.dat` and registers `vivado_post_route.tcl`. Missing or empty required
  reports fail signoff, as does missing `ASYNC_REG` coverage on FPGAs with
  `U_CPU_TOP` registers (empty F1 exempt). Bus-skew and reset recovery/removal
  violations are report-only.
- `runtime_server.tcl` enforces `f_tmclk * ratio >= f_cpu` during cold init and
  two-stage monotonic UHD ILA throttling/restore. Default synchronous VU19P and
  VP1902 runtimes are unchanged.

## RTL Input

Generate an FPGA release before entering `env-scripts`. `CORE_DIR` is the
release `build` directory, not the design source checkout:

```text
design RTL -> difftest fpga-release -> <release>/build -> env-scripts
```

The release step owns FPGA clock-gate replacement and generated RAM-style
conversion. The UVHS flow only consumes that result.

`RTL_INCLUDE` accepts RTL files, directories, and nested `.f`, `.flist`, or
`.list` files. Relative entries are resolved from the file list that contains
them. `uvhs_project` combines those inputs with the release RTL and FPGA-Diff
wrappers in `<work>/rtl/filelist.f`, which the UVHS frontend reads directly.

## Build

```sh
# Default XDMA host interface
make uvhs CPU=<design> CORE_DIR=/path/to/release/build \
  RTL_INCLUDE=/path/to/extra.f SUFFIX=<tag>

# Optional GBus host interface
make uvhs CPU=<design> CORE_DIR=/path/to/release/build \
  DIFFTEST_HOSTIF=GBUS RTL_INCLUDE=/path/to/extra.f SUFFIX=<tag>

# VP1902 GBus or standalone NO_DIFF build
make uvhs UVHS_PLATFORM=VP1902 CPU=<design> CORE_DIR=/path/to/release/build \
  DIFFTEST_HOSTIF=GBUS SUFFIX=<tag>
make uvhs UVHS_PLATFORM=VP1902 CPU=<design> CORE_DIR=/path/to/release/build \
  NO_DIFF=1 SUFFIX=<tag>
```

### Platforms: `VU19P` (default) vs `VP1902`

| Aspect | `UVHS_PLATFORM=VU19P` (default) | `UVHS_PLATFORM=VP1902` |
| --- | --- | --- |
| Vendor platform / shell | Hejian UVHS-1 `U2.2` / `uv_shell` | Hejian UVHS-2 `V1` / `uvhs2_shell` |
| Host / standalone modes | `XDMA` (default), `GBUS`, `NO_DIFF=1` | `GBUS`, `NO_DIFF=1` (`XDMA` rejected at preflight) |
| Default FPGAs & `GBUS_FPGA` | `b0.f0 b0.f1 b0.f2` (`U_GBUS_HOST` on `b0.f2`, `GBUS_FPGA=2`) | Single `b0.f3` (`GBUS_FPGA=3`) or dual `b0.f2 b0.f3` (APCP, `GBUS_FPGA=2`) |
| Board template & DDR | External `UVHS_TEMPLATE_DIR` & `UVHS_UVW_AXI4_TO_DDR4_SRC` | On-board NoC `axi2ddr_noc` & Versal IPs from `$UV_ROOT` (no external dirs) |
| `clk7_p` & GBus host clock | 80 MHz DDR refclk → `gbus_clk_wiz` 100 MHz | Dedicated 100 MHz `clk7_p` direct (omitted under `NO_DIFF=1`) |
| Runtime & shared-box isolation | `load_db` + `config -clock -default`, `BIND_UART=1` | `UVHS_RUNTIME_TO` occupancy check (`link down false`), `remapping_enable`, design-bound clocks only (`UVHS_VP1902_GLOBAL_CLOCKS="14 15 16 17"`, optional `UVHS_CPU_FREQ_HZ`), `BIND_UART=0` |

`NO_DIFF=1` automatically disables default UHD probes on both platforms because
`io_host_ila_trigger` is tied low.

`RTL_INCLUDE` is optional. `uvhs` is the stable build entry point: it runs the
frontend and backend in order, generates the per-FPGA bitstreams, and commits
the runtime database.

### Compile and PnR defaults

The scoped `preOpt` constraints always run. To restore the vendor PnR baseline,
set `UVHS_PNR_MAX_THREADS=4 UVHS_PNR_BIT_THREADS=0 UVHS_PNR_STRATEGY=balanced UVHS_PNR_INCR=off`.

| Make variable | Default | Effect |
| --- | --- | --- |
| `UVHS_FRONTEND_MAX_THREADS` / `UVHS_FRONTEND_MAX_PROCESSES` | `4` / `16` | Frontend only (1–32 threads, 1–64 processes); runtime stays at 16 threads. |
| `UVHS_PNR_MAX_THREADS` / `UVHS_PNR_MAX_PROCESSES` | `8` / `8` | PnR limits (1–32 threads, 1–64 processes). |
| `UVHS_PNR_BIT_THREADS` | `8` | Temporarily raise threads for image writing only; 0 keeps the vendor cap of 2. |
| `UVHS_PNR_STRATEGY` | `auto` | For synchronous PnR, select `light` per slot only below 25% LUT/REG, 35% BRAM/URAM and 15% LUT6 in `phys_resource.rpt`. Missing data uses `balanced`. Also accepts either alias or a vendor strategy name. |
| `UVHS_PNR_EXPLORE` / `UVHS_PNR_FPGAS` | `1` / all | Enable exploration; optionally restrict PnR to space-separated slots such as `b0.f2`. |
| `UVHS_PNR_DUMP_PRE_WR_BIT` / `UVHS_PNR_SKIP_UTIL` | `0` / `0` | Request a final checkpoint and route report, or skip the final packthru utilization report. |

`UVHS_PNR_INCR=auto` seeds a VU19P cache on the first successful full build
per slot. Promotion requires finite, nonnegative WNS and WHS, zero bitstream
DRC errors and, when reported, complete routing. Subsequent runs validate
metadata and SHA-256, reuse the same golden checkpoint, and allow Vivado to
fall back to full PnR. VP1902 skips automatic native reuse (Rubik limitation).
`UVHS_INCR_CACHE_DIR` defaults to `$(HOME)/.cache/fpga_diff/incr-anchors`;
anchors are separated by CPU, `xdma` / `gbus` / `nodiff`, platform and slot.

To replace a golden anchor explicitly, supply the measured signoff values.
An explicit `UVHS_PNR_INCR_DCP` overrides cache selection and requires
`UVHS_PNR_INCR_FPGA` on multi-FPGA builds. A manual DCP or non-`auto`
`UVHS_PNR_INCR_MODE` (`RuntimeOptimized`, `TimingClosure`, `Quick`) requires
a fresh, nonempty reuse report before placement.

```sh
cache="$HOME/.cache/fpga_diff/incr-anchors"
python3 uvhs/compilation/anchor_manager.py promote --cache-dir "$cache" \
  --design boom --config-tag xdma --platform vu19p --chip b0.f2 --tag golden \
  --dcp /path/to/pnr_pre_wr_bit.dcp --vivado-version 2024.2 \
  --wns 0.500 --whs 0.010 --drc-errors 0
make uvhs CPU=boom CORE_DIR=/path/to/release/build UVHS_PNR_INCR_FPGA=b0.f2 \
  UVHS_PNR_INCR_DCP="$cache/boom/xdma/vu19p/b0.f2/current/pre_wr_bit.dcp"
```

Use `make uvhs ... UVHS_PNR_GEN_ONLY=1` for RapidWright script generation
(`auto` keeps the balanced signoff directory and bypasses incremental PnR). Bitstream targets require a
committed runtime database and `UVHS_BACKEND_SUCCESS` in `backend_run.log`.

`uvhs_project` performs these steps:

1. On VU19P, copies the vendor board template into an isolated work directory.
2. Prepares repository-owned Vivado IP (`blk_mem_gen_0`, `AXI_bridge`, and
   `xdma_ep` for VU19P XDMA builds; `gbus_axilite_cdc`, plus `gbus_clk_wiz` on
   VU19P, for GBus builds). GBus generates the 256-bit GeneralBus and GeneralBD
   checkpoints from the local UVHS installation, while XDMA and `NO_DIFF=1` keep
   the 64-bit GeneralBus used by the UVHS flash path. A `.uvhs_ip_config` stamp
   guards against reusing stale IP DCPs after changing platform, host interface,
   `NO_DIFF`, or DDR parameters; rerun with `UVHS_EXPORT_IP_FORCE=1` to rebuild.
3. Imports or generates the selected DDR DCP and validates its AXI width.
4. Builds the complete RTL file list and checks the expected top module.

`uvhs_frontend` then:

1. Sources an optional `UVHS_PROBE_TCL`, then elaborates and synthesizes the
   design with uvsyn.
2. Registers the DDR instance used by runtime `writemem`.

`make uvhs_preflight` checks UVHS tools, license entries, platform settings
and VP1902 global clocks. `UVHS_PREFLIGHT_MODE=compile` (default) also checks
Vivado, Tcl, CPU and board inputs. `UVHS_PREFLIGHT_MIN_FREE_GB` defaults to
20 GiB for compile and 5 GiB for `UVHS_PREFLIGHT_MODE=runtime` (0 disables
the check). Set `UVHS_PREFLIGHT_CHECK_RUNTIME=1` for a read-only slot query
locally or on `FPGA_RUNTIME`.

IP preparation is split into `compilation/prepare_ip.sh` (the outer
orchestrator for the `.uvhs_ip_config` stamp, repository Vivado IP, and shared
GeneralBus/GeneralBD helpers), `platforms/{vu19p,vp1902}/prepare_ip.sh`
(platform-specific GeneralBus/GeneralBD hooks plus external DDR checkpoint
import on VU19P or on-board `axi2ddr_noc` generation on VP1902), and the child
`export_vivado_ip.tcl` (which must run inside Vivado because it uses project,
IP, BD, and checkpoint commands). Owned GBus RTL lives in `uvhs/common` and is
added to the UVHS file list only when `DIFFTEST_HOSTIF=GBUS`. On VU19P, the
AXI-Lite config BAR clock crossing uses Vivado `axi_clock_converter`
(`gbus_axilite_cdc.dcp`, exported alongside `gbus_clk_wiz.dcp` by
`export_vivado_ip.tcl` and imported as a UVHS blackbox); on VP1902,
`gbus_axilite_cdc` uses a 2-clock SmartConnect BD and `gbus_host_clk` is driven
directly from `clk7_p` without `gbus_clk_wiz`.

The `source_sha256` in `.uvhs_ip_config` covers the preparation scripts,
board definition and IP sources selected by `board.tcl`. Cache reuse also
requires intact `.dcp` ZIP archives and nonempty stubs.

`uvhs_backend` follows the vendor implementation sequence: clock inference and
transformation, remap, partition, localization, system routing, FPGA PnR,
timing signoff, bitstream generation, and runtime database commit. Fill-rate
validation and automatic partitioning are kept next to that sequence in
`compilation/backend_run.tcl`.

`compilation/timing.tcl` supplies the external clocks and asynchronous groups
to the frontend. The groups are applied again after UVHS has inferred and
transformed clocks, then once more to each linked FPGA netlist before Vivado
optimization.

The default XiangShan partition limits are 70% LUT and 35% LUT6. They can be
changed with `UVHS_LUT_FILL_RATE` and `UVHS_LUT6_FILL_RATE` for placement
experiments. `UVHS_EXPORT_IP_FORCE=1` regenerates cached Vivado and generalBus
IP. `uvhs_clean` removes only the selected work directory and refuses to run
while its runtime session is active.

On VU19P, the default topology keeps the XiangShan CHI/CMN memory path,
configuration bridge, runtime flash interface, syscfg, and boot ROM with user
DDR on B0/F0. The physical UV_FMCH_FLASH USB-UART remains on B0/F1, while the
core, DiffTest endpoint, and XDMA host path stay on B0/F2. (On VP1902,
single-FPGA builds default to `b0.f3`, and dual-FPGA builds use `mem=b0.f3`
and `host=b0.f2` over APCP cables.) The timer source/sink CDC boundary
also stays with the CPU-side path, while the 65-bit `syscnt` time bus and the
DiffTest clock-enable signal use explicit direct F2-to-F0 routes. This avoids
per-bit TDM skew on the time value. The remaining logic is partitioned
automatically. XiangShan uses these path constraints together with high
partition effort. The `balanced` strategy selects `uv_placer_balance_slrs`;
see [Compile and PnR defaults](#compile-and-pnr-defaults) for `auto`.

UVHS drives the AXI UART16550 from `clk6_p` at a fixed 50 MHz. The CPU/SoC
`clk5_p` frequency comes from the system sign-off result committed in the
selected runtime database, so each partition and PnR result runs at its own
reported frequency. On VU19P, the GBus DiffTest host interface derives a
dedicated 100 MHz free-running clock (`gbus_clk_wiz`) from the 80 MHz DDR
reference clock (`clk7_p`), independent of CPU clock gating. (On VP1902, GBus
drives `gbus_host_clk` directly from a dedicated 100 MHz `clk7_p` without
`gbus_clk_wiz`, and DDR uses the on-board NoC DDRMC.) The fixed UART
clock matches the 50 MHz clock declared by the XiangShan FPGA device tree.

`clk8_p` defaults to a 50:1 CPU-to-TMCLK ratio, so a 14 MHz CPU clock uses
approximately 280 kHz TMCLK. Synchronous builds allow `UVHS_TMCLK_CPU_RATIO`
overrides for clock sweeps. In async-SoC mode, the runtime ratio must match
what the build recorded in `hw.dat`. Update the Linux device-tree
`timebase-frequency` to the derived TMCLK value before treating Linux
timestamps as wall-clock time.
The DDR reference `clk7_p` and the DDR IP user clock are not runtime PLL
outputs and remain fixed by the selected DDR DCP.

## Runtime

```sh
make uvhs_write_bitstream CPU=<design> SUFFIX=<tag>
# VP1902 runtime (defaults UVHS_RUNTIME_TO to b0.f3; add NO_DIFF=1 for standalone builds)
make uvhs_write_bitstream UVHS_PLATFORM=VP1902 CPU=<design> SUFFIX=<tag> \
  [UVHS_RUNTIME_TO=b0.f3] [NO_DIFF=1]
make uvhs_runtime_status CPU=<design> SUFFIX=<tag>
make uvhs_halt_soc CPU=<design> SUFFIX=<tag>
make uvhs_write_ddr CPU=<design> SUFFIX=<tag> WORKLOAD=/path/to/image.txt
make uvhs_write_flash CPU=<design> SUFFIX=<tag> WORKLOAD=/path/to/image.bin [UVHS_FLASH_INSTANCE=1]
make uvhs_reset_cpu CPU=<design> SUFFIX=<tag>
make uvhs_ila_arm CPU=<design> SUFFIX=<tag> TRIGGER=/path/to/trigger.ini
make uvhs_ila_upload CPU=<design> SUFFIX=<tag>
make uvhs_vcd CPU=<design> SUFFIX=<tag>
make uvhs_ila_clear CPU=<design> SUFFIX=<tag>
make uvhs_runtime_stop CPU=<design> SUFFIX=<tag>
```

`uvhs_write_bitstream` downloads the completed runtime database, initializes
the hardware, and keeps a detached UVHS session alive. Later reset and memory
commands must use that same session. Its PID, command files, and log are stored
under `runtime-work` in the selected build directory. The session has no idle
timeout; use `uvhs_runtime_stop` after testing to release it cleanly.
`uvhs_stage_bitstream` copies `hw.dat` into
`runtime/<derived-project-name>/` inside the bit archive. It prints both the
source artifact and its relative destination under `env-scripts/fpga_diff` so
the runtime checkout can locate it without another path variable.
After the session stops, the released FPGA reports link down; loading the same
database and calling `initialize` without `download` fails. Start the next
runtime session with `uvhs_write_bitstream` so it reloads and downloads
`hw.dat`.

`host_env` exports ILA arm/upload and DDR fallback settings for `fpga-host`.
With `BIND_UART=1` (the default on VU19P; `0` by default on VP1902), it also creates
and exports a run-scoped UART bridge and rejects an already occupied physical
UART; pass `BIND_UART=0` or `BIND_UART=1` explicitly to override. Upload clears
ILA state before returning.
Remote hooks source `REMOTE_ENV`, which defaults to
`source ~/.bash_profile &&` and can be overridden by the caller.
Internally, `ila_host_env.sh` generates the ILA/DDR hooks and `bind_uart.sh`
generates the optional UART settings.

On VU19P XDMA setups, `$FPGA_RUNTIME` does not control the Linux PCIe endpoint
on `$FPGA_HOST`. Around every runtime download, the caller runs `pcie_remove`
on `$FPGA_HOST`, runs `write_bitstream` on `$FPGA_RUNTIME`, and then runs
`pcie_rescan` on `$FPGA_HOST`. The rescan waits for
`xdma-chr`, prints the endpoint and device nodes, and verifies access; an
installed XDMA udev rule avoids a separate `sudo chmod`.

`uvhs_write_ddr` converts the Vivado address/data-pair format to the DDR DCP
word width and calls `writemem -rtl`. It leaves the CPU halted until
`uvhs_reset_cpu` is issued.

`uvhs_write_flash` locates the compiled generalBus endpoint with
`query -ipinfo -tclobj`, then writes through its AXI port (64-bit on XDMA and
`NO_DIFF=1`; 256-bit with 32-byte aligned transfers on GBus) and the existing
32-bit AXI flash bridge. When multiple generalBus instances share one FPGA
(such as a single-FPGA VP1902 GBus build), pass `UVHS_FLASH_INSTANCE=<idx>` on the
`uvhs_write_flash` command to select the flash endpoint. The generalBus view
starts at offset zero;
the CPU and normal JTAG address map are unchanged. A complete readback match
is required before the command succeeds. The command holds the CPU while the
boot image changes and releases it after the verified write; callers do not
need a separate `uvhs_halt_soc` command.

The runtime implementation has two control layers:

- `runtime_server.tcl` is loaded once by the `uv_shell` process that owns the
  downloaded database. It implements reset, DDR, flash, waveform capture, and
  a small command-file service. Hardware operations therefore remain in the
  same UVHS process for the whole board session.
- `runtime_session.sh` runs outside UVHS. `start` detaches `uv_shell` and waits
  for its ready marker; `check` verifies the process and, when requested, its
  ready marker; `enqueue` writes one Tcl argument list atomically and waits for
  its result; and `wait` removes session state after the server handles `stop`.
  The one-argument `check` also protects `uvhs_clean`. It contains no board
  commands.

The old `runtime_command.tcl` layer was merged into the server. It previously
redeclared all memory helpers on every command and depended on reset procedures
from the server's global Tcl scope.

## UVHS ILA Waveform Capture

The probe scripts describe compile-time instrumentation, not a runtime dump.
For XiangShan/KMH XDMA builds, the frontend sources
`compilation/probe_kmh.tcl` by default. This larger profile samples CPU and L2
signals on
`core_def.inter_soc_clk`, the gated clock output from `FpgaTop.soc_clk_out`. DDR and
host-trigger signals remain on their free-running host-clock domain, so the host
trigger remains observable after the CPU clock stops. Its generated
hierarchy must be checked before it is reused with a different XiangShan RTL
revision. The braces preserve hierarchy indexes such as `[0]`.
GBus builds and other CPU builds use the minimal
`compilation/probe_ila.tcl` profile by default. This keeps the stable host
trigger without coupling a build to revision-specific CPU internals.
Set `UVHS_PROBE_TCL` to select a profile or an external file; an override must
retain the host trigger if host-controlled capture is required. Set it to
an empty value for a build with no UHD instrumentation. The scripts call
`probe_net` for sampled signals and `trigger_net` for signals that may
participate in a trigger condition.

```tcl
set uvhs_ila_clock_path [string trim {
    fpga_top_debug.core_def.ref_clk_i
}]
set uvhs_ila_probe_paths {
    fpga_top_debug.core_def.cpu_rstn_io
    fpga_top_debug.core_def.io_host_ila_trigger
}
set uvhs_ila_trigger_paths {
    fpga_top_debug.core_def.io_host_ila_trigger
}
```

Signal hierarchy must match the selected generated RTL. After adding probes to
the default file, build a new database and bitstream normally:

```sh
make uvhs CPU=<design> CORE_DIR=/path/to/release/build SUFFIX=probe
```

Select the repository KMH profile, an external profile, or no ILA as follows:

```sh
make uvhs CPU=<design> CORE_DIR=/path/to/release/build SUFFIX=probe \
  UVHS_PROBE_TCL=/path/to/env-scripts/fpga_diff/uvhs/compilation/probe_kmh.tcl
make uvhs CPU=<design> CORE_DIR=/path/to/release/build SUFFIX=probe \
  UVHS_PROBE_TCL=/path/to/probe.tcl
make uvhs CPU=<design> CORE_DIR=/path/to/release/build SUFFIX=noila \
  UVHS_PROBE_TCL=
```

The frontend records the probe and trigger declarations. The backend already
runs `trigger_probe -check` after runtime-data initialization and
`trigger_probe -group` after clock transformation, which inserts and groups the
debug hardware before partitioning.

At runtime, `runtime/trigger.ini` matches the `test0` group in
`probe_kmh.tcl`. Use another condition file for another probe profile, based
on the group and signal names reported by `query -trigger`:

```ini
[test0]
LOGIC = OR
fpga_top_debug.core_def.io_host_ila_trigger = R

[UHD_FINAL_CONDITIONS_LOGIC]
LOGIC = OR
test0
```

Waveform capture is split around the host run. `uvhs_ila_arm` validates and
installs the trigger condition, starts capture, and returns immediately. It
does not reset or release the CPU. `uvhs_ila_upload` waits for an armed
trigger, uploads the UHD data, reconstructs the waveform database, calls
`uvhs_vcd`, and restores any clock reduced for capture bandwidth. The
host-generated upload hook then calls `uvhs_ila_clear`, including after an
upload failure. The standalone `uvhs_vcd` target repeats only the USDB-to-VCD
conversion. The commands create both files below the selected build directory:

```text
runtime-work/UHD/uvhs_ila/UvData.usdb
runtime-work/UHD/uvhs_ila/UvData.vcd
```

The corresponding UVHS runtime sequence is:

```tcl
trigger -ini_check /path/to/trigger.ini
query -capture
config -clock -name clk5_p -frequency <bandwidth-limited-frequency>
config -clock -commit
# ila_arm obtains enabled non-global capture clocks from query -capture.
trigger -set -gatedclk <clock-from-query-capture> \
  -frequency <bandwidth-limited-frequency> -polarity H
trigger -set -condition /path/to/trigger.ini -position 0
capture -enable
trigger -enable
trigger -status -wait 1 -timeout 60
upload_uhd -depth 1000000 -position 0 -clock clk5_p -out uvhs_ila
```

The FPGA host clears `HOST_IO_ILA_TRIGGER`, invokes `FPGA_ILA_ARM_CMD`, and then
releases the CPU. It raises that signal at Good Trap or DiffTest failure, then
invokes `FPGA_ILA_UPLOAD_CMD` during normal host cleanup. Generate the host
environment immediately before `fpga-host` so capture starts before CPU release
and upload is followed by trigger/capture cleanup:

```sh
eval "$(make -s host_env FPGA_BACKEND=uvhs \
  CPU=<design> SUFFIX=<tag> FPGA_RUNTIME=<user@fpga-runtime> \
  WORKLOAD=/path/to/workload.txt)"
trap "${FPGA_HOST_CLEANUP_CMD:-:}" 0

/path/to/fpga-host <host arguments>
```

The arm command must use the same runtime work directory as
`uvhs_write_bitstream`. If `$FPGA_HOST` and `$FPGA_RUNTIME` name the same
machine, omit the generated SSH wrapper. The trigger signal must be listed in
the compile-time `trigger_net` group; adding it to RTL with `mark_debug` alone
is not sufficient.

The generated upload hook clears the trigger after every attempted upload.
Clear it explicitly after an interrupted or independently armed capture with:

```sh
make uvhs_ila_clear CPU=<design> SUFFIX=<tag>
```

This runs the prototyping command `trigger -clear`; it removes the configured
conditions so the trigger is no longer armed. Omitting probes at compile time
avoids their resource and timing cost entirely; leaving compiled probes idle
avoids capture and upload traffic but does not recover those implementation
resources. In HSP, capture runs in hardware without stopping the DUT clock.
The upload, waveform generation, and USDB-to-VCD conversion increase
debug-command latency rather than DUT cycle time. A large probe set can still
lower the achievable clock frequency indirectly by adding routing and timing
pressure during compilation.
The runtime command service is serial, so `uvhs_ila_clear` is handled after an
in-flight `uvhs_ila_upload` wait reaches its trigger or timeout; it is not an
asynchronous interrupt for the current wait.

The USDB-to-VCD step is equivalent to:

```sh
USDB=/path/to/UvData.usdb
$UV_ROOT/uvd/uvs/bin/usdb2vcd \
  -i "$USDB" -o "${USDB%.usdb}.vcd"
```

The upload window is controlled when starting the capture:

```sh
make uvhs_ila_arm CPU=<design> SUFFIX=<tag> TRIGGER=/path/to/trigger.ini \
  UVHS_ILA_POSITION=0
make uvhs_ila_upload CPU=<design> SUFFIX=<tag> UVHS_ILA_DEPTH=1000000
```

`UVHS_ILA_DEPTH` is the total uploaded sample count. `UVHS_ILA_POSITION` is the
percentage after the trigger, from 0 through 100. Position 0, the default,
keeps the window before the trigger; 50 centers it; 100 keeps the window after
the trigger. Position 0 requests no intentional post-trigger allocation, but
the trigger-recognition and capture-stop pipeline can still leave a small tail
after the sampled trigger edge. `UVHS_ILA_CLOCK` selects the global clock used
to count upload depth and defaults to the CPU parent `clk5_p`.

Before arming, the runtime counts enabled capture stations on each FPGA. It
limits `UVHS_ILA_CLOCK` to 90 percent of the documented 102.336 Gbit/s per-FPGA
UHD bandwidth, using 512 bits per capture station and clock cycle. The original
sign-off frequency is restored after upload, after an arm failure, or by
`uvhs_ila_clear`.

Before installing the trigger, `ila_arm` queries the enabled UHD capture
stations. It also queries the global clock names and registers every capture
station clock that is not a global clock as a gated clock. This removes
runtime-database-specific clock paths from the Makefile and adapts to replicated
or otherwise renamed gated clocks in a new bitstream. The runtime registers
each discovered clock at the automatically selected capture frequency. This
makes the KMH capture stations advance on actual gated-clock edges, so
clock-gated intervals do not consume station samples.
The vendor documents gated-clock capture as approximate when the clock stops or
changes frequency; the trigger must also eventually receive a gated-clock edge.
Use the free-running parent clock for trigger-only profiles that must remain
observable while the CPU clock is stopped. `UVHS_ILA_TIMEOUT` defaults to 60
seconds.

UHD capture inserts its own external DDR wrapper on every FPGA containing a
probe group. The four PDDR4DME cards on the FPGA FMC3 connectors are reserved
for UHD. The DUT DDR controller is constrained to B0/F0, which owns the separate
`pddr4dme_user_inst`. The default topology also keeps B0/F1 for the USB-UART
daughter card and B0/F2 for CPU/XDMA. This avoids sharing an UHD card with the
DUT DDR controller.

## Compatibility Boundary

The retained compatibility code is limited to observed tool behavior:

- `shell_compat.sh` selects Bash in generated synthesis and PnR launchers and
  translates the observed Vivado-to-UVHS signoff differences for the DDR UI
  clock alias and multicycle reset syntax.
- `uv_shell_exec_compat.sh` prepares the required libffi/libpcre compatibility
  links and restores runtime libraries after the vendor launcher sanitizes
  `LD_LIBRARY_PATH`.
- The generalBus export uses a private generator copy and makes its DCP copy
  synchronous so the project is not removed before the copy finishes.
- `vivado_pre_opt.tcl` preserves the XDMA GT reference clock and marks the
  validated XDMA CDC registers.

The flow does not patch user timing constraints, hierarchy names, VIO/ILA
logic, or DDR pins. The generated signoff UDC is normalized only immediately
before the UVHS timing worker reads it.

## Files

| File | Role |
| --- | --- |
| `uvhs.mk` | Build and runtime target wiring. |
| `../tools/update_core_flist.sh` | Shared Vivado/UVHS RTL file-list entry point. GBus adds `uvhs/common`. |
| `common/` | Owned GBus RTL: GeneralBD bridge, guarded AXI-to-AXIS H2C converter, dual-slot URAM C2H engine, Z16 zero-mask compressor, and host wrapper. |
| `../tools/rtl_filelist_lib.sh` | Nested file-list parsing and path resolution. |
| `../src/tcl/common/{blk_mem_gen_0,AXI_bridge,xdma_ep}.tcl` | Shared Vivado IP/BD generators used by VU19P UVHS IP export and Vivado project creation. `xdma_ep` is XDMA-specific. |
| `compilation/flow_common.tcl` | Shared UVHS path, platform dispatch, config, keep-FPGA, and source helpers. |
| `compilation/frontend_run.tcl` | RTL/IP import, elaboration, and uvsyn frontend. |
| `compilation/backend_run.tcl` | Fill-rate setup, partition, routing, PnR, and database commit. |
| `compilation/export_vivado_ip.tcl` | Runs platform-selected XCI/BD/RTL exports inside Vivado. |
| `compilation/prepare_ip.sh` | Config-stamp guard, Vivado IP orchestration, and shared GeneralBus/GeneralBD helpers. |
| `compilation/timing.tcl` | External clock and asynchronous-group constraints. |
| `compilation/vivado_pre_opt.tcl` | XDMA refclock and CDC constraints (including shallow-scoped async-SoC bus-skew/ASYNC_REG constraints). |
| `compilation/vivado_post_route.tcl` | Checks report presence and DUT `ASYNC_REG` coverage; bus skew and reset recovery/removal are report-only. |
| `compilation/probe_ila.tcl` | Minimal host-trigger UHD probe profile. |
| `compilation/probe_kmh.tcl` | KMH debug UHD probe profile. |
| `compilation/shell_compat.sh` | Generated launcher, worker-makefile, and signoff-constraint compatibility; also serves as the `.uvhs-compat-bin/make` wrapper symlink. |
| `compilation/patched_vivado_compat.sh` | Single-token Bash launcher for `$UV_ROOT/bin/patched_vivado`. |
| `platforms/vu19p/{board,assemble,assign_pin,partition,runtime}.tcl` | VU19P board definition, assembly, pin map, B0/F0+B0/F2 partition, and runtime init. |
| `platforms/vu19p/prepare_ip.sh` | VU19P GeneralBus, GeneralBD, and external DDR DCP preparation hooks. |
| `platforms/vp1902/{board,assemble,partition,runtime}.tcl` | VP1902 board definition, single/dual-FPGA APCP assembly, partition, and safe shared-box runtime init. |
| `platforms/vp1902/prepare_ip.sh` | VP1902 GeneralBus, handshake GeneralBD, and on-board `axi2ddr_noc` preparation hooks. |
| `platforms/vp1902/ip/{AXI_bridge.tcl,blk_mem_gen_0.sv,gbus_axilite_cdc.tcl,dual_port_ram.v,synth_gbd.tcl}` | Versal IP/BD replacements and `generalBD` TDPRAM synthesis sources for VP1902. |
| `ip/gbus/README.md` | Documents the vendor sources used to generate GBus checkpoints. |
| `runtime/uv_shell_exec_compat.sh` | Runtime library wrapper for UVHS shells and generated Python workers. |
| `runtime/runtime_server.tcl` | Download, reset, DDR, flash, capture, and command service. |
| `runtime/runtime_session.sh` | Process lifecycle and atomic command/result transport. |
| `runtime/trigger.ini` | KMH rising-edge host trigger condition. |
| `rapidwright/` | Opt-in RapidWright OOC core reuse, cross-SLR relocation, probe-aware shell PnR, and `fast_sign_off=0` signoff flow (see [rapidwright/README.md](rapidwright/README.md)). |
