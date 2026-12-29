// UVHS Multi-Slot VirtIO-MMIO v2 Device Daemon (uvhs_virtiod)
//
// Hosts up to 6 VirtIO 1.1 MMIO v2 slots (0x310A_0000..0x310A_5000, BOOM PLIC
// IRQs 3..8) over the shared U_UVHS_IO_GENERALBD CSR proxy (0x5000..0x5040)
// and coherent U_UVHS_VIRTIO_GBUS DMA bridge:
//   - Slot 0 (default): VirtIO-BLK (--image <disk.img>)
//   - Slot 1 (default): VirtIO-NET (--net user|sock:<path>|tap:<ifname>)
//
// Supports 3 transports via GBusClient:
//   - direct : links UVHS libuvgbus.so directly
//   - broker : connects via Unix socket to uvhs_gbusd
//   - mock   : connects via Unix socket to Verilator tb_virtio

#include "virtio_blk.h"
#include "virtio_common.h"
#include "virtio_net.h"

#include <array>
#include <chrono>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

using namespace uvhs_io;

namespace {

volatile sig_atomic_t g_stop = 0;
void on_signal(int) { g_stop = 1; }

struct Options {
  GBusClientConfig client;
  // Block device options (Slot 0 by default)
  std::string image_path;
  bool readonly = false;
  uint32_t blk_slot = 0;
  // Network device options (Slot 1 by default)
  NetBackendConfig net_cfg;
  uint32_t net_slot = 1;
  // Common options
  bool verbose = false;
  uint32_t idle_us = 200;
  bool reset_on_start = true;
};

void print_usage(const char *prog) {
  std::fprintf(stderr,
               "Usage: %s [--image <disk.img>] [--net user|sock:<path>|tap:<ifname>] [options]\n"
               "At least one of --image or --net must be specified.\n"
               "Options:\n"
               "  --transport direct|broker|mock  Transport backend (default: direct)\n"
               "  --gbus-host <host>              UVHS runtime daemon host (default: 127.0.0.1)\n"
               "  --sock <path>                   Unix socket for broker/mock (default: /tmp/uvhs-gbusd.sock)\n"
               "  --board <N>                     UVHS board index (default: 0)\n"
               "  --fpga <N>                      Set both CSR & DMA FPGA index (default: 0)\n"
               "  --csr-fpga <N>                  CSR generalBD FPGA index (default: 0)\n"
               "  --csr-instance <N>              CSR generalBD instance index (default: 0)\n"
               "  --dma-fpga <N>                  VirtIO generalBus DMA FPGA index (default: 0)\n"
               "  --dma-instance <N>              VirtIO generalBus DMA instance index (default: 1)\n"
               "  --dram-base <hex>               Guest DRAM base GPA (default: 0x80000000)\n"
               "  --dram-size <bytes>             Guest DRAM size bytes (default: 2147483648)\n"
               "  --swrite-poll-limit <N>         Poll iterations for VIO_SWRITE (default: 20000)\n"
               "  --image <disk.img>              Attach VirtIO-BLK disk image\n"
               "  --slot <0..5>                   VirtIO-BLK MMIO slot (default: 0)\n"
               "  --readonly                      Expose VirtIO-BLK disk as read-only\n"
               "  --net <spec>                    Attach VirtIO-NET (user | sock:<path> | tap:<if>)\n"
               "  --net-slot <0..5>               VirtIO-NET MMIO slot (default: 1)\n"
               "  --net-mac <aa:bb:cc:dd:ee:ff>   VirtIO-NET guest MAC (default: 52:54:00:12:34:56)\n"
               "  --net-guest-ip <a.b.c.d>        User-mode guest IPv4 (default: 10.0.2.15)\n"
               "  --net-gw-ip <a.b.c.d>           User-mode gateway IPv4 (default: 10.0.2.2)\n"
               "  --no-reset                      Skip VIO_CTRL soft_reset on startup\n"
               "  --idle-us <N>                   Deep-idle poll sleep in us (default: 200)\n"
               "  --verbose                       Log every block/network request\n",
               prog);
}

bool parse_args(int argc, char **argv, Options &opt) {
  for (int i = 1; i < argc; ++i) {
    std::string arg = argv[i];
    auto need_val = [&](const char *flag) -> const char * {
      if (i + 1 >= argc) {
        std::fprintf(stderr, "ERROR: %s requires an argument\n", flag);
        return nullptr;
      }
      return argv[++i];
    };
    if (arg == "--image") {
      const char *v = need_val("--image");
      if (!v) return false;
      opt.image_path = v;
    } else if (arg == "--net") {
      const char *v = need_val("--net");
      if (!v) return false;
      opt.net_cfg.spec = v;
    } else if (arg == "--net-slot") {
      const char *v = need_val("--net-slot");
      if (!v) return false;
      opt.net_slot = uint32_t(std::strtoul(v, nullptr, 0));
      if (opt.net_slot >= MAX_VIRTIO_SLOTS) {
        std::fprintf(stderr, "ERROR: --net-slot must be 0..%u\n", MAX_VIRTIO_SLOTS - 1U);
        return false;
      }
    } else if (arg == "--net-mac") {
      const char *v = need_val("--net-mac");
      if (!v || !parse_mac_addr(v, opt.net_cfg.guest_mac)) {
        std::fprintf(stderr, "ERROR: invalid --net-mac (expected aa:bb:cc:dd:ee:ff)\n");
        return false;
      }
    } else if (arg == "--net-guest-ip") {
      const char *v = need_val("--net-guest-ip");
      if (!v || !parse_ipv4_addr(v, opt.net_cfg.guest_ip_host_order)) {
        std::fprintf(stderr, "ERROR: invalid --net-guest-ip\n");
        return false;
      }
    } else if (arg == "--net-gw-ip") {
      const char *v = need_val("--net-gw-ip");
      if (!v || !parse_ipv4_addr(v, opt.net_cfg.gw_ip_host_order)) {
        std::fprintf(stderr, "ERROR: invalid --net-gw-ip\n");
        return false;
      }
    } else if (arg == "--transport") {
      const char *v = need_val("--transport");
      if (!v) return false;
      std::string s(v);
      if (s == "direct") opt.client.transport = TransportKind::Direct;
      else if (s == "broker") opt.client.transport = TransportKind::Broker;
      else if (s == "mock") opt.client.transport = TransportKind::Mock;
      else { std::fprintf(stderr, "ERROR: unknown transport: %s\n", v); return false; }
    } else if (arg == "--gbus-host") {
      const char *v = need_val("--gbus-host");
      if (!v) return false;
      opt.client.gbus_host = v;
    } else if (arg == "--sock") {
      const char *v = need_val("--sock");
      if (!v) return false;
      opt.client.socket_path = v;
    } else if (arg == "--board") {
      const char *v = need_val("--board");
      if (!v) return false;
      opt.client.board = uint8_t(std::strtoul(v, nullptr, 0));
    } else if (arg == "--fpga") {
      const char *v = need_val("--fpga");
      if (!v) return false;
      uint8_t f = uint8_t(std::strtoul(v, nullptr, 0));
      opt.client.csr_fpga = f;
      opt.client.dma_fpga = f;
    } else if (arg == "--csr-fpga") {
      const char *v = need_val("--csr-fpga");
      if (!v) return false;
      opt.client.csr_fpga = uint8_t(std::strtoul(v, nullptr, 0));
    } else if (arg == "--csr-instance") {
      const char *v = need_val("--csr-instance");
      if (!v) return false;
      opt.client.csr_instance = uint8_t(std::strtoul(v, nullptr, 0));
    } else if (arg == "--dma-fpga") {
      const char *v = need_val("--dma-fpga");
      if (!v) return false;
      opt.client.dma_fpga = uint8_t(std::strtoul(v, nullptr, 0));
    } else if (arg == "--dma-instance") {
      const char *v = need_val("--dma-instance");
      if (!v) return false;
      opt.client.dma_instance = uint8_t(std::strtoul(v, nullptr, 0));
    } else if (arg == "--dram-base") {
      const char *v = need_val("--dram-base");
      if (!v) return false;
      opt.client.dram_base = std::strtoull(v, nullptr, 0);
    } else if (arg == "--dram-size") {
      const char *v = need_val("--dram-size");
      if (!v) return false;
      opt.client.dram_size = std::strtoull(v, nullptr, 0);
    } else if (arg == "--swrite-poll-limit") {
      const char *v = need_val("--swrite-poll-limit");
      if (!v) return false;
      opt.client.swrite_poll_limit = uint32_t(std::strtoul(v, nullptr, 0));
    } else if (arg == "--slot") {
      const char *v = need_val("--slot");
      if (!v) return false;
      opt.blk_slot = uint32_t(std::strtoul(v, nullptr, 0));
      if (opt.blk_slot >= MAX_VIRTIO_SLOTS) {
        std::fprintf(stderr, "ERROR: --slot must be 0..%u\n", MAX_VIRTIO_SLOTS - 1U);
        return false;
      }
    } else if (arg == "--idle-us") {
      const char *v = need_val("--idle-us");
      if (!v) return false;
      opt.idle_us = uint32_t(std::strtoul(v, nullptr, 0));
    } else if (arg == "--readonly") {
      opt.readonly = true;
    } else if (arg == "--no-reset") {
      opt.reset_on_start = false;
    } else if (arg == "--verbose") {
      opt.verbose = true;
    } else if (arg == "--help" || arg == "-h") {
      print_usage(argv[0]);
      std::exit(0);
    } else {
      std::fprintf(stderr, "ERROR: unknown argument: %s\n", arg.c_str());
      return false;
    }
  }
  if (opt.image_path.empty() && opt.net_cfg.spec.empty()) {
    std::fprintf(stderr, "ERROR: at least one of --image or --net is required\n");
    return false;
  }
  if (!opt.image_path.empty() && !opt.net_cfg.spec.empty() && opt.blk_slot == opt.net_slot) {
    std::fprintf(stderr, "ERROR: --slot (%u) and --net-slot (%u) must differ\n",
                 opt.blk_slot, opt.net_slot);
    return false;
  }
  constexpr uint64_t kMaxDmaWireBytes = 0x100000000ULL; // 4 GiB (32-bit VIO_SWRITE / 4-bit VIO_DMA_WIN)
  if (opt.client.dram_size == 0 ||
      opt.client.dram_size > kMaxDmaWireBytes ||
      opt.client.dram_base > UINT64_MAX - opt.client.dram_size) {
    std::fprintf(stderr,
                 "ERROR: --dram-base=0x%llx --dram-size=0x%llx is invalid or exceeds the 4 GiB 32-bit VirtIO DMA limit\n",
                 (unsigned long long)opt.client.dram_base,
                 (unsigned long long)opt.client.dram_size);
    return false;
  }
  opt.net_cfg.verbose = opt.verbose;
  return true;
}

bool commit_empty_slot(GBusClient &gbus, uint16_t seq, bool is_write, uint32_t reg_off) {
  if (!is_write) {
    // VirtIO 1.1 §4.2.2.2 placeholder header: valid Magic+Version with DeviceID=0
    // so multi-slot DTS entries without an attached backend probe cleanly.
    uint32_t rdata = 0U;
    if (reg_off == VMMIO_MAGIC_VALUE) rdata = VIRTIO_MMIO_MAGIC;
    else if (reg_off == VMMIO_VERSION) rdata = 2U;
    const uint32_t words[2] = {rdata, (uint32_t(seq) << 16) | 1U};
    return gbus.csr_write_words(CSR_VIO_RESP_RDATA, words, 2);
  }
  return gbus.csr_write32(CSR_VIO_RESP_COMMIT, (uint32_t(seq) << 16) | 1U);
}

} // namespace

int main(int argc, char **argv) {
  std::signal(SIGINT, on_signal);
  std::signal(SIGTERM, on_signal);
  std::signal(SIGPIPE, SIG_IGN);

  Options opt;
  if (!parse_args(argc, argv, opt)) {
    print_usage(argv[0]);
    return 2;
  }

  int img_fd = -1;
  uint64_t img_bytes = 0;
  if (!opt.image_path.empty()) {
    int flags = opt.readonly ? O_RDONLY : O_RDWR;
    img_fd = ::open(opt.image_path.c_str(), flags);
    if (img_fd < 0) {
      std::fprintf(stderr, "[uvhs_virtiod] failed to open image %s: %s\n",
                   opt.image_path.c_str(), std::strerror(errno));
      return 1;
    }
    struct stat st {};
    if (::fstat(img_fd, &st) != 0 || st.st_size < off_t(BLK_SECTOR_SZ)) {
      std::fprintf(stderr, "[uvhs_virtiod] invalid disk image size for %s\n", opt.image_path.c_str());
      ::close(img_fd);
      return 1;
    }
    img_bytes = uint64_t(st.st_size) & ~uint64_t(BLK_SECTOR_SZ - 1);
  }

  std::unique_ptr<VirtioNetBackend> net_backend;
  if (!opt.net_cfg.spec.empty()) {
    std::string err;
    net_backend = create_net_backend(opt.net_cfg, &err);
    if (!net_backend) {
      std::fprintf(stderr, "[uvhs_virtiod] failed to initialize --net %s: %s\n",
                   opt.net_cfg.spec.c_str(), err.c_str());
      if (img_fd >= 0) ::close(img_fd);
      return 1;
    }
  }

  GBusClient gbus;
  if (!gbus.open(opt.client)) {
    if (img_fd >= 0) ::close(img_fd);
    return 1;
  }

  auto cleanup_early = [&]() {
    gbus.close();
    if (img_fd >= 0) ::close(img_fd);
  };

  // Probe shared U_UVHS_IO_GENERALBD discovery registers
  uint32_t magic = 0, caps = 0, hb1 = 0, hb2 = 0, dma_base = 0;
  if (!gbus.csr_read32(CSR_IO_MAGIC, magic) ||
      !gbus.csr_read32(CSR_IO_CAPS, caps) ||
      !gbus.csr_read32(CSR_IO_HEARTBEAT, hb1) ||
      !gbus.csr_read32(CSR_IO_HEARTBEAT, hb2) ||
      !gbus.csr_read32(CSR_VIO_DMA_BASE, dma_base)) {
    std::fprintf(stderr, "[uvhs_virtiod] failed to probe U_UVHS_IO_GENERALBD CSRs (B%u.F%u inst=%u)\n",
                 opt.client.board, opt.client.csr_fpga, opt.client.csr_instance);
    cleanup_early();
    return 1;
  }
  if (magic != EXPECTED_IO_MAGIC) {
    std::fprintf(stderr, "[uvhs_virtiod] unexpected IO_MAGIC=0x%08x (expected 0x%08x); check --csr-fpga/--csr-instance\n",
                 magic, EXPECTED_IO_MAGIC);
    cleanup_early();
    return 1;
  }
  if (!(caps & CAPS_VIRTIO_BIT)) {
    std::fprintf(stderr, "[uvhs_virtiod] bitstream IO_CAPS=0x%08x does not advertise VIRTIO capability\n", caps);
    cleanup_early();
    return 1;
  }
  const uint32_t hw_slot_cnt = (caps >> 24) & 0xFFU;
  if (hw_slot_cnt > 0) {
    if (!opt.image_path.empty() && opt.blk_slot >= hw_slot_cnt) {
      std::fprintf(stderr, "[uvhs_virtiod] requested --slot %u exceeds hardware VIRTIO_SLOT_CNT=%u\n",
                   opt.blk_slot, hw_slot_cnt);
      cleanup_early();
      return 1;
    }
    if (net_backend && opt.net_slot >= hw_slot_cnt) {
      std::fprintf(stderr, "[uvhs_virtiod] requested --net-slot %u exceeds hardware VIRTIO_SLOT_CNT=%u\n",
                   opt.net_slot, hw_slot_cnt);
      cleanup_early();
      return 1;
    }
  }
  gbus.set_dma_base_offset(dma_base);
  constexpr uint64_t kMaxDmaWireAddr = 0x100000000ULL; // 32-bit VIO_SWRITE_ADDR / 4-bit VIO_DMA_WIN cap
  if (opt.client.dram_base < dma_base ||
      (opt.client.dram_base - dma_base) >= kMaxDmaWireAddr ||
      opt.client.dram_size > kMaxDmaWireAddr - (opt.client.dram_base - dma_base)) {
    std::fprintf(stderr,
                 "[uvhs_virtiod] guest DRAM [0x%llx, +0x%llx) with dma_base=0x%08x exceeds 32-bit (<4 GiB) VirtIO DMA limit; "
                 "configure <=2 GiB DRAM at 0x80000000 (or keep VirtIO buffers <4 GiB)\n",
                 (unsigned long long)opt.client.dram_base,
                 (unsigned long long)opt.client.dram_size,
                 dma_base);
    cleanup_early();
    return 1;
  }
  if (!gbus.probe_dma_win()) {
    std::fprintf(stderr, "[uvhs_virtiod] failed to probe VIO_DMA_WIN (0x5040)\n");
    cleanup_early();
    return 1;
  }

  // Confirm SWRITE + DMA bridge quiescence before startup reset
  {
    uint32_t startup_wait = 0;
    while (true) {
      const SwriteDrainResult dr = gbus.drain_swrite();
      if (dr == SwriteDrainResult::Idle) break;
      if (dr == SwriteDrainResult::TransportError) {
        std::fprintf(stderr, "[uvhs_virtiod] startup quiescence check failed: CSR transport error\n");
        cleanup_early();
        return 1;
      }
      if (g_stop) {
        std::fprintf(stderr, "[uvhs_virtiod] stopped while waiting for startup SWRITE/DMA quiescence\n");
        cleanup_early();
        return 1;
      }
      if ((startup_wait++ % 10U) == 0U) {
        std::fprintf(stderr,
                     "[uvhs_virtiod] startup waiting for SWRITE/DMA bridge quiescence (retry=%u)\n",
                     startup_wait);
      }
      ::usleep(100);
    }
  }

  const uint32_t start_ctrl = opt.reset_on_start ? 0x1DU : 0x19U;
  if (!gbus.csr_write32(CSR_VIO_CTRL, start_ctrl)) {
    std::fprintf(stderr, "[uvhs_virtiod] startup CSR_VIO_CTRL (0x%x) failed\n", start_ctrl);
    cleanup_early();
    return 1;
  }

  std::array<std::unique_ptr<VirtioMmioDevice>, MAX_VIRTIO_SLOTS> slots;
  VirtioBlkDevice *blk_ptr = nullptr;
  VirtioNetDevice *net_ptr = nullptr;

  if (img_fd >= 0) {
    auto d = std::make_unique<VirtioBlkDevice>(gbus, img_fd, img_bytes, opt.readonly,
                                               opt.blk_slot, opt.verbose);
    blk_ptr = d.get();
    slots[opt.blk_slot] = std::move(d);
  }
  std::string net_desc = "none";
  if (net_backend) {
    net_desc = net_backend->describe();
    auto d = std::make_unique<VirtioNetDevice>(gbus, std::move(net_backend),
                                               opt.net_cfg.guest_mac, opt.net_slot, opt.verbose);
    net_ptr = d.get();
    slots[opt.net_slot] = std::move(d);
  }

  std::fprintf(stderr, "[uvhs_virtiod] ready:");
  if (blk_ptr) {
    std::fprintf(stderr, " blk[slot=%u]=%s(%lluMiB,%s)",
                 opt.blk_slot, opt.image_path.c_str(),
                 (unsigned long long)(img_bytes / (1024ULL * 1024ULL)),
                 opt.readonly ? "RO" : "RW");
  }
  if (net_ptr) {
    const auto &m = opt.net_cfg.guest_mac;
    std::fprintf(stderr, " net[slot=%u]=%s(mac=%02x:%02x:%02x:%02x:%02x:%02x)",
                 opt.net_slot, net_desc.c_str(), m[0], m[1], m[2], m[3], m[4], m[5]);
  }
  std::fprintf(stderr,
               " hw_slots=%u CSR=B%u.F%u:inst%u DMA=B%u.F%u:inst%u dma_base=0x%08x dma_win=%s(0x%02x) caps=0x%08x hb=%u->%u\n",
               hw_slot_cnt,
               opt.client.board, opt.client.csr_fpga, opt.client.csr_instance,
               opt.client.board, opt.client.dma_fpga, opt.client.dma_instance,
               dma_base, gbus.dma_win_enabled() ? "paged28" : "flat32", gbus.dma_win_default(),
               caps, hb1, hb2);

  auto find_deferred_dev = [&]() -> VirtioMmioDevice * {
    for (auto &d : slots) {
      if (d && d->has_pending_qnotify()) return d.get();
    }
    return nullptr;
  };

  auto reconcile_all_irqs = [&](uint32_t vio_status, uint32_t skip_slot) -> bool {
    for (uint32_t s = 0; s < MAX_VIRTIO_SLOTS; ++s) {
      if (s == skip_slot) continue;
      if (slots[s]) {
        if (!slots[s]->reconcile_irq(vio_status)) return false;
      } else {
        // Ensure unpopulated slots never linger asserted
        if ((vio_status >> (8U + s)) & 1U) {
          if (!gbus.csr_write32(CSR_VIO_IRQ_CLR, 1U << s)) return false;
        }
      }
    }
    return true;
  };

  using Clock = std::chrono::steady_clock;
  auto last_active = Clock::now();
  std::vector<uint32_t> poll_words;
  int exit_code = 0;

  while (!g_stop) {
    if (!gbus.csr_read_words(CSR_VIO_STATUS, 3, poll_words)) {
      if (opt.client.transport == TransportKind::Mock) break;
      std::fprintf(stderr, "[uvhs_virtiod] CSR poll error; exiting\n");
      exit_code = 1;
      break;
    }

    const uint32_t vio_status = poll_words[0];
    VirtioMmioDevice *deferred = find_deferred_dev();

    if (vio_status & VIO_STATUS_RESYNC_REQ) {
      gbus.invalidate_dma_win();
      uint32_t ack = 0;
      if (!gbus.csr_read32(CSR_VIO_RESP_COMMIT, ack)) {
        std::fprintf(stderr, "[uvhs_virtiod] FATAL: CSR_VIO_RESP_COMMIT read failed during resync\n");
        exit_code = 1;
        break;
      }
      const bool commit_ok   = (ack & 1U) != 0U;
      const bool cpu_alive   = (ack & 2U) != 0U;
      const bool link_online = (ack & 4U) != 0U;
      const bool cpu_in_rst  = (ack & 8U) != 0U;

      if (cpu_in_rst) {
        // CPU is actively held in reset: invalidate all device/queue/backend state
        // immediately and wait for CPU reset release before rearming.
        for (auto &d : slots) {
          if (d) d->on_host_cpu_reset();
        }
        ::usleep(10);
        continue;
      }
      if (!link_online) {
        // Coordinated reset handshake still in flight (e.g. gated CPU clock):
        // preserve device & deferred notification state until link comes online.
        ::usleep(10);
        continue;
      }
      if (cpu_alive) {
        // Independent GBus-only reset (CPU stayed in the same armed epoch):
        // preserve all device state and clear RESYNC_REQ without rearm_cpu=1
        // so a race with a sudden CPU reset can never rearm stale queues.
        if (deferred && (!commit_ok || (ack >> 16) != deferred->pending_qnotify_seq())) {
          deferred->clear_pending_qnotify();
        }
        if (!gbus.csr_write32(CSR_VIO_CTRL, 0x09U)) {
          std::fprintf(stderr, "[uvhs_virtiod] FATAL: CSR_VIO_CTRL resync_ack failed\n");
          exit_code = 1;
          break;
        }
        continue;
      }

      // Genuine CPU reset epoch change (link_online && !cpu_alive):
      // invalidate all slots (DRIVER_OK, rings, pending IRQs, NET NAT state)
      // and confirm bridge quiescence BEFORE rearming cpu_epoch_armed.
      for (auto &d : slots) {
        if (d) d->on_host_cpu_reset();
      }
      const SwriteDrainResult dr = gbus.drain_swrite();
      if (dr == SwriteDrainResult::TransportError) {
        std::fprintf(stderr, "[uvhs_virtiod] FATAL: SWRITE quiescence check failed during CPU resync\n");
        exit_code = 1;
        break;
      }
      if (dr == SwriteDrainResult::BusyTimeout) {
        ::usleep(100);
        continue;
      }
      if (!gbus.csr_write32(CSR_VIO_CTRL, 0x19U)) {
        std::fprintf(stderr, "[uvhs_virtiod] FATAL: CSR_VIO_CTRL cpu rearm failed\n");
        exit_code = 1;
        break;
      }
      continue;
    }

    if (deferred) {
      uint32_t ack = 0;
      if (!gbus.csr_read32(CSR_VIO_RESP_COMMIT, ack)) {
        std::fprintf(stderr, "[uvhs_virtiod] FATAL: CSR_VIO_RESP_COMMIT read failed before deferred drain\n");
        exit_code = 1;
        break;
      }
      const bool commit_ok   = (ack & 1U) != 0U;
      const bool cpu_alive   = (ack & 2U) != 0U;
      const bool link_online = (ack & 4U) != 0U;
      const bool cpu_in_rst  = (ack & 8U) != 0U;
      const bool resync_req  = (ack & 16U) != 0U;
      const bool seq_match   = ((ack >> 16) == deferred->pending_qnotify_seq());
      if (cpu_in_rst || (link_online && (!cpu_alive || !commit_ok || !seq_match))) {
        deferred->clear_pending_qnotify();
        continue;
      }
      if (!link_online || resync_req) {
        if (!link_online) ::usleep(10);
        continue;
      }
      bool irq_set_written = false;
      if (!deferred->drain_pending_qnotify(irq_set_written)) {
        exit_code = 1;
        break;
      }
      if (deferred->interrupt_status() != 0U &&
          ((vio_status >> (8U + deferred->slot())) & 1U) == 0U &&
          !irq_set_written) {
        if (!deferred->reconcile_irq(vio_status)) {
          std::fprintf(stderr, "[uvhs_virtiod] FATAL: IRQ reconciliation CSR write failed\n");
          exit_code = 1;
          break;
        }
      }
      last_active = Clock::now();
      continue;
    }

    if (vio_status & 1U) {
      const bool is_write = (vio_status & 2U) != 0;
      const uint32_t req_slot = (vio_status >> 2) & 0xFU;
      const uint16_t req_seq = uint16_t(vio_status >> 16);
      const uint32_t req_addr_reg = poll_words[1];
      const uint32_t reg_off = req_addr_reg & 0xFFFU;
      const uint32_t wstrb = (req_addr_reg >> 16) & 0xFU;
      const uint32_t req_wdata = poll_words[2];

      bool irq_set_written = false;
      if (req_slot < MAX_VIRTIO_SLOTS && slots[req_slot]) {
        auto *dev = slots[req_slot].get();
        if (!dev->handle_mmio(req_seq, is_write, reg_off, wstrb, req_wdata, irq_set_written)) {
          std::fprintf(stderr, "[uvhs_virtiod] MMIO handling failed (slot=%u seq=%u off=0x%03x)\n",
                       req_slot, req_seq, reg_off);
          exit_code = 1;
          break;
        }
        if (dev->interrupt_status() != 0U &&
            ((vio_status >> (8U + req_slot)) & 1U) == 0U &&
            !irq_set_written) {
          if (!dev->reconcile_irq(vio_status)) {
            std::fprintf(stderr, "[uvhs_virtiod] FATAL: IRQ reconciliation CSR write failed\n");
            exit_code = 1;
            break;
          }
        }
      } else {
        if (!commit_empty_slot(gbus, req_seq, is_write, reg_off)) {
          std::fprintf(stderr, "[uvhs_virtiod] empty-slot MMIO commit failed (slot=%u seq=%u)\n",
                       req_slot, req_seq);
          exit_code = 1;
          break;
        }
      }
      last_active = Clock::now();
      continue;
    }

    // Reconcile hardware IRQ lines for all populated slots
    if (!reconcile_all_irqs(vio_status, MAX_VIRTIO_SLOTS)) {
      std::fprintf(stderr, "[uvhs_virtiod] FATAL: IRQ reconciliation CSR write failed\n");
      exit_code = 1;
      break;
    }

    // Asynchronous device polling (e.g. VirtIO-NET host->guest RX frames).
    // Strictly gated on cpu_alive && !resync_req so async RX DMA can never run
    // across an un-resynced CPU reset epoch.
    bool async_work = false;
    if (vio_status & VIO_STATUS_CPU_ALIVE) {
      for (auto &d : slots) {
        if (!d) continue;
        bool did = false, irq_wr = false;
        if (!d->poll_async(did, irq_wr)) {
          exit_code = 1;
          break;
        }
        if (did) async_work = true;
      }
      if (exit_code != 0) break;
    }

    if (async_work) {
      last_active = Clock::now();
      continue;
    }

    // Adaptive idle backoff
    auto idle_us = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - last_active).count();
    if (idle_us > 50000) {
      if (opt.idle_us > 0) ::usleep(opt.idle_us);
    } else if (idle_us > 2000) {
      ::usleep(50);
    }
  }

  std::fprintf(stderr, "[uvhs_virtiod] exiting (rc=%d):", exit_code);
  for (const auto &d : slots) {
    if (d) {
      std::fprintf(stderr, " ");
      d->log_summary();
    }
  }
  std::fprintf(stderr, " (swrite_ops=%llu bulk_wr=%llu bulk_rd=%llu)\n",
               (unsigned long long)gbus.swrite_ops(),
               (unsigned long long)gbus.bulk_write_ops(),
               (unsigned long long)gbus.bulk_read_ops());

  // Destroy devices before closing GBus/img_fd
  for (auto &d : slots) d.reset();
  gbus.close();
  if (img_fd >= 0) ::close(img_fd);
  return exit_code;
}
