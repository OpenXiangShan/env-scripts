// Single-owner UVHS GBus RPC broker (uvhs_gbusd).
//
// Serves concurrent local clients (multiple uvhs_vuartd instances and
// diagnostic CLIs across B0.F0..F3) over a Unix Domain Socket while retaining
// exclusive ownership of the vendor libuvgbus.so connection (or an upstream
// mock GBus simulator socket).
//
// Priority & Fairness:
// - Short CSR RPCs (REG_READ / REG_WRITE / PING) run on a high-priority lane.
// - Large DMA requests (DMA_READ / DMA_WRITE) are sliced into dma_chunk_bytes
//   (default 16 KiB) chunks; between every chunk the scheduler yields to drain
//   any queued CSR RPCs so bulk DMA never starves interactive vUART traffic.

#include "../common/gbus_client.h"
#include "../common/gbus_rpc_proto.h"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <condition_variable>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fcntl.h>
#include <memory>
#include <mutex>
#include <poll.h>
#include <string>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <vector>

using namespace uvhs;

namespace {

std::atomic<bool> g_stop{false};

void handle_signal(int) {
  g_stop.store(true, std::memory_order_release);
}

struct BrokerJob {
  GbusRpcReqHeader     req{};
  std::vector<uint8_t> tx_payload;

  // Progress state for chunked DMA jobs
  size_t               dma_done = 0;
  std::vector<uint8_t> rx_payload;
  int32_t              status = GBUS_STATUS_OK;

  std::mutex              done_mu;
  std::condition_variable done_cv;
  bool                    done = false;
};

class BrokerScheduler {
public:
  BrokerScheduler(GbusClient &backend, size_t dma_chunk_bytes)
      : backend_(backend), dma_chunk_bytes_(std::max<size_t>(256, dma_chunk_bytes)) {}

  void start() {
    worker_ = std::thread([this]() { run_loop(); });
  }

  void stop() {
    {
      std::lock_guard<std::mutex> lk(q_mu_);
      stopping_ = true;
    }
    q_cv_.notify_all();
    if (worker_.joinable()) worker_.join();
  }

  void submit_and_wait(const std::shared_ptr<BrokerJob> &job) {
    const bool high_prio = (job->req.op == GBUS_OP_PING ||
                            job->req.op == GBUS_OP_REG_READ ||
                            job->req.op == GBUS_OP_REG_WRITE);
    {
      std::lock_guard<std::mutex> lk(q_mu_);
      if (stopping_) {
        job->status = GBUS_STATUS_ERR_IO;
        job->done = true;
        return;
      }
      if (high_prio) {
        hi_q_.push_back(job);
      } else {
        dma_q_.push_back(job);
      }
    }
    q_cv_.notify_one();

    std::unique_lock<std::mutex> lk(job->done_mu);
    job->done_cv.wait(lk, [&]() { return job->done; });
  }

private:
  void finish_job(const std::shared_ptr<BrokerJob> &job, int32_t status) {
    {
      std::lock_guard<std::mutex> lk(job->done_mu);
      job->status = status;
      job->done = true;
    }
    job->done_cv.notify_one();
  }

  void run_loop() {
    while (true) {
      std::shared_ptr<BrokerJob> job;
      bool is_dma = false;
      {
        std::unique_lock<std::mutex> lk(q_mu_);
        q_cv_.wait(lk, [&]() { return stopping_ || !hi_q_.empty() || !dma_q_.empty(); });
        if (stopping_) break;
        if (!hi_q_.empty()) {
          job = std::move(hi_q_.front());
          hi_q_.pop_front();
          is_dma = false;
        } else {
          job = std::move(dma_q_.front());
          dma_q_.pop_front();
          is_dma = true;
        }
      }

      GbusEndpoint ep{};
      ep.proto_inst = job->req.proto_inst;
      ep.board      = job->req.board;
      ep.fpga       = job->req.fpga;
      ep.instance   = job->req.instance;
      ep.channel    = job->req.channel;
      ep.port       = job->req.port;

      if (!is_dma) {
        bool ok = false;
        switch (job->req.op) {
          case GBUS_OP_PING:
            ok = backend_.ping();
            break;
          case GBUS_OP_REG_READ: {
            // Keep each backend GeneralBD register read burst <= 48 words so
            // no client can exceed the 64-entry RTL GeneralBD read serializer.
            constexpr size_t kMaxRegBurstWords = 48;
            const size_t total_words = job->req.count_or_size;
            if (total_words <= kMaxRegBurstWords) {
              ok = backend_.reg_read_raw(ep, job->req.offset, total_words, job->rx_payload);
            } else {
              job->rx_payload.clear();
              job->rx_payload.reserve(total_words * 4U);
              ok = true;
              size_t done = 0;
              while (done < total_words) {
                const size_t chunk = std::min(kMaxRegBurstWords, total_words - done);
                std::vector<uint8_t> sub;
                if (!backend_.reg_read_raw(ep, job->req.offset + done * 4U, chunk, sub) ||
                    sub.size() != chunk * 4U) {
                  job->rx_payload.clear();
                  ok = false;
                  break;
                }
                job->rx_payload.insert(job->rx_payload.end(), sub.begin(), sub.end());
                done += chunk;
              }
            }
            break;
          }
          case GBUS_OP_REG_WRITE:
            ok = backend_.reg_write_raw(ep, job->req.offset, job->req.count_or_size,
                                        job->tx_payload.data(), job->tx_payload.size());
            break;
          default:
            finish_job(job, GBUS_STATUS_ERR_BAD_REQ);
            continue;
        }
        finish_job(job, ok ? GBUS_STATUS_OK : GBUS_STATUS_ERR_SDK);
        continue;
      }

      // Execute ONE DMA slice (<= dma_chunk_bytes_) then yield back to hi_q_.
      const size_t total = job->req.count_or_size;
      const size_t slice = std::min(dma_chunk_bytes_, total - job->dma_done);
      bool ok = false;
      if (job->req.op == GBUS_OP_DMA_READ) {
        if (job->dma_done == 0) job->rx_payload.resize(total);
        std::vector<uint8_t> chunk;
        ok = (slice == 0) ||
             (backend_.dma_read_raw(ep, job->req.offset + job->dma_done, slice, chunk) &&
              chunk.size() == slice);
        if (ok && slice > 0) {
          std::memcpy(job->rx_payload.data() + job->dma_done, chunk.data(), slice);
        }
      } else if (job->req.op == GBUS_OP_DMA_WRITE) {
        if (job->tx_payload.size() != total) {
          finish_job(job, GBUS_STATUS_ERR_BAD_REQ);
          continue;
        }
        ok = (slice == 0) ||
             backend_.dma_write_raw(ep, job->req.offset + job->dma_done,
                                    job->tx_payload.data() + job->dma_done, slice);
      } else {
        finish_job(job, GBUS_STATUS_ERR_BAD_REQ);
        continue;
      }

      if (!ok) {
        job->rx_payload.clear();
        finish_job(job, GBUS_STATUS_ERR_SDK);
        continue;
      }
      job->dma_done += slice;
      if (job->dma_done >= total) {
        finish_job(job, GBUS_STATUS_OK);
      } else {
        // Re-enqueue remaining slices at front of dma_q_ so hi_q_ gets priority next.
        std::lock_guard<std::mutex> lk(q_mu_);
        dma_q_.push_front(job);
      }
    }

    // Fail any remaining queued jobs on shutdown
    std::lock_guard<std::mutex> lk(q_mu_);
    while (!hi_q_.empty()) {
      finish_job(hi_q_.front(), GBUS_STATUS_ERR_IO);
      hi_q_.pop_front();
    }
    while (!dma_q_.empty()) {
      finish_job(dma_q_.front(), GBUS_STATUS_ERR_IO);
      dma_q_.pop_front();
    }
  }

  GbusClient             &backend_;
  size_t                  dma_chunk_bytes_;
  std::mutex              q_mu_;
  std::condition_variable q_cv_;
  bool                    stopping_ = false;
  std::deque<std::shared_ptr<BrokerJob>> hi_q_;
  std::deque<std::shared_ptr<BrokerJob>> dma_q_;
  std::thread             worker_;
};

bool validate_rpc_request(const GbusRpcReqHeader &req) {
  if (req.magic != GBUS_RPC_REQ_MAGIC || req.payload_len > GBUS_RPC_MAX_PAYLOAD) {
    return false;
  }
  switch (req.op) {
    case GBUS_OP_PING:
      return req.payload_len == 0;
    case GBUS_OP_REG_READ:
      return req.payload_len == 0 && req.count_or_size <= (GBUS_RPC_MAX_PAYLOAD / 4U);
    case GBUS_OP_REG_WRITE:
      return req.count_or_size <= (GBUS_RPC_MAX_PAYLOAD / 4U) &&
             req.payload_len == req.count_or_size * 4U;
    case GBUS_OP_DMA_READ:
      return req.payload_len == 0 && req.count_or_size <= GBUS_RPC_MAX_PAYLOAD;
    case GBUS_OP_DMA_WRITE:
      return req.count_or_size <= GBUS_RPC_MAX_PAYLOAD &&
             req.payload_len == req.count_or_size;
    default:
      return false;
  }
}

// Tracks live client sockets and worker count so daemon shutdown can unblock
// active client threads and wait for them to exit before destroying BrokerScheduler.
class ClientTracker {
public:
  void add(int fd) {
    std::lock_guard<std::mutex> lk(mu_);
    fds_.push_back(fd);
    ++active_;
  }

  void remove_and_close(int fd) {
    {
      std::lock_guard<std::mutex> lk(mu_);
      auto it = std::find(fds_.begin(), fds_.end(), fd);
      if (it != fds_.end()) fds_.erase(it);
    }
    ::close(fd);
    std::lock_guard<std::mutex> lk(mu_);
    --active_;
    cv_.notify_all();
  }

  void shutdown_all_and_wait() {
    std::unique_lock<std::mutex> lk(mu_);
    for (int fd : fds_) {
      ::shutdown(fd, SHUT_RDWR);
    }
    cv_.wait(lk, [&]() { return active_ == 0; });
  }

private:
  std::mutex              mu_;
  std::condition_variable cv_;
  std::vector<int>        fds_;
  size_t                  active_ = 0;
};

void serve_client(int fd, BrokerScheduler &sched, ClientTracker &tracker, bool verbose) {
  struct FdGuard {
    ClientTracker &tracker;
    int fd;
    ~FdGuard() { tracker.remove_and_close(fd); }
  } guard{tracker, fd};

  while (!g_stop.load(std::memory_order_acquire)) {
    GbusRpcReqHeader req{};
    if (!read_all_fd(fd, &req, sizeof(req))) break;
    if (!validate_rpc_request(req)) {
      GbusRpcRspHeader rsp{GBUS_RPC_RSP_MAGIC, GBUS_STATUS_ERR_BAD_REQ, 0, 0};
      write_all_fd(fd, &rsp, sizeof(rsp));
      break;
    }

    auto job = std::make_shared<BrokerJob>();
    job->req = req;
    if (req.payload_len > 0) {
      job->tx_payload.resize(req.payload_len);
      if (!read_all_fd(fd, job->tx_payload.data(), req.payload_len)) break;
    }

    sched.submit_and_wait(job);

    GbusRpcRspHeader rsp{};
    rsp.magic       = GBUS_RPC_RSP_MAGIC;
    rsp.status      = job->status;
    rsp.payload_len = (job->status == GBUS_STATUS_OK)
                          ? static_cast<uint32_t>(job->rx_payload.size())
                          : 0U;
    rsp.reserved    = 0;

    if (!write_all_fd(fd, &rsp, sizeof(rsp))) break;
    if (rsp.payload_len > 0) {
      if (!write_all_fd(fd, job->rx_payload.data(), rsp.payload_len)) break;
    }
    if (verbose && req.op != GBUS_OP_REG_READ) {
      fprintf(stderr, "[uvhs_gbusd] op=%u B%u.F%u inst=%u off=0x%llx cnt=%u status=%d\n",
              req.op, req.board, req.fpga, req.instance,
              static_cast<unsigned long long>(req.offset), req.count_or_size, job->status);
    }
  }
}

void print_usage(const char *prog) {
  fprintf(stderr,
          "Usage: %s [options]\n"
          "  --sock PATH             Unix socket to listen on (default: /tmp/uvhs-gbusd.sock)\n"
          "  --ping-sock PATH        Probe an existing uvhs_gbusd listener with OP_PING and exit 0/1\n"
          "  --backend direct|mock   Backend transport (default: %s)\n"
          "  --gbus-host HOST        UVHS runtime daemon host for direct mode (default: 127.0.0.1)\n"
          "  --mock-sock PATH        Upstream mock GBus Unix socket for mock mode\n"
          "  --dma-chunk-bytes N     DMA slice size for CSR priority yielding (default: 16384)\n"
          "  --verbose               Log non-read RPCs\n",
          prog,
#ifdef UVHS_HAVE_LIBUVGBUS
          "direct"
#else
          "mock"
#endif
  );
}

} // namespace

int main(int argc, char **argv) {
  std::signal(SIGPIPE, SIG_IGN);
  std::signal(SIGINT, handle_signal);
  std::signal(SIGTERM, handle_signal);

  std::string sock_path = "/tmp/uvhs-gbusd.sock";
  std::string ping_sock;
#ifdef UVHS_HAVE_LIBUVGBUS
  std::string backend_name = "direct";
#else
  std::string backend_name = "mock";
#endif
  std::string gbus_host = "127.0.0.1";
  std::string mock_sock;
  size_t dma_chunk_bytes = 16384;
  bool verbose = false;

  for (int i = 1; i < argc; ++i) {
    std::string arg = argv[i];
    auto need_val = [&](const char *flag) -> std::string {
      if (i + 1 >= argc) {
        fprintf(stderr, "ERROR: missing argument for %s\n", flag);
        std::exit(2);
      }
      return argv[++i];
    };
    if (arg == "--sock") {
      sock_path = need_val("--sock");
    } else if (arg == "--ping-sock") {
      ping_sock = need_val("--ping-sock");
    } else if (arg == "--backend") {
      backend_name = need_val("--backend");
    } else if (arg == "--gbus-host") {
      gbus_host = need_val("--gbus-host");
    } else if (arg == "--mock-sock") {
      mock_sock = need_val("--mock-sock");
    } else if (arg == "--dma-chunk-bytes") {
      dma_chunk_bytes = std::stoull(need_val("--dma-chunk-bytes"));
    } else if (arg == "--verbose") {
      verbose = true;
    } else if (arg == "-h" || arg == "--help") {
      print_usage(argv[0]);
      return 0;
    } else {
      fprintf(stderr, "ERROR: unknown option: %s\n", arg.c_str());
      print_usage(argv[0]);
      return 2;
    }
  }

  if (!ping_sock.empty()) {
    // Hard 1-second probe deadline so a hung listener can never block bind_uart.sh
    ::alarm(1);
    GbusClientConfig pcfg{};
    pcfg.transport = GbusTransport::Broker;
    pcfg.sock_path = ping_sock;
    GbusClient probe;
    if (!probe.open(pcfg)) return 1;
    bool ok = probe.ping();
    probe.close();
    return ok ? 0 : 1;
  }

  GbusClientConfig cfg{};
  if (backend_name == "direct") {
    cfg.transport = GbusTransport::Direct;
    cfg.gbus_host = gbus_host;
  } else if (backend_name == "mock") {
    if (mock_sock.empty()) {
      fprintf(stderr, "ERROR: --mock-sock is required when --backend mock\n");
      return 2;
    }
    cfg.transport = GbusTransport::Mock;
    cfg.sock_path = mock_sock;
  } else {
    fprintf(stderr, "ERROR: --backend must be direct or mock, got %s\n", backend_name.c_str());
    return 2;
  }

  if (sock_path.size() >= sizeof(sockaddr_un::sun_path)) {
    fprintf(stderr, "ERROR: socket path too long: %s\n", sock_path.c_str());
    return 2;
  }

  // Acquire exclusive flock on <sock>.lock BEFORE unlinking/binding <sock>
  // so two concurrent uvhs_gbusd launches can never clobber a live broker.
  const std::string lock_path = sock_path + ".lock";
  int lock_fd = ::open(lock_path.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
  if (lock_fd < 0) {
    perror("open lockfile");
    return 1;
  }
  if (::flock(lock_fd, LOCK_EX | LOCK_NB) != 0) {
    if (errno == EWOULDBLOCK || errno == EAGAIN) {
      fprintf(stderr, "ERROR: another uvhs_gbusd already holds lock on %s\n", lock_path.c_str());
    } else {
      perror("flock");
    }
    ::close(lock_fd);
    return 1;
  }

  GbusClient backend;
  std::string err;
  if (!backend.open(cfg, &err)) {
    fprintf(stderr, "ERROR: failed to open GBus backend: %s\n", err.c_str());
    ::close(lock_fd);
    return 1;
  }

  ::unlink(sock_path.c_str());
  int listen_fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (listen_fd < 0) {
    perror("socket");
    backend.close();
    ::close(lock_fd);
    return 1;
  }

  struct sockaddr_un addr{};
  addr.sun_family = AF_UNIX;
  std::memcpy(addr.sun_path, sock_path.c_str(), sock_path.size() + 1);
  if (::bind(listen_fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) != 0) {
    perror("bind");
    ::close(listen_fd);
    backend.close();
    ::close(lock_fd);
    return 1;
  }
  ::chmod(sock_path.c_str(), 0600);
  if (::listen(listen_fd, 64) != 0) {
    perror("listen");
    ::close(listen_fd);
    ::unlink(sock_path.c_str());
    backend.close();
    ::close(lock_fd);
    return 1;
  }

  // Publish our PID into <sock>.lock ONLY AFTER listen() succeeds so callers
  // (e.g. bind_uart.sh) can verify socket readiness atomically without ever
  // racing or unlinking an externally started broker's socket.
  if (::ftruncate(lock_fd, 0) == 0) {
    ::lseek(lock_fd, 0, SEEK_SET);
    ::dprintf(lock_fd, "%d\n", static_cast<int>(::getpid()));
  }

  BrokerScheduler sched(backend, dma_chunk_bytes);
  sched.start();

  fprintf(stderr, "[uvhs_gbusd] listening on %s (backend=%s dma_chunk=%zu lock=%s)\n",
          sock_path.c_str(), backend_name.c_str(), dma_chunk_bytes, lock_path.c_str());
  std::fflush(stderr);

  ClientTracker tracker;
  while (!g_stop.load(std::memory_order_acquire)) {
    struct pollfd pfd{listen_fd, POLLIN, 0};
    int rc = ::poll(&pfd, 1, 200);
    if (rc < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (rc == 0) continue;
    if (pfd.revents & POLLIN) {
      int cfd = ::accept4(listen_fd, nullptr, nullptr, SOCK_CLOEXEC);
      if (cfd >= 0) {
        tracker.add(cfd);
        try {
          std::thread([cfd, &sched, &tracker, verbose]() {
            serve_client(cfd, sched, tracker, verbose);
          }).detach();
        } catch (...) {
          tracker.remove_and_close(cfd);
        }
      }
    }
  }

  ::close(listen_fd);
  ::unlink(sock_path.c_str());
  sched.stop();
  tracker.shutdown_all_and_wait();
  backend.close();
  ::close(lock_fd);
  return 0;
}
