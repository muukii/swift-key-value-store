import Darwin
import Foundation
import KeyValueStore

/// Cross-process probe used to verify recovery after an ungraceful exit.
///
/// `write-crash` acknowledges deterministic batches and calls `_exit` without
/// closing the database, potentially while automatic flush or compaction is in
/// progress. `verify` reopens the directory and checks every acknowledged key.
private enum CrashProbe {
  static func run(arguments: [String]) throws {
    guard arguments.count == 4,
          let count = Int(arguments[3]),
          count > 0 else {
      throw ProbeError.usage
    }
    let mode = arguments[1]
    let directory = URL(fileURLWithPath: arguments[2], isDirectory: true)
    switch mode {
    case "write-crash":
      try writeAndCrash(directory: directory, count: count)
    case "verify":
      try verify(directory: directory, count: count)
    default:
      throw ProbeError.usage
    }
  }

  private static func writeAndCrash(directory: URL, count: Int) throws -> Never {
    let database = try Database.open(at: directory, options: options)
    for start in stride(from: 0, to: count, by: 100) {
      var batch = WriteBatch()
      for index in start..<min(start + 100, count) {
        batch.put(value(for: index), forKey: key(for: index))
      }
      try database.write(batch)
    }
    FileHandle.standardOutput.write(Data("acknowledged=\(count)\n".utf8))
    _exit(86)
  }

  private static func verify(directory: URL, count: Int) throws {
    let database = try Database.open(at: directory, options: options)
    for index in 0..<count {
      guard try database.value(forKey: key(for: index)) == value(for: index) else {
        throw ProbeError.mismatch(index)
      }
    }
    try database.close()
    FileHandle.standardOutput.write(Data("{\"verified\":\(count)}\n".utf8))
  }

  private static let options = DatabaseOptions(
    durability: .buffered,
    memtableByteLimit: 256 * 1_024,
    maximumTableCountBeforeCompaction: 4
  )

  private static func key(for index: Int) -> Data {
    var encoded = UInt64(index).bigEndian
    return withUnsafeBytes(of: &encoded) { Data($0) }
  }

  private static func value(for index: Int) -> Data {
    Data(repeating: UInt8(truncatingIfNeeded: index), count: 256)
  }
}

/// Errors emitted by the crash-recovery probe rather than the storage engine.
private enum ProbeError: Error, CustomStringConvertible {
  case usage
  case mismatch(Int)

  var description: String {
    switch self {
    case .usage:
      "usage: mobilekv-crash-probe write-crash|verify DIRECTORY COUNT"
    case .mismatch(let index):
      "recovered value mismatch at key index \(index)"
    }
  }
}

do {
  try CrashProbe.run(arguments: CommandLine.arguments)
} catch {
  FileHandle.standardError.write(Data("error: \(error)\n".utf8))
  exit(1)
}
