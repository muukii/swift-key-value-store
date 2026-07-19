# Swift underscored attributes 検証レポート

測定日: 2026-07-20
対象: MobileKV、Apple Swift 6.4 / 6.3、arm64 macOS Release build

## 結論

underscored attributeを広く付ける方針は採用しませんでした。Swift公式の警告どおり、意味を手で保証できないoptimizer contractは正しさを壊し得るためです。

実際に採用したのは次の2点です。

1. `@_assemblyVision`のRelease診断で、SST point lookupに残るallocation、copy、非inline callを特定した。
2. raw byteだけを扱う小さなprimitiveへ`@_noLocks + @inline(__always)`を限定し、将来allocationやlockを混入させないcompiler checkにした。

実性能のownership改善にはunderscored spellingではなく、安定した`consuming`を`WriteBatch.put/delete`へ採用しました。

## 属性ごとの判定

| 機能 | 判定 | 理由 |
|---|---|---|
| `@_assemblyVision` | 診断時のみ使用 | source-levelのruntime hazardとinline cost/benefitをRelease codeで確認できる |
| `@_noLocks` | raw leafのみ採用 | allocation/lock-free invariantをcompilerに検査させられる。速度を直接上げる属性ではない |
| `consuming` | `WriteBatch`へ採用 | 安定したownership modifier。不要なretain/releaseをcode generationから除去できた |
| `@_transparent` | 不採用 | `-Onone`でも診断前に強制inlineされ、debug semanticsとbodyの固定化が目的に合わない |
| `@_specialize` | 不採用 | Release WMOが`Array` / `ArraySlice`の必要な特殊化を既に生成していた |
| `@_optimize(speed)` | 不採用 | Releaseは既にspeed optimizationであり重複する |
| `@_effects(...)` | 不採用 | `Data`のARC/COW calling conventionを含む契約違反はundefined behaviorになる |
| `@_semantics` | 不採用 | Swift optimizerが認識するstdlib semanticsではなく、任意の高速化指定として使えない |
| `@_borrowed` / `@_owned` | 不採用 | parameter ownershipの用途ではなく、`@_owned`はexperimental flagも必要だった |
| `@_alwaysEmitIntoClient` | 不採用 | client callは消えたが、9組のpaired中央値は約+1.45%、stable throughputは約-0.94%だった |
| `@export(implementation)` | 不採用 | 上記の正式版。測定上の利益が採用水準に届かなかった |

## 実装した変更

- `RawBinaryReader`を追加し、`Data.withUnsafeBytes`のscope内だけでSST data blockを読む。
- restart offsetは全件の順序と範囲を検証した後、配列へcopyせずblock末尾からin-placeで読む。
- binary search中のrestart keyは一時`Data`へcopyせず、target keyのraw bytesと直接比較する。
- prefix-compressed keyのlinear scanだけは、次entryが前keyを参照するためowned `Data`を再利用する。
- valueを返す場合だけowned `Data`へcopyする。
- malformed entry header、restart metadata、value length、tombstone、unknown kindの境界testを追加した。

## 変更単体のA/B

条件: 100,000 entries、1,024-byte values、mmap readrandom、同一store、warmup後9組AB/BA。

| 指標 | 変更前 | raw parser | 差 |
|---|---:|---:|---:|
| Engine throughput中央値 | 689,250 ops/s | 813,874 ops/s | +18.1% |
| Paired ratio中央値 | — | — | +16.9% |
| p50 | 1.416 µs | 1.167 µs | -17.6% |
| `MobileKV.o __text` | 235,956 bytes | 238,192 bytes | +0.95% |
| Benchmark executable | baseline | +4,336 bytes | +0.55% |

`@_noLocks`単独の効果ではありません。allocation除去、borrowed raw比較、bounds validationの集約を含むparser設計の効果です。

`WriteBatch.put/delete`の`consuming`は、100万件、64-byte value、batch 100の11組AB/BAでforeground throughputのpaired中央値が約+2.05%、11組中10組で改善しました。p50/p95は約1.7%/4.0%短縮し、stable throughputは実質横ばいでした。

## 最終sourceとLevelDB

条件: 100,000 entries、1,024-byte values、natural-close store、checksum verification有効、OS page cache warm。mmap random readは11組をMobileKV→LevelDB / LevelDB→MobileKV（ML/LM）の交互順で測定しました。

| 指標 | MobileKV | LevelDB | MobileKV / LevelDB |
|---|---:|---:|---:|
| mmap random-read throughput | 726,791 ops/s | 616,858 ops/s | 1.178x |
| p50 | 1.292 µs | 1.500 µs | 13.9%小さい |
| p95 | 1.959 µs | 2.167 µs | 9.6%小さい |
| p99 | 2.542 µs | 2.917 µs | 12.9%小さい |
| Peak RSS | 134.91 MB | 114.13 MB | 1.18x |

MobileKVは11組すべてでLevelDBを上回り、paired ratio中央値は約1.174xでした。一方、mmapのpeak RSSは約18%大きいため、モバイル既定は引き続きbounded `pread` + block cacheです。

## 正しさと互換性

- Swift 6.4 Release: 37 tests / 12 suites pass
- Swift 6.3 Release: 37 tests / 12 suites pass
- AddressSanitizer: 37 tests pass
- ThreadSanitizer: 37 tests pass
- Xcode MCP: iPhone 17 Pro / iOS 27.0 Simulator向けbuild成功、error/warningなし
- crash recovery: 20,000 acknowledged recordsを10回、計200,000 recordsすべて再open・照合成功
- on-disk format変更なし
- 既存の直接callはsource compatible。`consuming`はcallerが値を後で使う場合にSwiftがcopyを挿入する。binary frameworkとして配布済みの場合はownership conventionを含むABI再検証が必要

underscored attributesのsemanticsは将来変わり得ます。`@_noLocks`はraw leafに局所化されているため、toolchain更新時にcompile failureまたはcode-generation差分が出た場合は、そのleafだけを再監査します。

## 参照資料

- [Swift Underscored Attributes Reference](https://github.com/swiftlang/swift/blob/main/docs/ReferenceGuides/UnderscoredAttributes.md)
- [Swift `@_transparent` semantics](https://github.com/swiftlang/swift/blob/main/docs/TransparentAttr.md)
- [SE-0377: `borrowing` and `consuming` parameter ownership modifiers](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0377-parameter-ownership-modifiers.md)
- [SE-0497: Controlling function definition visibility in clients](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0497-definition-visibility.md)
