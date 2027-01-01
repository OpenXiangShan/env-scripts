# UVHS GBus DiffTest Guide

Concise build, run, register, and recovery reference for `DIFFTEST_HOSTIF=GBUS`
on UVHS (`b0.f2` host path on VU19P; single-FPGA VP1902 defaults to `b0.f3`).
General UVHS flow and XDMA options remain in [README.md](README.md).

## 1. Architecture & Reset Contract

- **C2H Dual-Slot URAM**: Uses a 1 MiB URAM ring at `[0x0fb0_0000, 0x0fc0_0000)`
  (`2 x 512 KiB` slots, `960 x 544 B` Z16 zero-mask frames + `32 B` `SLT1`
  header = `522,272 B` per slot). `fpga-gbus-relay` checks endpoint ID
  (`0x4742_5332`) and geometry (`0x03c0_0220`) on startup before touching
  BAR/H2C.
- **Paths**:
  - **C2H**: `HostEndpoint` → `uvhs_gbus_z16` (`768 B → 544 B`) →
    `uvhs_gbus_c2h_dma` (`b0.f2` URAM on VU19P; `b0.f3` on single-FPGA VP1902) → `uvw_general_bus` (AXI3 port 0 reads).
  - **H2C**: `uvw_general_bus` (AXI3 port 0 writes) → `uvhs_gbus_axi_to_axis`
    (with built-in H2C legality guard) → `DifftestMemCtrl` (`H2CAXIs2Mem`,
    sequential DRAM load from `0x8000_0000`).
  - **BAR**: `generalBD` (`gbus_host_clk` / `rstn_sw4`) →
    `uvhs_generalbd_axilite_bridge` → `gbus_axilite_cdc` (Vivado
    `axi_clock_converter` DCP on VU19P; 2-clock SmartConnect DCP on VP1902) →
    `HostConfigBar` (`sys_clk_i` / `sys_rstn`).
- **Transport**: All GBus runs use the local `fpga-gbus-relay` daemon on the
  UVHS runtime host (`127.0.0.1`, linking `libuvgbus.so`) streaming MASK-COL +
  ZSTD slabs over TCP to a standard `fpga-host` (which has **zero**
  `libuvgbus.so` dependency and supports FastREF/ForkREF). Single-host runs on
  the runtime machine simply point both sides at `127.0.0.1`.
- **Reset**: Use `uvhs_reset_cpu` (`SW5`) only between clean, completed runs.
  After an interrupted or hung run, stop the active runtime (`uvhs_runtime_stop`)
  and recover **SW6 + SW4 together** via `uvhs_write_bitstream` (or
  `uvhs_hold_soc_for_download` + `uvhs_release_soc_after_download`).

## 2. Build

**Bitstream** (`CORE_DIR` points to `<release>/build`; `U_GBUS_HOST` is placed
on `b0.f2` automatically on VU19P; single-FPGA VP1902 defaults to `b0.f3`; use
`DDR_ECC=1` for `CPU=kmh`, `DDR_ECC=0` for `CPU=nutshell`):

```sh
make -C env-scripts/fpga_diff uvhs \
  FPGA_BACKEND=uvhs CPU=nutshell NO_DIFF=0 DDR_ECC=0 \
  DIFFTEST_HOSTIF=GBUS UVHS_PROBE_TCL= \
  CORE_DIR=<release>/build \
  UVHS_TEMPLATE_DIR=<template_dir> \
  UVHS_UVW_AXI4_TO_DDR4_SRC=<ddr_ip_dir>
# Optional VP1902 single-FPGA build (default b0.f3, no template/DDR dirs needed):
make -C env-scripts/fpga_diff uvhs \
  FPGA_BACKEND=uvhs UVHS_PLATFORM=VP1902 CPU=nutshell NO_DIFF=0 \
  DIFFTEST_HOSTIF=GBUS CORE_DIR=<release>/build SUFFIX=<tag>
```

On `UVHS_PLATFORM=VP1902` single-FPGA builds (`UVHS_KEEP_FPGAS=b0.f3`), set
`UVHS_PLATFORM=VP1902` when running `uvhs_write_bitstream` and pass `GBUS_FPGA=3`
(or `--fpga 3`) to the relay.

**Host (`fpga-host`, on the compute host — zero `libuvgbus.so` dependency)**:

```sh
NOOP_HOME=<release> make -C <release>/difftest fpga-host \
  RELEASE=1 FPGA=1 DIFFTEST_PERFCNT=1 USE_XDMA_H2C=1 \
  USE_THREAD_MEMPOOL=1 DIFFTEST_FAST_REF=1 DIFFTEST_FORK_REF=1
```

**Runtime daemon (`fpga-gbus-relay`, on the UVHS runtime host — the only binary
linking `libuvgbus.so`)**:

```sh
make -C <difftest> fpga-gbus-relay \
  GBUS_RUNTIME_ROOT=/nfs/tools/UVHS/UVH_P4_0602/runtime_sw_service/export/gbus_runtime
```

## 3. Run

### 3.1 Program bitstream

```sh
# Program & start runtime session (verify B0.F2 gbus on VU19P, or B0.F3 on single-FPGA VP1902, in `query -ipinfo`)
make -C env-scripts/fpga_diff uvhs_write_bitstream \
  FPGA_BACKEND=uvhs CPU=nutshell DIFFTEST_HOSTIF=GBUS \
  UVHS_RUNTIME_DB=<work>/hw.dat
```

### 3.2 Run via relay helpers (recommended)

For unprobed builds (such as the NutShell build above), use the standalone
`tools/relay/host_env.sh` helper so no ILA hooks are generated:

```sh
eval "$(DIFFTEST_HOSTIF=GBUS FPGA_RELAY_BOARD=hejian-runtime \
  FPGA_RELAY_DAEMON=/path/to/fpga-gbus-relay \
  FPGA_RELAY_LISTEN=<compute-ipv4> FPGA_RELAY_PORT=55273 \
  bash env-scripts/fpga_diff/tools/relay/host_env.sh)"
trap "${FPGA_HOST_CLEANUP_CMD:-:}" EXIT
/path/to/fpga-host -i <workload.bin> --ref-mode fork --diff <nemu.so> ...
```

For KMH builds with UHD probes enabled, use `make relay_host_env` with matching
`CPU`, `SUFFIX`, and `FPGA_RUNTIME` (see [tools/relay/README.md](../tools/relay/README.md)):

```sh
eval "$(make -s -C env-scripts/fpga_diff relay_host_env \
  FPGA_BACKEND=uvhs DIFFTEST_HOSTIF=GBUS CPU=kmh BIND_UART=0 \
  FPGA_RUNTIME=hejian-runtime FPGA_RELAY_BOARD=hejian-runtime \
  FPGA_RELAY_DAEMON=/path/to/fpga-gbus-relay \
  FPGA_RELAY_LISTEN=<compute-ipv4> FPGA_RELAY_PORT=55273)"
trap "${FPGA_HOST_CLEANUP_CMD:-:}" EXIT
/path/to/fpga-host -i <workload.bin> --ref-mode fork --diff <nemu.so> ...
```

| Env Var | Default | Description |
| --- | --- | --- |
| `GBUS_HOST` | `127.0.0.1` | Local UVHS runtime daemon host passed to `fpga-gbus-relay` |
| `GBUS_BOARD` / `GBUS_FPGA` | `0` / `2` | Target board and FPGA hosting `U_GBUS_HOST` (`B0.F2` on VU19P, `B0.F3` on single-FPGA VP1902) |
| `FPGA_RELAY_BOARD` | *(required)* | SSH host running `uv_runtime_daemon` and `fpga-gbus-relay` |
| `FPGA_RELAY_DAEMON` | `fpga-gbus-relay` | Daemon executable path on `FPGA_RELAY_BOARD` |
| `FPGA_RELAY_LISTEN` / `FPGA_RELAY_PORT` | SSH IP / `55273` | Compute-host bind IPv4 and TCP port |

### 3.3 Manual two-host or single-host invocation

With a shared `0600` token file on both hosts (use `127.0.0.1` for single-host
runs on the runtime machine):

```sh
# 1. Compute host (standard fpga-host; CompressedSlabPool is enabled by default):
FPGA_RELAY_LISTEN=<compute-ipv4> FPGA_RELAY_PORT=55273 \
  FPGA_RELAY_TOKEN_FILE=/dev/shm/relay.tok \
  ./fpga-host -i <workload.bin> --ref-mode fork --diff <nemu.so> ...

# 2. UVHS runtime host (connects to local 127.0.0.1 daemon & compute host):
./fpga-gbus-relay --connect <compute-ipv4> --port 55273 \
  --token-file /dev/shm/relay.tok --gbus-host 127.0.0.1 --board 0 --fpga 2
```

### 3.4 Teardown

```sh
make -C env-scripts/fpga_diff uvhs_halt_soc uvhs_runtime_stop \
  FPGA_BACKEND=uvhs CPU=nutshell DIFFTEST_HOSTIF=GBUS
```

## 4. C2H Register Map

`uvhs_gbus_host_wrapper` subtracts fixed base `0x1000`: Config BAR maps to
GeneralBD `0x1000..0x103c`; C2H registers map to `0x2200..0x2254`.

| Local Offset | GeneralBD Addr | Access | Description |
| --- | --- | --- | --- |
| `0x1200` | `0x2200` | R | `STATUS`: `present[31]`, `frame_err[30]`, `proto_err[29]`, `enabled[7]`, `tvalid[6]`, `pending!=0[5]`, `read_active[4]` |
| `0x1204` | `0x2204` | R/W | `CTRL`: W `enable[0]`, `clear_err[2]` (latched Z16 errors need stream reset), `disable[3]` or `0`; R `armed[1]` |
| `0x1208` | `0x2208` | R | `ID`: `0x4742_5332` |
| `0x120c` | `0x220c` | R | `GEOMETRY`: `{slot_frames[15:0], frame_bytes[15:0]}` (`0x03c0_0220`) |
| `0x123c` | `0x223c` | R/W | R: pending slots (`0..2`); W: `CONSUME` sequence number |
| `0x1250` | `0x2250` | R | `NEXT_SEQ`: next consumer sequence expected on `CONSUME` |
| `0x1254` | `0x2254` | R | `PROD_SEQ`: next producer sequence to publish |

## 5. Troubleshooting

| Symptom | Action |
| --- | --- |
| `unexpected C2H ID` or `geometry mismatch` | Program a matching dual-slot GBus bitstream and verify `--fpga` / `GBUS_FPGA` against `query -ipinfo` (`B0.F2` on VU19P, `B0.F3` on single-FPGA VP1902). |
| BAR read/write timeout on startup | Check `query -reset` (`rstn_sw6` and `rstn_sw4` must be `1`); stop runtime and re-run `uvhs_write_bitstream`. |
| `C2H hardware/desync error` mid-run | Stop active runtime (`uvhs_runtime_stop`), recover SW6+SW4 via `uvhs_write_bitstream`, and restart relay + `fpga-host`. |
| `SIGILL` or `GLIBC_* not found` on runtime host | Rebuild `fpga-gbus-relay` on the runtime host (or with `-march=x86-64 -mtune=generic`) against its local `libuvgbus.so`. |
