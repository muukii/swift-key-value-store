import Foundation

@usableFromInline
struct VersionedValue: Sendable, Equatable {
  @usableFromInline
  let sequence: UInt64

  /// `nil` represents a tombstone. An empty `Data` remains a valid stored value.
  @usableFromInline
  let value: Data?
}

@usableFromInline
enum LookupResult: Sendable, Equatable {
  case notFound
  case deleted(sequence: UInt64)
  case value(Data, sequence: UInt64)
}

extension LookupResult {
  @usableFromInline
  var sequence: UInt64? {
    switch self {
    case .notFound: nil
    case .deleted(let sequence), .value(_, let sequence): sequence
    }
  }
}

@usableFromInline
struct InternalEntry: Sendable, Equatable {
  @usableFromInline
  let key: Data

  @usableFromInline
  let version: VersionedValue
}

/// A bytewise skip list optimized for the overwhelmingly common one-version
/// and ascending-insert paths.
@usableFromInline
final class Memtable: @unchecked Sendable {
  @usableFromInline
  static let maximumHeight = 12

  /// One skip-list node.
  ///
  /// Fixed link fields avoid allocating a separate Swift array per key. The
  /// newest version also lives inline; an older-version array is allocated only
  /// when a key is actually overwritten.
  @usableFromInline
  final class Node {
    @usableFromInline let key: Data?
    @usableFromInline var newestVersion: VersionedValue?
    @usableFromInline var olderVersions: [VersionedValue]?

    @usableFromInline var next0: Node?
    @usableFromInline var next1: Node?
    @usableFromInline var next2: Node?
    @usableFromInline var next3: Node?
    @usableFromInline var next4: Node?
    @usableFromInline var next5: Node?
    @usableFromInline var next6: Node?
    @usableFromInline var next7: Node?
    @usableFromInline var next8: Node?
    @usableFromInline var next9: Node?
    @usableFromInline var next10: Node?
    @usableFromInline var next11: Node?

    @usableFromInline
    init(key: Data?, version: VersionedValue?) {
      self.key = key
      self.newestVersion = version
    }

    @inline(__always)
    @usableFromInline
    func next(at level: Int) -> Node? {
      switch level {
      case 0: next0
      case 1: next1
      case 2: next2
      case 3: next3
      case 4: next4
      case 5: next5
      case 6: next6
      case 7: next7
      case 8: next8
      case 9: next9
      case 10: next10
      default: next11
      }
    }

    @inline(__always)
    @usableFromInline
    func setNext(_ node: Node?, at level: Int) {
      switch level {
      case 0: next0 = node
      case 1: next1 = node
      case 2: next2 = node
      case 3: next3 = node
      case 4: next4 = node
      case 5: next5 = node
      case 6: next6 = node
      case 7: next7 = node
      case 8: next8 = node
      case 9: next9 = node
      case 10: next10 = node
      default: next11 = node
      }
    }

    @inline(__always)
    @usableFromInline
    func append(_ version: VersionedValue) {
      if let newestVersion {
        if olderVersions == nil {
          olderVersions = [newestVersion]
        } else {
          olderVersions!.append(newestVersion)
        }
      }
      newestVersion = version
    }

    @usableFromInline
    func visibleVersion(at sequence: UInt64) -> VersionedValue? {
      if let newestVersion, newestVersion.sequence <= sequence { return newestVersion }
      guard let olderVersions else { return nil }
      return olderVersions.reversed().first { $0.sequence <= sequence }
    }

    @usableFromInline
    func appendVersionsDescending(to output: inout [InternalEntry]) {
      guard let key else { return }
      if let newestVersion { output.append(InternalEntry(key: key, version: newestVersion)) }
      if let olderVersions {
        for version in olderVersions.reversed() {
          output.append(InternalEntry(key: key, version: version))
        }
      }
    }
  }

  /// A stack value holding one predecessor or tail for every supported level.
  @usableFromInline
  struct NodePath {
    @usableFromInline var node0: Node
    @usableFromInline var node1: Node
    @usableFromInline var node2: Node
    @usableFromInline var node3: Node
    @usableFromInline var node4: Node
    @usableFromInline var node5: Node
    @usableFromInline var node6: Node
    @usableFromInline var node7: Node
    @usableFromInline var node8: Node
    @usableFromInline var node9: Node
    @usableFromInline var node10: Node
    @usableFromInline var node11: Node

    @usableFromInline
    init(repeating node: Node) {
      node0 = node
      node1 = node
      node2 = node
      node3 = node
      node4 = node
      node5 = node
      node6 = node
      node7 = node
      node8 = node
      node9 = node
      node10 = node
      node11 = node
    }

    @inline(__always)
    @usableFromInline
    subscript(level: Int) -> Node {
      get {
        switch level {
        case 0: node0
        case 1: node1
        case 2: node2
        case 3: node3
        case 4: node4
        case 5: node5
        case 6: node6
        case 7: node7
        case 8: node8
        case 9: node9
        case 10: node10
        default: node11
        }
      }
      set {
        switch level {
        case 0: node0 = newValue
        case 1: node1 = newValue
        case 2: node2 = newValue
        case 3: node3 = newValue
        case 4: node4 = newValue
        case 5: node5 = newValue
        case 6: node6 = newValue
        case 7: node7 = newValue
        case 8: node8 = newValue
        case 9: node9 = newValue
        case 10: node10 = newValue
        default: node11 = newValue
        }
      }
    }
  }

  @usableFromInline
  let head = Node(key: nil, version: nil)

  @usableFromInline
  lazy var tails = NodePath(repeating: head)

  @usableFromInline
  var lastNode: Node?

  @usableFromInline
  var height = 1

  @usableFromInline
  var randomState: UInt64 = 0x9e3779b97f4a7c15

  @usableFromInline
  var approximateByteCount = 0

  @usableFromInline
  var maximumSequence: UInt64 = 0

  @usableFromInline
  var isEmpty: Bool { head.next0 == nil }

  @usableFromInline
  init() {}

  @usableFromInline
  func apply(_ mutations: [ValueMutation], firstSequence: UInt64) {
    for (index, mutation) in mutations.enumerated() {
      let sequence = firstSequence + UInt64(index)
      switch mutation {
      case .put(let key, let value):
        insert(key: key, version: VersionedValue(sequence: sequence, value: value))
        approximateByteCount += key.count + value.count + 32
      case .delete(let key):
        insert(key: key, version: VersionedValue(sequence: sequence, value: nil))
        approximateByteCount += key.count + 24
      }
      maximumSequence = max(maximumSequence, sequence)
    }
  }

  @usableFromInline
  func lookup(_ key: Data, at sequence: UInt64) -> LookupResult {
    guard let node = findGreaterThanOrEqual(to: key), node.key == key,
          let version = node.visibleVersion(at: sequence) else {
      return .notFound
    }
    if let value = version.value { return .value(value, sequence: version.sequence) }
    return .deleted(sequence: version.sequence)
  }

  @usableFromInline
  func visibleEntries(
    from lowerBound: Data?,
    to upperBound: Data?,
    at sequence: UInt64,
    limit: Int
  ) -> [DatabaseEntry] {
    var node = lowerBound.flatMap(findGreaterThanOrEqual(to:)) ?? head.next0
    var result: [DatabaseEntry] = []
    result.reserveCapacity(min(limit, 256))

    while let current = node, result.count < limit {
      guard let key = current.key else { break }
      if let upperBound, !key.lexicographicallyPrecedes(upperBound) { break }
      if let value = current.visibleVersion(at: sequence)?.value {
        result.append(DatabaseEntry(key: key, value: value))
      }
      node = current.next0
    }
    return result
  }

  @usableFromInline
  func allInternalEntries() -> [InternalEntry] {
    internalEntries(from: nil, to: nil)
  }

  /// Visits entries in SST internal-key order without materializing a copy.
  @usableFromInline
  func forEachInternalEntry(
    _ body: (InternalEntry) throws -> Void
  ) rethrows {
    var node = head.next0
    while let current = node {
      if let key = current.key {
        if let newestVersion = current.newestVersion {
          try body(InternalEntry(key: key, version: newestVersion))
        }
        if let olderVersions = current.olderVersions {
          for version in olderVersions.reversed() {
            try body(InternalEntry(key: key, version: version))
          }
        }
      }
      node = current.next0
    }
  }

  @usableFromInline
  func internalEntries(from lowerBound: Data?, to upperBound: Data?) -> [InternalEntry] {
    var result: [InternalEntry] = []
    var node = lowerBound.flatMap(findGreaterThanOrEqual(to:)) ?? head.next0
    while let current = node {
      guard let key = current.key else { break }
      if let upperBound, !key.lexicographicallyPrecedes(upperBound) { break }
      current.appendVersionsDescending(to: &result)
      node = current.next0
    }
    return result
  }

  @usableFromInline
  func insert(key: Data, version: VersionedValue) {
    if let lastNode, lastNode.key == key {
      lastNode.append(version)
      return
    }
    if lastNode == nil || lastNode!.key!.lexicographicallyPrecedes(key) {
      appendAtEnd(key: key, version: version)
      return
    }

    var previous = NodePath(repeating: head)
    var cursor = head
    for level in stride(from: height - 1, through: 0, by: -1) {
      while let next = cursor.next(at: level),
            let nextKey = next.key,
            nextKey.lexicographicallyPrecedes(key) {
        cursor = next
      }
      previous[level] = cursor
    }

    if let existing = previous[0].next0, existing.key == key {
      existing.append(version)
      return
    }

    let nodeHeight = randomHeight()
    if nodeHeight > height {
      for level in height..<nodeHeight { previous[level] = head }
      height = nodeHeight
    }
    let node = Node(key: key, version: version)
    for level in 0..<nodeHeight {
      node.setNext(previous[level].next(at: level), at: level)
      previous[level].setNext(node, at: level)
    }
  }

  @inline(__always)
  @usableFromInline
  func appendAtEnd(key: Data, version: VersionedValue) {
    let nodeHeight = randomHeight()
    let node = Node(key: key, version: version)
    for level in 0..<nodeHeight {
      tails[level].setNext(node, at: level)
      tails[level] = node
    }
    height = max(height, nodeHeight)
    lastNode = node
  }

  @usableFromInline
  func findGreaterThanOrEqual(to key: Data) -> Node? {
    var cursor = head
    for level in stride(from: height - 1, through: 0, by: -1) {
      while let next = cursor.next(at: level),
            let nextKey = next.key,
            nextKey.lexicographicallyPrecedes(key) {
        cursor = next
      }
    }
    return cursor.next0
  }

  @inline(__always)
  @usableFromInline
  func randomHeight() -> Int {
    randomState ^= randomState << 13
    randomState ^= randomState >> 7
    randomState ^= randomState << 17
    var candidate = randomState
    var result = 1
    while result < Self.maximumHeight, candidate & 0x3 == 0 {
      result += 1
      candidate >>= 2
    }
    return result
  }
}
