import Foundation
import Testing
@testable import KeyValueStore

@Suite("Sorted string table")
struct SSTableTests {
  @Test("Point reads, tombstones, snapshots, and range reads survive the file boundary")
  func tableRoundTrip() throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "000007.sst.tmp")

    let entries = [
      InternalEntry(key: Data("a".utf8), version: VersionedValue(sequence: 3, value: nil)),
      InternalEntry(key: Data("a".utf8), version: VersionedValue(sequence: 1, value: Data("old".utf8))),
      InternalEntry(key: Data("b".utf8), version: VersionedValue(sequence: 2, value: Data())),
      InternalEntry(key: Data("z".utf8), version: VersionedValue(sequence: 4, value: Data("last".utf8))),
    ]
    let metadata = try SSTableBuilder.build(
      entries: entries,
      fileNumber: 7,
      at: url,
      durability: .buffered
    )
    let table = try SSTableReader.open(at: url, metadata: metadata)

    #expect(try table.lookup(Data("a".utf8), at: 2) == .value(Data("old".utf8), sequence: 1))
    #expect(try table.lookup(Data("a".utf8), at: 3) == .deleted(sequence: 3))
    #expect(try table.lookup(Data("b".utf8), at: 4) == .value(Data(), sequence: 2))
    #expect(try table.lookup(Data("missing".utf8), at: 4) == .notFound)
    #expect(
      try table.internalEntries(from: Data("b".utf8), to: nil).map(\.key)
        == [Data("b".utf8), Data("z".utf8)]
    )
  }

  @Test("Multiple blocks remain bytewise ordered")
  func multipleBlocks() throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "000009.sst.tmp")
    let entries = (0..<2_000).map { index in
      InternalEntry(
        key: Data(String(format: "key-%05d", index).utf8),
        version: VersionedValue(
          sequence: UInt64(index + 1),
          value: Data(repeating: UInt8(truncatingIfNeeded: index), count: 64)
        )
      )
    }
    let metadata = try SSTableBuilder.build(
      entries: entries,
      fileNumber: 9,
      at: url,
      durability: .buffered
    )
    let table = try SSTableReader.open(at: url, metadata: metadata)

    #expect(table.handles.count > 1)
    #expect(try table.lookup(Data("key-01234".utf8), at: .max) != .notFound)
    #expect(try table.internalEntries(from: nil, to: nil).count == entries.count)
  }

  @Test("Point lookup keeps entry and restart metadata boundaries intact")
  func pointLookupCorruptionBoundaries() {
    let validEntry = encodedEntry(
      key: Data("key".utf8),
      sequence: 1,
      kind: 1,
      declaredValueByteCount: 1,
      value: Data([0x2a])
    )

    expectPointLookupCorruption(
      dataBlock(entries: Data([0, 0]), restartOffsets: [0]),
      messageContaining: "entry header"
    )
    expectPointLookupCorruption(
      dataBlock(entries: validEntry, restartOffsets: [0, 0]),
      messageContaining: "restart offset is invalid"
    )
    expectPointLookupCorruption(
      dataBlock(entries: validEntry, restartOffsets: [1]),
      messageContaining: "does not restart at byte zero"
    )
    expectPointLookupCorruption(
      dataBlock(
        entries: encodedEntry(
          key: Data("key".utf8),
          sequence: 1,
          kind: 1,
          declaredValueByteCount: 2,
          value: Data()
        ),
        restartOffsets: [0]
      ),
      messageContaining: "entry header"
    )
    expectPointLookupCorruption(
      dataBlock(
        entries: encodedEntry(
          key: Data("key".utf8),
          sequence: 1,
          kind: 0,
          declaredValueByteCount: 1,
          value: Data([0x2a])
        ),
        restartOffsets: [0]
      ),
      messageContaining: "tombstone has a value payload"
    )
    expectPointLookupCorruption(
      dataBlock(
        entries: encodedEntry(
          key: Data("key".utf8),
          sequence: 1,
          kind: 2,
          declaredValueByteCount: 0,
          value: Data()
        ),
        restartOffsets: [0]
      ),
      messageContaining: "unknown value kind"
    )
  }

  private func encodedEntry(
    key: Data,
    sequence: UInt64,
    kind: UInt8,
    declaredValueByteCount: UInt64,
    value: Data
  ) -> Data {
    var writer = BinaryWriter()
    writer.appendVarint(0)
    writer.appendVarint(UInt64(key.count))
    writer.appendFixed64(sequence)
    writer.append(byte: kind)
    writer.appendVarint(declaredValueByteCount)
    writer.append(key)
    writer.append(value)
    return writer.data
  }

  private func dataBlock(entries: Data, restartOffsets: [UInt32]) -> Data {
    var writer = BinaryWriter()
    writer.append(entries)
    for offset in restartOffsets { writer.appendFixed32(offset) }
    writer.appendFixed32(UInt32(restartOffsets.count))
    return writer.data
  }

  private func expectPointLookupCorruption(
    _ dataBlock: Data,
    messageContaining expectedMessage: String
  ) {
    do {
      _ = try SSTableReader.lookup(
        Data("key".utf8),
        at: .max,
        inDataBlock: dataBlock
      )
      Issue.record("Expected malformed point-lookup data to be rejected.")
    } catch DatabaseError.corruption(let message) {
      #expect(message.contains(expectedMessage))
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
  }
}
