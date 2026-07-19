# MobileKV / LevelDB ベンチマークレポート

測定日: 2026-07-20

## 結論

macOS の Apple Silicon ホストでは、最終 MobileKV は今回固定した4 workloadすべてのthroughput中央値でLevelDBを上回りました。ただしstrictは3 runかつ差が小さく、優位の確証には追加反復が必要です。

- mmap random read は約1.18倍。11組の交互測定すべてでMobileKVが上回り、p50/p95/p99も小さい
- buffered sequential fill はengine throughputが約4.89倍、stable throughputが約1.90倍
- OS page cache warmのmixed read/writeはengine throughputが約1.50倍で、p99 latencyも約24.9%小さい
- strict sequential fillは3-run中央値でengine throughputが約1.07倍、stable throughputが約1.08倍

ただし、全面的に優れているわけではありません。mmap random readとmixed workloadのpeak RSSはLevelDBより約18%大きく、mixedのp50/p95 latencyはLevelDBより約45%/30%大きいままです。MobileKVのbuffered readはRSSをLevelDBの約36%に抑えられますが、random-read throughputはLevelDBの約78%です。

また、この測定は macOS ホスト上の結果です。物理 iPhone の throughput、energy、thermal throttling、flash storage、background 実行条件では未検証です。したがって「iPhone 実機で LevelDB より速い」とはまだ結論できません。

## 測定環境

| 項目 | 条件 |
|---|---|
| Hardware | MacBook Pro、Apple M5 Pro、18 cores（6 Super + 12 Performance）、64 GB memory |
| OS | macOS 26.5 |
| Swift | Swift 6.4、`swiftlang-6.4.0.25.4` |
| Xcode | Xcode 27 beta 3、build `27A5218g` |
| LevelDB | commit `7ee830d02b623e8ffe0b95d59a74db1e58da04c5` |
| SQLite | 3.51.0 |
| Build | release / optimization enabled |

hardware serial、hardware UUID など、測定に不要な機器識別情報は記録していません。

## 比較条件

通常 workload は 100,000 keys、1,024-byte values、seed 24,301 を使用しました。key は `UInt64(index)` の big-endian 8 byte と seed の little-endian 8 byteを連結した 16 byte です。value は同一の SplitMix64 generator から作った 4 variant を使います。fillrandom は同一の Fisher–Yates shuffle、readrandom/overwrite/mixed も同一の SplitMix64 operation trace です。

| 設定 | MobileKV | LevelDB |
|---|---:|---:|
| Write buffer / memtable | 4 MiB | 4 MiB |
| Read cache | 8 MiB bounded block cache | 8 MiB LRU cache |
| SST/data block | 約 4 KiB | 4 KiB |
| Bloom filter | 10 bits/key | 10 bits/key |
| Compression | なし | なし |
| Checksum | 常時 CRC32C 検証、ARMv8 intrinsic | read checksum verification を有効化、upstream内蔵portable CRC |
| Write batch | fill 100 operations/batch | fill 100 operations/batch |
| Read/mixed batch | 1 operation/sample | 1 operation/sample |

公平性のため、次を揃えています。

- MobileKV は Swift の public API、LevelDB は C public API を通す end-to-end runner を使用
- dataset と operation trace の byte 列を一致させ、read は返り値を検証
- compression を両方とも無効化
- random read は forced compaction した理想状態ではなく、fill 後に自然に close した store を reopen
- LevelDB read は `verify_checksums=true`、MobileKV は常に checksum を検証
- `close` は background maintenance の安定点まで待つが、比較のための強制 full compaction はしない

LevelDB baselineはupstream単体で再現できる構成に固定し、optionalなGoogle CRC32C libraryはlinkしていません。したがって、Apple Siliconのhardware CRCを使うMobileKVに対し、LevelDBはupstream内蔵portable CRCを使います。これは実装差を含む製品比較ですが、同じchecksum実装を使うmicroarchitecture比較ではありません。

最終再測定はfill 5 run、mmap random read 11組のAB/BA交互測定、buffered random read 7 run、warm mixed 5 run、strict 3 runの中央値です。mixedは自然closeしたtemplateをcloneし、両engineをreadrandomでwarmにしてから同一traceを実行しました。OS page cacheはpurgeしていないため、processはcold startでもpage cacheはwarmです。read/mixed結果は「OS cacheを含む通常の再利用状態」であり、電源投入直後のcold-storage measurementではありません。

throughput の主指標は timed public-engine call の `engine ops/s` です。`stable ops/s` は open、operation、maintenance policy、close の安定完了を含みます。latency percentile の scope は batch であり、fill/strict の一 sample は 100 writes、read/mixed は 1 operation です。RSS は process lifetime の `ru_maxrss`、storage は close 後の database file です。

## 1. Buffered sequential fill

条件: 100,000 entries、1,024-byte value、100 writes/batch、buffered durability、natural close。最終sourceの5 run中央値です。

| 指標 | MobileKV | LevelDB | MobileKV / LevelDB |
|---|---:|---:|---:|
| Engine throughput | 1,280,326 ops/s | 261,849 ops/s | 4.89x |
| Stable throughput | 461,699 ops/s | 243,124 ops/s | 1.90x |
| p50 batch latency | 68.583 µs | 80.792 µs | 15.1% 小さい |
| p95 batch latency | 86.708 µs | 109.334 µs | 20.7% 小さい |
| p99 batch latency | 254.167 µs | 12.689 ms | 0.020x（約 98.0% 小さい） |
| Peak RSS | 約 37.99 MB | 約 19.55 MB | 約 1.94x |
| Closed storage | 約 106.493 MB | 約 110.379 MB | 約 3.5% 小さい |
| Persisted runs/files | 4 SST | 31 files | scope が異なるため参考値 |

MobileKVのforeground batch callは非常に速く、tail latencyも小さい一方、maintenanceを含めると差は4.89xから1.90xに縮みます。`WriteBatch.put/delete`はbuffer ownershipを`consuming`で受け、不要なretain/releaseを避けます。peak RSSはLevelDBの約1.94倍でしたが、`ru_maxrss`だけでは増加要因を分離できていません。

## 2. Random read

条件: fillをnatural closeしたstore、100,000 random gets、1 operation/sample、buffered durability、checksum verification有効。mmapはwarmup後11組をMobileKV→LevelDB / LevelDB→MobileKV（ML/LM）の交互順で測定し、bufferedは7 runを測定しました。

### MobileKV mmap と LevelDB

| 指標 | MobileKV mmap | LevelDB | MobileKV / LevelDB |
|---|---:|---:|---:|
| Engine throughput | 726,791 ops/s | 616,858 ops/s | 1.178x（+17.8%） |
| p50 latency | 1.292 µs | 1.500 µs | 13.9% 小さい |
| p95 latency | 1.959 µs | 2.167 µs | 9.6% 小さい |
| p99 latency | 2.542 µs | 2.917 µs | 12.9% 小さい |
| Peak RSS | 約 134.91 MB | 約 114.13 MB | 約 1.18x |

mmapのrandom-read throughputは11組すべてでMobileKVがLevelDBを上回り、paired ratio中央値も約1.174xでした。一方、whole-file mappingを含むpeak RSSはMobileKVが約18%大きくなりました。MobileKVは自然状態で4 SSTを参照しています。

この改善はunderscored attributeを一律に付けた結果ではありません。`@_assemblyVision`のRelease診断から、point lookupごとのrestart offset配列生成とrestart keyの一時`Data`を特定し、SST blockを一度だけpinしたraw bufferから読むよう変更しました。境界付きraw primitiveだけに`@_noLocks + @inline(__always)`を付け、allocation/lock-freeというcompiler checkを限定しています。raw parser単独の旧版との9組AB/BAではpaired中央値が約16.9%改善し、`MobileKV.o __text`増加は約0.95%でした。

### MobileKV buffered のメモリ優先設定

| 指標 | MobileKV buffered | LevelDB | MobileKV / LevelDB |
|---|---:|---:|---:|
| Engine throughput | 480,899 ops/s | 616,858 ops/s | 0.780x |
| p50 latency | 2.083 µs | 1.500 µs | 38.9% 大きい |
| p95 latency | 2.750 µs | 2.167 µs | 26.9% 大きい |
| p99 latency | 3.333 µs | 2.917 µs | 14.3% 大きい |
| Peak RSS | 約 40.63 MB | 約 114.13 MB | 約 0.36x |

buffered modeはrandom-read throughputがLevelDBより約22%低い代わりに、測定上のpeak RSSをLevelDBの約36%まで抑えました。モバイルでresident memoryを優先する既定値としてはこちらを採用しています。mmapはread-heavyかつmemory budgetに余裕がある場合のopt-inです。

## 3. Mixed read/write

条件: 100,000 operations、fillseq済みの自然close storeをrunごとにclone、両engineをreadrandomでwarmにしてから開始、70% get、20% put、10% delete、1 operation/sample、MobileKVはmmap、checksum verification有効。5 runの中央値です。

| 指標 | MobileKV mmap | LevelDB | MobileKV / LevelDB |
|---|---:|---:|---:|
| Engine throughput | 224,179 ops/s | 149,052 ops/s | 1.50x（+50.4%） |
| p50 latency | 3.917 µs | 2.708 µs | 44.6% 大きい |
| p95 latency | 7.041 µs | 5.417 µs | 30.0% 大きい |
| p99 latency | 10.583 µs | 14.084 µs | 24.9% 小さい |
| End-to-end runner throughput（参考） | 222,712 ops/s | 134,301 ops/s | runner scope 差があるため参考 |
| Peak RSS | 約 155.25 MB | 約 131.06 MB | MobileKV が約 18.5% 大きい |
| Closed storage | 約 128.07 MB | 約 133.07 MB | MobileKV が約 3.8% 小さい |
| Persisted runs/files | 9 SST | 64 files | scope が異なるため参考値 |

MobileKVは全体throughputとp99でLevelDBを上回りましたが、通常ケースを表すp50/p95はLevelDBより遅くなりました。このworkloadでは「平均的な一回の応答より、tailを抑えながら多く処理する」という性質です。RSSもMobileKVが大きいというtrade-offがありますが、`ru_maxrss`だけではmmap pageやSST増加などの寄与を分離できていません。

mixed の peak RSS は process lifetime の最大値で、runner 内の setup/prefill の影響を含み得ます。そのため absolute working set の厳密比較ではなく、同じ測定方法で観測された上限の目安として扱います。

## 4. Strict durability sequential fill

条件: 10,000 entries、1,024-byte value、100 writes/batch、MobileKVは`F_FULLFSYNC`の`.strict`、LevelDBはsync write、natural close。最終sourceの3 run中央値です。

| 指標 | MobileKV | LevelDB | MobileKV / LevelDB |
|---|---:|---:|---:|
| Engine throughput | 28,005 ops/s | 26,213 ops/s | 1.07x（+6.8%） |
| Stable throughput | 26,936 ops/s | 24,865 ops/s | 1.08x（+8.3%） |
| p50 batch latency | 3.781 ms | 3.946 ms | 4.2% 小さい |
| p99 batch latency | 6.027 ms | 7.746 ms | 22.2% 小さい |
| Peak RSS | 約 11.94 MB | 約 12.16 MB | 約 1.8% 小さい |
| Closed storage | 約 10.608 MB | 約 10.593 MB | ほぼ同じ |
| Persisted runs/files | 2 SST | 7 files | scope が異なるため参考値 |

storage barrierが支配的になるstrict workloadでは、3-run中央値でMobileKVがLevelDBを約6.8%上回りました。差が小さくrun数も少ないため、優位の確証には追加反復が必要です。ここではbuffered fillと異なり、RSSもMobileKVの方がわずかに小さい結果でした。

## 5. SQLite 参考値

SQLite は Key-Value Store として `WITHOUT ROWID` table、WAL、4 KiB page、8 MiB cache、mmap 無効で測定した参考値です。LevelDB と MobileKV の主比較には含めません。

| Workload | Engine throughput | p50 | p99 | Peak RSS | Storage |
|---|---:|---:|---:|---:|---:|
| Sequential fill | 69,191 ops/s | 約 899 µs/batch | 約 7.199 ms/batch | 約 15.76 MB | 約 468.152 MB（WAL 含む） |
| Random read / reuse | 67,952 ops/s | 14.166 µs | 24.375 µs | 約 16.25 MB | — |

## 解釈

今回の host measurement から言えることは明確です。

1. MobileKVはLevelDBの単純なSwift移植ではなく、mobile-sized workload、batch write、bounded cache、cooperative maintenanceに絞ることで、今回固定した4 workloadのthroughput中央値でLevelDBを上回った。strictは3 runかつ差が小さいため、追加反復が必要である。
2. raw SST point parserにより、以前LevelDBを約2.4%下回っていたmmap random readを約17.8%上回るところまで改善した。p50/p95/p99もLevelDBより小さい。
3. 書き込み、warm mixed throughput、p99 latencyでもLevelDBを上回る測定結果がある。
4. それでもmmap/mixedのRSSとmixedのp50/p95はLevelDBより悪い。モバイル既定のbuffered modeはRSSを大きく抑えるが、random readではLevelDBより明確に遅い。
5. よって「全指標・全workloadでLevelDBより優れている」実装ではない。用途とmemory budgetに応じてread modeを選び、物理iPhoneで再検証する必要がある。

## 未検証事項

- 物理 iPhone の世代別 throughput と latency
- energy impact、thermal throttling、Low Power Mode
- device flash の cold read、write amplification、空き容量不足時の挙動
- foreground/background transition 中の長時間 workload
- memory warning、jetsam pressure 下の mmap resident page 回収
- 長時間 soak、fuzz、実機での強制終了・再起動・電源断 fault injection
- compression を有効にした LevelDB との、I/O と CPU の総合比較

次の性能判定は simulator ではなく、対象とする実 iPhone 上で同じ deterministic runner を XCTest または専用 benchmark app に組み込み、signpost、MetricKit、energy log、thermal state と一緒に測る必要があります。
