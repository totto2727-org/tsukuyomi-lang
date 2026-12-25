# Item 363　HTTP、文書配信、型推論、MCP の並列化

macOS arm64、4 ワーカー、4 ジョブで測定した。表は経過時間の中央値で、単位は ms。HTTP は `a51dbfc`、ほかは `7191606` を比較元とした。各リンクに試行数、直列時の結果、測定範囲を記載した。

| 対象                                         |                小規模の前 → 後 |                                     中〜大規模の前 → 後 |
| -------------------------------------------- | -----------------------------: | ------------------------------------------------------: |
| [連続 HTTP 受付](parallelization-http.md)    |                   単発 87 → 83 |                               HTTP/2 の 31 件 270 → 120 |
| [ネイティブ文書配信](parallelization-doc.md) |       4 KiB 1 件 1.156 → 0.604 |                              4 KiB 64 件 17.885 → 4.608 |
| [DAG の型推論](parallelization-types.md)     | 1 パッケージ × 20 回 348 → 344 | 16 パッケージ × 5 回 1,088 → 518、48 × 2 回 1,621 → 728 |
| [MCP ツール](parallelization-mcp.md)         |        単発 5,000 回 122 → 120 |                                  2 件ずつ 8 回 149 → 80 |
| [MCP プロンプト一覧](parallelization-mcp.md) |     1 件 × 20,000 回 179 → 179 |   256 件 × 128 回 270 → 130、2,048 件 × 16 回 289 → 137 |

文書配信は実際の `tky doc --serve` を起動し、生成後に受け付けた要求を測定した。先行 1 件の受信が遅れた場合、後続 30 件は変更後の J = 1 で 117.024 ms、J = 4 で 5.841 ms だった。HTTP 16 件の連続 GET は 81 → 82 ms、メモリ層 2,000 件は 5 → 5 ms だった。小さな時間差には測定のばらつきが含まれる。広い依存層を 1 ジョブで検査する場合は変更前より遅かった。

## 取り除いた互換処理

- HTTP の手動受付 API と重複するレイヤーを廃止した。文書配信から Python プロセス、`ServeCommandSpec`、`buildServeCommandSpec`、ブラウザー起動を削除した。`compiler/`、`std/`、`cmd/` に `python3` の参照はない。
- 暗黙の trait 探索、グローバルな逐次採番、旧インターフェース形式を廃止した。MCP はルーターとセッションを分離し、共有受信箱と `send` / `recv` を `exchange` に置き換えた。
- Cranelift の `_cranelift` 複製とその出力予測、tkyx の旧 Wasm ターゲットへの再試行と release 指定を外す再試行を削除した。

## Item 363 の統合検証

`4db0b96` までの複数エントリーポイント対応を統合した。ビルド対象には `cmd/tky` を指定し、リポジトリ全体のテストには共有モジュールに移ったデモも含めた。

- `tky -j 4 check .`、`tky -j 4 prove .`（契約 5,339 件、FSL 30 件）、`tky -j 4 fsl sync --check-sync .`（30 件）が成功した。AEL は 53 エンティティ、3,916 / 3,916 公開シンボル、315 / 315 アンカーでエラー・警告とも 0 件。
- `tky -j 4 test --no-sync .` の出力先を分離し、先行ビルド、Stage B、ローカル CI の Stage C で各 20 バッチ、6,983 件が成功した。3 回とも成功行の内容と順序が一致した。改行を含む `PASS` 行の SHA-256 は `6a686a15b3858bc0f070344f3af94bb52f7d1019a0916ef106b5d640fd1c6a54`。
- ローカル CI は `vp run --no-cache ci` で 11 / 11 が成功した。Node 26.15.1 と Binaryen 129 を指定し、Swift、Kotlin、Go の連携も実行した。macOS のリンカーは Cranelift のオブジェクトにプラットフォーム情報がない旨の警告を出した。
- 負例はすべて終了コード 1 だった。可変配列を `@parallelism.map` で捕捉すると `TKY-TYPE-007`、純粋関数から `@parallelism.jobs` または `@parallelism.configure` を呼ぶとそれぞれ `Async` または `Proc` が不足して `TKY-EFF-002` になった。
- [コールドブートストラップ](../../toolchain/scripts/bootstrap.tkyx)は 6 段すべてに成功した。AArch64 の Cranelift が分岐距離の上限を超えたため、Binaryen 129 で未使用要素を削除し、重複関数と類似関数を統合して並べ替えた。割り当て追跡を有効にしたまま Wasmtime で C11 を生成し、`live_allocations=0` を確認した。

| 生成物                          |   バイト数 | SHA-256                                                            |
| ------------------------------- | ---------: | ------------------------------------------------------------------ |
| Stage B/C の C11                | 79,313,799 | `fb09423fdb30b79ae14eb975610df21e6ae2063120e335850ffad7298c117f27` |
| Stage B/C の実行ファイル        | 91,670,384 | `7cfa6830e2f2b2f135dca5e8268660cb3d7c5e99ff545d9412c56ff1624d363a` |
| 検証済み `_build/wasm/tky.wasm` | 41,947,877 | `6abbea49d9d7136b2049dea962d0ec368653418807405f1fdc157aec19602915` |

## Item 362 の計測と共通の実行方針

対象は `feat/parallelize-compiler-std-cli`。`7e22ef6` に移植した。以下の前後計測は移植前の `c23ad8b` と Item 362 変更版の比較。4 ワーカーで、701 テストの実行は 1,169 → 726 ms、8 ファイルの FSL と 64 契約の検証は 293 → 129 ms になった。小規模入力では起動コストを超える改善は確認できない。大規模でも tgrep は 1.7% 遅かった。

## 実行方針

- [std/parallelism](../../toolchain/std/parallelism/parallelism.tky) の `jobs` が返す上限を以下では J とする。`-j 0` と省略時はランタイムのワーカー数。ネイティブの `detect_worker_count` はオンライン CPU 数を 4〜16 に制限し、`TKY_FIBER_WORKERS` または `TKY_WORKERS` で 1〜128 に変更できる。`-j N` はワーカー数まで、1 なら直列。Wasm は 1。map、mapFiles、mapProcesses は 2 件未満で直列、それ以上では `@array.parallelMapChunked` に最小幅 1 を指定し、実行時に J 以下の連続区間へまとめる。実行時の明示分割の上限は 64。
- [compiler/cli_driver/spec.tky](../../toolchain/compiler/cli_driver/spec.tky) の `rawJobArgs` は doc と bench の個別パーサーにもコマンド前後の jobs を通す。明示指定、TKY_JOBS、設定ファイルの順。`driver.tky` の `runWithDriverEnv` が全コマンドに反映し、`tools_exec.tky` の `execBench` は並列無効指定も反映する。
- [ランタイム](../../toolchain/crates/tky-runtime/csrc/tky_rt.c) の `tky_proc_set_jobs` と `tky_fiber_create` は実行予算を子に継承する。外部プロセスの waitpid は同期のまま。テストバッチ内では予算を 1 にし、同一プロセス内で外部実行の並列度が掛け算にならないようにした。子プロセス内部の独自スレッドは別枠。capture のパイプに close-on-exec を付けて、他の子が書き込み端を持ち続けるのを防いだ。設定と spawn だけを保護し、待機と読み取りを排他区間から外した。
- 自己検査で再帰の深い AST が 2 MiB の子スタックを超えたため、予算を設定した Fiber の子は呼び出し側と同じ大きさの仮想スタックを予約する。通常の Fiber の既定値は維持。コンパイラのメインは既定 64 MiB で、同時ジョブ数に応じて仮想メモリ使用量が増える。
- `compiler/types/builtins.tky`、`compiler/mir/wire_json.tky`、`compiler/codegen_{c,cranelift,wasm}`、`crates/tky-cranelift-bridge/src/{wire,lower}.rs` が標準パッケージの予算操作を各ターゲットへ渡す。旧世代の言語ブリッジは parallelMapChunked 未対応なので、[bootstrap.tkyx](../../toolchain/scripts/bootstrap.tkyx) の Stage A 用コピーだけ map に置換する。Stage B、C は変更なしのソースをコンパイルする。

## コンパイラの適用箇所

表の単位は ms、左が変更前、右が変更後。異なる工程が同じコマンドに含まれる場合、そのコマンド全体の時間を記した。加算はできない。既定は J、表の直列条件に加えて J = 1 のときも直列。

| ファイルと関数                                                                                             | 並列単位と直列条件                                                                                                                         |                          小規模 |                             中〜大規模 |
| ---------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------: | -------------------------------------: |
| `compiler/pkg/pkg.tky` prefetchSources、cacheSources                                                       | 読み込み待ち 8 ファイル未満は直列。読み込み後、元の順でキャッシュに反映                                                                    |             check 13.68 → 13.51 |                  check 842.63 → 592.86 |
| `compiler/types/checker.tky` parseFilesIntoCached、`package_wave.tky` parseOneSnapshot                     | 8 ファイル未満と部分区間は直列。診断と宣言を添字順に復元                                                                                   |          1 パッケージ 350 → 314 |                  16 ファイル 582 → 512 |
| `compiler/types/package_inference.tky` planInference、inferLevel、inferPackage（Item 363）                 | 依存層ごとに型推論を並列化。1 件は直列。出力は ID 順                                                                                       |  1 パッケージ × 20 回 348 → 344 |       16 パッケージ × 5 回 1,088 → 518 |
| `compiler/cli_driver/check_exec.tky` checkFiles、checkFilesLoop、mergeChecks                               | 8 ファイル未満と修正モードは直列。個別の診断を結合して sortDiagnostics                                                                     |                   13.68 → 13.51 |                        842.63 → 592.86 |
| 同 runNativeTestBatchesLoop、runNativeTestBatch、linkAndRunBatch、publishBatches、trimBatchCoverage        | 1 バッチは直列。MIR メタデータを不変化し、作業先を分離。標準出力、標準エラー、カバレッジをバッチ順に回収                                   |            1 件 120.42 → 122.53 |               701 件 1,169.47 → 726.00 |
| `compiler/prove/fsl.tky` checkWorkspaceFslDriftForDir、checkFslFile                                        | 2 ファイル未満または fslc なしで直列。各ファイル内は check、verify の順。ドリフト判定は親で実施                                            |   1 FSL と 1 契約 40.50 → 42.16 |       8 FSL と 64 契約 293.05 → 128.83 |
| `compiler/prove/contracts.tky` verifyContracts、solveContract                                              | 16 契約未満は直列。各ソルバーに不変の入力を渡す                                                                                            |                        上と同じ |                               上と同じ |
| `compiler/cli_driver/build_exec.tky` compileCSources、compileCSource                                       | build と test で共有。外部 C 1 ファイルは直列。出力先を分け元順でリンク                                                                    |                 529.25 → 528.97 |             8 ファイル 706.42 → 566.92 |
| 同 writeCUnitSources、writeCraneliftUnitJsons と `compiler/codegen_wasm/codegen_wasm.tky` wbEmitPkgsCached | キャッシュミス 4 件未満は直列。C、MIR JSON、Wasm 本体を別々に生成し、書き込みは入力順                                                      | C 1 → 1、CL 5 → 5、Wasm 12 → 12 | C 65 → 35、CL 129 → 82、Wasm 609 → 520 |
| 同 compileCUnitTriples と `crates/tky-cranelift-bridge/src/bin/tky-cranelift-emit.rs` main                 | 2 単位未満は直列。xargs の -P と --multi の --jobs を J に統一。Rust は連続区間ごとの scoped thread。単独起動の 0 は available_parallelism |          コンパイル単独は未計測 |                  Rust は上の CL に含む |
| `compiler/docgen/write.tky` writeDocSiteWithOptions、drWriteRoute                                          | 12 ルート未満と dry-run は直列。ページ生成と保存を並列化し、マニフェストは元順                                                             |                 507.63 → 508.88 |                        865.62 → 849.55 |
| `compiler/bench/discover.tky` discoverBenchmarksInWorkspace、bdMerge                                       | 対象の非標準パッケージ 8 未満は直列。検出後に再採番。測定対象の実行時間は含まない                                                          |                     8.15 → 8.05 |                        145.49 → 145.93 |

### 型検査と順序の制約

[型検査の詳細](parallelization-types.md)に明示 import、層ごとの不変スナップショット、採番とキャッシュ無効化の規則を記載した。Wasm の累積キャッシュキー、関数インデックス確定、最終モジュールの組み立ては直列。[コード生成の詳細](parallelization-codegen.md)に 3 方式の比較を記載した。

## 標準ライブラリと試作 CLI

[HTTP・プロトコルの表](parallelization-http.md)と[ファイル探索・CLI の表](parallelization-cli.md)も本報告の一部。ファイル、全対象関数、既定値、直列条件、計測条件と未計測箇所を記載した。

- `std/http_server` の LoopbackHttpServerLayer は接続や HTTP/2 ストリームを受け付け次第、要求を Fiber へ渡す。同時ハンドラーはセマフォ上限 J で制限し、完了待ちのバッチ区間を持たない。旧 serveNext、serveReady、serveCount、drainReady、NativeLoopbackHttpServerLayer を削除し、メモリ層とループバック層は RouterSlot を共有する。同一 HTTP/2 接続で遅い 1 件と 3 クライアント × 10 ラウンドを重ねると 270 → 120 ms（31 要求成功）、単発ループバックは 87 → 83 ms、メモリ層 2,000 件は 5 → 5 ms。詳細は [HTTP の表](parallelization-http.md)。
- [ネイティブ文書配信](parallelization-doc.md)は `cmd/tky` の J 個の Fiber で HTTP/1 リスナーを共有する。`compiler/docgen` が静的ファイルのパスを検査し、GET と HEAD に応答する。
- RPC は 8 件から最大 2、PubSub は 64 購読者から J、JSON-RPC と LSP のエンコードは 256 件から J、Stream.mapPar は先頭チャンク 2 件から指定並列度。JSON-RPC の大規模変換は 82 → 57 ms。[MCP](parallelization-mcp.md) は初期化と終了を同期し、独立の要求と 256 件以上の記述子を並列処理する。Array は既存の 256 件と明示分割を維持した。通知順や字句順、細粒の純粋関数は変更していない。
- fs_walk、tfd、tdu は 4 ディレクトリ、ファイル変換と tgrep は 8 ファイルから自動並列。大規模の中央値は探索 423 → 94、tfd 122 → 113、tdu 11 → 9、tgrep 505 → 513 ms。tjq は 4 ファイルまたは 256 KiB の NDJSON から入力順に分割・集約し、80 → 30、377 → 87 ms。slurp と複数入力の標準入力は直列。tawk は NR、変数と BEGIN/END を共有し、fsl_testgen_target_tky は 1 要求を 1 出力先へ変換するため直列。

## 計測条件

macOS arm64、論理 CPU 10、メモリ 32 GiB。同時に他のビルドとブートストラップが動作していた。コンパイラのドライバーは変更前と変更後を同じ clang -O0 でビルドし、同じライブラリ、4 ワーカーで交互に起動した。予熱 1 回の後、各 3 回の中央値。改善の小さい項目と小入力の遅延に統計的な有意差は主張しない。コンパイラのコマンド全体は最終修正後に再計測した。個別の型検査、コード生成、標準ライブラリと CLI は各詳細報告の条件を使用した。

- check、doc --html、bench --dry-run、prove --no-sync は main に加えて小が 1 パッケージ × 1 ファイル × 1 関数、大が 20 × 8 × 10。FSL なしの prove は 13.27 → 13.13、521.63 → 424.49 ms。
- test --no-sync --enable-coverage --pbt-runs 0 は整数の同値判定 1 件と 701 件。全試行で stdout と stderr が一致。prove は effect_row_soundness の FSL と独立した整数の事前・事後条件を使用。外部 C は独立した整数関数を別ファイルに置き、build --no-cache --backend cranelift で測定した。
- コード生成はクリーンキャッシュで個別 1 回。ネイティブのオブジェクトと実行結果、最終 Wasm は変更前、変更後 -j 1、変更後 auto で一致。ランタイムを更新するとネイティブのキャッシュは無効になり、同じランタイムで -j 2 から auto に変更した再実行では全方式で 17/17 ヒットした。

## Item 350・Web 遷移改善との統合

- `3f4d9d4` の Web 遷移と証明対象、検証上限を維持し、`7e22ef6` に再移植した。上流の regex 修正（`c7b68c1` を取り込んだ `33916ba`）、AEL 更新、試作ツールの安全 API 移行を採用した。CLI の差分は並列化に必要な 12 ファイルに限定した。コンパイラのビルトイン定義で `@sys.jobs` に `Async`、`@proc.setJobs` に `Proc` を要求する。当時のシリアル実装は旧言語ブリッジ用の並列処理テンプレートに限定した。
- パッケージの準備、コード生成、独立契約の解決は不変データを渡し、作業領域を `@mut.withLocalMut` 内に確保する。I/O と呼び出し側の可変状態を使う処理には Effect を伝播した。添字は実配列の境界を検査し、分割幅の計算では 1 以下の並列度を先に処理する。
- 4 詳細表の所要時間は移植前の実測値で、Item 350 によって追加された検査の実行コストを含まない。移植版の検証件数と固定点はこの節で管理する。

### 移植版の統合検証

- `tky -j 4 check .`、`tky -j 4 prove .`（契約 5,321 件、FSL 30 件）、`tky -j 4 fsl sync . --check-sync`（30 件）が成功した。コンパイラ 3 件と HTTP 3 件の生成ファイルは入力ハッシュのみ変更した。
- `tky --target-dir _build/isolated-root -j 4 test --no-sync .` と CI 内の `tky test --no-sync .` はいずれも 20 バッチ、6,844 件成功。全成功行の順序と内容が一致した。成功行の SHA-256 は `05712685e4a835d399e77c35b6d0f75f1cf48f3b8a1014be14113481b4ae1dc7`。出力 7,568 行のうち、テストが作成する `/tmp/tky-clidrv-wb-*` 名を含む 6 行だけに差があった。ディレクトリ名だけを共通文字列に置き換えると全行が一致した。macOS の ld がプラットフォーム情報のないオブジェクトに警告を出した。
- `TKY_NODE=/opt/homebrew/bin/node vp run --no-cache ci` は 11/11 成功。Rust テストは 88 件成功。先行試行では Node のラッパー経由の SIMD 検査が失敗したため、Node 26.15.1 の実体を指定した。別の試行では Wasmtime のプラグインキャッシュ測定が 9.194 ms となり、2 ms 未満の制約に違反した。実装・しきい値を変更せず、同じ CI を再実行して通過した。
- 既定の PATH で省略された Kotlin・Go の検証は JDK 21、Kotlin 2.5.0 と Go 1.27.3 を指定して別に実行した。Kotlin デモと双方向 E2E、Go の順方向と逆方向の E2E が通過し、Kotlin の未解放数は 0 だった。その後、これらのツールも PATH に含め、JAVA_HOME と TKY_GO_BIN を設定した CI で 11/11 が成功した。3 回の全体テストで成功行の SHA-256 と一時パス正規化後の出力が一致した。

### 移植版の個別検証

- `tky -j 4 check tools/<名前>` と `tky -j 4 test --no-sync tools/<名前>` を実行した。tgrep 5 件、tfd 4 件、tdu 3 件、tjq 6 件が成功した。別途実行した `std/fs_walk` は 294 件、`std/http_server` は 539 件、`std/parallelism` は 2 件、`std/pubsub` は 3 件、`std/stream` は 8 件、`compiler/types` は 443 件が成功した。パッケージごとの件数には重複がある。
- `@parallelism.mapFiles` に渡すコールバックから外部の MutableArray に書き込む負例は `TKY-TYPE-007` のみで失敗した。純粋関数からの `jobs ()` および `configure 2` は、それぞれ `Async` と `Proc` の不足として `TKY-EFF-002` で失敗した。
- `.ael/ael.lock` は既存のテスト本文と生成ヘッダーの変更を反映した。AEL は 53 エンティティ、所有範囲 3,911/3,911（100%）、参照先 315/315、エラー・警告 0 件。互換性文書 19 件と Tier 1 の 514 項目も検証した。

### Wasm の検証条件

AArch64 で Cranelift 0.138.2 が自己コンパイルしたモジュールをリンクするとき、分岐距離が上限を超えた。標準の検証を先に行い、このエラーに限り Binaryen の未使用要素削除、重複関数の統合、関数の並べ替えを適用して再試行する。統計を有効にした開発版モジュールを維持し、再試行でも C11 の生成と `live_allocations=0` を検査する。検証した環境では `TKY_WASM_OPT` に Binaryen 129 の `wasm-opt` を指定した。手順は [BOOTSTRAP.md](../../toolchain/BOOTSTRAP.md) を参照。

### 移植版の 6 段コールドブートストラップ

`TKY_REPO_ROOT=$PWD TKY_WASM_OPT=/path/to/wasm-opt tkyx scripts/bootstrap.tkyx` を Stage 0（`7e8522f`）から実行し、6/6 が成功した。履歴上のブリッジをビルド中にベースを `7e22ef6` に移し、現行コードを読む Stage A 以降はコンパイラ、ランタイム、標準ライブラリに変更を加えていない。Stage B と Stage C は C11 と実行ファイルの両方が `cmp` で一致した。上記のテストに使用したコンパイラとも同一だった。第 6 段では AArch64 用の再試行が動作し、Wasmtime で C11 を生成して `live_allocations=0` を確認した。

| 生成物                          |   バイト数 | SHA-256                                                            |
| ------------------------------- | ---------: | ------------------------------------------------------------------ |
| Stage B/C の C11                | 79,178,506 | `980eff429ceea1c9efdf108283344e590ee31f1346e297840f7cd45d075ce59e` |
| Stage B/C の実行ファイル        | 91,534,144 | `e98f7cb1c83a578d5d7f977b9dc765a5b67ca5b5f7a02afcfb51dddec2b1465a` |
| 検証済み `_build/wasm/tky.wasm` | 42,637,902 | `4fd611ed781cad146f621496ef76f08aa886d56f4610cff7d7c01ef313975670` |

### 移植前の統合検証（計測時の参考）

- `tky -j 4 check .`、`tky -j 4 prove .`、`tky -j 4 fsl sync . --check-sync` に成功。契約 4 件、FSL 検査 30 件。テスト生成時に compiler/types 2 件、compiler/prove 1 件、std/http_server 3 件の生成ファイル先頭のハッシュを同期した。仕様と期待動作の本文は変更していない。
- `tky -j 4 test .` は 20 バッチ、6,758 件が成功。失敗時のカバレッジ修正後に `tky --target-dir _build/isolated-root -j 4 test --no-sync .` を実施し、同じ 6,758 件が同じ順で成功した。CLI の jobs の優先順位、パッケージのエラータグ・スロットとキャッシュ境界を含む。個別の `tky test std/<pkg>` は http_server 539、array 146、fs_walk 294、mcp 113、rpc 47、jsonrpc 5、lsp 3、pubsub 3、stream 7、parallelism 2 件が成功。依存先が重複するため合算していない。探索と CLI の 319 件には fs_walk を含む。
- `cargo test --release -p tky-cranelift-bridge` はライブラリ 12 件、ジョブ引数 2 件が成功。`cargo fmt --check -p tky-cranelift-bridge` と `git diff --cached --check` に成功。ネイティブのテストリンクで macOS のプラットフォーム情報がない旨の ld 警告が出た。
- 明示的な `-j 1`、`-j 4`、`-j 0` で、異なる 13 ファイルに対するエラー診断と 49 個のドキュメントの全バイト列が一致。build、test、check、prove、doc、bench は引数を付けて実行した。
- 701 件の分岐を含むテストを `-j 1` と `-j 4` で比較。成功時は 3 バッチ分の JSON、2/2 分岐の集計、両出力、終了コードが一致。366 件目を意図的に失敗させると、いずれも 365 件の成功を表示して終了コード 1。後続の未公開バッチ分を片付け、残る JSON 1 件も一致した。他のジョブがすでに実行した副作用は取り消せない。
- `TKY_FSLC` に実際の fslc を呼び出す計測ラッパーを設定し、8 ファイルの check と verify の前後を記録。並行状態を観測するため各起動に 40 ms を加え、速度計測から除外した。（ワーカー数、-j）を (4,1)、(4,2)、(4,0)、(2,100)、(1,0) としたとき、最大同時起動数は順に 1、2、4、2、1。各ファイルの check 完了後に verify が開始し、すべての標準出力・標準エラーが一致。
- `@parallelism.map` が MutableArray を捕捉する負例を check すると TKY-TYPE-007 を検出。不変配列 17 要素の正例は C、Cranelift、Wasm で同じ 17 を出力し、Wasmtime の live_allocations は 0。
- [HTTP/2 の再現手順](parallelization-http.md)を 5 回実行。1 接続上で 2 つのハンドラーが互いに重なって実行され、各要求の本文とステータスが一致した。

### 統合時の注意点

- 同じルートでブートストラップとテストを同時に走らせると、`scripts/bootstrap.tkyx` が Stage A の直前に掃除する `_build/cache` にテスト用の合成ソースが含まれ、読み込みに失敗する。テストには `--target-dir _build/isolated-root` を指定して合成ソースを分離した。Cranelift の一時オブジェクトは引き続き対象ディレクトリ配下の `_build/cranelift` を使うため、同じ対象へのテスト実行を重ねない。`TKY_CACHE_DIR` の変更だけでは合成ソースの置き場は変わらない。
- コンパイラ、ランタイム、標準ライブラリ、Cranelift ブリッジの ABI を合わせて更新する。既存の配布コンパイラがリポジトリの新しい文法に対応しない場合は、履歴上のブリッジを順に使用する。型検査と HTTP の制約は上記のとおり。
- `std/parallelism` はプロセス全体のコア数設定を変更しない。ビルドサーバーなどで複数のコンパイラプロセスを同時に起動すると、それぞれの予算が有効になる。キャッシュ・出力ディレクトリとホスト全体の並列度は起動側で調整する。
