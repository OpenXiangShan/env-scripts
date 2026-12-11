// GBS2 two-slot streaming aperture geometry.
//
// The host verifies the ID, geometry, base, and total aperture size from
// 0x1208/0x120c/0x1210/0x1214, while the read router, write guard, and
// config-window decode share one definition of the map:
//
//   A                     slot 0, even sequence
//   A + 0x80000           slot 1, odd sequence
//   A .. A + 0xfffff      whole 1 MiB aperture
//
// Each slot is read as one 522272-byte object: one 32-byte little-endian slot
// header followed by up to 960 fixed 544-byte frames.  Bytes after a partial
// slot's valid frames, and the 2016-byte tail of the 0x80000-byte slot, read
// as zero.
`ifndef UVHS_GBUS_C2H_WINDOW_SVH
`define UVHS_GBUS_C2H_WINDOW_SVH
`ifndef UVHS_C2H_FRAMES
`define UVHS_C2H_FRAMES       1920
`endif
`define UVHS_C2H_FRAME_BEATS  17
`define UVHS_C2H_BEAT_BYTES   32
`define UVHS_C2H_APERTURE     32'h0fb0_0000
`define UVHS_C2H_SLOT_STRIDE  32'h0008_0000
`define UVHS_C2H_RING_BYTES   32'h0010_0000
`define UVHS_C2H_SLOT_FRAMES  (`UVHS_C2H_FRAMES / 2)
`define UVHS_C2H_HEADER_BYTES 32
`define UVHS_C2H_SLOT_PAYLOAD_BYTES \
    (`UVHS_C2H_HEADER_BYTES + `UVHS_C2H_SLOT_FRAMES * `UVHS_C2H_FRAME_BEATS * `UVHS_C2H_BEAT_BYTES)
// Inclusive last byte of the 1 MiB aperture.
`define UVHS_C2H_WINDOW_LAST  (`UVHS_C2H_APERTURE + `UVHS_C2H_RING_BYTES - 1)
// First and last config-window registers the streaming engine decodes.
`define UVHS_C2H_CFG_FIRST    16'h1200
`define UVHS_C2H_CFG_LAST     16'h125c
// GBS2 identity (distinct from legacy GBS1 SRAM window 0x4742_5331) and
// slot-header magic ("SLT1").
`define UVHS_C2H_ID           32'h4742_5332
`define UVHS_C2H_SLOT_MAGIC   32'h534c_5431
`endif
