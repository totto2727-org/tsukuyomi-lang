---
title: "WebAssembly ターゲット"
description: "2 つの明示ターゲット (wasm-jspi / wasm-cm)、--emit-js、--emit-wit、--release、Cloudflare Workers (tky platform cf)。"
section: "ターゲット & 実行環境"
order: 8
slug: "wasm-targets"
---

# WebAssembly ターゲット

Tsukuyomi は用途に応じた **2 つの明示的な Wasm ターゲット** を提供し、`.wasm` と合わせて JS ラッパーや WIT 定義を直接出力できます。

## 2 つの明示ターゲット {#targets}

| ターゲット | 特徴 | 非同期 / Fiber | 主な実行環境 |
| --- | --- | --- | --- |
| `wasm-jspi` | 同期関数と JSPI による非同期処理 | 完全対応（`sleepMs`、`@fiber`、待機プリミティブ） | ブラウザ / Node / Cloudflare Workers |
| `wasm-cm` | WebAssembly Component Model | コンポーネント WIT 境界に準拠 | Wasmtime CLI・多言語連携 |

```sh
# 同期関数を含む JSPI バインディング
tky build --target wasm-jspi --emit-js examples/wasm_cm_demo/core_sync_app

# 非同期 JSPI Wasm（ビルドしてそのまま実行）
tky run --target wasm-jspi examples/wasm_jspi_demo

# Component Model + WIT 出力
tky build --target wasm-cm --emit-wit examples/wasm_cm_demo/minimal_pure_app
```

`run` と `test` は JSPI を Node.js 26 で、コンポーネントを本家の `wasmtime` CLI で実行します。コンポーネントのエクスポートは `run --target wasm-cm --invoke 'add-ints(17, 25)'` のように指定します。

`wasm-jspi --emit-js` の生成物では `Effect.runPromise(loadModule())` でインスタンスを取得します。workerd などが提供するコンパイル済みの `WebAssembly.Module` は `loadModule(module)` に渡せます。バイト列を渡す同期版 `loadModuleSync(bytes)` は `Result` を返します。`mod.fn` の同期関数は値、型付き失敗は `Result`、オプション値は `Option` を返します。中断やユーザー定義 capability を伴う関数、`invoke` と `runMain` は Effect を返します。

ブラウザ配布には `tky app build --target web` を使います。`web` は JSPI の配布設定で、Rolldown が Effect 4.1.5 をモジュールに同梱します。Workers でも JSPI を提供するホストが必要です。検査プラグイン用の Core Wasm はコンパイラが内部で生成します。

## `--emit-js`・`--emit-wit`・`--release` {#emit-flags}

| フラグ | 許可ターゲット | 内容 |
| --- | --- | --- |
| `--emit-js` | `wasm-jspi`, `web` | `.mjs` と型定義 `.d.ts` を出力（`SlabView` 同梱） |
| `--emit-wit` | `wasm-cm` のみ | WIT インターフェースファイルを出力 |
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

## Cloudflare Workers と `tky platform cf` {#cloudflare}

`std/cloudflare` と `tky platform cf` で、`wasm-jspi` を使った Workers アプリの静的リソース確認・ローカル開発プラン生成・Build Output v1 出力を実行できます。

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
tky platform cf resources .

# ローカル workerd 開発プランの生成
tky platform cf dev --wasm-mode wasm-jspi --worker edge-api .

# Build Output v1 バンドル出力（.cloudflare/output/v1）
tky platform cf build --worker edge-api --wasm edge_api.wasm --file main.tky
```

| `tky platform cf` サブコマンド | 用途 |
| --- | --- |
| `build` | Cloudflare Build Output Specification v1（`.cloudflare/output/v1`）と Worker エントリ JS の生成 |
| `dev` | ローカル `workerd` 開発プランと SQLite マイグレーション計画 |
| `resources` | 静的リソースグラフの抽出・検証 |

ビルド済み出力のデプロイ・プレビュー配備・設定検証は、外部の `cf` CLI（`cf deploy --prebuilt`、`cf previews deploy --prebuilt`、`cf workers check --prebuilt`）で実行します。

### workerd でのローカル実行

`tky platform cf build --worker demo --wasm demo.wasm --file main.tky` は `.cloudflare/output/v1/workers/default/bundle/` に Worker エントリ `index.mjs` と `demo.wasm` を出力します。HTTP ハンドラには `tky_handle_request` を公開する Worker ABI の `demo.wasm` を渡し、両モジュールを `embed` した `worker.capnp` を用意して `workerd serve worker.capnp` を実行します。

通常の Tsukuyomi 関数を公開する場合は、`tky build --target web --emit-js` で作った JS と Wasm を workerd のモジュールに登録します。Worker の `fetch` で Wasm モジュールを `loadModule` に渡し、生成された関数を呼び出します。

両方の実行例は `node examples/wasm_cm_demo/verify_workerd.mjs` で確認できます。JSPI と互換日付 `2026-12-01` に対応する workerd、wasm-tools、Rolldown が必要です。

> [!TIP]
> すべての Workers ハンドラでは `env` をグローバル変数に保持せず、リクエストごとに分離注入して完了時に解放します。
