---
title: "WebAssembly ターゲット"
description: "3 つの明示ターゲット (wasm-core [--asyncify] / wasm-jspi / wasm-cm)、--emit-js、--emit-wit、--release、Cloudflare Workers (tky cf)。"
section: "ターゲット & 実行環境"
order: 8
slug: "wasm-targets"
---

# WebAssembly ターゲット

Tsukuyomi は用途に応じた **3 つの明示的な Wasm ターゲット** を提供し、`.wasm` と合わせて JS ラッパーや WIT 定義を直接出力できます。

## 3 つの明示ターゲット {#targets}

| ターゲット | 特徴 | 非同期 / Fiber | 主な実行環境 |
| --- | --- | --- | --- |
| `wasm-core` | 同期 Core Wasm モジュール | 同期のみ（非 JSPI 環境向けに一時 `--asyncify` 可） | 最小 Wasm ランタイム |
| `wasm-jspi` | JSPI 対応非同期 Wasm | 完全対応（`sleepMs`、`@fiber`、待機プリミティブ） | ブラウザ / Node / Cloudflare Workers |
| `wasm-cm` | WebAssembly Component Model | コンポーネント WIT 境界に準拠 | コンポーネントホスト・多言語連携 |

```sh
# 同期 Core Wasm
tky build --target wasm-core --emit-js examples/wasm_cm_demo/core_sync_app

# 非同期 JSPI Wasm（ビルドしてそのまま実行）
tky run --target wasm-jspi examples/wasm_jspi_demo

# Component Model + WIT 出力
tky build --target wasm-cm --emit-wit examples/wasm_cm_demo/minimal_pure_app
```

> [!WARNING]
> `--asyncify` は `wasm-core` 専用の一時的な互換オプションです。新規アプリでは `wasm-jspi` を選んでください。

## `--emit-js`・`--emit-wit`・`--release` {#emit-flags}

| フラグ | 許可ターゲット | 内容 |
| --- | --- | --- |
| `--emit-js` | `wasm-core`, `wasm-jspi`, `web` | `.mjs` と型定義 `.d.ts` を出力（`SlabView` 同梱） |
| `--emit-wit` | `wasm-cm` のみ | WIT インターフェースファイルを出力 |
| `--asyncify` | `wasm-core` のみ | 非 JSPI 環境向け互換変換 |
| `--release` | 全 Wasm ターゲット | バイナリサイズと実行速度を最適化 |

```sh
tky build --target wasm-jspi --emit-js --release .
tky build --target wasm-cm --emit-wit --release .
```

## `tky.pkg` の `link` 設定 {#pkg-link}

ターゲット別の既定フラグは `tky.pkg` の `link { ... }` に固定できます。CLI で指定したフラグはこれらを上書きします。

```tky
is_main true
import {
  "my_app/domain" as @dom
}
link {
  native {
    emit_header true
  }
  wasm-core {
    emit_js true
    asyncify false
    wasm_opt true
  }
  wasm-jspi {
    emit_js true
    wasm_opt true
  }
  wasm-cm {
    emit_wit true
    wasm_opt true
  }
}
```

## Cloudflare Workers と `tky cf` {#cloudflare}

`std/cloudflare` と `tky cf` で、`wasm-jspi` または `wasm-core` を使った Workers アプリの開発・静的リソース確認・デプロイ計画を実行できます。

```tky
let envSnap =
  @cloudflare.cfEnvEmpty "req-1" 1
    |> @cloudflare.cfEnvWithSecret "API_TOKEN" "secret-value"
let entry = @cloudflare.WorkerEntryConfig {
  workerName = "edge-api",
  wasmModulePath = "./edge_api.wasm",
  wasmMode = @cloudflare.CfWasmJspi,
  compatibilityDate = "2026-12-01",
  enableFetch = true,
  enableScheduled = false,
  enableQueue = false,
  durableObjectClasses = @array.empty (),
  requiredSecrets = @array.fromList ["API_TOKEN"],
  bindings = @array.empty ()
}
let _ = (envSnap, entry)
```

```sh
# 静的バインディング・リソースグラフの確認
tky cf resources .

# ローカル workerd 開発プランの生成
tky cf dev --wasm-mode wasm-jspi --worker edge-api .

# プレビュー / 本番デプロイ計画 / ロールバック計画
tky cf preview --worker edge-api --migrations-dir migrations .
tky cf deploy --worker edge-api --db-name app-db --migrations-dir migrations .
tky cf rollback --worker edge-api --previous-version v1 .
```

| `tky cf` サブコマンド | 用途 |
| --- | --- |
| `dev` | ローカル `workerd` 開発プランと SQLite マイグレーション計画 |
| `deploy` / `preview` | Worker と D1 マイグレーションの配備計画 |
| `rollback` | 前バージョンへの切り戻し計画 |
| `tail` | ログストリーム計画 |
| `resources` | 静的リソースグラフの抽出・検証 |
| `workerd` | マルチ Worker 用 `workerd.capnp` の生成 |

> [!TIP]
> すべての Workers ハンドラでは `env` をグローバル変数に保持せず、リクエストごとに分離注入して完了時に解放します。
