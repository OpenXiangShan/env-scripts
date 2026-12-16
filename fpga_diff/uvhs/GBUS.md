# UVHS GBus DiffTest Guide

Concise build, run, register, and recovery reference for `DIFFTEST_HOSTIF=GBUS`
on UVHS (`b0.f2` host path). General UVHS flow and XDMA options remain in
[README.md](README.md).

## 1. Architecture & Reset Contract

- **C2H Dual-Slot URAM**: Uses a 1 MiB URAM ring at `[0x0fb0_0000, 0x0fc0_0000)`
  (`2 x 512 KiB` slots, `960 x 544 B` Z16 zero-mask frames + `32 B` `SLT1`
  header = `522,272 B` per slot). `fpga-host` checks endpoint ID (`0x4742_5332`)
  and geometry (`0x03c0_0220`) on startup before touching BAR/H2C.
- **Paths**:
  - **C2H**: `HostEndpoint` → `uvhs_gbus_z16` (`768 B → 544 B`) →
    `uvhs_gbus_c2h_dma` (`b0.f2` URAM) → `uvw_general_bus` (AXI3 port 0 reads).
  - **H2C**: `uvw_general_bus` (AXI3 port 0 writes) → `uvhs_gbus_axi_to_axis`
    (with built-in H2C legality guard) → `DifftestMemCtrl` (`H2CAXIs2Mem`,
    sequential DRAM load from `0x8000_0000`).
  - **BAR**: `generalBD` (`gbus_host_clk` / `rstn_sw4`) →
    `uvhs_generalbd_axilite_bridge` → `uvhs_axilite_cdc_bridge` → `XDMAConfigBar`
    (`sys_clk_i` / `sys_rstn`).
- **Reset**: Use `uvhs_reset_cpu` (`SW5`) only between clean, completed runs.
  After an interrupted or hung run, stop the active runtime (`uvhs_runtime_stop`)
  and recover **SW6 + SW4 together** via `uvhs_write_bitstream` (or
  `uvhs_hold_soc_for_download` + `uvhs_release_soc_after_download`).

## 2. Build

**Bitstream** (`CORE_DIR` points to `<release>/build`; `U_GBUS_HOST` is placed
on `b0.f2` automatically; use `DDR_ECC=1` for `CPU=kmh`, `DDR_ECC=0` for
`CPU=nutshell`):

```sh
make -C env-scripts/fpga_diff uvhs \
  FPGA_BACKEND=uvhs CPU=nutshell NO_DIFF=0 DDR_ECC=0 \
  DIFFTEST_HOSTIF=GBUS UVHS_PROBE_TCL= \
  CORE_DIR=<release>/build \
  UVHS_TEMPLATE_DIR=<template_dir> \
  UVHS_UVW_AXI4_TO_DDR4_SRC=<ddr_ip_dir>
```

**Host (`fpga-host`)** (point `GBUS_RUNTIME_ROOT` at `<uvhs_root>/runtime_sw_service/export/gbus_runtime`
or set `GBUS_LIBUVGBUS=/path/to/libuvgbus.so`):

```sh
NOOP_HOME=<release> make -C <release>/difftest fpga-host \
  RELEASE=1 FPGA=1 DIFFTEST_PERFCNT=1 USE_XDMA_H2C=1 \
  DIFFTEST_HOSTIF=GBUS \
  GBUS_RUNTIME_ROOT=/nfs/tools/UVHS/UVH_P4_0602/runtime_sw_service/export/gbus_runtime
```

## 3. Run

```sh
# 1. Program & start runtime session (verify B0.F2 gbus in `query -ipinfo`)
make -C env-scripts/fpga_diff uvhs_write_bitstream \
  FPGA_BACKEND=uvhs CPU=nutshell DIFFTEST_HOSTIF=GBUS \
  UVHS_RUNTIME_DB=<work>/hw.dat

# 2. Run DiffTest (defaults: localhost, B0.F2, GBUS_TIMING=0)
./fpga-host -i <workload.bin> --diff=<riscv64-nemu-interpreter-so> --ram-size=128MB

# 3. Teardown
make -C env-scripts/fpga_diff uvhs_halt_soc uvhs_runtime_stop \
  FPGA_BACKEND=uvhs CPU=nutshell DIFFTEST_HOSTIF=GBUS
```

| Env Var | Default | Description |
| --- | --- | --- |
| `GBUS_HOST` | `localhost` | UVHS runtime daemon host (`127.0.0.1` or remote IP) |
| `GBUS_BOARD` / `GBUS_FPGA` | `0` / `2` | Target board and FPGA hosting `U_GBUS_HOST` (`B0.F2`) |
| `GBUS_TIMING` | `0` | Set `1` to print H2C/C2H timing and wire efficiency summary |

## 3.5 Remote Relay (`fpga-gbus-relay`, Recommended for Weak Runtime Hosts)

When the UVHS runtime host has limited single-thread CPU performance for
FastREF/ForkREF checking, direct remote `libuvgbus.so` TCP transfers are
serialized by stop-and-wait RPCs (~50 MB/s over 1GbE). Instead, run
`fpga-gbus-relay` locally on the UVHS runtime host (`127.0.0.1`, linking
`libuvgbus.so`) to stream MASK-COL compressed packets over TCP to a standard
XDMA/relay `fpga-host` on a stronger compute host (which requires **no**
`libuvgbus.so` dependency).

All commands can be dispatched from the compute host via `relay_host_env`
(see [tools/relay/README.md](../tools/relay/README.md)):

```sh
# Run on the compute host after write_bitstream / write_flash / reset_cpu:
eval "$(make -s -C env-scripts/fpga_diff relay_host_env \
  FPGA_BACKEND=uvhs DIFFTEST_HOSTIF=GBUS CPU=kmh BIND_UART=0 \
  XDMA_RELAY_BOARD=hejian-runtime \
  XDMA_RELAY_DAEMON=/path/to/fpga-gbus-relay \
  XDMA_RELAY_LISTEN=<compute-ipv4> XDMA_RELAY_PORT=55273)"
trap "${FPGA_HOST_CLEANUP_CMD:-:}" EXIT
/path/to/fpga-host -i <workload.bin> --ref-mode fork --diff <nemu.so> ...
```

For manual two-host invocation (shared `0600` token file on both hosts):

```sh
# 1. Compute host (standard DIFFTEST_HOSTIF=XDMA fpga-host, starts listening):
XDMA_RELAY_LISTEN=<compute-ipv4> XDMA_RELAY_PORT=55273 \
  XDMA_RELAY_TOKEN_FILE=/dev/shm/relay.tok XDMA_RELAY_COMPRESSED_POOL=1 \
  ./fpga-host -i <workload.bin> --ref-mode fork --diff <nemu.so> ...

# 2. UVHS runtime host (connects to local 127.0.0.1 daemon & compute host):
./fpga-gbus-relay --connect <compute-ipv4> --port 55273 \
  --token-file /dev/shm/relay.tok --gbus-host 127.0.0.1 --board 0 --fpga 2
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
| `endpoint id mismatch` or `geometry mismatch` | Program a matching dual-slot GBus bitstream and verify `GBUS_FPGA` against `query -ipinfo` (`B0.F2`). |
| BAR read/write timeout on startup | Check `query -reset` (`rstn_sw6` and `rstn_sw4` must be `1`); stop runtime and re-run `uvhs_write_bitstream`. |
| `RTL stream reset or sequence desync mid-run` | Stop active runtime (`uvhs_runtime_stop`), recover SW6+SW4 via `uvhs_write_bitstream`, and restart `fpga-host`. |
| `SIGILL` or `GLIBC_* not found` on runtime host | Rebuild `fpga-host` with `-march=x86-64 -mtune=generic` (no `-march=native`) and bundle matching glibc/libuvgbus. |
