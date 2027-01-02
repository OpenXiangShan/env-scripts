#include "Vtb_gbus_serializer.h"
#include "verilated.h"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <vector>

namespace {

class SerSim {
public:
  Vtb_gbus_serializer dut;
  uint64_t t_ns = 0;

  SerSim() {
    dut.cpu_bready = 1;
    dut.bar_read_delay = 12;
    dut.sys_rstn = 0;
    dut.gbus_rstn = 0;
    dut.cpu_rstn = 0;
    tick_gbus(8);
    dut.sys_rstn = 1;
    dut.gbus_rstn = 1;
    dut.cpu_rstn = 1;
    tick_gbus(16);
  }

  void step_1ns() {
    // gbus_clk: 100 MHz (10ns), sys_clk: 50 MHz (20ns), cpu_clk: 25 MHz (40ns)
    dut.gbus_clk = ((t_ns % 10) >= 5);
    dut.sys_clk  = ((t_ns % 20) >= 10);
    dut.cpu_clk  = ((t_ns % 40) >= 20);
    dut.eval();
    t_ns++;
  }

  void tick_gbus(int n = 1) {
    for (int i = 0; i < n; i++) {
      do { step_1ns(); } while (dut.gbus_clk);
      do { step_1ns(); } while (!dut.gbus_clk);
    }
  }

  void tick_cpu(int n = 1) {
    for (int i = 0; i < n; i++) {
      do { step_1ns(); } while (dut.cpu_clk);
      do { step_1ns(); } while (!dut.cpu_clk);
    }
  }

  void cpu_write_thr(uint8_t byte) {
    dut.cpu_awaddr = 0x0000;
    dut.cpu_awvalid = 1;
    dut.cpu_wdata = byte;
    dut.cpu_wstrb = 0x0F;
    dut.cpu_wvalid = 1;
    bool aw_done = false, w_done = false;
    int guard = 0;
    while (!aw_done || !w_done) {
      assert(++guard < 2000);
      dut.eval();
      bool aw_h = !aw_done && dut.cpu_awready;
      bool w_h  = !w_done  && dut.cpu_wready;
      tick_cpu(1);
      if (aw_h) { aw_done = true; dut.cpu_awvalid = 0; }
      if (w_h)  { w_done  = true; dut.cpu_wvalid  = 0; }
    }
    guard = 0;
    while (true) {
      assert(++guard < 2000);
      dut.eval();
      if (dut.cpu_bvalid) { tick_cpu(1); break; }
      tick_cpu(1);
    }
  }
};

} // namespace

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  SerSim sim;

  printf("[WRAPPER-SER] Pre-loading vUART0 TX FIFO with 'S','E','R'...\n");
  sim.cpu_write_thr('S');
  sim.cpu_write_thr('E');
  sim.cpu_write_thr('R');
  sim.tick_gbus(30);

  // 3-target mixed read sequence with delayed BAR completion:
  //   0x1000 (HostConfigBar CDC, delayed 12 sys_clk cycles -> 0xCAFE_0000)
  //   0x2208 (C2H DMA ID -> 0x4742_5332 "GBS2")
  //   0x4F00 (vUART hub IO_MAGIC -> 0x5556_494F "UVIO")
  //   0x4040 (vUART0 TX_POP_PACKED burst -> (3<<24)|'S'|('E'<<8)|('R'<<16))
  //   0x220C (C2H DMA reg -> deterministic response)
  const std::vector<uint16_t> seq = {0x1000, 0x2208, 0x4F00, 0x4040, 0x220C};
  std::vector<uint32_t> rsp;

  printf("[WRAPPER-SER] Issuing 5 back-to-back mixed reads (0x1000->0x2208->0x4F00->0x4040->0x220C)...\n");
  for (size_t i = 0; i < seq.size(); i++) {
    sim.dut.gbd_ren = 1;
    sim.dut.gbd_addr = seq[i];
    sim.tick_gbus(1);
    if (sim.dut.gbd_rd_vld) rsp.push_back(sim.dut.gbd_rdata);
  }
  sim.dut.gbd_ren = 0;

  for (int cyc = 0; cyc < 400; cyc++) {
    sim.tick_gbus(1);
    if (sim.dut.gbd_rd_vld) rsp.push_back(sim.dut.gbd_rdata);
  }

  printf("[WRAPPER-SER] Observed %zu responses:", rsp.size());
  for (uint32_t v : rsp) printf(" 0x%08x", v);
  printf("\n");

  assert(rsp.size() == seq.size() && "Serializer response count mismatch!");
  assert(rsp[0] == 0xCAFE0000U && "Response 0 (BAR 0x1000) mismatch or reordered!");
  assert(rsp[1] == 0x47425332U && "Response 1 (C2H 0x2208 GBS2) mismatch or reordered!");
  assert(rsp[2] == 0x5556494FU && "Response 2 (vUART 0x4F00 UVIO) mismatch or reordered!");
  const uint32_t exp_ser = (3U << 24) | uint32_t('S') | (uint32_t('E') << 8) | (uint32_t('R') << 16);
  assert(rsp[3] == exp_ser && "Response 3 (vUART0 0x4040 TX_POP_PACKED) mismatch!");
  // Check exact-once 0x220C matches direct single read
  sim.dut.gbd_ren = 1;
  sim.dut.gbd_addr = 0x220C;
  sim.tick_gbus(1);
  sim.dut.gbd_ren = 0;
  uint32_t direct_220c = 0;
  bool got = false;
  for (int cyc = 0; cyc < 100 && !got; cyc++) {
    sim.tick_gbus(1);
    if (sim.dut.gbd_rd_vld) { direct_220c = sim.dut.gbd_rdata; got = true; }
  }
  assert(got && rsp[4] == direct_220c && "Response 4 (C2H 0x220C) mismatch!");

  printf("WRAPPER 3-TARGET SERIALIZER TEST PASSED (exact 5/5 in-order responses)!\n");
  sim.dut.gbd_addr = 0x5000;
  sim.dut.gbd_wdata = 0x5A50CAFE;
  sim.dut.gbd_wen = 1;
  sim.tick_gbus();
  sim.dut.gbd_wen = 0;
  sim.dut.gbd_ren = 1;
  sim.tick_gbus();
  sim.dut.gbd_ren = 0;
  int vio_responses = 0;
  for (int cyc = 0; cyc < 100; ++cyc) {
    sim.tick_gbus();
    if (sim.dut.gbd_rd_vld) {
      assert(sim.dut.gbd_rdata == 0x5A50CAFE);
      ++vio_responses;
    }
  }
  assert(vio_responses == 1);
  printf("[WRAPPER-SER] PASS VirtIO 0x5000 write/read\n");
  return 0;
}
