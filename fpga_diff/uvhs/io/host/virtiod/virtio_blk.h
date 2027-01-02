// VirtIO 1.1 MMIO v2 Block Device (DeviceID = 2) on top of VirtioMmioDevice.

#ifndef UVHS_VIRTIO_BLK_H_
#define UVHS_VIRTIO_BLK_H_

#include "virtio_common.h"

#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <linux/virtio_blk.h>
#include <unistd.h>
#include <vector>

namespace uvhs_io {

constexpr uint32_t BLK_SIZE_MAX        = 65536U;
constexpr uint32_t BLK_SEG_MAX         = 64U;
constexpr uint32_t BLK_SECTOR_SZ       = 512U;
constexpr uint64_t MAX_BLK_REQ_BYTES   = uint64_t(BLK_SIZE_MAX) * uint64_t(BLK_SEG_MAX);
constexpr uint64_t MAX_BLK_RD_STREAM   = MAX_BLK_REQ_BYTES + 16ULL;
constexpr uint64_t MAX_BLK_WR_STREAM   = MAX_BLK_REQ_BYTES + 1ULL;

struct VirtioBlkReqHdr {
  uint32_t type;
  uint32_t reserved;
  uint64_t sector;
};
static_assert(sizeof(VirtioBlkReqHdr) == 16, "VirtioBlkReqHdr");

class VirtioBlkDevice final : public VirtioMmioDevice {
public:
  VirtioBlkDevice(GBusClient &gbus, int img_fd, uint64_t img_bytes, bool readonly,
                  uint32_t slot, bool verbose)
      : VirtioMmioDevice(gbus, slot, /*num_queues=*/1, QUEUE_MAX_SIZE, verbose),
        img_fd_(img_fd), img_bytes_(img_bytes),
        capacity_sectors_(img_bytes / BLK_SECTOR_SZ),
        readonly_(readonly) {
    reset_common_state();
  }

  void log_summary() const override {
    std::fprintf(stderr,
                 "blk[slot=%u]: reqs=%llu read=%llu B write=%llu B",
                 slot_,
                 (unsigned long long)total_blk_reqs_,
                 (unsigned long long)total_read_bytes_,
                 (unsigned long long)total_write_bytes_);
  }

protected:
  uint32_t device_id() const override { return VIRTIO_ID_BLOCK; }

  uint32_t offered_features_lo() const override {
    uint32_t f = (1U << VIRTIO_BLK_F_SIZE_MAX) | (1U << VIRTIO_BLK_F_SEG_MAX) |
                 (1U << VIRTIO_BLK_F_BLK_SIZE) | (1U << VIRTIO_BLK_F_FLUSH);
    if (readonly_) f |= (1U << VIRTIO_BLK_F_RO);
    return f;
  }

  uint32_t read_config32(uint32_t cfg_off) const override {
    uint8_t cfg[64]{};
    for (int i = 0; i < 8; ++i) cfg[i] = uint8_t((capacity_sectors_ >> (8 * i)) & 0xFFU);
    uint32_t sz_max = BLK_SIZE_MAX;
    std::memcpy(cfg + 0x08, &sz_max, 4);
    uint32_t seg_max = BLK_SEG_MAX;
    std::memcpy(cfg + 0x0C, &seg_max, 4);
    uint32_t blk_sz = BLK_SECTOR_SZ;
    std::memcpy(cfg + 0x14, &blk_sz, 4);
    if (cfg_off + 4 > sizeof(cfg)) return 0;
    uint32_t val = 0;
    std::memcpy(&val, cfg + cfg_off, 4);
    return val;
  }

  QueueProcessResult on_queue_notify(uint32_t qidx, bool &irq_set_written) override {
    irq_set_written = false;
    if (qidx != 0) return QueueProcessResult::Ok;
    auto &q = queues_[0];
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
      std::fprintf(stderr, "[uvhs_virtiod] malformed blk avail ring: pending=%u > queue_num=%u\n",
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

    for (uint16_t processed = 0; processed < pending; ++processed) {
      const uint16_t ring_slot = q.last_avail_idx % uint16_t(q.num);
      const uint16_t desc_head = avail_buf[2U + ring_slot];

      uint32_t used_len = 0;
      ReqOutcome rc = collect_chain(q, desc_head, desc_table, chain);
      if (rc == ReqOutcome::Ok) {
        rc = handle_blk_request(chain, used_len);
      }
      if (rc != ReqOutcome::Ok || !publish_used_elem(q, desc_head, used_len)) {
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

private:
  ReqOutcome handle_blk_request(const std::vector<VirtqDesc> &chain, uint32_t &used_len_out) {
    used_len_out = 0;
    if (chain.empty()) return ReqOutcome::Malformed;

    std::vector<ByteSeg> rd_segs;
    std::vector<ByteSeg> wr_segs;
    uint64_t rd_total = 0;
    uint64_t wr_total = 0;
    bool seen_write = false;

    for (const auto &d : chain) {
      if (d.flags & VIRTQ_DESC_F_WRITE) {
        seen_write = true;
        if (d.len > 0) {
          if (d.len > MAX_BLK_WR_STREAM || wr_total > MAX_BLK_WR_STREAM - d.len) {
            return ReqOutcome::Malformed;
          }
          push_coalesced_seg(wr_segs, d.addr, d.len);
          wr_total += d.len;
        }
      } else {
        if (seen_write) return ReqOutcome::Malformed;
        if (d.len > 0) {
          if (d.len > MAX_BLK_RD_STREAM || rd_total > MAX_BLK_RD_STREAM - d.len) {
            return ReqOutcome::Malformed;
          }
          push_coalesced_seg(rd_segs, d.addr, d.len);
          rd_total += d.len;
        }
      }
    }

    if (rd_total < sizeof(VirtioBlkReqHdr) || wr_total < 1ULL) {
      return ReqOutcome::Malformed;
    }

    const uint64_t out_bytes = rd_total - sizeof(VirtioBlkReqHdr);
    const uint64_t in_bytes  = wr_total - 1ULL;
    if (out_bytes > MAX_BLK_REQ_BYTES || in_bytes > MAX_BLK_REQ_BYTES) {
      return ReqOutcome::Malformed;
    }

    VirtioBlkReqHdr hdr{};
    if (!stream_read_dma(rd_segs, 0, reinterpret_cast<uint8_t *>(&hdr), sizeof(hdr), &wr_segs)) {
      return ReqOutcome::DmaError;
    }

    uint8_t blk_status = VIRTIO_BLK_S_OK;
    uint64_t in_written_prefix = 0;

    if (hdr.type == VIRTIO_BLK_T_IN) {
      if (out_bytes != 0 || in_bytes == 0 || (in_bytes % BLK_SECTOR_SZ) != 0) {
        blk_status = VIRTIO_BLK_S_IOERR;
      } else {
        const uint64_t nsectors = in_bytes / BLK_SECTOR_SZ;
        if (hdr.sector >= capacity_sectors_ || nsectors > (capacity_sectors_ - hdr.sector)) {
          blk_status = VIRTIO_BLK_S_IOERR;
        } else {
          const uint64_t base_byte_off = hdr.sector * BLK_SECTOR_SZ;
          std::vector<uint8_t> buf(std::min<uint64_t>(in_bytes, BLK_SIZE_MAX));
          uint64_t done = 0;
          while (done < in_bytes) {
            const size_t chunk = size_t(std::min<uint64_t>(buf.size(), in_bytes - done));
            size_t got = 0;
            while (got < chunk) {
              ssize_t n = ::pread(img_fd_, buf.data() + got, chunk - got,
                                  off_t(base_byte_off + done + got));
              if (n < 0 && errno == EINTR) continue;
              if (n <= 0) { blk_status = VIRTIO_BLK_S_IOERR; break; }
              got += size_t(n);
            }
            if (blk_status != VIRTIO_BLK_S_OK) break;
            if (!stream_write_dma(wr_segs, done, buf.data(), chunk)) {
              return ReqOutcome::DmaError;
            }
            done += chunk;
            in_written_prefix = done;
          }
          if (blk_status == VIRTIO_BLK_S_OK) {
            total_read_bytes_ += in_bytes;
          }
        }
      }
    } else if (hdr.type == VIRTIO_BLK_T_OUT) {
      if (readonly_ || in_bytes != 0 || out_bytes == 0 || (out_bytes % BLK_SECTOR_SZ) != 0) {
        blk_status = VIRTIO_BLK_S_IOERR;
      } else {
        const uint64_t nsectors = out_bytes / BLK_SECTOR_SZ;
        if (hdr.sector >= capacity_sectors_ || nsectors > (capacity_sectors_ - hdr.sector)) {
          blk_status = VIRTIO_BLK_S_IOERR;
        } else {
          std::vector<uint8_t> buf(static_cast<size_t>(out_bytes));
          if (!stream_read_dma(rd_segs, sizeof(VirtioBlkReqHdr), buf.data(), buf.size(), &wr_segs)) {
            return ReqOutcome::DmaError;
          }
          const uint64_t base_byte_off = hdr.sector * BLK_SECTOR_SZ;
          size_t put = 0;
          while (put < buf.size()) {
            ssize_t n = ::pwrite(img_fd_, buf.data() + put, buf.size() - put,
                                 off_t(base_byte_off + put));
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) { blk_status = VIRTIO_BLK_S_IOERR; break; }
            put += size_t(n);
          }
          if (blk_status == VIRTIO_BLK_S_OK && !(drv_features_lo_ & (1U << VIRTIO_BLK_F_FLUSH))) {
            if (::fdatasync(img_fd_) != 0) {
              blk_status = VIRTIO_BLK_S_IOERR;
            }
          }
          if (blk_status == VIRTIO_BLK_S_OK) {
            total_write_bytes_ += out_bytes;
          }
        }
      }
    } else if (hdr.type == VIRTIO_BLK_T_FLUSH) {
      if (out_bytes != 0 || in_bytes != 0) {
        blk_status = VIRTIO_BLK_S_IOERR;
      } else if (::fdatasync(img_fd_) != 0) {
        blk_status = VIRTIO_BLK_S_IOERR;
      }
    } else if (hdr.type == VIRTIO_BLK_T_GET_ID) {
      static constexpr char kDiskId[20] = "uvhs-virtio-blk0";
      if (out_bytes != 0) {
        blk_status = VIRTIO_BLK_S_IOERR;
      } else if (in_bytes > 0) {
        const size_t n = size_t(std::min<uint64_t>(sizeof(kDiskId), in_bytes));
        if (!stream_write_dma(wr_segs, 0, reinterpret_cast<const uint8_t *>(kDiskId), n)) {
          return ReqOutcome::DmaError;
        }
        in_written_prefix = n;
      }
    } else {
      blk_status = VIRTIO_BLK_S_UNSUPP;
    }

    if (in_written_prefix < in_bytes) {
      static const std::vector<uint8_t> kZeroBuf(BLK_SIZE_MAX, 0);
      uint64_t pos = in_written_prefix;
      while (pos < in_bytes) {
        const size_t chunk = size_t(std::min<uint64_t>(kZeroBuf.size(), in_bytes - pos));
        if (!stream_write_dma(wr_segs, pos, kZeroBuf.data(), chunk)) {
          return ReqOutcome::DmaError;
        }
        pos += chunk;
      }
    }

    if (!stream_write_dma(wr_segs, wr_total - 1ULL, &blk_status, 1)) {
      return ReqOutcome::DmaError;
    }
    used_len_out = uint32_t(wr_total);
    total_blk_reqs_++;
    if (verbose_) {
      std::fprintf(stderr, "[uvhs_virtiod] blk req #%llu type=%u sector=%llu rd=%llu wr=%llu status=%u used_len=%u\n",
                   (unsigned long long)total_blk_reqs_, hdr.type, (unsigned long long)hdr.sector,
                   (unsigned long long)rd_total, (unsigned long long)wr_total,
                   blk_status, used_len_out);
    }
    return ReqOutcome::Ok;
  }

  int img_fd_ = -1;
  uint64_t img_bytes_ = 0;
  uint64_t capacity_sectors_ = 0;
  bool readonly_ = false;
  uint64_t total_blk_reqs_ = 0;
  uint64_t total_read_bytes_ = 0;
  uint64_t total_write_bytes_ = 0;
};

} // namespace uvhs_io

#endif // UVHS_VIRTIO_BLK_H_
