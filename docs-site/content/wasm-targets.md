---
title: "WebAssembly ターゲット"
description: "明示的な 3 ターゲット (wasm-core / wasm-jspi / wasm-cm)、--emit-js / --emit-wit、tky.pkg の link 設定、tky.wasm 配布。"
section: "ターゲット & 実行環境"
order: 8
slug: "wasm-targets"
---

# WebAssembly ターゲット

Tsukuyomi の WebAssembly バックエンド（`compiler/codegen_wasm`、`compiler/wasm_cm`、`compiler/wasm_release`）は LLVM に依存しない純粋 `.tky` の直接バイナリエンコーダです。曖昧さを避けるため、素の `--target wasm` エイリアスは廃止し、用途に応じた **3 つの明示ターゲット** を提供します。

## 3 つの明示ターゲット {#targets}

| ターゲット | 特徴 | 非同期 / Fiber | 主な実行環境 |
| --- | --- | --- | --- |
| `wasm-core` | Core Wasm 1.0/MVP 同期モジュール | 同期専用（`sync_guard` で非同期演算を拒否。一時的な `--asyncify` のみ例外） | 最小 Wasm ランタイム・JSPI 非対応環境 |
| `wasm-jspi` | Core Wasm + V8 JSPI（`WebAssembly.promising` / `Suspending`） | 完全対応（`sleepMs`、`@fiber.zip`/`all`/`race`、パーク同期プリミティブ） | Node / Chrome / Cloudflare Workers 等の JSPI 環境 |
| `wasm-cm` | WebAssembly Component Model バイナリ（Canonical ABI） | コンポーネント境界 WIT 定義に準拠 | `wasmtime`（`45.0.2`）・マルチ言語ホスト |

> [!WARNING]
> `--asyncify`（Binaryen Asyncify 変換）は `--target wasm-core` 専用の一時的な互換オプションです。WasmFX 標準化後に削除される予定のため、新規開発では `wasm-jspi` を推奨します。

## `--emit-js` と `--emit-wit` のマトリクス {#emit-flags}

| フラグ | 許可ターゲット | 出力内容 |
| --- | --- | --- |
| `--emit-js` | `wasm-core`, `wasm-jspi`, `web`（`wasm-cm` では拒否） | `effect@4.1.5` 対応 `.mjs` / `.d.ts` ラッパー（`SlabView` 同梱） |
| `--emit-wit` | `wasm-cm` のみ（`wasm-core`/`wasm-jspi`/`web` では拒否） | WIT インターフェース記述（`wasm-tools 1.249.0` 検証対応） |
| `--asyncify` | `wasm-core` のみ | 非 JSPI 環境向け Asyncify 変換 |

`build` で `--emit-js` も `--emit-wit` も指定しない場合は `.wasm` のみが出力されます。一方で次のコマンドでは利便性のため `--emit-js` が自動有効化されます。

- `tky run --target wasm-core`
- `tky run --target wasm-jspi`
- `tky package --target web`
- `tky dev --target web`

```sh
# 同期 Core Wasm ビルド
./_build/bin/tky build --target wasm-core --emit-js examples/wasm_cm_demo/core_sync_app

# JSPI + effect@4.1.5 ラッパービルド & 実行
./_build/bin/tky run --target wasm-jspi examples/wasm_jspi_demo

# Component Model + WIT 出力
./_build/bin/tky build --target wasm-cm --emit-wit examples/wasm_cm_demo/minimal_pure_app
```

## `tky.pkg` の `link` ブロック {#pkg-link}

`is_main true` のパッケージでは、`tky.pkg` の `link { <target> { ... } }` ブロックにターゲット別の既定成果物オプションを記述できます（`compiler/pkg/link_config.tky`）。これらの設定はビルドキャッシュキーにも自動的に織り込まれます。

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

CLI で明示したフラグは `link` ブロックの既定値を上書きします。

## RC 安全末尾呼び出し最適化と `wasm-opt -O3` {#tail-and-opt}

`compiler/codegen_wasm` と `compiler/wasm_release` は、Perceus RC の安全性を損なわない範囲で Wasm 末尾呼び出し命令を出力し、Binaryen 129（`wasm-opt -O3`）と組み合わせて最適化します。

- 直接・相互末尾再帰: `return_call`（`0x12`）
- ガード付き間接クロージャ末尾呼び出し: `return_call_indirect`（`0x13`）
- 呼び出し元に未解放の RC アロケーション、`@scope.acquireRelease`、`catch` ハンドラが残る場合: 安全のため通常 `call`（`0x10`）を維持

## セルフホスト Wasm コンパイラ `tky.wasm` {#compiler-wasm}

セルフホストされたコンパイラ自身の WebAssembly バイナリ名は **`tky.wasm`** に標準化されています。

```text
ローカルビルド出力:     _build/wasm/tky.wasm
Nix パッケージ出力:     $out/share/tsukuyomi/wasm/tky.wasm
バージョン付き配信 URL: /v/<version>/tky.wasm
```

> [!NOTE]
> `effect@4.1.5`（`e3aca1f1484e623cee09b7f3fa18d6ff5d66c0e8`）、`WebAssembly/binaryen` 129、`bytecodealliance/wasm-tools` `v1.249.0`、`bytecodealliance/wasmtime` `v45.0.2` のピン留め SHA は `docs/REFERENCES.md` を参照してください。
