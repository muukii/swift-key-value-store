import Darwin
import Foundation

/// A read-only mapping whose lifetime is owned by one immutable SST reader.
///
/// Views use a no-copy `Data` wrapper and therefore must not outlive this
/// region. `SSTableReader` and `TableVersion` ownership keep the region alive
/// for every foreground read and compaction iterator.
@usableFromInline
final class MemoryMappedRegion: @unchecked Sendable {
  @usableFromInline let address: UnsafeMutableRawPointer
  @usableFromInline let byteCount: Int

  @usableFromInline
  init(file: POSIXFile, byteCount: Int) throws {
    guard byteCount > 0 else {
      throw DatabaseError.corruption("A memory-mapped SST cannot be empty.")
    }
    let address = mmap(nil, byteCount, PROT_READ, MAP_PRIVATE, file.descriptor, 0)
    guard address != MAP_FAILED, let address else {
      throw POSIXFile.posixError("mmap", path: file.path)
    }
    self.address = address
    self.byteCount = byteCount
    _ = madvise(address, byteCount, MADV_RANDOM)
  }

  deinit {
    _ = munmap(address, byteCount)
  }

  /// Returns a no-copy view of a validated file range.
  @usableFromInline
  func data(offset: UInt64, byteCount: Int) throws -> Data {
    guard offset <= UInt64(Int.max), byteCount >= 0 else {
      throw DatabaseError.corruption("A mapped SST range is invalid.")
    }
    let start = Int(offset)
    guard start <= self.byteCount, byteCount <= self.byteCount - start else {
      throw DatabaseError.corruption("A mapped SST range exceeds its file.")
    }
    return Data(
      bytesNoCopy: address.advanced(by: start),
      count: byteCount,
      deallocator: .none
    )
  }

  /// Tells the operating system that resident pages may be reclaimed.
  @usableFromInline
  func discardResidentPages() {
    _ = madvise(address, byteCount, MADV_DONTNEED)
  }
}
