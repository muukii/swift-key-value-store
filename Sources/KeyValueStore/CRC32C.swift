import Foundation
import CMobileKVCRC

@usableFromInline
enum CRC32C {
  @usableFromInline
  static let tables: [[UInt32]] = {
    let polynomial: UInt32 = 0x82f63b78
    let first = (0..<256).map { index in
      var value = UInt32(index)
      for _ in 0..<8 {
        value = value & 1 == 0 ? value >> 1 : (value >> 1) ^ polynomial
      }
      return value
    }
    var result = [first]
    result.reserveCapacity(8)
    for tableIndex in 1..<8 {
      let previousTable = result[tableIndex - 1]
      result.append(previousTable.map { previous in
        first[Int(previous & 0xff)] ^ (previous >> 8)
      })
    }
    return result
  }()

  /// The single-byte table retained as a compatibility alias for incremental
  /// checksums in manifest and Bloom-filter decoding.
  @usableFromInline
  static let table = tables[0]

  @inlinable
  static func checksum(_ data: Data) -> UInt32 {
    ~update(UInt32.max, with: data, byteCount: data.count)
  }

  /// Returns the checksum of the first `byteCount` bytes without allocating a
  /// `Data` slice.
  @inlinable
  static func checksum(_ data: Data, byteCount: Int) -> UInt32 {
    precondition(byteCount >= 0 && byteCount <= data.count)
    return ~update(UInt32.max, with: data, byteCount: byteCount)
  }

  /// Returns the checksum of `data` followed by one trailer byte without
  /// allocating a temporary concatenated buffer.
  @inlinable
  static func checksum(_ data: Data, appending byte: UInt8) -> UInt32 {
    let partial = update(UInt32.max, with: data, byteCount: data.count)
    return ~(table[Int((partial ^ UInt32(byte)) & 0xff)] ^ (partial >> 8))
  }

  @inlinable
  static func update(_ initial: UInt32, with data: Data, byteCount: Int) -> UInt32 {
#if arch(arm64)
    return data.withUnsafeBytes { rawBuffer in
      guard byteCount > 0, let baseAddress = rawBuffer.baseAddress else { return initial }
      return mobilekv_crc32c_update(
        initial,
        baseAddress.assumingMemoryBound(to: UInt8.self),
        byteCount
      )
    }
#else
    data.withUnsafeBytes { rawBuffer in
      guard let baseAddress = rawBuffer.baseAddress else { return initial }
      let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
      var crc = initial
      var offset = 0

      while offset + 8 <= byteCount {
        let firstWord = UInt32(littleEndian: rawBuffer.loadUnaligned(
          fromByteOffset: offset,
          as: UInt32.self
        )) ^ crc
        let secondWord = UInt32(littleEndian: rawBuffer.loadUnaligned(
          fromByteOffset: offset + 4,
          as: UInt32.self
        ))
        crc = tables[7][Int(firstWord & 0xff)]
          ^ tables[6][Int((firstWord >> 8) & 0xff)]
          ^ tables[5][Int((firstWord >> 16) & 0xff)]
          ^ tables[4][Int(firstWord >> 24)]
          ^ tables[3][Int(secondWord & 0xff)]
          ^ tables[2][Int((secondWord >> 8) & 0xff)]
          ^ tables[1][Int((secondWord >> 16) & 0xff)]
          ^ tables[0][Int(secondWord >> 24)]
        offset += 8
      }

      while offset < byteCount {
        crc = table[Int((crc ^ UInt32(bytes[offset])) & 0xff)] ^ (crc >> 8)
        offset += 1
      }
      return crc
    }
#endif
  }
}
