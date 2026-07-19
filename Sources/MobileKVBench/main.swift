import Darwin
import Foundation
import KeyValueStore

private enum BenchmarkError: Error, CustomStringConvertible {
  case usage(String)
  case invalidArgument(String)
  case existingDatabase(String)

  var description: String {
    switch self {
    case .usage(let message), .invalidArgument(let message), .existingDatabase(let message):
      message
    }
  }
}

private enum Workload: String {
  case fillseq
  case fillrandom
  case readrandom
  case overwrite
  case mixed
}

private enum MaintenancePolicy: String {
  case close
  case flush
  case compact
}

private struct Configuration {
  var path: String?
  var workload: Workload = .fillseq
  var entries = 100_000
  var valueSize = 1_024
  var batchSize = 100
  var seed: UInt64 = 0x5eed
  var durability: Durability = .buffered
  var durabilityName = "buffered"
  var readMode: SSTableReadMode = .buffered
  var readModeName = "buffered"
  var maintenancePolicy: MaintenancePolicy = .close
  var reset = false

  static func parse(_ arguments: [String]) throws -> Configuration {
    var configuration = Configuration()
    var index = 1
    while index < arguments.count {
      let argument = arguments[index]
      if argument == "--reset" {
        configuration.reset = true
        index += 1
        continue
      }
      guard index + 1 < arguments.count else {
        throw BenchmarkError.usage("Missing value for \(argument).\n\(usage)")
      }
      let value = arguments[index + 1]
      switch argument {
      case "--path":
        configuration.path = value
      case "--workload":
        guard let workload = Workload(rawValue: value) else {
          throw BenchmarkError.invalidArgument("Unknown workload: \(value)")
        }
        configuration.workload = workload
      case "--entries":
        configuration.entries = try positiveInteger(value, name: argument)
      case "--value-size":
        configuration.valueSize = try positiveInteger(value, name: argument)
      case "--batch-size":
        configuration.batchSize = try positiveInteger(value, name: argument)
      case "--seed":
        guard let seed = UInt64(value) else {
          throw BenchmarkError.invalidArgument("Invalid seed: \(value)")
        }
        configuration.seed = seed
      case "--durability":
        switch value {
        case "buffered": configuration.durability = .buffered
        case "strict": configuration.durability = .strict
        default:
          throw BenchmarkError.invalidArgument("Durability must be buffered or strict.")
        }
        configuration.durabilityName = value
      case "--read-mode":
        switch value {
        case "buffered": configuration.readMode = .buffered
        case "mmap": configuration.readMode = .memoryMapped
        default:
          throw BenchmarkError.invalidArgument("Read mode must be buffered or mmap.")
        }
        configuration.readModeName = value
      case "--maintenance":
        guard let policy = MaintenancePolicy(rawValue: value) else {
          throw BenchmarkError.invalidArgument("Maintenance must be close, flush, or compact.")
        }
        configuration.maintenancePolicy = policy
      default:
        throw BenchmarkError.usage("Unknown argument: \(argument)\n\(usage)")
      }
      index += 2
    }
    guard configuration.path != nil else {
      throw BenchmarkError.usage("--path is required.\n\(usage)")
    }
    return configuration
  }

  static let usage = """
    Usage: mobilekv-bench --path PATH [options]
      --workload fillseq|fillrandom|readrandom|overwrite|mixed
      --entries N --value-size N --batch-size N --seed N
      --durability buffered|strict --read-mode buffered|mmap
      --maintenance close|flush|compact [--reset]
    """

  private static func positiveInteger(_ value: String, name: String) throws -> Int {
    guard let integer = Int(value), integer > 0 else {
      throw BenchmarkError.invalidArgument("\(name) must be a positive integer.")
    }
    return integer
  }
}

private struct BenchmarkResult: Encodable {
  let engine: String
  let workload: String
  let entries: Int
  let operations: Int
  let valueSize: Int
  let batchSize: Int
  let seed: UInt64
  let durability: String
  let readMode: String
  let maintenancePolicy: String
  let latencyScope: String
  let openNanoseconds: UInt64
  let engineNanoseconds: UInt64
  let operationNanoseconds: UInt64
  let maintenanceNanoseconds: UInt64
  let closeNanoseconds: UInt64
  let totalNanoseconds: UInt64
  let operationsPerSecond: Double
  let endToEndOperationsPerSecond: Double
  let stableOperationsPerSecond: Double
  let p50Nanoseconds: UInt64
  let p95Nanoseconds: UInt64
  let p99Nanoseconds: UInt64
  let maximumNanoseconds: UInt64
  let checksum: UInt64
  let peakResidentBytes: UInt64
  let databaseLogicalBytes: UInt64
  let databaseAllocatedBytes: UInt64
  let tableCount: Int
  let tableBytes: UInt64
  let cacheBytes: Int
  let cacheHits: UInt64
  let cacheMisses: UInt64
}

private struct SplitMix64 {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9e37_79b9_7f4a_7c15
    var value = state
    value = (value ^ (value >> 30)) &* 0xbf58_476d_1ce4_e5b9
    value = (value ^ (value >> 27)) &* 0x94d0_49bb_1331_11eb
    return value ^ (value >> 31)
  }
}

private struct LatencyRecorder {
  private(set) var samples: [UInt64] = []
  private(set) var measuredNanoseconds: UInt64 = 0

  mutating func record(totalNanoseconds: UInt64) {
    measuredNanoseconds &+= totalNanoseconds
    samples.append(totalNanoseconds)
  }

  func percentile(_ percentile: Double) -> UInt64 {
    guard !samples.isEmpty else { return 0 }
    let sorted = samples.sorted()
    let position = Int((Double(sorted.count - 1) * percentile).rounded(.up))
    return sorted[min(position, sorted.count - 1)]
  }

  var maximum: UInt64 { samples.max() ?? 0 }
}

private func clockNanoseconds() -> UInt64 {
  clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
}

private func key(index: Int, seed: UInt64) -> Data {
  var indexBytes = UInt64(index).bigEndian
  var seedBytes = seed.littleEndian
  var data = Data(capacity: 16)
  withUnsafeBytes(of: &indexBytes) { data.append(contentsOf: $0) }
  withUnsafeBytes(of: &seedBytes) { data.append(contentsOf: $0) }
  return data
}

private func value(size: Int, seed: UInt64) -> Data {
  var generator = SplitMix64(state: seed)
  var output = Data(capacity: size)
  while output.count < size {
    var word = generator.next().littleEndian
    withUnsafeBytes(of: &word) { bytes in
      output.append(contentsOf: bytes.prefix(size - output.count))
    }
  }
  return output
}

private func shuffledIndices(count: Int, seed: UInt64) -> [Int] {
  var indices = Array(0..<count)
  guard count > 1 else { return indices }
  var generator = SplitMix64(state: seed)
  for upperBound in stride(from: count - 1, through: 1, by: -1) {
    let selected = Int(generator.next() % UInt64(upperBound + 1))
    indices.swapAt(upperBound, selected)
  }
  return indices
}

private func randomIndices(count: Int, keyCount: Int, seed: UInt64) -> [Int] {
  var generator = SplitMix64(state: seed)
  return (0..<count).map { _ in
    Int(generator.next() % UInt64(keyCount))
  }
}

private func directorySize(_ directory: URL) -> (logical: UInt64, allocated: UInt64) {
  let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey]
  guard let enumerator = FileManager.default.enumerator(
    at: directory,
    includingPropertiesForKeys: keys,
    options: [.skipsHiddenFiles]
  ) else { return (0, 0) }

  var logical: UInt64 = 0
  var allocated: UInt64 = 0
  for case let url as URL in enumerator {
    guard let values = try? url.resourceValues(forKeys: Set(keys)),
          values.isRegularFile == true else { continue }
    logical += UInt64(values.fileSize ?? 0)
    allocated += UInt64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
  }
  return (logical, allocated)
}

private func peakResidentByteCount() -> UInt64 {
  var usage = rusage()
  guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
  return UInt64(usage.ru_maxrss)
}

private func run(_ configuration: Configuration) throws -> BenchmarkResult {
  let databaseURL = URL(fileURLWithPath: configuration.path!, isDirectory: true)
    .standardizedFileURL
  guard databaseURL.path != "/" else {
    throw BenchmarkError.invalidArgument("The filesystem root cannot be used as a benchmark path.")
  }
  if configuration.reset, FileManager.default.fileExists(atPath: databaseURL.path) {
    try FileManager.default.removeItem(at: databaseURL)
  }
  if !configuration.reset,
     configuration.workload == .fillseq || configuration.workload == .fillrandom,
     FileManager.default.fileExists(atPath: databaseURL.appending(path: "MANIFEST").path) {
    throw BenchmarkError.existingDatabase("Fill workloads require an empty path or --reset.")
  }

  let keys = (0..<configuration.entries).map {
    key(index: $0, seed: configuration.seed)
  }
  let values = (0..<4).map {
    value(size: configuration.valueSize, seed: configuration.seed ^ UInt64($0))
  }
  let randomOrder = shuffledIndices(count: configuration.entries, seed: configuration.seed)
  let randomReadOrder = randomIndices(
    count: configuration.entries,
    keyCount: configuration.entries,
    seed: configuration.seed
  )

  let openStart = clockNanoseconds()
  let database = try Database.open(
    at: databaseURL,
    options: DatabaseOptions(
      durability: configuration.durability,
      memtableByteLimit: 4 * 1_024 * 1_024,
      blockCacheByteLimit: 8 * 1_024 * 1_024,
      sstableReadMode: configuration.readMode
    )
  )
  let openNanoseconds = clockNanoseconds() - openStart
  var latencies = LatencyRecorder()
  var checksum: UInt64 = 0
  var operationCount = 0
  let operationStart = clockNanoseconds()

  switch configuration.workload {
  case .fillseq, .fillrandom, .overwrite:
    let order: [Int]
    switch configuration.workload {
    case .fillseq: order = Array(0..<configuration.entries)
    case .fillrandom: order = randomOrder
    case .overwrite: order = randomReadOrder
    default: preconditionFailure("Unexpected write workload")
    }
    for batchStart in stride(from: 0, to: order.count, by: configuration.batchSize) {
      let batchEnd = min(batchStart + configuration.batchSize, order.count)
      var batch = WriteBatch()
      for position in batchStart..<batchEnd {
        let index = order[position]
        let valueVariant = configuration.workload == .overwrite
          ? position & 3
          : index & 3
        batch.put(values[valueVariant], forKey: keys[index])
        checksum &+= UInt64(index) &* 0x9e37_79b9
      }
      let start = clockNanoseconds()
      try database.write(batch)
      latencies.record(totalNanoseconds: clockNanoseconds() - start)
      operationCount += batchEnd - batchStart
    }

  case .readrandom:
    for index in randomReadOrder {
      let start = clockNanoseconds()
      let storedValue = try database.value(forKey: keys[index])
      latencies.record(totalNanoseconds: clockNanoseconds() - start)
      guard storedValue == values[index & 3] else {
        throw BenchmarkError.invalidArgument("Read validation failed for key index \(index).")
      }
      checksum &+= UInt64(storedValue?.count ?? 0) ^ UInt64(index)
      operationCount += 1
    }

  case .mixed:
    var generator = SplitMix64(state: configuration.seed)
    for step in 0..<configuration.entries {
      let choice = generator.next() % 10
      let index = Int(generator.next() % UInt64(configuration.entries))
      let start = clockNanoseconds()
      switch choice {
      case 0:
        try database.delete(keys[index])
      case 1, 2:
        try database.put(values[step & 3], forKey: keys[index])
      default:
        let storedValue = try database.value(forKey: keys[index])
        checksum &+= UInt64(storedValue?.count ?? 0) ^ UInt64(index)
      }
      latencies.record(totalNanoseconds: clockNanoseconds() - start)
      operationCount += 1
    }
  }

  let operationNanoseconds = clockNanoseconds() - operationStart
  let maintenanceStart = clockNanoseconds()
  if configuration.workload != .readrandom,
     configuration.maintenancePolicy != .close {
    try database.flush()
    if configuration.maintenancePolicy == .compact {
      _ = try database.compact()
    }
  }
  let maintenanceNanoseconds = clockNanoseconds() - maintenanceStart
  let closeStart = clockNanoseconds()
  try database.close()
  let closeNanoseconds = clockNanoseconds() - closeStart
  let metrics = database.metrics
  let totalNanoseconds = openNanoseconds + operationNanoseconds
    + maintenanceNanoseconds + closeNanoseconds
  let size = directorySize(databaseURL)

  return BenchmarkResult(
    engine: "MobileKV",
    workload: configuration.workload.rawValue,
    entries: configuration.entries,
    operations: operationCount,
    valueSize: configuration.valueSize,
    batchSize: configuration.batchSize,
    seed: configuration.seed,
    durability: configuration.durabilityName,
    readMode: configuration.readModeName,
    maintenancePolicy: configuration.maintenancePolicy.rawValue,
    latencyScope: "batch",
    openNanoseconds: openNanoseconds,
    engineNanoseconds: latencies.measuredNanoseconds,
    operationNanoseconds: operationNanoseconds,
    maintenanceNanoseconds: maintenanceNanoseconds,
    closeNanoseconds: closeNanoseconds,
    totalNanoseconds: totalNanoseconds,
    operationsPerSecond: Double(operationCount)
      / (Double(latencies.measuredNanoseconds) / 1_000_000_000),
    endToEndOperationsPerSecond: Double(operationCount)
      / (Double(operationNanoseconds) / 1_000_000_000),
    stableOperationsPerSecond: Double(operationCount)
      / (Double(totalNanoseconds) / 1_000_000_000),
    p50Nanoseconds: latencies.percentile(0.50),
    p95Nanoseconds: latencies.percentile(0.95),
    p99Nanoseconds: latencies.percentile(0.99),
    maximumNanoseconds: latencies.maximum,
    checksum: checksum,
    peakResidentBytes: peakResidentByteCount(),
    databaseLogicalBytes: size.logical,
    databaseAllocatedBytes: size.allocated,
    tableCount: metrics.tableCount,
    tableBytes: metrics.tableByteCount,
    cacheBytes: metrics.blockCacheByteCount,
    cacheHits: metrics.blockCacheHits,
    cacheMisses: metrics.blockCacheMisses
  )
}

do {
  let configuration = try Configuration.parse(CommandLine.arguments)
  let result = try run(configuration)
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.sortedKeys]
  let data = try encoder.encode(result)
  FileHandle.standardOutput.write(data)
  FileHandle.standardOutput.write(Data([0x0a]))
} catch {
  FileHandle.standardError.write(Data("error: \(error)\n".utf8))
  exit(1)
}
