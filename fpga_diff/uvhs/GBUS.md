# UVHS GBus Host Interface (`GBS2`)

`DIFFTEST_HOSTIF=GBUS` is an optional UVHS host transport that replaces XDMA
PCIe with the board's built-in GeneralBus / GeneralBD fabric. XDMA remains the
default; the two paths are compile-time exclusive via `DIFFTEST_HOST_GBUS` /
`DIFFTEST_HOST_XDMA`.

## 1. Architecture & Compatibility

- **Protocol ABI (`GBS2`)**: C2H uses a **1 MiB on-chip URAM two-slot ring**
  at `[0x0fb0_0000, 0x0fc0_0000)` (`2 x 512 KiB` slots, `960 x 544 B`
  `ParallelZ16` zero-mask wire frames + `32 B` `SLT1` header = `522,272 B` read
  per slot). The host validates `ID = 0x4742_5332` (`GBS2`), geometry
  `0x03c0_0220`, aperture, and features in the constructor before touching any
  BAR register; legacy `GBS1` / `GBD1` bitstreams are rejected immediately.
- **Data paths**:
  - **C2H**: `SimTop HostEndpoint` → `ParallelZ16` (`768 B → 544 B`) →
    `uvhs_gbus_c2h_dma` (2×512 KiB URAM slots on `b0.f2`) →
    `uvhs_gbus_axi_read_router` → `uvw_general_bus` (AXI3 port 0).
  - **H2C**: `uvw_general_bus` (AXI3 port 0) → `uvhs_gbus_axi_write_guard` →
    `uvhs_gbus_axi_to_axis` (atomic ≤16-beat validation) → `SimTop DifftestMemCtrl`
    (`H2CAXIs2Mem`, sequential physical DRAM write from `0x8000_0000`).
  - **Config BAR**: `generalBD` (`gbus_host_clk` / `rstn_sw4`) →
    `uvhs_generalbd_axilite_bridge` (1 active + 8 queued FIFO, sticky `SLVERR`
    tracking) → `uvhs_axilite_cdc_bridge` → `SimTop XDMAConfigBar`
    (`sys_clk_i` / `sys_rstn`).
- **Reset contract (`SW6` vs `SW4`)**: Software `HOST_IO_CFG_RESET` drains
  in-flight DDR transactions (`H2C`, `MEM_INIT`, and `CPU`) before resetting
  `SimTop`. By contrast, hard `sys_rstn` (`SW6`) directly resets
  `SimTop`/`DifftestMemCtrl` while DDR4 AXI stays on `rstn_sw4` (`SW4`).
  Asserting `SW6` alone mid-DDR-transaction is not supported; hard-reset fault
  recovery must reset both `SW6` and `SW4` together (as performed by the
  download initialization sequence in `uvhs_write_bitstream` /
  `uvhs_hold_soc_for_download` + `uvhs_release_soc_after_download`; note that
  `uvhs_halt_soc` and `uvhs_reset_cpu` toggle `SW5` only).
- **Rebuild pairing**: Bitstream and `fpga-host` must come from matching `GBS2`
  revisions (`FEATURE=0x1f`, including `BAR_STATUS` bit 4) and the same UVHS
  runtime SDK release (e.g., `UVH_P4_0602`).

## 2. Building

### Bitstream (UVHS)

Generate a DiffTest release first (`CORE_DIR=<release>/build`), then build with
`DIFFTEST_HOSTIF=GBUS`:

```sh
make -C env-scripts/fpga_diff uvhs \
  FPGA_BACKEND=uvhs CPU=nutshell NO_DIFF=0 DDR_ECC=0 \
  DIFFTEST_HOSTIF=GBUS UVHS_PROBE_TCL= \
  CORE_DIR=<release>/build \
  UVHS_TEMPLATE_DIR=<template_dir> \
  UVHS_UVW_AXI4_TO_DDR4_SRC=<ddr_ip_dir>
```

> For XiangShan (`CPU=kmh`), keep `DDR_ECC=1` and the 256-bit DDR IP; for
> NutShell (`CPU=nutshell`), use `DDR_ECC=0` and the 64-bit DDR IP. The GBus
> wrapper (`core_def/U_GBUS_HOST`) is constrained to `b0.f2` automatically.

### Host (`fpga-host`)

`libuvgbus.so` is provided by the UVHS installation (not checked into the repo).
Point `GBUS_RUNTIME_ROOT` at `<uvhs_root>/runtime_sw_service/export/gbus_runtime`
(or set `GBUS_LIBUVGBUS=/path/to/libuvgbus.so`):

```sh
NOOP_HOME=<release> make -C <release>/difftest fpga-host \
  RELEASE=1 FPGA=1 DIFFTEST_PERFCNT=1 USE_XDMA_H2C=1 \
  DIFFTEST_HOSTIF=GBUS \
  GBUS_RUNTIME_ROOT=/nfs/tools/UVHS/UVH_P4_0602/runtime_sw_service/export/gbus_runtime
```

> If building on a newer CPU/glibc server and running on an older runtime host
> (e.g., CentOS 7 Xeon), compile a portable binary without `-march=native`
> (`-march=x86-64 -mtune=generic`) and bundle matching glibc/libuvgbus libraries.

## 3. Running on the Board

1. **Program & keep runtime session alive**:
   ```sh
   make -C env-scripts/fpga_diff uvhs_write_bitstream \
     FPGA_BACKEND=uvhs CPU=nutshell DIFFTEST_HOSTIF=GBUS \
     UVHS_RUNTIME_DB=<work>/hw.dat
   ```
   Confirm `Done: download success`, `DDR4 initialize success`, and `query -ipinfo`
   listing `gbus` on `B0.F2`.
2. **Run `fpga-host`** (run `uvhs_reset_cpu` between consecutive workloads):
   ```sh
   GBUS_HOST=127.0.0.1 GBUS_FPGA=2 GBUS_CONFIG_BASE=0x1000 GBUS_TIMING=1 \
   FPGA_UART_PORT=/dev/ttyUSB0 \
   ./fpga-host -i <workload.bin> --diff=<riscv64-nemu-interpreter-so> --ram-size=128MB
   ```
3. **Teardown**:
   ```sh
   make -C env-scripts/fpga_diff uvhs_halt_soc uvhs_runtime_stop \
     FPGA_BACKEND=uvhs CPU=nutshell DIFFTEST_HOSTIF=GBUS
   ```

### Key Runtime Environment Variables

| Variable | Default | Description |
| --- | --- | --- |
| `GBUS_HOST` | `localhost` | UVHS runtime daemon host (`127.0.0.1` when local) |
| `GBUS_BOARD` / `GBUS_FPGA` | `0` / `2` | Target board and FPGA hosting `U_GBUS_HOST` (`B0.F2`) |
| `GBUS_CONFIG_BASE` | `0x1000` | GeneralBD local register window base |
| `GBUS_DDR_BASE` | `0x0` | H2C port-0 starting offset (must be `0` if `GBUS_H2C_VERIFY=1`) |
| `GBUS_H2C_CHUNK_BYTES` | `256` | H2C write transfer size in bytes (raise e.g. `262144` for large images) |
| `GBUS_H2C_VERIFY` | `0` | Read back H2C workload via `GBUS_H2C_VERIFY_FPGA` (only when a readable DDR endpoint exists) |
| `GBUS_C2H_SLOT_POLL` | `0` | `0`: default prepost mode (0 steady-state status reads); `1`: status-polled comparison mode |
| `GBUS_C2H_CONSUME_VERIFY` | `0` (prepost) / `1` (poll) | Read back `NEXT_SEQ` after every slot return (default prepost always verifies final `CONSUME` on normal shutdown) |
| `GBUS_C2H_SLOT_READ_RETRIES` | `2` | Post-publish DMA retries before failing fast |
| `GBUS_C2H_IDLE_TIMEOUT_SEC` | `30` | Empty-slot idle timeout (`0` disables idle timeout; published-slot failures stay bounded) |
| `GBUS_C2H_POLL_US` | `100` | Sleep interval (us) on retries or poll mode |
| `GBUS_TIMING` | `0` | Print H2C/C2H timing, slot counts, and wire efficiency summary |

## 4. `GBS2` Register Map (Local Offset vs Default GeneralBD Address)

`uvhs_gbus_host_wrapper` subtracts `0x1000` (default `GBUS_CONFIG_BASE`) from
every incoming GeneralBD address before decoding:

- **Config BAR**: local offsets `0x0000..0x003c` → default GeneralBD addresses
  `0x1000..0x103c`, forwarded through the AXI-Lite CDC bridge to `SimTop
  XDMAConfigBar`.
- **GBS2 local registers**: local offsets `0x1200..0x1260` → default GeneralBD
  addresses `0x2200..0x2260` (`GBUS_CONFIG_BASE + local_offset`). When probing
  directly with the UVHS SDK, use the `GBUS_CONFIG_BASE + local_offset` column.

| Local Offset | Default GeneralBD Addr | Access | Description |
| --- | --- | --- | --- |
| `0x1200` | `0x2200` | R | `STATUS`: `present[31]`, `frame_error[30]`, `protocol_error[29]`, `enabled[7]`, `tvalid[6]`, `pending!=0[5]`, `read_active[4]` |
| `0x1204` | `0x2204` | R/W | `CTRL`: W `enable[0]`, `clear_err[2]` (latched codec errors require stream reset), `disable[3]` or `0`; R `armed[1]` |
| `0x1208` | `0x2208` | R | `ID`: `0x4742_5332` (`"GBS2"`) |
| `0x120c` | `0x220c` | R | `GEOMETRY`: `{slot_frames[15:0], frame_bytes[15:0]}` (`0x03c0_0220`) |
| `0x1210` / `0x1214` | `0x2210` / `0x2214` | R | C2H aperture base (`0x0fb0_0000`) and size (`0x0010_0000`, 1 MiB) |
| `0x1218` / `0x121c` | `0x2218` / `0x221c` | R | Slot 0 / slot 1 published sequence (`0xffff_ffff` when unpublished) |
| `0x1220..0x1234` | `0x2220..0x2234` | R | AR/CTRL/bad-return diagnostic counters |
| `0x1238` | `0x2238` | R | `FEATURE`: `bar_status[4]`, `zero_mask[3]`, `dual_slot[2]`, `slot_header[1]`, `present[0]` (`0x1f`) |
| `0x123c` | `0x223c` | R/W | R: published-unreturned slot count (`0..2`); W: `CONSUME` sequence number `seq` |
| `0x1248..0x1254` | `0x2248..0x2254` | R | 4-word diagnostic block `{status, pending, next_seq, prod_seq}` (sampled per word) |
| `0x1258..0x125c` | `0x2258..0x225c` | R | Saturating 32-bit AR blocked-cycle and RREADY wait-cycle counters |
| `0x1260` | `0x2260` | R/W1C | `BAR_STATUS`: `present[31]`, `!sys_rstn_sync[2]`, sticky AXI-Lite `rd_err[1]` (W1C), sticky `wr_err[0]` (W1C) |

## 5. Troubleshooting

| Symptom | Root Cause | Action |
| --- | --- | --- |
| `reports legacy GBS1 (0x47425331)` or `id mismatch` | Bitstream and `fpga-host` protocol versions do not match, or wrong `GBUS_FPGA` | Program a `GBS2` bitstream and check `query -ipinfo` for the `gbus` FPGA index (`GBUS_FPGA=2`) |
| `GBus BAR AXI-Lite error (SLVERR/reset abort)` | `sys_rstn` (SW6) was low or pulsed during a BAR access, so CDC returned `SLVERR` (`BAR_STATUS` bits `[1:0]`) | Check `query -reset` (`rstn_sw6`/`rstn_sw4` must be `1`); if SW6 pulsed mid-DDR-transaction, reset both SW6 and SW4 together before restarting |
| `RTL stream reset or sequence desync mid-run` | `stream_rstn` dropped mid-run after slots were retired; DiffTest cannot resync | Run `uvhs_reset_cpu` and restart `fpga-host` |
| `GBUS_H2C_VERIFY=1 requires GBUS_DDR_BASE=0` | Sequential `H2CAXIs2Mem` always loads at `0x8000_0000`; verify readback cannot target a non-zero offset | Keep `GBUS_DDR_BASE=0` (and leave `GBUS_H2C_VERIFY=0` when F2 has no readable DDR port) |
| NutShell `fpga-host` hangs or NEMU faults at `0x40600000` | Workload built for sim UARTLite instead of FPGA UART16550 (`0x310b0000`) | Rebuild AM workload with `-DUART16550=1` and match `riscv64-nutshell-ref_defconfig` NEMU |
| `illegal instruction` (`SIGILL`) or `GLIBC_2.38 not found` on runtime host | `fpga-host` built with `-march=native` or newer glibc than CentOS 7 runtime host | Rebuild with `-march=x86-64 -mtune=generic` and run via bundled `ld-linux-x86-64.so.2` |
