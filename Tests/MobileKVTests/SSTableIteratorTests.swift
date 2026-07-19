import Foundation
import Testing
@testable import KeyValueStore

@Suite("SST iterators")
struct SSTableIteratorTests {
  @Test("A k-way merge preserves user-key and descending-sequence order")
  func mergeOrder() throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let tableA = try makeTable(
      entries: [entry("a", 3), entry("c", 1)],
      fileNumber: 1,
      directory: directory
    )
    let tableB = try makeTable(
      entries: [entry("a", 2), entry("b", 4)],
      fileNumber: 2,
      directory: directory
    )
    var iterator = try MergingInternalIterator(tables: [tableA, tableB])
    var values: [(String, UInt64)] = []
    while let next = try iterator.next() {
      values.append((String(decoding: next.key, as: UTF8.self), next.version.sequence))
    }

    #expect(values.map(\.0) == ["a", "a", "b", "c"])
    #expect(values.map(\.1) == [3, 2, 4, 1])
  }

  private func entry(_ key: String, _ sequence: UInt64) -> InternalEntry {
    InternalEntry(
      key: Data(key.utf8),
      version: VersionedValue(sequence: sequence, value: Data(key.utf8))
    )
  }

  private func makeTable(
    entries: [InternalEntry],
    fileNumber: UInt64,
    directory: URL
  ) throws -> SSTableReader {
    let url = directory.appending(path: "\(fileNumber).sst")
    let metadata = try SSTableBuilder.build(
      entries: entries,
      fileNumber: fileNumber,
      at: url,
      durability: .buffered
    )
    return try SSTableReader.open(at: url, metadata: metadata)
  }
}
