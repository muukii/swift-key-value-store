import Foundation
import KeyValueStore
import Observation
import os

/// Identifies an operation that can be measured by the demo.
enum DemoOperation: Sendable, Equatable {
  /// Open the database and recover its current visible state.
  case open

  /// Insert the deterministic sample dataset atomically.
  case seed

  /// Delete the demo directory and create a fresh database.
  case reset

  /// Assign one value to one key.
  case put

  /// Delete one key.
  case delete

  /// Read the configured bytewise prefix range.
  case rangeScan

  /// Publish the mutable table as an SST.
  case flush

  /// Merge the currently published SST files.
  case compact

  /// Read current resource accounting without changing engine state.
  case refreshMetrics

  /// Evict every CRC-verified raw SST block.
  case releaseCachedBlocks

  /// Request cooperative interruption of the active compaction.
  case requestCompactionInterruption

  /// Perform bounded cache maintenance for a background transition.
  case backgroundTransition

  /// Perform bounded cache maintenance after a memory warning.
  case memoryPressure

  /// Close and recover the database from the same directory.
  case closeAndReopen
}

/// A display-safe projection of one compaction attempt's outcome.
enum DemoCompactionOutcome: Sendable, Equatable {
  /// The database did not contain multiple SST files to merge.
  case noWork

  /// The replacement SST version was durably published.
  case completed

  /// The attempt discarded its temporary output at a cooperative checkpoint.
  case interrupted

  /// Creates a display outcome from the engine result.
  init(_ result: CompactionResult) {
    switch result {
    case .noWork:
      self = .noWork
    case .completed:
      self = .completed
    case .interrupted:
      self = .interrupted
    }
  }
}

/// A display-safe projection of the engine's live compaction state.
enum DemoCompactionState: Sendable, Equatable {
  /// No compaction attempt is executing.
  case idle

  /// Immutable table inputs are being merged.
  case running

  /// The running attempt has been asked to stop at its next checkpoint.
  case interruptionRequested

  /// Creates a display state from the engine's cooperative control state.
  init(_ status: CompactionStatus) {
    switch status {
    case .idle:
      self = .idle
    case .running:
      self = .running
    case .interruptionRequested:
      self = .interruptionRequested
    }
  }
}

/// A display-safe projection of one byte-oriented database entry.
struct DemoEntry: Identifiable, Sendable, Equatable {
  /// Stable identity derived from the entry's exact database key.
  let id: Data

  /// UTF-8 display text for the key.
  let key: String

  /// UTF-8 display text for the value.
  let value: String
}

/// A display-oriented snapshot of MobileKV's bounded resource accounting.
struct DemoDatabaseMetrics: Sendable, Equatable {
  /// Latest sequence committed by the database.
  let latestSequence: UInt64

  /// Approximate bytes retained by the mutable memtable.
  let mutableTableByteCount: Int

  /// Number of immutable SST files currently published.
  let tableCount: Int

  /// Total logical bytes occupied by published SST files.
  let tableByteCount: UInt64

  /// Number of WAL files required to recover the current state.
  let activeWALCount: Int

  /// Approximate bytes retained by the raw block cache.
  let blockCacheByteCount: Int

  /// Number of raw block-cache hits since the database opened.
  let blockCacheHits: UInt64

  /// Number of raw block-cache misses since the database opened.
  let blockCacheMisses: UInt64

  /// Oldest sequence retained by a live snapshot, when one exists.
  let oldestSnapshotSequence: UInt64?

  /// Cooperative state of the current compaction attempt.
  let compactionState: DemoCompactionState

  /// Fraction of cache lookups that found a raw block, or `nil` before the first lookup.
  var blockCacheHitRate: Double? {
    let requestCount = Double(blockCacheHits) + Double(blockCacheMisses)
    guard requestCount > 0 else { return nil }
    return Double(blockCacheHits) / requestCount
  }

  /// Creates a display snapshot from the engine's point-in-time metrics.
  init(_ metrics: DatabaseMetrics, compactionStatus: CompactionStatus) {
    latestSequence = metrics.latestSequence
    mutableTableByteCount = metrics.mutableTableByteCount
    tableCount = metrics.tableCount
    tableByteCount = metrics.tableByteCount
    activeWALCount = metrics.activeWALCount
    blockCacheByteCount = metrics.blockCacheByteCount
    blockCacheHits = metrics.blockCacheHits
    blockCacheMisses = metrics.blockCacheMisses
    oldestSnapshotSequence = metrics.oldestSnapshotSequence
    compactionState = DemoCompactionState(compactionStatus)
  }
}

/// Owns observable UI state while delegating synchronous storage work off the main actor.
@MainActor
@Observable
final class DemoModel {
  var keyText = "demo/custom"
  var valueText = "Hello from MobileKV"
  var scanPrefix = "demo/"

  private(set) var entries: [DemoEntry] = []
  private(set) var isDatabaseOpen = false
  private(set) var isBusy = false
  private(set) var activeOperation: DemoOperation?
  private(set) var lastOperation: DemoOperation?
  private(set) var lastLatencyMilliseconds: Double?
  private(set) var lastAffectedCount = 0
  private(set) var errorMessage: String?
  private(set) var metrics: DemoDatabaseMetrics?
  private(set) var lastCompactionOutcome: DemoCompactionOutcome?

  @ObservationIgnored
  private let worker: DatabaseWorker

  @ObservationIgnored
  private let lifecycleBridge: DatabaseLifecycleBridge

  @ObservationIgnored
  private var operationTask: Task<Void, Never>?

  @ObservationIgnored
  private var lifecycleTask: Task<Void, Never>?

  init() {
    let applicationSupportURL = FileManager.default.urls(
      for: .applicationSupportDirectory,
      in: .userDomainMask
    ).first ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    let databaseURL = applicationSupportURL
      .appending(path: "MobileKVDemo", directoryHint: .isDirectory)
      .appending(path: "Store", directoryHint: .isDirectory)
    let lifecycleBridge = DatabaseLifecycleBridge()
    self.lifecycleBridge = lifecycleBridge
    worker = DatabaseWorker(
      directoryURL: databaseURL,
      lifecycleBridge: lifecycleBridge
    )
  }

  deinit {
    operationTask?.cancel()
    lifecycleTask?.cancel()
  }

  /// Opens the database once when the screen first appears.
  func prepare() {
    guard !isDatabaseOpen else { return }
    let worker = worker
    let prefix = scanPrefix
    perform(.open) {
      try await worker.open(prefix: prefix)
    }
  }

  /// Atomically inserts a deterministic mobile-sized sample dataset.
  func seed() {
    let worker = worker
    let prefix = scanPrefix
    perform(.seed) {
      try await worker.seed(count: 1_000, prefix: prefix)
    }
  }

  /// Removes every demo file and opens a fresh database.
  func reset() {
    let worker = worker
    let prefix = scanPrefix
    perform(.reset) {
      try await worker.reset(prefix: prefix)
    }
  }

  /// Stores the current text fields as one key-value mutation.
  func put() {
    let worker = worker
    let key = keyText
    let value = valueText
    let prefix = scanPrefix
    perform(.put) {
      try await worker.put(key: key, value: value, prefix: prefix)
    }
  }

  /// Deletes the key currently shown in the key field.
  func delete() {
    let worker = worker
    let key = keyText
    let prefix = scanPrefix
    perform(.delete) {
      try await worker.delete(key: key, prefix: prefix)
    }
  }

  /// Executes a bytewise range scan for the current prefix.
  func rangeScan() {
    let worker = worker
    let prefix = scanPrefix
    perform(.rangeScan) {
      try await worker.scan(prefix: prefix)
    }
  }

  /// Forces the current mutable table into an immutable SST.
  func flush() {
    let worker = worker
    let prefix = scanPrefix
    perform(.flush) {
      try await worker.flush(prefix: prefix)
    }
  }

  /// Merges the currently published SST files into one run.
  func compact() {
    let worker = worker
    let prefix = scanPrefix
    perform(.compact) {
      try await worker.compact(prefix: prefix)
    }
  }

  /// Refreshes engine accounting without performing a range scan.
  func refreshMetrics() {
    let worker = worker
    perform(.refreshMetrics) {
      try await worker.refreshMetrics()
    }
  }

  /// Releases raw SST blocks while preserving WAL and memtable state.
  func releaseCachedBlocks() {
    let worker = worker
    perform(.releaseCachedBlocks) {
      try await worker.releaseCachedBlocks()
    }
  }

  /// Requests that a running compaction stop before publishing partial work.
  func requestCompactionInterruption() {
    let lifecycleBridge = lifecycleBridge
    performLifecycle(.requestCompactionInterruption) {
      await Task.detached(priority: .userInitiated) {
        lifecycleBridge.perform(
          DatabaseLifecycleRequest(
            shouldInterruptCompaction: true,
            shouldReleaseCachedBlocks: false
          )
        )
      }.value
    }
  }

  /// Performs bounded, memory-only maintenance when the scene enters background.
  func prepareForBackground() {
    let lifecycleBridge = lifecycleBridge
    performLifecycle(.backgroundTransition) {
      await Task.detached(priority: .utility) {
        lifecycleBridge.perform(
          DatabaseLifecycleRequest(
            shouldInterruptCompaction: true,
            shouldReleaseCachedBlocks: true
          )
        )
      }.value
    }
  }

  /// Responds to an iOS memory warning without starting disk maintenance.
  func handleMemoryPressure() {
    let lifecycleBridge = lifecycleBridge
    performLifecycle(.memoryPressure) {
      await Task.detached(priority: .utility) {
        lifecycleBridge.perform(
          DatabaseLifecycleRequest(
            shouldInterruptCompaction: true,
            shouldReleaseCachedBlocks: true
          )
        )
      }.value
    }
  }

  /// Refreshes accounting after the scene becomes active again.
  func sceneBecameActive() {
    let lifecycleBridge = lifecycleBridge
    performLifecycle(.refreshMetrics) {
      await Task.detached(priority: .utility) {
        lifecycleBridge.perform(.metricsOnly)
      }.value
    }
  }

  /// Closes the WAL, reopens the same directory, and scans recovered values.
  func closeAndReopen() {
    let worker = worker
    let prefix = scanPrefix
    perform(.closeAndReopen) {
      try await worker.closeAndReopen(prefix: prefix)
    }
  }

  private func perform(
    _ operation: DemoOperation,
    action: @escaping @Sendable () async throws -> DatabaseWorker.Result
  ) {
    guard !isBusy else { return }

    isBusy = true
    activeOperation = operation
    errorMessage = nil
    let start = ContinuousClock().now

    operationTask = Task { [weak self] in
      do {
        let result = try await action()
        try Task.checkCancellation()
        let elapsed = start.duration(to: ContinuousClock().now)
        guard let self else { return }

        apply(result, operation: operation, elapsed: elapsed)
        activeOperation = nil
        isBusy = false
        operationTask = nil
      } catch is CancellationError {
        guard let self else { return }
        activeOperation = nil
        isBusy = false
        operationTask = nil
      } catch {
        guard let self else { return }
        if let databaseError = error as? DatabaseError {
          errorMessage = databaseError.description
        } else {
          errorMessage = String(describing: error)
        }
        activeOperation = nil
        isBusy = false
        operationTask = nil
      }
    }
  }

  private func performLifecycle(
    _ operation: DemoOperation,
    action: @escaping @Sendable () async -> DatabaseWorker.Result?
  ) {
    lifecycleTask?.cancel()
    let start = ContinuousClock().now

    lifecycleTask = Task { [weak self] in
      let result = await action()
      guard !Task.isCancelled, let result, let self else { return }
      let elapsed = start.duration(to: ContinuousClock().now)
      apply(result, operation: operation, elapsed: elapsed)
    }
  }

  private func apply(
    _ result: DatabaseWorker.Result,
    operation: DemoOperation,
    elapsed: Duration
  ) {
    if let updatedEntries = result.entries {
      entries = updatedEntries
    }
    metrics = result.metrics
    if let compactionOutcome = result.compactionOutcome {
      lastCompactionOutcome = compactionOutcome
    }
    isDatabaseOpen = result.isDatabaseOpen
    lastAffectedCount = result.affectedCount
    lastLatencyMilliseconds = Self.milliseconds(in: elapsed)
    lastOperation = operation
  }

  private static func milliseconds(in duration: Duration) -> Double {
    let components = duration.components
    return Double(components.seconds) * 1_000
      + Double(components.attoseconds) / 1_000_000_000_000_000
  }
}

/// Describes bounded, thread-safe lifecycle work that may bypass the actor queue.
private struct DatabaseLifecycleRequest: Sendable {
  /// Whether an active compaction should stop at its next checkpoint.
  let shouldInterruptCompaction: Bool

  /// Whether raw SST blocks should be evicted.
  let shouldReleaseCachedBlocks: Bool

  /// A request that reads accounting without mutating engine state.
  static let metricsOnly = DatabaseLifecycleRequest(
    shouldInterruptCompaction: false,
    shouldReleaseCachedBlocks: false
  )
}

/// Serializes the demo's synchronous database operations on a non-main executor.
private actor DatabaseWorker {
  /// One completed storage operation and the accounting captured afterward.
  struct Result: Sendable {
    /// Updated range rows, or `nil` when the operation intentionally avoids a scan.
    let entries: [DemoEntry]?

    /// Number of entries mutated or examined by the operation.
    let affectedCount: Int

    /// Whether the worker owns an open database after the operation.
    let isDatabaseOpen: Bool

    /// Engine accounting captured after the operation completed.
    let metrics: DemoDatabaseMetrics

    /// Outcome of a compaction attempt, when this operation performed one.
    let compactionOutcome: DemoCompactionOutcome?
  }

  private static let resultLimit = 100

  private let directoryURL: URL
  private let lifecycleBridge: DatabaseLifecycleBridge
  private var database: Database?

  init(directoryURL: URL, lifecycleBridge: DatabaseLifecycleBridge) {
    self.directoryURL = directoryURL
    self.lifecycleBridge = lifecycleBridge
  }

  func open(prefix: String) throws -> Result {
    let database = try openDatabaseIfNeeded()
    return try result(from: database, prefix: prefix, affectedCount: 0)
  }

  func seed(count: Int, prefix: String) throws -> Result {
    let database = try openDatabaseIfNeeded()
    var batch = WriteBatch()

    for index in 0..<count {
      if index.isMultiple(of: 128) {
        try Task.checkCancellation()
      }
      let key = String(format: "demo/%06d", index)
      let value = "Sample value \(index)"
      batch.put(Data(value.utf8), forKey: Data(key.utf8))
    }

    try database.write(batch)
    return try result(from: database, prefix: prefix, affectedCount: count)
  }

  func reset(prefix: String) throws -> Result {
    try closeDatabaseIfNeeded()
    if FileManager.default.fileExists(atPath: directoryURL.path) {
      try FileManager.default.removeItem(at: directoryURL)
    }

    let database = try openDatabaseIfNeeded()
    return try result(from: database, prefix: prefix, affectedCount: 0)
  }

  func put(key: String, value: String, prefix: String) throws -> Result {
    let database = try openDatabaseIfNeeded()
    try database.put(Data(value.utf8), forKey: Data(key.utf8))
    return try result(from: database, prefix: prefix, affectedCount: 1)
  }

  func delete(key: String, prefix: String) throws -> Result {
    let database = try openDatabaseIfNeeded()
    try database.delete(Data(key.utf8))
    return try result(from: database, prefix: prefix, affectedCount: 1)
  }

  func scan(prefix: String) throws -> Result {
    let database = try openDatabaseIfNeeded()
    return try result(from: database, prefix: prefix, affectedCount: nil)
  }

  func flush(prefix: String) throws -> Result {
    let database = try openDatabaseIfNeeded()
    try database.flush()
    return try result(from: database, prefix: prefix, affectedCount: 0)
  }

  func compact(prefix: String) throws -> Result {
    let database = try openDatabaseIfNeeded()
    let compactionResult = try database.compact(
      budget: CompactionBudget(maximumDuration: .seconds(2))
    )
    return try result(
      from: database,
      prefix: prefix,
      affectedCount: 0,
      compactionOutcome: DemoCompactionOutcome(compactionResult)
    )
  }

  func refreshMetrics() throws -> Result {
    let database = try openDatabaseIfNeeded()
    return metricsResult(from: database)
  }

  func releaseCachedBlocks() throws -> Result {
    let database = try openDatabaseIfNeeded()
    database.releaseCachedBlocks()
    return metricsResult(from: database)
  }

  func closeAndReopen(prefix: String) throws -> Result {
    try closeDatabaseIfNeeded()

    let reopenedDatabase = try openDatabaseIfNeeded()
    return try result(from: reopenedDatabase, prefix: prefix, affectedCount: 0)
  }

  private func openDatabaseIfNeeded() throws -> Database {
    if let database { return database }
    let openedDatabase = try Database.open(at: directoryURL)
    database = openedDatabase
    lifecycleBridge.install(openedDatabase)
    return openedDatabase
  }

  private func closeDatabaseIfNeeded() throws {
    guard let database else { return }
    lifecycleBridge.install(nil)
    do {
      try database.close()
      self.database = nil
    } catch {
      lifecycleBridge.install(database)
      throw error
    }
  }

  private func result(
    from database: Database,
    prefix: String,
    affectedCount: Int?,
    compactionOutcome: DemoCompactionOutcome? = nil
  ) throws -> Result {
    let lowerBound = prefix.isEmpty ? nil : Data(prefix.utf8)
    let upperBound = lowerBound.flatMap(Self.upperBound(forPrefix:))
    let databaseEntries = try database.scan(
      from: lowerBound,
      to: upperBound,
      limit: Self.resultLimit
    )
    let entries = databaseEntries.map { entry in
      DemoEntry(
        id: entry.key,
        key: String(decoding: entry.key, as: UTF8.self),
        value: String(decoding: entry.value, as: UTF8.self)
      )
    }
    return Result(
      entries: entries,
      affectedCount: affectedCount ?? entries.count,
      isDatabaseOpen: true,
      metrics: DemoDatabaseMetrics(
        database.metrics,
        compactionStatus: database.compactionStatus
      ),
      compactionOutcome: compactionOutcome
    )
  }

  private func metricsResult(from database: Database) -> Result {
    Result(
      entries: nil,
      affectedCount: 0,
      isDatabaseOpen: true,
      metrics: DemoDatabaseMetrics(
        database.metrics,
        compactionStatus: database.compactionStatus
      ),
      compactionOutcome: nil
    )
  }

  private static func upperBound(forPrefix prefix: Data) -> Data? {
    var bytes = Array(prefix)
    for index in bytes.indices.reversed() where bytes[index] < UInt8.max {
      bytes[index] += 1
      bytes.removeSubrange((index + 1)..<bytes.endIndex)
      return Data(bytes)
    }
    return nil
  }
}

/// Provides weak, thread-safe access to bounded lifecycle controls.
///
/// `DatabaseWorker` remains the database's strong owner. The bridge exists so
/// a background transition can interrupt compaction without waiting behind that
/// same compaction on the worker actor.
private final class DatabaseLifecycleBridge: @unchecked Sendable {
  private typealias Action = @Sendable (DatabaseLifecycleRequest) -> DatabaseWorker.Result?

  private let action = OSAllocatedUnfairLock<Action?>(initialState: nil)

  /// Replaces the weak lifecycle endpoint after open or close.
  func install(_ database: Database?) {
    let updatedAction: Action?
    if let database {
      updatedAction = { [weak database] request in
        guard let database else { return nil }
        if request.shouldInterruptCompaction {
          _ = database.requestCompactionInterruption()
        }
        if request.shouldReleaseCachedBlocks {
          database.releaseCachedBlocks()
        }
        return DatabaseWorker.Result(
          entries: nil,
          affectedCount: 0,
          isDatabaseOpen: true,
          metrics: DemoDatabaseMetrics(
            database.metrics,
            compactionStatus: database.compactionStatus
          ),
          compactionOutcome: nil
        )
      }
    } else {
      updatedAction = nil
    }

    action.withLock { action in
      action = updatedAction
    }
  }

  /// Executes one bounded request without retaining the database afterward.
  func perform(_ request: DatabaseLifecycleRequest) -> DatabaseWorker.Result? {
    let action = action.withLock { $0 }
    return action?(request)
  }
}
