import Foundation
import Testing
@testable import KeyValueStore

@Suite("Memtable")
struct MemtableTests {
  @Test("Lookup and scan observe sequence boundaries and tombstones")
  func sequenceVisibility() {
    let table = Memtable()
    let a = Data("a".utf8)
    let b = Data("b".utf8)
    table.apply([.put(key: a, value: Data("one".utf8))], firstSequence: 1)
    table.apply([.put(key: b, value: Data("two".utf8))], firstSequence: 2)
    table.apply([.delete(key: a)], firstSequence: 3)

    #expect(table.lookup(a, at: 1) == .value(Data("one".utf8), sequence: 1))
    #expect(table.lookup(a, at: 3) == .deleted(sequence: 3))
    #expect(table.visibleEntries(from: nil, to: nil, at: 2, limit: 10).map(\.key) == [a, b])
    #expect(table.visibleEntries(from: nil, to: nil, at: 3, limit: 10).map(\.key) == [b])
  }
}
