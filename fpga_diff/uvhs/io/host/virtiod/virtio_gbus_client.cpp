#include "virtio_gbus_client.h"
#include "../common/gbus_rpc_proto.h"

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <unistd.h>

namespace uvhs_io {

namespace {

constexpr size_t DMA_ALIGN_BYTES = 32;
constexpr size_t DMA_MAX_CHUNK_BYTES = 262144; // 256 KiB (<= 0x7ffe0 UVHS SDK cap)
constexpr uint64_t DMA_WIRE_ADDR_LIMIT = 0x100000000ULL; // 32-bit coherent DMA bridge limit

// Atomic single-beat byte-masked 64-bit coherent write CSRs
constexpr uint64_t CSR_VIO_SWRITE_ADDR    = 0x5030ULL;
constexpr uint64_t CSR_VIO_SWRITE_DATA_LO = 0x5034ULL;
constexpr uint64_t CSR_VIO_SWRITE_DATA_HI = 0x5038ULL;
constexpr uint64_t CSR_VIO_SWRITE_CTRL    = 0x503CULL;

// 256 MiB paged DMA window CSR (0x5040): maps 28-bit uvw_general_bus M00
// offsets [0x0000_0000, 0x0FFF_FFFF] onto {dma_win_hi[3:0], off[27:0]}.
constexpr uint64_t CSR_VIO_DMA_WIN        = 0x5040ULL;
constexpr uint32_t DMA_WIN_SUPPORTED_BIT  = 1U << 31;
constexpr uint64_t DMA_WIN_SIZE_BYTES     = 0x10000000ULL; // 256 MiB
constexpr uint64_t DMA_WIN_OFFSET_MASK    = DMA_WIN_SIZE_BYTES - 1ULL;
constexpr uint8_t  DMA_WIN_MAX_BANK       = 0x0FU;         // 4-bit bank selector (<4 GiB)

constexpr uint32_t SWRITE_CTRL_GO_BIT     = 1U << 8;
constexpr uint32_t SWRITE_CTRL_DONE_BIT   = 1U << 8;
constexpr uint32_t SWRITE_CTRL_BUSY_BIT   = 1U << 9;
constexpr uint32_t SWRITE_CTRL_BRESP_MASK = 3U << 10;
constexpr uint32_t SWRITE_CTRL_SEQ_SHIFT  = 12U;
constexpr uint32_t SWRITE_CTRL_SEQ_MASK   = 0xFU << SWRITE_CTRL_SEQ_SHIFT;

} // namespace

GBusClient::~GBusClient() { close(); }

bool GBusClient::open(const GBusClientConfig &cfg) {
  std::lock_guard<std::mutex> lk(mu_);
  if (opened_) return true;
  cfg_ = cfg;
  swrite_ops_ = 0;
  bulk_write_ops_ = 0;
  bulk_read_ops_ = 0;
  swrite_seq_ = 0;
  swrite_quarantined_ = false;
  swrite_hw_idle_known_ = false;
  dma_win_enabled_ = false;
  dma_win_valid_ = false;
  dma_win_default_ = 0x08;
  dma_win_cur_ = 0x08;

  uvhs::GbusClientConfig common_cfg;
  if (cfg_.transport == TransportKind::Direct) {
    common_cfg.transport = uvhs::GbusTransport::Direct;
  } else if (cfg_.transport == TransportKind::Broker) {
    common_cfg.transport = uvhs::GbusTransport::Broker;
  } else {
    common_cfg.transport = uvhs::GbusTransport::Mock;
  }
  common_cfg.gbus_host = cfg_.gbus_host;
  common_cfg.sock_path = cfg_.socket_path;
  common_cfg.endpoint = csr_endpoint();
  std::string err;
  if (!gbus_.open(common_cfg, &err)) {
    std::fprintf(stderr, "[gbus_client] %s\n", err.c_str());
    return false;
  }
  opened_ = true;
  return true;
}

void GBusClient::close() {
  std::lock_guard<std::mutex> lk(mu_);
  if (!opened_) return;
  gbus_.close();
  opened_ = false;
}

uvhs::GbusEndpoint GBusClient::csr_endpoint() const {
  uvhs::GbusEndpoint ep;
  ep.proto_inst = cfg_.proto_instance;
  ep.board = cfg_.board;
  ep.fpga = cfg_.csr_fpga;
  ep.instance = cfg_.csr_instance;
  ep.channel = cfg_.dma_channel;
  ep.port = cfg_.dma_port;
  return ep;
}

uvhs::GbusEndpoint GBusClient::dma_endpoint() const {
  uvhs::GbusEndpoint ep;
  ep.proto_inst = cfg_.proto_instance;
  ep.board = cfg_.board;
  ep.fpga = cfg_.dma_fpga;
  ep.instance = cfg_.dma_instance;
  ep.channel = cfg_.dma_channel;
  ep.port = cfg_.dma_port;
  return ep;
}

bool GBusClient::csr_read_words_locked(uint64_t offset, size_t count, std::vector<uint32_t> &out) {
  if (!opened_ || count == 0) return false;

  std::vector<uint8_t> raw;
  if (!gbus_.reg_read_raw(csr_endpoint(), offset, count, raw)) {
    return false;
  }
  if (raw.size() != count * 4) return false;

  out.resize(count);
  for (size_t i = 0; i < count; ++i) {
    out[i] = uvhs::load_le32(raw.data() + i * 4);
  }
  return true;
}

bool GBusClient::csr_read32_locked(uint64_t offset, uint32_t &out) {
  std::vector<uint32_t> w;
  if (!csr_read_words_locked(offset, 1, w)) return false;
  out = w[0];
  return true;
}

bool GBusClient::csr_write_words_locked(uint64_t offset, const uint32_t *words, size_t count) {
  if (!opened_ || count == 0 || words == nullptr) return false;
  std::vector<uint8_t> raw(count * 4);
  for (size_t i = 0; i < count; ++i) {
    uvhs::store_le32(raw.data() + i * 4, words[i]);
  }
  return gbus_.reg_write_raw(csr_endpoint(), offset, count, raw.data(), raw.size());
}

bool GBusClient::csr_write32_locked(uint64_t offset, uint32_t value) {
  return csr_write_words_locked(offset, &value, 1);
}

bool GBusClient::csr_read_words(uint64_t offset, size_t count, std::vector<uint32_t> &out) {
  std::lock_guard<std::mutex> lk(mu_);
  return csr_read_words_locked(offset, count, out);
}

bool GBusClient::csr_read32(uint64_t offset, uint32_t &out) {
  std::lock_guard<std::mutex> lk(mu_);
  return csr_read32_locked(offset, out);
}

bool GBusClient::csr_write_words(uint64_t offset, const uint32_t *words, size_t count) {
  std::lock_guard<std::mutex> lk(mu_);
  return csr_write_words_locked(offset, words, count);
}

bool GBusClient::csr_write32(uint64_t offset, uint32_t value) {
  std::lock_guard<std::mutex> lk(mu_);
  return csr_write32_locked(offset, value);
}

SwriteDrainResult GBusClient::wait_swrite_idle_locked(uint32_t *ctrl_out) {
  const uint32_t limit = (cfg_.swrite_poll_limit > 0) ? cfg_.swrite_poll_limit : 1U;
  for (uint32_t attempt = 0; attempt < limit; ++attempt) {
    uint32_t ctrl = 0;
    if (!csr_read32_locked(CSR_VIO_SWRITE_CTRL, ctrl)) {
      swrite_quarantined_ = true;
      return SwriteDrainResult::TransportError;
    }
    if ((ctrl & SWRITE_CTRL_BUSY_BIT) == 0) {
      swrite_quarantined_ = false;
      if (ctrl_out) *ctrl_out = ctrl;
      return SwriteDrainResult::Idle;
    }
    if (attempt >= 64) {
      ::usleep(10);
    }
  }
  swrite_quarantined_ = true;
  std::fprintf(stderr, "[gbus_client] swrite engine remained busy while waiting for idle (polls=%u)\n",
               limit);
  return SwriteDrainResult::BusyTimeout;
}

SwriteDrainResult GBusClient::drain_swrite() {
  std::lock_guard<std::mutex> lk(mu_);
  if (!opened_) return SwriteDrainResult::TransportError;
  return wait_swrite_idle_locked();
}

bool GBusClient::raw_dma_swrite64_locked(uint64_t wire_addr_aligned8, uint64_t data, uint8_t wstrb) {
  if (wstrb == 0) return true;
  if ((wire_addr_aligned8 & 7ULL) != 0 || wire_addr_aligned8 > 0xFFFFFFFFULL) {
    std::fprintf(stderr, "[gbus_client] raw_dma_swrite64 invalid aligned8 addr=0x%llx\n",
                 (unsigned long long)wire_addr_aligned8);
    return false;
  }

  // On the first SWRITE after open/resync/quarantine, read hardware CTRL to
  // confirm idle and capture any retained completion tag (e.g. --no-reset).
  // After an uninterrupted SWRITE completes in this epoch, we already know
  // hardware is idle with hw_done_seq == swrite_seq_, saving 1 RPC per SWRITE.
  // If an unannounced transient busy/reset caused RTL to ignore the fast-path
  // burst (busy==0 && done==0 && done_seq==0), fall back once to explicit idle
  // wait and retry.
  for (int launch_try = 0; launch_try < 2; ++launch_try) {
    const bool assumed_idle = (launch_try == 0 && swrite_hw_idle_known_ && !swrite_quarantined_);
    uint32_t hw_done_seq = swrite_seq_;
    if (!assumed_idle) {
      uint32_t idle_ctrl = 0;
      if (wait_swrite_idle_locked(&idle_ctrl) != SwriteDrainResult::Idle) {
        swrite_hw_idle_known_ = false;
        return false;
      }
      hw_done_seq = (idle_ctrl & SWRITE_CTRL_SEQ_MASK) >> SWRITE_CTRL_SEQ_SHIFT;
    }

    // Cycle 4-bit sequence tag across 1..15 and guarantee it differs from any
    // hardware completion tag already latched in VIO_SWRITE_CTRL.
    swrite_seq_ = uint8_t((swrite_seq_ % 15U) + 1U);
    if (swrite_seq_ == hw_done_seq) {
      swrite_seq_ = uint8_t((swrite_seq_ % 15U) + 1U);
    }
    const uint32_t seq = swrite_seq_;

    // Launch ADDR(0x5030), DATA_LO(0x5034), DATA_HI(0x5038), CTRL|GO(0x503C)
    // in ONE single 4-word burst CSR write.
    const uint32_t swrite_words[4] = {
        uint32_t(wire_addr_aligned8),
        uint32_t(data & 0xFFFFFFFFULL),
        uint32_t(data >> 32),
        (seq << SWRITE_CTRL_SEQ_SHIFT) | SWRITE_CTRL_GO_BIT | uint32_t(wstrb),
    };
    if (!csr_write_words_locked(CSR_VIO_SWRITE_ADDR, swrite_words, 4)) {
      swrite_quarantined_ = true;
      swrite_hw_idle_known_ = false;
      return false;
    }

    bool retry_with_idle_wait = false;
    const uint32_t limit = (cfg_.swrite_poll_limit > 0) ? cfg_.swrite_poll_limit : 1U;
    for (uint32_t attempt = 0; attempt < limit; ++attempt) {
      uint32_t ctrl = 0;
      if (!csr_read32_locked(CSR_VIO_SWRITE_CTRL, ctrl)) {
        swrite_quarantined_ = true;
        swrite_hw_idle_known_ = false;
        return false;
      }
      const uint32_t done_seq = (ctrl & SWRITE_CTRL_SEQ_MASK) >> SWRITE_CTRL_SEQ_SHIFT;
      if ((ctrl & SWRITE_CTRL_BUSY_BIT) == 0 && (ctrl & SWRITE_CTRL_DONE_BIT) != 0 && done_seq == seq) {
        const uint32_t bresp = (ctrl & SWRITE_CTRL_BRESP_MASK) >> 10;
        if (bresp != 0) {
          std::fprintf(stderr, "[gbus_client] swrite64 bresp=%u seq=%u at addr=0x%llx wstrb=0x%02x\n",
                       bresp, seq, (unsigned long long)wire_addr_aligned8, wstrb);
          swrite_hw_idle_known_ = false;
          return false;
        }
        swrite_ops_++;
        swrite_hw_idle_known_ = true;
        return true;
      }
      if ((ctrl & SWRITE_CTRL_BUSY_BIT) == 0 && done_seq != seq) {
        if (assumed_idle && (ctrl & SWRITE_CTRL_DONE_BIT) == 0 && done_seq == 0) {
          swrite_hw_idle_known_ = false;
          retry_with_idle_wait = true;
          break;
        }
        std::fprintf(stderr, "[gbus_client] swrite64 sequence mismatch: got=%u exp=%u ctrl=0x%08x\n",
                     done_seq, seq, ctrl);
        swrite_quarantined_ = true;
        swrite_hw_idle_known_ = false;
        return false;
      }
      if (attempt >= 64) {
        ::usleep(10);
      }
    }
    if (retry_with_idle_wait) continue;
    swrite_quarantined_ = true;
    swrite_hw_idle_known_ = false;
    std::fprintf(stderr, "[gbus_client] swrite64 timed out seq=%u at addr=0x%llx (polls=%u)\n",
                 seq, (unsigned long long)wire_addr_aligned8, limit);
    return false;
  }
  return false;
}

bool GBusClient::probe_dma_win() {
  std::lock_guard<std::mutex> lk(mu_);
  if (!opened_) return false;
  uint32_t v = 0;
  if (!csr_read32_locked(CSR_VIO_DMA_WIN, v)) return false;
  if ((v & DMA_WIN_SUPPORTED_BIT) != 0U) {
    dma_win_enabled_ = true;
    dma_win_default_ = uint8_t(v & 0xFFU);
    dma_win_cur_     = dma_win_default_;
    dma_win_valid_   = true;
  } else {
    dma_win_enabled_ = false;
    dma_win_valid_   = false;
  }
  return true;
}

bool GBusClient::select_dma_win_locked(uint8_t want_win) {
  if (!dma_win_enabled_) return true;
  if (want_win > DMA_WIN_MAX_BANK) {
    std::fprintf(stderr, "[gbus_client] VIO_DMA_WIN bank 0x%02x exceeds 32-bit bridge limit (max 0x%02x)\n",
                 want_win, DMA_WIN_MAX_BANK);
    dma_win_valid_ = false;
    return false;
  }
  // For the default 256 MiB window (0x08 = 0x8000_0000..0x8FFF_FFFF), an
  // unannounced gbus_rstn resets hardware to dma_win_default_ AND arms
  // host_resync_req (causing the DMA bridge to SLVERR any un-resynced burst).
  // For non-default banks (0x09..0x0F), write & verify CSR_VIO_DMA_WIN.
  if (dma_win_valid_ && dma_win_cur_ == want_win && want_win == dma_win_default_) {
    return true;
  }
  if (!csr_write32_locked(CSR_VIO_DMA_WIN, uint32_t(want_win))) {
    dma_win_valid_ = false;
    return false;
  }
  uint32_t rb = 0;
  if (!csr_read32_locked(CSR_VIO_DMA_WIN, rb) ||
      (rb & DMA_WIN_SUPPORTED_BIT) == 0U ||
      uint8_t(rb & 0xFFU) != want_win) {
    dma_win_valid_ = false;
    std::fprintf(stderr, "[gbus_client] VIO_DMA_WIN verify failed: want=0x%02x got=0x%08x\n",
                 want_win, rb);
    return false;
  }
  dma_win_cur_ = want_win;
  dma_win_valid_ = true;
  return true;
}

bool GBusClient::raw_dma_read_aligned(uint64_t wire_addr, uint8_t *dst, size_t len) {
  if ((wire_addr & (DMA_ALIGN_BYTES - 1)) != 0 || (len & (DMA_ALIGN_BYTES - 1)) != 0) {
    return false;
  }
  if (wire_addr > DMA_WIRE_ADDR_LIMIT || len > DMA_WIRE_ADDR_LIMIT - wire_addr) {
    std::fprintf(stderr, "[gbus_client] raw_dma_read_aligned exceeds 32-bit wire range: addr=0x%llx len=%zu\n",
                 (unsigned long long)wire_addr, len);
    return false;
  }
  for (size_t off = 0; off < len;) {
    const uint64_t cur_addr = wire_addr + off;
    size_t chunk = std::min(DMA_MAX_CHUNK_BYTES, len - off);
    uint64_t xfer_addr = cur_addr;
    if (dma_win_enabled_) {
      const uint64_t win_off = cur_addr & DMA_WIN_OFFSET_MASK;
      const size_t win_rem = size_t(DMA_WIN_SIZE_BYTES - win_off);
      chunk = std::min(chunk, win_rem);
      const uint8_t want_win = uint8_t((cur_addr >> 28) & 0xFFU);
      if (!select_dma_win_locked(want_win)) return false;
      xfer_addr = win_off;
    }
    std::vector<uint8_t> rx;
    if (!gbus_.dma_read_raw(dma_endpoint(), xfer_addr, chunk, rx) || rx.size() != chunk) {
      dma_win_valid_ = false;
      swrite_hw_idle_known_ = false;
      return false;
    }
    std::memcpy(dst + off, rx.data(), chunk);
    bulk_read_ops_++;
    off += chunk;
  }
  return true;
}

bool GBusClient::raw_dma_write_aligned(uint64_t wire_addr, const uint8_t *src, size_t len) {
  if ((wire_addr & (DMA_ALIGN_BYTES - 1)) != 0 || (len & (DMA_ALIGN_BYTES - 1)) != 0) {
    return false;
  }
  if (wire_addr > DMA_WIRE_ADDR_LIMIT || len > DMA_WIRE_ADDR_LIMIT - wire_addr) {
    std::fprintf(stderr, "[gbus_client] raw_dma_write_aligned exceeds 32-bit wire range: addr=0x%llx len=%zu\n",
                 (unsigned long long)wire_addr, len);
    return false;
  }
  for (size_t off = 0; off < len;) {
    const uint64_t cur_addr = wire_addr + off;
    size_t chunk = std::min(DMA_MAX_CHUNK_BYTES, len - off);
    uint64_t xfer_addr = cur_addr;
    if (dma_win_enabled_) {
      const uint64_t win_off = cur_addr & DMA_WIN_OFFSET_MASK;
      const size_t win_rem = size_t(DMA_WIN_SIZE_BYTES - win_off);
      chunk = std::min(chunk, win_rem);
      const uint8_t want_win = uint8_t((cur_addr >> 28) & 0xFFU);
      if (!select_dma_win_locked(want_win)) return false;
      xfer_addr = win_off;
    }
    if (!gbus_.dma_write_raw(dma_endpoint(), xfer_addr, src + off, chunk)) {
      dma_win_valid_ = false;
      swrite_hw_idle_known_ = false;
      return false;
    }
    bulk_write_ops_++;
    off += chunk;
  }
  return true;
}

bool GBusClient::dma_read_gpa(uint64_t gpa, void *dst, size_t len) {
  if (len == 0) return true;
  std::lock_guard<std::mutex> lk(mu_);
  if (!opened_) return false;
  if (gpa < cfg_.dram_base || len > cfg_.dram_size || (gpa - cfg_.dram_base) > (cfg_.dram_size - len)) {
    std::fprintf(stderr, "[gbus_client] dma_read_gpa out of bounds: gpa=0x%llx len=%zu (dram=[0x%llx,+0x%llx))\n",
                 (unsigned long long)gpa, len, (unsigned long long)cfg_.dram_base,
                 (unsigned long long)cfg_.dram_size);
    return false;
  }
  if (gpa < cfg_.dma_base_offset) return false;
  const uint64_t wire_addr = gpa - cfg_.dma_base_offset;
  if (wire_addr > DMA_WIRE_ADDR_LIMIT || len > DMA_WIRE_ADDR_LIMIT - wire_addr) {
    std::fprintf(stderr, "[gbus_client] dma_read_gpa exceeds 32-bit wire limit: wire=0x%llx len=%zu\n",
                 (unsigned long long)wire_addr, len);
    return false;
  }
  const uint64_t aligned_start = wire_addr & ~(uint64_t(DMA_ALIGN_BYTES) - 1);
  const uint64_t aligned_end = (wire_addr + len + DMA_ALIGN_BYTES - 1) & ~(uint64_t(DMA_ALIGN_BYTES) - 1);
  if (aligned_end > DMA_WIRE_ADDR_LIMIT) return false;
  const size_t aligned_len = size_t(aligned_end - aligned_start);
  const size_t head_pad = size_t(wire_addr - aligned_start);

  if (head_pad == 0 && aligned_len == len) {
    return raw_dma_read_aligned(aligned_start, static_cast<uint8_t *>(dst), len);
  }
  std::vector<uint8_t> bounce(aligned_len);
  if (!raw_dma_read_aligned(aligned_start, bounce.data(), aligned_len)) return false;
  std::memcpy(dst, bounce.data() + head_pad, len);
  return true;
}

bool GBusClient::dma_write_gpa(uint64_t gpa, const void *src, size_t len) {
  if (len == 0) return true;
  std::lock_guard<std::mutex> lk(mu_);
  if (!opened_) return false;
  if (gpa < cfg_.dram_base || len > cfg_.dram_size || (gpa - cfg_.dram_base) > (cfg_.dram_size - len)) {
    std::fprintf(stderr, "[gbus_client] dma_write_gpa out of bounds: gpa=0x%llx len=%zu (dram=[0x%llx,+0x%llx))\n",
                 (unsigned long long)gpa, len, (unsigned long long)cfg_.dram_base,
                 (unsigned long long)cfg_.dram_size);
    return false;
  }
  if (gpa < cfg_.dma_base_offset) return false;

  uint64_t cur_addr = gpa - cfg_.dma_base_offset;
  if (cur_addr > DMA_WIRE_ADDR_LIMIT || len > DMA_WIRE_ADDR_LIMIT - cur_addr) {
    std::fprintf(stderr, "[gbus_client] dma_write_gpa exceeds 32-bit wire limit: wire=0x%llx len=%zu\n",
                 (unsigned long long)cur_addr, len);
    return false;
  }
  const uint8_t *cur_src = static_cast<const uint8_t *>(src);
  size_t rem = len;

  // Emit arbitrary unaligned/sub-32B bytes via atomic byte-masked 64-bit
  // coherent CSR writes (ZERO read-modify-write, immune to concurrent CPU writes).
  auto emit_swrite_bytes = [&](size_t count) -> bool {
    while (count > 0) {
      const uint64_t aligned8 = cur_addr & ~7ULL;
      const size_t lane_off = size_t(cur_addr - aligned8);
      const size_t take = std::min(count, size_t(8) - lane_off);
      uint64_t wdata = 0;
      uint8_t wstrb = 0;
      for (size_t b = 0; b < take; ++b) {
        wdata |= uint64_t(cur_src[b]) << (8U * (lane_off + b));
        wstrb |= uint8_t(1U << (lane_off + b));
      }
      if (!raw_dma_swrite64_locked(aligned8, wdata, wstrb)) return false;
      cur_addr += take;
      cur_src += take;
      count -= take;
      rem -= take;
    }
    return true;
  };

  // 1) Head unaligned bytes up to the next 32-byte boundary
  const size_t misalign = size_t(cur_addr & (DMA_ALIGN_BYTES - 1));
  if (misalign != 0) {
    const size_t head = std::min(rem, DMA_ALIGN_BYTES - misalign);
    if (!emit_swrite_bytes(head)) return false;
  }

  // 2) Bulk 32-byte-aligned full chunks via gbus_dma_write
  const size_t bulk = rem & ~size_t(DMA_ALIGN_BYTES - 1);
  if (bulk > 0) {
    if (!raw_dma_write_aligned(cur_addr, cur_src, bulk)) return false;
    cur_addr += bulk;
    cur_src += bulk;
    rem -= bulk;
  }

  // 3) Tail unaligned bytes (< 32 bytes)
  if (rem > 0) {
    if (!emit_swrite_bytes(rem)) return false;
  }
  return true;
}

} // namespace uvhs_io
