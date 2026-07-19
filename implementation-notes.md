# Implementation Notes - Swift storage engine feasibility

- cwd: repository checkout for `muukii/swift-key-value-store`
- git root: `swift-key-value-store`
- origin: `https://github.com/muukii/swift-key-value-store.git`
- started: 2026-07-20 JST

## 設計判断

- GitHub repositoryは履歴のないempty repositoryだったため、既存baseへPRを作るのではなく`main`の初回commitとして公開する。Swift package、tests、benchmark source、Tuist demo definition、検証reportを含め、生成されたXcode project/workspace、build artifact、配布zip、user-specific stateはcommitしない。
- 公開成果物からローカル絶対パスを除去し、別appへのsystem return labelが写り込んだ`demo-reopen.png`はcommit対象外にした。reopen検証自体はテキスト記録とtestsに残す。crash probeの既定scratch pathもsession固有名から`mktemp`へ変更し、caller指定pathは削除しない。
- Swift 6.4の`@_assemblyVision`と全関数診断をRelease buildへ一時的に適用し、SST point lookup、`BinaryReader`、`BytewiseKey`、Bloom filter、`WriteBatch`の実際のinline cost/benefitと残存callを調べた。属性は通常のshipping buildには常設せず、性能診断としてのみ利用する。
- `@_transparent`は`-Onone`でも診断前に強制inlineされ、Swift公式も単なるinlining希望には`@inlinable` / `@inline(__always)`を推奨しているため不採用。`@_specialize`はRelease WMOが`estimatedByteCount`の`Array` / `ArraySlice`版を既に生成しているため不採用。`@_effects` / `@_semantics`は契約違反がundefined behaviorとなり、Foundation `Data`のARC/COW境界を手で保証できないため不採用。
- `@_alwaysEmitIntoClient`（Swift 6.3以降の正式表記は`@export(implementation)`）を`WriteBatch`の小さなpublic APIで試し、client側の`init` / `put` callが消えることはassemblyで確認した。しかし9組のAB/BAではengine throughputのpaired中央値が約+1.45%、stable throughput中央値が約-0.94%で採用基準に届かなかったため、製品sourceには残さない。
- 安定したownership modifierの`consuming`を`WriteBatch.put/delete`へ採用した。11組の静かなAB/BA（100万件、64-byte value、batch 100）ではengine throughputのpaired中央値が約+2.05%、11組中10組で改善し、p50/p95は約1.7%/4.0%短縮、stable throughputは実質横ばいだった。`Database.put/delete/write`までownershipを広げた版は追加7組で約+0.39%と方向が安定しなかったため不採用。既配布binary frameworkではcalling convention変更になり得るが、本成果物はsource packageであり、呼び出し後も値を使う場合はSwiftがcopyを挿入する。
- SST point lookupは、`Data`ベースのreaderとlookupごとのrestart offset配列生成をやめ、一度だけpinした`UnsafeRawBufferPointer`から境界付きで読む。restart offsetは全件検証後にin-place参照し、restart keyは一時`Data`を作らずtarget keyと直接比較する。raw primitiveだけを`@_noLocks + @inline(__always)`にして、allocation/lockを将来混入させた場合にcompilerが拒否する範囲へ限定した。
- 2026-07-20追加検討: Swiftのunderscored attributesは公式reference自身がSwift monorepo外での利用を強く非推奨としているため、公開API/ABIには露出させない。Swift 6.4でcompileでき、ReleaseのSIL/assemblyまたは反復benchmarkで効果を確認できる内部hot pathだけに限定し、効果なし・回帰・undefined behavior前提のattributeは採用しない。
- 実装フェーズへ移行し、暫定 package / module 名を `MobileKV` とする。名称は disk format の互換性を示さないよう `LevelDB` を含めない。
- minimum deployment target は、未指定のため実装開始時点では iOS 17 / macOS 14 とする。新しい `Span` を public API の前提にせず、所有する `Data` を安定した境界に使う。
- public API は同期 core を基本とし、1 operation ごとの actor hop を hot path に置かない。database 内部の同期と lifecycle-aware maintenance は別層にする。
- WAL は batch ごとの sequence、operation count、CRC32C を持つ単一フレームとし、末尾の部分書き込みだけを torn tail として切り捨てる。完全なフレームの checksum failure は corruption として隠さない。
- memtable はまず bytewise ordered skip list とし、key ごとに sequence 付きの複数 version と tombstone を保持する。これにより point read、range scan、snapshot、後続 compaction の同じ内部表現を作る。
- manifest は起動時間が履歴長に比例しない full snapshot とし、CRC付きtemporary fileのsync、atomic rename、directory syncで置換する。manifest transitionは`.buffered`設定でもbarrierを弱めない。
- snapshot はclass lifetimeでversion retentionを管理する。最後の参照が解放されたときにdatabaseへ通知し、将来のcompactionが古いversionを破棄できるようにする。
- SST v1 は4 KiB目標のprefix-compressed data block、16-entry restart、block CRC32C、table-wide Bloom、checksummed index/filter/footerで構成する。1 user keyの全versionは同じblockに置き、point lookupで複数blockを探さない。4 KiBは8 MiB cache下のrandom readでLevelDBとblock粒度を揃えるため、初期の16 KiBから変更した。
- SST readerは全fileをmmap/一括readせず、header/footer/index/filterだけをopen時に読み、data blockは`pread`する。block cache導入前もSST全体を常駐させない。
- flush開始時は新WALを作成し、旧WAL群と新WALの両方を参照するmanifestを先にcommitしてからmutableをswapする。SST完成後はSSTをsync/renameし、SSTと新WALだけを参照するmanifestをcommitしてから旧WALを削除する。
- automatic flushはutility QoSのserial maintenance queueで行う。flush失敗は黙って捨てずengine stateへ保持し、次のwriteを失敗させる。明示`flush()`成功でretry errorをclearする。
- compaction v1はmobile向けtiered policyとして、overlapするSST数が閾値を超えたとき全runを1つへmergeする。live snapshotより新しいversionを全て残し、oldest snapshot以下は最初の1versionだけ残す。
- readerはimmutable `TableVersion`を強参照してstate lockを離れる。compaction入力SSTは旧versionの最後のleaseが解放されたdeinit時に削除し、in-flight `pread`中のfileを先に回収しない。
- CRC検証済みraw data blockはdatabase単位のhard-limit LRUへ課金する。index/filterに加えてcache使用量とhit/missをmetricsへ公開し、memory pressure時は`releaseCachedBlocks()`で即時解放できる。
- unified benchmarkのgeneratorは16-byte key、SplitMix64の4 value variant、同seedのFisher-Yates orderに固定する。operation latency、maintenance、open、p50/p95/p99/max、logical/allocated bytes、peak RSS、cache metricsをJSONで出す。
- compaction inputは各SSTにつき1 decoded blockだけを保持するk-way iteratorへ変更する。sequential compaction readはforeground LRUをpopulateせず、hot blockを一時scanで追い出さない。
- release benchmarkでLevelDBとの差が大きかったため、memtable nodeのlevel配列とsingle-version配列を廃止した。12 linkをnode内へ固定し、version履歴はoverwrite時だけallocate、昇順keyはlevel tailへ直接appendする。
- compaction outputもstream writerへ切り替え、全entryのsort/materializeを廃止した。k-way merge順のままsnapshot retentionを判定し、current key/versionと1 output blockだけを主要作業setにする。
- random readのmiss costを下げるためcache valueをdecoded entry配列からCRC検証済みraw blockへ変更した。point lookupはrestart keyをbinary searchし、target付近だけをparseして該当valueだけをcopyする。block目標はLevelDBと同じ4 KiBへ合わせた。
- random read profileでCRC32C、generic `Data.lexicographicallyPrecedes`、`pread`が主要hotspotと確認できたため、保存形式を変えずCRC32Cをslicing-by-8へ変更し、SST index keyは8-byte big-endian prefixと`memcmp` fallbackで比較する。CRC trailerはtemporary concatenationを作らずincrementalに計算する。
- arm64ではchecksumを無効化せずread性能を維持するため、core/API/state machineはSwiftのまま、CRC32CだけをARMv8 intrinsicへ接続する小さなC targetに分離する。非arm64ではSwift slicing-by-8実装へfallbackする。
- SST read modeはmobile既定のbounded `pread` + 8 MiB LRUと、read-heavy用途のwhole-file mmapを明示的に選択可能にする。mmapはmiss時のsyscall/copyを減らす一方、OS page cacheを含むresident memoryが増えるので、memory pressure時に`madvise(MADV_DONTNEED)`相当を要求する。
- compactionはimmutable inputからの再実行モデルとし、entry境界とmanifest公開直前にduration/byte budgetと外部interruptionを確認する。中断時はtemporary outputを削除して現versionを変更しない。foreground flushはcompactionへinterruptionを要求するが、WAL/flush自体は正しさのため中断しない。
- storage profileはdirectory作成直後にPOSIX `0700`、backup exclusion、iOS Data Protection classを適用し、後続のWAL/SST/MANIFESTへdirectory属性を継承させる。canonical `userData`はbackup対象、`rebuildableCache`だけをbackup対象外とする。
- 「LevelDB より速い」を単一の主張として扱わず、読み書き比率、データ量、値サイズ、耐久性設定、並行度、対象 OS / ハードウェアを固定したベンチマーク上の目標として評価する。
- Swift への移植だけで性能が上がるとは仮定せず、LevelDB の設計上の制約を変えることによって上回れるかを評価する。
- 最初の現実的な目標は iOS / iPadOS の実機、bytewise key、単一アプリプロセス、LevelDB の disk-format 非互換とする。互換性よりも低い write amplification、copy 削減、bounded recovery、メモリ解放性を優先する。
- mobile v1 は server 向けの最大 throughput を狙わず、foreground p99、open/recovery、論理書き込み量、peak/suspended memory、energy impact を主要指標とする。
- database の正しさを background execution に依存させない。foreground から background へ移る際は WAL の確定と安全な停止だけを必須にし、compaction は block/range 単位で中断・再開可能にする。
- core package は UIKit / UIApplication に依存させない。別の lifecycle adapter が background、memory pressure、Low Power Mode、thermal state を engine へ通知する。
- v1 は app-private store の single-process / single-writer とする。App Group、widget、extension の同時 open は ownership と file coordination が別設計になるため対象外とする。
- 全 SST の常時 mmap は既定にせず、fixed-size block readとhard-limit付きcacheをmobile標準にする。mmapはメモリ増を許容できるread-heavy profileでのみ明示的に選ぶ。

## 逸脱点

- compressionは未実装。1 KiB値の現ベンチマークではcompression CPUと圧縮率が結果を大きく変えるため、まず`.none`同士でcoreを比較し、Snappy等は別軸で追加する。
- range scanは現時点で各sourceのentryを一度materializeしてmergeする。point readとcompactionはboundedだが、大きなrange scan用のpublic streaming cursorは未実装。
- LevelDBのon-disk format/API互換性は実装しない。既存databaseのdrop-in replacementではなく、mobile workloadに最適化した新しいformat/APIとして性能を比較する。
- iOS demoはbackground/memory warning時にcompaction interruptionとcache/page releaseを要求するが、Low Power Mode・thermal stateに応じた自動policyはまだapp側へ公開していない。

## トレードオフ

- raw SST parserはmmap random readを大きく改善した一方、`MobileKV.o`の`__text`を約0.95%増やした。実測改善（paired中央値約+16.9%）がcode-size増を十分上回るため採用した。`@_noLocks`自体が高速化するのではなく、raw leafがallocation/lock-freeであることを検査するunderscored compiler contractとして使う。
- 完全互換の再実装は比較しやすい一方、既存設計の性能上限も継承する。限定された API / ワークロード向けの新設計なら勝ち筋は増えるが、LevelDB の代替としての汎用性は下がる。
- 100% pure Swift は達成可能性を下げる。core / API は Swift とし、OS syscall、hardware CRC、Snappy/Zstd には薄い C/system boundary を許す方が性能目標には妥当。
- Swift Concurrency の Task / actor を 1 operation ごとの hot path には置かず、同期 core と専用 maintenance worker の上に async API を構成する方針が有力。
- iPhone では常時 parallel compaction を行わず、utility QoS の incremental compaction を基本とする。Low Power Mode、thermal state、background expiration、memory pressure で速やかに縮退・停止する。
- canonical user data と rebuildable cache では backup、file location、durability、file protection が異なるため、storage profile として明示的に分ける。
- `userData` profile は Application Support と backup を基本とし、`rebuildableCache` profile は Caches または backup exclusion を基本とする。tmp/Caches に唯一の WAL や canonical SST を置かない。
- durability は少なくとも buffered / barrier / strict を区別し、同一モードで LevelDB と比較する。canonical user data の既定は性能だけを理由に弱めない。

## 検証

- 最終sourceはSwift 6.4とSwift 6.3のReleaseで37 tests / 12 suitesが全passした。追加testはentry header、restart offset順序、先頭restart、value長、tombstone、unknown kindのcorruption境界をraw point lookupで検証する。AddressSanitizerとThreadSanitizerでも同じ37 testsが全件passした。
- 初回commit用checkoutへ移植後も独立した`/tmp` scratch pathからSwift 6.4 Releaseの37 tests / 12 suitesを再実行し、全件passした。`mktemp` scratch管理へ変更したcrash probeも10回×20,000 recordsを再実行し、全件復旧とtemporary directoryのcleanupを確認した。
- 最終sourceをXcode MCPでiPhone 17 Pro / iOS 27.0 Simulator向けにbuildし、errors 0 / warnings 0を確認した。raw parserと`consuming`適用前に行った同demoのinstall/run・UI操作確認とは分け、最終差分についてここで主張するのはbuild compatibilityまでとする。
- 最終sourceでcrash recovery probeを再実行し、20,000 acknowledged recordsを強制終了後に復旧する試験を10回、計200,000 recordsすべてで再open・照合した。
- raw parser単体の9組AB/BAではmmap random readが689,250から813,874 ops/s（独立中央値+18.1%、paired中央値+16.9%）、p50が1.416 usから1.167 usへ短縮した。`MobileKV.o __text`は235,956から238,192 bytes（+0.95%）、benchmark executableは+0.55%だった。
- 最終MobileKVとLevelDBを100,000件×1,024-byte、自然close store、OS page cache warmで11組交互測定したmmap random read中央値は726,791対616,858 ops/sで、MobileKVが約17.8%高速だった。11組すべてでMobileKVが上回り、p50/p95/p99は1.292/1.959/2.542 us対1.500/2.167/2.917 us。peak RSSは約134.9 MB対114.1 MBでMobileKVが約18.2%大きい。
- 最終再測定のbuffered fill（5 run）はMobileKV 1.280M engine / 461.7k stable ops/s、LevelDB 261.8k / 243.1kで約4.89x / 1.90x。warm mixed（5 run）は224.2k対149.1k ops/sで約1.50x、p99は10.583対14.084 usだがp50/p95とRSSはMobileKVが悪い。strict fill（3 run）は28.0k対26.2k engine、26.9k対24.9k stable ops/sだった。
- Apple Swift 6.4 toolchain で `OSAllocatedUnfairLock`、`F_BARRIERFSYNC`、`F_FULLFSYNC` が利用できることをローカル compile snippet で確認した。
- binary coding、CRC32C、torn WAL tail、sequence/tombstone memtableの5テストが成功した。workspaceがFile Provider配下のため通常の`.build`に付くFinderInfoがcodesignを阻害し、SwiftPM scratch pathを`/tmp`へ分離した。
- LevelDB README は very limited maintenance と明記。最新 release は 1.23 (2021-02-23) だが、main には 2026-03-11 の依存更新、C++17 移行、deadlock 修正がある。放棄ではなく survival maintenance と判断。
- 現行 source では write leader が一つの queue を処理し、background compaction も DB ごとに一系統。sustained parallel write / compaction に設計上の改善余地がある。
- 公式 db_bench の既定は 1,000,000 entries、100-byte values、1 thread。README 掲載値は 2011 年のため、現代ハードウェアの基準値には使わない。
- ローカルはApple Swift 6.4 (`swiftlang-6.4.0.25.4`, arm64 macOS 26.5)。upstream LevelDB commit `7ee830d02b623e8ffe0b95d59a74db1e58da04c5`を、追加CMake installなしの専用scriptでstatic libraryへbuildし、LevelDB C API / SQLite 3.51.0 / MobileKVを同一generatorで比較した。
- LevelDB baselineはoptional Google CRC32C libraryをlinkせずupstream内蔵portable CRCを使い、MobileKVはApple Silicon hardware CRCを使う。checksum検証有無は揃えたがCRC implementation自体は同一ではなく、結果はstock dependency構成を含む製品比較として扱う。
- Apple は foreground から background へ入った delegate 処理を通常 5 秒以内に返すよう求め、長い処理は明示的な background task と expiration handling を必要とする。compaction 完了をこの猶予に依存させない。
- Apple は iOS の過剰な disk writes、頻繁な file create/delete/rename、不要な `fsync` / `F_FULLFSYNC` を避けるよう案内している。small SST の大量生成より、少数の大きめ segment と batch write を優先する。
- Data Protection の access availability は file protection level と端末 lock 状態で変化するため、WAL/SST/MANIFEST 全体に一貫した protection を適用し、protected data unavailable を明示的な open/access error とする。
- iOS の memory termination threshold は端末依存であるため、固定の「安全な cache 容量」を仮定しない。active/suspended memory を実機で測定し、app が明示 budget を指定できるようにする。
- Apple の mobile performance guidance は main-thread synchronous file I/O を避け、launch、responsiveness、memory、disk writes、energy を個別に測ることを求める。engine benchmark もこの分類に合わせる。
- raw parser適用前のApple Swift 6.4 Release、Apple M5 Pro、macOS 26.5で100,000件×1,024-byte、4 MiB write buffer/memtable、8 MiB cache、buffered durability、no compression、batch 100を測定した。sequential fill中央値はMobileKV 1.211M foreground ops/s・350k stable ops/s、LevelDB 226k foreground・212k stable ops/s。MobileKVのstable throughputは約1.65倍、batch p99は0.284 ms対14.172 ms、storageは106.5 MB対110.4 MB、peak RSSは38.3 MB対19.6 MBだった。
- raw parser適用前に自然なclose後の同datasetをprocess-cold/OS-cache-warmでrandom readした中央値は、MobileKV mmap 581k ops/s、LevelDB checksum有効 595k ops/sで約2.4%差だった。p99は3.000 us対3.125 us、peak RSSは134.8 MB対114.1 MB。MobileKV bufferedは399k ops/s・約40.1 MBだった。これは今回の最終再測定でmmap 727k対617k、buffered 481kまで改善した。
- raw parser適用前のread/write/delete混在100,000 operation中央値はMobileKV mmap 178k ops/s対LevelDB 144k ops/sで約1.24倍だった。最終warm mixed再測定では224k対149kで約1.50倍になったが、p50/p95とRSSがLevelDBより悪い傾向は残った。
- strict durabilityの10,000件fill中央値はMobileKV 23.5k stable ops/s対LevelDB 21.1k、p99は7.106 ms対8.451 msだった。SQLite WALの100,000件fill/read中央値は約69.2k/68.0k ops/sで、今回の条件ではMobileKVが明確に上回った。
- raw parser適用前はrandom/model/corruption/storage/maintenanceを含む36 tests / 12 suitesがpassした。SST bit flip、torn WAL tail、snapshotを含む1,000-operation reference model、mmap page/cache release、backup exclusion、外部compaction interruptionを検証済みだった。raw parser境界test追加後の最終件数とcrash probe再実行結果は本節冒頭の37 testsおよび計200,000 recordsで置き換える。
- raw parser適用前の36 testsもAddressSanitizerとThreadSanitizerでpassしていた。最終sourceでは37 testsを両sanitizerで再実行し、今回のtest matrix内ではmemory safety errorとdata raceは検出されなかった。
- compactionを全entry materializeからSSTごと1 blockのk-way mergeとstream writerへ変更し、100,000件×1,024-byte fillのpeak RSSは初期約164 MiBから36–46 MiB範囲へ低下した。
- raw parserと`consuming`適用前のiOS demoをXcode MCPでbuildし、iPhone 17 Pro / iOS 27.0 Simulatorへinstall/runした。seed 1,000、prefix scan、point put/delete、flush、3 SSTから1 SSTへのcompaction、cache release、close/reopen後の再scanを画面とaccessibility hierarchyで確認した。Deleteの初回不達はXcode 27 betaのsynthesize座標とhierarchy frameのoffsetで別buttonをtapしていたためで、正しい座標では`Last Operation: Delete`とsequence更新を確認した。最終sourceは別途build成功まで再確認した。

## 未解決の確認事項

- 最優先プラットフォームは iOS / iPadOS に決定。対応する最低 OS version と対象端末世代は未指定。
- LevelDB互換性は要件未指定のまま非互換設計を選んだ。既存LevelDB storeをmigrationなしで開く必要があるなら、この成果物の範囲では満たせず、別途migration/importerが必要。
- App Group を使う widget / extension との multi-process access が v1 必須かは未指定。現時点では main app process の single-writer/single-process を仮定する。
- 主用途が canonical user data か、再生成可能な cache/index かは未指定。API は両 profile を混同しない設計とする。
- product要件としてのminimum deployment targetは未指定。現成果物はiOS 17 / macOS 14に固定し、`Span` / `RawSpan`をpublic APIへ露出しない。

## 作業中スナップショット

- 判定: Swift 6.xでmobile workload向けengineは実装可能。現prototypeは今回固定したsequential fill、mmap random read、warm mixedのthroughputでLevelDBを上回り、strict fillも3-run中央値では上回った。ただしstrictの差は小さく追加反復が必要で、mmap RSS、mixed p50/p95、buffered random-read throughputはLevelDBより悪い。
- 実装済みの差別化: atomic-batch WAL、少数のimmutable run、bounded-memory streaming compaction、cooperative preemption、bounded cache/mmapの明示選択、Bloom/index、mobile file policy、lifecycle integration。
- 公開性能条件: 同一 durability / compression / memory budget で主要操作の p99 と open/recovery を改善し、logical disk writes と suspended memory を減らす。throughput は burst sync/import workload の副次指標とする。
- 最初の mobile trace: clean open + initial reads、unclean reopen、scroll while syncing、autosave、update/delete churn、background expiration、memory/thermal pressure。Small 10 MiB / Primary 100 MiB / Large 1 GiB を暫定スケールとする。
- 本番比較対象は LevelDB だけでなく SQLite WAL も含める。LevelDB より速くても、mobile の実用基準で SQLite に明確な利点がなければ製品価値は不足する。
- CMakeなしでupstream LevelDBを直接compileするscriptと、LevelDB C API / SQLiteの共通native baselineを実装済み。native側もopen/prefill/operation/stable-close/directory size/peak RSSを分離して再比較できる。
- Swift package、CLI benchmark、native baseline、crash probe、Tuist iOS demoが存在し、37 correctness testsとfair host benchmark matrixは完了した。残る重要な製品化検証は、物理iPhoneでのcold launch/recovery、foreground jank、background expiration、energy、thermal、active/suspended memory測定である。
