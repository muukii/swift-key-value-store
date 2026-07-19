import Darwin
import Foundation

/// Compares database keys using their unsigned bytewise ordering.
///
/// `Data.lexicographicallyPrecedes(_:)` is a generic collection algorithm and
/// constructs iterators for every comparison. Database indexes compare keys on
/// every point read, so this specialized comparator delegates the common prefix
/// to `memcmp` and then orders a prefix before its longer key.
@usableFromInline
enum BytewiseKey {
  /// Encodes the first eight bytes as a big-endian integer for fast index
  /// rejection. Equal prefixes still require a full comparison.
  @inlinable
  static func prefix(_ data: Data) -> UInt64 {
    data.withUnsafeBytes { rawBuffer in
      guard let baseAddress = rawBuffer.baseAddress else { return 0 }
      if rawBuffer.count >= 8 {
        return UInt64(bigEndian: rawBuffer.loadUnaligned(as: UInt64.self))
      }
      let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
      let count = rawBuffer.count
      var value: UInt64 = 0
      for index in 0..<count {
        value = (value << 8) | UInt64(bytes[index])
      }
      return value << UInt64((8 - count) * 8)
    }
  }

  /// Returns a negative value when `lhs` precedes `rhs`, zero when they are
  /// equal, and a positive value when `lhs` follows `rhs`.
  @inlinable
  static func compare(_ lhs: Data, _ rhs: Data) -> Int32 {
    let commonByteCount = min(lhs.count, rhs.count)
    let prefixComparison: Int32 = lhs.withUnsafeBytes { lhsBytes in
      rhs.withUnsafeBytes { rhsBytes in
        guard commonByteCount > 0,
              let lhsBase = lhsBytes.baseAddress,
              let rhsBase = rhsBytes.baseAddress else {
          return 0
        }
        return Int32(memcmp(lhsBase, rhsBase, commonByteCount))
      }
    }
    if prefixComparison != 0 { return prefixComparison }
    if lhs.count < rhs.count { return -1 }
    if lhs.count > rhs.count { return 1 }
    return 0
  }

  /// Compares keys after checking previously computed eight-byte prefixes.
  @inlinable
  static func compare(
    _ lhs: Data,
    prefix lhsPrefix: UInt64,
    _ rhs: Data,
    prefix rhsPrefix: UInt64
  ) -> Int32 {
    if lhsPrefix < rhsPrefix { return -1 }
    if lhsPrefix > rhsPrefix { return 1 }
    return compare(lhs, rhs)
  }

  /// Returns whether `lhs` sorts before `rhs` in database key order.
  @inlinable
  static func precedes(_ lhs: Data, _ rhs: Data) -> Bool {
    compare(lhs, rhs) < 0
  }
}
