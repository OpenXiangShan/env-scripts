#ifndef UVHS_GBUS_RPC_PROTO_H_
#define UVHS_GBUS_RPC_PROTO_H_

#include <cstdint>
#include <cstring>

namespace uvhs {

constexpr uint32_t GBUS_RPC_REQ_MAGIC = 0x47425553U; // "GBUS"
constexpr uint32_t GBUS_RPC_RSP_MAGIC = 0x47425552U; // "GBUR"

enum GbusRpcOp : uint16_t {
  GBUS_OP_REG_READ  = 1,
  GBUS_OP_REG_WRITE = 2,
  GBUS_OP_DMA_READ  = 3,
  GBUS_OP_DMA_WRITE = 4,
  GBUS_OP_PING      = 5,
};

enum GbusRpcStatus : int32_t {
  GBUS_STATUS_OK          = 0,
  GBUS_STATUS_ERR_BAD_REQ = -1,
  GBUS_STATUS_ERR_IO      = -2,
  GBUS_STATUS_ERR_SDK     = -3,
  GBUS_STATUS_ERR_UNSUP   = -4,
};

// Fixed 32-byte little-endian request header
struct GbusRpcReqHeader {
  uint32_t magic;
  uint16_t op;
  uint16_t flags;
  uint8_t  proto_inst;
  uint8_t  board;
  uint8_t  fpga;
  uint8_t  instance;
  uint8_t  channel;
  uint8_t  port;
  uint16_t reserved;
  uint64_t offset;
  uint32_t count_or_size;
  uint32_t payload_len;
};

// Fixed 16-byte little-endian response header
struct GbusRpcRspHeader {
  uint32_t magic;
  int32_t  status;
  uint32_t payload_len;
  uint32_t reserved;
};

static_assert(sizeof(GbusRpcReqHeader) == 32, "GbusRpcReqHeader must be 32 bytes");
static_assert(sizeof(GbusRpcRspHeader) == 16, "GbusRpcRspHeader must be 16 bytes");

constexpr uint32_t GBUS_RPC_MAX_PAYLOAD = 16U * 1024U * 1024U; // 16 MiB cap

inline uint32_t load_le32(const uint8_t *p) {
  return static_cast<uint32_t>(p[0]) |
         (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
}

inline void store_le32(uint8_t *p, uint32_t v) {
  p[0] = static_cast<uint8_t>(v & 0xFFU);
  p[1] = static_cast<uint8_t>((v >> 8) & 0xFFU);
  p[2] = static_cast<uint8_t>((v >> 16) & 0xFFU);
  p[3] = static_cast<uint8_t>((v >> 24) & 0xFFU);
}

} // namespace uvhs

#endif // UVHS_GBUS_RPC_PROTO_H_
