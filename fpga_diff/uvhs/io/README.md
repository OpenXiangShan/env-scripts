# UVHS IO Subsystem (`uvhs/io`)

Self-contained RTL, host daemons, and verification suites for opt-in UVHS
virtualized peripherals over GeneralBD / GBus. Currently implements Virtual
UART0 (`UVHS_VUART_ENABLE=1`), with common MMIO routing (`uvhs_peri_demux`),
GeneralBD CSR hub (`uvhs_io_csr_hub`), and top-level wrapper (`uvhs_io_subsys`)
kept cleanly separated from device-specific RTL under `rtl/vuart/`.

## Layout

```text
uvhs/io/
├── README.md
├── rtl/
│   ├── uvhs_io_subsys.sv       # Top-level IO wrapper instantiated in core_def_xdma.sv
│   ├── uvhs_peri_demux.sv      # 64-bit AXI4 MMIO demux (0x310b -> vUART0; default -> CFG)
│   ├── uvhs_io_csr_hub.sv      # GeneralBD CSR hub (USE_EXT_GBD=0 XDMA / 1 GBus)
│   └── vuart/
│       ├── uvhs_vuart_16550.sv # NS16550A AXI4 slave + dual-clock BRAM FIFOs + CSRs
│       └── uvhs_vuart_afifo.sv # Synthesizable Gray-pointer async BRAM FIFO
├── host/
│   ├── Makefile                # Native mock/broker build & libuvgbus.so runtime build
│   ├── common/                 # Shared GBus RPC protocol and C++17 client
│   ├── gbusd/                  # Single-owner GBus RPC broker (uvhs_gbusd)
│   ├── vuartd/                 # 1-to-N PTY & Unix-socket hub daemon (uvhs_vuartd)
│   └── tests/test_vuart_mux.py # 7-test multi-FPGA & dual-task multiplexing suite
└── tb/
    ├── Makefile                # Verilator -Wall lint + vUART & GBus serializer suites
    ├── sim_gbus_axilite_cdc.sv # AXI-Lite simulation model for the serializer bench
    ├── sim_generalBD.sv        # Behavioral U2.2 generalBD model
    ├── tb_vuart_top.sv / tb_vuart.cpp
    └── tb_gbus_serializer.sv / tb_gbus_serializer.cpp
```

## Hardware Architecture & CSR Map

When `UVHS_VUART_ENABLE=0` (default), `core_def_xdma.sv` instantiates no IO
subsystem logic. The standard VU19P layout uses `/dev/ttyUSB0` on `b0.f1`.

When `UVHS_VUART_ENABLE=1`, the IO subsystem sits between `FpgaTop.soc_peri`
and `CFG_AXI_bridge_i`. On VU19P it shares the bridge's FPGA (normally
`b0.f0`; see [partition.tcl](../platforms/vu19p/partition.tcl)).

- **CPU MMIO (`0x310b_0000`)**: `uvhs_peri_demux` routes `0x310b_xxxx` to
  `uvhs_vuart_16550` (NS16550A `reg-shift=2, reg-io-width=4`, 8 KiB TX / 2 KiB
  RX dual-clock BRAM FIFOs crossing `inter_soc_clk` <-> GBus clock) and all
  other peripheral addresses to `CFG_AXI_bridge_i`. The vUART drives PLIC
  source 40.
- **GBus CSR transport**:
  - **XDMA or `NO_DIFF=1` (`USE_EXT_GBD=0`)**: `uvhs_io_csr_hub` instantiates a local
    `generalBD` (`U_UVHS_IO_GENERALBD`) attached to `U_UVHS_FLASH_GBUS`, using
    a dedicated `io_gbus_rstn` (`sys_rstn & rstn_sw4`) so host CPU resets do
    not disturb the GBus control plane.
  - **GBus (`USE_EXT_GBD=1`)**: `uvhs_io_csr_hub` attaches to `U_GBUS_HOST`'s
    existing `generalBD` (`instance=0`) through a 64-entry strict in-order read
    serializer across `HostConfigBar` (`0x1000..0x103C`), C2H DMA
    (`0x2200..0x2254`), and IO CSRs (`0x4000..0x4FFF`).

| GBus Offset | Register | Description |
|---|---|---|
| `0x4F00` | `IO_MAGIC` | `0x5556_494F` (`"UVIO"`) |
| `0x4F04` | `IO_CAPS` | `0x0001_0101` (`ch_cnt=1, ver=1, feat_mask=0x01`) |
| `0x4F08` | `IO_HEARTBEAT` | Free-running GBus clock counter |
| `0x4F0C` | `IO_SCRATCH` | 32-bit R/W scratch register |
| `0x4000` | `CTRL` | `[0]` enable, `[1]` force_tx_ready, `[2]` clear TX, `[3]` clear RX, `[4]` hw_loopback |
| `0x4004` | `STATUS` | `[15:0]` tx_count, `[31:16]` rx_free |
| `0x4008` | `TX_POP_PACKED` | Packed 0..3 TX bytes (`[25:24]=nbytes`, `[31]=more_avail`) |
| `0x400C` | `RX_PUSH_PACKED` | Packed 1..3 RX bytes (`[25:24]=nbytes`) |
| `0x4010..0x4020` | Counters & Diag | `TX_DROP_CNT` (W1C), `TX_TOTAL_CNT`, `RX_TOTAL_CNT`, `RX_DROP_CNT` (W1C), `UART_DIAG` |
| `0x4040..0x40FC` | Burst Window | 48-word alias for `TX_POP_PACKED` (R) / `RX_PUSH_PACKED` (W) |

## Build, Run & Verification

```sh
# 1. Single-FPGA BOOM build with GBus + Virtual UART on b0.f0
make -C fpga_diff uvhs CPU=boom CORE_DIR=/path/to/release/build \
  DIFFTEST_HOSTIF=GBUS UVHS_VUART_ENABLE=1 UVHS_SINGLE_FPGA=b0.f0 \
  UVHS_GCLK_LIST="0 1 2 3" SUFFIX=boom-vuart-f0

# 2. Offline Verilator RTL unit tests (12 vUART + 5 ordered responses)
make -C fpga_diff/uvhs/io/tb clean lint test

# 3. Host tools (native mock/broker suite or libuvgbus.so runtime binaries)
make -C fpga_diff/uvhs/io/host clean test
make -C fpga_diff/uvhs/io/host uvhs UV_ROOT=/path/to/UVH_P4_0602

# 4. Bind multiplexed virtual UART PTYs (locally or over SSH via FPGA_RUNTIME)
eval "$(fpga_diff/uvhs/runtime/bind_uart.sh --mode vuart --fpga 0 \
  --ro-pty-link /tmp/vuart0.ro)"
```
