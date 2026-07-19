# MobileKV

MobileKV は、iOS アプリ内のプライベートな永続データを対象にした、Swift API の LSM-tree 型 Key-Value Store です。WAL、memtable、SST、snapshot、flush、compaction、クラッシュ復旧までを実装しています。

macOS の Apple Silicon ホストで行った同条件の比較では、LevelDB に対して次の結果になりました。

- buffered の連続書き込みは、engine throughput で約 4.89 倍、open/close を含む stable throughput で約 1.90 倍
- mmap のランダム読み込みは約 1.18 倍。11組の交互測定すべてで LevelDB を上回った
- OS page cache warm の read/write 混在 workload は約 1.50 倍。ただし p50/p95 latency と RSS は LevelDB より悪い
- strict durability の連続書き込みは3-run中央値で engine throughput 約 1.07 倍。差の確証には追加反復が必要

これは対象を固定したホスト benchmark では LevelDB を上回った、という性能根拠です。一方、物理 iPhone での throughput、energy、thermal throttling、実ストレージ特性はまだ測定していません。モバイル実機で LevelDB を上回ることは、現時点では主張しません。測定条件と全結果は [outputs/benchmark-report.md](outputs/benchmark-report.md) に記載しています。

## 対応環境

- Swift 6（Swift 6.3 / 6.4 で検証）
- iOS 17 以降
- macOS 14 以降
- Swift Package Manager

## 設計

書き込みは、CRC32C 付き WAL に atomic batch として記録してから memtable に反映します。memtable が設定サイズに達すると、新しい WAL に切り替えながら immutable memtable を SST に flush します。SST は約 4 KiB の prefix-compressed block、restart point、Bloom filter、block CRC を持ちます。manifest は checksum 付きの完全な状態 snapshot として、temp file、同期、rename、directory sync の順で置き換えます。

主な性質は次のとおりです。

- `Database` は同期 API かつ thread-safe。アプリ側で actor や queue の境界を選べる
- `WriteBatch` 内の put/delete は一つの WAL record として atomic に commit
- torn WAL の末尾は reopen 時に検出して切り詰め、途中の破損は corruption error にする
- snapshot は参照が生きている間、必要な古い version を compaction から保護
- immutable な `TableVersion` により、compaction と並行する reader が安全に旧 SST を参照できる
- compaction は k-way streaming merge。時間または入力 byte 数で中断でき、manifest publish 前なら一時出力を破棄する
- foreground flush は実行中の compaction に cooperative interruption を要求する
- buffered read は `pread` と上限付き LRU cache を使い、モバイル向けの既定値として RSS を抑える
- mmap read は read-heavy workload 向け。syscall と block copy を減らせるが、resident memory が cache 上限を超え得る
- SST point lookup は一度だけ pin した raw buffer を境界付きで読み、restart offset を検証後に in-place 参照する。lookup ごとの配列生成と restart key の一時 `Data` を作らない
- canonical user data と rebuildable cache を区別し、backup exclusion と iOS Data Protection class を directory 境界で設定
- CRC32C は Apple Silicon で ARMv8 hardware CRC を使う小さな C shim を含む。DB の API、状態管理、LSM 実装は Swift

既定値は `.barrier` durability、4 MiB memtable、8 MiB block cache、`.buffered` SST read、`.userData`、`.completeUntilFirstAuthentication` です。

## API

`Database` の call は同期的です。UI アプリでは main actor から直接呼び続けず、専用 actor または serial executor の中で所有してください。

```swift
import Foundation
import MobileKV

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

`Durability` は用途に合わせて選びます。

- `.buffered`: OS page cache への書き込み後に acknowledge。最速だが電源断で直近の write を失い得る
- `.barrier`: `F_BARRIERFSYNC`、利用できない場合は `fsync`。通常の app data 向けの既定値
- `.strict`: `F_FULLFSYNC` 完了後に acknowledge。canonical data の強い永続性が必要な箇所向け

read-heavy で RSS に余裕がある場合のみ `sstableReadMode: .memoryMapped` を検討してください。memory warning や background transition では `releaseCachedBlocks()` が raw block cache と mmap resident page の解放を OS に要求します。

## ビルドとテスト

Documents 配下が File Provider 管理の場合、SwiftPM の build artifact に Finder metadata が付いて codesign が失敗することがあります。この workspace では scratch path を `/tmp` に置きます。

```bash
swift test --scratch-path /tmp/mobilekv-test-build
swift build -c release --scratch-path /tmp/mobilekv-release-build
```

テストは WAL の torn tail、途中破損、SST bit flip、snapshot、flush/compaction/reopen、compaction interruption、mmap cache release、storage policy、および 1,000 operation の reference model 比較を含みます。

### Swift compiler の性能契約

Swift の underscored attributes は通常の最適化指定として広く付けていません。`@_assemblyVision` で Release code を診断し、実際に残っていた allocation と call を特定した上で、SST raw reader の小さな byte primitive だけへ `@_noLocks` を付けています。これは速度を直接上げる属性ではなく、将来その leaf へ allocation や lock を混入させない compiler check です。

`@_transparent`、`@_effects`、`@_specialize`、`@_alwaysEmitIntoClient` は個別に code generation を確認し、採用余地が残る候補には反復 benchmark も実施しました。debug semantics、undefined behavior、既存の自動 specialization、または測定上の効果不足を理由に shipping source へは採用していません。`WriteBatch` の buffer ownership には安定した `consuming` を使用しています。

## iOS デモ

デモは `Demo/Sources` にあり、Tuist の `Project.swift` から iOS 17 app を生成します。

```bash
mise exec tuist@4.201.0 -- tuist generate \
  --path . \
  --no-open \
  --cache-profile none
open MobileKVDemo.xcworkspace
```

`MobileKVDemo-Workspace` scheme を iOS Simulator で実行します。画面から次を確認できます。

- 1,000 row の deterministic seed
- point put/delete と bytewise prefix scan
- mutable memtable の SST flush
- 2 秒 budget の compaction と cooperative interruption
- block cache release
- WAL、SST、cache、sequence、snapshot の metrics
- close/reopen 後の復旧
- background transition と memory warning に連動した bounded maintenance

## ベンチマーク

MobileKV runner は一回の結果を JSON で出力します。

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

同じ natural-close store を mmap でランダム読み込みする例です。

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

LevelDB/SQLite baseline は共通の deterministic dataset と operation generator を使う native runner です。LevelDB checkout は指定 commit に固定され、違う commit では build script が停止します。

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

`operationsPerSecond` / `throughput_ops_per_second` は timed public-engine call の throughput です。`stableOperationsPerSecond` は MobileKV の open、workload、指定 maintenance、close を含みます。write latency の percentile は個々の put ではなく batch 全体の latency です。

## 現在の制約

- 一つの process 内での single-writer store。App Group を使う複数 process からの同時利用には対応しない
- group commit queue はない。複数 mutation は明示的に `WriteBatch` にまとめる
- value compression は未実装
- range scan は visible entry を materialize して sort する。大規模 scan 向け streaming cursor は未実装
- manifest は checksum 付き完全 snapshot であり、履歴 log ではない
- compaction は現在の SST 全体を一つの run に merge する。中断時は immutable input から再開ではなく再実行する
- mmap は 8 MiB block-cache limit とは別に SST page を resident にし得る。既定の buffered mode より RSS が大きい
- simulator の機能検証はできるが、simulator のベンチ結果は iPhone の性能根拠にはならない
- 物理 iPhone での性能、energy、thermal、storage pressure、長時間 soak、実際の電源断試験は未検証

このため、現状は性能根拠と復旧 test を持つ強い prototype です。production database として採用する前に、対象 iPhone 世代・実データ分布・アプリの lifecycle を使った実機 benchmark と長時間の fault injection が必要です。
