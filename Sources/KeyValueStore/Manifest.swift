import Foundation

@usableFromInline
struct TableMetadata: Sendable, Equatable {
  @usableFromInline let fileNumber: UInt64
  @usableFromInline let fileByteCount: UInt64
  @usableFromInline let maximumSequence: UInt64
  @usableFromInline let smallestKey: Data
  @usableFromInline let largestKey: Data
}

/// The complete set of files that constitute one committed database version.
///
/// KeyValueStore writes manifest snapshots atomically instead of replaying an
/// unbounded metadata log during application launch.
@usableFromInline
struct StoreManifest: Sendable, Equatable {
  @usableFromInline static let formatVersion: UInt32 = 1
  @usableFromInline static let magic = Data([0x4d, 0x4b, 0x56, 0x4d, 0x41, 0x4e, 0x49, 0x46]) // MKVMANIF
  @usableFromInline static let maximumByteCount = 4 * 1_024 * 1_024

  @usableFromInline var databaseID: UInt64
  @usableFromInline var generation: UInt64
  @usableFromInline var nextFileNumber: UInt64
  @usableFromInline var nextSequence: UInt64
  @usableFromInline var activeWALFileNumbers: [UInt64]
  @usableFromInline var tables: [TableMetadata]

  @usableFromInline
  static func read(from url: URL) throws -> StoreManifest {
    let data = try POSIXFile.readAll(at: url, maximumByteCount: maximumByteCount)
    guard data.count >= magic.count + 4 + 4 else {
      throw DatabaseError.corruption("The manifest is truncated.")
    }

    let checksumOffset = data.count - 4
    var checksumReader = BinaryReader(data: data.subdata(in: checksumOffset..<data.count))
    guard let expectedChecksum = checksumReader.readFixed32() else {
      throw DatabaseError.corruption("The manifest checksum is truncated.")
    }
    let body = data.subdata(in: 0..<checksumOffset)
    guard CRC32C.checksum(body) == expectedChecksum else {
      throw DatabaseError.corruption("The manifest failed its checksum.")
    }

    var reader = BinaryReader(data: body)
    guard reader.readData(count: magic.count) == magic,
          let version = reader.readFixed32()
    else {
      throw DatabaseError.corruption("The manifest header is invalid.")
    }
    guard version == formatVersion else {
      throw DatabaseError.incompatibleFormat(found: version, supported: formatVersion)
    }
    guard let databaseID = reader.readFixed64(),
          let generation = reader.readFixed64(),
          let nextFileNumber = reader.readFixed64(),
          let nextSequence = reader.readFixed64(),
          let walCountValue = reader.readVarint(),
          walCountValue <= 1_024
    else {
      throw DatabaseError.corruption("The manifest fields are truncated.")
    }

    var activeWALFileNumbers: [UInt64] = []
    activeWALFileNumbers.reserveCapacity(Int(walCountValue))
    for _ in 0..<walCountValue {
      guard let fileNumber = reader.readFixed64() else {
        throw DatabaseError.corruption("The manifest WAL list is truncated.")
      }
      activeWALFileNumbers.append(fileNumber)
    }

    guard let tableCountValue = reader.readVarint(), tableCountValue <= 16_384 else {
      throw DatabaseError.corruption("The manifest table count is invalid.")
    }
    var tables: [TableMetadata] = []
    tables.reserveCapacity(Int(tableCountValue))
    for _ in 0..<tableCountValue {
      guard let fileNumber = reader.readFixed64(),
            let fileByteCount = reader.readFixed64(),
            let maximumSequence = reader.readFixed64(),
            let smallestKey = reader.readLengthPrefixedData(),
            let largestKey = reader.readLengthPrefixedData()
      else {
        throw DatabaseError.corruption("A manifest table descriptor is truncated.")
      }
      guard !largestKey.lexicographicallyPrecedes(smallestKey) else {
        throw DatabaseError.corruption("A manifest table has an inverted key range.")
      }
      tables.append(TableMetadata(
        fileNumber: fileNumber,
        fileByteCount: fileByteCount,
        maximumSequence: maximumSequence,
        smallestKey: smallestKey,
        largestKey: largestKey
      ))
    }
    guard reader.remainingByteCount == 0 else {
      throw DatabaseError.corruption("The manifest contains trailing bytes.")
    }
    return StoreManifest(
      databaseID: databaseID,
      generation: generation,
      nextFileNumber: nextFileNumber,
      nextSequence: nextSequence,
      activeWALFileNumbers: activeWALFileNumbers,
      tables: tables
    )
  }

  @usableFromInline
  func writeAtomically(to directory: URL) throws {
    let destination = directory.appending(path: "MANIFEST")
    let temporary = directory.appending(path: ".MANIFEST-\(generation)-\(UUID().uuidString).tmp")
    let data = encoded()
    let file = try POSIXFile.createExclusive(at: temporary)
    do {
      try file.append(data)
      // Metadata transitions always require an ordering barrier, even if user writes are buffered.
      try file.synchronize(.barrier)
      file.close()
      try POSIXFile.rename(temporary, to: destination)
      try POSIXFile.synchronizeDirectory(at: directory)
    } catch {
      file.close()
      try? FileManager.default.removeItem(at: temporary)
      throw error
    }
  }

  @usableFromInline
  func encoded() -> Data {
    var writer = BinaryWriter()
    writer.append(Self.magic)
    writer.appendFixed32(Self.formatVersion)
    writer.appendFixed64(databaseID)
    writer.appendFixed64(generation)
    writer.appendFixed64(nextFileNumber)
    writer.appendFixed64(nextSequence)
    writer.appendVarint(UInt64(activeWALFileNumbers.count))
    for fileNumber in activeWALFileNumbers { writer.appendFixed64(fileNumber) }
    writer.appendVarint(UInt64(tables.count))
    for table in tables {
      writer.appendFixed64(table.fileNumber)
      writer.appendFixed64(table.fileByteCount)
      writer.appendFixed64(table.maximumSequence)
      writer.appendLengthPrefixed(table.smallestKey)
      writer.appendLengthPrefixed(table.largestKey)
    }
    writer.appendFixed32(CRC32C.checksum(writer.data))
    return writer.data
  }
}

extension BinaryWriter {
  @usableFromInline
  mutating func appendLengthPrefixed(_ bytes: Data) {
    appendVarint(UInt64(bytes.count))
    append(bytes)
  }
}

extension BinaryReader {
  @usableFromInline
  mutating func readLengthPrefixedData() -> Data? {
    guard let byteCount = readVarint(), byteCount <= UInt64(Int.max) else { return nil }
    return readData(count: Int(byteCount))
  }
}
