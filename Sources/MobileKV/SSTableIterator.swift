import Foundation

/// Iterates one SST in internal-key order while retaining only one decoded
/// block. Compaction bypasses the foreground block cache to avoid evicting hot
/// read blocks with one-time sequential data.
@usableFromInline
final class SSTableInternalIterator {
  @usableFromInline let table: SSTableReader
  @usableFromInline var handleIndex = 0
  @usableFromInline var entries: [InternalEntry] = []
  @usableFromInline var entryIndex = 0

  @usableFromInline
  init(table: SSTableReader) {
    self.table = table
  }

  @usableFromInline
  func next() throws -> InternalEntry? {
    while entryIndex >= entries.count {
      guard handleIndex < table.handles.count else { return nil }
      entries = try table.readBlock(
        table.handles[handleIndex],
        populateCache: false
      )
      handleIndex += 1
      entryIndex = 0
    }
    defer { entryIndex += 1 }
    return entries[entryIndex]
  }
}

/// Performs a k-way merge over sorted SST iterators with O(table count) state.
@usableFromInline
struct MergingInternalIterator {
  @usableFromInline
  struct Element {
    @usableFromInline let entry: InternalEntry
    @usableFromInline let iteratorIndex: Int
  }

  @usableFromInline var iterators: [SSTableInternalIterator]
  @usableFromInline var heap: [Element] = []

  @usableFromInline
  init(
    tables: [SSTableReader],
    shouldContinue: () -> Bool = { true }
  ) throws {
    iterators = tables.map(SSTableInternalIterator.init(table:))
    for index in iterators.indices {
      guard shouldContinue() else { throw CompactionInterruptionSignal.requested }
      if let entry = try iterators[index].next() {
        push(Element(entry: entry, iteratorIndex: index))
      }
    }
  }

  @usableFromInline
  mutating func next() throws -> InternalEntry? {
    guard let element = popMinimum() else { return nil }
    if let nextEntry = try iterators[element.iteratorIndex].next() {
      push(Element(entry: nextEntry, iteratorIndex: element.iteratorIndex))
    }
    return element.entry
  }

  @usableFromInline
  mutating func push(_ element: Element) {
    heap.append(element)
    var child = heap.count - 1
    while child > 0 {
      let parent = (child - 1) / 2
      guard Self.precedes(heap[child], heap[parent]) else { break }
      heap.swapAt(child, parent)
      child = parent
    }
  }

  @usableFromInline
  mutating func popMinimum() -> Element? {
    guard !heap.isEmpty else { return nil }
    if heap.count == 1 { return heap.removeLast() }
    let result = heap[0]
    heap[0] = heap.removeLast()
    var parent = 0
    while true {
      let left = parent * 2 + 1
      guard left < heap.count else { break }
      let right = left + 1
      var child = left
      if right < heap.count, Self.precedes(heap[right], heap[left]) { child = right }
      guard Self.precedes(heap[child], heap[parent]) else { break }
      heap.swapAt(child, parent)
      parent = child
    }
    return result
  }

  @usableFromInline
  static func precedes(_ lhs: Element, _ rhs: Element) -> Bool {
    if lhs.entry.key != rhs.entry.key {
      return lhs.entry.key.lexicographicallyPrecedes(rhs.entry.key)
    }
    if lhs.entry.version.sequence != rhs.entry.version.sequence {
      return lhs.entry.version.sequence > rhs.entry.version.sequence
    }
    return lhs.iteratorIndex < rhs.iteratorIndex
  }
}
