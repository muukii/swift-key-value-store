import Darwin
import Foundation
import Testing
@testable import KeyValueStore

@Suite("Write-ahead log")
struct WALTests {
  @Test("A complete atomic batch round-trips")
  func completeBatch() throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "000001.wal")

    let writer = try WALWriter.create(at: url, durability: .buffered)
    let mutations: [ValueMutation] = [
      .put(key: Data("a".utf8), value: Data("value".utf8)),
      .delete(key: Data("b".utf8)),
    ]
    _ = try writer.append(mutations: mutations, firstSequence: 41, durability: .buffered)

    let result = try WALWriter.recover(at: url, maximumByteCount: 1_024 * 1_024)
    #expect(result.records == [WALBatchRecord(firstSequence: 41, mutations: mutations)])
    #expect(result.discardedTailByteCount == 0)
  }

  @Test("Recovery ignores and can remove a torn final frame")
  func tornTail() throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "000001.wal")

    let writer = try WALWriter.create(at: url, durability: .buffered)
    let first: [ValueMutation] = [.put(key: Data("a".utf8), value: Data("one".utf8))]
    _ = try writer.append(mutations: first, firstSequence: 1, durability: .buffered)
    let validByteCount = try Data(contentsOf: url).count
    _ = try writer.append(
      mutations: [.put(key: Data("b".utf8), value: Data(repeating: 7, count: 512))],
      firstSequence: 2,
      durability: .buffered
    )

    let file = try POSIXFile.openForReadWrite(at: url)
    try file.truncate(to: validByteCount + 12)

    let result = try WALWriter.recover(at: url, maximumByteCount: 1_024 * 1_024)
    #expect(result.records == [WALBatchRecord(firstSequence: 1, mutations: first)])
    #expect(result.validByteCount == validByteCount)
    #expect(result.discardedTailByteCount == 12)

    try WALWriter.repairTornTail(at: url, validByteCount: result.validByteCount)
    #expect(try Data(contentsOf: url).count == validByteCount)
  }
}
