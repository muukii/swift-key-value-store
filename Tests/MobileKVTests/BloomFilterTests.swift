import Foundation
import Testing
@testable import KeyValueStore

@Suite("Bloom filter")
struct BloomFilterTests {
  @Test("Inserted keys always match across filter sizes")
  func noFalseNegatives() {
    for keyCount in [0, 1, 2, 10, 100, 1_000] {
      let keys = (0..<keyCount).map(key)
      let filter = BloomFilter.build(keys: keys)

      for key in keys {
        #expect(BloomFilter.mayContain(key, in: filter))
      }
    }
  }

  @Test("Empty filters definitively exclude keys")
  func emptyFilter() {
    let filter = BloomFilter.build(keys: [])

    #expect(!BloomFilter.mayContain(Data("hello".utf8), in: filter))
    #expect(!BloomFilter.mayContain(Data(), in: filter))
  }

  @Test("Default encoding uses approximately ten bits per key")
  func defaultSizeAndProbeCount() {
    let filter = BloomFilter.build(keys: (0..<1_000).map(key))
    let expectedBitByteCount = (1_000 * BloomFilter.defaultBitsPerKey + 7) / 8

    #expect(filter.count == BloomFilter.headerByteCount + expectedBitByteCount + BloomFilter.checksumByteCount)
    #expect(filter[BloomFilter.magic.count] == BloomFilter.formatVersion)
    #expect(filter[BloomFilter.magic.count + 1] == 6)
  }

  @Test("False-positive rate remains below two percent at ten bits per key")
  func falsePositiveRate() throws {
    let filter = BloomFilter.build(keys: (0..<10_000).map(key))
    let reader = try #require(BloomFilter.Reader(encoded: filter))
    let falsePositiveCount = (1_000_000..<1_010_000).reduce(into: 0) { count, value in
      if reader.mayContain(key(value)) {
        count += 1
      }
    }

    #expect(falsePositiveCount < 200)
  }

  @Test("Validated readers can be reused without changing lookup results")
  func reusableReader() throws {
    let keys = (0..<100).map(key)
    let encoded = BloomFilter.build(keys: keys)
    let reader = try #require(BloomFilter.Reader(encoded: encoded))

    for key in keys {
      #expect(reader.mayContain(key))
    }
  }

  @Test("Malformed filters conservatively report a possible match")
  func malformedFiltersDegradeSafely() {
    let key = Data("must-not-be-excluded".utf8)
    let validFilter = BloomFilter.build(keys: [Data("stored".utf8)])

    var wrongMagic = validFilter
    wrongMagic[0] ^= 0xff

    var unknownVersion = validFilter
    unknownVersion[BloomFilter.magic.count] &+= 1

    var invalidProbeCount = validFilter
    invalidProbeCount[BloomFilter.magic.count + 1] = 0

    var corruptBits = validFilter
    corruptBits[BloomFilter.headerByteCount] ^= 0x01

    let truncated = Data(validFilter.dropLast())
    let malformed = [Data(), Data([0x01]), wrongMagic, unknownVersion, invalidProbeCount, corruptBits, truncated]

    for filter in malformed {
      #expect(BloomFilter.mayContain(key, in: filter))
      #expect(BloomFilter.Reader(encoded: filter) == nil)
    }
  }

  private func key(_ value: Int) -> Data {
    var littleEndian = UInt32(value).littleEndian
    return withUnsafeBytes(of: &littleEndian) { Data($0) }
  }
}
