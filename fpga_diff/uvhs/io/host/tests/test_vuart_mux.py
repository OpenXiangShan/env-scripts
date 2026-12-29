#!/usr/bin/env python3
"""
Automated Multi-FPGA & Dual-Task Port Multiplexing Stress Suite for UVHS vUART.

Runs end-to-end against an in-process mock GBus server (4 FPGAs, single-channel
vUART0 matching RTL IO_CAPS=0x00010101 and universal 0x4F00 discovery) plus real
uvhs_gbusd and uvhs_vuartd binaries:
  - T1: Early-boot buffered capture + dual concurrent PTY readers (10k lines +
        SIGKILL/reconnect mid-stream with zero loss + Unix socket replay + log).
  - T2: Interactive RW client (pty0) + RO monitor (pty1) (200 roundtrips + RO
        write rejection).
  - T3: Dual FPGAs (fpga0 burst-16 + fpga1 scalar-1, 256 KiB binary each) over
        one uvhs_gbusd + concurrent 64 KiB DMA (16 KiB broker chunking).
  - T4: Shared broker lifetime, flock exclusion, and bind_uart.sh multi-FPGA
        refcount teardown.
  - T5: Shared RX line atomicity (short, >4 KiB, 16 KiB waiting) + immediate
        Ctrl-C (0x03).
  - T6: Oversized RPC rejection (>16 MiB), broker-restart reconnect, and
        at-most-once RX across independent HW counter reset + dropped reply.
  - T7: 4-FPGA (B0.F0..F3) mux + IO_CAPS rejection + remote socket endpoint
        isolation + <=48w reg_read slicing + runtime_server.tcl checks.
"""

import argparse
import collections
import contextlib
import hashlib
import os
import select
import shlex
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time

REQ_FMT = "<IHHBBBBBBHQII"
RSP_FMT = "<IiII"
REQ_SIZE = struct.calcsize(REQ_FMT)
RSP_SIZE = struct.calcsize(RSP_FMT)
assert REQ_SIZE == 32 and RSP_SIZE == 16

REQ_MAGIC = 0x47425553
RSP_MAGIC = 0x47425552

OP_REG_READ, OP_REG_WRITE, OP_DMA_READ, OP_DMA_WRITE, OP_PING = 1, 2, 3, 4, 5

IO_MAGIC_VAL = 0x5556494F
IO_CAPS_VAL  = 0x00010101  # ch_cnt=1, ver=1, feat_mask=0x01 (vUART0)

RUNTIME_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", "runtime"))


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("socket closed")
        buf.extend(chunk)
    return bytes(buf)


class MockVuartChannel:
    def __init__(self, tx_cap: int = 8192, rx_cap: int = 2048):
        self.lock = threading.Lock()
        self.tx_fifo, self.rx_fifo = collections.deque(), collections.deque()
        self.tx_cap, self.rx_cap = tx_cap, rx_cap
        self.ctrl = 0x1
        self.tx_total = self.tx_drop = self.rx_total = self.rx_drop = 0
        self.rx_event = threading.Event()
        self.tx_space_event = threading.Event()
        self.tx_space_event.set()

    def guest_write_tx(self, data: bytes, timeout: float = 20.0) -> None:
        idx, deadline = 0, time.monotonic() + timeout
        while idx < len(data):
            with self.lock:
                free = self.tx_cap - len(self.tx_fifo)
                if free > 0:
                    take = min(free, len(data) - idx)
                    self.tx_fifo.extend(data[idx:idx + take])
                    self.tx_total = (self.tx_total + take) & 0xFFFFFFFF
                    idx += take
                    if len(self.tx_fifo) >= self.tx_cap:
                        self.tx_space_event.clear()
                    continue
                if self.ctrl & 0x2:
                    self.tx_drop += len(data) - idx
                    return
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("guest_write_tx stalled waiting for host drain")
            self.tx_space_event.wait(timeout=min(0.05, rem))

    def guest_read_rx(self, timeout: float = 0.05) -> bytes:
        with self.lock:
            if self.rx_fifo:
                out = bytes(self.rx_fifo)
                self.rx_fifo.clear()
                self.rx_event.clear()
                return out
        self.rx_event.wait(timeout=timeout)
        with self.lock:
            out = bytes(self.rx_fifo)
            self.rx_fifo.clear()
            self.rx_event.clear()
            return out

    def csr_read(self, reg_off: int) -> int:
        with self.lock:
            if reg_off == 0x00:
                return self.ctrl
            if reg_off == 0x04:
                return (max(0, self.rx_cap - len(self.rx_fifo)) << 16) | min(len(self.tx_fifo), self.tx_cap)
            if reg_off == 0x08 or (reg_off >= 0x40 and (reg_off & 3) == 0):
                n = min(3, len(self.tx_fifo))
                b = [self.tx_fifo.popleft() for _ in range(n)]
                more = 1 if self.tx_fifo else 0
                if len(self.tx_fifo) < self.tx_cap:
                    self.tx_space_event.set()
                word = (more << 31) | (n << 24)
                for k, bv in enumerate(b):
                    word |= bv << (8 * k)
                return word
            if reg_off == 0x10:
                return self.tx_drop
            if reg_off == 0x14:
                return self.tx_total
            if reg_off == 0x18:
                return self.rx_total
            if reg_off == 0x1C:
                return self.rx_drop
            if reg_off == 0x20:
                return ((0x60 | (1 if self.rx_fifo else 0)) << 16) | 0x03
            return 0

    def csr_write(self, reg_off: int, val: int) -> None:
        with self.lock:
            if reg_off == 0x00:
                self.ctrl = val & 0x13
                if val & 0x4:
                    self.tx_fifo.clear()
                    self.tx_space_event.set()
                if val & 0x8:
                    self.rx_fifo.clear()
            elif reg_off == 0x0C or (reg_off >= 0x40 and (reg_off & 3) == 0):
                n = (val >> 24) & 0x3
                if n == 0:
                    return
                if (self.rx_cap - len(self.rx_fifo)) >= n:
                    for k in range(n):
                        self.rx_fifo.append((val >> (8 * k)) & 0xFF)
                    self.rx_total = (self.rx_total + n) & 0xFFFFFFFF
                    self.rx_event.set()
                else:
                    self.rx_drop = (self.rx_drop + n) & 0xFFFFFFFF
            elif reg_off == 0x10 and val != 0:
                self.tx_drop = 0
            elif reg_off == 0x1C and val != 0:
                self.rx_drop = 0


class MockGbusServer:
    """Offline mock GBus server hosting 4 FPGAs (B0.F0..F3) x vUART0 + 1 MiB DMA RAM."""

    def __init__(self, sock_path: str, caps_val: int = IO_CAPS_VAL):
        self.sock_path = sock_path
        self.caps_val = caps_val
        self.fpgas = {f: MockVuartChannel() for f in range(4)}
        self.scratch = {f: 0 for f in range(4)}
        self.heartbeat = self.dma_ops = self.dma_max_slice = self.csr_ops = self.reg_read_max_words = 0
        self.dma_mem = bytearray(1024 * 1024)
        self.dma_lock = threading.Lock()
        self.drop_next_rx_write_rsp = False
        self.stop_event = threading.Event()
        self.srv_sock = self.thread = None

    def start(self) -> None:
        if os.path.exists(self.sock_path):
            os.unlink(self.sock_path)
        self.srv_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.srv_sock.bind(self.sock_path)
        self.srv_sock.listen(16)
        self.srv_sock.settimeout(0.1)
        self.thread = threading.Thread(target=self._accept_loop, daemon=True)
        self.thread.start()

    def stop(self) -> None:
        self.stop_event.set()
        if self.srv_sock:
            with contextlib.suppress(OSError):
                self.srv_sock.close()
        if self.thread:
            self.thread.join(timeout=2.0)
        if os.path.exists(self.sock_path):
            with contextlib.suppress(OSError):
                os.unlink(self.sock_path)

    def _accept_loop(self) -> None:
        while not self.stop_event.is_set():
            try:
                conn, _ = self.srv_sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._serve_conn, args=(conn,), daemon=True).start()

    def _read_word(self, fpga: int, addr: int) -> int:
        self.heartbeat = (self.heartbeat + 1) & 0xFFFFFFFF
        ch = self.fpgas.get(fpga, self.fpgas[0])
        if addr == 0x4F00:
            return IO_MAGIC_VAL
        if addr == 0x4F04:
            return self.caps_val
        if addr == 0x4F08:
            return self.heartbeat
        if addr == 0x4F0C:
            return self.scratch.get(fpga, 0)
        if 0x4000 <= addr <= 0x40FF:
            return ch.csr_read(addr - 0x4000)
        return 0

    def _write_word(self, fpga: int, addr: int, val: int) -> None:
        ch = self.fpgas.get(fpga, self.fpgas[0])
        if addr == 0x4F0C:
            self.scratch[fpga] = val & 0xFFFFFFFF
        elif 0x4000 <= addr <= 0x40FF:
            ch.csr_write(addr - 0x4000, val)

    def _serve_conn(self, conn: socket.socket) -> None:
        try:
            while not self.stop_event.is_set():
                (magic, op, _fl, _pi, _b, fpga, _inst, _ch, _pt, _r,
                 offset, count_or_size, payload_len) = struct.unpack(REQ_FMT, recv_exact(conn, REQ_SIZE))
                if magic != REQ_MAGIC:
                    conn.sendall(struct.pack(RSP_FMT, RSP_MAGIC, -1, 0, 0))
                    break
                payload = recv_exact(conn, payload_len) if payload_len > 0 else b""
                status, rsp_data = 0, b""

                if op == OP_PING:
                    self.csr_ops += 1
                elif op == OP_REG_READ:
                    self.csr_ops += 1
                    self.reg_read_max_words = max(self.reg_read_max_words, count_or_size)
                    words = [self._read_word(fpga, offset + i * 4) for i in range(count_or_size)]
                    rsp_data = struct.pack(f"<{len(words)}I", *words)
                elif op == OP_REG_WRITE:
                    self.csr_ops += 1
                    words = struct.unpack(f"<{count_or_size}I", payload)
                    is_rx_push = (offset == 0x400C or (0x4040 <= offset <= 0x40FC))
                    for i, w in enumerate(words):
                        self._write_word(fpga, offset + i * 4, w)
                    if is_rx_push and self.drop_next_rx_write_rsp:
                        self.drop_next_rx_write_rsp = False
                        break
                elif op in (OP_DMA_READ, OP_DMA_WRITE):
                    with self.dma_lock:
                        self.dma_ops += 1
                        self.dma_max_slice = max(self.dma_max_slice, count_or_size)
                        if offset + count_or_size > len(self.dma_mem) or (op == OP_DMA_WRITE and len(payload) != count_or_size):
                            status = -1
                        elif op == OP_DMA_READ:
                            rsp_data = bytes(self.dma_mem[offset:offset + count_or_size])
                        else:
                            self.dma_mem[offset:offset + count_or_size] = payload
                else:
                    status = -1

                conn.sendall(struct.pack(RSP_FMT, RSP_MAGIC, status, len(rsp_data), 0))
                if rsp_data:
                    conn.sendall(rsp_data)
        except (EOFError, OSError):
            pass
        finally:
            conn.close()


def wait_for_path(path: str, timeout: float = 5.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if os.path.exists(path) or os.path.islink(path):
            return
        time.sleep(0.02)
    raise TimeoutError(f"timed out waiting for {path}")


def stop_proc(p: subprocess.Popen) -> None:
    if p is None or p.poll() is not None:
        return
    p.terminate()
    try:
        p.wait(timeout=3.0)
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait(timeout=2.0)


def spawn_gbusd(gbusd_bin: str, gbus_sock: str, mock_sock: str, extra=()) -> subprocess.Popen:
    p = subprocess.Popen(
        [gbusd_bin, "--sock", gbus_sock, "--backend", "mock", "--mock-sock", mock_sock, *extra],
        stderr=subprocess.PIPE, text=True
    )
    wait_for_path(gbus_sock)
    return p


def spawn_vuartd(vuartd_bin: str, gbus_sock: str, extra=(), wait_paths=(), transport: str = "broker") -> subprocess.Popen:
    p = subprocess.Popen(
        [vuartd_bin, "--transport", transport, "--gbus-sock", gbus_sock, *extra],
        stderr=subprocess.PIPE, text=True
    )
    for wp in wait_paths:
        wait_for_path(wp)
    return p


@contextlib.contextmanager
def mock_broker_env(gbusd_bin: str, tmpdir: str, tag: str, gbusd_extra=(), start_broker: bool = True,
                    caps_val: int = IO_CAPS_VAL):
    mock_sock = os.path.join(tmpdir, f"{tag}_mock.sock")
    gbus_sock = os.path.join(tmpdir, f"{tag}_gbus.sock")
    mock = MockGbusServer(mock_sock, caps_val=caps_val)
    mock.start()
    procs = []
    try:
        gbusd = spawn_gbusd(gbusd_bin, gbus_sock, mock_sock, gbusd_extra) if start_broker else None
        if gbusd is not None:
            procs.append(gbusd)
        yield mock, mock_sock, gbus_sock, procs
    finally:
        for p in reversed(procs):
            stop_proc(p)
        mock.stop()


def open_pty_raw(path: str) -> int:
    fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    attrs = termios.tcgetattr(fd)
    attrs[0] &= ~(termios.IGNBRK | termios.BRKINT | termios.PARMRK | termios.ISTRIP |
                  termios.INLCR | termios.IGNCR | termios.ICRNL | termios.IXON)
    attrs[1] &= ~termios.OPOST
    attrs[2] &= ~(termios.CSIZE | termios.PARENB)
    attrs[2] |= termios.CS8
    attrs[3] &= ~(termios.ECHO | termios.ECHONL | termios.ICANON | termios.ISIG | termios.IEXTEN)
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    return fd


def read_exact_fd(fd: int, expected_len: int, timeout: float = 20.0) -> bytes:
    buf, deadline = bytearray(), time.monotonic() + timeout
    while len(buf) < expected_len:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise TimeoutError(f"read_exact_fd timed out at {len(buf)}/{expected_len} bytes")
        if not select.select([fd], [], [], min(0.1, rem))[0]:
            continue
        with contextlib.suppress(BlockingIOError):
            chunk = os.read(fd, min(65536, expected_len - len(buf)))
            if chunk:
                buf.extend(chunk)
    return bytes(buf)


def read_until_marker(fd: int, marker: bytes, timeout: float = 15.0) -> bytes:
    buf, deadline = bytearray(), time.monotonic() + timeout
    while marker not in buf:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise TimeoutError(f"marker {marker!r} not seen (got {len(buf)} bytes)")
        if not select.select([fd], [], [], min(0.1, rem))[0]:
            continue
        with contextlib.suppress(BlockingIOError):
            chunk = os.read(fd, 65536)
            if chunk:
                buf.extend(chunk)
    return bytes(buf)


def collect_guest_rx(ch: MockVuartChannel, expected_len: int, timeout: float = 5.0) -> bytes:
    got, deadline = bytearray(), time.monotonic() + timeout
    while len(got) < expected_len and time.monotonic() < deadline:
        chunk = ch.guest_read_rx(timeout=0.05)
        if chunk:
            got.extend(chunk)
    return bytes(got)


def raw_rpc(sock_or_path, op: int, offset: int, count_or_size: int,
            data: bytes = b"", fpga: int = 0, inst: int = 0) -> tuple:
    if isinstance(sock_or_path, str):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.connect(sock_or_path)
            s.settimeout(3.0)
            return raw_rpc(s, op, offset, count_or_size, data, fpga, inst)
    hdr = struct.pack(REQ_FMT, REQ_MAGIC, op, 0, 0, 0, fpga, inst, 0, 0, 0, offset, count_or_size, len(data))
    sock_or_path.sendall(hdr)
    if data:
        sock_or_path.sendall(data)
    magic, status, plen, _ = struct.unpack(RSP_FMT, recv_exact(sock_or_path, RSP_SIZE))
    assert magic == RSP_MAGIC, f"bad RPC response magic 0x{magic:x}"
    return status, (recv_exact(sock_or_path, plen) if plen > 0 else b"")


def parse_shell_exports(stdout: str) -> dict:
    exports = {}
    for line in stdout.splitlines():
        line = line.strip()
        if line.startswith("export "):
            k, v = line[len("export "):].split("=", 1)
            tokens = shlex.split(v)
            exports[k] = tokens[0] if len(tokens) == 1 else v
    return exports


def run_t1(gbusd_bin: str, vuartd_bin: str, tmpdir: str) -> None:
    print("[T1] Early-boot capture + dual concurrent PTY readers (10k lines + SIGKILL/reconnect + replay)...")
    pty0, pty1 = os.path.join(tmpdir, "t1_pty0"), os.path.join(tmpdir, "t1_pty1")
    hub_sock, log_path = os.path.join(tmpdir, "t1_vuart0.sock"), os.path.join(tmpdir, "t1_console.log")

    with mock_broker_env(gbusd_bin, tmpdir, "t1", start_broker=False) as (mock, mock_sock, gbus_sock, procs):
        early_boot = "".join(f"[EARLY {i:03d}] OpenSBI/BOOM boot banner line {i}\n" for i in range(64)).encode()
        mock.fpgas[0].guest_write_tx(early_boot)

        procs.append(spawn_gbusd(gbusd_bin, gbus_sock, mock_sock))
        procs.append(spawn_vuartd(
            vuartd_bin, gbus_sock,
            extra=["--burst-words", "16", "--pty-link", f"{pty0}:rw", "--pty-link", f"{pty1}:ro",
                   "--sock", f"{hub_sock}:ro", "--log", log_path, "--replay-bytes", "65536", "--replay-mode", "full"],
            wait_paths=(pty0, pty1, hub_sock)
        ))

        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline and mock.fpgas[0].tx_fifo:
            time.sleep(0.01)
        assert not mock.fpgas[0].tx_fifo, "HW TX FIFO not drained with 0 clients"

        lines_10k = "".join(f"LINE {i:05d} payload=0123456789abcdef\n" for i in range(10000)).encode()
        full_exp = early_boot + lines_10k
        exp_sha = hashlib.sha256(full_exp).hexdigest()

        fd0, fd1 = open_pty_raw(pty0), open_pty_raw(pty1)
        got0, got1 = bytearray(), bytearray()
        ts = [
            threading.Thread(target=lambda: got0.extend(read_exact_fd(fd0, len(full_exp), 30.0))),
            threading.Thread(target=lambda: got1.extend(read_exact_fd(fd1, len(full_exp), 30.0))),
        ]
        for t in ts:
            t.start()
        for off in range(0, len(lines_10k), 1024):
            mock.fpgas[0].guest_write_tx(lines_10k[off:off + 1024])
        for t in ts:
            t.join(timeout=30.0)
        os.close(fd0)
        os.close(fd1)
        assert hashlib.sha256(got0).hexdigest() == exp_sha == hashlib.sha256(got1).hexdigest()

        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s_cli:
            s_cli.connect(hub_sock)
            s_cli.settimeout(5.0)
            assert recv_exact(s_cli, 65536) == full_exp[-65536:]

        # Phase 2: SIGKILL reader 2 mid-stream and reconnect -> zero loss on reader 1
        p2_lines = "".join(f"P2LINE {i:05d} stress_kill_reconnect\n" for i in range(10000)).encode()
        tail_marker = b"P2_RECONNECT_LIVE_MARKER_OK\n"
        p2_total = p2_lines + tail_marker
        p2_sha = hashlib.sha256(p2_total).hexdigest()

        fd0, got0_p2 = open_pty_raw(pty0), bytearray()
        t_r0 = threading.Thread(target=lambda: got0_p2.extend(read_exact_fd(fd0, len(p2_total), 30.0)))
        t_r0.start()

        killer_code = (
            f"import os, sys, time\nfd = os.open({pty1!r}, os.O_RDWR | os.O_NOCTTY)\ntot = 0\n"
            "while True:\n    tot += len(os.read(fd, 4096))\n"
            "    if tot >= 4096: sys.stdout.write('GOT4K\\n'); sys.stdout.flush(); time.sleep(10)\n"
        )
        r2 = subprocess.Popen([sys.executable, "-c", killer_code], stdout=subprocess.PIPE, text=True)
        killed = False
        for idx in range(0, len(p2_lines), 1024):
            mock.fpgas[0].guest_write_tx(p2_lines[idx:idx + 1024])
            if not killed and idx >= 16384:
                assert "GOT4K" in r2.stdout.readline()
                r2.kill()
                r2.wait(timeout=3.0)
                killed = True
        assert killed

        fd1_rec = open_pty_raw(pty1)
        mock.fpgas[0].guest_write_tx(tail_marker)
        t_r0.join(timeout=30.0)
        os.close(fd0)
        assert hashlib.sha256(got0_p2).hexdigest() == p2_sha
        assert tail_marker in read_until_marker(fd1_rec, tail_marker, timeout=10.0)
        os.close(fd1_rec)

        with open(log_path, "rb") as f:
            assert hashlib.sha256(f.read()).hexdigest() == hashlib.sha256(full_exp + p2_total).hexdigest()
        print(f"  PASS (T1a SHA256={exp_sha[:12]}.., T1b SIGKILL zero-loss SHA256={p2_sha[:12]}..)")


def run_t2(gbusd_bin: str, vuartd_bin: str, tmpdir: str) -> None:
    print("[T2] Interactive RW client on pty0 + RO monitor on pty1 (200 roundtrips + RO rejection)...")
    pty0, pty1 = os.path.join(tmpdir, "t2_pty0"), os.path.join(tmpdir, "t2_pty1")
    guest_stop, guest_rx_lines = threading.Event(), []

    with mock_broker_env(gbusd_bin, tmpdir, "t2") as (mock, _ms, gbus_sock, procs):
        def guest_shell():
            buf = bytearray()
            while not guest_stop.is_set():
                buf.extend(mock.fpgas[0].guest_read_rx(timeout=0.02))
                while b"\n" in buf:
                    nl = buf.index(b"\n")
                    line = bytes(buf[:nl + 1])
                    del buf[:nl + 1]
                    guest_rx_lines.append(line)
                    mock.fpgas[0].guest_write_tx(b"ACK:" + line)

        t_guest = threading.Thread(target=guest_shell, daemon=True)
        t_guest.start()
        try:
            procs.append(spawn_vuartd(
                vuartd_bin, gbus_sock,
                extra=["--burst-words", "16", "--rx-mode", "exclusive",
                       "--pty-link", f"{pty0}:rw", "--pty-link", f"{pty1}:ro"],
                wait_paths=(pty0, pty1)
            ))
            fd_rw, fd_ro = open_pty_raw(pty0), open_pty_raw(pty1)
            mon_buf, mon_done = bytearray(), threading.Event()

            def mon_fn():
                while not mon_done.is_set():
                    if select.select([fd_ro], [], [], 0.05)[0]:
                        with contextlib.suppress(BlockingIOError):
                            mon_buf.extend(os.read(fd_ro, 4096))

            t_mon = threading.Thread(target=mon_fn, daemon=True)
            t_mon.start()

            exp_mon = bytearray()
            for i in range(200):
                if i % 5 == 0:
                    os.write(fd_ro, f"RO_BLOCKED_{i:03d}\n".encode())
                cmd = f"CMD_{i:03d}\n".encode()
                exp_rsp = b"ACK:" + cmd
                exp_mon.extend(exp_rsp)
                os.write(fd_rw, cmd)
                assert read_exact_fd(fd_rw, len(exp_rsp), timeout=10.0) == exp_rsp

            deadline = time.monotonic() + 5.0
            while len(mon_buf) < len(exp_mon) and time.monotonic() < deadline:
                time.sleep(0.02)
            mon_done.set()
            t_mon.join(timeout=2.0)
            os.close(fd_rw)
            os.close(fd_ro)
            assert bytes(mon_buf) == bytes(exp_mon)
            assert len(guest_rx_lines) == 200 and all(b"RO_BLOCKED" not in ln for ln in guest_rx_lines)
            print("  PASS (200/200 RW roundtrips + live RO monitor + 40 RO writes rejected)")
        finally:
            guest_stop.set()
            t_guest.join(timeout=2.0)


def run_t3(gbusd_bin: str, vuartd_bin: str, tmpdir: str) -> None:
    print("[T3] Dual FPGAs (fpga0 burst16 + fpga1 scalar1, 256 KiB binary each) + 64 KiB DMA...")
    pty_f0, pty_f1 = os.path.join(tmpdir, "t3_f0.pty"), os.path.join(tmpdir, "t3_f1.pty")

    with mock_broker_env(gbusd_bin, tmpdir, "t3", gbusd_extra=("--dma-chunk-bytes", "16384")) as (mock, _ms, gbus_sock, procs):
        procs.append(spawn_vuartd(vuartd_bin, gbus_sock, ["--fpga", "0", "--burst-words", "16", "--pty-link", f"{pty_f0}:rw"], (pty_f0,)))
        procs.append(spawn_vuartd(vuartd_bin, gbus_sock, ["--fpga", "1", "--burst-words", "1", "--pty-link", f"{pty_f1}:rw"], (pty_f1,)))

        nbytes = 256 * 1024
        p0 = bytes(((i * 37 + 13) ^ ((i >> 8) * 17)) & 0xFF for i in range(nbytes))
        p1 = bytes(((i * 53 + 91) ^ ((i >> 7) * 29)) & 0xFF for i in range(nbytes))
        fd0, fd1 = open_pty_raw(pty_f0), open_pty_raw(pty_f1)
        got0, got1, dma_errors = bytearray(), bytearray(), []

        def wr_fn(fidx: int, data: bytes):
            for off in range(0, len(data), 2048):
                mock.fpgas[fidx].guest_write_tx(data[off:off + 2048], timeout=60.0)

        def dma_fn():
            try:
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
                    s.connect(gbus_sock)
                    for rnd in range(16):
                        buf = bytes(((rnd * 7 + j) & 0xFF) for j in range(65536))
                        off = (rnd % 8) * 65536
                        st_w, _ = raw_rpc(s, OP_DMA_WRITE, off, len(buf), buf, inst=1)
                        st_r, rd = raw_rpc(s, OP_DMA_READ, off, len(buf), inst=1)
                        if st_w != 0 or st_r != 0 or rd != buf:
                            dma_errors.append(f"DMA round {rnd} mismatch")
            except Exception as exc:
                dma_errors.append(str(exc))

        threads = [
            threading.Thread(target=lambda: got0.extend(read_exact_fd(fd0, nbytes, 60.0))),
            threading.Thread(target=lambda: got1.extend(read_exact_fd(fd1, nbytes, 60.0))),
            threading.Thread(target=wr_fn, args=(0, p0)),
            threading.Thread(target=wr_fn, args=(1, p1)),
            threading.Thread(target=dma_fn),
        ]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=60.0)
        os.close(fd0)
        os.close(fd1)

        assert not dma_errors and mock.dma_ops >= 32 * 4 and mock.dma_max_slice == 16384
        sha0, sha1 = hashlib.sha256(got0).hexdigest(), hashlib.sha256(got1).hexdigest()
        assert sha0 == hashlib.sha256(p0).hexdigest() and sha1 == hashlib.sha256(p1).hexdigest()
        print(f"  PASS (fpga0={sha0[:12]}.., fpga1={sha1[:12]}.., DMA chunks={mock.dma_ops} max_slice={mock.dma_max_slice})")


def run_t4(gbusd_bin: str, vuartd_bin: str, tmpdir: str) -> None:
    print("[T4] Shared broker lifetime + flock exclusion + bind_uart.sh multi-FPGA refcount...")
    script = os.path.join(RUNTIME_DIR, "bind_uart.sh")
    assert os.access(script, os.X_OK), f"bind_uart.sh not executable: {script}"
    pty_f0 = os.path.join(tmpdir, "t4_f0.pty")

    cleanup0 = cleanup1 = None
    with mock_broker_env(gbusd_bin, tmpdir, "t4", start_broker=False) as (mock, mock_sock, gbus_sock, _procs):
        try:
            env = {k: v for k, v in os.environ.items() if k not in ("FPGA_RUNTIME", "REMOTE_ENV")}
            base_cmd = [script, "--mode", "vuart", "--gbus-backend", "mock", "--mock-sock", mock_sock,
                        "--gbus-sock", gbus_sock, "--gbusd", gbusd_bin, "--vuartd", vuartd_bin]

            exp0 = parse_shell_exports(subprocess.run(
                base_cmd + ["--fpga", "0", "--pty-link", pty_f0], env=env, capture_output=True, text=True, check=True, timeout=15.0
            ).stdout)
            assert exp0.get("FPGA_UART_PORT") == pty_f0
            cleanup0 = exp0["FPGA_HOST_CLEANUP_CMD"]

            managed_pid_file = gbus_sock + ".managed_pid"
            with open(managed_pid_file) as f:
                broker_pid = int(f.read().strip())
            os.kill(broker_pid, 0)
            vuartd0_pid = int(os.listdir(gbus_sock + ".clients")[0])

            # Duplicate broker launch fails via flock without clobbering live socket
            dup = subprocess.run([gbusd_bin, "--sock", gbus_sock, "--backend", "mock", "--mock-sock", mock_sock],
                                 capture_output=True, text=True, timeout=5.0)
            assert dup.returncode != 0 and "lock" in dup.stderr.lower() and os.path.exists(gbus_sock)

            # Second FPGA reuses same broker and gets default ep_tag PTY path
            exp1 = parse_shell_exports(subprocess.run(
                base_cmd + ["--fpga", "1"], env=env, capture_output=True, text=True, check=True, timeout=15.0
            ).stdout)
            pty_f1, cleanup1 = exp1["FPGA_UART_PORT"], exp1["FPGA_HOST_CLEANUP_CMD"]
            assert "b0-f1-i0-" in os.path.basename(pty_f1)
            with open(managed_pid_file) as f:
                assert int(f.read().strip()) == broker_pid

            fd0, fd1 = open_pty_raw(pty_f0), open_pty_raw(pty_f1)
            mock.fpgas[0].guest_write_tx(b"F0_BEFORE_STOP\n")
            mock.fpgas[1].guest_write_tx(b"F1_BEFORE_STOP\n")
            assert read_exact_fd(fd0, 15, 5.0) == b"F0_BEFORE_STOP\n"
            assert read_exact_fd(fd1, 15, 5.0) == b"F1_BEFORE_STOP\n"
            os.close(fd0)

            # Run exported cleanup under POSIX /bin/sh (dash) to verify zero bashisms
            subprocess.run(["/bin/sh", "-c", cleanup0], check=True, timeout=10.0)
            cleanup0 = None
            assert not os.path.lexists(pty_f0)
            try:
                os.kill(vuartd0_pid, 0)
                raise AssertionError(f"vuartd0 pid={vuartd0_pid} still alive after cleanup returned")
            except ProcessLookupError:
                pass
            os.kill(broker_pid, 0)

            after_msg = b"".join(f"F1_ALIVE_AFTER_F0_STOP_{i:04d}\n".encode() for i in range(200))
            mock.fpgas[1].guest_write_tx(after_msg)
            assert read_exact_fd(fd1, len(after_msg), 10.0) == after_msg
            os.close(fd1)

            subprocess.run(["/bin/sh", "-c", cleanup1], check=True, timeout=10.0)
            cleanup1 = None
            assert not os.path.lexists(pty_f1)
            broker_dead = False
            for _ in range(40):
                try:
                    os.kill(broker_pid, 0)
                    time.sleep(0.05)
                except ProcessLookupError:
                    broker_dead = True
                    break
            assert broker_dead, f"Managed broker pid={broker_pid} lingered"
            print(f"  PASS (flock exclusion + /bin/sh cleanup + fpga0/fpga1 shared broker pid={broker_pid})")
        finally:
            for c in (cleanup0, cleanup1):
                if c:
                    subprocess.run(["/bin/sh", "-c", c], timeout=10.0)


def run_t5(gbusd_bin: str, vuartd_bin: str, tmpdir: str) -> None:
    print("[T5] Shared RX line atomicity (short, >4KiB, 16KiB waiting) + immediate Ctrl-C...")
    pty_a, pty_b = os.path.join(tmpdir, "t5_ptyA"), os.path.join(tmpdir, "t5_ptyB")

    with mock_broker_env(gbusd_bin, tmpdir, "t5") as (mock, _ms, gbus_sock, procs):
        procs.append(spawn_vuartd(
            vuartd_bin, gbus_sock,
            ["--burst-words", "16", "--rx-mode", "shared", "--shared-lease-ms", "2000",
             "--pty-link", f"{pty_a}:rw", "--pty-link", f"{pty_b}:rw"],
            (pty_a, pty_b)
        ))
        fd_a, fd_b = open_pty_raw(pty_a), open_pty_raw(pty_b)

        # Short pause atomicity
        os.write(fd_a, b"abc")
        time.sleep(0.06)
        os.write(fd_b, b"xyz\n")
        time.sleep(0.06)
        assert mock.fpgas[0].guest_read_rx(timeout=0.05) == b""
        os.write(fd_a, b"def\n")
        assert collect_guest_rx(mock.fpgas[0], 11) == b"abcdef\nxyz\n"

        # Immediate Ctrl-C discards partial line
        os.write(fd_a, b"partial_before_ctrlc")
        time.sleep(0.05)
        os.write(fd_a, b"\x03")
        assert collect_guest_rx(mock.fpgas[0], 1, 3.0) == b"\x03"
        time.sleep(0.08)
        assert mock.fpgas[0].guest_read_rx(timeout=0.05) == b""
        os.write(fd_b, b"after_ctrlc\n")
        assert collect_guest_rx(mock.fpgas[0], 12, 3.0) == b"after_ctrlc\n"

        # >4 KiB line retains ownership; Ctrl-C on B's partial keeps B's completed line
        long_a = (b"A" * 5000) + b"\n"
        os.write(fd_a, long_a[:4200])
        time.sleep(0.05)
        os.write(fd_b, b"KEEP_ME\npartial_discard")
        time.sleep(0.05)
        os.write(fd_b, b"\x03")
        time.sleep(0.05)
        os.write(fd_a, long_a[4200:])
        got_long = collect_guest_rx(mock.fpgas[0], len(long_a) + len(b"KEEP_ME\n") + 1)
        assert b"partial_discard" not in got_long and got_long.replace(b"\x03", b"") == long_a + b"KEEP_ME\n"

        # 16 KiB waiting line preserves trailing '\n' before NEXT\n
        def write_all_nb(fd: int, data: bytes) -> None:
            view, sent = memoryview(data), 0
            while sent < len(data):
                assert select.select([], [fd], [], 2.0)[1], "PTY write timed out"
                sent += os.write(fd, view[sent:])

        os.write(fd_a, b"hold")
        time.sleep(0.04)
        write_all_nb(fd_b, (b"B" * 16384) + b"\nNEXT\n")
        time.sleep(0.08)
        os.write(fd_a, b"!\n")
        assert collect_guest_rx(mock.fpgas[0], len(b"hold!\n") + 16384 + len(b"NEXT\n"), 8.0) == (
            b"hold!\n" + (b"B" * 16383) + b"\nNEXT\n"
        )
        os.close(fd_a)
        os.close(fd_b)
        print("  PASS (atomic short+5KB lines + immediate Ctrl-C + 16KB waiting delimiter)")


def run_t6(gbusd_bin: str, vuartd_bin: str, tmpdir: str) -> None:
    print("[T6] Oversized RPC rejection + broker-restart reconnect + at-most-once ambiguous RX...")
    pty_rec = os.path.join(tmpdir, "t6_rec.pty")

    with mock_broker_env(gbusd_bin, tmpdir, "t6") as (mock, mock_sock, gbus_sock, procs):
        assert raw_rpc(gbus_sock, OP_DMA_READ, 0, 32 * 1024 * 1024, inst=1) == (-1, b"") and mock.dma_ops == 0
        assert raw_rpc(gbus_sock, OP_REG_READ, 0x4F00, 5 * 1024 * 1024) == (-1, b"")
        st, body = raw_rpc(gbus_sock, OP_REG_READ, 0x4F00, 1)
        assert st == 0 and struct.unpack("<I", body)[0] == IO_MAGIC_VAL

        procs.append(spawn_vuartd(vuartd_bin, gbus_sock, ["--pty-link", f"{pty_rec}:rw"], (pty_rec,)))
        fd_r = open_pty_raw(pty_rec)
        mock.fpgas[0].guest_write_tx(b"BEFORE_RESTART\n")
        assert read_exact_fd(fd_r, 15, 5.0) == b"BEFORE_RESTART\n"

        # Restart broker while client is live (tests clean ClientTracker shutdown + reconnect)
        stop_proc(procs[0])
        time.sleep(0.15)
        procs[0] = spawn_gbusd(gbusd_bin, gbus_sock, mock_sock)
        mock.fpgas[0].guest_write_tx(b"AFTER_RECONNECT\n")
        assert read_exact_fd(fd_r, 16, 8.0) == b"AFTER_RECONNECT\n"
        os.close(fd_r)

        # At-most-once RX across independent HW counter reset + dropped RPC reply
        vuartd_amb = spawn_vuartd(vuartd_bin, mock_sock, ["--pty-link", f"{pty_rec}.amb:rw"],
                                  (f"{pty_rec}.amb",), transport="mock")
        try:
            fd_amb = open_pty_raw(f"{pty_rec}.amb")
            os.write(fd_amb, b"PRE")
            assert collect_guest_rx(mock.fpgas[0], 3, 3.0) == b"PRE"
            mock.fpgas[0].rx_total = 0
            mock.drop_next_rx_write_rsp = True
            os.write(fd_amb, b"ONE")
            got = collect_guest_rx(mock.fpgas[0], 3, 3.0)
            time.sleep(0.3)
            got += mock.fpgas[0].guest_read_rx(timeout=0.05)
            os.close(fd_amb)
            assert got == b"ONE", f"Duplicate or lost RX after reset+drop: {got!r}"
        finally:
            stop_proc(vuartd_amb)
        print("  PASS (oversized RPCs rejected; clean restart reconnect + at-most-once RX)")


def run_t7_quad_fpga(gbusd_bin: str, vuartd_bin: str, workdir: str) -> None:
    print("[T7] 4-FPGA mux + IO_CAPS check + remote sock isolation + <=48w reg_read + runtime Tcl checks...")
    with mock_broker_env(gbusd_bin, workdir, "t7") as (mock, _ms, gbus_sock, procs):
        ptys = [os.path.join(workdir, f"t7_f{f}_rw.pty") for f in range(4)]
        logs = [os.path.join(workdir, f"t7_f{f}.log") for f in range(4)]
        daemons = [
            spawn_vuartd(vuartd_bin, gbus_sock,
                         ["--board", "0", "--fpga", str(f), "--instance", "0",
                          "--pty-link", f"{ptys[f]}:rw", "--log", logs[f]], (ptys[f],))
            for f in range(4)
        ]
        procs.extend(daemons)

        fds = [open_pty_raw(pty) for pty in ptys]
        payloads = [
            "".join(f"[BOOM-F{f}] line={i:04d} tag={hashlib.md5(f'{f}:{i}'.encode()).hexdigest()[:12]}\n"
                    for i in range(400)).encode()
            for f in range(4)
        ]
        rx_results = [None] * 4
        threads = [threading.Thread(target=mock.fpgas[f].guest_write_tx, args=(payloads[f],)) for f in range(4)] + [
            threading.Thread(target=lambda idx=f: rx_results.__setitem__(idx, read_exact_fd(fds[idx], len(payloads[idx]), 15.0)))
            for f in range(4)
        ]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

        for f in range(4):
            assert rx_results[f] == payloads[f]
            cmd = f"cmd_for_f{f}\n".encode()
            os.write(fds[f], cmd)
            assert collect_guest_rx(mock.fpgas[f], len(cmd)) == cmd

        stop_proc(daemons[0])
        for f in range(1, 4):
            tail = f"[BOOM-F{f}] STILL_ALIVE_AFTER_F0_STOP\n".encode()
            mock.fpgas[f].guest_write_tx(tail)
            assert read_exact_fd(fds[f], len(tail), 5.0) == tail
        for fd in fds:
            os.close(fd)

        # IO_CAPS with zero advertised vUART channels must be rejected
        with mock_broker_env(gbusd_bin, workdir, "t7_0ch", start_broker=False, caps_val=0x00000100) as (_m0, m0_sock, _g0, _p0):
            res_bad = subprocess.run(
                [vuartd_bin, "--transport", "mock", "--gbus-sock", m0_sock,
                 "--pty-link", os.path.join(workdir, "t7_bad_caps.pty") + ":rw"],
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=5.0
            )
            assert res_bad.returncode != 0 and "not advertised by IO_CAPS" in res_bad.stdout

        # bind_uart.sh remote default socket isolates --fpga 0 vs --fpga 1
        script = os.path.join(RUNTIME_DIR, "bind_uart.sh")
        if os.access(script, os.X_OK):
            fake_bin = os.path.join(workdir, "t7_fakebin")
            os.makedirs(fake_bin, exist_ok=True)
            for name, body in (("ssh", '#!/usr/bin/env bash\necho "SSH_ARGS:$*" >&2\nexit 99\n'),
                               ("socat", '#!/usr/bin/env bash\nexit 0\n')):
                p = os.path.join(fake_bin, name)
                with open(p, "w") as sf:
                    sf.write(body)
                os.chmod(p, 0o755)
            env_r = {**os.environ, "PATH": fake_bin + ":" + os.environ.get("PATH", ""), "FPGA_RUNTIME": "dummy-host"}
            r0 = subprocess.run([script, "--mode", "vuart", "--fpga", "0"], env=env_r,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            r1 = subprocess.run([script, "--mode", "vuart", "--fpga", "1"], env=env_r,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            assert "/tmp/uvhs-vuart0.sock" in r0.stdout and "/tmp/uvhs-b0-f1-i0-vuart0.sock" in r1.stdout

        # Broker slices generic OP_REG_READ > 48 words into <=48-word backend bursts
        st, data_c = raw_rpc(gbus_sock, OP_REG_READ, 0x4F00, 100)
        assert st == 0 and len(data_c) == 400 and struct.unpack("<I", data_c[:4])[0] == IO_MAGIC_VAL
        assert mock.reg_read_max_words <= 48

        # runtime_server.tcl: unconditional DB no-Flash veto + startup-error deallocate
        rt_tcl = os.path.join(RUNTIME_DIR, "runtime_server.tcl")
        if shutil.which("tclsh") and os.path.isfile(rt_tcl):
            fake_db = os.path.join(workdir, "t7_fake_db")
            os.makedirs(fake_db, exist_ok=True)
            with open(os.path.join(fake_db, "fpga_diff_flash_fpga"), "w") as ff:
                ff.write("none\n")
            tcl_script = os.path.join(workdir, "t7_runtime_checks.tcl")
            with open(tcl_script, "w") as tf:
                tf.write(
                    'set ::reset_calls 0; set ::dma_calls 0; set ::release_calls 0; set ::dealloc_calls 0\n'
                    'proc reset {args} { incr ::reset_calls }\n'
                    'proc query {args} { return "" }\n'
                    'proc gbus_dma_write {args} { incr ::dma_calls }\n'
                    'proc gbus_dma_read {args} { incr ::dma_calls }\n'
                    'proc allocate {args} { return "" }\n'
                    'proc load_db {args} {\n'
                    '    if {[lindex $args 0] eq "-release"} { incr ::release_calls; return "" }\n'
                    '    error "simulated load_db failure"\n'
                    '}\n'
                    'proc deallocate {args} { incr ::dealloc_calls }\n'
                    'set ::env(UVHS_ALLOCATE_BOARD) b0.f1; set ::env(UVHS_DB_PATH) $::env(UVHS_TEST_FAKE_DB)\n'
                    'set rc2 [catch {source $::env(UVHS_TEST_RT_TCL)} msg2]\n'
                    'if {$rc2 == 0 || $msg2 ne "simulated load_db failure" || $::release_calls != 1 || $::dealloc_calls != 1} {\n'
                    '    puts stderr "DEALLOC_FAILED rc=$rc2 rel=$::release_calls dealloc=$::dealloc_calls msg=$msg2"; exit 1\n'
                    '}\n'
                    'set ::env(UVHS_FLASH_FPGA) f0\n'
                    'set rc [catch {uvhs_execute_command write_flash /dev/null 0 4096} msg]\n'
                    'if {$rc == 0 || $::reset_calls != 0 || $::dma_calls != 0 || [string first "write_flash is unavailable" $msg] < 0} {\n'
                    '    puts stderr "VETO_FAILED rc=$rc reset=$::reset_calls dma=$::dma_calls msg=$msg"; exit 1\n'
                    '}\n'
                    'puts "RUNTIME_TCL_CHECKS_OK"\n'
                )
            env_t = {**os.environ, "UVHS_TEST_RT_TCL": rt_tcl, "UVHS_TEST_FAKE_DB": fake_db}
            rt_res = subprocess.run(["tclsh", tcl_script], env=env_t,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=5.0)
            assert rt_res.returncode == 0 and "RUNTIME_TCL_CHECKS_OK" in rt_res.stdout, rt_res.stdout

        print("  PASS (4 FPGAs + IO_CAPS + remote sock + <=48w reg_read + no-flash veto + error deallocate)")


def main() -> int:
    parser = argparse.ArgumentParser(description="UVHS vUART multi-FPGA multiplexing stress suite")
    parser.add_argument("--bin-dir", default=os.path.join(os.path.dirname(__file__), "..", "build"))
    parser.add_argument("--bin-suffix", default="")
    args = parser.parse_args()
    bin_dir = os.path.abspath(args.bin_dir)
    gbusd_bin = os.path.join(bin_dir, f"uvhs_gbusd{args.bin_suffix}")
    vuartd_bin = os.path.join(bin_dir, f"uvhs_vuartd{args.bin_suffix}")
    for p in (gbusd_bin, vuartd_bin):
        if not os.access(p, os.X_OK):
            print(f"ERROR: required binary not executable: {p}", file=sys.stderr)
            return 2

    tmpdir = tempfile.mkdtemp(prefix="uvhs_vuart_mux_")
    try:
        for fn in (run_t1, run_t2, run_t3, run_t4, run_t5, run_t6, run_t7_quad_fpga):
            fn(gbusd_bin, vuartd_bin, tmpdir)
        print("\nALL 7 HOST VUART MULTIPLEXING & MULTI-FPGA TESTS (T1..T7) PASSED!")
        return 0
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
