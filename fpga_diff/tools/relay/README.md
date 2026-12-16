# Remote DiffTest Relay (XDMA & GBus)

When the FPGA board or UVHS runtime machine has limited single-thread CPU
performance for FastREF/ForkREF checking, the optional relay offloads
`fpga-host` and its NEMU reference checkers to a stronger compute host while
keeping physical board I/O local to the board/runtime machine.

- **XDMA (`DIFFTEST_HOSTIF=XDMA`)**: builds `fpga-xdma-relay` via
  `make fpga-xdma-relay` in DiffTest (no generated CPU profile or vendor SDK
  required).
- **GBus (`DIFFTEST_HOSTIF=GBUS`)**: builds `fpga-gbus-relay` via
  `make fpga-gbus-relay` in DiffTest. Only `fpga-gbus-relay` on the UVHS
  runtime machine links `libuvgbus.so` to pull local `127.0.0.1` C2H slots at
  full speed; the compute-side `fpga-host` is a standard XDMA/relay build with
  zero `libuvgbus.so` dependency.

Use `relay_host_env` on the compute host so all commands (daemon launch, token
exchange, BAR/H2C/C2H transport, and teardown) are orchestrated from the
compute host without manually running commands on both machines. Only
`XDMA_RELAY_BOARD` is required; defaults can be overridden via environment
variables:

    DIFFTEST_HOSTIF=XDMA          # or GBUS
    XDMA_RELAY_BOARD=<board-ssh-alias>
    XDMA_RELAY_DAEMON=fpga-xdma-relay  # defaults to fpga-gbus-relay for GBUS
    XDMA_RELAY_LISTEN=            # derive compute IPv4 from SSH
    XDMA_RELAY_PORT=55273
    XDMA_RELAY_ZSTD=1             # MASK-COL/ZSTD compression on by default
    XDMA_RELAY_COMPRESSED_POOL=1  # C1-Lite compressed slab pool on by default
    GBUS_HOST=127.0.0.1           # GBUS only: local runtime daemon address
    GBUS_BOARD=0                  # GBUS only: target board index
    GBUS_FPGA=2                   # GBUS only: target FPGA hosting U_GBUS_HOST

Evaluate `relay_host_env` output and register `FPGA_HOST_CLEANUP_CMD` as the
exit trap, as shown below. `XDMA_RELAY_BOARD` selects the machine owning the
XDMA PCIe card or UVHS GBus runtime daemon. `FPGA_RUNTIME` continues to select
programming, DDR/ILA control, and optional UART; these endpoints may be the
same machine (e.g., `hejian-runtime` for UVHS GBus) or independent.
Use `BIND_UART=0` if UART is already captured separately. Both Vivado (XDMA)
and UVHS (XDMA or GBUS) support `relay_host_env`.

By default both hosts use the compute IPv4 address reported by the board's
`SSH_CONNECTION`. Set `XDMA_RELAY_LISTEN` to a reachable compute IPv4 address
when using a jump host.
XDMA_RELAY_PORT is the compute-side listening port. Board-to-compute TCP carries
the data, while SSH starts and supervises the daemon. XDMA_RELAY_DAEMON is found
in the board host's PATH, or accepts an explicit executable path.
C2H compression is enabled by default; set XDMA_RELAY_ZSTD=0 for raw data.
SSH uses noninteractive authentication.

Startup checks existing XDMA device users with board-side fuser. Coordinate
board ownership externally as usual; this check is not a hardware lock.
Each invocation creates private random token files on both hosts. The token
travels over SSH stdin, and is never printed or placed in process arguments.
The TCP stream is unencrypted: use a trusted internal network or an independently
secured tunnel. Tokens reject an unrelated relay session.

FPGA_HOST_CLEANUP_CMD stops only this SSH-supervised daemon, removes its token
files, and preserves the existing UART cleanup command. The daemon also exits
when the transport disconnects. Its connection deadline is 120 seconds,
allowing relay_host_env to run before fpga-host starts listening. Diagnostics
are in XDMA_RELAY_LOG until cleanup; copy the log before cleanup if needed.
The existing host_env target never starts a relay, even when relay variables
are set. Select this feature explicitly through relay_host_env or the script.

The standalone tools/relay/host_env.sh entrypoint accepts the same variables
and prints sourceable settings without ILA/UART setup. Use it when a caller
already manages the runtime. Existing hardware reset and workload-loading
ordering still applies; this helper does not program or reset the FPGA.
For example, when managing runtime hooks separately, run this on the compute
host (replace the illustrative address and executable path):

    eval "$(XDMA_RELAY_BOARD=fpga \
      XDMA_RELAY_DAEMON=/opt/difftest/fpga-xdma-relay \
      XDMA_RELAY_LISTEN=192.0.2.10 XDMA_RELAY_PORT=55273 \
      bash tools/relay/host_env.sh)"
    trap "${FPGA_HOST_CLEANUP_CMD:-:}" EXIT
    /path/to/fpga-host ...

## Integration boundary

`relay.mk`, `host_env.sh` and this document contain the complete relay feature.
The main FPGA Makefile only includes `tools/relay/relay.mk`. The `relay_host_env` target
wraps the existing backend-neutral `host_env` target and composes its cleanup
hook. Vivado/UVHS targets and their UART, ILA and DDR setup do not depend on
relay. `XDMA_RELAY_BOARD` is required for the explicit relay target.

For combined runtime and relay setup, run from `fpga_diff` on the compute host:

    # XDMA relay example (e.g., S2C VU19P board host -> compute host)
    eval "$(make -s relay_host_env FPGA_BACKEND=uvhs CPU=kmh BIND_UART=0 \
      XDMA_RELAY_BOARD=fpga XDMA_RELAY_DAEMON=/opt/difftest/fpga-xdma-relay \
      XDMA_RELAY_LISTEN=192.0.2.10 XDMA_RELAY_PORT=55273)"
    trap "${FPGA_HOST_CLEANUP_CMD:-:}" EXIT
    /path/to/fpga-host ...

    # UVHS GBus relay example (hejian-runtime GBus -> compute host)
    eval "$(make -s relay_host_env FPGA_BACKEND=uvhs DIFFTEST_HOSTIF=GBUS \
      CPU=kmh BIND_UART=0 XDMA_RELAY_BOARD=hejian-runtime \
      XDMA_RELAY_DAEMON=/path/to/fpga-gbus-relay \
      XDMA_RELAY_LISTEN=172.38.11.131 XDMA_RELAY_PORT=55273)"
    trap "${FPGA_HOST_CLEANUP_CMD:-:}" EXIT
    /path/to/fpga-host ...
