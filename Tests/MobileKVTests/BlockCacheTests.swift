import Foundation
import Testing
@testable import KeyValueStore

@Suite("Block cache")
struct BlockCacheTests {
  @Test("The cache obeys its hard byte limit and updates recency")
  func boundedLRU() {
    let block = Data(repeating: 1, count: 128)
    let cost = BlockCache.cost(of: block)
    let cache = BlockCache(capacity: cost * 2)
    let a = BlockCacheKey(tableFileNumber: 1, blockOffset: 10)
    let b = BlockCacheKey(tableFileNumber: 1, blockOffset: 20)
    let c = BlockCacheKey(tableFileNumber: 1, blockOffset: 30)

    cache.insert(block, for: a)
    cache.insert(block, for: b)
    #expect(cache.value(for: a) != nil)
    cache.insert(block, for: c)

    #expect(cache.value(for: a) != nil)
    #expect(cache.value(for: b) == nil)
    #expect(cache.value(for: c) != nil)
    #expect(cache.metrics().byteCount <= cost * 2)
  }

  @Test("Releasing cached blocks returns charged memory to zero")
  func releaseAll() {
    let cache = BlockCache(capacity: 1_024)
    cache.insert(
      Data("cached block".utf8),
      for: BlockCacheKey(tableFileNumber: 2, blockOffset: 16)
    )
    #expect(cache.metrics().byteCount > 0)
    cache.removeAll()
    #expect(cache.metrics().byteCount == 0)
  }
}
