#include "gbus_client.h"
#include "gbus_rpc_proto.h"

#ifdef UVHS_HAVE_LIBUVGBUS
#include "uvaps_gbus_runtime.h"
#endif

#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstring>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

namespace uvhs {

namespace {
#ifdef UVHS_HAVE_LIBUVGBUS
std::mutex g_direct_sdk_mu;
int g_direct_sdk_refcnt = 0;
std::string g_direct_sdk_host;
#endif
} // namespace

bool write_all_fd(int fd, const void *buf, size_t len) {
  const uint8_t *p = static_cast<const uint8_t *>(buf);
  size_t sent = 0;
  while (sent < len) {
    ssize_t n = ::send(fd, p + sent, len - sent, MSG_NOSIGNAL);
    if (n < 0) {
      if (errno == EINTR) continue;
      return false;
    }
    if (n == 0) return false;
    sent += static_cast<size_t>(n);
  }
  return true;
}

bool read_all_fd(int fd, void *buf, size_t len) {
  uint8_t *p = static_cast<uint8_t *>(buf);
  size_t got = 0;
  while (got < len) {
    ssize_t n = ::recv(fd, p + got, len - got, 0);
    if (n < 0) {
      if (errno == EINTR) continue;
      return false;
    }
    if (n == 0) return false;
    got += static_cast<size_t>(n);
  }
  return true;
}

bool GbusClient::parse_transport(const std::string &name, GbusTransport &out) {
  if (name == "direct") {
    out = GbusTransport::Direct;
    return true;
  }
  if (name == "broker") {
    out = GbusTransport::Broker;
    return true;
  }
  if (name == "mock") {
    out = GbusTransport::Mock;
    return true;
  }
  return false;
}

GbusClient::GbusClient() = default;

GbusClient::~GbusClient() {
  close();
}

bool GbusClient::connect_unix_socket(const std::string &path, std::string *err) {
  if (path.empty() || path.size() >= sizeof(sockaddr_un::sun_path)) {
    if (err) *err = "invalid unix socket path: " + path;
    return false;
  }
  int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) {
    if (err) *err = std::string("socket(AF_UNIX) failed: ") + std::strerror(errno);
    return false;
  }
  struct sockaddr_un addr {};
  addr.sun_family = AF_UNIX;
  std::memcpy(addr.sun_path, path.c_str(), path.size() + 1);
  if (::connect(fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) != 0) {
    if (err) *err = "connect(" + path + ") failed: " + std::strerror(errno);
    ::close(fd);
    return false;
  }
  sock_fd_ = fd;
  return true;
}

bool GbusClient::open(const GbusClientConfig &cfg, std::string *err) {
  std::lock_guard<std::mutex> lk(mu_);
  if (opened_) {
    if (err) *err = "client already open";
    return false;
  }
  cfg_ = cfg;

  if (cfg_.transport == GbusTransport::Direct) {
#ifdef UVHS_HAVE_LIBUVGBUS
    std::lock_guard<std::mutex> sdk_lk(g_direct_sdk_mu);
    if (g_direct_sdk_refcnt == 0) {
      // Hejian's libuvgbus.so installs its own SIGTERM/SIGINT handler inside
      // gbus_initialize() that throws std::system_error (EDEADLK) when a daemon
      // receives SIGTERM. Save and restore the caller's signal dispositions.
      struct sigaction old_sigint {}, old_sigterm {}, old_sigpipe {};
      const bool have_int  = (::sigaction(SIGINT, nullptr, &old_sigint) == 0);
      const bool have_term = (::sigaction(SIGTERM, nullptr, &old_sigterm) == 0);
      const bool have_pipe = (::sigaction(SIGPIPE, nullptr, &old_sigpipe) == 0);
      const bool init_ok   = gbus_initialize(cfg_.gbus_host.c_str());
      if (have_int)  ::sigaction(SIGINT, &old_sigint, nullptr);
      if (have_term) ::sigaction(SIGTERM, &old_sigterm, nullptr);
      if (have_pipe) ::sigaction(SIGPIPE, &old_sigpipe, nullptr);
      if (!init_ok) {
        if (err) *err = "gbus_initialize(" + cfg_.gbus_host + ") failed";
        return false;
      }
      g_direct_sdk_host = cfg_.gbus_host;
    } else if (g_direct_sdk_host != cfg_.gbus_host) {
      if (err) *err = "gbus_initialize already bound to host " + g_direct_sdk_host;
      return false;
    }
    ++g_direct_sdk_refcnt;
    opened_ = true;
    return true;
#else
    if (err) *err = "binary built without libuvgbus.so (use --transport broker or mock, or rebuild with UVHS_HAVE_LIBUVGBUS=1)";
    return false;
#endif
  }

  if (!connect_unix_socket(cfg_.sock_path, err)) {
    return false;
  }
  opened_ = true;
  return true;
}

void GbusClient::close() {
  std::lock_guard<std::mutex> lk(mu_);
  if (!opened_) return;
  if (cfg_.transport == GbusTransport::Direct) {
#ifdef UVHS_HAVE_LIBUVGBUS
    std::lock_guard<std::mutex> sdk_lk(g_direct_sdk_mu);
    if (g_direct_sdk_refcnt > 0) {
      --g_direct_sdk_refcnt;
      if (g_direct_sdk_refcnt == 0) {
        gbus_finalize();
        g_direct_sdk_host.clear();
      }
    }
#endif
  } else if (sock_fd_ >= 0) {
    ::close(sock_fd_);
    sock_fd_ = -1;
  }
  opened_ = false;
}

bool GbusClient::is_open() const {
  std::lock_guard<std::mutex> lk(mu_);
  return opened_;
}

bool GbusClient::send_rpc(uint16_t op, const GbusEndpoint &ep, uint64_t offset,
                          uint32_t count_or_size, const uint8_t *tx_payload, uint32_t tx_len,
                          std::vector<uint8_t> *rx_payload) {
  if (sock_fd_ < 0) return false;
  auto drop_conn = [&]() {
    if (sock_fd_ >= 0) {
      ::close(sock_fd_);
      sock_fd_ = -1;
    }
    opened_ = false;
  };

  GbusRpcReqHeader req {};
  req.magic         = GBUS_RPC_REQ_MAGIC;
  req.op            = op;
  req.flags         = 0;
  req.proto_inst    = ep.proto_inst;
  req.board         = ep.board;
  req.fpga          = ep.fpga;
  req.instance      = ep.instance;
  req.channel       = ep.channel;
  req.port          = ep.port;
  req.reserved      = 0;
  req.offset        = offset;
  req.count_or_size = count_or_size;
  req.payload_len   = tx_len;

  if (!write_all_fd(sock_fd_, &req, sizeof(req))) {
    drop_conn();
    return false;
  }
  if (tx_len > 0 && tx_payload != nullptr) {
    if (!write_all_fd(sock_fd_, tx_payload, tx_len)) {
      drop_conn();
      return false;
    }
  }

  GbusRpcRspHeader rsp {};
  if (!read_all_fd(sock_fd_, &rsp, sizeof(rsp))) {
    drop_conn();
    return false;
  }
  if (rsp.magic != GBUS_RPC_RSP_MAGIC || rsp.payload_len > GBUS_RPC_MAX_PAYLOAD) {
    // Stream framing is desynchronized: close socket so it is never reused.
    drop_conn();
    return false;
  }
  if (rsp.payload_len > 0) {
    std::vector<uint8_t> tmp(rsp.payload_len);
    if (!read_all_fd(sock_fd_, tmp.data(), tmp.size())) {
      drop_conn();
      return false;
    }
    if (rx_payload) {
      *rx_payload = std::move(tmp);
    }
  } else if (rx_payload) {
    rx_payload->clear();
  }
  return rsp.status == GBUS_STATUS_OK;
}

bool GbusClient::ping() {
  std::lock_guard<std::mutex> lk(mu_);
  if (!opened_) return false;
  if (cfg_.transport == GbusTransport::Direct) return true;
  return send_rpc(GBUS_OP_PING, cfg_.endpoint, 0, 0, nullptr, 0, nullptr);
}

bool GbusClient::reg_read_raw(const GbusEndpoint &ep, uint64_t offset, size_t word_count,
                              std::vector<uint8_t> &out_bytes) {
  if (word_count == 0) {
    out_bytes.clear();
    return true;
  }
  std::lock_guard<std::mutex> lk(mu_);
  if (!opened_) return false;

  if (cfg_.transport == GbusTransport::Direct) {
#ifdef UVHS_HAVE_LIBUVGBUS
    std::lock_guard<std::mutex> sdk_lk(g_direct_sdk_mu);
    out_bytes.clear();
    const int rc = gbus_read(ep.proto_inst, ep.board, ep.fpga, ep.instance,
                             offset, word_count, out_bytes);
    return (rc == 1) && (out_bytes.size() == word_count * 4);
#else
    return false;
#endif
  }

  if (!send_rpc(GBUS_OP_REG_READ, ep, offset, static_cast<uint32_t>(word_count),
                nullptr, 0, &out_bytes)) {
    return false;
  }
  return out_bytes.size() == word_count * 4;
}

bool GbusClient::reg_write_raw(const GbusEndpoint &ep, uint64_t offset, size_t word_count,
                               const uint8_t *data, size_t len_bytes) {
  if (word_count == 0) return true;
  if (data == nullptr || len_bytes != word_count * 4) return false;
  std::lock_guard<std::mutex> lk(mu_);
  if (!opened_) return false;

  if (cfg_.transport == GbusTransport::Direct) {
#ifdef UVHS_HAVE_LIBUVGBUS
    std::lock_guard<std::mutex> sdk_lk(g_direct_sdk_mu);
    std::vector<uint8_t> buf(data, data + len_bytes);
    const int rc = gbus_write(ep.proto_inst, ep.board, ep.fpga, ep.instance,
                              offset, word_count, buf);
    return rc == 1;
#else
    return false;
#endif
  }

  return send_rpc(GBUS_OP_REG_WRITE, ep, offset, static_cast<uint32_t>(word_count),
                  data, static_cast<uint32_t>(len_bytes), nullptr);
}

bool GbusClient::dma_read_raw(const GbusEndpoint &ep, uint64_t offset, size_t size,
                              std::vector<uint8_t> &out_bytes) {
  if (size == 0) {
    out_bytes.clear();
    return true;
  }
  std::lock_guard<std::mutex> lk(mu_);
  if (!opened_) return false;

  if (cfg_.transport == GbusTransport::Direct) {
#ifdef UVHS_HAVE_LIBUVGBUS
    std::lock_guard<std::mutex> sdk_lk(g_direct_sdk_mu);
    out_bytes.clear();
    const int rc = gbus_dma_read(ep.proto_inst, ep.board, ep.fpga, ep.instance,
                                 offset, size, ep.channel, ep.port, out_bytes);
    return (rc == 1) && (out_bytes.size() == size);
#else
    return false;
#endif
  }

  if (!send_rpc(GBUS_OP_DMA_READ, ep, offset, static_cast<uint32_t>(size),
                nullptr, 0, &out_bytes)) {
    return false;
  }
  return out_bytes.size() == size;
}

bool GbusClient::dma_write_raw(const GbusEndpoint &ep, uint64_t offset, const uint8_t *data,
                               size_t size) {
  if (size == 0) return true;
  if (data == nullptr) return false;
  std::lock_guard<std::mutex> lk(mu_);
  if (!opened_) return false;

  if (cfg_.transport == GbusTransport::Direct) {
#ifdef UVHS_HAVE_LIBUVGBUS
    std::lock_guard<std::mutex> sdk_lk(g_direct_sdk_mu);
    std::vector<uint8_t> buf(data, data + size);
    const int rc = gbus_dma_write(ep.proto_inst, ep.board, ep.fpga, ep.instance,
                                  offset, size, ep.channel, ep.port, buf);
    return rc == 1;
#else
    return false;
#endif
  }

  return send_rpc(GBUS_OP_DMA_WRITE, ep, offset, static_cast<uint32_t>(size),
                  data, static_cast<uint32_t>(size), nullptr);
}

bool GbusClient::reg_read32(uint64_t offset, uint32_t &out_val) {
  std::vector<uint8_t> raw;
  if (!reg_read_raw(cfg_.endpoint, offset, 1, raw) || raw.size() != 4) return false;
  out_val = load_le32(raw.data());
  return true;
}

bool GbusClient::reg_write32(uint64_t offset, uint32_t val) {
  uint8_t raw[4];
  store_le32(raw, val);
  return reg_write_raw(cfg_.endpoint, offset, 1, raw, sizeof(raw));
}

bool GbusClient::reg_read_words(uint64_t offset, size_t count, std::vector<uint32_t> &out_words) {
  std::vector<uint8_t> raw;
  if (!reg_read_raw(cfg_.endpoint, offset, count, raw) || raw.size() != count * 4) return false;
  out_words.resize(count);
  for (size_t i = 0; i < count; ++i) {
    out_words[i] = load_le32(raw.data() + i * 4);
  }
  return true;
}

bool GbusClient::reg_write_words(uint64_t offset, const std::vector<uint32_t> &words) {
  std::vector<uint8_t> raw(words.size() * 4);
  for (size_t i = 0; i < words.size(); ++i) {
    store_le32(raw.data() + i * 4, words[i]);
  }
  return reg_write_raw(cfg_.endpoint, offset, words.size(), raw.data(), raw.size());
}

bool GbusClient::dma_read(uint64_t offset, size_t size, std::vector<uint8_t> &out_bytes) {
  return dma_read_raw(cfg_.endpoint, offset, size, out_bytes);
}

bool GbusClient::dma_write(uint64_t offset, const uint8_t *data, size_t size) {
  return dma_write_raw(cfg_.endpoint, offset, data, size);
}

} // namespace uvhs
