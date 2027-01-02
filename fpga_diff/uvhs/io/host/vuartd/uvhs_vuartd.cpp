// Single-owner UVHS Virtual UART daemon + 1-to-N PTY & Unix Socket Hub (uvhs_vuartd).
//
// Features:
// - Speaks the UVHS vUART GBus CSR map (0x4F00 discovery, 0x4000 vUART0) over
//   GbusClient (direct / broker / mock).
// - Continuously drains hardware TX FIFO even with 0 clients attached into a
//   >=256 KiB host replay ring + optional capture log file.
// - Supports --burst-words N (1..48; N=1 uses scalar TX_POP_PACKED at +0x08
//   for silicon fallback, N>1 uses burst window +0x40..+0xFC).
// - Exposes 1-to-N PTY symlinks (--pty-link PATH[:rw|:ro]) and optional Unix
//   Domain Socket hub (--sock PATH[:rw|:ro]).
// - Opens an internal dummy slave fd per PTY master (preventing POLLHUP/EIO
//   100% CPU spin on reader detach), configures cfmakeraw() + O_NONBLOCK, and
//   ignores SIGPIPE.
// - Per-client bounded non-blocking outbound ring (drops oldest for a stalled
//   client only, never stalling GBus drain or healthy clients).
// - Default single-writer exclusive RX lease (--rx-mode exclusive) plus
//   optional --rx-mode shared (line-atomic arbitration with immediate Ctrl-C).

#include "../common/gbus_client.h"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fcntl.h>
#include <mutex>
#include <poll.h>
#include <pty.h>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <termios.h>
#include <thread>
#include <unistd.h>
#include <vector>

using namespace uvhs;

namespace {

constexpr uint32_t IO_MAGIC_EXPECTED   = 0x5556494FU; // "UVIO"
constexpr uint64_t CSR_IO_MAGIC        = 0x4F00ULL;
constexpr uint64_t CSR_IO_CAPS         = 0x4F04ULL;
constexpr uint64_t VUART0_BASE         = 0x4000ULL;

constexpr uint64_t REG_CTRL            = 0x00ULL;
constexpr uint64_t REG_STATUS          = 0x04ULL;
constexpr uint64_t REG_TX_POP_PACKED   = 0x08ULL;
constexpr uint64_t REG_RX_PUSH_PACKED  = 0x0CULL;
constexpr uint64_t REG_UART_DIAG       = 0x20ULL;
constexpr uint64_t REG_BURST_BASE      = 0x40ULL;

std::atomic<bool> g_stop{false};

void handle_signal(int) {
  g_stop.store(true, std::memory_order_release);
}

uint64_t monotonic_ms() {
  using Clock = std::chrono::steady_clock;
  return static_cast<uint64_t>(
      std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now().time_since_epoch()).count());
}

// Bounded byte ring buffer; drops oldest bytes on overflow without blocking.
class ByteRing {
public:
  explicit ByteRing(size_t cap) : buf_(std::max<size_t>(cap, 1)), cap_(std::max<size_t>(cap, 1)) {}

  size_t size() const { return len_; }
  size_t capacity() const { return cap_; }
  bool empty() const { return len_ == 0; }
  uint64_t dropped() const { return dropped_; }

  void push(const uint8_t *data, size_t n) {
    if (n == 0) return;
    if (n >= cap_) {
      // Keep only the newest cap_ bytes
      dropped_ += len_ + (n - cap_);
      std::memcpy(buf_.data(), data + (n - cap_), cap_);
      head_ = 0;
      len_  = cap_;
      return;
    }
    if (len_ + n > cap_) {
      const size_t drop = (len_ + n) - cap_;
      head_ = (head_ + drop) % cap_;
      len_ -= drop;
      dropped_ += drop;
    }
    size_t tail = (head_ + len_) % cap_;
    size_t first = std::min(n, cap_ - tail);
    std::memcpy(buf_.data() + tail, data, first);
    if (n > first) {
      std::memcpy(buf_.data(), data + first, n - first);
    }
    len_ += n;
  }

  std::pair<const uint8_t *, size_t> peek_contiguous() const {
    if (len_ == 0) return {nullptr, 0};
    size_t contig = std::min(len_, cap_ - head_);
    return {buf_.data() + head_, contig};
  }

  void consume(size_t n) {
    n = std::min(n, len_);
    head_ = (head_ + n) % cap_;
    len_ -= n;
  }

  std::vector<uint8_t> tail_snapshot(size_t max_bytes) const {
    const size_t want = std::min(len_, max_bytes);
    std::vector<uint8_t> out(want);
    if (want == 0) return out;
    size_t start = (head_ + (len_ - want)) % cap_;
    size_t first = std::min(want, cap_ - start);
    std::memcpy(out.data(), buf_.data() + start, first);
    if (want > first) {
      std::memcpy(out.data() + first, buf_.data(), want - first);
    }
    return out;
  }

private:
  std::vector<uint8_t> buf_;
  size_t   cap_     = 0;
  size_t   head_    = 0;
  size_t   len_     = 0;
  uint64_t dropped_ = 0;
};

enum class ReplayMode { Full, Tail, None };
enum class RxMode { Exclusive, Shared };

struct PtySpec {
  std::string link_path;
  bool        writable = false;
  bool        mode_explicit = false;
};

struct ClientEndpoint {
  int         fd            = -1; // PTY master_fd or accepted socket fd
  int         dummy_slave   = -1; // Kept open for PTYs to prevent POLLHUP/EIO spin
  bool        is_pty        = false;
  bool        writable      = false;
  bool        dead          = false;
  uint64_t    id            = 0;
  std::string name;
  ByteRing    out_ring;
  std::deque<std::vector<uint8_t>> shared_ready_lines;
  std::vector<uint8_t> shared_partial;
  uint64_t    last_rx_ms    = 0;

  explicit ClientEndpoint(size_t out_cap) : out_ring(out_cap) {}
};

bool parse_path_and_mode(const std::string &spec, std::string &path, bool &writable, bool &explicit_mode) {
  explicit_mode = false;
  writable = false;
  if (spec.size() > 3 && spec.compare(spec.size() - 3, 3, ":rw") == 0) {
    path = spec.substr(0, spec.size() - 3);
    writable = true;
    explicit_mode = true;
  } else if (spec.size() > 3 && spec.compare(spec.size() - 3, 3, ":ro") == 0) {
    path = spec.substr(0, spec.size() - 3);
    writable = false;
    explicit_mode = true;
  } else {
    path = spec;
  }
  return !path.empty();
}

bool set_nonblock_cloexec(int fd) {
  int flags = ::fcntl(fd, F_GETFL, 0);
  if (flags < 0 || ::fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) return false;
  int fdflags = ::fcntl(fd, F_GETFD, 0);
  if (fdflags >= 0) ::fcntl(fd, F_SETFD, fdflags | FD_CLOEXEC);
  return true;
}

std::unique_ptr<ClientEndpoint> create_pty_endpoint(const PtySpec &spec, size_t out_cap,
                                                    uint64_t id, unsigned fpga) {
  int master_fd = -1, slave_fd = -1;
  char slave_name[256] = {};
  if (::openpty(&master_fd, &slave_fd, slave_name, nullptr, nullptr) != 0) {
    perror("openpty");
    return nullptr;
  }
  struct termios tio{};
  if (::tcgetattr(slave_fd, &tio) == 0) {
    ::cfmakeraw(&tio);
    ::tcsetattr(slave_fd, TCSANOW, &tio);
  }
  if (!set_nonblock_cloexec(master_fd)) {
    perror("fcntl pty master");
    ::close(master_fd);
    ::close(slave_fd);
    return nullptr;
  }
  int sflags = ::fcntl(slave_fd, F_GETFD, 0);
  if (sflags >= 0) ::fcntl(slave_fd, F_SETFD, sflags | FD_CLOEXEC);

  ::unlink(spec.link_path.c_str());
  if (::symlink(slave_name, spec.link_path.c_str()) != 0) {
    perror("symlink pty");
    ::close(master_fd);
    ::close(slave_fd);
    return nullptr;
  }

  auto ep = std::make_unique<ClientEndpoint>(out_cap);
  ep->fd          = master_fd;
  ep->dummy_slave = slave_fd; // kept open to prevent POLLHUP/EIO spin on detach
  ep->is_pty      = true;
  ep->writable    = spec.writable;
  ep->id          = id;
  ep->name        = spec.link_path;
  fprintf(stderr, "[uvhs_vuartd] fpga=%u PTY %s -> %s (%s)\n",
          fpga, spec.link_path.c_str(), slave_name, spec.writable ? "rw" : "ro");
  return ep;
}

int create_unix_listener(const std::string &sock_path, bool writable, unsigned fpga) {
  if (sock_path.size() >= sizeof(sockaddr_un::sun_path)) {
    fprintf(stderr, "ERROR: --sock path too long\n");
    return -1;
  }
  ::unlink(sock_path.c_str());
  int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
  if (fd < 0) {
    perror("socket");
    return -1;
  }
  struct sockaddr_un addr{};
  addr.sun_family = AF_UNIX;
  std::memcpy(addr.sun_path, sock_path.c_str(), sock_path.size() + 1);
  if (::bind(fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) != 0 ||
      ::chmod(sock_path.c_str(), 0600) != 0 ||
      ::listen(fd, 32) != 0) {
    perror("unix socket setup");
    ::close(fd);
    ::unlink(sock_path.c_str());
    return -1;
  }
  fprintf(stderr, "[uvhs_vuartd] fpga=%u Unix socket hub listening on %s (%s)\n",
          fpga, sock_path.c_str(), writable ? "rw" : "ro");
  return fd;
}

void print_usage(const char *prog) {
  fprintf(stderr,
          "Usage: %s [options]\n"
          "  --transport direct|broker|mock  GBus transport (default: broker)\n"
          "  --gbus-host HOST                Direct mode UVHS runtime host (default: 127.0.0.1)\n"
          "  --gbus-sock PATH                Broker/mock Unix socket (default: /tmp/uvhs-gbusd.sock)\n"
          "  --board N                       Board index (default: 0)\n"
          "  --fpga N                        FPGA index (default: 0)\n"
          "  --instance N                    GBus instance (default: 0)\n"
          "  --burst-words N                 TX/RX burst words 1..48; 1=scalar fallback (default: 16)\n"
          "  --pty-link PATH[:rw|:ro]        Expose PTY symlink (repeatable)\n"
          "  --sock PATH[:rw|:ro]            Expose Unix stream socket hub\n"
          "  --log PATH                      Continuous capture log file\n"
          "  --replay-bytes N                Replay history bytes for new clients (default: 65536)\n"
          "  --replay-mode full|tail|none    Replay policy (default: full)\n"
          "  --client-buf-bytes N            Per-client outbound ring size (default: 262144)\n"
          "  --rx-mode exclusive|shared      RX write arbitration (default: exclusive)\n"
          "  --shared-lease-ms N             Shared-mode line ownership lease timeout ms (default: 2000)\n"
          "  --poll-us N                     Active GBus poll interval in us (default: 200)\n"
          "  --force-tx-ready 0|1            Override HW CTRL.force_tx_ready on startup\n"
          "  --skip-probe                    Skip IO_MAGIC probe on startup\n",
          prog);
}

} // namespace

int main(int argc, char **argv) {
  std::signal(SIGPIPE, SIG_IGN);
  std::signal(SIGINT, handle_signal);
  std::signal(SIGTERM, handle_signal);

  GbusClientConfig gbus_cfg{};
  gbus_cfg.transport = GbusTransport::Broker;
  gbus_cfg.gbus_host = "127.0.0.1";
  gbus_cfg.sock_path = "/tmp/uvhs-gbusd.sock";

  size_t   burst_words      = 16;
  std::vector<PtySpec> pty_specs;
  std::string sock_path;
  bool     sock_writable    = true;
  bool     sock_mode_explicit = false;
  std::string log_path;
  size_t   replay_bytes     = 65536;
  ReplayMode replay_mode    = ReplayMode::Full;
  size_t   client_buf_bytes = 262144;
  RxMode   rx_mode          = RxMode::Exclusive;
  uint64_t shared_lease_ms  = 2000;
  uint32_t poll_us          = 200;
  int      force_tx_ready   = -1;
  bool     skip_probe       = false;

  for (int i = 1; i < argc; ++i) {
    std::string arg = argv[i];
    auto need_val = [&](const char *flag) -> std::string {
      if (i + 1 >= argc) {
        fprintf(stderr, "ERROR: missing value for %s\n", flag);
        std::exit(2);
      }
      return argv[++i];
    };

    if (arg == "--transport") {
      std::string v = need_val("--transport");
      if (!GbusClient::parse_transport(v, gbus_cfg.transport)) {
        fprintf(stderr, "ERROR: invalid transport: %s\n", v.c_str());
        return 2;
      }
    } else if (arg == "--gbus-host") {
      gbus_cfg.gbus_host = need_val("--gbus-host");
    } else if (arg == "--gbus-sock") {
      gbus_cfg.sock_path = need_val("--gbus-sock");
    } else if (arg == "--board") {
      gbus_cfg.endpoint.board = static_cast<uint8_t>(std::stoul(need_val("--board")));
    } else if (arg == "--fpga") {
      gbus_cfg.endpoint.fpga = static_cast<uint8_t>(std::stoul(need_val("--fpga")));
    } else if (arg == "--instance") {
      gbus_cfg.endpoint.instance = static_cast<uint8_t>(std::stoul(need_val("--instance")));
    } else if (arg == "--burst-words") {
      burst_words = std::stoull(need_val("--burst-words"));
      if (burst_words < 1 || burst_words > 48) {
        fprintf(stderr, "ERROR: --burst-words must be in 1..48\n");
        return 2;
      }
    } else if (arg == "--pty-link") {
      PtySpec spec{};
      if (!parse_path_and_mode(need_val("--pty-link"), spec.link_path, spec.writable, spec.mode_explicit)) {
        fprintf(stderr, "ERROR: invalid --pty-link\n");
        return 2;
      }
      pty_specs.push_back(std::move(spec));
    } else if (arg == "--sock") {
      if (!parse_path_and_mode(need_val("--sock"), sock_path, sock_writable, sock_mode_explicit)) {
        fprintf(stderr, "ERROR: invalid --sock\n");
        return 2;
      }
    } else if (arg == "--log") {
      log_path = need_val("--log");
    } else if (arg == "--replay-bytes") {
      replay_bytes = std::stoull(need_val("--replay-bytes"));
    } else if (arg == "--replay-mode") {
      std::string v = need_val("--replay-mode");
      if (v == "full") replay_mode = ReplayMode::Full;
      else if (v == "tail") replay_mode = ReplayMode::Tail;
      else if (v == "none") replay_mode = ReplayMode::None;
      else {
        fprintf(stderr, "ERROR: --replay-mode must be full|tail|none\n");
        return 2;
      }
    } else if (arg == "--client-buf-bytes") {
      client_buf_bytes = std::max<size_t>(4096, std::stoull(need_val("--client-buf-bytes")));
    } else if (arg == "--rx-mode") {
      std::string v = need_val("--rx-mode");
      if (v == "exclusive") rx_mode = RxMode::Exclusive;
      else if (v == "shared") rx_mode = RxMode::Shared;
      else {
        fprintf(stderr, "ERROR: --rx-mode must be exclusive|shared\n");
        return 2;
      }
    } else if (arg == "--shared-lease-ms") {
      shared_lease_ms = std::max<uint64_t>(100, std::stoull(need_val("--shared-lease-ms")));
    } else if (arg == "--poll-us") {
      poll_us = std::max<uint32_t>(50, static_cast<uint32_t>(std::stoul(need_val("--poll-us"))));
    } else if (arg == "--force-tx-ready") {
      force_tx_ready = std::stoi(need_val("--force-tx-ready")) ? 1 : 0;
    } else if (arg == "--skip-probe") {
      skip_probe = true;
    } else if (arg == "-h" || arg == "--help") {
      print_usage(argv[0]);
      return 0;
    } else {
      fprintf(stderr, "ERROR: unknown option: %s\n", arg.c_str());
      print_usage(argv[0]);
      return 2;
    }
  }

  // Assign default rw/ro policy when omitted: first PTY is rw, subsequent PTYs
  // are ro in exclusive mode or rw in shared mode.
  bool have_rw_pty = false;
  for (size_t i = 0; i < pty_specs.size(); ++i) {
    if (!pty_specs[i].mode_explicit) {
      if (rx_mode == RxMode::Shared) {
        pty_specs[i].writable = true;
      } else {
        pty_specs[i].writable = !have_rw_pty;
      }
    }
    if (pty_specs[i].writable) have_rw_pty = true;
  }
  if (!sock_path.empty() && !sock_mode_explicit) {
    sock_writable = (rx_mode == RxMode::Shared) || !have_rw_pty;
  }

  // Connect GBus client
  GbusClient gbus;
  std::string err;
  if (!gbus.open(gbus_cfg, &err)) {
    fprintf(stderr, "ERROR: failed to connect GBus client: %s\n", err.c_str());
    return 1;
  }

  const uint64_t ch_base = VUART0_BASE;

  if (!skip_probe) {
    uint32_t magic = 0, caps = 0, diag = 0;
    if (!gbus.reg_read32(CSR_IO_MAGIC, magic) || magic != IO_MAGIC_EXPECTED) {
      fprintf(stderr, "ERROR: IO_MAGIC probe failed at 0x%llx (got 0x%08x, expected 0x%08x)\n",
              static_cast<unsigned long long>(CSR_IO_MAGIC), magic, IO_MAGIC_EXPECTED);
      return 1;
    }
    if (!gbus.reg_read32(CSR_IO_CAPS, caps)) {
      fprintf(stderr, "ERROR: IO_CAPS probe read failed at 0x%llx\n",
              static_cast<unsigned long long>(CSR_IO_CAPS));
      return 1;
    }
    const uint32_t caps_ch_cnt = (caps >> 16) & 0xFFU;
    const uint32_t caps_feat   = caps & 0xFFU;
    if (caps_ch_cnt == 0U || (caps_feat & 0x1U) == 0U) {
      fprintf(stderr, "ERROR: vUART0 is not advertised by IO_CAPS=0x%08x (ch_cnt=%u feat=0x%02x)\n",
              caps, caps_ch_cnt, caps_feat);
      return 1;
    }
    gbus.reg_read32(ch_base + REG_UART_DIAG, diag);
    fprintf(stderr, "[uvhs_vuartd] fpga=%u probe OK: IO_MAGIC=0x%08x IO_CAPS=0x%08x UART_DIAG=0x%08x burst_words=%zu\n",
            static_cast<unsigned>(gbus_cfg.endpoint.fpga), magic, caps, diag, burst_words);
  }

  if (force_tx_ready >= 0) {
    uint32_t ctrl = 0;
    if (gbus.reg_read32(ch_base + REG_CTRL, ctrl)) {
      if (force_tx_ready) ctrl |= 0x2U;
      else ctrl &= ~0x2U;
      ctrl |= 0x1U; // keep enable=1
      gbus.reg_write32(ch_base + REG_CTRL, ctrl);
    }
  }

  // Open optional log file
  int log_fd = -1;
  if (!log_path.empty()) {
    log_fd = ::open(log_path.c_str(), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (log_fd < 0) {
      perror("open log");
      return 1;
    }
  }

  // Self-pipe to wake up IO poll loop when GBus thread pushes new TX bytes
  int wakeup_pipe[2] = {-1, -1};
  if (::pipe2(wakeup_pipe, O_NONBLOCK | O_CLOEXEC) != 0) {
    perror("pipe2");
    return 1;
  }

  // Shared state between IO Hub thread and GBus Worker thread
  std::mutex hub_mu;
  ByteRing host_ring(std::max<size_t>(262144, replay_bytes));
  std::vector<std::unique_ptr<ClientEndpoint>> clients;
  uint64_t next_client_id = 1;
  uint64_t rx_owner_id = 0;
  uint64_t shared_writer_id = 0;
  uint64_t shared_writer_last_ms = 0;
  uint64_t ro_dropped_rx_bytes = 0;
  std::atomic<uint64_t> rx_sw_dropped_bytes{0};
  uint64_t last_rx_drop_warn_ms = 0;

  std::mutex rx_mu;
  std::condition_variable rx_cv;
  std::deque<uint8_t> rx_to_hw;

  // Create configured PTYs (with internal dummy slave fd) and optional Unix socket hub.
  const unsigned fpga_id = static_cast<unsigned>(gbus_cfg.endpoint.fpga);
  std::vector<std::string> created_symlinks;
  for (const auto &spec : pty_specs) {
    auto ep = create_pty_endpoint(spec, client_buf_bytes, next_client_id++, fpga_id);
    if (!ep) return 1;
    created_symlinks.push_back(spec.link_path);
    if (ep->writable && rx_owner_id == 0) rx_owner_id = ep->id;
    clients.push_back(std::move(ep));
  }

  int listen_fd = -1;
  if (!sock_path.empty()) {
    listen_fd = create_unix_listener(sock_path, sock_writable, fpga_id);
    if (listen_fd < 0) return 1;
  }
  std::fflush(stderr);

  auto wake_io_loop = [&]() {
    uint8_t b = 1;
    ssize_t unused = ::write(wakeup_pipe[1], &b, 1);
    (void)unused;
  };

  auto publish_tx_bytes = [&](const uint8_t *data, size_t n) {
    if (n == 0) return;
    if (log_fd >= 0) {
      size_t off = 0;
      while (off < n) {
        ssize_t w = ::write(log_fd, data + off, n - off);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) break;
        off += static_cast<size_t>(w);
      }
    }
    {
      std::lock_guard<std::mutex> lk(hub_mu);
      host_ring.push(data, n);
      for (auto &c : clients) {
        if (!c->dead) {
          c->out_ring.push(data, n);
        }
      }
    }
    wake_io_loop();
  };

  // GBus Worker Thread: continuously drains HW TX FIFO (even with 0 clients)
  // and injects queued RX bytes when rx_free > 0. Auto-reconnects on broker
  // disconnect/desync. Never blindly replays already-transmitted non-idempotent
  // RX writes whose completion is ambiguous across disconnects or HW resets.
  std::atomic<uint64_t> rx_ambiguous_err_bytes{0};
  std::thread gbus_thread([&]() {
    uint32_t cur_backoff_us = poll_us;
    const uint32_t max_backoff_us = std::max<uint32_t>(poll_us, 2000U);
    uint32_t rx_stall_backoff_us = 1000U;
    const uint32_t max_rx_stall_backoff_us = 5000U;
    uint32_t reconn_backoff_ms = 50U;
    bool was_disconnected = false;
    std::vector<uint8_t> tx_batch;
    tx_batch.reserve(4096);

    while (!g_stop.load(std::memory_order_acquire)) {
      if (!gbus.is_open()) {
        if (!was_disconnected) {
          fprintf(stderr, "[uvhs_vuartd] WARNING: fpga=%u GBus transport closed; attempting reconnect...\n",
                  static_cast<unsigned>(gbus_cfg.endpoint.fpga));
          was_disconnected = true;
        }
        std::string rerr;
        if (gbus.open(gbus_cfg, &rerr)) {
          fprintf(stderr, "[uvhs_vuartd] fpga=%u GBus transport reconnected\n",
                  static_cast<unsigned>(gbus_cfg.endpoint.fpga));
          was_disconnected = false;
          reconn_backoff_ms = 50U;
        } else {
          std::unique_lock<std::mutex> lk(rx_mu);
          rx_cv.wait_for(lk, std::chrono::milliseconds(reconn_backoff_ms), [&]() {
            return g_stop.load(std::memory_order_acquire);
          });
          reconn_backoff_ms = std::min<uint32_t>(1000U, reconn_backoff_ms * 2U);
          continue;
        }
      }

      bool did_work = false;

      // 1. Read STATUS (tx_count + rx_free) in 1 word
      uint32_t status = 0;
      if (!gbus.reg_read32(ch_base + REG_STATUS, status)) {
        if (g_stop.load(std::memory_order_acquire)) break;
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
        continue;
      }

      uint32_t tx_count = status & 0xFFFFU;
      uint32_t rx_free  = (status >> 16) & 0xFFFFU;

      // 2. Drain HW TX FIFO (scalar if burst_words==1, burst window if burst_words>1)
      if (tx_count > 0) {
        tx_batch.clear();
        if (burst_words == 1) {
          for (int iter = 0; iter < 64; ++iter) {
            uint32_t w = 0;
            if (!gbus.reg_read32(ch_base + REG_TX_POP_PACKED, w)) break;
            uint32_t n = (w >> 24) & 3U;
            for (uint32_t k = 0; k < n; ++k) {
              tx_batch.push_back(static_cast<uint8_t>((w >> (8 * k)) & 0xFFU));
            }
            if (n == 0 || ((w >> 31) & 1U) == 0) break;
          }
        } else {
          // Loop up to 8 burst RPCs per pass so large TX bursts drain at top speed
          // without starving RX injection
          uint32_t est_rem = tx_count;
          for (int pass = 0; pass < 8 && est_rem > 0; ++pass) {
            size_t nwords = std::min<size_t>(burst_words, std::max<size_t>(1, (est_rem + 2) / 3));
            std::vector<uint32_t> words;
            if (!gbus.reg_read_words(ch_base + REG_BURST_BASE, nwords, words)) break;
            bool more = false;
            size_t got_this = 0;
            for (uint32_t w : words) {
              uint32_t n = (w >> 24) & 3U;
              for (uint32_t k = 0; k < n; ++k) {
                tx_batch.push_back(static_cast<uint8_t>((w >> (8 * k)) & 0xFFU));
                ++got_this;
              }
              more = ((w >> 31) & 1U) != 0;
            }
            if (got_this == 0 || !more) break;
            est_rem = (est_rem > got_this) ? (est_rem - static_cast<uint32_t>(got_this)) : 1U;
          }
        }
        if (!tx_batch.empty()) {
          publish_tx_bytes(tx_batch.data(), tx_batch.size());
          did_work = true;
        }
      }

      // 3. Push pending RX bytes into HW RX FIFO (only dequeue if transport is open!)
      if (rx_free > 0 && gbus.is_open()) {
        rx_stall_backoff_us = 1000U;
        std::vector<uint8_t> to_push;
        {
          std::lock_guard<std::mutex> lk(rx_mu);
          if (!rx_to_hw.empty()) {
            size_t max_bytes = std::min<size_t>(rx_free, burst_words * 3);
            size_t take = std::min<size_t>(max_bytes, rx_to_hw.size());
            to_push.reserve(take);
            for (size_t i = 0; i < take; ++i) {
              to_push.push_back(rx_to_hw.front());
              rx_to_hw.pop_front();
            }
          }
        }
        if (!to_push.empty()) {
          std::vector<uint32_t> words;
          words.reserve((to_push.size() + 2) / 3);
          for (size_t off = 0; off < to_push.size(); off += 3) {
            size_t n = std::min<size_t>(3, to_push.size() - off);
            uint32_t w = static_cast<uint32_t>(n) << 24;
            for (size_t k = 0; k < n; ++k) {
              w |= static_cast<uint32_t>(to_push[off + k]) << (8 * k);
            }
            words.push_back(w);
          }
          bool ok = false;
          if (burst_words == 1 || words.size() == 1) {
            ok = true;
            for (uint32_t w : words) {
              if (!gbus.reg_write32(ch_base + REG_RX_PUSH_PACKED, w)) {
                ok = false;
                break;
              }
            }
          } else {
            ok = gbus.reg_write_words(ch_base + REG_BURST_BASE, words);
          }
          if (!ok) {
            // An already-submitted RX_PUSH_PACKED write whose RPC reply failed has
            // unprovable completion (hardware may have committed it or undergone an
            // independent gbus_rstn reset). Never replay non-idempotent console
            // input blindly; count & log so at-most-once semantics hold.
            uint64_t tot_amb = rx_ambiguous_err_bytes.fetch_add(to_push.size(), std::memory_order_relaxed) +
                               to_push.size();
            fprintf(stderr,
                    "[uvhs_vuartd] WARNING: fpga=%u ambiguous RX write (%zu bytes, total=%llu) on transport failure; not replaying\n",
                    static_cast<unsigned>(gbus_cfg.endpoint.fpga), to_push.size(),
                    static_cast<unsigned long long>(tot_amb));
          } else {
            did_work = true;
          }
        }
      }

      if (did_work) {
        cur_backoff_us = poll_us;
      } else {
        std::unique_lock<std::mutex> lk(rx_mu);
        const bool rx_stalled = (rx_free == 0) && !rx_to_hw.empty();
        if (rx_stalled) {
          // Back off (1..5 ms) when HW RX FIFO is full or CPU is in reset
          // instead of spinning high-priority CSR polls.
          rx_cv.wait_for(lk, std::chrono::microseconds(rx_stall_backoff_us), [&]() {
            return g_stop.load(std::memory_order_acquire);
          });
          rx_stall_backoff_us = std::min(max_rx_stall_backoff_us, rx_stall_backoff_us * 2);
        } else {
          rx_stall_backoff_us = 1000U;
          rx_cv.wait_for(lk, std::chrono::microseconds(cur_backoff_us), [&]() {
            return g_stop.load(std::memory_order_acquire) || !rx_to_hw.empty();
          });
          if (rx_to_hw.empty()) {
            cur_backoff_us = std::min(max_backoff_us, cur_backoff_us * 2);
          } else {
            cur_backoff_us = poll_us;
          }
        }
      }
    }
  });

  auto record_sw_rx_drop = [&](uint64_t n, const char *reason, uint64_t now_ms) {
    if (n == 0) return;
    uint64_t tot = rx_sw_dropped_bytes.fetch_add(n, std::memory_order_relaxed) + n;
    if (now_ms - last_rx_drop_warn_ms >= 1000) {
      last_rx_drop_warn_ms = now_ms;
      fprintf(stderr, "[uvhs_vuartd] WARNING: fpga=%u %s (sw_dropped=%llu total)\n",
              fpga_id, reason, static_cast<unsigned long long>(tot));
    }
  };

  // Helper to push bytes into shared RX queue and wake GBus thread.
  // When atomic_all==true (shared completed lines / Ctrl-C), admit either the
  // entire unit or drop it atomically so a delimiter is never stripped mid-line
  // under 64 KiB software queue backpressure.
  auto enqueue_rx_to_hw = [&](const uint8_t *data, size_t n, bool atomic_all = false) {
    if (n == 0) return;
    uint64_t dropped_now = 0;
    {
      std::lock_guard<std::mutex> lk(rx_mu);
      if (atomic_all) {
        if (rx_to_hw.size() + n <= 65536) {
          rx_to_hw.insert(rx_to_hw.end(), data, data + n);
        } else {
          dropped_now = n;
        }
      } else {
        for (size_t i = 0; i < n; ++i) {
          if (rx_to_hw.size() < 65536) rx_to_hw.push_back(data[i]);
          else ++dropped_now;
        }
      }
    }
    if (dropped_now > 0) record_sw_rx_drop(dropped_now, "software RX queue overflow", monotonic_ms());
    rx_cv.notify_one();
  };

  std::deque<std::vector<uint8_t>> orphaned_ready_queue;

  // Shared-mode helper (called under hub_mu): flush all completed waiting lines
  // from c.shared_ready_lines atomically (preserving delimiters under backpressure).
  auto flush_ready_lines = [&](ClientEndpoint &c) {
    while (!c.shared_ready_lines.empty()) {
      const auto &ln = c.shared_ready_lines.front();
      enqueue_rx_to_hw(ln.data(), ln.size(), true);
      c.shared_ready_lines.pop_front();
    }
  };

  // Shared-mode helper (called under hub_mu): when no active writer holds the
  // line lease, drain orphaned and waiting clients' completed lines atomically
  // and hand the lease to the first waiting client that still has an incomplete line.
  auto advance_shared_writer = [&](uint64_t now_ms) {
    if (shared_writer_id != 0) return;
    while (!orphaned_ready_queue.empty()) {
      const auto &ln = orphaned_ready_queue.front();
      enqueue_rx_to_hw(ln.data(), ln.size(), true);
      orphaned_ready_queue.pop_front();
    }
    for (auto &c : clients) {
      if (!c->writable) continue;
      if (!c->shared_ready_lines.empty()) {
        flush_ready_lines(*c);
      }
      if (!c->dead && !c->shared_partial.empty()) {
        shared_writer_id = c->id;
        shared_writer_last_ms = now_ms;
        return;
      }
    }
  };

  // Main IO Hub Loop (non-blocking poll over PTYs, Unix socket clients, wakeup_pipe)
  std::vector<struct pollfd> pfds;
  std::vector<size_t> pfd_client_idx;
  uint8_t rx_tmp[4096];

  while (!g_stop.load(std::memory_order_acquire)) {
    pfds.clear();
    pfd_client_idx.clear();

    pfds.push_back({wakeup_pipe[0], POLLIN, 0});
    pfd_client_idx.push_back(SIZE_MAX);

    if (listen_fd >= 0) {
      pfds.push_back({listen_fd, POLLIN, 0});
      pfd_client_idx.push_back(SIZE_MAX - 1);
    }

    {
      std::lock_guard<std::mutex> lk(hub_mu);
      for (size_t i = 0; i < clients.size(); ++i) {
        if (clients[i]->dead || clients[i]->fd < 0) continue;
        short ev = POLLIN;
        if (!clients[i]->out_ring.empty()) ev |= POLLOUT;
        pfds.push_back({clients[i]->fd, ev, 0});
        pfd_client_idx.push_back(i);
      }
    }

    int timeout_ms = 50;
    int rc = ::poll(pfds.data(), pfds.size(), timeout_ms);
    if (rc < 0) {
      if (errno == EINTR) continue;
      break;
    }

    // Drain wakeup pipe
    if (pfds[0].revents & POLLIN) {
      while (::read(wakeup_pipe[0], rx_tmp, sizeof(rx_tmp)) > 0) {}
    }

    // Accept new Unix socket clients & enqueue replay history
    if (listen_fd >= 0 && pfds[1].revents & POLLIN) {
      while (true) {
        int cfd = ::accept4(listen_fd, nullptr, nullptr, SOCK_NONBLOCK | SOCK_CLOEXEC);
        if (cfd < 0) break;
        auto ep = std::make_unique<ClientEndpoint>(client_buf_bytes);
        ep->fd       = cfd;
        ep->is_pty   = false;
        ep->writable = sock_writable;
        ep->id       = next_client_id++;
        ep->name     = "sock#" + std::to_string(ep->id);

        std::lock_guard<std::mutex> lk(hub_mu);
        if (ep->writable && rx_owner_id == 0) {
          rx_owner_id = ep->id;
        }
        size_t want_replay = 0;
        if (replay_mode == ReplayMode::Full) {
          want_replay = replay_bytes;
        } else if (replay_mode == ReplayMode::Tail) {
          want_replay = std::min<size_t>(4096, replay_bytes);
        }
        if (want_replay > 0) {
          auto snap = host_ring.tail_snapshot(want_replay);
          if (!snap.empty()) {
            ep->out_ring.push(snap.data(), snap.size());
          }
        }
        clients.push_back(std::move(ep));
      }
    }

    const uint64_t now_ms = monotonic_ms();
    std::lock_guard<std::mutex> lk(hub_mu);

    // Process active client events
    const size_t start_idx = (listen_fd >= 0) ? 2 : 1;
    for (size_t pi = start_idx; pi < pfds.size(); ++pi) {
      const size_t ci = pfd_client_idx[pi];
      if (ci >= clients.size()) continue;
      auto &c = clients[ci];
      if (c->dead) continue;
      const short rev = pfds[pi].revents;

      // Flush outbound ring non-blockingly
      if ((rev & POLLOUT) && !c->out_ring.empty()) {
        for (int tries = 0; tries < 4 && !c->out_ring.empty(); ++tries) {
          auto seg = c->out_ring.peek_contiguous();
          ssize_t w = c->is_pty
                          ? ::write(c->fd, seg.first, seg.second)
                          : ::send(c->fd, seg.first, seg.second, MSG_NOSIGNAL);
          if (w > 0) {
            c->out_ring.consume(static_cast<size_t>(w));
          } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            break;
          } else {
            if (!c->is_pty) c->dead = true;
            break;
          }
        }
      }

      // Read inbound RX bytes (ALWAYS drain even for :ro to clear POLLIN!)
      if (!c->dead && (rev & POLLIN)) {
        while (true) {
          ssize_t r = ::read(c->fd, rx_tmp, sizeof(rx_tmp));
          if (r > 0) {
            const size_t rn = static_cast<size_t>(r);
            bool allowed = false;
            if (c->writable) {
              if (rx_mode == RxMode::Shared) {
                allowed = true;
              } else {
                allowed = (c->id == rx_owner_id);
              }
            }
            if (!allowed) {
              ro_dropped_rx_bytes += rn;
            } else if (rx_mode == RxMode::Exclusive) {
              enqueue_rx_to_hw(rx_tmp, rn);
            } else {
              // Shared mode: retain line ownership lease until \n/\r, Ctrl-C,
              // disconnect, or shared_lease_ms timeout so concurrent writers
              // never splice mid-line (even across >4 KiB lines). Completed
              // waiting lines stay separated from partial input so Ctrl-C
              // discards only the incomplete partial line.
              c->last_rx_ms = now_ms;
              for (size_t k = 0; k < rn; ++k) {
                uint8_t ch = rx_tmp[k];
                if (ch == 0x03) {
                  c->shared_partial.clear();
                  enqueue_rx_to_hw(&ch, 1);
                  if (c->id == shared_writer_id) {
                    shared_writer_id = 0;
                    advance_shared_writer(now_ms);
                  }
                } else {
                  if (shared_writer_id == 0) {
                    shared_writer_id = c->id;
                    shared_writer_last_ms = now_ms;
                  }
                  const bool is_eol = (ch == '\n' || ch == '\r');
                  if (c->shared_partial.size() < 16383 || (is_eol && c->shared_partial.size() < 16384)) {
                    c->shared_partial.push_back(ch);
                  } else if (!is_eol) {
                    rx_sw_dropped_bytes.fetch_add(1, std::memory_order_relaxed);
                  }
                  if (c->id == shared_writer_id) {
                    shared_writer_last_ms = now_ms;
                    if (is_eol) {
                      flush_ready_lines(*c);
                      enqueue_rx_to_hw(c->shared_partial.data(), c->shared_partial.size(), true);
                      c->shared_partial.clear();
                      shared_writer_id = 0;
                      advance_shared_writer(now_ms);
                    }
                  } else if (is_eol) {
                    // Waiting writer completed a line: queue atomically in shared_ready_lines
                    if (c->shared_ready_lines.size() < 256) {
                      c->shared_ready_lines.push_back(std::move(c->shared_partial));
                    } else {
                      record_sw_rx_drop(c->shared_partial.size(), "waiting line queue full", now_ms);
                    }
                    c->shared_partial.clear();
                  }
                }
              }
            }
          } else if (r == 0) {
            if (!c->is_pty) c->dead = true;
            break;
          } else {
            if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) break;
            if (!c->is_pty) c->dead = true;
            break;
          }
        }
      }

      if (!c->dead && (rev & (POLLHUP | POLLERR | POLLNVAL))) {
        if (!c->is_pty) {
          c->dead = true;
        }
      }
    }

    // Shared-mode lease expiration (default 2000ms): only flush incomplete partial
    // line after long inactivity, then advance to any waiting writers.
    if (rx_mode == RxMode::Shared && shared_writer_id != 0 &&
        (now_ms - shared_writer_last_ms) >= shared_lease_ms) {
      for (auto &c : clients) {
        if (!c->dead && c->id == shared_writer_id) {
          flush_ready_lines(*c);
          if (!c->shared_partial.empty()) {
            enqueue_rx_to_hw(c->shared_partial.data(), c->shared_partial.size());
            c->shared_partial.clear();
          }
          break;
        }
      }
      shared_writer_id = 0;
      advance_shared_writer(now_ms);
    }

    // Reap dead Unix socket clients and rotate RX ownership/shared lease if owner left.
    // Preserve completed waiting lines from disconnecting clients in orphaned_ready_queue
    // so they flush atomically once shared_writer_id releases its current line!
    bool owner_lost = false;
    bool shared_owner_lost = false;
    clients.erase(
        std::remove_if(clients.begin(), clients.end(), [&](const std::unique_ptr<ClientEndpoint> &c) {
          if (!c->dead) return false;
          if (c->id == rx_owner_id) owner_lost = true;
          if (c->id == shared_writer_id) {
            flush_ready_lines(*c);
            if (!c->shared_partial.empty()) {
              enqueue_rx_to_hw(c->shared_partial.data(), c->shared_partial.size());
              c->shared_partial.clear();
            }
            shared_owner_lost = true;
          } else {
            while (!c->shared_ready_lines.empty()) {
              if (orphaned_ready_queue.size() < 256) {
                orphaned_ready_queue.push_back(std::move(c->shared_ready_lines.front()));
              } else {
                record_sw_rx_drop(c->shared_ready_lines.front().size(), "orphaned line queue full", now_ms);
              }
              c->shared_ready_lines.pop_front();
            }
          }
          if (c->fd >= 0) ::close(c->fd);
          if (c->dummy_slave >= 0) ::close(c->dummy_slave);
          return true;
        }),
        clients.end());
    if (owner_lost) {
      rx_owner_id = 0;
      for (const auto &c : clients) {
        if (c->writable) {
          rx_owner_id = c->id;
          break;
        }
      }
    }
    if (shared_owner_lost) {
      shared_writer_id = 0;
    }
    advance_shared_writer(now_ms);
  }

  // Clean shutdown
  rx_cv.notify_all();
  if (gbus_thread.joinable()) gbus_thread.join();

  if (listen_fd >= 0) {
    ::close(listen_fd);
    if (!sock_path.empty()) ::unlink(sock_path.c_str());
  }
  for (auto &c : clients) {
    if (c->fd >= 0) ::close(c->fd);
    if (c->dummy_slave >= 0) ::close(c->dummy_slave);
  }
  for (const auto &sym : created_symlinks) {
    ::unlink(sym.c_str());
  }
  ::close(wakeup_pipe[0]);
  ::close(wakeup_pipe[1]);
  if (log_fd >= 0) ::close(log_fd);
  gbus.close();

  fprintf(stderr, "[uvhs_vuartd] fpga=%u exited cleanly (ro_dropped_rx=%llu sw_dropped_rx=%llu)\n",
          static_cast<unsigned>(gbus_cfg.endpoint.fpga),
          static_cast<unsigned long long>(ro_dropped_rx_bytes),
          static_cast<unsigned long long>(rx_sw_dropped_bytes.load(std::memory_order_relaxed)));
  return 0;
}
