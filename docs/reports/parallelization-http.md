# Item 362 — HTTP とメッセージ処理の並列化

Item 350 への移植で、ルーターのマウントと参照はスロットの存在を検査し、欠損時には `HttpServerError` を返す。TLS 操作の `Ffi`、状態操作の `Mut`、ジョブ取得の `Async` を型に明記した。以下の時間は `7e22ef6` への移植前に計測した。[移植後の検証](parallelization-report.md)を参照。

## 処理単位と順序

並列度の予算 J は `std/parallelism.jobs ()`。HTTP、RPC、PubSub はそれぞれの `tky.pkg` で直接依存を宣言した。1 ジョブではこれらの処理を直列で実行する。

| ファイルと関数                                                                                                         | 既定の並列度としきい値                                                                                                                           | 順序と直列に残した理由                                                                                                                                                                                                                     |
| ---------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `std/http_server/server.tky` の `dispatchServerImpl`、`dispatchRawServerImpl`、`mountServerImpl`、`releaseServerState` | スナップショットの同時読み取りは最大 64。mount と close だけが全許可を取得する。状態と件数は Ref から直接読む                                    | ルーター参照を保持してから許可を返し、ハンドラーを呼ぶ。更新時の配列変更と読み取りの競合を防ぐ                                                                                                                                             |
| 同ファイルの `dispatchBatch`、`dispatchRange`、`dispatchSerial`                                                        | 0、1 件は Fiber なし。2 件以上は二分し、J 以内で zip。予算を使い切った区間は直列                                                                 | 左右の結果を入力順に結合。メモリ層に接続待ち行列はなく、単発 dispatch の呼び出しを自動で集約しない。バッチ内の副作用の実行順や並行 mount をまたぐ単一スナップショットは保証しない                                                          |
| `std/http_server/loopback_layer.tky` の `loopbackCurrentRouter`、`loopbackMountImpl`、`releaseLoopbackState`           | 読者 64、更新は排他。循環する 64 スロットを 1 スロットに変更                                                                                     | スロット再利用時の競合を防止。Fiber には保持したルーター、リクエスト、ハンドル、件数 Ref を渡す                                                                                                                                            |
| 同ファイルの `loopbackServeReady`、`loopbackPoll`、`loopbackReply`、`loopbackServeNextImpl`                            | serveReady は最初の 1 件だけ指定時間待つ。drainReady が追加の待ち時間なしで最大 J 件を集め、2 件以上なら @fiber.all で実行。0、1 件では直列      | ネイティブキューが多重化した接続、HTTP/2 ストリームを requestId で対応付ける。応答完了順は独立。serveNext は従来どおり 1 件だけ。serveLoopback はルーターをマウントして close まで受け付ける。バッチ処理中に着信した要求は次の受付まで待つ |
| `compiler/docgen/serve.tky` の `dsPreviewServer`                                                                       | J = 1 は HTTPServer、その他は最大 J スレッドを再利用。listen backlog 64、並列時のソケットタイムアウト 30 秒                                      | 既存の Python 配信経路を維持。HTTP/1 の静的ファイル配信で、Tsukuyomi のルーターや HTTP/2 には接続しない。BoundedSemaphore で同時に投入済みのタスクを J 以下に制限する                                                                      |
| `std/rpc/endpoint.tky` の `rpcDispatchBatch`、`dispatchBatchLoop`                                                      | 8 件未満は直列。以降は最大 2 Fiber                                                                                                               | 区間内は直列。応答と ID の並びを維持。ハンドラーの副作用の順序には依存できない                                                                                                                                                             |
| `std/mcp/router.tky` の `encodeToolsList`、`encodeResourcesList`、`encodePromptsList`                                  | 直列                                                                                                                                             | 256 件以上での記述子の並列化を試行した。不変の記述子に変換しても、呼び出し元の状態付き `stepMcpState` で TKY-TYPE-007 が検出される。既存アダプターの互換性と検査を維持するため変更を取り下げた                                             |
| `std/lsp/types.tky` の `encodeChangesLoop`、`std/jsonrpc/types.tky` の `encodePacket`                                  | URI ごとの編集、またはパケット内のメッセージが 256 件以上なら parallelMap。小規模は map                                                          | 添字順を保持。デコードの最初のエラー、通知や状態遷移の順序を維持                                                                                                                                                                           |
| `std/pubsub/pubsub.tky` の `publish`、`offerAll`、`publishAll`                                                         | 購読者 64 未満は直列。以降は不変のキュー配列を J 以内で二分                                                                                      | 同一メッセージの配信を join してから次へ進む。購読者ごとの FIFO を維持                                                                                                                                                                     |
| `std/stream/stream.tky` の `mapPar`、`mapParStart`                                                                     | 指定並列度 1 以下では直列。2 要素未満の先頭チャンクは直列で蓄積し、最初の 2 要素以上のチャンクから指定並列度                                     | Item 350 の即時評価を維持し、蓄積済みの結果に後続をインデックス順で追記する                                                                                                                                                                |
| `std/array/array.tky` の `defaultGrainThreshold` と parallelFill、parallelMap、parallelMapWithIndex、各 Chunked 版     | 既存の既定値 256 と `crates/tky-runtime/csrc/tky_rt.c` の TKY_ARRAY_PAR_DEFAULT_THRESHOLD を照合。自動分割の小規模フォールバックは既存実装を維持 | 明示チャンク指定は呼び出し側に委ね、公開ラッパーを変更しなかった                                                                                                                                                                           |

## 前後計測

同一ホストで 7 回の中央値、単位は ms。ネイティブは準備済み tky と C バックエンド、変更前の std と変更後の隔離コピーを使用した。ビルド時間を除外。ほかのビルドも同時に動いており、差の小さい値から速度向上は断定できない。

| 対象                                                                                                              | 小規模の前 → 後                | 大規模の前 → 後         |
| ----------------------------------------------------------------------------------------------------------------- | ------------------------------ | ----------------------- |
| MemoryHttpServer の GET /health。直列 dispatch と dispatchBatch の応答件数を照合                                  | 1 件 0 → 0（ミリ秒分解能未満） | 256 件 2 → 1            |
| JSON-RPC 通知 65,536 件をエンコード。出力要素数を照合                                                             | 4 件 × 16,384 回 36 → 38       | 512 件 × 128 回 82 → 57 |
| dsPreviewServer の Python コードを直接起動。J = 10、4 クライアント、拡張子なしの GET で 4 KiB の本文と 200 を確認 | 1 件 0.736 → 0.560             | 64 件 22.05 → 21.81     |

残りの個別関数、実 HTTP/2 ストリームの速度は未計測。初回の 8 クライアント試行では変更前の接続がリセットされたため、両版とも 4 クライアントで比較した。

## 検証

初期のリポジトリ直下の `tky test std/http_server --no-sync` は既存の conditional_cache 生成物の差分 TKY-FSL-003 で停止。その後の統合検証で生成物のハッシュを同期した。詳細は[総合結果](parallelization-report.md)を参照。対象 8 パッケージに TKY-SYNC ブロックはなく、隔離コピーの `tky fsl sync . --check-sync` は 0 checks。ルートでのチェックは並行編集中の compiler/cli_driver 診断も含む。生成物と Oracle 依存テストを除いた隔離コピーで `tky test std/<pkg> --no-sync --backend c` を実施した。JSON-RPC では 257 件を直列変換と比較し、HTTP ではバッチの順序、件数、空ポーリング、2 クライアントの応答を検査する。

隔離先で TLS ブリッジを cargo build --locked --release してリンクし、HTTP 54、RPC 4、MCP 6、LSP 3、JSON-RPC 5、PubSub 3、Stream 7、Array 7 の計 89 件が成功した。HTTP/2 ネゴシエーションと 2 クライアントの応答は個別のテストであり、この段階では同じ接続上のハンドラーの重なりは未検証だった。git diff --check も成功。

## 同じ HTTP/2 接続での並行処理

統合時に以下の独立したテストを 5 回実行した。ウォームアップの後に同じ接続へ 2 要求を送る。先に入ったハンドラーはキューで待ち、後から入ったハンドラーが解除する。5 回とも接続 1、HTTP/2 要求 3、serveReady の処理件数 2 で、両方が 200 と本文 ok を返した。200 ms の待機はテスト内で要求をキューに揃えるため。実装は二つ目の要求を待たない。ハンドラーの重なりを強制するので、テストには外側から 12 秒のタイムアウトを設定した。

リポジトリ直下の `_build/h2-verify/` に次の 3 ファイルを置く。環境変数はリポジトリの標準ライブラリ、ランタイム、Cranelift ブリッジを指すように設定する。

### tky.mod

```tky
module "streamtest"
```

### tky.pkg

```tky
is_main true
import {
  "std/http_server" as @http_server
  "std/http_tls" as @http_tls
  "std/platform" as @platform
  "std/otel" as @otel
  "std/metrics" as @metrics
  "std/random" as @random
}
```

### main.tky

```tky
capability Identity {
  certs : Unit -> @http_tls.LoopbackTlsCerts ! Never
}

scoped layer TestIdentity : Identity ! [@platform.HttpError] = {
  acquire = @http_tls.generateLoopbackTestCaCert "127.0.0.1",
  release = \_ -> (),
  make = \cert -> { certs = \_ -> cert }
}

layer H2Config : @http_server.LoopbackServerConfigProvider with { Identity } = {
  config = \_ ->
    let keys = Identity.certs ()
    @http_server.LoopbackTransportConfig {
      port = 0, enableH2 = true, certPem = keys.serverCertPem,
      keyPem = keys.serverKeyPem, h2 = @http_server.defaultHttp2HardeningConfig ()
    }
}

pub fn main () =
  let layers =
    @otel.LiveTimeSourceLayer
      |> Layer.provideMerge @random.SeededLayer
      |> Layer.provideMerge @otel.MemoryTracerLayer
      |> Layer.provideMerge @metrics.MemoryMetricsLayer
      |> Layer.provideMerge TestIdentity
      |> Layer.provideMerge H2Config
      |> Layer.provideMerge @http_server.LoopbackHttpServerLayer
  (
    let n = @ref.new 0
    let ready = @queue.bounded 1
    let router = @http_server.routerGet (@http_server.routerEmpty ()) "/ping" (@http_server.HttpHandler (\_ ->
        let i = @ref.inc n
        let _ = if i == 2 then @queue.take ready else if i == 3 then @queue.offer ready () else ()
        @http_server.responseText 200 "ok"))
    let _ = @http_server.LoopbackHttpServer.mount router
    let base = @http_server.LoopbackHttpServer.baseUrl ()
    let cert = Identity.certs ()
    let cfg = @http_tls.HttpClientConfig {
      connectTimeoutMs = 5000, totalTimeoutMs = 5000, maxRedirects = 5,
      maxResponseBodyBytes = 1048576, allowHttp2 = true, caCertPem = cert.caCertPem,
      sslCertFile = "", sslCertDir = "", httpProxy = "", httpsProxy = "",
      noProxy = "", ignoreEnvProxy = true, poolKey = "single-h2-connection"
    }
    let get = \() -> @http_tls.sendDetailedWithConfig cfg (@platform.httpGet (base ++ "/ping"))
    let (servedWarm, warm) = @fiber.zip (\() -> @http_server.LoopbackHttpServer.serveNext 5000) (\() -> get ())
    let _ = @test.assertTrue servedWarm
    let _ = @io.println ("warm=" ++ warm.httpVersion)
    let _ = @test.assertEq warm.httpVersion "HTTP/2"
    let fetch = \() ->
      let r = get ()
      let _ = @test.assertEq r.httpVersion "HTTP/2"
      let _ = @test.assertEq r.status 200
      @test.assertEq r.body "ok"
    let (served, _) =
      @fiber.zip
        (\() ->
          let _ = @clock.sleepMs 200
          @http_server.LoopbackHttpServer.serveReady 5000)
        (\() -> @fiber.zip (\() -> fetch ()) (\() -> fetch ()))
    let stats = @http_server.LoopbackHttpServer.stats ()
    let _ = @io.println ("served=" ++ @int.toString served ++ " accepted=" ++ @int.toString stats.acceptedConnections ++ " h2=" ++ @int.toString stats.h2Requests)
    let _ = @test.assertEq stats.acceptedConnections 1
    let _ = @test.assertEq stats.h2Requests 3
    let _ = @test.assertEq served 2
    @io.println "OK: 1 connection, 3 HTTP/2 requests, 2 overlapping handlers"
  ) |> Effect.provide layers
    |> catch
      | @http_server.HttpServerError { kind = _, status = _, message } -> @io.println message
      | @platform.HttpError { kind = _, status = _, message } -> @io.println message
```

### 実行コマンド

```sh
_build/bin/tky build --no-cache --backend cranelift _build/h2-verify -o _build/h2-verify/h2
TKY_TLS_H2_SHARDS=1 TKY_FIBER_WORKERS=6 python3 -c 'import subprocess
for _ in range(5):
    run = subprocess.run(["_build/h2-verify/h2"], capture_output=True, text=True, check=True, timeout=12)
    assert "OK: 1 connection" in run.stdout'
```
