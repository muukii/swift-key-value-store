# KeyValueStore

KeyValueStore is an LSM-tree key-value store with a Swift API, designed for private, persistent data within iOS apps. It implements a WAL, a memtable, SSTs, snapshots, flushing, compaction, and crash recovery.

On one Apple Silicon macOS host, KeyValueStore reported higher median engine throughput than LevelDB for buffered sequential fill, mmap random reads, a warm mixed read/write workload, and a three-run strict-durability fill. It was not better under every configuration or metric: the mobile-default buffered random-read mode was slower, mmap and mixed workloads used more peak resident memory, and mixed p50/p95 latency was higher. See [macOS host benchmark results](#macos-host-benchmark-results) for the measured values and limitations.

These are product-level measurements from one Mac, not evidence of physical-iPhone performance. Energy use, thermal throttling, device-flash behavior, background execution, and long-running operation on iPhone remain unmeasured.

The Swift package, library product, and importable module are all named `KeyValueStore`. The CLI product names and benchmark JSON engine identifier retain the historical `mobilekv-*` / `MobileKV` names so existing scripts and published measurements remain comparable. The existing `MobileKVDemo` app identity is also retained to preserve its bundle and store continuity.

## Supported environments

- Swift 6 (verified with Swift 6.3 / 6.4)
- iOS 17 or later
- macOS 14 or later
- Swift Package Manager

## macOS host benchmark results

The following values are the reported medians from the July 20, 2026 host run. The public package is now named `KeyValueStore`; the benchmark report and JSON retain the historical `MobileKV` engine identifier.

| Item | Configuration |
|---|---|
| Hardware | MacBook Pro, Apple M5 Pro, 18 cores (6 Super + 12 Performance), 64 GB memory |
| OS | macOS 26.5 |
| Toolchain | Swift 6.4 (`swiftlang-6.4.0.25.4`); Xcode 27 beta 3 (`27A5218g`) |
| KeyValueStore build | Release, optimization enabled |
| LevelDB | Commit `7ee830d02b623e8ffe0b95d59a74db1e58da04c5`, Release |

`Engine throughput` times calls to each engine's public API. `Open/workload/close throughput` also includes opening the database, the selected maintenance policy, and stable completion of close; it is not a long-running steady-state measurement. Values are logical operations per second.

| Workload and metric | Reported samples | KeyValueStore | LevelDB | KeyValueStore / LevelDB |
|---|---:|---:|---:|---:|
| Buffered sequential fill — engine | 5 runs | 1,280,326 ops/s | 261,849 ops/s | 4.89x |
| Buffered sequential fill — open/workload/close | 5 runs | 461,699 ops/s | 243,124 ops/s | 1.90x |
| Random read — mmap engine | 11 alternating pairs | 726,791 ops/s | 616,858 ops/s | 1.178x |
| Random read — buffered engine | 7 KeyValueStore runs; LevelDB median above | 480,899 ops/s | 616,858 ops/s | 0.780x |
| Warm mixed read/write — mmap engine | 5 runs | 224,179 ops/s | 149,052 ops/s | 1.50x |
| Strict sequential fill — engine | 3 runs | 28,005 ops/s | 26,213 ops/s | 1.07x |
| Strict sequential fill — open/workload/close | 3 runs | 26,936 ops/s | 24,865 ops/s | 1.08x |

Peak RSS is process-lifetime `ru_maxrss`, not a steady working-set measurement. Storage is measured after close. The report records both in approximate decimal MB.

| Workload and configuration | KeyValueStore peak RSS | LevelDB peak RSS | KeyValueStore storage | LevelDB storage |
|---|---:|---:|---:|---:|
| Buffered sequential fill | 37.99 MB | 19.55 MB | 106.493 MB | 110.379 MB |
| Random read — mmap | 134.91 MB | 114.13 MB | — | — |
| Random read — buffered | 40.63 MB | 114.13 MB | — | — |
| Warm mixed read/write — mmap | 155.25 MB | 131.06 MB | 128.07 MB | 133.07 MB |
| Strict sequential fill | 11.94 MB | 12.16 MB | 10.608 MB | 10.593 MB |

Important interpretations:

- The 1.178x mmap result is the ratio of the two reported medians. The median of the 11 within-pair ratios was 1.174x, and KeyValueStore was faster in all 11 alternating pairs.
- The default buffered random-read mode achieved 0.780x LevelDB's throughput while using approximately 0.36x its peak RSS. mmap is faster but opt-in because its resident pages are not bounded by the block-cache limit.
- The warm mixed workload achieved 1.50x aggregate throughput. The report's runner-specific percentiles show 44.6% higher p50 and 30.0% higher p95 latency, but 24.9% lower p99 latency; peak RSS was 18.5% higher.
- The strict-durability advantage is provisional. It is based on only three runs and a 6.8% engine-throughput margin, which is too little evidence for a conclusive claim.

### Measurement scope and caveats

- Standard workloads use 100,000 deterministic 16-byte keys, 1,024-byte values, and seed 24,301. Fill uses batches of 100 writes; read and mixed latency samples contain one operation. Strict fill uses 10,000 entries and 100-write batches.
- Both engines use a 4 MiB write buffer, an 8 MiB read cache, approximately 4 KiB data blocks, a 10-bit-per-key Bloom filter, disabled compression, and checksum verification. Runs use natural close rather than a benchmark-only forced compaction.
- Fill, random-read, and mixed runs use buffered durability. Strict fill uses KeyValueStore `.strict` (`F_FULLFSYNC`) and LevelDB synchronous writes.
- Read and mixed measurements start a fresh process with a warm OS page cache; they are not cold reads from device storage. Mixed uses a 70% get, 20% put, and 10% delete trace.
- KeyValueStore uses ARMv8 hardware CRC32C on this host. The pinned upstream LevelDB build uses its portable CRC implementation without the optional Google CRC32C library. This is a product comparison, not an equal-CRC or Swift-versus-C++ microbenchmark.
- The Swift and C runners use slightly different percentile-rank formulas, so detailed runner-reported latency values remain in the full report rather than serving as the primary cross-engine result here.
- Raw per-run files for the final cross-engine measurement are not tracked. These tables reproduce the summarized medians preserved in the report and cannot be independently recomputed from committed raw data.
- No physical-iPhone throughput, energy, thermal, flash-storage, background-execution, or long-running soak result is claimed.

See [the complete benchmark report](outputs/benchmark-report.md) for workload-specific latency, file-count, storage, and methodology details.

## Installation

Add the repository and the `KeyValueStore` product to your package manifest.

```swift
dependencies: [
  .package(
    url: "https://github.com/muukii/swift-key-value-store.git",
    branch: "main"
  )
],
targets: [
  .target(
    name: "MyApp",
    dependencies: [
      .product(
        name: "KeyValueStore",
        package: "swift-key-value-store"
      )
    ]
  )
]
```

There is no versioned release yet. Pin a revision instead of tracking `main` in a production application until the first release is tagged.

```swift
import KeyValueStore
```

## Usage

### Open a mobile store

Store canonical application data under Application Support. `Database.open` creates the directory, applies the selected backup policy and, on iOS, the selected Data Protection policy, recovers existing state, and acquires an advisory directory lock.

```swift
import Foundation
import KeyValueStore

let storeURL = FileManager.default.urls(
  for: .applicationSupportDirectory,
  in: .userDomainMask
)[0].appending(path: "ApplicationStore", directoryHint: .isDirectory)

let database = try Database.open(
  at: storeURL,
  options: DatabaseOptions(
    durability: .barrier,
    storageProfile: .userData,
    fileProtection: .completeUntilFirstAuthentication,
    blockCacheByteLimit: 8 * 1_024 * 1_024,
    sstableReadMode: .buffered
  )
)
```

Keep one long-lived `Database` for each directory and call `close()` when its owning service is torn down. Opening the same directory through a second instance fails with `DatabaseError.databaseAlreadyOpen`.

The defaults are intended for an app-private mobile store:

| Concern | Default | Meaning |
|---|---|---|
| Durability | `.barrier` | Orders writes with `F_BARRIERFSYNC`, falling back to `fsync` |
| Storage profile | `.userData` | Treats the database as canonical data that participates in backup |
| File protection | `.completeUntilFirstAuthentication` | Allows normal background reopening after the first device unlock |
| Memtable | 4 MiB | Rotates the WAL and schedules a flush at approximately this size |
| Block cache | 8 MiB | Places a hard limit on cached, CRC-verified raw SST blocks |
| SST reads | `.buffered` | Uses `pread` and the bounded block cache to keep RSS predictable |

Use `.rebuildableCache` only when the complete database can be reconstructed; that profile excludes the directory from backup. Use `.memoryMapped` only for read-heavy workloads with enough resident-memory headroom.

### Point reads, writes, and atomic batches

Keys and values use `Data`. Keys must be nonempty and are limited to 64 KiB by default; one encoded atomic batch is limited to 8 MiB by default. Both limits are configurable through `DatabaseOptions`. Use `scan()` with no lower bound for a full scan rather than passing an empty key. A standalone put or delete is one atomic WAL batch. `WriteBatch` commits multiple mutations atomically and preserves their insertion order.

```swift
let key = Data("user/0001".utf8)

try database.put(Data("Alice".utf8), forKey: key)
let value = try database.value(forKey: key)

var batch = WriteBatch()
batch.put(Data("Tokyo".utf8), forKey: Data("user/0001/city".utf8))
batch.delete(Data("obsolete".utf8))
try database.write(batch)

try database.delete(key)
```

Choose durability according to the data rather than benchmark convenience:

- `.buffered` acknowledges after writing to the OS page cache. It has the lowest latency, but sudden power loss can discard recent writes.
- `.barrier` issues an ordering barrier and is the default for ordinary app data.
- `.strict` acknowledges only after `F_FULLFSYNC` completes. Use it when canonical data requires the strongest available persistence.

### Repeatable reads and bytewise scans

A snapshot captures the latest committed sequence. Reads using that snapshot continue to observe the same boundary while newer writes proceed. Keep snapshots short-lived: retaining one also retains the historical versions that compaction still needs. Use it only with the same open `Database` instance that created it; discard every snapshot before `close()` and never reuse one after reopening the directory.

Ranges use unsigned bytewise ordering and are half-open: `[lowerBound, upperBound)`. This helper computes a correct exclusive upper bound for an arbitrary prefix.

```swift
func prefixUpperBound(for prefix: Data) -> Data? {
  var bytes = Array(prefix)
  for index in bytes.indices.reversed() where bytes[index] < UInt8.max {
    bytes[index] += 1
    bytes.removeSubrange((index + 1)..<bytes.endIndex)
    return Data(bytes)
  }
  return nil
}

let snapshot = try database.makeSnapshot()
let prefix = Data("user/".utf8)

let snapshotValue = try database.value(forKey: key, snapshot: snapshot)
let rows = try database.scan(
  from: prefix,
  to: prefixUpperBound(for: prefix),
  limit: 100,
  snapshot: snapshot
)
```

`scan(limit:)` currently collects and sorts matching internal entries before applying the output limit. It is not a streaming or memory-bounded cursor.

### Flush, compaction, and cache release

Ordinary writes do not require manual maintenance. The WAL protects acknowledged writes, and reaching the memtable threshold schedules a flush automatically. These APIs are available when the application needs an explicit maintenance boundary:

```swift
try database.flush()

let result = try database.compact(
  budget: CompactionBudget(maximumDuration: .seconds(2))
)

database.releaseCachedBlocks()
print(result, database.metrics)
```

- When the mutable table is nonempty, `flush()` rotates the WAL and publishes that table as an SST; otherwise it is a no-op.
- `compact()` synchronously returns `.noWork`, `.completed`, or `.interrupted`. A budget can limit elapsed time or approximate input bytes.
- An interrupted compaction deletes its temporary output and leaves the authoritative manifest unchanged.
- `releaseCachedBlocks()` evicts the raw block cache and makes mapped pages reclaimable without changing WAL, memtable, snapshot, or manifest state.

### Concurrency and app lifecycle

`Database` is synchronous and thread-safe; writes are serialized internally. Run open, cache-missing reads, writes, flush, compaction, and close from a dedicated actor or serial executor instead of repeatedly blocking `MainActor`. The synchronous core lets the application choose that boundary without imposing an actor hop on every database operation.

Keep the database open across ordinary foreground/background transitions. On a memory warning or before suspension, perform bounded work from a non-main task:

1. Call `requestCompactionInterruption()` so an active merge stops at its next checkpoint.
2. Call `releaseCachedBlocks()` to discard rebuildable resident data.
3. Do not start an unbounded flush or compaction unless the application owns an appropriate background-execution assertion.

Do not queue the interruption request behind an actor that is currently blocked inside `compact()`. The demo's [`DatabaseWorker` and `DatabaseLifecycleBridge`](Demo/Sources/DemoModel.swift) show one ownership model that keeps ordinary database calls serialized while allowing lifecycle signals to reach the thread-safe engine directly.

## Design

KeyValueStore is a single-process log-structured merge tree. One database owns a mutable memtable, at most one immutable memtable being flushed, immutable SST files, and the WAL files needed to recover mutations that are not yet represented by an SST. A checksummed `MANIFEST` is the authoritative snapshot of those files and their sequence state.

```text
WriteBatch
    │
    ▼
serialized writer
    │
    ├── append one CRC32C-framed WAL record
    │       └── synchronize according to Durability
    │
    └── apply sequence-tagged mutations to the mutable memtable
            │
            └── size threshold reached
                    ├── rotate to a new WAL
                    ├── freeze the current memtable
                    └── utility maintenance queue
                            ├── stream entries into a temporary SST
                            ├── synchronize and rename the SST
                            ├── atomically replace MANIFEST
                            └── remove obsolete WAL files
```

### Write path and crash recovery

A dedicated writer lock serializes mutations. Each `WriteBatch` is encoded as one CRC32C-framed WAL record and synchronized according to `Durability`. Only after that append succeeds are consecutive sequence numbers installed in the memtable, so a reader cannot observe a mutation that was not first recorded for recovery.

When the memtable reaches its limit, KeyValueStore creates and barrier-synchronizes a new WAL, publishes a transition manifest naming both the old and new WAL, and then installs the new WAL while freezing the old memtable. It streams that immutable table into a temporary SST. The SST is synchronized, renamed, and directory-synchronized before a second atomic manifest replacement makes it authoritative. Old WALs are removed only after that commit.

On open, KeyValueStore verifies the complete manifest, removes temporary files and any WAL or SST not referenced by that committed manifest, opens its SSTs, and replays active WALs in file-number order. An incomplete final WAL frame is treated as a torn tail and truncated. Invalid headers, checksum failures, and corruption inside a complete frame are reported rather than silently repaired.

Metadata transitions always use barrier synchronization even when ordinary user writes use `.buffered`. The manifest itself is replaced through temporary write, synchronization, rename, and directory synchronization.

### SST format and point-read path

An SST contains approximately 4 KiB data blocks. Keys are prefix-compressed with a full restart key every 16 entries, and all versions of one user key remain in the same block. Each table also contains a Bloom filter, a checksummed block index that is loaded into memory when the table opens, a checksummed footer, and a CRC32C trailer for every data block. Value compression is not implemented.

A point read captures a short immutable view under the state lock, then releases that lock before file I/O:

```text
mutable memtable ───────────────┐
immutable memtable, if any ─────┼── newest visible sequence ── result
immutable TableVersion ─────────┘
          │
          └── key range → Bloom filter → block index → CRC → restart search
```

The default `.buffered` mode loads blocks with `pread` into a shared hard-limit LRU. Compaction bypasses that cache so a one-time sequential merge does not evict foreground data. The opt-in `.memoryMapped` mode uses `MAP_PRIVATE`, random-access advice, and no-copy `Data` views; it avoids a read syscall and block copy on cache misses, but resident pages are controlled by the OS and can exceed the configured cache budget.

### Snapshots, versions, and compaction

Every value and tombstone carries a monotonically increasing sequence number. A `Snapshot` registers one sequence boundary and releases that retention automatically when its last reference is destroyed. Compaction retains versions required by the oldest live snapshot.

Readers retain an immutable `TableVersion`, so they can continue using old SSTs after a new version is published. Obsolete files are deleted only after the last reader releases the old version.

Compaction uses a heap-based k-way merge and a streaming SST writer, retaining approximately one decoded block per input table instead of materializing all entries. It merges all current SSTs into one output run. Time limits, byte limits, and explicit interruption are cooperative checkpoints; an interrupted attempt discards temporary output and restarts from unchanged immutable inputs on a later call. A foreground flush requests interruption so WAL rotation and flush work take priority.

### Concurrency and mobile storage policy

`OSAllocatedUnfairLock` protects short state transitions, a separate lock serializes writers, and one utility-QoS maintenance queue serializes flush and compaction. The engine supports one process owner per directory; concurrent App Group access from a widget or extension is not implemented.

The database directory uses owner-only permissions. `.userData` participates in backup, while `.rebuildableCache` is excluded. On iOS, the selected Data Protection class is applied at the directory boundary so newly created WAL, SST, and manifest files inherit it.

## Swift performance engineering

KeyValueStore treats Swift optimization features as contracts, not magic speed switches. Hot paths are diagnosed in optimized Release builds and changed at the ownership or data-layout level. Quantified throughput changes are accepted only after repeated AB/BA measurements; other engineering choices are identified separately rather than presented as isolated speedups. The figures below were measured on an Apple Silicon macOS host; they are not physical-iPhone results. Full conditions are in the [underscored-attributes validation report](outputs/underscored-attributes-report.md) and [benchmark report](outputs/benchmark-report.md).

### Transfer ownership at the batching boundary

`WriteBatch.put` and `WriteBatch.delete` accept `Data` with Swift's stable [`consuming` parameter modifier](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0377-parameter-ownership-modifiers.md). Temporary key and value buffers can move into the batch without an otherwise redundant retain/release pair. When a caller uses a buffer again after the call, Swift preserves source semantics by inserting a copy.

Changing ownership modifiers changes the ABI calling convention and requires revalidation for a distributed binary library. KeyValueStore currently ships as a source package.

Across 11 AB/BA pairs using 1,000,000 entries, 64-byte values, and batches of 100, this change improved the median paired foreground-throughput ratio by approximately 2.05%. Ten of 11 pairs improved; p50 and p95 decreased by approximately 1.7% and 4.0%, while stable throughput was effectively unchanged.

The ownership change stops at the measured boundary. Forwarding `consuming` through `Database.put`, `Database.delete`, and `Database.write` produced only approximately 0.39% across seven additional pairs without a stable direction, so it was not adopted.

### Keep `Data` at API boundaries and borrow raw bytes in hot paths

The public API keeps Foundation `Data` as a stable, copy-on-write ownership boundary. SST point lookup temporarily borrows its storage through nested `withUnsafeBytes` scopes and uses `UnsafeRawBufferPointer` only while those scopes are active.

The raw parser:

- Pins the data block and target key once.
- Validates restart-array size, ordering, and range before reading offsets in place.
- Compares restart keys without creating temporary `Data`.
- Reuses one owned key buffer while decoding prefix-compressed entries.
- Copies the matched value into a new owned `Data` only when returning it to the caller.

Metadata retains validated offsets and lengths, never an escaping pointer. The parser increased median mmap random-read throughput from 689,250 to 813,874 operations per second in the isolated test: +18.1% by independent medians and +16.9% by paired median. p50 decreased from 1.416 microseconds to 1.167 microseconds. The Swift object file's text grew by approximately 0.95%.

That gain belongs to the parser redesign as a whole—allocation removal, borrowed comparison, and consolidated validation—not to any single compiler attribute.

### Remove allocations before changing collection types

The memtable skip-list node stores its twelve links directly instead of allocating a level array for every key. The newest version is inline, and an older-version array is created only after a key is overwritten. Ascending inserts retain per-level tails instead of searching from the head.

Flush and compaction stream entries. Each SST iterator keeps one decoded block, the k-way merge keeps state proportional to the number of input tables, and the output writer emits blocks incrementally. As an engineering before/after observation, replacing full-entry materialization with this combined streaming pipeline reduced peak RSS for a 100,000-entry, 1,024-byte-value fill from roughly 164 MiB to 36–46 MiB; it was not an isolated paired benchmark of the writer alone.

The lesson is to remove whole arrays, copies, and full-table materialization before substituting one Swift collection type for another. `ContiguousArray` is not used, and this repository has no measurement supporting it over `Array`.

### Match value and reference semantics to ownership

Small records and batch containers use value semantics through `struct` and `enum`. Stateful resources and lifetime leases—`Database`, `Memtable`, `SSTableReader`, `TableVersion`, mapped regions, and POSIX files—are `final class` instances.

An immutable `TableVersion` acts as a reader lease: a read captures it under the state lock and performs SST I/O after releasing that lock. `Sendable` is a checked concurrency contract; `@unchecked Sendable` disables that compiler enforcement and therefore requires a manually verified ownership rule. Database and cache state use `OSAllocatedUnfairLock`; other unchecked internals rely on the database's writer and maintenance serialization invariants. Immutable reference ownership keeps file I/O outside the short state critical section. These choices have not been isolated as independent benchmark variables.

### Validate once before raw access

The raw parser does not disable Swift safety globally. It validates byte counts, `Int` conversions, restart ordering, and value ranges before repeated raw loads. Size arithmetic uses `multipliedReportingOverflow` or `addingReportingOverflow`. Only after those invariants hold do tiny leaf functions read validated offsets without allocating a second array.

Corruption tests cover truncated headers, invalid restart metadata, invalid or truncated value lengths, tombstones with payloads, and unknown entry kinds.

### Profile hot byte operations

Release profiling identified generic lexicographic comparison as a hot path. SST indexes instead cache an eight-byte big-endian key prefix for fast rejection and use `memcmp` when a full comparison is required. This change was not isolated as an independent benchmark variable.

CRC32C crosses one deliberately small C boundary on ARM64. Swift pins `Data` with `withUnsafeBytes`; the C shim uses ARMv8 Castagnoli CRC instructions when available. Non-ARM64 builds use the Swift slicing-by-8 implementation. The public API, ownership model, and LSM state machine remain Swift.

No isolated throughput number is attributed solely to the C shim. The LevelDB comparison used upstream LevelDB's portable CRC implementation, so it is a product comparison that includes this implementation difference.

### Apply compiler contracts narrowly

[`@inlinable`](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/attributes/) exposes selected binary-coding, CRC, and key-comparison helper bodies to client optimization. `@usableFromInline` gives internal declarations referenced by inlinable code the required exported visibility; it is not an inlining directive and makes those declarations part of the module's binary interface. `@inline(__always)` is limited to tiny memtable accessors and raw-byte leaf operations. These annotations enable optimization but are not claimed as independently measured speedups.

`@_assemblyVision` was used only as a Release diagnostic to find remaining allocations, copies, and non-inlined calls; it is absent from shipping source.

`@_noLocks` appears only on raw-byte leaf functions together with `@inline(__always)`. According to Swift's [Underscored Attributes Reference](https://github.com/swiftlang/swift/blob/main/docs/ReferenceGuides/UnderscoredAttributes.md), it diagnoses calls to runtime functions known to allocate or lock and implies `@_noAllocation`; it does not prove that arbitrary foreign code is lock-free or directly make a function faster. Because underscored attributes are explicitly unstable and discouraged outside the Swift monorepo, these leaves must be re-audited when the toolchain changes.

### Features evaluated or intentionally not used

| Experiment | Reason |
|---|---|
| Broad underscored-attribute use | Contracts that cannot be guaranteed manually can compromise correctness or introduce undefined behavior |
| `@_transparent` | Forces inlining under `-Onone` and changes debug semantics |
| `@_specialize` | Release whole-module optimization already generated the required specializations |
| `@_optimize(speed)` | Release builds already optimize for speed |
| `@_effects(...)` and `@_semantics` | Cannot safely describe Foundation `Data` ARC/COW behavior or arbitrary application semantics |
| `@_borrowed` and `@_owned` | Do not express the desired parameter ownership; stable `consuming` does |
| `@_alwaysEmitIntoClient` / `@export(implementation)` | Nine paired runs improved median engine throughput by approximately 1.45% while median stable throughput regressed by approximately 0.94% |
| Extending `consuming` through `Database` | Approximately +0.39% across seven pairs without a stable direction |
| `ContiguousArray` | Not used, with no supporting measurement against `Array` |

## Build and test

When the Documents directory is managed by File Provider, Finder metadata can be attached to SwiftPM build artifacts and cause codesign to fail. In this workspace, place the scratch path under `/tmp`.

```bash
swift test --scratch-path /tmp/mobilekv-test-build
swift build -c release --scratch-path /tmp/mobilekv-release-build
```

The tests cover torn WAL tails, midstream corruption, SST bit flips, snapshots, flush/compaction/reopen behavior, compaction interruption, mmap cache release, storage policy, and a 1,000-operation comparison against a reference model.

## iOS demo

The demo lives in `Demo/Sources`; its iOS 17 app is generated from the Tuist `Project.swift` manifest.

```bash
mise exec tuist@4.201.0 -- tuist generate \
  --path . \
  --no-open \
  --cache-profile none
open MobileKVDemo.xcworkspace
```

Run the `MobileKVDemo-Workspace` scheme in the iOS Simulator. The UI demonstrates:

- Seeding 1,000 deterministic rows
- Point puts/deletes and bytewise prefix scans
- Flushing a mutable memtable to an SST
- Compaction with a 2-second budget and cooperative interruption
- Block cache release
- WAL, SST, cache, sequence, and snapshot metrics
- Recovery after close/reopen
- Bounded maintenance tied to background transitions and memory warnings

## Reproducing the benchmarks

The legacy-named `mobilekv-bench` runner emits one result as JSON per run.

```bash
swift run -c release \
  --scratch-path /tmp/mobilekv-bench-build \
  mobilekv-bench \
  --path /tmp/mobilekv-fill \
  --workload fillseq \
  --entries 100000 \
  --value-size 1024 \
  --batch-size 100 \
  --seed 24301 \
  --durability buffered \
  --read-mode buffered \
  --maintenance close \
  --reset
```

The following example performs random mmap reads against the same natural-close store.

```bash
swift run -c release \
  --scratch-path /tmp/mobilekv-bench-build \
  mobilekv-bench \
  --path /tmp/mobilekv-fill \
  --workload readrandom \
  --entries 100000 \
  --value-size 1024 \
  --batch-size 1 \
  --seed 24301 \
  --durability buffered \
  --read-mode mmap \
  --maintenance close
```

The LevelDB/SQLite baseline is a native runner that uses a shared deterministic dataset and operation generator. The LevelDB checkout is pinned to the specified commit, and the build script stops if a different commit is checked out.

```bash
git clone https://github.com/google/leveldb work/leveldb
git -C work/leveldb checkout 7ee830d02b623e8ffe0b95d59a74db1e58da04c5

Benchmarks/build-leveldb.sh \
  macos \
  /tmp/mobilekv-baselines/libleveldb.a \
  work/leveldb

Benchmarks/build-native-baseline.sh \
  /tmp/mobilekv-baselines/libleveldb.a \
  /tmp/mobilekv-baselines/native-baseline \
  work/leveldb

/tmp/mobilekv-baselines/native-baseline \
  --engine leveldb \
  --path /tmp/leveldb-fill \
  --workload fillseq \
  --entries 100000 \
  --value-size 1024 \
  --batch-size 100 \
  --seed 24301 \
  --durability buffered \
  --verify-checksums true

/tmp/mobilekv-baselines/native-baseline \
  --engine leveldb \
  --path /tmp/leveldb-fill \
  --workload readrandom \
  --entries 100000 \
  --value-size 1024 \
  --batch-size 1 \
  --seed 24301 \
  --durability buffered \
  --reuse-existing \
  --verify-checksums true
```

`operationsPerSecond` and `throughput_ops_per_second` report throughput for timed calls to each engine's public API. `stableOperationsPerSecond` includes opening KeyValueStore, running the workload and specified maintenance, and closing KeyValueStore. Write-latency percentiles measure the latency of an entire batch, not individual puts.

## Current limitations

- The store supports a single writer within one process. Concurrent use from multiple processes through an App Group is not supported.
- There is no group commit queue. Combine multiple mutations explicitly in a `WriteBatch`.
- Value compression is not implemented.
- Range scans materialize and sort visible entries. A streaming cursor for large scans is not implemented.
- The manifest is a checksummed complete snapshot, not a historical log.
- Compaction merges all current SSTs into a single run. After interruption, it runs again from immutable input rather than resuming.
- Memory mapping can make SST pages resident independently of the 8 MiB block-cache limit. Its RSS is higher than the default buffered mode.
- The simulator can verify functionality, but simulator benchmark results are not evidence of iPhone performance.
- Performance, energy use, thermals, storage pressure, long-running soak testing, and real power-loss testing on a physical iPhone remain unverified.

KeyValueStore is therefore currently a strong prototype with performance evidence and recovery tests. Before adopting it as a production database, benchmark it on physical devices and perform long-running fault injection using the target iPhone generation, real data distribution, and the app's lifecycle.
