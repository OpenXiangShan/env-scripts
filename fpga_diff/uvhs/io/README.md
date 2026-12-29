# UVHS IO Subsystem (`uvhs/io`)

Self-contained RTL, host daemons, and verification suites for opt-in UVHS
virtualized peripherals over GeneralBD / GBus. Implements Virtual UART0
(`UVHS_VUART_ENABLE=1`) and VirtIO 1.1 MMIO v2 over coherent GBus DMA
(`UVHS_VIRTIO_ENABLE=1`, 6-slot framework with VirtIO-BLK and VirtIO-NET),
with shared MMIO routing (`uvhs_peri_demux`), GeneralBD CSR hub
(`uvhs_io_csr_hub`), and top-level wrapper (`uvhs_io_subsys`) kept cleanly
separated from device-specific RTL under `rtl/vuart/` and `rtl/virtio/`.

## Layout

```text
uvhs/io/
├── README.md
├── rtl/
│   ├── uvhs_io_subsys.sv       # Top-level IO wrapper instantiated in core_def_xdma.sv
│   ├── uvhs_peri_demux.sv      # 64-bit AXI4 MMIO demux (0x310a VirtIO, 0x310b vUART0, default CFG)
│   ├── uvhs_io_csr_hub.sv      # GeneralBD CSR hub (USE_EXT_GBD=0 XDMA / 1 GBus)
│   ├── vuart/
│   │   ├── uvhs_vuart_16550.sv # NS16550A AXI4 slave + dual-clock BRAM FIFOs + CSRs
│   │   └── uvhs_vuart_afifo.sv # Synthesizable Gray-pointer async BRAM FIFO
│   └── virtio/
│       ├── uvhs_async_fifo.sv       # DMA clock crossing FIFO
│       ├── uvhs_virtio_mmio_gbus.sv # 6-slot VirtIO-MMIO v2 proxy + VIO_SWRITE + VIO_DMA_WIN
│       └── uvhs_gbus_dma_bridge.sv  # Coherent AXI3-to-AXI4 dual-clock GBus DMA bridge
├── host/
│   ├── Makefile                # Native mock/broker build & libuvgbus.so runtime build
│   ├── common/                 # Shared GBus RPC protocol and C++17 client
│   ├── gbusd/                  # Single-owner GBus RPC broker (uvhs_gbusd)
│   ├── vuartd/                 # 1-to-N PTY & Unix-socket hub daemon (uvhs_vuartd)
│   ├── virtiod/                # Multi-slot VirtIO host daemon (uvhs_virtiod, BLK + NET)
│   └── tests/                  # vUART mux (test_vuart_mux.py) & VirtIO-NET (test_virtio_net.cpp)
└── tb/
    ├── Makefile                # Verilator -Wall lint + vUART, serializer & VirtIO suites
    ├── sim_gbus_axilite_cdc.sv # AXI-Lite simulation model for the serializer bench
    ├── sim_generalBD.sv        # Behavioral U2.2 generalBD model
    ├── sim_generalBus.sv       # Behavioral U2.2 generalBus stub
    ├── tb_vuart_top.sv / tb_vuart.cpp
    ├── tb_gbus_serializer.sv / tb_gbus_serializer.cpp
    └── tb_virtio_top.sv / tb_virtio.cpp
```

## Hardware Architecture & CSR Map

With both options off (default), `core_def_xdma.sv` omits the IO subsystem.
The standard VU19P layout uses `/dev/ttyUSB0` on `b0.f1`.

With either option enabled, the IO subsystem sits between `FpgaTop.soc_peri`
and `CFG_AXI_bridge_i`. On VU19P it shares the bridge's FPGA (normally
`b0.f0`; see [partition.tcl](../platforms/vu19p/partition.tcl)).

- **vUART (`UVHS_VUART_ENABLE=1`)**: `uvhs_peri_demux` routes `0x310b_xxxx` to
  `uvhs_vuart_16550` (NS16550A `reg-shift=2, reg-io-width=4`, 8 KiB TX / 2 KiB
  RX dual-clock BRAM FIFOs crossing `inter_soc_clk` <-> GBus clock). The vUART
  drives PLIC source 40. Disabling it preserves the physical UART interrupt.
- **VirtIO (`UVHS_VIRTIO_ENABLE=1`)**: Six 4 KiB slots at `0x310a_0000`
  through `0x310a_5fff` drive `FpgaTop.soc_ext_intrs[63:58]`. A dedicated
  `U_UVHS_VIRTIO_GBUS` drives `FpgaTop.soc_dma` through five async FIFOs.
  The CPU AXI width must match GeneralBus: 64 bits for XDMA or `NO_DIFF=1`,
  256 bits for a GBus DiffTest host. Other MMIO goes to `CFG_AXI_bridge_i`.
- **GBus CSR transport**:
  - **XDMA or `NO_DIFF=1` (`USE_EXT_GBD=0`)**: `uvhs_io_csr_hub` instantiates a local
    `generalBD` (`U_UVHS_IO_GENERALBD`) attached to `U_UVHS_FLASH_GBUS`, using
    a dedicated `io_gbus_rstn` (`sys_rstn & rstn_sw4`) so host CPU resets do
    not disturb the GBus control plane.
  - **GBus (`USE_EXT_GBD=1`)**: `uvhs_io_csr_hub` attaches to `U_GBUS_HOST`'s
    existing `generalBD` (`instance=0`) through a 64-entry strict in-order read
    serializer across `HostConfigBar` (`0x1000..0x103C`), C2H DMA
    (`0x2200..0x2254`), and IO CSRs (`0x4xxx` and, with VirtIO, `0x5xxx`).

| GBus Offset | Register | Description |
|---|---|---|
| `0x4F00` | `IO_MAGIC` | `0x5556_494F` (`"UVIO"`) |
| `0x4F04` | `IO_CAPS` | `{virtio_slots, vuart_ch_cnt, ver=1, feat_mask}` (bit 0: vUART; bit 2: VirtIO) |
| `0x4F08` | `IO_HEARTBEAT` | Free-running GBus clock counter |
| `0x4F0C` | `IO_SCRATCH` | 32-bit R/W scratch register |
| `0x4000` | `CTRL` | `[0]` enable, `[1]` force_tx_ready, `[2]` clear TX, `[3]` clear RX, `[4]` hw_loopback |
| `0x4004` | `STATUS` | `[15:0]` tx_count, `[31:16]` rx_free |
| `0x4008` | `TX_POP_PACKED` | Packed 0..3 TX bytes (`[25:24]=nbytes`, `[31]=more_avail`) |
| `0x400C` | `RX_PUSH_PACKED` | Packed 1..3 RX bytes (`[25:24]=nbytes`) |
| `0x4010..0x4020` | Counters & Diag | `TX_DROP_CNT` (W1C), `TX_TOTAL_CNT`, `RX_TOTAL_CNT`, `RX_DROP_CNT` (W1C), `UART_DIAG` |
| `0x4040..0x40FC` | Burst Window | 48-word alias for `TX_POP_PACKED` (R) / `RX_PUSH_PACKED` (W) |
| `0x5000..0x502C` | VirtIO Mailbox | MMIO proxy status/addr/wdata/rdata/commit, atomic IRQ SET/CLR, control, stats, `VIO_DMA_BASE` |
| `0x5030..0x503C` | `VIO_SWRITE` | Atomic single-beat byte-masked 64-bit coherent write (`ADDR`, `DATA_LO`, `DATA_HI`, `CTRL`) |
| `0x5040` | `VIO_DMA_WIN` | 256 MiB paged bank selector for 28-bit `U_UVHS_VIRTIO_GBUS` bulk DMA |

> **VirtIO DMA address range**: `VIO_SWRITE_ADDR` is 32-bit and `uvhs_virtiod`
> enforces a `<4 GiB` DMA wire-address ceiling (`<=2 GiB` guest DRAM at
> `0x8000_0000` on BOOM and KMH when `VIO_DMA_BASE=0`).

## Build, Run & Verification

```sh
# 1. Single-FPGA BOOM build with Virtual UART and VirtIO-BLK on b0.f0
make -C fpga_diff uvhs CPU=boom CORE_DIR=/path/to/release/build \
  NO_DIFF=1 UVHS_VUART_ENABLE=1 UVHS_VIRTIO_ENABLE=1 UVHS_SINGLE_FPGA=b0.f0 \
  UVHS_GCLK_LIST="0 1 2 3" SUFFIX=boom-virtio-f0

# 2. Verilator: vUART, ordered reads, VirtIO RTL and BLK/reset E2E
make -C fpga_diff/uvhs/io/tb clean lint test

# 3. Host tools (native mock/broker suite or libuvgbus.so runtime binaries)
make -C fpga_diff/uvhs/io/host clean test
make -C fpga_diff/uvhs/io/host uvhs UV_ROOT=/path/to/UVH_P4_0602

# 4. Bind multiplexed virtual UART PTYs (locally or over SSH via FPGA_RUNTIME)
eval "$(fpga_diff/uvhs/runtime/bind_uart.sh --mode vuart --fpga 0 \
  --ro-pty-link /tmp/vuart0.ro)"

# 5. Run VirtIO-BLK + VirtIO-NET via broker (using the build's DMA instance)
#    --net user requires libslirp (auto-detected via pkg-config; override with
#    HAVE_LIBSLIRP=1|0 or LIBSLIRP_PREFIX=<dir>); --net sock:<path> and tap:<if>
#    have zero external dependencies.
fpga_diff/uvhs/io/host/build/uvhs_virtiod_uvhs --transport broker \
  --sock /tmp/uvhs-gbusd.sock --fpga 0 --dma-instance 1 \
  --image disk.img --net user
```
