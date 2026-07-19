import Foundation

/// Selects the iOS Data Protection class inherited by database files.
public enum DatabaseFileProtection: Sendable {
  /// Makes files available only while the device is unlocked.
  case complete

  /// Allows an already-open file to remain usable after the device locks.
  case completeUnlessOpen

  /// Makes files available after the first unlock following a reboot.
  ///
  /// This is the default because applications can safely reopen their store for
  /// ordinary background work after the user has unlocked the device once.
  case completeUntilFirstAuthentication

  /// Disables Data Protection for this database directory.
  case none
}

/// Applies mobile file attributes at the directory boundary.
@usableFromInline
enum MobileStoragePolicy {
  @usableFromInline
  static func apply(
    to directoryURL: URL,
    profile: StorageProfile,
    protection: DatabaseFileProtection
  ) throws {
    do {
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o700],
        ofItemAtPath: directoryURL.path
      )

      // Canonical user data participates in backup; rebuildable indexes and
      // caches do not consume the user's backup quota.
      var resourceValues = URLResourceValues()
      resourceValues.isExcludedFromBackup = profile == .rebuildableCache
      var mutableDirectoryURL = directoryURL
      try mutableDirectoryURL.setResourceValues(resourceValues)

#if os(iOS)
      let protectionType: FileProtectionType = switch protection {
      case .complete: .complete
      case .completeUnlessOpen: .completeUnlessOpen
      case .completeUntilFirstAuthentication: .completeUntilFirstUserAuthentication
      case .none: .none
      }
      try FileManager.default.setAttributes(
        [.protectionKey: protectionType],
        ofItemAtPath: directoryURL.path
      )
#endif
    } catch {
      let code = Int32(clamping: (error as NSError).code)
      throw DatabaseError.io(
        operation: "configure storage policy",
        path: directoryURL.path,
        code: code
      )
    }
  }
}
