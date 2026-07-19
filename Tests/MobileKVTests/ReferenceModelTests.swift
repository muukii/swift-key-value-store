import Foundation
import Testing
@testable import KeyValueStore

@Suite("Reference-model and corruption checks")
struct ReferenceModelTests {
  @Test("Random mutations, snapshots, flushes, compactions, and reopens match a reference map")
  func randomizedStateMachine() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let options = DatabaseOptions(
      durability: .buffered,
      maximumTableCountBeforeCompaction: 12
    )
    let keys = (0..<64).map { Data(String(format: "key-%03d", $0).utf8) }
    var generator = TestGenerator(state: 0x5eed_cafe)
    var expected: [Data: Data] = [:]
    var snapshot: Snapshot?
    var snapshotExpected: [Data: Data]?
    var database: Database? = try Database.open(at: directory, options: options)

    for step in 0..<1_000 {
      let choice = generator.next() % 100
      let key = keys[Int(generator.next() % UInt64(keys.count))]

      switch choice {
      case 0..<45:
        let value = encodedValue(step: step, salt: generator.next())
        try database!.put(value, forKey: key)
        expected[key] = value

      case 45..<60:
        try database!.delete(key)
        expected.removeValue(forKey: key)

      case 60..<75:
        #expect(try database!.value(forKey: key) == expected[key])

      case 75..<82:
        try database!.flush()

      case 82..<87:
        _ = try database!.compact()

      case 87..<92:
        snapshot = try database!.makeSnapshot()
        snapshotExpected = expected

      case 92..<96:
        if let snapshot, let snapshotExpected {
          #expect(try database!.value(forKey: key, snapshot: snapshot) == snapshotExpected[key])
        }

      default:
        snapshot = nil
        snapshotExpected = nil
        try database!.close()
        database = try Database.open(at: directory, options: options)
      }

      if step.isMultiple(of: 37) {
        try expectContents(of: database!, equal: expected)
      }
    }

    snapshot = nil
    snapshotExpected = nil
    try database!.flush()
    _ = try database!.compact()
    try expectContents(of: database!, equal: expected)
    try database!.close()
    database = try Database.open(at: directory, options: options)
    try expectContents(of: database!, equal: expected)
    try database!.close()
  }

  @Test("An SST payload bit flip is detected before a value is returned")
  func sstCorruptionIsDetected() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let key = Data("checksum-key".utf8)
    var database: Database? = try Database.open(
      at: directory,
      options: DatabaseOptions(durability: .buffered)
    )
    try database!.put(Data(repeating: 0x5a, count: 256), forKey: key)
    try database!.flush()
    try database!.close()
    database = nil

    let tableURL = try #require(
      FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .first { $0.pathExtension == "sst" }
    )
    var bytes = try Data(contentsOf: tableURL)
    #expect(bytes.count > SSTableBuilder.headerByteCount + 1)
    bytes[SSTableBuilder.headerByteCount + 1] ^= 0x80
    try bytes.write(to: tableURL)

    let reopened = try Database.open(
      at: directory,
      options: DatabaseOptions(durability: .buffered)
    )
    #expect(throws: DatabaseError.self) {
      _ = try reopened.value(forKey: key)
    }
  }

  @Test("Memory-mapped reads survive cache release and reopen")
  func memoryMappedReads() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let options = DatabaseOptions(
      durability: .buffered,
      sstableReadMode: .memoryMapped
    )
    let key = Data("mapped-key".utf8)
    let value = Data(repeating: 0xa5, count: 4_096)
    var database: Database? = try Database.open(at: directory, options: options)
    try database!.put(value, forKey: key)
    try database!.flush()

    #expect(try database!.value(forKey: key) == value)
    database!.releaseCachedBlocks()
    #expect(try database!.value(forKey: key) == value)
    try database!.close()
    database = nil

    let reopened = try Database.open(at: directory, options: options)
    #expect(try reopened.value(forKey: key) == value)
  }

  @Test("Bytewise comparison handles prefixes and unsigned bytes")
  func specializedKeyComparison() {
    let prefix = Data([0x10])
    let longer = Data([0x10, 0x00])
    let highByte = Data([0x80])

    #expect(BytewiseKey.compare(prefix, longer) < 0)
    #expect(BytewiseKey.compare(longer, prefix) > 0)
    #expect(BytewiseKey.compare(highByte, Data([0x7f])) > 0)
    #expect(BytewiseKey.compare(longer, longer) == 0)
    #expect(BytewiseKey.prefix(Data([1, 2, 3, 4, 5, 6, 7, 8])) == 0x0102_0304_0506_0708)
  }

  @Test("Rebuildable stores are excluded from backup")
  func rebuildableStorageProfile() throws {
    let directory = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = try Database.open(
      at: directory,
      options: DatabaseOptions(
        durability: .buffered,
        storageProfile: .rebuildableCache
      )
    )
    try database.close()

    let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
    #expect(values.isExcludedFromBackup == true)
  }

  private func expectContents(
    of database: Database,
    equal expected: [Data: Data]
  ) throws {
    let actual = try database.scan()
    let expectedEntries = expected.sorted {
      BytewiseKey.precedes($0.key, $1.key)
    }
    #expect(actual.map(\.key) == expectedEntries.map(\.key))
    #expect(actual.map(\.value) == expectedEntries.map(\.value))
  }

  private func encodedValue(step: Int, salt: UInt64) -> Data {
    var step = UInt64(step).littleEndian
    var salt = salt.littleEndian
    var result = Data(capacity: 16)
    withUnsafeBytes(of: &step) { result.append(contentsOf: $0) }
    withUnsafeBytes(of: &salt) { result.append(contentsOf: $0) }
    return result
  }

  private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }
}

private struct TestGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9e37_79b9_7f4a_7c15
    var value = state
    value = (value ^ (value >> 30)) &* 0xbf58_476d_1ce4_e5b9
    value = (value ^ (value >> 27)) &* 0x94d0_49bb_1331_11eb
    return value ^ (value >> 31)
  }
}
