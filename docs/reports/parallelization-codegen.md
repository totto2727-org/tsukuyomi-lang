# Item 362 — パッケージ別コード生成

Item 350 への移植で、C・MIR JSON・Wasm の一時マップとバッファを `@mut.withLocalMut` 内に閉じた。結果の読み出しは添字を検査し、1 ジョブ時の直列化はランタイムが行う。以下の時間は `7e22ef6` への移植前に計測した。[移植後の検証](parallelization-report.md)を参照。

## 実装範囲

[ジョブ設定](../../toolchain/std/parallelism/parallelism.tky) の `jobs ()` が返す解決済みの並列度を使う。既定は [ランタイム](../../toolchain/crates/tky-runtime/csrc/tky_rt.c) のワーカー数。環境変数による指定がなければオンライン CPU 数を 4～16 に制限する。全経路でジョブ数が 1 以下、または未生成パッケージが 4 未満なら直列実行する。それ以外は `@parallelism.map` が ⌈未生成数 / ジョブ数⌉ 件ずつ連続した範囲に分割し、`@array.parallelMapChunked` で元の添字に戻す。実際の同時実行数はランタイムにも依存する。

| 対象とファイル                                                  | 並列処理                                                                                                                          | 直列処理と理由                                                                                                                                                                      |
| --------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [C](../../toolchain/compiler/cli_driver/build_exec.tky)         | `writeCUnitSources` がパッケージ別に `generatePkgUnitC` を呼ぶ                                                                    | `writeCUnitSourcesOrdered` が一時パスを発行し、ファイルとオブジェクト一覧を入力順に書き出す。書き込みエラーの順序を保つ。                                                           |
| [Cranelift](../../toolchain/compiler/cli_driver/build_exec.tky) | `writeCraneliftUnitJsons` が `serializeMirUnitWireJson` を呼ぶ                                                                    | `writeCraneliftUnitJsonsOrdered` が JSON と出力先の対応を順に記録する。Rust CLI の処理は別工程。                                                                                    |
| [Wasm](../../toolchain/compiler/codegen_wasm/codegen_wasm.tky)  | `wbEmitPkgsCached` がミス分の `wbCollectBodies` を分配する。`wbEmitClosIdxList` と `wbEmitFnIdxList` が関数本体をエンコードする。 | `wbPlanPkgs` は前の累積キーに依存するため順に照合し、ヒット分を適用する。`wbPublishBodies` がミス分を入力順に定義して .wbody を保存する。パッケージに属さない本体は最後に適用する。 |

`queueNativeInputs` と `wbQueueInputs` は不変の入力にメタデータを対応付ける。各ワーカーは不変 Map から専用の MutableMap を作る。Wasm の文字列オフセットはスキャン後に固定し、関数本体のバイト列は String に変換して返す。モジュールと可変バッファはワーカー間で共有しない。並列経路では全ミス分の生成結果を保持するため、直列経路よりピークメモリが増える可能性がある。

## 計測方法

各ケースで新しい作業ディレクトリとキャッシュを使い、`tky build --build-stats` の `timingsMs.codegen_emit_ms` を記録した。小は main と 2 関数のパッケージ 1 個、大は main と各 64 関数のパッケージ 16 個。各関数は直前の関数の結果に定数を加え、main は各パッケージの最後の関数を呼ぶ。各 1 回で、同じマシン上の他のビルドの負荷を含む。C はソース書き出しまでで外部コンパイルを除く。Cranelift は Rust CLI、Wasm はモジュール全体の処理も計測区間に含む。

## 統合時の再計測

同じホストで `_build/bin/baseline` と `_build/bin/last` を使用し、`TKY_FIBER_WORKERS=4` で比較した。3 条件の順序は変更前、変更後 auto、変更後 -j 1。小数点以下は計時器の分解能未満。

| バックエンド | パッケージ数 | 変更前 (ms) | 変更後 -j 1 (ms) | 変更後 auto (ms) |
| ------------ | -----------: | ----------: | ---------------: | ---------------: |
| C            |            2 |           1 |                1 |                1 |
| C            |           17 |          65 |               65 |               35 |
| Cranelift    |            2 |           5 |                7 |                5 |
| Cranelift    |           17 |         129 |              174 |               82 |
| Wasm         |            2 |          12 |               11 |               12 |
| Wasm         |           17 |         609 |              607 |              520 |

両方のドライバーから同じ Rust ブリッジを呼んだ。変更前のドライバーは jobs を指定しないため、Rust がホストの並列度を選ぶ。この測定ではブリッジ自体の変更前後を分離できない。大規模ケースでは同一バイナリの auto が 3 経路とも -j 1 より短かった。

## 検証

- 18 ビルドが成功。各ケースでキャッシュヒットはゼロ。C と Cranelift はそれぞれ 3 条件でオブジェクトの SHA-256 が一致し、標準出力は小で 2、大で 39952 だった。
- Wasm 最終バイナリは 3 条件でバイト一致した。.wbody は初期実装の -j 1 と auto で全 19 件が完全一致した。変更前との比較ではキャッシュキーが異なった。TKWB ヘッダーのキー長に従いキーを除いて比較し、本体数と各本体のバイト列が一致した。
- ランタイム更新後にキャッシュを作成し直し、並列度を 2 から auto に変更した。3 方式すべてで 17/17 パッケージを再利用し、コード生成とリンクを省略した。
- 初期実装の担当差分と std/parallelism を HEAD に重ねた隔離環境で `tky check --no-plugins --no-fmt --no-lint compiler/cli_driver` と `tky fsl sync --no-sync compiler/codegen_wasm` が成功した。FSL は 24 件。新しい状態型は追加していない。
- `tky test --no-sync compiler/codegen_wasm` は共有環境で compiler/types の compiler_effect_row_soundness に TKY-FSL-003 が発生した。隔離環境では依存先の型検査テストを実行中に第 1 バッチで真偽値のアサーションが失敗した。失敗したテスト名はログから確定できず、全件合格は未確認。以降の結果は[統合検証](parallelization-report.md)を参照。
