# MobileKV / LevelDB Benchmark Report

Measurement date: 2026-07-20

Naming note: these measurements were recorded under the historical `MobileKV` engine identifier. The public Swift package, product, and module are now named `KeyValueStore`; the benchmark identifier remains unchanged for comparability.

## Conclusion

On an Apple Silicon macOS host, the final MobileKV implementation exceeded LevelDB in median throughput across the four primary configurations selected for the headline comparison. However, the strict-durability result is based on only three runs and the margin is small, so additional repetitions are required to establish a conclusive advantage.

- mmap random reads were approximately 1.18x as fast. MobileKV was faster in all 11 alternating measurement pairs and also had lower p50, p95, and p99 latency.
- buffered sequential fill achieved approximately 4.89x the engine throughput and approximately 1.90x the stable throughput.
- the mixed read/write workload with a warm OS page cache achieved approximately 1.50x the engine throughput and approximately 24.9% lower p99 latency.
- strict-durability sequential fill achieved approximately 1.07x the engine throughput and approximately 1.08x the stable throughput, based on three-run medians.

MobileKV was not better in every respect. Peak RSS for mmap random reads and the mixed workload was approximately 18% higher than LevelDB, while mixed-workload p50 and p95 latency remained approximately 45% and 30% higher, respectively. MobileKV's buffered read mode reduced RSS to approximately 36% of LevelDB's, but its random-read throughput was approximately 78% of LevelDB's.

These measurements were performed on a macOS host. Throughput, energy use, thermal throttling, flash-storage behavior, and background execution conditions have not been measured on a physical iPhone. Therefore, the results do not yet establish that MobileKV is faster than LevelDB on a physical iPhone.

## Measurement Environment

| Item | Configuration |
|---|---|
| Hardware | MacBook Pro, Apple M5 Pro, 18 cores (6 Super + 12 Performance), 64 GB memory |
| OS | macOS 26.5 |
| Swift | Swift 6.4, `swiftlang-6.4.0.25.4` |
| Xcode | Xcode 27 beta 3, build `27A5218g` |
| LevelDB | commit `7ee830d02b623e8ffe0b95d59a74db1e58da04c5` |
| SQLite | 3.51.0 |
| Build | Release, optimization enabled |

Hardware serial numbers, hardware UUIDs, and other device identifiers unnecessary for the measurements were not recorded.

## Comparison Configuration

The standard workloads used 100,000 keys, 1,024-byte values, and seed 24,301. Each key is 16 bytes: the 8-byte big-endian representation of `UInt64(index)` followed by the 8-byte little-endian representation of the seed. Values use four variants produced by the same SplitMix64 generator. `fillrandom` uses the same Fisher-Yates shuffle, while `readrandom`, `overwrite`, and `mixed` use the same SplitMix64 operation trace.

| Setting | MobileKV | LevelDB |
|---|---:|---:|
| Write buffer / memtable | 4 MiB | 4 MiB |
| Read cache | 8 MiB bounded block cache | 8 MiB LRU cache |
| SST/data block | Approximately 4 KiB | 4 KiB |
| Bloom filter | 10 bits/key | 10 bits/key |
| Compression | Disabled | Disabled |
| Checksum | CRC32C always verified, using ARMv8 intrinsics | Read checksum verification enabled, using upstream's built-in portable CRC |
| Write batch | 100 operations/batch for fill | 100 operations/batch for fill |
| Read/mixed batch | 1 operation/sample | 1 operation/sample |

The following conditions were aligned for fairness:

- The end-to-end runners use MobileKV's public Swift API and LevelDB's public C API.
- Dataset and operation-trace byte sequences are identical, and reads validate returned values.
- Compression is disabled for both engines.
- Random reads reopen a store that was closed naturally after fill, rather than using an idealized store produced by forced compaction.
- LevelDB reads use `verify_checksums=true`; MobileKV always verifies checksums.
- `close` waits for background maintenance to reach a stable point, but does not force a full compaction solely for the comparison.

The LevelDB baseline is fixed to a configuration reproducible using upstream LevelDB alone and does not link the optional Google CRC32C library. Consequently, MobileKV uses Apple Silicon hardware CRC while LevelDB uses upstream's built-in portable CRC. This is a product comparison that includes implementation differences, not a microarchitectural comparison using the same checksum implementation.

The final remeasurement reports medians from five fill runs, 11 mmap random-read pairs measured in alternating AB/BA order, seven buffered random-read runs, five warm mixed-workload runs, and three strict-durability runs. For the mixed workload, the naturally closed template was cloned for each run; both engines were warmed with `readrandom` before executing the identical trace. The OS page cache was not purged, so each process started cold while the page cache remained warm. The read and mixed results therefore represent ordinary reuse with the OS cache, not cold-storage measurements immediately after power-on.

The primary throughput metric is `engine ops/s`, measured around timed public engine calls. `stable ops/s` includes open, operations, the selected maintenance policy, and stable completion of close. Latency percentiles are scoped to batches: one fill or strict-durability sample contains 100 writes, while one read or mixed sample contains one operation. RSS is the process-lifetime `ru_maxrss`; storage is measured from database files after close.

## 1. Buffered Sequential Fill

Conditions: 100,000 entries, 1,024-byte values, 100 writes/batch, buffered durability, and natural close. Values are medians from five runs of the final source.

| Metric | MobileKV | LevelDB | MobileKV / LevelDB |
|---|---:|---:|---:|
| Engine throughput | 1,280,326 ops/s | 261,849 ops/s | 4.89x |
| Stable throughput | 461,699 ops/s | 243,124 ops/s | 1.90x |
| p50 batch latency | 68.583 µs | 80.792 µs | 15.1% lower |
| p95 batch latency | 86.708 µs | 109.334 µs | 20.7% lower |
| p99 batch latency | 254.167 µs | 12.689 ms | 0.020x (approximately 98.0% lower) |
| Peak RSS | Approximately 37.99 MB | Approximately 19.55 MB | Approximately 1.94x |
| Storage after close | Approximately 106.493 MB | Approximately 110.379 MB | Approximately 3.5% lower |
| Persisted runs/files | 4 SSTs | 31 files | Reference only; scopes differ |

MobileKV's foreground batch calls were very fast and had low tail latency, but including maintenance reduced the advantage from 4.89x to 1.90x. `WriteBatch.put/delete` accepts buffer ownership with `consuming`, avoiding unnecessary retain and release operations. Peak RSS was approximately 1.94x that of LevelDB, although `ru_maxrss` alone cannot isolate the source of the increase.

## 2. Random Read

Conditions: a naturally closed post-fill store, 100,000 random gets, 1 operation/sample, buffered durability, and checksum verification enabled. After warmup, mmap was measured in 11 alternating MobileKV-to-LevelDB and LevelDB-to-MobileKV pairs (ML/LM). Buffered mode was measured in seven runs.

### MobileKV mmap and LevelDB

| Metric | MobileKV mmap | LevelDB | MobileKV / LevelDB |
|---|---:|---:|---:|
| Engine throughput | 726,791 ops/s | 616,858 ops/s | 1.178x (+17.8%) |
| p50 latency | 1.292 µs | 1.500 µs | 13.9% lower |
| p95 latency | 1.959 µs | 2.167 µs | 9.6% lower |
| p99 latency | 2.542 µs | 2.917 µs | 12.9% lower |
| Peak RSS | Approximately 134.91 MB | Approximately 114.13 MB | Approximately 1.18x |

MobileKV exceeded LevelDB's mmap random-read throughput in all 11 pairs, with a median paired ratio of approximately 1.174x. However, MobileKV's peak RSS, including whole-file mappings, was approximately 18% higher. MobileKV referenced four SSTs in its natural post-fill state.

This improvement did not result from applying underscored attributes broadly. Release diagnostics from `@_assemblyVision` identified a restart-offset array allocation and a temporary restart-key `Data` allocation on every point lookup. The implementation was changed to pin an SST block once and read it through a raw buffer. `@_noLocks + @inline(__always)` is limited to bounded raw primitives, providing a compiler check for the allocation-free and lock-free invariant. In a nine-pair AB/BA comparison against the previous implementation, the raw parser alone improved the paired median by approximately 16.9%, while increasing `MobileKV.o __text` by approximately 0.95%.

### MobileKV Buffered, Memory-Priority Configuration

| Metric | MobileKV buffered | LevelDB | MobileKV / LevelDB |
|---|---:|---:|---:|
| Engine throughput | 480,899 ops/s | 616,858 ops/s | 0.780x |
| p50 latency | 2.083 µs | 1.500 µs | 38.9% higher |
| p95 latency | 2.750 µs | 2.167 µs | 26.9% higher |
| p99 latency | 3.333 µs | 2.917 µs | 14.3% higher |
| Peak RSS | Approximately 40.63 MB | Approximately 114.13 MB | Approximately 0.36x |

Buffered mode delivered approximately 22% lower random-read throughput than LevelDB, but reduced measured peak RSS to approximately 36% of LevelDB's. It is the default configuration because mobile workloads often prioritize resident-memory usage. mmap remains an opt-in mode for read-heavy workloads with sufficient memory budget.

## 3. Mixed Read/Write

Conditions: 100,000 operations; a naturally closed, `fillseq`-populated store cloned before each run; both engines warmed with `readrandom` before measurement; 70% get, 20% put, and 10% delete; 1 operation/sample; MobileKV using mmap; and checksum verification enabled. Values are five-run medians.

| Metric | MobileKV mmap | LevelDB | MobileKV / LevelDB |
|---|---:|---:|---:|
| Engine throughput | 224,179 ops/s | 149,052 ops/s | 1.50x (+50.4%) |
| p50 latency | 3.917 µs | 2.708 µs | 44.6% higher |
| p95 latency | 7.041 µs | 5.417 µs | 30.0% higher |
| p99 latency | 10.583 µs | 14.084 µs | 24.9% lower |
| End-to-end runner throughput (reference) | 222,712 ops/s | 134,301 ops/s | Reference only; runner scopes differ |
| Peak RSS | Approximately 155.25 MB | Approximately 131.06 MB | MobileKV approximately 18.5% higher |
| Storage after close | Approximately 128.07 MB | Approximately 133.07 MB | MobileKV approximately 3.8% lower |
| Persisted runs/files | 9 SSTs | 64 files | Reference only; scopes differ |

MobileKV exceeded LevelDB in aggregate throughput and p99 latency, but its p50 and p95 latency were higher. For this workload, MobileKV processed more operations and improved p99, while an individual operation at p50 or p95 was slower. MobileKV also had higher RSS, but `ru_maxrss` alone cannot separate contributions from mmap pages, SST growth, and other factors.

Mixed-workload peak RSS is the process-lifetime maximum and may include effects from setup and prefill within the runner. It should therefore be treated as an upper-bound indication observed under the same measurement procedure, not as a precise comparison of absolute working sets.

## 4. Strict-Durability Sequential Fill

Conditions: 10,000 entries, 1,024-byte values, 100 writes/batch, MobileKV `.strict` using `F_FULLFSYNC`, LevelDB synchronous writes, and natural close. Values are medians from three runs of the final source.

| Metric | MobileKV | LevelDB | MobileKV / LevelDB |
|---|---:|---:|---:|
| Engine throughput | 28,005 ops/s | 26,213 ops/s | 1.07x (+6.8%) |
| Stable throughput | 26,936 ops/s | 24,865 ops/s | 1.08x (+8.3%) |
| p50 batch latency | 3.781 ms | 3.946 ms | 4.2% lower |
| p99 batch latency | 6.027 ms | 7.746 ms | 22.2% lower |
| Peak RSS | Approximately 11.94 MB | Approximately 12.16 MB | Approximately 1.8% lower |
| Storage after close | Approximately 10.608 MB | Approximately 10.593 MB | Nearly identical |
| Persisted runs/files | 2 SSTs | 7 files | Reference only; scopes differ |

In the strict-durability workload, where storage barriers dominate, MobileKV exceeded LevelDB by approximately 6.8% in the three-run median. Because the margin is small and the run count is low, additional repetitions are required to establish a conclusive advantage. Unlike the buffered fill workload, MobileKV also had slightly lower RSS in this measurement.

## 5. SQLite Reference Results

SQLite was measured as a Key-Value Store using a `WITHOUT ROWID` table, WAL, 4 KiB pages, an 8 MiB cache, and mmap disabled. These values are provided as a reference and are not part of the primary MobileKV-to-LevelDB comparison.

| Workload | Engine throughput | p50 | p99 | Peak RSS | Storage |
|---|---:|---:|---:|---:|---:|
| Sequential fill | 69,191 ops/s | Approximately 899 µs/batch | Approximately 7.199 ms/batch | Approximately 15.76 MB | Approximately 468.152 MB (including WAL) |
| Random read / reuse | 67,952 ops/s | 14.166 µs | 24.375 µs | Approximately 16.25 MB | — |

## Interpretation

The conclusions supported by these host measurements are specific:

1. MobileKV is not a straightforward Swift port of LevelDB. By focusing on mobile-sized workloads, batch writes, a bounded cache, and cooperative maintenance, it exceeded LevelDB's median throughput across the four primary configurations selected for the headline comparison. The strict-durability result is based on only three runs and a small margin, so it requires additional repetitions.
2. The raw SST point parser moved mmap random-read performance from approximately 2.4% below LevelDB to approximately 17.8% above it. Its p50, p95, and p99 latency were also lower than LevelDB's.
3. Measurements also show MobileKV exceeding LevelDB in write throughput, warm mixed-workload throughput, and p99 latency.
4. Nevertheless, mmap and mixed-workload RSS remained worse, as did mixed-workload p50 and p95 latency. The default buffered mode substantially reduced RSS but was clearly slower than LevelDB for random reads.
5. Therefore, this implementation is not superior to LevelDB across every metric and workload. The read mode must be selected according to the use case and memory budget, followed by revalidation on a physical iPhone.

## Unverified Areas

- Throughput and latency across physical iPhone generations
- Energy impact, thermal throttling, and Low Power Mode
- Cold reads from device flash, write amplification, and behavior under low free-space conditions
- Long-running workloads during foreground/background transitions
- Reclamation of mmap-resident pages under memory warnings and jetsam pressure
- Long-running soak tests, fuzzing, and fault injection through force termination, reboot, and power loss on a physical device
- Combined I/O and CPU behavior compared with LevelDB when compression is enabled

The next performance evaluation should use the same deterministic runner embedded in XCTest or a dedicated benchmark app on the target physical iPhone, rather than the simulator, and should record signposts, MetricKit data, energy logs, and thermal state.
