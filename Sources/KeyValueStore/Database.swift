import Foundation
import os

@usableFromInline
final class ImmutableMemtable: @unchecked Sendable {
  @usableFromInline let memtable: Memtable
  @usableFromInline let walFileNumbers: [UInt64]
  @usableFromInline let tableFileNumber: UInt64

  @usableFromInline
  init(memtable: Memtable, walFileNumbers: [UInt64], tableFileNumber: UInt64) {
    self.memtable = memtable
    self.walFileNumbers = walFileNumbers
    self.tableFileNumber = tableFileNumber
  }
}

/// An app-private, bytewise-ordered persistent key-value database.
///
/// `Database` exposes a synchronous core so callers can choose their own actor
/// or queue boundary without paying an actor hop for every point lookup. The
/// instance is thread-safe; writes are serialized while reads observe either
/// the latest committed sequence or an explicit ``Snapshot``.
public final class Database: @unchecked Sendable {
  @usableFromInline
  struct State: Sendable {
    @usableFromInline var isClosed = false
    @usableFromInline var nextSequence: UInt64
    @usableFromInline var nextSnapshotToken: UInt64 = 1
    @usableFromInline var activeSnapshots: [UInt64: UInt64] = [:]
    @usableFromInline var manifest: StoreManifest
    @usableFromInline var memtable: Memtable
    @usableFromInline var immutable: ImmutableMemtable?
    @usableFromInline var wal: WALWriter
    @usableFromInline var version: TableVersion
    @usableFromInline var flushScheduled = false
    @usableFromInline var maintenanceError: DatabaseError?
  }

  /// The directory containing this database's files.
  public let directoryURL: URL

  /// The configuration fixed when the database was opened.
  public let options: DatabaseOptions

  @usableFromInline let directoryLock: DirectoryLock
  @usableFromInline let databaseID: UInt64
  @usableFromInline let state: OSAllocatedUnfairLock<State>
  @usableFromInline let writerLock: OSAllocatedUnfairLock<Void>
  @usableFromInline let maintenanceQueue: DispatchQueue
  @usableFromInline let compactionControl: CompactionControl
  @usableFromInline let blockCache: BlockCache

  @usableFromInline
  init(
    directoryURL: URL,
    options: DatabaseOptions,
    directoryLock: DirectoryLock,
    databaseID: UInt64,
    initialState: State,
    blockCache: BlockCache
  ) {
    self.directoryURL = directoryURL
    self.options = options
    self.directoryLock = directoryLock
    self.databaseID = databaseID
    self.state = OSAllocatedUnfairLock(initialState: initialState)
    self.writerLock = OSAllocatedUnfairLock(initialState: ())
    self.compactionControl = CompactionControl()
    self.blockCache = blockCache
    self.maintenanceQueue = DispatchQueue(
      label: "app.mobilekv.maintenance.\(databaseID)",
      qos: .utility
    )
  }

  /// Opens an existing store or creates an empty store at `directoryURL`.
  public static func open(
    at directoryURL: URL,
    options: DatabaseOptions = DatabaseOptions()
  ) throws -> Database {
    try FileManager.default.createDirectory(
      at: directoryURL,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    try MobileStoragePolicy.apply(
      to: directoryURL,
      profile: options.storageProfile,
      protection: options.fileProtection
    )
    let directoryLock = try DirectoryLock(directory: directoryURL)
    let manifestURL = directoryURL.appending(path: "MANIFEST")

    let manifest: StoreManifest
    let activeWAL: WALWriter
    let memtable = Memtable()
    var recoveredNextSequence: UInt64 = 1
    var tables: [SSTableReader] = []
    let blockCache = BlockCache(capacity: options.blockCacheByteLimit)

    if FileManager.default.fileExists(atPath: manifestURL.path) {
      manifest = try StoreManifest.read(from: manifestURL)
      try removeOrphanedFiles(in: directoryURL, manifest: manifest)
      tables = try manifest.tables.map { metadata in
        try SSTableReader.open(
          at: directoryURL.appending(path: Self.tableFileName(metadata.fileNumber)),
          metadata: metadata,
          blockCache: blockCache,
          readMode: options.sstableReadMode
        )
      }
      guard let currentWALNumber = manifest.activeWALFileNumbers.max() else {
        throw DatabaseError.corruption("The manifest does not name an active WAL.")
      }

      for fileNumber in manifest.activeWALFileNumbers.sorted() {
        let walURL = directoryURL.appending(path: Self.walFileName(fileNumber))
        let recovery = try WALWriter.recover(
          at: walURL,
          maximumByteCount: max(options.maximumBatchByteCount, options.memtableByteLimit * 4)
        )
        if recovery.discardedTailByteCount > 0 {
          try WALWriter.repairTornTail(at: walURL, validByteCount: recovery.validByteCount)
        }
        for record in recovery.records {
          guard record.firstSequence >= recoveredNextSequence else {
            throw DatabaseError.corruption("WAL sequence numbers overlap or move backwards.")
          }
          memtable.apply(record.mutations, firstSequence: record.firstSequence)
          recoveredNextSequence = record.firstSequence + UInt64(record.mutations.count)
        }
      }
      activeWAL = try WALWriter.openForAppend(
        at: directoryURL.appending(path: Self.walFileName(currentWALNumber)),
        maximumByteCount: max(options.maximumBatchByteCount, options.memtableByteLimit * 4)
      )
    } else {
      let databaseID = UInt64.random(in: 1...UInt64.max)
      let walFileNumber: UInt64 = 1
      activeWAL = try WALWriter.create(
        at: directoryURL.appending(path: Self.walFileName(walFileNumber)),
        durability: .barrier
      )
      manifest = StoreManifest(
        databaseID: databaseID,
        generation: 1,
        nextFileNumber: 2,
        nextSequence: 1,
        activeWALFileNumbers: [walFileNumber],
        tables: []
      )
      try manifest.writeAtomically(to: directoryURL)
    }

    let nextSequence = max(manifest.nextSequence, recoveredNextSequence)
    return Database(
      directoryURL: directoryURL,
      options: options,
      directoryLock: directoryLock,
      databaseID: manifest.databaseID,
      initialState: State(
        nextSequence: nextSequence,
        manifest: manifest,
        memtable: memtable,
        immutable: nil,
        wal: activeWAL,
        version: TableVersion(tables: tables, directoryURL: directoryURL)
      ),
      blockCache: blockCache
    )
  }

  /// Returns the value visible for `key`, or `nil` when the key is absent.
  public func value(forKey key: Data, snapshot: Snapshot? = nil) throws -> Data? {
    try validate(key)
    let readView = try state.withLock { state -> (UInt64, LookupResult, LookupResult?, TableVersion) in
      guard !state.isClosed else { throw DatabaseError.databaseClosed }
      let sequence = try snapshotSequence(snapshot, state: state)
      return (
        sequence,
        state.memtable.lookup(key, at: sequence),
        state.immutable?.memtable.lookup(key, at: sequence),
        state.version
      )
    }

    var best = readView.1
    if let immutableResult = readView.2 {
      best = Self.newer(best, immutableResult)
    }
    for table in readView.3.tables where table.metadata.maximumSequence >= (best.sequence ?? 0) {
      best = Self.newer(best, try table.lookup(key, at: readView.0))
    }
    switch best {
    case .value(let value, _):
      return value
    case .notFound, .deleted:
      return nil
    }
  }

  /// Forces the current mutable table into an immutable SST.
  ///
  /// The maintenance queue is serial. A concurrent automatic flush completes
  /// before this call begins, and foreground writes continue into a new WAL
  /// while the frozen table is written.
  public func flush() throws {
    _ = compactionControl.requestInterruption()
    try maintenanceQueue.sync {
      _ = try performOneFlush()
      state.withLock { state in
        state.maintenanceError = nil
      }
    }
  }

  /// Merges all currently published SSTs into one non-overlapping run.
  ///
  /// Compaction preserves every version needed by a live snapshot and removes
  /// input files only after in-flight readers release their table version. If
  /// `budget` expires, temporary output is deleted and a later call restarts
  /// from the unchanged input version.
  @discardableResult
  public func compact(
    budget: CompactionBudget = .unbounded
  ) throws -> CompactionResult {
    try maintenanceQueue.sync {
      try performCompaction(force: true, budget: budget)
    }
  }

  /// Requests cooperative interruption of the active compaction.
  ///
  /// The request never cancels WAL or immutable-memtable flushes. A compaction
  /// observes it between input entries and before manifest publication, removes
  /// its temporary output, and returns ``CompactionResult/interrupted``. Once a
  /// manifest commit begins, that short critical section completes atomically.
  ///
  /// - Returns: `true` when a compaction was active, including when an earlier
  ///   caller had already requested its interruption.
  @discardableResult
  public func requestCompactionInterruption() -> Bool {
    compactionControl.requestInterruption()
  }

  /// Current cooperative state of compaction work.
  public var compactionStatus: CompactionStatus {
    compactionControl.status
  }

  /// Returns current memory, snapshot, WAL, and SST accounting.
  public var metrics: DatabaseMetrics {
    let engine = state.withLock { state in
      (
        state.nextSequence - 1,
        state.memtable.approximateByteCount,
        state.version.tables.map(\.metadata),
        state.manifest.activeWALFileNumbers.count,
        state.activeSnapshots.values.min()
      )
    }
    let cache = blockCache.metrics()
    return DatabaseMetrics(
      latestSequence: engine.0,
      mutableTableByteCount: engine.1,
      tableCount: engine.2.count,
      tableByteCount: engine.2.reduce(0) { $0 + $1.fileByteCount },
      activeWALCount: engine.3,
      blockCacheByteCount: cache.byteCount,
      blockCacheHits: cache.hits,
      blockCacheMisses: cache.misses,
      oldestSnapshotSequence: engine.4
    )
  }

  /// Releases every raw data block retained by the bounded cache.
  ///
  /// Call this from an application memory-pressure handler. WAL, memtables,
  /// snapshots, and manifest state remain intact.
  public func releaseCachedBlocks() {
    blockCache.removeAll()
    let version = state.withLock { $0.version }
    for table in version.tables { table.releaseResidentPages() }
  }

  /// Assigns `value` to `key` as one durable atomic mutation.
  public func put(_ value: Data, forKey key: Data) throws {
    var batch = WriteBatch()
    batch.put(value, forKey: key)
    try write(batch)
  }

  /// Removes `key` as one durable atomic mutation.
  public func delete(_ key: Data) throws {
    var batch = WriteBatch()
    batch.delete(key)
    try write(batch)
  }

  /// Commits every mutation in `batch` atomically and in insertion order.
  public func write(_ batch: WriteBatch) throws {
    guard !batch.isEmpty else { return }
    let mutations: [ValueMutation] = try batch.operations.map { operation in
      switch operation {
      case .put(let key, let value):
        try validate(key)
        return .put(key: key, value: value)
      case .delete(let key):
        try validate(key)
        return .delete(key: key)
      }
    }
    let encodedPayload = WALWriter.encodePayload(mutations)
    let encodedByteCount = encodedPayload.count + WALWriter.frameHeaderByteCount
    guard encodedByteCount <= options.maximumBatchByteCount else {
      throw DatabaseError.batchTooLarge(
        actualBytes: encodedByteCount,
        limitBytes: options.maximumBatchByteCount
      )
    }

    let flushAction = try writerLock.withLock { _ -> (schedule: Bool, preempt: Bool) in
      let prepared = try state.withLock { state -> (UInt64, WALWriter) in
        guard !state.isClosed else { throw DatabaseError.databaseClosed }
        if let maintenanceError = state.maintenanceError { throw maintenanceError }
        guard UInt64(mutations.count) <= UInt64.max - state.nextSequence else {
          throw DatabaseError.corruption("The sequence-number space is exhausted.")
        }
        return (state.nextSequence, state.wal)
      }

      _ = try prepared.1.append(
        encodedPayload: encodedPayload,
        operationCount: mutations.count,
        firstSequence: prepared.0,
        durability: options.durability
      )

      return try state.withLock { state -> (schedule: Bool, preempt: Bool) in
        guard !state.isClosed, state.wal === prepared.1 else {
          throw DatabaseError.corruption("The active WAL changed during a committed write.")
        }
        state.memtable.apply(mutations, firstSequence: prepared.0)
        state.nextSequence += UInt64(mutations.count)
        if state.memtable.approximateByteCount >= options.memtableByteLimit {
          let schedule = !state.flushScheduled
          if schedule { state.flushScheduled = true }
          return (schedule: schedule, preempt: true)
        }
        return (schedule: false, preempt: false)
      }
    }
    if flushAction.preempt {
      _ = compactionControl.requestInterruption()
    }
    if flushAction.schedule {
      maintenanceQueue.async { [weak self] in
        self?.performScheduledFlushes()
      }
    }
  }

  /// Creates a repeatable-read boundary at the latest committed mutation.
  public func makeSnapshot() throws -> Snapshot {
    try state.withLock { state in
      guard !state.isClosed else { throw DatabaseError.databaseClosed }
      let token = state.nextSnapshotToken
      state.nextSnapshotToken &+= 1
      let sequence = state.nextSequence - 1
      state.activeSnapshots[token] = sequence
      return Snapshot(sequence: sequence, databaseID: databaseID, token: token, owner: self)
    }
  }

  /// Returns bytewise-ordered visible entries in `[lowerBound, upperBound)`.
  public func scan(
    from lowerBound: Data? = nil,
    to upperBound: Data? = nil,
    limit: Int = .max,
    snapshot: Snapshot? = nil
  ) throws -> [DatabaseEntry] {
    if let lowerBound { try validate(lowerBound) }
    if let upperBound { try validate(upperBound) }
    if let lowerBound, let upperBound, upperBound.lexicographicallyPrecedes(lowerBound) {
      throw DatabaseError.invalidRange
    }
    guard limit > 0 else { return [] }
    let readView = try state.withLock { state -> (UInt64, [InternalEntry], TableVersion) in
      guard !state.isClosed else { throw DatabaseError.databaseClosed }
      let sequence = try snapshotSequence(snapshot, state: state)
      var memoryEntries = state.memtable.internalEntries(from: lowerBound, to: upperBound)
      if let immutable = state.immutable {
        memoryEntries.append(contentsOf: immutable.memtable.internalEntries(
          from: lowerBound,
          to: upperBound
        ))
      }
      return (sequence, memoryEntries, state.version)
    }

    var internalEntries = readView.1
    for table in readView.2.tables {
      if let lowerBound, table.metadata.largestKey.lexicographicallyPrecedes(lowerBound) { continue }
      if let upperBound, !table.metadata.smallestKey.lexicographicallyPrecedes(upperBound) { continue }
      internalEntries.append(contentsOf: try table.internalEntries(from: lowerBound, to: upperBound))
    }
    internalEntries.sort { lhs, rhs in
      if lhs.key == rhs.key { return lhs.version.sequence > rhs.version.sequence }
      return lhs.key.lexicographicallyPrecedes(rhs.key)
    }

    var result: [DatabaseEntry] = []
    result.reserveCapacity(min(limit, 256))
    var index = 0
    while index < internalEntries.count, result.count < limit {
      let key = internalEntries[index].key
      var visible: VersionedValue?
      while index < internalEntries.count, internalEntries[index].key == key {
        let version = internalEntries[index].version
        if visible == nil, version.sequence <= readView.0 { visible = version }
        index += 1
      }
      if let value = visible?.value {
        result.append(DatabaseEntry(key: key, value: value))
      }
    }
    return result
  }

  /// Synchronizes and closes the active WAL.
  ///
  /// Closing is idempotent. Calls made after close fail with
  /// ``DatabaseError/databaseClosed``.
  public func close() throws {
    _ = compactionControl.requestInterruption()
    try maintenanceQueue.sync {
      try writerLock.withLock { _ in
        let wal = state.withLock { state -> WALWriter? in
          guard !state.isClosed else { return nil }
          return state.wal
        }
        guard let wal else { return }
        try wal.file.synchronize(options.durability)
        wal.file.close()
        state.withLock { state in
          state.isClosed = true
          state.activeSnapshots.removeAll(keepingCapacity: false)
        }
      }
    }
    directoryLock.close()
  }

  @usableFromInline
  func releaseSnapshot(token: UInt64) {
    _ = state.withLock { state in
      state.activeSnapshots.removeValue(forKey: token)
    }
  }

  @usableFromInline
  func validate(_ key: Data) throws {
    guard !key.isEmpty, key.count <= options.maximumKeyByteCount else {
      throw DatabaseError.invalidKey
    }
  }

  @usableFromInline
  func snapshotSequence(_ snapshot: Snapshot?, state: State) throws -> UInt64 {
    guard let snapshot else { return state.nextSequence - 1 }
    guard snapshot.databaseID == databaseID else { throw DatabaseError.invalidSnapshot }
    return snapshot.sequence
  }

  @usableFromInline
  static func walFileName(_ fileNumber: UInt64) -> String {
    String(format: "%06llu.wal", fileNumber)
  }

  @usableFromInline
  static func tableFileName(_ fileNumber: UInt64) -> String {
    String(format: "%06llu.sst", fileNumber)
  }

  @usableFromInline
  static func newer(_ lhs: LookupResult, _ rhs: LookupResult) -> LookupResult {
    guard let rhsSequence = rhs.sequence else { return lhs }
    guard let lhsSequence = lhs.sequence else { return rhs }
    return rhsSequence > lhsSequence ? rhs : lhs
  }

  @usableFromInline
  func performScheduledFlushes() {
    do {
      var permitsCompaction = true
      while true {
        while try performOneFlush() {
          let needsAnotherFlush = state.withLock { state in
            state.memtable.approximateByteCount >= options.memtableByteLimit
          }
          if !needsAnotherFlush { break }
        }
        if permitsCompaction {
          let result = try performCompaction(force: false, budget: .unbounded)
          if result == .interrupted { permitsCompaction = false }
        }
        let foregroundNeedsFlush = state.withLock { state in
          state.memtable.approximateByteCount >= options.memtableByteLimit
        }
        if !foregroundNeedsFlush { break }
      }
      state.withLock { state in
        state.flushScheduled = false
        state.maintenanceError = nil
      }
    } catch {
      let databaseError = error as? DatabaseError
        ?? DatabaseError.corruption("Background flush failed: \(error)")
      state.withLock { state in
        state.flushScheduled = false
        state.maintenanceError = databaseError
      }
    }
  }

  @usableFromInline
  func performOneFlush() throws -> Bool {
    let immutable = try writerLock.withLock { _ -> ImmutableMemtable? in
      let preparation = try state.withLock {
        state -> (ImmutableMemtable?, StoreManifest, Memtable, UInt64, UInt64, UInt64)? in
        guard !state.isClosed else { throw DatabaseError.databaseClosed }
        if let immutable = state.immutable {
          return (immutable, state.manifest, state.memtable, 0, 0, state.nextSequence)
        }
        guard !state.memtable.isEmpty else { return nil }
        guard state.manifest.activeWALFileNumbers.max() != nil else {
          throw DatabaseError.corruption("The manifest does not name a current WAL.")
        }
        let tableFileNumber = state.manifest.nextFileNumber
        return (
          nil,
          state.manifest,
          state.memtable,
          tableFileNumber,
          tableFileNumber + 1,
          state.nextSequence
        )
      }
      guard let preparation else { return nil }
      if let immutable = preparation.0 { return immutable }

      let tableFileNumber = preparation.3
      let newWALFileNumber = preparation.4
      let newWALURL = directoryURL.appending(path: Self.walFileName(newWALFileNumber))
      let newWAL = try WALWriter.create(at: newWALURL, durability: .barrier)
      var transitionManifest = preparation.1
      transitionManifest.generation += 1
      transitionManifest.nextFileNumber += 2
      transitionManifest.nextSequence = preparation.5
      transitionManifest.activeWALFileNumbers.append(newWALFileNumber)
      do {
        try transitionManifest.writeAtomically(to: directoryURL)
      } catch {
        newWAL.file.close()
        try? FileManager.default.removeItem(at: newWALURL)
        throw error
      }
      let installedManifest = transitionManifest

      let immutable = ImmutableMemtable(
        memtable: preparation.2,
        walFileNumbers: preparation.1.activeWALFileNumbers,
        tableFileNumber: tableFileNumber
      )
      try state.withLock { state in
        guard state.manifest == preparation.1,
              state.memtable === preparation.2,
              state.immutable == nil else {
          throw DatabaseError.corruption("The mutable state changed during WAL rotation.")
        }
        state.manifest = installedManifest
        state.memtable = Memtable()
        state.immutable = immutable
        state.wal.file.close()
        state.wal = newWAL
      }
      return immutable
    }
    guard let immutable else { return false }

    let finalURL = directoryURL.appending(path: Self.tableFileName(immutable.tableFileNumber))
    let temporaryURL = directoryURL.appending(
      path: ".\(Self.tableFileName(immutable.tableFileNumber))-\(UUID().uuidString).tmp"
    )
    let metadata: TableMetadata
    do {
      let writer = try SSTableStreamWriter(
        fileNumber: immutable.tableFileNumber,
        at: temporaryURL,
        durability: .barrier
      )
      try immutable.memtable.forEachInternalEntry { entry in
        try writer.append(entry)
      }
      guard let finishedMetadata = try writer.finish() else {
        throw DatabaseError.corruption("A nonempty immutable memtable produced an empty SST.")
      }
      metadata = finishedMetadata
      try POSIXFile.rename(temporaryURL, to: finalURL)
      try POSIXFile.synchronizeDirectory(at: directoryURL)
    } catch {
      try? FileManager.default.removeItem(at: temporaryURL)
      throw error
    }
    let table = try SSTableReader.open(
      at: finalURL,
      metadata: metadata,
      blockCache: blockCache,
      readMode: options.sstableReadMode
    )

    let committedManifest = try state.withLock { state -> StoreManifest in
      guard state.immutable === immutable else {
        throw DatabaseError.corruption("The immutable memtable changed during flush.")
      }
      var committedManifest = state.manifest
      committedManifest.generation += 1
      committedManifest.nextSequence = state.nextSequence
      committedManifest.activeWALFileNumbers.removeAll {
        immutable.walFileNumbers.contains($0)
      }
      committedManifest.tables.append(metadata)
      return committedManifest
    }
    try committedManifest.writeAtomically(to: directoryURL)
    try state.withLock { state in
      guard state.immutable === immutable else {
        throw DatabaseError.corruption("The immutable memtable changed while installing its manifest.")
      }
      state.manifest = committedManifest
      state.version = TableVersion(
        tables: state.version.tables + [table],
        directoryURL: directoryURL
      )
      state.immutable = nil
    }

    for walFileNumber in immutable.walFileNumbers {
      try? FileManager.default.removeItem(
        at: directoryURL.appending(path: Self.walFileName(walFileNumber))
      )
    }
    return true
  }

  @usableFromInline
  static func removeOrphanedFiles(in directory: URL, manifest: StoreManifest) throws {
    let liveWALs = Set(manifest.activeWALFileNumbers.map(walFileName))
    let liveTables = Set(manifest.tables.map { tableFileName($0.fileNumber) })
    let contents = try FileManager.default.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: nil
    )
    for url in contents {
      let name = url.lastPathComponent
      let isTemporary = name.hasPrefix(".MANIFEST-") || name.hasSuffix(".tmp")
      let isOrphanWAL = name.hasSuffix(".wal") && !liveWALs.contains(name)
      let isOrphanTable = name.hasSuffix(".sst") && !liveTables.contains(name)
      if isTemporary || isOrphanWAL || isOrphanTable {
        try FileManager.default.removeItem(at: url)
      }
    }
  }

  @usableFromInline
  func performCompaction(
    force: Bool,
    budget: CompactionBudget
  ) throws -> CompactionResult {
    let plan = try state.withLock {
      state -> (TableVersion, UInt64, Bool, UInt64)? in
      guard !state.isClosed else { throw DatabaseError.databaseClosed }
      let inputVersion = state.version
      guard inputVersion.tables.count > 1,
            force || inputVersion.tables.count > options.maximumTableCountBeforeCompaction
      else { return nil }
      let hasSnapshots = !state.activeSnapshots.isEmpty
      let oldestSnapshot = state.activeSnapshots.values.min() ?? (state.nextSequence - 1)
      return (
        inputVersion,
        oldestSnapshot,
        hasSnapshots,
        state.manifest.nextFileNumber
      )
    }
    guard let plan else { return .noWork }

    let ticket = compactionControl.begin()
    defer { compactionControl.end(ticket) }
    var limiter = CompactionLimiter(budget: budget)

    let finalURL = directoryURL.appending(path: Self.tableFileName(plan.3))
    let temporaryURL = directoryURL.appending(
      path: ".\(Self.tableFileName(plan.3))-\(UUID().uuidString).compact.tmp"
    )
    var outputMetadata: TableMetadata?
    var outputReader: SSTableReader?
    var createdFinalFile = false
    do {
      let writer = try SSTableStreamWriter(
        fileNumber: plan.3,
        at: temporaryURL,
        durability: .barrier
      )
      let shouldContinue = {
        !self.compactionControl.shouldInterrupt(ticket) && !limiter.reachedTimeLimit
      }
      let initialIterator: MergingInternalIterator
      do {
        initialIterator = try MergingInternalIterator(
          tables: plan.0.tables,
          shouldContinue: shouldContinue
        )
      } catch CompactionInterruptionSignal.requested {
        writer.abandon()
        return .interrupted
      }
      var iterator = initialIterator
      var currentKey: Data?
      var previousVersion: VersionedValue?
      var keptBaseVersion = false

      while true {
        if compactionControl.shouldInterrupt(ticket) || limiter.reachedTimeLimit {
          writer.abandon()
          return .interrupted
        }
        guard let entry = try iterator.next() else { break }
        guard !compactionControl.shouldInterrupt(ticket), limiter.admit(entry) else {
          writer.abandon()
          return .interrupted
        }

        if currentKey != entry.key {
          currentKey = entry.key
          previousVersion = nil
          keptBaseVersion = false
        }
        if let previousVersion, previousVersion.sequence == entry.version.sequence {
          guard previousVersion == entry.version else {
            throw DatabaseError.corruption("Conflicting values share one internal sequence.")
          }
          continue
        }
        previousVersion = entry.version

        if entry.version.sequence > plan.1 {
          try writer.append(entry)
        } else if !keptBaseVersion {
          keptBaseVersion = true
          if plan.2 || entry.version.value != nil {
            try writer.append(entry)
          }
        }
      }

      guard !compactionControl.shouldInterrupt(ticket), !limiter.reachedTimeLimit else {
        writer.abandon()
        return .interrupted
      }
      outputMetadata = try writer.finish()
      guard !compactionControl.shouldInterrupt(ticket), !limiter.reachedTimeLimit else {
        if outputMetadata != nil { try? FileManager.default.removeItem(at: temporaryURL) }
        return .interrupted
      }
      if let metadata = outputMetadata {
        try POSIXFile.rename(temporaryURL, to: finalURL)
        createdFinalFile = true
        try POSIXFile.synchronizeDirectory(at: directoryURL)
        guard !compactionControl.shouldInterrupt(ticket), !limiter.reachedTimeLimit else {
          try? FileManager.default.removeItem(at: finalURL)
          try? POSIXFile.synchronizeDirectory(at: directoryURL)
          return .interrupted
        }
        outputReader = try SSTableReader.open(
          at: finalURL,
          metadata: metadata,
          blockCache: blockCache,
          readMode: options.sstableReadMode
        )
      } else {
        outputReader = nil
      }

      guard !compactionControl.shouldInterrupt(ticket), !limiter.reachedTimeLimit else {
        if createdFinalFile {
          try? FileManager.default.removeItem(at: finalURL)
          try? POSIXFile.synchronizeDirectory(at: directoryURL)
        }
        return .interrupted
      }
    } catch {
      try? FileManager.default.removeItem(at: temporaryURL)
      if createdFinalFile { try? FileManager.default.removeItem(at: finalURL) }
      throw error
    }

    let committedOutputMetadata = outputMetadata
    let committedOutputReader = outputReader
    do {
      let committedManifest = try state.withLock { state -> StoreManifest in
        guard state.version === plan.0 else {
          throw DatabaseError.corruption("The table version changed during compaction.")
        }
        var manifest = state.manifest
        manifest.generation += 1
        manifest.nextSequence = state.nextSequence
        if committedOutputMetadata != nil { manifest.nextFileNumber += 1 }
        manifest.tables = committedOutputMetadata.map { [$0] } ?? []
        return manifest
      }
      try committedManifest.writeAtomically(to: directoryURL)
      try state.withLock { state in
        guard state.version === plan.0 else {
          throw DatabaseError.corruption("The table version changed while installing compaction.")
        }
        let obsoleteFileNumbers = plan.0.tables.map(\.metadata.fileNumber)
        plan.0.markObsolete(fileNumbers: obsoleteFileNumbers)
        state.manifest = committedManifest
        state.version = TableVersion(
          tables: committedOutputReader.map { [$0] } ?? [],
          directoryURL: directoryURL
        )
      }
      blockCache.removeTables(
        fileNumbers: Set(plan.0.tables.map(\.metadata.fileNumber))
      )
    } catch {
      if outputMetadata != nil { try? FileManager.default.removeItem(at: finalURL) }
      throw error
    }
    return .completed
  }

  @usableFromInline
  static func retainVersionsForCompaction(
    _ entries: [InternalEntry],
    oldestSnapshot: UInt64,
    hasSnapshots: Bool
  ) throws -> [InternalEntry] {
    let sorted = entries.sorted { lhs, rhs in
      if lhs.key == rhs.key { return lhs.version.sequence > rhs.version.sequence }
      return lhs.key.lexicographicallyPrecedes(rhs.key)
    }
    var result: [InternalEntry] = []
    result.reserveCapacity(sorted.count)
    var index = 0
    while index < sorted.count {
      let key = sorted[index].key
      var keptBaseVersion = false
      var previousVersion: VersionedValue?
      while index < sorted.count, sorted[index].key == key {
        let entry = sorted[index]
        if let previousVersion, previousVersion.sequence == entry.version.sequence {
          guard previousVersion == entry.version else {
            throw DatabaseError.corruption("Conflicting values share one internal sequence.")
          }
          index += 1
          continue
        }
        previousVersion = entry.version

        if entry.version.sequence > oldestSnapshot {
          result.append(entry)
        } else if !keptBaseVersion {
          keptBaseVersion = true
          if hasSnapshots || entry.version.value != nil {
            result.append(entry)
          }
        }
        index += 1
      }
    }
    return result
  }
}
