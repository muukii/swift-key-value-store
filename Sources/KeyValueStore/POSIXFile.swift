import Darwin
import Foundation

@usableFromInline
final class POSIXFile: @unchecked Sendable {
  @usableFromInline
  var descriptor: Int32

  @usableFromInline
  let path: String

  @usableFromInline
  init(descriptor: Int32, path: String) {
    self.descriptor = descriptor
    self.path = path
  }

  deinit {
    close()
  }

  @usableFromInline
  static func openForAppend(at url: URL, create: Bool) throws -> POSIXFile {
    let flags = O_WRONLY | O_APPEND | O_CLOEXEC | (create ? O_CREAT : 0)
    let descriptor = Darwin.open(url.path, flags, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw posixError("open", path: url.path) }
    return POSIXFile(descriptor: descriptor, path: url.path)
  }

  @usableFromInline
  static func createExclusive(at url: URL) throws -> POSIXFile {
    let descriptor = Darwin.open(
      url.path,
      O_WRONLY | O_APPEND | O_CLOEXEC | O_CREAT | O_EXCL,
      S_IRUSR | S_IWUSR
    )
    guard descriptor >= 0 else { throw posixError("create", path: url.path) }
    return POSIXFile(descriptor: descriptor, path: url.path)
  }

  @usableFromInline
  static func openForReadWrite(at url: URL) throws -> POSIXFile {
    let descriptor = Darwin.open(url.path, O_RDWR | O_CLOEXEC)
    guard descriptor >= 0 else { throw posixError("open", path: url.path) }
    return POSIXFile(descriptor: descriptor, path: url.path)
  }

  @usableFromInline
  static func openForRead(at url: URL) throws -> POSIXFile {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { throw posixError("open", path: url.path) }
    return POSIXFile(descriptor: descriptor, path: url.path)
  }

  @usableFromInline
  static func readAll(at url: URL, maximumByteCount: Int) throws -> Data {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { throw posixError("open", path: url.path) }
    defer { _ = Darwin.close(descriptor) }

    var metadata = stat()
    guard fstat(descriptor, &metadata) == 0 else {
      throw posixError("fstat", path: url.path)
    }
    let byteCount = Int(metadata.st_size)
    guard byteCount <= maximumByteCount else {
      throw DatabaseError.corruption("File \(url.lastPathComponent) exceeds its recovery bound.")
    }

    var result = Data(count: byteCount)
    var bytesRead = 0
    try result.withUnsafeMutableBytes { buffer in
      guard let baseAddress = buffer.baseAddress else { return }
      while bytesRead < byteCount {
        let count = Darwin.read(
          descriptor,
          baseAddress.advanced(by: bytesRead),
          byteCount - bytesRead
        )
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else { throw posixError("read", path: url.path) }
        guard count > 0 else {
          throw DatabaseError.corruption("Unexpected end of \(url.lastPathComponent).")
        }
        bytesRead += count
      }
    }
    return result
  }

  @usableFromInline
  func append(_ data: Data) throws {
    guard descriptor >= 0 else { throw DatabaseError.databaseClosed }
    try data.withUnsafeBytes { buffer in
      guard let baseAddress = buffer.baseAddress else { return }
      var bytesWritten = 0
      while bytesWritten < buffer.count {
        let count = Darwin.write(
          descriptor,
          baseAddress.advanced(by: bytesWritten),
          buffer.count - bytesWritten
        )
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else { throw Self.posixError("write", path: path) }
        bytesWritten += count
      }
    }
  }

  @usableFromInline
  func read(offset: UInt64, byteCount: Int) throws -> Data {
    guard descriptor >= 0 else { throw DatabaseError.databaseClosed }
    guard byteCount >= 0, offset <= UInt64(Int64.max) else {
      throw DatabaseError.corruption("The requested file range is invalid.")
    }
    var result = Data(count: byteCount)
    var bytesRead = 0
    try result.withUnsafeMutableBytes { buffer in
      guard let baseAddress = buffer.baseAddress else { return }
      while bytesRead < byteCount {
        let count = Darwin.pread(
          descriptor,
          baseAddress.advanced(by: bytesRead),
          byteCount - bytesRead,
          off_t(offset) + off_t(bytesRead)
        )
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else { throw Self.posixError("pread", path: path) }
        guard count > 0 else {
          throw DatabaseError.corruption("Unexpected end of \(URL(fileURLWithPath: path).lastPathComponent).")
        }
        bytesRead += count
      }
    }
    return result
  }

  @usableFromInline
  func byteCount() throws -> UInt64 {
    guard descriptor >= 0 else { throw DatabaseError.databaseClosed }
    var metadata = stat()
    guard fstat(descriptor, &metadata) == 0 else {
      throw Self.posixError("fstat", path: path)
    }
    return UInt64(metadata.st_size)
  }

  @usableFromInline
  func synchronize(_ durability: Durability) throws {
    guard descriptor >= 0 else { throw DatabaseError.databaseClosed }
    let result: Int32
    switch durability {
    case .buffered:
      return
    case .barrier:
      result = fcntl(descriptor, F_BARRIERFSYNC)
      if result != 0, errno == ENOTSUP || errno == EINVAL {
        guard fsync(descriptor) == 0 else { throw Self.posixError("fsync", path: path) }
        return
      }
    case .strict:
      result = fcntl(descriptor, F_FULLFSYNC)
    }
    guard result == 0 else { throw Self.posixError("synchronize", path: path) }
  }

  @usableFromInline
  func truncate(to byteCount: Int) throws {
    guard descriptor >= 0 else { throw DatabaseError.databaseClosed }
    guard ftruncate(descriptor, off_t(byteCount)) == 0 else {
      throw Self.posixError("ftruncate", path: path)
    }
  }

  @usableFromInline
  func close() {
    guard descriptor >= 0 else { return }
    _ = Darwin.close(descriptor)
    descriptor = -1
  }

  @usableFromInline
  static func rename(_ source: URL, to destination: URL) throws {
    guard Darwin.rename(source.path, destination.path) == 0 else {
      throw posixError("rename", path: "\(source.path) -> \(destination.path)")
    }
  }

  @usableFromInline
  static func synchronizeDirectory(at url: URL) throws {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
    guard descriptor >= 0 else { throw posixError("open directory", path: url.path) }
    defer { _ = Darwin.close(descriptor) }
    guard fsync(descriptor) == 0 else { throw posixError("fsync directory", path: url.path) }
  }

  @usableFromInline
  static func posixError(_ operation: String, path: String) -> DatabaseError {
    if errno == EACCES || errno == EPERM {
      // A protected iOS file is commonly surfaced as an access denial while locked.
      return .protectedDataUnavailable
    }
    return .io(operation: operation, path: path, code: errno)
  }
}
