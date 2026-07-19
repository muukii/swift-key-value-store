import Foundation
import Testing
@testable import KeyValueStore

@Suite("Database")
struct DatabaseTests {
  @Test("Writes survive close and reopen")
  func reopen() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let options = DatabaseOptions(durability: .buffered)

    var database: Database? = try Database.open(at: directory, options: options)
    try database?.put(Data("one".utf8), forKey: Data("a".utf8))
    var batch = WriteBatch()
    batch.put(Data("two".utf8), forKey: Data("b".utf8))
    batch.delete(Data("a".utf8))
    try database?.write(batch)
    try database?.close()
    database = nil

    let reopened = try Database.open(at: directory, options: options)
    #expect(try reopened.value(forKey: Data("a".utf8)) == nil)
    #expect(try reopened.value(forKey: Data("b".utf8)) == Data("two".utf8))
    #expect(try reopened.scan().map(\.key) == [Data("b".utf8)])
  }

  @Test("A snapshot retains its prior sequence boundary")
  func snapshot() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = try Database.open(
      at: directory,
      options: DatabaseOptions(durability: .buffered)
    )
    let key = Data("key".utf8)
    try database.put(Data("old".utf8), forKey: key)
    let snapshot = try database.makeSnapshot()
    try database.put(Data("new".utf8), forKey: key)

    #expect(try database.value(forKey: key) == Data("new".utf8))
    #expect(try database.value(forKey: key, snapshot: snapshot) == Data("old".utf8))
  }

  @Test("Flush publishes an SST while later WAL writes remain visible")
  func flushAndReopen() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let options = DatabaseOptions(durability: .buffered, memtableByteLimit: 8 * 1_024 * 1_024)
    var database: Database? = try Database.open(at: directory, options: options)
    let a = Data("a".utf8)
    let b = Data("b".utf8)
    try database?.put(Data("before-flush".utf8), forKey: a)
    let snapshot = try database!.makeSnapshot()
    try database?.flush()
    try database?.put(Data("after-flush".utf8), forKey: b)

    #expect(try database?.value(forKey: a) == Data("before-flush".utf8))
    #expect(try database?.value(forKey: b) == Data("after-flush".utf8))
    #expect(try database?.scan(snapshot: snapshot).map(\.key) == [a])
    try database?.close()
    database = nil

    let reopened = try Database.open(at: directory, options: options)
    #expect(try reopened.scan().map(\.key) == [a, b])
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: directory.path)
        .filter { $0.hasSuffix(".sst") }.count == 1
    )
  }

  @Test("Compaction retains snapshot versions and removes obsolete runs")
  func compactionWithSnapshot() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let options = DatabaseOptions(
      durability: .buffered,
      memtableByteLimit: 8 * 1_024 * 1_024,
      maximumTableCountBeforeCompaction: 10
    )
    var database: Database? = try Database.open(at: directory, options: options)
    let a = Data("a".utf8)
    let b = Data("b".utf8)

    try database?.put(Data("old".utf8), forKey: a)
    try database?.flush()
    let snapshot = try database!.makeSnapshot()
    var batch = WriteBatch()
    batch.put(Data("new".utf8), forKey: a)
    batch.put(Data("temporary".utf8), forKey: b)
    try database?.write(batch)
    try database?.flush()
    try database?.delete(b)
    try database?.flush()
    try database?.compact()

    #expect(try database?.value(forKey: a) == Data("new".utf8))
    #expect(try database?.value(forKey: a, snapshot: snapshot) == Data("old".utf8))
    #expect(try database?.value(forKey: b) == nil)
    #expect(try database?.value(forKey: b, snapshot: snapshot) == nil)
    try database?.close()
    database = nil

    let reopened = try Database.open(at: directory, options: options)
    #expect(try reopened.scan().map(\.key) == [a])
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: directory.path)
        .filter { $0.hasSuffix(".sst") }.count == 1
    )
  }

  @Test("A second instance cannot open the same directory")
  func exclusiveOpen() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = try Database.open(at: directory)
    #expect(throws: DatabaseError.databaseAlreadyOpen) {
      _ = try Database.open(at: directory)
    }
    try database.close()
  }

  private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }
}
