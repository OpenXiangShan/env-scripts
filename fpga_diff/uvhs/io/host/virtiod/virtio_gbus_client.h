#ifndef UVHS_VIRTIO_GBUS_CLIENT_H_
#define UVHS_VIRTIO_GBUS_CLIENT_H_

#include "../common/gbus_client.h"

#include <cstddef>
#include <cstdint>
#include <mutex>
#include <string>
#include <vector>

namespace uvhs_io {

enum class TransportKind {
  Direct, // Direct link against UVHS libuvgbus.so
  Broker, // Unix Domain Socket to uvhs_gbusd
  Mock,   // Unix Domain Socket to Verilator/software simulator
};

enum class SwriteDrainResult {
  Idle,           // Confirmed hardware SWRITE engine is idle (BUSY==0)
  BusyTimeout,    // Poll budget exhausted while engine still BUSY
  TransportError, // Underlying GBus CSR read failed or client closed
};

struct GBusClientConfig {
  TransportKind transport = TransportKind::Direct;
  std::string gbus_host = "127.0.0.1";
  std::string socket_path = "/tmp/uvhs-gbusd.sock";
  uint8_t proto_instance = 0;
  uint8_t board = 0;
  uint8_t csr_fpga = 0;
  uint8_t csr_instance = 0;
  uint8_t dma_fpga = 0;
  uint8_t dma_instance = 1;
  uint8_t dma_channel = 0;
  uint8_t dma_port = 0;
  uint64_t dram_base = 0x80000000ULL;
  uint64_t dram_size = 2ULL * 1024ULL * 1024ULL * 1024ULL; // 2 GiB default
  uint64_t dma_base_offset = 0ULL; // Subtracted from GPA to form wire addr (0 for coherent)
  uint32_t swrite_poll_limit = 20000U;
};

class GBusClient {
public:
  GBusClient() = default;
  ~GBusClient();

  GBusClient(const GBusClient &) = delete;
  GBusClient &operator=(const GBusClient &) = delete;

  bool open(const GBusClientConfig &cfg);
  void close();

  void set_dma_base_offset(uint64_t offset) {
    std::lock_guard<std::mutex> lk(mu_);
    cfg_.dma_base_offset = offset;
  }
  // Probe CSR 0x5040 (VIO_DMA_WIN) to auto-detect 28-bit paged uvw_general_bus
  // M00 windowing (bit 31 == 1). Returns true on clean CSR read.
  bool probe_dma_win();
  void invalidate_dma_win() {
    std::lock_guard<std::mutex> lk(mu_);
    dma_win_valid_ = false;
    swrite_hw_idle_known_ = false;
  }
  bool dma_win_enabled() const { return dma_win_enabled_; }
  uint8_t dma_win_default() const { return dma_win_default_; }
  uint64_t dma_base_offset() const { return cfg_.dma_base_offset; }
  const GBusClientConfig &config() const { return cfg_; }

  uint64_t swrite_ops() const { return swrite_ops_; }
  uint64_t bulk_write_ops() const { return bulk_write_ops_; }
  uint64_t bulk_read_ops() const { return bulk_read_ops_; }

  // CSR access (32-bit little-endian words on U_UVHS_IO_GENERALBD)
  bool csr_read_words(uint64_t offset, size_t count, std::vector<uint32_t> &out);
  bool csr_read32(uint64_t offset, uint32_t &out);
  bool csr_write_words(uint64_t offset, const uint32_t *words, size_t count);
  bool csr_write32(uint64_t offset, uint32_t value);

  // Atomic single-beat byte-masked 64-bit coherent write via VIO_SWRITE_* CSRs
  // (0x5030..0x503C). Never performs read-modify-write.
  // Drain/confirm hardware SWRITE engine is idle (used on device reset & quarantine recovery).
  SwriteDrainResult drain_swrite();

  // Guest-physical-address DMA with strict bounds checking:
  // - Reads use 32-byte-aligned bounce buffer when unaligned.
  // - Writes NEVER perform 32-byte RMW: unaligned head/tail or sub-32B writes
  //   use atomic byte-masked 64-bit coherent CSR writes (0x5030..0x503C), while
  //   32-byte-aligned bulk slices use gbus_dma_write.
  bool dma_read_gpa(uint64_t gpa, void *dst, size_t len);
  bool dma_write_gpa(uint64_t gpa, const void *src, size_t len);

private:
  bool csr_read_words_locked(uint64_t offset, size_t count, std::vector<uint32_t> &out);
  bool csr_read32_locked(uint64_t offset, uint32_t &out);
  bool csr_write_words_locked(uint64_t offset, const uint32_t *words, size_t count);
  bool csr_write32_locked(uint64_t offset, uint32_t value);
  SwriteDrainResult wait_swrite_idle_locked(uint32_t *ctrl_out = nullptr);
  bool select_dma_win_locked(uint8_t want_win);
  bool raw_dma_swrite64_locked(uint64_t wire_addr_aligned8, uint64_t data, uint8_t wstrb);
  bool raw_dma_read_aligned(uint64_t wire_addr, uint8_t *dst, size_t len);
  bool raw_dma_write_aligned(uint64_t wire_addr, const uint8_t *src, size_t len);
  uvhs::GbusEndpoint csr_endpoint() const;
  uvhs::GbusEndpoint dma_endpoint() const;

  uvhs::GbusClient gbus_;
  std::mutex mu_;
  GBusClientConfig cfg_{};
  bool opened_ = false;
  uint64_t swrite_ops_ = 0;
  uint64_t bulk_write_ops_ = 0;
  uint64_t bulk_read_ops_ = 0;
  uint8_t swrite_seq_ = 0;
  bool swrite_quarantined_ = false;
  bool swrite_hw_idle_known_ = false;
  bool dma_win_enabled_ = false;
  bool dma_win_valid_ = false;
  uint8_t dma_win_default_ = 0x08;
  uint8_t dma_win_cur_ = 0x08;
};

} // namespace uvhs_io

#endif // UVHS_VIRTIO_GBUS_CLIENT_H_
