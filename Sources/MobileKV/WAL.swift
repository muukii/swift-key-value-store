import Foundation

@usableFromInline
enum ValueMutation: Sendable, Equatable {
  case put(key: Data, value: Data)
  case delete(key: Data)

  @usableFromInline
  var key: Data {
    switch self {
    case .put(let key, _), .delete(let key): key
    }
  }
}

@usableFromInline
struct WALBatchRecord: Sendable, Equatable {
  @usableFromInline
  let firstSequence: UInt64

  @usableFromInline
  let mutations: [ValueMutation]
}

@usableFromInline
struct WALRecoveryResult: Sendable {
  @usableFromInline
  let records: [WALBatchRecord]

  @usableFromInline
  let validByteCount: Int

  @usableFromInline
  let discardedTailByteCount: Int
}

@usableFromInline
final class WALWriter: @unchecked Sendable {
  @usableFromInline
  static let formatVersion: UInt32 = 1

  @usableFromInline
  static let fileMagic = Data([0x4d, 0x4f, 0x42, 0x49, 0x4c, 0x45, 0x4b, 0x56]) // MOBILEKV

  @usableFromInline
  static let frameMagic: UInt32 = 0x574b564d // MVKW in little-endian bytes

  @usableFromInline
  static let fileHeaderByteCount = 16

  @usableFromInline
  static let frameHeaderByteCount = 24

  @usableFromInline
  let file: POSIXFile

  @usableFromInline
  let url: URL

  @usableFromInline
  init(file: POSIXFile, url: URL) {
    self.file = file
    self.url = url
  }

  @usableFromInline
  static func create(at url: URL, durability: Durability) throws -> WALWriter {
    let file = try POSIXFile.createExclusive(at: url)
    var header = BinaryWriter()
    header.append(fileMagic)
    header.appendFixed32(formatVersion)
    header.appendFixed32(0)
    try file.append(header.data)
    try file.synchronize(durability)
    return WALWriter(file: file, url: url)
  }

  @usableFromInline
  static func openForAppend(at url: URL, maximumByteCount: Int) throws -> WALWriter {
    _ = try recover(at: url, maximumByteCount: maximumByteCount)
    let file = try POSIXFile.openForAppend(at: url, create: false)
    return WALWriter(file: file, url: url)
  }

  @usableFromInline
  func append(
    mutations: [ValueMutation],
    firstSequence: UInt64,
    durability: Durability
  ) throws -> Int {
    let payload = Self.encodePayload(mutations)
    return try append(
      encodedPayload: payload,
      operationCount: mutations.count,
      firstSequence: firstSequence,
      durability: durability
    )
  }

  @usableFromInline
  func append(
    encodedPayload payload: Data,
    operationCount: Int,
    firstSequence: UInt64,
    durability: Durability
  ) throws -> Int {

    var checksumInput = BinaryWriter()
    checksumInput.appendFixed64(firstSequence)
    checksumInput.appendFixed32(UInt32(operationCount))
    checksumInput.append(payload)

    var frame = BinaryWriter()
    frame.appendFixed32(Self.frameMagic)
    frame.appendFixed32(UInt32(payload.count))
    frame.appendFixed64(firstSequence)
    frame.appendFixed32(UInt32(operationCount))
    frame.appendFixed32(CRC32C.checksum(checksumInput.data))
    frame.append(payload)

    try file.append(frame.data)
    try file.synchronize(durability)
    return frame.data.count
  }

  @usableFromInline
  static func recover(at url: URL, maximumByteCount: Int) throws -> WALRecoveryResult {
    let data = try POSIXFile.readAll(at: url, maximumByteCount: maximumByteCount)
    guard data.count >= fileHeaderByteCount else {
      throw DatabaseError.corruption("WAL \(url.lastPathComponent) has a truncated header.")
    }

    var reader = BinaryReader(data: data)
    guard reader.readData(count: fileMagic.count) == fileMagic,
          let version = reader.readFixed32()
    else {
      throw DatabaseError.corruption("WAL \(url.lastPathComponent) has an invalid header.")
    }
    guard version == formatVersion else {
      throw DatabaseError.incompatibleFormat(found: version, supported: formatVersion)
    }
    guard reader.readFixed32() != nil else {
      throw DatabaseError.corruption("WAL \(url.lastPathComponent) has a truncated header.")
    }

    var records: [WALBatchRecord] = []
    var validByteCount = reader.offset

    while reader.remainingByteCount > 0 {
      let frameStart = reader.offset
      guard reader.remainingByteCount >= frameHeaderByteCount else { break }
      guard let magic = reader.readFixed32(),
            let payloadByteCountValue = reader.readFixed32(),
            let firstSequence = reader.readFixed64(),
            let operationCountValue = reader.readFixed32(),
            let expectedChecksum = reader.readFixed32()
      else { break }
      guard magic == frameMagic else {
        throw DatabaseError.corruption("WAL frame at byte \(frameStart) has an invalid magic value.")
      }

      let payloadByteCount = Int(payloadByteCountValue)
      guard reader.remainingByteCount >= payloadByteCount else {
        reader.offset = frameStart
        break
      }
      guard let payload = reader.readData(count: payloadByteCount) else {
        reader.offset = frameStart
        break
      }

      var checksumInput = BinaryWriter()
      checksumInput.appendFixed64(firstSequence)
      checksumInput.appendFixed32(operationCountValue)
      checksumInput.append(payload)
      guard CRC32C.checksum(checksumInput.data) == expectedChecksum else {
        throw DatabaseError.corruption("WAL frame at byte \(frameStart) failed its checksum.")
      }

      let mutations = try decodePayload(payload, expectedCount: Int(operationCountValue))
      records.append(WALBatchRecord(firstSequence: firstSequence, mutations: mutations))
      validByteCount = reader.offset
    }

    return WALRecoveryResult(
      records: records,
      validByteCount: validByteCount,
      discardedTailByteCount: data.count - validByteCount
    )
  }

  @usableFromInline
  static func repairTornTail(at url: URL, validByteCount: Int) throws {
    let file = try POSIXFile.openForReadWrite(at: url)
    try file.truncate(to: validByteCount)
    try file.synchronize(.barrier)
  }

  @usableFromInline
  static func encodePayload(_ mutations: [ValueMutation]) -> Data {
    var writer = BinaryWriter()
    for mutation in mutations {
      switch mutation {
      case .put(let key, let value):
        writer.append(byte: 1)
        writer.appendVarint(UInt64(key.count))
        writer.appendVarint(UInt64(value.count))
        writer.append(key)
        writer.append(value)
      case .delete(let key):
        writer.append(byte: 0)
        writer.appendVarint(UInt64(key.count))
        writer.append(key)
      }
    }
    return writer.data
  }

  @usableFromInline
  static func decodePayload(_ data: Data, expectedCount: Int) throws -> [ValueMutation] {
    var reader = BinaryReader(data: data)
    var mutations: [ValueMutation] = []
    mutations.reserveCapacity(expectedCount)

    while reader.remainingByteCount > 0 {
      guard let kind = reader.readByte(),
            let keyByteCountValue = reader.readVarint(),
            keyByteCountValue <= UInt64(Int.max)
      else {
        throw DatabaseError.corruption("A WAL mutation has a malformed key length.")
      }
      let keyByteCount = Int(keyByteCountValue)

      switch kind {
      case 0:
        guard let key = reader.readData(count: keyByteCount) else {
          throw DatabaseError.corruption("A WAL deletion has a truncated key.")
        }
        mutations.append(.delete(key: key))
      case 1:
        guard let valueByteCountValue = reader.readVarint(),
              valueByteCountValue <= UInt64(Int.max),
              let key = reader.readData(count: keyByteCount),
              let value = reader.readData(count: Int(valueByteCountValue))
        else {
          throw DatabaseError.corruption("A WAL value mutation is truncated.")
        }
        mutations.append(.put(key: key, value: value))
      default:
        throw DatabaseError.corruption("A WAL mutation has unknown kind \(kind).")
      }
    }

    guard mutations.count == expectedCount else {
      throw DatabaseError.corruption(
        "A WAL frame declares \(expectedCount) mutations but contains \(mutations.count)."
      )
    }
    return mutations
  }
}
