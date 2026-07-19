import Foundation
import os
import Testing
@testable import KeyValueStore

@Suite("Mobile maintenance control")
struct MaintenanceTests {
  @Test("A bounded compaction aborts atomically and a later attempt restarts")
  func boundedCompactionCanRestart() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let options = DatabaseOptions(
      durability: .buffered,
      memtableByteLimit: 8 * 1_024 * 1_024,
      maximumTableCountBeforeCompaction: 10
    )
    var database: Database? = try Database.open(at: directory, options: options)
    let key = Data("versioned".utf8)
    let otherKey = Data("other".utf8)
    let foregroundKey = Data("foreground".utf8)

    try database?.put(Data("old".utf8), forKey: key)
    try database?.flush()
    let snapshot = try database!.makeSnapshot()
    var batch = WriteBatch()
    batch.put(Data("new".utf8), forKey: key)
    batch.put(Data("other-value".utf8), forKey: otherKey)
    try database?.write(batch)
    try database?.flush()

    let manifestBeforeAttempt = try StoreManifest.read(
      from: directory.appending(path: "MANIFEST")
    )
    #expect(database?.metrics.tableCount == 2)

    let interrupted = try database?.compact(
      budget: CompactionBudget(maximumInputByteCount: 1)
    )
    #expect(interrupted == .interrupted)
    #expect(database?.compactionStatus == .idle)
    #expect(database?.metrics.tableCount == 2)
    #expect(
      try StoreManifest.read(from: directory.appending(path: "MANIFEST"))
        == manifestBeforeAttempt
    )
    #expect(try database?.value(forKey: key) == Data("new".utf8))
    #expect(try database?.value(forKey: key, snapshot: snapshot) == Data("old".utf8))
    #expect(try database?.value(forKey: otherKey) == Data("other-value".utf8))
    #expect(try temporaryCompactionFiles(in: directory).isEmpty)

    // Foreground WAL and memtable writes remain independent from the aborted
    // output and are visible while the original table version stays published.
    try database?.put(Data("accepted".utf8), forKey: foregroundKey)
    #expect(try database?.value(forKey: foregroundKey) == Data("accepted".utf8))

    let completed = try database?.compact()
    #expect(completed == .completed)
    #expect(database?.metrics.tableCount == 1)
    #expect(try database?.value(forKey: key) == Data("new".utf8))
    #expect(try database?.value(forKey: key, snapshot: snapshot) == Data("old".utf8))
    #expect(try database?.value(forKey: foregroundKey) == Data("accepted".utf8))

    try database?.close()
    database = nil
    let reopened = try Database.open(at: directory, options: options)
    #expect(try reopened.value(forKey: key) == Data("new".utf8))
    #expect(try reopened.value(forKey: foregroundKey) == Data("accepted".utf8))
  }

  @Test("Compaction interruption state is scoped to one attempt")
  func interruptionStateIsNotSticky() {
    let control = CompactionControl()
    #expect(control.status == .idle)
    #expect(!control.requestInterruption())

    let first = control.begin()
    #expect(control.status == .running)
    #expect(control.requestInterruption())
    #expect(control.status == .interruptionRequested)
    #expect(control.shouldInterrupt(first))
    control.end(first)
    #expect(control.status == .idle)

    let second = control.begin()
    #expect(control.status == .running)
    #expect(!control.shouldInterrupt(second))
    control.end(second)
  }

  @Test("A zero-duration budget interrupts before publication")
  func durationBudget() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = try Database.open(
      at: directory,
      options: DatabaseOptions(
        durability: .buffered,
        memtableByteLimit: 8 * 1_024 * 1_024,
        maximumTableCountBeforeCompaction: 10
      )
    )

    try database.put(Data("one".utf8), forKey: Data("a".utf8))
    try database.flush()
    try database.put(Data("two".utf8), forKey: Data("b".utf8))
    try database.flush()

    let result = try database.compact(
      budget: CompactionBudget(maximumDuration: .zero)
    )
    #expect(result == .interrupted)
    #expect(database.metrics.tableCount == 2)
    #expect(try database.scan().map(\.key) == [Data("a".utf8), Data("b".utf8)])
    #expect(try temporaryCompactionFiles(in: directory).isEmpty)
  }

  @Test("An external interruption aborts an active compaction")
  func externalInterruption() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = try Database.open(
      at: directory,
      options: DatabaseOptions(
        durability: .buffered,
        memtableByteLimit: 16 * 1_024 * 1_024,
        maximumBatchByteCount: 16 * 1_024 * 1_024,
        maximumTableCountBeforeCompaction: 10
      )
    )
    try writeLargeTable(to: database, generation: 1)
    try writeLargeTable(to: database, generation: 2)

    let outcome = OSAllocatedUnfairLock<CompactionResult?>(initialState: nil)
    let finished = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .utility).async {
      defer { finished.signal() }
      let result = try? database.compact()
      outcome.withLock { $0 = result }
    }

    let clock = ContinuousClock()
    let statusDeadline = clock.now.advanced(by: .seconds(5))
    while database.compactionStatus == .idle, clock.now < statusDeadline {
      Thread.sleep(forTimeInterval: 0.000_1)
    }
    #expect(database.compactionStatus != .idle)
    #expect(database.requestCompactionInterruption())
    #expect(finished.wait(timeout: .now() + 10) == .success)
    #expect(outcome.withLock { $0 } == .interrupted)
    #expect(database.compactionStatus == .idle)
    #expect(database.metrics.tableCount == 2)
    #expect(try temporaryCompactionFiles(in: directory).isEmpty)
  }

  private func writeLargeTable(
    to database: Database,
    generation: UInt8
  ) throws {
    var batch = WriteBatch()
    for index in 0..<10_000 {
      batch.put(
        Data(repeating: generation, count: 512),
        forKey: Data(String(format: "key-%05d", index).utf8)
      )
    }
    try database.write(batch)
    try database.flush()
  }

  private func temporaryCompactionFiles(in directory: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: nil
    ).filter { $0.lastPathComponent.hasSuffix(".compact.tmp") }
  }

  private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }
}
