import Foundation
import Testing
@testable import KeyValueStore

@Suite("Manifest")
struct ManifestTests {
  @Test("A manifest snapshot round-trips")
  func roundTrip() throws {
    let directory = FileManager.default.temporaryDirectory
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let manifest = StoreManifest(
      databaseID: 7,
      generation: 3,
      nextFileNumber: 8,
      nextSequence: 22,
      activeWALFileNumbers: [5, 7],
      tables: [
        TableMetadata(
          fileNumber: 6,
          fileByteCount: 1_024,
          maximumSequence: 19,
          smallestKey: Data("a".utf8),
          largestKey: Data("z".utf8)
        ),
      ]
    )
    try manifest.writeAtomically(to: directory)
    #expect(try StoreManifest.read(from: directory.appending(path: "MANIFEST")) == manifest)
  }
}
