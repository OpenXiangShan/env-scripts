// VirtIO 1.1 MMIO v2 Network Device + Host Backends (libslirp user / sock / tap).

#include "virtio_net.h"

#include <algorithm>
#include <arpa/inet.h>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <linux/if.h>
#include <linux/if_tun.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#ifdef UVHS_HAVE_LIBSLIRP
#include <libslirp.h>
#endif

namespace uvhs_io {

namespace {

inline uint16_t rd_be16(const uint8_t *p) {
  return uint16_t((uint16_t(p[0]) << 8) | uint16_t(p[1]));
}

// ============================================================================
// 1. SockNetBackend: framed L2 Unix stream socket ([uint32_t le_len][frame])
// ============================================================================
class SockNetBackend final : public VirtioNetBackend {
public:
  explicit SockNetBackend(std::string path) : path_(std::move(path)) {}
  ~SockNetBackend() override { close(); }

  bool open(std::string *err) override {
    if (path_.empty() || path_.size() >= sizeof(sockaddr_un::sun_path)) {
      if (err) *err = "invalid net socket path: " + path_;
      return false;
    }
    int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) {
      if (err) *err = std::string("socket(AF_UNIX) failed: ") + std::strerror(errno);
      return false;
    }
    struct sockaddr_un addr {};
    addr.sun_family = AF_UNIX;
    std::memcpy(addr.sun_path, path_.c_str(), path_.size() + 1);
    if (::connect(fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) != 0) {
      if (err) *err = "connect(" + path_ + ") failed: " + std::strerror(errno);
      ::close(fd);
      return false;
    }
    int fl = ::fcntl(fd, F_GETFL, 0);
    if (fl >= 0) ::fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    fd_ = fd;
    return true;
  }

  void close() override {
    if (fd_ >= 0) {
      ::close(fd_);
      fd_ = -1;
    }
    rx_buf_.clear();
    tx_queue_.clear();
    tx_queue_bytes_ = 0;
    rx_eof_ = false;
  }

  bool send_frame(const uint8_t *frame, size_t len) override {
    if (fd_ < 0 || len == 0 || len > ETH_MAX_FRAME_LEN) return false;
    flush_tx();
    if (fd_ < 0) return false;

    const size_t msg_len = 4U + len;
    if (tx_queue_bytes_ + msg_len > kMaxTxQueuedBytes) return false;

    TxMessage msg;
    msg.data.reserve(msg_len);
    const uint8_t hdr[4] = {
        uint8_t(len & 0xFFU),
        uint8_t((len >> 8) & 0xFFU),
        uint8_t((len >> 16) & 0xFFU),
        uint8_t((len >> 24) & 0xFFU),
    };
    msg.data.insert(msg.data.end(), hdr, hdr + 4);
    msg.data.insert(msg.data.end(), frame, frame + len);
    tx_queue_bytes_ += msg.data.size();
    tx_queue_.push_back(std::move(msg));
    flush_tx();
    return fd_ >= 0;
  }

  void tick() override { flush_tx(); }

  int recv_frame(std::vector<uint8_t> &frame_out) override {
    if (fd_ < 0) return -1;
    uint8_t tmp[4096];
    for (int it = 0; !rx_eof_ && it < 4 && rx_buf_.size() < 65536; ++it) {
      ssize_t n = ::recv(fd_, tmp, sizeof(tmp), 0);
      if (n > 0) {
        rx_buf_.insert(rx_buf_.end(), tmp, tmp + n);
      } else if (n == 0) {
        rx_eof_ = true;
        break;
      } else {
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) break;
        close();
        return -1;
      }
    }
    if (rx_buf_.size() < 4) {
      if (rx_eof_) {
        close();
        return -1;
      }
      return 0;
    }
    const uint32_t flen = uint32_t(rx_buf_[0]) |
                          (uint32_t(rx_buf_[1]) << 8) |
                          (uint32_t(rx_buf_[2]) << 16) |
                          (uint32_t(rx_buf_[3]) << 24);
    if (flen == 0 || flen > ETH_MAX_FRAME_LEN) {
      close();
      return -1;
    }
    if (rx_buf_.size() < 4U + flen) {
      if (rx_eof_) {
        close();
        return -1;
      }
      return 0;
    }
    frame_out.assign(rx_buf_.begin() + 4, rx_buf_.begin() + 4 + flen);
    rx_buf_.erase(rx_buf_.begin(), rx_buf_.begin() + 4 + flen);
    return 1;
  }

  bool link_up() const override { return fd_ >= 0 && !rx_eof_; }
  std::string describe() const override { return "sock:" + path_; }

private:
  struct TxMessage {
    std::vector<uint8_t> data;
    size_t off = 0;
  };

  static constexpr size_t kMaxTxQueuedBytes = 4U * 1024U * 1024U;

  void flush_tx() {
    while (fd_ >= 0 && !tx_queue_.empty()) {
      TxMessage &msg = tx_queue_.front();
      while (msg.off < msg.data.size()) {
        ssize_t n = ::send(fd_, msg.data.data() + msg.off, msg.data.size() - msg.off,
                           MSG_NOSIGNAL);
        if (n > 0) {
          msg.off += size_t(n);
          continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        close();
        return;
      }
      tx_queue_bytes_ -= msg.data.size();
      tx_queue_.pop_front();
    }
  }

  std::string path_;
  int fd_ = -1;
  std::vector<uint8_t> rx_buf_;
  std::deque<TxMessage> tx_queue_;
  size_t tx_queue_bytes_ = 0;
  bool rx_eof_ = false;
};

// ============================================================================
// 2. TapNetBackend: Linux /dev/net/tun (IFF_TAP | IFF_NO_PI | O_NONBLOCK)
// ============================================================================
class TapNetBackend final : public VirtioNetBackend {
public:
  explicit TapNetBackend(std::string ifname) : ifname_(std::move(ifname)) {}
  ~TapNetBackend() override { close(); }

  bool open(std::string *err) override {
    int fd = ::open("/dev/net/tun", O_RDWR | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
      if (err) *err = std::string("open(/dev/net/tun) failed: ") + std::strerror(errno);
      return false;
    }
    struct ifreq ifr {};
    ifr.ifr_flags = IFF_TAP | IFF_NO_PI;
    if (!ifname_.empty()) {
      if (ifname_.size() >= IFNAMSIZ) {
        if (err) *err = "TAP interface name too long: " + ifname_;
        ::close(fd);
        return false;
      }
      std::strncpy(ifr.ifr_name, ifname_.c_str(), IFNAMSIZ - 1);
    }
    if (::ioctl(fd, TUNSETIFF, &ifr) < 0) {
      if (err) {
        *err = "ioctl(TUNSETIFF, " + ifname_ + ") failed: " + std::strerror(errno) +
               " (hint: rootless hosts should use --net user or --net sock:<path>)";
      }
      ::close(fd);
      return false;
    }
    actual_ifname_ = ifr.ifr_name;
    fd_ = fd;
    return true;
  }

  void close() override {
    if (fd_ >= 0) {
      ::close(fd_);
      fd_ = -1;
    }
  }

  bool send_frame(const uint8_t *frame, size_t len) override {
    if (fd_ < 0 || len == 0 || len > ETH_MAX_FRAME_LEN) return false;
    return ::write(fd_, frame, len) == ssize_t(len);
  }

  int recv_frame(std::vector<uint8_t> &frame_out) override {
    if (fd_ < 0) return -1;
    uint8_t buf[ETH_MAX_FRAME_LEN + 64];
    ssize_t n = ::read(fd_, buf, sizeof(buf));
    if (n > 0) {
      frame_out.assign(buf, buf + n);
      return 1;
    }
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
      return 0;
    }
    return -1;
  }

  bool link_up() const override { return fd_ >= 0; }
  std::string describe() const override { return "tap:" + actual_ifname_; }

private:
  std::string ifname_;
  std::string actual_ifname_;
  int fd_ = -1;
};

#ifdef UVHS_HAVE_LIBSLIRP
// ============================================================================
// 3. SlirpNetBackend: Rootless user-mode networking via libslirp
//    Provides ARP, ICMP, DHCP, DNS, UDP, and full TCP NAT over host sockets.
// ============================================================================
class SlirpNetBackend final : public VirtioNetBackend {
public:
  explicit SlirpNetBackend(const NetBackendConfig &cfg) : cfg_(cfg) {}
  ~SlirpNetBackend() override { close(); }

  bool open(std::string *err) override {
    close();
    const uint32_t net_mask = 0xFFFFFF00U;
    const uint32_t net_base = cfg_.gw_ip_host_order & net_mask;
    const uint8_t gw_host   = uint8_t(cfg_.gw_ip_host_order & 0xFFU);
    const uint8_t gst_host  = uint8_t(cfg_.guest_ip_host_order & 0xFFU);
    if ((cfg_.guest_ip_host_order & net_mask) != net_base ||
        cfg_.guest_ip_host_order == cfg_.gw_ip_host_order ||
        gw_host == 0 || gw_host == 255 || gst_host == 0 || gst_host == 255) {
      if (err) {
        *err = "invalid --net-guest-ip / --net-gw-ip (must be distinct host addresses in same /24)";
      }
      return false;
    }

    uint32_t dns_ip = net_base | 3U;
    if (dns_ip == cfg_.gw_ip_host_order || dns_ip == cfg_.guest_ip_host_order) {
      dns_ip = net_base | 4U;
      if (dns_ip == cfg_.gw_ip_host_order || dns_ip == cfg_.guest_ip_host_order) {
        dns_ip = net_base | 5U;
      }
    }

    SlirpConfig sc {};
    sc.version               = 1;
    sc.restricted            = 0;
    sc.in_enabled            = true;
    sc.vnetwork.s_addr       = htonl(net_base);
    sc.vnetmask.s_addr       = htonl(net_mask);
    sc.vhost.s_addr          = htonl(cfg_.gw_ip_host_order);
    sc.in6_enabled           = false;
    sc.vhostname             = "uvhs-guest";
    sc.vdhcp_start.s_addr    = htonl(cfg_.guest_ip_host_order);
    sc.vnameserver.s_addr    = htonl(dns_ip);
    sc.if_mtu                = 1500;
    sc.if_mru                = 1500;
    sc.disable_host_loopback = false;
    sc.enable_emu            = false;

    static const SlirpCb kCbs = []() {
      SlirpCb cbs {};
      cbs.send_packet        = &SlirpNetBackend::cb_send_packet;
      cbs.guest_error        = &SlirpNetBackend::cb_guest_error;
      cbs.clock_get_ns       = &SlirpNetBackend::cb_clock_get_ns;
      cbs.timer_new          = &SlirpNetBackend::cb_timer_new;
      cbs.timer_free         = &SlirpNetBackend::cb_timer_free;
      cbs.timer_mod          = &SlirpNetBackend::cb_timer_mod;
      cbs.register_poll_fd   = &SlirpNetBackend::cb_noop_fd;
      cbs.unregister_poll_fd = &SlirpNetBackend::cb_noop_fd;
      cbs.notify             = &SlirpNetBackend::cb_noop_notify;
      return cbs;
    }();

    slirp_ = ::slirp_new(&sc, &kCbs, this);
    if (!slirp_) {
      if (err) *err = "slirp_new() failed";
      timers_.clear();
      return false;
    }
    return true;
  }

  void close() override {
    if (slirp_) {
      ::slirp_cleanup(slirp_);
      slirp_ = nullptr;
    }
    timers_.clear();
    pollfds_.clear();
    rx_queue_.clear();
  }

  void reset() override {
    std::string err;
    if (!open(&err) && cfg_.verbose) {
      std::fprintf(stderr, "[virtio-net] libslirp reset failed: %s\n", err.c_str());
    }
  }

  bool send_frame(const uint8_t *frame, size_t len) override {
    if (!slirp_ || len < ETH_HDR_LEN || len > ETH_MAX_FRAME_LEN) return false;
    ::slirp_input(slirp_, frame, int(len));
    poll_slirp();
    return true;
  }

  void tick() override { poll_slirp(); }

  int recv_frame(std::vector<uint8_t> &frame_out) override {
    if (!slirp_) return -1;
    if (rx_queue_.empty()) poll_slirp();
    if (rx_queue_.empty()) return 0;
    frame_out = std::move(rx_queue_.front());
    rx_queue_.pop_front();
    return 1;
  }

  bool link_up() const override { return slirp_ != nullptr; }

  std::string describe() const override {
    char gw[INET_ADDRSTRLEN]{}, gst[INET_ADDRSTRLEN]{};
    struct in_addr a {};
    a.s_addr = htonl(cfg_.gw_ip_host_order);
    ::inet_ntop(AF_INET, &a, gw, sizeof(gw));
    a.s_addr = htonl(cfg_.guest_ip_host_order);
    ::inet_ntop(AF_INET, &a, gst, sizeof(gst));
    return std::string("user(libslirp ") + ::slirp_version_string() +
           ",gw=" + gw + ",guest=" + gst + ")";
  }

private:
  struct Timer {
    SlirpTimerCb cb = nullptr;
    void *cb_opaque = nullptr;
    int64_t expire_ms = 0;
    bool armed = false;
  };

  static constexpr size_t kMaxRxQueue = 256;

  static int64_t monotonic_ns() {
    using namespace std::chrono;
    return duration_cast<nanoseconds>(steady_clock::now().time_since_epoch()).count();
  }

  static ssize_t cb_send_packet(const void *buf, size_t len, void *opaque) {
    auto *self = static_cast<SlirpNetBackend *>(opaque);
    if (len >= ETH_HDR_LEN && len <= ETH_MAX_FRAME_LEN && self->rx_queue_.size() < kMaxRxQueue) {
      const auto *p = static_cast<const uint8_t *>(buf);
      self->rx_queue_.emplace_back(p, p + len);
    }
    return ssize_t(len);
  }

  static void cb_guest_error(const char *msg, void *opaque) {
    auto *self = static_cast<SlirpNetBackend *>(opaque);
    if (self->cfg_.verbose && msg) {
      std::fprintf(stderr, "[virtio-net/slirp] guest error: %s\n", msg);
    }
  }

  static int64_t cb_clock_get_ns(void *) { return monotonic_ns(); }

  static void *cb_timer_new(SlirpTimerCb cb, void *cb_opaque, void *opaque) {
    auto *self = static_cast<SlirpNetBackend *>(opaque);
    auto t = std::make_unique<Timer>();
    t->cb = cb;
    t->cb_opaque = cb_opaque;
    Timer *raw = t.get();
    self->timers_.push_back(std::move(t));
    return raw;
  }

  static void cb_timer_free(void *timer, void *opaque) {
    auto *self = static_cast<SlirpNetBackend *>(opaque);
    auto it = std::find_if(self->timers_.begin(), self->timers_.end(),
                           [timer](const std::unique_ptr<Timer> &p) { return p.get() == timer; });
    if (it != self->timers_.end()) self->timers_.erase(it);
  }

  static void cb_timer_mod(void *timer, int64_t expire_time_ms, void *) {
    auto *t = static_cast<Timer *>(timer);
    if (!t) return;
    t->expire_ms = expire_time_ms;
    t->armed = true;
  }

  static void cb_noop_fd(int, void *) {}
  static void cb_noop_notify(void *) {}

  static int cb_add_poll(int fd, int events, void *opaque) {
    auto *self = static_cast<SlirpNetBackend *>(opaque);
    short pe = 0;
    if (events & SLIRP_POLL_IN)  pe |= POLLIN;
    if (events & SLIRP_POLL_OUT) pe |= POLLOUT;
    if (events & SLIRP_POLL_PRI) pe |= POLLPRI;
    self->pollfds_.push_back(pollfd{fd, pe, 0});
    return int(self->pollfds_.size() - 1);
  }

  static int cb_get_revents(int idx, void *opaque) {
    auto *self = static_cast<SlirpNetBackend *>(opaque);
    if (idx < 0 || size_t(idx) >= self->pollfds_.size()) return 0;
    const short re = self->pollfds_[size_t(idx)].revents;
    int ev = 0;
    if (re & POLLIN)  ev |= SLIRP_POLL_IN;
    if (re & POLLOUT) ev |= SLIRP_POLL_OUT;
    if (re & POLLPRI) ev |= SLIRP_POLL_PRI;
    if (re & POLLERR) ev |= SLIRP_POLL_ERR;
    if (re & POLLHUP) ev |= SLIRP_POLL_HUP;
    return ev;
  }

  void fire_expired_timers() {
    const int64_t now_ms = monotonic_ns() / 1000000LL;
    for (int iter = 0; iter < 64; ++iter) {
      SlirpTimerCb cb = nullptr;
      void *cb_opaque = nullptr;
      for (auto &t : timers_) {
        if (t->armed && now_ms >= t->expire_ms) {
          t->armed = false;
          cb = t->cb;
          cb_opaque = t->cb_opaque;
          break;
        }
      }
      if (!cb) break;
      cb(cb_opaque);
    }
  }

  void poll_slirp() {
    if (!slirp_) return;
    fire_expired_timers();
    pollfds_.clear();
    uint32_t timeout_ms = 0;
    ::slirp_pollfds_fill(slirp_, &timeout_ms, &SlirpNetBackend::cb_add_poll, this);
    int rc = 0;
    if (!pollfds_.empty()) {
      do {
        rc = ::poll(pollfds_.data(), pollfds_.size(), 0);
      } while (rc < 0 && errno == EINTR);
    }
    ::slirp_pollfds_poll(slirp_, rc < 0 ? 1 : 0, &SlirpNetBackend::cb_get_revents, this);
    fire_expired_timers();
  }

  NetBackendConfig cfg_;
  Slirp *slirp_ = nullptr;
  std::vector<std::unique_ptr<Timer>> timers_;
  std::vector<pollfd> pollfds_;
  std::deque<std::vector<uint8_t>> rx_queue_;
};
#endif // UVHS_HAVE_LIBSLIRP

} // namespace

bool parse_mac_addr(const std::string &str, std::array<uint8_t, 6> &out) {
  unsigned int b[6] = {};
  char extra = 0;
  if (std::sscanf(str.c_str(), "%2x:%2x:%2x:%2x:%2x:%2x%c",
                  &b[0], &b[1], &b[2], &b[3], &b[4], &b[5], &extra) != 6) {
    return false;
  }
  for (int i = 0; i < 6; ++i) {
    if (b[i] > 0xFFU) return false;
    out[i] = uint8_t(b[i]);
  }
  return true;
}

bool parse_ipv4_addr(const std::string &str, uint32_t &out_host_order) {
  struct in_addr ina {};
  if (::inet_pton(AF_INET, str.c_str(), &ina) != 1) return false;
  out_host_order = ntohl(ina.s_addr);
  return true;
}

std::unique_ptr<VirtioNetBackend> create_net_backend(const NetBackendConfig &cfg, std::string *err) {
  if (cfg.spec == "user") {
#ifdef UVHS_HAVE_LIBSLIRP
    auto b = std::make_unique<SlirpNetBackend>(cfg);
    if (!b->open(err)) return nullptr;
    return b;
#else
    if (err) {
      *err = "user-mode networking requires libslirp; rebuild with HAVE_LIBSLIRP=1 "
             "(or LIBSLIRP_PREFIX=<dir>) or use --net sock:<path> / tap:<ifname>";
    }
    return nullptr;
#endif
  }
  if (cfg.spec.rfind("sock:", 0) == 0) {
    auto b = std::make_unique<SockNetBackend>(cfg.spec.substr(5));
    if (!b->open(err)) return nullptr;
    return b;
  }
  if (cfg.spec.rfind("tap:", 0) == 0) {
    auto b = std::make_unique<TapNetBackend>(cfg.spec.substr(4));
    if (!b->open(err)) return nullptr;
    return b;
  }
  if (err) {
    *err = "unsupported --net spec '" + cfg.spec + "' (expected user, sock:<path>, or tap:<ifname>)";
  }
  return nullptr;
}

// ============================================================================
// VirtioNetDevice (Queue 0 = RX, Queue 1 = TX)
// ============================================================================
VirtioNetDevice::VirtioNetDevice(GBusClient &gbus, std::unique_ptr<VirtioNetBackend> backend,
                                 const std::array<uint8_t, 6> &mac, uint32_t slot, bool verbose)
    : VirtioMmioDevice(gbus, slot, /*num_queues=*/2, QUEUE_MAX_SIZE, verbose),
      backend_(std::move(backend)), mac_(mac),
      link_up_(backend_ ? backend_->link_up() : false) {
  reset_common_state();
}

uint32_t VirtioNetDevice::read_config32(uint32_t cfg_off) const {
  uint8_t cfg[16]{};
  std::memcpy(cfg + 0, mac_.data(), 6);
  const uint16_t st = link_up_ ? VIRTIO_NET_S_LINK_UP : 0U;
  cfg[6] = uint8_t(st & 0xFFU);
  cfg[7] = uint8_t((st >> 8) & 0xFFU);
  if (cfg_off + 4 > sizeof(cfg)) return 0;
  uint32_t val = 0;
  std::memcpy(&val, cfg + cfg_off, 4);
  return val;
}

void VirtioNetDevice::on_device_reset() {
  rx_pending_.clear();
  rx_ring_hint_nonempty_ = true;
  if (backend_) backend_->reset();
  link_up_ = backend_ ? backend_->link_up() : false;
}

bool VirtioNetDevice::sync_link_status(bool &irq_set_written) {
  if (!backend_) return true;
  const bool cur_up = backend_->link_up();
  if (cur_up == link_up_) return true;
  link_up_ = cur_up;
  config_gen_++;
  if (device_operational()) {
    interrupt_status_ |= 2U; // VIRTIO_MMIO_INT_CONFIG
    if (!gbus_.csr_write32(CSR_VIO_IRQ_SET, 1U << slot_)) {
      return false;
    }
    irq_set_written = true;
  }
  return true;
}

void VirtioNetDevice::on_queue_reset(uint32_t qidx) {
  if (qidx == 0) {
    rx_pending_.clear();
    rx_ring_hint_nonempty_ = true;
  }
}

void VirtioNetDevice::pull_backend_rx() {
  if (!backend_) return;
  backend_->tick();
  static constexpr size_t kMaxPendingFrames = 64;
  for (int i = 0; i < 32 && rx_pending_.size() < kMaxPendingFrames; ++i) {
    std::vector<uint8_t> frame;
    const int rc = backend_->recv_frame(frame);
    if (rc <= 0) break;
    if (frame.size() < ETH_HDR_LEN || frame.size() > ETH_MAX_FRAME_LEN) {
      rx_drops_++;
      continue;
    }
    rx_pending_.push_back(std::move(frame));
  }
}

QueueProcessResult VirtioNetDevice::on_queue_notify(uint32_t qidx, bool &irq_set_written) {
  irq_set_written = false;
  if (qidx == 0) {
    rx_ring_hint_nonempty_ = true;
    pull_backend_rx();
    if (!sync_link_status(irq_set_written)) return QueueProcessResult::TransportError;
    if (rx_pending_.empty()) return QueueProcessResult::Ok;
    bool delivered = false;
    bool rx_irq = false;
    QueueProcessResult rx_res = drain_rx_queue(delivered, rx_irq);
    irq_set_written = irq_set_written || rx_irq;
    return rx_res;
  }
  if (qidx == 1) {
    QueueProcessResult tx_res = process_tx_queue(irq_set_written);
    if (tx_res != QueueProcessResult::Ok) return tx_res;
    pull_backend_rx();
    if (!sync_link_status(irq_set_written)) return QueueProcessResult::TransportError;
    if (!rx_pending_.empty() && device_operational() && queues_[0].ready) {
      bool delivered = false;
      bool rx_irq = false;
      QueueProcessResult rx_res = drain_rx_queue(delivered, rx_irq);
      irq_set_written = irq_set_written || rx_irq;
      return rx_res;
    }
    return QueueProcessResult::Ok;
  }
  return QueueProcessResult::Ok;
}

bool VirtioNetDevice::poll_async(bool &did_work, bool &irq_set_written) {
  did_work = false;
  irq_set_written = false;
  if (!device_operational() || !queues_[0].ready || has_pending_qnotify()) {
    return true;
  }
  pull_backend_rx();
  if (!sync_link_status(irq_set_written)) {
    std::fprintf(stderr, "[uvhs_virtiod] FATAL: virtio-net link status IRQ transport error (slot=%u)\n", slot_);
    return false;
  }
  if (irq_set_written) {
    did_work = true;
  }
  if (rx_pending_.empty()) {
    return true;
  }
  if (!rx_ring_hint_nonempty_) {
    const auto elapsed_us = std::chrono::duration_cast<std::chrono::microseconds>(
        std::chrono::steady_clock::now() - last_rx_empty_check_).count();
    if (elapsed_us < 5000) {
      return true;
    }
  }
  bool delivered = false;
  bool rx_irq = false;
  const QueueProcessResult res = drain_rx_queue(delivered, rx_irq);
  irq_set_written = irq_set_written || rx_irq;
  did_work = did_work || delivered;
  if (res == QueueProcessResult::TransportError) {
    std::fprintf(stderr, "[uvhs_virtiod] FATAL: virtio-net async RX IRQ transport error (slot=%u)\n", slot_);
    return false;
  }
  return true;
}

QueueProcessResult VirtioNetDevice::process_tx_queue(bool &irq_set_written) {
  irq_set_written = false;
  auto &q = queues_[1];
  if (!q.ready || q.num == 0) return QueueProcessResult::Ok;

  const size_t avail_words = 2U + size_t(q.num);
  std::vector<uint16_t> avail_buf(avail_words, 0);
  if (!gbus_.dma_read_gpa(q.avail_addr, avail_buf.data(), avail_words * sizeof(uint16_t))) {
    return signal_needs_reset(irq_set_written);
  }
  const uint16_t avail_idx = avail_buf[1];
  const uint16_t pending = uint16_t(avail_idx - q.last_avail_idx);
  if (pending == 0) return QueueProcessResult::Ok;
  if (pending > q.num) {
    std::fprintf(stderr, "[uvhs_virtiod] malformed net TX avail ring: pending=%u > queue_num=%u\n",
                 pending, q.num);
    return signal_needs_reset(irq_set_written);
  }

  std::vector<VirtqDesc> desc_table(q.num);
  if (!gbus_.dma_read_gpa(q.desc_addr, desc_table.data(), q.num * sizeof(VirtqDesc))) {
    return signal_needs_reset(irq_set_written);
  }

  bool completed_any = false;
  bool fatal_error = false;
  std::vector<VirtqDesc> chain;
  std::vector<ByteSeg> rd_segs;

  for (uint16_t processed = 0; processed < pending; ++processed) {
    const uint16_t ring_slot = q.last_avail_idx % uint16_t(q.num);
    const uint16_t desc_head = avail_buf[2U + ring_slot];

    if (collect_chain(q, desc_head, desc_table, chain) != ReqOutcome::Ok || chain.empty()) {
      fatal_error = true;
      break;
    }

    rd_segs.clear();
    uint64_t rd_total = 0;
    bool bad_tx = false;
    for (const auto &d : chain) {
      if (d.flags & VIRTQ_DESC_F_WRITE) {
        bad_tx = true;
        break;
      }
      if (d.len > 0) {
        if (d.len > 65536U || rd_total > 65536U - d.len) {
          bad_tx = true;
          break;
        }
        push_coalesced_seg(rd_segs, d.addr, d.len);
        rd_total += d.len;
      }
    }
    if (bad_tx || rd_total < VIRTIO_NET_HDR_LEN) {
      fatal_error = true;
      break;
    }

    std::vector<uint8_t> pkt(static_cast<size_t>(rd_total));
    if (!stream_read_dma(rd_segs, 0, pkt.data(), pkt.size())) {
      fatal_error = true;
      break;
    }

    const size_t frame_len = pkt.size() - VIRTIO_NET_HDR_LEN;
    bool sent = false;
    if (frame_len >= ETH_HDR_LEN && frame_len <= ETH_MAX_FRAME_LEN && backend_) {
      sent = backend_->send_frame(pkt.data() + VIRTIO_NET_HDR_LEN, frame_len);
    }
    if (sent) {
      tx_packets_++;
      tx_bytes_ += frame_len;
      if (verbose_) {
        std::fprintf(stderr, "[uvhs_virtiod] net TX #%llu len=%zu ethertype=0x%04x\n",
                     (unsigned long long)tx_packets_, frame_len,
                     rd_be16(pkt.data() + VIRTIO_NET_HDR_LEN + 12));
      }
    } else {
      tx_drops_++;
    }

    if (!publish_used_elem(q, desc_head, 0U)) {
      fatal_error = true;
      break;
    }
    completed_any = true;
  }

  if (fatal_error) {
    status_ |= VIRTIO_STATUS_DEVICE_NEEDS_RESET;
    interrupt_status_ |= 2U;
  }
  if (completed_any) {
    interrupt_status_ |= 1U;
  }
  if (completed_any || fatal_error) {
    if (!gbus_.csr_write32(CSR_VIO_IRQ_SET, 1U << slot_)) {
      return QueueProcessResult::TransportError;
    }
    irq_set_written = true;
  }
  return fatal_error ? QueueProcessResult::DeviceNeedsReset : QueueProcessResult::Ok;
}

QueueProcessResult VirtioNetDevice::drain_rx_queue(bool &delivered_any, bool &irq_set_written) {
  delivered_any = false;
  irq_set_written = false;
  auto &q = queues_[0];
  if (!q.ready || q.num == 0 || rx_pending_.empty()) return QueueProcessResult::Ok;

  const size_t avail_words = 2U + size_t(q.num);
  std::vector<uint16_t> avail_buf(avail_words, 0);
  if (!gbus_.dma_read_gpa(q.avail_addr, avail_buf.data(), avail_words * sizeof(uint16_t))) {
    return signal_needs_reset(irq_set_written);
  }
  const uint16_t avail_idx = avail_buf[1];
  const uint16_t pending = uint16_t(avail_idx - q.last_avail_idx);
  if (pending == 0) {
    rx_ring_hint_nonempty_ = false;
    last_rx_empty_check_ = std::chrono::steady_clock::now();
    return QueueProcessResult::Ok;
  }
  if (pending > q.num) {
    std::fprintf(stderr, "[uvhs_virtiod] malformed net RX avail ring: pending=%u > queue_num=%u\n",
                 pending, q.num);
    return signal_needs_reset(irq_set_written);
  }

  std::vector<VirtqDesc> desc_table(q.num);
  if (!gbus_.dma_read_gpa(q.desc_addr, desc_table.data(), q.num * sizeof(VirtqDesc))) {
    return signal_needs_reset(irq_set_written);
  }

  bool fatal_error = false;
  uint16_t avail_left = pending;
  size_t batch = 0;
  static constexpr size_t kMaxRxBatch = 16;
  std::vector<VirtqDesc> chain;
  std::vector<ByteSeg> wr_segs;

  while (!rx_pending_.empty() && avail_left > 0 && batch < kMaxRxBatch) {
    const auto &frame = rx_pending_.front();
    const uint16_t ring_slot = q.last_avail_idx % uint16_t(q.num);
    const uint16_t desc_head = avail_buf[2U + ring_slot];

    if (collect_chain(q, desc_head, desc_table, chain) != ReqOutcome::Ok || chain.empty()) {
      fatal_error = true;
      break;
    }

    wr_segs.clear();
    uint64_t wr_total = 0;
    bool bad_rx = false;
    for (const auto &d : chain) {
      if (!(d.flags & VIRTQ_DESC_F_WRITE)) {
        bad_rx = true;
        break;
      }
      if (d.len > 0) {
        if (d.len > 65536U || wr_total > 65536U - d.len) {
          bad_rx = true;
          break;
        }
        push_coalesced_seg(wr_segs, d.addr, d.len);
        wr_total += d.len;
      }
    }
    if (bad_rx || wr_total < VIRTIO_NET_HDR_LEN) {
      fatal_error = true;
      break;
    }

    const size_t total_len = VIRTIO_NET_HDR_LEN + frame.size();
    if (wr_total < total_len) {
      rx_pending_.pop_front();
      rx_drops_++;
      continue;
    }

    std::vector<uint8_t> pkt(total_len, 0); // 12-byte zeroed virtio_net_hdr_v1 + frame
    std::memcpy(pkt.data() + VIRTIO_NET_HDR_LEN, frame.data(), frame.size());
    if (!stream_write_dma(wr_segs, 0, pkt.data(), pkt.size())) {
      fatal_error = true;
      break;
    }
    if (!publish_used_elem(q, desc_head, uint32_t(pkt.size()))) {
      fatal_error = true;
      break;
    }

    rx_packets_++;
    rx_bytes_ += frame.size();
    if (verbose_) {
      std::fprintf(stderr, "[uvhs_virtiod] net RX #%llu len=%zu ethertype=0x%04x\n",
                   (unsigned long long)rx_packets_, frame.size(), rd_be16(frame.data() + 12));
    }
    rx_pending_.pop_front();
    delivered_any = true;
    avail_left--;
    batch++;
  }

  if (avail_left == 0 && !rx_pending_.empty()) {
    rx_ring_hint_nonempty_ = false;
    last_rx_empty_check_ = std::chrono::steady_clock::now();
  }

  if (fatal_error) {
    status_ |= VIRTIO_STATUS_DEVICE_NEEDS_RESET;
    interrupt_status_ |= 2U;
  }
  if (delivered_any) {
    interrupt_status_ |= 1U;
  }
  if (delivered_any || fatal_error) {
    if (!gbus_.csr_write32(CSR_VIO_IRQ_SET, 1U << slot_)) {
      return QueueProcessResult::TransportError;
    }
    irq_set_written = true;
  }
  return fatal_error ? QueueProcessResult::DeviceNeedsReset : QueueProcessResult::Ok;
}

void VirtioNetDevice::log_summary() const {
  std::fprintf(stderr,
               "net[slot=%u]: tx=%llu pkts (%llu B) rx=%llu pkts (%llu B) "
               "tx_drops=%llu rx_drops=%llu",
               slot_,
               (unsigned long long)tx_packets_,
               (unsigned long long)tx_bytes_,
               (unsigned long long)rx_packets_,
               (unsigned long long)rx_bytes_,
               (unsigned long long)tx_drops_,
               (unsigned long long)rx_drops_);
}

} // namespace uvhs_io
