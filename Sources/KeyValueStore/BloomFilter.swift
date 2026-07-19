import Foundation

/// A versioned Bloom filter for bytewise database keys.
///
/// Filters use double hashing and default to ten bits per key. The encoded
/// representation includes a checksum so malformed filters can conservatively
/// answer "may contain" instead of producing a false negative.
@usableFromInline
enum BloomFilter {
  @usableFromInline
  static let defaultBitsPerKey = 10

  @usableFromInline
  static let magic = Data([0x4d, 0x4b, 0x42, 0x46]) // MKBF

  @usableFromInline
  static let formatVersion: UInt8 = 1

  @usableFromInline
  static let maximumProbeCount = 30

  @usableFromInline
  static let minimumBitByteCount = 8

  @usableFromInline
  static let headerByteCount = 10

  @usableFromInline
  static let checksumByteCount = 4

  /// An immutable, prevalidated view of an encoded Bloom filter.
  ///
  /// SST readers should retain a reader instead of validating the filter for
  /// every lookup. A reader owns exactly the bit bytes it probes, so it does not
  /// retain an enclosing table buffer.
  @usableFromInline
  struct Reader: Sendable {
    @usableFromInline
    let bits: Data

    @usableFromInline
    let probeCount: Int

    @usableFromInline
    init?(encoded: Data) {
      guard encoded.count >= BloomFilter.headerByteCount
        + BloomFilter.minimumBitByteCount
        + BloomFilter.checksumByteCount
      else {
        return nil
      }

      var reader = BinaryReader(data: encoded)
      guard reader.readData(count: BloomFilter.magic.count) == BloomFilter.magic,
            reader.readByte() == BloomFilter.formatVersion,
            let encodedProbeCount = reader.readByte(),
            encodedProbeCount > 0,
            encodedProbeCount <= BloomFilter.maximumProbeCount,
            let encodedBitByteCount = reader.readFixed32()
      else {
        return nil
      }

      let bitByteCount = Int(encodedBitByteCount)
      guard bitByteCount >= BloomFilter.minimumBitByteCount,
            bitByteCount <= (Int.max - BloomFilter.headerByteCount - BloomFilter.checksumByteCount),
            encoded.count == BloomFilter.headerByteCount + bitByteCount + BloomFilter.checksumByteCount,
            let bits = reader.readData(count: bitByteCount),
            let expectedChecksum = reader.readFixed32(),
            reader.remainingByteCount == 0
      else {
        return nil
      }

      let checksummedByteCount = encoded.count - BloomFilter.checksumByteCount
      guard BloomFilter.checksumPrefix(encoded, byteCount: checksummedByteCount) == expectedChecksum else {
        return nil
      }

      self.bits = bits
      self.probeCount = Int(encodedProbeCount)
    }

    /// Returns whether the filter may contain `key`.
    ///
    /// `false` definitively excludes the key. `true` includes both matches and
    /// ordinary Bloom-filter false positives.
    func mayContain(_ key: Data) -> Bool {
      let bitCount = bits.count * 8
      var hash = BloomFilter.hash(key)
      let delta = (hash >> 17) | (hash << 15)

      for _ in 0..<probeCount {
        let bitPosition = Int(UInt64(hash) % UInt64(bitCount))
        let mask = UInt8(1 << UInt8(bitPosition & 7))
        if bits[bitPosition >> 3] & mask == 0 {
          return false
        }
        hash &+= delta
      }
      return true
    }
  }

  /// Builds an encoded Bloom filter for `keys`.
  ///
  /// The default uses approximately ten bits per key and six probes, matching
  /// LevelDB's standard policy. Small filters reserve at least 64 bits to avoid
  /// pathological false-positive rates.
  static func build(
    keys: [Data],
    bitsPerKey: Int = defaultBitsPerKey
  ) -> Data {
    let effectiveBitsPerKey = min(max(bitsPerKey, 1), 64)
    let probeCount = min(max(Int(Double(effectiveBitsPerKey) * 0.69), 1), maximumProbeCount)

    guard keys.count <= (Int.max - 7) / effectiveBitsPerKey else {
      return matchAllFilter()
    }

    let requestedBitCount = keys.count * effectiveBitsPerKey
    let bitByteCount = max(minimumBitByteCount, (requestedBitCount + 7) / 8)
    guard bitByteCount <= Int(UInt32.max) else {
      return matchAllFilter()
    }

    let bitCount = bitByteCount * 8
    var bits = [UInt8](repeating: 0, count: bitByteCount)
    for key in keys {
      var hash = hash(key)
      let delta = (hash >> 17) | (hash << 15)
      for _ in 0..<probeCount {
        let bitPosition = Int(UInt64(hash) % UInt64(bitCount))
        bits[bitPosition >> 3] |= UInt8(1 << UInt8(bitPosition & 7))
        hash &+= delta
      }
    }

    return encode(bits: Data(bits), probeCount: probeCount)
  }

  /// Returns whether an encoded filter may contain `key`.
  ///
  /// Any malformed, truncated, checksummed-corrupt, or future-version filter
  /// returns `true`. This conservative fallback preserves correctness by only
  /// sacrificing the read optimization.
  static func mayContain(_ key: Data, in encoded: Data) -> Bool {
    guard let reader = Reader(encoded: encoded) else { return true }
    return reader.mayContain(key)
  }

  static func encode(bits: Data, probeCount: Int) -> Data {
    var writer = BinaryWriter()
    writer.append(magic)
    writer.append(byte: formatVersion)
    writer.append(byte: UInt8(probeCount))
    writer.appendFixed32(UInt32(bits.count))
    writer.append(bits)
    writer.appendFixed32(CRC32C.checksum(writer.data))
    return writer.data
  }

  static func matchAllFilter() -> Data {
    encode(
      bits: Data(repeating: UInt8.max, count: minimumBitByteCount),
      probeCount: 1
    )
  }

  static func checksumPrefix(_ data: Data, byteCount: Int) -> UInt32 {
    var crc = UInt32.max
    for index in 0..<byteCount {
      let tableIndex = Int((crc ^ UInt32(data[index])) & 0xff)
      crc = CRC32C.table[tableIndex] ^ (crc >> 8)
    }
    return ~crc
  }

  /// Produces LevelDB's stable, seeded 32-bit hash for a bytewise key.
  static func hash(_ key: Data) -> UInt32 {
    let multiplier: UInt32 = 0xc6a4_a793
    let seed: UInt32 = 0xbc9f_1d34

    return key.withUnsafeBytes { bytes in
      var hash = seed ^ (UInt32(truncatingIfNeeded: bytes.count) &* multiplier)
      var offset = 0

      while bytes.count - offset >= 4 {
        let word = UInt32(bytes[offset])
          | UInt32(bytes[offset + 1]) << 8
          | UInt32(bytes[offset + 2]) << 16
          | UInt32(bytes[offset + 3]) << 24
        hash &+= word
        hash &*= multiplier
        hash ^= hash >> 16
        offset += 4
      }

      switch bytes.count - offset {
      case 3:
        hash &+= UInt32(bytes[offset + 2]) << 16
        fallthrough
      case 2:
        hash &+= UInt32(bytes[offset + 1]) << 8
        fallthrough
      case 1:
        hash &+= UInt32(bytes[offset])
        hash &*= multiplier
        hash ^= hash >> 24
      default:
        break
      }
      return hash
    }
  }
}
