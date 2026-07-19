import Foundation
import Testing
@testable import KeyValueStore

@Suite("Binary coding")
struct BinaryCodingTests {
  @Test("Varints round-trip their boundary values")
  func varintRoundTrip() {
    let values: [UInt64] = [0, 1, 127, 128, 255, 16_384, UInt64(UInt32.max), UInt64.max]
    var writer = BinaryWriter()
    for value in values { writer.appendVarint(value) }

    var reader = BinaryReader(data: writer.data)
    let decoded = values.map { _ in reader.readVarint() }
    #expect(decoded == values.map(Optional.some))
    #expect(reader.remainingByteCount == 0)
  }

  @Test("CRC32C matches the Castagnoli check value")
  func crcCheckValue() {
    #expect(CRC32C.checksum(Data("123456789".utf8)) == 0xe306_9283)
  }
}
