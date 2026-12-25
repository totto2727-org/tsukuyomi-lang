---
title: "標準ライブラリ (std/)"
description: "std/array・bytes・term・fs_walk・http_tls・http_server・json (JsonDoc/NDJSON)・sql・cloudflare・sandbox・ui・oracle の実践リファレンス。"
section: "標準ライブラリ"
order: 6
slug: "stdlib"
---

# 標準ライブラリ (`std/`)

よく使う機能は `std/` に同梱されており、参照したパッケージ・関数だけが最終バイナリに含まれます。全公開シンボルの一覧と検索は [`std/` API & `*.fsl` リファレンス](./api/index.html) を開いてください。

## コア型とデータ表現 {#core-types}

`std/option`・`std/result`・`std/nullable`・`std/nullish`・`std/datetime`・`std/duration`・`std/uuid`・`std/random`・`std/log`・`std/config`・`std/cli`・`std/simd` が基本型と設定処理を支えます。

```tky
let port =
  @config.int "PORT"
    |> @config.withDefault 8080
    |> @config.load
```

## データ並列配列とバイト走査（`std/array` / `std/bytes`） {#array-bytes}

`@array` の並列変換と、`@bytes` の 16 バイト一括スキャン・行ストリーミングです。

```tky
let nums = @array.parallelFill 1024 (\i -> i * 2)
let shifted = @array.parallelMapWithIndex (\i x -> x + i) nums

let buf = @mutableBuffer.fromString "alpha\nbeta\ngamma\n"
let firstNl = @bytes.indexOfByteSimd buf 10 0
let nlCount = @bytes.countByteSimd buf 10 0 (@mutableBuffer.len buf)
let _ = shifted
let _ = (firstNl, nlCount)
```

チャンク分割された入力は `@bytes.streamLinesFromChunks` で 1 行ずつのストリームに変換できます。

## ターミナル出力とファイル探索（`std/term` / `std/fs_walk`） {#term-fs}

`@term` は `NO_COLOR` や TTY 判定を考慮して色付けし、`@fs_walk` は `.gitignore` を尊重しながら並列にディレクトリを走査します。

```tky
let useColor =
  @term.resolveColorPolicy (@term.ColorEnv {
    choice = @term.ColorAuto,
    isTty = true,
    noColor = "",
    term = "xterm-256color",
    clicolorForce = ""
  })
let label = @term.paint useColor "32" "OK"

let opts = @fs_walk.defaultWalkOptions ()
let entries = @fs_walk.walkTree "." opts
let _ = (label, @array.len entries)
```

## HTTP クライアントとサーバー（`std/http_tls` / `std/http_server`） {#http}

`@http_tls` は TLS + HTTP/2 対応のクライアント、`@http_server` はミドルウェア合成（認証・CSRF・セキュリティヘッダー・IP 制限・Trusted Hosts・HTTPS リダイレクト・Body 制限・CORS・圧縮・ETag・Cache-Control・レスポンスキャッシュ・構造化ログ・Request ID・Server-Timing・タイムアウト・Trailing Slash・Method Override・Pretty JSON）、Cookie / 署名付き Cookie、JWT/JWKS（`HS256` / `RS256` / `EdDSA`）、Accept ネゴシエーション、SSE/チャンクストリーミング、RFC 6455 WebSocket、リバースプロキシ、静的ファイル配信、`std/schema` バリデーション + OpenAPI 3.1.0、`ConnInfo` / `TestClient`、`Scope` 管理を備えたルーターです。

```tky
-- HTTP クライアント
let req = @platform.HttpRequest {
  method = "GET",
  url = "https://example.com/health",
  headers = @map.empty (),
  body = ""
}
let resp =
  @http_tls.sendDefault req
    |> Effect.provide @http_tls.RustlsHttpClientLayer

-- HTTP ルーター（セキュリティ / パフォーマンス / 運用ミドルウェア + 決定論的 TestClient）
let router =
  @http_server.routerEmpty ()
    |> (\r -> @http_server.routerUse r (@http_server.requestIdMiddleware ()))
    |> (\r -> @http_server.routerUse r (@http_server.secureHeadersMiddleware (@http_server.defaultSecureHeadersConfig ())))
    |> (\r -> @http_server.routerUse r (@http_server.etagMiddleware (@http_server.defaultEtagConfig ())))
    |> (\r -> @http_server.routerUse r (@http_server.compressMiddleware (@http_server.defaultCompressConfig ())))
    |> (\r -> @http_server.routerGet r "/health" (@http_server.HttpHandler (\_ -> @http_server.responseText 200 "ok")))
let client = @http_server.testClientNew router
let checkResp = @http_server.testGet client "/health"
let _ = (resp, checkResp)
```

## JSON・`JsonDoc`・NDJSON（`std/json`） {#json}

キー順と浮動小数点表現をそのまま保持したい場合は `JsonDoc` を使い、ログなどの改行区切り JSON は NDJSON API で扱います。

```tky
let parsed = @json.parseJsonDoc "{\"z\":1,\"a\":2.50}"
let lines = @json.parseNdjsonDocs "{\"id\":1}\n{\"id\":2}\n"
let _ = (parsed, lines)
```

ストリーム入力には `@json.streamNdjsonDocs` を組み合わせられます。

## 型付き SQL と Cloudflare Workers（`std/sql` / `std/cloudflare`） {#sql-cloudflare}

`@sql` は `Expr Bool` によるフィルタとスキーマ定義をまとめて扱い、`@cloudflare` はリクエストごとに `env` を分離注入する `CfEnv` / `CfSecret` / `CfD1` を提供します。

```tky
let users = @sql.table "users" [
  @sql.colPrimaryKey (@sql.column "id" @sql.ColInt),
  @sql.column "name" @sql.ColText
]
let schema = @sql.dbSchema [users] []

let envSnap =
  @cloudflare.cfEnvEmpty "req-1" 1
    |> @cloudflare.cfEnvWithSecret "API_TOKEN" "secret-value"
let _ = (schema, envSnap)
```

> [!IMPORTANT]
> Cloudflare Workers では `env` やバインディングをグローバルキャッシュに閉じ込めず、リクエスト単位で注入・解放します。

## 隔離実行サンドボックス（`std/sandbox` / `std/sandbox_local` / `std/sandbox_vm`） {#sandbox}

同じテストコードを、純粋インメモリ（`MemorySandboxLayer`）・ローカル一時ディレクトリ（`LocalSandboxLayer`）・Linux VM（`SandboxVmLayer`）へ `Effect.provide` の差し替えだけで実行できます。

```tky
let cmd =
  @sandbox.command ["echo", "ok"]
    |> @sandbox.withWorkingDir "/tmp"
    |> @sandbox.withEnv ["LANG=C"]
let _ =
  @sandbox.GuestEnv.run cmd
    |> Effect.provide @sandbox_local.MemorySandboxLayer
```

```sh
tky run examples/sandbox_demo
```

## XSS 安全な Markdown（`std/ui`） {#ui-markdown}

`@ui.markdown` は `UiNode` ツリー、`@ui.markdownHtml` は危険なタグや URL スキームを無害化した HTML 文字列を返します。

```tky
let src = "## こんにちは\n\n[安全](https://example.com) [危険](javascript:alert(1))"
let node = @ui.markdown src
let html = @ui.markdownHtml src
let _ = (node, html)
```

外部の `http://` / `https://` リンクには自動で `rel="noopener noreferrer"` が付きます。

## 決定的並行スケジュール検証（`std/oracle`） {#oracle}

仮想クロックとタスク切り替え探索で並行バグを再現し、`tky-oracle-sched:v1:` トークンで失敗スケジュールをそのまま再実行できます。

```tky
let token = @oracle.encodeScheduleToken 777 (@array.fromList [0, 1, 0])
let decoded = @oracle.decodeScheduleToken token
-- token == "tky-oracle-sched:v1:777:0,1,0"
let _ = decoded
```

使い方は [形式検証 (`tky prove`)・テスト](formal-and-testing.md) で詳しく解説します。

## CLI ユーティリティ構築の例 {#cli-utils}

`std/` の部品を組み合わせるだけで、`tgrep`・`tfd`・`tdu`・`tjq`・`tawk` 相当の高速 CLI ツールを短いコードで実装できます。

| 作りたいツール | 主に使うパッケージ |
| --- | --- |
| `tgrep`（高速文字列検索） | `std/fs_walk` + `std/bytes`（`indexOfByteSimd` / `forEachLineRange`） + `std/term` |
| `tfd`（ファイル一覧検索） | `std/fs_walk`（`.gitignore` 対応 `walkTree`） + `std/glob` + `std/term` |
| `tdu`（容量集計） | `std/fs_walk` + `std/term`（サイズ表記・バー表示） |
| `tjq`（JSON 整形・抽出） | `std/json`（`JsonDoc` / NDJSON） + `std/num` + `std/term` |
| `tawk`（区切り行集計） | `std/bytes`（`splitFieldsRanges` / `streamLinesFromChunks`） + `std/num` |

```tky
-- tgrep / tfd 風の最小スキャナ骨組み
let opts = @fs_walk.defaultWalkOptions ()
let files = @fs_walk.walkTree "." opts
let _ =
  @array.map (\entry ->
    let _ = @term.paint true "36" entry.relPath
    ()
  ) files
```

> [!TIP]
> SQLite などのネイティブ連携付きパッケージも、実際にインポートして参照したバイナリにのみリンクされます。
