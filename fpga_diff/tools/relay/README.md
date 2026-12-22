# Remote FPGA Relay (XDMA & GBus)

When the FPGA board or UVHS runtime machine has limited single-thread CPU
performance for FastREF/ForkREF checking, the relay offloads `fpga-host` and
its NEMU reference checkers to a stronger compute host while keeping physical
board I/O local to the board/runtime machine.

- **Compute host (`fpga-host`)**: a single uniform binary built normally in
  DiffTest with **zero `libuvgbus.so` dependency** talks to local XDMA,
  `fpga-xdma-relay`, and `fpga-gbus-relay`.
- **XDMA (`DIFFTEST_HOSTIF=XDMA`)**: builds `fpga-xdma-relay` via
  `make fpga-xdma-relay` in DiffTest (no generated CPU profile or vendor SDK
  required).
- **GBus (`DIFFTEST_HOSTIF=GBUS`)**: builds `fpga-gbus-relay` via
  `make fpga-gbus-relay` in DiffTest. `fpga-gbus-relay` is the only binary
  linking `libuvgbus.so` on the UVHS runtime machine to pull local `127.0.0.1`
  C2H slots at full speed.

Use `relay_host_env` on the compute host so all commands (daemon launch, token
exchange, BAR/H2C/C2H transport, and teardown) are orchestrated from the
compute host without manually running commands on both machines. Only
`FPGA_RELAY_BOARD` is required; defaults can be overridden via environment
variables:

    DIFFTEST_HOSTIF=XDMA          # or GBUS
    FPGA_RELAY_BOARD=<board-ssh-alias>
    FPGA_RELAY_DAEMON=fpga-xdma-relay  # defaults to fpga-gbus-relay for GBUS
    FPGA_RELAY_LISTEN=            # derive compute IPv4 from SSH
    FPGA_RELAY_PORT=55273
    FPGA_RELAY_COMPRESSED_POOL=1  # enabled by default in fpga-host (set 0 to disable)
    FPGA_RELAY_POOL_MB=           # optional slab ring override (16..4096 MiB, power of two)
    GBUS_HOST=127.0.0.1           # GBUS only: local runtime daemon address
    GBUS_BOARD=0                  # GBUS only: target board index
    GBUS_FPGA=2                   # GBUS only: target FPGA hosting U_GBUS_HOST

Evaluate `relay_host_env` output and register `FPGA_HOST_CLEANUP_CMD` as the
exit trap, as shown below. `FPGA_RELAY_BOARD` selects the machine owning the
XDMA PCIe card or UVHS GBus runtime daemon. `FPGA_RUNTIME` continues to select
programming, DDR/ILA control, and optional UART; these endpoints may be the
same machine (e.g., `hejian-runtime` for UVHS GBus) or independent.
Use `BIND_UART=0` if UART is already captured separately. Both Vivado (XDMA)
and UVHS (XDMA or GBUS) support `relay_host_env`.

By default both hosts use the compute IPv4 address reported by the board's
`SSH_CONNECTION`. Set `FPGA_RELAY_LISTEN` to a reachable compute IPv4 address
when using a jump host.
`FPGA_RELAY_PORT` is the compute-side listening port. Board-to-compute TCP
carries the MASK-COL + ZSTD compressed stream, while SSH starts and supervises
the daemon. `FPGA_RELAY_DAEMON` is found in the board host's `PATH`, or accepts
an explicit executable path. SSH uses noninteractive authentication.

Startup checks existing XDMA device users with board-side `fuser` when
`DIFFTEST_HOSTIF=XDMA`. Coordinate board ownership externally as usual; this
check is not a hardware lock. Each invocation creates private random token files
on both hosts. The token travels over SSH stdin, and is never printed or placed
in process arguments. The TCP stream is unencrypted: use a trusted internal
network or an independently secured tunnel. Tokens reject an unrelated relay
session.

`FPGA_HOST_CLEANUP_CMD` stops only this SSH-supervised daemon, removes its token
files, and preserves the existing UART cleanup command. The daemon also exits
when the transport disconnects. Its connection deadline is 120 seconds, allowing
`relay_host_env` to run before `fpga-host` starts listening. Diagnostics are in
`FPGA_RELAY_LOG` until cleanup; copy the log before cleanup if needed. The
existing `host_env` target never starts a relay, even when relay variables are
set. Select this feature explicitly through `relay_host_env` or the script.

The standalone `tools/relay/host_env.sh` entrypoint accepts the same variables
and prints sourceable settings without ILA/UART setup. Use it when a caller
already manages the runtime. Existing hardware reset and workload-loading
ordering still applies; this helper does not program or reset the FPGA.
For example, when managing runtime hooks separately, run this on the compute
host (replace the illustrative address and executable path):

    eval "$(FPGA_RELAY_BOARD=fpga \
      FPGA_RELAY_DAEMON=/opt/difftest/fpga-xdma-relay \
      FPGA_RELAY_LISTEN=192.0.2.10 FPGA_RELAY_PORT=55273 \
      bash tools/relay/host_env.sh)"
    trap "${FPGA_HOST_CLEANUP_CMD:-:}" EXIT
    /path/to/fpga-host ...

## Integration boundary

`relay.mk`, `host_env.sh` and this document contain the complete relay feature.
The main FPGA Makefile only includes `tools/relay/relay.mk`. The `relay_host_env`
target wraps the existing backend-neutral `host_env` target and composes its
cleanup hook. Vivado/UVHS targets and their UART, ILA and DDR setup do not
depend on relay. `FPGA_RELAY_BOARD` is required for the explicit relay target.

For combined runtime and relay setup, run from `fpga_diff` on the compute host:

    # XDMA relay example (e.g., S2C VU19P board host -> compute host)
    eval "$(make -s relay_host_env FPGA_BACKEND=uvhs CPU=kmh BIND_UART=0 \
      FPGA_RUNTIME=fpga-runtime FPGA_RELAY_BOARD=fpga \
      FPGA_RELAY_DAEMON=/opt/difftest/fpga-xdma-relay \
      FPGA_RELAY_LISTEN=192.0.2.10 FPGA_RELAY_PORT=55273)"
    trap "${FPGA_HOST_CLEANUP_CMD:-:}" EXIT
    /path/to/fpga-host ...

    # UVHS GBus relay example (hejian-runtime GBus -> compute host)
    eval "$(make -s relay_host_env FPGA_BACKEND=uvhs DIFFTEST_HOSTIF=GBUS \
      CPU=kmh BIND_UART=0 FPGA_RUNTIME=hejian-runtime \
      FPGA_RELAY_BOARD=hejian-runtime \
      FPGA_RELAY_DAEMON=/path/to/fpga-gbus-relay \
      FPGA_RELAY_LISTEN=172.38.11.131 FPGA_RELAY_PORT=55273)"
    trap "${FPGA_HOST_CLEANUP_CMD:-:}" EXIT
    /path/to/fpga-host ...
