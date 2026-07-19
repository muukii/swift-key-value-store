import Foundation
import os

/// An immutable set of tables captured by readers before file I/O begins.
///
/// Replacing the current version never invalidates an in-flight read. Obsolete
/// file numbers are deleted only after every reader releases this version.
@usableFromInline
final class TableVersion: @unchecked Sendable {
  @usableFromInline
  struct ObsoleteState: Sendable {
    @usableFromInline var fileNumbers: [UInt64] = []
  }

  @usableFromInline let tables: [SSTableReader]
  @usableFromInline let directoryURL: URL
  @usableFromInline let obsolete = OSAllocatedUnfairLock(initialState: ObsoleteState())

  @usableFromInline
  init(tables: [SSTableReader], directoryURL: URL) {
    self.tables = tables
    self.directoryURL = directoryURL
  }

  @usableFromInline
  func markObsolete(fileNumbers: [UInt64]) {
    obsolete.withLock { state in
      state.fileNumbers = fileNumbers
    }
  }

  deinit {
    let fileNumbers = obsolete.withLock { $0.fileNumbers }
    for fileNumber in fileNumbers {
      try? FileManager.default.removeItem(
        at: directoryURL.appending(path: Database.tableFileName(fileNumber))
      )
    }
  }
}
