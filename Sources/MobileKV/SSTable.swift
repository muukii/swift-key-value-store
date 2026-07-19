import Foundation

@usableFromInline
struct BlockHandle: Sendable, Equatable {
  @usableFromInline let offset: UInt64
  @usableFromInline let byteCount: UInt64
  @usableFromInline let lastKey: Data
  @usableFromInline let lastKeyPrefix: UInt64

  @usableFromInline
  init(offset: UInt64, byteCount: UInt64, lastKey: Data) {
    self.offset = offset
    self.byteCount = byteCount
    self.lastKey = lastKey
    self.lastKeyPrefix = BytewiseKey.prefix(lastKey)
  }
}

/// Writes one immutable, sorted table from a frozen memtable.
@usableFromInline
enum SSTableBuilder {
  @usableFromInline static let formatVersion: UInt32 = 1
  @usableFromInline static let headerMagic = Data([0x4d, 0x4b, 0x56, 0x53, 0x53, 0x54, 0x30, 0x31]) // MKVSST01
  @usableFromInline static let footerMagic = Data([0x4d, 0x4b, 0x56, 0x46, 0x4f, 0x4f, 0x54, 0x31]) // MKVFOOT1
  @usableFromInline static let headerByteCount = 16
  @usableFromInline static let footerByteCount = 64
  @usableFromInline static let blockTrailerByteCount = 5
  @usableFromInline static let restartInterval = 16
  @usableFromInline static let targetBlockByteCount = 4 * 1_024

  @usableFromInline
  static func build(
    entries: [InternalEntry],
    fileNumber: UInt64,
    at temporaryURL: URL,
    durability: Durability,
    bloomBitsPerKey: Int = 10
  ) throws -> TableMetadata {
    guard let first = entries.first, let last = entries.last else {
      throw DatabaseError.corruption("An empty memtable cannot be written as an SST.")
    }

    let file = try POSIXFile.createExclusive(at: temporaryURL)
    do {
      var header = BinaryWriter()
      header.append(headerMagic)
      header.appendFixed32(formatVersion)
      header.appendFixed32(UInt32(restartInterval))
      try file.append(header.data)

      var handles: [BlockHandle] = []
      var fileOffset = UInt64(header.data.count)
      var groupStart = 0
      while groupStart < entries.count {
        let key = entries[groupStart].key
        var groupEnd = groupStart + 1
        while groupEnd < entries.count, entries[groupEnd].key == key { groupEnd += 1 }

        var blockEntries = Array(entries[groupStart..<groupEnd])
        var estimatedBlockByteCount = estimatedByteCount(of: blockEntries)
        var nextGroupStart = groupEnd
        while nextGroupStart < entries.count {
          let nextKey = entries[nextGroupStart].key
          var nextGroupEnd = nextGroupStart + 1
          while nextGroupEnd < entries.count, entries[nextGroupEnd].key == nextKey {
            nextGroupEnd += 1
          }
          let nextGroup = entries[nextGroupStart..<nextGroupEnd]
          let nextGroupByteCount = estimatedByteCount(of: nextGroup)
          if !blockEntries.isEmpty,
             estimatedBlockByteCount + nextGroupByteCount >= targetBlockByteCount {
            break
          }
          blockEntries.append(contentsOf: entries[nextGroupStart..<nextGroupEnd])
          estimatedBlockByteCount += nextGroupByteCount
          nextGroupStart = nextGroupEnd
        }

        let block = encodeDataBlock(blockEntries)
        try file.append(block)
        handles.append(BlockHandle(
          offset: fileOffset,
          byteCount: UInt64(block.count),
          lastKey: blockEntries.last!.key
        ))
        fileOffset += UInt64(block.count)
        groupStart = nextGroupStart
      }

      let uniqueKeys = uniqueUserKeys(in: entries)
      let filter = BloomFilter.build(keys: uniqueKeys, bitsPerKey: bloomBitsPerKey)
      let filterSection = checksummedSection(filter)
      let filterOffset = fileOffset
      try file.append(filterSection)
      fileOffset += UInt64(filterSection.count)

      let indexSection = checksummedSection(encodeIndex(handles))
      let indexOffset = fileOffset
      try file.append(indexSection)
      fileOffset += UInt64(indexSection.count)

      let maximumSequence = entries.lazy.map(\.version.sequence).max() ?? 0
      var footerBody = BinaryWriter()
      footerBody.appendFixed64(indexOffset)
      footerBody.appendFixed64(UInt64(indexSection.count))
      footerBody.appendFixed64(filterOffset)
      footerBody.appendFixed64(UInt64(filterSection.count))
      footerBody.appendFixed64(UInt64(entries.count))
      footerBody.appendFixed64(maximumSequence)
      footerBody.appendFixed32(formatVersion)
      footerBody.appendFixed32(CRC32C.checksum(footerBody.data))
      footerBody.append(footerMagic)
      precondition(footerBody.data.count == footerByteCount)
      try file.append(footerBody.data)
      fileOffset += UInt64(footerBody.data.count)

      try file.synchronize(durability)
      file.close()
      return TableMetadata(
        fileNumber: fileNumber,
        fileByteCount: fileOffset,
        maximumSequence: maximumSequence,
        smallestKey: first.key,
        largestKey: last.key
      )
    } catch {
      file.close()
      throw error
    }
  }

  @usableFromInline
  static func encodeDataBlock(_ entries: [InternalEntry]) -> Data {
    var writer = BinaryWriter()
    var restartOffsets: [UInt32] = []
    var previousKey = Data()

    for (index, entry) in entries.enumerated() {
      let isRestart = index % restartInterval == 0
      if isRestart { restartOffsets.append(UInt32(writer.data.count)) }
      let sharedByteCount = isRestart ? 0 : sharedPrefixByteCount(previousKey, entry.key)
      let suffix = entry.key.subdata(in: sharedByteCount..<entry.key.count)
      writer.appendVarint(UInt64(sharedByteCount))
      writer.appendVarint(UInt64(suffix.count))
      writer.appendFixed64(entry.version.sequence)
      if let value = entry.version.value {
        writer.append(byte: 1)
        writer.appendVarint(UInt64(value.count))
        writer.append(suffix)
        writer.append(value)
      } else {
        writer.append(byte: 0)
        writer.appendVarint(0)
        writer.append(suffix)
      }
      previousKey = entry.key
    }
    for restartOffset in restartOffsets { writer.appendFixed32(restartOffset) }
    writer.appendFixed32(UInt32(restartOffsets.count))

    var output = writer.data
    output.append(0) // compression type: none
    var checksumWriter = BinaryWriter()
    checksumWriter.append(writer.data)
    checksumWriter.append(byte: 0)
    var checksum = BinaryWriter()
    checksum.appendFixed32(CRC32C.checksum(checksumWriter.data))
    output.append(checksum.data)
    return output
  }

  @usableFromInline
  static func encodeIndex(_ handles: [BlockHandle]) -> Data {
    var writer = BinaryWriter()
    writer.appendVarint(UInt64(handles.count))
    for handle in handles {
      writer.appendLengthPrefixed(handle.lastKey)
      writer.appendFixed64(handle.offset)
      writer.appendFixed64(handle.byteCount)
    }
    return writer.data
  }

  @usableFromInline
  static func checksummedSection(_ payload: Data) -> Data {
    var output = payload
    var checksum = BinaryWriter()
    checksum.appendFixed32(CRC32C.checksum(payload))
    output.append(checksum.data)
    return output
  }

  @usableFromInline
  static func uniqueUserKeys(in entries: [InternalEntry]) -> [Data] {
    var keys: [Data] = []
    keys.reserveCapacity(entries.count)
    var previous: Data?
    for entry in entries where entry.key != previous {
      keys.append(entry.key)
      previous = entry.key
    }
    return keys
  }

  @usableFromInline
  static func sharedPrefixByteCount(_ lhs: Data, _ rhs: Data) -> Int {
    let limit = min(lhs.count, rhs.count)
    var index = 0
    while index < limit, lhs[index] == rhs[index] { index += 1 }
    return index
  }

  @usableFromInline
  static func estimatedByteCount<C: Collection>(of entries: C) -> Int where C.Element == InternalEntry {
    entries.reduce(into: 0) { total, entry in
      total += entry.key.count + (entry.version.value?.count ?? 0) + 24
    }
  }
}

/// Reads immutable table metadata eagerly and data blocks on demand.
@usableFromInline
final class SSTableReader: @unchecked Sendable {
  @usableFromInline let metadata: TableMetadata
  @usableFromInline let file: POSIXFile
  @usableFromInline let handles: [BlockHandle]
  @usableFromInline let filter: BloomFilter.Reader?
  @usableFromInline let entryCount: UInt64
  @usableFromInline let blockCache: BlockCache?
  @usableFromInline let mappedRegion: MemoryMappedRegion?
  @usableFromInline let smallestKeyPrefix: UInt64
  @usableFromInline let largestKeyPrefix: UInt64

  @usableFromInline
  static func open(
    at url: URL,
    metadata: TableMetadata,
    blockCache: BlockCache? = nil,
    readMode: SSTableReadMode = .buffered
  ) throws -> SSTableReader {
    let file = try POSIXFile.openForRead(at: url)
    let actualByteCount = try file.byteCount()
    guard actualByteCount == metadata.fileByteCount,
          actualByteCount >= UInt64(SSTableBuilder.headerByteCount + SSTableBuilder.footerByteCount)
    else {
      throw DatabaseError.corruption("SST \(url.lastPathComponent) has an unexpected size.")
    }

    var header = BinaryReader(data: try file.read(offset: 0, byteCount: SSTableBuilder.headerByteCount))
    guard header.readData(count: SSTableBuilder.headerMagic.count) == SSTableBuilder.headerMagic,
          let headerVersion = header.readFixed32(),
          header.readFixed32() == UInt32(SSTableBuilder.restartInterval)
    else {
      throw DatabaseError.corruption("SST \(url.lastPathComponent) has an invalid header.")
    }
    guard headerVersion == SSTableBuilder.formatVersion else {
      throw DatabaseError.incompatibleFormat(
        found: headerVersion,
        supported: SSTableBuilder.formatVersion
      )
    }

    let footerOffset = actualByteCount - UInt64(SSTableBuilder.footerByteCount)
    let footerData = try file.read(offset: footerOffset, byteCount: SSTableBuilder.footerByteCount)
    var footer = BinaryReader(data: footerData)
    guard let indexOffset = footer.readFixed64(),
          let indexByteCount = footer.readFixed64(),
          let filterOffset = footer.readFixed64(),
          let filterByteCount = footer.readFixed64(),
          let entryCount = footer.readFixed64(),
          let maximumSequence = footer.readFixed64(),
          let footerVersion = footer.readFixed32(),
          let expectedFooterChecksum = footer.readFixed32(),
          footer.readData(count: SSTableBuilder.footerMagic.count) == SSTableBuilder.footerMagic
    else {
      throw DatabaseError.corruption("SST \(url.lastPathComponent) has an invalid footer.")
    }
    guard footerVersion == SSTableBuilder.formatVersion else {
      throw DatabaseError.incompatibleFormat(
        found: footerVersion,
        supported: SSTableBuilder.formatVersion
      )
    }
    guard CRC32C.checksum(footerData.subdata(in: 0..<52)) == expectedFooterChecksum else {
      throw DatabaseError.corruption("SST \(url.lastPathComponent) footer failed its checksum.")
    }
    guard maximumSequence == metadata.maximumSequence,
          indexOffset + indexByteCount <= footerOffset,
          filterOffset + filterByteCount <= footerOffset
    else {
      throw DatabaseError.corruption("SST \(url.lastPathComponent) footer ranges are invalid.")
    }

    let indexPayload = try readChecksummedSection(
      file: file,
      offset: indexOffset,
      byteCount: indexByteCount,
      name: "index"
    )
    let handles = try decodeIndex(indexPayload, dataLimit: filterOffset)
    guard let firstHandle = handles.first,
          let lastHandle = handles.last,
          firstHandle.offset >= UInt64(SSTableBuilder.headerByteCount),
          lastHandle.offset + lastHandle.byteCount <= filterOffset
    else {
      throw DatabaseError.corruption("SST \(url.lastPathComponent) has an empty or invalid index.")
    }
    let encodedFilter = try readChecksummedSection(
      file: file,
      offset: filterOffset,
      byteCount: filterByteCount,
      name: "filter"
    )
    guard let filter = BloomFilter.Reader(encoded: encodedFilter) else {
      throw DatabaseError.corruption("SST \(url.lastPathComponent) has an invalid Bloom filter.")
    }
    return SSTableReader(
      metadata: metadata,
      file: file,
      handles: handles,
      filter: filter,
      entryCount: entryCount,
      blockCache: blockCache,
      mappedRegion: readMode == .memoryMapped
        ? try MemoryMappedRegion(file: file, byteCount: Int(actualByteCount))
        : nil
    )
  }

  @usableFromInline
  init(
    metadata: TableMetadata,
    file: POSIXFile,
    handles: [BlockHandle],
    filter: BloomFilter.Reader?,
    entryCount: UInt64,
    blockCache: BlockCache?,
    mappedRegion: MemoryMappedRegion?
  ) {
    self.metadata = metadata
    self.file = file
    self.handles = handles
    self.filter = filter
    self.entryCount = entryCount
    self.blockCache = blockCache
    self.mappedRegion = mappedRegion
    self.smallestKeyPrefix = BytewiseKey.prefix(metadata.smallestKey)
    self.largestKeyPrefix = BytewiseKey.prefix(metadata.largestKey)
  }

  @usableFromInline
  func lookup(_ key: Data, at sequence: UInt64) throws -> LookupResult {
    let keyPrefix = BytewiseKey.prefix(key)
    guard BytewiseKey.compare(
      key,
      prefix: keyPrefix,
      metadata.smallestKey,
      prefix: smallestKeyPrefix
    ) >= 0,
          BytewiseKey.compare(
            key,
            prefix: keyPrefix,
            metadata.largestKey,
            prefix: largestKeyPrefix
          ) <= 0,
          filter?.mayContain(key) ?? true,
          let handle = handle(containing: key, prefix: keyPrefix)
    else { return .notFound }

    let payload = try readBlockPayload(handle, populateCache: true)
    return try Self.lookup(key, at: sequence, inDataBlock: payload)
  }

  @usableFromInline
  func internalEntries(from lowerBound: Data?, to upperBound: Data?) throws -> [InternalEntry] {
    var result: [InternalEntry] = []
    for handle in handles {
      if let lowerBound, handle.lastKey.lexicographicallyPrecedes(lowerBound) { continue }
      for entry in try readBlock(handle) {
        if let lowerBound, entry.key.lexicographicallyPrecedes(lowerBound) { continue }
        if let upperBound, !entry.key.lexicographicallyPrecedes(upperBound) { return result }
        result.append(entry)
      }
    }
    return result
  }

  @usableFromInline
  func handle(containing key: Data, prefix keyPrefix: UInt64? = nil) -> BlockHandle? {
    let keyPrefix = keyPrefix ?? BytewiseKey.prefix(key)
    var lower = 0
    var upper = handles.count
    while lower < upper {
      let middle = lower + (upper - lower) / 2
      let handle = handles[middle]
      if BytewiseKey.compare(
        handle.lastKey,
        prefix: handle.lastKeyPrefix,
        key,
        prefix: keyPrefix
      ) < 0 {
        lower = middle + 1
      } else {
        upper = middle
      }
    }
    return lower < handles.count ? handles[lower] : nil
  }

  @usableFromInline
  func readBlock(
    _ handle: BlockHandle,
    populateCache: Bool = true
  ) throws -> [InternalEntry] {
    try Self.decodeDataBlock(readBlockPayload(handle, populateCache: populateCache))
  }

  @usableFromInline
  func readBlockPayload(
    _ handle: BlockHandle,
    populateCache: Bool
  ) throws -> Data {
    let cacheKey = BlockCacheKey(
      tableFileNumber: metadata.fileNumber,
      blockOffset: handle.offset
    )
    if mappedRegion == nil,
       populateCache,
       let cached = blockCache?.value(for: cacheKey) { return cached }
    guard handle.byteCount >= UInt64(SSTableBuilder.blockTrailerByteCount),
          handle.byteCount <= UInt64(Int.max)
    else { throw DatabaseError.corruption("An SST data-block handle is invalid.") }
    var data = if let mappedRegion {
      try mappedRegion.data(offset: handle.offset, byteCount: Int(handle.byteCount))
    } else {
      try file.read(offset: handle.offset, byteCount: Int(handle.byteCount))
    }
    let payloadEnd = data.count - SSTableBuilder.blockTrailerByteCount
    let compressionType = data[payloadEnd]
    guard compressionType == 0 else {
      throw DatabaseError.corruption("An SST data block uses unsupported compression.")
    }
    var checksumReader = BinaryReader(data: data.subdata(in: (payloadEnd + 1)..<data.count))
    guard let expectedChecksum = checksumReader.readFixed32() else {
      throw DatabaseError.corruption("An SST data block checksum is truncated.")
    }
    guard CRC32C.checksum(data, byteCount: payloadEnd + 1) == expectedChecksum else {
      throw DatabaseError.corruption("An SST data block failed its checksum.")
    }
    if let mappedRegion {
      return try mappedRegion.data(offset: handle.offset, byteCount: payloadEnd)
    }
    data.removeLast(SSTableBuilder.blockTrailerByteCount)
    if populateCache { blockCache?.insert(data, for: cacheKey) }
    return data
  }

  /// Makes mapped pages immediately eligible for reclamation.
  @usableFromInline
  func releaseResidentPages() {
    mappedRegion?.discardResidentPages()
  }

  @usableFromInline
  static func lookup(
    _ targetKey: Data,
    at targetSequence: UInt64,
    inDataBlock data: Data
  ) throws -> LookupResult {
    try data.withUnsafeBytes { (blockBytes: UnsafeRawBufferPointer) -> LookupResult in
      try targetKey.withUnsafeBytes { (targetBytes: UnsafeRawBufferPointer) -> LookupResult in
        let layout = try dataBlockLayout(blockBytes)
        var lower = 0
        var upper = layout.restartCount
        while lower < upper {
          let middle = lower + (upper - lower) / 2
          let offset = restartOffset(at: middle, layout: layout, bytes: blockBytes)
          let comparison = try compareRestartKey(
            at: offset,
            in: blockBytes,
            target: targetBytes,
            entriesEnd: layout.entriesEnd
          )
          if comparison < 0 {
            lower = middle + 1
          } else {
            upper = middle
          }
        }

        let restartIndex: Int
        if lower >= layout.restartCount {
          restartIndex = layout.restartCount - 1
        } else {
          let offset = restartOffset(at: lower, layout: layout, bytes: blockBytes)
          let comparison = try compareRestartKey(
            at: offset,
            in: blockBytes,
            target: targetBytes,
            entriesEnd: layout.entriesEnd
          )
          restartIndex = comparison == 0 ? lower : max(0, lower - 1)
        }

        var reader = RawBinaryReader(
          bytes: blockBytes,
          offset: restartOffset(at: restartIndex, layout: layout, bytes: blockBytes)
        )
        var previousKey = Data()
        while reader.offset < layout.entriesEnd {
          let decoded = try decodePointLookupEntryHeader(
            reader: &reader,
            previousKeyByteCount: previousKey.count,
            entriesEnd: layout.entriesEnd
          )
          guard reconstructKey(decoded, bytes: blockBytes, into: &previousKey) else {
            throw DatabaseError.corruption("An SST entry header is invalid.")
          }

          let comparison = BytewiseKey.compare(previousKey, targetKey)
          if comparison < 0 {
            guard reader.skip(byteCount: decoded.valueByteCount, upTo: layout.entriesEnd) else {
              throw DatabaseError.corruption("An SST value extends beyond its data block.")
            }
            continue
          }
          if comparison > 0 { return .notFound }
          if decoded.sequence > targetSequence {
            guard reader.skip(byteCount: decoded.valueByteCount, upTo: layout.entriesEnd) else {
              throw DatabaseError.corruption("An SST value extends beyond its data block.")
            }
            continue
          }
          switch decoded.kind {
          case 0:
            return .deleted(sequence: decoded.sequence)
          case 1:
            guard let value = reader.readData(
              byteCount: decoded.valueByteCount,
              upTo: layout.entriesEnd
            ) else {
              throw DatabaseError.corruption("An SST value extends beyond its data block.")
            }
            return .value(value, sequence: decoded.sequence)
          default:
            throw DatabaseError.corruption("An SST entry has an unknown value kind.")
          }
        }
        return .notFound
      }
    }
  }

  /// Metadata decoded from an SST point-lookup entry header.
  ///
  /// The suffix remains a borrowed range in the enclosing data block. Callers
  /// must not retain this metadata beyond that block's `withUnsafeBytes` scope.
  @usableFromInline
  struct PointLookupEntryHeader {
    @usableFromInline let sequence: UInt64
    @usableFromInline let kind: UInt8
    @usableFromInline let valueByteCount: Int
    @usableFromInline let sharedKeyByteCount: Int
    @usableFromInline let keySuffixOffset: Int
    @usableFromInline let keySuffixByteCount: Int
  }

  /// The validated division between entries and an in-place restart array.
  @usableFromInline
  struct DataBlockLayout {
    @usableFromInline let entriesEnd: Int
    @usableFromInline let restartCount: Int
  }

  @usableFromInline
  static func dataBlockLayout(_ bytes: UnsafeRawBufferPointer) throws -> DataBlockLayout {
    guard bytes.count >= 8 else {
      throw DatabaseError.corruption("An SST data block is truncated.")
    }
    var countReader = RawBinaryReader(bytes: bytes, offset: bytes.count - 4)
    guard let restartCountValue = countReader.readFixed32(upTo: bytes.count),
          restartCountValue > 0 else {
      throw DatabaseError.corruption("An SST restart count is invalid.")
    }
    let restartCount = Int(restartCountValue)
    let (restartBytes, overflow) = restartCount.multipliedReportingOverflow(by: 4)
    guard !overflow, restartBytes <= bytes.count - 4 else {
      throw DatabaseError.corruption("An SST restart array is invalid.")
    }
    let entriesEnd = bytes.count - 4 - restartBytes
    var restartReader = RawBinaryReader(bytes: bytes, offset: entriesEnd)
    var firstOffset: Int?
    var previous = -1
    for _ in 0..<restartCount {
      guard let value = restartReader.readFixed32(upTo: bytes.count - 4) else {
        throw DatabaseError.corruption("An SST restart offset is truncated.")
      }
      let offset = Int(value)
      guard offset >= 0, offset < entriesEnd, offset > previous else {
        throw DatabaseError.corruption("An SST restart offset is invalid.")
      }
      if firstOffset == nil { firstOffset = offset }
      previous = offset
    }
    guard firstOffset == 0 else {
      throw DatabaseError.corruption("An SST data block does not restart at byte zero.")
    }
    return DataBlockLayout(entriesEnd: entriesEnd, restartCount: restartCount)
  }

  /// Reads a previously validated restart offset without allocating an array.
  @_noLocks
  @inline(__always)
  static func restartOffset(
    at index: Int,
    layout: DataBlockLayout,
    bytes: UnsafeRawBufferPointer
  ) -> Int {
    let byteOffset = layout.entriesEnd + index * 4
    let value = bytes.loadUnaligned(fromByteOffset: byteOffset, as: UInt32.self)
    return Int(UInt32(littleEndian: value))
  }

  @usableFromInline
  static func compareRestartKey(
    at offset: Int,
    in bytes: UnsafeRawBufferPointer,
    target: UnsafeRawBufferPointer,
    entriesEnd: Int
  ) throws -> Int32 {
    var reader = RawBinaryReader(bytes: bytes, offset: offset)
    let header = try decodePointLookupEntryHeader(
      reader: &reader,
      previousKeyByteCount: 0,
      entriesEnd: entriesEnd
    )
    return compareRawBytes(
      bytes,
      offset: header.keySuffixOffset,
      byteCount: header.keySuffixByteCount,
      target
    )
  }

  @usableFromInline
  static func decodePointLookupEntryHeader(
    reader: inout RawBinaryReader,
    previousKeyByteCount: Int,
    entriesEnd: Int
  ) throws -> PointLookupEntryHeader {
    guard let sharedByteCountValue = reader.readVarint(upTo: entriesEnd),
          let suffixByteCountValue = reader.readVarint(upTo: entriesEnd),
          sharedByteCountValue <= UInt64(previousKeyByteCount),
          suffixByteCountValue <= UInt64(Int.max),
          let sequence = reader.readFixed64(upTo: entriesEnd),
          let kind = reader.readByte(upTo: entriesEnd),
          let valueByteCountValue = reader.readVarint(upTo: entriesEnd),
          valueByteCountValue <= UInt64(Int.max)
    else {
      throw DatabaseError.corruption("An SST entry header is invalid.")
    }
    let keySuffixOffset = reader.offset
    guard reader.skip(byteCount: Int(suffixByteCountValue), upTo: entriesEnd),
          Int(valueByteCountValue) <= entriesEnd - reader.offset else {
      throw DatabaseError.corruption("An SST entry header is invalid.")
    }
    if kind == 0, valueByteCountValue != 0 {
      throw DatabaseError.corruption("An SST tombstone has a value payload.")
    }
    guard kind == 0 || kind == 1 else {
      throw DatabaseError.corruption("An SST entry has an unknown value kind.")
    }
    return PointLookupEntryHeader(
      sequence: sequence,
      kind: kind,
      valueByteCount: Int(valueByteCountValue),
      sharedKeyByteCount: Int(sharedByteCountValue),
      keySuffixOffset: keySuffixOffset,
      keySuffixByteCount: Int(suffixByteCountValue)
    )
  }

  @usableFromInline
  static func reconstructKey(
    _ header: PointLookupEntryHeader,
    bytes: UnsafeRawBufferPointer,
    into key: inout Data
  ) -> Bool {
    guard header.sharedKeyByteCount <= key.count,
          header.keySuffixOffset >= 0,
          header.keySuffixOffset <= bytes.count,
          header.keySuffixByteCount <= bytes.count - header.keySuffixOffset
    else { return false }

    if header.sharedKeyByteCount < key.count {
      key.removeSubrange(header.sharedKeyByteCount..<key.count)
    }
    if header.keySuffixByteCount > 0 {
      guard let baseAddress = bytes.baseAddress else { return false }
      key.append(
        baseAddress.advanced(by: header.keySuffixOffset).assumingMemoryBound(to: UInt8.self),
        count: header.keySuffixByteCount
      )
    }
    return true
  }

  /// Compares one validated raw key range with a complete target key.
  @_noLocks
  @inline(__always)
  static func compareRawBytes(
    _ bytes: UnsafeRawBufferPointer,
    offset: Int,
    byteCount: Int,
    _ target: UnsafeRawBufferPointer
  ) -> Int32 {
    let commonByteCount = byteCount < target.count ? byteCount : target.count
    for index in 0..<commonByteCount {
      let lhs = bytes[offset + index]
      let rhs = target[index]
      if lhs < rhs { return -1 }
      if lhs > rhs { return 1 }
    }
    if byteCount < target.count { return -1 }
    if byteCount > target.count { return 1 }
    return 0
  }

  @usableFromInline
  static func decodeDataBlock(_ data: Data) throws -> [InternalEntry] {
    guard data.count >= 4 else { throw DatabaseError.corruption("An SST data block is truncated.") }
    var restartCountReader = BinaryReader(data: data.subdata(in: (data.count - 4)..<data.count))
    guard let restartCountValue = restartCountReader.readFixed32() else {
      throw DatabaseError.corruption("An SST restart count is truncated.")
    }
    let restartBytes = Int(restartCountValue) * 4
    guard restartBytes <= data.count - 4 else {
      throw DatabaseError.corruption("An SST restart array is invalid.")
    }
    let entriesEnd = data.count - 4 - restartBytes
    var reader = BinaryReader(data: data.subdata(in: 0..<entriesEnd))
    var entries: [InternalEntry] = []
    var previousKey = Data()
    while reader.remainingByteCount > 0 {
      guard let sharedByteCountValue = reader.readVarint(),
            let suffixByteCountValue = reader.readVarint(),
            sharedByteCountValue <= UInt64(previousKey.count),
            suffixByteCountValue <= UInt64(Int.max),
            let sequence = reader.readFixed64(),
            let kind = reader.readByte(),
            let valueByteCountValue = reader.readVarint(),
            valueByteCountValue <= UInt64(Int.max),
            let suffix = reader.readData(count: Int(suffixByteCountValue))
      else {
        throw DatabaseError.corruption("An SST entry header is invalid.")
      }
      var key = Data(previousKey.prefix(Int(sharedByteCountValue)))
      key.append(suffix)
      let value: Data?
      switch kind {
      case 0:
        guard valueByteCountValue == 0 else {
          throw DatabaseError.corruption("An SST tombstone has a value payload.")
        }
        value = nil
      case 1:
        guard let bytes = reader.readData(count: Int(valueByteCountValue)) else {
          throw DatabaseError.corruption("An SST value is truncated.")
        }
        value = bytes
      default:
        throw DatabaseError.corruption("An SST entry has an unknown value kind.")
      }
      entries.append(InternalEntry(
        key: key,
        version: VersionedValue(sequence: sequence, value: value)
      ))
      previousKey = key
    }
    return entries
  }

  @usableFromInline
  static func readChecksummedSection(
    file: POSIXFile,
    offset: UInt64,
    byteCount: UInt64,
    name: String
  ) throws -> Data {
    guard byteCount >= 4, byteCount <= UInt64(Int.max) else {
      throw DatabaseError.corruption("The SST \(name) section size is invalid.")
    }
    let data = try file.read(offset: offset, byteCount: Int(byteCount))
    let payload = data.subdata(in: 0..<(data.count - 4))
    var reader = BinaryReader(data: data.subdata(in: (data.count - 4)..<data.count))
    guard let expectedChecksum = reader.readFixed32(),
          CRC32C.checksum(payload) == expectedChecksum
    else {
      throw DatabaseError.corruption("The SST \(name) section failed its checksum.")
    }
    return payload
  }

  @usableFromInline
  static func decodeIndex(_ data: Data, dataLimit: UInt64) throws -> [BlockHandle] {
    var reader = BinaryReader(data: data)
    guard let countValue = reader.readVarint(), countValue > 0, countValue <= 1_000_000 else {
      throw DatabaseError.corruption("The SST index count is invalid.")
    }
    var handles: [BlockHandle] = []
    handles.reserveCapacity(Int(countValue))
    var previousLastKey: Data?
    var previousEnd = UInt64(SSTableBuilder.headerByteCount)
    for _ in 0..<countValue {
      guard let lastKey = reader.readLengthPrefixedData(),
            let offset = reader.readFixed64(),
            let byteCount = reader.readFixed64(),
            offset >= previousEnd,
            byteCount >= UInt64(SSTableBuilder.blockTrailerByteCount),
            offset + byteCount <= dataLimit
      else {
        throw DatabaseError.corruption("An SST index handle is invalid.")
      }
      if let previousLastKey, BytewiseKey.precedes(lastKey, previousLastKey) {
        throw DatabaseError.corruption("SST index keys are not sorted.")
      }
      handles.append(BlockHandle(offset: offset, byteCount: byteCount, lastKey: lastKey))
      previousLastKey = lastKey
      previousEnd = offset + byteCount
    }
    guard reader.remainingByteCount == 0 else {
      throw DatabaseError.corruption("The SST index contains trailing bytes.")
    }
    return handles
  }
}
