#include "Vtb_virtio_top.h"
#include "verilated.h"
#include "../host/common/gbus_rpc_proto.h"

#include <algorithm>
#include <array>
#include <cassert>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <functional>
#include <memory>
#include <poll.h>
#include <random>
#include <string>
#include <sys/socket.h>
#include <sys/un.h>
#include <tuple>
#include <unistd.h>
#include <utility>
#include <vector>

namespace {

// ---- Self-contained SHA-256 for E2E byte-exact verification ----
struct Sha256 {
  uint32_t h[8] = {0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
                   0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u};
  uint64_t total_bits = 0;
  uint8_t buf[64]{};
  size_t buf_len = 0;

  static inline uint32_t rotr(uint32_t x, uint32_t n) { return (x >> n) | (x << (32 - n)); }

  void process_block(const uint8_t blk[64]) {
    static constexpr uint32_t K[64] = {
        0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
        0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
        0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
        0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
        0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
        0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
        0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
        0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u, 0x90befffaU, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u,
    };
    uint32_t w[64];
    for (int i = 0; i < 16; ++i) {
      w[i] = (uint32_t(blk[4 * i]) << 24) | (uint32_t(blk[4 * i + 1]) << 16) |
             (uint32_t(blk[4 * i + 2]) << 8) | uint32_t(blk[4 * i + 3]);
    }
    for (int i = 16; i < 64; ++i) {
      uint32_t s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
      uint32_t s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
    for (int i = 0; i < 64; ++i) {
      uint32_t t1 = hh + (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) + ((e & f) ^ ((~e) & g)) + K[i] + w[i];
      uint32_t t2 = (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
      hh = g; g = f; f = e; e = d + t1;
      d = c; c = b; b = a; a = t1 + t2;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
  }

  void update(const uint8_t *data, size_t len) {
    total_bits += uint64_t(len) * 8ULL;
    size_t i = 0;
    if (buf_len > 0) {
      while (i < len && buf_len < 64) buf[buf_len++] = data[i++];
      if (buf_len == 64) { process_block(buf); buf_len = 0; }
    }
    while (i + 64 <= len) { process_block(data + i); i += 64; }
    while (i < len) buf[buf_len++] = data[i++];
  }

  std::string hex() {
    uint64_t bits = total_bits;
    uint8_t pad = 0x80, z = 0, len_be[8];
    update(&pad, 1);
    while (buf_len != 56) update(&z, 1);
    for (int i = 0; i < 8; ++i) len_be[7 - i] = uint8_t((bits >> (8 * i)) & 0xFF);
    update(len_be, 8);
    char out[65];
    for (int i = 0; i < 8; ++i) std::snprintf(out + 8 * i, 9, "%08x", h[i]);
    out[64] = '\0';
    return std::string(out);
  }
};

static std::string sha256_bytes(const uint8_t *p, size_t n) {
  Sha256 s;
  s.update(p, n);
  return s.hex();
}

// ---- Simulated Coherent AXI4 RAM Slave on cpu_clk (backpressure + OoO + W-before-AW) ----
struct CoherentAxi4Ram {
  static constexpr uint64_t BASE_ADDR = 0x80000000ULL;
  std::vector<uint8_t> mem;
  bool stress_random = false, stall_w = false, stall_aw = false, stall_ar = false;
  bool w_before_aw_mode = false, check_valid_stability = false;
  bool prev_aw_valid = false, prev_w_valid = false, prev_ar_valid = false;
  std::mt19937_64 rng{0x123456789ABCDEFULL};

  struct WBeat { uint64_t data; uint8_t strb, last; };
  struct AwEntry { uint8_t id; uint64_t addr; uint8_t len, size, burst, beats_done = 0; bool oob_err = false; };
  struct BEntry { uint8_t id, resp; int delay; };
  struct RdEntry { uint8_t id; uint64_t addr; uint8_t len, size, burst, beat_idx = 0; int delay = 0; };

  uint64_t aw_accept_count = 0, w_accept_count = 0, ar_accept_count = 0;
  std::deque<WBeat> early_w_q;
  std::deque<AwEntry> aw_q;
  std::vector<BEntry> b_q;
  std::vector<RdEntry> r_q;
  bool cur_b_valid = false, cur_r_valid = false;
  uint8_t cur_b_id = 0, cur_b_resp = 0, cur_r_id = 0, cur_r_resp = 0, cur_r_last = 0;
  uint64_t cur_r_data = 0;

  explicit CoherentAxi4Ram(size_t bytes) : mem(bytes, 0) {}

  void reset() {
    aw_q.clear(); early_w_q.clear(); b_q.clear(); r_q.clear();
    cur_b_valid = cur_r_valid = false;
  }

  bool addr_in_range(uint64_t addr) const {
    return (addr >= BASE_ADDR) && ((addr - BASE_ADDR) + 8 <= mem.size());
  }

  uint64_t read64_mem(uint64_t addr) const {
    if (!addr_in_range(addr)) return 0xDEADBEEFDEADBEEFULL;
    uint64_t v = 0;
    std::memcpy(&v, mem.data() + (addr - BASE_ADDR), 8);
    return v;
  }

  bool write64_mem(uint64_t addr, uint64_t data, uint8_t strb) {
    if (!addr_in_range(addr)) return (strb == 0);
    size_t off = size_t(addr - BASE_ADDR);
    for (int b = 0; b < 8; ++b) {
      if (strb & (1u << b)) mem[off + b] = uint8_t((data >> (8 * b)) & 0xFF);
    }
    return true;
  }

  struct Captured {
    bool rstn, aw_fire, w_fire, ar_fire, b_fire, r_fire;
    uint8_t awid, awlen, awsize, awburst, wstrb, wlast, arid, arlen, arsize, arburst;
    uint64_t awaddr, wdata, araddr;
  };

  Captured pre_posedge(Vtb_virtio_top *dut) {
    bool allow_aw = false, allow_w = false;
    if (w_before_aw_mode) {
      bool have_wlast = (!early_w_q.empty() && early_w_q.back().last != 0);
      bool wlast_now  = (dut->dma_m_wvalid != 0 && dut->dma_m_wlast != 0);
      allow_w  = !stall_w  && !have_wlast && early_w_q.size() < 32 && (!stress_random || (rng() % 3 != 0));
      allow_aw = !stall_aw && aw_q.size() < 8 && (have_wlast || wlast_now) && (!stress_random || (rng() % 3 != 0));
    } else {
      allow_aw = !stall_aw && aw_q.size() < 8 && (!stress_random || (rng() % 3 != 0));
      allow_w  = !stall_w  && !aw_q.empty() && (!stress_random || (rng() % 3 != 0));
    }
    bool allow_ar = !stall_ar && r_q.size() < 8 && (!stress_random || (rng() % 3 != 0));
    dut->dma_m_awready = allow_aw ? 1 : 0;
    dut->dma_m_wready  = allow_w  ? 1 : 0;
    dut->dma_m_arready = allow_ar ? 1 : 0;
    dut->dma_m_bvalid = cur_b_valid ? 1 : 0; dut->dma_m_bid = cur_b_id; dut->dma_m_bresp = cur_b_resp;
    dut->dma_m_rvalid = cur_r_valid ? 1 : 0; dut->dma_m_rid = cur_r_id; dut->dma_m_rdata = cur_r_data;
    dut->dma_m_rresp  = cur_r_resp;          dut->dma_m_rlast = cur_r_last;
    dut->eval();

    if (check_valid_stability && dut->cpu_rstn) {
      if (prev_aw_valid) assert(dut->dma_m_awvalid == 1);
      if (prev_w_valid)  assert(dut->dma_m_wvalid  == 1);
      if (prev_ar_valid) assert(dut->dma_m_arvalid == 1);
    }
    Captured c{};
    c.rstn    = (dut->cpu_rstn != 0);
    c.aw_fire = dut->dma_m_awvalid && dut->dma_m_awready;
    c.w_fire  = dut->dma_m_wvalid  && dut->dma_m_wready;
    c.ar_fire = dut->dma_m_arvalid && dut->dma_m_arready;
    c.b_fire  = cur_b_valid && dut->dma_m_bready;
    c.r_fire  = cur_r_valid && dut->dma_m_rready;
    c.awid = dut->dma_m_awid; c.awaddr = dut->dma_m_awaddr; c.awlen = dut->dma_m_awlen;
    c.awsize = dut->dma_m_awsize; c.awburst = dut->dma_m_awburst;
    c.wdata = dut->dma_m_wdata; c.wstrb = dut->dma_m_wstrb; c.wlast = dut->dma_m_wlast;
    c.arid = dut->dma_m_arid; c.araddr = dut->dma_m_araddr; c.arlen = dut->dma_m_arlen;
    c.arsize = dut->dma_m_arsize; c.arburst = dut->dma_m_arburst;
    prev_aw_valid = dut->dma_m_awvalid && !dut->dma_m_awready;
    prev_w_valid  = dut->dma_m_wvalid  && !dut->dma_m_wready;
    prev_ar_valid = dut->dma_m_arvalid && !dut->dma_m_arready;
    return c;
  }

  void on_posedge(const Captured &c) {
    if (!c.rstn) { reset(); prev_aw_valid = prev_w_valid = prev_ar_valid = false; return; }
    if (c.aw_fire) {
      aw_accept_count++;
      aw_q.push_back(AwEntry{c.awid, c.awaddr, c.awlen, c.awsize, c.awburst});
    }
    if (c.w_fire) {
      w_accept_count++;
      early_w_q.push_back(WBeat{c.wdata, c.wstrb, c.wlast});
    }
    while (!aw_q.empty() && !early_w_q.empty()) {
      AwEntry &e = aw_q.front();
      WBeat wb = early_w_q.front();
      early_w_q.pop_front();
      uint64_t beat_addr = e.addr + ((e.burst == 1) ? (uint64_t(e.beats_done) << e.size) : 0ULL);
      if (!write64_mem(beat_addr & ~7ULL, wb.data, wb.strb)) e.oob_err = true;
      assert(bool(wb.last) == (e.beats_done == e.len));
      e.beats_done++;
      if (wb.last) {
        b_q.push_back(BEntry{e.id, uint8_t(e.oob_err ? 2u : 0u), stress_random ? int(rng() % 6) : 0});
        aw_q.pop_front();
      }
    }
    if (c.ar_fire) {
      ar_accept_count++;
      r_q.push_back(RdEntry{c.arid, c.araddr, c.arlen, c.arsize, c.arburst, 0, stress_random ? int(rng() % 5) : 0});
    }
    if (c.b_fire) cur_b_valid = false;
    for (auto &be : b_q) if (be.delay > 0) be.delay--;
    if (!cur_b_valid && !b_q.empty()) {
      std::vector<size_t> ready;
      for (size_t i = 0; i < b_q.size(); ++i) {
        if (b_q[i].delay > 0) continue;
        bool older = false;
        for (size_t j = 0; j < i; ++j) if (b_q[j].id == b_q[i].id) { older = true; break; }
        if (!older) ready.push_back(i);
      }
      if (!ready.empty()) {
        size_t pick = stress_random ? ready[rng() % ready.size()] : ready[0];
        cur_b_valid = true; cur_b_id = b_q[pick].id; cur_b_resp = b_q[pick].resp;
        b_q.erase(b_q.begin() + pick);
      }
    }
    if (c.r_fire) cur_r_valid = false;
    for (auto &re : r_q) if (re.delay > 0) re.delay--;
    if (!cur_r_valid && !r_q.empty()) {
      std::vector<size_t> ready;
      for (size_t i = 0; i < r_q.size(); ++i) {
        if (r_q[i].delay > 0) continue;
        bool older = false;
        for (size_t j = 0; j < i; ++j) if (r_q[j].id == r_q[i].id) { older = true; break; }
        if (!older) ready.push_back(i);
      }
      if (!ready.empty()) {
        size_t pick = stress_random ? ready[rng() % ready.size()] : ready[0];
        RdEntry &re = r_q[pick];
        uint64_t beat_addr = re.addr + ((re.burst == 1) ? (uint64_t(re.beat_idx) << re.size) : 0ULL);
        cur_r_valid = true; cur_r_id = re.id; cur_r_data = read64_mem(beat_addr & ~7ULL);
        cur_r_resp = addr_in_range(beat_addr & ~7ULL) ? 0u : 2u;
        cur_r_last = (re.beat_idx == re.len) ? 1 : 0;
        re.beat_idx++;
        if (cur_r_last) r_q.erase(r_q.begin() + pick);
        else if (stress_random) re.delay = int(rng() % 3);
      }
    }
  }
};

// ---- Dual-Clock Async Simulation Harness ----
struct SimHarness {
  std::unique_ptr<Vtb_virtio_top> dut;
  CoherentAxi4Ram ram;

  uint64_t sim_time = 0, next_gbus_edge = 7, next_cpu_edge = 11;
  bool cpu_clk_gated = false, gbus_clk_gated = false, auto_gate_cpu = false;
  uint64_t cpu_cycle_count = 0, gbus_cycle_count = 0;

  // Dummy CFG slave (m0 of peri_demux)
  uint64_t cfg_last_waddr = 0, cfg_last_wdata = 0, cfg_rdata = 0;
  uint32_t cfg_wr_count = 0, cfg_rd_count = 0;
  bool cfg_require_w_before_aw = false, cfg_w_seen = false, cfg_aw_seen = false;
  bool cfg_b_pending = false, cfg_r_pending = false;
  uint8_t cfg_bid = 0, cfg_rid = 0;

  explicit SimHarness(size_t ram_bytes) : dut(std::make_unique<Vtb_virtio_top>()), ram(ram_bytes) {
    dut->gbus_clk = dut->gbus_rstn = dut->cpu_rstn_gbus = dut->cpu_clk = dut->cpu_rstn = 0;
    dut->gbd_wen = dut->gbd_ren = dut->gbd_addr = dut->gbd_wdata = 0;
    dut->cpu_axi_awvalid = dut->cpu_axi_wvalid = dut->cpu_axi_bready = dut->cpu_axi_arvalid = dut->cpu_axi_rready = 0;
    dut->cfg_axi_awready = dut->cfg_axi_wready = dut->cfg_axi_arready = 1;
    dut->cfg_axi_bvalid = dut->cfg_axi_rvalid = 0;
    dut->dma_s_awvalid = dut->dma_s_wvalid = dut->dma_s_bready = dut->dma_s_arvalid = dut->dma_s_rready = 0;
    dut->dma_m_awready = dut->dma_m_wready = dut->dma_m_bvalid = dut->dma_m_arready = dut->dma_m_rvalid = 0;
    dut->tb_force_vio_valid_en = dut->tb_force_vio_awvalid = dut->tb_force_vio_arvalid = 0;
    dut->eval();
  }

  struct CpuAxiTxn {
    bool active = false, is_write = false, aw_sent = false, ar_sent = false, done = false;
    uint32_t addr = 0;
    uint8_t id = 0, size = 2, len = 0, burst = 1, resp = 0;
    std::vector<uint64_t> wdata, rdata;
    std::vector<uint8_t> wstrb;
    size_t w_idx = 0;

    void start_write(uint32_t a, uint8_t sz, const std::vector<uint64_t> &wd,
                     const std::vector<uint8_t> &ws, uint8_t tid = 1, uint8_t b = 1) {
      active = true; is_write = true; addr = a; size = sz; id = tid; burst = b;
      len = uint8_t(wd.size() - 1); wdata = wd; wstrb = ws; rdata.clear();
      aw_sent = false; w_idx = 0; done = false; resp = 0xFF;
    }
    void start_read(uint32_t a, uint8_t sz, uint8_t nbeats, uint8_t tid = 2, uint8_t b = 1) {
      active = true; is_write = false; addr = a; size = sz; id = tid; burst = b;
      len = uint8_t(nbeats - 1); rdata.clear(); ar_sent = false; done = false; resp = 0xFF;
    }
  };

  struct CfgCap {
    bool rstn, aw_fire, w_last_fire, b_fire, ar_fire, r_fire;
    uint32_t awaddr, araddr;
    uint64_t wdata;
    uint8_t awid, arid;
  };

  CfgCap cfg_pre_posedge() {
    if (cfg_require_w_before_aw) {
      dut->cfg_axi_wready  = (!cfg_w_seen && !cfg_b_pending) ? 1 : 0;
      dut->cfg_axi_awready = (cfg_w_seen && !cfg_aw_seen && !cfg_b_pending) ? 1 : 0;
    } else {
      dut->cfg_axi_awready = dut->cfg_axi_wready = 1;
    }
    dut->cfg_axi_arready = 1;
    dut->cfg_axi_bvalid = cfg_b_pending ? 1 : 0; dut->cfg_axi_bid = cfg_bid; dut->cfg_axi_bresp = 0;
    dut->cfg_axi_rvalid = cfg_r_pending ? 1 : 0; dut->cfg_axi_rid = cfg_rid; dut->cfg_axi_rdata = cfg_rdata;
    dut->cfg_axi_rresp  = 0;                     dut->cfg_axi_rlast = 1;
    dut->eval();
    return CfgCap{dut->cpu_rstn != 0,
                  bool(dut->cfg_axi_awvalid && dut->cfg_axi_awready),
                  bool(dut->cfg_axi_wvalid && dut->cfg_axi_wready && dut->cfg_axi_wlast),
                  bool(cfg_b_pending && dut->cfg_axi_bready),
                  bool(dut->cfg_axi_arvalid && dut->cfg_axi_arready),
                  bool(cfg_r_pending && dut->cfg_axi_rready),
                  dut->cfg_axi_awaddr, dut->cfg_axi_araddr, dut->cfg_axi_wdata,
                  dut->cfg_axi_awid, dut->cfg_axi_arid};
  }

  void cfg_slave_step(const CfgCap &c) {
    if (!c.rstn) { cfg_b_pending = cfg_r_pending = cfg_w_seen = cfg_aw_seen = false; return; }
    if (c.aw_fire) { cfg_last_waddr = c.awaddr; cfg_bid = c.awid; cfg_aw_seen = true; }
    if (c.w_last_fire) { cfg_last_wdata = c.wdata; cfg_w_seen = true; }
    if (cfg_aw_seen && cfg_w_seen && !cfg_b_pending) {
      cfg_wr_count++; cfg_b_pending = true; cfg_aw_seen = cfg_w_seen = false;
    } else if (c.b_fire) {
      cfg_b_pending = false;
    }
    if (c.ar_fire) {
      cfg_rid = c.arid; cfg_rdata = 0xCAFE000000000000ULL | uint64_t(c.araddr);
      cfg_rd_count++; cfg_r_pending = true;
    } else if (c.r_fire) {
      cfg_r_pending = false;
    }
  }

  void drive_cpu_axi(CpuAxiTxn &tx) {
    if (!tx.active || tx.done) {
      dut->cpu_axi_awvalid = dut->cpu_axi_wvalid = dut->cpu_axi_bready =
          dut->cpu_axi_arvalid = dut->cpu_axi_rready = 0;
      return;
    }
    if (tx.is_write) {
      dut->cpu_axi_awvalid = tx.aw_sent ? 0 : 1; dut->cpu_axi_awid = tx.id;
      dut->cpu_axi_awaddr = tx.addr & 0x7FFFFFFFu; dut->cpu_axi_awlen = tx.len;
      dut->cpu_axi_awsize = tx.size; dut->cpu_axi_awburst = tx.burst;
      dut->cpu_axi_wvalid = (tx.w_idx < tx.wdata.size()) ? 1 : 0;
      if (tx.w_idx < tx.wdata.size()) {
        dut->cpu_axi_wdata = tx.wdata[tx.w_idx];
        dut->cpu_axi_wstrb = tx.wstrb[tx.w_idx];
        dut->cpu_axi_wlast = (tx.w_idx + 1 == tx.wdata.size()) ? 1 : 0;
      }
      dut->cpu_axi_bready = 1; dut->cpu_axi_arvalid = dut->cpu_axi_rready = 0;
    } else {
      dut->cpu_axi_awvalid = dut->cpu_axi_wvalid = dut->cpu_axi_bready = 0;
      dut->cpu_axi_arvalid = tx.ar_sent ? 0 : 1; dut->cpu_axi_arid = tx.id;
      dut->cpu_axi_araddr = tx.addr & 0x7FFFFFFFu; dut->cpu_axi_arlen = tx.len;
      dut->cpu_axi_arsize = tx.size; dut->cpu_axi_arburst = tx.burst;
      dut->cpu_axi_rready = 1;
    }
  }

  void step_event_with_cpu(CpuAxiTxn *tx = nullptr) {
    uint64_t t = std::min(next_gbus_edge, next_cpu_edge);
    sim_time = t;
    bool gbus_edge = (t == next_gbus_edge), cpu_edge = (t == next_cpu_edge);

    if (cpu_edge) {
      next_cpu_edge += 11;
      bool gated = cpu_clk_gated || (auto_gate_cpu && dut->cpu_rstn && ((gbus_cycle_count % 64) >= 48));
      if (!gated) {
        if (dut->cpu_clk == 0) {
          if (tx) drive_cpu_axi(*tx);
          auto ram_cap = ram.pre_posedge(dut.get());
          auto cfg_cap = cfg_pre_posedge();
          bool sample = (dut->cpu_rstn != 0) && tx && tx->active && !tx->done;
          bool aw_f = sample && tx->is_write && !tx->aw_sent && dut->cpu_axi_awvalid && dut->cpu_axi_awready;
          bool w_f  = sample && tx->is_write && tx->w_idx < tx->wdata.size() && dut->cpu_axi_wvalid && dut->cpu_axi_wready;
          bool b_f  = sample && tx->is_write && dut->cpu_axi_bvalid && dut->cpu_axi_bready;
          bool ar_f = sample && !tx->is_write && !tx->ar_sent && dut->cpu_axi_arvalid && dut->cpu_axi_arready;
          bool r_f  = sample && !tx->is_write && dut->cpu_axi_rvalid && dut->cpu_axi_rready;
          uint8_t b_id = dut->cpu_axi_bid, b_resp = dut->cpu_axi_bresp;
          uint8_t r_id = dut->cpu_axi_rid, r_resp = dut->cpu_axi_rresp, r_last = dut->cpu_axi_rlast;
          uint64_t r_data = dut->cpu_axi_rdata;

          dut->cpu_clk = 1; dut->eval();
          ram.on_posedge(ram_cap);
          cfg_slave_step(cfg_cap);
          if (sample) {
            if (aw_f) tx->aw_sent = true;
            if (w_f)  tx->w_idx++;
            if (b_f)  { assert(b_id == tx->id); tx->resp = b_resp; tx->done = true; tx->active = false; }
            if (ar_f) tx->ar_sent = true;
            if (r_f)  {
              assert(r_id == tx->id); tx->rdata.push_back(r_data); tx->resp = r_resp;
              if (r_last) { assert(tx->rdata.size() == size_t(tx->len) + 1); tx->done = true; tx->active = false; }
            }
          }
          cpu_cycle_count++;
        } else {
          dut->cpu_clk = 0; dut->eval();
        }
      }
    }
    if (gbus_edge) {
      next_gbus_edge += 7;
      if (!gbus_clk_gated) {
        dut->gbus_clk = dut->gbus_clk ? 0 : 1;
        dut->eval();
        if (dut->gbus_clk) gbus_cycle_count++;
      }
    }
  }

  void step_event() { step_event_with_cpu(nullptr); }
  void tick_gbus(int n = 1, CpuAxiTxn *tx = nullptr) {
    uint64_t tgt = gbus_cycle_count + uint64_t(n);
    while (gbus_cycle_count < tgt) step_event_with_cpu(tx);
  }
  void tick_cpu(int n = 1, CpuAxiTxn *tx = nullptr) {
    uint64_t tgt = cpu_cycle_count + uint64_t(n);
    while (cpu_cycle_count < tgt) step_event_with_cpu(tx);
  }
  void wait_gbus_low(CpuAxiTxn *tx = nullptr) { while (dut->gbus_clk != 0) step_event_with_cpu(tx); }

  void csr_write(uint16_t addr, uint32_t data, CpuAxiTxn *tx = nullptr) {
    wait_gbus_low(tx);
    dut->gbd_wen = 1; dut->gbd_ren = 0; dut->gbd_addr = addr; dut->gbd_wdata = data; dut->eval();
    tick_gbus(1, tx);
    wait_gbus_low(tx);
    dut->gbd_wen = 0; dut->eval();
    tick_gbus(1, tx);
  }

  uint32_t csr_read(uint16_t addr, CpuAxiTxn *tx = nullptr) {
    wait_gbus_low(tx);
    dut->gbd_wen = 0; dut->gbd_ren = 1; dut->gbd_addr = addr; dut->eval();
    tick_gbus(1, tx);
    wait_gbus_low(tx);
    dut->gbd_ren = 0; dut->eval();
    for (int i = 0; i < 32; ++i) {
      if (dut->gbd_rd_vld) return dut->gbd_rdata;
      tick_gbus(1, tx);
    }
    fprintf(stderr, "ERROR: CSR read timeout at 0x%04x\n", addr);
    std::abort();
  }

  void ack_resync(CpuAxiTxn *tx = nullptr) {
    int g = 0;
    while (true) {
      csr_write(0x5020, 0x19u, tx);
      uint32_t st = csr_read(0x5000, tx);
      if ((st & (1u << 6)) == 0u && (st & (1u << 7)) != 0u) break;
      tick_cpu(2, tx); tick_gbus(2, tx);
      assert(++g < 200);
    }
  }

  void reset_all() {
    dut->gbus_rstn = dut->cpu_rstn = dut->cpu_rstn_gbus = 0;
    tick_gbus(10);
    dut->gbus_rstn = 1; tick_gbus(6);
    dut->cpu_rstn = dut->cpu_rstn_gbus = 1;
    tick_gbus(16); tick_cpu(16);
    assert((csr_read(0x5000) & (1u << 6)) != 0u);
    ack_resync();
  }

  void pulse_gbus_rstn(int cycles = 4, CpuAxiTxn *tx = nullptr) {
    dut->gbus_rstn = 0; tick_gbus(cycles, tx); dut->gbus_rstn = 1;
  }

  void pulse_cpu_rstn(int cycles = 6) {
    dut->cpu_rstn = dut->cpu_rstn_gbus = 0;
    tick_gbus(cycles); tick_cpu(cycles);
    dut->cpu_rstn = dut->cpu_rstn_gbus = 1;
  }

  uint32_t wait_vio_req(CpuAxiTxn *tx) {
    for (int i = 0; i < 5000; ++i) {
      uint32_t st = csr_read(0x5000, tx);
      if (st & 1u) return st;
      step_event_with_cpu(tx);
    }
    assert(!"timeout waiting for req_pending");
    return 0;
  }

  uint32_t swrite_exec(uint32_t addr, uint64_t data, uint8_t strb, uint8_t seq) {
    csr_write(0x5030, addr);
    csr_write(0x5034, uint32_t(data));
    csr_write(0x5038, uint32_t(data >> 32));
    csr_write(0x503C, (uint32_t(seq & 0xFu) << 12) | 0x100u | uint32_t(strb));
    uint32_t ctrl = 0;
    for (int g = 0; g < 1000; ++g) {
      ctrl = csr_read(0x503C);
      if ((ctrl & 0x200u) == 0u) return ctrl;
      tick_cpu(1);
    }
    assert(!"swrite_exec timeout");
    return ctrl;
  }

  void wait_swrite_idle() {
    for (int g = 0; g < 400; ++g) {
      if ((csr_read(0x503C) & 0x200u) == 0u) return;
      tick_gbus(2); tick_cpu(2);
    }
    assert(!"wait_swrite_idle timeout");
  }

  uint8_t dma_axi3_write(uint32_t addr, const uint8_t *data, size_t bytes, uint8_t id, CpuAxiTxn *tx = nullptr) {
    assert((addr & 7u) == 0 && (bytes & 7u) == 0 && bytes > 0);
    uint8_t last_resp = 0;
    for (size_t off = 0; off < bytes;) {
      size_t beats = std::min<size_t>(16, (bytes - off) / 8);
      wait_gbus_low(tx);
      dut->dma_s_awid = id; dut->dma_s_awaddr = addr + uint32_t(off);
      dut->dma_s_awlen = uint8_t(beats - 1); dut->dma_s_awsize = 3; dut->dma_s_awburst = 1;
      dut->dma_s_awlock = 0; dut->dma_s_awcache = 0x3; dut->dma_s_awprot = 0; dut->dma_s_awqos = 0;
      dut->dma_s_awvalid = 1; dut->dma_s_bready = 1;
      for (int g = 0;; ++g) {
        wait_gbus_low(tx); dut->eval();
        bool fire = dut->dma_s_awvalid && dut->dma_s_awready;
        tick_gbus(1, tx);
        if (fire) break;
        assert(g < 20000);
      }
      wait_gbus_low(tx); dut->dma_s_awvalid = 0;
      for (size_t b = 0; b < beats; ++b) {
        uint64_t w64 = 0; std::memcpy(&w64, data + off + b * 8, 8);
        wait_gbus_low(tx);
        dut->dma_s_wid = id; dut->dma_s_wdata = w64; dut->dma_s_wstrb = 0xFF;
        dut->dma_s_wlast = (b + 1 == beats) ? 1 : 0; dut->dma_s_wvalid = 1;
        for (int g = 0;; ++g) {
          wait_gbus_low(tx); dut->eval();
          bool fire = dut->dma_s_wvalid && dut->dma_s_wready;
          tick_gbus(1, tx);
          if (fire) break;
          assert(g < 20000);
        }
      }
      wait_gbus_low(tx); dut->dma_s_wvalid = 0; dut->dma_s_wlast = 0;
      for (int g = 0;; ++g) {
        wait_gbus_low(tx); dut->eval();
        bool fire = dut->dma_s_bvalid && dut->dma_s_bready;
        uint8_t bid = dut->dma_s_bid, bresp = dut->dma_s_bresp;
        tick_gbus(1, tx);
        if (fire) { assert(bid == id); last_resp = bresp; break; }
        assert(g < 20000);
      }
      off += beats * 8;
    }
    dut->dma_s_bready = 0;
    return last_resp;
  }

  uint8_t dma_axi3_read(uint32_t addr, uint8_t *out, size_t bytes, uint8_t id, CpuAxiTxn *tx = nullptr) {
    assert((addr & 7u) == 0 && (bytes & 7u) == 0 && bytes > 0);
    uint8_t last_resp = 0;
    for (size_t off = 0; off < bytes;) {
      size_t beats = std::min<size_t>(16, (bytes - off) / 8);
      wait_gbus_low(tx);
      dut->dma_s_arid = id; dut->dma_s_araddr = addr + uint32_t(off);
      dut->dma_s_arlen = uint8_t(beats - 1); dut->dma_s_arsize = 3; dut->dma_s_arburst = 1;
      dut->dma_s_arlock = 0; dut->dma_s_arcache = 0x3; dut->dma_s_arprot = 0; dut->dma_s_arqos = 0;
      dut->dma_s_arvalid = 1; dut->dma_s_rready = 1;
      for (int g = 0;; ++g) {
        wait_gbus_low(tx); dut->eval();
        bool fire = dut->dma_s_arvalid && dut->dma_s_arready;
        tick_gbus(1, tx);
        if (fire) break;
        assert(g < 20000);
      }
      wait_gbus_low(tx); dut->dma_s_arvalid = 0;
      for (size_t got = 0, g = 0; got < beats; ++g) {
        wait_gbus_low(tx); dut->eval();
        bool fire = dut->dma_s_rvalid && dut->dma_s_rready;
        uint8_t rid = dut->dma_s_rid, rresp = dut->dma_s_rresp, rlast = dut->dma_s_rlast;
        uint64_t rdata = dut->dma_s_rdata;
        tick_gbus(1, tx);
        if (fire) {
          assert(rid == id);
          std::memcpy(out + off + got * 8, &rdata, 8);
          last_resp = rresp; got++;
          assert(bool(rlast) == (got == beats));
        }
        assert(g < 20000);
      }
      off += beats * 8;
    }
    dut->dma_s_rready = 0;
    return last_resp;
  }
};

// ---- RTL Unit Tests (Units 1..10 covering all protocol, DMA, window & reset invariants) ----
static void run_unit_tests() {
  SimHarness sim(4 * 1024 * 1024);
  sim.reset_all();
  sim.auto_gate_cpu = true;

  printf("[UNIT 1] Common Discovery (0x4F00..0x4F0C) & VirtIO CSR Window...\n");
  {
    uint32_t magic = sim.csr_read(0x4F00), caps = sim.csr_read(0x4F04), hb1 = sim.csr_read(0x4F08);
    sim.tick_gbus(10);
    uint32_t hb2 = sim.csr_read(0x4F08);
    assert(magic == 0x5556494Fu && (caps & 0xFFFFu) == 0x0104u && ((caps >> 24) & 0xFFu) == 6u && hb2 > hb1);
    sim.csr_write(0x4F0C, 0xA55A1234u);
    assert(sim.csr_read(0x4F0C) == 0xA55A1234u);
    assert(sim.csr_read(0x4000) == 0u && sim.csr_read(0x502C) == 0u);
  }

  printf("[UNIT 2] uvhs_peri_demux routing + W-before-AW slave independence...\n");
  {
    SimHarness::CpuAxiTxn tx;
    tx.start_write(0x310B0000u, 2, {0x11223344ULL}, {0x0Fu});
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0 && sim.cfg_wr_count == 1 && sim.cfg_last_waddr == 0x310B0000u);
    sim.cfg_require_w_before_aw = true;
    tx.start_write(0x310B0008u, 2, {0xAABBCCDDULL}, {0x0Fu});
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0 && sim.cfg_wr_count == 2 && sim.cfg_last_wdata == 0xAABBCCDDULL);
    tx.start_write(0x310B0010u, 3, {0x1111222233334444ULL, 0x5555666677778888ULL}, {0xFFu, 0xFFu});
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0 && sim.cfg_wr_count == 3 && sim.cfg_last_wdata == 0x5555666677778888ULL);
    sim.cfg_require_w_before_aw = false;
    tx.start_read(0x310B0014u, 2, 1);
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0 && tx.rdata[0] == (0xCAFE000000000000ULL | 0x310B0014ULL));
  }

  printf("[UNIT 3] uvhs_virtio_mmio_gbus: lane steer, 64b/burst/WRAP split, seq, immutable RDATA, illegal SLVERR...\n");
  {
    SimHarness::CpuAxiTxn tx;
    // Odd-lane write + stale seq reject
    tx.start_write(0x310A0004u, 2, {0xDEADBEEF11111111ULL}, {0xF0u});
    uint32_t st = sim.wait_vio_req(&tx);
    uint16_t seq = uint16_t(st >> 16);
    assert((st & 3u) == 3u && (sim.csr_read(0x5004, &tx) & 0xFFFFu) == 0x0004u && sim.csr_read(0x5008, &tx) == 0xDEADBEEFu);
    sim.csr_write(0x5010, (uint32_t(uint16_t(seq + 1)) << 16) | 1u, &tx);
    assert((sim.csr_read(0x5000, &tx) & 1u) == 1u && !tx.done);
    sim.csr_write(0x5010, (uint32_t(seq) << 16) | 1u, &tx);
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0);

    // Odd-lane read + immutable RDATA capture
    tx.start_read(0x310A100Cu, 2, 1);
    st = sim.wait_vio_req(&tx);
    assert(((st >> 2) & 0xFu) == 1u && (sim.csr_read(0x5004, &tx) & 0xFFFFu) == 0x100Cu);
    sim.csr_write(0x500C, 0x74726976u, &tx);
    sim.csr_write(0x5010, (uint32_t(st >> 16) << 16) | 1u, &tx);
    sim.csr_write(0x500C, 0xBAD0BAD0u, &tx);
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0 && tx.rdata[0] == 0x7472697674726976ULL);

    // 64-bit split RD + 64-bit split WR + sparse upper-lane WR + 2x64b INCR RD burst
    tx.start_read(0x310A0100u, 3, 1);
    for (int k = 0; k < 2; ++k) {
      st = sim.wait_vio_req(&tx);
      assert((sim.csr_read(0x5004, &tx) & 0xFFFFu) == uint32_t(0x0100 + 4 * k));
      sim.csr_write(0x500C, k ? 1u : 0x20000u, &tx);
      sim.csr_write(0x5010, (uint32_t(st >> 16) << 16) | 1u, &tx);
    }
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.rdata[0] == 0x0000000100020000ULL);

    tx.start_write(0x310A0080u, 3, {0xAABBCCDD00000000ULL}, {0xF0u});
    st = sim.wait_vio_req(&tx);
    assert((sim.csr_read(0x5004, &tx) & 0xFFFFu) == 0x0084u && sim.csr_read(0x5008, &tx) == 0xAABBCCDDu);
    sim.csr_write(0x5010, (uint32_t(st >> 16) << 16) | 1u, &tx);
    while (!tx.done) sim.step_event_with_cpu(&tx);

    tx.start_read(0x310A0100u, 3, 2);
    for (int s = 0; s < 4; ++s) {
      st = sim.wait_vio_req(&tx);
      assert((sim.csr_read(0x5004, &tx) & 0xFFFFu) == uint32_t(0x0100 + 4 * s));
      sim.csr_write(0x500C, 0xA0000000u + uint32_t(s), &tx);
      sim.csr_write(0x5010, (uint32_t(st >> 16) << 16) | 1u, &tx);
    }
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.rdata[0] == 0xA0000001A0000000ULL && tx.rdata[1] == 0xA0000003A0000002ULL);

    // Zero-strobe write suppression + out-of-range slot 6 + 6-slot IRQ mask
    uint32_t st_b = sim.csr_read(0x5000);
    tx.start_write(0x310A0070u, 2, {0ULL}, {0x00u});
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0 && (sim.csr_read(0x5000) >> 16) == (st_b >> 16));
    tx.start_read(0x310A6000u, 2, 1);
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0 && tx.rdata[0] == 0ULL && (sim.csr_read(0x5000) & 1u) == 0u);
    sim.csr_write(0x5014, 0xFFu); assert(sim.csr_read(0x501C) == 0x3Fu);
    sim.csr_write(0x5018, 0xFFu); assert(sim.csr_read(0x501C) == 0u);

    // WRAP burst RD (0x104 -> 0x100) + WRAP burst WR (0x8C->0x80->0x84->0x88) + illegal burst SLVERR
    tx.start_read(0x310A0104u, 2, 2, 2, 2 /* WRAP */);
    std::vector<uint32_t> addrs;
    while (!tx.done) {
      sim.step_event_with_cpu(&tx);
      if (uint32_t s = sim.csr_read(0x5000, &tx); s & 1u) {
        uint32_t a = sim.csr_read(0x5004, &tx) & 0xFFFFu;
        addrs.push_back(a);
        sim.csr_write(0x500C, (a == 0x0104u) ? 0xAABBCCDDu : 0x11223344u, &tx);
        sim.csr_write(0x5010, (uint32_t(s >> 16) << 16) | 1u, &tx);
      }
    }
    assert(tx.resp == 0 && addrs == (std::vector<uint32_t>{0x0104u, 0x0100u}));
    assert(uint32_t(tx.rdata[0] >> 32) == 0xAABBCCDDu && uint32_t(tx.rdata[1]) == 0x11223344u);

    tx.start_write(0x310A008Cu, 2,
                   {0xDEAD000100000000ULL, 0xDEAD0002ULL, 0xDEAD000300000000ULL, 0xDEAD0004ULL},
                   {0xF0, 0x0F, 0xF0, 0x0F}, 1, 2 /* WRAP */);
    std::vector<std::pair<uint32_t, uint32_t>> wobs;
    while (!tx.done) {
      sim.step_event_with_cpu(&tx);
      if (uint32_t s = sim.csr_read(0x5000, &tx); s & 1u) {
        wobs.push_back({sim.csr_read(0x5004, &tx) & 0xFFFFu, sim.csr_read(0x5008, &tx)});
        sim.csr_write(0x5010, (uint32_t(s >> 16) << 16) | 1u, &tx);
      }
    }
    assert(tx.resp == 0 && wobs.size() == 4 &&
           wobs[0] == std::make_pair(0x008Cu, 0xDEAD0001u) && wobs[1] == std::make_pair(0x0080u, 0xDEAD0002u) &&
           wobs[2] == std::make_pair(0x0084u, 0xDEAD0003u) && wobs[3] == std::make_pair(0x0088u, 0xDEAD0004u));

    uint32_t stats0 = sim.csr_read(0x5024);
    for (auto [a, sz, nb, b] : std::vector<std::tuple<uint32_t, uint8_t, uint8_t, uint8_t>>{
             {0x310A0000u, 2, 2, 3}, {0x310A0100u, 2, 3, 2}, {0x310A0000u, 4, 1, 1}}) {
      tx.start_read(a, sz, nb, 2, b);
      while (!tx.done) sim.step_event_with_cpu(&tx);
      assert(tx.resp == 2);
    }
    tx.start_write(0x310A0072u, 2, {0ULL, 0ULL}, {0x0F, 0x0F}, 1, 2);
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 2 && sim.csr_read(0x5024) == stats0);
  }

  printf("[UNIT 4] Atomic IRQ SET/CLR, watchdog, soft_reset/disable AXI liveness, CPU reset isolation...\n");
  {
    sim.csr_write(0x5014, 0x05u); sim.tick_cpu(6); assert(sim.dut->virtio_irq == 0x05u);
    sim.csr_write(0x5014, 0x02u); sim.csr_write(0x5018, 0x01u); sim.tick_cpu(6); assert(sim.dut->virtio_irq == 0x06u);

    sim.csr_write(0x5020, 0x3u); // timeout_en=1
    SimHarness::CpuAxiTxn tx;
    tx.start_read(0x310A0000u, 2, 1);
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0 && tx.rdata[0] == 0ULL && sim.csr_read(0x5028) == 1u);

    sim.csr_write(0x5020, 0x1u);
    tx.start_read(0x310A0010u, 2, 1);
    sim.wait_vio_req(&tx);
    sim.csr_write(0x5020, 0x5u, &tx); // soft_reset during active read -> OKAY + rdata=0
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0 && tx.rdata[0] == 0ULL && sim.csr_read(0x501C) == 0u && sim.csr_read(0x5024) == 0u);

    tx.start_write(0x310A0070u, 2, {1ULL}, {0x0Fu});
    sim.wait_vio_req(&tx);
    sim.csr_write(0x5020, 0x0u, &tx); // enable=0 during active write -> OKAY
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0);
    tx.start_read(0x310A0000u, 2, 1);
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0 && tx.rdata[0] == 0ULL);
    sim.csr_write(0x5020, 0x1u);

    // CPU reset isolation while gbus_rstn stays high
    sim.csr_write(0x5014, 0x0Fu);
    tx.start_read(0x310A0000u, 2, 1);
    sim.wait_vio_req(&tx);
    sim.dut->cpu_rstn = sim.dut->cpu_rstn_gbus = 0;
    tx.active = false; sim.drive_cpu_axi(tx);
    sim.tick_gbus(10);
    assert(sim.csr_read(0x4F00) == 0x5556494Fu && (sim.csr_read(0x5000) & 1u) == 0u && sim.csr_read(0x501C) == 0u);
    sim.dut->cpu_rstn = sim.dut->cpu_rstn_gbus = 1;
    sim.tick_gbus(12); sim.tick_cpu(12);
    assert((sim.csr_read(0x5000) & (1u << 6)) != 0u);
    sim.ack_resync();
    tx.start_read(0x310A0000u, 2, 1);
    uint32_t st = sim.wait_vio_req(&tx);
    sim.csr_write(0x500C, 0x13572468u, &tx);
    sim.csr_write(0x5010, (uint32_t(st >> 16) << 16) | 1u, &tx);
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.rdata[0] == 0x1357246813572468ULL);
  }

  printf("[UNIT 5] uvhs_gbus_dma_bridge: 4,000 pipelined AXI3->AXI4 bursts (OoO + clock gating + backpressure)...\n");
  {
    sim.ram.stress_random = true;
    sim.auto_gate_cpu = true;
    std::mt19937_64 rng(0xCAFEBABE12345678ULL);
    constexpr size_t WORDS = 4096;
    constexpr uint32_t BASE = 0x80010000u;
    std::vector<uint64_t> golden(WORDS);
    for (size_t i = 0; i < WORDS; ++i) {
      golden[i] = rng();
      std::memcpy(sim.ram.mem.data() + (BASE - CoherentAxi4Ram::BASE_ADDR) + i * 8, &golden[i], 8);
    }
    struct PWr { uint8_t id; uint32_t off; uint8_t len; std::vector<uint64_t> data; size_t ws = 0; bool aw = false; };
    struct PRd { uint8_t id; uint32_t off; uint8_t len; size_t rg = 0; std::vector<uint64_t> exp; };
    std::deque<PWr> wr_q;
    std::vector<PWr> wr_in;
    std::vector<PRd> rd_in;
    std::vector<int> wlock(WORDS, 0), rlock(WORDS, 0);
    int issued = 0, done = 0, guard = 0;
    constexpr int TOTAL = 4000;
    while (done < TOTAL) {
      if (issued < TOTAL && (wr_q.size() + wr_in.size() < 8) && (rd_in.size() < 8)) {
        bool is_wr = (rng() % 2 == 0);
        uint32_t beats = uint32_t((rng() % 16) + 1);
        uint32_t off = uint32_t(rng() % (WORDS - beats));
        uint8_t id = uint8_t(rng() % 16);
        bool conflict = false;
        for (uint32_t k = 0; k < beats; ++k)
          if (wlock[off + k] > 0 || (is_wr && rlock[off + k] > 0)) { conflict = true; break; }
        if (!conflict && is_wr) {
          PWr pw{id, off, uint8_t(beats - 1), std::vector<uint64_t>(beats)};
          for (uint32_t k = 0; k < beats; ++k) { pw.data[k] = rng(); wlock[off + k]++; }
          wr_q.push_back(std::move(pw)); issued++;
        } else if (!conflict && !is_wr && !sim.dut->dma_s_arvalid) {
          PRd pr{id, off, uint8_t(beats - 1), 0, std::vector<uint64_t>(beats)};
          for (uint32_t k = 0; k < beats; ++k) { pr.exp[k] = golden[off + k]; rlock[off + k]++; }
          sim.wait_gbus_low();
          sim.dut->dma_s_arid = id; sim.dut->dma_s_araddr = BASE + off * 8u;
          sim.dut->dma_s_arlen = pr.len; sim.dut->dma_s_arsize = 3; sim.dut->dma_s_arburst = 1;
          sim.dut->dma_s_arlock = 0; sim.dut->dma_s_arcache = 3; sim.dut->dma_s_arprot = 0;
          sim.dut->dma_s_arqos = 0; sim.dut->dma_s_arvalid = 1;
          rd_in.push_back(std::move(pr)); issued++;
        }
      }
      sim.wait_gbus_low();
      if (!wr_q.empty()) {
        auto &f = wr_q.front();
        sim.dut->dma_s_awvalid = f.aw ? 0 : 1; sim.dut->dma_s_awid = f.id;
        sim.dut->dma_s_awaddr = BASE + f.off * 8u; sim.dut->dma_s_awlen = f.len;
        sim.dut->dma_s_awsize = 3; sim.dut->dma_s_awburst = 1; sim.dut->dma_s_awlock = 0;
        sim.dut->dma_s_awcache = 3; sim.dut->dma_s_awprot = 0; sim.dut->dma_s_awqos = 0;
        sim.dut->dma_s_wvalid = (f.aw && f.ws < f.data.size()) ? 1 : 0;
        if (f.ws < f.data.size()) {
          sim.dut->dma_s_wid = f.id; sim.dut->dma_s_wdata = f.data[f.ws];
          sim.dut->dma_s_wstrb = 0xFF; sim.dut->dma_s_wlast = (f.ws + 1 == f.data.size()) ? 1 : 0;
        }
      } else {
        sim.dut->dma_s_awvalid = sim.dut->dma_s_wvalid = 0;
      }
      sim.dut->dma_s_bready = sim.dut->dma_s_rready = 1;
      sim.dut->eval();
      bool aw_f = sim.dut->dma_s_awvalid && sim.dut->dma_s_awready;
      bool w_f  = sim.dut->dma_s_wvalid  && sim.dut->dma_s_wready;
      bool b_f  = sim.dut->dma_s_bvalid  && sim.dut->dma_s_bready;
      bool ar_f = sim.dut->dma_s_arvalid && sim.dut->dma_s_arready;
      bool r_f  = sim.dut->dma_s_rvalid  && sim.dut->dma_s_rready;
      uint8_t bid = sim.dut->dma_s_bid, bresp = sim.dut->dma_s_bresp;
      uint8_t rid = sim.dut->dma_s_rid, rresp = sim.dut->dma_s_rresp, rlast = sim.dut->dma_s_rlast;
      uint64_t rdata = sim.dut->dma_s_rdata;
      sim.tick_gbus(1);
      if (aw_f) wr_q.front().aw = true;
      if (w_f) {
        wr_q.front().ws++;
        if (wr_q.front().ws == wr_q.front().data.size()) {
          wr_in.push_back(std::move(wr_q.front())); wr_q.pop_front();
        }
      }
      if (ar_f) { sim.wait_gbus_low(); sim.dut->dma_s_arvalid = 0; }
      if (b_f) {
        assert(bresp == 0);
        auto it = std::find_if(wr_in.begin(), wr_in.end(), [&](const PWr &w) { return w.id == bid; });
        assert(it != wr_in.end());
        for (size_t k = 0; k < it->data.size(); ++k) { golden[it->off + k] = it->data[k]; wlock[it->off + k]--; }
        wr_in.erase(it); done++; guard = 0;
      }
      if (r_f) {
        assert(rresp == 0);
        auto it = std::find_if(rd_in.begin(), rd_in.end(), [&](const PRd &r) { return r.id == rid; });
        assert(it != rd_in.end() && rdata == it->exp[it->rg] && bool(rlast) == (it->rg == it->len));
        it->rg++;
        if (rlast) {
          for (size_t k = 0; k < it->exp.size(); ++k) rlock[it->off + k]--;
          rd_in.erase(it); done++; guard = 0;
        }
      }
      assert(++guard < 100000);
    }
    sim.dut->dma_s_awvalid = sim.dut->dma_s_wvalid = sim.dut->dma_s_arvalid =
        sim.dut->dma_s_bready = sim.dut->dma_s_rready = 0;
    sim.ram.stress_random = false;
  }

  printf("[UNIT 6] Mid-DMA CPU reset abort + stalled B/R output stability + recovery...\n");
  {
    sim.auto_gate_cpu = false; sim.cpu_clk_gated = false;
    const uint64_t R_MAGIC = 0x1122334455667788ULL;
    sim.ram.write64_mem(0x80050000u, R_MAGIC, 0xFF);
    // Issue WR #1 (0x51) + RD #1 (0x61, 4 beats) with bready=rready=0
    sim.wait_gbus_low();
    sim.dut->dma_s_bready = sim.dut->dma_s_rready = 0;
    sim.dut->dma_s_awid = 0x51; sim.dut->dma_s_awaddr = 0x80050100u; sim.dut->dma_s_awlen = 0;
    sim.dut->dma_s_awsize = 3; sim.dut->dma_s_awburst = 1; sim.dut->dma_s_awvalid = 1;
    sim.dut->dma_s_arid = 0x61; sim.dut->dma_s_araddr = 0x80050000u; sim.dut->dma_s_arlen = 3;
    sim.dut->dma_s_arsize = 3; sim.dut->dma_s_arburst = 1; sim.dut->dma_s_arvalid = 1;
    sim.tick_gbus(1); sim.wait_gbus_low();
    sim.dut->dma_s_awvalid = sim.dut->dma_s_arvalid = 0;
    sim.dut->dma_s_wvalid = 1; sim.dut->dma_s_wdata = 0xAAAABBBBCCCCDDDDULL; sim.dut->dma_s_wstrb = 0xFF; sim.dut->dma_s_wlast = 1;
    sim.tick_gbus(1); sim.wait_gbus_low(); sim.dut->dma_s_wvalid = sim.dut->dma_s_wlast = 0;
    for (int g = 0; !sim.dut->dma_s_bvalid || !sim.dut->dma_s_rvalid; ++g) { sim.tick_gbus(1); assert(g < 2000); }
    // Enqueue WR #2 (0x52) + RD #2 (0x62, 2 beats) while cpu_clk paused, then assert CPU reset
    sim.cpu_clk_gated = true;
    sim.wait_gbus_low();
    sim.dut->dma_s_awid = 0x52; sim.dut->dma_s_awaddr = 0x80050200u; sim.dut->dma_s_awlen = 0; sim.dut->dma_s_awvalid = 1;
    sim.dut->dma_s_arid = 0x62; sim.dut->dma_s_araddr = 0x80050300u; sim.dut->dma_s_arlen = 1; sim.dut->dma_s_arvalid = 1;
    sim.tick_gbus(1); sim.wait_gbus_low();
    sim.dut->dma_s_awvalid = sim.dut->dma_s_arvalid = 0;
    sim.dut->dma_s_wvalid = 1; sim.dut->dma_s_wdata = 0x1234; sim.dut->dma_s_wlast = 1;
    sim.tick_gbus(1); sim.wait_gbus_low(); sim.dut->dma_s_wvalid = sim.dut->dma_s_wlast = 0;
    sim.cpu_clk_gated = false;
    sim.dut->cpu_rstn = sim.dut->cpu_rstn_gbus = 0;
    for (int c = 0; c < 12; ++c) {
      sim.tick_gbus(1);
      assert(sim.dut->dma_s_bvalid && sim.dut->dma_s_bid == 0x51 && sim.dut->dma_s_bresp == 0);
      assert(sim.dut->dma_s_rvalid && sim.dut->dma_s_rid == 0x61 && sim.dut->dma_s_rresp == 0 &&
             sim.dut->dma_s_rlast == 0 && sim.dut->dma_s_rdata == R_MAGIC);
    }
    sim.wait_gbus_low(); sim.dut->dma_s_bready = sim.dut->dma_s_rready = 1;
    std::vector<std::pair<uint8_t, uint8_t>> bseq;
    std::vector<std::tuple<uint8_t, uint8_t, uint8_t>> rseq;
    for (int c = 0; c < 32; ++c) {
      sim.wait_gbus_low(); sim.dut->eval();
      if (sim.dut->dma_s_bvalid && sim.dut->dma_s_bready) bseq.push_back({sim.dut->dma_s_bid, sim.dut->dma_s_bresp});
      if (sim.dut->dma_s_rvalid && sim.dut->dma_s_rready) rseq.push_back({sim.dut->dma_s_rid, sim.dut->dma_s_rresp, sim.dut->dma_s_rlast});
      sim.tick_gbus(1);
    }
    sim.dut->dma_s_bready = sim.dut->dma_s_rready = 0;
    assert(bseq.size() == 2 && bseq[0] == std::make_pair(uint8_t(0x51), uint8_t(0)) && bseq[1] == std::make_pair(uint8_t(0x52), uint8_t(2)));
    assert(rseq.size() == 6 && rseq[0] == std::make_tuple(0x61, 0, 0) && rseq[3] == std::make_tuple(0x61, 2, 1) && rseq[5] == std::make_tuple(0x62, 2, 1));
    sim.dut->cpu_rstn = sim.dut->cpu_rstn_gbus = 1;
    sim.tick_gbus(20); sim.tick_cpu(20); sim.ack_resync();
    uint8_t w[64], r[64];
    for (int i = 0; i < 64; ++i) w[i] = uint8_t(0xA0 + i);
    assert(sim.dma_axi3_write(0x80030000u, w, 64, 1) == 0 && sim.dma_axi3_read(0x80030000u, r, 64, 1) == 0 && std::memcmp(w, r, 64) == 0);
  }

  printf("[UNIT 7] Atomic VIO_SWRITE (concurrent CPU writes, busy-ignore, reset & staging validity)...\n");
  {
    const uint32_t GPA = 0x80040000u, GPA_Y = 0x80041000u;
    const size_t OFF = GPA - CoherentAxi4Ram::BASE_ADDR;
    for (size_t b = 0; b < 32; ++b) sim.ram.mem[OFF + b] = uint8_t(0x10 + b);
    sim.cpu_clk_gated = true;
    sim.csr_write(0x5030, GPA); sim.csr_write(0x5034, 0); sim.csr_write(0x5038, 0x7700u);
    sim.csr_write(0x503C, (3u << 12) | 0x120u); // seq=3, byte 5
    assert((sim.csr_read(0x503C) & 0x200u) != 0u);
    // Busy-ignore check: programming seq=4 while busy MUST be ignored
    sim.csr_write(0x5030, GPA + 8u); sim.csr_write(0x5034, 0xDEADDEADu); sim.csr_write(0x503C, (4u << 12) | 0x1FFu);
    for (size_t b = 0; b < 32; ++b) if (b != 5) sim.ram.mem[OFF + b] = uint8_t(0xC0 + b);
    sim.cpu_clk_gated = false;
    sim.wait_swrite_idle();
    uint32_t c = sim.csr_read(0x503C);
    assert((c & 0x100u) && ((c >> 10) & 3u) == 0u && ((c >> 12) & 0xFu) == 3u);
    assert(sim.ram.mem[OFF + 5] == 0x77u);
    for (size_t b = 0; b < 32; ++b) if (b != 5) assert(sim.ram.mem[OFF + b] == uint8_t(0xC0 + b));

    // gbus_rstn between staging and GO rejects GO with SLVERR (zero addr-0 write)
    sim.csr_write(0x5030, GPA); sim.csr_write(0x5034, 0x11223344u); sim.csr_write(0x5038, 0x55667788u);
    sim.pulse_gbus_rstn(4); sim.tick_gbus(12); sim.tick_cpu(12); sim.wait_swrite_idle();
    uint64_t aw0 = sim.ram.aw_accept_count;
    sim.csr_write(0x503C, (6u << 12) | 0x1FFu);
    c = sim.csr_read(0x503C);
    assert((c & 0x300u) == 0x100u && ((c >> 10) & 3u) == 2u && ((c >> 12) & 0xFu) == 6u && sim.ram.aw_accept_count == aw0);
    sim.csr_write(0x5020, 0x09u);
    c = sim.swrite_exec(GPA, 0x5566778811223344ULL, 0x0Fu, 9);
    assert(((c >> 10) & 3u) == 0u && ((c >> 12) & 0xFu) == 9u);
    // Same-epoch staging reuse
    sim.csr_write(0x503C, (10u << 12) | 0x1F0u); sim.wait_swrite_idle();
    assert(sim.ram.read64_mem(GPA) == 0x5566778811223344ULL);

    // CPU reset invalidates staging so ignored ADDR=Y during recovery cannot write old X
    aw0 = sim.ram.aw_accept_count;
    sim.dut->cpu_rstn = sim.dut->cpu_rstn_gbus = 0; sim.tick_gbus(6); sim.tick_cpu(6);
    sim.cpu_clk_gated = true; sim.dut->cpu_rstn = sim.dut->cpu_rstn_gbus = 1; sim.tick_gbus(4);
    assert((sim.csr_read(0x503C) & 0x200u) != 0u);
    sim.csr_write(0x5030, GPA_Y);
    sim.cpu_clk_gated = false; sim.wait_swrite_idle();
    sim.csr_write(0x5034, 0xDEADBEEFu); sim.csr_write(0x5038, 0xBAD0F00Du); sim.csr_write(0x503C, (11u << 12) | 0x1FFu);
    c = sim.csr_read(0x503C);
    assert(((c >> 10) & 3u) == 2u && sim.ram.aw_accept_count == aw0 && sim.ram.read64_mem(GPA) == 0x5566778811223344ULL);
    sim.ack_resync();

    // 1-cycle CPU reset coincident with GO rejects immediately with SLVERR + 0 AW
    sim.csr_write(0x5030, GPA); sim.csr_write(0x5034, 0xCAFE1111u); sim.csr_write(0x5038, 0xBEEF2222u);
    aw0 = sim.ram.aw_accept_count;
    sim.wait_gbus_low();
    sim.dut->gbd_wen = 1; sim.dut->gbd_ren = 0; sim.dut->gbd_addr = 0x503Cu; sim.dut->gbd_wdata = (14u << 12) | 0x1FFu;
    sim.tick_gbus(1); sim.wait_gbus_low(); sim.dut->gbd_wen = 0; sim.dut->eval();
    assert(sim.dut->vio_csr_wr_en_obs == 1u);
    sim.dut->cpu_rstn = sim.dut->cpu_rstn_gbus = 0; sim.tick_gbus(1);
    sim.dut->cpu_rstn = sim.dut->cpu_rstn_gbus = 1; sim.tick_gbus(20); sim.tick_cpu(20); sim.wait_swrite_idle();
    c = sim.csr_read(0x503C);
    assert((c & 0x100u) && ((c >> 10) & 3u) == 2u && ((c >> 12) & 0xFu) == 14u && sim.ram.aw_accept_count == aw0);
    sim.ack_resync();
  }

  printf("[UNIT 8] Independent gbus_rstn: mid-AW/W VALID stability, W-before-AW, paused m_clk, SWRITE/RD BUSY, odd MMIO...\n");
  {
    sim.ram.check_valid_stability = true;
    const uint32_t ADDR_A = 0x80068000u, ADDR_B = 0x80069000u;
    std::memset(sim.ram.mem.data() + (ADDR_A - CoherentAxi4Ram::BASE_ADDR), 0xAA, 32);
    sim.ram.stall_w = true;
    sim.wait_gbus_low();
    sim.dut->dma_s_awid = 0x71; sim.dut->dma_s_awaddr = ADDR_A; sim.dut->dma_s_awlen = 3;
    sim.dut->dma_s_awsize = 3; sim.dut->dma_s_awburst = 1; sim.dut->dma_s_awvalid = 1;
    sim.dut->dma_s_arid = 0x72; sim.dut->dma_s_araddr = ADDR_A; sim.dut->dma_s_arlen = 3;
    sim.dut->dma_s_arsize = 3; sim.dut->dma_s_arburst = 1; sim.dut->dma_s_arvalid = 1;
    sim.tick_gbus(1); sim.wait_gbus_low(); sim.dut->dma_s_awvalid = sim.dut->dma_s_arvalid = 0;
    sim.dut->dma_s_wvalid = 1; sim.dut->dma_s_wdata = 0; sim.dut->dma_s_wstrb = 0; sim.dut->dma_s_wlast = 0;
    sim.tick_gbus(1); sim.wait_gbus_low(); sim.dut->dma_s_wvalid = 0;
    for (int g = 0; sim.ram.aw_q.empty() || !sim.dut->dma_m_wvalid; ++g) { sim.tick_cpu(1); assert(g < 200); }
    sim.dut->gbus_rstn = 0; sim.tick_gbus(4); sim.tick_cpu(6);
    sim.ram.stall_w = false; sim.dut->gbus_rstn = 1; sim.tick_cpu(40); sim.tick_gbus(40);
    assert(sim.ram.aw_q.empty() && sim.ram.b_q.empty() && sim.ram.r_q.empty());
    uint8_t wb[32], rb[32]; for (int i = 0; i < 32; ++i) wb[i] = uint8_t(0x50 + i);
    // Bulk DMA rejected before resync_ack, succeeds after 0x09
    assert(sim.dma_axi3_write(ADDR_B, wb, 32, 0x73) == 2 && sim.dma_axi3_read(ADDR_B, rb, 32, 0x73) == 2);
    sim.csr_write(0x5020, 0x09u);
    assert(sim.dma_axi3_write(ADDR_B, wb, 32, 0x73) == 0 && sim.dma_axi3_read(ADDR_B, rb, 32, 0x73) == 0);
    assert(std::memcmp(wb, rb, 32) == 0 && sim.ram.mem[ADDR_A - CoherentAxi4Ram::BASE_ADDR] == 0xAAu);

    // W-before-AW DMA slave (single SWRITE + multi-beat + mid-AW/W drain)
    sim.ram.w_before_aw_mode = true;
    sim.ram.write64_mem(0x80078000u, 0x1122334455667788ULL, 0xFF);
    uint32_t swc = sim.swrite_exec(0x80078000u, 0x0000EEFFAABBCCDDULL, 0x24, 9);
    assert(((swc >> 10) & 3u) == 0u && sim.ram.read64_mem(0x80078000u) == 0x1122EE4455BB7788ULL);
    sim.ram.stress_random = true;
    assert(sim.dma_axi3_write(0x80079000u, wb, 32, 0x21) == 0 && sim.dma_axi3_read(0x80079000u, rb, 32, 0x21) == 0 && std::memcmp(wb, rb, 32) == 0);
    sim.ram.stress_random = false; sim.ram.w_before_aw_mode = false;

    // Paused-m_clk independent gbus_rstn never self-acknowledges
    sim.cpu_clk_gated = true;
    uint64_t cc0 = sim.cpu_cycle_count;
    sim.pulse_gbus_rstn(4); sim.tick_gbus(30);
    assert(sim.cpu_cycle_count == cc0);
    sim.dut->dma_s_awvalid = 1; sim.dut->eval();
    assert(sim.dut->dma_s_awready == 0 && sim.dut->dma_s_bvalid == 0);
    sim.dut->dma_s_awvalid = 0; sim.cpu_clk_gated = false;
    sim.tick_cpu(40); sim.tick_gbus(40); sim.csr_write(0x5020, 0x09u);

    // Stalled nonzero-strobe SWRITE keeps BUSY=1 across gbus_rstn until downstream drains
    sim.ram.write64_mem(0x80088000u, 0ULL, 0xFF);
    sim.ram.stall_w = true;
    sim.csr_write(0x5030, 0x80088000u); sim.csr_write(0x5034, 0x00550000u); sim.csr_write(0x5038, 0);
    sim.csr_write(0x503C, (5u << 12) | 0x10Cu);
    for (int g = 0; sim.ram.aw_q.empty() || !sim.dut->dma_m_wvalid; ++g) { sim.tick_cpu(1); sim.tick_gbus(1); assert(g < 200); }
    sim.pulse_gbus_rstn(4); sim.tick_gbus(20); sim.tick_cpu(10);
    assert((sim.csr_read(0x503C) & 0x200u) != 0u && sim.ram.read64_mem(0x80088000u) == 0ULL);
    sim.ram.stall_w = false; sim.wait_swrite_idle();
    assert(sim.ram.read64_mem(0x80088000u) == 0x0000000000550000ULL);
    sim.csr_write(0x5020, 0x09u);

    // Outstanding DMA read keeps VIO_SWRITE_CTRL.BUSY=1 until drained
    sim.ram.stall_ar = true;
    sim.wait_gbus_low();
    sim.dut->dma_s_arid = 0x42; sim.dut->dma_s_araddr = 0x80020000u; sim.dut->dma_s_arlen = 0;
    sim.dut->dma_s_arsize = 3; sim.dut->dma_s_arburst = 1; sim.dut->dma_s_arvalid = 1; sim.dut->dma_s_rready = 1;
    for (int g = 0;; ++g) { sim.dut->eval(); bool f = sim.dut->dma_s_arvalid && sim.dut->dma_s_arready; sim.tick_gbus(1); if (f) break; assert(g < 200); }
    sim.dut->dma_s_arvalid = 0; sim.tick_gbus(6); sim.tick_cpu(6);
    assert((sim.csr_read(0x503C) & 0x200u) != 0u);
    sim.ram.stall_ar = false;
    for (int g = 0;; ++g) { sim.wait_gbus_low(); sim.dut->eval(); bool f = sim.dut->dma_s_rvalid && sim.dut->dma_s_rlast; sim.tick_gbus(1); if (f) break; assert(g < 500); }
    sim.dut->dma_s_rready = 0; sim.tick_gbus(4);
    assert((sim.csr_read(0x503C) & 0x200u) == 0u);
    sim.ram.check_valid_stability = false;

    // Odd MMIO writes followed by independent gbus_rstn -> zero replay
    for (int k = 0; k < 3; ++k) {
      SimHarness::CpuAxiTxn tx; tx.start_write(0x310A0070u, 2, {uint64_t(k + 1)}, {0x0Fu});
      uint32_t s = sim.wait_vio_req(&tx);
      sim.csr_write(0x5010, (uint32_t(s >> 16) << 16) | 1u, &tx);
      while (!tx.done) sim.step_event_with_cpu(&tx);
    }
    sim.tick_cpu(10); sim.tick_gbus(10); sim.pulse_gbus_rstn(4); sim.tick_gbus(40); sim.tick_cpu(40);
    assert((sim.csr_read(0x5000) & 0x41u) == 0x40u && sim.csr_read(0x5024) == 0u);
    sim.ack_resync();
  }

  printf("[UNIT 9] Ack window (Trace A/B + C_SUB_PREP), resync barrier, coincident CPU reset 0x5010, VALID->READY...\n");
  {
    // Trace A: committed read data survives gbus_rstn on edge 3
    SimHarness::CpuAxiTxn tx; tx.start_read(0x310A0000u, 2, 1);
    uint32_t s = sim.wait_vio_req(&tx);
    sim.cpu_clk_gated = true;
    sim.csr_write(0x500C, 0x74726976u); sim.csr_write(0x5010, (uint32_t(s >> 16) << 16) | 1u);
    sim.tick_gbus(4);
    sim.cpu_clk_gated = false;
    sim.tick_cpu(2, &tx); assert(!tx.done);
    sim.dut->gbus_rstn = 0; sim.dut->eval();
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 0 && uint32_t(tx.rdata[0]) == 0x74726976u);
    sim.dut->gbus_rstn = 1; sim.tick_gbus(20); sim.tick_cpu(20); sim.ack_resync();

    // Trace B: gbus_rstn while cpu_clk paused in G_WAIT_DROP -> SLVERR + zero replay
    tx.start_write(0x310A0050u, 2, {0x12345678ULL}, {0x0Fu});
    s = sim.wait_vio_req(&tx);
    sim.cpu_clk_gated = true;
    sim.csr_write(0x5010, (uint32_t(s >> 16) << 16) | 1u); sim.tick_gbus(4);
    sim.pulse_gbus_rstn(4); sim.tick_gbus(30);
    assert((sim.csr_read(0x5000) & 1u) == 0u && sim.csr_read(0x5024) == 0u);
    sim.cpu_clk_gated = false;
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 2);
    sim.tick_gbus(20); sim.ack_resync();

    // C_SUB_PREP independent gbus_rstn: A aborts with SLVERR, B delivers exact Version=2
    tx.start_read(0x310A0000u, 2, 1);
    for (int g = 0;; ++g) {
      while (sim.dut->cpu_clk != 0) sim.step_event_with_cpu(&tx);
      sim.dut->eval();
      bool will_fire = sim.dut->vio_arvalid_obs && sim.dut->vio_arready_obs;
      uint64_t cb = sim.cpu_cycle_count;
      while (sim.cpu_cycle_count == cb) sim.step_event_with_cpu(&tx);
      if (will_fire) { assert(sim.dut->vio_arready_obs == 0); break; }
      assert(g < 500);
    }
    while (sim.dut->cpu_clk != 0) sim.step_event_with_cpu(&tx);
    sim.dut->gbus_rstn = 0; sim.dut->eval();
    sim.tick_cpu(1, &tx);
    sim.cpu_clk_gated = true; sim.dut->gbus_rstn = 1; sim.tick_gbus(30);
    assert((sim.csr_read(0x5000) & 1u) == 0u);
    sim.cpu_clk_gated = false; sim.tick_cpu(1, &tx);
    sim.cpu_clk_gated = true; sim.tick_gbus(30);
    assert((sim.csr_read(0x5000) & 1u) == 0u);
    sim.cpu_clk_gated = false;
    while (!tx.done) sim.step_event_with_cpu(&tx);
    assert(tx.resp == 2);
    sim.tick_gbus(20); sim.ack_resync();

    // Resync barrier Trace A (CPU reset -> GBus reset) + coincident CPU reset on 0x5010 + DMA epoch lock
    sim.reset_all();
    tx.start_read(0x310A0000u, 2, 1);
    uint16_t seq_a = uint16_t(sim.wait_vio_req(&tx) >> 16);
    assert(seq_a == 1u);
    sim.dut->cpu_rstn = sim.dut->cpu_rstn_gbus = 0; sim.tick_gbus(6); sim.tick_cpu(6);
    sim.csr_write(0x5020, 0x19u); // premature ack during reset ignored
    sim.dut->cpu_rstn = sim.dut->cpu_rstn_gbus = 1; sim.tick_gbus(20); sim.tick_cpu(20);
    sim.pulse_gbus_rstn(4); sim.tick_gbus(20); sim.tick_cpu(20);
    SimHarness::CpuAxiTxn txb; txb.start_read(0x310A0004u, 2, 1);
    uint16_t seq_b = uint16_t(sim.wait_vio_req(&txb) >> 16);
    assert(seq_b == 1u && (sim.csr_read(0x5000, &txb) & (1u << 6)));
    sim.csr_write(0x500C, 0x74726976u, &txb); sim.csr_write(0x5010, (uint32_t(seq_a) << 16) | 1u, &txb);
    assert((sim.csr_read(0x5000, &txb) & 1u) == 1u && (sim.csr_read(0x5010, &txb) & 3u) == 0u && !txb.done);
    sim.ack_resync(&txb);
    sim.csr_write(0x500C, 2u, &txb); sim.csr_write(0x5010, (uint32_t(seq_b) << 16) | 1u, &txb);
    while (!txb.done) sim.step_event_with_cpu(&txb);
    assert(txb.resp == 0 && uint32_t(txb.rdata[0] >> 32) == 2u);

    // Concurrent follow-on MMIO after QueueNotify preserves 0x5010 confirmation
    SimHarness::CpuAxiTxn qn; qn.start_write(0x310A0050u, 2, {0ULL}, {0x0Fu});
    uint16_t sq = uint16_t(sim.wait_vio_req(&qn) >> 16);
    sim.csr_write(0x5010, (uint32_t(sq) << 16) | 1u, &qn);
    while (!qn.done) sim.step_event_with_cpu(&qn);
    SimHarness::CpuAxiTxn isr_tx; isr_tx.start_read(0x310A0060u, 2, 1);
    uint16_t si = uint16_t(sim.wait_vio_req(&isr_tx) >> 16);
    uint32_t ack_q = sim.csr_read(0x5010, &isr_tx);
    assert((ack_q & 1u) == 1u && (ack_q >> 16) == sq && si == uint16_t(sq + 1u));
    sim.csr_write(0x500C, 1u, &isr_tx); sim.csr_write(0x5010, (uint32_t(si) << 16) | 1u, &isr_tx);
    while (!isr_tx.done) sim.step_event_with_cpu(&isr_tx);

    // Coincident CPU reset + 0x5010 read suppresses confirmation + locks DMA epoch
    sim.wait_gbus_low();
    sim.dut->gbd_wen = 0; sim.dut->gbd_ren = 1; sim.dut->gbd_addr = 0x5010u;
    sim.tick_gbus(1); sim.wait_gbus_low(); sim.dut->gbd_ren = 0;
    for (int p = 0; !sim.dut->vio_csr_rd_en_obs; ++p) { sim.tick_gbus(1); sim.wait_gbus_low(); sim.dut->eval(); assert(p < 8); }
    sim.dut->cpu_rstn = sim.dut->cpu_rstn_gbus = 0; sim.tick_gbus(1);
    uint32_t cack = 0; bool got = false;
    for (int i = 0; i < 16; ++i) { sim.dut->eval(); if (sim.dut->gbd_rd_vld) { cack = sim.dut->gbd_rdata; got = true; break; } sim.tick_gbus(1); }
    assert(got && (cack & 0xBu) == 0x8u && (cack >> 16) == 0u);
    sim.tick_gbus(7); sim.tick_cpu(8);
    sim.dut->cpu_rstn = sim.dut->cpu_rstn_gbus = 1; sim.tick_gbus(20); sim.tick_cpu(20);
    uint8_t sb[32]{};
    assert(sim.dma_axi3_read(0x80020000u, sb, 32, 0x71) == 2u && sim.dma_axi3_write(0x80020000u, sb, 32, 0x72) == 2u);
    sim.ack_resync();

    // Direct proxy VALID -> READY combinational-freedom check (AXI4 §A3.1.1)
    sim.cpu_clk_gated = true;
    while (sim.dut->cpu_clk != 0) { sim.cpu_clk_gated = false; sim.step_event(); sim.cpu_clk_gated = true; }
    sim.dut->tb_force_vio_valid_en = 1;
    for (int p = 0; p < 4; ++p) {
      sim.dut->tb_force_vio_awvalid = (p & 1); sim.dut->tb_force_vio_arvalid = ((p >> 1) & 1);
      sim.dut->eval();
      assert(sim.dut->vio_awready_obs == 0 && sim.dut->vio_arready_obs == 0);
    }
    sim.dut->tb_force_vio_valid_en = sim.dut->tb_force_vio_awvalid = sim.dut->tb_force_vio_arvalid = 0;
    sim.dut->eval(); sim.cpu_clk_gated = false;
  }

  printf("[UNIT 10] Same-edge DMA epoch rearm (AR + AW/delayed-W, persistent VALID) + VIO_DMA_WIN (0x5040)...\n");
  {
    auto setup_same_edge_rearm = [&]() {
      sim.pulse_cpu_rstn(8); sim.tick_gbus(20); sim.tick_cpu(20);
      assert(sim.dut->vio_dma_cpu_epoch_ok_obs == 0u);
      while (sim.dut->cpu_clk != 0) sim.step_event();
      sim.cpu_clk_gated = true;
      sim.csr_write(0x5020, 0x19u);
      sim.wait_gbus_low();
      sim.gbus_clk_gated = true; sim.cpu_clk_gated = false; sim.tick_cpu(6);
      sim.cpu_clk_gated = true; sim.gbus_clk_gated = false; sim.tick_gbus(2);
      assert(sim.dut->vio_dma_cpu_epoch_ok_obs == 0u);
    };

    const uint32_t TEST_GPA = 0x80030000u;
    const uint64_t MAGIC_PAT = 0xA55A1234DEADBEEFULL;
    sim.ram.write64_mem(TEST_GPA, MAGIC_PAT, 0xFF);

    // Part A: Same-edge AR + withheld RREADY on final SLVERR beat + persistent fresh ARVALID
    setup_same_edge_rearm();
    uint64_t ar0 = sim.ram.ar_accept_count;
    sim.wait_gbus_low();
    sim.dut->dma_s_arid = 0x55; sim.dut->dma_s_araddr = TEST_GPA; sim.dut->dma_s_arlen = 3;
    sim.dut->dma_s_arsize = 3; sim.dut->dma_s_arburst = 1; sim.dut->dma_s_arvalid = 1; sim.dut->dma_s_rready = 0;
    sim.dut->eval(); assert(sim.dut->dma_s_arready == 1u);
    sim.tick_gbus(1); sim.dut->eval(); assert(sim.dut->vio_dma_cpu_epoch_ok_obs == 1u);
    sim.dut->dma_s_arvalid = 0; sim.cpu_clk_gated = false;
    sim.dut->dma_s_rready = 1;
    for (int rb = 0, g = 0; rb < 3; ++g) {
      sim.wait_gbus_low(); sim.dut->eval();
      if (sim.dut->dma_s_rvalid) { assert(sim.dut->dma_s_rid == 0x55 && sim.dut->dma_s_rresp == 2 && !sim.dut->dma_s_rlast); rb++; }
      sim.tick_gbus(1); assert(g < 200);
    }
    sim.dut->dma_s_rready = 0;
    for (int g = 0; !sim.dut->dma_s_rvalid; ++g) { sim.tick_gbus(1); assert(g < 50); }
    assert(sim.dut->dma_s_rlast == 1u && sim.dut->dma_s_rresp == 2u);
    sim.dut->dma_s_arid = 0x59; sim.dut->dma_s_araddr = TEST_GPA; sim.dut->dma_s_arlen = 0; sim.dut->dma_s_arvalid = 1;
    for (int d = 0; d < 10; ++d) {
      sim.dut->eval();
      assert(sim.dut->dma_s_arready == 0u && (sim.csr_read(0x503C) & 0x200u) != 0u);
      sim.tick_gbus(1);
    }
    assert(sim.ram.ar_accept_count == ar0);
    sim.dut->dma_s_rready = 1;
    for (int g = 0;; ++g) { sim.wait_gbus_low(); sim.dut->eval(); bool hs = sim.dut->dma_s_arvalid && sim.dut->dma_s_arready; sim.tick_gbus(1); if (hs) break; assert(g < 200); }
    sim.dut->dma_s_arvalid = 0;
    uint64_t fr = 0;
    for (int g = 0;; ++g) {
      sim.wait_gbus_low(); sim.dut->eval();
      if (sim.dut->dma_s_rvalid && sim.dut->dma_s_rid == 0x59) { assert(sim.dut->dma_s_rresp == 0 && sim.dut->dma_s_rlast); fr = sim.dut->dma_s_rdata; sim.tick_gbus(1); break; }
      sim.tick_gbus(1); assert(g < 200);
    }
    sim.dut->dma_s_rready = 0; assert(fr == MAGIC_PAT && sim.ram.ar_accept_count == ar0 + 1);

    // Part B: Same-edge AW + delayed W + withheld BREADY + persistent fresh AWVALID
    setup_same_edge_rearm();
    uint64_t aw0 = sim.ram.aw_accept_count, w0 = sim.ram.w_accept_count;
    sim.wait_gbus_low();
    sim.dut->dma_s_awid = 0x66; sim.dut->dma_s_awaddr = TEST_GPA; sim.dut->dma_s_awlen = 3;
    sim.dut->dma_s_awsize = 3; sim.dut->dma_s_awburst = 1; sim.dut->dma_s_awvalid = 1;
    sim.dut->dma_s_wvalid = 0; sim.dut->dma_s_bready = 0;
    sim.dut->eval(); assert(sim.dut->dma_s_awready == 1u);
    sim.tick_gbus(1); sim.dut->eval(); assert(sim.dut->vio_dma_cpu_epoch_ok_obs == 1u);
    sim.dut->dma_s_awvalid = 0; sim.cpu_clk_gated = false;
    for (int d = 0; d < 8; ++d) { sim.tick_gbus(1); assert(!sim.dut->dma_m_wvalid && !sim.dut->dma_s_bvalid); }
    for (int b = 0; b < 4; ++b) {
      sim.wait_gbus_low();
      sim.dut->dma_s_wdata = 0xBAD0ULL; sim.dut->dma_s_wstrb = 0xFF; sim.dut->dma_s_wlast = (b == 3); sim.dut->dma_s_wvalid = 1;
      sim.dut->eval(); assert(sim.dut->dma_s_wready == 1u); sim.tick_gbus(1);
    }
    sim.dut->dma_s_wvalid = 0;
    for (int g = 0; !sim.dut->dma_s_bvalid; ++g) { sim.tick_gbus(1); assert(g < 50); }
    assert(sim.dut->dma_s_bid == 0x66 && sim.dut->dma_s_bresp == 2);
    sim.dut->dma_s_awid = 0x69; sim.dut->dma_s_awaddr = TEST_GPA; sim.dut->dma_s_awlen = 0; sim.dut->dma_s_awvalid = 1;
    for (int d = 0; d < 10; ++d) {
      sim.dut->eval(); assert(sim.dut->dma_s_awready == 0u && (sim.csr_read(0x503C) & 0x200u) != 0u); sim.tick_gbus(1);
    }
    assert(sim.ram.aw_accept_count == aw0 && sim.ram.w_accept_count == w0);
    sim.dut->dma_s_bready = 1;
    for (int g = 0;; ++g) { sim.wait_gbus_low(); sim.dut->eval(); bool hs = sim.dut->dma_s_awvalid && sim.dut->dma_s_awready; sim.tick_gbus(1); if (hs) break; assert(g < 200); }
    sim.dut->dma_s_awvalid = 0;
    sim.wait_gbus_low(); sim.dut->dma_s_wdata = 0; sim.dut->dma_s_wstrb = 0; sim.dut->dma_s_wlast = 1; sim.dut->dma_s_wvalid = 1;
    for (int g = 0;; ++g) { sim.wait_gbus_low(); sim.dut->eval(); bool hs = sim.dut->dma_s_wvalid && sim.dut->dma_s_wready; sim.tick_gbus(1); if (hs) break; assert(g < 200); }
    sim.dut->dma_s_wvalid = 0;
    for (int g = 0;; ++g) { sim.wait_gbus_low(); sim.dut->eval(); if (sim.dut->dma_s_bvalid && sim.dut->dma_s_bid == 0x69) { assert(sim.dut->dma_s_bresp == 0); sim.tick_gbus(1); break; } sim.tick_gbus(1); assert(g < 200); }
    sim.dut->dma_s_bready = 0;
    assert(sim.ram.read64_mem(TEST_GPA) == MAGIC_PAT);

    // VIO_DMA_WIN (0x5040): 28-bit paging, 4-bit mask, post-gbus_rstn SLVERR gate
    sim.reset_all();
    assert(sim.csr_read(0x5040) == 0x80000008u);
    uint8_t pat[32], rb[32]{}, poison[32];
    for (int i = 0; i < 32; ++i) { pat[i] = uint8_t(0xC0 + i); poison[i] = 0xEE; }
    assert(sim.dma_axi3_write(0x00020000u, pat, 32, 0x51) == 0);
    assert(std::memcmp(sim.ram.mem.data() + (0x80020000u - CoherentAxi4Ram::BASE_ADDR), pat, 32) == 0);
    sim.csr_write(0x5040, 0x19u); // masks to 4-bit bank 0x09 (0x9002_0000 -> OOB SLVERR)
    assert(sim.csr_read(0x5040) == 0x80000009u && sim.dma_axi3_write(0x00020000u, pat, 32, 0x53) == 2);
    sim.pulse_gbus_rstn(6); sim.tick_gbus(20); sim.tick_cpu(20);
    assert(sim.csr_read(0x5040) == 0x80000008u && (sim.csr_read(0x5000) & (1u << 6)));
    uint64_t aw_p = sim.ram.aw_accept_count;
    assert(sim.dma_axi3_write(0x00020000u, poison, 32, 0x55) == 2 && sim.ram.aw_accept_count == aw_p);
    sim.csr_write(0x5020, 0x09u); sim.tick_gbus(8);
    assert(sim.dma_axi3_read(0x00020000u, rb, 32, 0x54) == 0 && std::memcmp(rb, pat, 32) == 0);
  }
  printf("ALL 10 VERILATOR VIRTIO RTL UNIT SUITES PASSED!\n");
}

// ---- Shared E2E Unix-Socket RPC Harness & Guest VirtIO Drivers ----
static bool read_exact(int fd, void *buf, size_t len) {
  auto *p = static_cast<uint8_t *>(buf);
  for (size_t got = 0; got < len;) {
    ssize_t n = ::read(fd, p + got, len - got);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return false;
    got += size_t(n);
  }
  return true;
}

static bool write_exact(int fd, const void *buf, size_t len) {
  const auto *p = static_cast<const uint8_t *>(buf);
  for (size_t put = 0; put < len;) {
    ssize_t n = ::write(fd, p + put, len - put);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return false;
    put += size_t(n);
  }
  return true;
}

struct VirtqDesc { uint64_t addr; uint32_t len; uint16_t flags, next; };
struct VirtqUsedElem { uint32_t id, len; };
struct VirtioBlkReqHdr { uint32_t type, reserved; uint64_t sector; };

struct E2eServer {
  SimHarness sim;
  std::string sock_path;
  int lfd = -1, cfd = -1;
  bool daemon_enabled = false;

  // Optional fault/event hooks invoked inside service_once()
  std::function<void(uint16_t off, uint32_t &val, SimHarness::CpuAxiTxn *tx)> on_reg_read_pre;
  std::function<void(uint16_t off, uint32_t &val, SimHarness::CpuAxiTxn *tx)> on_reg_read_post;
  std::function<void(uint64_t base, uint32_t cnt, const std::vector<uint8_t> &out, SimHarness::CpuAxiTxn *tx)> on_reg_read_batch;
  std::function<bool(uint16_t off, uint32_t val, int32_t &status, SimHarness::CpuAxiTxn *tx)> on_reg_write;
  std::function<void(uint64_t off, uint32_t sz, SimHarness::CpuAxiTxn *tx)> on_dma_read;
  std::function<void(uint64_t off, uint32_t sz)> on_dma_write;

  explicit E2eServer(size_t ram_bytes, bool auto_gate) : sim(ram_bytes) {
    sim.reset_all();
    sim.auto_gate_cpu = auto_gate;
  }
  ~E2eServer() {
    if (cfd >= 0) ::close(cfd);
    if (lfd >= 0) ::close(lfd);
    if (!sock_path.empty()) ::unlink(sock_path.c_str());
  }

  bool listen_and_accept(const std::string &path, const char *tag) {
    sock_path = path;
    ::unlink(sock_path.c_str());
    lfd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (lfd < 0) { perror("socket"); return false; }
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    std::strncpy(addr.sun_path, sock_path.c_str(), sizeof(addr.sun_path) - 1);
    if (::bind(lfd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) != 0 || ::listen(lfd, 4) != 0) {
      perror("bind/listen"); return false;
    }
    printf("[%s] Listening on %s...\n", tag, sock_path.c_str());
    std::fflush(stdout);
    cfd = ::accept(lfd, nullptr, nullptr);
    if (cfd < 0) { perror("accept"); return false; }
    return true;
  }

  bool service_once(SimHarness::CpuAxiTxn *tx = nullptr) {
    pollfd pfd{cfd, POLLIN, 0};
    if (::poll(&pfd, 1, 0) <= 0) return true;
    uvhs::GbusRpcReqHeader req{};
    if (!read_exact(cfd, &req, sizeof(req)) || req.magic != uvhs::GBUS_RPC_REQ_MAGIC) return false;
    std::vector<uint8_t> payload(req.payload_len);
    if (req.payload_len > 0 && !read_exact(cfd, payload.data(), req.payload_len)) return false;

    uvhs::GbusRpcRspHeader resp{};
    resp.magic = uvhs::GBUS_RPC_RSP_MAGIC;
    resp.status = uvhs::GBUS_STATUS_OK;
    std::vector<uint8_t> out;

    switch (req.op) {
      case uvhs::GBUS_OP_PING:
        break;
      case uvhs::GBUS_OP_REG_READ:
        out.resize(size_t(req.count_or_size) * 4);
        for (uint32_t i = 0; i < req.count_or_size; ++i) {
          uint16_t off = uint16_t(req.offset + i * 4);
          uint32_t v = 0;
          if (on_reg_read_pre) on_reg_read_pre(off, v, tx);
          v = sim.csr_read(off, tx);
          if (on_reg_read_post) on_reg_read_post(off, v, tx);
          std::memcpy(out.data() + i * 4, &v, 4);
        }
        if (on_reg_read_batch) on_reg_read_batch(req.offset, req.count_or_size, out, tx);
        break;
      case uvhs::GBUS_OP_REG_WRITE:
        for (uint32_t i = 0; i < req.count_or_size; ++i) {
          uint32_t v = 0; std::memcpy(&v, payload.data() + i * 4, 4);
          uint16_t off = uint16_t(req.offset + i * 4);
          if (on_reg_write && on_reg_write(off, v, resp.status, tx)) {
            if (resp.status != uvhs::GBUS_STATUS_OK) break;
            continue;
          }
          sim.csr_write(off, v, tx);
          if (off == 0x5020u && (v & 1u) != 0u) daemon_enabled = true;
        }
        break;
      case uvhs::GBUS_OP_DMA_READ: {
        assert(req.offset < 0x10000000ULL && req.offset + req.count_or_size <= 0x10000000ULL);
        if (on_dma_read) on_dma_read(req.offset, req.count_or_size, tx);
        size_t alen = (req.count_or_size + 7u) & ~size_t(7u);
        std::vector<uint8_t> buf(alen, 0);
        if (sim.dma_axi3_read(uint32_t(req.offset), buf.data(), alen, 0x11, tx) != 0)
          resp.status = uvhs::GBUS_STATUS_ERR_IO;
        else
          out.assign(buf.begin(), buf.begin() + req.count_or_size);
        break;
      }
      case uvhs::GBUS_OP_DMA_WRITE: {
        assert(req.offset < 0x10000000ULL && req.offset + req.count_or_size <= 0x10000000ULL);
        if (on_dma_write) on_dma_write(req.offset, req.count_or_size);
        if ((req.offset & 7u) != 0 || (req.count_or_size & 7u) != 0)
          resp.status = uvhs::GBUS_STATUS_ERR_BAD_REQ;
        else if (sim.dma_axi3_write(uint32_t(req.offset), payload.data(), req.count_or_size, 0x22, tx) != 0)
          resp.status = uvhs::GBUS_STATUS_ERR_IO;
        break;
      }
      default:
        resp.status = uvhs::GBUS_STATUS_ERR_UNSUP;
        break;
    }
    resp.payload_len = (resp.status == 0) ? uint32_t(out.size()) : 0u;
    if (!write_exact(cfd, &resp, sizeof(resp))) return false;
    if (resp.payload_len > 0 && !write_exact(cfd, out.data(), resp.payload_len)) return false;
    return true;
  }

  void store(uint64_t gpa, const void *src, size_t n) {
    std::memcpy(sim.ram.mem.data() + (gpa - CoherentAxi4Ram::BASE_ADDR), src, n);
  }
  void load(uint64_t gpa, void *dst, size_t n) {
    std::memcpy(dst, sim.ram.mem.data() + (gpa - CoherentAxi4Ram::BASE_ADDR), n);
  }
  void zero_ram(uint64_t gpa, size_t n) {
    std::memset(sim.ram.mem.data() + (gpa - CoherentAxi4Ram::BASE_ADDR), 0, n);
  }

  uint32_t mmio_r32(uint32_t slot, uint32_t off) {
    SimHarness::CpuAxiTxn tx;
    tx.start_read(0x310A0000u + slot * 0x1000u + off, 2, 1);
    for (int g = 0; !tx.done; ++g) { assert(service_once(&tx)); sim.step_event_with_cpu(&tx); assert(g < 2000000); }
    assert(tx.resp == 0);
    return uint32_t(tx.rdata[0] >> ((off & 4u) ? 32 : 0));
  }
  uint64_t mmio_r64(uint32_t slot, uint32_t off) {
    SimHarness::CpuAxiTxn tx;
    tx.start_read(0x310A0000u + slot * 0x1000u + off, 3, 1);
    for (int g = 0; !tx.done; ++g) { assert(service_once(&tx)); sim.step_event_with_cpu(&tx); assert(g < 2000000); }
    assert(tx.resp == 0);
    return tx.rdata[0];
  }
  void mmio_w32(uint32_t slot, uint32_t off, uint32_t val) {
    SimHarness::CpuAxiTxn tx;
    tx.start_write(0x310A0000u + slot * 0x1000u + off, 2,
                   {(off & 4u) ? (uint64_t(val) << 32) : uint64_t(val)}, {(off & 4u) ? uint8_t(0xF0) : uint8_t(0x0F)});
    for (int g = 0; !tx.done; ++g) { assert(service_once(&tx)); sim.step_event_with_cpu(&tx); assert(g < 2000000); }
    assert(tx.resp == 0);
  }
  void wait_daemon_ready(int max_events = 2000000) {
    for (int g = 0; !daemon_enabled; ++g) {
      assert(service_once(nullptr)); sim.step_event(); assert(g < max_events);
    }
    pump(64);
  }
  void pump(int events) {
    for (int i = 0; i < events; ++i) { assert(service_once(nullptr)); sim.step_event(); }
  }
  void wait_irq(uint8_t mask, int max_events = 2000000) {
    for (int g = 0; (sim.dut->virtio_irq & mask) == 0u; ++g) {
      assert(service_once(nullptr)); sim.step_event(); assert(g < max_events);
    }
  }
};

struct GuestBlk {
  uint32_t slot = 0, qnum = 16;
  uint64_t desc_gpa = 0x80100000ULL, avail_gpa = 0x80101000ULL, used_gpa = 0x80102000ULL;
  uint16_t avail_idx = 0, used_seen = 0;

  void init(E2eServer &srv, uint32_t feat_lo, bool driver_ok = true) {
    srv.mmio_w32(slot, 0x070, 0);
    srv.mmio_w32(slot, 0x070, 1 | 2);
    srv.mmio_w32(slot, 0x024, 0); srv.mmio_w32(slot, 0x020, feat_lo);
    srv.mmio_w32(slot, 0x024, 1); srv.mmio_w32(slot, 0x020, 1u);
    srv.mmio_w32(slot, 0x070, 1 | 2 | 8);
    assert((srv.mmio_r32(slot, 0x070) & 8u) != 0u);
    srv.zero_ram(avail_gpa, 512); srv.zero_ram(used_gpa, 512);
    avail_idx = used_seen = 0;
    srv.mmio_w32(slot, 0x030, 0); srv.mmio_w32(slot, 0x038, qnum);
    srv.mmio_w32(slot, 0x080, uint32_t(desc_gpa));  srv.mmio_w32(slot, 0x084, 0);
    srv.mmio_w32(slot, 0x090, uint32_t(avail_gpa)); srv.mmio_w32(slot, 0x094, 0);
    srv.mmio_w32(slot, 0x0A0, uint32_t(used_gpa));  srv.mmio_w32(slot, 0x0A4, 0);
    srv.mmio_w32(slot, 0x044, 1);
    assert(srv.mmio_r32(slot, 0x044) == 1u);
    if (driver_ok) srv.mmio_w32(slot, 0x070, 1 | 2 | 8 | 4);
  }

  void submit_and_wait(E2eServer &srv, const std::vector<VirtqDesc> &chain, uint32_t &used_len_out) {
    assert(!chain.empty() && chain.size() <= qnum);
    for (size_t i = 0; i < chain.size(); ++i) {
      VirtqDesc d = chain[i];
      if (i + 1 < chain.size()) { d.flags |= 1u; d.next = uint16_t(i + 1); }
      else { d.flags &= ~1u; d.next = 0; }
      srv.store(desc_gpa + i * 16ULL, &d, 16);
    }
    uint16_t head = 0;
    srv.store(avail_gpa + 4ULL + uint64_t(avail_idx % qnum) * 2ULL, &head, 2);
    avail_idx++;
    srv.store(avail_gpa + 2ULL, &avail_idx, 2);
    srv.mmio_w32(slot, 0x050, 0);
    srv.wait_irq(uint8_t(1u << slot));
    uint32_t isr = srv.mmio_r32(slot, 0x060);
    assert((isr & 1u) != 0u);
    uint16_t uidx = 0;
    srv.load(used_gpa + 2ULL, &uidx, 2);
    assert(uidx == uint16_t(used_seen + 1));
    VirtqUsedElem ue{};
    srv.load(used_gpa + 4ULL + uint64_t(used_seen % qnum) * 8ULL, &ue, 8);
    assert(ue.id == 0u);
    used_len_out = ue.len;
    used_seen = uidx;
    srv.mmio_w32(slot, 0x064, isr);
    srv.sim.tick_cpu(6);
    assert((srv.sim.dut->virtio_irq & (1u << slot)) == 0u);
  }
};

// ---- E2E Suite 1 (--e2e-sock): Full VirtIO-BLK + P0/P1/R2..R6 Regressions ----
static int run_e2e_server(const std::string &sock_path) {
  E2eServer srv(16 * 1024 * 1024, /*auto_gate=*/true);
  if (!srv.listen_and_accept(sock_path, "E2E-RTL")) return 1;
  srv.wait_daemon_ready();

  const uint64_t DESC_GPA = 0x80100000ULL, AVAIL_GPA = 0x80101000ULL, USED_GPA = 0x80102000ULL;
  const uint64_t HDR_GPA = 0x80200000ULL, STATUS_GPA = 0x80200100ULL, DATA_GPA = 0x80300000ULL;
  uint64_t swrite_launches = 0, forbidden_rmw_reads = 0;
  uint32_t last_swrite_addr = 0, stall_reads = 0, idle_polls_notify = 0, irq_sets_notify = 0;
  bool inj_uidx_fail = false, arm_stall_uidx = false, stall_active = false;
  bool cnt_stall_reads = false, cnt_notify_reconcile = false;
  int uidx_fail_cd = 0;

  srv.on_reg_read_post = [&](uint16_t off, uint32_t &v, SimHarness::CpuAxiTxn *) {
    if (cnt_stall_reads && off == 0x503Cu) stall_reads++;
    if (cnt_notify_reconcile && off == 0x5000u && (v & 1u) == 0u) idle_polls_notify++;
  };
  srv.on_reg_write = [&](uint16_t off, uint32_t v, int32_t &st, SimHarness::CpuAxiTxn *) -> bool {
    if (cnt_notify_reconcile && off == 0x5014u && (v & 1u)) irq_sets_notify++;
    if (off == 0x5030u) last_swrite_addr = v;
    else if (off == 0x503Cu && (v & 0x100u)) {
      swrite_launches++;
      if (arm_stall_uidx && last_swrite_addr == uint32_t(USED_GPA) && (v & 0xFFu) == 0x0Cu) {
        arm_stall_uidx = false; stall_active = true; srv.sim.ram.stall_w = true;
      }
      if (inj_uidx_fail && last_swrite_addr == uint32_t(USED_GPA) && (v & 0xFFu) == 0x0Cu && --uidx_fail_cd == 0) {
        inj_uidx_fail = false; st = uvhs::GBUS_STATUS_ERR_IO; return true;
      }
    }
    return false;
  };
  srv.on_dma_read = [&](uint64_t off, uint32_t, SimHarness::CpuAxiTxn *tx) {
    uint64_t gpa = (uint64_t(srv.sim.csr_read(0x5040, tx) & 0xFFu) << 28) | off;
    if ((gpa >= STATUS_GPA && gpa < STATUS_GPA + 64ULL) || (gpa >= USED_GPA && gpa < USED_GPA + 4096ULL))
      forbidden_rmw_reads++;
  };

  // Probe + negative feature / QueueNum / pre-DRIVER_OK guards
  assert(srv.mmio_r32(0, 0x000) == 0x74726976u && srv.mmio_r32(0, 0x004) == 2u && srv.mmio_r32(0, 0x008) == 2u);
  srv.mmio_w32(0, 0x070, 0); srv.mmio_w32(0, 0x070, 1 | 2);
  srv.mmio_w32(0, 0x014, 0); uint32_t f0 = srv.mmio_r32(0, 0x010);
  srv.mmio_w32(0, 0x014, 1); uint32_t f1 = srv.mmio_r32(0, 0x010);
  assert((f1 & 1u) == 1u);
  uint64_t cap = srv.mmio_r64(0, 0x100);
  assert(cap >= 128u);
  // Reject unoffered feature bit 29 & missing VERSION_1
  srv.mmio_w32(0, 0x024, 0); srv.mmio_w32(0, 0x020, f0 | (1u << 29));
  srv.mmio_w32(0, 0x024, 1); srv.mmio_w32(0, 0x020, 1u);
  srv.mmio_w32(0, 0x070, 1 | 2 | 8); assert((srv.mmio_r32(0, 0x070) & 8u) == 0u);
  srv.mmio_w32(0, 0x024, 0); srv.mmio_w32(0, 0x020, f0);
  srv.mmio_w32(0, 0x024, 1); srv.mmio_w32(0, 0x020, 0u);
  srv.mmio_w32(0, 0x070, 1 | 2 | 8); assert((srv.mmio_r32(0, 0x070) & 8u) == 0u);

  GuestBlk blk{0, 16, DESC_GPA, AVAIL_GPA, USED_GPA};
  blk.init(srv, f0, /*driver_ok=*/false);
  // Pre-DRIVER_OK QueueNotify must NOT execute
  VirtioBlkReqHdr fl0{4, 0, 0}; srv.store(HDR_GPA, &fl0, 16);
  uint8_t st_init = 0xAA; srv.store(STATUS_GPA, &st_init, 1);
  VirtqDesc pd0{HDR_GPA, 16, 1, 1}, pd1{STATUS_GPA, 1, 2, 0};
  srv.store(DESC_GPA, &pd0, 16); srv.store(DESC_GPA + 16, &pd1, 16);
  uint16_t h0 = 0, a1 = 1; srv.store(AVAIL_GPA + 4, &h0, 2); srv.store(AVAIL_GPA + 2, &a1, 2);
  srv.mmio_w32(0, 0x050, 0); srv.pump(2000);
  uint8_t st_chk = 0; srv.load(STATUS_GPA, &st_chk, 1);
  assert(st_chk == 0xAAu && (srv.sim.dut->virtio_irq & 1u) == 0u);
  blk.init(srv, f0, /*driver_ok=*/true);

  // 64 KiB 4-SG OUT + canary + FLUSH + 64 KiB IN SHA-256 + zero-RMW check
  constexpr size_t TOTAL = 65536;
  std::vector<uint8_t> wr_pat(TOTAL), rd_pat(TOTAL, 0);
  for (size_t i = 0; i < TOTAL; ++i) wr_pat[i] = uint8_t((i * 131 + (i >> 8) * 17 + 0x5A) & 0xFF);
  srv.store(DATA_GPA, wr_pat.data(), TOTAL);
  uint8_t canary[32]; for (int b = 0; b < 32; ++b) canary[b] = uint8_t(0xC0 + b);
  srv.store(STATUS_GPA, canary, 32);

  uint32_t ulen = 0;
  for (uint32_t r = 0; r < 4; ++r) {
    VirtioBlkReqHdr h{1 /*OUT*/, 0, 8 + r * 32}; srv.store(HDR_GPA, &h, 16);
    blk.submit_and_wait(srv, {{HDR_GPA, 16, 0, 0}, {DATA_GPA + r * 16384ULL, 4096, 0, 0},
                              {DATA_GPA + r * 16384ULL + 4096, 12288, 0, 0}, {STATUS_GPA, 1, 2, 0}}, ulen);
    uint8_t sb[32]; srv.load(STATUS_GPA, sb, 32);
    assert(sb[0] == 0 && ulen == 1);
    for (int b = 1; b < 32; ++b) assert(sb[b] == canary[b]);
  }
  srv.store(HDR_GPA, &fl0, 16);
  blk.submit_and_wait(srv, {{HDR_GPA, 16, 0, 0}, {STATUS_GPA, 1, 2, 0}}, ulen);
  assert(ulen == 1);
  for (uint32_t r = 0; r < 4; ++r) {
    VirtioBlkReqHdr h{0 /*IN*/, 0, 8 + r * 32}; srv.store(HDR_GPA, &h, 16);
    blk.submit_and_wait(srv, {{HDR_GPA, 16, 0, 0}, {DATA_GPA + 0x20000ULL + r * 16384ULL, 8192, 2, 0},
                              {DATA_GPA + 0x20000ULL + r * 16384ULL + 8192, 8192, 2, 0}, {STATUS_GPA, 1, 2, 0}}, ulen);
    assert(ulen == 16385u);
  }
  srv.load(DATA_GPA + 0x20000ULL, rd_pat.data(), TOTAL);
  assert(sha256_bytes(wr_pat.data(), TOTAL) == sha256_bytes(rd_pat.data(), TOTAL));
  assert(swrite_launches >= 10 && forbidden_rmw_reads == 0);
  printf("[E2E-RTL] PASS: 64 KiB SG BLK SHA-256 exact + zero-RMW (swrite=%llu)\n", (unsigned long long)swrite_launches);

  // Modern VirtIO 1.1 merged & split framing + sector overflow + un-negotiated FLUSH durability
  const uint64_t M_GPA = 0x80400000ULL;
  uint8_t m_out[16 + 512]; VirtioBlkReqHdr mh{1, 0, 200};
  std::memcpy(m_out, &mh, 16); for (int i = 0; i < 512; ++i) m_out[16 + i] = uint8_t(0x73 ^ (i * 19));
  srv.store(M_GPA, m_out, sizeof(m_out));
  blk.submit_and_wait(srv, {{M_GPA, 528, 0, 0}, {STATUS_GPA, 1, 2, 0}}, ulen);
  assert(ulen == 1);
  VirtioBlkReqHdr mrh{0, 0, 200}; srv.store(M_GPA + 0x1000, &mrh, 16);
  blk.submit_and_wait(srv, {{M_GPA + 0x1000, 16, 0, 0}, {M_GPA + 0x2000, 513, 2, 0}}, ulen);
  uint8_t m_in[513]; srv.load(M_GPA + 0x2000, m_in, 513);
  assert(ulen == 513 && m_in[512] == 0 && std::memcmp(m_in, m_out + 16, 512) == 0);
  // Split 8+8 header
  mh.sector = 201; srv.store(M_GPA + 0x3000, &mh, 8); srv.store(M_GPA + 0x3100, reinterpret_cast<const uint8_t *>(&mh) + 8, 8);
  srv.store(M_GPA + 0x3108, m_out + 16, 512);
  blk.submit_and_wait(srv, {{M_GPA + 0x3000, 8, 0, 0}, {M_GPA + 0x3100, 520, 0, 0}, {STATUS_GPA, 1, 2, 0}}, ulen);
  assert(ulen == 1);
  // Sector overflow -> IOERR & zero partial write + failed-IN zeroed prefix
  VirtioBlkReqHdr ovf{1, 0, cap - 1}; srv.store(HDR_GPA, &ovf, 16);
  blk.submit_and_wait(srv, {{HDR_GPA, 16, 0, 0}, {DATA_GPA, 1024, 0, 0}, {STATUS_GPA, 1, 2, 0}}, ulen);
  srv.load(STATUS_GPA, &st_chk, 1); assert(st_chk == 1u);
  VirtioBlkReqHdr ovr{0, 0, cap}; srv.store(HDR_GPA, &ovr, 16);
  std::vector<uint8_t> poison(512, 0xA5); srv.store(M_GPA + 0x4000, poison.data(), 512);
  blk.submit_and_wait(srv, {{HDR_GPA, 16, 0, 0}, {M_GPA + 0x4000, 512, 2, 0}, {STATUS_GPA, 1, 2, 0}}, ulen);
  srv.load(STATUS_GPA, &st_chk, 1); srv.load(M_GPA + 0x4000, poison.data(), 512);
  assert(st_chk == 1u && ulen == 513u && poison[0] == 0u && poison[511] == 0u);

  // Malformed INDIRECT & cyclic chain -> DEVICE_NEEDS_RESET
  auto check_malformed = [&](const std::vector<VirtqDesc> &bad) {
    blk.init(srv, f0);
    for (size_t i = 0; i < bad.size(); ++i) srv.store(DESC_GPA + i * 16ULL, &bad[i], 16);
    uint16_t h = 0, a = 1; srv.store(AVAIL_GPA + 4, &h, 2); srv.store(AVAIL_GPA + 2, &a, 2);
    srv.mmio_w32(0, 0x050, 0); srv.wait_irq(1);
    uint32_t st = srv.mmio_r32(0, 0x070), isr = srv.mmio_r32(0, 0x060);
    assert((st & 64u) && (isr & 2u)); srv.mmio_w32(0, 0x064, isr);
  };
  check_malformed({{HDR_GPA, 16, 4u /*INDIRECT*/, 0}});
  check_malformed({{HDR_GPA, 16, 1u, 1}, {STATUS_GPA, 1, 3u, 0}});

  // P1-5: Partial-batch atomicity on failed 2nd used->idx write
  blk.init(srv, f0);
  srv.store(HDR_GPA, &fl0, 16);
  VirtqDesc b0{HDR_GPA, 16, 1, 1}, b1{STATUS_GPA, 1, 2, 0}, b2{HDR_GPA, 16, 1, 3}, b3{STATUS_GPA, 1, 2, 0};
  srv.store(DESC_GPA, &b0, 16); srv.store(DESC_GPA + 16, &b1, 16);
  srv.store(DESC_GPA + 32, &b2, 16); srv.store(DESC_GPA + 48, &b3, 16);
  uint16_t bh0 = 0, bh1 = 2, ba2 = 2;
  srv.store(AVAIL_GPA + 4, &bh0, 2); srv.store(AVAIL_GPA + 6, &bh1, 2); srv.store(AVAIL_GPA + 2, &ba2, 2);
  inj_uidx_fail = true; uidx_fail_cd = 2;
  srv.mmio_w32(0, 0x050, 0); srv.wait_irq(1);
  uint16_t uidx = 0; srv.load(USED_GPA + 2, &uidx, 2);
  assert(uidx == 1u && (srv.mmio_r32(0, 0x060) & 3u) == 3u && (srv.mmio_r32(0, 0x070) & 64u));
  srv.mmio_w32(0, 0x064, srv.mmio_r32(0, 0x060));

  // Prolonged SWRITE BUSY deferral on Status=0 (with intervening gbus_rstn) AND QueueReady=0
  auto test_stall_defer = [&](uint32_t reg_off, uint8_t wstrb, bool inject_gbus_rst) {
    blk.init(srv, f0);
    srv.store(HDR_GPA, &fl0, 16);
    srv.store(DESC_GPA, &b0, 16); srv.store(DESC_GPA + 16, &b1, 16);
    uint16_t h = 0, a = 1; srv.store(AVAIL_GPA + 4, &h, 2); srv.store(AVAIL_GPA + 2, &a, 2);
    arm_stall_uidx = true; srv.mmio_w32(0, 0x050, 0); srv.wait_irq(1, 20000000);
    assert(stall_active);
    srv.mmio_w32(0, 0x064, srv.mmio_r32(0, 0x060));
    if (inject_gbus_rst) { srv.sim.pulse_gbus_rstn(4); srv.sim.tick_gbus(12); srv.sim.tick_cpu(12); }
    if (reg_off == 0x044u) srv.mmio_w32(0, 0x030, 0);
    stall_reads = 0; cnt_stall_reads = true;
    SimHarness::CpuAxiTxn dtx; dtx.start_write(0x310A0000u + reg_off, 2, {0ULL}, {wstrb});
    for (int g = 0; stall_reads < 120u; ++g) { assert(srv.service_once(&dtx)); srv.sim.step_event_with_cpu(&dtx); assert(!dtx.done && g < 4000000); }
    cnt_stall_reads = false; srv.sim.ram.stall_w = false; stall_active = false;
    for (int g = 0; !dtx.done; ++g) { assert(srv.service_once(&dtx)); srv.sim.step_event_with_cpu(&dtx); assert(g < 2000000); }
    assert(dtx.resp == 0 && srv.mmio_r32(0, reg_off) == 0u);
  };
  test_stall_defer(0x070u, 0x0Fu, /*inject_gbus_rst=*/true);
  test_stall_defer(0x044u, 0xF0u, /*inject_gbus_rst=*/false);

  // IRQ reconciliation across independent gbus_rstn (idle + strict zero-idle empty QueueNotify)
  blk.init(srv, f0);
  srv.store(HDR_GPA, &fl0, 16); srv.store(DESC_GPA, &b0, 16); srv.store(DESC_GPA + 16, &b1, 16);
  srv.store(AVAIL_GPA + 4, &h0, 2); srv.store(AVAIL_GPA + 2, &a1, 2);
  srv.mmio_w32(0, 0x050, 0); srv.wait_irq(1);
  srv.sim.auto_gate_cpu = false; srv.sim.cpu_clk_gated = true;
  srv.sim.pulse_gbus_rstn(4); srv.sim.tick_gbus(6);
  srv.sim.cpu_clk_gated = false; srv.sim.tick_cpu(4);
  assert((srv.sim.dut->virtio_irq & 1u) == 0u);
  srv.wait_irq(1); // Idle reconciliation restored IRQ!
  // Zero-idle empty QueueNotify reconciliation
  srv.sim.cpu_clk_gated = true; srv.sim.pulse_gbus_rstn(4); srv.sim.tick_gbus(6);
  srv.sim.cpu_clk_gated = false; srv.sim.tick_cpu(16); srv.sim.tick_gbus(16);
  assert((srv.sim.dut->virtio_irq & 1u) == 0u);
  SimHarness::CpuAxiTxn eq; eq.start_write(0x310A0050u, 2, {0ULL}, {0x0Fu});
  srv.sim.wait_vio_req(&eq);
  idle_polls_notify = irq_sets_notify = 0; cnt_notify_reconcile = true;
  for (int g = 0; !eq.done || irq_sets_notify == 0u; ++g) {
    assert(srv.service_once(&eq)); srv.sim.step_event_with_cpu(&eq); assert(g < 2000000);
  }
  cnt_notify_reconcile = false;
  assert(eq.resp == 0 && idle_polls_notify == 0u && irq_sets_notify >= 1u);
  srv.mmio_w32(0, 0x064, srv.mmio_r32(0, 0x060));
  srv.mmio_w32(0, 0x070, 0);
  printf("[E2E-RTL] END-TO-END VIRTIO-BLK VERILATOR + DAEMON TEST PASSED!\n");
  return 0;
}

// ---- E2E Suite 2 (--e2e-irq-fail-sock): Fatal CSR_VIO_IRQ_SET transport failure ----
static int run_e2e_irq_fail_server(const std::string &sock_path) {
  E2eServer srv(16 * 1024 * 1024, false);
  if (!srv.listen_and_accept(sock_path, "E2E-IRQ-FAIL")) return 1;
  srv.wait_daemon_ready();
  bool arm_fail = false, failed = false;
  srv.on_reg_write = [&](uint16_t off, uint32_t, int32_t &st, SimHarness::CpuAxiTxn *) -> bool {
    if (arm_fail && off == 0x5014u) { arm_fail = false; failed = true; st = uvhs::GBUS_STATUS_ERR_IO; return true; }
    return false;
  };
  GuestBlk blk; blk.init(srv, 1u << 9);
  VirtioBlkReqHdr fl{4, 0, 0}; srv.store(0x80200000ULL, &fl, 16);
  VirtqDesc d0{0x80200000ULL, 16, 1, 1}, d1{0x80200100ULL, 1, 2, 0};
  srv.store(blk.desc_gpa, &d0, 16); srv.store(blk.desc_gpa + 16, &d1, 16);
  uint16_t h0 = 0, a1 = 1; srv.store(blk.avail_gpa + 4, &h0, 2); srv.store(blk.avail_gpa + 2, &a1, 2);
  arm_fail = true; srv.mmio_w32(0, 0x050, 0);
  bool disc = false;
  for (int i = 0; i < 2000000; ++i) { if (!srv.service_once(nullptr)) { disc = true; break; } srv.sim.step_event(); }
  assert(failed && disc);
  printf("[E2E-IRQ-FAIL] PASS: Daemon exited promptly on CSR_VIO_IRQ_SET failure!\n");
  return 0;
}

// ---- E2E Suite 3 (--e2e-r7-sock): Reset/Resync Ordering Regressions (R7..R10) ----
static int run_e2e_r7_server(const std::string &sock_path) {
  E2eServer srv(16 * 1024 * 1024, false);
  // Pre-seed DONE=1, DONE_SEQ=1, BRESP=OKAY before --no-reset daemon connects
  uint32_t pre = srv.sim.swrite_exec(0x80080000u, 0x5566778811223344ULL, 0xFF, 1);
  assert((pre & 0x100u) && ((pre >> 10) & 3u) == 0u && ((pre >> 12) & 0xFu) == 1u);
  if (!srv.listen_and_accept(sock_path, "E2E-R7")) return 1;
  srv.wait_daemon_ready();

  bool arm1 = false, inj1 = false, saw_go1 = false; uint64_t aw1_b = 0, aw1_a = 0; uint32_t seq1 = 0;
  bool arm2 = false, inj2 = false, saw_cm2 = false, saw_ack0_2 = false, cnt_dma2 = false; uint32_t stale_dma2 = 0;
  bool arm3 = false, inj3 = false, rst2_3 = false, saw_z200 = false, res3 = false;
  uint32_t off_rd3 = 0, tot_rd3 = 0; SimHarness::CpuAxiTxn *qtx3 = nullptr;
  bool arm3b = false, inj3b = false, saw_resync3b = false; SimHarness::CpuAxiTxn *qtx3b = nullptr;
  bool arm4 = false, inj4 = false, saw_cm4 = false, saw_rej4 = false, cnt_dma4 = false; uint32_t stale_dma4 = 0;
  SimHarness::CpuAxiTxn *qtx4 = nullptr;

  bool force_zero200 = false;
  srv.on_reg_read_pre = [&](uint16_t off, uint32_t &, SimHarness::CpuAxiTxn *) {
    force_zero200 = false;
    if (arm3 && !inj3 && off == 0x5010u) {
      while (!qtx3->done) srv.sim.step_event_with_cpu(qtx3);
      assert(qtx3->resp == 0);
      srv.sim.cpu_clk_gated = true; srv.sim.pulse_gbus_rstn(4); srv.sim.tick_gbus(6);
      arm3 = false; inj3 = true;
    }
    if (inj3 && !res3 && off == 0x5010u && !rst2_3 && off_rd3 == 199u) {
      srv.sim.pulse_gbus_rstn(4); rst2_3 = true; force_zero200 = true;
    }
    if (arm3b && !inj3b && off == 0x5010u) {
      while (!qtx3b->done) srv.sim.step_event_with_cpu(qtx3b);
      assert(qtx3b->resp == 0);
      srv.sim.pulse_gbus_rstn(4); srv.sim.tick_gbus(20); srv.sim.tick_cpu(20);
      arm3b = false; inj3b = true;
    }
  };
  srv.on_reg_read_post = [&](uint16_t off, uint32_t &v, SimHarness::CpuAxiTxn *) {
    if (inj3b && !saw_resync3b && off == 0x5010u && (v & 0x15u) == 0x15u) saw_resync3b = true;
    if (force_zero200) v = 0u;
    if (saw_cm2 && off == 0x5010u && (v & 3u) == 0u) saw_ack0_2 = true;
    if (inj3 && !res3 && off == 0x5010u) {
      tot_rd3++;
      if (rst2_3 && tot_rd3 == 200u) { assert((v & 0xFu) == 0u && (v >> 16) == 0u); saw_z200 = true; }
      if ((v & 1u) == 1u && (v & 4u) == 0u) off_rd3++;
      if (tot_rd3 >= 205u) { srv.sim.cpu_clk_gated = false; res3 = true; }
    }
    if (saw_cm4 && off == 0x5010u && (v & 7u) == 6u) saw_rej4 = true;
  };
  srv.on_reg_read_batch = [&](uint64_t base, uint32_t cnt, const std::vector<uint8_t> &out, SimHarness::CpuAxiTxn *tx) {
    if (base != 0x5000u || cnt != 3u) return;
    uint32_t s0 = 0, a1 = 0; std::memcpy(&s0, out.data(), 4); std::memcpy(&a1, out.data() + 4, 4);
    if ((s0 & 1u) == 0u || (s0 & (1u << 6)) != 0u || (a1 & 0xFFFu) != 0x050u) return;
    if (arm2) {
      arm2 = false; inj2 = true;
      srv.sim.dut->cpu_rstn = srv.sim.dut->cpu_rstn_gbus = 0;
      if (tx) { tx->active = false; srv.sim.drive_cpu_axi(*tx); }
      srv.sim.tick_gbus(8); srv.sim.tick_cpu(8);
      srv.sim.dut->cpu_rstn = srv.sim.dut->cpu_rstn_gbus = 1;
      srv.sim.tick_gbus(20); srv.sim.tick_cpu(20);
      cnt_dma2 = true;
    } else if (arm4) {
      arm4 = false; inj4 = true; srv.sim.pulse_gbus_rstn(4);
      while (!qtx4->done) srv.sim.step_event_with_cpu(qtx4);
      assert(qtx4->resp == 2);
      srv.sim.tick_gbus(20); srv.sim.tick_cpu(20);
      cnt_dma4 = true;
    }
  };
  srv.on_reg_write = [&](uint16_t off, uint32_t v, int32_t &, SimHarness::CpuAxiTxn *tx) -> bool {
    if (inj2 && !saw_cm2 && off == 0x5010u) saw_cm2 = true;
    if (inj4 && !saw_cm4 && off == 0x5010u) saw_cm4 = true;
    if (arm1 && !inj1 && off == 0x5038u) {
      srv.sim.csr_write(off, v, tx); arm1 = false; inj1 = true; aw1_b = srv.sim.ram.aw_accept_count;
      srv.sim.dut->cpu_rstn = srv.sim.dut->cpu_rstn_gbus = 0; srv.sim.tick_gbus(6); srv.sim.tick_cpu(6);
      srv.sim.cpu_clk_gated = true; srv.sim.dut->cpu_rstn = srv.sim.dut->cpu_rstn_gbus = 1; srv.sim.tick_gbus(4);
      return true;
    }
    if (inj1 && !saw_go1 && off == 0x503Cu && (v & 0x100u)) {
      seq1 = (v >> 12) & 0xFu; assert(seq1 != 1u && (srv.sim.csr_read(0x503C) & 0x200u) != 0u);
      srv.sim.csr_write(off, v); srv.sim.cpu_clk_gated = false;
      srv.sim.tick_gbus(20); srv.sim.tick_cpu(20);
      aw1_a = srv.sim.ram.aw_accept_count; saw_go1 = true;
      return true;
    }
    return false;
  };
  srv.on_dma_read  = [&](uint64_t, uint32_t, SimHarness::CpuAxiTxn *) { if (cnt_dma2) stale_dma2++; if (cnt_dma4) stale_dma4++; };
  srv.on_dma_write = [&](uint64_t, uint32_t) { if (cnt_dma2) stale_dma2++; if (cnt_dma4) stale_dma4++; };

  GuestBlk blk;
  auto prep_flush = [&](uint64_t hdr, uint64_t st) {
    VirtioBlkReqHdr fl{4, 0, 0}; srv.store(hdr, &fl, 16);
    uint8_t s = 0xEE; srv.store(st, &s, 1);
    VirtqDesc d0{hdr, 16, 1, 1}, d1{st, 1, 2, 0};
    srv.store(blk.desc_gpa, &d0, 16); srv.store(blk.desc_gpa + 16, &d1, 16);
    uint16_t h = 0, a = 1; srv.store(blk.avail_gpa + 4, &h, 2); srv.store(blk.avail_gpa + 2, &a, 2);
  };

  // Subtest 1: --no-reset retained DONE_SEQ=1 + CPU reset + ignored GO -> 0 AW
  blk.init(srv, 1u << 9); prep_flush(0x80200000ULL, 0x80200100ULL);
  arm1 = true; srv.mmio_w32(0, 0x050, 0);
  for (int g = 0; !saw_go1; ++g) { assert(srv.service_once(nullptr)); srv.sim.step_event(); assert(g < 2000000); }
  srv.pump(4000);
  uint16_t uidx1 = 0xFFFF; srv.load(blk.used_gpa + 2, &uidx1, 2);
  assert(aw1_a == aw1_b && uidx1 == 0u && srv.mmio_r32(0, 0x070) == 0u);
  printf("[E2E-R7] PASS Subtest 1 (seq=%u != 1, 0 AW, clean reset)\n", seq1);

  // Subtest 2: CPU reset between QueueNotify poll & COMMIT -> 0 stale DMA
  blk.init(srv, 1u << 9); prep_flush(0x80200000ULL, 0x80200100ULL);
  arm2 = true;
  SimHarness::CpuAxiTxn q2; q2.start_write(0x310A0050u, 2, {0ULL}, {0x0Fu});
  for (int g = 0; !saw_ack0_2; ++g) { assert(srv.service_once(&q2)); srv.sim.step_event_with_cpu(&q2); assert(g < 2000000); }
  assert(srv.mmio_r32(0, 0x000) == 0x74726976u && stale_dma2 == 0u); cnt_dma2 = false;
  printf("[E2E-R7] PASS Subtest 2 (rejected QueueNotify commit -> 0 stale DMA)\n");

  // Subtest 3: Post-COMMIT gbus_rstn + 2nd gbus_rstn at read 200 + 205 offline reads -> 1 completion & IRQ
  blk.init(srv, 1u << 9); prep_flush(0x80200000ULL, 0x80200100ULL);
  SimHarness::CpuAxiTxn q3; q3.start_write(0x310A0050u, 2, {0ULL}, {0x0Fu}); qtx3 = &q3; arm3 = true;
  for (int g = 0; !res3; ++g) { assert(srv.service_once(q3.done ? nullptr : &q3)); srv.sim.step_event_with_cpu(q3.done ? nullptr : &q3); assert(g < 20000000); }
  srv.wait_irq(1);
  uint16_t u3 = 0; uint8_t s3 = 0xFF; srv.load(blk.used_gpa + 2, &u3, 2); srv.load(0x80200100ULL, &s3, 1);
  assert(saw_z200 && u3 == 1u && s3 == 0u);
  srv.mmio_w32(0, 0x064, srv.mmio_r32(0, 0x060));
  printf("[E2E-R7] PASS Subtest 3 (2nd gbus_rstn @ read 200 -> 1 completion + IRQ)\n");

  // Subtest 3b: Short post-COMMIT gbus_rstn (0x5010[4] deferral) -> 1 completion & IRQ
  blk.init(srv, 1u << 9); prep_flush(0x80200000ULL, 0x80200100ULL);
  SimHarness::CpuAxiTxn q3b; q3b.start_write(0x310A0050u, 2, {0ULL}, {0x0Fu}); qtx3b = &q3b; arm3b = true;
  for (int g = 0; !q3b.done || (srv.sim.dut->virtio_irq & 1u) == 0u; ++g) {
    assert(srv.service_once(q3b.done ? nullptr : &q3b));
    srv.sim.step_event_with_cpu(q3b.done ? nullptr : &q3b);
    assert(g < 2000000);
  }
  uint16_t u3b = 0; uint8_t s3b = 0xFF; srv.load(blk.used_gpa + 2, &u3b, 2); srv.load(0x80200100ULL, &s3b, 1);
  assert(saw_resync3b && u3b == 1u && s3b == 0u);
  srv.mmio_w32(0, 0x064, srv.mmio_r32(0, 0x060));
  printf("[E2E-R7] PASS Subtest 3b (short gbus_rstn 0x5010[4] deferral)\n");

  // Subtest 4: Pre-COMMIT gbus_rstn (guest SLVERR, cpu_alive=1) -> 0 stale DMA
  blk.init(srv, 1u << 9); prep_flush(0x80200000ULL, 0x80200100ULL);
  SimHarness::CpuAxiTxn q4; q4.start_write(0x310A0050u, 2, {0ULL}, {0x0Fu}); qtx4 = &q4; arm4 = true;
  for (int g = 0; !saw_rej4; ++g) { assert(srv.service_once(q4.done ? nullptr : &q4)); srv.sim.step_event_with_cpu(q4.done ? nullptr : &q4); assert(g < 2000000); }
  assert(srv.mmio_r32(0, 0x000) == 0x74726976u && stale_dma4 == 0u); cnt_dma4 = false;
  printf("[E2E-R7] PASS Subtest 4 (pre-COMMIT gbus_rstn SLVERR -> 0 stale DMA)\n");
  return 0;
}

// ---- E2E Suite 4 (--e2e-net-sock): Dual-Slot BLK + NET (ARP/ICMP/UDP/HTTP 32 KiB) ----
static int run_e2e_net_server(const std::string &sock_path, uint16_t http_port, uint16_t udp_port) {
  E2eServer srv(16 * 1024 * 1024, false);
  if (!srv.listen_and_accept(sock_path, "E2E-NET")) return 1;

  bool cnt_dma = false; uint64_t dma_ops = 0;
  srv.on_dma_read  = [&](uint64_t, uint32_t, SimHarness::CpuAxiTxn *) { if (cnt_dma) dma_ops++; };
  srv.on_dma_write = [&](uint64_t, uint32_t) { if (cnt_dma) dma_ops++; };

  auto rd16 = [](const uint8_t *p) { return uint16_t((p[0] << 8) | p[1]); };
  auto rd32 = [](const uint8_t *p) { return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) | (uint32_t(p[2]) << 8) | p[3]; };
  auto wr16 = [](uint8_t *p, uint16_t v) { p[0] = uint8_t(v >> 8); p[1] = uint8_t(v); };
  auto wr32 = [](uint8_t *p, uint32_t v) { p[0] = uint8_t(v >> 24); p[1] = uint8_t(v >> 16); p[2] = uint8_t(v >> 8); p[3] = uint8_t(v); };
  auto csum = [](const uint8_t *d, size_t n) {
    uint32_t s = 0;
    for (size_t i = 0; i + 1 < n; i += 2) s += (uint32_t(d[i]) << 8) | d[i + 1];
    if (n & 1) s += uint32_t(d[n - 1]) << 8;
    while (s >> 16) s = (s & 0xFFFFu) + (s >> 16);
    return uint16_t(~s & 0xFFFFu);
  };
  auto l4_csum = [&](uint32_t sip, uint32_t dip, uint8_t proto, const uint8_t *l4, size_t n) {
    uint8_t ps[12]; wr32(ps, sip); wr32(ps + 4, dip); ps[8] = 0; ps[9] = proto; wr16(ps + 10, uint16_t(n));
    uint32_t s = 0;
    for (size_t i = 0; i < 12; i += 2) s += (uint32_t(ps[i]) << 8) | ps[i + 1];
    for (size_t i = 0; i + 1 < n; i += 2) s += (uint32_t(l4[i]) << 8) | l4[i + 1];
    if (n & 1) s += uint32_t(l4[n - 1]) << 8;
    while (s >> 16) s = (s & 0xFFFFu) + (s >> 16);
    return uint16_t(~s & 0xFFFFu);
  };

  srv.wait_daemon_ready();
  // Step 1: Dual-slot discovery + MAC + LINK_UP
  assert(srv.mmio_r32(0, 0x008) == 2u && srv.mmio_r32(1, 0x008) == 1u && srv.mmio_r32(2, 0x008) == 0u);
  uint32_t mw0 = srv.mmio_r32(1, 0x100), mw1 = srv.mmio_r32(1, 0x104);
  uint8_t gmac[6] = {uint8_t(mw0), uint8_t(mw0 >> 8), uint8_t(mw0 >> 16), uint8_t(mw0 >> 24), uint8_t(mw1), uint8_t(mw1 >> 8)};
  assert(gmac[0] == 0x52 && gmac[5] == 0x56 && uint16_t(mw1 >> 16) == 1u);

  // Setup Slot 1 RX(q0) + TX(q1)
  const uint64_t RX_D = 0x80200000ULL, RX_A = 0x80201000ULL, RX_U = 0x80202000ULL, RX_B = 0x80210000ULL;
  const uint64_t TX_D = 0x80204000ULL, TX_A = 0x80205000ULL, TX_U = 0x80206000ULL, TX_H = 0x80230000ULL, TX_F = 0x80231000ULL;
  constexpr uint32_t QN = 16;
  auto init_net_slot = [&]() {
    srv.zero_ram(RX_A, 256); srv.zero_ram(RX_U, 256); srv.zero_ram(TX_A, 256); srv.zero_ram(TX_U, 256);
    srv.mmio_w32(1, 0x070, 0); srv.mmio_w32(1, 0x070, 1 | 2);
    srv.mmio_w32(1, 0x024, 0); srv.mmio_w32(1, 0x020, (1u << 5) | (1u << 16));
    srv.mmio_w32(1, 0x024, 1); srv.mmio_w32(1, 0x020, 1u);
    srv.mmio_w32(1, 0x070, 1 | 2 | 8);
    for (uint32_t q = 0; q < 2; ++q) {
      srv.mmio_w32(1, 0x030, q); srv.mmio_w32(1, 0x038, QN);
      srv.mmio_w32(1, 0x080, uint32_t(q ? TX_D : RX_D)); srv.mmio_w32(1, 0x084, 0);
      srv.mmio_w32(1, 0x090, uint32_t(q ? TX_A : RX_A)); srv.mmio_w32(1, 0x094, 0);
      srv.mmio_w32(1, 0x0A0, uint32_t(q ? TX_U : RX_U)); srv.mmio_w32(1, 0x0A4, 0);
      srv.mmio_w32(1, 0x044, 1);
    }
    srv.mmio_w32(1, 0x070, 1 | 2 | 8 | 4);
  };
  init_net_slot();
  srv.mmio_w32(1, 0x030, 2); assert(srv.mmio_r32(1, 0x034) == 0u);

  uint16_t rx_a = 0, rx_u = 0, tx_a = 0, tx_u = 0;
  for (uint16_t i = 0; i < QN; ++i) {
    VirtqDesc d{RX_B + uint64_t(i) * 2048ULL, 2048u, 2u, 0};
    srv.store(RX_D + i * 16ULL, &d, 16); srv.store(RX_A + 4 + i * 2ULL, &i, 2); rx_a++;
  }
  srv.store(RX_A + 2, &rx_a, 2); srv.mmio_w32(1, 0x050, 0);

  auto send_eth = [&](const std::vector<uint8_t> &f) {
    uint8_t z[12]{}; srv.store(TX_H, z, 12); srv.store(TX_F, f.data(), f.size());
    VirtqDesc d0{TX_H, 12, 1, 1}, d1{TX_F, uint32_t(f.size()), 0, 0};
    srv.store(TX_D, &d0, 16); srv.store(TX_D + 16, &d1, 16);
    uint16_t h = 0; srv.store(TX_A + 4 + (tx_a % QN) * 2ULL, &h, 2); tx_a++; srv.store(TX_A + 2, &tx_a, 2);
    srv.mmio_w32(1, 0x050, 1);
    for (int g = 0;; ++g) {
      uint16_t cur = 0; srv.load(TX_U + 2, &cur, 2);
      if (cur != tx_u && (srv.sim.dut->virtio_irq & 2u)) { tx_u = cur; break; }
      assert(srv.service_once(nullptr)); srv.sim.step_event(); assert(g < 2000000);
    }
  };
  auto recv_eth = [&](std::vector<uint8_t> &out) -> bool {
    for (int g = 0; g < 4000000; ++g) {
      uint16_t cur = 0; srv.load(RX_U + 2, &cur, 2);
      if (cur != rx_u) {
        VirtqUsedElem ue{}; srv.load(RX_U + 4 + (rx_u % QN) * 8ULL, &ue, 8);
        assert(ue.id < QN && ue.len > 12u && ue.len <= 2048u);
        std::vector<uint8_t> raw(ue.len); srv.load(RX_B + uint64_t(ue.id) * 2048ULL, raw.data(), ue.len);
        for (int k = 0; k < 12; ++k) assert(raw[k] == 0);
        out.assign(raw.begin() + 12, raw.end()); rx_u++;
        uint16_t id16 = uint16_t(ue.id); srv.store(RX_A + 4 + (rx_a % QN) * 2ULL, &id16, 2);
        rx_a++; srv.store(RX_A + 2, &rx_a, 2);
        if (srv.sim.dut->virtio_irq & 2u) { uint32_t isr = srv.mmio_r32(1, 0x060); if (isr) srv.mmio_w32(1, 0x064, isr); }
        if ((rx_u % 4u) == 0u) srv.mmio_w32(1, 0x050, 0);
        return true;
      }
      if (!srv.service_once(nullptr)) return false;
      srv.sim.step_event();
    }
    return false;
  };

  constexpr uint32_t GIP = 0x0A00020Fu, GWIP = 0x0A000202u;
  uint8_t gwmac[6]{};
  // Step 2: ARP + IRQ isolation
  {
    std::vector<uint8_t> arp(42, 0), rep;
    std::memset(arp.data(), 0xFF, 6); std::memcpy(arp.data() + 6, gmac, 6); wr16(arp.data() + 12, 0x0806);
    uint8_t *a = arp.data() + 14; wr16(a, 1); wr16(a + 2, 0x0800); a[4] = 6; a[5] = 4; wr16(a + 6, 1);
    std::memcpy(a + 8, gmac, 6); wr32(a + 14, GIP); wr32(a + 24, GWIP);
    send_eth(arp); srv.sim.tick_cpu(6);
    assert((srv.sim.dut->virtio_irq & 3u) == 2u);
    assert(recv_eth(rep) && rep.size() >= 42 && rd16(rep.data() + 20) == 2u && rd32(rep.data() + 28) == GWIP);
    std::memcpy(gwmac, rep.data() + 22, 6);
  }
  auto build_ip = [&](uint8_t proto, const std::vector<uint8_t> &l4) {
    std::vector<uint8_t> f(34 + l4.size(), 0);
    std::memcpy(f.data(), gwmac, 6); std::memcpy(f.data() + 6, gmac, 6); wr16(f.data() + 12, 0x0800);
    uint8_t *ip = f.data() + 14; ip[0] = 0x45; wr16(ip + 2, uint16_t(20 + l4.size()));
    wr16(ip + 4, 1); wr16(ip + 6, 0x4000); ip[8] = 64; ip[9] = proto;
    wr32(ip + 12, GIP); wr32(ip + 16, GWIP); wr16(ip + 10, csum(ip, 20));
    std::memcpy(ip + 20, l4.data(), l4.size());
    return f;
  };
  // Step 3: ICMP 1000B Echo
  {
    std::vector<uint8_t> ic(1008, 0), rep; ic[0] = 8; wr16(ic.data() + 4, 0x1234); wr16(ic.data() + 6, 7);
    for (size_t k = 0; k < 1000; ++k) ic[8 + k] = uint8_t((k * 37 + 0xA5) & 0xFF);
    wr16(ic.data() + 2, csum(ic.data(), ic.size()));
    send_eth(build_ip(1, ic));
    assert(recv_eth(rep) && rep.size() >= 1042 && csum(rep.data() + 14, 20) == 0 && csum(rep.data() + 34, 1008) == 0);
    assert(rep[34] == 0 && std::memcmp(rep.data() + 42, ic.data() + 8, 1000) == 0);
  }
  // Step 4: UDP NAT roundtrip
  if (udp_port > 0) {
    const std::string msg = "HELLO_UVHS_VIRTIO_NET_UDP_2026";
    std::vector<uint8_t> u(8 + msg.size(), 0), rep;
    wr16(u.data(), 40001); wr16(u.data() + 2, udp_port); wr16(u.data() + 4, uint16_t(u.size()));
    std::memcpy(u.data() + 8, msg.data(), msg.size());
    wr16(u.data() + 6, l4_csum(GIP, GWIP, 17, u.data(), u.size()));
    send_eth(build_ip(17, u));
    assert(recv_eth(rep) && rep.size() >= 42 && rep[23] == 17);
    uint16_t ul = rd16(rep.data() + 38);
    assert(l4_csum(GWIP, GIP, 17, rep.data() + 34, ul) == 0);
    assert(std::string(reinterpret_cast<const char *>(rep.data() + 42), ul - 8) == "ECHO:" + msg);
  }
  // Step 5: TCP HTTP 32 KiB + final TCP_ACK after FIN|ACK
  if (http_port > 0) {
    uint32_t gseq = 0x20001000u, snxt = 0;
    auto send_tcp = [&](uint8_t fl, const uint8_t *pl, size_t n) {
      std::vector<uint8_t> t(20 + n, 0);
      wr16(t.data(), 41234); wr16(t.data() + 2, http_port); wr32(t.data() + 4, gseq); wr32(t.data() + 8, snxt);
      t[12] = 0x50; t[13] = fl; wr16(t.data() + 14, 32768);
      if (n) std::memcpy(t.data() + 20, pl, n);
      wr16(t.data() + 16, l4_csum(GIP, GWIP, 6, t.data(), t.size()));
      send_eth(build_ip(6, t));
    };
    send_tcp(0x02, nullptr, 0); gseq++;
    std::vector<uint8_t> rep, stream;
    assert(recv_eth(rep) && rep[23] == 6 && (rep[47] & 0x12u) == 0x12u && rd32(rep.data() + 42) == gseq);
    snxt = rd32(rep.data() + 38) + 1u;
    std::string req = "GET /payload.bin HTTP/1.0\r\nHost: 10.0.2.2\r\n\r\n";
    send_tcp(0x18, reinterpret_cast<const uint8_t *>(req.data()), req.size()); gseq += uint32_t(req.size());
    bool got_fin = false;
    while (!got_fin) {
      assert(recv_eth(rep));
      if (rep.size() < 54 || rd16(rep.data() + 12) != 0x0800 || rep[23] != 6) continue;
      uint16_t tl = rd16(rep.data() + 16) - 20; const uint8_t *rt = rep.data() + 34;
      assert(l4_csum(GWIP, GIP, 6, rt, tl) == 0);
      size_t doff = size_t(rt[12] >> 4) * 4, dlen = tl - doff;
      uint32_t ss = rd32(rt + 4);
      if (ss == snxt && dlen) { stream.insert(stream.end(), rt + doff, rt + doff + dlen); snxt += uint32_t(dlen); }
      if ((rt[13] & 1u) && ss + uint32_t(dlen) == snxt) { snxt++; got_fin = true; }
      if (dlen || got_fin) { send_tcp(got_fin ? 0x11u : 0x10u, nullptr, 0); if (got_fin) gseq++; }
    }
    bool got_ack = false;
    for (int w = 0; w < 4 && !got_ack; ++w) {
      assert(recv_eth(rep));
      if (rep.size() < 54 || rep[23] != 6) continue;
      assert((rep[47] & 4u) == 0u); // No RST!
      if ((rep[47] & 0x10u) && rd32(rep.data() + 42) == gseq) got_ack = true;
    }
    assert(got_ack);
    const char *sep = "\r\n\r\n";
    auto it = std::search(stream.begin(), stream.end(), sep, sep + 4);
    assert(it != stream.end());
    std::vector<uint8_t> body(it + 4, stream.end());
    assert(body.size() == 32768u);
    for (size_t k = 0; k < body.size(); ++k) assert(body[k] == uint8_t(((k * 131u) ^ (k >> 3) ^ 0x5Au) & 0xFFu));
    uint32_t isr1 = srv.mmio_r32(1, 0x060); if (isr1) srv.mmio_w32(1, 0x064, isr1);
  }

  // Step 6: Concurrent Slot 0 BLK + Slot 1 reset isolation
  {
    GuestBlk blk; srv.mmio_w32(0, 0x014, 0); blk.init(srv, srv.mmio_r32(0, 0x010));
    uint8_t pat[1024], rdb[1024]{}, st = 0xFF;
    for (int k = 0; k < 1024; ++k) pat[k] = uint8_t(k ^ 0xC3);
    VirtioBlkReqHdr wh{1, 0, 4}, rh{0, 0, 4}; uint32_t ulen = 0;
    srv.store(0x80110000ULL, &wh, 16); srv.store(0x80111000ULL, pat, 1024); srv.store(0x80112000ULL, &st, 1);
    blk.submit_and_wait(srv, {{0x80110000ULL, 16, 0, 0}, {0x80111000ULL, 1024, 0, 0}, {0x80112000ULL, 1, 2, 0}}, ulen);
    srv.store(0x80110000ULL, &rh, 16); srv.store(0x80111000ULL, rdb, 1024);
    blk.submit_and_wait(srv, {{0x80110000ULL, 16, 0, 0}, {0x80111000ULL, 1024, 2, 0}, {0x80112000ULL, 1, 2, 0}}, ulen);
    srv.load(0x80111000ULL, rdb, 1024); assert(std::memcmp(pat, rdb, 1024) == 0);
    srv.mmio_w32(1, 0x070, 0); srv.sim.tick_cpu(6);
    assert((srv.sim.dut->virtio_irq & 2u) == 0u && srv.mmio_r32(0, 0x070) == (1u | 2u | 8u | 4u));
  }

  // Step 7: Slot 2 placeholder + CPU-reset NET RX invalidation (0 stale DMA & rx_pending_ purged)
  {
    assert(srv.mmio_r32(2, 0x000) == 0x74726976u && srv.mmio_r32(2, 0x004) == 2u && srv.mmio_r32(2, 0x008) == 0u);
    init_net_slot();
    rx_a = rx_u = tx_a = tx_u = 0;
    // Stage a real inbound ARP reply in VirtioNetDevice::rx_pending_ while RX ring is empty.
    std::vector<uint8_t> arp(42, 0);
    std::memset(arp.data(), 0xFF, 6); std::memcpy(arp.data() + 6, gmac, 6); wr16(arp.data() + 12, 0x0806);
    uint8_t *a = arp.data() + 14; wr16(a, 1); wr16(a + 2, 0x0800); a[4] = 6; a[5] = 4; wr16(a + 6, 1);
    std::memcpy(a + 8, gmac, 6); wr32(a + 14, GIP); wr32(a + 24, GWIP);
    send_eth(arp);
    uint32_t isr1 = srv.mmio_r32(1, 0x060); if (isr1) srv.mmio_w32(1, 0x064, isr1);
    uint16_t rxu0 = 0; srv.load(RX_U + 2, &rxu0, 2); assert(rxu0 == 0u);
    const uint64_t SENT = 0x80500000ULL; uint8_t sbuf[256], chk[256]{}; std::memset(sbuf, 0xA5, 256);
    srv.store(SENT, sbuf, 256);
    VirtqDesc rd{SENT, 256, 2, 0}; srv.store(RX_D, &rd, 16);
    uint16_t h0 = 0, a1 = 1; srv.store(RX_A + 4, &h0, 2); srv.store(RX_A + 2, &a1, 2);
    dma_ops = 0; cnt_dma = true; uint64_t aw0 = srv.sim.ram.aw_accept_count;
    srv.sim.pulse_cpu_rstn(8); srv.sim.tick_gbus(20); srv.sim.tick_cpu(20);
    srv.pump(4000);
    assert(srv.mmio_r32(1, 0x070) == 0u && srv.mmio_r32(0, 0x070) == 0u);
    srv.mmio_w32(1, 0x030, 0); assert(srv.mmio_r32(1, 0x044) == 0u);
    cnt_dma = false; srv.load(SENT, chk, 256);
    assert(dma_ops == 0u && srv.sim.ram.aw_accept_count == aw0 && std::memcmp(chk, sbuf, 256) == 0 && srv.sim.dut->virtio_irq == 0u);
    // Re-init Slot 1, post SENT, kick RX Q0: pre-reset buffered ARP reply must NOT leak.
    init_net_slot();
    srv.store(RX_D, &rd, 16); srv.store(RX_A + 4, &h0, 2); srv.store(RX_A + 2, &a1, 2);
    srv.mmio_w32(1, 0x050, 0); srv.pump(2000);
    srv.load(RX_U + 2, &rxu0, 2); srv.load(SENT, chk, 256);
    assert(rxu0 == 0u && std::memcmp(chk, sbuf, 256) == 0 && (srv.sim.dut->virtio_irq & 2u) == 0u);
  }
  printf("[E2E-NET] DUAL-SLOT VIRTIO-BLK + VIRTIO-NET VERILATOR RTL E2E TEST PASSED!\n");
  return 0;
}

} // namespace

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  std::string e2e_sock, irq_fail_sock, r7_sock, net_sock;
  uint16_t http_port = 0, udp_port = 0;
  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    if (a == "--e2e-sock" && i + 1 < argc) e2e_sock = argv[++i];
    else if (a == "--e2e-irq-fail-sock" && i + 1 < argc) irq_fail_sock = argv[++i];
    else if (a == "--e2e-r7-sock" && i + 1 < argc) r7_sock = argv[++i];
    else if (a == "--e2e-net-sock" && i + 1 < argc) net_sock = argv[++i];
    else if (a == "--net-http-port" && i + 1 < argc) http_port = uint16_t(std::strtoul(argv[++i], nullptr, 0));
    else if (a == "--net-udp-port" && i + 1 < argc) udp_port = uint16_t(std::strtoul(argv[++i], nullptr, 0));
  }
  if (!e2e_sock.empty())      return run_e2e_server(e2e_sock);
  if (!irq_fail_sock.empty()) return run_e2e_irq_fail_server(irq_fail_sock);
  if (!r7_sock.empty())       return run_e2e_r7_server(r7_sock);
  if (!net_sock.empty())      return run_e2e_net_server(net_sock, http_port, udp_port);
  run_unit_tests();
  return 0;
}
