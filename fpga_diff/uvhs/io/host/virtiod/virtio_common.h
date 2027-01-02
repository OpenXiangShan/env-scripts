// Shared VirtIO 1.1 MMIO v2 base device & split-virtqueue helpers for uvhs_virtiod.
//
// Enforces consistent reset, quiescence, ordering, zero-RMW atomic VIO_SWRITE,
// and GPA-sorted SG coalescing invariants across all VirtIO device types.

#ifndef UVHS_VIRTIO_COMMON_H_
#define UVHS_VIRTIO_COMMON_H_

#include "virtio_gbus_client.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <linux/virtio_config.h>
#include <linux/virtio_ids.h>
#include <unistd.h>
#include <vector>

#ifndef VIRTIO_CONFIG_S_NEEDS_RESET
#define VIRTIO_CONFIG_S_NEEDS_RESET 0x40
#endif

namespace uvhs_io {

// ---- Shared UVHS IO CSR offsets ----
constexpr uint64_t CSR_IO_MAGIC        = 0x4F00ULL;
constexpr uint64_t CSR_IO_CAPS         = 0x4F04ULL;
constexpr uint64_t CSR_IO_HEARTBEAT    = 0x4F08ULL;
constexpr uint64_t CSR_VIO_STATUS      = 0x5000ULL;
constexpr uint64_t CSR_VIO_REQ_ADDR    = 0x5004ULL;
constexpr uint64_t CSR_VIO_REQ_WDATA   = 0x5008ULL;
constexpr uint64_t CSR_VIO_RESP_RDATA  = 0x500CULL;
constexpr uint64_t CSR_VIO_RESP_COMMIT = 0x5010ULL;
constexpr uint64_t CSR_VIO_IRQ_SET     = 0x5014ULL;
constexpr uint64_t CSR_VIO_IRQ_CLR     = 0x5018ULL;
constexpr uint64_t CSR_VIO_IRQ_STATE   = 0x501CULL;
constexpr uint64_t CSR_VIO_CTRL        = 0x5020ULL;
constexpr uint64_t CSR_VIO_STATS_REQ   = 0x5024ULL;
constexpr uint64_t CSR_VIO_STATS_TO    = 0x5028ULL;
constexpr uint64_t CSR_VIO_DMA_BASE    = 0x502CULL;

constexpr uint32_t EXPECTED_IO_MAGIC     = 0x5556494FU; // "UVIO"
constexpr uint32_t CAPS_VIRTIO_BIT       = 1U << 2;
constexpr uint32_t VIO_STATUS_RESYNC_REQ = 1U << 6;
constexpr uint32_t VIO_STATUS_CPU_ALIVE  = 1U << 7;
constexpr uint32_t MAX_VIRTIO_SLOTS      = 6U;          // BOOM PLIC IRQs [63:58]

// ---- VirtIO 1.1 MMIO v2 register offsets ----
constexpr uint32_t VMMIO_MAGIC_VALUE         = 0x000;
constexpr uint32_t VMMIO_VERSION             = 0x004;
constexpr uint32_t VMMIO_DEVICE_ID           = 0x008;
constexpr uint32_t VMMIO_VENDOR_ID           = 0x00C;
constexpr uint32_t VMMIO_DEVICE_FEATURES     = 0x010;
constexpr uint32_t VMMIO_DEVICE_FEATURES_SEL = 0x014;
constexpr uint32_t VMMIO_DRIVER_FEATURES     = 0x020;
constexpr uint32_t VMMIO_DRIVER_FEATURES_SEL = 0x024;
constexpr uint32_t VMMIO_QUEUE_SEL           = 0x030;
constexpr uint32_t VMMIO_QUEUE_NUM_MAX       = 0x034;
constexpr uint32_t VMMIO_QUEUE_NUM           = 0x038;
constexpr uint32_t VMMIO_QUEUE_READY         = 0x044;
constexpr uint32_t VMMIO_QUEUE_NOTIFY        = 0x050;
constexpr uint32_t VMMIO_INTERRUPT_STATUS    = 0x060;
constexpr uint32_t VMMIO_INTERRUPT_ACK       = 0x064;
constexpr uint32_t VMMIO_STATUS              = 0x070;
constexpr uint32_t VMMIO_QUEUE_DESC_LOW      = 0x080;
constexpr uint32_t VMMIO_QUEUE_DESC_HIGH     = 0x084;
constexpr uint32_t VMMIO_QUEUE_DRIVER_LOW    = 0x090;
constexpr uint32_t VMMIO_QUEUE_DRIVER_HIGH   = 0x094;
constexpr uint32_t VMMIO_QUEUE_DEVICE_LOW    = 0x0A0;
constexpr uint32_t VMMIO_QUEUE_DEVICE_HIGH   = 0x0A4;
constexpr uint32_t VMMIO_CONFIG_GENERATION   = 0x0FC;
constexpr uint32_t VMMIO_CONFIG_BASE         = 0x100;

constexpr uint32_t VIRTIO_MMIO_MAGIC = 0x74726976U; // "virt"

// Device status bits (from <linux/virtio_config.h>, VirtIO 1.1 §2.1)
constexpr uint32_t VIRTIO_STATUS_ACKNOWLEDGE        = VIRTIO_CONFIG_S_ACKNOWLEDGE;
constexpr uint32_t VIRTIO_STATUS_DRIVER             = VIRTIO_CONFIG_S_DRIVER;
constexpr uint32_t VIRTIO_STATUS_DRIVER_OK          = VIRTIO_CONFIG_S_DRIVER_OK;
constexpr uint32_t VIRTIO_STATUS_FEATURES_OK        = VIRTIO_CONFIG_S_FEATURES_OK;
constexpr uint32_t VIRTIO_STATUS_DEVICE_NEEDS_RESET = VIRTIO_CONFIG_S_NEEDS_RESET;
constexpr uint32_t VIRTIO_STATUS_FAILED             = VIRTIO_CONFIG_S_FAILED;

constexpr uint32_t VIRTIO_F_VERSION_1_HI = 1U << (VIRTIO_F_VERSION_1 - 32);

// Virtqueue descriptor flags (VirtIO 1.1 §2.6.5; <linux/virtio_ring.h> is C-only)
constexpr uint16_t VIRTQ_DESC_F_NEXT     = 1U;
constexpr uint16_t VIRTQ_DESC_F_WRITE    = 2U;
constexpr uint16_t VIRTQ_DESC_F_INDIRECT = 4U;

constexpr uint32_t QUEUE_MAX_SIZE = 128U;

struct VirtqDesc {
  uint64_t addr;
  uint32_t len;
  uint16_t flags;
  uint16_t next;
};

struct VirtqUsedElem {
  uint32_t id;
  uint32_t len;
};

struct ByteSeg {
  uint64_t addr;
  uint32_t len;
};

static_assert(sizeof(VirtqDesc) == 16, "VirtqDesc");
static_assert(sizeof(VirtqUsedElem) == 8, "VirtqUsedElem");

enum class ReqOutcome {
  Ok,        // Completed normally; publish used element
  Malformed, // Fatal guest protocol error; set DEVICE_NEEDS_RESET
  DmaError,  // Unrecoverable bus/DMA error; set DEVICE_NEEDS_RESET
};

enum class QueueProcessResult {
  Ok,               // Processed cleanly
  DeviceNeedsReset, // Guest/DMA error handled (DEVICE_NEEDS_RESET latched & IRQ CSR succeeded)
  TransportError,   // Fatal CSR transport failure (e.g. CSR_VIO_IRQ_SET failed)
};

enum class CommitResult {
  Accepted,         // Hardware confirmed commit acceptance ({seq, 1}) & link online
  AcceptedDeferred, // Hardware confirmed commit ({seq, 1}) while link offline (clock-gated CPU)
  Rejected,         // Commit rejected by hardware (reset barrier or CPU reset)
  TransportError,   // Underlying CSR write or readback failed
};

struct VirtQueueState {
  uint32_t max_size = QUEUE_MAX_SIZE;
  uint32_t num = QUEUE_MAX_SIZE;
  uint32_t ready = 0;
  uint64_t desc_addr = 0;
  uint64_t avail_addr = 0;
  uint64_t used_addr = 0;
  uint16_t last_avail_idx = 0;
  uint16_t used_idx = 0;

  void reset() {
    num = max_size;
    ready = 0;
    desc_addr = 0;
    avail_addr = 0;
    used_addr = 0;
    last_avail_idx = 0;
    used_idx = 0;
  }
};

// Base class implementing VirtIO 1.1 MMIO v2 registers, strict feature/queue
// validation, reset/quiescence/commit barriers, split-virtqueue DMA helpers,
// and IRQ reconciliation for one slot (0..5).
class VirtioMmioDevice {
public:
  VirtioMmioDevice(GBusClient &gbus, uint32_t slot, uint32_t num_queues,
                   uint32_t queue_max_size, bool verbose)
      : gbus_(gbus), slot_(slot), verbose_(verbose), queues_(num_queues) {
    for (auto &q : queues_) {
      q.max_size = queue_max_size;
      q.reset();
    }
  }

  virtual ~VirtioMmioDevice() = default;

  uint32_t slot() const { return slot_; }
  uint32_t interrupt_status() const { return interrupt_status_; }
  bool has_pending_qnotify() const { return pending_qnotify_; }
  uint16_t pending_qnotify_seq() const { return pending_qnotify_seq_; }
  void clear_pending_qnotify() {
    pending_qnotify_ = false;
    pending_qnotify_seq_ = 0;
    pending_qnotify_qidx_ = 0;
  }

  // Called by the daemon when hardware reports a genuine CPU reset epoch change
  // before rearming cpu_epoch_armed. Invalidates DRIVER_OK, all queue rings,
  // pending interrupts, and device backend state so asynchronous polling (e.g.
  // VirtIO-NET RX) cannot DMA into stale pre-reset guest descriptors.
  void on_host_cpu_reset() {
    reset_common_state();
    on_device_reset();
  }

  bool device_operational() const {
    return (status_ & VIRTIO_STATUS_DRIVER_OK) &&
           (status_ & VIRTIO_STATUS_FEATURES_OK) &&
           !(status_ & (VIRTIO_STATUS_FAILED | VIRTIO_STATUS_DEVICE_NEEDS_RESET));
  }

  // Drain a deferred accepted QueueNotify once the link recovers from prolonged
  // CPU clock gating after an independent GBus reset.
  bool drain_pending_qnotify(bool &irq_set_written) {
    irq_set_written = false;
    if (!pending_qnotify_) return true;
    const uint32_t qidx = pending_qnotify_qidx_;
    pending_qnotify_ = false;
    pending_qnotify_seq_ = 0;
    pending_qnotify_qidx_ = 0;
    const QueueProcessResult qres = on_queue_notify(qidx, irq_set_written);
    if (qres == QueueProcessResult::TransportError) {
      std::fprintf(stderr, "[uvhs_virtiod] FATAL: CSR IRQ notification transport error (deferred notify slot=%u q=%u)\n",
                   slot_, qidx);
      return false;
    }
    if (qres == QueueProcessResult::DeviceNeedsReset) {
      std::fprintf(stderr, "[uvhs_virtiod] WARNING: deferred queue %u (slot=%u) entered error/needs-reset state\n",
                   qidx, slot_);
    }
    return true;
  }

  // Reconcile hardware IRQ line reported in VIO_STATUS[15:8] against software
  // interrupt_status_. Restores a pending interrupt if independent gbus_rstn
  // cleared gbus_irq_level. Returns false ONLY on CSR transport failure.
  bool reconcile_irq(uint32_t vio_status) {
    const bool hw_irq = ((vio_status >> (8U + slot_)) & 1U) != 0U;
    const bool sw_irq = (interrupt_status_ != 0U);
    if (sw_irq && !hw_irq) {
      if (!gbus_.csr_write32(CSR_VIO_IRQ_SET, 1U << slot_)) {
        return false;
      }
      if (verbose_) {
        std::fprintf(stderr, "[uvhs_virtiod] reconciled hardware IRQ_SET for slot %u (isr=0x%x)\n",
                     slot_, interrupt_status_);
      }
    } else if (!sw_irq && hw_irq) {
      if (!gbus_.csr_write32(CSR_VIO_IRQ_CLR, 1U << slot_)) {
        return false;
      }
    }
    return true;
  }

  // Handle a single CPU MMIO proxy request for THIS slot.
  bool handle_mmio(uint16_t seq, bool is_write, uint32_t reg_off,
                   uint32_t wstrb, uint32_t wdata, bool &irq_set_written) {
    irq_set_written = false;

    if (!is_write) {
      return commit_read_req(seq, mmio_read32(reg_off));
    }

    // Ignore zero-strobe writes defensively (RTL also suppresses them)
    if (wstrb == 0) {
      return commit_req(seq);
    }

    if (reg_off == VMMIO_INTERRUPT_ACK) {
      // Update InterruptStatus & deassert HW IRQ before committing the MMIO write.
      interrupt_status_ &= ~wdata;
      if (interrupt_status_ == 0) {
        if (!gbus_.csr_write32(CSR_VIO_IRQ_CLR, 1U << slot_)) return false;
      }
      return commit_req(seq);
    }

    if (reg_off == VMMIO_STATUS && wdata == 0) {
      bool deferred = false;
      if (!drain_swrite_or_defer("Status=0 reset", reset_defer_count_, deferred)) return false;
      if (deferred) return true;
      reset_common_state();
      on_device_reset();
      if (!gbus_.csr_write32(CSR_VIO_IRQ_CLR, 1U << slot_)) return false;
      if (verbose_) std::fprintf(stderr, "[uvhs_virtiod] slot=%u device reset (Status=0)\n", slot_);
      return commit_req(seq);
    }

    if (reg_off == VMMIO_QUEUE_READY && queue_sel_ < queues_.size() && (wdata & 1U) == 0U) {
      bool deferred = false;
      if (!drain_swrite_or_defer("QueueReady=0", qready_defer_count_, deferred)) return false;
      if (deferred) return true;
      queues_[queue_sel_].ready = 0;
      queues_[queue_sel_].last_avail_idx = 0;
      queues_[queue_sel_].used_idx = 0;
      if (pending_qnotify_ && pending_qnotify_qidx_ == queue_sel_) {
        clear_pending_qnotify();
      }
      on_queue_reset(queue_sel_);
      return commit_req(seq);
    }

    bool do_kick = false;
    uint32_t kick_qidx = 0;
    mmio_write32(reg_off, wstrb, wdata, do_kick, kick_qidx);
    if (do_kick) {
      const CommitResult cres = commit_req_confirmed(seq);
      if (cres == CommitResult::TransportError) return false;
      if (cres == CommitResult::Rejected) {
        std::fprintf(stderr,
                     "[uvhs_virtiod] QueueNotify commit rejected across reset (slot=%u q=%u seq=%u); skipping stale DMA\n",
                     slot_, kick_qidx, seq);
        return true;
      }
      if (cres == CommitResult::AcceptedDeferred) {
        pending_qnotify_ = true;
        pending_qnotify_seq_ = seq;
        pending_qnotify_qidx_ = kick_qidx;
        return true;
      }
      const QueueProcessResult qres = on_queue_notify(kick_qidx, irq_set_written);
      if (qres == QueueProcessResult::TransportError) {
        std::fprintf(stderr, "[uvhs_virtiod] FATAL: CSR IRQ notification transport error (slot=%u q=%u)\n",
                     slot_, kick_qidx);
        return false;
      }
      if (qres == QueueProcessResult::DeviceNeedsReset) {
        std::fprintf(stderr, "[uvhs_virtiod] WARNING: slot=%u queue=%u entered error/needs-reset state\n",
                     slot_, kick_qidx);
      }
      return true;
    }
    return commit_req(seq);
  }

  // Asynchronous device poll (e.g. VirtIO-Net RX packet delivery).
  // Sets did_work=true if device processed asynchronous I/O, irq_set_written=true
  // if CSR_VIO_IRQ_SET was issued. Returns false ONLY on fatal CSR transport error.
  virtual bool poll_async(bool &did_work, bool &irq_set_written) {
    did_work = false;
    irq_set_written = false;
    return true;
  }

  virtual void log_summary() const = 0;

protected:
  virtual uint32_t device_id() const = 0;
  virtual uint32_t offered_features_lo() const = 0;
  virtual uint32_t offered_features_hi() const { return VIRTIO_F_VERSION_1_HI; }
  virtual uint32_t read_config32(uint32_t cfg_off) const = 0;
  virtual void write_config32(uint32_t /*cfg_off*/, uint32_t /*wstrb*/, uint32_t /*val*/) {}
  virtual void on_device_reset() {}
  virtual void on_queue_reset(uint32_t /*qidx*/) {}
  virtual QueueProcessResult on_queue_notify(uint32_t qidx, bool &irq_set_written) = 0;

  void reset_common_state() {
    status_ = 0;
    dev_feat_sel_ = 0;
    drv_feat_sel_ = 0;
    drv_features_lo_ = 0;
    drv_features_hi_ = 0;
    drv_features_extra_nonzero_ = false;
    queue_sel_ = 0;
    for (auto &q : queues_) q.reset();
    interrupt_status_ = 0;
    config_gen_ = 0;
    clear_pending_qnotify();
  }

  bool gpa_range_valid(uint64_t gpa, uint64_t len) const {
    if (len == 0) return true;
    const auto &cfg = gbus_.config();
    if (gpa < cfg.dram_base || len > cfg.dram_size) return false;
    if ((gpa - cfg.dram_base) > (cfg.dram_size - len)) return false;
    if (gpa < gbus_.dma_base_offset()) return false;
    return true;
  }

  bool commit_req(uint16_t seq) {
    return gbus_.csr_write32(CSR_VIO_RESP_COMMIT, (uint32_t(seq) << 16) | 1U);
  }

  bool commit_read_req(uint16_t seq, uint32_t rdata) {
    const uint32_t words[2] = {rdata, (uint32_t(seq) << 16) | 1U};
    return gbus_.csr_write_words(CSR_VIO_RESP_RDATA, words, 2);
  }

  CommitResult commit_req_confirmed(uint16_t seq) {
    if (!gbus_.csr_write32(CSR_VIO_RESP_COMMIT, (uint32_t(seq) << 16) | 1U)) {
      return CommitResult::TransportError;
    }
    bool confirmed_seen = false;
    for (int tries = 0; tries < 200; ++tries) {
      uint32_t ack = 0;
      if (!gbus_.csr_read32(CSR_VIO_RESP_COMMIT, ack)) {
        return CommitResult::TransportError;
      }
      const bool commit_ok   = (ack & 1U) != 0U;
      const bool link_online = (ack & 4U) != 0U;
      const bool cpu_in_rst  = (ack & 8U) != 0U;
      const bool resync_req  = (ack & 16U) != 0U;
      if (cpu_in_rst) {
        return CommitResult::Rejected;
      }
      if (commit_ok && (ack >> 16) == seq) {
        confirmed_seen = true;
        if (link_online) {
          return resync_req ? CommitResult::AcceptedDeferred : CommitResult::Accepted;
        }
        ::usleep(10);
        continue;
      }
      if (link_online) {
        return CommitResult::Rejected;
      }
      ::usleep(10);
    }
    return confirmed_seen ? CommitResult::AcceptedDeferred : CommitResult::Rejected;
  }

  uint32_t mmio_read32(uint32_t off) const {
    if (off >= VMMIO_CONFIG_BASE) {
      return read_config32(off - VMMIO_CONFIG_BASE);
    }
    switch (off) {
      case VMMIO_MAGIC_VALUE:       return VIRTIO_MMIO_MAGIC;
      case VMMIO_VERSION:           return 2U;
      case VMMIO_DEVICE_ID:         return device_id();
      case VMMIO_VENDOR_ID:         return EXPECTED_IO_MAGIC;
      case VMMIO_DEVICE_FEATURES: {
        if (dev_feat_sel_ == 0) return offered_features_lo();
        if (dev_feat_sel_ == 1) return offered_features_hi();
        return 0U;
      }
      case VMMIO_QUEUE_NUM_MAX:
        return (queue_sel_ < queues_.size()) ? queues_[queue_sel_].max_size : 0U;
      case VMMIO_QUEUE_READY:
        return (queue_sel_ < queues_.size()) ? queues_[queue_sel_].ready : 0U;
      case VMMIO_INTERRUPT_STATUS:  return interrupt_status_;
      case VMMIO_STATUS:            return status_;
      case VMMIO_CONFIG_GENERATION: return config_gen_;
      default:                      return 0U;
    }
  }

  void mmio_write32(uint32_t off, uint32_t wstrb, uint32_t val,
                    bool &do_kick, uint32_t &kick_qidx) {
    if (off >= VMMIO_CONFIG_BASE) {
      write_config32(off - VMMIO_CONFIG_BASE, wstrb, val);
      return;
    }
    switch (off) {
      case VMMIO_DEVICE_FEATURES_SEL: dev_feat_sel_ = val; break;
      case VMMIO_DRIVER_FEATURES_SEL: drv_feat_sel_ = val; break;
      case VMMIO_DRIVER_FEATURES:
        if (drv_feat_sel_ == 0) drv_features_lo_ = val;
        else if (drv_feat_sel_ == 1) drv_features_hi_ = val;
        else if (val != 0) drv_features_extra_nonzero_ = true;
        break;
      case VMMIO_QUEUE_SEL: queue_sel_ = val; break;
      case VMMIO_QUEUE_NUM:
        if (queue_sel_ < queues_.size()) {
          auto &q = queues_[queue_sel_];
          if (!q.ready && val > 0 && val <= q.max_size && ((val & (val - 1U)) == 0U)) {
            q.num = val;
          }
        }
        break;
      case VMMIO_QUEUE_READY:
        if (queue_sel_ < queues_.size()) {
          auto &q = queues_[queue_sel_];
          if ((val & 1U) == 0U) {
            q.ready = 0;
            q.last_avail_idx = 0;
            q.used_idx = 0;
          } else {
            const uint64_t desc_bytes  = uint64_t(q.num) * sizeof(VirtqDesc);
            const uint64_t avail_bytes = 6ULL + uint64_t(q.num) * 2ULL;
            const uint64_t used_bytes  = 6ULL + uint64_t(q.num) * sizeof(VirtqUsedElem);
            const bool rings_ok = (q.num > 0 && (q.num & (q.num - 1U)) == 0U) &&
                                  (q.desc_addr != 0 && q.avail_addr != 0 && q.used_addr != 0) &&
                                  ((q.desc_addr & 15ULL) == 0) &&
                                  ((q.avail_addr & 1ULL) == 0) &&
                                  ((q.used_addr & 3ULL) == 0) &&
                                  gpa_range_valid(q.desc_addr, desc_bytes) &&
                                  gpa_range_valid(q.avail_addr, avail_bytes) &&
                                  gpa_range_valid(q.used_addr, used_bytes);
            if ((status_ & VIRTIO_STATUS_FEATURES_OK) &&
                !(status_ & (VIRTIO_STATUS_FAILED | VIRTIO_STATUS_DEVICE_NEEDS_RESET)) &&
                rings_ok) {
              q.ready = 1;
            }
          }
        }
        break;
      case VMMIO_QUEUE_NOTIFY:
        if (val < queues_.size() && queues_[val].ready && device_operational()) {
          do_kick = true;
          kick_qidx = val;
        }
        break;
      case VMMIO_STATUS: {
        const uint32_t needs_reset = status_ & VIRTIO_STATUS_DEVICE_NEEDS_RESET;
        uint32_t next_status = (val & 0xFFU) | needs_reset;
        if (next_status & VIRTIO_STATUS_FEATURES_OK) {
          const bool has_v1 = (drv_features_hi_ & VIRTIO_F_VERSION_1_HI) != 0;
          const bool unsupported_lo = (drv_features_lo_ & ~offered_features_lo()) != 0;
          const bool unsupported_hi = (drv_features_hi_ & ~offered_features_hi()) != 0;
          if (!has_v1 || unsupported_lo || unsupported_hi || drv_features_extra_nonzero_) {
            next_status &= ~VIRTIO_STATUS_FEATURES_OK;
          }
        }
        status_ = next_status;
        break;
      }
      case VMMIO_QUEUE_DESC_LOW:
        if (queue_sel_ < queues_.size() && !queues_[queue_sel_].ready)
          queues_[queue_sel_].desc_addr = (queues_[queue_sel_].desc_addr & 0xFFFFFFFF00000000ULL) | val;
        break;
      case VMMIO_QUEUE_DESC_HIGH:
        if (queue_sel_ < queues_.size() && !queues_[queue_sel_].ready)
          queues_[queue_sel_].desc_addr = (queues_[queue_sel_].desc_addr & 0x00000000FFFFFFFFULL) | (uint64_t(val) << 32);
        break;
      case VMMIO_QUEUE_DRIVER_LOW:
        if (queue_sel_ < queues_.size() && !queues_[queue_sel_].ready)
          queues_[queue_sel_].avail_addr = (queues_[queue_sel_].avail_addr & 0xFFFFFFFF00000000ULL) | val;
        break;
      case VMMIO_QUEUE_DRIVER_HIGH:
        if (queue_sel_ < queues_.size() && !queues_[queue_sel_].ready)
          queues_[queue_sel_].avail_addr = (queues_[queue_sel_].avail_addr & 0x00000000FFFFFFFFULL) | (uint64_t(val) << 32);
        break;
      case VMMIO_QUEUE_DEVICE_LOW:
        if (queue_sel_ < queues_.size() && !queues_[queue_sel_].ready)
          queues_[queue_sel_].used_addr = (queues_[queue_sel_].used_addr & 0xFFFFFFFF00000000ULL) | val;
        break;
      case VMMIO_QUEUE_DEVICE_HIGH:
        if (queue_sel_ < queues_.size() && !queues_[queue_sel_].ready)
          queues_[queue_sel_].used_addr = (queues_[queue_sel_].used_addr & 0x00000000FFFFFFFFULL) | (uint64_t(val) << 32);
        break;
      default:
        break;
    }
  }

  // Latch DEVICE_NEEDS_RESET + Configuration Change IRQ atomically.
  QueueProcessResult signal_needs_reset(bool &irq_set_written) {
    status_ |= VIRTIO_STATUS_DEVICE_NEEDS_RESET;
    interrupt_status_ |= 2U;
    if (!gbus_.csr_write32(CSR_VIO_IRQ_SET, 1U << slot_)) {
      return QueueProcessResult::TransportError;
    }
    irq_set_written = true;
    return QueueProcessResult::DeviceNeedsReset;
  }

  // Strictly validate a descriptor chain from a pre-fetched desc_table snapshot.
  ReqOutcome collect_chain(const VirtQueueState &q, uint16_t head,
                           const std::vector<VirtqDesc> &desc_table,
                           std::vector<VirtqDesc> &chain) const {
    chain.clear();
    if (head >= q.num || desc_table.size() < q.num) return ReqOutcome::Malformed;

    std::vector<uint8_t> visited(q.num, 0);
    uint16_t idx = head;
    for (uint32_t steps = 0; steps < q.num; ++steps) {
      if (visited[idx]) return ReqOutcome::Malformed;
      visited[idx] = 1;

      const VirtqDesc &d = desc_table[idx];
      if (d.flags & VIRTQ_DESC_F_INDIRECT) return ReqOutcome::Malformed;
      if (d.len > 0 && !gpa_range_valid(d.addr, d.len)) return ReqOutcome::Malformed;
      chain.push_back(d);

      if ((d.flags & VIRTQ_DESC_F_NEXT) == 0) return ReqOutcome::Ok;
      if (d.next >= q.num) return ReqOutcome::Malformed;
      idx = d.next;
    }
    return ReqOutcome::Malformed;
  }

  // Publish one used element + advance used->idx atomically.
  bool publish_used_elem(VirtQueueState &q, uint16_t head, uint32_t used_len) {
    VirtqUsedElem elem{head, used_len};
    const uint16_t used_slot = q.used_idx % uint16_t(q.num);
    if (!gbus_.dma_write_gpa(q.used_addr + 4ULL + uint64_t(used_slot) * sizeof(VirtqUsedElem),
                             &elem, sizeof(elem))) {
      return false;
    }
    const uint16_t next_used_idx = uint16_t(q.used_idx + 1U);
    if (!gbus_.dma_write_gpa(q.used_addr + 2ULL, &next_used_idx, 2)) {
      return false;
    }
    q.used_idx = next_used_idx;
    q.last_avail_idx = uint16_t(q.last_avail_idx + 1U);
    return true;
  }

  static void push_coalesced_seg(std::vector<ByteSeg> &segs, uint64_t addr, uint32_t len) {
    if (!segs.empty() && segs.back().addr + segs.back().len == addr) {
      segs.back().len += len;
    } else {
      segs.push_back({addr, len});
    }
  }

  // Confirm hardware SWRITE + DMA bridge quiescence before device/queue reset.
  bool drain_swrite_or_defer(const char *tag, uint32_t &defer_cnt, bool &deferred) {
    deferred = false;
    const SwriteDrainResult dr = gbus_.drain_swrite();
    if (dr == SwriteDrainResult::BusyTimeout) {
      status_ |= VIRTIO_STATUS_DEVICE_NEEDS_RESET;
      if ((defer_cnt++ % 10U) == 0U) {
        std::fprintf(stderr,
                     "[uvhs_virtiod] slot=%u %s deferred (retry=%u): SWRITE/DMA bridge still busy\n",
                     slot_, tag, defer_cnt);
      }
      ::usleep(100);
      deferred = true;
      return true;
    }
    if (dr == SwriteDrainResult::TransportError) {
      status_ |= VIRTIO_STATUS_DEVICE_NEEDS_RESET;
      std::fprintf(stderr,
                   "[uvhs_virtiod] slot=%u %s failed: CSR transport error while draining SWRITE\n",
                   slot_, tag);
      return false;
    }
    defer_cnt = 0;
    return true;
  }

  struct SegSlice {
    uint64_t gpa;
    size_t buf_off;
    size_t take;
  };

  static bool slice_byte_segs(const std::vector<ByteSeg> &segs, uint64_t byte_off,
                              size_t len, std::vector<SegSlice> &slices) {
    slices.clear();
    size_t copied = 0;
    uint64_t cursor = 0;
    for (const auto &seg : segs) {
      if (copied >= len) break;
      const uint64_t seg_end = cursor + seg.len;
      if (byte_off + copied < seg_end) {
        const uint64_t in_seg_off = (byte_off + copied) - cursor;
        const size_t take = std::min<size_t>(len - copied, size_t(seg.len - in_seg_off));
        slices.push_back({seg.addr + in_seg_off, copied, take});
        copied += take;
      }
      cursor = seg_end;
    }
    return copied == len;
  }

  // Logical byte-stream DMA read with GPA-sorted read-only span coalescing.
  bool stream_read_dma(const std::vector<ByteSeg> &segs, uint64_t byte_off,
                       uint8_t *dst, size_t len,
                       const std::vector<ByteSeg> *avoid_wr_segs = nullptr) {
    std::vector<SegSlice> slices;
    if (!slice_byte_segs(segs, byte_off, len, slices)) return false;
    if (slices.empty()) return true;
    if (slices.size() == 1) {
      return gbus_.dma_read_gpa(slices[0].gpa, dst + slices[0].buf_off, slices[0].take);
    }

    std::sort(slices.begin(), slices.end(), [](const SegSlice &a, const SegSlice &b) {
      return a.gpa < b.gpa;
    });

    const uint64_t dram_base = gbus_.config().dram_base;
    const uint64_t dram_end  = dram_base + gbus_.config().dram_size;
    auto gap_hits_wr = [&](uint64_t gap_lo, uint64_t gap_hi) -> bool {
      if (avoid_wr_segs == nullptr || gap_lo >= gap_hi) return false;
      const uint64_t lo32 = gap_lo & ~31ULL;
      const uint64_t hi32 = (gap_hi <= UINT64_MAX - 31ULL) ? ((gap_hi + 31ULL) & ~31ULL) : UINT64_MAX;
      for (const auto &w : *avoid_wr_segs) {
        if (w.addr > UINT64_MAX - w.len) return true;
        const uint64_t wlo = w.addr & ~31ULL;
        const uint64_t wend = w.addr + w.len;
        const uint64_t whi = (wend <= UINT64_MAX - 31ULL) ? ((wend + 31ULL) & ~31ULL) : UINT64_MAX;
        if (lo32 < whi && wlo < hi32) return true;
      }
      return false;
    };

    constexpr uint64_t MAX_READ_GAP_BYTES  = 65536ULL;
    constexpr uint64_t MAX_READ_SPAN_BYTES = 262144ULL;

    size_t i = 0;
    while (i < slices.size()) {
      const uint64_t span_start = slices[i].gpa;
      const bool start_valid =
          (span_start >= dram_base && slices[i].take <= dram_end - span_start);
      uint64_t span_end = start_valid ? (span_start + slices[i].take) : span_start;
      size_t j = i + 1;
      while (start_valid && j < slices.size()) {
        const uint64_t next_lo = slices[j].gpa;
        if (next_lo < dram_base || slices[j].take > dram_end - next_lo) break;
        const uint64_t next_hi = next_lo + slices[j].take;
        const uint64_t cand_end = std::max(span_end, next_hi);
        const bool same_bank = ((span_start >> 28) == ((cand_end - 1ULL) >> 28));
        const bool small_span = (cand_end - span_start) <= MAX_READ_SPAN_BYTES;
        if (!same_bank || !small_span) break;
        if (next_lo > span_end) {
          if ((next_lo - span_end) > MAX_READ_GAP_BYTES) break;
          if (gap_hits_wr(span_end, next_lo)) break;
        }
        span_end = cand_end;
        ++j;
      }

      if (j == i + 1) {
        if (!gbus_.dma_read_gpa(slices[i].gpa, dst + slices[i].buf_off, slices[i].take)) {
          return false;
        }
      } else {
        std::vector<uint8_t> span_buf(size_t(span_end - span_start));
        if (!gbus_.dma_read_gpa(span_start, span_buf.data(), span_buf.size())) {
          return false;
        }
        for (size_t k = i; k < j; ++k) {
          std::memcpy(dst + slices[k].buf_off,
                      span_buf.data() + size_t(slices[k].gpa - span_start),
                      slices[k].take);
        }
      }
      i = j;
    }
    return true;
  }

  // Logical byte-stream DMA write with GPA-sorted strict-adjacency coalescing.
  bool stream_write_dma(const std::vector<ByteSeg> &segs, uint64_t byte_off,
                        const uint8_t *src, size_t len) {
    std::vector<SegSlice> slices;
    if (!slice_byte_segs(segs, byte_off, len, slices)) return false;
    if (slices.empty()) return true;
    if (slices.size() == 1) {
      return gbus_.dma_write_gpa(slices[0].gpa, src + slices[0].buf_off, slices[0].take);
    }

    std::vector<SegSlice> sorted = slices;
    std::sort(sorted.begin(), sorted.end(), [](const SegSlice &a, const SegSlice &b) {
      return a.gpa < b.gpa;
    });

    bool has_overlap = false;
    for (size_t k = 0; k < sorted.size(); ++k) {
      if (sorted[k].gpa > UINT64_MAX - sorted[k].take) {
        has_overlap = true;
        break;
      }
      if (k > 0 && sorted[k - 1].gpa + sorted[k - 1].take > sorted[k].gpa) {
        has_overlap = true;
        break;
      }
    }
    if (has_overlap) {
      for (const auto &sl : slices) {
        if (!gbus_.dma_write_gpa(sl.gpa, src + sl.buf_off, sl.take)) return false;
      }
      return true;
    }

    constexpr uint64_t MAX_WRITE_RUN_BYTES = 262144ULL;
    size_t i = 0;
    while (i < sorted.size()) {
      const uint64_t run_start = sorted[i].gpa;
      uint64_t run_end = sorted[i].gpa + sorted[i].take;
      size_t j = i + 1;
      while (j < sorted.size()) {
        if (sorted[j].gpa != run_end) break;
        const uint64_t cand_end = run_end + sorted[j].take;
        if ((cand_end - run_start) > MAX_WRITE_RUN_BYTES) break;
        if ((run_start >> 28) != ((cand_end - 1ULL) >> 28)) break;
        run_end = cand_end;
        ++j;
      }

      if (j == i + 1) {
        if (!gbus_.dma_write_gpa(sorted[i].gpa, src + sorted[i].buf_off, sorted[i].take)) {
          return false;
        }
      } else {
        std::vector<uint8_t> run_buf(size_t(run_end - run_start));
        for (size_t k = i; k < j; ++k) {
          std::memcpy(run_buf.data() + size_t(sorted[k].gpa - run_start),
                      src + sorted[k].buf_off,
                      sorted[k].take);
        }
        if (!gbus_.dma_write_gpa(run_start, run_buf.data(), run_buf.size())) {
          return false;
        }
      }
      i = j;
    }
    return true;
  }

  GBusClient &gbus_;
  uint32_t slot_ = 0;
  bool verbose_ = false;
  std::vector<VirtQueueState> queues_;

  uint32_t status_ = 0;
  uint32_t dev_feat_sel_ = 0;
  uint32_t drv_feat_sel_ = 0;
  uint32_t drv_features_lo_ = 0;
  uint32_t drv_features_hi_ = 0;
  bool drv_features_extra_nonzero_ = false;
  uint32_t queue_sel_ = 0;
  uint32_t interrupt_status_ = 0;
  uint32_t config_gen_ = 0;

  uint32_t reset_defer_count_ = 0;
  uint32_t qready_defer_count_ = 0;
  bool pending_qnotify_ = false;
  uint16_t pending_qnotify_seq_ = 0;
  uint32_t pending_qnotify_qidx_ = 0;
};

} // namespace uvhs_io

#endif // UVHS_VIRTIO_COMMON_H_
