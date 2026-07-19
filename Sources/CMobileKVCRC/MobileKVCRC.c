#include "MobileKVCRC.h"

#include <string.h>

#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
#endif

uint32_t mobilekv_crc32c_update(
  uint32_t accumulator,
  const uint8_t *bytes,
  size_t byte_count
) {
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
  while (byte_count >= sizeof(uint64_t)) {
    uint64_t word;
    memcpy(&word, bytes, sizeof(word));
    accumulator = __crc32cd(accumulator, word);
    bytes += sizeof(word);
    byte_count -= sizeof(word);
  }
  if (byte_count >= sizeof(uint32_t)) {
    uint32_t word;
    memcpy(&word, bytes, sizeof(word));
    accumulator = __crc32cw(accumulator, word);
    bytes += sizeof(word);
    byte_count -= sizeof(word);
  }
  if (byte_count >= sizeof(uint16_t)) {
    uint16_t word;
    memcpy(&word, bytes, sizeof(word));
    accumulator = __crc32ch(accumulator, word);
    bytes += sizeof(word);
    byte_count -= sizeof(word);
  }
  if (byte_count != 0) {
    accumulator = __crc32cb(accumulator, *bytes);
  }
  return accumulator;
#else
  const uint32_t polynomial = 0x82f63b78u;
  while (byte_count-- != 0) {
    accumulator ^= *bytes++;
    for (int bit = 0; bit < 8; ++bit) {
      accumulator = (accumulator & 1u) != 0
        ? (accumulator >> 1) ^ polynomial
        : accumulator >> 1;
    }
  }
  return accumulator;
#endif
}
