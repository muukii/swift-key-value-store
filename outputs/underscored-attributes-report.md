# Swift Underscored Attributes Validation Report

Date measured: 2026-07-20
Scope: MobileKV, Apple Swift 6.4 / 6.3, arm64 macOS Release builds

Naming note: this report was recorded before the public Swift module was renamed to `KeyValueStore`. Historical `MobileKV` labels and measured object-file names are retained as provenance.

## Conclusion

We rejected the broad application of underscored attributes. As the official Swift documentation warns, optimizer contracts whose semantics cannot be guaranteed manually can compromise correctness.

We adopted only the following two uses:

1. Release diagnostics from `@_assemblyVision` identified allocations, copies, and non-inlined calls remaining in the SST point-lookup path.
2. We restricted `@_noLocks + @inline(__always)` to small primitives that operate only on raw bytes, making the compiler check that future changes do not introduce allocations or locks.

For the ownership optimization that produced a measurable performance improvement, we used the stable `consuming` modifier on `WriteBatch.put/delete` rather than an underscored spelling.

## Decision by Feature

| Feature | Decision | Rationale |
|---|---|---|
| `@_assemblyVision` | Diagnostics only | Exposes source-level runtime hazards and inlining cost/benefit information in optimized Release code |
| `@_noLocks` | Adopted only on raw leaf functions | Lets the compiler check the allocation- and lock-free invariant; it does not directly improve speed |
| `consuming` | Adopted for `WriteBatch` | Stable ownership modifier; eliminated unnecessary retain/release operations from generated code |
| `@_transparent` | Rejected | Forces inlining before diagnostics even under `-Onone`; its debug semantics and body-freezing behavior do not fit this use case |
| `@_specialize` | Rejected | Release WMO already generated the required `Array` / `ArraySlice` specializations |
| `@_optimize(speed)` | Rejected | Redundant because Release builds already use speed optimization |
| `@_effects(...)` | Rejected | Violating the contract, including assumptions involving `Data` ARC/COW calling conventions, produces undefined behavior |
| `@_semantics` | Rejected | This code does not implement standard-library semantics recognized by the Swift optimizer, so the attribute cannot serve as an arbitrary optimization directive |
| `@_borrowed` / `@_owned` | Rejected | These attributes do not express parameter ownership, and `@_owned` also required an experimental feature flag |
| `@_alwaysEmitIntoClient` | Rejected | Client-side calls disappeared, but the median paired engine-throughput ratio across nine pairs improved by only about 1.45%, while median stable throughput regressed by about 0.94% |
| `@export(implementation)` | Rejected | This is the formalized version of the preceding attribute; the measured benefit did not meet the acceptance threshold |

## Implemented Changes

- Added `RawBinaryReader`, which reads an SST data block only within the scope of `Data.withUnsafeBytes`.
- After validating the ordering and range of every restart offset, read the offsets in place from the end of the block instead of copying them into an array.
- During binary search, compare restart keys directly with the target key's raw bytes instead of copying them into temporary `Data` values.
- Reuse owned `Data` only during the linear scan of prefix-compressed keys, where each subsequent entry refers to the previous key.
- Copy into owned `Data` only when returning a value.
- Added boundary tests for malformed entry headers, restart metadata, value lengths, tombstones, and unknown kinds.

## Isolated A/B Measurement

Conditions: 100,000 entries, 1,024-byte values, mmap `readrandom`, the same store, and nine AB/BA pairs after warmup.

| Metric | Before | Raw parser | Difference |
|---|---:|---:|---:|
| Median engine throughput | 689,250 ops/s | 813,874 ops/s | +18.1% |
| Median paired ratio | — | — | +16.9% |
| p50 | 1.416 µs | 1.167 µs | -17.6% |
| `MobileKV.o __text` | 235,956 bytes | 238,192 bytes | +0.95% |
| Benchmark executable | Baseline | +4,336 bytes | +0.55% |

This is not an isolated effect of `@_noLocks`. It is the result of the parser design as a whole, including allocation removal, borrowed raw-byte comparison, and consolidated bounds validation.

For `consuming` on `WriteBatch.put/delete`, an 11-pair AB/BA test with 1,000,000 entries, 64-byte values, and batches of 100 improved the median paired foreground-throughput ratio by about 2.05%. Ten of the 11 pairs improved. p50 and p95 decreased by about 1.7% and 4.0%, respectively, while stable throughput was effectively unchanged.

## Final Source Compared with LevelDB

Conditions: 100,000 entries, 1,024-byte values, a naturally closed store, checksum verification enabled, and a warm OS page cache. The mmap random-read comparison used 11 pairs in alternating MobileKV -> LevelDB and LevelDB -> MobileKV order (ML/LM).

| Metric | MobileKV | LevelDB | MobileKV / LevelDB |
|---|---:|---:|---:|
| mmap random-read throughput | 726,791 ops/s | 616,858 ops/s | 1.178x |
| p50 | 1.292 µs | 1.500 µs | 13.9% lower |
| p95 | 1.959 µs | 2.167 µs | 9.6% lower |
| p99 | 2.542 µs | 2.917 µs | 12.9% lower |
| Peak RSS | 134.91 MB | 114.13 MB | 1.18x |

MobileKV outperformed LevelDB in all 11 pairs, with a median paired ratio of approximately 1.174x. However, mmap peak RSS was about 18% higher, so the mobile default remains bounded `pread` with a block cache.

## Correctness and Compatibility

- Swift 6.4 Release: 37 tests across 12 suites passed
- Swift 6.3 Release: 37 tests across 12 suites passed
- AddressSanitizer: 37 tests passed
- ThreadSanitizer: 37 tests passed
- Xcode MCP: the build for iPhone 17 Pro / iOS 27.0 Simulator succeeded with no errors or warnings
- Crash recovery: all 20,000 acknowledged records were reopened and verified in each of 10 runs, for 200,000 records in total
- No change to the on-disk format
- Existing direct call sites remain source-compatible. If a caller uses a value after passing it to a `consuming` parameter, Swift inserts a copy. A binary framework that has already been distributed requires ABI revalidation that includes ownership conventions

The semantics of underscored attributes may change in future toolchains. Because `@_noLocks` is localized to raw leaf functions, a future compilation failure or code-generation change requires re-auditing only those leaves.

## References

- [Swift Underscored Attributes Reference](https://github.com/swiftlang/swift/blob/main/docs/ReferenceGuides/UnderscoredAttributes.md)
- [Swift `@_transparent` semantics](https://github.com/swiftlang/swift/blob/main/docs/TransparentAttr.md)
- [SE-0377: `borrowing` and `consuming` parameter ownership modifiers](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0377-parameter-ownership-modifiers.md)
- [SE-0497: Controlling function definition visibility in clients](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0497-definition-visibility.md)
