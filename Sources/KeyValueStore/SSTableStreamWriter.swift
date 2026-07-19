import Foundation

/// Incrementally writes one immutable sorted-string table.
///
/// Entries must arrive in bytewise user-key order, with versions for the same
/// key ordered by descending sequence number. The writer retains only the
/// current data block, unique Bloom-filter keys, and block-index handles rather
/// than materializing the complete table in memory.
@usableFromInline
final class SSTableStreamWriter {
  @usableFromInline
  let fileNumber: UInt64

  @usableFromInline
  let temporaryURL: URL

  @usableFromInline
  let durability: Durability

  @usableFromInline
  let bloomBitsPerKey: Int

  @usableFromInline
  let file: POSIXFile

  @usableFromInline
  var fileOffset: UInt64

  @usableFromInline
  var blockEntries: [InternalEntry] = []

  @usableFromInline
  var estimatedBlockByteCount = 0

  @usableFromInline
  var pendingKeyEntries: [InternalEntry] = []

  @usableFromInline
  var estimatedPendingKeyByteCount = 0

  @usableFromInline
  var uniqueKeys: [Data] = []

  @usableFromInline
  var handles: [BlockHandle] = []

  @usableFromInline
  var previousEntry: InternalEntry?

  @usableFromInline
  var smallestKey: Data?

  @usableFromInline
  var largestKey: Data?

  @usableFromInline
  var entryCount: UInt64 = 0

  @usableFromInline
  var maximumSequence: UInt64 = 0

  @usableFromInline
  var isWritable = true

  @usableFromInline
  var ownsTemporaryFile = true

  /// Creates a streaming writer and writes the SST header to `temporaryURL`.
  ///
  /// The destination must not already exist. Call ``finish()`` after the final
  /// entry; abandoning the writer removes its temporary file.
  @usableFromInline
  init(
    fileNumber: UInt64,
    at temporaryURL: URL,
    durability: Durability,
    bloomBitsPerKey: Int = BloomFilter.defaultBitsPerKey
  ) throws {
    self.fileNumber = fileNumber
    self.temporaryURL = temporaryURL
    self.durability = durability
    self.bloomBitsPerKey = bloomBitsPerKey

    let file = try POSIXFile.createExclusive(at: temporaryURL)
    self.file = file

    var header = BinaryWriter()
    header.append(SSTableBuilder.headerMagic)
    header.appendFixed32(SSTableBuilder.formatVersion)
    header.appendFixed32(UInt32(SSTableBuilder.restartInterval))
    self.fileOffset = UInt64(header.data.count)

    do {
      try file.append(header.data)
    } catch {
      file.close()
      try? FileManager.default.removeItem(at: temporaryURL)
      throw error
    }
  }

  deinit {
    file.close()
    if ownsTemporaryFile {
      try? FileManager.default.removeItem(at: temporaryURL)
    }
  }

  /// Appends one entry to the table.
  ///
  /// User keys must increase bytewise. Versions sharing a user key must have
  /// strictly decreasing sequence numbers; duplicate internal ordering is
  /// treated as corruption.
  @usableFromInline
  func append(_ entry: InternalEntry) throws {
    guard isWritable else {
      throw DatabaseError.corruption("The SST stream writer is no longer writable.")
    }

    do {
      try validateOrder(of: entry)

      if let pendingKey = pendingKeyEntries.first?.key, pendingKey != entry.key {
        try commitPendingKey()
      }

      if pendingKeyEntries.isEmpty {
        uniqueKeys.append(entry.key)
      }
      pendingKeyEntries.append(entry)
      estimatedPendingKeyByteCount = try Self.addingWithoutOverflow(
        estimatedPendingKeyByteCount,
        Self.estimatedByteCount(of: entry)
      )

      guard entryCount < UInt64.max else {
        throw DatabaseError.corruption("The SST entry count exceeds its encoded range.")
      }
      entryCount += 1
      maximumSequence = max(maximumSequence, entry.version.sequence)
      smallestKey = smallestKey ?? entry.key
      largestKey = entry.key
      previousEntry = entry
    } catch {
      abandon()
      throw error
    }
  }

  /// Completes the filter, index, and footer and returns committed metadata.
  ///
  /// An empty writer removes its temporary file and returns `nil`. A successful
  /// nonempty finish leaves the temporary SST in place for the caller's atomic
  /// rename into the active database version.
  @usableFromInline
  func finish() throws -> TableMetadata? {
    guard isWritable else {
      throw DatabaseError.corruption("The SST stream writer has already finished or failed.")
    }

    if entryCount == 0 {
      isWritable = false
      file.close()
      do {
        try FileManager.default.removeItem(at: temporaryURL)
        ownsTemporaryFile = false
        return nil
      } catch {
        throw error
      }
    }

    do {
      try commitPendingKey()
      try flushDataBlock()
      previousEntry = nil

      let filterOffset = fileOffset
      let filterByteCount: UInt64
      do {
        let filter = BloomFilter.build(keys: uniqueKeys, bitsPerKey: bloomBitsPerKey)
        let section = SSTableBuilder.checksummedSection(filter)
        try file.append(section)
        filterByteCount = UInt64(section.count)
        fileOffset = try Self.addingWithoutOverflow(fileOffset, filterByteCount)
      }
      uniqueKeys = []

      let indexOffset = fileOffset
      let indexByteCount: UInt64
      do {
        let index = SSTableBuilder.encodeIndex(handles)
        let section = SSTableBuilder.checksummedSection(index)
        try file.append(section)
        indexByteCount = UInt64(section.count)
        fileOffset = try Self.addingWithoutOverflow(fileOffset, indexByteCount)
      }

      var footer = BinaryWriter()
      footer.appendFixed64(indexOffset)
      footer.appendFixed64(indexByteCount)
      footer.appendFixed64(filterOffset)
      footer.appendFixed64(filterByteCount)
      footer.appendFixed64(entryCount)
      footer.appendFixed64(maximumSequence)
      footer.appendFixed32(SSTableBuilder.formatVersion)
      footer.appendFixed32(CRC32C.checksum(footer.data))
      footer.append(SSTableBuilder.footerMagic)
      guard footer.data.count == SSTableBuilder.footerByteCount else {
        throw DatabaseError.corruption("The SST footer has an invalid encoded size.")
      }
      try file.append(footer.data)
      fileOffset = try Self.addingWithoutOverflow(fileOffset, UInt64(footer.data.count))

      guard let smallestKey, let largestKey else {
        throw DatabaseError.corruption("A nonempty SST is missing its key range.")
      }
      try file.synchronize(durability)
      file.close()
      isWritable = false
      ownsTemporaryFile = false

      return TableMetadata(
        fileNumber: fileNumber,
        fileByteCount: fileOffset,
        maximumSequence: maximumSequence,
        smallestKey: smallestKey,
        largestKey: largestKey
      )
    } catch {
      abandon()
      throw error
    }
  }

  @usableFromInline
  func validateOrder(of entry: InternalEntry) throws {
    guard let previousEntry else { return }

    if previousEntry.key == entry.key {
      guard previousEntry.version.sequence > entry.version.sequence else {
        throw DatabaseError.corruption(
          "SST versions for one user key are not in strictly descending sequence order."
        )
      }
      return
    }

    guard previousEntry.key.lexicographicallyPrecedes(entry.key) else {
      throw DatabaseError.corruption("SST user keys are not in bytewise ascending order.")
    }
  }

  @usableFromInline
  func commitPendingKey() throws {
    guard !pendingKeyEntries.isEmpty else { return }

    if !blockEntries.isEmpty {
      let prospectiveByteCount = try Self.addingWithoutOverflow(
        estimatedBlockByteCount,
        estimatedPendingKeyByteCount
      )
      if prospectiveByteCount >= SSTableBuilder.targetBlockByteCount {
        try flushDataBlock()
      }
    }

    blockEntries.append(contentsOf: pendingKeyEntries)
    estimatedBlockByteCount = try Self.addingWithoutOverflow(
      estimatedBlockByteCount,
      estimatedPendingKeyByteCount
    )
    pendingKeyEntries = []
    estimatedPendingKeyByteCount = 0
  }

  @usableFromInline
  func flushDataBlock() throws {
    guard let lastKey = blockEntries.last?.key else { return }

    let block = SSTableBuilder.encodeDataBlock(blockEntries)
    try file.append(block)
    let blockByteCount = UInt64(block.count)
    handles.append(BlockHandle(
      offset: fileOffset,
      byteCount: blockByteCount,
      lastKey: lastKey
    ))
    fileOffset = try Self.addingWithoutOverflow(fileOffset, blockByteCount)
    blockEntries = []
    estimatedBlockByteCount = 0
  }

  @usableFromInline
  func abandon() {
    guard isWritable else { return }
    isWritable = false
    file.close()
    try? FileManager.default.removeItem(at: temporaryURL)
  }

  @usableFromInline
  static func estimatedByteCount(of entry: InternalEntry) -> Int {
    let valueByteCount = entry.version.value?.count ?? 0
    let (keyAndValueByteCount, overflowedBytes) = entry.key.count.addingReportingOverflow(valueByteCount)
    let (total, overflowedOverhead) = keyAndValueByteCount.addingReportingOverflow(24)
    return overflowedBytes || overflowedOverhead ? Int.max : total
  }

  @usableFromInline
  static func addingWithoutOverflow(_ lhs: Int, _ rhs: Int) throws -> Int {
    let (result, overflowed) = lhs.addingReportingOverflow(rhs)
    guard !overflowed else {
      throw DatabaseError.corruption("An SST block exceeds the supported in-memory size.")
    }
    return result
  }

  @usableFromInline
  static func addingWithoutOverflow(_ lhs: UInt64, _ rhs: UInt64) throws -> UInt64 {
    let (result, overflowed) = lhs.addingReportingOverflow(rhs)
    guard !overflowed else {
      throw DatabaseError.corruption("The SST file size exceeds its encoded range.")
    }
    return result
  }
}
