#ifndef UVHS_GBUS_CLIENT_H_
#define UVHS_GBUS_CLIENT_H_

#include <cstddef>
#include <cstdint>
#include <mutex>
#include <string>
#include <vector>

namespace uvhs {

enum class GbusTransport {
  Direct, // Directly links vendor libuvgbus.so
  Broker, // Unix Domain Socket RPC to uvhs_gbusd
  Mock,   // Unix Domain Socket RPC to offline mock/Verilator GBus server
};

struct GbusEndpoint {
  uint8_t proto_inst = 0;
  uint8_t board      = 0;
  uint8_t fpga       = 0;
  uint8_t instance   = 0;
  uint8_t channel    = 0;
  uint8_t port       = 0;
};

struct GbusClientConfig {
  GbusTransport transport = GbusTransport::Broker;
  std::string   gbus_host = "127.0.0.1";        // Direct mode daemon host
  std::string   sock_path = "/tmp/uvhs-gbusd.sock"; // Broker / Mock socket path
  GbusEndpoint  endpoint;
};

// Thread-safe GBus client supporting direct libuvgbus.so, uvhs_gbusd broker,
// and offline Unix-socket mock transports. Reusable across vuartd and
// diagnostic CLI tools.
class GbusClient {
public:
  GbusClient();
  ~GbusClient();

  GbusClient(const GbusClient &) = delete;
  GbusClient &operator=(const GbusClient &) = delete;

  bool open(const GbusClientConfig &cfg, std::string *err = nullptr);
  void close();
  bool is_open() const;

  const GbusClientConfig &config() const { return cfg_; }

  bool ping();

  // Register CSR operations on default configured endpoint
  bool reg_read32(uint64_t offset, uint32_t &out_val);
  bool reg_write32(uint64_t offset, uint32_t val);
  bool reg_read_words(uint64_t offset, size_t count, std::vector<uint32_t> &out_words);
  bool reg_write_words(uint64_t offset, const std::vector<uint32_t> &words);

  // DMA operations on default configured endpoint
  bool dma_read(uint64_t offset, size_t size, std::vector<uint8_t> &out_bytes);
  bool dma_write(uint64_t offset, const uint8_t *data, size_t size);

  // Explicit endpoint overrides (used by uvhs_gbusd broker & multi-endpoint tools)
  bool reg_read_raw(const GbusEndpoint &ep, uint64_t offset, size_t word_count,
                    std::vector<uint8_t> &out_bytes);
  bool reg_write_raw(const GbusEndpoint &ep, uint64_t offset, size_t word_count,
                     const uint8_t *data, size_t len_bytes);
  bool dma_read_raw(const GbusEndpoint &ep, uint64_t offset, size_t size,
                    std::vector<uint8_t> &out_bytes);
  bool dma_write_raw(const GbusEndpoint &ep, uint64_t offset, const uint8_t *data,
                     size_t size);

  static bool parse_transport(const std::string &name, GbusTransport &out);

private:
  bool send_rpc(uint16_t op, const GbusEndpoint &ep, uint64_t offset,
                uint32_t count_or_size, const uint8_t *tx_payload, uint32_t tx_len,
                std::vector<uint8_t> *rx_payload);
  bool connect_unix_socket(const std::string &path, std::string *err);

  mutable std::mutex mu_;
  GbusClientConfig   cfg_;
  bool               opened_ = false;
  int                sock_fd_ = -1;
};

// Shared low-level socket I/O helpers (reused by uvhs_gbusd)
bool write_all_fd(int fd, const void *buf, size_t len);
bool read_all_fd(int fd, void *buf, size_t len);

} // namespace uvhs

#endif // UVHS_GBUS_CLIENT_H_
