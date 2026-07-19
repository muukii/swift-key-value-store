/// A point-in-time view of bounded engine resources and persisted runs.
public struct DatabaseMetrics: Sendable, Equatable {
  /// Latest committed sequence visible to ordinary reads.
  public let latestSequence: UInt64

  /// Approximate bytes owned by the current mutable table.
  public let mutableTableByteCount: Int

  /// Number of published immutable SST files.
  public let tableCount: Int

  /// Logical bytes occupied by published SST files.
  public let tableByteCount: UInt64

  /// Number of WAL files required for crash recovery.
  public let activeWALCount: Int

  /// Approximate bytes currently charged to the raw block cache.
  public let blockCacheByteCount: Int

  /// Number of successful block-cache lookups since open.
  public let blockCacheHits: UInt64

  /// Number of block-cache misses since open.
  public let blockCacheMisses: UInt64

  /// Oldest sequence pinned by a live snapshot, if any.
  public let oldestSnapshotSequence: UInt64?
}
