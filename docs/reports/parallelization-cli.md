# Item 362 — CLI とファイル探索の並列化

Item 350 への移植で、設定の取得には `Async`、作業領域を使う関数には `Mut` を明示した。tfd と tdu は CLI からコンテキストを受け取り、必須のスレッド数を `getIntRequired` で取得する。探索の分割幅は `chunkFor` が計算する。バイト先読みは入力終端をバイト値の範囲外の −1 で表す。以下の時間は `7e22ef6` への移植前に計測した。[移植後の検証](parallelization-report.md)を参照。

## 実行条件

既定の並列度は [std/parallelism](../../toolchain/std/parallelism/parallelism.tky) の `jobs ()` が返す実行予算。ネイティブの [ランタイム](../../toolchain/crates/tky-runtime/csrc/tky_rt.c) はオンライン CPU 数を基にワーカー数を決める。計測機は論理 CPU 10 個。明示した `-j 1` または探索オプションの `threads = 1` は直列実行を維持する。各パッケージの `tky.pkg` に直接依存を追加した。

| ファイルと関数                                                                                                                                                       | 既定の変更と直列条件                                                                         | 分割と集約                                                                                                                                                    |
| -------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [std/fs_walk/fs_walk.tky](../../toolchain/std/fs_walk/fs_walk.tky) の `defaultWalkOptions`、`walkTree`、`walkSubtrees`、`buildSubtreeThunks`、`walkFilesParallel`    | 1 → 自動。深さ 0、直下の対象ディレクトリ 4 未満、ファイル変換 8 件未満は各段で直列           | 連続範囲を予算以内に分割。各範囲の結果を元の順に結合し、既定のソートを維持                                                                                    |
| [tgrep/cli.tky](../../projects/cli/tgrep/cli.tky) の `parseArgsWithTty`、[search.tky](../../projects/cli/tgrep/search.tky) の `runSearch`                            | 4 → 自動。8 ファイル未満は直列                                                               | 探索と無視規則の処理は直列。検索結果をファイル順に連結                                                                                                        |
| [tfd/cli.tky](../../projects/cli/tfd/cli.tky) の `parseTfdArgs`、[walker.tky](../../projects/cli/tfd/walker.tky) の `walkAllRoots`、`walkRoot`                       | 4 → 自動。対象 4 ディレクトリ未満と最初の一致で停止する場合は直列                            | 各範囲の探索結果を順に結合                                                                                                                                    |
| [tdu/cli.tky](../../projects/cli/tdu/cli.tky) の `parseTduArgs`、[scanner.tky](../../projects/cli/tdu/scanner.tky) の `scanRoot`、`runSubdirChunk`、`mergeScanParts` | 4 → 自動。対象 4 ディレクトリ未満は直列                                                      | 範囲ごとに集計し、警告も順に回収。ハードリンクの重複は親で照合                                                                                                |
| [tjq/main.tky](../../projects/cli/tjq/main.tky) の `processInputs`、`queryJobs`、`queryPart`、`mergeQueries`                                                         | 1 → 自動。標準入力を含まない 4 ファイル以上、または単一入力の NDJSON が 256 KiB 以上で並列化 | ファイル順または 64 KiB 以上を目安に LF 直後で分割。末尾は短くてもよい。分割不能なら直列。入力全体の集約が必要な slurp、null 入力、複数入力中の標準入力は直列 |

`tjq` の各ファイバーが評価コンテキスト、正規表現キャッシュ、結果配列、バッファ、カウンターを所有する。親は入力順に出力を連結し、最初の失敗までの出力と最後に出力した値の真偽を維持する。並列経路は全範囲の完了まで出力を保持するため、出力量に応じてピークメモリと初回出力までの時間が増える。

## 直列を維持した箇所

- [tawk/main.tky](../../projects/cli/tawk/main.tky) の `runTawk` と [vm/vm.tky](../../projects/cli/tawk/vm/vm.tky) の `runProgram`、`processInputsLoop`、`runRecordBuf` は変数、レコード番号、入力位置、出力を同じ `AwkState` で更新する。ファイル境界でも状態が続くため並列度は 1。
- [fsl_testgen_target_tky/main.tky](../../toolchain/cmd/fsl_testgen_target_tky/main.tky) の `runCli` は標準入力の要求 1 件またはテスト計画 1 件を変換し、出力先 1 か所に書く。独立した複数要求を受け付けないため並列度は 1。両ツールは変更がなく、前後計測の対象外。

## 前後計測

同じ C バックエンドとランタイムで変更前のソースと変更後をビルドした。1 回の予熱後、実行順を交互に変えて各 5 回測定した。表はプロセス起動と標準出力の回収を含む中央値（ミリ秒）。同じホストで他のビルドも実行しており、小差の解釈には注意が必要。

小規模は 1 ディレクトリに JSON 1 ファイル、大規模は 32 ディレクトリに各 32 ファイル。各ファイルは整数の id を持つ JSON 64 行。`tjq` の複数ファイル測定では大規模の先頭 128 ファイルを使用。単一 NDJSON は 4 行と 32,768 行。

| 対象                                             | 小・変更前 | 小・変更後 | 大・変更前 | 大・変更後 |
| ------------------------------------------------ | ---------: | ---------: | ---------: | ---------: |
| `walkFilesParallel` でパスを取り出して件数を出力 |      9.431 |      8.491 |    423.460 |     93.566 |
| `tfd json`                                       |      9.137 |     11.878 |    122.456 |    113.377 |
| `tdu -k`                                         |      8.745 |      8.211 |     11.072 |      8.861 |
| `tgrep -c id`                                    |      8.672 |      8.589 |    504.963 |    513.359 |
| `tjq .id`                                        |      9.120 |     10.238 |     79.771 |     29.674 |
| `tjq --ndjson .id`                               |      7.415 |      7.216 |    376.561 |     87.013 |

大規模の `tgrep` は約 1.7% 遅くなり、この入力では改善を確認できなかった。小規模の `tfd` と単一ファイルの `tjq` でも増加した。全ケースで前後の標準出力が一致した。探索ベンチマークの比較は件数のみ。

## 検証

- [fs_walk_wbtest.tky](../../toolchain/std/fs_walk/fs_walk_wbtest.tky) で 6 ディレクトリを 4 並列の上限で探索し、末尾のディレクトリも確認した。
- [tjq_wbtest.tky](../../projects/cli/tjq/tjq_wbtest.tky) に順序、終了判定、エラー直前の出力、CRLF と最終行の境界のテストを追加した。
- ネイティブ実行で `-e` の最終値が false、複数ファイルの途中で構文エラー、CRLF の 29,000 行に続く構文エラーを比較した。標準出力、標準エラー、終了コード（順に 1、5、5）は変更前と一致した。
- 大規模 6 ケースを `TKY_FIBER_WORKERS` が 1、2、10 の各条件で再実行した。複数ファイルの `tjq` は 64 ファイルを使用。全条件で標準出力、標準エラー、終了コードが一致した。
- `tky test --no-sync` は各対象で成功した。PASS は fs_walk 294、tgrep 5、tfd 4、tdu 3、tjq 6、tawk 4、fsl_testgen_target_tky 3 の計 319 件。
- 変更した 4 CLI の `tky check` は成功した。初回の共有ルートからの `tky check std/fs_walk` と `tky prove --no-sync std/fs_walk` は検査時に担当外の compiler/cli_driver、compiler/codegen_wasm、std/http_server、std/mcp の型エラーで停止した。ワークツリー内の一時モジュールに同一の fs_walk をコピーして検査し、元の std を `TKY_STD_DIR` に指定して `tky fsl sync std/fs_walk --check-sync` と `tky prove --no-sync std/fs_walk` を実行した。型検査、元の FSL の差分検査、fslc check と verify が成功した。fs_walk の FSL と Oracle は変更していない。統合後のルート検証は[総合結果](parallelization-report.md)を参照。
