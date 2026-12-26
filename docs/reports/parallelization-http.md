# HTTP とメッセージ処理の並列化

Item 350 への移植で、ルーターのマウントと参照はスロットの存在を検査し、欠損時には `HttpServerError` を返す。TLS 操作の `Ffi`、状態操作の `Mut`、ジョブ取得の `Async` を型に明記した。Item 363 の計測を除き、以下の時間は `7e22ef6` への移植前に計測した。[移植後の検証](parallelization-report.md)を参照。

## 処理単位と順序

並列度の予算 J は `std/parallelism.jobs ()`。HTTP、RPC、PubSub はそれぞれの `tky.pkg` で直接依存を宣言した。1 ジョブではこれらの処理を直列で実行する。

| ファイルと関数                                                                                                                      | 既定の並列度としきい値                                                                                                                           | 順序と直列に残した理由                                                                                                                                                                                                            |
| ----------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `std/http_server/server.tky` の `dispatchServerImpl`、`dispatchRawServerImpl`、`mountServerImpl`、`releaseServerState`              | スナップショットの同時読み取りは最大 64。mount と close だけが全許可を取得する。状態と件数は Ref から直接読む                                    | ルーター参照を保持してから許可を返し、ハンドラーを呼ぶ。更新時の配列変更と読み取りの競合を防ぐ                                                                                                                                    |
| 同ファイルの `dispatchBatch`、`dispatchRange`、`dispatchSerial`                                                                     | 0、1 件は Fiber なし。2 件以上は二分し、J 以内で zip。予算を使い切った区間は直列                                                                 | 左右の結果を入力順に結合。メモリ層に接続待ち行列はなく、単発 dispatch の呼び出しを自動で集約しない。バッチ内の副作用の実行順や並行 mount をまたぐ単一スナップショットは保証しない                                                 |
| `std/http_server/server.tky` の `RouterSlot` と `std/http_server/loopback_layer.tky` の `loopbackMountImpl`、`releaseLoopbackState` | ルーター読み取りは 1 許可、mount と close は全 64 許可を取得。`RouterSlot` はメモリ層とループバック層で共有                                      | スロット再利用時の競合を防止。Fiber には保持したルーター、リクエスト、ハンドル、件数 Ref を渡す                                                                                                                                   |
| 同ファイルの `acquireLoopbackState`、`loopbackServeLoop`、`loopbackPoll`、`loopbackReply`、`serveLoopback`                          | 要求ごとに `@fiber.fork`。同時ハンドラーはセマフォ上限 J（`@parallelism.jobs`、最小 1）。ポーリングの待ち時間は 50 ms                            | ネイティブキューが多重化した接続、HTTP/2 ストリームを requestId で対応付ける。受け付け次第 Fiber へ渡し、完了待ちのバッチ区間を持たない。serve は close まで継続する。旧 serveNext、serveReady、serveCount、drainReady は削除した |
| `cmd/tky/preview.tky` の `serveDocs` と `compiler/docgen/serve.tky` の `servePreviewRequest`                                        | J = 1 は直列、その他は J 個の Fiber がリスナーを共有。待ち行列は 64、送受信タイムアウトは各 30 秒                                                | HTTP/1 の GET と HEAD を処理し、接続ごとに静的ファイルを読み込む。[配信と計測の詳細](parallelization-doc.md)                                                                                                                      |
| `std/rpc/endpoint.tky` の `dispatchBatch`、`dispatchBatchLoop`                                                                      | 8 件未満は直列。以降は最大 2 Fiber                                                                                                               | 区間内は直列。応答と ID の並びを維持。ハンドラーの副作用の順序には依存できない                                                                                                                                                    |
| `std/mcp/router.tky` の一覧生成、`std/mcp/capabilities.tky` の要求処理                                                              | 記述子は 256 件から J。準備済みセッションは要求単位で処理                                                                                        | 初期化と終了を同期し、一覧の順序と要求 ID を保持。[MCP の計測](parallelization-mcp.md)                                                                                                                                            |
| `std/lsp/types.tky` の `encodeChangesLoop`、`std/jsonrpc/types.tky` の `encodePacket`                                               | URI ごとの編集、またはパケット内のメッセージが 256 件以上なら parallelMap。小規模は map                                                          | 添字順を保持。デコードの最初のエラー、通知や状態遷移の順序を維持                                                                                                                                                                  |
| `std/pubsub/pubsub.tky` の `publish`、`offerAll`、`publishAll`                                                                      | 購読者 64 未満は直列。以降は不変のキュー配列を J 以内で二分                                                                                      | 同一メッセージの配信を join してから次へ進む。購読者ごとの FIFO を維持                                                                                                                                                            |
| `std/stream/stream.tky` の `mapPar`、`mapParStart`                                                                                  | 指定並列度 1 以下では直列。2 要素未満の先頭チャンクは直列で蓄積し、最初の 2 要素以上のチャンクから指定並列度                                     | Item 350 の即時評価を維持し、蓄積済みの結果に後続をインデックス順で追記する                                                                                                                                                       |
| `std/array/array.tky` の `defaultGrainThreshold` と parallelFill、parallelMap、parallelMapWithIndex、各 Chunked 版                  | 既存の既定値 256 と `crates/tky-runtime/csrc/tky_rt.c` の TKY_ARRAY_PAR_DEFAULT_THRESHOLD を照合。自動分割の小規模フォールバックは既存実装を維持 | 明示チャンク指定は呼び出し側に委ね、公開ラッパーを変更しなかった                                                                                                                                                                  |

## 前後計測

同一ホストで 7 回の中央値、単位は ms。ネイティブは準備済み tky と C バックエンド、変更前の std と変更後の隔離コピーを使用した。ビルド時間を除外。ほかのビルドも同時に動いており、差の小さい値から速度向上は断定できない。

| 対象                                                                                                  | 小規模の前 → 後                | 大規模の前 → 後         |
| ----------------------------------------------------------------------------------------------------- | ------------------------------ | ----------------------- |
| MemoryHttpServer の GET /health。直列 dispatch と dispatchBatch の応答件数を照合                      | 1 件 0 → 0（ミリ秒分解能未満） | 256 件 2 → 1            |
| JSON-RPC 通知 65,536 件をエンコード。出力要素数を照合                                                 | 4 件 × 16,384 回 36 → 38       | 512 件 × 128 回 82 → 57 |
| [Item 363 のネイティブ文書配信](parallelization-doc.md)。J = 4、4 KiB の拡張子なし GET。11 回の中央値 | 1 件 1.156 → 0.604             | 64 件 17.885 → 4.608    |

実 HTTP/2 ストリームの計測は末尾に記載した。初回の 8 クライアント試行では変更前の接続がリセットされたため、両版とも 4 クライアントで比較した。

## 検証

初期のリポジトリ直下の `tky test std/http_server --no-sync` は既存の conditional_cache 生成物の差分 TKY-FSL-003 で停止。その後の統合検証で生成物のハッシュを同期した。詳細は[総合結果](parallelization-report.md)を参照。対象 8 パッケージに TKY-SYNC ブロックはなく、隔離コピーの `tky fsl sync . --check-sync` は 0 checks。ルートでのチェックは並行編集中の compiler/cli_driver 診断も含む。生成物と Oracle 依存テストを除いた隔離コピーで `tky test std/<pkg> --no-sync --backend c` を実施した。JSON-RPC では 257 件を直列変換と比較し、HTTP ではバッチの順序、件数、空ポーリング、2 クライアントの応答を検査する。

隔離先で TLS ブリッジを cargo build --locked --release してリンクし、HTTP 54、RPC 4、MCP 6、LSP 3、JSON-RPC 5、PubSub 3、Stream 7、Array 7 の計 89 件が成功した。HTTP/2 ネゴシエーションと 2 クライアントの応答は個別のテストであり、この段階では同じ接続上のハンドラーの重なりは未検証だった。git diff --check も成功。

## 同じ HTTP/2 接続での並行処理（Item 363）

Item 363 でバッチ待ちの API を削除し、`std/http_server/http_server_test.tky` の `LoopbackHttpServerLayer dispatches a second HTTP/2 stream while the first handler still runs` が常設の回帰テストになった。同じ HTTP/2 接続で `/gate` と `/release` を送り、先のハンドラーは `@queue.take` で待つ。後のハンドラーが `@queue.offer` で解除すると、両方が 200 と本文を返す。接続数 1、HTTP/2 要求 2、requestCount 2 を検査する。旧 `serveNext` / `serveReady` の独立検証コードと `NativeLoopbackHttpServerLayer` は API 削除に伴い撤去した。

## Item 363 の前後計測

macOS arm64、論理 CPU 10、メモリ 32 GiB。変更前は `a51dbfc` の `std/http_server`、変更後は作業ツリーの実装で、同じコンパイラ、ランタイム、J = 4、3 回の中央値を使用した。全試行で応答件数と内容が一致した。

| 対象                                                                          | 変更前 | 変更後 |
| ----------------------------------------------------------------------------- | -----: | -----: |
| TLS ループバック層の起動と単発 GET 1 件                                       |  87 ms |  83 ms |
| 同 16 件連続 GET                                                              |  81 ms |  82 ms |
| MemoryHttpServerLayer の dispatch 2,000 件                                    |   5 ms |   5 ms |
| 同一 HTTP/2 接続で遅い 1 件と 3 クライアント × 10 ラウンドを重ねる（31 要求） | 270 ms | 120 ms |

HTTP/2 の計測は遅い 1 要求を 20,000,000 回の整数計算、各クライアントの 1 要求を 2,000,000 回に設定した。変更前は遅い要求を含むバッチの完了まで次の受付が閉じたため、変更後は遅いハンドラーと後続の 30 要求が同じ接続上で重なった。
