import Foundation
import os

@usableFromInline
struct BlockCacheKey: Sendable, Hashable {
  @usableFromInline let tableFileNumber: UInt64
  @usableFromInline let blockOffset: UInt64
}

@usableFromInline
struct BlockCacheMetrics: Sendable {
  @usableFromInline let byteCount: Int
  @usableFromInline let entryCount: Int
  @usableFromInline let hits: UInt64
  @usableFromInline let misses: UInt64
}

/// A hard-limit LRU cache shared by every table version in one database.
@usableFromInline
final class BlockCache: @unchecked Sendable {
  @usableFromInline
  struct Entry: Sendable {
    @usableFromInline let key: BlockCacheKey
    @usableFromInline let data: Data
    @usableFromInline let cost: Int
    @usableFromInline var previousIndex: Int
    @usableFromInline var nextIndex: Int

    @usableFromInline
    init(
      key: BlockCacheKey,
      data: Data,
      cost: Int,
      previousIndex: Int = -1,
      nextIndex: Int = -1
    ) {
      self.key = key
      self.data = data
      self.cost = cost
      self.previousIndex = previousIndex
      self.nextIndex = nextIndex
    }
  }

  @usableFromInline
  struct State: Sendable {
    @usableFromInline var indices: [BlockCacheKey: Int] = [:]
    @usableFromInline var entries: [Entry?] = []
    @usableFromInline var freeIndices: [Int] = []
    @usableFromInline var mostRecentIndex = -1
    @usableFromInline var leastRecentIndex = -1
    @usableFromInline var byteCount = 0
    @usableFromInline var hits: UInt64 = 0
    @usableFromInline var misses: UInt64 = 0
  }

  @usableFromInline let capacity: Int
  @usableFromInline let state = OSAllocatedUnfairLock(initialState: State())

  @usableFromInline
  init(capacity: Int) {
    self.capacity = max(0, capacity)
  }

  @usableFromInline
  func value(for key: BlockCacheKey) -> Data? {
    state.withLock { state in
      guard let index = state.indices[key], let entry = state.entries[index] else {
        state.misses &+= 1
        return nil
      }
      state.hits &+= 1
      moveToMostRecent(index, state: &state)
      return entry.data
    }
  }

  @usableFromInline
  func insert(_ data: Data, for key: BlockCacheKey) {
    guard capacity > 0 else { return }
    let cost = Self.cost(of: data)
    guard cost <= capacity else { return }

    state.withLock { state in
      if let existingIndex = state.indices[key] {
        moveToMostRecent(existingIndex, state: &state)
        return
      }

      let index: Int
      if let recycledIndex = state.freeIndices.popLast() {
        index = recycledIndex
      } else {
        index = state.entries.count
        state.entries.append(nil)
      }
      state.entries[index] = Entry(
        key: key,
        data: data,
        cost: cost,
        nextIndex: state.mostRecentIndex
      )
      state.indices[key] = index
      state.byteCount += cost
      if state.mostRecentIndex >= 0 {
        state.entries[state.mostRecentIndex]!.previousIndex = index
      }
      state.mostRecentIndex = index
      if state.leastRecentIndex < 0 { state.leastRecentIndex = index }

      while state.byteCount > capacity, state.leastRecentIndex >= 0 {
        remove(at: state.leastRecentIndex, state: &state)
      }
    }
  }

  @usableFromInline
  func removeAll() {
    state.withLock { state in
      state.indices.removeAll(keepingCapacity: false)
      state.entries.removeAll(keepingCapacity: false)
      state.freeIndices.removeAll(keepingCapacity: false)
      state.mostRecentIndex = -1
      state.leastRecentIndex = -1
      state.byteCount = 0
    }
  }

  @usableFromInline
  func removeTables(fileNumbers: Set<UInt64>) {
    guard !fileNumbers.isEmpty else { return }
    state.withLock { state in
      let victimIndices = state.indices.compactMap { key, index in
        fileNumbers.contains(key.tableFileNumber) ? index : nil
      }
      for index in victimIndices { remove(at: index, state: &state) }
    }
  }

  @usableFromInline
  func metrics() -> BlockCacheMetrics {
    state.withLock { state in
      BlockCacheMetrics(
        byteCount: state.byteCount,
        entryCount: state.indices.count,
        hits: state.hits,
        misses: state.misses
      )
    }
  }

  @usableFromInline
  func moveToMostRecent(_ index: Int, state: inout State) {
    guard state.mostRecentIndex != index, let entry = state.entries[index] else { return }
    if entry.previousIndex >= 0 {
      state.entries[entry.previousIndex]!.nextIndex = entry.nextIndex
    }
    if entry.nextIndex >= 0 {
      state.entries[entry.nextIndex]!.previousIndex = entry.previousIndex
    }
    if state.leastRecentIndex == index {
      state.leastRecentIndex = entry.previousIndex
    }

    state.entries[index]!.previousIndex = -1
    state.entries[index]!.nextIndex = state.mostRecentIndex
    if state.mostRecentIndex >= 0 {
      state.entries[state.mostRecentIndex]!.previousIndex = index
    }
    state.mostRecentIndex = index
  }

  @usableFromInline
  func remove(at index: Int, state: inout State) {
    guard let entry = state.entries[index] else { return }
    if entry.previousIndex >= 0 {
      state.entries[entry.previousIndex]!.nextIndex = entry.nextIndex
    }
    if entry.nextIndex >= 0 {
      state.entries[entry.nextIndex]!.previousIndex = entry.previousIndex
    }
    if state.mostRecentIndex == index { state.mostRecentIndex = entry.nextIndex }
    if state.leastRecentIndex == index { state.leastRecentIndex = entry.previousIndex }
    state.indices.removeValue(forKey: entry.key)
    state.byteCount -= entry.cost
    state.entries[index] = nil
    state.freeIndices.append(index)
  }

  @usableFromInline
  static func cost(of data: Data) -> Int {
    data.count + 64
  }
}
