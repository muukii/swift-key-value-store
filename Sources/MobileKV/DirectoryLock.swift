import Darwin
import Foundation

/// Owns the advisory lock that prevents two engine instances from mutating the
/// same app-private directory at once.
@usableFromInline
final class DirectoryLock: @unchecked Sendable {
  @usableFromInline
  private(set) var descriptor: Int32

  @usableFromInline
  let path: String

  @usableFromInline
  init(directory: URL) throws {
    path = directory.appending(path: "LOCK").path
    descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw POSIXFile.posixError("open lock", path: path) }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      let code = errno
      _ = Darwin.close(descriptor)
      descriptor = -1
      if code == EWOULDBLOCK { throw DatabaseError.databaseAlreadyOpen }
      errno = code
      throw POSIXFile.posixError("lock", path: path)
    }
  }

  deinit {
    close()
  }

  @usableFromInline
  func close() {
    guard descriptor >= 0 else { return }
    _ = flock(descriptor, LOCK_UN)
    _ = Darwin.close(descriptor)
    descriptor = -1
  }
}
