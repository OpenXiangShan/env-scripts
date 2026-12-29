// VirtIO 1.1 MMIO v2 Network Device (DeviceID = 1) + Host Backends:
//   - user           : Rootless user-mode NAT via libslirp (when UVHS_HAVE_LIBSLIRP=1)
//   - sock:<path>    : Framed L2 Unix domain socket ([uint32_t le_len][eth_frame])
//   - tap:<ifname>   : Linux /dev/net/tun TAP interface (IFF_TAP | IFF_NO_PI)

#ifndef UVHS_VIRTIO_NET_H_
#define UVHS_VIRTIO_NET_H_

#include "virtio_common.h"

#include <array>
#include <chrono>
#include <cstdint>
#include <deque>
#include <memory>
#include <string>
#include <vector>

namespace uvhs_io {

// VirtIO 1.1 §5.1 network constants (cannot include <linux/virtio_net.h> in C++
// because its virtio_net_ctrl_hdr uses the C++ keyword `class` as a field name).
constexpr uint32_t VIRTIO_NET_F_MAC    = 5U;
constexpr uint32_t VIRTIO_NET_F_STATUS = 16U;
constexpr uint16_t VIRTIO_NET_S_LINK_UP = 1U;
constexpr size_t   VIRTIO_NET_HDR_LEN  = 12U; // virtio_net_hdr_v1 (modern 1.0+)

constexpr size_t ETH_HDR_LEN       = 14U;
constexpr size_t ETH_MAX_FRAME_LEN = 1522U; // 1514 + 802.1Q/double tag headroom

struct NetBackendConfig {
  std::string spec; // "user", "sock:<path>", "tap:<ifname>"
  std::array<uint8_t, 6> guest_mac{0x52, 0x54, 0x00, 0x12, 0x34, 0x56};
  uint32_t guest_ip_host_order = 0x0A00020FU; // 10.0.2.15
  uint32_t gw_ip_host_order    = 0x0A000202U; // 10.0.2.2
  bool verbose = false;
};

class VirtioNetBackend {
public:
  virtual ~VirtioNetBackend() = default;
  virtual bool open(std::string *err) = 0;
  virtual void close() = 0;
  virtual bool send_frame(const uint8_t *frame, size_t len) = 0;
  // Non-blocking receive: returns 1 if a frame was retrieved, 0 if none ready, -1 on fatal error.
  virtual int recv_frame(std::vector<uint8_t> &frame_out) = 0;
  // Advance internal timers / poll host sockets.
  virtual void tick() {}
  // Reset ephemeral guest-scoped flows/queues on VirtIO device or CPU reset.
  virtual void reset() {}
  // Carrier/link state reported in VirtIO-Net config status (VIRTIO_NET_S_LINK_UP).
  virtual bool link_up() const { return true; }
  virtual std::string describe() const = 0;
};

// Factory supporting "user", "sock:<path>", and "tap:<ifname>".
std::unique_ptr<VirtioNetBackend> create_net_backend(const NetBackendConfig &cfg, std::string *err);

bool parse_mac_addr(const std::string &str, std::array<uint8_t, 6> &out);
bool parse_ipv4_addr(const std::string &str, uint32_t &out_host_order);

class VirtioNetDevice final : public VirtioMmioDevice {
public:
  VirtioNetDevice(GBusClient &gbus, std::unique_ptr<VirtioNetBackend> backend,
                  const std::array<uint8_t, 6> &mac, uint32_t slot, bool verbose);

  bool poll_async(bool &did_work, bool &irq_set_written) override;
  void log_summary() const override;

protected:
  uint32_t device_id() const override { return VIRTIO_ID_NET; }
  uint32_t offered_features_lo() const override {
    return (1U << VIRTIO_NET_F_MAC) | (1U << VIRTIO_NET_F_STATUS);
  }
  uint32_t read_config32(uint32_t cfg_off) const override;
  void on_device_reset() override;
  void on_queue_reset(uint32_t qidx) override;
  QueueProcessResult on_queue_notify(uint32_t qidx, bool &irq_set_written) override;

private:
  void pull_backend_rx();
  bool sync_link_status(bool &irq_set_written);
  QueueProcessResult process_tx_queue(bool &irq_set_written);
  QueueProcessResult drain_rx_queue(bool &delivered_any, bool &irq_set_written);

  std::unique_ptr<VirtioNetBackend> backend_;
  std::array<uint8_t, 6> mac_;
  bool link_up_ = true;
  std::deque<std::vector<uint8_t>> rx_pending_;
  bool rx_ring_hint_nonempty_ = true;
  std::chrono::steady_clock::time_point last_rx_empty_check_{};

  uint64_t tx_packets_ = 0;
  uint64_t tx_bytes_   = 0;
  uint64_t rx_packets_ = 0;
  uint64_t rx_bytes_   = 0;
  uint64_t tx_drops_   = 0;
  uint64_t rx_drops_   = 0;
};

} // namespace uvhs_io

#endif // UVHS_VIRTIO_NET_H_
