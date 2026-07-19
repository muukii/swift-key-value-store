import Foundation
import Testing
@testable import KeyValueStore

@Suite("Streaming sorted string table")
struct SSTableStreamWriterTests {
  @Test("Streaming output is byte-compatible with the existing SST builder")
  func formatCompatibility() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let builderURL = directory.appending(path: "builder.sst.tmp")
    let streamURL = directory.appending(path: "stream.sst.tmp")
    let entries = makeEntries(count: 2_000)

    let builderMetadata = try SSTableBuilder.build(
      entries: entries,
      fileNumber: 41,
      at: builderURL,
      durability: .buffered
    )
    let writer = try SSTableStreamWriter(
      fileNumber: 41,
      at: streamURL,
      durability: .buffered
    )
    for entry in entries { try writer.append(entry) }
    let finishedMetadata = try writer.finish()
    let streamMetadata = try #require(finishedMetadata)

    #expect(streamMetadata == builderMetadata)
    #expect(try Data(contentsOf: streamURL) == Data(contentsOf: builderURL))
  }

  @Test("A user key and all of its versions stay in one data block")
  func userKeyDoesNotCrossBlockBoundary() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "large-key-group.sst.tmp")
    let repeatedKey = Data("middle".utf8)

    var entries = [
      InternalEntry(
        key: Data("first".utf8),
        version: VersionedValue(sequence: 1, value: Data("first".utf8))
      ),
    ]
    entries.append(contentsOf: (1...128).reversed().map { sequence in
      InternalEntry(
        key: repeatedKey,
        version: VersionedValue(
          sequence: UInt64(sequence),
          value: Data(repeating: UInt8(truncatingIfNeeded: sequence), count: 256)
        )
      )
    })
    entries.append(InternalEntry(
      key: Data("z-last".utf8),
      version: VersionedValue(sequence: 200, value: Data("last".utf8))
    ))

    let writer = try SSTableStreamWriter(
      fileNumber: 42,
      at: url,
      durability: .buffered
    )
    for entry in entries { try writer.append(entry) }
    let finishedMetadata = try writer.finish()
    let metadata = try #require(finishedMetadata)
    let table = try SSTableReader.open(at: url, metadata: metadata)

    var containingBlockCount = 0
    var repeatedVersionCount = 0
    for handle in table.handles {
      let blockEntries = try table.readBlock(handle)
      let count = blockEntries.lazy.filter { $0.key == repeatedKey }.count
      if count > 0 { containingBlockCount += 1 }
      repeatedVersionCount += count
    }

    #expect(table.handles.count >= 3)
    #expect(containingBlockCount == 1)
    #expect(repeatedVersionCount == 128)
  }

  @Test("An empty writer removes its temporary file")
  func emptyWriter() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "empty.sst.tmp")
    let writer = try SSTableStreamWriter(
      fileNumber: 43,
      at: url,
      durability: .buffered
    )

    #expect(try writer.finish() == nil)
    #expect(!FileManager.default.fileExists(atPath: url.path))
  }

  @Test("Out-of-order user keys fail and remove the temporary file")
  func rejectsOutOfOrderKeys() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "unordered.sst.tmp")
    let writer = try SSTableStreamWriter(
      fileNumber: 44,
      at: url,
      durability: .buffered
    )
    try writer.append(InternalEntry(
      key: Data("z".utf8),
      version: VersionedValue(sequence: 1, value: Data())
    ))

    do {
      try writer.append(InternalEntry(
        key: Data("a".utf8),
        version: VersionedValue(sequence: 2, value: Data())
      ))
      Issue.record("Expected bytewise order validation to fail.")
    } catch DatabaseError.corruption(let message) {
      #expect(message.contains("bytewise ascending"))
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
    #expect(!FileManager.default.fileExists(atPath: url.path))
  }

  @Test("Duplicate internal sequence order is rejected")
  func rejectsDuplicateSequence() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "duplicate.sst.tmp")
    let writer = try SSTableStreamWriter(
      fileNumber: 45,
      at: url,
      durability: .buffered
    )
    let key = Data("same-key".utf8)
    try writer.append(InternalEntry(
      key: key,
      version: VersionedValue(sequence: 7, value: Data("first".utf8))
    ))

    do {
      try writer.append(InternalEntry(
        key: key,
        version: VersionedValue(sequence: 7, value: Data("duplicate".utf8))
      ))
      Issue.record("Expected duplicate internal ordering to fail.")
    } catch DatabaseError.corruption(let message) {
      #expect(message.contains("strictly descending"))
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
    #expect(!FileManager.default.fileExists(atPath: url.path))
  }

  private func makeEntries(count: Int) -> [InternalEntry] {
    (0..<count).flatMap { index in
      let key = Data(String(format: "key-%05d", index).utf8)
      return [
        InternalEntry(
          key: key,
          version: VersionedValue(
            sequence: UInt64(index * 2 + 2),
            value: Data(repeating: UInt8(truncatingIfNeeded: index), count: 48)
          )
        ),
        InternalEntry(
          key: key,
          version: VersionedValue(
            sequence: UInt64(index * 2 + 1),
            value: index.isMultiple(of: 7) ? nil : Data("old".utf8)
          )
        ),
      ]
    }
  }

  private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }
}
