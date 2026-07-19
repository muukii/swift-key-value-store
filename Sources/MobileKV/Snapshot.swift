import Foundation

/// A stable sequence boundary used for repeatable reads.
///
/// A snapshot is meaningful only for the database that created it. Keeping the
/// object alive retains older key versions until compaction can safely discard
/// them. Releasing the last reference releases that retention automatically.
public final class Snapshot: @unchecked Sendable, Hashable {
  package let sequence: UInt64
  package let databaseID: UInt64
  package let token: UInt64
  package weak var owner: Database?

  package init(sequence: UInt64, databaseID: UInt64, token: UInt64, owner: Database) {
    self.sequence = sequence
    self.databaseID = databaseID
    self.token = token
    self.owner = owner
  }

  deinit {
    owner?.releaseSnapshot(token: token)
  }

  public static func == (lhs: Snapshot, rhs: Snapshot) -> Bool {
    lhs === rhs
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(ObjectIdentifier(self))
  }
}

/// A key-value pair returned by an ordered range scan.
public struct DatabaseEntry: Sendable, Equatable {
  /// The bytewise-ordered key.
  public let key: Data

  /// The value visible at the scan's snapshot boundary.
  public let value: Data

  public init(key: Data, value: Data) {
    self.key = key
    self.value = value
  }
}
