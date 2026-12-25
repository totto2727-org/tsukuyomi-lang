# Item 363 — MCP の状態分離と並列化

同じセッションで 2 件ずつ計 16 件のツール呼び出しを実行すると、中央値は 149 ms から 80 ms に短縮した。プロンプト 2,048 件の一覧を 16 回生成する時間は 289 ms から 137 ms に短縮した。小規模な入力ではいずれも中央値の増加はなかった。

## 状態と実行順序

- [ルーター](../../toolchain/std/mcp/router.tky)をセッションから分離した。`sessionNew ()` はフェーズとクライアント情報だけを持つ。`handleMessage` と `handleRawJson` は不変の `McpRouter` を第 1 引数に取る。
- [サーバー](../../toolchain/std/mcp/capabilities.tky)は初期化、要求の受け付け、終了をセマフォで同期する。準備完了後は不変のセッションを取得し、許可を返してからツールやリソース、プロンプトを処理する。終了時に状態を破棄し、受け付け済みの処理は完了まで進む。
- `McpTransport.exchange` が要求ごとに応答を返す。`send`、`recv`、共有受信箱を削除した。通知の戻り値は `None`。クライアントは応答 ID を照合し、欠落や不一致を拒否する。`withMcpSession` 内では `Async` を使える。初期化結果は `clientInitialization` で取得する。
- ツール、リソース、プロンプトの一覧では 256 件から記述子だけを `@parallelism.map` に渡す。コールバックと可変状態は渡さない。出力は直列時と同じ `@map.values` の順で、256 件未満は直列で処理する。
- [FSL アダプター](../../toolchain/std/mcp/mcp_conformance_test.tky)の `stepMcpState` はルーター、状態、操作から次の状態と結果を返す純粋関数に変更した。状態の読み書きはアダプターの境界に限定した。

## 計測

Apple M1 Pro、macOS 27.2、同じコンパイラとランタイムを使用。変更前の `7191606` と変更後を `tky build --release` で C11 にコンパイルした。初期化とウォームアップ 1 回を除き、各条件を別プロセスで 9 回ずつ、順番を入れ替えて測定した。表は `@clock.nowMs ()` による経過時間の中央値。J はジョブ数を表す。

| 処理                            | 変更前 J=4 | 変更後 J=1 | 変更後 J=4 |
| ------------------------------- | ---------: | ---------: | ---------: |
| 単発の `tools/call` を 5,000 回 |     122 ms |     未計測 |     120 ms |
| `tools/call` を 2 件ずつ 8 回   |     149 ms |     未計測 |      80 ms |
| `prompts/list` 1 件 × 20,000 回 |     179 ms |     179 ms |     179 ms |
| `prompts/list` 256 件 × 128 回  |     270 ms |     187 ms |     130 ms |
| `prompts/list` 2,048 件 × 16 回 |     289 ms |     199 ms |     137 ms |

`tools/call` は同じ `InMemoryMcpServerLayer` に `McpServer.handleRaw` で JSON を送り、全応答の ID と結果の有無を検査した。単発ではツールが直ちに返る。並列時は `@fiber.zip` で 2 件ずつ送信し、各ツールが整数の積和と剰余を 200 万回反復して結果を返す。これは CPU 負荷を与える合成試験で、外部通信時間を含まない。

`prompts/list` は各プロンプトに必須引数を 4 個登録し、準備完了状態の `handleMessage` を呼んだ。応答中の記述子の総数を照合した。JSON 文字列への変換と通信は計測に含まない。2,048 件の条件で、変更後の J=1 と J=4 の比は約 1.45 倍。変更前との比較には直列部分の実装変更も含む。

## 検証

`tky -j 4 test --no-sync std/mcp` と同じコマンドの `--backend c` 指定で、各 116 件が同じ順序で成功した。[追加テスト](../../toolchain/std/mcp/mcp_wbtest.tky)では、並行要求の応答の対応、応答の欠落と ID 不一致、各 257 件の記述子と直列出力の一致を検査した。

コンパイラの変更と並行していたため、パッケージ単体の検査は同じソースを置いた隔離モジュールで実施した。`tky check --fix std/mcp` は変更なしで成功し、`tky prove --no-sync std/mcp` は依存先を含む契約 2,039 件と FSL 3 件に合格した。`tky fsl sync --check-sync std/mcp` も 3 件に合格した。リポジトリ全体の結果は[総合報告](parallelization-report.md)を参照。
