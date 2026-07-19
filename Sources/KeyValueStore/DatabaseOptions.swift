import Foundation

/// Controls when acknowledged writes are forced from the OS cache to storage.
public enum Durability: Sendable {
  /// A write is acknowledged after it reaches the operating-system page cache.
  ///
  /// This mode has the lowest latency, but a power loss can discard recent writes.
  case buffered

  /// A write is acknowledged after an ordering barrier has been issued.
  ///
  /// On Apple platforms this uses `F_BARRIERFSYNC`, falling back to `fsync` when
  /// the file system doesn't expose barrier synchronization.
  case barrier

  /// A write is acknowledged only after `F_FULLFSYNC` completes.
  ///
  /// Use this for canonical user data that must survive sudden power loss.
  case strict
}

/// Describes whether the database contains canonical data or rebuildable state.
public enum StorageProfile: Sendable {
  /// User-authored or otherwise canonical application data.
  case userData

  /// Data that the application can reconstruct from another source.
  case rebuildableCache
}

/// Selects how immutable SST data blocks enter memory.
public enum SSTableReadMode: Sendable {
  /// Reads individual blocks with `pread` and retains them in the bounded LRU.
  ///
  /// This is the mobile default because its process-resident memory stays close
  /// to the configured cache budget even when the database is much larger.
  case buffered

  /// Maps immutable SST files and lets the operating system page them on demand.
  ///
  /// This avoids a syscall and block copy on cache misses and is intended for
  /// read-heavy workloads. A random scan can make much more of the database
  /// resident than ``DatabaseOptions/blockCacheByteLimit``; call
  /// ``Database/releaseCachedBlocks()`` on memory pressure.
  case memoryMapped
}

/// Configuration used when opening a ``Database``.
public struct DatabaseOptions: Sendable {
  /// The durability applied to ordinary write batches.
  public var durability: Durability

  /// The semantic role of the database in the containing application.
  public var storageProfile: StorageProfile

  /// The iOS Data Protection class inherited by newly created store files.
  public var fileProtection: DatabaseFileProtection

  /// Approximate mutable-table size at which a WAL is rotated and flushed.
  public var memtableByteLimit: Int

  /// Maximum encoded size of one atomic write batch.
  public var maximumBatchByteCount: Int

  /// Maximum accepted key size.
  public var maximumKeyByteCount: Int

  /// Hard memory budget reserved for CRC-verified raw data blocks.
  public var blockCacheByteLimit: Int

  /// Number of overlapping immutable tables that triggers automatic compaction.
  public var maximumTableCountBeforeCompaction: Int

  /// The I/O strategy used for immutable SST data blocks.
  public var sstableReadMode: SSTableReadMode

  /// Creates configuration tuned for app-private mobile storage.
  public init(
    durability: Durability = .barrier,
    storageProfile: StorageProfile = .userData,
    fileProtection: DatabaseFileProtection = .completeUntilFirstAuthentication,
    memtableByteLimit: Int = 4 * 1_024 * 1_024,
    maximumBatchByteCount: Int = 8 * 1_024 * 1_024,
    maximumKeyByteCount: Int = 64 * 1_024,
    blockCacheByteLimit: Int = 8 * 1_024 * 1_024,
    maximumTableCountBeforeCompaction: Int = 4,
    sstableReadMode: SSTableReadMode = .buffered
  ) {
    self.durability = durability
    self.storageProfile = storageProfile
    self.fileProtection = fileProtection
    self.memtableByteLimit = max(256 * 1_024, memtableByteLimit)
    self.maximumBatchByteCount = max(1_024, maximumBatchByteCount)
    self.maximumKeyByteCount = max(1, maximumKeyByteCount)
    self.blockCacheByteLimit = max(0, blockCacheByteLimit)
    self.maximumTableCountBeforeCompaction = max(2, maximumTableCountBeforeCompaction)
    self.sstableReadMode = sstableReadMode
  }
}
