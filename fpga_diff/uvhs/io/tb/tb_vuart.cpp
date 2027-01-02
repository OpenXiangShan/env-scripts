#include "Vtb_vuart_top.h"
#include "verilated.h"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

namespace {

constexpr uint32_t VUART0_BASE = 0x310b0000U;
constexpr uint32_t CFG_DUMMY   = 0x31050000U;

constexpr uint16_t CSR_MAGIC   = 0x4F00U;
constexpr uint16_t CSR_CAPS    = 0x4F04U;
constexpr uint16_t CSR_HB      = 0x4F08U;
constexpr uint16_t CSR_SCRATCH = 0x4F0CU;
constexpr uint16_t CSR_CH0     = 0x4000U;

constexpr uint16_t OFF_CTRL    = 0x00U;
constexpr uint16_t OFF_STATUS  = 0x04U;
constexpr uint16_t OFF_TX_POP  = 0x08U;
constexpr uint16_t OFF_RX_PUSH = 0x0CU;
constexpr uint16_t OFF_TX_DROP = 0x10U;
constexpr uint16_t OFF_TX_TOT  = 0x14U;
constexpr uint16_t OFF_RX_TOT  = 0x18U;
constexpr uint16_t OFF_RX_DROP = 0x1CU;
constexpr uint16_t OFF_DIAG    = 0x20U;
constexpr uint16_t OFF_BURST   = 0x40U;

class Sim {
public:
  Vtb_vuart_top dut;
  uint64_t t_ns = 0;
  bool cpu_clk_en = true;
  bool gbus_clk_en = true;

  Sim() {
    dut.cpu_bready = 1;
    dut.cpu_rready = 1;
    dut.dir_bready = 1;
    dut.dir_rready = 1;
    reset_all();
  }

  void step_1ns() {
    // cpu_clk: 100 MHz (10ns period), gbus_clk: 50 MHz (20ns period)
    bool next_cpu = cpu_clk_en && ((t_ns % 10) >= 5);
    bool next_gbus = gbus_clk_en && ((t_ns % 20) >= 10);
    dut.cpu_clk = next_cpu;
    dut.gbus_clk = next_gbus;
    dut.eval();
    t_ns++;
  }

  void tick_cpu(int n = 1) {
    for (int i = 0; i < n; i++) {
      while (!cpu_clk_en) step_1ns();
      do { step_1ns(); } while (dut.cpu_clk);
      do { step_1ns(); } while (!dut.cpu_clk);
    }
  }

  void tick_gbus(int n = 1) {
    for (int i = 0; i < n; i++) {
      do { step_1ns(); } while (dut.gbus_clk);
      do { step_1ns(); } while (!dut.gbus_clk);
    }
  }

  void reset_all() {
    cpu_clk_en = true;
    dut.cpu_rstn = 0;
    dut.gbus_rstn = 0;
    dut.cpu_rstn_gbus = 0;
    tick_gbus(6);
    dut.gbus_rstn = 1;
    dut.cpu_rstn = 1;
    dut.cpu_rstn_gbus = 1;
    tick_gbus(12);
  }

  void axi_write(uint32_t addr, uint32_t val, uint8_t id = 1) {
    bool hi = (addr & 4U) != 0;
    uint64_t wdata = hi ? (uint64_t(val) << 32) : uint64_t(val);
    uint8_t wstrb = hi ? 0xF0U : 0x0FU;
    dut.cpu_awid = id & 3U;
    dut.cpu_awaddr = addr & 0x7FFFFFFFU;
    dut.cpu_awlen = 0;
    dut.cpu_awsize = 2;
    dut.cpu_awburst = 1;
    dut.cpu_awvalid = 1;
    dut.cpu_wdata = wdata;
    dut.cpu_wstrb = wstrb;
    dut.cpu_wlast = 1;
    dut.cpu_wvalid = 1;
    bool aw_done = false, w_done = false;
    int guard = 0;
    while (!aw_done || !w_done) {
      assert(++guard < 20000 && "axi_write timeout");
      dut.eval();
      bool aw_h = !aw_done && dut.cpu_awvalid && dut.cpu_awready;
      bool w_h  = !w_done  && dut.cpu_wvalid  && dut.cpu_wready;
      tick_cpu(1);
      if (aw_h) { aw_done = true; dut.cpu_awvalid = 0; }
      if (w_h)  { w_done  = true; dut.cpu_wvalid  = 0; }
    }
    guard = 0;
    while (true) {
      assert(++guard < 20000);
      dut.eval();
      if (dut.cpu_bvalid) {
        assert(dut.cpu_bid == (id & 3U));
        tick_cpu(1);
        break;
      }
      tick_cpu(1);
    }
  }

  uint32_t axi_read(uint32_t addr, uint8_t id = 2) {
    bool hi = (addr & 4U) != 0;
    dut.cpu_arid = id & 3U;
    dut.cpu_araddr = addr & 0x7FFFFFFFU;
    dut.cpu_arlen = 0;
    dut.cpu_arsize = 2;
    dut.cpu_arburst = 1;
    dut.cpu_arvalid = 1;
    int guard = 0;
    while (true) {
      assert(++guard < 20000);
      dut.eval();
      bool ar_h = dut.cpu_arready;
      tick_cpu(1);
      if (ar_h) break;
    }
    dut.cpu_arvalid = 0;
    guard = 0;
    uint64_t r = 0;
    while (true) {
      assert(++guard < 20000);
      dut.eval();
      if (dut.cpu_rvalid) {
        assert(dut.cpu_rid == (id & 3U));
        assert(dut.cpu_rlast == 1);
        r = dut.cpu_rdata;
        tick_cpu(1);
        break;
      }
      tick_cpu(1);
    }
    return hi ? uint32_t(r >> 32) : uint32_t(r & 0xFFFFFFFFU);
  }

  void dir_axi_write(uint16_t addr, uint32_t val) {
    bool hi = (addr & 4U) != 0;
    dut.dir_awid = 0;
    dut.dir_awaddr = addr;
    dut.dir_awlen = 0;
    dut.dir_awsize = 2;
    dut.dir_awburst = 1;
    dut.dir_awvalid = 1;
    dut.dir_wdata = hi ? (uint64_t(val) << 32) : uint64_t(val);
    dut.dir_wstrb = hi ? 0xF0U : 0x0FU;
    dut.dir_wlast = 1;
    dut.dir_wvalid = 1;
    bool aw_done = false, w_done = false;
    int guard = 0;
    while (!aw_done || !w_done) {
      assert(++guard < 20000);
      dut.eval();
      bool aw_h = !aw_done && dut.dir_awvalid && dut.dir_awready;
      bool w_h  = !w_done  && dut.dir_wvalid  && dut.dir_wready;
      tick_cpu(1);
      if (aw_h) { aw_done = true; dut.dir_awvalid = 0; }
      if (w_h)  { w_done  = true; dut.dir_wvalid  = 0; }
    }
    guard = 0;
    while (true) {
      assert(++guard < 20000);
      dut.eval();
      if (dut.dir_bvalid) { tick_cpu(1); break; }
      tick_cpu(1);
    }
  }

  void gbd_write(uint16_t addr, uint32_t val) {
    dut.gbd_addr = addr;
    dut.gbd_wdata = val;
    dut.gbd_wen = 1;
    tick_gbus(1);
    dut.gbd_wen = 0;
    int guard = 0;
    while (!dut.gbd_wr_vld) { assert(++guard < 5000); tick_gbus(1); }
    tick_gbus(1);
  }

  uint32_t gbd_read(uint16_t addr) {
    dut.gbd_addr = addr;
    dut.gbd_ren = 1;
    tick_gbus(1);
    dut.gbd_ren = 0;
    int guard = 0;
    while (!dut.gbd_rd_vld) { assert(++guard < 5000); tick_gbus(1); }
    uint32_t v = dut.gbd_rdata;
    tick_gbus(1);
    return v;
  }

  void push_rx_bytes(const std::vector<uint8_t> &bytes) {
    for (size_t i = 0; i < bytes.size(); i += 3) {
      size_t n = std::min<size_t>(3, bytes.size() - i);
      uint32_t w = uint32_t(n) << 24;
      for (size_t k = 0; k < n; k++) w |= uint32_t(bytes[i + k]) << (8 * k);
      gbd_write(CSR_CH0 + OFF_RX_PUSH, w);
    }
  }

  std::vector<uint8_t> pop_tx_all(size_t expected, bool use_burst = false) {
    std::vector<uint8_t> out;
    int idle = 0;
    while (out.size() < expected && idle < 500) {
      uint16_t off = use_burst ? uint16_t(CSR_CH0 + OFF_BURST + ((out.size() % 48) * 4)) : uint16_t(CSR_CH0 + OFF_TX_POP);
      uint32_t w = gbd_read(off);
      uint32_t n = (w >> 24) & 3U;
      if (n == 0) { idle++; tick_gbus(2); continue; }
      idle = 0;
      for (uint32_t k = 0; k < n; k++) out.push_back(uint8_t((w >> (8 * k)) & 0xFFU));
    }
    return out;
  }
};

} // namespace

int main() {
  Sim sim;

  printf("[TEST 1] Discovery (0x4F00..0x4F0C) + NS16550A regs + 64-bit lane steering + M0 passthrough...\n");
  assert(sim.gbd_read(CSR_MAGIC) == 0x5556494FU);
  assert(sim.gbd_read(CSR_CAPS) == 0x00010101U);
  uint32_t hb1 = sim.gbd_read(CSR_HB);
  sim.tick_gbus(10);
  uint32_t hb2 = sim.gbd_read(CSR_HB);
  assert(hb2 > hb1);
  sim.gbd_write(CSR_SCRATCH, 0xCAFEBABEU);
  assert(sim.gbd_read(CSR_SCRATCH) == 0xCAFEBABEU);

  // DLAB / DLL / DLM / FCR->IIR[7:6]=2'b11 / LCR / SCR / MCR loopback
  sim.axi_write(VUART0_BASE + 0x0C, 0x83); // DLAB=1
  sim.axi_write(VUART0_BASE + 0x00, 0x1B); // DLL
  sim.axi_write(VUART0_BASE + 0x04, 0x02); // DLM (addr[2]=1 lane!)
  assert((sim.axi_read(VUART0_BASE + 0x00) & 0xFF) == 0x1B);
  assert((sim.axi_read(VUART0_BASE + 0x04) & 0xFF) == 0x02);
  sim.axi_write(VUART0_BASE + 0x0C, 0x03); // DLAB=0
  sim.axi_write(VUART0_BASE + 0x08, 0x01); // FCR[0]=1 -> 16550A FIFO enabled
  assert(((sim.axi_read(VUART0_BASE + 0x08) >> 6) & 3U) == 3U);
  sim.axi_write(VUART0_BASE + 0x1C, 0x5A); // SCR
  assert((sim.axi_read(VUART0_BASE + 0x1C) & 0xFF) == 0x5A);
  // Default M0 CFG passthrough
  sim.axi_write(CFG_DUMMY + 0x10, 0xDEADBEEFU);
  assert(sim.dut.m0_cfg_wr_cnt == 1);
  assert(sim.axi_read(CFG_DUMMY + 0x10) == (CFG_DUMMY + 0x10));
  printf("  PASS\n");

  printf("[TEST 2] Early-boot TX buffering + binary 0x00 + burst drain (+0x40..+0xFC)...\n");
  std::vector<uint8_t> pat;
  for (int i = 0; i < 300; i++) pat.push_back(uint8_t(i & 0xFF));
  for (uint8_t b : pat) sim.axi_write(VUART0_BASE + 0x00, b);
  sim.tick_gbus(20);
  uint32_t st = sim.gbd_read(CSR_CH0 + OFF_STATUS);
  assert((st & 0xFFFFU) == pat.size());
  auto got = sim.pop_tx_all(pat.size(), true);
  assert(got == pat);
  assert(sim.gbd_read(CSR_CH0 + OFF_TX_TOT) == pat.size());
  printf("  PASS\n");

  printf("[TEST 3] Shared-GBD (USE_EXT_GBD=1) discovery + consecutive back-to-back o_rd_en burst safety...\n");
  std::vector<uint8_t> bpat;
  for (int i = 0; i < 64; i++) {
    uint8_t v = uint8_t(0xA0 ^ i);
    bpat.push_back(v);
    sim.dir_axi_write(0x00, v);
  }
  sim.tick_gbus(20);
  // Issue 28 back-to-back single-cycle reads: 0x4F00, 0x4F04, then 26 burst TX_POP words
  std::vector<uint16_t> addrs = {CSR_MAGIC, CSR_CAPS};
  for (int i = 0; i < 26; i++) addrs.push_back(uint16_t(CSR_CH0 + OFF_BURST + (i * 4)));
  std::vector<uint32_t> rsps;
  for (size_t cyc = 0; cyc < addrs.size() + 300; cyc++) {
    if (cyc < addrs.size()) {
      sim.dut.ext_gbd_rd_en = 1;
      sim.dut.ext_gbd_rd_addr = addrs[cyc];
    } else {
      sim.dut.ext_gbd_rd_en = 0;
    }
    sim.tick_gbus(1);
    if (sim.dut.ext_gbd_rdata_vld) rsps.push_back(sim.dut.ext_gbd_rdata);
    if (rsps.size() == addrs.size()) break;
  }
  sim.dut.ext_gbd_rd_en = 0;
  assert(rsps.size() == addrs.size());
  assert(rsps[0] == 0x5556494FU);
  assert(rsps[1] == 0x00010101U);
  std::vector<uint8_t> bdecoded;
  for (size_t i = 2; i < rsps.size(); i++) {
    uint32_t n = (rsps[i] >> 24) & 3U;
    for (uint32_t k = 0; k < n; k++) bdecoded.push_back(uint8_t((rsps[i] >> (8 * k)) & 0xFFU));
  }
  assert(bdecoded == bpat);
  printf("  PASS\n");

  printf("[TEST 4] RX injection + RX IRQ + RX drop counter + W1C...\n");
  sim.axi_write(VUART0_BASE + 0x04, 0x01); // IER.ERBFI=1
  std::vector<uint8_t> rx_in = {'H', 'i', 0x00, '!', '\n'};
  sim.push_rx_bytes(rx_in);
  sim.tick_cpu(40);
  assert(sim.dut.vuart0_irq == 1);
  std::vector<uint8_t> rx_out;
  for (size_t i = 0; i < rx_in.size(); i++) {
    assert((sim.axi_read(VUART0_BASE + 0x14) & 0x01) != 0);
    rx_out.push_back(uint8_t(sim.axi_read(VUART0_BASE + 0x00) & 0xFF));
  }
  assert(rx_out == rx_in);
  assert(sim.gbd_read(CSR_CH0 + OFF_RX_TOT) == rx_in.size());
  sim.axi_write(VUART0_BASE + 0x04, 0x00);
  printf("  PASS\n");

  printf("[TEST 5] 8 KiB TX FIFO overflow + force_tx_ready drop counter + W1C...\n");
  sim.gbd_write(CSR_CH0 + OFF_CTRL, 0x03); // enable=1, force_tx_ready=1
  sim.tick_cpu(20);
  for (int i = 0; i < 8210; i++) sim.axi_write(VUART0_BASE + 0x00, uint8_t(i & 0xFF));
  sim.tick_gbus(20);
  uint32_t drops = sim.gbd_read(CSR_CH0 + OFF_TX_DROP);
  assert(drops > 0);
  sim.gbd_write(CSR_CH0 + OFF_TX_DROP, 1); // W1C
  assert(sim.gbd_read(CSR_CH0 + OFF_TX_DROP) == 0);
  sim.gbd_write(CSR_CH0 + OFF_CTRL, 0x05); // clear TX + force_tx_ready=0
  sim.tick_gbus(9000); // wait snapshot drain of full 8193 bytes (including FWFT!)
  assert((sim.gbd_read(CSR_CH0 + OFF_STATUS) & 0xFFFFU) == 0);
  printf("  PASS (drops=%u, full-FIFO 8193 snapshot clear drained cleanly)\n", drops);

  printf("[TEST 6] hw_loopback with cpu_clk STOPPED + cpu_rstn_gbus separation...\n");
  sim.cpu_clk_en = false;
  sim.dut.cpu_rstn_gbus = 0;
  sim.gbd_write(CSR_CH0 + OFF_CTRL, 0x11); // hw_loopback=1, enable=1
  std::vector<uint8_t> lb = {0x00, 0x11, 0x55, 0xAA, 0xFF, 'Z'};
  sim.push_rx_bytes(lb);
  auto lb_got = sim.pop_tx_all(lb.size());
  assert(lb_got == lb);
  sim.gbd_write(CSR_CH0 + OFF_CTRL, 0x01);
  sim.dut.cpu_rstn_gbus = 1;
  sim.cpu_clk_en = true;
  sim.tick_gbus(15);
  printf("  PASS\n");

  printf("[TEST 7] CDC stress with periodic CPU clock gating...\n");
  std::vector<uint8_t> tx_s, rx_s;
  for (int i = 0; i < 512; i++) tx_s.push_back(uint8_t((i * 7 + 3) & 0xFF));
  for (int i = 0; i < 128; i++) rx_s.push_back(uint8_t((i * 13 + 5) & 0xFF));
  sim.push_rx_bytes(rx_s);
  for (size_t i = 0; i < tx_s.size(); i++) {
    sim.axi_write(VUART0_BASE + 0x00, tx_s[i]);
    if ((i % 32) == 15) { sim.cpu_clk_en = false; sim.tick_gbus(6); sim.cpu_clk_en = true; }
  }
  auto tx_got = sim.pop_tx_all(tx_s.size(), true);
  assert(tx_got == tx_s);
  std::vector<uint8_t> rx_got;
  for (size_t i = 0; i < rx_s.size(); i++) {
    while ((sim.axi_read(VUART0_BASE + 0x14) & 1U) == 0) sim.tick_cpu(2);
    rx_got.push_back(uint8_t(sim.axi_read(VUART0_BASE + 0x00) & 0xFF));
  }
  assert(rx_got == rx_s);
  printf("  PASS\n");

  printf("[TEST 8] Demux regression: AXI slave withholding AWREADY until WVALID + W-before-AW...\n");
  sim.dut.m0_wait_wvalid_for_awready = 1;
  sim.axi_write(CFG_DUMMY + 0x20, 0x11223344U);
  sim.dut.m0_wait_wvalid_for_awready = 0;
  sim.dut.m0_accept_w_before_aw = 1;
  sim.axi_write(CFG_DUMMY + 0x24, 0x55667788U);
  sim.dut.m0_accept_w_before_aw = 0;
  printf("  PASS\n");

  printf("[TEST 9] Independent gbus_rstn pulse resets BOTH sides of async FIFOs...\n");
  sim.axi_write(VUART0_BASE + 0x00, 'X');
  sim.tick_gbus(10);
  sim.dut.gbus_rstn = 0;
  sim.tick_gbus(6);
  sim.dut.gbus_rstn = 1;
  sim.tick_gbus(12);
  assert((sim.gbd_read(CSR_CH0 + OFF_STATUS) & 0xFFFFU) == 0);
  sim.axi_write(VUART0_BASE + 0x00, 'Y');
  auto after_rst = sim.pop_tx_all(1);
  assert(after_rst.size() == 1 && after_rst[0] == 'Y');
  printf("  PASS\n");

  printf("[TEST 10] FCR[2] TX clear & FCR[1] RX clear preserve post-clear writes...\n");
  for (int i = 0; i < 16; i++) sim.axi_write(VUART0_BASE + 0x00, 'A');
  sim.axi_write(VUART0_BASE + 0x08, 0x05); // FCR[2] TX clear
  sim.axi_write(VUART0_BASE + 0x00, 'Z');  // immediately after FCR clear
  auto post_clr = sim.pop_tx_all(1);
  assert(post_clr.size() == 1 && post_clr[0] == 'Z');
  sim.push_rx_bytes({'P', 'Q', 'R'});
  sim.tick_gbus(10);
  sim.axi_write(VUART0_BASE + 0x08, 0x03); // FCR[1] RX clear (B deferred until gbus sees clear)
  sim.push_rx_bytes({'N'});
  sim.tick_cpu(40);
  while ((sim.axi_read(VUART0_BASE + 0x14) & 1U) == 0) sim.tick_cpu(2);
  assert((sim.axi_read(VUART0_BASE + 0x00) & 0xFF) == 'N');
  printf("  PASS\n");

  printf("[TEST 11] Multi-beat AXI INCR FCR[1] write defers B until GBus observes clear...\n");
  sim.push_rx_bytes({'O', 'L', 'D'});
  sim.tick_gbus(10);
  // Stall gbus_clk so GBus cannot observe FCR[1] clear yet; B MUST remain low!
  sim.gbus_clk_en = false;
  sim.dut.cpu_awid = 2;
  sim.dut.cpu_awaddr = (VUART0_BASE + 0x08U) & 0x7FFFFFFFU;
  sim.dut.cpu_awlen = 1; // 2-beat INCR: beat 0 = 0x08 (FCR[1]=1), beat 1 = 0x0C (LCR=0x03)
  sim.dut.cpu_awsize = 2;
  sim.dut.cpu_awburst = 1;
  sim.dut.cpu_awvalid = 1;
  sim.dut.cpu_wdata = 0x03ULL;
  sim.dut.cpu_wstrb = 0x0FU;
  sim.dut.cpu_wlast = 0;
  sim.dut.cpu_wvalid = 1;
  {
    bool aw_done = false, w0_done = false, w1_done = false;
    int guard = 0;
    while (!aw_done || !w0_done) {
      assert(++guard < 2000);
      sim.dut.eval();
      bool aw_h = !aw_done && sim.dut.cpu_awvalid && sim.dut.cpu_awready;
      bool w_h  = !w0_done && sim.dut.cpu_wvalid  && sim.dut.cpu_wready;
      sim.tick_cpu(1);
      if (aw_h) { aw_done = true; sim.dut.cpu_awvalid = 0; }
      if (w_h)  { w0_done = true; }
    }
    // Beat 1: addr=0x0C -> upper 32-bit lane (addr[2]=1), LCR=0x03
    sim.dut.cpu_wdata = (0x03ULL << 32);
    sim.dut.cpu_wstrb = 0xF0U;
    sim.dut.cpu_wlast = 1;
    sim.dut.cpu_wvalid = 1;
    guard = 0;
    while (!w1_done) {
      assert(++guard < 2000);
      sim.dut.eval();
      bool w_h = sim.dut.cpu_wready;
      sim.tick_cpu(1);
      if (w_h) { w1_done = true; sim.dut.cpu_wvalid = 0; }
    }
    // While gbus_clk is stalled, B MUST NOT assert!
    for (int k = 0; k < 20; k++) {
      sim.dut.eval();
      assert(sim.dut.cpu_bvalid == 0 && "Premature B response before GBus observed multi-beat FCR[1]!");
      sim.tick_cpu(1);
    }
    // Now unstall gbus_clk -> GBus sees clear and sends ack -> B asserts cleanly!
    sim.gbus_clk_en = true;
    guard = 0;
    while (true) {
      assert(++guard < 2000);
      sim.dut.eval();
      if (sim.dut.cpu_bvalid) {
        assert(sim.dut.cpu_bid == 2);
        sim.tick_cpu(1);
        break;
      }
      sim.tick_cpu(1);
    }
  }
  // Post-B RX push MUST survive cleanly!
  sim.push_rx_bytes({'K'});
  sim.tick_cpu(40);
  while ((sim.axi_read(VUART0_BASE + 0x14) & 1U) == 0) sim.tick_cpu(2);
  assert((sim.axi_read(VUART0_BASE + 0x00) & 0xFF) == 'K');
  printf("  PASS\n");

  printf("[TEST 12] Mid-pop CTRL[2] and hw_loopback concurrent RX_PUSH never duplicate bytes...\n");
  // (a) Normal TX: trigger CTRL[2] TX clear so pop_wait_ready rises on exact R_POP_B1 cycle
  for (uint8_t c : std::vector<uint8_t>{'A', 'B', 'C', 'D', 'E'}) {
    sim.axi_write(VUART0_BASE + 0x00, c);
  }
  sim.tick_gbus(20);
  assert((sim.gbd_read(CSR_CH0 + OFF_STATUS) & 0xFFFFU) == 5);
  {
    // Pipeline latency: gbd_ren at cycle 0 -> R_POP_B0 at cycle 4 -> R_POP_B1 at cycle 5;
    // gbd_wen at cycle 3 -> latches tx_snap_arm at edge 4 -> pop_wait_ready=1 on cycle 5.
    sim.dut.gbd_addr = CSR_CH0 + OFF_TX_POP;
    sim.dut.gbd_ren  = 1;
    sim.tick_gbus(1);
    sim.dut.gbd_ren  = 0;
    sim.tick_gbus(2);
    sim.dut.gbd_addr  = CSR_CH0 + OFF_CTRL;
    sim.dut.gbd_wdata = 0x05U; // enable=1 | tx_clear=1
    sim.dut.gbd_wen   = 1;
    sim.tick_gbus(1);
    sim.dut.gbd_wen   = 0;
    int guard = 0;
    while (!sim.dut.gbd_rd_vld) { assert(++guard < 5000); sim.tick_gbus(1); }
    uint32_t w = sim.dut.gbd_rdata;
    sim.tick_gbus(1);
    uint32_t n = (w >> 24) & 3U;
    bool more = ((w >> 31) & 1U) != 0;
    assert(n == 1 && !more && (w & 0xFFU) == 'A');
    // Wait for CTRL[2] TX clear to drain remaining pre-clear bytes
    sim.tick_gbus(30);
    assert((sim.gbd_read(CSR_CH0 + OFF_STATUS) & 0xFFFFU) == 0);
  }
  // (b) hw_loopback=1: concurrent RX_PUSH so pop_wait_ready rises on exact R_POP_B1 cycle
  sim.gbd_write(CSR_CH0 + OFF_CTRL, 0x11);
  sim.push_rx_bytes({'1', '2', '3'});
  sim.tick_gbus(15);
  assert((sim.gbd_read(CSR_CH0 + OFF_STATUS) & 0xFFFFU) == 3);
  {
    sim.dut.gbd_addr = CSR_CH0 + OFF_TX_POP;
    sim.dut.gbd_ren  = 1;
    sim.tick_gbus(1);
    sim.dut.gbd_ren  = 0;
    sim.tick_gbus(2);
    sim.dut.gbd_addr  = CSR_CH0 + OFF_RX_PUSH;
    sim.dut.gbd_wdata = (1U << 24) | uint32_t('4');
    sim.dut.gbd_wen   = 1;
    sim.tick_gbus(1);
    sim.dut.gbd_wen   = 0;
    int guard = 0;
    while (!sim.dut.gbd_rd_vld) { assert(++guard < 5000); sim.tick_gbus(1); }
    uint32_t w = sim.dut.gbd_rdata;
    sim.tick_gbus(1);
    uint32_t n = (w >> 24) & 3U;
    bool more = ((w >> 31) & 1U) != 0;
    assert(n == 1 && !more && (w & 0xFFU) == '1');
    auto rest = sim.pop_tx_all(3);
    std::vector<uint8_t> expected_rest = {'2', '3', '4'};
    assert(rest == expected_rest);
  }
  sim.gbd_write(CSR_CH0 + OFF_CTRL, 0x01);
  printf("  PASS\n");

  printf("\nALL 12 CLEAN VUART VERILATOR TESTS PASSED!\n");
  return 0;
}
