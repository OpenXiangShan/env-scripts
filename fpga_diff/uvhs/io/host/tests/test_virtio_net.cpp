// Host unit tests for VirtIO-NET backends (SockNetBackend & SlirpNetBackend).
// Covers:
//   1. SockNetBackend contiguous framing under backpressure + mid-frame EOF (-1) + link_down
//   2. libslirp backend (HAVE_LIBSLIRP=1): config validation, ARP, ICMP, UDP, TCP 8 KiB, reset()
//      or clean actionable rejection when built with HAVE_LIBSLIRP=0.

#include "virtio_net.h"

#include <arpa/inet.h>
#include <cassert>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <netinet/in.h>
#include <string>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <vector>

using namespace uvhs_io;

namespace {

void test_sock_backend_framing_and_eof() {
  std::string sock = "/tmp/test-uvhs-socknet-" + std::to_string(::getpid()) + ".sock";
  ::unlink(sock.c_str());
  int lfd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  assert(lfd >= 0);
  sockaddr_un addr{};
  addr.sun_family = AF_UNIX;
  std::strncpy(addr.sun_path, sock.c_str(), sizeof(addr.sun_path) - 1);
  assert(::bind(lfd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0);
  assert(::listen(lfd, 2) == 0);

  NetBackendConfig cfg;
  cfg.spec = "sock:" + sock;
  std::string err;
  auto b = create_net_backend(cfg, &err);
  assert(b != nullptr);
  int cfd = ::accept(lfd, nullptr, nullptr);
  assert(cfd >= 0);

  int small_buf = 8192;
  ::setsockopt(cfd, SOL_SOCKET, SO_RCVBUF, &small_buf, sizeof(small_buf));
  std::vector<uint8_t> frame(1200, 0x5A);
  for (int i = 0; i < 64; ++i) {
    frame[0] = uint8_t(i);
    assert(b->send_frame(frame.data(), frame.size()));
  }

  int fl = ::fcntl(cfd, F_GETFL, 0);
  ::fcntl(cfd, F_SETFL, fl | O_NONBLOCK);
  std::vector<uint8_t> raw;
  const size_t expected_bytes = 64 * (4 + frame.size());
  for (int iter = 0; raw.size() < expected_bytes && iter < 2000; ++iter) {
    b->tick();
    uint8_t tmp[4096];
    ssize_t n = ::recv(cfd, tmp, sizeof(tmp), 0);
    if (n > 0) raw.insert(raw.end(), tmp, tmp + n);
    else ::usleep(200);
  }
  assert(raw.size() == expected_bytes);
  for (int i = 0; i < 64; ++i) {
    size_t off = size_t(i) * (4 + frame.size());
    uint32_t flen = uint32_t(raw[off]) | (uint32_t(raw[off + 1]) << 8) |
                    (uint32_t(raw[off + 2]) << 16) | (uint32_t(raw[off + 3]) << 24);
    assert(flen == frame.size());
    assert(raw[off + 4] == uint8_t(i));
  }

  assert(b->link_up());
  // Truncated frame followed by peer close must return -1 and drop link_up()
  uint8_t trunc[14] = {100, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10};
  assert(::send(cfd, trunc, sizeof(trunc), 0) == ssize_t(sizeof(trunc)));
  ::close(cfd);
  std::vector<uint8_t> rx;
  int rc = 0;
  for (int i = 0; i < 50; ++i) {
    rc = b->recv_frame(rx);
    if (rc < 0) break;
    ::usleep(1000);
  }
  assert(rc == -1);
  assert(!b->link_up());
  assert(!b->send_frame(frame.data(), frame.size()));
  ::close(lfd);
  ::unlink(sock.c_str());
  std::printf("[NET-UNIT 1] PASS: SockNetBackend backpressure framing + mid-frame EOF (-1) + link_down\n");
}

#ifdef UVHS_HAVE_LIBSLIRP

constexpr uint32_t GUEST_IP = 0x0A00020FU; // 10.0.2.15
constexpr uint32_t GW_IP    = 0x0A000202U; // 10.0.2.2
constexpr std::array<uint8_t, 6> GUEST_MAC = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};

inline uint16_t rd16(const uint8_t *p) { return uint16_t((uint16_t(p[0]) << 8) | p[1]); }
inline uint32_t rd32(const uint8_t *p) {
  return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) | (uint32_t(p[2]) << 8) | p[3];
}
inline void wr16(uint8_t *p, uint16_t v) { p[0] = uint8_t(v >> 8); p[1] = uint8_t(v & 0xFFU); }
inline void wr32(uint8_t *p, uint32_t v) {
  p[0] = uint8_t(v >> 24); p[1] = uint8_t((v >> 16) & 0xFFU);
  p[2] = uint8_t((v >> 8) & 0xFFU); p[3] = uint8_t(v & 0xFFU);
}

uint16_t csum_finish(uint32_t s) {
  while (s >> 16) s = (s & 0xFFFFU) + (s >> 16);
  return uint16_t(~s & 0xFFFFU);
}

uint32_t csum_add(uint32_t s, const uint8_t *d, size_t n) {
  size_t i = 0;
  for (; i + 1 < n; i += 2) s += rd16(d + i);
  if (i < n) s += uint32_t(d[i]) << 8;
  return s;
}

std::vector<uint8_t> build_eth_ipv4(const uint8_t gw_mac[6], uint8_t proto,
                                    const uint8_t *l4, size_t l4_len) {
  std::vector<uint8_t> f(14 + 20 + l4_len, 0);
  std::memcpy(f.data() + 0, gw_mac, 6);
  std::memcpy(f.data() + 6, GUEST_MAC.data(), 6);
  wr16(f.data() + 12, 0x0800U);
  uint8_t *ip = f.data() + 14;
  ip[0] = 0x45;
  wr16(ip + 2, uint16_t(20 + l4_len));
  ip[8] = 64;
  ip[9] = proto;
  wr32(ip + 12, GUEST_IP);
  wr32(ip + 16, GW_IP);
  wr16(ip + 10, csum_finish(csum_add(0, ip, 20)));
  std::memcpy(ip + 20, l4, l4_len);
  return f;
}

std::vector<uint8_t> build_tcp_frame(const uint8_t gw_mac[6], uint16_t sport, uint16_t dport,
                                     uint32_t seq, uint32_t ack, uint8_t flags,
                                     uint16_t win, const uint8_t *payload, size_t plen) {
  std::vector<uint8_t> tcp(20 + plen, 0);
  wr16(tcp.data() + 0, sport);
  wr16(tcp.data() + 2, dport);
  wr32(tcp.data() + 4, seq);
  wr32(tcp.data() + 8, ack);
  tcp[12] = 0x50;
  tcp[13] = flags;
  wr16(tcp.data() + 14, win);
  if (plen > 0) std::memcpy(tcp.data() + 20, payload, plen);
  uint8_t pseudo[12];
  wr32(pseudo + 0, GUEST_IP);
  wr32(pseudo + 4, GW_IP);
  pseudo[8] = 0; pseudo[9] = 6;
  wr16(pseudo + 10, uint16_t(tcp.size()));
  wr16(tcp.data() + 16, csum_finish(csum_add(csum_add(0, pseudo, 12), tcp.data(), tcp.size())));
  return build_eth_ipv4(gw_mac, 6, tcp.data(), tcp.size());
}

void test_slirp_backend_arp_icmp_udp_tcp_reset() {
  // Invalid subnet config must fail cleanly
  {
    NetBackendConfig bad;
    bad.spec = "user";
    bad.guest_ip_host_order = 0x0A00030FU; // 10.0.3.15 vs gw 10.0.2.2
    std::string err;
    assert(create_net_backend(bad, &err) == nullptr && !err.empty());
  }

  NetBackendConfig cfg;
  cfg.spec = "user";
  std::string err;
  auto b = create_net_backend(cfg, &err);
  assert(b != nullptr && b->link_up());

  auto wait_frame = [&](std::vector<uint8_t> &out, int timeout_ms = 2000) -> bool {
    for (int i = 0; i < timeout_ms; ++i) {
      b->tick();
      if (b->recv_frame(out) == 1) return true;
      ::usleep(1000);
    }
    return false;
  };

  // 1. ARP request for 10.0.2.2
  uint8_t gw_mac[6]{};
  auto do_arp = [&]() {
    std::vector<uint8_t> arp(42, 0), rep;
    std::memset(arp.data(), 0xFF, 6);
    std::memcpy(arp.data() + 6, GUEST_MAC.data(), 6);
    wr16(arp.data() + 12, 0x0806U);
    uint8_t *a = arp.data() + 14;
    wr16(a, 1); wr16(a + 2, 0x0800U); a[4] = 6; a[5] = 4; wr16(a + 6, 1);
    std::memcpy(a + 8, GUEST_MAC.data(), 6);
    wr32(a + 14, GUEST_IP);
    wr32(a + 24, GW_IP);
    assert(b->send_frame(arp.data(), arp.size()));
    assert(wait_frame(rep) && rep.size() >= 42 && rd16(rep.data() + 12) == 0x0806U);
    assert(rd16(rep.data() + 20) == 2U && rd32(rep.data() + 28) == GW_IP);
    std::memcpy(gw_mac, rep.data() + 22, 6);
  };
  do_arp();

  // 2. ICMP echo to 10.0.2.2
  {
    std::vector<uint8_t> ic(8 + 64, 0), rep;
    ic[0] = 8; wr16(ic.data() + 4, 0x2233U); wr16(ic.data() + 6, 1);
    for (size_t k = 0; k < 64; ++k) ic[8 + k] = uint8_t(k ^ 0x5AU);
    wr16(ic.data() + 2, csum_finish(csum_add(0, ic.data(), ic.size())));
    auto f = build_eth_ipv4(gw_mac, 1, ic.data(), ic.size());
    assert(b->send_frame(f.data(), f.size()));
    assert(wait_frame(rep) && rep.size() >= 14 + 20 + ic.size() && rep[23] == 1 && rep[34] == 0);
    assert(std::memcmp(rep.data() + 42, ic.data() + 8, 64) == 0);
  }

  // 3. UDP loopback roundtrip via 10.0.2.2:<udp_port> -> 127.0.0.1:<udp_port>
  {
    int ufd = ::socket(AF_INET, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    assert(ufd >= 0);
    sockaddr_in sa{};
    sa.sin_family = AF_INET;
    sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(::bind(ufd, reinterpret_cast<sockaddr *>(&sa), sizeof(sa)) == 0);
    socklen_t sl = sizeof(sa);
    assert(::getsockname(ufd, reinterpret_cast<sockaddr *>(&sa), &sl) == 0);
    const uint16_t uport = ntohs(sa.sin_port);

    const std::string msg = "SLIRP_UDP_PING";
    std::vector<uint8_t> udp(8 + msg.size(), 0);
    wr16(udp.data() + 0, 40100);
    wr16(udp.data() + 2, uport);
    wr16(udp.data() + 4, uint16_t(udp.size()));
    std::memcpy(udp.data() + 8, msg.data(), msg.size());
    auto f = build_eth_ipv4(gw_mac, 17, udp.data(), udp.size());
    assert(b->send_frame(f.data(), f.size()));

    char rbuf[128]{};
    sockaddr_in peer{};
    socklen_t plen = sizeof(peer);
    ssize_t rn = -1;
    for (int i = 0; i < 500 && rn < 0; ++i) {
      b->tick();
      rn = ::recvfrom(ufd, rbuf, sizeof(rbuf), 0, reinterpret_cast<sockaddr *>(&peer), &plen);
      if (rn < 0) ::usleep(1000);
    }
    assert(rn == ssize_t(msg.size()) && std::memcmp(rbuf, msg.data(), msg.size()) == 0);
    const std::string reply = "PONG:" + msg;
    assert(::sendto(ufd, reply.data(), reply.size(), 0, reinterpret_cast<sockaddr *>(&peer), plen) ==
           ssize_t(reply.size()));

    std::vector<uint8_t> rep;
    bool got_udp = false;
    for (int i = 0; i < 500 && !got_udp; ++i) {
      b->tick();
      while (b->recv_frame(rep) == 1) {
        if (rep.size() >= 42 && rd16(rep.data() + 12) == 0x0800U && rep[23] == 17) {
          uint16_t ulen = rd16(rep.data() + 38);
          assert(ulen == 8U + reply.size());
          assert(std::memcmp(rep.data() + 42, reply.data(), reply.size()) == 0);
          got_udp = true;
          break;
        }
      }
      if (!got_udp) ::usleep(1000);
    }
    assert(got_udp);
    ::close(ufd);
  }

  // 4. TCP 8 KiB download + clean close + reset() reconnect on same 4-tuple
  {
    int lfd = ::socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    assert(lfd >= 0);
    int one = 1;
    ::setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    sockaddr_in sa{};
    sa.sin_family = AF_INET;
    sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(::bind(lfd, reinterpret_cast<sockaddr *>(&sa), sizeof(sa)) == 0);
    socklen_t sl = sizeof(sa);
    assert(::getsockname(lfd, reinterpret_cast<sockaddr *>(&sa), &sl) == 0);
    assert(::listen(lfd, 4) == 0);
    const uint16_t tport = ntohs(sa.sin_port);

    std::vector<uint8_t> payload(8192);
    for (size_t i = 0; i < payload.size(); ++i) payload[i] = uint8_t((i * 73U) ^ 0xA5U);

    auto run_tcp_once = [&](uint32_t gseq_init) {
      uint32_t gseq = gseq_init, snxt = 0;
      auto syn = build_tcp_frame(gw_mac, 42000, tport, gseq, 0, 0x02, 32768, nullptr, 0);
      assert(b->send_frame(syn.data(), syn.size()));
      gseq++;

      int sfd = -1;
      std::vector<uint8_t> rep;
      bool got_synack = false;
      for (int i = 0; i < 1000 && (!got_synack || sfd < 0); ++i) {
        if (sfd < 0) sfd = ::accept4(lfd, nullptr, nullptr, SOCK_NONBLOCK | SOCK_CLOEXEC);
        b->tick();
        while (b->recv_frame(rep) == 1) {
          if (rep.size() >= 54 && rd16(rep.data() + 12) == 0x0800U && rep[23] == 6 &&
              (rep[47] & 0x12U) == 0x12U) {
            assert(rd32(rep.data() + 42) == gseq);
            snxt = rd32(rep.data() + 38) + 1U;
            got_synack = true;
          }
        }
        if (!got_synack || sfd < 0) ::usleep(1000);
      }
      assert(got_synack && sfd >= 0);

      auto ack = build_tcp_frame(gw_mac, 42000, tport, gseq, snxt, 0x10, 32768, nullptr, 0);
      assert(b->send_frame(ack.data(), ack.size()));

      // Server sends 8 KiB then closes (FIN)
      size_t sent = 0;
      std::vector<uint8_t> got;
      bool got_fin = false;
      for (int i = 0; i < 2000 && !got_fin; ++i) {
        if (sent < payload.size()) {
          ssize_t n = ::send(sfd, payload.data() + sent, payload.size() - sent, MSG_NOSIGNAL);
          if (n > 0) sent += size_t(n);
          if (sent == payload.size()) { ::close(sfd); sfd = -1; }
        }
        b->tick();
        while (b->recv_frame(rep) == 1) {
          if (rep.size() < 54 || rd16(rep.data() + 12) != 0x0800U || rep[23] != 6) continue;
          const uint16_t tl = rd16(rep.data() + 16) - 20U;
          const uint8_t *rt = rep.data() + 34;
          const size_t doff = size_t(rt[12] >> 4) * 4U;
          const size_t dlen = tl - doff;
          const uint32_t ss = rd32(rt + 4);
          if (ss == snxt && dlen > 0) {
            got.insert(got.end(), rt + doff, rt + doff + dlen);
            snxt += uint32_t(dlen);
          }
          if ((rt[13] & 1U) && ss + uint32_t(dlen) == snxt) {
            snxt++;
            got_fin = true;
          }
          if (dlen > 0 || got_fin) {
            auto f = build_tcp_frame(gw_mac, 42000, tport, gseq, snxt,
                                     got_fin ? 0x11U : 0x10U, 32768, nullptr, 0);
            assert(b->send_frame(f.data(), f.size()));
            if (got_fin) gseq++;
          }
        }
        if (!got_fin) ::usleep(1000);
      }
      if (sfd >= 0) ::close(sfd);
      assert(got_fin && got == payload);
    };

    run_tcp_once(0x10000000U);
    b->reset();
    assert(b->link_up());
    do_arp();
    run_tcp_once(0x20000000U);
    ::close(lfd);
  }
  std::printf("[NET-UNIT 2] PASS: SlirpNetBackend config, ARP, ICMP, UDP, TCP 8 KiB, and reset()\n");
}

#else

void test_user_backend_disabled_error() {
  NetBackendConfig cfg;
  cfg.spec = "user";
  std::string err;
  auto b = create_net_backend(cfg, &err);
  assert(b == nullptr);
  assert(err.find("HAVE_LIBSLIRP") != std::string::npos);
  std::printf("[NET-UNIT 2] PASS: --net user rejected cleanly when built with HAVE_LIBSLIRP=0\n");
}

#endif

} // namespace

int main() {
  test_sock_backend_framing_and_eof();
#ifdef UVHS_HAVE_LIBSLIRP
  test_slirp_backend_arp_icmp_udp_tcp_reset();
#else
  test_user_backend_disabled_error();
#endif
  std::printf("[NET-UNIT] ALL VIRTIO-NET HOST BACKEND UNIT TESTS PASSED!\n");
  return 0;
}
