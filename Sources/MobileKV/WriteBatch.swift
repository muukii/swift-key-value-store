import Foundation

/// A sequence of mutations committed atomically to a ``Database``.
public struct WriteBatch: Sendable {
  @usableFromInline
  enum Operation: Sendable {
    case put(key: Data, value: Data)
    case delete(key: Data)
  }

  @usableFromInline
  var operations: [Operation] = []

  /// Creates an empty write batch.
  public init() {}

  /// The number of mutations in the batch.
  public var count: Int { operations.count }

  /// Whether the batch contains no mutations.
  public var isEmpty: Bool { operations.isEmpty }

  /// Appends a value assignment to the batch.
  ///
  /// The batch consumes both buffers so temporary `Data` values can transfer
  /// their storage without an otherwise redundant retain/release pair. Swift
  /// inserts a copy automatically when the caller uses either value afterward.
  public mutating func put(_ value: consuming Data, forKey key: consuming Data) {
    operations.append(.put(key: key, value: value))
  }

  /// Appends a key deletion to the batch.
  ///
  /// Consuming the key permits its storage to move directly into the operation.
  public mutating func delete(_ key: consuming Data) {
    operations.append(.delete(key: key))
  }
}
