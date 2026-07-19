# KeyValueStore

KeyValueStore is an LSM-tree key-value store with a Swift API, designed for private, persistent data within iOS apps. It implements a WAL, a memtable, SSTs, snapshots, flushing, compaction, and crash recovery.

In a like-for-like comparison on an Apple Silicon macOS host, KeyValueStore produced the following results against LevelDB:

- Buffered sequential writes achieved approximately 4.89 times the engine throughput and approximately 1.90 times the stable throughput, including open/close.
- Random mmap reads achieved approximately 1.18 times the throughput and outperformed LevelDB in all 11 alternating measurement pairs.
- A mixed read/write workload with a warm OS page cache achieved approximately 1.50 times the throughput, although its p50/p95 latency and RSS were worse than LevelDB.
- For sequential writes with strict durability, the 3-run median engine throughput was approximately 1.07 times that of LevelDB. Additional repetitions are required to establish the difference conclusively.

These results provide evidence that KeyValueStore outperforms LevelDB in this fixed-scope host benchmark. However, throughput, energy use, thermal throttling, and real storage characteristics have not yet been measured on a physical iPhone. We do not currently claim that KeyValueStore outperforms LevelDB on real mobile hardware. The measurement conditions and complete results are documented in [outputs/benchmark-report.md](outputs/benchmark-report.md).

The Swift package, library product, and importable module are all named `KeyValueStore`. The CLI product names and benchmark JSON engine identifier retain the historical `mobilekv-*` / `MobileKV` names so existing scripts and published measurements remain comparable. The existing `MobileKVDemo` app identity is also retained to preserve its bundle and store continuity.

## Supported environments

- Swift 6 (verified with Swift 6.3 / 6.4)
- iOS 17 or later
- macOS 14 or later
- Swift Package Manager

## Design

Writes are first recorded as atomic batches in a CRC32C-protected WAL and then applied to the memtable. When the memtable reaches its configured size, KeyValueStore switches to a new WAL and flushes the immutable memtable to an SST. Each SST contains approximately 4 KiB prefix-compressed blocks, restart points, a Bloom filter, and block CRCs. The manifest is a checksummed snapshot of the complete state and is replaced in this order: temporary file, sync, rename, and directory sync.

Its primary properties are:

- `Database` provides a synchronous, thread-safe API, allowing the app to choose its own actor or queue boundary.
- Puts and deletes within a `WriteBatch` are committed atomically as a single WAL record.
- A torn WAL tail is detected and truncated on reopen, while corruption in the middle of a WAL produces a corruption error.
- A snapshot protects the required older versions from compaction for as long as the snapshot remains referenced.
- Immutable `TableVersion` instances allow readers running concurrently with compaction to reference old SSTs safely.
- Compaction uses a k-way streaming merge. It can be interrupted by elapsed time or input byte count, and discards temporary output if interruption occurs before the manifest is published.
- A foreground flush requests cooperative interruption of an active compaction.
- The mobile-oriented default uses buffered reads with `pread` and a bounded LRU cache to limit RSS.
- Memory-mapped reads are intended for read-heavy workloads. They reduce syscalls and block copies, but resident memory can exceed the cache limit.
- An SST point lookup performs bounds-checked reads from a raw buffer pinned once and reads restart offsets in place after validating them. It does not construct an array for each lookup or create temporary `Data` for restart keys.
- KeyValueStore distinguishes canonical user data from rebuildable caches and configures backup exclusion and the iOS Data Protection class at the directory boundary.
- CRC32C includes a small C shim that uses ARMv8 hardware CRC on Apple Silicon. The database API, state management, and LSM implementation are written in Swift.

The defaults are `.barrier` durability, a 4 MiB memtable, an 8 MiB block cache, `.buffered` SST reads, `.userData`, and `.completeUntilFirstAuthentication`.

## API

Calls to `Database` are synchronous. In a UI app, do not repeatedly call it directly from the main actor; instead, own it within a dedicated actor or serial executor.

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
defer { try? database.close() }

let key = Data("user/0001".utf8)
var batch = WriteBatch()
batch.put(Data("Alice".utf8), forKey: key)
batch.put(Data("Tokyo".utf8), forKey: Data("user/0001/city".utf8))
try database.write(batch)

let snapshot = try database.makeSnapshot()
let value = try database.value(forKey: key, snapshot: snapshot)
let rows = try database.scan(
  from: Data("user/".utf8),
  to: Data("user0".utf8),
  limit: 100,
  snapshot: snapshot
)

try database.flush()
let result = try database.compact(
  budget: CompactionBudget(maximumDuration: .seconds(2))
)

database.releaseCachedBlocks()
print(value as Any, rows.count, result, database.metrics)
```

Choose `Durability` according to the use case.

- `.buffered`: Acknowledges after writing to the OS page cache. This is the fastest option, but a power loss can discard recent writes.
- `.barrier`: Uses `F_BARRIERFSYNC`, or `fsync` when it is unavailable. This is the default for ordinary app data.
- `.strict`: Acknowledges after `F_FULLFSYNC` completes. Use this where canonical data requires strong persistence.

Consider `sstableReadMode: .memoryMapped` only for read-heavy workloads with sufficient RSS headroom. On a memory warning or background transition, `releaseCachedBlocks()` asks the OS to release the raw block cache and resident mmap pages.

## Build and test

When the Documents directory is managed by File Provider, Finder metadata can be attached to SwiftPM build artifacts and cause codesign to fail. In this workspace, place the scratch path under `/tmp`.

```bash
swift test --scratch-path /tmp/mobilekv-test-build
swift build -c release --scratch-path /tmp/mobilekv-release-build
```

The tests cover torn WAL tails, midstream corruption, SST bit flips, snapshots, flush/compaction/reopen behavior, compaction interruption, mmap cache release, storage policy, and a 1,000-operation comparison against a reference model.

### Swift compiler performance contracts

Swift underscored attributes are not applied broadly as general optimization directives. After diagnosing Release code with `@_assemblyVision` and identifying the allocations and calls that actually remained, `@_noLocks` is applied only to the small byte primitives in the SST raw reader. This attribute does not directly increase speed; it is a compiler check that prevents allocations or locks from being introduced into those leaf functions in the future.

The code generation for `@_transparent`, `@_effects`, `@_specialize`, and `@_alwaysEmitIntoClient` was evaluated individually, and candidates that still appeared viable were subjected to repeated benchmarks. They were not adopted in shipping source because of debug semantics, undefined behavior, existing automatic specialization, or insufficient measured benefit. `WriteBatch` uses the stable `consuming` keyword for buffer ownership.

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

## Benchmarks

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
