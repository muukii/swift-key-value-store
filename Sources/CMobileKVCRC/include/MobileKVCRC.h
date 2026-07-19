#ifndef MOBILE_KV_CRC_H
#define MOBILE_KV_CRC_H

#include <stddef.h>
#include <stdint.h>

/// Updates an unfinalized CRC32C accumulator with `byte_count` bytes.
///
/// ARM64 builds use the architecture's Castagnoli CRC instructions. Other
/// architectures use a small bytewise fallback with identical semantics.
uint32_t mobilekv_crc32c_update(
  uint32_t accumulator,
  const uint8_t *bytes,
  size_t byte_count
);

#endif
