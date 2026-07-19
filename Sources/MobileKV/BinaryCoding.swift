import Foundation

@usableFromInline
struct BinaryWriter {
  @usableFromInline
  var data = Data()

  @inlinable
  mutating func append(byte: UInt8) {
    data.append(byte)
  }

  @inlinable
  mutating func append(_ bytes: Data) {
    data.append(bytes)
  }

  @inlinable
  mutating func appendFixed32(_ value: UInt32) {
    var littleEndian = value.littleEndian
    withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
  }

  @inlinable
  mutating func appendFixed64(_ value: UInt64) {
    var littleEndian = value.littleEndian
    withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
  }

  @inlinable
  mutating func appendVarint(_ value: UInt64) {
    var remaining = value
    while remaining >= 0x80 {
      data.append(UInt8(truncatingIfNeeded: remaining) | 0x80)
      remaining >>= 7
    }
    data.append(UInt8(remaining))
  }
}

@usableFromInline
struct BinaryReader {
  @usableFromInline
  let data: Data

  @usableFromInline
  var offset: Int = 0

  @inlinable
  var remainingByteCount: Int { data.count - offset }

  @inlinable
  mutating func readByte() -> UInt8? {
    guard offset < data.count else { return nil }
    defer { offset += 1 }
    return data[offset]
  }

  @inlinable
  mutating func readFixed32() -> UInt32? {
    guard remainingByteCount >= 4 else { return nil }
    let start = offset
    offset += 4
    return UInt32(data[start])
      | UInt32(data[start + 1]) << 8
      | UInt32(data[start + 2]) << 16
      | UInt32(data[start + 3]) << 24
  }

  @inlinable
  mutating func readFixed64() -> UInt64? {
    guard remainingByteCount >= 8 else { return nil }
    var value: UInt64 = 0
    for shift in 0..<8 {
      value |= UInt64(data[offset + shift]) << UInt64(shift * 8)
    }
    offset += 8
    return value
  }

  @inlinable
  mutating func readVarint() -> UInt64? {
    var value: UInt64 = 0
    for index in 0..<10 {
      guard let byte = readByte() else { return nil }
      if index == 9, byte > 1 { return nil }
      value |= UInt64(byte & 0x7f) << UInt64(index * 7)
      if byte & 0x80 == 0 { return value }
    }
    return nil
  }

  @inlinable
  mutating func readData(count: Int) -> Data? {
    guard count >= 0, remainingByteCount >= count else { return nil }
    let range = offset..<(offset + count)
    offset += count
    return data.subdata(in: range)
  }

  @inlinable
  mutating func skip(byteCount: Int) -> Bool {
    guard byteCount >= 0, remainingByteCount >= byteCount else { return false }
    offset += byteCount
    return true
  }

  /// Reconstructs one prefix-compressed key directly into `key`.
  ///
  /// The suffix is copied from the reader's backing storage without first
  /// allocating a temporary `Data` slice.
  @inlinable
  mutating func readKey(
    sharedByteCount: Int,
    suffixByteCount: Int,
    into key: inout Data,
    limit: Int
  ) -> Bool {
    guard sharedByteCount >= 0,
          sharedByteCount <= key.count,
          suffixByteCount >= 0,
          offset <= limit,
          suffixByteCount <= limit - offset
    else { return false }

    if sharedByteCount < key.count {
      key.removeSubrange(sharedByteCount..<key.count)
    }
    if suffixByteCount > 0 {
      data.withUnsafeBytes { rawBuffer in
        let source = rawBuffer.baseAddress!
          .advanced(by: offset)
          .assumingMemoryBound(to: UInt8.self)
        key.append(source, count: suffixByteCount)
      }
    }
    offset += suffixByteCount
    return true
  }
}

/// A non-owning cursor for bounded reads from an already-pinned byte buffer.
///
/// Keep every instance within the `withUnsafeBytes` closure that supplied
/// `bytes`. Each primitive accepts an explicit upper bound so callers can parse
/// a logical record without accidentally crossing into adjacent block metadata.
@usableFromInline
struct RawBinaryReader {
  @usableFromInline
  let bytes: UnsafeRawBufferPointer

  @usableFromInline
  var offset: Int

  /// Creates a cursor at `offset` without reading from the buffer.
  @usableFromInline
  init(bytes: UnsafeRawBufferPointer, offset: Int = 0) {
    self.bytes = bytes
    self.offset = offset
  }

  /// Reads one byte without advancing beyond `limit`.
  @_noLocks
  @inline(__always)
  mutating func readByte(upTo limit: Int) -> UInt8? {
    guard offset >= 0, offset < limit, limit <= bytes.count else { return nil }
    let value = bytes[offset]
    offset += 1
    return value
  }

  /// Reads an unaligned little-endian 32-bit integer within `limit`.
  @_noLocks
  @inline(__always)
  mutating func readFixed32(upTo limit: Int) -> UInt32? {
    guard offset >= 0,
          offset <= limit,
          limit <= bytes.count,
          4 <= limit - offset
    else { return nil }
    let value = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
    offset += 4
    return UInt32(littleEndian: value)
  }

  /// Reads an unaligned little-endian 64-bit integer within `limit`.
  @_noLocks
  @inline(__always)
  mutating func readFixed64(upTo limit: Int) -> UInt64? {
    guard offset >= 0,
          offset <= limit,
          limit <= bytes.count,
          8 <= limit - offset
    else { return nil }
    let value = bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
    offset += 8
    return UInt64(littleEndian: value)
  }

  /// Reads one unsigned LEB128 value within `limit`.
  @_noLocks
  @inline(__always)
  mutating func readVarint(upTo limit: Int) -> UInt64? {
    var value: UInt64 = 0
    for index in 0..<10 {
      guard let byte = readByte(upTo: limit) else { return nil }
      if index == 9, byte > 1 { return nil }
      value |= UInt64(byte & 0x7f) << UInt64(index * 7)
      if byte & 0x80 == 0 { return value }
    }
    return nil
  }

  /// Advances by `byteCount` without crossing `limit`.
  @_noLocks
  @inline(__always)
  mutating func skip(byteCount: Int, upTo limit: Int) -> Bool {
    guard byteCount >= 0,
          offset >= 0,
          offset <= limit,
          limit <= bytes.count,
          byteCount <= limit - offset
    else { return false }
    offset += byteCount
    return true
  }

  /// Copies `byteCount` bytes into owned `Data` without crossing `limit`.
  @usableFromInline
  mutating func readData(byteCount: Int, upTo limit: Int) -> Data? {
    guard byteCount >= 0,
          offset >= 0,
          offset <= limit,
          limit <= bytes.count,
          byteCount <= limit - offset
    else { return nil }
    let start = offset
    offset += byteCount
    guard byteCount > 0 else { return Data() }
    guard let baseAddress = bytes.baseAddress else { return nil }
    return Data(bytes: baseAddress.advanced(by: start), count: byteCount)
  }
}
