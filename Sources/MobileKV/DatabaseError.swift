import Foundation

/// An error produced while opening or operating a ``Database``.
public enum DatabaseError: Error, Sendable, Equatable, CustomStringConvertible {
  /// The supplied key is empty or exceeds the configured key-size limit.
  case invalidKey

  /// An operation was attempted after the database had been closed.
  case databaseClosed

  /// Another database instance already owns the store directory.
  case databaseAlreadyOpen

  /// A snapshot belongs to a different database instance.
  case invalidSnapshot

  /// Bytes on disk did not satisfy the database format invariants.
  case corruption(String)

  /// The on-disk format was created by an unsupported engine version.
  case incompatibleFormat(found: UInt32, supported: UInt32)

  /// The operating system denied file access because protected data is unavailable.
  case protectedDataUnavailable

  /// A file-system operation failed with a POSIX error code.
  case io(operation: String, path: String, code: Int32)

  /// A write batch exceeded the configured atomic-batch limit.
  case batchTooLarge(actualBytes: Int, limitBytes: Int)

  /// A range's lower bound sorts after its upper bound.
  case invalidRange

  public var description: String {
    switch self {
    case .invalidKey:
      "The key is empty or exceeds the configured size limit."
    case .databaseClosed:
      "The database is closed."
    case .databaseAlreadyOpen:
      "The database directory is already open by another engine instance."
    case .invalidSnapshot:
      "The snapshot belongs to a different database instance."
    case .corruption(let detail):
      "Database corruption: \(detail)"
    case .incompatibleFormat(let found, let supported):
      "Unsupported database format \(found); this build supports \(supported)."
    case .protectedDataUnavailable:
      "The database is unavailable while protected data is locked."
    case .io(let operation, let path, let code):
      "\(operation) failed for \(path) with POSIX error \(code)."
    case .batchTooLarge(let actualBytes, let limitBytes):
      "The atomic batch is \(actualBytes) bytes; the configured limit is \(limitBytes)."
    case .invalidRange:
      "The range lower bound sorts after the upper bound."
    }
  }
}
